//! Glass & Tactile Scroll Physics Verification Demo
//!
//! Exercises asymptotic rubber-band overscroll resistance, velocity-preserving release
//! bounce-back, closed-form resting-position snap-point projection through
//! `burin.scroll.ScrollTable`, and 60-step motion-invariant `burin.ui_verifier`
//! verification with PNG capture of selected frames.

const std = @import("std");
const burin = @import("burin");

const VIEW_W: u32 = 160;
const VIEW_H: u32 = 120;
const CARD_STEP: f32 = 40.0;
const CARD_COUNT: u32 = 10;
const MOTION_FRAMES: u32 = 61;

fn buildGlassScrollFrame(
    offset_y: f32,
    atlas: ?*burin.atlas.GlyphAtlas,
    inject_overlap: bool,
    out_buf: []burin.instance.Instance,
) ![]const burin.instance.Instance {
    var count: u32 = 0;

    // Dark obsidian backdrop.
    out_buf[count] = .{
        .rect = .{ 0, 0, @floatFromInt(VIEW_W), @floatFromInt(VIEW_H) },
        .fill_rgba = .{ 0.04, 0.05, 0.08, 1.0 },
        .kind = @backingInt(burin.instance.Kind.rect),
        .z_order = count,
    };
    count += 1;

    // Scrollable card stack offset by `offset_y`.
    var i: u32 = 0;
    while (i < CARD_COUNT) : (i += 1) {
        const card_y = 32.0 + @as(f32, @floatFromInt(i)) * CARD_STEP - offset_y;
        if (card_y + 32.0 < 0.0 or card_y > @as(f32, @floatFromInt(VIEW_H))) continue;
        const tint: f32 = 0.14 + 0.05 * @as(f32, @floatFromInt(i % 4));
        out_buf[count] = .{
            .rect = .{ 12.0, card_y, @as(f32, @floatFromInt(VIEW_W)) - 24.0, 32.0 },
            .radii = .{ 8, 8, 8, 8 },
            .fill_rgba = .{ tint, tint + 0.08, 0.42 + tint, 1.0 },
            .border_rgba = .{ 0.55, 0.72, 0.96, 0.4 },
            .border_width = 1.0,
            .kind = @backingInt(burin.instance.Kind.rect),
            .node_id = 100 + i,
            .z_order = count,
        };
        count += 1;
    }

    // Floating frosted glass header with specular rim over the scrolling cards.
    out_buf[count] = .{
        .rect = .{ 8.0, 6.0, @as(f32, @floatFromInt(VIEW_W)) - 16.0, 22.0 },
        .radii = .{ 10, 10, 10, 10 },
        .fill_rgba = .{ 0.10, 0.13, 0.22, 0.92 },
        .border_rgba = .{ 0.85, 0.92, 1.0, 0.35 },
        .border_width = 1.0,
        .shadow_blur = 3.0,
        .shadow_offset_y = 0.65,
        .kind = @backingInt(burin.instance.Kind.backdrop_blur),
        .flags = burin.instance.Instance.FLAG_SPECULAR_RIM,
        .node_id = 50,
        .z_order = count,
    };
    count += 1;

    if (atlas) |ga| {
        const header_clip = [4]f32{ 14.0, 8.0, @as(f32, @floatFromInt(VIEW_W)) - 28.0, 18.0 };
        try ga.emitText(out_buf, &count, "GLASS FEED", 16.0, 10.0, 12, .{ 0.96, 0.97, 1.0, 1.0 }, header_clip);
        if (inject_overlap) {
            // Deliberate transient text-text overlap for falsification check.
            try ga.emitText(out_buf, &count, "OVERLAP!", 16.0, 10.0, 12, .{ 0.96, 0.97, 1.0, 1.0 }, header_clip);
        }
    }

    return out_buf[0..count];
}

fn renderFrameHash(offset_y: f32, pixels: []u8, scratch: []u8) !u64 {
    var insts: [64]burin.instance.Instance = undefined;
    const slice = try buildGlassScrollFrame(offset_y, null, false, &insts);
    var fb = burin.cpu_raster.Framebuffer.init(VIEW_W, VIEW_H, pixels);
    burin.cpu_raster.rasterizeWithAtlas(&fb, slice, .{ 0.0, 0.0, 0.0, 1.0 }, null, scratch);
    return fb.hash64();
}

