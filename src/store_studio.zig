//! Declarative Store Screenshot & Static Marketing Asset Compositor
//!
//! Pure freestanding, zero-allocation compositor that combines:
//! 1. Unified Effect IR backdrops (`effect_ir.EffectRecipe`: multi-stop gradients, multiply tint, film grain)
//!    so marketing chrome uses the exact same ops as 60 fps live Burin apps with zero CPU/GPU drift.
//! 2. Dual-source device viewport framing:
//!    - `.live_burin`: renders a live Burin `Instance` scene directly into the inner device viewport
//!      with zero intermediate PNG files.
//!    - `.raw_rgba` / `.raw_rgb24`: blits external app screenshots (e.g. non-Burin mobile captures)
//!      with top/bottom safe-area crop, bilinear scaling, rounded-rect clipping, and optional bottom bleed.
//! 3. Built-in `ui_verifier` automated QA (contrast, overlap, bounds, and safe-area checks) so clipped
//!    CTAs or low-contrast headlines fail fast before export.
//! 4. Store-ready 24-bit sRGB PNG output (`cpu_raster.encodePngRgb24`, color type 2, zero alpha channel).

const std = @import("std");
const instance = @import("instance.zig");
const theme = @import("theme.zig");
const kit = @import("kit.zig");
const atlas_mod = @import("atlas.zig");
const image_atlas_mod = @import("image_atlas.zig");
const cpu_raster = @import("cpu_raster.zig");
const effect_ir = @import("effect_ir.zig");
const ui_verifier = @import("ui_verifier.zig");

pub const PosterLayout = enum(u8) {
    /// Portrait marketing poster: headline/subheadline/CTA at top, framed device viewport below.
    portrait_hero = 0,
    /// Landscape split (e.g. 1024x500 Google Play Feature Graphic): copy on left, framed device on right.
    landscape_split = 1,
};

pub const ViewportFit = enum(u8) {
    /// Uniformly scales the source to completely fill the viewport without distorting aspect ratio, cropping excess edges.
    cover = 0,
    /// Uniformly scales the source to fit entirely inside the viewport without distorting aspect ratio, letterboxing over `frame_color`.
    contain = 1,
};

/// Canonical App Store / Google Play output profile.
pub const DeviceProfile = struct {
    name: []const u8,
    width: u32,
    height: u32,
    /// Safe-area insets `[top, right, bottom, left]` in output pixels.
    safe_area: [4]f32,
    /// Inner device screen corner radius in output pixels.
    corner_radius: f32,
    /// Device bezel stroke width in output pixels.
    bezel_width: f32,
    layout: PosterLayout = .portrait_hero,

    pub const iphone_6_9: DeviceProfile = .{
        .name = "iphone-6.9",
        .width = 1290,
        .height = 2796,
        .safe_area = .{ 112, 64, 80, 64 },
        .corner_radius = 84,
        .bezel_width = 14,
        .layout = .portrait_hero,
    };

    pub const ipad_13: DeviceProfile = .{
        .name = "ipad-13",
        .width = 2064,
        .height = 2752,
        .safe_area = .{ 104, 96, 84, 96 },
        .corner_radius = 60,
        .bezel_width = 14,
        .layout = .portrait_hero,
    };

    pub const android_phone: DeviceProfile = .{
        .name = "android-phone",
        .width = 1080,
        .height = 1920,
        .safe_area = .{ 84, 56, 68, 56 },
        .corner_radius = 56,
        .bezel_width = 12,
        .layout = .portrait_hero,
    };

    pub const android_tablet_7: DeviceProfile = .{
        .name = "android-tablet-7",
        .width = 1200,
        .height = 1920,
        .safe_area = .{ 84, 64, 68, 64 },
        .corner_radius = 48,
        .bezel_width = 12,
        .layout = .portrait_hero,
    };

    pub const android_tablet_10: DeviceProfile = .{
        .name = "android-tablet-10",
        .width = 1600,
        .height = 2560,
        .safe_area = .{ 96, 80, 76, 80 },
        .corner_radius = 56,
        .bezel_width = 14,
        .layout = .portrait_hero,
    };

    pub const play_feature_graphic: DeviceProfile = .{
        .name = "play-feature-graphic",
        .width = 1024,
        .height = 500,
        .safe_area = .{ 28, 44, 28, 44 },
        .corner_radius = 24,
        .bezel_width = 6,
        .layout = .landscape_split,
    };

    pub fn isValid(self: *const DeviceProfile) bool {
        if (self.width < 32 or self.height < 32) return false;
        if (self.width > cpu_raster.MAX_FB_DIM or self.height > cpu_raster.MAX_FB_DIM) return false;
        if (!std.math.isFinite(self.corner_radius) or self.corner_radius < 0.0) return false;
        if (!std.math.isFinite(self.bezel_width) or self.bezel_width < 0.0) return false;
        for (self.safe_area) |inset| {
            if (!std.math.isFinite(inset) or inset < 0.0) return false;
        }
        const wf: f32 = @floatFromInt(self.width);
        const hf: f32 = @floatFromInt(self.height);
        const safe_w = wf - self.safe_area[3] - self.safe_area[1];
        const safe_h = hf - self.safe_area[0] - self.safe_area[2];
        if (safe_w < 16.0 or safe_h < 16.0) return false;
        if (self.corner_radius > @min(wf, hf) * 0.5) return false;
        if (self.bezel_width * 2.0 + 8.0 > @min(safe_w * 0.42, safe_h * 0.42)) return false;
        return true;
    }
};

/// Dual-source viewport input: either a live Burin scene rendered directly into the poster's
/// inner viewport, or an external raw RGBA8 / RGB24 device capture with safe-area cropping.
pub const ViewportSource = union(enum) {
    live_burin: struct {
        instances: []const instance.Instance,
        width: u32,
        height: u32,
        clear_color: theme.Color,
        glyph_atlas: ?*const atlas_mod.GlyphAtlas = null,
        image_atlas: ?*const image_atlas_mod.ImageAtlas = null,
    },
    raw_rgba: struct {
        pixels: []const u8,
        width: u32,
        height: u32,
        crop_top_px: u32 = 0,
        crop_bottom_px: u32 = 0,
    },
    raw_rgb24: struct {
        pixels: []const u8,
        width: u32,
        height: u32,
        crop_top_px: u32 = 0,
        crop_bottom_px: u32 = 0,
    },
};

/// Declarative marketing poster specification.
pub const PosterSpec = struct {
    profile: DeviceProfile,
    headline: []const u8,
    subheadline: []const u8 = "",
    cta_label: []const u8 = "",
    /// Unified Effect IR recipe rendered as the full-canvas backdrop.
    background: effect_ir.EffectRecipe,
    /// Representative backdrop color used by `ui_verifier` for headline/subheadline contrast checks.
    qa_bg_color: theme.Color = .{ 0.06, 0.08, 0.14, 1.0 },
    text_color: theme.Color = .{ 0.97, 0.98, 1.0, 1.0 },
    subtext_color: theme.Color = .{ 0.78, 0.84, 0.94, 1.0 },
    cta_fill_color: theme.Color = .{ 0.10, 0.36, 0.82, 1.0 },
    cta_text_color: theme.Color = .{ 0.98, 0.99, 1.0, 1.0 },
    frame_color: theme.Color = .{ 0.14, 0.17, 0.24, 1.0 },
    frame_border_color: theme.Color = .{ 0.48, 0.62, 0.86, 0.55 },
    shadow_color: theme.Color = .{ 0.0, 0.0, 0.0, 0.52 },
    /// When true on portrait profiles, the framed device bleeds cleanly off the bottom edge.
    bottom_bleed: bool = true,
    /// Aspect-ratio-preserving fit mode used when mapping the viewport source into the device screen rect.
    viewport_fit: ViewportFit = .cover,
    /// Minimum WCAG 2.1 contrast ratio enforced on poster copy and CTA text.
    min_aa_ratio: f32 = 4.5,
    /// Optional explicit headline font height override (0 = auto-scaled from profile dimensions).
    headline_px: u16 = 0,
    /// Optional explicit subheadline font height override (0 = auto-scaled from profile dimensions).
    subheadline_px: u16 = 0,
    /// Optional explicit CTA font height override (0 = auto-scaled from profile dimensions).
    cta_px: u16 = 0,
    /// Optional extra Y offset for CTA pill (defaults to 0; useful for layout tuning or falsification).
    cta_y_offset_px: f32 = 0.0,
    /// When true, `renderPoster` / `renderPosterRgb24` returns `error.PosterQaFailed` if QA fails.
    fail_on_qa: bool = true,
};

pub const PosterQaReport = struct {
    chrome_report: ui_verifier.VerifyReport = .{},
    safe_area_violations: u32 = 0,
    viewport_rect: [4]f32 = .{ 0, 0, 0, 0 },
    framebuffer_hash: u64 = 0,

    pub fn ok(self: *const PosterQaReport) bool {
        return self.chrome_report.ok() and self.safe_area_violations == 0;
    }
};

