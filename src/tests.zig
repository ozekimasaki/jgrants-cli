//! Test aggregator. `zig build test` compiles this file so every module's
//! test blocks are analyzed; referencing a module from a test block alone does
//! not pull in its tests (they are collected lazily with the module).

test {
    _ = @import("main.zig");
    _ = @import("args.zig");
    _ = @import("api.zig");
    _ = @import("b64.zig");
    _ = @import("cmd.zig");
    _ = @import("detail.zig");
    _ = @import("output.zig");
    _ = @import("pdfium.zig");
    _ = @import("ratelimit.zig");
    _ = @import("sanitize.zig");
    _ = @import("sort.zig");
    _ = @import("timefmt.zig");
    _ = @import("zipx.zig");
}
