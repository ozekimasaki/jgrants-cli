const std = @import("std");
const args = @import("args.zig");
const api = @import("api.zig");
const detail = @import("detail.zig");
const output = @import("output.zig");
const ratelimit = @import("ratelimit.zig");
const sanitize = @import("sanitize.zig");
const sorting = @import("sort.zig");
const zipx = @import("zipx.zig");
const timefmt = @import("timefmt.zig");
const pdfium = @import("pdfium.zig");

pub const max_list_body: usize = 64 * 1024 * 1024;

pub const Flags = struct {
    unzip: bool = false,
    markdown: bool = false,
};

fn warn(w: *std.Io.Writer, comptime fmt: []const u8, a: anytype) void {
    w.print("jgrants: " ++ fmt ++ "\n", a) catch {};
    w.flush() catch {};
}

fn inside(base: []const u8, child: []const u8) bool {
    if (std.mem.eql(u8, base, child)) return true;
    return child.len > base.len and std.mem.startsWith(u8, child, base) and child[base.len] == '/';
}

/// Absolute path of an existing path, as a plain (non-sentinel) slice.
/// `realPathFileAlloc` allocates len+1 bytes for the sentinel, so freeing its
/// result directly would mismatch; copy and release the original correctly.
fn realPathAlloc(io: std.Io, alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    const z = try std.Io.Dir.cwd().realPathFileAlloc(io, path, alloc);
    defer alloc.free(z[0 .. z.len + 1]);
    return alloc.dupe(u8, z);
}

fn ensureDir(io: std.Io, alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, path);
    return realPathAlloc(io, alloc, path);
}

const ListState = struct {
    client: *api.Client,
    alloc: std.mem.Allocator,
    url: []const u8,
    last_body: ?[]u8 = null,

    fn setBody(self: *@This(), body: []u8) void {
        if (self.last_body) |b| self.alloc.free(b);
        self.last_body = body;
    }

    fn call(self: *@This()) anyerror!api.Verdict([]u8) {
        const b = self.client.getBody(self.alloc, self.url, max_list_body) catch |e| switch (e) {
            error.Network => return .network,
            else => return .{ .fatal = 599 },
        };
        if (b.status == 200) return .{ .ok = b.body };
        if (b.status == 429 or b.status >= 500) {
            self.alloc.free(b.body);
            return .{ .retryable = b.status };
        }
        self.setBody(b.body);
        return .{ .fatal = b.status };
    }
};

pub fn fetchListBody(
    alloc: std.mem.Allocator,
    client: *api.Client,
    pacing: *const ratelimit.Pacing,
    url: []const u8,
    errw: *std.Io.Writer,
) ![]u8 {
    var st = ListState{ .client = client, .alloc = alloc, .url = url };
    defer if (st.last_body) |b| alloc.free(b);
    return api.retrying([]u8, ListState, pacing, &st, ListState.call) catch |e| switch (e) {
        error.BadRequest => {
            if (st.last_body) |b| {
                const trimmed = std.mem.trim(u8, b, " \t\r\n");
                warn(errw, "API rejected the request (HTTP 400): {s}", .{trimmed});
            }
            return error.InvalidArgs;
        },
        error.HttpStatus => {
            if (st.last_body) |b| {
                const trimmed = std.mem.trim(u8, b, " \t\r\n");
                if (trimmed.len > 0) warn(errw, "HTTP error: {s}", .{trimmed});
            }
            return error.Network;
        },
        error.Network => return error.Network,
        else => return e,
    };
}

// ---------------------------------------------------------------------------
// search

