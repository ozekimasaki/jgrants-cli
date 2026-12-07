const std = @import("std");
const builtin = @import("builtin");

pub fn build(b: *std.Build) void {
    // Zig 0.17.1 links natively against the macOS 27 SDK. (0.15.2 could not:
    // the SDK's libSystem stub omitted arm64-macos, so the build runner failed
    // to link. The explicit 15.0 minimum is kept so binaries stay runnable on
    // macOS 15+.)
    const default_target: std.Target.Query = if (builtin.os.tag == .macos)
        .{ .os_version_min = .{ .semver = .{ .major = 15, .minor = 0, .patch = 0 } } }
    else
        .{};

    const target = b.standardTargetOptions(.{ .default_target = default_target });
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const exe = b.addExecutable(.{
        .name = "jgrants",
        .root_module = mod,
    });
    b.installArtifact(exe);

    const run_step = b.step("run", "Run jgrants");
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.addPassthruArgs();
    run_cmd.step.dependOn(b.getInstallStep());
    run_step.dependOn(&run_cmd.step);

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
}
