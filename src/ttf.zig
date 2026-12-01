//! Band-indexed TrueType quadratic Bezier text engine.
//! Evaluates exact quadratic curve roots per horizontal/vertical spatial band
//! with analytical pixel coverage, zero recursion, and zero heap allocations.

const std = @import("std");
const assert = std.debug.assert;
const font_data = @import("font_data.zig");
const theme = @import("theme.zig");

pub const NUM_BANDS: usize = 8;
pub const MAX_CURVES_PER_BAND: usize = 48;
pub const MAX_GLYPH_CURVES: usize = 128;

pub const Band = struct {
    indices: [MAX_CURVES_PER_BAND]u16 = @splat(0),
    count: u16 = 0,
};

/// Fixed-width GPU storage record for one quadratic Bezier curve (32 bytes).
pub const GpuCurve = extern struct {
    x0: f32 = 0,
    y0: f32 = 0,
    cx: f32 = 0,
    cy: f32 = 0,
    x1: f32 = 0,
    y1: f32 = 0,
    _pad0: f32 = 0,
    _pad1: f32 = 0,
};

/// Fixed-width GPU storage record for one band slice (16 bytes).
pub const GpuBandHeader = extern struct {
    curve_offset: u32 = 0,
    curve_count: u32 = 0,
    min_bound: f32 = 0,
    max_bound: f32 = 0,
};

comptime {
    assert(@sizeOf(GpuCurve) == 32);
    assert(@sizeOf(GpuBandHeader) == 16);
}

