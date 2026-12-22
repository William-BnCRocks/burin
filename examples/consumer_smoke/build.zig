const std = @import("std");
const burin = @import("burin");

pub fn build(b: *std.Build) void {
    const app = burin.addApp(b, .{
        .name = "consumer-smoke",
        .root_source_file = b.path("src/main.zig"),
        .wasm_source_file = b.path("src/wasm_smoke.zig"),
        .stack_size = 1024 * 1024,
        .fmt_paths = &.{ b.path("build.zig"), b.path("src/main.zig"), b.path("src/wasm_smoke.zig") },
    });

    app.root_module.addImport("burin_mesh", app.burin_dep.module("burin_mesh"));

    const header_smoke_mod = b.createModule(.{
        .target = app.target,
        .optimize = app.optimize,
        .link_libc = true,
        .pic = true,
    });
    burin.addHeaders(header_smoke_mod, app.burin_dep);
    header_smoke_mod.addCSourceFile(.{
        .file = b.path("src/c_header_smoke.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", "-pedantic" },
    });
    const header_smoke_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "consumer-smoke-headers",
        .root_module = header_smoke_mod,
    });
    burin.installHeaders(header_smoke_lib, app.burin_dep);
    const install_header_smoke = b.addInstallArtifact(header_smoke_lib, .{});

    if (app.test_step) |ts| ts.dependOn(&install_header_smoke.step);
    if (app.audit_step) |as| as.dependOn(&install_header_smoke.step);
}
