//! Streaming Base64 (RFC 4648, standard alphabet, padded) decoder.
//!
//! Attachment payloads in the jGrants detail API can be ~12 MB of Base64. The
//! HTTP body is fed to this decoder in arbitrary chunks so the decoded bytes
//! never have to be held in memory as a whole.

const std = @import("std");

pub const Error = error{ InvalidBase64, InvalidPadding };

fn valueOf(c: u8) ?u6 {
    return switch (c) {
        'A'...'Z' => @intCast(c - 'A'),
        'a'...'z' => @intCast(c - 'a' + 26),
        '0'...'9' => @intCast(c - '0' + 52),
        '+' => 62,
        '/' => 63,
        else => null,
    };
}

pub const Decoder = struct {
    carry: [4]u8 = undefined,
    carry_len: usize = 0,
    pad: usize = 0,
    total: u64 = 0,
    out: *std.Io.Writer,

    pub fn init(out: *std.Io.Writer) Decoder {
        return .{ .out = out };
    }

    pub fn feed(self: *Decoder, input: []const u8) (Error || std.Io.Writer.Error)!void {
        for (input) |c| {
            if (self.pad > 0 and c != '=') return error.InvalidPadding;
            self.carry[self.carry_len] = c;
            self.carry_len += 1;
            if (self.carry_len == 4) {
                try self.flushQuad();
            }
        }
    }

    fn flushQuad(self: *Decoder) (Error || std.Io.Writer.Error)!void {
        var vals: [4]u6 = undefined;
        var pads: usize = 0;
        for (self.carry, 0..) |c, i| {
            if (c == '=') {
                if (i < 2) return error.InvalidPadding;
                pads += 1;
                vals[i] = 0;
            } else {
                if (pads > 0) return error.InvalidPadding;
                vals[i] = valueOf(c) orelse return error.InvalidBase64;
            }
        }
        if (pads == 3) return error.InvalidPadding;
        self.pad += pads;
        if (self.pad > 2) return error.InvalidPadding;

        var bytes: [3]u8 = undefined;
        bytes[0] = (@as(u8, vals[0]) << 2) | (@as(u8, vals[1]) >> 4);
        bytes[1] = (@as(u8, vals[1]) << 4) | (@as(u8, vals[2]) >> 2);
        bytes[2] = (@as(u8, vals[2]) << 6) | @as(u8, vals[3]);
        const n: usize = 3 - pads;
        try self.out.writeAll(bytes[0..n]);
        self.total += n;
        self.carry_len = 0;
    }

    pub fn finish(self: *Decoder) Error!void {
        if (self.carry_len == 0) return;
        return error.InvalidBase64;
    }
};

pub fn decodeAlloc(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    var dec = Decoder.init(&aw.writer);
    try dec.feed(text);
    try dec.finish();
    return aw.toOwnedSlice();
}

fn expectDecode(text: []const u8, want: []const u8, chunk: usize) !void {
    const a = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    var dec = Decoder.init(&aw.writer);
    var i: usize = 0;
    while (i < text.len) : (i += chunk) {
        const end = @min(i + chunk, text.len);
        try dec.feed(text[i..end]);
    }
    try dec.finish();
    try std.testing.expectEqualStrings(want, aw.written());
}

test "rfc4648 vectors at every chunk size" {
    const cases = [_]struct { in: []const u8, out: []const u8 }{
        .{ .in = "", .out = "" },
        .{ .in = "Zg==", .out = "f" },
        .{ .in = "Zm8=", .out = "fo" },
        .{ .in = "Zm9v", .out = "foo" },
        .{ .in = "Zm9vYg==", .out = "foob" },
        .{ .in = "Zm9vYmE=", .out = "fooba" },
        .{ .in = "Zm9vYmFy", .out = "foobar" },
    };
    for (cases) |c| {
        var chunk: usize = 1;
        while (chunk <= 8) : (chunk += 1) {
            try expectDecode(c.in, c.out, chunk);
        }
    }
}

test "keeps binary payload intact" {
    const a = std.testing.allocator;
    var raw: [512]u8 = undefined;
    for (&raw, 0..) |*b, i| b.* = @truncate(i * 31 + 7);
    const enc = try a.alloc(u8, std.base64.standard.Encoder.calcSize(raw.len));
    defer a.free(enc);
    _ = std.base64.standard.Encoder.encode(enc, &raw);

    var chunk: usize = 1;
    while (chunk <= 97) : (chunk += 7) {
        var aw: std.Io.Writer.Allocating = .init(a);
        defer aw.deinit();
        var dec = Decoder.init(&aw.writer);
        var i: usize = 0;
        while (i < enc.len) : (i += chunk) {
            try dec.feed(enc[i..@min(i + chunk, enc.len)]);
        }
        try dec.finish();
        try std.testing.expectEqualSlices(u8, &raw, aw.written());
    }
}

test "rejects invalid input" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "Zg=", "Z===", "=Zg=", "Zm9v$mFy", "Zg==Zg==" }) |bad| {
        var aw: std.Io.Writer.Allocating = .init(a);
        defer aw.deinit();
        var dec = Decoder.init(&aw.writer);
        var failed = false;
        dec.feed(bad) catch {
            failed = true;
        };
        if (!failed) {
            dec.finish() catch {
                failed = true;
            };
        }
        try std.testing.expect(failed);
    }
}
