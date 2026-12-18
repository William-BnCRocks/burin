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

/// Compares a sub-rectangle `[x0, x1) x [y0, y1)` of two framebuffers without heap allocation.
pub fn compareFramebufferRegion(
    reference: *const cpu_raster.Framebuffer,
    candidate: *const cpu_raster.Framebuffer,
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,
    max_channel_delta_allowed: u8,
    max_mismatch_ratio: f64,
) ParityReport {
    assert(reference.width == candidate.width);
    assert(reference.height == candidate.height);
    assert(reference.pixels.len == candidate.pixels.len);
    assert(x0 <= x1 and x1 <= reference.width);
    assert(y0 <= y1 and y1 <= reference.height);
    assert(max_mismatch_ratio >= 0.0 and max_mismatch_ratio <= 1.0);

    const total_pixels: u32 = (x1 - x0) * (y1 - y0);
    var mismatched: u32 = 0;
    var max_delta: u8 = 0;
    var sum_abs_err: u64 = 0;

    var py: u32 = y0;
    while (py < y1) : (py += 1) {
        const row_base: usize = @as(usize, py) * @as(usize, reference.width) * 4;
        var px: u32 = x0;
        while (px < x1) : (px += 1) {
            const off = row_base + @as(usize, px) * 4;
            var pix_max: u8 = 0;
            for (0..4) |c| {
                const a = reference.pixels[off + c];
                const b = candidate.pixels[off + c];
                const d: u8 = if (a >= b) a - b else b - a;
                if (d > pix_max) pix_max = d;
                sum_abs_err += d;
            }
            if (pix_max > max_delta) max_delta = pix_max;
            if (pix_max > max_channel_delta_allowed) {
                mismatched += 1;
            }
        }
    }

    const ratio: f64 = if (total_pixels > 0)
        @as(f64, @floatFromInt(mismatched)) / @as(f64, @floatFromInt(total_pixels))
    else
        0.0;
    const total_channels: usize = @as(usize, total_pixels) * 4;
    const mae: f64 = if (total_channels > 0)
        @as(f64, @floatFromInt(sum_abs_err)) / @as(f64, @floatFromInt(total_channels))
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

/// Converts straight RGBA8 pixels (`cpu_raster.Framebuffer` layout) into premultiplied RGBA8
/// for direct comparison against GPU `RGBA8Unorm` premultiplied render-target readbacks.
pub fn straightToPremulRgba8(src: []const u8, dst: []u8) void {
    assert(src.len == dst.len);
    assert(src.len % 4 == 0);
    var off: usize = 0;
    while (off < src.len) : (off += 4) {
        const a = @as(f64, @floatFromInt(src[off + 3])) / 255.0;
        dst[off + 0] = @intFromFloat(@round(@as(f64, @floatFromInt(src[off + 0])) * a));
        dst[off + 1] = @intFromFloat(@round(@as(f64, @floatFromInt(src[off + 1])) * a));
        dst[off + 2] = @intFromFloat(@round(@as(f64, @floatFromInt(src[off + 2])) * a));
        dst[off + 3] = src[off + 3];
    }
}

fn clamp01F64(x: f64) f64 {
    return std.math.clamp(x, 0.0, 1.0);
}

fn sdRoundedBoxF64(px: f64, py: f64, bx: f64, by: f64, r: f64) f64 {
    const qx = @abs(px) - bx + r;
    const qy = @abs(py) - by + r;
    const mx = @max(qx, 0.0);
    const my = @max(qy, 0.0);
    return @sqrt(mx * mx + my * my) + @min(@max(qx, qy), 0.0) - r;
}

fn sdRoundedBox4F64(px: f64, py: f64, bx: f64, by: f64, radii: [4]f64) f64 {
    const r = if (px > 0.0)
        (if (py > 0.0) radii[2] else radii[1])
    else
        (if (py > 0.0) radii[3] else radii[0]);
    return sdRoundedBoxF64(px, py, bx, by, r);
}

fn porterDuffOverStraightF64(dst: [4]f64, src: [4]f64, cov: f64) [4]f64 {
    const sa = clamp01F64(src[3] * cov);
    if (sa <= 0.0001) return dst;
    const inv_sa = 1.0 - sa;
    const out_a = sa + dst[3] * inv_sa;
    if (out_a <= 0.0001) return .{ 0.0, 0.0, 0.0, 0.0 };
    return .{
        (src[0] * sa + dst[0] * dst[3] * inv_sa) / out_a,
        (src[1] * sa + dst[1] * dst[3] * inv_sa) / out_a,
        (src[2] * sa + dst[2] * dst[3] * inv_sa) / out_a,
        out_a,
    };
}

fn sampleImageAtlasBilinearF64(ia: *const image_atlas_mod.ImageAtlas, u: f64, v: f64) [4]f64 {
    const max_x: f64 = @floatFromInt(image_atlas_mod.IMG_ATLAS_W - 1);
    const max_y: f64 = @floatFromInt(image_atlas_mod.IMG_ATLAS_H - 1);
    const px = std.math.clamp(u - 0.5, 0.0, max_x);
    const py = std.math.clamp(v - 0.5, 0.0, max_y);
    const x0: usize = @intFromFloat(@floor(px));
    const y0: usize = @intFromFloat(@floor(py));
    const x1: usize = @min(x0 + 1, image_atlas_mod.IMG_ATLAS_W - 1);
    const y1: usize = @min(y0 + 1, image_atlas_mod.IMG_ATLAS_H - 1);
    const wx = px - @as(f64, @floatFromInt(x0));
    const wy = py - @as(f64, @floatFromInt(y0));
    const w: usize = image_atlas_mod.IMG_ATLAS_W;
    const o00 = (y0 * w + x0) * 4;
    const o10 = (y0 * w + x1) * 4;
    const o01 = (y1 * w + x0) * 4;
    const o11 = (y1 * w + x1) * 4;
    var out: [4]f64 = undefined;
    for (0..4) |c| {
        const c00: f64 = @floatFromInt(ia.pixels[o00 + c]);
        const c10: f64 = @floatFromInt(ia.pixels[o10 + c]);
        const c01: f64 = @floatFromInt(ia.pixels[o01 + c]);
        const c11: f64 = @floatFromInt(ia.pixels[o11 + c]);
        const top = c00 + (c10 - c00) * wx;
        const bot = c01 + (c11 - c01) * wx;
        out[c] = (top + (bot - top) * wy) / 255.0;
    }
    return out;
}

/// Independent single-pass continuous `f64` premultiplied reference rasterizer for `.rect` and `.image`
/// scenes (including W3C multiply compositing). Evaluates the exact mathematical compositing chain in
/// continuous premultiplied space without intermediate 8-bit UNORM quantization or two-pass splitting,
/// then rounds once to premultiplied RGBA8.
pub fn rasterizeContinuousPremulRef(
    fb: *cpu_raster.Framebuffer,
    instances: []const instance.Instance,
    clear_color: theme.Color,
    image_atlas: ?*const image_atlas_mod.ImageAtlas,
) !void {
    return rasterizeContinuousPremulRefOps(fb, null, instances, clear_color, image_atlas);
}

/// Per-pixel count of blend operations that changed the continuous reference.
pub const BlendOps = struct {
    normal: u8 = 0,
    multiply: u8 = 0,
};

fn physicalReferenceInstance(raw: *const instance.Instance, scale: f32) ?instance.Instance {
    if (scale == 1) return raw.*;
    return cpu_raster.tryScaleInstanceForFb(raw, scale);
}

/// `rasterizeContinuousPremulRef` that also records, per pixel, how many normal and multiply
/// operations contributed. `ops` must hold `fb.width * fb.height` entries when non-null.
pub fn rasterizeContinuousPremulRefOps(
    fb: *cpu_raster.Framebuffer,
    ops: ?[]BlendOps,
    instances: []const instance.Instance,
    clear_color: theme.Color,
    image_atlas: ?*const image_atlas_mod.ImageAtlas,
) !void {
    if (ops) |o| assert(o.len == @as(usize, fb.width) * @as(usize, fb.height));
    for (instances) |*raw| {
        if (raw.kind == @backingInt(instance.Kind.rect)) {
            const inst = physicalReferenceInstance(raw, fb.scale_factor) orelse continue;
            if ((inst.flags & (instance.Instance.FLAG_GRADIENT | instance.Instance.FLAG_SPECULAR_RIM)) != 0) {
                return error.UnsupportedReferenceFeature;
            }
            if (inst.shadow_rgba[3] > 0.001 and inst.shadow_blur > 0.001) {
                return error.UnsupportedReferenceFeature;
            }
        } else if (raw.kind != @backingInt(instance.Kind.image)) {
            return error.UnsupportedReferenceKind;
        }
    }

    const ca = clamp01F64(@as(f64, clear_color[3]));
    const clear_pm = [4]f64{
        clamp01F64(@as(f64, clear_color[0])) * ca,
        clamp01F64(@as(f64, clear_color[1])) * ca,
        clamp01F64(@as(f64, clear_color[2])) * ca,
        ca,
    };

    var py: u32 = 0;
    while (py < fb.height) : (py += 1) {
        const sy = @as(f64, @floatFromInt(py)) + 0.5;
        const row_off: usize = @as(usize, py) * @as(usize, fb.width) * 4;
        var px: u32 = 0;
        while (px < fb.width) : (px += 1) {
            const sx = @as(f64, @floatFromInt(px)) + 0.5;
            var acc = clear_pm;
            var pix_ops: BlendOps = .{};

            for (instances) |*raw| {
                // Share only the logical-to-physical geometry conversion. Keep the
                // unit-scale path free of repeated validation for every pixel.
                const inst = physicalReferenceInstance(raw, fb.scale_factor) orelse continue;
                const rx: f64 = inst.rect[0];
                const ry: f64 = inst.rect[1];
                const rw: f64 = inst.rect[2];
                const rh: f64 = inst.rect[3];
                if (rw <= 0.0 or rh <= 0.0) continue;
                if (sx < rx - 2.0 or sx > rx + rw + 2.0 or sy < ry - 2.0 or sy > ry + rh + 2.0) continue;

                if (inst.clipEnabled()) {
                    const cx0: f64 = inst.clip_rect[0];
                    const cy0: f64 = inst.clip_rect[1];
                    const cw: f64 = inst.clip_rect[2];
                    const ch: f64 = inst.clip_rect[3];
                    if (cw <= 0.0 or ch <= 0.0 or sx < cx0 or sy < cy0 or sx > cx0 + cw or sy > cy0 + ch) continue;
                }

                const half_w = rw * 0.5;
                const half_h = rh * 0.5;
                const cx = rx + half_w;
                const cy = ry + half_h;

                if (inst.kind == @backingInt(instance.Kind.rect)) {
                    const max_r = @min(half_w, half_h);
                    const r4 = [4]f64{
                        std.math.clamp(@as(f64, inst.radii[0]), 0.0, max_r),
                        std.math.clamp(@as(f64, inst.radii[1]), 0.0, max_r),
                        std.math.clamp(@as(f64, inst.radii[2]), 0.0, max_r),
                        std.math.clamp(@as(f64, inst.radii[3]), 0.0, max_r),
                    };
                    const sd = sdRoundedBox4F64(sx - cx, sy - cy, half_w, half_h, r4);
                    const fill_cov = clamp01F64(0.5 - sd);
                    var out_col = [4]f64{ 0.0, 0.0, 0.0, 0.0 };
                    const fill_rgba = [4]f64{ inst.fill_rgba[0], inst.fill_rgba[1], inst.fill_rgba[2], inst.fill_rgba[3] };
                    if (fill_cov > 0.001 and fill_rgba[3] > 0.001) {
                        out_col = porterDuffOverStraightF64(out_col, fill_rgba, fill_cov);
                    }
                    if (inst.border_width > 0.001 and inst.border_rgba[3] > 0.001 and fill_cov > 0.001) {
                        const inner_cov = clamp01F64(0.5 - (sd + @as(f64, inst.border_width)));
                        const ring_cov = @max(0.0, fill_cov - inner_cov);
                        if (ring_cov > 0.001) {
                            const border_rgba = [4]f64{ inst.border_rgba[0], inst.border_rgba[1], inst.border_rgba[2], inst.border_rgba[3] };
                            out_col = porterDuffOverStraightF64(out_col, border_rgba, ring_cov);
                        }
                    }
                    if (out_col[3] <= 0.001) continue;
                    const sa = clamp01F64(out_col[3]);
                    for (0..3) |c| {
                        const sp = clamp01F64(out_col[c]) * sa;
                        acc[c] = sp + acc[c] * (1.0 - sa);
                    }
                    acc[3] = sa + acc[3] * (1.0 - sa);
                    pix_ops.normal +|= 1;
                } else {
                    const uv_min_x: f64 = inst.radii[0];
                    const uv_min_y: f64 = inst.radii[1];
                    const uv_max_x: f64 = inst.radii[2];
                    const uv_max_y: f64 = inst.radii[3];
                    if (!(uv_max_x > uv_min_x and uv_max_y > uv_min_y) or !std.math.isFinite(uv_max_x - uv_min_x) or !std.math.isFinite(uv_max_y - uv_min_y)) continue;
                    const r = std.math.clamp(@as(f64, inst.shadow_offset_x), 0.0, @min(half_w, half_h));
                    const sd = sdRoundedBoxF64(sx - cx, sy - cy, half_w, half_h, r);
                    const cov = clamp01F64(0.5 - sd);
                    if (cov <= 0.001) continue;
                    // Limits are distances from the fitted quad edges, before
                    // mapping through the (possibly cropped) atlas UV box.
                    const taps: [4]f32 = if (inst.flags & instance.Instance.FLAG_IMAGE_TAPS != 0) inst.shadow_rgba else @splat(0);
                    const tx = @min(@max(clamp01F64((sx - rx) / rw), taps[0]), 1.0 - @as(f64, taps[2]));
                    const ty = @min(@max(clamp01F64((sy - ry) / rh), taps[1]), 1.0 - @as(f64, taps[3]));
                    const sampled = if (image_atlas) |ia|
                        sampleImageAtlasBilinearF64(ia, uv_min_x + (uv_max_x - uv_min_x) * tx, uv_min_y + (uv_max_y - uv_min_y) * ty)
                    else
                        [4]f64{ 1.0, 1.0, 1.0, 1.0 };
                    const col = [4]f64{
                        sampled[0] * @as(f64, inst.fill_rgba[0]),
                        sampled[1] * @as(f64, inst.fill_rgba[1]),
                        sampled[2] * @as(f64, inst.fill_rgba[2]),
                        sampled[3] * @as(f64, inst.fill_rgba[3]),
                    };
                    var out_col = porterDuffOverStraightF64(.{ 0.0, 0.0, 0.0, 0.0 }, col, cov);
                    if (inst.border_width > 0.001 and inst.border_rgba[3] > 0.001) {
                        const inner_cov = clamp01F64(0.5 - (sd + @as(f64, inst.border_width)));
                        const ring_cov = @max(0.0, cov - inner_cov);
                        if (ring_cov > 0.001) {
                            const border_rgba = [4]f64{ inst.border_rgba[0], inst.border_rgba[1], inst.border_rgba[2], inst.border_rgba[3] };
                            out_col = porterDuffOverStraightF64(out_col, border_rgba, ring_cov);
                        }
                    }
                    const sa = clamp01F64(out_col[3]);
                    if (sa <= 0.0001) continue;
                    if (inst.multiplyBlendEnabled()) {
                        const da = acc[3];
                        for (0..3) |c| {
                            const sp = clamp01F64(out_col[c]) * sa;
                            const dp = acc[c];
                            acc[c] = sp * dp + sp * (1.0 - da) + dp * (1.0 - sa);
                        }
                        acc[3] = sa + da * (1.0 - sa);
                        pix_ops.multiply +|= 1;
                    } else {
                        for (0..3) |c| {
                            const sp = clamp01F64(out_col[c]) * sa;
                            acc[c] = sp + acc[c] * (1.0 - sa);
                        }
                        acc[3] = sa + acc[3] * (1.0 - sa);
                        pix_ops.normal +|= 1;
                    }
                }
            }

            if (ops) |o| o[@as(usize, py) * @as(usize, fb.width) + px] = pix_ops;
            const pix_off = row_off + @as(usize, px) * 4;
            for (0..4) |c| {
                fb.pixels[pix_off + c] = @intFromFloat(@round(clamp01F64(acc[c]) * 255.0));
            }
        }
    }
}

pub const BlendBudgetReport = struct {
    total_pixels: u32,
    over_budget_pixels: u32,
    max_channel_delta: u8,
    /// Largest channel delta beyond the pixel's budget (0 when every pixel is within budget).
    max_excess: u8,
    /// Largest channel delta among pixels touched by 0, 1, and 2+ multiply operations.
    max_delta_by_multiply: [3]u8,
    mean_abs_error: f64,
    passed: bool,
};

/// Compares premultiplied RGBA8 `candidate` against the continuous premultiplied `reference`,
/// allowing at most 1 LSB per channel for each blend operation recorded in `ops`.
/// Pixels with no operation must match exactly.
pub fn compareBlendBudget(
    reference: *const cpu_raster.Framebuffer,
    candidate: *const cpu_raster.Framebuffer,
    ops: []const BlendOps,
) BlendBudgetReport {
    assert(reference.width == candidate.width);
    assert(reference.height == candidate.height);
    assert(reference.pixels.len == candidate.pixels.len);
    assert(ops.len * 4 == reference.pixels.len);

    var report: BlendBudgetReport = .{
        .total_pixels = reference.width * reference.height,
        .over_budget_pixels = 0,
        .max_channel_delta = 0,
        .max_excess = 0,
        .max_delta_by_multiply = .{ 0, 0, 0 },
        .mean_abs_error = 0.0,
        .passed = false,
    };
    var sum_abs_err: u64 = 0;
    for (ops, 0..) |op, i| {
        var pix_max: u8 = 0;
        for (0..4) |c| {
            const a = reference.pixels[i * 4 + c];
            const b = candidate.pixels[i * 4 + c];
            const d: u8 = if (a >= b) a - b else b - a;
            pix_max = @max(pix_max, d);
            sum_abs_err += d;
        }
        const budget: u8 = op.normal +| op.multiply;
        report.max_channel_delta = @max(report.max_channel_delta, pix_max);
        const class: usize = @min(op.multiply, 2);
        report.max_delta_by_multiply[class] = @max(report.max_delta_by_multiply[class], pix_max);
        if (pix_max > budget) {
            report.over_budget_pixels += 1;
            report.max_excess = @max(report.max_excess, pix_max - budget);
        }
    }
    if (reference.pixels.len > 0) {
        report.mean_abs_error = @as(f64, @floatFromInt(sum_abs_err)) / @as(f64, @floatFromInt(reference.pixels.len));
    }
    report.passed = report.over_budget_pixels == 0;
    return report;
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

test "two-pass 8-bit UNORM GPU multiply quantization error stays strictly bounded across semitransparent alpha" {
    const samples = [_]u8{ 0, 1, 4, 16, 51, 85, 128, 170, 204, 240, 255 };
    var max_pm_err_all: u8 = 0;
    var max_pm_err_opaque_dst: u8 = 0;
    var max_straight_err_half_alpha: u8 = 0;

    for (samples) |ab_u8| {
        const ab = @as(f64, @floatFromInt(ab_u8)) / 255.0;
        for (samples) |cb_u8| {
            const cb = @as(f64, @floatFromInt(cb_u8)) / 255.0;
            // Stored premultiplied 8-bit UNORM destination pixel.
            const dp_u8: u8 = @intFromFloat(@round(cb * ab * 255.0));
            const dp = @as(f64, @floatFromInt(dp_u8)) / 255.0;
            for (samples) |as_u8| {
                const as = @as(f64, @floatFromInt(as_u8)) / 255.0;
                for (samples) |cs_u8| {
                    const cs = @as(f64, @floatFromInt(cs_u8)) / 255.0;
                    const sp = cs * as;

                    // Exact single-pass continuous multiply over stored premultiplied (dp, ab).
                    const exact_pm = sp * dp + dp * (1.0 - as) + sp * (1.0 - ab);
                    const exact_a = as + ab * (1.0 - as);
                    const exact_pm_u8: u8 = @intFromFloat(@round(std.math.clamp(exact_pm, 0.0, 1.0) * 255.0));

                    // Two-pass 8-bit UNORM GPU blend:
                    // Pass 1: RGB = sp * dp + dp * (1 - as), A = ab
                    // Pass 2: RGB = sp * (1 - ab) + p1,      A = as + ab * (1 - as)
                    const p1_u8: u8 = @intFromFloat(@round(std.math.clamp(sp * dp + dp * (1.0 - as), 0.0, 1.0) * 255.0));
                    const p1 = @as(f64, @floatFromInt(p1_u8)) / 255.0;
                    const p2_u8: u8 = @intFromFloat(@round(std.math.clamp(sp * (1.0 - ab) + p1, 0.0, 1.0) * 255.0));
                    const a2_u8: u8 = @intFromFloat(@round(std.math.clamp(exact_a, 0.0, 1.0) * 255.0));

                    const pm_err: u8 = if (p2_u8 >= exact_pm_u8) p2_u8 - exact_pm_u8 else exact_pm_u8 - p2_u8;
                    if (pm_err > max_pm_err_all) max_pm_err_all = pm_err;
                    if (ab_u8 == 255 and pm_err > max_pm_err_opaque_dst) max_pm_err_opaque_dst = pm_err;

                    if (a2_u8 >= 128) {
                        const exact_s_u8: u8 = @intFromFloat(@round(std.math.clamp(exact_pm / exact_a, 0.0, 1.0) * 255.0));
                        const gpu_s_u8: u8 = @intFromFloat(@round(std.math.clamp((@as(f64, @floatFromInt(p2_u8)) / 255.0) / (@as(f64, @floatFromInt(a2_u8)) / 255.0), 0.0, 1.0) * 255.0));
                        const s_err: u8 = if (gpu_s_u8 >= exact_s_u8) gpu_s_u8 - exact_s_u8 else exact_s_u8 - gpu_s_u8;
                        if (s_err > max_straight_err_half_alpha) max_straight_err_half_alpha = s_err;
                    }
                }
            }
        }
    }

    // Two-pass UNORM8 introduces 0 LSB error on opaque backdrops and <= 1 LSB in premultiplied 8-bit everywhere.
    try std.testing.expectEqual(@as(u8, 0), max_pm_err_opaque_dst);
    try std.testing.expect(max_pm_err_all <= 1);
    try std.testing.expect(max_straight_err_half_alpha <= 3);
}

test "emitted WGSL two-pass multiply matches CPU oracle on mixed normal->multiply->normal, overlapping multiply, and translucent edges" {
    const alloc = std.testing.allocator;
    const wgsl_buf = try alloc.alloc(u8, 24 * 1024);
    defer alloc.free(wgsl_buf);
    const wgsl_src = try shader_gen.emitToBuf(.native_wgsl, wgsl_buf);

    const prog = try alloc.create(wgsl_eval.WgslProgram);
    defer alloc.destroy(prog);
    try prog.parseInto(wgsl_src);

    const ia = try alloc.create(image_atlas_mod.ImageAtlas);
    defer alloc.destroy(ia);
    ia.reset();

    const makeSolid = struct {
        fn upload(atlas: *image_atlas_mod.ImageAtlas, rgba: [4]u8) !image_atlas_mod.ImageEntry {
            var px: [4 * 4 * 4]u8 = undefined;
            for (0..16) |i| px[i * 4 ..][0..4].* = rgba;
            return (try atlas.uploadRgba(4, 4, &px)).*;
        }
    }.upload;

    const e_norm1 = try makeSolid(ia, .{ 51, 255, 204, 102 });
    const e_mul_a = try makeSolid(ia, .{ 153, 51, 255, 153 });
    const e_mul_b = try makeSolid(ia, .{ 102, 204, 51, 102 });
    const e_norm2 = try makeSolid(ia, .{ 255, 0, 51, 102 });

    const W: u32 = 32;
    const H: u32 = 24;
    const ref_px = try alloc.alloc(u8, W * H * 4);
    defer alloc.free(ref_px);
    const cand_px = try alloc.alloc(u8, W * H * 4);
    defer alloc.free(cand_px);
    const premul_gpu_px = try alloc.alloc(u8, W * H * 4);
    defer alloc.free(premul_gpu_px);
    const premul_cpu_px = try alloc.alloc(u8, W * H * 4);
    defer alloc.free(premul_cpu_px);

    // 1. Mixed normal -> multiply -> overlapping multiply -> normal over opaque backdrop with rounded corners & border.
    const mixed_scene = [_]instance.Instance{
        image_atlas_mod.computeFittedImageQuad(.{ 2, 2, 28, 20 }, &e_norm1, .stretch).toInstanceWithBlend(.normal, 4.0, .{ 1, 1, 1, 1 }, .{ 0, 0, 0, 0 }, 0.0, null, 1, 0),
        image_atlas_mod.computeFittedImageQuad(.{ 4, 4, 16, 16 }, &e_mul_a, .stretch).toInstanceWithBlend(.multiply, 4.0, .{ 1, 1, 1, 1 }, .{ 1, 1, 1, 0.5 }, 1.5, null, 2, 1),
        image_atlas_mod.computeFittedImageQuad(.{ 12, 4, 16, 16 }, &e_mul_b, .stretch).toInstanceWithBlend(.multiply, 3.0, .{ 1, 1, 1, 1 }, .{ 0, 0, 0, 0 }, 0.0, null, 3, 2),
        image_atlas_mod.computeFittedImageQuad(.{ 8, 8, 16, 8 }, &e_norm2, .stretch).toInstanceWithBlend(.normal, 2.0, .{ 1, 1, 1, 1 }, .{ 0, 0, 0, 0 }, 0.0, null, 4, 3),
    };
    const opaque_bg: theme.Color = .{ 204.0 / 255.0, 153.0 / 255.0, 102.0 / 255.0, 1.0 };
    const rep_opaque = try verifyWgslSourceParity(prog, wgsl_src, W, H, ref_px, cand_px, &mixed_scene, opaque_bg, null, ia, 1, 0.0);
    try std.testing.expect(rep_opaque.passed);
    try std.testing.expectEqual(@as(u32, 0), rep_opaque.mismatched_pixels);

    // 2. Semitransparent backdrop (a=0.6) + rounded-corner AA edges: verify end-to-end premultiplied 8-bit GPU parity.
    const translucent_scene = [_]instance.Instance{
        image_atlas_mod.computeFittedImageQuad(.{ 4, 4, 16, 16 }, &e_mul_a, .stretch).toInstanceWithBlend(.multiply, 5.0, .{ 1, 1, 1, 1 }, .{ 0, 0, 0, 0 }, 0.0, null, 10, 0),
        image_atlas_mod.computeFittedImageQuad(.{ 12, 4, 16, 16 }, &e_mul_b, .stretch).toInstanceWithBlend(.multiply, 5.0, .{ 1, 1, 1, 1 }, .{ 0, 0, 0, 0 }, 0.0, null, 11, 1),
    };
    const translucent_bg: theme.Color = .{ 204.0 / 255.0, 153.0 / 255.0, 102.0 / 255.0, 153.0 / 255.0 };
    var cpu_fb = cpu_raster.Framebuffer.init(W, H, ref_px);
    var gpu_pm_fb = cpu_raster.Framebuffer.init(W, H, premul_gpu_px);
    cpu_raster.rasterizeWithAtlases(&cpu_fb, &translucent_scene, translucent_bg, null, ia, null);
    try prog.rasterizePremulUnorm8(&gpu_pm_fb, &translucent_scene, translucent_bg, null, ia);

    // Convert straight CPU reference to premultiplied 8-bit for direct render-target parity.
    var off: usize = 0;
    while (off < ref_px.len) : (off += 4) {
        const a = @as(f32, @floatFromInt(ref_px[off + 3])) / 255.0;
        premul_cpu_px[off + 0] = @intFromFloat(@round(@as(f32, @floatFromInt(ref_px[off + 0])) * a));
        premul_cpu_px[off + 1] = @intFromFloat(@round(@as(f32, @floatFromInt(ref_px[off + 1])) * a));
        premul_cpu_px[off + 2] = @intFromFloat(@round(@as(f32, @floatFromInt(ref_px[off + 2])) * a));
        premul_cpu_px[off + 3] = ref_px[off + 3];
    }
    var cpu_pm_fb = cpu_raster.Framebuffer.init(W, H, premul_cpu_px);
    const rep_translucent = compareFramebuffers(&cpu_pm_fb, &gpu_pm_fb, 2, 0.0);
    try std.testing.expect(rep_translucent.passed);
    try std.testing.expectEqual(@as(u32, 0), rep_translucent.mismatched_pixels);

    // 3. Transparent backdrop (a=0.0): multiply over empty canvas emits source premultiplied color with <= 1 LSB.
    const transparent_bg: theme.Color = .{ 0.0, 0.0, 0.0, 0.0 };
    cpu_raster.rasterizeWithAtlases(&cpu_fb, translucent_scene[0..1], transparent_bg, null, ia, null);
    try prog.rasterizePremulUnorm8(&gpu_pm_fb, translucent_scene[0..1], transparent_bg, null, ia);
    off = 0;
    while (off < ref_px.len) : (off += 4) {
        const a = @as(f32, @floatFromInt(ref_px[off + 3])) / 255.0;
        premul_cpu_px[off + 0] = @intFromFloat(@round(@as(f32, @floatFromInt(ref_px[off + 0])) * a));
        premul_cpu_px[off + 1] = @intFromFloat(@round(@as(f32, @floatFromInt(ref_px[off + 1])) * a));
        premul_cpu_px[off + 2] = @intFromFloat(@round(@as(f32, @floatFromInt(ref_px[off + 2])) * a));
        premul_cpu_px[off + 3] = ref_px[off + 3];
    }
    const rep_transparent = compareFramebuffers(&cpu_pm_fb, &gpu_pm_fb, 1, 0.0);
    try std.testing.expect(rep_transparent.passed);
    try std.testing.expectEqual(@as(u32, 0), rep_transparent.mismatched_pixels);

    // 4. Fault-injection: corrupting FLAG_BLEND_MULTIPLY in WGSL must fail parity immediately.
    const broken = try alloc.dupe(u8, wgsl_src);
    defer alloc.free(broken);
    const needle = "const FLAG_BLEND_MULTIPLY: u32 = 32u;";
    const pos = std.mem.indexOf(u8, broken, needle) orelse return error.TestUnexpectedResult;
    @memcpy(broken[pos .. pos + needle.len], "const FLAG_BLEND_MULTIPLY: u32 = 64u;");
    const bad_rep = try verifyWgslSourceParity(prog, broken, W, H, ref_px, cand_px, &mixed_scene, opaque_bg, null, ia, 1, 0.0);
    try std.testing.expect(!bad_rep.passed);
    try std.testing.expect(bad_rep.mismatched_pixels > 50);
}

test "continuous premultiplied reference matches analytical W3C multiply and bounds CPU and WGSL two-pass error" {
    const alloc = std.testing.allocator;
    const wgsl_buf = try alloc.alloc(u8, 24 * 1024);
    defer alloc.free(wgsl_buf);
    const wgsl_src = try shader_gen.emitToBuf(.native_wgsl, wgsl_buf);

    const prog = try alloc.create(wgsl_eval.WgslProgram);
    defer alloc.destroy(prog);
    try prog.parseInto(wgsl_src);

    const ia = try alloc.create(image_atlas_mod.ImageAtlas);
    defer alloc.destroy(ia);
    ia.reset();

    const makeSolid = struct {
        fn upload(atlas: *image_atlas_mod.ImageAtlas, rgba: [4]u8) !image_atlas_mod.ImageEntry {
            var px: [4 * 4 * 4]u8 = undefined;
            for (0..16) |i| px[i * 4 ..][0..4].* = rgba;
            return (try atlas.uploadRgba(4, 4, &px)).*;
        }
    }.upload;

    const e_mul_a = try makeSolid(ia, .{ 153, 51, 255, 153 });
    const e_mul_b = try makeSolid(ia, .{ 102, 204, 51, 128 });
    const e_zero_a = try makeSolid(ia, .{ 51, 255, 0, 0 });

    const W: u32 = 32;
    const H: u32 = 16;
    const cont_px = try alloc.alloc(u8, W * H * 4);
    defer alloc.free(cont_px);
    const cpu_straight_px = try alloc.alloc(u8, W * H * 4);
    defer alloc.free(cpu_straight_px);
    const cpu_premul_px = try alloc.alloc(u8, W * H * 4);
    defer alloc.free(cpu_premul_px);
    const wgsl_premul_px = try alloc.alloc(u8, W * H * 4);
    defer alloc.free(wgsl_premul_px);

    const scene = [_]instance.Instance{
        // Semitransparent backdrop in left half, transparent canvas in right half.
        .{
            .rect = .{ 0, 0, 16, 16 },
            .fill_rgba = .{ 204.0 / 255.0, 153.0 / 255.0, 102.0 / 255.0, 153.0 / 255.0 },
            .kind = @backingInt(instance.Kind.rect),
        },
        // Single multiply in x=[2..10), overlap in x=[8..14), transparent-dst multiply in x=[18..26).
        image_atlas_mod.computeFittedImageQuad(.{ 2, 2, 12, 12 }, &e_mul_a, .stretch).toInstanceWithBlend(.multiply, 3.0, .{ 1, 1, 1, 1 }, .{ 0, 0, 0, 0 }, 0.0, null, 1, 0),
        image_atlas_mod.computeFittedImageQuad(.{ 8, 2, 6, 12 }, &e_mul_b, .stretch).toInstanceWithBlend(.multiply, 0.0, .{ 1, 1, 1, 1 }, .{ 0, 0, 0, 0 }, 0.0, null, 2, 1),
        image_atlas_mod.computeFittedImageQuad(.{ 18, 2, 8, 12 }, &e_mul_a, .stretch).toInstanceWithBlend(.multiply, 3.0, .{ 1, 1, 1, 1 }, .{ 0, 0, 0, 0 }, 0.0, null, 3, 2),
        // Transparent-source multiply over semitransparent dst must be a no-op.
        image_atlas_mod.computeFittedImageQuad(.{ 0, 0, 4, 16 }, &e_zero_a, .stretch).toInstanceWithBlend(.multiply, 0.0, .{ 1, 1, 1, 1 }, .{ 0, 0, 0, 0 }, 0.0, null, 4, 3),
    };
    const clear: theme.Color = .{ 0.0, 0.0, 0.0, 0.0 };

    var cont_fb = cpu_raster.Framebuffer.init(W, H, cont_px);
    var cpu_fb = cpu_raster.Framebuffer.init(W, H, cpu_straight_px);
    var cpu_pm_fb = cpu_raster.Framebuffer.init(W, H, cpu_premul_px);
    var wgsl_pm_fb = cpu_raster.Framebuffer.init(W, H, wgsl_premul_px);

    try rasterizeContinuousPremulRef(&cont_fb, &scene, clear, ia);
    cpu_raster.rasterizeWithAtlases(&cpu_fb, &scene, clear, null, ia, null);
    straightToPremulRgba8(cpu_straight_px, cpu_premul_px);
    try prog.rasterizePremulUnorm8(&wgsl_pm_fb, &scene, clear, null, ia);

    // Analytical checks at interior pixels:
    // (1, 8): semitransparent dst (0.8, 0.6, 0.4, 0.6) + zero-alpha multiply => premul (122, 92, 61, 153).
    try std.testing.expectEqualSlices(u8, &.{ 122, 92, 61, 153 }, cont_px[(8 * W + 1) * 4 ..][0..4]);
    // (5, 8): single multiply (0.6, 0.2, 1.0, 0.6) over (0.8, 0.6, 0.4, 0.6) => premul (130, 60, 122, 214).
    try std.testing.expectEqualSlices(u8, &.{ 130, 60, 122, 214 }, cont_px[(8 * W + 5) * 4 ..][0..4]);
    // (22, 8): transparent dst + multiply (0.6, 0.2, 1.0, 0.6) => premul (92, 31, 153, 153).
    try std.testing.expectEqualSlices(u8, &.{ 92, 31, 153, 153 }, cont_px[(8 * W + 22) * 4 ..][0..4]);

    // Single-multiply regions stay <= 1 LSB vs continuous reference; overlap region stays <= 2 LSB.
    const wgsl_single = compareFramebufferRegion(&cont_fb, &wgsl_pm_fb, 0, 0, 8, H, 1, 0.0);
    try std.testing.expect(wgsl_single.passed);
    const wgsl_trans = compareFramebufferRegion(&cont_fb, &wgsl_pm_fb, 16, 0, W, H, 1, 0.0);
    try std.testing.expect(wgsl_trans.passed);
    const wgsl_all = compareFramebuffers(&cont_fb, &wgsl_pm_fb, 2, 0.0);
    try std.testing.expect(wgsl_all.passed);
    const cpu_all = compareFramebuffers(&cont_fb, &cpu_pm_fb, 2, 0.0);
    try std.testing.expect(cpu_all.passed);

    // Unsupported primitive kind must fail loudly rather than silently diverging.
    const glyph_inst = [_]instance.Instance{.{
        .rect = .{ 0, 0, 8, 8 },
        .kind = @backingInt(instance.Kind.glyph),
    }};
    try std.testing.expectError(error.UnsupportedReferenceKind, rasterizeContinuousPremulRef(&cont_fb, &glyph_inst, clear, ia));
}

test "continuous reference op counts drive a strict 1 LSB per blend operation budget" {
    const alloc = std.testing.allocator;
    const ia = try alloc.create(image_atlas_mod.ImageAtlas);
    defer alloc.destroy(ia);
    ia.reset();
    var solid_a: [4 * 4 * 4]u8 = undefined;
    var solid_b: [4 * 4 * 4]u8 = undefined;
    for (0..16) |i| {
        solid_a[i * 4 ..][0..4].* = .{ 153, 51, 255, 153 };
        solid_b[i * 4 ..][0..4].* = .{ 102, 204, 51, 128 };
    }
    const e_a = (try ia.uploadRgba(4, 4, &solid_a)).*;
    const e_b = (try ia.uploadRgba(4, 4, &solid_b)).*;

    const W: u32 = 16;
    const H: u32 = 8;
    var ref_px: [W * H * 4]u8 = undefined;
    var cand_px: [W * H * 4]u8 = undefined;
    var ops: [W * H]BlendOps = undefined;
    const scene = [_]instance.Instance{
        .{ .rect = .{ 0, 0, 8, 8 }, .fill_rgba = .{ 0.8, 0.6, 0.4, 1.0 }, .kind = @backingInt(instance.Kind.rect) },
        image_atlas_mod.computeFittedImageQuad(.{ 2, 0, 8, 8 }, &e_a, .stretch).toInstanceWithBlend(.multiply, 0.0, .{ 1, 1, 1, 1 }, .{ 0, 0, 0, 0 }, 0.0, null, 1, 1),
        image_atlas_mod.computeFittedImageQuad(.{ 6, 0, 8, 8 }, &e_b, .stretch).toInstanceWithBlend(.multiply, 0.0, .{ 1, 1, 1, 1 }, .{ 0, 0, 0, 0 }, 0.0, null, 2, 2),
    };
    var ref_fb = cpu_raster.Framebuffer.init(W, H, &ref_px);
    try rasterizeContinuousPremulRefOps(&ref_fb, &ops, &scene, .{ 0, 0, 0, 0 }, ia);

    const row = 4 * W;
    try std.testing.expectEqual(BlendOps{ .normal = 1, .multiply = 0 }, ops[row + 0]);
    try std.testing.expectEqual(BlendOps{ .normal = 1, .multiply = 1 }, ops[row + 3]);
    try std.testing.expectEqual(BlendOps{ .normal = 1, .multiply = 2 }, ops[row + 7]);
    try std.testing.expectEqual(BlendOps{ .normal = 0, .multiply = 2 }, ops[row + 9]);
    try std.testing.expectEqual(BlendOps{ .normal = 0, .multiply = 1 }, ops[row + 12]);
    try std.testing.expectEqual(BlendOps{ .normal = 0, .multiply = 0 }, ops[row + 15]);

    const cand_fb = cpu_raster.Framebuffer.init(W, H, &cand_px);
    cand_px = ref_px;
    const exact = compareBlendBudget(&ref_fb, &cand_fb, &ops);
    try std.testing.expect(exact.passed);
    try std.testing.expectEqual(@as(u8, 0), exact.max_channel_delta);

    // Untouched pixels have no budget.
    cand_px[(row + 15) * 4 + 3] = 1;
    const untouched = compareBlendBudget(&ref_fb, &cand_fb, &ops);
    try std.testing.expect(!untouched.passed);
    try std.testing.expectEqual(@as(u32, 1), untouched.over_budget_pixels);
    try std.testing.expectEqual(@as(u8, 1), untouched.max_excess);

    // Normal backdrop plus two overlapping multiplies allows exactly 3 LSB.
    cand_px = ref_px;
    const k = (row + 7) * 4;
    cand_px[k] = if (ref_px[k] >= 4) ref_px[k] - 3 else ref_px[k] + 3;
    const within = compareBlendBudget(&ref_fb, &cand_fb, &ops);
    try std.testing.expect(within.passed);
    try std.testing.expectEqual(@as(u8, 3), within.max_delta_by_multiply[2]);
    cand_px[k] = if (ref_px[k] >= 4) ref_px[k] - 4 else ref_px[k] + 4;
    const beyond = compareBlendBudget(&ref_fb, &cand_fb, &ops);
    try std.testing.expect(!beyond.passed);
    try std.testing.expectEqual(@as(u32, 1), beyond.over_budget_pixels);
    try std.testing.expectEqual(@as(u8, 1), beyond.max_excess);
}

test "continuous reference preflights physical rectangle shadows before writing pixels" {
    const untouched: [16]u8 = @splat(0xa5);
    const untouched_ops: [4]BlendOps = @splat(.{ .normal = 7, .multiply = 9 });
    for ([_]f32{ 1, 2 }) |scale| {
        const rect = instance.Instance{
            .kind = @backingInt(instance.Kind.rect),
            .rect = .{ 0, 0, 2 / scale, 2 / scale },
            .fill_rgba = .{ 0, 1, 0, 1 },
        };
        var scene = [_]instance.Instance{ rect, rect };
        scene[1].shadow_rgba = .{ 1, 0, 0, 1 };
        scene[1].shadow_blur = 0.0015 / scale;
        var pixels = untouched;
        var ops = untouched_ops;
        var fb = cpu_raster.Framebuffer.initScaled(2, 2, scale, &pixels);
        try std.testing.expectError(error.UnsupportedReferenceFeature, rasterizeContinuousPremulRefOps(&fb, &ops, &scene, @splat(0), null));
        try std.testing.expectEqualSlices(u8, &untouched, &pixels);
        try std.testing.expectEqualSlices(BlendOps, &untouched_ops, &ops);

        scene[1].shadow_blur = 0;
        try rasterizeContinuousPremulRefOps(&fb, &ops, &scene, @splat(0), null);
        try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0, 255 }, pixels[0..4]);
    }
}

