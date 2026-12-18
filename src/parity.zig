const std = @import("std");
const assert = std.debug.assert;
const cpu_raster = @import("cpu_raster.zig");
const instance = @import("instance.zig");
const atlas_mod = @import("atlas.zig");
const image_atlas_mod = @import("image_atlas.zig");
const shader_gen = @import("shader_gen.zig");
const wgsl_eval = @import("wgsl_eval.zig");
const theme = @import("theme.zig");

pub const ParityReport = struct {
    total_pixels: u32,
    mismatched_pixels: u32,
    max_channel_delta: u8,
    mean_abs_error: f64,
    passed: bool,
};

/// Compares a reference framebuffer (CPU oracle) against a candidate framebuffer (GPU readback or replay).
/// Zero heap allocations.
pub fn compareFramebuffers(
    reference: *const cpu_raster.Framebuffer,
    candidate: *const cpu_raster.Framebuffer,
    max_channel_delta_allowed: u8,
    max_mismatch_ratio: f64,
) ParityReport {
    assert(reference.width == candidate.width);
    assert(reference.height == candidate.height);
    assert(reference.pixels.len == candidate.pixels.len);
    assert(max_mismatch_ratio >= 0.0 and max_mismatch_ratio <= 1.0);

    const total_pixels: u32 = reference.width * reference.height;
    var mismatched: u32 = 0;
    var max_delta: u8 = 0;
    var sum_abs_err: u64 = 0;

    var i: usize = 0;
    while (i < reference.pixels.len) : (i += 4) {
        var pix_max: u8 = 0;
        var c: usize = 0;
        while (c < 4) : (c += 1) {
            const a = reference.pixels[i + c];
            const b = candidate.pixels[i + c];
            const d: u8 = if (a >= b) a - b else b - a;
            if (d > pix_max) pix_max = d;
            sum_abs_err += d;
        }
        if (pix_max > max_delta) max_delta = pix_max;
        if (pix_max > max_channel_delta_allowed) {
            mismatched += 1;
        }
    }

    const ratio: f64 = if (total_pixels > 0)
        @as(f64, @floatFromInt(mismatched)) / @as(f64, @floatFromInt(total_pixels))
    else
        0.0;
    const mae: f64 = if (reference.pixels.len > 0)
        @as(f64, @floatFromInt(sum_abs_err)) / @as(f64, @floatFromInt(reference.pixels.len))
    else
        0.0;

    return .{
        .total_pixels = total_pixels,
        .mismatched_pixels = mismatched,
        .max_channel_delta = max_delta,
        .mean_abs_error = mae,
        .passed = ratio <= max_mismatch_ratio,
    };
}

