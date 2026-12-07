//! Streaming parser/saver for the subsidy detail endpoint.
//!
//! Parsing is SAX-style over `std.json.Reader` (a `std.json.Scanner` adapted to
//! an `std.Io.Reader`): tokens are produced one at a time with
//! `nextAllocMax(..., max_value_len)`, never as a `std.json.Value` tree. The
//! Base64 payload of an attachment is decoded chunk by chunk onto disk; only
//! the encoded string token itself is held in memory, bounded by
//! `max_value_len`.

const std = @import("std");
const json = std.json;
const b64 = @import("b64.zig");
const sanitize = @import("sanitize.zig");
const timefmt = @import("timefmt.zig");
const output = @import("output.zig");

/// Largest single JSON string/number token we accept: 32 MiB. The real detail
/// document peaks at ~12 MB, almost entirely Base64 attachment data.
pub const max_value_len: usize = 32 * 1024 * 1024;

pub const Attachment = struct {
    field: []const u8,
    name: []const u8,
    file: []const u8,
    bytes: u64,
    sha256_hex: []const u8,
    note: ?[]const u8 = null,
};

pub const Meta = struct {
    id: []const u8 = "",
    title: []const u8 = "",
    detail: []const u8 = "",
    use_purpose: []const u8 = "",
    industry: []const u8 = "",
    employees: []const u8 = "",
    area: []const u8 = "",
    institution: []const u8 = "",
    page_url: []const u8 = "",
    max_limit: ?i64 = null,
};

pub const Outcome = struct {
    arena: std.heap.ArenaAllocator,
    meta: Meta,
    attachments: []Attachment,
    empty: bool,

    pub fn deinit(self: *Outcome) void {
        self.arena.deinit();
    }
};

const Saved = struct {
    file: []const u8,
    bytes: u64,
    sha256_hex: []const u8,
};

const Error = error{UnexpectedToken};

fn nextToken(jr: *json.Reader, a: std.mem.Allocator) !json.Token {
    return jr.nextAllocMax(a, .alloc_always, max_value_len);
}

fn tokenString(tok: json.Token) ?[]const u8 {
    return switch (tok) {
        .string => |s| s,
        .allocated_string => |s| s,
        else => null,
    };
}

fn nextKey(jr: *json.Reader, a: std.mem.Allocator) !?[]const u8 {
    const tok = try nextToken(jr, a);
    return switch (tok) {
        .object_end => null,
        else => tokenString(tok) orelse Error.UnexpectedToken,
    };
}

fn nextOptionalString(jr: *json.Reader, a: std.mem.Allocator) !?[]const u8 {
    const tok = try nextToken(jr, a);
    return switch (tok) {
        .null => null,
        else => tokenString(tok) orelse Error.UnexpectedToken,
    };
}

pub fn parse(
    io: std.Io,
    gpa: std.mem.Allocator,
    reader: *std.Io.Reader,
    dir: std.Io.Dir,
    dir_abs: []const u8,
) !Outcome {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var meta: Meta = .{};
    var attachments: std.ArrayList(Attachment) = .empty;
    var used: std.ArrayList([]const u8) = .empty;
    var empty = true;

    var jr = json.Reader.init(gpa, reader);
    defer jr.deinit();

    const first = try nextToken(&jr, a);
    if (first != .object_begin) return Error.UnexpectedToken;

    while (try nextKey(&jr, a)) |key| {
        if (std.mem.eql(u8, key, "result")) {
            const tok = try nextToken(&jr, a);
            if (tok != .array_begin) return Error.UnexpectedToken;
            var first_item = true;
            while (true) {
                const item = try nextToken(&jr, a);
                switch (item) {
                    .array_end => break,
                    .object_begin => if (first_item) {
                        first_item = false;
                        empty = false;
                        try parseResultObject(io, &jr, a, dir, dir_abs, &meta, &attachments, &used);
                    } else {
                        try jr.skipUntilStackHeight(jr.stackHeight() - 1);
                    },
                    else => return Error.UnexpectedToken,
                }
            }
        } else {
            try jr.skipValue();
        }
    }

    // Anything after the top-level object is rejected: the detail endpoint
    // returns exactly one JSON document.
    const trailing = jr.peekNextTokenType() catch |e| switch (e) {
        error.SyntaxError, error.UnexpectedEndOfInput => return error.TrailingGarbage,
        else => return e,
    };
    if (trailing != .end_of_document) return error.TrailingGarbage;

    return .{
        .arena = arena,
        .meta = meta,
        .attachments = try attachments.toOwnedSlice(a),
        .empty = empty,
    };
}