/// Caller-provided scratch buffers for zero-allocation poster compositing.
/// All pixel buffers (`out_fb.pixels`, `backdrop_pixels`, `chrome_pixels`, and for `.live_burin`,
/// `viewport_pixels` and `viewport_blur_scratch`) must point to non-overlapping storage ranges.
pub const PosterScratch = struct {
    /// Must hold at least `profile.width * profile.height * 4` bytes (Effect IR backdrop staging).
    backdrop_pixels: []u8,
    /// Must hold at least `profile.width * profile.height * 4` bytes (chrome raster staging).
    chrome_pixels: []u8,
    /// Required when `source == .live_burin`: must hold `source.width * source.height * 4` bytes.
    viewport_pixels: []u8 = &.{},
    /// Optional scratch buffer for `cpu_raster` backdrop blur inside `.live_burin` scenes.
    viewport_blur_scratch: ?[]u8 = null,
    /// Instance buffer for poster chrome (`>= 512` recommended for multi-line headlines).
    chrome_instances: []instance.Instance,
};

pub const RenderError = error{
    InvalidPosterSpec,
    InvalidViewportSource,
    BufferTooSmall,
    InvalidFramebuffer,
    PosterQaFailed,
    InstanceBufferFull,
    BufferFull,
    AtlasEntriesFull,
    AtlasPixelsFull,
};

fn roundedRectSdf(px: f32, py: f32, rect: [4]f32, radius: f32, bottom_bleed: bool) f32 {
    const hw = rect[2] * 0.5;
    const hh = rect[3] * 0.5;
    const cx = rect[0] + hw;
    const cy = rect[1] + hh;
    const r = @min(radius, @min(hw, hh));
    const lx = @abs(px - cx);
    // When bottom_bleed is active, treat the bottom edge as unrounded square so it bleeds cleanly.
    const ly_raw = py - cy;
    const eff_r: f32 = if (bottom_bleed and ly_raw > 0.0) 0.0 else r;
    const ly = @abs(ly_raw);
    const qx = lx - (hw - eff_r);
    const qy = ly - (hh - eff_r);
    const ox = @max(qx, 0.0);
    const oy = @max(qy, 0.0);
    return @sqrt(ox * ox + oy * oy) + @min(@max(qx, qy), 0.0) - eff_r;
}

fn compositeOverRgba(dst: *cpu_raster.Framebuffer, src: *const cpu_raster.Framebuffer) void {
    const n_px: usize = @as(usize, dst.width) * @as(usize, dst.height);
    const inv255: f32 = 1.0 / 255.0;
    var i: usize = 0;
    while (i < n_px) : (i += 1) {
        const off = i * 4;
        const sa_u8 = src.pixels[off + 3];
        if (sa_u8 == 0) continue;
        if (sa_u8 == 255) {
            dst.pixels[off + 0] = src.pixels[off + 0];
            dst.pixels[off + 1] = src.pixels[off + 1];
            dst.pixels[off + 2] = src.pixels[off + 2];
            dst.pixels[off + 3] = 255;
            continue;
        }
        const da_u8 = dst.pixels[off + 3];
        if (da_u8 == 255) {
            const a: u32 = sa_u8;
            const inv_a: u32 = 255 - a;
            dst.pixels[off + 0] = @intCast((@as(u32, src.pixels[off + 0]) * a + @as(u32, dst.pixels[off + 0]) * inv_a + 127) / 255);
            dst.pixels[off + 1] = @intCast((@as(u32, src.pixels[off + 1]) * a + @as(u32, dst.pixels[off + 1]) * inv_a + 127) / 255);
            dst.pixels[off + 2] = @intCast((@as(u32, src.pixels[off + 2]) * a + @as(u32, dst.pixels[off + 2]) * inv_a + 127) / 255);
            dst.pixels[off + 3] = 255;
            continue;
        }
        const sa = @as(f32, @floatFromInt(sa_u8)) * inv255;
        const da = @as(f32, @floatFromInt(da_u8)) * inv255;
        const dst_w = da * (1.0 - sa);
        const out_a = sa + dst_w;
        if (out_a <= 1e-6) {
            dst.pixels[off..][0..4].* = .{ 0, 0, 0, 0 };
            continue;
        }
        const inv_out = 1.0 / out_a;
        const sr = @as(f32, @floatFromInt(src.pixels[off + 0])) * inv255;
        const sg = @as(f32, @floatFromInt(src.pixels[off + 1])) * inv255;
        const sb = @as(f32, @floatFromInt(src.pixels[off + 2])) * inv255;
        const dr = @as(f32, @floatFromInt(dst.pixels[off + 0])) * inv255;
        const dg = @as(f32, @floatFromInt(dst.pixels[off + 1])) * inv255;
        const db = @as(f32, @floatFromInt(dst.pixels[off + 2])) * inv255;
        dst.pixels[off + 0] = @intFromFloat(std.math.clamp((sr * sa + dr * dst_w) * inv_out * 255.0, 0.0, 255.0) + 0.5);
        dst.pixels[off + 1] = @intFromFloat(std.math.clamp((sg * sa + dg * dst_w) * inv_out * 255.0, 0.0, 255.0) + 0.5);
        dst.pixels[off + 2] = @intFromFloat(std.math.clamp((sb * sa + db * dst_w) * inv_out * 255.0, 0.0, 255.0) + 0.5);
        dst.pixels[off + 3] = @intFromFloat(std.math.clamp(out_a * 255.0, 0.0, 255.0) + 0.5);
    }
}

fn sampleSourcePixel(
    src_pixels: []const u8,
    src_w: u32,
    bpp: usize,
    crop_top: u32,
    crop_h: u32,
    u: f32,
    v: f32,
) [4]f32 {
    const fx = std.math.clamp(u, 0.0, 1.0) * @as(f32, @floatFromInt(src_w - 1));
    const fy = @as(f32, @floatFromInt(crop_top)) + std.math.clamp(v, 0.0, 1.0) * @as(f32, @floatFromInt(crop_h - 1));

    const max_x = src_w - 1;
    const max_y = crop_top + crop_h - 1;
    const x0: u32 = @min(@as(u32, @intFromFloat(@floor(fx))), max_x);
    const y0: u32 = @min(@as(u32, @intFromFloat(@floor(fy))), max_y);
    const x1: u32 = @min(x0 + 1, max_x);
    const y1: u32 = @min(y0 + 1, max_y);
    const tx = fx - @as(f32, @floatFromInt(x0));
    const ty = fy - @as(f32, @floatFromInt(y0));

    const o00 = (@as(usize, y0) * @as(usize, src_w) + @as(usize, x0)) * bpp;
    const o10 = (@as(usize, y0) * @as(usize, src_w) + @as(usize, x1)) * bpp;
    const o01 = (@as(usize, y1) * @as(usize, src_w) + @as(usize, x0)) * bpp;
    const o11 = (@as(usize, y1) * @as(usize, src_w) + @as(usize, x1)) * bpp;

    const inv255: f32 = 1.0 / 255.0;
    if (bpp == 4) {
        const a00 = @as(f32, @floatFromInt(src_pixels[o00 + 3])) * inv255;
        const a10 = @as(f32, @floatFromInt(src_pixels[o10 + 3])) * inv255;
        const a01 = @as(f32, @floatFromInt(src_pixels[o01 + 3])) * inv255;
        const a11 = @as(f32, @floatFromInt(src_pixels[o11 + 3])) * inv255;
        var out: [4]f32 = undefined;
        var c: usize = 0;
        while (c < 3) : (c += 1) {
            const p00 = @as(f32, @floatFromInt(src_pixels[o00 + c])) * inv255 * a00;
            const p10 = @as(f32, @floatFromInt(src_pixels[o10 + c])) * inv255 * a10;
            const p01 = @as(f32, @floatFromInt(src_pixels[o01 + c])) * inv255 * a01;
            const p11 = @as(f32, @floatFromInt(src_pixels[o11 + c])) * inv255 * a11;
            const top = p00 + (p10 - p00) * tx;
            const bot = p01 + (p11 - p01) * tx;
            out[c] = std.math.clamp(top + (bot - top) * ty, 0.0, 1.0);
        }
        const top_a = a00 + (a10 - a00) * tx;
        const bot_a = a01 + (a11 - a01) * tx;
        out[3] = std.math.clamp(top_a + (bot_a - top_a) * ty, 0.0, 1.0);
        return out;
    }

    var out: [4]f32 = .{ 0.0, 0.0, 0.0, 1.0 };
    var c: usize = 0;
    while (c < 3) : (c += 1) {
        const c00 = @as(f32, @floatFromInt(src_pixels[o00 + c])) * inv255;
        const c10 = @as(f32, @floatFromInt(src_pixels[o10 + c])) * inv255;
        const c01 = @as(f32, @floatFromInt(src_pixels[o01 + c])) * inv255;
        const c11 = @as(f32, @floatFromInt(src_pixels[o11 + c])) * inv255;
        const top = c00 + (c10 - c00) * tx;
        const bot = c01 + (c11 - c01) * tx;
        out[c] = std.math.clamp(top + (bot - top) * ty, 0.0, 1.0);
    }
    return out;
}

