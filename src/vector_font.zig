const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const theme = @import("theme.zig");
const atlas_mod = @import("atlas.zig");
const kit = @import("kit.zig");

pub const MAX_GLYPH_Contours: u32 = 8;
pub const MAX_OUTLINE_SEGS: u32 = 48;
pub const MAX_VECTOR_GLYPHS: u32 = 32;

pub const SegKind = enum(u8) {
    line,
    quad_bezier,
};

/// Normalized glyph outline segment in `[0.0 .. 1.0]` em-box coordinates.
/// Can be populated directly from TrueType (`glyf`) simple glyph contours
/// (which use on-curve line segments and off-curve quadratic Bezier control points).
pub const OutlineSegment = struct {
    kind: SegKind = .line,
    x0: f32 = 0.0,
    y0: f32 = 0.0,
    cx: f32 = 0.0,
    cy: f32 = 0.0,
    x1: f32 = 0.0,
    y1: f32 = 0.0,

    pub fn line(x0: f32, y0: f32, x1: f32, y1: f32) OutlineSegment {
        return .{ .kind = .line, .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1 };
    }

    pub fn quad(x0: f32, y0: f32, cx: f32, cy: f32, x1: f32, y1: f32) OutlineSegment {
        return .{ .kind = .quad_bezier, .x0 = x0, .y0 = y0, .cx = cx, .cy = cy, .x1 = x1, .y1 = y1 };
    }
};

pub const VectorGlyph = struct {
    codepoint: u21 = 0,
    advance_em: f32 = 0.72,
    segments: [MAX_OUTLINE_SEGS]OutlineSegment = @splat(.{}),
    seg_count: u32 = 0,

    pub fn addSegment(self: *VectorGlyph, seg: OutlineSegment) error{SegmentsFull}!void {
        if (self.seg_count >= MAX_OUTLINE_SEGS) return error.SegmentsFull;
        self.segments[self.seg_count] = seg;
        self.seg_count += 1;
    }

    /// Evaluates the minimum unsigned distance in normalized em units from `(px, py)`
    /// to any line or quadratic Bezier segment in the glyph outline.
    /// Zero recursion, zero heap allocations.
    pub fn minDistanceEm(self: *const VectorGlyph, px: f32, py: f32) f32 {
        var best: f32 = 1e6;
        var i: u32 = 0;
        while (i < self.seg_count) : (i += 1) {
            const s = self.segments[i];
            const d = switch (s.kind) {
                .line => distToSegment(px, py, s.x0, s.y0, s.x1, s.y1),
                .quad_bezier => distToQuadBezier(px, py, s.x0, s.y0, s.cx, s.cy, s.x1, s.y1),
            };
            if (d < best) best = d;
        }
        return best;
    }
};