fn parseResultObject(
    io: std.Io,
    jr: *json.Reader,
    a: std.mem.Allocator,
    dir: std.Io.Dir,
    dir_abs: []const u8,
    meta: *Meta,
    attachments: *std.ArrayList(Attachment),
    used: *std.ArrayList([]const u8),
) !void {
    while (try nextKey(jr, a)) |key| {
        if (std.mem.eql(u8, key, "id")) {
            meta.id = try nextOptionalString(jr, a) orelse "";
        } else if (std.mem.eql(u8, key, "title")) {
            meta.title = try nextOptionalString(jr, a) orelse "";
        } else if (std.mem.eql(u8, key, "detail")) {
            meta.detail = try nextOptionalString(jr, a) orelse "";
        } else if (std.mem.eql(u8, key, "use_purpose")) {
            meta.use_purpose = try nextOptionalString(jr, a) orelse "";
        } else if (std.mem.eql(u8, key, "industry")) {
            meta.industry = try nextOptionalString(jr, a) orelse "";
        } else if (std.mem.eql(u8, key, "target_number_of_employees")) {
            meta.employees = try nextOptionalString(jr, a) orelse "";
        } else if (std.mem.eql(u8, key, "target_area_search")) {
            meta.area = try nextOptionalString(jr, a) orelse "";
        } else if (std.mem.eql(u8, key, "institution_name")) {
            meta.institution = try nextOptionalString(jr, a) orelse "";
        } else if (std.mem.eql(u8, key, "front_subsidy_detail_page_url")) {
            meta.page_url = try nextOptionalString(jr, a) orelse "";
        } else if (std.mem.eql(u8, key, "subsidy_max_limit")) {
            const tok = try nextToken(jr, a);
            switch (tok) {
                .number => |s| meta.max_limit = std.fmt.parseInt(i64, s, 10) catch null,
                .allocated_number => |s| meta.max_limit = std.fmt.parseInt(i64, s, 10) catch null,
                .null => meta.max_limit = null,
                else => return Error.UnexpectedToken,
            }
        } else if (std.mem.eql(u8, key, "application_guidelines") or
            std.mem.eql(u8, key, "outline_of_grant") or
            std.mem.eql(u8, key, "application_form"))
        {
            const field = try a.dupe(u8, key);
            try parseAttachmentArray(io, jr, a, dir, dir_abs, field, attachments, used);
        } else {
            try jr.skipValue();
        }
    }
}

fn parseAttachmentArray(
    io: std.Io,
    jr: *json.Reader,
    a: std.mem.Allocator,
    dir: std.Io.Dir,
    dir_abs: []const u8,
    field: []const u8,
    attachments: *std.ArrayList(Attachment),
    used: *std.ArrayList([]const u8),
) !void {
    const tok = try nextToken(jr, a);
    if (tok != .array_begin) return Error.UnexpectedToken;
    while (true) {
        const item = try nextToken(jr, a);
        switch (item) {
            .array_end => return,
            .object_begin => try parseAttachmentEntry(io, jr, a, dir, dir_abs, field, attachments, used),
            else => return Error.UnexpectedToken,
        }
    }
}

