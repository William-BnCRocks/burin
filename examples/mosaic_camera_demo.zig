//! Mosaic Camera & GridMorph Showcase Demo
//!
//! Demonstrates:
//! 1. Resolution-independent `burin.fx.ViewportCamera` pan/zoom/collapse transform with identity
//!    defaults and radial `camera_vignette` compiled from a `MaterialPack` across WGSL, Metal,
//!    WebGL2, and CPU with 0-diff pixel parity.
//! 2. Bounded static-capacity `burin.grid_morph.GridMorph` contact-sheet choreography driven by
//!    `SpringTrack` + `Timeline` across `hero_1x1`, `split_3pane`, `grid_3x2`, `grid_5x5`,
//!    `chromatic_mosaic`, and `pinpoint_collapse`.
//! 3. Deterministic FNV-1a replay hash parity across independent runs and `burin.ui_verifier` checks.

const std = @import("std");
const burin = @import("burin");

const VIEW_W: u32 = 480;
const VIEW_H: u32 = 300;
const TILE_COUNT: usize = 25;

const CameraPack = burin.materials.MaterialPack(&.{
    burin.materials.presets.camera_vignette,
    burin.materials.presets.rect,
});

const TILE_PALETTE = [_][4]f32{
    .{ 0.16, 0.56, 0.96, 1.0 },
    .{ 0.22, 0.78, 0.56, 1.0 },
    .{ 0.95, 0.58, 0.20, 1.0 },
    .{ 0.72, 0.36, 0.94, 1.0 },
    .{ 0.92, 0.30, 0.44, 1.0 },
    .{ 0.18, 0.74, 0.86, 1.0 },
    .{ 0.88, 0.76, 0.24, 1.0 },
};

fn hashMixU64(seed: u64, value: u64) u64 {
    var h: u64 = seed ^ value;
    h *%= 0x100000001b3;
    return h;
}

fn verifyCameraVignetteMaterial(alloc: std.mem.Allocator) !void {
    var buf: [16384]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try CameraPack.emitWgsl(&w);
    if (std.mem.indexOf(u8, w.buffered(), "dot(v_n, v_n)") == null) return error.MissingWgslVignette;

    w = std.Io.Writer.fixed(&buf);
    try CameraPack.emitMetal(&w);
    if (std.mem.indexOf(u8, w.buffered(), "dot(v_n, v_n)") == null) return error.MissingMetalVignette;

    w = std.Io.Writer.fixed(&buf);
    try CameraPack.emitWebGl2(&w);
    if (std.mem.indexOf(u8, w.buffered(), "dot(v_n, v_n)") == null) return error.MissingWebGl2Vignette;

    const pw: u32 = 96;
    const ph: u32 = 64;
    const bg_pix = try alloc.alloc(u8, pw * ph * 4);
    const out_a = try alloc.alloc(u8, pw * ph * 4);
    const out_b = try alloc.alloc(u8, pw * ph * 4);

    var y: u32 = 0;
    while (y < ph) : (y += 1) {
        var x: u32 = 0;
        while (x < pw) : (x += 1) {
            const off: usize = (y * pw + x) * 4;
            bg_pix[off] = @intCast((x * 255) / pw);
            bg_pix[off + 1] = @intCast((y * 255) / ph);
            bg_pix[off + 2] = 180;
            bg_pix[off + 3] = 255;
        }
    }

    const bg_fb = burin.cpu_raster.Framebuffer.init(pw, ph, bg_pix);
    var fb_a = burin.cpu_raster.Framebuffer.init(pw, ph, out_a);
    var fb_b = burin.cpu_raster.Framebuffer.init(pw, ph, out_b);

    const rep = try CameraPack.verifyParity(
        CameraPack.idOf("camera_vignette"),
        .{ 0, 0, @floatFromInt(pw), @floatFromInt(ph) },
        null,
        &bg_fb,
        &fb_a,
        &fb_b,
    );
    if (!rep.ok() or rep.max_channel_diff != 0) return error.VignetteParityFailed;
}

