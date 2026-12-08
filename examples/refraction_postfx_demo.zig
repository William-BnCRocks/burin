//! Bounded z-order EffectPass Verification Demo (Refraction + Post-FX)
//!
//! Demonstrates live optical backdrop lens refraction (`backdropBlurRefract`) over
//! dynamic moving scene geometry and region-scoped block mosaic + chromatic aberration
//! post-FX (`pixelateChromaFx`) scheduled through `burin.gpu.FrameUpload.effects`.
//! Verifies WGSL/Metal/WebGL2 shader emission, deterministic frame hash parity across
//! independent runs, z-order foreground preservation, same-frame glass refraction delta
//! vs. no-glass baseline, two-frame dynamic motion inside the lens, and reports CPU
//! oracle execution time (enforcing `< 50 ms` when `--enforce-budget` is passed).

const std = @import("std");
const burin = @import("burin");

const VIEW_W: u32 = 160;
const VIEW_H: u32 = 96;
const MAX_ORACLE_BUDGET_NS: i96 = 50 * std.time.ns_per_ms;

fn populateScene(
    upload: *burin.gpu.FrameUpload,
    frame_index: u64,
    enable_glass: bool,
    enable_postfx: bool,
) !struct { glass: burin.effect_ir.EffectRecipe, fx: burin.effect_ir.EffectRecipe } {
    upload.reset(VIEW_W, VIEW_H, .{ 0.04, 0.06, 0.11, 1.0 }, frame_index);

    const phase: f32 = @as(f32, @floatFromInt(frame_index)) * 0.45;
    const shift_x: f32 = @sin(phase) * 18.0;
    const shift_y: f32 = @cos(phase * 0.7) * 8.0;

    // Dynamic background color bars & glowing orbital discs (z_order = 10).
    var bg_insts: [10]burin.instance.Instance = undefined;
    var n: usize = 0;
    var i: u32 = 0;
    while (i < 6) : (i += 1) {
        const fi: f32 = @floatFromInt(i);
        bg_insts[n] = .{
            .rect = .{ 8.0 + fi * 24.0 + shift_x * 0.4, 8.0 + @mod(fi * 13.0, 26.0) + shift_y * 0.5, 18.0, 74.0 },
            .radii = .{ 4, 4, 4, 4 },
            .fill_rgba = .{
                0.20 + 0.13 * fi,
                0.78 - 0.09 * fi,
                0.92 - 0.10 * @mod(fi, 3.0),
                1.0,
            },
            .z_order = 10,
        };
        n += 1;
    }

    // Crisp foreground indicator badge at z_order = 30 (strictly above z_order = 20 glass lens).
    bg_insts[n] = .{
        .rect = .{ 68.0, 38.0, 24.0, 20.0 },
        .radii = .{ 6, 6, 6, 6 },
        .fill_rgba = .{ 0.12, 0.94, 0.58, 1.0 },
        .border_rgba = .{ 1.0, 1.0, 1.0, 0.85 },
        .border_width = 1.0,
        .z_order = 30,
    };
    n += 1;

    try upload.pushInstances(bg_insts[0..n]);

    // z_order = 20: Capture live scene backdrop and apply optical refractive frosted glass lens.
    const glass = try burin.effect_ir.EffectRecipe.backdropBlurRefract(
        .{ 20.0, 14.0, 120.0, 68.0 },
        14.0,
        2.5,
        4.0,
        1.5,
        .{ 0.84, 0.92, 1.0, 0.18 },
        0.28,
    );
    if (enable_glass) {
        try upload.pushCaptureBackdrop(20);
        try upload.pushEffectRecipe(20, glass);
    }

    // z_order = 40: Optional region-scoped mosaic pixelation + scanline shear + RGB chroma post-FX.
    const fx = try burin.effect_ir.EffectRecipe.pixelateChromaFx(
        .{ 96.0, 8.0, 56.0, 80.0 },
        4.0,
        2.0,
        2.0,
        .{ 0.18, 0.82, 1.0, 0.08 },
    );
    if (enable_postfx) {
        try upload.pushCaptureBackdrop(40);
        try upload.pushEffectRecipe(40, fx);
    }

    return .{ .glass = glass, .fx = fx };
}