/// Parses and executes a WGSL uber-shader source directly on CPU against `instances`,
/// renders the same scene through `cpu_raster.rasterizeWithAtlases`, and returns
/// the differential pixel parity report.
pub fn verifyWgslSourceParity(
    prog: *wgsl_eval.WgslProgram,
    wgsl_src: []const u8,
    width: u32,
    height: u32,
    ref_pixels: []u8,
    cand_pixels: []u8,
    instances: []const instance.Instance,
    clear_color: theme.Color,
    glyph_atlas: ?*const atlas_mod.GlyphAtlas,
    image_atlas: ?*const image_atlas_mod.ImageAtlas,
    max_channel_delta_allowed: u8,
    max_mismatch_ratio: f64,
) !ParityReport {
    const needed_bytes: usize = @as(usize, width) * @as(usize, height) * 4;
    const ref_len = @max(ref_pixels.len, needed_bytes);
    const cand_len = @max(cand_pixels.len, needed_bytes);
    if (ref_pixels.len > 0 and cand_pixels.len > 0) {
        const ref_start = @intFromPtr(ref_pixels.ptr);
        const ref_end = ref_start + ref_len;
        const cand_start = @intFromPtr(cand_pixels.ptr);
        const cand_end = cand_start + cand_len;
        if (ref_start < cand_end and cand_start < ref_end) return error.OverlappingBuffers;
    }
    if (wgsl_src.len > 0) {
        const src_start = @intFromPtr(wgsl_src.ptr);
        const src_end = src_start + wgsl_src.len;
        if (ref_pixels.len > 0) {
            const ref_start = @intFromPtr(ref_pixels.ptr);
            const ref_end = ref_start + ref_len;
            if (src_start < ref_end and ref_start < src_end) return error.OverlappingBuffers;
        }
        if (cand_pixels.len > 0) {
            const cand_start = @intFromPtr(cand_pixels.ptr);
            const cand_end = cand_start + cand_len;
            if (src_start < cand_end and cand_start < src_end) return error.OverlappingBuffers;
        }
    }
    try prog.parseInto(wgsl_src);
    var ref_fb = cpu_raster.Framebuffer.init(width, height, ref_pixels);
    var cand_fb = cpu_raster.Framebuffer.init(width, height, cand_pixels);
    cpu_raster.rasterizeWithAtlases(&ref_fb, instances, clear_color, glyph_atlas, image_atlas, null);
    try prog.rasterize(&cand_fb, instances, clear_color, glyph_atlas, image_atlas);
    return compareFramebuffers(&ref_fb, &cand_fb, max_channel_delta_allowed, max_mismatch_ratio);
}

test "differential parity check distinguishes exact match, small AA delta, and divergence" {
    var p1: [16 * 16 * 4]u8 = undefined;
    var p2: [16 * 16 * 4]u8 = undefined;
    var fb1 = cpu_raster.Framebuffer.init(16, 16, &p1);
    var fb2 = cpu_raster.Framebuffer.init(16, 16, &p2);
    fb1.clear(theme.DARK.bg);
    fb2.clear(theme.DARK.bg);

    const exact = compareFramebuffers(&fb1, &fb2, 0, 0.0);
    try std.testing.expect(exact.passed);
    try std.testing.expectEqual(@as(u8, 0), exact.max_channel_delta);

    fb2.pixels[0] +%= 1;
    const aa_ok = compareFramebuffers(&fb1, &fb2, 2, 0.0);
    try std.testing.expect(aa_ok.passed);
    try std.testing.expectEqual(@as(u8, 1), aa_ok.max_channel_delta);

    fb2.pixels[4] ^= 0xFF;
    const failed = compareFramebuffers(&fb1, &fb2, 2, 0.0);
    try std.testing.expect(!failed.passed);
    try std.testing.expectEqual(@as(u32, 1), failed.mismatched_pixels);
}