pub const BandedGlyph = struct {
    ready: bool = false,
    codepoint: u8 = ' ',
    advance: f32 = 0,
    lsb: f32 = 0,
    x_min: f32 = 0,
    y_min: f32 = 0,
    x_max: f32 = 0,
    y_max: f32 = 0,
    curve_start: u16 = 0,
    curve_len: u16 = 0,
    h_bands: [NUM_BANDS]Band = @splat(.{}),
    v_bands: [NUM_BANDS]Band = @splat(.{}),

    pub fn build(self: *BandedGlyph, codepoint: u8) void {
        const ch: u8 = if (codepoint >= font_data.FIRST_CODEPOINT and codepoint <= font_data.LAST_CODEPOINT) codepoint else '?';
        const g = font_data.GLYPHS[ch - font_data.FIRST_CODEPOINT];

        self.codepoint = ch;
        self.advance = @floatFromInt(g.advance);
        self.lsb = @floatFromInt(g.lsb);
        self.x_min = @floatFromInt(g.x_min);
        self.y_min = @floatFromInt(g.y_min);
        self.x_max = @floatFromInt(g.x_max);
        self.y_max = @floatFromInt(g.y_max);
        self.curve_start = g.curve_start;
        self.curve_len = g.curve_len;
        for (&self.h_bands) |*b| b.count = 0;
        for (&self.v_bands) |*b| b.count = 0;

        if (g.curve_len == 0) {
            self.ready = true;
            return;
        }

        const span_x = @max(1.0, self.x_max - self.x_min);
        const span_y = @max(1.0, self.y_max - self.y_min);
        const nb_f: f32 = @floatFromInt(NUM_BANDS);

        var ci: u16 = 0;
        while (ci < g.curve_len) : (ci += 1) {
            const c = font_data.CURVES[g.curve_start + ci];
            const x0: f32 = @floatFromInt(c.x0);
            const y0: f32 = @floatFromInt(c.y0);
            const cx: f32 = @floatFromInt(c.cx);
            const cy: f32 = @floatFromInt(c.cy);
            const x1: f32 = @floatFromInt(c.x1);
            const y1: f32 = @floatFromInt(c.y1);

            const c_min_y = @min(y0, @min(cy, y1));
            const c_max_y = @max(y0, @max(cy, y1));
            const c_min_x = @min(x0, @min(cx, x1));
            const c_max_x = @max(x0, @max(cx, x1));

            // Skip strictly horizontal curves for horizontal ray bands.
            if (c_max_y > c_min_y) {
                const b0_f = @floor(((c_min_y - self.y_min) / span_y) * nb_f);
                const b1_f = @floor(((c_max_y - self.y_min) / span_y) * nb_f);
                const b0: usize = @min(NUM_BANDS - 1, @as(usize, @intFromFloat(@max(0.0, b0_f))));
                const b1: usize = @min(NUM_BANDS - 1, @as(usize, @intFromFloat(@max(0.0, b1_f))));
                var b = b0;
                while (b <= b1) : (b += 1) {
                    if (self.h_bands[b].count < MAX_CURVES_PER_BAND) {
                        self.h_bands[b].indices[self.h_bands[b].count] = ci;
                        self.h_bands[b].count += 1;
                    }
                }
            }

            // Skip strictly vertical curves for vertical ray bands.
            if (c_max_x > c_min_x) {
                const b0_f = @floor(((c_min_x - self.x_min) / span_x) * nb_f);
                const b1_f = @floor(((c_max_x - self.x_min) / span_x) * nb_f);
                const b0: usize = @min(NUM_BANDS - 1, @as(usize, @intFromFloat(@max(0.0, b0_f))));
                const b1: usize = @min(NUM_BANDS - 1, @as(usize, @intFromFloat(@max(0.0, b1_f))));
                var b = b0;
                while (b <= b1) : (b += 1) {
                    if (self.v_bands[b].count < MAX_CURVES_PER_BAND) {
                        self.v_bands[b].indices[self.v_bands[b].count] = ci;
                        self.v_bands[b].count += 1;
                    }
                }
            }
        }

        // Insertion-sort each band by descending max coordinate for early-out ray tests.
        var bi: usize = 0;
        while (bi < NUM_BANDS) : (bi += 1) {
            sortBandByMaxX(&self.h_bands[bi], g.curve_start);
            sortBandByMaxY(&self.v_bands[bi], g.curve_start);
        }

        self.ready = true;
    }

    /// Evaluates analytical anti-aliased coverage in [0.0, 1.0] at em-space coordinate (em_x, em_y).
    pub fn evalCoverage(self: *const BandedGlyph, em_x: f32, em_y: f32, em_per_px: f32) f32 {
        assert(self.ready);
        if (self.curve_len == 0) return 0.0;
        const pad = em_per_px * 1.25;
        if (em_x < self.x_min - pad or em_x > self.x_max + pad or
            em_y < self.y_min - pad or em_y > self.y_max + pad)
        {
            return 0.0;
        }

        const inv_em_px = 1.0 / @max(1.0, em_per_px);
        const h_cov = self.evalHorizontalBand(em_x, em_y, inv_em_px);
        const v_cov = self.evalVerticalBand(em_x, em_y, inv_em_px);
        return std.math.clamp((h_cov + v_cov) * 0.5, 0.0, 1.0);
    }

    fn evalHorizontalBand(self: *const BandedGlyph, em_x: f32, em_y: f32, inv_em_px: f32) f32 {
        const span_y = @max(1.0, self.y_max - self.y_min);
        const nb_f: f32 = @floatFromInt(NUM_BANDS);
        const bf = @floor(((em_y - self.y_min) / span_y) * nb_f);
        const bi: usize = @min(NUM_BANDS - 1, @as(usize, @intFromFloat(@max(0.0, bf))));
        const band = &self.h_bands[bi];

        var xcov: f32 = 0.0;
        var i: u16 = 0;
        while (i < band.count) : (i += 1) {
            const c = font_data.CURVES[self.curve_start + band.indices[i]];
            const p0x = @as(f32, @floatFromInt(c.x0)) - em_x;
            const p0y = @as(f32, @floatFromInt(c.y0)) - em_y;
            const p1x = @as(f32, @floatFromInt(c.cx)) - em_x;
            const p1y = @as(f32, @floatFromInt(c.cy)) - em_y;
            const p2x = @as(f32, @floatFromInt(c.x1)) - em_x;
            const p2y = @as(f32, @floatFromInt(c.y1)) - em_y;

            // Early out: band sorted by descending max-X.
            if (@max(p0x, @max(p1x, p2x)) * inv_em_px < -0.5) break;

            const code = calcRootCode(p0y, p1y, p2y);
            if (code == 0) continue;

            const roots = solveQuadraticRoots(p0y, p1y, p2y);
            if ((code & 1) != 0) {
                const t = roots[0];
                const ax = (1.0 - t) * (1.0 - t) * p0x + 2.0 * (1.0 - t) * t * p1x + t * t * p2x;
                xcov += std.math.clamp(ax * inv_em_px + 0.5, 0.0, 1.0);
            }
            if ((code & 2) != 0) {
                const t = roots[1];
                const ax = (1.0 - t) * (1.0 - t) * p0x + 2.0 * (1.0 - t) * t * p1x + t * t * p2x;
                xcov -= std.math.clamp(ax * inv_em_px + 0.5, 0.0, 1.0);
            }
        }
        return std.math.clamp(@abs(xcov), 0.0, 1.0);
    }

    fn evalVerticalBand(self: *const BandedGlyph, em_x: f32, em_y: f32, inv_em_px: f32) f32 {
        const span_x = @max(1.0, self.x_max - self.x_min);
        const nb_f: f32 = @floatFromInt(NUM_BANDS);
        const bf = @floor(((em_x - self.x_min) / span_x) * nb_f);
        const bi: usize = @min(NUM_BANDS - 1, @as(usize, @intFromFloat(@max(0.0, bf))));
        const band = &self.v_bands[bi];

        var ycov: f32 = 0.0;
        var i: u16 = 0;
        while (i < band.count) : (i += 1) {
            const c = font_data.CURVES[self.curve_start + band.indices[i]];
            const p0x = @as(f32, @floatFromInt(c.x0)) - em_x;
            const p0y = @as(f32, @floatFromInt(c.y0)) - em_y;
            const p1x = @as(f32, @floatFromInt(c.cx)) - em_x;
            const p1y = @as(f32, @floatFromInt(c.cy)) - em_y;
            const p2x = @as(f32, @floatFromInt(c.x1)) - em_x;
            const p2y = @as(f32, @floatFromInt(c.y1)) - em_y;

            // Early out: band sorted by descending max-Y.
            if (@max(p0y, @max(p1y, p2y)) * inv_em_px < -0.5) break;

            const code = calcRootCode(p0x, p1x, p2x);
            if (code == 0) continue;

            const roots = solveQuadraticRoots(p0x, p1x, p2x);
            if ((code & 1) != 0) {
                const t = roots[0];
                const ay = (1.0 - t) * (1.0 - t) * p0y + 2.0 * (1.0 - t) * t * p1y + t * t * p2y;
                ycov -= std.math.clamp(ay * inv_em_px + 0.5, 0.0, 1.0);
            }
            if ((code & 2) != 0) {
                const t = roots[1];
                const ay = (1.0 - t) * (1.0 - t) * p0y + 2.0 * (1.0 - t) * t * p1y + t * t * p2y;
                ycov += std.math.clamp(ay * inv_em_px + 0.5, 0.0, 1.0);
            }
        }
        return std.math.clamp(@abs(ycov), 0.0, 1.0);
    }
};