pub fn runSearch(
    alloc: std.mem.Allocator,
    io: std.Io,
    opts: args.SearchArgs,
    client: *api.Client,
    pacing: *const ratelimit.Pacing,
    out: *std.Io.Writer,
    errw: *std.Io.Writer,
) !void {
    const url = try api.searchUrl(alloc, opts);
    defer alloc.free(url);
    const body = try fetchListBody(alloc, client, pacing, url, errw);
    defer alloc.free(body);

    var list = try api.parseList(alloc, body);
    defer list.deinit();

    // The upstream list endpoint ignores sort/order, so ordering is applied
    // here over the complete result set (the API does not page).
    sorting.apply(list.records, opts.sort_field, sorting.orderFromName(opts.order));

    if (opts.out) |path| {
        var file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
        defer file.close(io);
        var fbuf: [65536]u8 = undefined;
        var fw = file.writer(io, &fbuf);
        try output.write(alloc, &fw.interface, opts.format, list.records, opts.tz);
        try fw.interface.flush();
        warn(errw, "wrote {d} record(s) to {s}", .{ list.records.len, path });
    } else {
        try output.write(alloc, out, opts.format, list.records, opts.tz);
        try out.flush();
    }

    if (list.records.len == 0) {
        warn(errw, "no results (the API returns HTTP 200 with an empty result array)", .{});
        return error.NoResults;
    }
}

// ---------------------------------------------------------------------------
// detail acquisition (shared by get and export)

const ParseCtx = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    dir_abs: []const u8,
    outcome: ?detail.Outcome = null,

    fn handle(ctx: *anyopaque, reader: *std.Io.Reader) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.outcome = try detail.parse(self.io, self.alloc, reader, self.dir, self.dir_abs);
    }
};

fn fetchOne(
    alloc: std.mem.Allocator,
    io: std.Io,
    client: *api.Client,
    pacing: *const ratelimit.Pacing,
    id: []const u8,
    out_abs: []const u8,
    flags: Flags,
    errw: *std.Io.Writer,
) !detail.Outcome {
    const cwd = std.Io.Dir.cwd();
    const id_abs = try std.fs.path.join(alloc, &.{ out_abs, id });
    defer alloc.free(id_abs);
    var dir = try cwd.createDirPathOpen(io, id_abs, .{});
    defer dir.close(io);

    const real = try realPathAlloc(io, alloc, id_abs);
    defer alloc.free(real);
    if (!inside(out_abs, real) or std.mem.eql(u8, real, out_abs)) return error.Escape;

    const url = try api.detailUrl(alloc, id);
    defer alloc.free(url);

    var attempt: u32 = 1;
    while (true) : (attempt += 1) {
        pacing.limiter.acquire();
        var pctx = ParseCtx{ .alloc = alloc, .io = io, .dir = dir, .dir_abs = real };
        const status = api.Client.streamGet(client, url, .{ .ctx = &pctx, .handle_fn = ParseCtx.handle }) catch |e| {
            if (e == error.Network) {
                if (!pacing.policy.shouldRetry(attempt)) return error.Network;
                pacing.waitBeforeRetry(attempt, null);
                continue;
            }
            return e;
        };

        if (status == 200) {
            var outcome = pctx.outcome orelse return error.ParseFailed;
            if (outcome.empty) {
                outcome.deinit();
                return error.NoResults;
            }
            errdefer outcome.deinit();
            try postProcess(io, dir, real, &outcome, flags, errw);
            try detail.writeManifest(io, alloc, dir, .{ .id = id, .url = url }, outcome.meta, outcome.attachments);
            return outcome;
        }
        if (status == 429 or (status >= 500 and status <= 599)) {
            if (!pacing.policy.shouldRetry(attempt)) return error.HttpStatus;
            pacing.waitBeforeRetry(attempt, null);
            continue;
        }
        return if (status == 400) error.BadRequest else error.HttpStatus;
    }
}

fn readPrefix(io: std.Io, dir: std.Io.Dir, file: []const u8, out: []u8) usize {
    const f = dir.openFile(io, file, .{}) catch return 0;
    defer f.close(io);
    return f.readPositionalAll(io, out, 0) catch 0;
}