test "emitted WGSL discards bordered images with invalid UV spans and draws the next image" {
    const alloc = std.testing.allocator;
    const prog = try alloc.create(wgsl_eval.WgslProgram);
    defer alloc.destroy(prog);
    const ia = try alloc.create(image_atlas_mod.ImageAtlas);
    defer alloc.destroy(ia);
    ia.reset();
    const entry = try ia.uploadRgba(1, 1, &.{ 0, 255, 0, 255 });
    const max = std.math.floatMax(f32);
    const invalid = [_][4]f32{
        .{ 0, 0, 0, 1 },
        .{ 0, 0, 1, 0 },
        .{ 1, 0, 0, 1 },
        .{ 0, 1, 1, 0 },
        .{ -max, 0, max, 1 },
        .{ 0, -max, 1, max },
    };
    const valid_x = invalid.len * 5;
    const valid = image_atlas_mod.computeFittedImageQuad(.{ valid_x, 0, 3, 3 }, entry, .stretch).toInstance(
        0,
        @splat(1),
        .{ 1, 0, 0, 1 },
        1,
        null,
        0,
        0,
    );
    var scene: [invalid.len + 1]instance.Instance = @splat(valid);
    for (invalid, 0..) |uv, i| {
        scene[i].rect[0] = @floatFromInt(i * 5);
        scene[i].radii = uv;
    }

    const width = valid_x + 3;
    var ref: [width * 3 * 4]u8 = undefined;
    var cand: [ref.len]u8 = undefined;
    var buf: [24 * 1024]u8 = undefined;
    const src = try shader_gen.emitToBuf(.native_wgsl, &buf);
    const report = try verifyWgslSourceParity(prog, src, width, 3, &ref, &cand, &scene, @splat(0), null, ia, 0, 0);
    try std.testing.expect(report.passed);
    for (0..3) |y| {
        const row = cand[y * width * 4 ..][0 .. width * 4];
        try std.testing.expect(std.mem.allEqual(u8, row[0 .. valid_x * 4], 0));
        try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, row[valid_x * 4 ..][0..4]);
    }
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0, 255 }, cand[(width + valid_x + 1) * 4 ..][0..4]);

    // Sprite cells: emitted WGSL and the CPU oracle both keep magnified taps on the
    // cell's own texel centers, including one-texel cells and partial clips.
    const red = [4]u8{ 255, 0, 0, 255 };
    const blue = [4]u8{ 0, 0, 255, 255 };
    var sheet_px: [4 * 2 * 4]u8 = undefined;
    for (0..8) |i| sheet_px[i * 4 ..][0..4].* = if (i % 4 < 2) red else blue;
    const sheet = try ia.uploadRgba(4, 2, &sheet_px);
    var right = sheet.*;
    right.x += 2;
    right.w = 2;
    right.sprite = true;
    var one = (try ia.uploadRgba(2, 1, &(red ++ blue))).*;
    one.x += 1;
    one.w = 1;
    one.sprite = true;
    const sprites = [_]instance.Instance{
        image_atlas_mod.computeFittedImageQuad(.{ 0, 0, 20, 20 }, &right, .stretch).toInstance(0, @splat(1), @splat(0), 0, null, 0, 0),
        image_atlas_mod.computeFittedImageQuad(.{ 20, 0, 20, 20 }, &one, .stretch).toInstance(0, @splat(1), @splat(0), 0, null, 0, 1),
        image_atlas_mod.computeFittedImageQuad(.{ 40, 0, 20, 20 }, &right, .cover).toInstance(0, @splat(1), @splat(0), 0, .{ 40, 0, 7, 20 }, 0, 2),
    };
    var sprite_ref: [60 * 20 * 4]u8 = undefined;
    var sprite_cand: [sprite_ref.len]u8 = undefined;
    const sprite_report = try verifyWgslSourceParity(prog, src, 60, 20, &sprite_ref, &sprite_cand, &sprites, @splat(0), null, ia, 0, 0);
    try std.testing.expect(sprite_report.passed);
    for (0..20) |y| {
        for (0..47) |x| try std.testing.expectEqualSlices(u8, &blue, sprite_cand[(y * 60 + x) * 4 ..][0..4]);
    }

    // Raw image callers may leave legacy data in shadow_rgba. Without FLAG_IMAGE_TAPS
    // both paths ignore it; a span pinning t to [0.4, 0.6] would blend the edge columns.
    var legacy = image_atlas_mod.computeFittedImageQuad(.{ 0, 0, 20, 20 }, sheet, .stretch).toInstance(0, @splat(1), @splat(0), 0, null, 0, 0);
    legacy.shadow_rgba = @splat(0.4);
    var legacy_ref: [20 * 20 * 4]u8 = undefined;
    var legacy_cand: [legacy_ref.len]u8 = undefined;
    const legacy_report = try verifyWgslSourceParity(prog, src, 20, 20, &legacy_ref, &legacy_cand, &.{legacy}, @splat(0), null, ia, 0, 0);
    try std.testing.expect(legacy_report.passed);
    for (0..20) |y| {
        try std.testing.expectEqualSlices(u8, &red, legacy_cand[(y * 20) * 4 ..][0..4]);
        try std.testing.expectEqualSlices(u8, &blue, legacy_cand[(y * 20 + 19) * 4 ..][0..4]);
    }

    // Turn the UV discard into a visible return. A host-side skip would hide it.
    const guard = std.mem.indexOf(u8, src, "let half_uv_span") orelse return error.TestUnexpectedResult;
    const pos = std.mem.indexOfPos(u8, src, guard, "discard;") orelse return error.TestUnexpectedResult;
    var probe_buf: [24 * 1024]u8 = undefined;
    const probe = try std.fmt.bufPrint(&probe_buf, "{s}return inst.border_rgba;{s}", .{ src[0..pos], src[pos + "discard;".len ..] });
    try prog.parseInto(probe);
    var fb = cpu_raster.Framebuffer.init(width, 3, &cand);
    try prog.rasterize(&fb, &scene, @splat(0), null, ia);
    for (0..invalid.len) |i| {
        const center = (width + i * 5 + 1) * 4;
        try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, cand[center..][0..4]);
    }
}

