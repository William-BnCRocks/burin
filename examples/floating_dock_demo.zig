//! Floating Dock Showcase Demo (Squircle Material Pack + Gaussian Magnification + Anchored Tooltips)
//!
//! Demonstrates:
//! 1. Continuous-curvature superellipse (`sdf_superellipse` L5 squircle tiles + L4 specular glass
//!    capsule) compiled from a single comptime `MaterialPack` across WGSL, Metal, WebGL2, and CPU.
//! 2. Pure, allocation-free Gaussian neighbor magnification (`burin.fx.DockMagnifier`) driven
//!    through `SpringTrack` with velocity-preserving mid-flight retargeting.
//! 3. Overflow-safe floating pill tooltips positioned via `burin.anchored()` with safe-area bounds.
//! 4. Deterministic FNV-1a replay hash parity across independent runs and `burin.ui_verifier` checks.

const std = @import("std");
const burin = @import("burin");

const VIEW_W: u32 = 480;
const VIEW_H: u32 = 180;
const ICON_COUNT: usize = 7;

const DockPack = burin.materials.MaterialPack(&.{
    burin.materials.presets.dock_glass,
    burin.materials.presets.dock_squircle,
    burin.materials.presets.rect,
});

const ICON_COLORS = [ICON_COUNT][4]f32{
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

fn verifyMaterialPackAndSuperellipse(alloc: std.mem.Allocator) !void {
    // 1. Verify WGSL, Metal, and WebGL2 emission includes Lp superellipse math and backdrop blur.
    var buf: [16384]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try DockPack.emitWgsl(&w);
    if (std.mem.indexOf(u8, w.buffered(), "pow(ax + ay,") == null) return error.MissingWgslSuperellipse;
    if (std.mem.indexOf(u8, w.buffered(), "fn sample_backdrop_blur(") == null) return error.MissingWgslBlur;

    w = std.Io.Writer.fixed(&buf);
    try DockPack.emitMetal(&w);
    if (std.mem.indexOf(u8, w.buffered(), "pow(ax + ay,") == null) return error.MissingMetalSuperellipse;

    w = std.Io.Writer.fixed(&buf);
    try DockPack.emitWebGl2(&w);
    if (std.mem.indexOf(u8, w.buffered(), "pow(ax + ay,") == null) return error.MissingWebGl2Superellipse;

    // 2. Verify 0-diff CPU parity for dock_squircle and dock_glass.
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
            bg_pix[off + 2] = 160;
            bg_pix[off + 3] = 255;
        }
    }

    const bg_fb = burin.cpu_raster.Framebuffer.init(pw, ph, bg_pix);
    var fb_a = burin.cpu_raster.Framebuffer.init(pw, ph, out_a);
    var fb_b = burin.cpu_raster.Framebuffer.init(pw, ph, out_b);

    const rep_sq = try DockPack.verifyParity(DockPack.idOf("dock_squircle"), .{ 24, 8, 48, 48 }, null, &bg_fb, &fb_a, &fb_b);
    if (!rep_sq.ok() or rep_sq.max_channel_diff != 0) return error.SquircleParityFailed;

    const rep_gl = try DockPack.verifyParity(DockPack.idOf("dock_glass"), .{ 8, 8, 80, 48 }, null, &bg_fb, &fb_a, &fb_b);
    if (!rep_gl.ok() or rep_gl.max_channel_diff != 0) return error.GlassParityFailed;
}