fn isZip(io: std.Io, dir: std.Io.Dir, file: []const u8) bool {
    var buf: [4]u8 = undefined;
    return readPrefix(io, dir, file, &buf) == 4 and std.mem.eql(u8, &buf, "PK\x03\x04");
}

fn isPdf(io: std.Io, dir: std.Io.Dir, file: []const u8) bool {
    var buf: [5]u8 = undefined;
    return readPrefix(io, dir, file, &buf) == 5 and std.mem.eql(u8, &buf, "%PDF-");
}

fn uniqueDirName(alloc: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, base: []const u8) ![]u8 {
    var candidate = try alloc.dupe(u8, base);
    var n: usize = 2;
    while (dir.access(io, candidate, .{})) |_| {
        alloc.free(candidate);
        candidate = try std.fmt.allocPrint(alloc, "{s}-{d}", .{ base, n });
        n += 1;
        if (n > 1000) return error.TooManyDuplicates;
    } else |_| {}
    return candidate;
}

fn markdownName(alloc: std.mem.Allocator, file: []const u8) ![]u8 {
    if (file.len > 4 and std.ascii.eqlIgnoreCase(file[file.len - 4 ..], ".pdf"))
        return std.fmt.allocPrint(alloc, "{s}.md", .{file[0 .. file.len - 4]});
    return std.fmt.allocPrint(alloc, "{s}.md", .{file});
}

/// Extract the PDF text layer with the bundled PDFium. A PDF without a text
/// layer is not an error: it gets the explicit note 本文なし（画像PDF）.
fn writeMarkdown(
    alloc: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    dir_abs: []const u8,
    att: *detail.Attachment,
    errw: *std.Io.Writer,
) !void {
    const a = alloc;
    const bytes = dir.readFileAlloc(io, att.file, a, .limited(pdfium.max_pdf_bytes)) catch |e| {
        att.note = try std.fmt.allocPrint(a, "markdown failed: {s}", .{@errorName(e)});
        warn(errw, "markdown failed for {s}: {s}", .{ att.file, @errorName(e) });
        return;
    };
    defer a.free(bytes);

    const extracted = pdfium.extract(a, bytes) catch |e| {
        att.note = try std.fmt.allocPrint(a, "markdown failed: {s}", .{@errorName(e)});
        warn(errw, "markdown failed for {s}: {s}", .{ att.file, @errorName(e) });
        return;
    };
    if (extracted) |ex| {
        defer a.free(ex.text);
        const md_name = try markdownName(a, att.file);
        const out_path = try sanitize.safeJoin(a, dir_abs, md_name);
        var f = std.Io.Dir.cwd().createFile(io, out_path, .{ .truncate = true }) catch |e| {
            att.note = try std.fmt.allocPrint(a, "markdown failed: {s}", .{@errorName(e)});
            warn(errw, "markdown failed for {s}: {s}", .{ att.file, @errorName(e) });
            return;
        };
        f.writeStreamingAll(io, ex.text) catch |e| {
            f.close(io);
            std.Io.Dir.cwd().deleteFile(io, out_path) catch {};
            att.note = try std.fmt.allocPrint(a, "markdown failed: {s}", .{@errorName(e)});
            warn(errw, "markdown failed for {s}: {s}", .{ att.file, @errorName(e) });
            return;
        };
        f.close(io);
        att.note = try std.fmt.allocPrint(a, "markdown: {s} ({d} chars, {d} pages)", .{
            md_name, ex.utf16_units, ex.pages_with_text,
        });
    } else {
        att.note = try a.dupe(u8, "本文なし（画像PDF）");
        warn(errw, "no text layer in {s} (image-only PDF); .md not written", .{att.file});
    }
}