const GlassMotionScene = struct {
    atlas: *burin.atlas.GlyphAtlas,
    offsets: [MOTION_FRAMES]f32 = @splat(0.0),
    animating: [MOTION_FRAMES]bool = @splat(false),
    buf: [128]burin.instance.Instance = @splat(.{}),
    inject_overlap_frame: ?u32 = null,

    fn init(atlas: *burin.atlas.GlyphAtlas, inject_overlap_frame: ?u32) !GlassMotionScene {
        var scene: GlassMotionScene = .{
            .atlas = atlas,
            .inject_overlap_frame = inject_overlap_frame,
        };
        var table: burin.scroll.ScrollTable = .{};
        const vp = try table.upsert(
            1,
            @floatFromInt(VIEW_W),
            @floatFromInt(VIEW_H),
            @floatFromInt(VIEW_W),
            CARD_STEP * @as(f32, @floatFromInt(CARD_COUNT)) + 40.0,
        );
        vp.beginDrag();
        vp.dragBy(0.0, -48.0);
        vp.endDrag(0.0, 0.0);

        var i: u32 = 0;
        while (i < MOTION_FRAMES) : (i += 1) {
            scene.offsets[i] = vp.offset_y;
            scene.animating[i] = vp.isAnimating();
            // Advance 33.3ms (4 substeps of 8.33ms) per captured frame so spring settles well before frame 60.
            var sub: u32 = 0;
            while (sub < 4) : (sub += 1) {
                _ = vp.step(8_333_333);
            }
        }
        return scene;
    }

    pub fn renderFrame(self: *@This(), frame_idx: u32) !burin.ui_verifier.MotionFrame {
        const inject = if (self.inject_overlap_frame) |f| f == frame_idx else false;
        const slice = try buildGlassScrollFrame(self.offsets[frame_idx], self.atlas, inject, &self.buf);
        return .{
            .instances = slice,
            .tracked_value = self.offsets[frame_idx],
            .is_animating = self.animating[frame_idx],
        };
    }
};

fn runMotionAudit(
    atlas: *burin.atlas.GlyphAtlas,
    pixels: []u8,
    scratch: []u8,
    png_buf: []u8,
) !struct { clean_frames: u32, anomaly_pngs: usize } {
    const policy: burin.ui_verifier.MotionPolicy = .{
        .min_aa_ratio = 4.5,
        .safe_area = .{ 6.0, 8.0, 6.0, 8.0 },
        .max_frame_delta_px = 32.0,
        .require_settled_final = true,
        .settle_epsilon = 0.5,
    };
    const clear_col: burin.theme.Color = .{ 0.0, 0.0, 0.0, 1.0 };

    // 1. Clean 60-step glass scroll settle must pass all invariants.
    var clean_scene = try GlassMotionScene.init(atlas, null);
    const clean_rep = try burin.ui_verifier.verifyMotionSequence(
        &clean_scene,
        MOTION_FRAMES,
        @floatFromInt(VIEW_W),
        @floatFromInt(VIEW_H),
        clear_col,
        policy,
    );
    if (!clean_rep.ok()) return error.MotionAuditFailed;

    // 2. Inject a transient text overlap on frame 12: must fail and capture ONLY frames 0, 12, and 60.
    var bad_scene = try GlassMotionScene.init(atlas, 12);
    const bad_rep = try burin.ui_verifier.verifyMotionSequence(
        &bad_scene,
        MOTION_FRAMES,
        @floatFromInt(VIEW_W),
        @floatFromInt(VIEW_H),
        clear_col,
        policy,
    );
    if (bad_rep.ok()) return error.ExpectedInjectedAnomalyFailure;
    if (bad_rep.first_anomaly_frame != 12 or bad_rep.worst_anomaly_frame != 12) {
        return error.UnexpectedAnomalyFrame;
    }

    var fb = burin.cpu_raster.Framebuffer.init(VIEW_W, VIEW_H, pixels);
    const Sink = struct {
        frames: [4]u32 = @splat(0),
        count: usize = 0,
        pub fn onFramePng(self: *@This(), frame_idx: u32, png_bytes: []const u8) !void {
            if (png_bytes.len < 8 or !std.mem.eql(u8, png_bytes[0..8], &.{ 137, 80, 78, 71, 13, 10, 26, 10 })) {
                return error.InvalidCapturedPng;
            }
            self.frames[self.count] = frame_idx;
            self.count += 1;
        }
    };
    var sink: Sink = .{};
    const captured = try burin.ui_verifier.captureAnomalyPngs(
        &bad_scene,
        &bad_rep,
        &fb,
        clear_col,
        atlas,
        null,
        scratch,
        png_buf,
        &sink,
    );
    if (captured != 3 or sink.frames[0] != 0 or sink.frames[1] != 12 or sink.frames[2] != 60) {
        return error.UnexpectedCapturedFrameSet;
    }

    return .{ .clean_frames = clean_rep.frames_checked, .anomaly_pngs = captured };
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
    // 24.0 + (920.0 - 4.0) / 5.5 = 190.545... -> nearest 40.0 card boundary is 200.0.
    const expected_snap: f32 = 200.0;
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
    const png_buf = try alloc.alloc(u8, burin.cpu_raster.pngBufferSize(VIEW_W, VIEW_H));
    const atlas = try alloc.create(burin.atlas.GlyphAtlas);
    atlas.initInPlace();

    const r1 = try runScenario(pixels, scratch);
    const r2 = try runScenario(pixels, scratch);
    if (r1.hash != r2.hash) return error.NonDeterministicReplay;

    const motion = try runMotionAudit(atlas, pixels, scratch, png_buf);

    var stdout_buf: [512]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .init(.stdout(), init.io, &stdout_buf);
    const out = &stdout_writer.interface;
    try out.print(
        "[glass-scroll-demo] PASS overscroll={d:.2} snap_y={d:.1} motion_frames={d} anomaly_pngs={d} replay_hash=0x{x:0>16}\n",
        .{ r1.overscroll, r1.snap_y, motion.clean_frames, motion.anomaly_pngs, r1.hash },
    );
    try out.flush();
}