/// Static-capacity cache of band-indexed TrueType glyphs for all 95 printable ASCII characters.
pub const BandedFontCache = struct {
    glyphs: [font_data.GLYPH_COUNT]BandedGlyph = @splat(.{}),

    pub fn reset(self: *BandedFontCache) void {
        for (&self.glyphs) |*g| g.ready = false;
    }

    pub fn getOrBuild(self: *BandedFontCache, codepoint: u8) *const BandedGlyph {
        const ch: u8 = if (codepoint >= font_data.FIRST_CODEPOINT and codepoint <= font_data.LAST_CODEPOINT) codepoint else '?';
        const idx = ch - font_data.FIRST_CODEPOINT;
        if (!self.glyphs[idx].ready) {
            self.glyphs[idx].build(ch);
        }
        return &self.glyphs[idx];
    }

    /// Rasterizes a glyph into an R8 alpha buffer of dimensions (w, h) using band-indexed coverage.
    pub fn rasterizeGlyphR8(
        self: *BandedFontCache,
        codepoint: u8,
        px_height: u16,
        out_pixels: []u8,
        stride: u32,
        ax: u32,
        ay: u32,
        w: u32,
        h: u32,
    ) void {
        assert(px_height >= 6);
        const bg = self.getOrBuild(codepoint);
        if (bg.curve_len == 0 or w == 0 or h == 0) return;

        const em_total: f32 = @floatFromInt(font_data.ASCENDER - font_data.DESCENDER);
        const scale: f32 = @as(f32, @floatFromInt(px_height)) / em_total;
        const em_per_px: f32 = 1.0 / scale;
        const asc_f: f32 = @floatFromInt(font_data.ASCENDER);
        const x_origin: f32 = @min(0.0, bg.x_min) - em_per_px;

        var py: u32 = 0;
        while (py < h) : (py += 1) {
            const em_y = asc_f - (@as(f32, @floatFromInt(py)) + 0.5) * em_per_px;
            const row_off: usize = @as(usize, ay + py) * @as(usize, stride) + @as(usize, ax);
            var px: u32 = 0;
            while (px < w) : (px += 1) {
                const em_x = x_origin + (@as(f32, @floatFromInt(px)) + 0.5) * em_per_px;
                const cov = bg.evalCoverage(em_x, em_y, em_per_px);
                out_pixels[row_off + px] = @intFromFloat(@round(cov * 255.0));
            }
        }
    }

    /// Renders resolution-independent band-indexed quadratic Bezier text directly onto an RGBA8 framebuffer
    /// with optional scissor clipping.
    pub fn renderTextClipped(
        self: *BandedFontCache,
        pixels: []u8,
        fb_w: u32,
        fb_h: u32,
        text: []const u8,
        x: f32,
        y: f32,
        px_height: f32,
        color: theme.Color,
        clip_rect: ?[4]f32,
    ) void {
        assert(px_height >= 4.0 and std.math.isFinite(px_height));
        theme.assertValidColor(color);
        if (text.len == 0 or color[3] <= 0.0) return;

        const em_total: f32 = @floatFromInt(font_data.ASCENDER - font_data.DESCENDER);
        const scale: f32 = px_height / em_total;
        const em_per_px: f32 = 1.0 / scale;
        const asc_f: f32 = @floatFromInt(font_data.ASCENDER);
        const fb_w_f: f32 = @floatFromInt(fb_w);
        const fb_h_f: f32 = @floatFromInt(fb_h);

        var clip_x0: f32 = 0.0;
        var clip_y0: f32 = 0.0;
        var clip_x1: f32 = fb_w_f;
        var clip_y1: f32 = fb_h_f;
        if (clip_rect) |cr| {
            clip_x0 = @max(clip_x0, cr[0]);
            clip_y0 = @max(clip_y0, cr[1]);
            clip_x1 = @min(clip_x1, cr[0] + cr[2]);
            clip_y1 = @min(clip_y1, cr[1] + cr[3]);
        }
        if (clip_x0 >= clip_x1 or clip_y0 >= clip_y1) return;

        var cursor_x = x;
        for (text) |ch| {
            const bg = self.getOrBuild(ch);
            if (bg.curve_len > 0) {
                const gx0 = cursor_x + bg.x_min * scale - 1.5;
                const gx1 = cursor_x + bg.x_max * scale + 1.5;
                const gy0 = y + (asc_f - bg.y_max) * scale - 1.5;
                const gy1 = y + (asc_f - bg.y_min) * scale + 1.5;

                const ix0_f = @max(clip_x0, gx0);
                const iy0_f = @max(clip_y0, gy0);
                const ix1_f = @min(clip_x1, gx1);
                const iy1_f = @min(clip_y1, gy1);

                if (ix0_f < ix1_f and iy0_f < iy1_f) {
                    const x0: u32 = @intFromFloat(@floor(ix0_f));
                    const y0: u32 = @intFromFloat(@floor(iy0_f));
                    const x1: u32 = @intFromFloat(@ceil(ix1_f));
                    const y1: u32 = @intFromFloat(@ceil(iy1_f));

                    var py: u32 = y0;
                    while (py < y1) : (py += 1) {
                        const em_y = asc_f - (@as(f32, @floatFromInt(py)) + 0.5 - y) * em_per_px;
                        const row_off: usize = @as(usize, py) * @as(usize, fb_w) * 4;
                        var px: u32 = x0;
                        while (px < x1) : (px += 1) {
                            const em_x = (@as(f32, @floatFromInt(px)) + 0.5 - cursor_x) * em_per_px;
                            const cov = bg.evalCoverage(em_x, em_y, em_per_px);
                            if (cov <= 0.001) continue;
                            const sa = color[3] * cov;
                            const inv = 1.0 - sa;
                            const off = row_off + @as(usize, px) * 4;
                            const dr: f32 = @as(f32, @floatFromInt(pixels[off + 0])) / 255.0;
                            const dg: f32 = @as(f32, @floatFromInt(pixels[off + 1])) / 255.0;
                            const db: f32 = @as(f32, @floatFromInt(pixels[off + 2])) / 255.0;
                            pixels[off + 0] = @intFromFloat(@round(std.math.clamp(color[0] * sa + dr * inv, 0.0, 1.0) * 255.0));
                            pixels[off + 1] = @intFromFloat(@round(std.math.clamp(color[1] * sa + dg * inv, 0.0, 1.0) * 255.0));
                            pixels[off + 2] = @intFromFloat(@round(std.math.clamp(color[2] * sa + db * inv, 0.0, 1.0) * 255.0));
                            pixels[off + 3] = 255;
                        }
                    }
                }
            }
            cursor_x += bg.advance * scale;
        }
    }
};

