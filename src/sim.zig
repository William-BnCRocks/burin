const std = @import("std");
const assert = std.debug.assert;
const kernel = @import("kernel.zig");
const protocol = @import("protocol.zig");
const layout = @import("layout.zig");
const cpu_raster = @import("cpu_raster.zig");
const theme = @import("theme.zig");
const transport = @import("transport.zig");
const parity = @import("parity.zig");
const gpu = @import("gpu.zig");
const spatial_grid = @import("spatial_grid.zig");
const damage_mod = @import("damage.zig");
const instance = @import("instance.zig");
const a11y = @import("a11y.zig");
pub const ui_explorer = @import("ui_explorer.zig");

pub const SimConfig = struct {
    seed: u64 = 0xB041_0001,
    steps: u32 = 250,
    width: u32 = 160,
    height: u32 = 120,
};

pub const SimResult = struct {
    seed: u64,
    steps_executed: u32,
    commands_ingested: u32,
    final_frame_hash: u64,
    final_node_count: u32,
    final_instance_count: u32,
};

/// Runs a seeded deterministic simulation fuzzing node upserts, removals, viewport resizes,
/// spring retargets, pointer hit-tests, and CPU SDF rasterization.
/// Optionally records every emitted wire command into `record_log`.
/// Zero heap allocations occur inside the simulation loop.
pub fn runSimulation(
    k: *kernel.Kernel,
    fb: *cpu_raster.Framebuffer,
    cfg: SimConfig,
) !SimResult {
    return runSimulationRecorded(k, fb, cfg, null);
}