fn blitRoundedViewport(
    dst: *cpu_raster.Framebuffer,
    dst_rect: [4]f32,
    corner_radius: f32,
    bottom_bleed: bool,
    fit: ViewportFit,
    src_pixels: []const u8,
    src_w: u32,
    src_h: u32,
    bpp: usize,
    crop_top: u32,
    crop_bottom: u32,
) void {
    const crop_h = src_h - crop_top - crop_bottom;
    const dw_f: f32 = @floatFromInt(dst.width);
    const dh_f: f32 = @floatFromInt(dst.height);
    const x_min: u32 = @intFromFloat(std.math.clamp(@floor(dst_rect[0]), 0.0, dw_f));
    const y_min: u32 = @intFromFloat(std.math.clamp(@floor(dst_rect[1]), 0.0, dh_f));
    const x_max: u32 = @intFromFloat(std.math.clamp(@ceil(dst_rect[0] + dst_rect[2]), 0.0, dw_f));
    const y_max: u32 = @intFromFloat(std.math.clamp(@ceil(dst_rect[1] + dst_rect[3]), 0.0, dh_f));
    if (x_min >= x_max or y_min >= y_max) return;

    const src_w_f: f32 = @floatFromInt(src_w);
    const src_h_f: f32 = @floatFromInt(crop_h);
    const rect_w_f = @max(1.0, dst_rect[2]);
    const rect_h_f = @max(1.0, dst_rect[3]);
    const scale: f32 = switch (fit) {
        .cover => @max(rect_w_f / src_w_f, rect_h_f / src_h_f),
        .contain => @min(rect_w_f / src_w_f, rect_h_f / src_h_f),
    };
    const mapped_w = @max(1.0, src_w_f * scale);
    const mapped_h = @max(1.0, src_h_f * scale);
    const off_x = (rect_w_f - mapped_w) * 0.5;
    const off_y = (rect_h_f - mapped_h) * 0.5;
    const inv_mapped_w = 1.0 / mapped_w;
    const inv_mapped_h = 1.0 / mapped_h;
    const inv255: f32 = 1.0 / 255.0;

    var py: u32 = y_min;
    while (py < y_max) : (py += 1) {
        const fy = @as(f32, @floatFromInt(py)) + 0.5;
        const v = (fy - dst_rect[1] - off_y) * inv_mapped_h;
        if (fit == .contain and (v < 0.0 or v > 1.0)) continue;
        const row_off = @as(usize, py) * @as(usize, dst.width) * 4;
        var px: u32 = x_min;
        while (px < x_max) : (px += 1) {
            const fx = @as(f32, @floatFromInt(px)) + 0.5;
            const u = (fx - dst_rect[0] - off_x) * inv_mapped_w;
            if (fit == .contain and (u < 0.0 or u > 1.0)) continue;
            const d = roundedRectSdf(fx, fy, dst_rect, corner_radius, bottom_bleed);
            if (d >= 0.5) continue;
            const cov = std.math.clamp(0.5 - d, 0.0, 1.0);
            const premul = sampleSourcePixel(src_pixels, src_w, bpp, crop_top, crop_h, u, v);
            const eff_a = std.math.clamp(premul[3] * cov, 0.0, 1.0);
            if (eff_a <= 0.0) continue;
            const off = row_off + @as(usize, px) * 4;
            if (eff_a >= 0.999 and cov >= 0.999) {
                dst.pixels[off + 0] = @intFromFloat(std.math.clamp(premul[0] * 255.0, 0.0, 255.0) + 0.5);
                dst.pixels[off + 1] = @intFromFloat(std.math.clamp(premul[1] * 255.0, 0.0, 255.0) + 0.5);
                dst.pixels[off + 2] = @intFromFloat(std.math.clamp(premul[2] * 255.0, 0.0, 255.0) + 0.5);
                dst.pixels[off + 3] = 255;
            } else {
                const inv_a = 1.0 - eff_a;
                const dr = @as(f32, @floatFromInt(dst.pixels[off + 0])) * inv255;
                const dg = @as(f32, @floatFromInt(dst.pixels[off + 1])) * inv255;
                const db = @as(f32, @floatFromInt(dst.pixels[off + 2])) * inv255;
                dst.pixels[off + 0] = @intFromFloat(std.math.clamp((premul[0] * cov + dr * inv_a) * 255.0, 0.0, 255.0) + 0.5);
                dst.pixels[off + 1] = @intFromFloat(std.math.clamp((premul[1] * cov + dg * inv_a) * 255.0, 0.0, 255.0) + 0.5);
                dst.pixels[off + 2] = @intFromFloat(std.math.clamp((premul[2] * cov + db * inv_a) * 255.0, 0.0, 255.0) + 0.5);
                dst.pixels[off + 3] = 255;
            }
        }
    }
}

fn slicesOverlap(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    const a0 = @intFromPtr(a.ptr);
    const a1 = a0 +| a.len;
    const b0 = @intFromPtr(b.ptr);
    const b1 = b0 +| b.len;
    return a0 < b1 and b0 < a1;
}

fn verifyRenderedCopyContrast(
    chrome_slice: []const instance.Instance,
    backdrop_fb: *const cpu_raster.Framebuffer,
    min_aa_ratio: f32,
    chrome_rep: *ui_verifier.VerifyReport,
) void {
    const inv255: f32 = 1.0 / 255.0;
    const max_x_f: f32 = @floatFromInt(backdrop_fb.width - 1);
    const max_y_f: f32 = @floatFromInt(backdrop_fb.height - 1);
    // Re-evaluate contrast directly against the rendered backdrop pixels so qa_bg_color can never mask
    // an actual low-contrast glyph on the rendered canvas.
    chrome_rep.contrast_violations = 0;
    chrome_rep.min_contrast_ratio = 21.0;
    for (chrome_slice, 0..) |*inst, idx| {
        const k = std.enums.fromInt(instance.Kind, inst.kind) orelse continue;
        if (k != .glyph or inst.fill_rgba[3] <= 0.05) continue;
        const r = if (inst.clipEnabled()) kit.intersectRects(inst.rect, inst.clip_rect) else inst.rect;
        if (!std.math.isFinite(r[0]) or !std.math.isFinite(r[1]) or !std.math.isFinite(r[2]) or !std.math.isFinite(r[3])) continue;
        if (r[2] <= 0.5 or r[3] <= 0.5) continue;
        const gx = r[0] + r[2] * 0.5;
        const gy = r[1] + r[3] * 0.5;
        const px: u32 = @intFromFloat(std.math.clamp(@floor(gx), 0.0, max_x_f));
        const py: u32 = @intFromFloat(std.math.clamp(@floor(gy), 0.0, max_y_f));
        const off = (@as(usize, py) * @as(usize, backdrop_fb.width) + @as(usize, px)) * 4;
        const rendered_bg: theme.Color = .{
            @as(f32, @floatFromInt(backdrop_fb.pixels[off + 0])) * inv255,
            @as(f32, @floatFromInt(backdrop_fb.pixels[off + 1])) * inv255,
            @as(f32, @floatFromInt(backdrop_fb.pixels[off + 2])) * inv255,
            1.0,
        };
        const eff_rendered_bg = ui_verifier.sampleCompositedBg(chrome_slice, idx, rendered_bg, gx, gy);
        const rendered_ratio = ui_verifier.contrastRatio(inst.fill_rgba, eff_rendered_bg);
        if (rendered_ratio < chrome_rep.min_contrast_ratio) {
            chrome_rep.min_contrast_ratio = rendered_ratio;
        }
        const req_ratio = if (r[3] >= 18.0) @min(min_aa_ratio, 3.0) else min_aa_ratio;
        if (rendered_ratio < req_ratio) {
            chrome_rep.contrast_violations += 1;
        }
    }
}

fn isValidColor(c: theme.Color) bool {
    for (c) |ch| {
        if (!std.math.isFinite(ch) or ch < 0.0 or ch > 1.0) return false;
    }
    return true;
}

fn checkChromeSafeArea(
    instances: []const instance.Instance,
    viewport_w: f32,
    viewport_h: f32,
    safe_area: [4]f32,
    check_bezel_bottom: bool,
) u32 {
    const min_x = safe_area[3];
    const min_y = safe_area[0];
    const max_x = viewport_w - safe_area[1];
    const max_y = viewport_h - safe_area[2];
    var viols: u32 = 0;
    for (instances) |*inst| {
        const k = std.enums.fromInt(instance.Kind, inst.kind) orelse continue;
        const is_glyph = (k == .glyph);
        const is_cta = (k == .rect and inst.node_id == 3);
        const is_bezel = (k == .rect and inst.node_id == 4 and check_bezel_bottom);
        if (!is_glyph and !is_cta and !is_bezel) continue;
        if (is_glyph and inst.fill_rgba[3] <= 0.05) continue;
        const r = if (inst.clipEnabled()) kit.intersectRects(inst.rect, inst.clip_rect) else inst.rect;
        if (!std.math.isFinite(r[0]) or !std.math.isFinite(r[1]) or !std.math.isFinite(r[2]) or !std.math.isFinite(r[3])) {
            viols += 1;
            continue;
        }
        if (r[2] <= 0.5 or r[3] <= 0.5) continue;
        if (r[0] < min_x - 0.5 or r[1] < min_y - 0.5 or
            r[0] + r[2] > max_x + 0.5 or r[1] + r[3] > max_y + 0.5)
        {
            viols += 1;
        }
    }
    return viols;
}

