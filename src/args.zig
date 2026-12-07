//! Command-line parsing and validation. No I/O happens here, which keeps the
//! whole surface unit-testable.

const std = @import("std");
const output = @import("output.zig");
const sorting = @import("sort.zig");
const timefmt = @import("timefmt.zig");

pub const Diag = struct {
    buf: [1024]u8 = undefined,
    len: usize = 0,

    pub fn set(self: *Diag, comptime fmt: []const u8, args: anytype) void {
        self.len = 0;
        const s = std.fmt.bufPrint(&self.buf, fmt, args) catch {
            const fallback = "invalid arguments";
            @memcpy(self.buf[0..fallback.len], fallback);
            self.len = fallback.len;
            return;
        };
        self.len = s.len;
    }

    pub fn message(self: *const Diag) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const SearchArgs = struct {
    keyword: []const u8,
    acceptance: u1,
    sort: []const u8 = "acceptance_end_datetime",
    sort_field: sorting.Field = .acceptance_end_datetime,
    order: []const u8 = "ASC",
    use_purpose: ?[]const u8 = null,
    industry: ?[]const u8 = null,
    employees: ?[]const u8 = null,
    area: ?[]const u8 = null,
    institution: ?[]const u8 = null,
    format: output.Format = .json,
    out: ?[]const u8 = null,
    tz: i32 = 0,
    tz_name: []const u8 = "UTC",
};

pub const GetArgs = struct {
    id: []const u8,
    out_dir: []const u8,
    unzip: bool = false,
    markdown: bool = false,
    tz: i32 = 0,
    tz_name: []const u8 = "UTC",
};

pub const ExportArgs = struct {
    search: SearchArgs,
    out_dir: []const u8,
    jobs: u8 = 4,
    rate: u32 = 3,
    skip_existing: bool = false,
};

pub const Command = union(enum) {
    search: SearchArgs,
    get: GetArgs,
    @"export": ExportArgs,
    help,
    version,
};

pub const ParseError = error{InvalidArguments};

pub const usage_text =
    \\jgrants - jGrants (JST 補助金ポータル) CLI
    \\
    \\USAGE:
    \\  jgrants search --keyword <kw> --acceptance <0|1> [options]
    \\  jgrants get <id> --out-dir <dir> [options]
    \\  jgrants export --keyword <kw> --acceptance <0|1> --out-dir <dir> [options]
    \\  jgrants --help | --version
    \\
    \\COMMON OPTIONS:
    \\  --tz <zone>            Display timezone: Asia/Tokyo, UTC, or +HH:MM (default UTC)
    \\
    \\SEARCH:
    \\  -k, --keyword <kw>     2..255 characters (required)
    \\  --acceptance <0|1>     0 = closed, 1 = accepting (required by the API)
    \\  --sort <field>         sort after fetch (default acceptance_end_datetime)
    \\  --order <ASC|DESC>     sort direction (default ASC); null values sort last
    \\                         fields: id title name institution_name
    \\                         acceptance_start_datetime acceptance_end_datetime
    \\                         subsidy_max_limit target_area_search
    \\                         target_number_of_employees
    \\  --use-purpose <v>      use_purpose filter
    \\  --industry <v>         industry filter
    \\  --employees <v>        target_number_of_employees filter
    \\  --area <v>             target_area_search filter
    \\  --institution-name <v> institution_name filter
    \\  -f, --format <fmt>     json | jsonl | csv | table (default json)
    \\  -o, --out <file>       write output to file instead of stdout
    \\
    \\GET:
    \\  --out-dir <dir>        destination directory (required)
    \\  --unzip                extract .zip attachments (size-capped)
    \\  --markdown             extract PDF text to .md (bundled PDFium)
    \\
    \\EXPORT:
    \\  --out-dir <dir>        destination directory (required)
    \\  -j, --jobs <n>         parallel detail fetches, 1..16 (default 4)
    \\  --rate <n>             requests per second, 2..4 (default 3)
    \\  --resume               skip IDs that already have a complete manifest.json
    \\
    \\EXIT CODES:
    \\  0 success, 2 invalid arguments, 3 zero results, 4 network failure, 5 partial failure
    \\
;

fn startsWithDash(s: []const u8) bool {
    return s.len > 0 and s[0] == '-';
}

fn parseUnsigned(comptime T: type, s: []const u8) ?T {
    return std.fmt.parseInt(T, s, 10) catch null;
}

fn codepointLen(s: []const u8) ?usize {
    var view = std.unicode.Utf8View.init(s) catch return null;
    var it = view.iterator();
    var n: usize = 0;
    while (it.nextCodepoint()) |_| n += 1;
    return n;
}

fn validateKeyword(kw: []const u8, diag: *Diag) ParseError!void {
    const trimmed = std.mem.trim(u8, kw, " \t\r\n");
    const n = codepointLen(trimmed) orelse {
        diag.set("--keyword is not valid UTF-8", .{});
        return error.InvalidArguments;
    };
    if (n < 2) {
        diag.set("--keyword must be at least 2 characters (got {d}); the API rejects 1-character keywords with HTTP 400", .{n});
        return error.InvalidArguments;
    }
    if (n > 255) {
        diag.set("--keyword must be at most 255 characters (got {d})", .{n});
        return error.InvalidArguments;
    }
}

fn parseFormat(s: []const u8, diag: *Diag) ParseError!output.Format {
    if (std.mem.eql(u8, s, "json")) return .json;
    if (std.mem.eql(u8, s, "jsonl")) return .jsonl;
    if (std.mem.eql(u8, s, "csv")) return .csv;
    if (std.mem.eql(u8, s, "table")) return .table;
    diag.set("unknown --format '{s}' (expected json, jsonl, csv or table)", .{s});
    return error.InvalidArguments;
}

fn parseTz(name: []const u8, diag: *Diag) ParseError!i32 {
    if (timefmt.zoneOffset(name)) |off| return off;
    diag.set("unsupported --tz '{s}' (supported: Asia/Tokyo, UTC, Etc/UTC, JST, +HH:MM)", .{name});
    return error.InvalidArguments;
}

const Flag = struct {
    name: []const u8,
    inline_value: ?[]const u8,
};

const Cursor = struct {
    argv: []const []const u8,
    i: usize,
    diag: *Diag,

    fn next(self: *Cursor) ?[]const u8 {
        if (self.i >= self.argv.len) return null;
        const v = self.argv[self.i];
        self.i += 1;
        return v;
    }

    fn value(self: *Cursor, flag: []const u8, inline_val: ?[]const u8) ParseError![]const u8 {
        if (inline_val) |v| return v;
        const v = self.next() orelse {
            self.diag.set("option '{s}' requires a value", .{flag});
            return error.InvalidArguments;
        };
        return v;
    }
};

fn splitFlag(token: []const u8) Flag {
    if (std.mem.indexOfScalar(u8, token, '=')) |eq| {
        if (eq > 2) return .{ .name = token[0..eq], .inline_value = token[eq + 1 ..] };
    }
    return .{ .name = token, .inline_value = null };
}

pub fn parse(argv: []const []const u8, diag: *Diag) ParseError!Command {
    if (argv.len == 0) return .help;
    const cmd = argv[0];
    if (std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h") or std.mem.eql(u8, cmd, "help")) return .help;
    if (std.mem.eql(u8, cmd, "--version") or std.mem.eql(u8, cmd, "version")) return .version;

    if (std.mem.eql(u8, cmd, "search")) return try parseSearch(argv[1..], diag);
    if (std.mem.eql(u8, cmd, "get")) return try parseGet(argv[1..], diag);
    if (std.mem.eql(u8, cmd, "export")) return try parseExport(argv[1..], diag);

    diag.set("unknown command '{s}' (expected search, get or export)", .{cmd});
    return error.InvalidArguments;
}

const RawSearch = struct {
    keyword: ?[]const u8 = null,
    acceptance: ?u1 = null,
    sort: ?[]const u8 = null,
    order: ?[]const u8 = null,
    use_purpose: ?[]const u8 = null,
    industry: ?[]const u8 = null,
    employees: ?[]const u8 = null,
    area: ?[]const u8 = null,
    institution: ?[]const u8 = null,
    format: ?output.Format = null,
    out: ?[]const u8 = null,
    tz: ?i32 = null,
    tz_name: ?[]const u8 = null,
};

const SearchStop = enum { continue_parsing, help };

fn parseCommonSearchFlag(raw: *RawSearch, f: Flag, cur: *Cursor, allow_out: bool) ParseError!SearchStop {
    if (std.mem.eql(u8, f.name, "--keyword") or std.mem.eql(u8, f.name, "-k")) {
        raw.keyword = try cur.value(f.name, f.inline_value);
    } else if (std.mem.eql(u8, f.name, "--acceptance")) {
        const v = try cur.value(f.name, f.inline_value);
        if (std.mem.eql(u8, v, "0")) {
            raw.acceptance = 0;
        } else if (std.mem.eql(u8, v, "1")) {
            raw.acceptance = 1;
        } else {
            cur.diag.set("--acceptance must be 0 or 1 (got '{s}')", .{v});
            return error.InvalidArguments;
        }
    } else if (std.mem.eql(u8, f.name, "--sort")) {
        raw.sort = try cur.value(f.name, f.inline_value);
    } else if (std.mem.eql(u8, f.name, "--order")) {
        raw.order = try cur.value(f.name, f.inline_value);
    } else if (std.mem.eql(u8, f.name, "--use-purpose")) {
        raw.use_purpose = try cur.value(f.name, f.inline_value);
    } else if (std.mem.eql(u8, f.name, "--industry")) {
        raw.industry = try cur.value(f.name, f.inline_value);
    } else if (std.mem.eql(u8, f.name, "--employees")) {
        raw.employees = try cur.value(f.name, f.inline_value);
    } else if (std.mem.eql(u8, f.name, "--area")) {
        raw.area = try cur.value(f.name, f.inline_value);
    } else if (std.mem.eql(u8, f.name, "--institution-name")) {
        raw.institution = try cur.value(f.name, f.inline_value);
    } else if (std.mem.eql(u8, f.name, "--format") or std.mem.eql(u8, f.name, "-f")) {
        raw.format = try parseFormat(try cur.value(f.name, f.inline_value), cur.diag);
    } else if (allow_out and (std.mem.eql(u8, f.name, "--out") or std.mem.eql(u8, f.name, "-o"))) {
        raw.out = try cur.value(f.name, f.inline_value);
    } else if (std.mem.eql(u8, f.name, "--tz")) {
        const v = try cur.value(f.name, f.inline_value);
        raw.tz = try parseTz(v, cur.diag);
        raw.tz_name = v;
    } else if (std.mem.eql(u8, f.name, "--help") or std.mem.eql(u8, f.name, "-h")) {
        return .help;
    } else {
        cur.diag.set("unknown option '{s}'", .{f.name});
        return error.InvalidArguments;
    }
    return .continue_parsing;
}

fn finishSearch(raw: RawSearch, diag: *Diag) ParseError!SearchArgs {
    const keyword = raw.keyword orelse {
        diag.set("--keyword is required", .{});
        return error.InvalidArguments;
    };
    try validateKeyword(keyword, diag);
    const acceptance = raw.acceptance orelse {
        diag.set("--acceptance 0|1 is required (the API returns 400 without it)", .{});
        return error.InvalidArguments;
    };

    var order: []const u8 = "ASC";
    if (raw.order) |o| {
        if (std.ascii.eqlIgnoreCase(o, "asc")) {
            order = "ASC";
        } else if (std.ascii.eqlIgnoreCase(o, "desc")) {
            order = "DESC";
        } else {
            diag.set("--order must be ASC or DESC (got '{s}')", .{o});
            return error.InvalidArguments;
        }
    }

    var sort: []const u8 = "acceptance_end_datetime";
    var sort_field: sorting.Field = .acceptance_end_datetime;
    if (raw.sort) |s| {
        if (s.len == 0 or s.len > 64) {
            diag.set("--sort must be 1..64 bytes", .{});
            return error.InvalidArguments;
        }
        sort_field = sorting.fieldFromName(s) orelse {
            diag.set("unsupported --sort '{s}' (sorting happens in the CLI; supported: {s})", .{ s, sorting.field_names });
            return error.InvalidArguments;
        };
        sort = s;
    }

    return .{
        .keyword = keyword,
        .acceptance = acceptance,
        .sort = sort,
        .sort_field = sort_field,
        .order = order,
        .use_purpose = raw.use_purpose,
        .industry = raw.industry,
        .employees = raw.employees,
        .area = raw.area,
        .institution = raw.institution,
        .format = raw.format orelse .json,
        .out = raw.out,
        .tz = raw.tz orelse 0,
        .tz_name = raw.tz_name orelse "UTC",
    };
}

fn parseSearch(args: []const []const u8, diag: *Diag) ParseError!Command {
    var raw: RawSearch = .{};
    var cur = Cursor{ .argv = args, .i = 0, .diag = diag };
    while (cur.next()) |token| {
        if (!startsWithDash(token)) {
            diag.set("unexpected argument '{s}'", .{token});
            return error.InvalidArguments;
        }
        const f = splitFlag(token);
        if (try parseCommonSearchFlag(&raw, f, &cur, true) == .help) return .help;
    }
    return .{ .search = try finishSearch(raw, diag) };
}

fn parseGet(args: []const []const u8, diag: *Diag) ParseError!Command {
    var id: ?[]const u8 = null;
    var out_dir: ?[]const u8 = null;
    var unzip = false;
    var markdown = false;
    var tz: i32 = 0;
    var cur = Cursor{ .argv = args, .i = 0, .diag = diag };
    while (cur.next()) |token| {
        if (!startsWithDash(token)) {
            if (id != null) {
                diag.set("unexpected argument '{s}'", .{token});
                return error.InvalidArguments;
            }
            id = token;
            continue;
        }
        const f = splitFlag(token);
        if (std.mem.eql(u8, f.name, "--out-dir")) {
            out_dir = try cur.value(f.name, f.inline_value);
        } else if (std.mem.eql(u8, f.name, "--unzip")) {
            unzip = true;
        } else if (std.mem.eql(u8, f.name, "--markdown")) {
            markdown = true;
        } else if (std.mem.eql(u8, f.name, "--tz")) {
            const v = try cur.value(f.name, f.inline_value);
            tz = try parseTz(v, diag);
        } else if (std.mem.eql(u8, f.name, "--help") or std.mem.eql(u8, f.name, "-h")) {
            return .help;
        } else {
            diag.set("unknown option '{s}'", .{f.name});
            return error.InvalidArguments;
        }
    }
    const got_id = id orelse {
        diag.set("missing <id>", .{});
        return error.InvalidArguments;
    };
    if (!@import("sanitize.zig").isValidId(got_id)) {
        diag.set("invalid id '{s}' (expected 1..64 of [A-Za-z0-9_-])", .{got_id});
        return error.InvalidArguments;
    }
    const dir = out_dir orelse {
        diag.set("--out-dir is required", .{});
        return error.InvalidArguments;
    };
    return .{ .get = .{ .id = got_id, .out_dir = dir, .unzip = unzip, .markdown = markdown, .tz = tz, .tz_name = if (tz == 0) "UTC" else "Asia/Tokyo" } };
}

fn parseExport(args: []const []const u8, diag: *Diag) ParseError!Command {
    var raw: RawSearch = .{};
    var out_dir: ?[]const u8 = null;
    var jobs: u8 = 4;
    var rate: u32 = 3;
    var skip_existing = false;
    var cur = Cursor{ .argv = args, .i = 0, .diag = diag };
    while (cur.next()) |token| {
        if (!startsWithDash(token)) {
            diag.set("unexpected argument '{s}'", .{token});
            return error.InvalidArguments;
        }
        const f = splitFlag(token);
        if (std.mem.eql(u8, f.name, "--out-dir")) {
            out_dir = try cur.value(f.name, f.inline_value);
        } else if (std.mem.eql(u8, f.name, "--jobs") or std.mem.eql(u8, f.name, "-j")) {
            const v = try cur.value(f.name, f.inline_value);
            jobs = parseUnsigned(u8, v) orelse {
                diag.set("--jobs must be an integer", .{});
                return error.InvalidArguments;
            };
            if (jobs < 1 or jobs > 16) {
                diag.set("--jobs must be 1..16 (got {d})", .{jobs});
                return error.InvalidArguments;
            }
        } else if (std.mem.eql(u8, f.name, "--rate")) {
            const v = try cur.value(f.name, f.inline_value);
            rate = parseUnsigned(u32, v) orelse {
                diag.set("--rate must be an integer", .{});
                return error.InvalidArguments;
            };
            if (rate < 2 or rate > 4) {
                diag.set("--rate must be 2..4 requests/second (got {d})", .{rate});
                return error.InvalidArguments;
            }
        } else if (std.mem.eql(u8, f.name, "--resume")) {
            skip_existing = true;
        } else if (std.mem.eql(u8, f.name, "--out") or std.mem.eql(u8, f.name, "-o")) {
            diag.set("--out is not valid for export; use --out-dir", .{});
            return error.InvalidArguments;
        } else {
            if (try parseCommonSearchFlag(&raw, f, &cur, false) == .help) return .help;
        }
    }
    const dir = out_dir orelse {
        diag.set("--out-dir is required", .{});
        return error.InvalidArguments;
    };
    return .{ .@"export" = .{
        .search = try finishSearch(raw, diag),
        .out_dir = dir,
        .jobs = jobs,
        .rate = rate,
        .skip_existing = skip_existing,
    } };
}

fn expectDiag(args: []const []const u8, needle: []const u8) !void {
    var diag: Diag = .{};
    const r = parse(args, &diag);
    try std.testing.expectError(error.InvalidArguments, r);
    try std.testing.expect(std.mem.indexOf(u8, diag.message(), needle) != null);
}

test "requires keyword and acceptance" {
    try expectDiag(&.{"search"}, "--keyword is required");
    try expectDiag(&.{ "search", "--keyword", "IT" }, "--acceptance");
    try expectDiag(&.{ "search", "--keyword", "x", "--acceptance", "1" }, "at least 2 characters");
    try expectDiag(&.{ "search", "--keyword", "   ", "--acceptance", "1" }, "at least 2 characters");
    try expectDiag(&.{ "search", "--keyword", "IT", "--acceptance", "2" }, "0 or 1");
    try expectDiag(&.{ "search", "--keyword", "IT", "--acceptance", "1", "--format", "yaml" }, "unknown --format");
    try expectDiag(&.{ "search", "--keyword", "IT", "--acceptance", "1", "--tz", "Europe/Paris" }, "unsupported --tz");
    try expectDiag(&.{ "search", "--keyword", "IT", "--acceptance", "1", "--bogus" }, "unknown option");
}

test "valid search parses with defaults" {
    var diag: Diag = .{};
    const c = try parse(&.{ "search", "--keyword", "事業", "--acceptance=1", "--tz", "Asia/Tokyo", "--format", "csv" }, &diag);
    switch (c) {
        .search => |s| {
            try std.testing.expectEqualStrings("事業", s.keyword);
            try std.testing.expectEqual(@as(u1, 1), s.acceptance);
            try std.testing.expectEqualStrings("acceptance_end_datetime", s.sort);
            try std.testing.expectEqual(sorting.Field.acceptance_end_datetime, s.sort_field);
            try std.testing.expectEqualStrings("ASC", s.order);
            try std.testing.expectEqual(output.Format.csv, s.format);
            try std.testing.expectEqual(@as(i32, 32400), s.tz);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "sort field is validated against supported names" {
    try expectDiag(&.{ "search", "--keyword", "IT", "--acceptance", "1", "--sort", "bogus" }, "unsupported --sort");
    try expectDiag(&.{ "search", "--keyword", "IT", "--acceptance", "1", "--sort", "" }, "1..64 bytes");
    var diag: Diag = .{};
    const c = try parse(&.{ "search", "-k", "IT", "--acceptance", "1", "--sort", "subsidy_max_limit", "--order", "desc" }, &diag);
    switch (c) {
        .search => |s| {
            try std.testing.expectEqual(sorting.Field.subsidy_max_limit, s.sort_field);
            try std.testing.expectEqualStrings("DESC", s.order);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "order normalization" {
    var diag: Diag = .{};
    const c = try parse(&.{ "search", "-k", "IT", "--acceptance", "0", "--order", "desc" }, &diag);
    switch (c) {
        .search => |s| try std.testing.expectEqualStrings("DESC", s.order),
        else => return error.TestUnexpectedResult,
    }
}

test "search rejects 256 codepoints" {
    const a = std.testing.allocator;
    const kw = try a.alloc(u8, 256 * 3);
    defer a.free(kw);
    var i: usize = 0;
    while (i < 256) : (i += 1) @memcpy(kw[i * 3 .. i * 3 + 3], "あ");
    try expectDiag(&.{ "search", "--keyword", kw, "--acceptance", "1" }, "at most 255");
}

test "get validation" {
    try expectDiag(&.{ "get", "abc" }, "--out-dir is required");
    try expectDiag(&.{ "get", "--out-dir", "/tmp/x" }, "missing <id>");
    try expectDiag(&.{ "get", "../etc", "--out-dir", "/tmp/x" }, "invalid id");
    var diag: Diag = .{};
    const c = try parse(&.{ "get", "a0WJ200000CDX1KMAX", "--out-dir", "/tmp/out", "--unzip", "--markdown" }, &diag);
    switch (c) {
        .get => |g| {
            try std.testing.expect(g.unzip);
            try std.testing.expect(g.markdown);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "export validation" {
    try expectDiag(&.{ "export", "--keyword", "IT", "--acceptance", "1" }, "--out-dir is required");
    try expectDiag(&.{ "export", "--keyword", "IT", "--acceptance", "1", "--out-dir", "/tmp/o", "--jobs", "0" }, "1..16");
    try expectDiag(&.{ "export", "--keyword", "IT", "--acceptance", "1", "--out-dir", "/tmp/o", "--rate", "9" }, "2..4");
    try expectDiag(&.{ "export", "--keyword", "IT", "--acceptance", "1", "--out-dir", "/tmp/o", "--out", "x" }, "not valid for export");
    var diag: Diag = .{};
    const c = try parse(&.{ "export", "-k", "事業", "--acceptance", "1", "--out-dir", "/tmp/o", "--jobs", "8", "--rate", "4", "--resume" }, &diag);
    switch (c) {
        .@"export" => |e| {
            try std.testing.expectEqual(@as(u8, 8), e.jobs);
            try std.testing.expectEqual(@as(u32, 4), e.rate);
            try std.testing.expect(e.skip_existing);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "help and version" {
    var diag: Diag = .{};
    switch (try parse(&.{"--help"}, &diag)) {
        .help => {},
        else => return error.TestUnexpectedResult,
    }
    switch (try parse(&.{"--version"}, &diag)) {
        .version => {},
        else => return error.TestUnexpectedResult,
    }
    switch (try parse(&.{ "search", "-h" }, &diag)) {
        .help => {},
        else => return error.TestUnexpectedResult,
    }
}

test "unknown command" {
    try expectDiag(&.{"fetch"}, "unknown command");
}