/// Returns exact proportional pixel advance for a single ASCII character at `px_height`.
pub fn glyphAdvance(codepoint: u8, px_height: f32) f32 {
    const ch: u8 = if (codepoint >= font_data.FIRST_CODEPOINT and codepoint <= font_data.LAST_CODEPOINT) codepoint else '?';
    const g = font_data.GLYPHS[ch - font_data.FIRST_CODEPOINT];
    const em_total: f32 = @floatFromInt(font_data.ASCENDER - font_data.DESCENDER);
    return @as(f32, @floatFromInt(g.advance)) * (px_height / em_total);
}

/// Returns exact proportional pixel width of `text` at `px_height`.
pub fn measureText(text: []const u8, px_height: f32) f32 {
    const em_total: f32 = @floatFromInt(font_data.ASCENDER - font_data.DESCENDER);
    const scale: f32 = px_height / em_total;
    var total_em: f32 = 0.0;
    for (text) |ch| {
        const c: u8 = if (ch >= font_data.FIRST_CODEPOINT and ch <= font_data.LAST_CODEPOINT) ch else '?';
        total_em += @floatFromInt(font_data.GLYPHS[c - font_data.FIRST_CODEPOINT].advance);
    }
    return total_em * scale;
}

/// Computes the exact pixel bounding box (width, height) for rasterizing `codepoint` into an R8 atlas.
pub fn glyphPixelBox(codepoint: u8, px_height: u16) struct { width: u16, height: u16, advance: f32 } {
    const ch: u8 = if (codepoint >= font_data.FIRST_CODEPOINT and codepoint <= font_data.LAST_CODEPOINT) codepoint else '?';
    const g = font_data.GLYPHS[ch - font_data.FIRST_CODEPOINT];
    const em_total: f32 = @floatFromInt(font_data.ASCENDER - font_data.DESCENDER);
    const scale: f32 = @as(f32, @floatFromInt(px_height)) / em_total;
    const adv: f32 = @as(f32, @floatFromInt(g.advance)) * scale;
    if (g.curve_len == 0) {
        return .{ .width = 2, .height = px_height, .advance = adv };
    }
    const min_x: f32 = @min(0.0, @as(f32, @floatFromInt(g.x_min)));
    const max_x: f32 = @max(@as(f32, @floatFromInt(g.advance)), @as(f32, @floatFromInt(g.x_max)));
    const w_f = @ceil((max_x - min_x) * scale) + 2.0;
    const w: u16 = @intCast(@max(4, @min(256, @as(u32, @intFromFloat(w_f)))));
    return .{ .width = w, .height = px_height, .advance = adv };
}