test "emitted native WGSL matches CPU oracle pixel-for-pixel across shadows, gradients, specular rim, arcs, segments, glows, and images" {
    const alloc = std.testing.allocator;
    const wgsl_buf = try alloc.alloc(u8, 24 * 1024);
    defer alloc.free(wgsl_buf);
    const wgsl_src = try shader_gen.emitToBuf(.native_wgsl, wgsl_buf);

    const prog = try alloc.create(wgsl_eval.WgslProgram);
    defer alloc.destroy(prog);

    const ga = try alloc.create(atlas_mod.GlyphAtlas);
    defer alloc.destroy(ga);
    ga.reset();
    const glyph_a = try ga.getOrRasterize('A', 16);

    const ia = try alloc.create(image_atlas_mod.ImageAtlas);
    defer alloc.destroy(ia);
    ia.reset();
    var tex_rgba: [4 * 4 * 4]u8 = undefined;
    for (0..16) |ti| {
        tex_rgba[ti * 4 + 0] = @intCast(60 + (ti % 4) * 55);
        tex_rgba[ti * 4 + 1] = @intCast(90 + (ti / 4) * 45);
        tex_rgba[ti * 4 + 2] = 220;
        tex_rgba[ti * 4 + 3] = 255;
    }
    const img_entry = try ia.uploadRgba(4, 4, &tex_rgba);

    const W: u32 = 96;
    const H: u32 = 64;
    const ref_px = try alloc.alloc(u8, W * H * 4);
    defer alloc.free(ref_px);
    const cand_px = try alloc.alloc(u8, W * H * 4);
    defer alloc.free(cand_px);

    const scene = [_]instance.Instance{
        // 1. Rounded card with drop shadow + Porter-Duff translucent border.
        .{
            .rect = .{ 8, 8, 34, 22 },
            .radii = .{ 5, 5, 5, 5 },
            .fill_rgba = .{ 0.14, 0.22, 0.38, 1.0 },
            .border_rgba = .{ 0.35, 0.78, 1.0, 0.75 },
            .border_width = 2.0,
            .shadow_rgba = .{ 0.0, 0.0, 0.0, 0.55 },
            .shadow_blur = 6.0,
            .shadow_offset_x = 2.0,
            .shadow_offset_y = 3.0,
            .kind = @backingInt(instance.Kind.rect),
        },
        // 2. Angled linear gradient rect with specular rim.
        .{
            .rect = .{ 50, 8, 36, 20 },
            .radii = .{ 6, 6, 6, 6 },
            .fill_rgba = .{ 0.92, 0.28, 0.36, 1.0 },
            .border_rgba = .{ 0.22, 0.58, 0.98, 1.0 },
            .shadow_offset_x = 0.65,
            .kind = @backingInt(instance.Kind.rect),
            .flags = instance.Instance.FLAG_GRADIENT | instance.Instance.FLAG_SPECULAR_RIM,
        },
        // 3. Radial arc with halo glow (source-over compositing).
        .{
            .rect = .{ 24, 48, 10, 3.0 },
            .radii = .{ 0.2, 4.2, 4.0, 0.0 },
            .fill_rgba = .{ 0.20, 0.90, 0.62, 1.0 },
            .shadow_rgba = .{ 0.20, 0.90, 0.62, 0.45 },
            .kind = @backingInt(instance.Kind.arc),
        },
        // 4. Line segment with glow (source-over compositing).
        .{
            .rect = .{ 44, 54, 68, 38 },
            .fill_rgba = .{ 0.98, 0.78, 0.24, 1.0 },
            .shadow_rgba = .{ 0.98, 0.50, 0.15, 0.40 },
            .border_width = 2.5,
            .shadow_blur = 3.0,
            .kind = @backingInt(instance.Kind.segment),
        },
        // A finite pair of endpoints can overflow when subtracted. The
        // entire image, including its border, must be skipped without
        // aborting the valid image that follows it.
        .{
            .rect = .{ 74, 4, 16, 16 },
            .radii = .{ -std.math.floatMax(f32), 0, std.math.floatMax(f32), 1 },
            .fill_rgba = .{ 1.0, 1.0, 1.0, 1.0 },
            .border_rgba = .{ 1.0, 0.0, 0.0, 1.0 },
            .border_width = 2.0,
            .kind = @backingInt(instance.Kind.image),
        },
        // 5. Rounded RGBA8 image with border.
        .{
            .rect = .{ 74, 38, 16, 16 },
            .radii = .{
                @floatFromInt(img_entry.x),
                @floatFromInt(img_entry.y),
                @floatFromInt(img_entry.x + img_entry.w),
                @floatFromInt(img_entry.y + img_entry.h),
            },
            .fill_rgba = .{ 1.0, 1.0, 1.0, 1.0 },
            .border_rgba = .{ 1.0, 1.0, 1.0, 0.65 },
            .border_width = 1.5,
            .shadow_offset_x = 3.0,
            .kind = @backingInt(instance.Kind.image),
        },
        // 6. Rasterized glyph from GlyphAtlas (linear-light sRGB compositing parity).
        .{
            .rect = .{ 12, 12, @floatFromInt(glyph_a.width), @floatFromInt(glyph_a.height) },
            .radii = .{
                @floatFromInt(glyph_a.atlas_x),
                @floatFromInt(glyph_a.atlas_y),
                @floatFromInt(glyph_a.atlas_x + glyph_a.width),
                @floatFromInt(glyph_a.atlas_y + glyph_a.height),
            },
            .fill_rgba = .{ 0.96, 0.97, 1.0, 1.0 },
            .kind = @backingInt(instance.Kind.glyph),
        },
        // 7. Radial glow (source-over compositing; reserved FLAG_ADDITIVE bit ignored identically).
        .{
            .rect = .{ 44, 34, 18, 18 },
            .fill_rgba = .{ 0.30, 0.85, 1.0, 0.65 },
            .kind = @backingInt(instance.Kind.glow),
            .flags = instance.Instance.FLAG_ADDITIVE,
        },
        // 8. Fractional clip rect parity.
        .{
            .rect = .{ 8, 8, 40, 28 },
            .radii = .{ 3, 3, 3, 3 },
            .fill_rgba = .{ 0.18, 0.72, 0.56, 0.55 },
            .clip_rect = .{ 10.7, 10.7, 30.6, 20.6 },
            .kind = @backingInt(instance.Kind.rect),
            .flags = instance.Instance.FLAG_CLIP_ENABLED,
        },
        // 9. Zero-size clip rect must discard all pixels.
        .{
            .rect = .{ 2, 2, 20, 20 },
            .fill_rgba = .{ 1.0, 0.0, 0.0, 1.0 },
            .clip_rect = .{ 4.0, 4.0, 0.0, 10.0 },
            .kind = @backingInt(instance.Kind.rect),
            .flags = instance.Instance.FLAG_CLIP_ENABLED,
        },
        // 10. Zero-size image rect must discard all pixels.
        .{
            .rect = .{ 10.5, 10.5, 0.0, 0.0 },
            .radii = .{ 0.0, 0.0, 4.0, 4.0 },
            .fill_rgba = .{ 1.0, 1.0, 1.0, 1.0 },
            .kind = @backingInt(instance.Kind.image),
        },
    };

    const rep = try verifyWgslSourceParity(
        prog,
        wgsl_src,
        W,
        H,
        ref_px,
        cand_px,
        &scene,
        theme.DARK.bg,
        ga,
        ia,
        2,
        0.005,
    );
    try std.testing.expect(rep.passed);
    try std.testing.expect(rep.max_channel_delta <= 2);

    // Fault-injection check: corrupting FLAG_GRADIENT in WGSL must fail parity immediately.
    const broken = try alloc.dupe(u8, wgsl_src);
    defer alloc.free(broken);
    const needle = "const FLAG_GRADIENT: u32 = 2u;";
    const pos = std.mem.indexOf(u8, broken, needle) orelse return error.TestUnexpectedResult;
    @memcpy(broken[pos .. pos + needle.len], "const FLAG_GRADIENT: u32 = 8u;");

    const bad_rep = try verifyWgslSourceParity(
        prog,
        broken,
        W,
        H,
        ref_px,
        cand_px,
        &scene,
        theme.DARK.bg,
        ga,
        ia,
        2,
        0.005,
    );
    try std.testing.expect(!bad_rep.passed);
    try std.testing.expect(bad_rep.mismatched_pixels > 100);
}