/// Renders a declarative marketing poster into `out_fb` using:
/// 1. `spec.background` via `effect_ir.evalRegion` (unified Effect IR),
/// 2. Poster typography, CTA pill, soft drop shadow, and device bezel via `kit.DrawBuilder`,
/// 3. Built-in `ui_verifier` QA + safe-area validation,
/// 4. Dual-source device viewport compositing (live Burin render or cropped raw RGBA/RGB24 blit).
pub fn renderPoster(
    spec: *const PosterSpec,
    source: ViewportSource,
    glyph_atlas: *atlas_mod.GlyphAtlas,
    out_fb: *cpu_raster.Framebuffer,
    scratch: *PosterScratch,
) RenderError!PosterQaReport {
    if (!spec.profile.isValid() or !spec.background.isValid()) return error.InvalidPosterSpec;
    if (!std.math.isFinite(spec.min_aa_ratio) or spec.min_aa_ratio < 1.0 or spec.min_aa_ratio > 21.0) {
        return error.InvalidPosterSpec;
    }
    const max_font_px: u16 = atlas_mod.ATLAS_H - atlas_mod.ATLAS_PADDING * 2;
    if ((spec.headline_px != 0 and (spec.headline_px < 6 or spec.headline_px > max_font_px)) or
        (spec.subheadline_px != 0 and (spec.subheadline_px < 6 or spec.subheadline_px > max_font_px)) or
        (spec.cta_px != 0 and (spec.cta_px < 6 or spec.cta_px > max_font_px)))
    {
        return error.InvalidPosterSpec;
    }
    const hf_check: f32 = @floatFromInt(spec.profile.height);
    if (!std.math.isFinite(spec.cta_y_offset_px) or @abs(spec.cta_y_offset_px) > hf_check) {
        return error.InvalidPosterSpec;
    }
    if (!isValidColor(spec.qa_bg_color) or !isValidColor(spec.text_color) or
        !isValidColor(spec.subtext_color) or !isValidColor(spec.cta_fill_color) or
        !isValidColor(spec.cta_text_color) or !isValidColor(spec.frame_color) or
        !isValidColor(spec.frame_border_color) or !isValidColor(spec.shadow_color))
    {
        return error.InvalidPosterSpec;
    }
    if (out_fb.width != spec.profile.width or out_fb.height != spec.profile.height) {
        return error.BufferTooSmall;
    }
    const need_bytes_u64: u64 = @as(u64, spec.profile.width) * @as(u64, spec.profile.height) * 4;
    if (need_bytes_u64 > std.math.maxInt(usize)) return error.BufferTooSmall;
    const need_bytes: usize = @intCast(need_bytes_u64);
    if (out_fb.pixels.len < need_bytes or
        scratch.backdrop_pixels.len < need_bytes or
        scratch.chrome_pixels.len < need_bytes)
    {
        return error.BufferTooSmall;
    }

    const out_slice = out_fb.pixels[0..need_bytes];
    const bg_slice = scratch.backdrop_pixels[0..need_bytes];
    const ch_slice = scratch.chrome_pixels[0..need_bytes];
    if (slicesOverlap(out_slice, bg_slice) or
        slicesOverlap(out_slice, ch_slice) or
        slicesOverlap(bg_slice, ch_slice))
    {
        return error.InvalidPosterSpec;
    }

    // Validate viewport source up front before rasterizing.
    switch (source) {
        .live_burin => |live| {
            if (live.width == 0 or live.height == 0 or
                live.width > cpu_raster.MAX_FB_DIM or live.height > cpu_raster.MAX_FB_DIM or
                !isValidColor(live.clear_color))
            {
                return error.InvalidViewportSource;
            }
            const vp_bytes_u64: u64 = @as(u64, live.width) * @as(u64, live.height) * 4;
            if (vp_bytes_u64 > std.math.maxInt(usize) or @as(u64, scratch.viewport_pixels.len) < vp_bytes_u64) {
                return error.BufferTooSmall;
            }
            const vp_bytes: usize = @intCast(vp_bytes_u64);
            const vp_slice = scratch.viewport_pixels[0..vp_bytes];
            if (slicesOverlap(vp_slice, out_slice) or
                slicesOverlap(vp_slice, bg_slice) or
                slicesOverlap(vp_slice, ch_slice))
            {
                return error.InvalidPosterSpec;
            }
            if (scratch.viewport_blur_scratch) |blur| {
                if (@as(u64, blur.len) < vp_bytes_u64) return error.BufferTooSmall;
                const blur_slice = blur[0..vp_bytes];
                if (slicesOverlap(blur_slice, vp_slice) or
                    slicesOverlap(blur_slice, out_slice) or
                    slicesOverlap(blur_slice, bg_slice) or
                    slicesOverlap(blur_slice, ch_slice))
                {
                    return error.InvalidPosterSpec;
                }
            }
        },
        .raw_rgba => |raw| {
            if (raw.width == 0 or raw.height == 0 or
                raw.width > cpu_raster.MAX_FB_DIM or raw.height > cpu_raster.MAX_FB_DIM)
            {
                return error.InvalidViewportSource;
            }
            if (@as(u64, raw.crop_top_px) + @as(u64, raw.crop_bottom_px) >= @as(u64, raw.height)) {
                return error.InvalidViewportSource;
            }
            const px_count = std.math.mul(u64, raw.width, raw.height) catch return error.InvalidViewportSource;
            const need_u64 = std.math.mul(u64, px_count, 4) catch return error.InvalidViewportSource;
            if (@as(u64, raw.pixels.len) < need_u64) return error.InvalidViewportSource;
        },
        .raw_rgb24 => |raw| {
            if (raw.width == 0 or raw.height == 0 or
                raw.width > cpu_raster.MAX_FB_DIM or raw.height > cpu_raster.MAX_FB_DIM)
            {
                return error.InvalidViewportSource;
            }
            if (@as(u64, raw.crop_top_px) + @as(u64, raw.crop_bottom_px) >= @as(u64, raw.height)) {
                return error.InvalidViewportSource;
            }
            const px_count = std.math.mul(u64, raw.width, raw.height) catch return error.InvalidViewportSource;
            const need_u64 = std.math.mul(u64, px_count, 3) catch return error.InvalidViewportSource;
            if (@as(u64, raw.pixels.len) < need_u64) return error.InvalidViewportSource;
        },
    }

    const wf: f32 = @floatFromInt(spec.profile.width);
    const hf: f32 = @floatFromInt(spec.profile.height);
    const sa = spec.profile.safe_area;
    const safe_x = sa[3];
    const safe_y = sa[0];
    const safe_w = wf - sa[3] - sa[1];
    const safe_h = hf - sa[0] - sa[2];

    // 1. Evaluate unified Effect IR backdrop into a logical-sized view of `out_fb`.
    var bg_fb = cpu_raster.Framebuffer.init(spec.profile.width, spec.profile.height, bg_slice);
    var work_fb = cpu_raster.Framebuffer.init(spec.profile.width, spec.profile.height, out_slice);
    bg_fb.clear(spec.qa_bg_color);
    work_fb.clear(spec.qa_bg_color);
    effect_ir.evalRegion(&spec.background, &bg_fb, &work_fb);

    // 2. Compute layout geometry for headline, subheadline, optional CTA, and framed device viewport.
    const head_px: u16 = if (spec.headline_px > 0)
        spec.headline_px
    else
        @intFromFloat(std.math.clamp(wf * (if (spec.profile.layout == .landscape_split) @as(f32, 0.042) else @as(f32, 0.056)), 14.0, 96.0));
    const sub_px: u16 = if (spec.subheadline_px > 0)
        spec.subheadline_px
    else
        @intFromFloat(std.math.clamp(@as(f32, @floatFromInt(head_px)) * 0.52, 11.0, 48.0));
    const cta_px: u16 = if (spec.cta_px > 0)
        spec.cta_px
    else
        @intFromFloat(std.math.clamp(@as(f32, @floatFromInt(head_px)) * 0.45, 11.0, 40.0));

    var viewport_rect: [4]f32 = .{ 0, 0, 0, 0 };
    var bezel_rect: [4]f32 = .{ 0, 0, 0, 0 };
    const bezel = spec.profile.bezel_width;
    const do_bleed = spec.bottom_bleed and spec.profile.layout == .portrait_hero;

    // Precompute bezel and viewport rects so the device bezel is painted BEFORE copy/CTA,
    // ensuring `ui_verifier` checks all glyphs against the bezel border and bezel never paints over text.
    const outer_r = spec.profile.corner_radius + bezel;
    const br_bottom: f32 = if (do_bleed) 0.0 else outer_r;

    var ui = kit.DrawBuilder.init(scratch.chrome_instances, theme.resolve(true), glyph_atlas);
    const has_cta_text = std.mem.trim(u8, spec.cta_label, " \t\r\n").len > 0;

    if (spec.profile.layout == .portrait_hero) {
        const head_h: f32 = @as(f32, @floatFromInt(head_px)) * 1.4;
        const sub_h: f32 = if (spec.subheadline.len > 0) @as(f32, @floatFromInt(sub_px)) * 1.5 else 0.0;
        const gap: f32 = @max(8.0, @as(f32, @floatFromInt(head_px)) * 0.35);
        const cta_h: f32 = @as(f32, @floatFromInt(cta_px)) * 2.1;

        var frame_top = safe_y + head_h + gap;
        if (spec.subheadline.len > 0) frame_top += sub_h + gap;
        if (spec.cta_label.len > 0) {
            frame_top = frame_top + spec.cta_y_offset_px + cta_h + gap * 1.4;
        } else {
            frame_top += gap * 0.8;
        }

        const frame_w = safe_w * 0.88;
        const frame_x = safe_x + (safe_w - frame_w) * 0.5;
        const frame_h = if (do_bleed)
            @max(32.0, hf - frame_top + bezel)
        else
            @max(32.0, (hf - sa[2]) - frame_top);
        bezel_rect = .{ frame_x, frame_top, frame_w, frame_h };
        viewport_rect = .{
            frame_x + bezel,
            frame_top + bezel,
            @max(8.0, frame_w - bezel * 2.0),
            if (do_bleed) @max(8.0, hf - (frame_top + bezel)) else @max(8.0, frame_h - bezel * 2.0),
        };

        try ui.push(.{
            .rect = bezel_rect,
            .radii = .{ outer_r, outer_r, br_bottom, br_bottom },
            .fill_rgba = spec.frame_color,
            .border_rgba = spec.frame_border_color,
            .border_width = @max(1.0, bezel * 0.18),
            .shadow_rgba = spec.shadow_color,
            .shadow_blur = @max(8.0, wf * 0.025),
            .shadow_offset_y = @max(6.0, wf * 0.015),
            .kind = @backingInt(instance.Kind.rect),
            .node_id = 4,
        });

        try ui.textBox(safe_x, safe_y, safe_w, head_h, spec.headline, head_px, spec.text_color, .fit, 0.0);
        var cursor_y = safe_y + head_h + gap;

        if (spec.subheadline.len > 0) {
            try ui.textBox(safe_x, cursor_y, safe_w, sub_h, spec.subheadline, sub_px, spec.subtext_color, .fit, 0.0);
            cursor_y += sub_h + gap;
        }

        if (spec.cta_label.len > 0) {
            const cta_w: f32 = @min(safe_w, @max(cta_h * 2.6, @as(f32, @floatFromInt(spec.cta_label.len)) * @as(f32, @floatFromInt(cta_px)) * 0.72 + cta_h));
            const cta_x = safe_x + (safe_w - cta_w) * 0.5;
            const cta_y = cursor_y + spec.cta_y_offset_px;
            const cta_text_w = cta_w - cta_h * 0.8;
            if (has_cta_text and cta_text_w <= 0.0) return error.InvalidPosterSpec;
            try ui.push(.{
                .rect = .{ cta_x, cta_y, cta_w, cta_h },
                .radii = .{ cta_h * 0.5, cta_h * 0.5, cta_h * 0.5, cta_h * 0.5 },
                .fill_rgba = spec.cta_fill_color,
                .kind = @backingInt(instance.Kind.rect),
                .node_id = 3,
            });
            const cta_glyphs_before = ui.len;
            try ui.textBox(
                cta_x + cta_h * 0.4,
                cta_y + (cta_h - @as(f32, @floatFromInt(cta_px))) * 0.5,
                @max(0.0, cta_text_w),
                @as(f32, @floatFromInt(cta_px)) * 1.3,
                spec.cta_label,
                cta_px,
                spec.cta_text_color,
                .clip,
                0.0,
            );
            if (has_cta_text and ui.len == cta_glyphs_before) return error.InvalidPosterSpec;
        }
    } else {
        // Landscape split: copy column on left (54%), framed device viewport on right (42%).
        const copy_w = safe_w * 0.54;
        const head_h: f32 = @as(f32, @floatFromInt(head_px)) * 1.45;
        const sub_h: f32 = if (spec.subheadline.len > 0) @as(f32, @floatFromInt(sub_px)) * 1.55 else 0.0;
        const gap: f32 = @max(6.0, @as(f32, @floatFromInt(head_px)) * 0.35);

        const frame_x = safe_x + copy_w + safe_w * 0.04;
        const frame_w = safe_w * 0.42;
        const frame_y = safe_y + safe_h * 0.06;
        const frame_h = safe_h * 0.88;
        bezel_rect = .{ frame_x, frame_y, frame_w, frame_h };
        viewport_rect = .{
            frame_x + bezel,
            frame_y + bezel,
            @max(8.0, frame_w - bezel * 2.0),
            @max(8.0, frame_h - bezel * 2.0),
        };

        try ui.push(.{
            .rect = bezel_rect,
            .radii = .{ outer_r, outer_r, br_bottom, br_bottom },
            .fill_rgba = spec.frame_color,
            .border_rgba = spec.frame_border_color,
            .border_width = @max(1.0, bezel * 0.18),
            .shadow_rgba = spec.shadow_color,
            .shadow_blur = @max(8.0, wf * 0.025),
            .shadow_offset_y = @max(6.0, wf * 0.015),
            .kind = @backingInt(instance.Kind.rect),
            .node_id = 4,
        });

        var cursor_y = safe_y + safe_h * 0.16;
        try ui.textBox(safe_x, cursor_y, copy_w, head_h, spec.headline, head_px, spec.text_color, .fit, 0.0);
        cursor_y += head_h + gap;

        if (spec.subheadline.len > 0) {
            try ui.textBox(safe_x, cursor_y, copy_w, sub_h, spec.subheadline, sub_px, spec.subtext_color, .fit, 0.0);
            cursor_y += sub_h + gap * 1.2;
        }

        if (spec.cta_label.len > 0) {
            const cta_h: f32 = @as(f32, @floatFromInt(cta_px)) * 2.1;
            const cta_w: f32 = @min(copy_w, @max(cta_h * 2.4, @as(f32, @floatFromInt(spec.cta_label.len)) * @as(f32, @floatFromInt(cta_px)) * 0.72 + cta_h));
            const cta_y = cursor_y + spec.cta_y_offset_px;
            const cta_text_w = cta_w - cta_h * 0.8;
            if (has_cta_text and cta_text_w <= 0.0) return error.InvalidPosterSpec;
            try ui.push(.{
                .rect = .{ safe_x, cta_y, cta_w, cta_h },
                .radii = .{ cta_h * 0.5, cta_h * 0.5, cta_h * 0.5, cta_h * 0.5 },
                .fill_rgba = spec.cta_fill_color,
                .kind = @backingInt(instance.Kind.rect),
                .node_id = 3,
            });
            const cta_glyphs_before = ui.len;
            try ui.textBox(
                safe_x + cta_h * 0.4,
                cta_y + (cta_h - @as(f32, @floatFromInt(cta_px))) * 0.5,
                @max(0.0, cta_text_w),
                @as(f32, @floatFromInt(cta_px)) * 1.3,
                spec.cta_label,
                cta_px,
                spec.cta_text_color,
                .clip,
                0.0,
            );
            if (has_cta_text and ui.len == cta_glyphs_before) return error.InvalidPosterSpec;
        }
    }

    // 3. Automated QA gate via `ui_verifier` + rendered-backdrop contrast + safe-area + visible viewport check.
    const chrome_slice = ui.slice();
    var chrome_rep = ui_verifier.verifyInstancesWithPolicy(
        chrome_slice,
        wf,
        hf,
        spec.qa_bg_color,
        spec.min_aa_ratio,
        .{
            .min_glyphs = if (spec.headline.len > 0) 1 else 0,
            .max_empty_area_ratio = 1.0,
            .min_cursor_regions = 0,
            .cursor_count = 0,
        },
    );
    verifyRenderedCopyContrast(chrome_slice, &work_fb, spec.min_aa_ratio, &chrome_rep);

    var sa_viols = checkChromeSafeArea(chrome_slice, wf, hf, sa, !do_bleed);
    for (chrome_slice) |*inst| {
        const k = std.enums.fromInt(instance.Kind, inst.kind) orelse continue;
        if (k != .glyph or inst.fill_rgba[3] <= 0.05) continue;
        const r = if (inst.clipEnabled()) kit.intersectRects(inst.rect, inst.clip_rect) else inst.rect;
        if (r[2] <= 0.5 or r[3] <= 0.5) continue;
        const ov = kit.intersectRects(r, viewport_rect);
        if (ov[2] > 0.5 and ov[3] > 0.5) {
            sa_viols += 1;
        }
    }
    const vis_x0 = @max(0.0, viewport_rect[0]);
    const vis_y0 = @max(0.0, viewport_rect[1]);
    const vis_x1 = @min(wf, viewport_rect[0] + viewport_rect[2]);
    const vis_y1 = @min(hf, viewport_rect[1] + viewport_rect[3]);
    if ((vis_x1 - vis_x0) < 8.0 or (vis_y1 - vis_y0) < 8.0) {
        sa_viols += 1;
    }

    var qa: PosterQaReport = .{
        .chrome_report = chrome_rep,
        .safe_area_violations = sa_viols,
        .viewport_rect = viewport_rect,
    };
    if (spec.fail_on_qa and !qa.ok()) {
        return error.PosterQaFailed;
    }

    // 4. Rasterize poster chrome onto transparent staging buffer and composite over Effect IR backdrop.
    var chrome_fb = cpu_raster.Framebuffer.init(spec.profile.width, spec.profile.height, ch_slice);
    cpu_raster.rasterizeWithAtlas(&chrome_fb, chrome_slice, .{ 0.0, 0.0, 0.0, 0.0 }, glyph_atlas, null);
    compositeOverRgba(&work_fb, &chrome_fb);

    // 5. Render or blit the dual-source viewport into `viewport_rect` with rounded-rect AA clipping.
    switch (source) {
        .live_burin => |live| {
            const vp_bytes: usize = @as(usize, live.width) * @as(usize, live.height) * 4;
            var vp_fb = cpu_raster.Framebuffer.init(live.width, live.height, scratch.viewport_pixels[0..vp_bytes]);
            const blur_opt: ?[]u8 = if (scratch.viewport_blur_scratch) |b| b[0..vp_bytes] else null;
            cpu_raster.rasterizeWithAtlases(
                &vp_fb,
                live.instances,
                live.clear_color,
                live.glyph_atlas,
                live.image_atlas,
                blur_opt,
            );
            blitRoundedViewport(
                &work_fb,
                viewport_rect,
                spec.profile.corner_radius,
                do_bleed,
                spec.viewport_fit,
                vp_fb.pixels,
                live.width,
                live.height,
                4,
                0,
                0,
            );
        },
        .raw_rgba => |raw| {
            blitRoundedViewport(
                &work_fb,
                viewport_rect,
                spec.profile.corner_radius,
                do_bleed,
                spec.viewport_fit,
                raw.pixels,
                raw.width,
                raw.height,
                4,
                raw.crop_top_px,
                raw.crop_bottom_px,
            );
        },
        .raw_rgb24 => |raw| {
            blitRoundedViewport(
                &work_fb,
                viewport_rect,
                spec.profile.corner_radius,
                do_bleed,
                spec.viewport_fit,
                raw.pixels,
                raw.width,
                raw.height,
                3,
                raw.crop_top_px,
                raw.crop_bottom_px,
            );
        },
    }

    qa.framebuffer_hash = work_fb.hash64();
    return qa;
}

