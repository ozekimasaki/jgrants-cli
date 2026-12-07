//! jGrants HTTP layer: URL construction, list parsing, and a streaming GET for
//! detail documents. Network policy (pacing/retry) is injected so the logic can
//! be unit-tested with stubs.

const std = @import("std");
const args = @import("args.zig");
const output = @import("output.zig");
const ratelimit = @import("ratelimit.zig");

pub const base_url = "https://api.jgrants-portal.go.jp/exp";

pub const Error = error{
    Network,
    HttpStatus,
    BadRequest,
    BodyTooLarge,
    UnsupportedEncoding,
};

fn isUnreserved(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~';
}

fn appendEncoded(alloc: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |c| {
        if (isUnreserved(c)) {
            try out.append(alloc, c);
        } else {
            const hex = "0123456789ABCDEF";
            try out.appendSlice(alloc, &.{ '%', hex[c >> 4], hex[c & 0x0f] });
        }
    }
}

fn appendParam(alloc: std.mem.Allocator, out: *std.ArrayList(u8), name: []const u8, value: ?[]const u8) !void {
    const v = value orelse return;
    try out.append(alloc, '&');
    try out.appendSlice(alloc, name);
    try out.append(alloc, '=');
    try appendEncoded(alloc, out, v);
}

/// The list endpoint requires `sort`/`order` and rejects anything other than
/// `acceptance_end_datetime` or `acceptance_start_datetime` with HTTP 400.
/// Ordering is applied in the CLI, so any other requested field is sent as
/// `acceptance_end_datetime` and re-sorted locally.
fn apiSortValue(sort: []const u8) []const u8 {
    if (std.mem.eql(u8, sort, "acceptance_start_datetime")) return "acceptance_start_datetime";
    return "acceptance_end_datetime";
}

pub fn searchUrl(alloc: std.mem.Allocator, p: args.SearchArgs) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, base_url ++ "/v1/public/subsidies?keyword=");
    try appendEncoded(alloc, &out, p.keyword);
    try out.appendSlice(alloc, "&sort=");
    try appendEncoded(alloc, &out, apiSortValue(p.sort));
    try out.appendSlice(alloc, "&order=");
    try appendEncoded(alloc, &out, p.order);
    try out.appendSlice(alloc, "&acceptance=");
    try out.append(alloc, if (p.acceptance == 1) '1' else '0');
    try appendParam(alloc, &out, "use_purpose", p.use_purpose);
    try appendParam(alloc, &out, "industry", p.industry);
    try appendParam(alloc, &out, "target_number_of_employees", p.employees);
    try appendParam(alloc, &out, "target_area_search", p.area);
    try appendParam(alloc, &out, "institution_name", p.institution);
    return out.toOwnedSlice(alloc);
}

pub fn detailUrl(alloc: std.mem.Allocator, id: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, base_url ++ "/v2/public/subsidies/id/{s}", .{id});
}