/// Static-capacity UTF-8 codepoint iterator and quadratic-Bezier SDF outline font engine.
/// Bridges TrueType (`glyf` quadratic contours) and Unicode codepoints into R8 SDF bitmaps
/// or direct `Instance` curve previews with zero heap allocations.
pub const VectorFont = struct {
    glyphs: [MAX_VECTOR_GLYPHS]VectorGlyph = @splat(.{}),
    glyph_count: u32 = 0,

    pub fn reset(self: *VectorFont) void {
        self.glyph_count = 0;
    }

    pub fn registerGlyph(self: *VectorFont, codepoint: u21, advance_em: f32) error{FontFull}!*VectorGlyph {
        assert(advance_em > 0.1 and advance_em <= 2.0);
        if (self.glyph_count >= MAX_VECTOR_GLYPHS) return error.FontFull;
        const idx = self.glyph_count;
        self.glyphs[idx] = .{ .codepoint = codepoint, .advance_em = advance_em };
        self.glyph_count += 1;
        return &self.glyphs[idx];
    }

    pub fn findGlyph(self: *const VectorFont, codepoint: u21) ?*const VectorGlyph {
        var i: u32 = 0;
        while (i < self.glyph_count) : (i += 1) {
            if (self.glyphs[i].codepoint == codepoint) return &self.glyphs[i];
        }
        return null;
    }

    pub const RasterizeError = error{
        InvalidDestinationBuffer,
        InvalidParameters,
    };

    /// Checked variant of `rasterizeGlyphR8Into` that validates dimensions, stride, and destination
    /// slice bounds before writing any pixels.
    pub fn tryRasterizeGlyphR8Into(
        glyph: *const VectorGlyph,
        out_r8: []u8,
        stride: u32,
        ax: u32,
        ay: u32,
        w: u32,
        h: u32,
        stroke_em: f32,
    ) RasterizeError!void {
        if (w == 0 or h == 0 or !std.math.isFinite(stroke_em)) return error.InvalidParameters;
        const x_end = std.math.add(usize, @as(usize, ax), @as(usize, w)) catch return error.InvalidDestinationBuffer;
        if (x_end > @as(usize, stride)) return error.InvalidDestinationBuffer;
        const last_row = std.math.add(usize, @as(usize, ay), @as(usize, h - 1)) catch return error.InvalidDestinationBuffer;
        const last_row_off = std.math.mul(usize, last_row, @as(usize, stride)) catch return error.InvalidDestinationBuffer;
        const needed_end = std.math.add(usize, last_row_off, x_end) catch return error.InvalidDestinationBuffer;
        if (needed_end > out_r8.len) return error.InvalidDestinationBuffer;

        const aa_em: f32 = 1.25 / @as(f32, @floatFromInt(@max(w, h)));

        var py: u32 = 0;
        while (py < h) : (py += 1) {
            const ny = (@as(f32, @floatFromInt(py)) + 0.5) / @as(f32, @floatFromInt(h));
            const row_off: usize = (@as(usize, ay) + @as(usize, py)) * @as(usize, stride) + @as(usize, ax);
            var px: u32 = 0;
            while (px < w) : (px += 1) {
                const nx = (@as(f32, @floatFromInt(px)) + 0.5) / @as(f32, @floatFromInt(w));
                const d = glyph.minDistanceEm(nx, ny);
                const cov = std.math.clamp(1.0 - (d - stroke_em) / aa_em, 0.0, 1.0);
                out_r8[row_off + @as(usize, px)] = @intFromFloat(@round(cov * 255.0));
            }
        }
    }

    /// Rasterizes `glyph` into a sub-region `(ax, ay, w, h)` of an R8 atlas with row `stride`.
    pub fn rasterizeGlyphR8Into(
        glyph: *const VectorGlyph,
        out_r8: []u8,
        stride: u32,
        ax: u32,
        ay: u32,
        w: u32,
        h: u32,
        stroke_em: f32,
    ) void {
        tryRasterizeGlyphR8Into(glyph, out_r8, stride, ax, ay, w, h, stroke_em) catch return;
    }

    /// Registers common typographic & UI control symbols so UTF-8 UI labels render crisply without
    /// missing-glyph fallback boxes:
    /// `·` (U+00B7), `×` (U+00D7), `−` (U+2212), `–` (U+2013), `—` (U+2014),
    /// `‘` (U+2018), `’` (U+2019), `“` (U+201C), `”` (U+201D), `…` (U+2026),
    /// `‹` (U+2039), `›` (U+203A), `←` (U+2190), `↑` (U+2191), `→` (U+2192), `↓` (U+2193),
    /// `↵` (U+21B5), `↗` (U+2197), `▾` (U+25BE), `✓` (U+2713), `↶` (U+21B6), `↷` (U+21B7).
    pub fn populateCommonUiSymbols(self: *VectorFont) void {
        // U+00B7: Middle dot (·)
        if (self.registerGlyph(0x00B7, 0.44)) |g| {
            g.addSegment(OutlineSegment.line(0.48, 0.50, 0.52, 0.50)) catch {};
        } else |_| {}

        // U+00D7: Multiplication / close cross (×)
        if (self.registerGlyph(0x00D7, 0.68)) |g| {
            g.addSegment(OutlineSegment.line(0.24, 0.28, 0.76, 0.76)) catch {};
            g.addSegment(OutlineSegment.line(0.76, 0.28, 0.24, 0.76)) catch {};
        } else |_| {}

        // U+2212: Minus sign (−)
        if (self.registerGlyph(0x2212, 0.68)) |g| {
            g.addSegment(OutlineSegment.line(0.22, 0.52, 0.78, 0.52)) catch {};
        } else |_| {}

        // U+2026: Horizontal ellipsis (…)
        if (self.registerGlyph(0x2026, 0.82)) |g| {
            g.addSegment(OutlineSegment.line(0.20, 0.76, 0.22, 0.76)) catch {};
            g.addSegment(OutlineSegment.line(0.49, 0.76, 0.51, 0.76)) catch {};
            g.addSegment(OutlineSegment.line(0.78, 0.76, 0.80, 0.76)) catch {};
        } else |_| {}

        // U+2039: Single left-pointing angle quotation mark (‹)
        if (self.registerGlyph(0x2039, 0.52)) |g| {
            g.addSegment(OutlineSegment.line(0.66, 0.26, 0.32, 0.52)) catch {};
            g.addSegment(OutlineSegment.line(0.32, 0.52, 0.66, 0.78)) catch {};
        } else |_| {}

        // U+203A: Single right-pointing angle quotation mark (›)
        if (self.registerGlyph(0x203A, 0.52)) |g| {
            g.addSegment(OutlineSegment.line(0.34, 0.26, 0.68, 0.52)) catch {};
            g.addSegment(OutlineSegment.line(0.68, 0.52, 0.34, 0.78)) catch {};
        } else |_| {}

        // U+21B5: Downwards arrow with corner leftwards / Enter (↵)
        if (self.registerGlyph(0x21B5, 0.74)) |g| {
            g.addSegment(OutlineSegment.line(0.76, 0.24, 0.76, 0.64)) catch {};
            g.addSegment(OutlineSegment.line(0.76, 0.64, 0.24, 0.64)) catch {};
            g.addSegment(OutlineSegment.line(0.40, 0.48, 0.24, 0.64)) catch {};
            g.addSegment(OutlineSegment.line(0.40, 0.80, 0.24, 0.64)) catch {};
        } else |_| {}

        // U+2197: North east arrow (↗)
        if (self.registerGlyph(0x2197, 0.72)) |g| {
            g.addSegment(OutlineSegment.line(0.24, 0.76, 0.76, 0.24)) catch {};
            g.addSegment(OutlineSegment.line(0.44, 0.24, 0.76, 0.24)) catch {};
            g.addSegment(OutlineSegment.line(0.76, 0.24, 0.76, 0.56)) catch {};
        } else |_| {}

        // U+2713: Check mark (✓)
        if (self.registerGlyph(0x2713, 0.72)) |g| {
            g.addSegment(OutlineSegment.line(0.20, 0.54, 0.42, 0.76)) catch {};
            g.addSegment(OutlineSegment.line(0.42, 0.76, 0.82, 0.24)) catch {};
        } else |_| {}

        // U+21B6: Anticlockwise top semicircle arrow / Undo (↶)
        if (self.registerGlyph(0x21B6, 0.74)) |g| {
            g.addSegment(OutlineSegment.quad(0.78, 0.66, 0.52, 0.16, 0.24, 0.56)) catch {};
            g.addSegment(OutlineSegment.line(0.22, 0.34, 0.24, 0.58)) catch {};
            g.addSegment(OutlineSegment.line(0.46, 0.56, 0.24, 0.58)) catch {};
        } else |_| {}

        // U+21B7: Clockwise top semicircle arrow / Redo (↷)
        if (self.registerGlyph(0x21B7, 0.74)) |g| {
            g.addSegment(OutlineSegment.quad(0.22, 0.66, 0.48, 0.16, 0.76, 0.56)) catch {};
            g.addSegment(OutlineSegment.line(0.78, 0.34, 0.76, 0.58)) catch {};
            g.addSegment(OutlineSegment.line(0.54, 0.56, 0.76, 0.58)) catch {};
        } else |_| {}

        // U+2013: En dash (–)
        if (self.registerGlyph(0x2013, 0.58)) |g| {
            g.addSegment(OutlineSegment.line(0.18, 0.54, 0.82, 0.54)) catch {};
        } else |_| {}

        // U+2014: Em dash (—)
        if (self.registerGlyph(0x2014, 0.92)) |g| {
            g.addSegment(OutlineSegment.line(0.10, 0.54, 0.90, 0.54)) catch {};
        } else |_| {}

        // U+2018: Left single quotation mark (‘)
        if (self.registerGlyph(0x2018, 0.36)) |g| {
            g.addSegment(OutlineSegment.quad(0.58, 0.22, 0.36, 0.30, 0.44, 0.44)) catch {};
        } else |_| {}

        // U+2019: Right single quotation mark / apostrophe (’)
        if (self.registerGlyph(0x2019, 0.36)) |g| {
            g.addSegment(OutlineSegment.quad(0.46, 0.22, 0.64, 0.30, 0.42, 0.44)) catch {};
        } else |_| {}

        // U+201C: Left double quotation mark (“)
        if (self.registerGlyph(0x201C, 0.56)) |g| {
            g.addSegment(OutlineSegment.quad(0.42, 0.22, 0.24, 0.30, 0.30, 0.44)) catch {};
            g.addSegment(OutlineSegment.quad(0.74, 0.22, 0.56, 0.30, 0.62, 0.44)) catch {};
        } else |_| {}

        // U+201D: Right double quotation mark (”)
        if (self.registerGlyph(0x201D, 0.56)) |g| {
            g.addSegment(OutlineSegment.quad(0.32, 0.22, 0.48, 0.30, 0.28, 0.44)) catch {};
            g.addSegment(OutlineSegment.quad(0.64, 0.22, 0.80, 0.30, 0.60, 0.44)) catch {};
        } else |_| {}

        // U+2190: Leftwards arrow (←)
        if (self.registerGlyph(0x2190, 0.72)) |g| {
            g.addSegment(OutlineSegment.line(0.16, 0.52, 0.84, 0.52)) catch {};
            g.addSegment(OutlineSegment.line(0.46, 0.24, 0.16, 0.52)) catch {};
            g.addSegment(OutlineSegment.line(0.46, 0.80, 0.16, 0.52)) catch {};
        } else |_| {}

        // U+2191: Upwards arrow (↑)
        if (self.registerGlyph(0x2191, 0.72)) |g| {
            g.addSegment(OutlineSegment.line(0.50, 0.18, 0.50, 0.86)) catch {};
            g.addSegment(OutlineSegment.line(0.22, 0.46, 0.50, 0.18)) catch {};
            g.addSegment(OutlineSegment.line(0.78, 0.46, 0.50, 0.18)) catch {};
        } else |_| {}

        // U+2192: Rightwards arrow (→)
        if (self.registerGlyph(0x2192, 0.72)) |g| {
            g.addSegment(OutlineSegment.line(0.16, 0.52, 0.84, 0.52)) catch {};
            g.addSegment(OutlineSegment.line(0.54, 0.24, 0.84, 0.52)) catch {};
            g.addSegment(OutlineSegment.line(0.54, 0.80, 0.84, 0.52)) catch {};
        } else |_| {}

        // U+2193: Downwards arrow (↓)
        if (self.registerGlyph(0x2193, 0.72)) |g| {
            g.addSegment(OutlineSegment.line(0.50, 0.18, 0.50, 0.86)) catch {};
            g.addSegment(OutlineSegment.line(0.22, 0.58, 0.50, 0.86)) catch {};
            g.addSegment(OutlineSegment.line(0.78, 0.58, 0.50, 0.86)) catch {};
        } else |_| {}

        // U+25BE: Black down-pointing small triangle (▾)
        if (self.registerGlyph(0x25BE, 0.64)) |g| {
            g.addSegment(OutlineSegment.line(0.18, 0.36, 0.82, 0.36)) catch {};
            g.addSegment(OutlineSegment.line(0.18, 0.36, 0.50, 0.76)) catch {};
            g.addSegment(OutlineSegment.line(0.82, 0.36, 0.50, 0.76)) catch {};
            g.addSegment(OutlineSegment.line(0.26, 0.46, 0.74, 0.46)) catch {};
            g.addSegment(OutlineSegment.line(0.34, 0.56, 0.66, 0.56)) catch {};
            g.addSegment(OutlineSegment.line(0.42, 0.66, 0.58, 0.66)) catch {};
        } else |_| {}
    }

    /// Rasterizes `glyph` into an R8 alpha buffer of dimensions `(w, h)` using
    /// analytical stroke SDF with `stroke_em` half-width.
    pub fn rasterizeGlyphR8(
        glyph: *const VectorGlyph,
        out_r8: []u8,
        w: u32,
        h: u32,
        stroke_em: f32,
    ) void {
        assert(w > 0 and h > 0);
        assert(out_r8.len >= @as(usize, w) * @as(usize, h));
        const aa_em: f32 = 1.25 / @as(f32, @floatFromInt(@max(w, h)));

        var py: u32 = 0;
        while (py < h) : (py += 1) {
            const ny = (@as(f32, @floatFromInt(py)) + 0.5) / @as(f32, @floatFromInt(h));
            var px: u32 = 0;
            while (px < w) : (px += 1) {
                const nx = (@as(f32, @floatFromInt(px)) + 0.5) / @as(f32, @floatFromInt(w));
                const d = glyph.minDistanceEm(nx, ny);
                const cov = std.math.clamp(1.0 - (d - stroke_em) / aa_em, 0.0, 1.0);
                out_r8[@as(usize, py) * @as(usize, w) + @as(usize, px)] = @intFromFloat(@round(cov * 255.0));
            }
        }
    }

    /// Emits a high-resolution interactive inspector preview of `glyph` showing its
    /// em-box grid, quadratic Bezier curve segments, and on-curve/off-curve control points.
    pub fn emitInspectorPreview(
        glyph: *const VectorGlyph,
        ui: *kit.DrawBuilder,
        ga: *atlas_mod.GlyphAtlas,
        box_rect: [4]f32,
        stroke_color: theme.Color,
        ctrl_color: theme.Color,
        anim_t: f32,
    ) !void {
        const bx = box_rect[0];
        const by = box_rect[1];
        const bw = box_rect[2];
        const bh = box_rect[3];

        try ui.push(.{
            .rect = box_rect,
            .radii = .{ 12, 12, 12, 12 },
            .fill_rgba = .{ 0.04, 0.06, 0.12, 0.92 },
            .border_rgba = .{ 1.0, 1.0, 1.0, 0.14 },
            .border_width = 1.0,
        });

        // Subtle em-box sub-grid lines (25%, 50%, 75%).
        var gi: u32 = 1;
        while (gi <= 3) : (gi += 1) {
            const f = @as(f32, @floatFromInt(gi)) * 0.25;
            try ui.push(.{
                .rect = .{ bx + f * bw, by + 6.0, 1.0, bh - 12.0 },
                .fill_rgba = .{ 1.0, 1.0, 1.0, 0.06 },
            });
            try ui.push(.{
                .rect = .{ bx + 6.0, by + f * bh, bw - 12.0, 1.0 },
                .fill_rgba = .{ 1.0, 1.0, 1.0, 0.06 },
            });
        }

        // Emit outline contours and control handles.
        var si: u32 = 0;
        while (si < glyph.seg_count) : (si += 1) {
            const s = glyph.segments[si];
            const p0 = [2]f32{ bx + s.x0 * bw, by + s.y0 * bh };
            const p1 = [2]f32{ bx + s.x1 * bw, by + s.y1 * bh };

            switch (s.kind) {
                .line => {
                    try ui.push(.{
                        .rect = .{ p0[0], p0[1], p1[0], p1[1] },
                        .radii = .{ 3.0, 0, 0, 0 },
                        .fill_rgba = stroke_color,
                        .kind = @backingInt(instance.Kind.segment),
                    });
                },
                .quad_bezier => {
                    const pc = [2]f32{ bx + s.cx * bw, by + s.cy * bh };
                    // Tangent control polygon lines.
                    try ui.push(.{
                        .rect = .{ p0[0], p0[1], pc[0], pc[1] },
                        .radii = .{ 1.0, 0, 0, 0 },
                        .fill_rgba = .{ ctrl_color[0], ctrl_color[1], ctrl_color[2], 0.38 },
                        .kind = @backingInt(instance.Kind.segment),
                    });
                    try ui.push(.{
                        .rect = .{ pc[0], pc[1], p1[0], p1[1] },
                        .radii = .{ 1.0, 0, 0, 0 },
                        .fill_rgba = .{ ctrl_color[0], ctrl_color[1], ctrl_color[2], 0.38 },
                        .kind = @backingInt(instance.Kind.segment),
                    });

                    // Subdivide quadratic Bezier into 10 crisp capsule segments.
                    const steps: u32 = 10;
                    var k: u32 = 0;
                    while (k < steps) : (k += 1) {
                        const t0 = @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(steps));
                        const t1 = @as(f32, @floatFromInt(k + 1)) / @as(f32, @floatFromInt(steps));
                        const a = evalQuad(p0, pc, p1, t0);
                        const b = evalQuad(p0, pc, p1, t1);
                        try ui.push(.{
                            .rect = .{ a[0], a[1], b[0], b[1] },
                            .radii = .{ 3.0, 0, 0, 0 },
                            .fill_rgba = stroke_color,
                            .kind = @backingInt(instance.Kind.segment),
                        });
                    }

                    // Off-curve control point diamond/circle + animated evaluation dot.
                    try ui.push(.{
                        .rect = .{ pc[0] - 4.0, pc[1] - 4.0, 8.0, 8.0 },
                        .radii = .{ 4, 4, 4, 4 },
                        .fill_rgba = ctrl_color,
                        .border_rgba = .{ 1.0, 1.0, 1.0, 0.9 },
                        .border_width = 1.2,
                    });
                    const eval_pt = evalQuad(p0, pc, p1, std.math.clamp(anim_t, 0.0, 1.0));
                    try ui.push(.{
                        .rect = .{ eval_pt[0] - 4.5, eval_pt[1] - 4.5, 9.0, 9.0 },
                        .radii = .{ 4.5, 4.5, 4.5, 4.5 },
                        .fill_rgba = .{ 1.0, 1.0, 1.0, 0.98 },
                        .border_rgba = stroke_color,
                        .border_width = 1.8,
                    });
                },
            }

            // On-curve endpoint knots.
            try ui.push(.{
                .rect = .{ p0[0] - 3.5, p0[1] - 3.5, 7.0, 7.0 },
                .radii = .{ 3.5, 3.5, 3.5, 3.5 },
                .fill_rgba = stroke_color,
            });
            try ui.push(.{
                .rect = .{ p1[0] - 3.5, p1[1] - 3.5, 7.0, 7.0 },
                .radii = .{ 3.5, 3.5, 3.5, 3.5 },
                .fill_rgba = stroke_color,
            });
        }

        var cp_buf: [24]u8 = undefined;
        const cp_str = std.fmt.bufPrint(&cp_buf, "U+{X:0>4} ({d} SEGS)", .{ @as(u32, glyph.codepoint), glyph.seg_count }) catch "GLYPH";
        try ga.emitText(ui.buf, &ui.len, cp_str, bx + 12.0, by + bh - 20.0, 10, .{ 0.65, 0.74, 0.86, 1.0 }, null);
    }
};

