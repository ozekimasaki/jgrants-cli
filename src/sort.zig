//! Client-side ordering for search results.
//!
//! The upstream list endpoint accepts `sort`/`order` but returns records in an
//! arbitrary order (verified against the live API), so the CLI sorts every
//! fetched record here before writing output. There is no paging: one request
//! returns every match, and the whole set is sorted.

const std = @import("std");
const output = @import("output.zig");
const timefmt = @import("timefmt.zig");

pub const Order = enum { asc, desc };

pub const Field = enum {
    id,
    title,
    name,
    institution_name,
    acceptance_start_datetime,
    acceptance_end_datetime,
    subsidy_max_limit,
    target_area_search,
    target_number_of_employees,
};

pub const field_names =
    "id, title, name, institution_name, acceptance_start_datetime, " ++
    "acceptance_end_datetime, subsidy_max_limit, target_area_search, target_number_of_employees";

pub fn fieldFromName(name: []const u8) ?Field {
    inline for (@typeInfo(Field).@"enum".field_names) |f| {
        if (std.mem.eql(u8, name, f)) return @field(Field, f);
    }
    return null;
}

pub fn orderFromName(name: []const u8) Order {
    return if (std.mem.eql(u8, name, "DESC")) .desc else .asc;
}

const Key = union(enum) {
    text: []const u8,
    number: i64,
    time: i64,
    /// Missing, empty, or unparseable; always sorts last.
    none,
};

fn textKey(v: ?[]const u8) Key {
    const s = v orelse return .none;
    if (s.len == 0) return .none;
    return .{ .text = s };
}

fn timeKey(v: ?[]const u8) Key {
    const s = v orelse return .none;
    if (s.len == 0) return .none;
    const ts = timefmt.parseRfc3339(s) catch return .none;
    return .{ .time = ts };
}

fn keyOf(field: Field, r: output.Record) Key {
    return switch (field) {
        .id => .{ .text = r.id },
        .title => textKey(r.title),
        .name => textKey(r.name),
        .institution_name => textKey(r.institution_name),
        .target_area_search => textKey(r.target_area_search),
        .target_number_of_employees => textKey(r.target_number_of_employees),
        .subsidy_max_limit => if (r.subsidy_max_limit) |v| .{ .number = v } else .none,
        .acceptance_start_datetime => timeKey(r.acceptance_start_datetime),
        .acceptance_end_datetime => timeKey(r.acceptance_end_datetime),
    };
}

fn compareKeys(a: Key, b: Key) std.math.Order {
    if (a == .none and b == .none) return .eq;
    if (a == .none) return .gt;
    if (b == .none) return .lt;
    if (a == .text and b == .text) return std.mem.order(u8, a.text, b.text);
    if (a == .time and b == .time) return std.math.order(a.time, b.time);
    if (a == .number and b == .number) return std.math.order(a.number, b.number);
    return .eq; // One field always yields one key kind; mixed kinds are unreachable.
}

const Ctx = struct {
    field: Field,
    order: Order,
};

fn lessThan(ctx: Ctx, a: output.Record, b: output.Record) bool {
    const ka = keyOf(ctx.field, a);
    const kb = keyOf(ctx.field, b);
    const a_none = ka == .none;
    const b_none = kb == .none;
    // Null/empty/unparseable values go last in both directions so a deadline
    // query never puts "unknown" first.
    if (a_none != b_none) return b_none;

    const cmp = compareKeys(ka, kb);
    if (cmp == .eq) return std.mem.lessThan(u8, a.id, b.id);
    return if (ctx.order == .asc) cmp == .lt else cmp == .gt;
}

/// Sorts `records` in place by `field` and `order`; ties break by id ascending
/// so output is deterministic regardless of upstream order.
pub fn apply(records: []output.Record, field: Field, order: Order) void {
    std.mem.sortUnstable(output.Record, records, Ctx{ .field = field, .order = order }, lessThan);
}

// ---------------------------------------------------------------------------
// Tests

fn rec(id: []const u8, end: ?[]const u8, limit: ?i64) output.Record {
    return .{ .id = id, .acceptance_end_datetime = end, .subsidy_max_limit = limit };
}

test "ascending deadline puts earliest first and nulls last" {
    var records = [_]output.Record{
        rec("c", "2027-05-31T23:59:00.000Z", 1),
        rec("a", "2026-12-28T08:00:00.000Z", null),
        rec("d", null, 2),
        rec("b", "2026-12-28T08:00:00.000Z", 3),
        rec("e", "garbage", 4),
    };
    apply(&records, .acceptance_end_datetime, .asc);
    const want = [_][]const u8{ "a", "b", "c", "d", "e" };
    for (records, want) |r, w| try std.testing.expectEqualStrings(w, r.id);
}

test "descending deadline puts latest first and still nulls last" {
    var records = [_]output.Record{
        rec("a", "2026-12-28T08:00:00.000Z", null),
        rec("c", null, 0),
        rec("b", "2027-05-31T23:59:00.000Z", 0),
    };
    apply(&records, .acceptance_end_datetime, .desc);
    const want = [_][]const u8{ "b", "a", "c" };
    for (records, want) |r, w| try std.testing.expectEqualStrings(w, r.id);
}

test "offsets are compared as instants, not strings" {
    var records = [_]output.Record{
        rec("later", "2026-12-28T17:00:00+09:00", null),
        rec("earlier", "2026-12-28T07:00:00Z", null),
    };
    apply(&records, .acceptance_end_datetime, .asc);
    try std.testing.expectEqualStrings("earlier", records[0].id);
    try std.testing.expectEqualStrings("later", records[1].id);
}

test "numeric field sorts by value and keeps zero" {
    var records = [_]output.Record{
        rec("big", null, 51900000),
        rec("none", null, null),
        rec("zero", null, 0),
    };
    apply(&records, .subsidy_max_limit, .asc);
    const want = [_][]const u8{ "zero", "big", "none" };
    for (records, want) |r, w| try std.testing.expectEqualStrings(w, r.id);
}

test "ties break by id in both directions" {
    var records = [_]output.Record{
        rec("b", "2026-12-28T08:00:00.000Z", null),
        rec("a", "2026-12-28T08:00:00.000Z", null),
    };
    apply(&records, .acceptance_end_datetime, .desc);
    try std.testing.expectEqualStrings("a", records[0].id);
    try std.testing.expectEqualStrings("b", records[1].id);
}

test "field names resolve and unknown fields are rejected" {
    try std.testing.expectEqual(Field.acceptance_end_datetime, fieldFromName("acceptance_end_datetime").?);
    try std.testing.expectEqual(Field.subsidy_max_limit, fieldFromName("subsidy_max_limit").?);
    try std.testing.expect(fieldFromName("bogus") == null);
}