/// Renders a poster via `renderPoster` and immediately encodes a store-ready 24-bit sRGB PNG
/// (zero alpha channel, `sRGB` chunk, exact profile dimensions) into `png_out` with zero intermediate files.
pub fn renderPosterRgb24(
    spec: *const PosterSpec,
    source: ViewportSource,
    glyph_atlas: *atlas_mod.GlyphAtlas,
    out_fb: *cpu_raster.Framebuffer,
    scratch: *PosterScratch,
    png_out: []u8,
) RenderError!struct { qa: PosterQaReport, png: []const u8 } {
    const qa = try renderPoster(spec, source, glyph_atlas, out_fb, scratch);
    const need_bytes: usize = @as(usize, spec.profile.width) * @as(usize, spec.profile.height) * 4;
    const enc_fb = cpu_raster.Framebuffer.init(spec.profile.width, spec.profile.height, out_fb.pixels[0..need_bytes]);
    const png = try cpu_raster.encodePngRgb24(&enc_fb, png_out);
    return .{ .qa = qa, .png = png };
}

test "store_studio renders live Burin viewport into portrait & landscape posters as 24-bit RGB8 PNGs" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    const profile: DeviceProfile = .{
        .name = "test-portrait",
        .width = 160,
        .height = 280,
        .safe_area = .{ 12, 10, 10, 10 },
        .corner_radius = 12,
        .bezel_width = 4,
        .layout = .portrait_hero,
    };
    const recipe = try effect_ir.EffectRecipe.posterBackdrop(
        .{ 0, 0, @floatFromInt(profile.width), @floatFromInt(profile.height) },
        .{ 0.05, 0.07, 0.14, 1.0 },
        .{ 0.14, 0.10, 0.28, 1.0 },
        null,
        0.015,
    );

    // Live Burin inner scene (solid cobalt card + bright header bar).
    const live_insts = [_]instance.Instance{
        .{
            .rect = .{ 4, 4, 72, 24 },
            .radii = .{ 6, 6, 6, 6 },
            .fill_rgba = .{ 0.18, 0.62, 0.96, 1.0 },
            .kind = @backingInt(instance.Kind.rect),
        },
        .{
            .rect = .{ 4, 34, 72, 60 },
            .radii = .{ 8, 8, 8, 8 },
            .fill_rgba = .{ 0.12, 0.16, 0.24, 1.0 },
            .kind = @backingInt(instance.Kind.rect),
        },
    };

    const spec: PosterSpec = .{
        .profile = profile,
        .headline = "FAST UI",
        .subheadline = "ZERO ALLOC",
        .cta_label = "START",
        .background = recipe,
        .qa_bg_color = .{ 0.05, 0.07, 0.14, 1.0 },
        .bottom_bleed = true,
    };

    const px_len: usize = @as(usize, profile.width) * @as(usize, profile.height) * 4;
    const out_px = try gpa.alloc(u8, px_len);
    defer gpa.free(out_px);
    const bg_px = try gpa.alloc(u8, px_len);
    defer gpa.free(bg_px);
    const ch_px = try gpa.alloc(u8, px_len);
    defer gpa.free(ch_px);
    const vp_px = try gpa.alloc(u8, 80 * 120 * 4);
    defer gpa.free(vp_px);
    const png_buf = try gpa.alloc(u8, try cpu_raster.pngRgb24BufferSize(profile.width, profile.height));
    defer gpa.free(png_buf);

    var chrome_insts: [512]instance.Instance = @splat(.{});
    var fb = cpu_raster.Framebuffer.init(profile.width, profile.height, out_px);
    var scratch: PosterScratch = .{
        .backdrop_pixels = bg_px,
        .chrome_pixels = ch_px,
        .viewport_pixels = vp_px,
        .chrome_instances = &chrome_insts,
    };

    const res1 = try renderPosterRgb24(&spec, .{ .live_burin = .{
        .instances = &live_insts,
        .width = 80,
        .height = 120,
        .clear_color = .{ 0.04, 0.05, 0.09, 1.0 },
        .glyph_atlas = ga,
    } }, ga, &fb, &scratch, png_buf);
    try std.testing.expect(res1.qa.ok());
    try std.testing.expectEqual(@as(u8, 2), res1.png[25]); // 24-bit RGB8 PNG (color type 2)

    // Deterministic replay check: second run must produce identical framebuffer hash.
    const res2 = try renderPosterRgb24(&spec, .{ .live_burin = .{
        .instances = &live_insts,
        .width = 80,
        .height = 120,
        .clear_color = .{ 0.04, 0.05, 0.09, 1.0 },
        .glyph_atlas = ga,
    } }, ga, &fb, &scratch, png_buf);
    try std.testing.expectEqual(res1.qa.framebuffer_hash, res2.qa.framebuffer_hash);
}