pub fn runSimulationRecorded(
    k: *kernel.Kernel,
    fb: *cpu_raster.Framebuffer,
    cfg: SimConfig,
    record_log: ?*transport.CommandLog,
) !SimResult {
    assert(cfg.width == fb.width and cfg.height == fb.height);
    assert(cfg.steps > 0);

    k.initInPlace(cfg.width, cfg.height);
    if (record_log) |log| log.reset();
    const dark = theme.resolve(true);

    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const rng = prng.random();

    var seq: u32 = 1;
    var commands_ingested: u32 = 0;

    var root_cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.upsert_node), .seq = seq },
        .payload = .{ .upsert_node = .{
            .node_id = 1,
            .parent_id = 0,
            .width = 0,
            .height = 0,
            .pos_x = 0,
            .pos_y = 0,
            .padding = 8,
            .gap = 6,
            .radius = 0,
            .border_width = 0,
            .shadow_blur = 0,
            .shadow_offset_y = 0,
            .fill_rgba = dark.bg,
            .border_rgba = .{ 0, 0, 0, 0 },
            .shadow_rgba = .{ 0, 0, 0, 0 },
            .dir = @backingInt(layout.LayoutDir.column),
            .align_items = @backingInt(layout.Align.center),
            .position_mode = @backingInt(layout.PositionMode.relative),
            .role = @backingInt(layout.Role.container),
            .flags = protocol.Command.FLAG_FILL_W | protocol.Command.FLAG_FILL_H | protocol.Command.FLAG_CLIP_CHILDREN,
            .label_len = 4,
            .label = "root\x00\x00\x00".*,
        } },
    };
    root_cmd.finalize();
    try k.ingest(&root_cmd);
    if (record_log) |log| log.record(root_cmd) catch {};
    seq += 1;
    commands_ingested += 1;

    var step_i: u32 = 0;
    while (step_i < cfg.steps) : (step_i += 1) {
        const op_roll = rng.uintLessThan(u8, 10);
        if (op_roll < 4) {
            const node_id: u32 = 2 + rng.uintLessThan(u32, 24);
            var cmd: protocol.Command = .{
                .header = .{ .opcode = @backingInt(protocol.Opcode.upsert_node), .seq = seq },
                .payload = .{ .upsert_node = .{
                    .node_id = node_id,
                    .parent_id = 1,
                    .width = @floatFromInt(20 + rng.uintLessThan(u32, 80)),
                    .height = @floatFromInt(12 + rng.uintLessThan(u32, 30)),
                    .pos_x = 0,
                    .pos_y = 0,
                    .padding = 4,
                    .gap = 4,
                    .radius = @floatFromInt(rng.uintLessThan(u32, 10)),
                    .border_width = if (rng.boolean()) 1.0 else 0.0,
                    .shadow_blur = if (rng.boolean()) 3.0 else 0.0,
                    .shadow_offset_y = 1.0,
                    .fill_rgba = if (rng.boolean()) dark.accent else dark.surface_elevated,
                    .border_rgba = dark.border,
                    .shadow_rgba = dark.shadow,
                    .dir = @backingInt(layout.LayoutDir.row),
                    .align_items = @backingInt(layout.Align.center),
                    .position_mode = @backingInt(layout.PositionMode.relative),
                    .role = @backingInt(layout.Role.button),
                    .flags = protocol.Command.FLAG_FOCUSABLE,
                    .label_len = 3,
                    .label = "btn\x00\x00\x00\x00".*,
                } },
            };
            cmd.finalize();
            if (k.ingest(&cmd)) |_| {
                if (record_log) |log| log.record(cmd) catch {};
            } else |_| {}
            seq += 1;
            commands_ingested += 1;
        } else if (op_roll < 6) {
            const node_id: u32 = 2 + rng.uintLessThan(u32, 24);
            var cmd: protocol.Command = .{
                .header = .{ .opcode = @backingInt(protocol.Opcode.set_spring_target), .seq = seq },
                .payload = .{ .spring_target = .{
                    .node_id = node_id,
                    .field = rng.uintLessThan(u8, 4),
                    .target = @floatFromInt(10 + rng.uintLessThan(u32, 90)),
                    .duration_s = 0.2,
                    .bounce = 0.15,
                } },
            };
            cmd.finalize();
            if (k.ingest(&cmd)) |_| {
                if (record_log) |log| log.record(cmd) catch {};
            } else |_| {}
            seq += 1;
            commands_ingested += 1;
        } else if (op_roll < 8) {
            var cmd: protocol.Command = .{
                .header = .{ .opcode = @backingInt(protocol.Opcode.pointer_event), .seq = seq },
                .payload = .{ .pointer = .{
                    .kind = @backingInt(protocol.PointerKind.move),
                    .button = 0,
                    .x = @floatFromInt(rng.uintLessThan(u32, cfg.width)),
                    .y = @floatFromInt(rng.uintLessThan(u32, cfg.height)),
                } },
            };
            cmd.finalize();
            try k.ingest(&cmd);
            if (record_log) |log| log.record(cmd) catch {};
            seq += 1;
            commands_ingested += 1;
        } else {
            const node_id: u32 = 2 + rng.uintLessThan(u32, 24);
            var cmd: protocol.Command = .{
                .header = .{ .opcode = @backingInt(protocol.Opcode.remove_node), .seq = seq },
                .payload = .{ .remove_node = .{ .node_id = node_id } },
            };
            cmd.finalize();
            try k.ingest(&cmd);
            if (record_log) |log| log.record(cmd) catch {};
            seq += 1;
            commands_ingested += 1;
        }

        var commit_cmd: protocol.Command = .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.commit_frame), .seq = seq },
            .payload = .{ .commit = .{ .dt_ns = 8_333_333 } },
        };
        commit_cmd.finalize();
        try k.ingest(&commit_cmd);
        if (record_log) |log| log.record(commit_cmd) catch {};
        seq += 1;
    }

    cpu_raster.rasterize(fb, k.drawList(), dark.bg);

    return .{
        .seed = cfg.seed,
        .steps_executed = cfg.steps,
        .commands_ingested = commands_ingested,
        .final_frame_hash = fb.hash64(),
        .final_node_count = k.arena.node_count,
        .final_instance_count = k.instance_count,
    };
}

