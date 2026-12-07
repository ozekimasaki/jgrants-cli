//! jgrants - command-line client for the jGrants public subsidies API.
//!
//! Exit codes:
//!   0 success
//!   1 unexpected internal error (I/O, malformed upstream JSON, ...)
//!   2 invalid arguments / API rejected the parameters
//!   3 zero results
//!   4 network failure after retries
//!   5 partial failure (export: some IDs failed)

const std = @import("std");
const args = @import("args.zig");
const api = @import("api.zig");
const cmd = @import("cmd.zig");
const ratelimit = @import("ratelimit.zig");

pub const version = "0.1.0";

pub fn main(init: std.process.Init) void {
    var out_buf: [65536]u8 = undefined;
    var err_buf: [16384]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &out_buf);
    var stderr = std.Io.File.stderr().writer(init.io, &err_buf);

    const code = run(init, &stdout.interface, &stderr.interface);
    stdout.interface.flush() catch {};
    stderr.interface.flush() catch {};
    std.process.exit(code);
}

fn run(
    init: std.process.Init,
    out: *std.Io.Writer,
    errw: *std.Io.Writer,
) u8 {
    const gpa = init.gpa;
    const io = init.io;

    const raw_argv = init.minimal.args.toSlice(init.arena.allocator()) catch {
        errw.writeAll("jgrants: cannot read command line\n") catch {};
        return 1;
    };

    const argv = gpa.alloc([]const u8, raw_argv.len) catch return 1;
    defer gpa.free(argv);
    for (raw_argv, 0..) |s, i| argv[i] = s;

    var diag: args.Diag = .{};
    const command = args.parse(if (argv.len > 0) argv[1..] else argv, &diag) catch |e| switch (e) {
        error.InvalidArguments => {
            errw.print("jgrants: {s}\n\n{s}", .{ diag.message(), args.usage_text }) catch {};
            return 2;
        },
    };

    switch (command) {
        .help => {
            out.writeAll(args.usage_text) catch return 1;
            return 0;
        },
        .version => {
            out.print("jgrants {s}\n", .{version}) catch return 1;
            return 0;
        },
        .search => |opts| {
            const clock = ratelimit.Clock.system(io);
            var limiter = ratelimit.Limiter.init(3, clock, io);
            const pacing = ratelimit.Pacing{ .limiter = &limiter, .policy = .{}, .clock = clock };
            var client = api.Client.init(gpa, io);
            defer client.deinit();
            cmd.runSearch(gpa, io, opts, &client, &pacing, out, errw) catch |e| return exitFor(e, errw);
            return 0;
        },
        .get => |opts| {
            const clock = ratelimit.Clock.system(io);
            var limiter = ratelimit.Limiter.init(3, clock, io);
            const pacing = ratelimit.Pacing{ .limiter = &limiter, .policy = .{}, .clock = clock };
            var client = api.Client.init(gpa, io);
            defer client.deinit();
            cmd.runGet(gpa, io, opts, &client, &pacing, errw) catch |e| return exitFor(e, errw);
            return 0;
        },
        .@"export" => |opts| {
            const clock = ratelimit.Clock.system(io);
            var limiter = ratelimit.Limiter.init(opts.rate, clock, io);
            const pacing = ratelimit.Pacing{ .limiter = &limiter, .policy = .{}, .clock = clock };
            var client = api.Client.init(gpa, io);
            defer client.deinit();
            cmd.runExport(gpa, io, opts, &client, &pacing, out, errw) catch |e| return exitFor(e, errw);
            return 0;
        },
    }
}

fn exitFor(e: anyerror, errw: *std.Io.Writer) u8 {
    switch (e) {
        error.NoResults => return 3,
        error.InvalidArgs => return 2,
        error.Network => return 4,
        error.PartialFailure => return 5,
        error.BadRequest => {
            errw.writeAll("jgrants: the API rejected the request (HTTP 400)\n") catch {};
            return 2;
        },
        else => {
            errw.print("jgrants: unexpected error: {s}\n", .{@errorName(e)}) catch {};
            return 1;
        },
    }
}

test "exit code mapping" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try std.testing.expectEqual(@as(u8, 3), exitFor(error.NoResults, &w));
    try std.testing.expectEqual(@as(u8, 4), exitFor(error.Network, &w));
    try std.testing.expectEqual(@as(u8, 5), exitFor(error.PartialFailure, &w));
    try std.testing.expectEqual(@as(u8, 2), exitFor(error.InvalidArgs, &w));
    try std.testing.expectEqual(@as(u8, 1), exitFor(error.OutOfMemory, &w));
}