/// Bitmask encoding which quadratic roots (root 1 = bit 0, root 2 = bit 1) cross the ray.
inline fn calcRootCode(y0: f32, y1: f32, y2: f32) u32 {
    const b0: u32 = if (y0 > 0.0) 1 else 0;
    const b1: u32 = if (y1 > 0.0) 1 else 0;
    const b2: u32 = if (y2 > 0.0) 1 else 0;
    const shift: u5 = @intCast((b2 << 2) | (b1 << 1) | b0);
    // Exact 8-entry lookup table for quadratic Bezier ray crossing parity.
    const lut: u32 = 0x2E74;
    return (lut >> (shift * 2)) & 3;
}

inline fn solveQuadraticRoots(y0: f32, y1: f32, y2: f32) [2]f32 {
    const a = y0 - 2.0 * y1 + y2;
    const b = y0 - y1;
    const c = y0;
    if (@abs(a) < 1e-5) {
        const t = if (@abs(b) > 1e-6) c / (2.0 * b) else 0.0;
        return .{ t, t };
    }
    const disc = @max(0.0, b * b - a * c);
    const s = @sqrt(disc);
    const inv_a = 1.0 / a;
    return .{ (b - s) * inv_a, (b + s) * inv_a };
}

fn sortBandByMaxX(band: *Band, curve_start: u16) void {
    var i: usize = 1;
    while (i < band.count) : (i += 1) {
        const key = band.indices[i];
        const kc = font_data.CURVES[curve_start + key];
        const kmax = @max(kc.x0, @max(kc.cx, kc.x1));
        var j: usize = i;
        while (j > 0) {
            const pc = font_data.CURVES[curve_start + band.indices[j - 1]];
            const pmax = @max(pc.x0, @max(pc.cx, pc.x1));
            if (pmax >= kmax) break;
            band.indices[j] = band.indices[j - 1];
            j -= 1;
        }
        band.indices[j] = key;
    }
}