fn parseAttachmentEntry(
    io: std.Io,
    jr: *json.Reader,
    a: std.mem.Allocator,
    dir: std.Io.Dir,
    dir_abs: []const u8,
    field: []const u8,
    attachments: *std.ArrayList(Attachment),
    used: *std.ArrayList([]const u8),
) !void {
    var name: ?[]const u8 = null;
    var saved: ?Saved = null;
    var pending = false;

    while (try nextKey(jr, a)) |key| {
        if (std.mem.eql(u8, key, "name")) {
            name = try nextOptionalString(jr, a);
        } else if (std.mem.eql(u8, key, "data")) {
            const tok = try nextToken(jr, a);
            switch (tok) {
                .null => {},
                .string, .allocated_string => {
                    const payload = tokenString(tok).?;
                    if (saved == null) {
                        if (name) |nm| {
                            const san = try sanitize.sanitizeFilename(a, nm);
                            const file_name = try sanitize.uniqueName(a, used.items, san);
                            try used.append(a, file_name);
                            saved = try writeAttachment(io, a, dir, dir_abs, file_name, payload);
                        } else {
                            const file_name = try std.fmt.allocPrint(a, "{s}-{d}.part", .{ field, attachments.items.len });
                            pending = true;
                            saved = try writeAttachment(io, a, dir, dir_abs, file_name, payload);
                        }
                    }
                },
                else => return Error.UnexpectedToken,
            }
        } else {
            try jr.skipValue();
        }
    }

    var s = saved orelse return;
    if (pending) {
        const base = if (name) |nm| blk: {
            const san = try sanitize.sanitizeFilename(a, nm);
            break :blk try sanitize.uniqueName(a, used.items, san);
        } else try std.fmt.allocPrint(a, "attachment-{s}-{d}.bin", .{ field, attachments.items.len });
        try used.append(a, base);
        try dir.rename(s.file, dir, base, io);
        s.file = base;
    }

    const display_name = if (name) |nm| nm else try std.fmt.allocPrint(a, "{s} attachment", .{field});
    try attachments.append(a, .{
        .field = field,
        .name = display_name,
        .file = s.file,
        .bytes = s.bytes,
        .sha256_hex = s.sha256_hex,
    });
}

/// Decodes a Base64 token in 4 KiB slices straight into the destination file.
fn writeAttachment(
    io: std.Io,
    a: std.mem.Allocator,
    dir: std.Io.Dir,
    dir_abs: []const u8,
    rel_name: []const u8,
    payload: []const u8,
) !Saved {
    const full = try sanitize.safeJoin(a, dir_abs, rel_name);
    defer a.free(full);

    var file = try dir.createFile(io, rel_name, .{ .truncate = true });
    errdefer dir.deleteFile(io, rel_name) catch {};
    defer file.close(io);

    var fbuf: [65536]u8 = undefined;
    var fw = file.writer(io, &fbuf);
    var dec = b64.Decoder.init(&fw.interface);

    var i: usize = 0;
    while (i < payload.len) {
        const end = @min(i + 4096, payload.len);
        try dec.feed(payload[i..end]);
        i = end;
    }
    try dec.finish();
    try fw.interface.flush();

    const stat = try file.stat(io);
    const sha = try hashFile(io, dir, rel_name);
    return .{
        .file = rel_name,
        .bytes = stat.size,
        .sha256_hex = try a.dupe(u8, &sha),
    };
}