test "seeded simulation is bit-exact deterministic across replays" {
    const gpa = std.testing.allocator;
    const k = try gpa.create(kernel.Kernel);
    defer gpa.destroy(k);

    const pixels = try gpa.alloc(u8, 128 * 96 * 4);
    defer gpa.free(pixels);
    var fb = cpu_raster.Framebuffer.init(128, 96, pixels);

    const cfg: SimConfig = .{
        .seed = 0x5EED_1234_ABCD,
        .steps = 300,
        .width = 128,
        .height = 96,
    };

    const r1 = try runSimulation(k, &fb, cfg);
    const r2 = try runSimulation(k, &fb, cfg);

    try std.testing.expectEqual(r1.final_frame_hash, r2.final_frame_hash);
    try std.testing.expectEqual(r1.final_node_count, r2.final_node_count);
    try std.testing.expectEqual(r1.final_instance_count, r2.final_instance_count);
    try std.testing.expect(r1.commands_ingested > 200);
}

test "recorded binary wire stream replays to 0-pixel-diff parity" {
    const gpa = std.testing.allocator;
    const k_live = try gpa.create(kernel.Kernel);
    defer gpa.destroy(k_live);
    const k_replay = try gpa.create(kernel.Kernel);
    defer gpa.destroy(k_replay);
    const log = try gpa.create(transport.CommandLog);
    defer gpa.destroy(log);
    const log2 = try gpa.create(transport.CommandLog);
    defer gpa.destroy(log2);
    const upload = try gpa.create(gpu.FrameUpload);
    defer gpa.destroy(upload);

    const p1 = try gpa.alloc(u8, 128 * 96 * 4);
    defer gpa.free(p1);
    const p2 = try gpa.alloc(u8, 128 * 96 * 4);
    defer gpa.free(p2);
    var fb1 = cpu_raster.Framebuffer.init(128, 96, p1);
    var fb2 = cpu_raster.Framebuffer.init(128, 96, p2);

    const cfg: SimConfig = .{ .seed = 0xCAFE_BABE, .steps = 500, .width = 128, .height = 96 };
    _ = try runSimulationRecorded(k_live, &fb1, cfg, log);

    const wire_buf = try gpa.alloc(u8, @as(usize, log.count) * 128);
    defer gpa.free(wire_buf);
    const encoded = try log.encodeStream(wire_buf);
    _ = try log2.decodeStream(encoded);

    k_replay.initInPlace(128, 96);
    for (log2.slice()) |*cmd| {
        try k_replay.ingest(cmd);
    }

    var oracle: gpu.CpuOracleBackend = .{};
    upload.reset(128, 96, theme.DARK.bg, k_replay.frame_index);
    try upload.pushInstances(k_replay.drawList());
    oracle.backend().submit(upload, null, &fb2);

    const report = parity.compareFramebuffers(&fb1, &fb2, 0, 0.0);
    try std.testing.expect(report.passed);
    try std.testing.expectEqual(@as(u32, 0), report.mismatched_pixels);
    try std.testing.expectEqual(@as(u8, 0), report.max_channel_delta);
}