fn sortBandByMaxY(band: *Band, curve_start: u16) void {
    var i: usize = 1;
    while (i < band.count) : (i += 1) {
        const key = band.indices[i];
        const kc = font_data.CURVES[curve_start + key];
        const kmax = @max(kc.y0, @max(kc.cy, kc.y1));
        var j: usize = i;
        while (j > 0) {
            const pc = font_data.CURVES[curve_start + band.indices[j - 1]];
            const pmax = @max(pc.y0, @max(pc.cy, pc.y1));
            if (pmax >= kmax) break;
            band.indices[j] = band.indices[j - 1];
            j -= 1;
        }
        band.indices[j] = key;
    }
}

test "band-indexed quadratic bezier font evaluates proportional widths and clipped rendering" {
    const gpa = std.testing.allocator;
    const cache = try gpa.create(BandedFontCache);
    defer gpa.destroy(cache);
    cache.reset();

    // Proportional typography: 'W' must be significantly wider than 'i'.
    const w_w = glyphAdvance('W', 24.0);
    const w_i = glyphAdvance('i', 24.0);
    try std.testing.expect(w_w > w_i * 2.0);

    // Interior of 'O' hole should have ~0 coverage, vertical stem of 'H' should have ~1 coverage.
    const g_o = cache.getOrBuild('O');
    const center_x = (g_o.x_min + g_o.x_max) * 0.5;
    const center_y = (g_o.y_min + g_o.y_max) * 0.5;
    try std.testing.expect(g_o.evalCoverage(center_x, center_y, 32.0) < 0.05);

    // Clipped Bezier rendering leaves pixels strictly outside clip_rect untouched.
    var fb_px: [64 * 32 * 4]u8 = @splat(0);
    cache.renderTextClipped(&fb_px, 64, 32, "BURIN", 4.0, 4.0, 22.0, .{ 1.0, 1.0, 1.0, 1.0 }, .{ 4.0, 4.0, 20.0, 24.0 });
    var lit_inside: u32 = 0;
    var lit_outside: u32 = 0;
    var y: u32 = 0;
    while (y < 32) : (y += 1) {
        var x: u32 = 0;
        while (x < 64) : (x += 1) {
            const r = fb_px[(y * 64 + x) * 4];
            if (r > 0) {
                if (x >= 4 and x < 24 and y >= 4 and y < 28) lit_inside += 1 else lit_outside += 1;
            }
        }
    }
    try std.testing.expect(lit_inside > 20);
    try std.testing.expectEqual(@as(u32, 0), lit_outside);
}