test "store_studio raw_rgba crops top/bottom safe areas and rejects clipped CTA via ui_verifier QA" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    const profile: DeviceProfile = .{
        .name = "test-raw-crop",
        .width = 160,
        .height = 100,
        .safe_area = .{ 8, 8, 8, 8 },
        .corner_radius = 8,
        .bezel_width = 2,
        .layout = .landscape_split,
    };
    const recipe = try effect_ir.EffectRecipe.posterBackdrop(
        .{ 0, 0, 160, 100 },
        .{ 0.05, 0.06, 0.12, 1.0 },
        .{ 0.10, 0.12, 0.22, 1.0 },
        null,
        0.0,
    );

    // Synthetic external 32x40 capture: top 8 rows bright red (status bar), middle 24 rows pure green, bottom 8 rows bright red.
    var raw_px: [32 * 40 * 4]u8 = @splat(0);
    var y: u32 = 0;
    while (y < 40) : (y += 1) {
        var x: u32 = 0;
        while (x < 32) : (x += 1) {
            const off = (@as(usize, y) * 32 + @as(usize, x)) * 4;
            if (y < 8 or y >= 32) {
                raw_px[off..][0..4].* = .{ 255, 0, 0, 255 };
            } else {
                raw_px[off..][0..4].* = .{ 0, 220, 40, 255 };
            }
        }
    }

    const px_len: usize = 160 * 100 * 4;
    const out_px = try gpa.alloc(u8, px_len);
    defer gpa.free(out_px);
    const bg_px = try gpa.alloc(u8, px_len);
    defer gpa.free(bg_px);
    const ch_px = try gpa.alloc(u8, px_len);
    defer gpa.free(ch_px);
    var chrome_insts: [512]instance.Instance = @splat(.{});
    var fb = cpu_raster.Framebuffer.init(160, 100, out_px);
    var scratch: PosterScratch = .{
        .backdrop_pixels = bg_px,
        .chrome_pixels = ch_px,
        .chrome_instances = &chrome_insts,
    };

    const good_spec: PosterSpec = .{
        .profile = profile,
        .headline = "BURIN",
        .subheadline = "FAST",
        .background = recipe,
        .qa_bg_color = .{ 0.05, 0.06, 0.12, 1.0 },
    };
    const qa = try renderPoster(&good_spec, .{ .raw_rgba = .{
        .pixels = &raw_px,
        .width = 32,
        .height = 40,
        .crop_top_px = 8,
        .crop_bottom_px = 8,
    } }, ga, &fb, &scratch);
    try std.testing.expect(qa.ok());

    // Sample near top, center, and bottom of rendered viewport along horizontal centerline:
    // all three must be pure green (both top and bottom red bars completely cropped!).
    const cx: u32 = @intFromFloat(qa.viewport_rect[0] + qa.viewport_rect[2] * 0.5);
    const sample_ys = [_]u32{
        @intFromFloat(qa.viewport_rect[1] + 2.0),
        @intFromFloat(qa.viewport_rect[1] + qa.viewport_rect[3] * 0.5),
        @intFromFloat(qa.viewport_rect[1] + qa.viewport_rect[3] - 3.0),
    };
    for (sample_ys) |sy| {
        const s_off = (@as(usize, sy) * 160 + @as(usize, cx)) * 4;
        try std.testing.expectEqual(@as(u8, 0), out_px[s_off + 0]);
        try std.testing.expect(out_px[s_off + 1] > 200);
    }

    // Falsification: push CTA down into bottom safe-area inset -> MUST fail with error.PosterQaFailed!
    var bad_spec = good_spec;
    bad_spec.cta_label = "CLIPPED";
    bad_spec.cta_y_offset_px = 40.0;
    try std.testing.expectError(error.PosterQaFailed, renderPoster(&bad_spec, .{ .raw_rgba = .{
        .pixels = &raw_px,
        .width = 32,
        .height = 40,
        .crop_top_px = 8,
        .crop_bottom_px = 8,
    } }, ga, &fb, &scratch));
}

