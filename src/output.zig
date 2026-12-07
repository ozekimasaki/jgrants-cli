//! Formats a normalized search result set as json / jsonl / csv / table.

const std = @import("std");
const timefmt = @import("timefmt.zig");

pub const Format = enum { json, jsonl, csv, table };

pub const Record = struct {
    id: []const u8 = "",
    title: ?[]const u8 = null,
    name: ?[]const u8 = null,
    institution_name: ?[]const u8 = null,
    acceptance_start_datetime: ?[]const u8 = null,
    acceptance_end_datetime: ?[]const u8 = null,
    subsidy_max_limit: ?i64 = null,
    target_area_search: ?[]const u8 = null,
    target_number_of_employees: ?[]const u8 = null,
};

pub const Error = timefmt.Error || error{OutOfMemory};

fn optOrEmpty(v: ?[]const u8) []const u8 {
    return v orelse "";
}

pub fn writeJsonEscape(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0...8 => try w.print("\\u{x:0>4}", .{c}),
            11...12 => try w.print("\\u{x:0>4}", .{c}),
            14...0x1f => try w.print("\\u{x:0>4}", .{c}),
            else => try w.writeByte(c),
        }
    }
    try w.writeByte('"');
}

fn writeJsonStringField(w: *std.Io.Writer, name: []const u8, v: ?[]const u8) !void {
    try writeJsonEscape(w, name);
    try w.writeByte(':');
    if (v) |text| {
        try writeJsonEscape(w, text);
    } else {
        try w.writeAll("null");
    }
}

fn writeRecordJson(
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    r: Record,
    tz: i32,
) (Error || std.Io.Writer.Error)!void {
    try w.writeByte('{');
    try writeJsonStringField(w, "id", r.id);
    try w.writeAll(",");
    try writeJsonStringField(w, "title", r.title);
    try w.writeAll(",");
    try writeJsonStringField(w, "name", r.name);
    try w.writeAll(",");
    try writeJsonStringField(w, "institution_name", r.institution_name);
    try w.writeAll(",");

    const start = try timefmt.convert(alloc, r.acceptance_start_datetime, tz);
    defer if (start) |s| alloc.free(s);
    try w.writeAll("\"acceptance_start_datetime\":");
    if (start) |s| try writeJsonEscape(w, s) else try w.writeAll("null");
    try w.writeAll(",");

    const end = try timefmt.convert(alloc, r.acceptance_end_datetime, tz);
    defer if (end) |s| alloc.free(s);
    try w.writeAll("\"acceptance_end_datetime\":");
    if (end) |s| try writeJsonEscape(w, s) else try w.writeAll("null");
    try w.writeAll(",");

    try w.writeAll("\"subsidy_max_limit\":");
    if (r.subsidy_max_limit) |v| try w.print("{d}", .{v}) else try w.writeAll("null");
    try w.writeAll(",");
    try writeJsonStringField(w, "target_area_search", r.target_area_search);
    try w.writeAll(",");
    try writeJsonStringField(w, "target_number_of_employees", r.target_number_of_employees);
    try w.writeByte('}');
}

pub fn writeJson(
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    records: []const Record,
    tz: i32,
) (Error || std.Io.Writer.Error)!void {
    try w.writeAll("[\n");
    for (records, 0..) |r, i| {
        try writeRecordJson(alloc, w, r, tz);
        if (i + 1 < records.len) try w.writeByte(',');
        try w.writeByte('\n');
    }
    try w.writeAll("]\n");
}

pub fn writeJsonl(
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    records: []const Record,
    tz: i32,
) (Error || std.Io.Writer.Error)!void {
    for (records) |r| {
        try writeRecordJson(alloc, w, r, tz);
        try w.writeByte('\n');
    }
}

fn writeCsvField(w: *std.Io.Writer, s: []const u8) !void {
    const needs_quotes = std.mem.indexOfAny(u8, s, ",\"\n\r") != null or (s.len > 0 and (s[0] == ' ' or s[s.len - 1] == ' '));
    if (!needs_quotes) {
        try w.writeAll(s);
        return;
    }
    try w.writeByte('"');
    for (s) |c| {
        if (c == '"') try w.writeAll("\"\"") else try w.writeByte(c);
    }
    try w.writeByte('"');
}

