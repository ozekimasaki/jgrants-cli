const std = @import("std");
const builtin = @import("builtin");

/// PDFium is vendored as a static archive (vendor/pdfium). Linking the archive
/// needs libc++ and the macOS frameworks PDFium uses; the library directory
/// contains only libpdfium.a, so `-lpdfium` always resolves to the static
/// archive (no dylib fallback).
fn linkPdfium(b: *std.Build, mod: *std.Build.Module, target: *const std.Target) void {
    mod.addLibraryPath(b.path("vendor/pdfium/lib"));
    mod.linkSystemLibrary("pdfium", .{});
    mod.link_libcpp = true;
    if (target.os.tag == .macos) {
        // With an explicit os_version_min Zig treats the build as cross-target
        // and does not add the native framework search paths itself. PDFium
        // needs the SDK stubs (the system frameworks have no linkable binary).
        if (std.zig.system.darwin.getSdk(b.allocator, b.graph.io, target)) |sdk| {
            if (std.fs.path.join(b.allocator, &.{ sdk, "System/Library/Frameworks" })) |frameworks| {
                mod.addFrameworkPath(.{ .cwd_relative = frameworks });
            } else |_| {}
        }
        mod.linkFramework("CoreFoundation", .{});
        mod.linkFramework("CoreGraphics", .{});
        mod.linkFramework("Foundation", .{});
        mod.linkFramework("AppKit", .{});
    }
}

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
    const strip = b.option(bool, "strip", "strip the installed binary") orelse false;

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = strip,
    });
    linkPdfium(b, mod, &target.result);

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

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    linkPdfium(b, test_mod, &target.result);

    const tests = b.addTest(.{
        .root_module = test_mod,
    });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
}