test "store_studio rejects u32 crop overflow, non-finite offsets/colors, and oversized profiles" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    var bad_prof = DeviceProfile.iphone_6_9;
    bad_prof.width = cpu_raster.MAX_FB_DIM + 1;
    try std.testing.expect(!bad_prof.isValid());

    const prof: DeviceProfile = .{
        .name = "small-edge",
        .width = 64,
        .height = 64,
        .safe_area = .{ 4, 4, 4, 4 },
        .corner_radius = 4,
        .bezel_width = 2,
        .layout = .portrait_hero,
    };
    const recipe = try effect_ir.EffectRecipe.posterBackdrop(
        .{ 0, 0, 64, 64 },
        .{ 0.05, 0.06, 0.12, 1.0 },
        .{ 0.10, 0.12, 0.22, 1.0 },
        null,
        0.0,
    );
    var out_px: [64 * 64 * 4]u8 = @splat(0);
    var bg_px: [64 * 64 * 4]u8 = @splat(0);
    var ch_px: [64 * 64 * 4]u8 = @splat(0);
    var chrome_insts: [256]instance.Instance = @splat(.{});
    var fb = cpu_raster.Framebuffer.init(64, 64, &out_px);
    var scratch: PosterScratch = .{
        .backdrop_pixels = &bg_px,
        .chrome_pixels = &ch_px,
        .chrome_instances = &chrome_insts,
    };

    var raw_px: [4 * 4 * 4]u8 = @splat(255);
    const valid_spec: PosterSpec = .{
        .profile = prof,
        .headline = "OK",
        .background = recipe,
    };

    // u32 overflow in crop_top_px + crop_bottom_px must return error.InvalidViewportSource.
    try std.testing.expectError(error.InvalidViewportSource, renderPoster(&valid_spec, .{ .raw_rgba = .{
        .pixels = &raw_px,
        .width = 4,
        .height = 4,
        .crop_top_px = 0xFFFF_FFFF,
        .crop_bottom_px = 1,
    } }, ga, &fb, &scratch));

    // NaN cta_y_offset_px and out-of-range colors must return error.InvalidPosterSpec.
    var nan_spec = valid_spec;
    nan_spec.cta_y_offset_px = std.math.nan(f32);
    try std.testing.expectError(error.InvalidPosterSpec, renderPoster(&nan_spec, .{ .raw_rgba = .{
        .pixels = &raw_px,
        .width = 4,
        .height = 4,
    } }, ga, &fb, &scratch));

    var bad_col_spec = valid_spec;
    bad_col_spec.text_color = .{ 2.0, 0.0, 0.0, 1.0 };
    try std.testing.expectError(error.InvalidPosterSpec, renderPoster(&bad_col_spec, .{ .raw_rgba = .{
        .pixels = &raw_px,
        .width = 4,
        .height = 4,
    } }, ga, &fb, &scratch));
}

