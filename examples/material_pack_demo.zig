//! Comptime Material Packs & Overflow-Safe Anchored Overlays Verification Demo
//!
//! Demonstrates:
//! 1. Declaring a bounded comptime `MaterialPack` (`rect`, `squircle`, `glass`) from
//!    pure-data `MaterialSpec`s without modifying `src/instance.zig` or `shaders/uber.*`.
//! 2. Verifying dead-code-free WGSL, Metal, and WebGL2 shader emission and 0-pixel-diff
//!    CPU parity between `MaterialPack.evalCpu` and `effect_ir.evalCpu`.
//! 3. Positioning anchored overlays (`burin.anchored`) across all four viewport
//!    corners with safe-area insets and verifying 0 safe-area violations via `ui_verifier`.
//! 4. Deterministic frame hash parity across two independent runs.

const std = @import("std");
const burin = @import("burin");

const VIEW_W: u32 = 240;
const VIEW_H: u32 = 160;

const DemoPack = burin.materials.MaterialPack(&.{
    burin.materials.presets.rect,
    burin.materials.presets.squircle,
    burin.materials.presets.glass,
});

const MinimalPack = burin.materials.MaterialPack(&.{
    burin.materials.presets.rect,
    burin.materials.presets.squircle,
});

fn renderFrame(
    gpa: std.mem.Allocator,
    out_pixels: []u8,
) !u64 {
    const bg_pixels = try gpa.alloc(u8, VIEW_W * VIEW_H * 4);
    defer gpa.free(bg_pixels);
    const ref_pixels = try gpa.alloc(u8, VIEW_W * VIEW_H * 4);
    defer gpa.free(ref_pixels);
    const scratch_pack = try gpa.alloc(u8, VIEW_W * VIEW_H * 4);
    defer gpa.free(scratch_pack);

    // Deterministic gradient + checker backdrop.
    var y: u32 = 0;
    while (y < VIEW_H) : (y += 1) {
        var x: u32 = 0;
        while (x < VIEW_W) : (x += 1) {
            const off: usize = (y * VIEW_W + x) * 4;
            const checker = ((x / 12) + (y / 12)) & 1;
            bg_pixels[off] = if (checker == 0) 28 else 46;
            bg_pixels[off + 1] = @intCast(24 + (x * 110) / VIEW_W);
            bg_pixels[off + 2] = @intCast(52 + (y * 140) / VIEW_H);
            bg_pixels[off + 3] = 255;
        }
    }

    const bg_fb: burin.cpu_raster.Framebuffer = .{ .width = VIEW_W, .height = VIEW_H, .pixels = bg_pixels };
    var out_fb: burin.cpu_raster.Framebuffer = .{ .width = VIEW_W, .height = VIEW_H, .pixels = out_pixels };
    var ref_fb: burin.cpu_raster.Framebuffer = .{ .width = VIEW_W, .height = VIEW_H, .pixels = ref_pixels };
    var pack_fb: burin.cpu_raster.Framebuffer = .{ .width = VIEW_W, .height = VIEW_H, .pixels = scratch_pack };
    @memcpy(out_pixels, bg_pixels);

    // Evaluate all three declared materials and check 0-pixel-diff parity against effect_ir.
    const regions = [_]struct { id: u8, rect: [4]f32 }{
        .{ .id = DemoPack.idOf("rect"), .rect = .{ 12, 16, 64, 52 } },
        .{ .id = DemoPack.idOf("squircle"), .rect = .{ 88, 16, 64, 52 } },
        .{ .id = DemoPack.idOf("glass"), .rect = .{ 164, 16, 64, 52 } },
    };
    for (regions) |entry| {
        const rep = try DemoPack.verifyParity(entry.id, entry.rect, null, &bg_fb, &pack_fb, &ref_fb);
        if (!rep.ok()) return error.MaterialParityMismatch;
        try DemoPack.evalCpu(entry.id, entry.rect, null, &bg_fb, &out_fb);
    }

    // Solve anchored overlays near all four edges inside safe-area bounds.
    const bounds: burin.AnchorBounds = .{
        .viewport_w = @floatFromInt(VIEW_W),
        .viewport_h = @floatFromInt(VIEW_H),
        .safe_area = .{ 12.0, 10.0, 14.0, 10.0 },
        .margin = 4.0,
    };
    const anchors = [_]struct { rect: [4]f32, placement: burin.AnchorPlacement }{
        .{ .rect = .{ 16, 120, 44, 20 }, .placement = .bottom_start },
        .{ .rect = .{ 184, 120, 40, 20 }, .placement = .bottom_end },
        .{ .rect = .{ 16, 20, 44, 20 }, .placement = .top_start },
        .{ .rect = .{ 184, 72, 40, 20 }, .placement = .right_center },
    };

    var overlay_insts: [anchors.len]burin.instance.Instance = undefined;
    for (anchors, 0..) |a, idx| {
        const solved = burin.anchored(a.rect, 72.0, 28.0, bounds, a.placement, .flip_and_clamp, 4.0);
        if (!solved.fits_safe_bounds) return error.AnchoredOverlayOverflow;
        overlay_insts[idx] = .{
            .rect = solved.rect,
            .radii = .{ 6, 6, 6, 6 },
            .fill_rgba = .{ 0.08, 0.14, 0.24, 0.92 },
            .border_rgba = .{ 0.35, 0.72, 0.96, 0.85 },
            .border_width = 1.0,
            .z_order = 20,
        };
        try DemoPack.evalCpu(DemoPack.idOf("squircle"), solved.rect, 6.0, &bg_fb, &out_fb);
    }

    const OverlayScene = struct {
        buf: [anchors.len]burin.instance.Instance,
        pub fn renderFrame(self: *@This(), _: u32) !burin.ui_verifier.MotionFrame {
            return .{
                .instances = self.buf[0..anchors.len],
                .tracked_node_id = 1,
                .is_animating = false,
            };
        }
    };
    overlay_insts[0].node_id = 1;
    var overlay_scene: OverlayScene = .{ .buf = overlay_insts };
    const mrep = try burin.ui_verifier.verifyMotionSequence(
        &overlay_scene,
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

    return std.hash.Wyhash.hash(0, out_pixels);
}

fn verifyShaderEmission() !void {
    var buf: [16384]u8 = undefined;

    var w = std.Io.Writer.fixed(&buf);
    try MinimalPack.emitWgsl(&w);
    if (std.mem.indexOf(u8, w.buffered(), "fn eval_mat_squircle(") == null) return error.MissingSquircleWgsl;
    if (std.mem.indexOf(u8, w.buffered(), "sample_backdrop_blur") != null) return error.DeadCodeBlurEmitted;

    w = std.Io.Writer.fixed(&buf);
    try DemoPack.emitWgsl(&w);
    if (std.mem.indexOf(u8, w.buffered(), "fn eval_mat_glass(") == null) return error.MissingGlassWgsl;
    if (std.mem.indexOf(u8, w.buffered(), "fn sample_backdrop_blur(") == null) return error.MissingBlurWgsl;

    w = std.Io.Writer.fixed(&buf);
    try DemoPack.emitMetal(&w);
    if (std.mem.indexOf(u8, w.buffered(), "eval_material_pack(") == null) return error.MissingMetalPack;

    w = std.Io.Writer.fixed(&buf);
    try DemoPack.emitWebGl2(&w);
    if (std.mem.indexOf(u8, w.buffered(), "evalMaterialPack(") == null) return error.MissingWebGl2Pack;
}

pub fn main() !void {
    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();

    try verifyShaderEmission();

    const pix_a = try gpa.alloc(u8, VIEW_W * VIEW_H * 4);
    defer gpa.free(pix_a);
    const pix_b = try gpa.alloc(u8, VIEW_W * VIEW_H * 4);
    defer gpa.free(pix_b);

    const hash_a = try renderFrame(gpa, pix_a);
    const hash_b = try renderFrame(gpa, pix_b);
    if (hash_a != hash_b) return error.NonDeterministicMaterialPack;

    std.debug.print(
        "material_pack_demo: ok (materials={d}, wgsl/metal/webgl2=verified, anchored_overlays=4, safe_area_violations=0, hash=0x{x:0>16})\n",
        .{ DemoPack.material_count, hash_a },
    );
}