pub fn writeCsv(
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    records: []const Record,
    tz: i32,
) (Error || std.Io.Writer.Error)!void {
    try w.writeAll("id,title,name,institution_name,acceptance_start_datetime,acceptance_end_datetime,subsidy_max_limit,target_area_search,target_number_of_employees\n");
    for (records) |r| {
        const start = try timefmt.convert(alloc, r.acceptance_start_datetime, tz);
        defer if (start) |s| alloc.free(s);
        const end = try timefmt.convert(alloc, r.acceptance_end_datetime, tz);
        defer if (end) |s| alloc.free(s);
        const limit = if (r.subsidy_max_limit) |v| try std.fmt.allocPrint(alloc, "{d}", .{v}) else null;
        defer if (limit) |s| alloc.free(s);

        try writeCsvField(w, r.id);
        try w.writeByte(',');
        try writeCsvField(w, optOrEmpty(r.title));
        try w.writeByte(',');
        try writeCsvField(w, optOrEmpty(r.name));
        try w.writeByte(',');
        try writeCsvField(w, optOrEmpty(r.institution_name));
        try w.writeByte(',');
        try writeCsvField(w, optOrEmpty(start));
        try w.writeByte(',');
        try writeCsvField(w, optOrEmpty(end));
        try w.writeByte(',');
        try writeCsvField(w, optOrEmpty(limit));
        try w.writeByte(',');
        try writeCsvField(w, optOrEmpty(r.target_area_search));
        try w.writeByte(',');
        try writeCsvField(w, optOrEmpty(r.target_number_of_employees));
        try w.writeByte('\n');
    }
}

/// Display width, treating East Asian wide/fullwidth code points as 2 columns.
pub fn displayWidth(s: []const u8) usize {
    var width: usize = 0;
    var view = std.unicode.Utf8View.initUnchecked(s);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        width += if (isWide(cp)) 2 else 1;
    }
    return width;
}

fn isWide(cp: u21) bool {
    return (cp >= 0x1100 and cp <= 0x115F) or
        (cp >= 0x2E80 and cp <= 0x303E) or
        (cp >= 0x3041 and cp <= 0x33FF) or
        (cp >= 0x3400 and cp <= 0x4DBF) or
        (cp >= 0x4E00 and cp <= 0x9FFF) or
        (cp >= 0xA000 and cp <= 0xA4CF) or
        (cp >= 0xAC00 and cp <= 0xD7A3) or
        (cp >= 0xF900 and cp <= 0xFAFF) or
        (cp >= 0xFE30 and cp <= 0xFE4F) or
        (cp >= 0xFF00 and cp <= 0xFF60) or
        (cp >= 0xFFE0 and cp <= 0xFFE6) or
        (cp >= 0x1F300 and cp <= 0x1F64F) or
        (cp >= 0x1F900 and cp <= 0x1F9FF) or
        (cp >= 0x20000 and cp <= 0x3FFFD);
}

fn truncateDisplay(s: []const u8, max: usize) []const u8 {
    var width: usize = 0;
    var view = std.unicode.Utf8View.initUnchecked(s);
    var it = view.iterator();
    var end: usize = 0;
    while (it.nextCodepointSlice()) |slice| {
        const w: usize = if (isWide(std.unicode.utf8Decode(slice[0..]) catch 0)) 2 else 1;
        if (width + w > max) break;
        width += w;
        end += slice.len;
    }
    return s[0..end];
}

fn padCell(w: *std.Io.Writer, s: []const u8, width: usize) !void {
    const text = truncateDisplay(s, width);
    try w.writeAll(text);
    const used = displayWidth(text);
    var i = used;
    while (i < width) : (i += 1) try w.writeByte(' ');
}

