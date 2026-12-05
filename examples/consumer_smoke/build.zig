const std = @import("std");

const HOSTILE_STACK_BYTES: u64 = 1024 * 1024;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const burin_dep = b.dependency("burin", .{
        .target = target,
        .optimize = optimize,
        .sluice = false,
    });
    const burin_mod = burin_dep.module("burin");

    const root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "burin", .module = burin_mod },
        },
    });

    const exe = b.addExecutable(.{
        .name = "consumer-smoke",
        .root_module = root_module,
    });
    exe.stack_size = HOSTILE_STACK_BYTES;
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    const run_step = b.step("run", "Run the hostile consumer smoke binary");
    run_step.dependOn(&run_cmd.step);

    const unit_tests = b.addTest(.{
        .root_module = root_module,
    });
    unit_tests.stack_size = HOSTILE_STACK_BYTES;
    const run_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run the hostile consumer smoke test suite");
    test_step.dependOn(&run_tests.step);
}
