//! Minimal RFC 3339 timestamp handling without a tz database.

const std = @import("std");

pub const Error = error{ InvalidTimestamp, InvalidTimezone, Overflow };

pub const utc: i32 = 0;
pub const tokyo: i32 = 9 * 3600;

/// Supported zone names. Anything else is rejected instead of guessing.
pub fn zoneOffset(name: []const u8) ?i32 {
    if (std.mem.eql(u8, name, "UTC") or std.mem.eql(u8, name, "Etc/UTC") or std.mem.eql(u8, name, "Z")) return 0;
    if (std.mem.eql(u8, name, "Asia/Tokyo") or std.mem.eql(u8, name, "JST")) return tokyo;
    if (name.len == 6 and (name[0] == '+' or name[0] == '-') and name[3] == ':') {
        const hh = std.fmt.parseInt(i32, name[1..3], 10) catch return null;
        const mm = std.fmt.parseInt(i32, name[4..6], 10) catch return null;
        if (hh > 14 or mm > 59) return null;
        const sign: i32 = if (name[0] == '-') -1 else 1;
        return sign * (hh * 3600 + mm * 60);
    }
    return null;
}

fn daysFromCivil(y_in: i64, m: u32, d: u32) i64 {
    const y: i64 = if (m <= 2) y_in - 1 else y_in;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400; // [0, 399]
    const mp: i64 = @as(i64, m) + (if (m > 2) @as(i64, -3) else 9);
    const doy = @divFloor(153 * mp + 2, 5) + @as(i64, d) - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

const Civil = struct { y: i64, m: u32, d: u32 };

fn civilFromDays(z_in: i64) Civil {
    const z = z_in + 719468;
    const era = @divFloor(z, 146097);
    const doe: i64 = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const y = yoe + era * 400;
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = mp + (if (mp < 10) @as(i64, 3) else -9);
    return .{ .y = if (m <= 2) y + 1 else y, .m = @intCast(m), .d = @intCast(d) };
}

fn parse2(s: []const u8) !u32 {
    if (s.len != 2) return error.InvalidTimestamp;
    return std.fmt.parseInt(u32, s, 10) catch error.InvalidTimestamp;
}

const DateTimePrefix = struct {
    /// Seconds since the epoch interpreted as if the wall clock were UTC.
    ts_local: i64,
    /// Offset of the first byte after the fractional seconds.
    rest: usize,
};

fn parseDateTimePrefix(s: []const u8) Error!DateTimePrefix {
    if (s.len < 20) return error.InvalidTimestamp;
    if (s[4] != '-' or s[7] != '-' or s[10] != 'T' or s[13] != ':' or s[16] != ':') return error.InvalidTimestamp;
    const y = std.fmt.parseInt(i64, s[0..4], 10) catch return error.InvalidTimestamp;
    const mo = parse2(s[5..7]) catch return error.InvalidTimestamp;
    const da = parse2(s[8..10]) catch return error.InvalidTimestamp;
    const hh = parse2(s[11..13]) catch return error.InvalidTimestamp;
    const mi = parse2(s[14..16]) catch return error.InvalidTimestamp;
    const ss = parse2(s[17..19]) catch return error.InvalidTimestamp;
    if (mo < 1 or mo > 12 or da < 1 or da > 31 or hh > 23 or mi > 59 or ss > 60) return error.InvalidTimestamp;
    var idx: usize = 19;
    if (idx < s.len and s[idx] == '.') {
        idx += 1;
        while (idx < s.len and std.ascii.isDigit(s[idx])) idx += 1;
    }
    const days = daysFromCivil(y, mo, da);
    return .{
        .ts_local = days * 86400 + @as(i64, hh) * 3600 + @as(i64, mi) * 60 + @as(i64, ss),
        .rest = idx,
    };
}

/// Parses `YYYY-MM-DDTHH:MM:SS[.sss]Z` into Unix seconds.
pub fn parseIsoUtc(s: []const u8) Error!i64 {
    const p = try parseDateTimePrefix(s);
    if (p.rest >= s.len or s[p.rest] != 'Z' or p.rest + 1 != s.len) return error.InvalidTimestamp;
    return p.ts_local;
}

/// Parses RFC 3339 `YYYY-MM-DDTHH:MM:SS[.fff](Z|±HH:MM)` into Unix seconds.
/// The list endpoint returns `...Z`, while other jGrants documents use
/// numeric offsets; ordering needs both to compare as instants.
pub fn parseRfc3339(s: []const u8) Error!i64 {
    const p = try parseDateTimePrefix(s);
    if (p.rest >= s.len) return error.InvalidTimestamp;
    const rest = s[p.rest..];
    if (std.mem.eql(u8, rest, "Z")) return p.ts_local;
    if (rest.len == 6 and (rest[0] == '+' or rest[0] == '-') and rest[3] == ':') {
        const hh = parse2(rest[1..3]) catch return error.InvalidTimestamp;
        const mm = parse2(rest[4..6]) catch return error.InvalidTimestamp;
        if (hh > 14 or mm > 59) return error.InvalidTimestamp;
        const offset: i64 = @as(i64, hh) * 3600 + @as(i64, mm) * 60;
        return if (rest[0] == '-') p.ts_local + offset else p.ts_local - offset;
    }
    return error.InvalidTimestamp;
}

/// Formats `ts` shifted by `offset_seconds` as `YYYY-MM-DDTHH:MM:SS+HH:MM`.
pub fn formatIso(alloc: std.mem.Allocator, ts: i64, offset_seconds: i32) ![]u8 {
    const local = ts + offset_seconds;
    const days = @divFloor(local, 86400);
    const secs = @mod(local, 86400);
    const c = civilFromDays(days);
    const hh: u32 = @intCast(@divFloor(secs, 3600));
    const mi: u32 = @intCast(@divFloor(@mod(secs, 3600), 60));
    const ss: u32 = @intCast(@mod(secs, 60));
    const sign: u8 = if (offset_seconds < 0) '-' else '+';
    const abs: i32 = if (offset_seconds < 0) -offset_seconds else offset_seconds;
    const oh: u32 = @intCast(@divFloor(abs, 3600));
    const om: u32 = @intCast(@divFloor(@mod(abs, 3600), 60));
    // Zig 0.17 prints a '+' for signed integers when a width is given, so all
    // fields are formatted as unsigned: the offset sign is emitted separately.
    const y: u32 = @intCast(c.y);
    return std.fmt.allocPrint(alloc, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}{c}{d:0>2}:{d:0>2}", .{ y, c.m, c.d, hh, mi, ss, sign, oh, om });
}

/// Convenience: parse an API timestamp and re-format it for display. Returns
/// null for null/empty input; errors when the timestamp is malformed.
pub fn convert(alloc: std.mem.Allocator, s: ?[]const u8, offset_seconds: i32) !?[]u8 {
    const text = s orelse return null;
    if (text.len == 0) return null;
    const ts = try parseIsoUtc(text);
    return try formatIso(alloc, ts, offset_seconds);
}

test "zone offsets" {
    try std.testing.expectEqual(@as(?i32, 32400), zoneOffset("Asia/Tokyo"));
    try std.testing.expectEqual(@as(?i32, 0), zoneOffset("UTC"));
    try std.testing.expectEqual(@as(?i32, -3600), zoneOffset("-01:00"));
    try std.testing.expectEqual(@as(?i32, null), zoneOffset("Europe/Paris"));
}

test "parse and format" {
    const a = std.testing.allocator;
    try std.testing.expectEqual(@as(i64, 0), try parseIsoUtc("1970-01-01T00:00:00Z"));
    try std.testing.expectEqual(@as(i64, 0), try parseIsoUtc("1970-01-01T00:00:00.000Z"));
    try std.testing.expectEqual(@as(i64, 1797494400), try parseIsoUtc("2026-12-17T08:00:00.000Z"));
    const jst = (try formatIso(a, 1797494400, tokyo));
    defer a.free(jst);
    try std.testing.expectEqualStrings("2026-12-17T17:00:00+09:00", jst);
    const utc_s = (try formatIso(a, 1797494400, 0));
    defer a.free(utc_s);
    try std.testing.expectEqualStrings("2026-12-17T08:00:00+00:00", utc_s);
}

test "conversion rejects garbage" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidTimestamp, convert(a, "2026-12-17 08:00:00", 0));
    try std.testing.expectError(error.InvalidTimestamp, convert(a, "2026-13-17T08:00:00Z", 0));
    try std.testing.expect((try convert(a, null, 0)) == null);
}

test "RFC 3339 offsets compare as instants" {
    try std.testing.expectEqual(@as(i64, 1797494400), try parseRfc3339("2026-12-17T08:00:00.000Z"));
    try std.testing.expectEqual(@as(i64, 1797494400), try parseRfc3339("2026-12-17T17:00:00+09:00"));
    try std.testing.expectEqual(@as(i64, 1797494400), try parseRfc3339("2026-12-17T03:00:00-05:00"));
    try std.testing.expectError(error.InvalidTimestamp, parseRfc3339("2026-12-17T08:00:00"));
    try std.testing.expectError(error.InvalidTimestamp, parseRfc3339("2026-12-17T08:00:00+0900"));
    try std.testing.expectError(error.InvalidTimestamp, parseRfc3339("2026-12-17T08:00:00+15:00"));
}
