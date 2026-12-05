//! Glass & Tactile Scroll Physics Verification Demo
//!
//! Exercises asymptotic rubber-band overscroll resistance, velocity-preserving release
//! bounce-back, and closed-form resting-position snap-point projection through
//! `burin.scroll.ScrollTable`, renders a glass-header card feed via `burin.cpu_raster`,
//! and verifies deterministic replay hash parity across runs.

const std = @import("std");
const burin = @import("burin");

const VIEW_W: u32 = 160;
const VIEW_H: u32 = 120;
const CARD_STEP: f32 = 40.0;
const CARD_COUNT: u32 = 10;

fn renderFrameHash(offset_y: f32, pixels: []u8, scratch: []u8) !u64 {
    var insts: [64]burin.instance.Instance = undefined;
    var count: usize = 0;

    // Dark obsidian backdrop.
    insts[count] = .{
        .rect = .{ 0, 0, @floatFromInt(VIEW_W), @floatFromInt(VIEW_H) },
        .fill_rgba = .{ 0.04, 0.05, 0.08, 1.0 },
        .kind = @backingInt(burin.instance.Kind.rect),
        .z_order = @intCast(count),
    };
    count += 1;

    // Scrollable card stack offset by `offset_y`.
    var i: u32 = 0;
    while (i < CARD_COUNT) : (i += 1) {
        const card_y = 26.0 + @as(f32, @floatFromInt(i)) * CARD_STEP - offset_y;
        if (card_y + 32.0 < 0.0 or card_y > @as(f32, @floatFromInt(VIEW_H))) continue;
        const tint: f32 = 0.14 + 0.05 * @as(f32, @floatFromInt(i % 4));
        insts[count] = .{
            .rect = .{ 12.0, card_y, @as(f32, @floatFromInt(VIEW_W)) - 24.0, 32.0 },
            .radii = .{ 8, 8, 8, 8 },
            .fill_rgba = .{ tint, tint + 0.08, 0.42 + tint, 1.0 },
            .border_rgba = .{ 0.55, 0.72, 0.96, 0.4 },
            .border_width = 1.0,
            .kind = @backingInt(burin.instance.Kind.rect),
            .node_id = 100 + i,
            .z_order = @intCast(count),
        };
        count += 1;
    }

    // Floating frosted glass header with specular rim over the scrolling cards.
    insts[count] = .{
        .rect = .{ 8.0, 6.0, @as(f32, @floatFromInt(VIEW_W)) - 16.0, 22.0 },
        .radii = .{ 10, 10, 10, 10 },
        .fill_rgba = .{ 0.14, 0.18, 0.28, 0.55 },
        .border_rgba = .{ 0.85, 0.92, 1.0, 0.35 },
        .border_width = 1.0,
        .shadow_blur = 3.0,
        .shadow_offset_y = 0.65,
        .kind = @backingInt(burin.instance.Kind.backdrop_blur),
        .flags = burin.instance.Instance.FLAG_SPECULAR_RIM,
        .node_id = 50,
        .z_order = @intCast(count),
    };
    count += 1;

    var fb = burin.cpu_raster.Framebuffer.init(VIEW_W, VIEW_H, pixels);
    burin.cpu_raster.rasterizeWithAtlas(&fb, insts[0..count], .{ 0.0, 0.0, 0.0, 1.0 }, null, scratch);
    return fb.hash64();
}

fn runScenario(pixels: []u8, scratch: []u8) !struct { overscroll: f32, snap_y: f32, hash: u64 } {
    var table: burin.scroll.ScrollTable = .{};
    const vp = try table.upsert(1, @floatFromInt(VIEW_W), @floatFromInt(VIEW_H), @floatFromInt(VIEW_W), CARD_STEP * @as(f32, @floatFromInt(CARD_COUNT)) + 40.0);

    // Phase 1: Overscroll drag past the top edge and verify asymptotic resistance.
    vp.beginDrag();
    vp.dragBy(0.0, -320.0);
    const overscroll = vp.offset_y;
    if (!(overscroll < 0.0 and overscroll > -vp.viewport_h)) return error.OverscrollOutOfBounds;
    const h1 = try renderFrameHash(vp.offset_y, pixels, scratch);

    // Phase 2: Release and settle back to 0.0 via spring bounce-back.
    vp.endDrag(0.0, 0.0);
    var step_i: u32 = 0;
    while (step_i < 240) : (step_i += 1) {
        _ = vp.step(8_333_333);
    }
    if (@abs(vp.offset_y) > 0.25) return error.RubberBandDidNotSettle;

    // Phase 3: Drag + flick with closed-form snap-point projection onto CARD_STEP boundaries.
    vp.beginDrag();
    vp.dragBy(0.0, 24.0);
    const expected_snap = burin.scroll.nearestSnapOffset(
        burin.scroll.projectRestOffset(vp.offset_y, 920.0, vp.decel_rate, vp.stop_vel_eps),
        CARD_STEP,
        vp.maxOffsetY(),
    );
    vp.endDragWithSnap(0.0, 920.0, 0.0, CARD_STEP);
    step_i = 0;
    while (step_i < 360) : (step_i += 1) {
        _ = vp.step(8_333_333);
    }
    if (vp.isAnimating()) return error.SnapDidNotSettle;
    if (@abs(vp.offset_y - expected_snap) > 0.25) return error.UnexpectedSnapLanding;
    const h2 = try renderFrameHash(vp.offset_y, pixels, scratch);

    return .{
        .overscroll = overscroll,
        .snap_y = vp.offset_y,
        .hash = h1 ^ std.math.rotl(u64, h2, 17),
    };
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const byte_len: usize = @as(usize, VIEW_W) * @as(usize, VIEW_H) * 4;
    const pixels = try alloc.alloc(u8, byte_len);
    const scratch = try alloc.alloc(u8, byte_len);

    const r1 = try runScenario(pixels, scratch);
    const r2 = try runScenario(pixels, scratch);
    if (r1.hash != r2.hash) return error.NonDeterministicReplay;

    var stdout_buf: [512]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .init(.stdout(), init.io, &stdout_buf);
    const out = &stdout_writer.interface;
    try out.print(
        "[glass-scroll-demo] PASS overscroll={d:.2} snap_y={d:.1} replay_hash=0x{x:0>16}\n",
        .{ r1.overscroll, r1.snap_y, r1.hash },
    );
    try out.flush();
}