fn verifyShaderEmitters(
    glass: *const burin.effect_ir.EffectRecipe,
    fx: *const burin.effect_ir.EffectRecipe,
) !void {
    var buf: [4096]u8 = undefined;

    var w = std.Io.Writer.fixed(&buf);
    try burin.effect_ir.emitWgsl(glass, &w);
    if (std.mem.indexOf(u8, w.buffered(), "textureLoad(backdrop_tex, coord, 0)") == null) return error.MissingWgslTexelLoad;
    if (std.mem.indexOf(u8, w.buffered(), "fn sample_backdrop_blur(") == null) return error.MissingWgslBlur;
    if (std.mem.indexOf(u8, w.buffered(), "chroma = 1.5;") == null) return error.MissingWgslChroma;

    w = std.Io.Writer.fixed(&buf);
    try burin.effect_ir.emitMetal(fx, &w);
    if (std.mem.indexOf(u8, w.buffered(), "backdrop_tex.read(coord, 0)") == null) return error.MissingMetalTexelRead;
    if (std.mem.indexOf(u8, w.buffered(), "static inline float4 sample_backdrop_chroma(") == null) return error.MissingMetalChroma;

    w = std.Io.Writer.fixed(&buf);
    try burin.effect_ir.emitWebGl2(glass, &w);
    if (std.mem.indexOf(u8, w.buffered(), "texelFetch(backdrop_tex, coord, 0)") == null) return error.MissingWebGl2TexelFetch;
    if (std.mem.indexOf(u8, w.buffered(), "vec4 sampleBackdropBlur(") == null) return error.MissingWebGl2Blur;
    if (std.mem.indexOf(u8, w.buffered(), "evalEffectRecipe(") == null) return error.MissingWebGl2Entry;
}

fn absDiffU8(a: u8, b: u8) u8 {
    return if (a >= b) a - b else b - a;
}

fn lensInteriorDiffers(a: []const u8, b: []const u8) bool {
    var gy: u32 = 20;
    while (gy < 76) : (gy += 1) {
        var gx: u32 = 26;
        while (gx < 62) : (gx += 1) {
            const off: usize = (@as(usize, gy) * @as(usize, VIEW_W) + @as(usize, gx)) * 4;
            if (!std.mem.eql(u8, a[off .. off + 4], b[off .. off + 4])) {
                return true;
            }
        }
    }
    return false;
}

const DemoPack = burin.materials.MaterialPack(&.{
    burin.materials.presets.rect,
    burin.materials.presets.squircle,
    burin.materials.presets.glass,
});

const MinimalPack = burin.materials.MaterialPack(&.{
    burin.materials.presets.rect,
    burin.materials.presets.squircle,
});