test "continuous reference scales clipped rounded geometry and blend counts" {
    const logical = [_]instance.Instance{
        .{
            .kind = @backingInt(instance.Kind.rect),
            .rect = .{ 1, 1, 5, 5 },
            .radii = @splat(2),
            .fill_rgba = .{ 1, 0, 0, 1 },
            .border_rgba = .{ 0, 1, 0, 1 },
            .border_width = 1,
        },
        .{
            .kind = @backingInt(instance.Kind.image),
            .rect = .{ 3, 3, 5, 5 },
            .radii = .{ 0, 0, 1, 1 },
            .shadow_offset_x = 2,
            .fill_rgba = @splat(1),
            .border_rgba = .{ 0, 0, 1, 1 },
            .border_width = 1,
            .flags = instance.Instance.FLAG_CLIP_ENABLED | instance.Instance.FLAG_BLEND_MULTIPLY,
            .clip_rect = .{ 3, 3, 4, 4 },
        },
    };
    var physical = logical;
    physical[0].rect = .{ 2, 2, 10, 10 };
    physical[0].radii = @splat(4);
    physical[0].border_width = 2;
    physical[1].rect = .{ 6, 6, 10, 10 };
    physical[1].shadow_offset_x = 4;
    physical[1].border_width = 2;
    physical[1].clip_rect = .{ 6, 6, 8, 8 };

    var expected: [16 * 16 * 4]u8 = undefined;
    var actual: [expected.len]u8 = undefined;
    var expected_ops: [16 * 16]BlendOps = undefined;
    var actual_ops: [expected_ops.len]BlendOps = undefined;
    var plain = cpu_raster.Framebuffer.init(16, 16, &expected);
    try rasterizeContinuousPremulRefOps(&plain, &expected_ops, &physical, @splat(0), null);
    for ([_]f32{ 1, 2 }) |scale| {
        var fb = cpu_raster.Framebuffer.initScaled(16, 16, scale, &actual);
        try rasterizeContinuousPremulRefOps(&fb, &actual_ops, if (scale == 1) &physical else &logical, @splat(0), null);
        try std.testing.expectEqualSlices(u8, &expected, &actual);
        try std.testing.expectEqualSlices(BlendOps, &expected_ops, &actual_ops);
    }
}