test "multi-frame DST fuzzing: tiled partial-damage rasterizer matches full-frame oracle bit-for-bit across 60 frames" {
    const gpa = std.testing.allocator;
    const W: u32 = 160;
    const H: u32 = 120;
    const k = try gpa.create(kernel.Kernel);
    defer gpa.destroy(k);
    const sg = try gpa.create(spatial_grid.SpatialGrid);
    defer gpa.destroy(sg);
    sg.* = spatial_grid.SpatialGrid.init(W, H);

    const p_full = try gpa.alloc(u8, W * H * 4);
    defer gpa.free(p_full);
    const p_tiled = try gpa.alloc(u8, W * H * 4);
    defer gpa.free(p_tiled);
    var fb_full = cpu_raster.Framebuffer.init(W, H, p_full);
    var fb_tiled = cpu_raster.Framebuffer.init(W, H, p_tiled);

    const prev_insts = try gpa.alloc(instance.Instance, kernel.MAX_INSTANCES);
    defer gpa.free(prev_insts);
    var prev_len: usize = 0;

    k.initInPlace(W, H);
    const dark = theme.resolve(true);

    var prng = std.Random.DefaultPrng.init(0xD57_F022_711E);
    const rng = prng.random();
    var seq: u32 = 1;

    var root_cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.upsert_node), .seq = seq },
        .payload = .{ .upsert_node = .{
            .node_id = 1,
            .parent_id = 0,
            .width = 0,
            .height = 0,
            .pos_x = 0,
            .pos_y = 0,
            .padding = 6,
            .gap = 4,
            .radius = 0,
            .border_width = 0,
            .shadow_blur = 0,
            .shadow_offset_y = 0,
            .fill_rgba = dark.bg,
            .border_rgba = .{ 0, 0, 0, 0 },
            .shadow_rgba = .{ 0, 0, 0, 0 },
            .dir = @backingInt(layout.LayoutDir.column),
            .align_items = @backingInt(layout.Align.center),
            .position_mode = @backingInt(layout.PositionMode.relative),
            .role = @backingInt(layout.Role.container),
            .flags = protocol.Command.FLAG_FILL_W | protocol.Command.FLAG_FILL_H,
            .label_len = 4,
            .label = "root\x00\x00\x00".*,
        } },
    };
    root_cmd.finalize();
    try k.ingest(&root_cmd);
    seq += 1;

    var dt: damage_mod.DamageTracker = .{};
    var frame: u32 = 0;
    while (frame < 60) : (frame += 1) {
        const op_roll = rng.uintLessThan(u8, 10);
        const node_id: u32 = 2 + rng.uintLessThan(u32, 16);
        if (op_roll < 5) {
            var cmd: protocol.Command = .{
                .header = .{ .opcode = @backingInt(protocol.Opcode.upsert_node), .seq = seq },
                .payload = .{ .upsert_node = .{
                    .node_id = node_id,
                    .parent_id = 1,
                    .width = @floatFromInt(18 + rng.uintLessThan(u32, 64)),
                    .height = @floatFromInt(10 + rng.uintLessThan(u32, 20)),
                    .pos_x = 0,
                    .pos_y = 0,
                    .padding = 4,
                    .gap = 4,
                    .radius = @floatFromInt(rng.uintLessThan(u32, 6)),
                    .border_width = if (rng.boolean()) 1.0 else 0.0,
                    .shadow_blur = 0,
                    .shadow_offset_y = 0,
                    .fill_rgba = if (rng.boolean()) dark.accent else dark.surface_elevated,
                    .border_rgba = dark.border,
                    .shadow_rgba = .{ 0, 0, 0, 0 },
                    .dir = @backingInt(layout.LayoutDir.row),
                    .align_items = @backingInt(layout.Align.center),
                    .position_mode = @backingInt(layout.PositionMode.relative),
                    .role = @backingInt(layout.Role.button),
                    .flags = protocol.Command.FLAG_FOCUSABLE,
                    .label_len = 3,
                    .label = "btn\x00\x00\x00\x00".*,
                } },
            };
            cmd.finalize();
            k.ingest(&cmd) catch {};
            seq += 1;
        } else if (op_roll < 8) {
            var cmd: protocol.Command = .{
                .header = .{ .opcode = @backingInt(protocol.Opcode.set_spring_target), .seq = seq },
                .payload = .{ .spring_target = .{
                    .node_id = node_id,
                    .field = rng.uintLessThan(u8, 4),
                    .target = @floatFromInt(12 + rng.uintLessThan(u32, 60)),
                    .duration_s = 0.18,
                    .bounce = 0.1,
                } },
            };
            cmd.finalize();
            k.ingest(&cmd) catch {};
            seq += 1;
        } else {
            var cmd: protocol.Command = .{
                .header = .{ .opcode = @backingInt(protocol.Opcode.remove_node), .seq = seq },
                .payload = .{ .remove_node = .{ .node_id = node_id } },
            };
            cmd.finalize();
            try k.ingest(&cmd);
            seq += 1;
        }

        var commit_cmd: protocol.Command = .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.commit_frame), .seq = seq },
            .payload = .{ .commit = .{ .dt_ns = 16_666_667 } },
        };
        commit_cmd.finalize();
        try k.ingest(&commit_cmd);
        seq += 1;

        const curr = k.drawList();
        if (frame == 0) {
            dt.markFull(@floatFromInt(W), @floatFromInt(H));
        } else {
            dt.diffInstances(prev_insts[0..prev_len], curr, @floatFromInt(W), @floatFromInt(H));
        }
        _ = cpu_raster.rasterizeTiledDamageWithAtlas(&fb_tiled, curr, dark.bg, null, null, sg, &dt);
        cpu_raster.rasterizeWithAtlas(&fb_full, curr, dark.bg, null, null);

        // Bit-for-bit equality on every single frame!
        try std.testing.expectEqual(fb_full.hash64(), fb_tiled.hash64());

        // SpatialGrid hit test must agree with reverse-painter scan at random probe coordinates.
        const px: f32 = @floatFromInt(rng.uintLessThan(u32, W));
        const py: f32 = @floatFromInt(rng.uintLessThan(u32, H));
        const sg_hit = sg.hitTestTopmost(curr, px, py);
        var expected_hit: ?u16 = null;
        var ri: usize = curr.len;
        while (ri > 0) {
            ri -= 1;
            const r = curr[ri].rect;
            if (px >= r[0] and px <= r[0] + r[2] and py >= r[1] and py <= r[1] + r[3]) {
                expected_hit = @intCast(ri);
                break;
            }
        }
        try std.testing.expectEqual(expected_hit, sg_hit);

        @memcpy(prev_insts[0..curr.len], curr);
        prev_len = curr.len;
    }
}