pub fn writeTable(
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    records: []const Record,
    tz: i32,
) (Error || std.Io.Writer.Error)!void {
    const w_id: usize = 22;
    const w_end: usize = 25;
    const w_max: usize = 12;
    const w_area: usize = 14;
    const w_title: usize = 56;

    try padCell(w, "ID", w_id);
    try w.writeByte(' ');
    try padCell(w, "ACCEPTANCE_END", w_end);
    try w.writeByte(' ');
    try padCell(w, "MAX", w_max);
    try w.writeByte(' ');
    try padCell(w, "AREA", w_area);
    try w.writeByte(' ');
    try padCell(w, "TITLE", w_title);
    try w.writeByte('\n');

    for (records) |r| {
        const end = try timefmt.convert(alloc, r.acceptance_end_datetime, tz);
        defer if (end) |s| alloc.free(s);
        const limit = if (r.subsidy_max_limit) |v| try std.fmt.allocPrint(alloc, "{d}", .{v}) else @as([]const u8, "");
        defer if (r.subsidy_max_limit != null) alloc.free(limit);

        try padCell(w, r.id, w_id);
        try w.writeByte(' ');
        try padCell(w, optOrEmpty(end), w_end);
        try w.writeByte(' ');
        try padCell(w, limit, w_max);
        try w.writeByte(' ');
        try padCell(w, optOrEmpty(r.target_area_search), w_area);
        try w.writeByte(' ');
        try padCell(w, optOrEmpty(r.title), w_title);
        try w.writeByte('\n');
    }
}

pub fn write(
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    format: Format,
    records: []const Record,
    tz: i32,
) (Error || std.Io.Writer.Error)!void {
    switch (format) {
        .json => try writeJson(alloc, w, records, tz),
        .jsonl => try writeJsonl(alloc, w, records, tz),
        .csv => try writeCsv(alloc, w, records, tz),
        .table => try writeTable(alloc, w, records, tz),
    }
}

fn render(alloc: std.mem.Allocator, format: Format, records: []const Record, tz: i32) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    try write(alloc, &aw.writer, format, records, tz);
    return aw.toOwnedSlice();
}

test "jsonl escapes quotes and control chars" {
    const a = std.testing.allocator;
    const recs = [_]Record{
        .{ .id = "abc", .title = "a\"b\nc\\d", .subsidy_max_limit = 100, .acceptance_end_datetime = "2026-12-17T08:00:00.000Z" },
    };
    const got = try render(a, .jsonl, &recs, timefmt.tokyo);
    defer a.free(got);
    try std.testing.expect(std.mem.indexOf(u8, got, "\"title\":\"a\\\"b\\nc\\\\d\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "\"acceptance_end_datetime\":\"2026-12-17T17:00:00+09:00\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "\"subsidy_max_limit\":100") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "\"name\":null") != null);
}

test "csv quotes fields and always emits header" {
    const a = std.testing.allocator;
    const recs = [_]Record{
        .{ .id = "id1", .title = "a,b", .name = "say \"hi\"", .target_area_search = "東京都" },
    };
    const got = try render(a, .csv, &recs, 0);
    defer a.free(got);
    var lines = std.mem.splitScalar(u8, got, '\n');
    const first = lines.first();
    try std.testing.expect(std.mem.startsWith(u8, first, "id,title,name,"));
    var second = lines.next().?;
    if (second.len == 0) second = lines.next().?;
    try std.testing.expect(std.mem.startsWith(u8, second, "id1,\"a,b\",\"say \"\"hi\"\"\","));
}

test "table aligns wide characters and truncates" {
    const a = std.testing.allocator;
    const title_arr = comptime blk: {
        var s: [40 * 3]u8 = undefined;
        for (0..40) |i| @memcpy(s[i * 3 ..][0..3], "あ");
        break :blk s;
    };
    const title: []const u8 = &title_arr;
    const recs = [_]Record{
        .{ .id = "abc", .title = title, .acceptance_end_datetime = "2026-12-17T08:00:00.000Z", .subsidy_max_limit = 0, .target_area_search = "東京都" },
    };
    const got = try render(a, .table, &recs, timefmt.tokyo);
    defer a.free(got);
    var lines = std.mem.splitScalar(u8, got, '\n');
    const header = lines.next().?;
    try std.testing.expect(std.mem.startsWith(u8, header, "ID"));
    const row = lines.next().?;
    try std.testing.expect(std.mem.startsWith(u8, row, "abc"));
    try std.testing.expect(displayWidth(row) <= 22 + 1 + 25 + 1 + 12 + 1 + 14 + 1 + 56 + 4);
}

test "empty result shapes" {
    const a = std.testing.allocator;
    const empty = [_]Record{};
    const json = try render(a, .json, &empty, 0);
    defer a.free(json);
    try std.testing.expectEqualStrings("[\n]\n", json);
    const csv = try render(a, .csv, &empty, 0);
    defer a.free(csv);
    try std.testing.expect(std.mem.indexOf(u8, csv, "\n") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, csv, "\n"));
}