pub const Item = struct {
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

const Root = struct {
    metadata: struct {
        resultset: struct { count: usize = 0 } = .{},
    } = .{},
    result: []const Item = &.{},
};

pub const List = struct {
    alloc: std.mem.Allocator,
    parsed: std.json.Parsed(Root),
    records: []output.Record,

    pub fn deinit(self: *List) void {
        self.alloc.free(self.records);
        self.parsed.deinit();
    }
};

/// Largest single string/number token accepted while parsing the list. The list
/// response is up to ~2.3 MB, but attachments in detail responses are not parsed
/// here; 32 MiB keeps a hard bound without falling back to `std.json.Value`.
pub const max_value_len: usize = 32 * 1024 * 1024;

pub fn parseList(alloc: std.mem.Allocator, body: []const u8) !List {
    var parsed = try std.json.parseFromSlice(Root, alloc, body, .{
        .ignore_unknown_fields = true,
        .max_value_len = max_value_len,
    });
    errdefer parsed.deinit();
    const items = parsed.value.result;
    const records = try alloc.alloc(output.Record, items.len);
    for (items, 0..) |item, i| {
        records[i] = .{
            .id = item.id,
            .title = item.title,
            .name = item.name,
            .institution_name = item.institution_name,
            .acceptance_start_datetime = item.acceptance_start_datetime,
            .acceptance_end_datetime = item.acceptance_end_datetime,
            .subsidy_max_limit = item.subsidy_max_limit,
            .target_area_search = item.target_area_search,
            .target_number_of_employees = item.target_number_of_employees,
        };
    }
    return .{ .alloc = alloc, .parsed = parsed, .records = records };
}

pub const Client = struct {
    inner: std.http.Client,

    pub fn init(gpa: std.mem.Allocator, io: std.Io) Client {
        return .{ .inner = .{ .allocator = gpa, .io = io } };
    }

    pub fn deinit(self: *Client) void {
        self.inner.deinit();
    }

    pub const Body = struct {
        status: u16,
        body: []u8,
    };

    pub fn getBody(self: *Client, alloc: std.mem.Allocator, url: []const u8, max: usize) !Body {
        var aw: std.Io.Writer.Allocating = .init(alloc);
        errdefer aw.deinit();
        const res = self.inner.fetch(.{
            .location = .{ .url = url },
            .method = .GET,
            .response_writer = &aw.writer,
            .extra_headers = &.{
                .{ .name = "accept", .value = "application/json" },
                .{ .name = "user-agent", .value = "jgrants-cli/0.2.0" },
            },
        }) catch return error.Network;
        if (aw.written().len > max) return error.BodyTooLarge;
        return .{ .status = @intFromEnum(res.status), .body = try aw.toOwnedSlice() };
    }

    pub const Handler = struct {
        ctx: *anyopaque,
        handle_fn: *const fn (ctx: *anyopaque, reader: *std.Io.Reader) anyerror!void,

        pub fn handle(self: Handler, reader: *std.Io.Reader) !void {
            try self.handle_fn(self.ctx, reader);
        }
    };

    /// Streams a GET response body through `handler`. The body is drained even
    /// when the handler fails so the connection can be reused.
    pub fn streamGet(self: *Client, url: []const u8, handler: Handler) !u16 {
        const uri = std.Uri.parse(url) catch return error.Network;
        var req = self.inner.request(.GET, uri, .{
            .redirect_behavior = .not_allowed,
            .extra_headers = &.{
                .{ .name = "accept", .value = "application/json" },
                .{ .name = "user-agent", .value = "jgrants-cli/0.2.0" },
            },
        }) catch return error.Network;
        defer req.deinit();
        req.sendBodiless() catch return error.Network;

        var redirect_buf: [8192]u8 = undefined;
        var resp = req.receiveHead(&redirect_buf) catch return error.Network;
        const status: u16 = @intFromEnum(resp.head.status);
        var transfer: [16384]u8 = undefined;
        const reader = resp.reader(&transfer);

        var handler_err: ?anyerror = null;
        if (status == 200) {
            if (resp.head.content_encoding != .identity) {
                _ = reader.discardRemaining() catch {};
                return error.UnsupportedEncoding;
            }
            handler.handle(reader) catch |e| {
                handler_err = e;
            };
        }
        _ = reader.discardRemaining() catch {};
        if (handler_err) |e| return e;
        return status;
    }
};

pub fn Verdict(comptime T: type) type {
    return union(enum) {
        ok: T,
        retryable: u16,
        fatal: u16,
        network,
    };
}

/// Applies rate pacing around `call` and retries 429/5xx and transport errors
/// with exponential backoff.
pub fn retrying(
    comptime T: type,
    comptime State: type,
    pacing: *const ratelimit.Pacing,
    state: *State,
    call: *const fn (*State) anyerror!Verdict(T),
) !T {
    var attempt: u32 = 1;
    while (true) : (attempt += 1) {
        pacing.limiter.acquire();
        const verdict = call(state) catch |e| {
            // Unexpected errors from the caller's closure are fatal.
            return e;
        };
        switch (verdict) {
            .ok => |v| return v,
            .network => {
                if (!pacing.policy.shouldRetry(attempt)) return error.Network;
                pacing.waitBeforeRetry(attempt, null);
            },
            .retryable => |status| {
                _ = status;
                if (!pacing.policy.shouldRetry(attempt)) return error.HttpStatus;
                pacing.waitBeforeRetry(attempt, null);
            },
            .fatal => |status| {
                if (status == 400) return error.BadRequest;
                return error.HttpStatus;
            },
        }
    }
}

// ---------------------------------------------------------------------------
// Tests

test "search URL encodes and includes required params" {
    const a = std.testing.allocator;
    const url = try searchUrl(a, .{ .keyword = "事業 支援", .acceptance = 1 });
    defer a.free(url);
    try std.testing.expectEqualStrings(
        "https://api.jgrants-portal.go.jp/exp/v1/public/subsidies?keyword=%E4%BA%8B%E6%A5%AD%20%E6%94%AF%E6%8F%B4&sort=acceptance_end_datetime&order=ASC&acceptance=1",
        url,
    );
}

test "optional filters are appended" {
    const a = std.testing.allocator;
    const url = try searchUrl(a, .{ .keyword = "IT", .acceptance = 0, .area = "東京都", .institution = "A&B" });
    defer a.free(url);
    try std.testing.expect(std.mem.indexOf(u8, url, "&acceptance=0") != null);
    try std.testing.expect(std.mem.indexOf(u8, url, "&target_area_search=%E6%9D%B1%E4%BA%AC%E9%83%BD") != null);
    try std.testing.expect(std.mem.indexOf(u8, url, "&institution_name=A%26B") != null);
}

test "only API-accepted sort fields are sent; the rest map to the default" {
    const a = std.testing.allocator;
    const mapped = try searchUrl(a, .{ .keyword = "IT", .acceptance = 1, .sort = "subsidy_max_limit" });
    defer a.free(mapped);
    try std.testing.expect(std.mem.indexOf(u8, mapped, "&sort=acceptance_end_datetime&order=ASC") != null);

    const start = try searchUrl(a, .{ .keyword = "IT", .acceptance = 1, .sort = "acceptance_start_datetime", .order = "DESC" });
    defer a.free(start);
    try std.testing.expect(std.mem.indexOf(u8, start, "&sort=acceptance_start_datetime&order=DESC") != null);
}

test "list parser handles empty and populated responses" {
    const a = std.testing.allocator;
    var empty = try parseList(a, "{\"metadata\":{\"resultset\":{\"count\":0}},\"result\":[]}");
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.records.len);

    var one = try parseList(a,
        \\{"metadata":{"resultset":{"count":1}},"result":[{"id":"x","title":"t","name":null,"subsidy_max_limit":0,"acceptance_end_datetime":"2026-12-17T08:00:00.000Z","extra":"ignored"}]}
    );
    defer one.deinit();
    try std.testing.expectEqual(@as(usize, 1), one.records.len);
    try std.testing.expectEqualStrings("x", one.records[0].id);
    try std.testing.expect(one.records[0].name == null);
    try std.testing.expectEqual(@as(?i64, 0), one.records[0].subsidy_max_limit);
}