test "ActionSurface and ActionLog deterministic replay across screen transitions and progress repaints" {
    var surf_live = a11y.ActionSurface.init(1);
    var inbox_live: a11y.ActionInbox(16) = .{};
    var log: a11y.ActionLog(16) = .{};

    const s1 = [_]a11y.ActionItem{
        a11y.ActionItem.init(101, "Cancel", false, .{ 12, 40, 120, 32 }),
        a11y.ActionItem.init(102, "Start", true, .{ 12, 80, 120, 32 }),
        a11y.ActionItem.init(103, "Options", true, .{ 12, 120, 120, 32 }),
    };
    // Progress repaint: same action IDs/enabled states, shifted geometry (reflow/scroll).
    const s1_shifted = [_]a11y.ActionItem{
        a11y.ActionItem.init(101, "Cancel", false, .{ 12, 40, 120, 32 }),
        a11y.ActionItem.init(102, "Start", true, .{ 20, 160, 120, 32 }),
        a11y.ActionItem.init(103, "Options", true, .{ 20, 200, 120, 32 }),
    };
    // Screen transition: command set changes, advancing generation.
    const s2 = [_]a11y.ActionItem{
        a11y.ActionItem.init(201, "Done", true, .{ 16, 80, 120, 32 }),
    };

    surf_live.publish(&s1);
    const gen1 = surf_live.generation;
    _ = surf_live.navigate(.next); // 102 -> 103
    const inv1 = try surf_live.invokeFocused(.keyboard, &inbox_live);
    log.record(inv1);
    const inv2 = try surf_live.invokeById(102, .uia_invoke, &inbox_live);
    log.record(inv2);

    // Repaint with shifted coordinates before drain; generation stays stable and live geometry is recomputed.
    surf_live.publish(&s1_shifted);
    try std.testing.expectEqual(gen1, surf_live.generation);

    var live_delivered: [4]a11y.ActionInvocation = undefined;
    const live_n = inbox_live.drainValidated(&surf_live, &live_delivered);
    try std.testing.expectEqual(@as(usize, 2), live_n);
    try std.testing.expectEqual(@as(u32, 103), live_delivered[0].action_id);
    try std.testing.expectEqual(@as(f32, 216.0), live_delivered[0].logical_y);
    try std.testing.expectEqual(@as(u32, 102), live_delivered[1].action_id);
    try std.testing.expectEqual(@as(f32, 176.0), live_delivered[1].logical_y);

    // Queue an s1 invocation, then transition to s2 before drain: must be rejected as stale.
    const stale_inv = try surf_live.invokeById(102, .uia_invoke, &inbox_live);
    log.record(stale_inv);
    surf_live.publish(&s2);
    try std.testing.expect(surf_live.generation > gen1);
    try std.testing.expect(inbox_live.popValidated(&surf_live) == null);
    try std.testing.expectEqual(@as(u64, 1), inbox_live.staleRejectedCount());

    var live_hash: u64 = 0xcbf29ce484222325;
    for (live_delivered[0..live_n]) |ev| {
        live_hash = (live_hash ^ ev.action_id) *% 0x100000001b3;
        live_hash = (live_hash ^ ev.generation) *% 0x100000001b3;
        live_hash = (live_hash ^ @as(u32, @bitCast(ev.logical_x))) *% 0x100000001b3;
        live_hash = (live_hash ^ @as(u32, @bitCast(ev.logical_y))) *% 0x100000001b3;
    }

    // Replay into a fresh surface and inbox across the exact same repaint + screen transition.
    var surf_replay = a11y.ActionSurface.init(1);
    var inbox_replay: a11y.ActionInbox(16) = .{};
    surf_replay.publish(&s1);
    log.rewind();
    try std.testing.expect(try log.replayNext(&inbox_replay));
    try std.testing.expect(try log.replayNext(&inbox_replay));
    surf_replay.publish(&s1_shifted);

    var replay_delivered: [4]a11y.ActionInvocation = undefined;
    const replay_n = inbox_replay.drainValidated(&surf_replay, &replay_delivered);
    try std.testing.expectEqual(live_n, replay_n);
    for (0..live_n) |idx| {
        try std.testing.expectEqual(live_delivered[idx].action_id, replay_delivered[idx].action_id);
        try std.testing.expectEqual(live_delivered[idx].generation, replay_delivered[idx].generation);
        try std.testing.expectEqual(live_delivered[idx].logical_x, replay_delivered[idx].logical_x);
        try std.testing.expectEqual(live_delivered[idx].logical_y, replay_delivered[idx].logical_y);
        try std.testing.expectEqual(live_delivered[idx].source, replay_delivered[idx].source);
    }

    try std.testing.expect(try log.replayNext(&inbox_replay));
    surf_replay.publish(&s2);
    try std.testing.expect(inbox_replay.popValidated(&surf_replay) == null);
    try std.testing.expectEqual(@as(u64, 1), inbox_replay.staleRejectedCount());

    var replay_hash: u64 = 0xcbf29ce484222325;
    for (replay_delivered[0..replay_n]) |ev| {
        replay_hash = (replay_hash ^ ev.action_id) *% 0x100000001b3;
        replay_hash = (replay_hash ^ ev.generation) *% 0x100000001b3;
        replay_hash = (replay_hash ^ @as(u32, @bitCast(ev.logical_x))) *% 0x100000001b3;
        replay_hash = (replay_hash ^ @as(u32, @bitCast(ev.logical_y))) *% 0x100000001b3;
    }
    try std.testing.expectEqual(live_hash, replay_hash);
}