fn postProcess(
    io: std.Io,
    dir: std.Io.Dir,
    dir_abs: []const u8,
    outcome: *detail.Outcome,
    flags: Flags,
    errw: *std.Io.Writer,
) !void {
    const a = outcome.arena.allocator();
    for (outcome.attachments) |*att| {
        if (flags.unzip and isZip(io, dir, att.file)) {
            const stem = if (att.file.len > 4 and std.ascii.endsWithIgnoreCase(att.file, ".zip"))
                att.file[0 .. att.file.len - 4]
            else
                att.file;
            const sanitized = try sanitize.sanitizeFilename(a, stem);
            const dest_name = try uniqueDirName(a, io, dir, sanitized);
            var dest = try dir.createDirPathOpen(io, dest_name, .{});
            defer dest.close(io);
            const full = try sanitize.safeJoin(a, dir_abs, att.file);
            if (zipx.extract(io, full, dest, .{})) |stats| {
                att.note = try std.fmt.allocPrint(a, "extracted {d} entries, {d} bytes into {s}/", .{ stats.entries, stats.bytes, dest_name });
            } else |e| {
                att.note = try std.fmt.allocPrint(a, "unzip failed: {s}", .{@errorName(e)});
                warn(errw, "unzip failed for {s}: {s}", .{ att.file, @errorName(e) });
            }
        }

        if (flags.markdown and isPdf(io, dir, att.file)) {
            try writeMarkdown(a, io, dir, dir_abs, att, errw);
        }
    }
}

// ---------------------------------------------------------------------------
// get

pub fn runGet(
    alloc: std.mem.Allocator,
    io: std.Io,
    opts: args.GetArgs,
    client: *api.Client,
    pacing: *const ratelimit.Pacing,
    errw: *std.Io.Writer,
) !void {
    const out_abs = try ensureDir(io, alloc, opts.out_dir);
    defer alloc.free(out_abs);

    const flags = Flags{ .unzip = opts.unzip, .markdown = opts.markdown };
    var outcome = fetchOne(alloc, io, client, pacing, opts.id, out_abs, flags, errw) catch |e| switch (e) {
        error.NoResults => {
            warn(errw, "no subsidy found for id '{s}' (HTTP 200 with an empty result array)", .{opts.id});
            return error.NoResults;
        },
        error.Network => {
            warn(errw, "network failure while fetching detail for '{s}'", .{opts.id});
            return error.Network;
        },
        error.HttpStatus, error.BadRequest => {
            warn(errw, "detail request for '{s}' failed: {s}", .{ opts.id, @errorName(e) });
            return error.Network;
        },
        else => return e,
    };
    defer outcome.deinit();

    const id_abs = try std.fs.path.join(alloc, &.{ out_abs, opts.id });
    defer alloc.free(id_abs);

    var total_bytes: u64 = 0;
    for (outcome.attachments) |att| total_bytes += att.bytes;
    warn(errw, "saved {d} attachment(s), {d} bytes to {s}", .{ outcome.attachments.len, total_bytes, id_abs });
    if (outcome.meta.title.len > 0) warn(errw, "title: {s}", .{outcome.meta.title});
}

// ---------------------------------------------------------------------------
// export

const Failure = struct {
    id: []const u8,
    message: []const u8,
};

const ExportCtx = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    client: *api.Client,
    pacing: *const ratelimit.Pacing,
    ids: []const []const u8,
    out_abs: []const u8,
    skip_existing: bool,
    flags: Flags,
    errw: *std.Io.Writer,
    next: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    fetched: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    skipped: usize = 0,
    failures: std.ArrayList(Failure) = .empty,
    mutex: std.Io.Mutex = .init,
    log_mutex: std.Io.Mutex = .init,
};

fn alreadyComplete(alloc: std.mem.Allocator, io: std.Io, out_abs: []const u8, id: []const u8) bool {
    const p = std.fs.path.join(alloc, &.{ out_abs, id }) catch return false;
    defer alloc.free(p);
    var d = std.Io.Dir.cwd().openDir(io, p, .{}) catch return false;
    defer d.close(io);
    return detail.manifestExists(io, d);
}