/// Zero-allocation UTF-8 codepoint decoder returning up to `out.len` Unicode scalar values.
pub fn decodeUtf8(bytes: []const u8, out: []u21) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < bytes.len and count < out.len) {
        const b0 = bytes[i];
        if (b0 < 0x80) {
            out[count] = b0;
            count += 1;
            i += 1;
        } else if ((b0 & 0xE0) == 0xC0 and i + 1 < bytes.len) {
            const cp: u21 = (@as(u21, b0 & 0x1F) << 6) | @as(u21, bytes[i + 1] & 0x3F);
            out[count] = cp;
            count += 1;
            i += 2;
        } else if ((b0 & 0xF0) == 0xE0 and i + 2 < bytes.len) {
            const cp: u21 = (@as(u21, b0 & 0x0F) << 12) |
                (@as(u21, bytes[i + 1] & 0x3F) << 6) |
                @as(u21, bytes[i + 2] & 0x3F);
            out[count] = cp;
            count += 1;
            i += 3;
        } else if ((b0 & 0xF8) == 0xF0 and i + 3 < bytes.len) {
            const cp: u21 = (@as(u21, b0 & 0x07) << 18) |
                (@as(u21, bytes[i + 1] & 0x3F) << 12) |
                (@as(u21, bytes[i + 2] & 0x3F) << 6) |
                @as(u21, bytes[i + 3] & 0x3F);
            out[count] = cp;
            count += 1;
            i += 4;
        } else {
            out[count] = 0xFFFD;
            count += 1;
            i += 1;
        }
    }
    return count;
}