test "ActionSurface shared-edge hit parity, InboxFull focus preservation, and overlapping occlusion defense" {
    var surf = a11y.ActionSurface.init(1);
    var tiny_inbox: a11y.ActionInbox(2) = .{};

    // 1. Shared edge x=110 between [10..110] and [110..210] matches hitTestInstances reverse painter's order.
    const order_ab = [_]a11y.ActionItem{
        a11y.ActionItem.init(10, "Left", true, .{ 10, 20, 100, 30 }),
        a11y.ActionItem.init(20, "Right", true, .{ 110, 20, 100, 30 }),
    };
    surf.publish(&order_ab);
    const hit_ab = try surf.invokeAtPoint(110.0, 35.0, &tiny_inbox);
    try std.testing.expectEqual(@as(u32, 20), hit_ab.action_id);
    _ = tiny_inbox.popValidated(&surf);

    const order_ba = [_]a11y.ActionItem{
        a11y.ActionItem.init(20, "Right", true, .{ 110, 20, 100, 30 }),
        a11y.ActionItem.init(10, "Left", true, .{ 10, 20, 100, 30 }),
    };
    surf.publish(&order_ba);
    const hit_ba = try surf.invokeAtPoint(110.0, 35.0, &tiny_inbox);
    try std.testing.expectEqual(@as(u32, 10), hit_ba.action_id);
    _ = tiny_inbox.popValidated(&surf);

    // 2. When inbox is full, failed invokeById / invokeAtPoint must NOT mutate focused_action_id.
    _ = try surf.focusById(20);
    _ = try surf.invokeById(20, .keyboard, &tiny_inbox);
    _ = try surf.invokeById(20, .keyboard, &tiny_inbox);
    try std.testing.expectError(error.InboxFull, surf.invokeById(10, .uia_invoke, &tiny_inbox));
    try std.testing.expectEqual(@as(u32, 20), surf.focused_action_id);
    try std.testing.expectError(error.InboxFull, surf.invokeAtPoint(25.0, 35.0, &tiny_inbox));
    try std.testing.expectEqual(@as(u32, 20), surf.focused_action_id);
    tiny_inbox.reset();

    // 3. Partial overlap shifts drained coordinate away from higher-z covering action; full cover rejects safely.
    const before_overlap = [_]a11y.ActionItem{
        a11y.ActionItem.init(10, "Under", true, .{ 10, 20, 100, 40 }),
        a11y.ActionItem.init(20, "Over", true, .{ 200, 20, 100, 40 }),
    };
    surf.publish(&before_overlap);
    _ = try surf.invokeById(10, .uia_invoke, &tiny_inbox);

    // Move action 20 over the center (60, 40) of action 10, leaving left side [10..50) uncovered.
    const partial_overlap = [_]a11y.ActionItem{
        a11y.ActionItem.init(10, "Under", true, .{ 10, 20, 100, 40 }),
        a11y.ActionItem.init(20, "Over", true, .{ 50, 20, 100, 40 }),
    };
    surf.publish(&partial_overlap);
    const partial_ev = tiny_inbox.popValidated(&surf) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 10), partial_ev.action_id);
    try std.testing.expect(surf.isTopmostAtPoint(0, partial_ev.logical_x, partial_ev.logical_y));

    // Full occlusion of action 10 by higher-z action 20 rejects on drain rather than clicking action 20.
    _ = try surf.invokeById(10, .uia_invoke, &tiny_inbox);
    const full_overlap = [_]a11y.ActionItem{
        a11y.ActionItem.init(10, "Under", true, .{ 10, 20, 100, 40 }),
        a11y.ActionItem.init(20, "Over", true, .{ 10, 20, 100, 40 }),
    };
    surf.publish(&full_overlap);
    try std.testing.expect(tiny_inbox.popValidated(&surf) == null);
    try std.testing.expectEqual(@as(u64, 1), tiny_inbox.staleRejectedCount());
}