test "continuous reference isolates magnified sprite taps and preserves raw filtering" {
    const ia = try std.testing.allocator.create(image_atlas_mod.ImageAtlas);
    defer std.testing.allocator.destroy(ia);
    ia.reset();
    const red = [4]u8{ 255, 0, 0, 255 };
    const blue = [4]u8{ 0, 0, 255, 255 };
    const sheet = try ia.uploadRgba(2, 2, &(red ++ red ++ red ++ blue));
    var cell = sheet.*;
    cell.x += 1;
    cell.y += 1;
    cell.w = 1;
    cell.h = 1;
    cell.sprite = true;
    var pixels: [8 * 4 * 4]u8 = undefined;
    for ([_]f32{ 1, 2 }) |scale| {
        var fb = cpu_raster.Framebuffer.initScaled(8, 4, scale, &pixels);
        for ([_]image_atlas_mod.ImageFit{ .stretch, .cover }) |fit| {
            const quad = image_atlas_mod.computeFittedImageQuad(.{ 0, 0, 8 / scale, 4 / scale }, &cell, fit);
            const sprite = quad.toInstance(0, @splat(1), @splat(0), 0, null, 0, 0);
            try rasterizeContinuousPremulRef(&fb, &.{sprite}, @splat(0), ia);
            for (0..32) |i| try std.testing.expectEqual(blue, pixels[i * 4 ..][0..4].*);
            var cpu_pixels: [pixels.len]u8 = undefined;
            var cpu = cpu_raster.Framebuffer.initScaled(8, 4, scale, &cpu_pixels);
            cpu_raster.rasterizeWithAtlases(&cpu, &.{sprite}, @splat(0), null, ia, null);
            try std.testing.expectEqualSlices(u8, &cpu_pixels, &pixels);
        }
    }
    var plain = cpu_raster.Framebuffer.init(8, 4, &pixels);
    var raw = image_atlas_mod.computeFittedImageQuad(.{ 0, 0, 8, 4 }, sheet, .stretch).toInstance(0, @splat(1), @splat(0), 0, null, 0, 0);
    raw.shadow_rgba = @splat(0.5);
    try rasterizeContinuousPremulRef(&plain, &.{raw}, @splat(0), ia);
    // Bottom row, x=3 maps 3/8 of the way from red to blue.
    try std.testing.expectEqual([4]u8{ 159, 0, 96, 255 }, pixels[27 * 4 ..][0..4].*);

    // Fractional supplied bounds select [3/8, 5/8] in x. On the
    // bottom row these endpoints give blue weights of 1/4 and 3/4.
    raw.flags |= instance.Instance.FLAG_IMAGE_TAPS;
    raw.shadow_rgba = .{ 0.375, 0, 0.375, 0 };
    try rasterizeContinuousPremulRef(&plain, &.{raw}, @splat(0), ia);
    try std.testing.expectEqual([4]u8{ 191, 0, 64, 255 }, pixels[24 * 4 ..][0..4].*);
    try std.testing.expectEqual([4]u8{ 64, 0, 191, 255 }, pixels[31 * 4 ..][0..4].*);
}