fn runChoreography(alloc: std.mem.Allocator) !u64 {
    const vw: f32 = @floatFromInt(VIEW_W);
    const vh: f32 = @floatFromInt(VIEW_H);

    var morph = try burin.grid_morph.GridMorph.init(TILE_COUNT, .hero_1x1, vw, vh, 14.0, 6.0);
    var choreo = try burin.grid_morph.CameraChoreography.initZoomCollapse(1.2);

    const upload = try alloc.create(burin.gpu.FrameUpload);
    const byte_len: usize = @as(usize, VIEW_W) * @as(usize, VIEW_H) * 4;
    const pix = try alloc.alloc(u8, byte_len);
    const scratch = try alloc.alloc(u8, byte_len);

    var fb = burin.cpu_raster.Framebuffer.init(VIEW_W, VIEW_H, pix);
    var oracle: burin.gpu.CpuOracleBackend = .{ .backdrop_scratch = scratch };
    const backend = oracle.backend();

    const frame_ns: u64 = 16_666_666;
    const dt_s: f32 = 1.0 / 60.0;
    const schedule = [_]struct { frame: u32, preset: burin.grid_morph.LayoutPreset }{
        .{ .frame = 2, .preset = .split_3pane },
        .{ .frame = 6, .preset = .grid_3x2 },
        .{ .frame = 10, .preset = .grid_5x5 },
        .{ .frame = 14, .preset = .chromatic_mosaic },
        .{ .frame = 18, .preset = .pinpoint_collapse },
    };

    var replay_hash: u64 = 0xcbf29ce484222325;
    var verified_motion = false;
    var verified_vignette = false;

    var frame: u32 = 0;
    while (frame < 24) : (frame += 1) {
        for (schedule) |cue| {
            if (frame == cue.frame) {
                try morph.morphTo(cue.preset, vw, vh);
            }
        }

        _ = morph.step(frame_ns);
        choreo.advance(dt_s * 3.0);
        const cam = choreo.sampleCamera();

        upload.reset(VIEW_W, VIEW_H, .{ 0.04, 0.06, 0.11, 1.0 }, frame);

        var tile_insts: [TILE_COUNT]burin.instance.Instance = undefined;
        const n = morph.emitInstances(cam, vw, vh, &TILE_PALETTE, 10, &tile_insts);
        if (n == 0) return error.NoVisibleTiles;
        try upload.pushInstances(tile_insts[0..n]);

        if (try cam.vignetteRecipe(vw, vh, .{ 0.02, 0.03, 0.05 })) |vig_recipe| {
            try upload.pushEffectRecipe(30, vig_recipe);
            verified_vignette = true;
        }

        if (frame == 12 and !verified_motion) {
            const TileScene = struct {
                morph: burin.grid_morph.GridMorph,
                buf: [TILE_COUNT]burin.instance.Instance = undefined,
                vw: f32,
                vh: f32,

                pub fn renderFrame(self: *@This(), frame_idx: u32) !burin.ui_verifier.MotionFrame {
                    if (frame_idx > 0) _ = self.morph.step(16_666_666);
                    const count = self.morph.emitInstances(
                        burin.fx.ViewportCamera.identity,
                        self.vw,
                        self.vh,
                        &TILE_PALETTE,
                        10,
                        &self.buf,
                    );
                    return .{
                        .instances = self.buf[0..count],
                        .tracked_value = self.morph.progress.value,
                        .tracked_node_id = 1,
                        .is_animating = !self.morph.isSettled(),
                    };
                }
            };
            var verify_morph = try burin.grid_morph.GridMorph.init(TILE_COUNT, .hero_1x1, vw, vh, 14.0, 6.0);
            try verify_morph.morphTo(.grid_5x5, vw, vh);
            var scene: TileScene = .{ .morph = verify_morph, .vw = vw, .vh = vh };
            const mrep = try burin.ui_verifier.verifyMotionSequence(
                &scene,
                90,
                vw,
                vh,
                .{ 0.04, 0.06, 0.11, 1.0 },
                .{
                    .min_aa_ratio = 1.0,
                    .safe_area = .{ 4.0, 4.0, 4.0, 4.0 },
                    .density = .{ .min_glyphs = 0, .max_empty_area_ratio = 1.0 },
                },
            );
            if (!mrep.ok()) return error.CameraMotionVerificationFailed;
            verified_motion = true;
        }

        backend.submit(upload, null, &fb);
        replay_hash = hashMixU64(replay_hash, fb.hash64());
    }

    if (!verified_motion) return error.MissingMotionCheck;
    if (!verified_vignette) return error.MissingVignettePass;
    return replay_hash;
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const io = init.io;

    try verifyCameraVignetteMaterial(alloc);
    const hash_a = try runChoreography(alloc);
    const hash_b = try runChoreography(alloc);
    if (hash_a != hash_b) return error.NonDeterministicReplay;

    var stdout_buf: [512]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .init(.stdout(), io, &stdout_buf);
    const out = &stdout_writer.interface;
    try out.print(
        "[mosaic-camera-demo] PASS 480x300 viewport_camera+grid_morph+vignette hash=0x{x:0>16}\n",
        .{hash_a},
    );
    try out.flush();
}