fn runSweep(alloc: std.mem.Allocator) !u64 {
    const cfg: burin.fx.DockMagnifyConfig = .{
        .base_size = 36.0,
        .max_scale = 1.55,
        .sigma_px = 58.0,
        .gap_px = 8.0,
        .padding_x = 14.0,
        .padding_y = 8.0,
        .lift_px = 8.0,
    };
    var mag = try burin.fx.DockMagnifier.init(ICON_COUNT, cfg);

    const upload = try alloc.create(burin.gpu.FrameUpload);
    const byte_len: usize = @as(usize, VIEW_W) * @as(usize, VIEW_H) * 4;
    const pix = try alloc.alloc(u8, byte_len);
    const scratch = try alloc.alloc(u8, byte_len);

    var fb = burin.cpu_raster.Framebuffer.init(VIEW_W, VIEW_H, pix);
    var oracle: burin.gpu.CpuOracleBackend = .{ .backdrop_scratch = scratch };
    const backend = oracle.backend();

    const center_x: f32 = @as(f32, @floatFromInt(VIEW_W)) * 0.5;
    const bottom_y: f32 = @as(f32, @floatFromInt(VIEW_H)) - 14.0;
    const bounds: burin.AnchorBounds = .{
        .viewport_w = @floatFromInt(VIEW_W),
        .viewport_h = @floatFromInt(VIEW_H),
        .safe_area = .{ 8.0, 8.0, 8.0, 8.0 },
        .margin = 4.0,
    };
    const frame_ns: u64 = 16_666_666;

    const resting_inner: f32 = @as(f32, @floatFromInt(ICON_COUNT)) * cfg.base_size +
        @as(f32, @floatFromInt(ICON_COUNT - 1)) * cfg.gap_px;
    const start_x: f32 = center_x - resting_inner * 0.5;
    const step_x: f32 = cfg.base_size + cfg.gap_px;

    // Deterministic pointer timeline: rest -> sweep across all 7 icons (with mid-flight retarget check) -> leave.
    var replay_hash: u64 = 0xcbf29ce484222325;
    var checked_velocity_preserve = false;
    var verified_tooltip_safe_area = false;
    var visited_icons: [ICON_COUNT]bool = @splat(false);

    const leave_frame: u32 = 1 + ICON_COUNT * 2;
    const total_frames: u32 = leave_frame + 2;
    var frame: u32 = 0;
    while (frame < total_frames) : (frame += 1) {
        if (frame >= 1 and frame < leave_frame) {
            const sweep_step = frame - 1;
            if (sweep_step % 2 == 0) {
                const target_icon: usize = sweep_step / 2;
                const target_x = start_x + cfg.base_size * 0.5 + @as(f32, @floatFromInt(target_icon)) * step_x;
                if (target_icon == 1) {
                    // Verify velocity preservation on mid-flight retarget away from icon 0.
                    const prev_vel = mag.tracks[0].velocity;
                    if (prev_vel <= 0.0) return error.ExpectedPositiveSpringVelocity;
                    _ = mag.setPointer(center_x, target_x);
                    if (mag.tracks[0].velocity != prev_vel) return error.VelocityNotPreserved;
                    checked_velocity_preserve = true;
                } else {
                    _ = mag.setPointer(center_x, target_x);
                }
            }
        } else if (frame == leave_frame) {
            _ = mag.setPointer(center_x, null);
        }

        _ = mag.step(frame_ns);
        const dock_layout = mag.solveLayout(center_x, bottom_y);

        if (dock_layout.hovered_index != mag.hovered_index) {
            return error.HoveredIndexMismatch;
        }
        if ((frame == 0 or frame >= leave_frame) and dock_layout.hovered_index != null) {
            return error.UnexpectedHoverWhenResting;
        }

        // Verify adjacent dock icons never overlap and stay strictly inside viewport.
        if (dock_layout.capsule_rect[0] < bounds.safe_area[3] or
            dock_layout.capsule_rect[0] + dock_layout.capsule_rect[2] > bounds.viewport_w - bounds.safe_area[1])
        {
            return error.DockCapsuleOutOfBounds;
        }
        for (dock_layout.slice(), 0..) |item, idx| {
            if (idx + 1 < dock_layout.item_count) {
                const next_item = dock_layout.items[idx + 1];
                if (item.rect[0] + item.rect[2] > next_item.rect[0] + 0.01) {
                    return error.DockIconsOverlapped;
                }
            }
        }

        upload.reset(VIEW_W, VIEW_H, .{ 0.05, 0.08, 0.14, 1.0 }, frame);

        var bg_insts: [6]burin.instance.Instance = undefined;
        var b: usize = 0;
        while (b < bg_insts.len) : (b += 1) {
            const fb_idx: f32 = @floatFromInt(b);
            bg_insts[b] = .{
                .rect = .{ 20.0 + fb_idx * 74.0, 12.0, 48.0, 156.0 },
                .radii = .{ 8, 8, 8, 8 },
                .fill_rgba = .{ 0.12 + fb_idx * 0.10, 0.24 + fb_idx * 0.06, 0.44, 1.0 },
                .z_order = 5,
            };
        }
        try upload.pushInstances(&bg_insts);

        // Specular L4 superellipse glass capsule over the backdrop at z_order = 15.
        const glass_recipe = try DockPack.recipeFor(
            DockPack.idOf("dock_glass"),
            dock_layout.capsule_rect,
            null,
            15,
        );
        try upload.pushCaptureBackdrop(15);
        try upload.pushEffectRecipe(15, glass_recipe);

        // Standard Instance emission from burin.fx.DockMagnifier.
        var dock_insts: [32]burin.instance.Instance = undefined;
        const dock_n = mag.emitInstances(&dock_layout, &ICON_COLORS, 20, &dock_insts);
        try upload.pushInstances(dock_insts[0..dock_n]);

        // Continuous-curvature L5 squircle overlay on active icon + anchored floating pill tooltip.
        if (dock_layout.hovered_index) |hi| {
            visited_icons[hi] = true;
            const active = dock_layout.items[hi];
            const sq_recipe = try DockPack.recipeFor(
                DockPack.idOf("dock_squircle"),
                active.rect,
                null,
                25,
            );
            try upload.pushEffectRecipe(25, sq_recipe);

            const tooltip = burin.anchored(
                active.rect,
                88.0,
                24.0,
                bounds,
                .top_center,
                .flip_and_clamp,
                8.0,
            );
            if (!tooltip.fits_safe_bounds) return error.TooltipOutOfSafeBounds;

            const tooltip_inst: burin.instance.Instance = .{
                .rect = tooltip.rect,
                .radii = .{ 12.0, 12.0, 12.0, 12.0 },
                .fill_rgba = .{ 0.10, 0.14, 0.22, 0.94 },
                .border_rgba = .{ 0.78, 0.90, 1.0, 0.65 },
                .border_width = 1.0,
                .z_order = 30,
                .node_id = 99,
            };
            try upload.pushInstances(&.{tooltip_inst});

            if (!verified_tooltip_safe_area) {
                const TooltipScene = struct {
                    inst: [1]burin.instance.Instance,
                    pub fn renderFrame(self: *@This(), _: u32) !burin.ui_verifier.MotionFrame {
                        return .{
                            .instances = self.inst[0..1],
                            .tracked_node_id = 99,
                            .is_animating = false,
                        };
                    }
                };
                var scene: TooltipScene = .{ .inst = .{tooltip_inst} };
                const mrep = try burin.ui_verifier.verifyMotionSequence(
                    &scene,
                    1,
                    @floatFromInt(VIEW_W),
                    @floatFromInt(VIEW_H),
                    .{ 0.05, 0.08, 0.14, 1.0 },
                    .{
                        .min_aa_ratio = 1.0,
                        .safe_area = bounds.safe_area,
                        .density = .{ .min_glyphs = 0, .max_empty_area_ratio = 1.0 },
                    },
                );
                if (mrep.safe_area_violations != 0) return error.TooltipSafeAreaViolation;
                verified_tooltip_safe_area = true;
            }
        }

        backend.submit(upload, null, &fb);
        replay_hash = hashMixU64(replay_hash, fb.hash64());
    }

    if (!checked_velocity_preserve) return error.MissingVelocityCheck;
    if (!verified_tooltip_safe_area) return error.MissingTooltipCheck;
    for (visited_icons) |visited| {
        if (!visited) return error.IncompleteIconSweep;
    }
    return replay_hash;
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const io = init.io;

    try verifyMaterialPackAndSuperellipse(alloc);
    const hash_a = try runSweep(alloc);
    const hash_b = try runSweep(alloc);
    if (hash_a != hash_b) return error.NonDeterministicReplay;

    var stdout_buf: [512]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .init(.stdout(), io, &stdout_buf);
    const out = &stdout_writer.interface;
    try out.print(
        "[floating-dock-demo] PASS 480x180 squircle+glass+gaussian_dock+anchored_tooltip hash=0x{x:0>16}\n",
        .{hash_a},
    );
    try out.flush();
}
