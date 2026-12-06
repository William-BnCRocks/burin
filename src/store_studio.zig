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
    var i: usize = 0;
    while (i < n_px) : (i += 1) {
        const off = i * 4;
        const sa = src.pixels[off + 3];
        if (sa == 0) continue;
        if (sa == 255) {
            dst.pixels[off + 0] = src.pixels[off + 0];
            dst.pixels[off + 1] = src.pixels[off + 1];
            dst.pixels[off + 2] = src.pixels[off + 2];
            dst.pixels[off + 3] = 255;
            continue;
        }
        const a: u32 = sa;
        const inv_a: u32 = 255 - a;
        dst.pixels[off + 0] = @intCast((@as(u32, src.pixels[off + 0]) * a + @as(u32, dst.pixels[off + 0]) * inv_a + 127) / 255);
        dst.pixels[off + 1] = @intCast((@as(u32, src.pixels[off + 1]) * a + @as(u32, dst.pixels[off + 1]) * inv_a + 127) / 255);
        dst.pixels[off + 2] = @intCast((@as(u32, src.pixels[off + 2]) * a + @as(u32, dst.pixels[off + 2]) * inv_a + 127) / 255);
        dst.pixels[off + 3] = 255;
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
) [3]u8 {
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

    var out: [3]u8 = undefined;
    var c: usize = 0;
    while (c < 3) : (c += 1) {
        const c00: f32 = @floatFromInt(src_pixels[o00 + c]);
        const c10: f32 = @floatFromInt(src_pixels[o10 + c]);
        const c01: f32 = @floatFromInt(src_pixels[o01 + c]);
        const c11: f32 = @floatFromInt(src_pixels[o11 + c]);
        const top = c00 + (c10 - c00) * tx;
        const bot = c01 + (c11 - c01) * tx;
        const val = std.math.clamp(top + (bot - top) * ty, 0.0, 255.0);
        out[c] = @intFromFloat(val + 0.5);
    }
    return out;
}