fn hashFile(io: std.Io, dir: std.Io.Dir, rel_name: []const u8) ![64]u8 {
    var file = try dir.openFile(io, rel_name, .{});
    defer file.close(io);
    var rbuf: [4096]u8 = undefined;
    var r = file.reader(io, &rbuf);
    // The destination must not alias the reader's own buffer.
    var chunk: [65536]u8 = undefined;
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    while (true) {
        const n = try r.interface.readSliceShort(&chunk);
        if (n == 0) break;
        h.update(chunk[0..n]);
    }
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

pub const ManifestOptions = struct {
    id: []const u8,
    url: []const u8,
};

/// Atomically replace manifest.json with the record of this fetch.
pub fn writeManifest(
    io: std.Io,
    gpa: std.mem.Allocator,
    dir: std.Io.Dir,
    opts: ManifestOptions,
    meta: Meta,
    attachments: []const Attachment,
) !void {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;

    const now_ns = std.Io.Timestamp.now(io, .real).nanoseconds;
    const now: i64 = @intCast(@divTrunc(now_ns, std.time.ns_per_s));
    const fetched_at = try timefmt.formatIso(gpa, now, 0);
    defer gpa.free(fetched_at);

    try w.writeAll("{\n  \"status\": \"complete\",\n  \"id\": ");
    try output.writeJsonEscape(w, opts.id);
    try w.writeAll(",\n  \"url\": ");
    try output.writeJsonEscape(w, opts.url);
    try w.writeAll(",\n  \"fetched_at\": ");
    try output.writeJsonEscape(w, fetched_at);
    try w.writeAll(",\n  \"title\": ");
    try output.writeJsonEscape(w, meta.title);
    try w.writeAll(",\n  \"detail\": ");
    try output.writeJsonEscape(w, meta.detail);
    try w.writeAll(",\n  \"meta\": {\"use_purpose\": ");
    try output.writeJsonEscape(w, meta.use_purpose);
    try w.writeAll(", \"industry\": ");
    try output.writeJsonEscape(w, meta.industry);
    try w.writeAll(", \"target_number_of_employees\": ");
    try output.writeJsonEscape(w, meta.employees);
    try w.writeAll(", \"target_area_search\": ");
    try output.writeJsonEscape(w, meta.area);
    try w.writeAll(", \"institution_name\": ");
    try output.writeJsonEscape(w, meta.institution);
    try w.writeAll(", \"front_subsidy_detail_page_url\": ");
    try output.writeJsonEscape(w, meta.page_url);
    try w.writeAll(", \"subsidy_max_limit\": ");
    if (meta.max_limit) |v| try w.print("{d}", .{v}) else try w.writeAll("null");
    try w.writeAll("},\n  \"attachments\": [");

    for (attachments, 0..) |att, i| {
        if (i > 0) try w.writeAll(",");
        try w.writeAll("\n    {\"field\": ");
        try output.writeJsonEscape(w, att.field);
        try w.writeAll(", \"name\": ");
        try output.writeJsonEscape(w, att.name);
        try w.writeAll(", \"file\": ");
        try output.writeJsonEscape(w, att.file);
        try w.print(", \"bytes\": {d}, \"sha256\": ", .{att.bytes});
        try output.writeJsonEscape(w, att.sha256_hex);
        if (att.note) |note| {
            try w.writeAll(", \"note\": ");
            try output.writeJsonEscape(w, note);
        }
        try w.writeAll("}");
    }
    try w.writeAll("\n  ]\n}\n");

    var tmp = try dir.createFile(io, "manifest.json.tmp", .{ .truncate = true });
    defer dir.deleteFile(io, "manifest.json.tmp") catch {};
    try tmp.writeStreamingAll(io, aw.written());
    tmp.close(io);
    try dir.rename("manifest.json.tmp", dir, "manifest.json", io);
}

pub fn manifestExists(io: std.Io, dir: std.Io.Dir) bool {
    const f = dir.openFile(io, "manifest.json", .{}) catch return false;
    f.close(io);
    return true;
}

// ---------------------------------------------------------------------------
// Tests

test "SAX parser reads metadata, skips unknown fields, decodes payload" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const body =
        \\{"metadata":{"x":1},"result":[{"id":"abc","title":"t","unknown":{"deep":[1,2,{"k":"v"}]},"application_guidelines":[{"name":"guide.pdf","data":"JVBERi0xLjQ="},{"name":null,"data":null}],"application_form":[{"data":"AAECAwQ=","name":"form.bin"}],"subsidy_max_limit":1000000}]}
    ;
    var r: std.Io.Reader = .fixed(body);
    var out = try parse(std.testing.io, a, &r, tmp.dir, ".");
    defer out.deinit();

    try std.testing.expect(!out.empty);
    try std.testing.expectEqualStrings("abc", out.meta.id);
    try std.testing.expectEqualStrings("t", out.meta.title);
    try std.testing.expectEqual(@as(?i64, 1000000), out.meta.max_limit);
    try std.testing.expectEqual(@as(usize, 2), out.attachments.len);
    try std.testing.expectEqualStrings("guide.pdf", out.attachments[0].file);
    try std.testing.expectEqual(@as(u64, 8), out.attachments[0].bytes);
    try std.testing.expectEqualStrings("form.bin", out.attachments[1].file);
    try std.testing.expectEqual(@as(u64, 5), out.attachments[1].bytes);

    const saved = try tmp.dir.readFileAlloc(std.testing.io, "guide.pdf", a, .limited(64));
    defer a.free(saved);
    try std.testing.expectEqualSlices(u8, "%PDF-1.4", saved);
}

test "empty result array is reported as empty" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var r: std.Io.Reader = .fixed("{\"result\":[]}");
    var out = try parse(std.testing.io, std.testing.allocator, &r, tmp.dir, ".");
    defer out.deinit();
    try std.testing.expect(out.empty);
    try std.testing.expectEqual(@as(usize, 0), out.attachments.len);
}

test "trailing garbage is rejected" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var r: std.Io.Reader = .fixed("{\"result\":[]} x");
    try std.testing.expectError(error.TrailingGarbage, parse(std.testing.io, std.testing.allocator, &r, tmp.dir, "."));
}