fn describeError(e: anyerror) []const u8 {
    return switch (e) {
        error.NoResults => "no result (empty result array)",
        error.Network => "network failure",
        error.HttpStatus => "HTTP error",
        error.BadRequest => "HTTP 400",
        error.Escape => "path escape rejected",
        error.ParseFailed => "malformed response",
        else => @errorName(e),
    };
}

fn exportWorker(ctx: *ExportCtx) void {
    while (true) {
        const i = ctx.next.fetchAdd(1, .monotonic);
        if (i >= ctx.ids.len) break;
        const id = ctx.ids[i];

        if (ctx.skip_existing and alreadyComplete(ctx.alloc, ctx.io, ctx.out_abs, id)) {
            ctx.mutex.lockUncancelable(ctx.io);
            ctx.skipped += 1;
            ctx.mutex.unlock(ctx.io);
            ctx.log_mutex.lockUncancelable(ctx.io);
            warn(ctx.errw, "[{d}/{d}] skip (resume) {s}", .{ ctx.fetched.load(.monotonic) + ctx.skipped, ctx.ids.len, id });
            ctx.log_mutex.unlock(ctx.io);
            continue;
        }

        var outcome = fetchOne(ctx.alloc, ctx.io, ctx.client, ctx.pacing, id, ctx.out_abs, ctx.flags, ctx.errw) catch |e| {
            const msg = std.fmt.allocPrint(ctx.alloc, "{s}", .{describeError(e)}) catch "error";
            ctx.mutex.lockUncancelable(ctx.io);
            ctx.failures.append(ctx.alloc, .{ .id = id, .message = msg }) catch {};
            const n = ctx.fetched.load(.monotonic) + ctx.skipped + ctx.failures.items.len;
            ctx.mutex.unlock(ctx.io);
            ctx.log_mutex.lockUncancelable(ctx.io);
            warn(ctx.errw, "[{d}/{d}] fail {s}: {s}", .{ n, ctx.ids.len, id, msg });
            ctx.log_mutex.unlock(ctx.io);
            continue;
        };
        outcome.deinit();

        const done = ctx.fetched.fetchAdd(1, .monotonic) + 1;
        ctx.mutex.lockUncancelable(ctx.io);
        const n = done + ctx.skipped;
        ctx.mutex.unlock(ctx.io);
        ctx.log_mutex.lockUncancelable(ctx.io);
        warn(ctx.errw, "[{d}/{d}] ok {s}", .{ n, ctx.ids.len, id });
        ctx.log_mutex.unlock(ctx.io);
    }
}