const StubState = struct {
    calls: usize = 0,
    sleeps: [16]u64 = undefined,
    sleep_len: usize = 0,
    fn call(self: *@This()) anyerror!Verdict(u32) {
        self.calls += 1;
        return switch (self.calls) {
            1 => .network,
            2 => .{ .retryable = 503 },
            3 => .{ .ok = 42 },
            else => .{ .fatal = 500 },
        };
    }
};

test "retry policy: network, 5xx, then success" {
    var fake: ratelimit.Manual = .{};
    var lim = ratelimit.Limiter.init(4, fake.clock(), std.testing.io);
    const pacing = ratelimit.Pacing{ .limiter = &lim, .policy = .{}, .clock = fake.clock() };
    var state: StubState = .{};
    const got = try retrying(u32, StubState, &pacing, &state, StubState.call);
    try std.testing.expectEqual(@as(u32, 42), got);
    try std.testing.expectEqual(@as(usize, 3), state.calls);
}

test "retry policy exhausts then returns network error" {
    var fake: ratelimit.Manual = .{};
    var lim = ratelimit.Limiter.init(4, fake.clock(), std.testing.io);
    var state = StubAlwaysFail{};
    const pacing = ratelimit.Pacing{ .limiter = &lim, .policy = .{ .max_attempts = 3 }, .clock = fake.clock() };
    try std.testing.expectError(error.Network, retrying(u32, StubAlwaysFail, &pacing, &state, StubAlwaysFail.call));
    try std.testing.expectEqual(@as(usize, 3), state.calls);
}

test "fatal 400 maps to BadRequest without retrying" {
    var fake: ratelimit.Manual = .{};
    var lim = ratelimit.Limiter.init(4, fake.clock(), std.testing.io);
    var state = Stub400{};
    const pacing = ratelimit.Pacing{ .limiter = &lim, .policy = .{}, .clock = fake.clock() };
    try std.testing.expectError(error.BadRequest, retrying(u32, Stub400, &pacing, &state, Stub400.call));
    try std.testing.expectEqual(@as(usize, 1), state.calls);
}

const StubAlwaysFail = struct {
    calls: usize = 0,
    fn call(self: *@This()) anyerror!Verdict(u32) {
        self.calls += 1;
        return .network;
    }
};

const Stub400 = struct {
    calls: usize = 0,
    fn call(self: *@This()) anyerror!Verdict(u32) {
        self.calls += 1;
        return .{ .fatal = 400 };
    }
};