fn blitRoundedViewport(
    dst: *cpu_raster.Framebuffer,
    dst_rect: [4]f32,
    corner_radius: f32,
    bottom_bleed: bool,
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

    const inv_w = 1.0 / @max(1.0, dst_rect[2]);
    const inv_h = 1.0 / @max(1.0, dst_rect[3]);

    var py: u32 = y_min;
    while (py < y_max) : (py += 1) {
        const fy = @as(f32, @floatFromInt(py)) + 0.5;
        const v = (fy - dst_rect[1]) * inv_h;
        const row_off = @as(usize, py) * @as(usize, dst.width) * 4;
        var px: u32 = x_min;
        while (px < x_max) : (px += 1) {
            const fx = @as(f32, @floatFromInt(px)) + 0.5;
            const d = roundedRectSdf(fx, fy, dst_rect, corner_radius, bottom_bleed);
            if (d >= 0.5) continue;
            const cov = std.math.clamp(0.5 - d, 0.0, 1.0);
            const u = (fx - dst_rect[0]) * inv_w;
            const rgb = sampleSourcePixel(src_pixels, src_w, bpp, crop_top, crop_h, u, v);
            const off = row_off + @as(usize, px) * 4;
            if (cov >= 0.999) {
                dst.pixels[off + 0] = rgb[0];
                dst.pixels[off + 1] = rgb[1];
                dst.pixels[off + 2] = rgb[2];
                dst.pixels[off + 3] = 255;
            } else {
                const a = cov;
                const inv_a = 1.0 - a;
                dst.pixels[off + 0] = @intFromFloat(std.math.clamp(@as(f32, @floatFromInt(rgb[0])) * a + @as(f32, @floatFromInt(dst.pixels[off + 0])) * inv_a, 0.0, 255.0) + 0.5);
                dst.pixels[off + 1] = @intFromFloat(std.math.clamp(@as(f32, @floatFromInt(rgb[1])) * a + @as(f32, @floatFromInt(dst.pixels[off + 1])) * inv_a, 0.0, 255.0) + 0.5);
                dst.pixels[off + 2] = @intFromFloat(std.math.clamp(@as(f32, @floatFromInt(rgb[2])) * a + @as(f32, @floatFromInt(dst.pixels[off + 2])) * inv_a, 0.0, 255.0) + 0.5);
                dst.pixels[off + 3] = 255;
            }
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
        },
        .raw_rgba => |raw| {
            if (raw.width == 0 or raw.height == 0) return error.InvalidViewportSource;
            if (@as(u64, raw.crop_top_px) + @as(u64, raw.crop_bottom_px) >= @as(u64, raw.height)) {
                return error.InvalidViewportSource;
            }
            const need_u64: u64 = @as(u64, raw.width) * @as(u64, raw.height) * 4;
            if (@as(u64, raw.pixels.len) < need_u64) return error.InvalidViewportSource;
        },
        .raw_rgb24 => |raw| {
            if (raw.width == 0 or raw.height == 0) return error.InvalidViewportSource;
            if (@as(u64, raw.crop_top_px) + @as(u64, raw.crop_bottom_px) >= @as(u64, raw.height)) {
                return error.InvalidViewportSource;
            }
            const need_u64: u64 = @as(u64, raw.width) * @as(u64, raw.height) * 3;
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

    // 1. Evaluate unified Effect IR backdrop into `out_fb`.
    var bg_fb = cpu_raster.Framebuffer.init(spec.profile.width, spec.profile.height, scratch.backdrop_pixels[0..need_bytes]);
    bg_fb.clear(spec.qa_bg_color);
    out_fb.clear(spec.qa_bg_color);
    effect_ir.evalRegion(&spec.background, &bg_fb, out_fb);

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
        const frame_x = (wf - frame_w) * 0.5;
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
            try ui.push(.{
                .rect = .{ cta_x, cta_y, cta_w, cta_h },
                .radii = .{ cta_h * 0.5, cta_h * 0.5, cta_h * 0.5, cta_h * 0.5 },
                .fill_rgba = spec.cta_fill_color,
                .kind = @backingInt(instance.Kind.rect),
                .node_id = 3,
            });
            try ui.textBox(
                cta_x + cta_h * 0.4,
                cta_y + (cta_h - @as(f32, @floatFromInt(cta_px))) * 0.5,
                @max(0.0, cta_w - cta_h * 0.8),
                @as(f32, @floatFromInt(cta_px)) * 1.3,
                spec.cta_label,
                cta_px,
                spec.cta_text_color,
                .clip,
                0.0,
            );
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
            try ui.push(.{
                .rect = .{ safe_x, cta_y, cta_w, cta_h },
                .radii = .{ cta_h * 0.5, cta_h * 0.5, cta_h * 0.5, cta_h * 0.5 },
                .fill_rgba = spec.cta_fill_color,
                .kind = @backingInt(instance.Kind.rect),
                .node_id = 3,
            });
            try ui.textBox(
                safe_x + cta_h * 0.4,
                cta_y + (cta_h - @as(f32, @floatFromInt(cta_px))) * 0.5,
                @max(0.0, cta_w - cta_h * 0.8),
                @as(f32, @floatFromInt(cta_px)) * 1.3,
                spec.cta_label,
                cta_px,
                spec.cta_text_color,
                .clip,
                0.0,
            );
        }
    }

    // 3. Automated QA gate via `ui_verifier` + safe-area check on poster chrome (glyphs, CTA pill, and non-bleed bezel).
    const chrome_slice = ui.slice();
    const chrome_rep = ui_verifier.verifyInstancesWithPolicy(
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
    const sa_viols = checkChromeSafeArea(chrome_slice, wf, hf, sa, !do_bleed);

    var qa: PosterQaReport = .{
        .chrome_report = chrome_rep,
        .safe_area_violations = sa_viols,
        .viewport_rect = viewport_rect,
    };
    if (spec.fail_on_qa and !qa.ok()) {
        return error.PosterQaFailed;
    }

    // 4. Rasterize poster chrome onto transparent staging buffer and composite over Effect IR backdrop.
    var chrome_fb = cpu_raster.Framebuffer.init(spec.profile.width, spec.profile.height, scratch.chrome_pixels[0..need_bytes]);
    cpu_raster.rasterizeWithAtlas(&chrome_fb, chrome_slice, .{ 0.0, 0.0, 0.0, 0.0 }, glyph_atlas, null);
    compositeOverRgba(out_fb, &chrome_fb);

    // 5. Render or blit the dual-source viewport into `viewport_rect` with rounded-rect AA clipping.
    switch (source) {
        .live_burin => |live| {
            const vp_bytes: usize = @as(usize, live.width) * @as(usize, live.height) * 4;
            var vp_fb = cpu_raster.Framebuffer.init(live.width, live.height, scratch.viewport_pixels[0..vp_bytes]);
            cpu_raster.rasterizeWithAtlases(
                &vp_fb,
                live.instances,
                live.clear_color,
                live.glyph_atlas,
                live.image_atlas,
                scratch.viewport_blur_scratch,
            );
            blitRoundedViewport(
                out_fb,
                viewport_rect,
                spec.profile.corner_radius,
                do_bleed,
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
                out_fb,
                viewport_rect,
                spec.profile.corner_radius,
                do_bleed,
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
                out_fb,
                viewport_rect,
                spec.profile.corner_radius,
                do_bleed,
                raw.pixels,
                raw.width,
                raw.height,
                3,
                raw.crop_top_px,
                raw.crop_bottom_px,
            );
        },
    }

    qa.framebuffer_hash = out_fb.hash64();
    return qa;
}

/// Renders a poster via `renderPoster` and immediately encodes a store-ready 24-bit sRGB PNG
/// (zero alpha channel, exact profile dimensions) into `png_out` with zero intermediate files.
pub fn renderPosterRgb24(
    spec: *const PosterSpec,
    source: ViewportSource,
    glyph_atlas: *atlas_mod.GlyphAtlas,
    out_fb: *cpu_raster.Framebuffer,
    scratch: *PosterScratch,
    png_out: []u8,
) RenderError!struct { qa: PosterQaReport, png: []const u8 } {
    const qa = try renderPoster(spec, source, glyph_atlas, out_fb, scratch);
    const png = try cpu_raster.encodePngRgb24(out_fb, png_out);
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
    const png_buf = try gpa.alloc(u8, cpu_raster.pngRgb24BufferSize(profile.width, profile.height));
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

    // Sample center of rendered viewport: must be pure green (red status/home bars completely cropped!).
    const cx: u32 = @intFromFloat(qa.viewport_rect[0] + qa.viewport_rect[2] * 0.5);
    const cy: u32 = @intFromFloat(qa.viewport_rect[1] + qa.viewport_rect[3] * 0.5);
    const c_off = (@as(usize, cy) * 160 + @as(usize, cx)) * 4;
    try std.testing.expectEqual(@as(u8, 0), out_px[c_off + 0]);
    try std.testing.expect(out_px[c_off + 1] > 200);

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
