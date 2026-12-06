const std = @import("std");
const burin = @import("burin");

pub fn build(b: *std.Build) void {
    _ = burin.addApp(b, .{
        .name = "consumer-smoke",
        .root_source_file = b.path("src/main.zig"),
        .wasm_source_file = b.path("src/wasm_smoke.zig"),
        .stack_size = 1024 * 1024,
        .fmt_paths = &.{ b.path("build.zig"), b.path("src/main.zig"), b.path("src/wasm_smoke.zig") },
    });
}
