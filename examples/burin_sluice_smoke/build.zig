const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const burin_dep = b.dependency("burin", .{
        .target = target,
        .optimize = optimize,
        .sluice = true,
    });
    const sluice_dep = b.dependency("sluice", .{
        .target = target,
        .optimize = optimize,
        .profile = .core,
    });

    const root_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "burin", .module = burin_dep.module("burin") },
            .{ .name = "core_io", .module = sluice_dep.module("core_io") },
            .{ .name = "realtime", .module = sluice_dep.module("realtime") },
        },
    });

    const exe = b.addExecutable(.{
        .name = "burin-sluice-smoke",
        .root_module = root_mod,
    });
    exe.stack_size = 1024 * 1024;
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    const run_step = b.step("run", "Run Burin + Sluice downstream interop smoke binary");
    run_step.dependOn(&run_cmd.step);

    const unit_tests = b.addTest(.{
        .root_module = root_mod,
    });
    const run_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run Burin + Sluice downstream interop smoke tests");
    test_step.dependOn(&run_tests.step);
}