test "per-corner asymmetric radii match CPU oracle and emitted native WGSL pixel-for-pixel" {
    const alloc = std.testing.allocator;
    const wgsl_buf = try alloc.alloc(u8, 24 * 1024);
    defer alloc.free(wgsl_buf);
    const wgsl_src = try shader_gen.emitToBuf(.native_wgsl, wgsl_buf);

    const prog = try alloc.create(wgsl_eval.WgslProgram);
    defer alloc.destroy(prog);

    const W: u32 = 64;
    const H: u32 = 64;
    const ref_px = try alloc.alloc(u8, W * H * 4);
    defer alloc.free(ref_px);
    const cand_px = try alloc.alloc(u8, W * H * 4);
    defer alloc.free(cand_px);

    const bg: theme.Color = .{ 0.05, 0.07, 0.11, 1.0 };
    const scene = [_]instance.Instance{
        .{
            .rect = .{ 8, 8, 48, 48 },
            .radii = .{ 16, 0, 16, 0 },
            .fill_rgba = .{ 0.90, 0.35, 0.20, 1.0 },
            .border_rgba = .{ 0.98, 0.85, 0.40, 0.85 },
            .border_width = 2.0,
            .shadow_rgba = .{ 0.0, 0.0, 0.0, 0.45 },
            .shadow_blur = 4.0,
            .shadow_offset_x = 1.0,
            .shadow_offset_y = 2.0,
            .kind = @backingInt(instance.Kind.rect),
        },
    };

    const rep = try verifyWgslSourceParity(
        prog,
        wgsl_src,
        W,
        H,
        ref_px,
        cand_px,
        &scene,
        bg,
        null,
        null,
        1,
        0.0,
    );
    try std.testing.expect(rep.passed);
    try std.testing.expectEqual(@as(u32, 0), rep.mismatched_pixels);

    // TL (9,9) & BR (54,54) are rounded away (radius=16), while TR (54,9) & BL (9,54) are sharp (radius=0).
    const tl_off = (9 * W + 9) * 4;
    const tr_off = (9 * W + 54) * 4;
    const br_off = (54 * W + 54) * 4;
    const bl_off = (54 * W + 9) * 4;
    try std.testing.expect(ref_px[tr_off + 0] > 200);
    try std.testing.expect(ref_px[bl_off + 0] > 200);
    try std.testing.expect(ref_px[tl_off + 0] < 40);
    try std.testing.expect(ref_px[br_off + 0] < 40);
}