fn verifyMaterialPacksAndAnchoredOverlays(alloc: std.mem.Allocator) !void {
    var buf: [16384]u8 = undefined;

    var w = std.Io.Writer.fixed(&buf);
    try MinimalPack.emitWgsl(&w);
    if (std.mem.indexOf(u8, w.buffered(), "fn eval_mat_squircle(") == null) return error.MissingSquircleWgsl;
    if (std.mem.indexOf(u8, w.buffered(), "sample_backdrop_blur") != null) return error.DeadCodeBlurEmitted;

    w = std.Io.Writer.fixed(&buf);
    try DemoPack.emitWgsl(&w);
    if (std.mem.indexOf(u8, w.buffered(), "corner_radius: f32") == null) return error.MissingCornerRadiusWgsl;
    if (std.mem.indexOf(u8, w.buffered(), "fn sample_backdrop_blur(") == null) return error.MissingBlurWgsl;

    w = std.Io.Writer.fixed(&buf);
    try DemoPack.emitMetal(&w);
    if (std.mem.indexOf(u8, w.buffered(), "eval_material_pack(") == null) return error.MissingMetalPack;

    w = std.Io.Writer.fixed(&buf);
    try DemoPack.emitWebGl2(&w);
    if (std.mem.indexOf(u8, w.buffered(), "evalMaterialPack(") == null) return error.MissingWebGl2Pack;

    const byte_len: usize = @as(usize, VIEW_W) * @as(usize, VIEW_H) * 4;
    const bg_pix = try alloc.alloc(u8, byte_len);
    const out_a = try alloc.alloc(u8, byte_len);
    const out_b = try alloc.alloc(u8, byte_len);
    @memset(bg_pix, 36);
    var bi: usize = 3;
    while (bi < bg_pix.len) : (bi += 4) bg_pix[bi] = 255;

    const bg_fb = burin.cpu_raster.Framebuffer.init(VIEW_W, VIEW_H, bg_pix);
    var fb_a = burin.cpu_raster.Framebuffer.init(VIEW_W, VIEW_H, out_a);
    var fb_b = burin.cpu_raster.Framebuffer.init(VIEW_W, VIEW_H, out_b);

    const regions = [_]struct { id: u8, rect: [4]f32, rad: ?f32 }{
        .{ .id = DemoPack.idOf("rect"), .rect = .{ 8, 10, 42, 36 }, .rad = 0.0 },
        .{ .id = DemoPack.idOf("squircle"), .rect = .{ 58, 10, 42, 36 }, .rad = 6.0 },
        .{ .id = DemoPack.idOf("glass"), .rect = .{ 108, 10, 42, 36 }, .rad = null },
    };
    for (regions) |entry| {
        const rep = try DemoPack.verifyParity(entry.id, entry.rect, entry.rad, &bg_fb, &fb_a, &fb_b);
        if (!rep.ok()) return error.MaterialParityMismatch;
    }

    // Verify all four corner anchored() overlays independently with ui_verifier safe-area checks.
    const bounds: burin.AnchorBounds = .{
        .viewport_w = @floatFromInt(VIEW_W),
        .viewport_h = @floatFromInt(VIEW_H),
        .safe_area = .{ 8.0, 8.0, 8.0, 8.0 },
        .margin = 2.0,
    };
    const anchors = [_]struct { rect: [4]f32, placement: burin.AnchorPlacement }{
        .{ .rect = .{ 12, 72, 24, 14 }, .placement = .bottom_start },
        .{ .rect = .{ 124, 72, 24, 14 }, .placement = .bottom_end },
        .{ .rect = .{ 12, 12, 24, 14 }, .placement = .top_start },
        .{ .rect = .{ 124, 42, 24, 14 }, .placement = .right_center },
    };
    var overlay_insts: [anchors.len]burin.instance.Instance = undefined;
    for (anchors, 0..) |a, idx| {
        const solved = burin.anchored(a.rect, 48.0, 20.0, bounds, a.placement, .flip_and_clamp, 4.0);
        if (!solved.fits_safe_bounds) return error.AnchoredOverlayOverflow;
        overlay_insts[idx] = .{
            .rect = solved.rect,
            .fill_rgba = .{ 0.08, 0.14, 0.24, 0.92 },
            .node_id = @intCast(idx + 1),
        };
    }

    const OverlayScene = struct {
        buf: [anchors.len]burin.instance.Instance,
        tracked: u32,
        pub fn renderFrame(self: *@This(), _: u32) !burin.ui_verifier.MotionFrame {
            return .{
                .instances = self.buf[0..anchors.len],
                .tracked_node_id = self.tracked,
                .is_animating = false,
            };
        }
    };
    for (0..anchors.len) |idx| {
        var scene: OverlayScene = .{ .buf = overlay_insts, .tracked = @intCast(idx + 1) };
        const mrep = try burin.ui_verifier.verifyMotionSequence(
            &scene,
            1,
            @floatFromInt(VIEW_W),
            @floatFromInt(VIEW_H),
            .{ 0.04, 0.06, 0.11, 1.0 },
            .{
                .min_aa_ratio = 1.0,
                .safe_area = bounds.safe_area,
                .density = .{ .min_glyphs = 0, .max_empty_area_ratio = 1.0 },
            },
        );
        if (mrep.safe_area_violations != 0) return error.SafeAreaViolation;
    }
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const io = init.io;

    var enforce_budget = false;
    var args_it = try init.minimal.args.iterateAllocator(alloc);
    defer args_it.deinit();
    _ = args_it.next();
    while (args_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--enforce-budget")) {
            enforce_budget = true;
        }
    }

    const upload = try alloc.create(burin.gpu.FrameUpload);
    const byte_len: usize = @as(usize, VIEW_W) * @as(usize, VIEW_H) * 4;
    const pixels_a = try alloc.alloc(u8, byte_len);
    const pixels_b = try alloc.alloc(u8, byte_len);
    const scratch = try alloc.alloc(u8, byte_len);

    var fb_a = burin.cpu_raster.Framebuffer.init(VIEW_W, VIEW_H, pixels_a);
    var fb_b = burin.cpu_raster.Framebuffer.init(VIEW_W, VIEW_H, pixels_b);
    var oracle: burin.gpu.CpuOracleBackend = .{ .backdrop_scratch = scratch };
    const backend = oracle.backend();

    // 1. Same-frame glass refraction check: render frame 1 without glass vs. with glass and
    // verify pixels strictly inside the glass lens (away from the badge) change.
    _ = try populateScene(upload, 1, false, false);
    backend.submit(upload, null, &fb_b);

    const recipes_glass_only = try populateScene(upload, 1, true, false);
    try verifyShaderEmitters(&recipes_glass_only.glass, &recipes_glass_only.fx);
    try verifyMaterialPacksAndAnchoredOverlays(alloc);
    backend.submit(upload, null, &fb_a);
    const glass_only_hash = fb_a.hash64();
    if (!lensInteriorDiffers(pixels_a, pixels_b)) return error.GlassPassHadNoEffect;

    // 2. Separate two-frame motion check: dynamic geometry motion changes pixels inside the lens.
    _ = try populateScene(upload, 2, true, false);
    backend.submit(upload, null, &fb_b);
    if (!lensInteriorDiffers(pixels_a, pixels_b)) return error.DynamicMotionNotRefractedInsideLens;

    // 3. Render full scene (glass + region-scoped post-FX) twice and time the CPU oracle.
    _ = try populateScene(upload, 1, true, true);
    const t0 = std.Io.Timestamp.now(io, .awake);
    backend.submit(upload, null, &fb_a);
    const t1 = std.Io.Timestamp.now(io, .awake);
    const elapsed_ns = @max(@as(i96, 1), t0.durationTo(t1).nanoseconds);

    backend.submit(upload, null, &fb_b);
    const hash_a = fb_a.hash64();
    const hash_b = fb_b.hash64();

    if (hash_a != hash_b) return error.NonDeterministicEffectPass;
    if (hash_a == glass_only_hash) return error.PostFxHadNoEffect;

    // Verify z-order foreground badge preservation at (80, 48): inside badge [68..92, 38..58]
    // and glass [20..140, 14..82], and strictly left of mosaic [96..152, 8..88].
    const badge_off: usize = (48 * @as(usize, VIEW_W) + 80) * 4;
    if (absDiffU8(pixels_a[badge_off + 0], 31) > 1 or
        absDiffU8(pixels_a[badge_off + 1], 240) > 1 or
        absDiffU8(pixels_a[badge_off + 2], 148) > 1 or
        pixels_a[badge_off + 3] != 255)
    {
        return error.ForegroundBadgeCorrupted;
    }

    if (enforce_budget and elapsed_ns >= MAX_ORACLE_BUDGET_NS) return error.OracleBudgetExceeded;

    // Verify dynamic content motion produces a distinct full-scene frame hash.
    _ = try populateScene(upload, 2, true, true);
    backend.submit(upload, null, &fb_b);
    const frame2_hash = fb_b.hash64();
    if (frame2_hash == hash_a) return error.DynamicMotionNotRefracted;

    const elapsed_us: u64 = @intCast(@divTrunc(elapsed_ns, std.time.ns_per_us));
    var stdout_buf: [512]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .init(.stdout(), io, &stdout_buf);
    const out = &stdout_writer.interface;
    try out.print(
        "[refraction-postfx-demo] PASS 160x96 oracle_us={d} hash_f1=0x{x:0>16} hash_f2=0x{x:0>16}\n",
        .{ elapsed_us, hash_a, frame2_hash },
    );
    try out.flush();
}