pub fn runExport(
    alloc: std.mem.Allocator,
    io: std.Io,
    opts: args.ExportArgs,
    client: *api.Client,
    pacing: *const ratelimit.Pacing,
    out: *std.Io.Writer,
    errw: *std.Io.Writer,
) !void {
    const started = std.Io.Timestamp.now(io, .awake).nanoseconds;
    const url = try api.searchUrl(alloc, opts.search);
    defer alloc.free(url);
    const body = try fetchListBody(alloc, client, pacing, url, errw);
    defer alloc.free(body);

    var list = try api.parseList(alloc, body);
    defer list.deinit();

    // Same client-side ordering as `search`; list.jsonl and the download order
    // follow the requested field. search.json keeps the raw response body.
    sorting.apply(list.records, opts.search.sort_field, sorting.orderFromName(opts.search.order));

    const out_abs = try ensureDir(io, alloc, opts.out_dir);
    defer alloc.free(out_abs);

    {
        const search_path = try std.fs.path.join(alloc, &.{ out_abs, "search.json" });
        defer alloc.free(search_path);
        var sf = try std.Io.Dir.cwd().createFile(io, search_path, .{ .truncate = true });
        sf.writeStreamingAll(io, body) catch |e| {
            sf.close(io);
            return e;
        };
        sf.close(io);

        const list_path = try std.fs.path.join(alloc, &.{ out_abs, "list.jsonl" });
        defer alloc.free(list_path);
        var lf = try std.Io.Dir.cwd().createFile(io, list_path, .{ .truncate = true });
        defer lf.close(io);
        var lbuf: [65536]u8 = undefined;
        var lw = lf.writer(io, &lbuf);
        try output.writeJsonl(alloc, &lw.interface, list.records, 0);
        try lw.interface.flush();
    }
    if (list.records.len == 0) {
        warn(errw, "no results (the API returns HTTP 200 with an empty result array)", .{});
        return error.NoResults;
    }

    const ids = try alloc.alloc([]const u8, list.records.len);
    defer alloc.free(ids);
    for (list.records, 0..) |rec, i| ids[i] = rec.id;

    var ctx = ExportCtx{
        .alloc = alloc,
        .io = io,
        .client = client,
        .pacing = pacing,
        .ids = ids,
        .out_abs = out_abs,
        .skip_existing = opts.skip_existing,
        .flags = .{},
        .errw = errw,
    };

    var threads: [16]std.Thread = undefined;
    const n_threads = @min(@as(usize, opts.jobs), ids.len);
    var spawned: usize = 0;
    while (spawned < n_threads) : (spawned += 1) {
        threads[spawned] = try std.Thread.spawn(.{}, exportWorker, .{&ctx});
    }
    for (threads[0..spawned]) |t| t.join();

    const elapsed_ns = std.Io.Timestamp.now(io, .awake).nanoseconds - started;
    const elapsed_ms: i128 = @divTrunc(elapsed_ns, std.time.ns_per_ms);
    const failed = ctx.failures.items.len;
    const fetched = ctx.fetched.load(.monotonic);

    try out.writeAll("{\"total\":");
    try out.print("{d}", .{ids.len});
    try out.writeAll(",\"fetched\":");
    try out.print("{d}", .{fetched});
    try out.writeAll(",\"skipped\":");
    try out.print("{d}", .{ctx.skipped});
    try out.writeAll(",\"failed\":");
    try out.print("{d}", .{failed});
    try out.writeAll(",\"elapsed_seconds\":");
    const secs_part: u64 = @intCast(@divTrunc(elapsed_ms, 1000));
    const ms_part: u64 = @intCast(@mod(elapsed_ms, 1000));
    try out.print("{d}.{d:0>3}", .{ secs_part, ms_part });
    try out.writeAll(",\"failures\":[");
    for (ctx.failures.items, 0..) |f, i| {
        if (i > 0) try out.writeAll(",");
        try out.writeAll("{\"id\":");
        try output.writeJsonEscape(out, f.id);
        try out.writeAll(",\"error\":");
        try output.writeJsonEscape(out, f.message);
        try out.writeAll("}");
    }
    try out.writeAll("]}\n");
    try out.flush();

    warn(errw, "export finished: {d} fetched, {d} skipped, {d} failed in {d} ms", .{ fetched, ctx.skipped, failed, elapsed_ms });

    if (failed > 0) return error.PartialFailure;
}

test "image-only PDF gets the explicit note and no .md" {
    const a = std.testing.allocator;
    const blank_pdf = @embedFile("testdata/blank.pdf");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var f = try tmp.dir.createFile(std.testing.io, "blank.pdf", .{ .truncate = true });
    try f.writeStreamingAll(std.testing.io, blank_pdf);
    f.close(std.testing.io);

    var att = detail.Attachment{
        .field = "application_form",
        .name = "blank.pdf",
        .file = "blank.pdf",
        .bytes = blank_pdf.len,
        .sha256_hex = "",
    };
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    try writeMarkdown(a, std.testing.io, tmp.dir, "/tmp", &att, &w);
    defer a.free(att.note.?);

    try std.testing.expectEqualStrings("本文なし（画像PDF）", att.note.?);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "blank.md", .{}));
}