pub fn evalQuad(p0: [2]f32, pc: [2]f32, p1: [2]f32, t: f32) [2]f32 {
    const u = 1.0 - t;
    return .{
        u * u * p0[0] + 2.0 * u * t * pc[0] + t * t * p1[0],
        u * u * p0[1] + 2.0 * u * t * pc[1] + t * t * p1[1],
    };
}

fn distToSegment(px: f32, py: f32, x0: f32, y0: f32, x1: f32, y1: f32) f32 {
    const vx = x1 - x0;
    const vy = y1 - y0;
    const wx = px - x0;
    const wy = py - y0;
    const len2 = vx * vx + vy * vy;
    const t = if (len2 > 1e-8) std.math.clamp((wx * vx + wy * vy) / len2, 0.0, 1.0) else 0.0;
    const dx = px - (x0 + t * vx);
    const dy = py - (y0 + t * vy);
    return @sqrt(dx * dx + dy * dy);
}

fn distToQuadBezier(px: f32, py: f32, x0: f32, y0: f32, cx: f32, cy: f32, x1: f32, y1: f32) f32 {
    const steps: u32 = 8;
    var best: f32 = 1e6;
    var prev = [2]f32{ x0, y0 };
    var i: u32 = 1;
    while (i <= steps) : (i += 1) {
        const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(steps));
        const curr = evalQuad(.{ x0, y0 }, .{ cx, cy }, .{ x1, y1 }, t);
        const d = distToSegment(px, py, prev[0], prev[1], curr[0], curr[1]);
        if (d < best) best = d;
        prev = curr;
    }
    return best;
}

