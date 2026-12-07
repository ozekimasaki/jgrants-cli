const std = @import("std");

pub const max_name_bytes: usize = 120;

/// Turn an attachment name supplied by the API into a single path component.
/// Path separators, NUL/control characters and ':' become '_'. Empty or
/// dot-only results fall back to "attachment".
pub fn sanitizeFilename(alloc: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    for (raw) |c| {
        const b: u8 = switch (c) {
            0...0x1f, 0x7f => '_',
            '/', '\\', ':' => '_',
            else => c,
        };
        try out.append(alloc, b);
    }

    var name = std.mem.trim(u8, out.items, " ");
    while (name.len > 0 and name[name.len - 1] == '.') name = name[0 .. name.len - 1];

    var result: []const u8 = name;
    if (result.len == 0 or std.mem.eql(u8, result, ".") or std.mem.eql(u8, result, "..")) {
        result = "attachment";
    }

    if (result.len > max_name_bytes) {
        var end: usize = max_name_bytes;
        while (end > 0 and !std.unicode.utf8ValidateSlice(result[0..end])) end -= 1;
        if (end == 0) end = max_name_bytes;
        result = result[0..end];
    }

    return alloc.dupe(u8, result);
}

pub const JoinError = error{ Escape, InvalidName };

/// Join `rel` under the already-canonical absolute directory `base_abs` and
/// reject anything that would resolve outside it.
pub fn safeJoin(alloc: std.mem.Allocator, base_abs: []const u8, rel: []const u8) (JoinError || std.mem.Allocator.Error)![]u8 {
    if (rel.len == 0) return error.InvalidName;
    if (std.fs.path.isAbsolute(rel)) return error.Escape;
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |comp| {
        if (std.mem.eql(u8, comp, "..") or std.mem.eql(u8, comp, ".")) return error.Escape;
        if (std.mem.indexOfScalar(u8, comp, 0) != null) return error.InvalidName;
    }
    const joined = try std.fs.path.join(alloc, &.{ base_abs, rel });
    errdefer alloc.free(joined);
    if (joined.len <= base_abs.len or !std.mem.startsWith(u8, joined, base_abs)) {
        return error.Escape;
    }
    if (joined[base_abs.len] != '/') return error.Escape;
    return joined;
}

/// API identifiers are opaque but only ever alphanumeric in practice. Keep the
/// gate narrow so an ID can never be used as a path fragment.
pub fn isValidId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    }
    return true;
}

/// Make `name` unique against earlier names in the same directory, preserving
/// a trailing extension when one exists.
pub fn uniqueName(alloc: std.mem.Allocator, taken: []const []const u8, name: []const u8) ![]u8 {
    if (!contains(taken, name)) return alloc.dupe(u8, name);
    const dot = std.mem.lastIndexOfScalar(u8, name, '.');
    const stem = if (dot) |d| name[0..d] else name;
    const ext = if (dot) |d| name[d..] else "";
    var n: usize = 2;
    while (n < 10_000) : (n += 1) {
        const candidate = try std.fmt.allocPrint(alloc, "{s}-{d}{s}", .{ stem, n, ext });
        if (!contains(taken, candidate)) return candidate;
        alloc.free(candidate);
    }
    return error.InvalidName;
}

fn contains(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |item| if (std.mem.eql(u8, item, needle)) return true;
    return false;
}

test "sanitize path traversal and separators" {
    const a = std.testing.allocator;
    const cases = [_]struct { in: []const u8, want: []const u8 }{
        .{ .in = "../evil.pdf", .want = ".._evil.pdf" },
        .{ .in = "/etc/passwd", .want = "_etc_passwd" },
        .{ .in = "a\x00b.pdf", .want = "a_b.pdf" },
        .{ .in = "a\\b.pdf", .want = "a_b.pdf" },
        .{ .in = "..", .want = "attachment" },
        .{ .in = ".", .want = "attachment" },
        .{ .in = "", .want = "attachment" },
        .{ .in = "  . hidden ", .want = ". hidden" },
        .{ .in = "令和8年度_要項.pdf", .want = "令和8年度_要項.pdf" },
        .{ .in = ".hidden.pdf", .want = ".hidden.pdf" },
    };
    for (cases) |c| {
        const got = try sanitizeFilename(a, c.in);
        defer a.free(got);
        try std.testing.expectEqualStrings(c.want, got);
    }
}

test "sanitize truncates on utf8 boundary" {
    const a = std.testing.allocator;
    var buf: [120 * 3]u8 = undefined;
    var i: usize = 0;
    while (i < 120) : (i += 1) {
        const s = "あ";
        @memcpy(buf[i * 3 .. i * 3 + 3], s);
    }
    const got = try sanitizeFilename(a, buf[0..360]);
    defer a.free(got);
    try std.testing.expect(got.len <= max_name_bytes);
    try std.testing.expect(std.unicode.utf8ValidateSlice(got));
    try std.testing.expectEqual(@as(usize, 0), got.len % 3);
}

test "safeJoin rejects escapes" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.Escape, safeJoin(a, "/tmp/base", "../x"));
    try std.testing.expectError(error.Escape, safeJoin(a, "/tmp/base", "/abs"));
    try std.testing.expectError(error.Escape, safeJoin(a, "/tmp/base", "a/../b"));
    const ok = try safeJoin(a, "/tmp/base", "a/b.txt");
    defer a.free(ok);
    try std.testing.expectEqualStrings("/tmp/base/a/b.txt", ok);
}

test "uniqueName adds numeric suffix" {
    const a = std.testing.allocator;
    const taken = [_][]const u8{ "a.pdf", "a-2.pdf" };
    const got = try uniqueName(a, &taken, "a.pdf");
    defer a.free(got);
    try std.testing.expectEqualStrings("a-3.pdf", got);
    const got2 = try uniqueName(a, &taken, "b.pdf");
    defer a.free(got2);
    try std.testing.expectEqualStrings("b.pdf", got2);
}

test "isValidId" {
    try std.testing.expect(isValidId("a0WJ200000CDX1KMAX"));
    try std.testing.expect(!isValidId(""));
    try std.testing.expect(!isValidId("../x"));
    try std.testing.expect(!isValidId("a b"));
    try std.testing.expect(!isValidId("a/b"));
}
