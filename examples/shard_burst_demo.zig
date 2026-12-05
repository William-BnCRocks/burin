const std = @import("std");
const burin = @import("burin");

pub fn main() !void {
    const gpa = std.heap.page_allocator;
    const width: u32 = 320;
    const height: u32 = 240;

    const pixels = try gpa.alloc(u8, @as(usize, width) * @as(usize, height) * 4);
    defer gpa.free(pixels);
    var fb = burin.cpu_raster.Framebuffer.init(width, height, pixels);

    var burst: burin.shatter.ShatterBurst = .{};
    const count = burst.spawnRect(
        112.0,
        72.0,
        96.0,
        96.0,
        5,
        5,
        160.0,
        120.0,
        0x54A7_7E21_0001_2026,
        .{ 0.92, 0.42, 0.24, 0.96 },
        .{ 1.0, 0.88, 0.72, 0.85 },
        1.0,
    );
    if (count != 50) return error.UnexpectedShardCount;

    var insts: [128]burin.instance.Instance = @splat(.{});
    const bg: [4]f32 = .{ 0.06, 0.07, 0.09, 1.0 };

    // Capture mid-burst frame (t = 180 ms) and verify bit-identical deterministic replay.
    var frame: u32 = 0;
    while (frame < 11) : (frame += 1) {
        if (!burst.step(16_666_666)) return error.BurstEndedEarly;
    }

    insts[0] = .{
        .rect = .{ 16.0, 16.0, 288.0, 208.0 },
        .radii = .{ 14.0, 14.0, 14.0, 14.0 },
        .fill_rgba = .{ 0.10, 0.11, 0.14, 1.0 },
        .border_rgba = .{ 0.24, 0.27, 0.34, 0.9 },
        .border_width = 1.0,
        .z_order = 0,
    };
    const emitted = burst.emitInstances(insts[1..], 1);
    if (emitted != 50) return error.UnexpectedEmittedCount;

    burin.cpu_raster.rasterizeWithAtlas(&fb, insts[0 .. 1 + emitted], bg, null, null);
    const hash_a = fb.hash64();

    // Replay from scratch with the same seed and assert bit-identical framebuffer hash.
    var replay: burin.shatter.ShatterBurst = .{};
    _ = replay.spawnRect(
        112.0,
        72.0,
        96.0,
        96.0,
        5,
        5,
        160.0,
        120.0,
        0x54A7_7E21_0001_2026,
        .{ 0.92, 0.42, 0.24, 0.96 },
        .{ 1.0, 0.88, 0.72, 0.85 },
        1.0,
    );
    frame = 0;
    while (frame < 11) : (frame += 1) {
        _ = replay.step(16_666_666);
    }
    const emitted_b = replay.emitInstances(insts[1..], 1);
    if (emitted_b != emitted) return error.ReplayMismatch;

    burin.cpu_raster.rasterizeWithAtlas(&fb, insts[0 .. 1 + emitted_b], bg, null, null);
    const hash_b = fb.hash64();
    if (hash_a != hash_b) return error.NonDeterministicReplay;

    // Advance until all shards finish cleanly.
    var settle: u32 = 0;
    while (settle < 90) : (settle += 1) {
        _ = burst.step(16_666_666);
    }
    if (burst.activeCount() != 0) return error.ShardsDidNotSettle;

    std.debug.print("[shard-burst-demo] PASS shards={d} replay_hash=0x{x:0>16}\n", .{ emitted, hash_a });
}