test "vector font decodes UTF-8 codepoints and rasterizes quadratic bezier glyph outlines" {
    var cps: [16]u21 = undefined;
    // "Aλ⚡" -> U+0041, U+03BB, U+26A1
    const n = decodeUtf8("A\xCE\xBB\xE2\x9A\xA1", &cps);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqual(@as(u21, 0x0041), cps[0]);
    try std.testing.expectEqual(@as(u21, 0x03BB), cps[1]);
    try std.testing.expectEqual(@as(u21, 0x26A1), cps[2]);

    var vf: VectorFont = .{};
    vf.reset();
    const g = try vf.registerGlyph(0x03BB, 0.75);
    try g.addSegment(OutlineSegment.line(0.25, 0.15, 0.75, 0.85));
    try g.addSegment(OutlineSegment.quad(0.50, 0.50, 0.35, 0.65, 0.22, 0.85));

    var bmp: [24 * 24]u8 = @splat(0);
    VectorFont.rasterizeGlyphR8(g, &bmp, 24, 24, 0.06);

    var lit_pixels: u32 = 0;
    for (bmp) |px| {
        if (px > 128) lit_pixels += 1;
    }
    try std.testing.expect(lit_pixels >= 20);
}

test "VectorFont validates destination buffer bounds without writing out of range" {
    var vf: VectorFont = .{};
    vf.populateCommonUiSymbols();
    const g = vf.findGlyph(0x2713).?; // ✓

    var buf: [32]u8 = @splat(0x55);
    try std.testing.expectError(error.InvalidParameters, VectorFont.tryRasterizeGlyphR8Into(g, &buf, 8, 0, 0, 0, 4, 0.04));
    try std.testing.expectError(error.InvalidDestinationBuffer, VectorFont.tryRasterizeGlyphR8Into(g, &buf, 4, 2, 0, 4, 4, 0.04));
    try std.testing.expectError(error.InvalidDestinationBuffer, VectorFont.tryRasterizeGlyphR8Into(g, &buf, 8, 0, 2, 8, 4, 0.04));
    try std.testing.expectError(error.InvalidDestinationBuffer, VectorFont.tryRasterizeGlyphR8Into(g, &buf, 8, 0, std.math.maxInt(u32), 4, 4, 0.04));
    for (buf) |b| try std.testing.expectEqual(@as(u8, 0x55), b);

    try VectorFont.tryRasterizeGlyphR8Into(g, &buf, 8, 0, 0, 8, 4, 0.04);
}