test "store_studio guards blur scratch, raw overflow, font bounds, aliasing, RGBA alpha, rendered contrast, bleed visibility, and aspect fit" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    const prof: DeviceProfile = .{
        .name = "guard-test",
        .width = 160,
        .height = 280,
        .safe_area = .{ 12, 10, 10, 10 },
        .corner_radius = 10,
        .bezel_width = 4,
        .layout = .portrait_hero,
    };
    const dark_recipe = try effect_ir.EffectRecipe.posterBackdrop(
        .{ 0, 0, 160, 280 },
        .{ 0.05, 0.08, 0.20, 1.0 },
        .{ 0.05, 0.08, 0.20, 1.0 },
        null,
        0.0,
    );
    const white_recipe = try effect_ir.EffectRecipe.posterBackdrop(
        .{ 0, 0, 160, 280 },
        .{ 1.0, 1.0, 1.0, 1.0 },
        .{ 1.0, 1.0, 1.0, 1.0 },
        null,
        0.0,
    );

    const px_len: usize = 160 * 280 * 4;
    const out_px = try gpa.alloc(u8, px_len + 16); // deliberately oversized to verify logical slice handling
    defer gpa.free(out_px);
    @memset(out_px, 0xAB);
    const bg_px = try gpa.alloc(u8, px_len);
    defer gpa.free(bg_px);
    const ch_px = try gpa.alloc(u8, px_len);
    defer gpa.free(ch_px);
    const vp_px = try gpa.alloc(u8, 32 * 32 * 4);
    defer gpa.free(vp_px);
    var chrome_insts: [512]instance.Instance = @splat(.{});
    var fb: cpu_raster.Framebuffer = .{ .width = 160, .height = 280, .pixels = out_px };
    var scratch: PosterScratch = .{
        .backdrop_pixels = bg_px,
        .chrome_pixels = ch_px,
        .viewport_pixels = vp_px,
        .chrome_instances = &chrome_insts,
    };
    const valid_spec: PosterSpec = .{
        .profile = prof,
        .headline = "HI",
        .background = dark_recipe,
    };

    // 1. Undersized viewport_blur_scratch must return BufferTooSmall.
    var tiny_blur: [1]u8 = .{0};
    var bad_blur_scratch = scratch;
    bad_blur_scratch.viewport_blur_scratch = &tiny_blur;
    try std.testing.expectError(error.BufferTooSmall, renderPoster(&valid_spec, .{ .live_burin = .{
        .instances = &.{},
        .width = 32,
        .height = 32,
        .clear_color = .{ 0, 0, 0, 1 },
    } }, ga, &fb, &bad_blur_scratch));

    // 2. Raw viewport u64 overflow dimensions must return InvalidViewportSource (no panic/wrap).
    var tiny_raw: [4]u8 = .{ 0, 0, 0, 255 };
    try std.testing.expectError(error.InvalidViewportSource, renderPoster(&valid_spec, .{ .raw_rgba = .{
        .pixels = &tiny_raw,
        .width = 0x8000_0000,
        .height = 0x8000_0000,
    } }, ga, &fb, &scratch));

    // 3. Unbounded font size overrides (< 6 or > ATLAS_H - 2*PADDING) must return InvalidPosterSpec.
    var bad_font_small = valid_spec;
    bad_font_small.headline_px = 1;
    try std.testing.expectError(error.InvalidPosterSpec, renderPoster(&bad_font_small, .{ .raw_rgba = .{
        .pixels = vp_px,
        .width = 32,
        .height = 32,
    } }, ga, &fb, &scratch));
    var bad_font_huge = valid_spec;
    bad_font_huge.headline_px = 65535;
    try std.testing.expectError(error.InvalidPosterSpec, renderPoster(&bad_font_huge, .{ .raw_rgba = .{
        .pixels = vp_px,
        .width = 32,
        .height = 32,
    } }, ga, &fb, &scratch));

    // 4. Aliased scratch and output buffers must return InvalidPosterSpec.
    var alias_scratch = scratch;
    alias_scratch.backdrop_pixels = out_px[0..px_len];
    try std.testing.expectError(error.InvalidPosterSpec, renderPoster(&valid_spec, .{ .raw_rgba = .{
        .pixels = vp_px,
        .width = 32,
        .height = 32,
    } }, ga, &fb, &alias_scratch));

    // 5. Transparent RGBA viewport pixels must composite over backdrop/frame, NOT overwrite with opaque red!
    var trans_red: [16 * 16 * 4]u8 = undefined;
    var ti: usize = 0;
    while (ti < trans_red.len) : (ti += 4) {
        trans_red[ti..][0..4].* = .{ 255, 0, 0, 0 }; // alpha == 0
    }
    const qa_trans = try renderPoster(&valid_spec, .{ .raw_rgba = .{
        .pixels = &trans_red,
        .width = 16,
        .height = 16,
    } }, ga, &fb, &scratch);
    try std.testing.expect(qa_trans.ok());
    // Trailing excess bytes beyond logical framebuffer must remain untouched (0xAB).
    try std.testing.expectEqual(@as(u8, 0xAB), out_px[px_len]);
    const vcx: u32 = @intFromFloat(qa_trans.viewport_rect[0] + qa_trans.viewport_rect[2] * 0.5);
    const vcy: u32 = @intFromFloat(qa_trans.viewport_rect[1] + qa_trans.viewport_rect[3] * 0.5);
    const vc_off = (@as(usize, vcy) * 160 + @as(usize, vcx)) * 4;
    // Frame color is dark slate (R ~ 36), definitely NOT 255 red!
    try std.testing.expect(out_px[vc_off + 0] < 80);

    // 6. White headline over solid white Effect IR backdrop MUST fail rendered-backdrop contrast QA even with dark qa_bg_color!
    var white_bg_spec = valid_spec;
    white_bg_spec.background = white_recipe;
    white_bg_spec.qa_bg_color = .{ 0.05, 0.08, 0.20, 1.0 }; // misleading dark qa_bg_color
    white_bg_spec.fail_on_qa = false;
    const white_qa = try renderPoster(&white_bg_spec, .{ .raw_rgba = .{
        .pixels = &trans_red,
        .width = 16,
        .height = 16,
    } }, ga, &fb, &scratch);
    try std.testing.expect(!white_qa.ok());
    try std.testing.expect(white_qa.chrome_report.contrast_violations > 0);

    // 7. Portrait bottom bleed with hidden off-canvas viewport MUST fail QA.
    var hidden_vp_spec = valid_spec;
    hidden_vp_spec.cta_label = "X";
    hidden_vp_spec.cta_y_offset_px = 220.0;
    try std.testing.expectError(error.PosterQaFailed, renderPoster(&hidden_vp_spec, .{ .raw_rgba = .{
        .pixels = &trans_red,
        .width = 16,
        .height = 16,
    } }, ga, &fb, &scratch));

    // 8. Narrow landscape profile where CTA text width <= 0 must return InvalidPosterSpec rather than passing with an empty CTA.
    const narrow_land: DeviceProfile = .{
        .name = "narrow-land",
        .width = 64,
        .height = 200,
        .safe_area = .{ 4, 4, 4, 4 },
        .corner_radius = 4,
        .bezel_width = 2,
        .layout = .landscape_split,
    };
    const narrow_recipe = try effect_ir.EffectRecipe.posterBackdrop(.{ 0, 0, 64, 200 }, .{ 0.05, 0.06, 0.12, 1.0 }, .{ 0.05, 0.06, 0.12, 1.0 }, null, 0.0);
    var narrow_fb = cpu_raster.Framebuffer.init(64, 200, out_px[0 .. 64 * 200 * 4]);
    const narrow_spec: PosterSpec = .{
        .profile = narrow_land,
        .headline = "A",
        .cta_label = "GO",
        .cta_px = 24,
        .background = narrow_recipe,
    };
    try std.testing.expectError(error.InvalidPosterSpec, renderPoster(&narrow_spec, .{ .raw_rgba = .{
        .pixels = &trans_red,
        .width = 16,
        .height = 16,
    } }, ga, &narrow_fb, &scratch));

    // 9. Blur scratch aliasing out_fb.pixels must return InvalidPosterSpec.
    var alias_blur_scratch = scratch;
    alias_blur_scratch.viewport_blur_scratch = out_px[0 .. 32 * 32 * 4];
    try std.testing.expectError(error.InvalidPosterSpec, renderPoster(&valid_spec, .{ .live_burin = .{
        .instances = &.{},
        .width = 32,
        .height = 32,
        .clear_color = .{ 0, 0, 0, 1 },
    } }, ga, &fb, &alias_blur_scratch));

    // 10. Large white headline over white backdrop with mid-grey qa_bg_color (ratio ~3.98) must STILL fail rendered contrast QA.
    var midgrey_white_spec = valid_spec;
    midgrey_white_spec.headline_px = 40;
    midgrey_white_spec.background = white_recipe;
    midgrey_white_spec.qa_bg_color = .{ 0.5, 0.5, 0.5, 1.0 };
    midgrey_white_spec.fail_on_qa = false;
    const midgrey_qa = try renderPoster(&midgrey_white_spec, .{ .raw_rgba = .{
        .pixels = &trans_red,
        .width = 16,
        .height = 16,
    } }, ga, &fb, &scratch);
    try std.testing.expect(!midgrey_qa.ok());
    try std.testing.expect(midgrey_qa.chrome_report.contrast_violations > 0);

    // 11. Aspect-ratio preservation (.cover vs .contain) on a wide 40x10 source (left half blue, right half yellow) inside a tall portrait viewport:
    // - .cover crops horizontally so left/right edges inside viewport are blue/yellow and top/bottom are NOT letterboxed;
    // - .contain letterboxes vertically so top/bottom of viewport show dark frame_color while center band shows blue (left) and yellow (right).
    var wide_src: [40 * 10 * 4]u8 = undefined;
    var wy: u32 = 0;
    while (wy < 10) : (wy += 1) {
        var wx: u32 = 0;
        while (wx < 40) : (wx += 1) {
            const off = (@as(usize, wy) * 40 + @as(usize, wx)) * 4;
            if (wx < 20) {
                wide_src[off..][0..4].* = .{ 0, 80, 240, 255 }; // blue left half
            } else {
                wide_src[off..][0..4].* = .{ 240, 220, 0, 255 }; // yellow right half
            }
        }
    }
    const qa_cover = try renderPoster(&valid_spec, .{ .raw_rgba = .{
        .pixels = &wide_src,
        .width = 40,
        .height = 10,
    } }, ga, &fb, &scratch);
    try std.testing.expect(qa_cover.ok());
    const top_x: u32 = @intFromFloat(qa_cover.viewport_rect[0] + qa_cover.viewport_rect[2] * 0.25);
    const top_y: u32 = @intFromFloat(qa_cover.viewport_rect[1] + 6.0);
    const top_off = (@as(usize, top_y) * 160 + @as(usize, top_x)) * 4;
    // In .cover, top of viewport is filled with the blue left half (B > 200), not dark slate frame_color.
    try std.testing.expect(out_px[top_off + 2] > 200);

    var contain_spec = valid_spec;
    contain_spec.viewport_fit = .contain;
    const qa_contain = try renderPoster(&contain_spec, .{ .raw_rgba = .{
        .pixels = &wide_src,
        .width = 40,
        .height = 10,
    } }, ga, &fb, &scratch);
    try std.testing.expect(qa_contain.ok());
    // In .contain, top of tall viewport is letterboxed with dark slate frame_color (B < 100), while center left is blue and center right is yellow.
    try std.testing.expect(out_px[top_off + 2] < 100);
    const mid_y: u32 = @intFromFloat(qa_contain.viewport_rect[1] + qa_contain.viewport_rect[3] * 0.5);
    const left_off = (@as(usize, mid_y) * 160 + @as(usize, @intFromFloat(qa_contain.viewport_rect[0] + qa_contain.viewport_rect[2] * 0.25))) * 4;
    const right_off = (@as(usize, mid_y) * 160 + @as(usize, @intFromFloat(qa_contain.viewport_rect[0] + qa_contain.viewport_rect[2] * 0.75))) * 4;
    try std.testing.expect(out_px[left_off + 2] > 200);
    try std.testing.expect(out_px[right_off + 0] > 200 and out_px[right_off + 1] > 180);
}
