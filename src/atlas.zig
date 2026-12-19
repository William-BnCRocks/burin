const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const theme = @import("theme.zig");
const ttf = @import("ttf.zig");
const vector_font = @import("vector_font.zig");

pub const ATLAS_W: u32 = 1024;
pub const ATLAS_H: u32 = 1024;
pub const MAX_GLYPHS: u32 = 1024;
pub const ATLAS_PADDING: u32 = 2;
pub const MIN_FONT_PX_HEIGHT: u16 = 6;
pub const MAX_FONT_PX_HEIGHT: u16 = ATLAS_H - ATLAS_PADDING * 2;

pub fn clampFontPxHeight(px_height: u16) u16 {
    return std.math.clamp(px_height, MIN_FONT_PX_HEIGHT, MAX_FONT_PX_HEIGHT);
}

pub const FontWeight = ttf.FontWeight;

/// Semantic font families for editorial headers, body UI sans, and fixed-width tabular data/code.
pub const FontFamily = enum(u8) {
    ui_sans = 0,
    display_serif = 1,
    tabular_mono = 2,
};

/// Complete typographic style descriptor covering font family, weight, pixel size,
/// letter-spacing (`tracking_px`), line-height multiplier, and foreground RGBA color.
/// Caller-owned static face. Keep it at a stable address while drawing.
/// Fresh generations distinguish reloads even when storage is reused.
pub const ResidentFace = struct {
    face: ttf.TtfFace,
    id: u32,

    pub fn initInPlace(self: *ResidentFace, bytes: []const u8) !void {
        self.face.reset();
        try self.face.loadFromSlice(bytes);
        self.id = GlyphAtlas.nextGeneration();
        self.face.revision = self.id;
    }
};

pub const TextStyle = struct {
    face: ?*const ResidentFace = null,
    family: FontFamily = .ui_sans,
    weight: ttf.FontWeight = .regular,
    px_height: u16 = 14,
    tracking_px: f32 = 0.0,
    line_height_mult: f32 = 1.35,
    color: theme.Color = theme.DARK.text_primary,

    pub fn lineHeightPx(self: TextStyle) f32 {
        return @round(@as(f32, @floatFromInt(self.px_height)) * @max(1.0, self.line_height_mult));
    }

    pub fn tabularCellWidth(self: TextStyle) f32 {
        return @round(@as(f32, @floatFromInt(self.px_height)) * 0.62);
    }
};

pub const GlyphKey = struct {
    face_id: u32 = 0,
    codepoint: u21,
    /// Logical CSS pixel height used as the lookup key (physical rasterized texel dimensions live on `GlyphEntry`).
    px_height: u16,
    weight: ttf.FontWeight = .regular,
};

pub const GlyphMetrics = struct {
    width: u16,
    height: u16,
    advance: f32,
};

pub const GlyphEntry = struct {
    occupied: bool = false,
    key: GlyphKey = .{ .codepoint = 0, .px_height = 0, .weight = .regular },
    atlas_x: u16 = 0,
    atlas_y: u16 = 0,
    /// Physical glyph width in atlas texels.
    width: u16 = 0,
    /// Physical glyph height in atlas texels.
    height: u16 = 0,
    /// Logical CSS pixel advance (`physical_advance / scale_factor`).
    advance: f32 = 0.0,
};

/// Static-capacity R8 shelf-packed glyph atlas supporting:
/// - 4 font weight slots (Regular, Medium, SemiBold, Bold) backed by caller-supplied
///   `.ttf` binary slices (`loadTtfSlice`) or the bundled proportional quadratic Bezier fallback,
/// - 3 semantic font families (`ui_sans`, `display_serif`, `tabular_mono`) with letter-spacing (`tracking_px`),
/// - TrueType kerning (`kern` format 0 + built-in Latin pairs),
/// - Analytical small-size stem darkening,
/// - HiDPI `scale_factor` physical rasterization,
/// - Host-provided glyph bitmap injection (`uploadGlyphR8`) for native OS rasterizers,
/// - `VectorFont` SDF outlines for common Unicode UI symbols (`·`, `×`, `−`, `…`, `‹`, `›`, `↵`, `↗`, `✓`, `↶`, `↷`).
/// Zero heap allocations and zero filesystem I/O.
/// Footprint: `GLYPH_ATLAS_BYTES` exceeds 1 MiB; always place `GlyphAtlas` in heap or static
/// storage and initialize with `initInPlace`, or use `MetricGlyphAtlas` (`METRIC_GLYPH_ATLAS_BYTES`)
/// for stack-safe headless verification and layout measurement on 1 MiB stack targets.
pub const GlyphAtlas = struct {
    pixels: [ATLAS_W * ATLAS_H]u8 = @splat(0),
    entries: [MAX_GLYPHS]GlyphEntry = @splat(.{}),
    entry_count: u32 = 0,
    shelf_x: u32 = ATLAS_PADDING,
    shelf_y: u32 = ATLAS_PADDING,
    shelf_h: u32 = 0,
    scale_factor: f32 = 1.0,
    kerning_enabled: bool = true,
    stem_darkening_enabled: bool = true,
    generation: u32 = 1,
    faces: [ttf.WEIGHT_COUNT]ttf.TtfFace = @splat(.{}),
    font_cache: ttf.BandedFontCache = .{},
    weight_caches: [ttf.WEIGHT_COUNT - 1]ttf.BandedFontCache = @splat(.{}),
    symbol_font: vector_font.VectorFont = .{},

    var next_atlas_gen: std.atomic.Value(u32) = std.atomic.Value(u32).init(1);

    fn nextGeneration() u32 {
        const g = next_atlas_gen.fetchAdd(1, .monotonic);
        return if (g == 0) next_atlas_gen.fetchAdd(1, .monotonic) else g;
    }

    /// Initializes a caller-allocated (possibly undefined) GlyphAtlas in place
    /// without materializing a multi-megabyte struct value on the stack.
    pub fn initInPlace(self: *GlyphAtlas) void {
        @memset(std.mem.asBytes(self), 0);
        self.reset();
    }

    pub fn reset(self: *GlyphAtlas) void {
        self.clearShelf();
        self.scale_factor = 1.0;
        self.kerning_enabled = true;
        self.stem_darkening_enabled = true;
        for (&self.faces) |*f| f.reset();
        self.font_cache.reset();
        for (&self.weight_caches) |*c| c.reset();
        self.symbol_font.reset();
        self.symbol_font.populateCommonUiSymbols();
    }

    /// Clears packed glyph bitmaps and lookup entries while keeping loaded `.ttf` faces and settings.
    pub fn clearShelf(self: *GlyphAtlas) void {
        @memset(&self.pixels, 0);
        for (&self.entries) |*e| e.* = .{};
        self.entry_count = 0;
        self.shelf_x = ATLAS_PADDING;
        self.shelf_y = ATLAS_PADDING;
        self.shelf_h = 0;
        self.generation = nextGeneration();
    }

    /// Sets HiDPI scale factor (clamped to `[0.5, 4.0]`). Clears the packed shelf if the scale changes
    /// so subsequent glyphs rasterize crisply at the new physical DPI.
    pub fn setScaleFactor(self: *GlyphAtlas, scale: f32) error{InvalidScale}!void {
        if (!std.math.isFinite(scale) or scale < 0.5 or scale > 4.0) return error.InvalidScale;
        if (@abs(self.scale_factor - scale) > 1e-4) {
            self.scale_factor = scale;
            self.clearShelf();
        }
    }

    /// Loads a caller-supplied `.ttf` binary slice into the specified `weight` slot with zero I/O
    /// and zero heap allocations. The caller may free `ttf_bytes` immediately after this returns.
    pub fn loadTtfSlice(self: *GlyphAtlas, weight: ttf.FontWeight, ttf_bytes: []const u8) ttf.TtfLoadError!void {
        const wi = @backingInt(weight);
        try self.faces[wi].loadFromSlice(ttf_bytes);
        self.fontCachePtr(weight).reset();
        self.clearShelf();
    }

    pub fn hasLoadedFace(self: *const GlyphAtlas, weight: ttf.FontWeight) bool {
        return self.faces[@backingInt(weight)].loaded;
    }

    fn fontCachePtr(self: *GlyphAtlas, weight: ttf.FontWeight) *ttf.BandedFontCache {
        return switch (weight) {
            .regular => &self.font_cache,
            .medium => &self.weight_caches[0],
            .semibold => &self.weight_caches[1],
            .bold => &self.weight_caches[2],
        };
    }

    fn facePtr(self: *const GlyphAtlas, weight: ttf.FontWeight) ?*const ttf.TtfFace {
        const wi = @backingInt(weight);
        return if (self.faces[wi].loaded) &self.faces[wi] else null;
    }

    fn physicalPxHeight(self: *const GlyphAtlas, logical_px_height: u16) u16 {
        const scaled = @round(@as(f32, @floatFromInt(logical_px_height)) * self.scale_factor);
        const clamped = std.math.clamp(scaled, 3.0, @as(f32, @floatFromInt(ATLAS_H - ATLAS_PADDING * 2)));
        return @intFromFloat(clamped);
    }

    pub fn lookup(self: *const GlyphAtlas, key: GlyphKey) ?*const GlyphEntry {
        var i: u32 = 0;
        while (i < self.entry_count) : (i += 1) {
            const e = &self.entries[i];
            if (e.occupied and
                e.key.codepoint == key.codepoint and
                e.key.px_height == key.px_height and
                e.key.weight == key.weight and e.key.face_id == key.face_id)
            {
                return e;
            }
        }
        return null;
    }

    /// Injects a host-rasterized R8 coverage bitmap (e.g., from Windows DirectWrite / GDI or macOS CoreText)
    /// directly into the shelf atlas for `(codepoint, px_height, weight)`.
    pub fn uploadGlyphR8(
        self: *GlyphAtlas,
        codepoint: u21,
        logical_px_height: u16,
        weight: ttf.FontWeight,
        width: u16,
        height: u16,
        advance: f32,
        pixels_r8: []const u8,
        stride: u32,
    ) error{ InvalidGlyphParams, AtlasEntriesFull, AtlasPixelsFull }!*const GlyphEntry {
        if (logical_px_height < MIN_FONT_PX_HEIGHT or logical_px_height > MAX_FONT_PX_HEIGHT or width == 0 or height == 0 or width > 256 or height > 256) {
            return error.InvalidGlyphParams;
        }
        if (stride < width) return error.InvalidGlyphParams;
        if (!std.math.isFinite(advance) or advance < 0.0) return error.InvalidGlyphParams;
        const row_bytes = std.math.mul(usize, @as(usize, height - 1), @as(usize, stride)) catch return error.InvalidGlyphParams;
        const needed = std.math.add(usize, row_bytes, @as(usize, width)) catch return error.InvalidGlyphParams;
        if (pixels_r8.len < needed) return error.InvalidGlyphParams;

        const key: GlyphKey = .{ .codepoint = codepoint, .px_height = logical_px_height, .weight = weight };

        // If an entry already exists with identical dimensions, overwrite its pixels in place.
        var old_idx: ?u32 = null;
        var i: u32 = 0;
        while (i < self.entry_count) : (i += 1) {
            const e = &self.entries[i];
            if (e.occupied and
                e.key.codepoint == key.codepoint and
                e.key.px_height == key.px_height and
                e.key.weight == key.weight and e.key.face_id == key.face_id)
            {
                if (e.width == width and e.height == height) {
                    copyR8Rect(&self.pixels, ATLAS_W, e.atlas_x, e.atlas_y, width, height, pixels_r8, stride);
                    e.advance = advance;
                    self.generation = nextGeneration();
                    return e;
                }
                old_idx = i;
                break;
            }
        }

        if (old_idx == null and self.entry_count >= MAX_GLYPHS) return error.AtlasEntriesFull;

        var cur_x = self.shelf_x;
        var cur_y = self.shelf_y;
        var cur_h = self.shelf_h;
        if (cur_x + width + ATLAS_PADDING > ATLAS_W) {
            cur_x = ATLAS_PADDING;
            cur_y += cur_h + ATLAS_PADDING;
            cur_h = 0;
        }
        if (cur_y + height + ATLAS_PADDING > ATLAS_H) {
            return error.AtlasPixelsFull;
        }

        // Capacity verified: now safely commit shelf cursor and reuse any replaced entry slot.
        const ax = cur_x;
        const ay = cur_y;
        self.shelf_x = cur_x + width + ATLAS_PADDING;
        self.shelf_y = cur_y;
        self.shelf_h = @max(cur_h, height);

        copyR8Rect(&self.pixels, ATLAS_W, ax, ay, width, height, pixels_r8, stride);

        const idx = if (old_idx) |oi| oi else blk: {
            const fresh = self.entry_count;
            self.entry_count += 1;
            break :blk fresh;
        };
        self.entries[idx] = .{
            .occupied = true,
            .key = key,
            .atlas_x = @intCast(ax),
            .atlas_y = @intCast(ay),
            .width = width,
            .height = height,
            .advance = advance,
        };
        self.generation = nextGeneration();
        return &self.entries[idx];
    }

    /// Gets or rasterizes a proportional TrueType ASCII glyph (Regular weight) into the R8 shelf atlas.
    pub fn getOrRasterize(self: *GlyphAtlas, codepoint: u8, px_height: u16) !*const GlyphEntry {
        return self.getOrRasterizeCodepointWeighted(codepoint, px_height, .regular);
    }

    /// Gets or rasterizes any supported Unicode codepoint (Regular weight) into the R8 shelf atlas.
    pub fn getOrRasterizeCodepoint(self: *GlyphAtlas, codepoint: u21, px_height: u16) !*const GlyphEntry {
        return self.getOrRasterizeCodepointWeighted(codepoint, px_height, .regular);
    }

    /// Gets or rasterizes any supported Unicode codepoint at `weight` and current HiDPI `scale_factor`.
    pub fn getOrRasterizeCodepointWeighted(
        self: *GlyphAtlas,
        codepoint: u21,
        logical_px_height: u16,
        weight: ttf.FontWeight,
    ) !*const GlyphEntry {
        return self.getOrRasterizeFace(codepoint, logical_px_height, weight, null);
    }

    const Shelf = struct {
        x: u32,
        y: u32,
        height: u32,

        fn reserve(self: *Shelf, w: u32, h: u32) error{AtlasPixelsFull}!void {
            if (self.x + w + ATLAS_PADDING > ATLAS_W) {
                self.x = ATLAS_PADDING;
                self.y += self.height + ATLAS_PADDING;
                self.height = 0;
            }
            if (self.y + h + ATLAS_PADDING > ATLAS_H) return error.AtlasPixelsFull;
            self.x += w + ATLAS_PADDING;
            self.height = @max(self.height, h);
        }
    };

    fn shelf(self: *const GlyphAtlas) Shelf {
        return .{ .x = self.shelf_x, .y = self.shelf_y, .height = self.shelf_h };
    }

    pub const Prewarm = struct {
        printable_ascii: bool = false,
        codepoints: []const u21 = &.{},
    };

    /// Call once per selected style after initialization and scale/font setup.
    /// Up to MAX_GLYPHS inputs, counting 95 for printable ASCII before deduplication.
    /// Returns new entries. Each call is atomic on invalid input or capacity
    /// failure. Unsupported scalars share the normal '?' fallback.
    pub fn prewarm(self: *GlyphAtlas, style: TextStyle, request: Prewarm) !u32 {
        const ascii_count: usize = if (request.printable_ascii) 95 else 0;
        if (request.codepoints.len > MAX_GLYPHS - ascii_count) return error.RequestTooLarge;
        if (self.symbol_font.glyph_count == 0) return error.UninitializedAtlas;
        const px = clampFontPxHeight(style.px_height);
        const weight = effectiveWeight(style);
        const face = if (style.face) |f| &f.face else self.facePtr(weight);
        var key: GlyphKey = .{ .codepoint = 0, .px_height = px, .weight = weight, .face_id = if (style.face) |f| f.id else 0 };
        var planned = self.shelf();
        var pending: [MAX_GLYPHS]u21 = undefined;
        var count: u32 = 0;
        for (0..ascii_count + request.codepoints.len) |i| {
            const cp: u21 = if (i < ascii_count) @intCast(32 + i) else request.codepoints[i - ascii_count];
            if (cp > 0x10ffff or (cp >= 0xd800 and cp <= 0xdfff)) return error.InvalidCodepoint;
            key.codepoint = cp;
            if (self.lookup(key) != null) continue;
            const metrics = self.uncachedMetrics(cp, px, face) orelse fallback: {
                key.codepoint = '?';
                if (self.lookup(key) != null) continue;
                break :fallback self.uncachedMetrics('?', px, face) orelse return error.MissingFallback;
            };
            if (std.mem.findScalar(u21, pending[0..count], key.codepoint) != null) continue;
            if (self.entry_count + count >= MAX_GLYPHS) return error.AtlasEntriesFull;
            try planned.reserve(metrics.width, metrics.height);
            pending[count] = key.codepoint;
            count += 1;
        }
        for (pending[0..count]) |cp| _ = try self.getOrRasterizeFace(cp, px, weight, style.face);
        return count;
    }

    fn getOrRasterizeFace(
        self: *GlyphAtlas,
        codepoint: u21,
        logical_px_height: u16,
        weight: ttf.FontWeight,
        custom: ?*const ResidentFace,
    ) !*const GlyphEntry {
        const clamped_px = clampFontPxHeight(logical_px_height);
        if (self.symbol_font.glyph_count == 0) {
            self.symbol_font.populateCommonUiSymbols();
        }
        const phys_px = self.physicalPxHeight(clamped_px);
        const key: GlyphKey = .{ .codepoint = codepoint, .px_height = clamped_px, .weight = weight, .face_id = if (custom) |f| f.id else 0 };
        if (self.lookup(key)) |existing| return existing;

        const face_opt = if (custom) |f| &f.face else self.facePtr(weight);

        var w: u32 = 0;
        var h: u32 = phys_px;
        var logical_adv: f32 = 0.0;
        var sym_glyph: ?*const vector_font.VectorGlyph = null;

        if (ttf.glyphPixelBoxForFaceCodepoint(face_opt, codepoint, phys_px)) |box| {
            w = box.width;
            h = box.height;
            logical_adv = ttf.glyphAdvanceForFaceCodepoint(face_opt, codepoint, @floatFromInt(clamped_px)) orelse (box.advance / self.scale_factor);
        } else if (self.symbol_font.findGlyph(codepoint)) |vg| {
            sym_glyph = vg;
            const phys_adv = vg.advance_em * @as(f32, @floatFromInt(phys_px));
            logical_adv = vg.advance_em * @as(f32, @floatFromInt(clamped_px));
            w = @max(4, @min(256, @as(u32, @intFromFloat(@ceil(phys_adv) + 2.0))));
            h = phys_px;
        } else {
            return self.getOrRasterizeFace('?', clamped_px, weight, custom);
        }
        // Checked after fallback resolution so an unsupported scalar can reuse a cached '?'.
        if (self.entry_count >= MAX_GLYPHS) return error.AtlasEntriesFull;

        var next = self.shelf();
        try next.reserve(w, h);
        const ax = next.x - w - ATLAS_PADDING;
        const ay = next.y;
        self.shelf_x = next.x;
        self.shelf_y = next.y;
        self.shelf_h = next.height;

        if (sym_glyph) |vg| {
            const stroke_em: f32 = switch (weight) {
                .regular => 0.062,
                .medium => 0.070,
                .semibold => 0.078,
                .bold => 0.088,
            };
            vector_font.VectorFont.rasterizeGlyphR8Into(vg, &self.pixels, ATLAS_W, ax, ay, w, h, stroke_em);
        } else {
            const bias = if (face_opt == null) weight.fallbackStemBiasPx() else 0.0;
            self.fontCachePtr(weight).rasterizeCodepointR8WithOptions(
                face_opt,
                codepoint,
                phys_px,
                &self.pixels,
                ATLAS_W,
                ax,
                ay,
                w,
                h,
                self.stem_darkening_enabled,
                bias,
            );
        }

        const idx = self.entry_count;
        self.entries[idx] = .{
            .occupied = true,
            .key = key,
            .atlas_x = @intCast(ax),
            .atlas_y = @intCast(ay),
            .width = @intCast(w),
            .height = @intCast(h),
            .advance = logical_adv,
        };
        self.entry_count += 1;
        self.generation = nextGeneration();
        return &self.entries[idx];
    }

    pub fn symbolAdvanceEm(codepoint: u21) ?f32 {
        return switch (codepoint) {
            0x00B7 => 0.44, // ·
            0x00D7 => 0.68, // ×
            0x2212 => 0.68, // −
            0x2013 => 0.58, // – en dash
            0x2014 => 0.92, // — em dash
            0x2018, 0x2019 => 0.36, // ‘ ’ single curly quotes
            0x201C, 0x201D => 0.56, // “ ” double curly quotes
            0x2026 => 0.82, // …
            0x2039, 0x203A => 0.52, // ‹ ›
            0x2190, 0x2191, 0x2192, 0x2193 => 0.72, // ← ↑ → ↓
            0x21B5, 0x21B6, 0x21B7 => 0.74, // ↵ ↶ ↷
            0x2197, 0x2713 => 0.72, // ↗ ✓
            0x25BE => 0.64, // ▾
            else => null,
        };
    }

    /// Computes the physical bitmap dimensions `(width, height)` and logical advance of `codepoint`
    /// at `logical_px_height` and `weight` without allocating shelf space or rasterizing into the atlas.
    pub fn glyphMetricsWeighted(
        self: *GlyphAtlas,
        codepoint: u21,
        logical_px_height: u16,
        weight: ttf.FontWeight,
    ) GlyphMetrics {
        return self.glyphMetricsFace(codepoint, logical_px_height, weight, null);
    }

    fn glyphMetricsFace(
        self: *GlyphAtlas,
        codepoint: u21,
        logical_px_height: u16,
        weight: ttf.FontWeight,
        custom: ?*const ResidentFace,
    ) GlyphMetrics {
        const clamped_px = clampFontPxHeight(logical_px_height);
        if (self.symbol_font.glyph_count == 0) {
            self.symbol_font.populateCommonUiSymbols();
        }
        const key: GlyphKey = .{ .codepoint = codepoint, .px_height = clamped_px, .weight = weight, .face_id = if (custom) |f| f.id else 0 };
        if (self.lookup(key)) |existing| {
            return .{
                .width = existing.width,
                .height = existing.height,
                .advance = existing.advance,
            };
        }
        const face_opt = if (custom) |f| &f.face else self.facePtr(weight);
        if (self.uncachedMetrics(codepoint, clamped_px, face_opt)) |metrics| return metrics;
        if (codepoint != '?') {
            return self.glyphMetricsFace('?', clamped_px, weight, custom);
        }
        const phys_px = self.physicalPxHeight(clamped_px);
        const fallback_box = ttf.glyphPixelBoxForFace(face_opt, '?', phys_px);
        const fallback_adv = ttf.glyphAdvanceForFace(face_opt, '?', @floatFromInt(clamped_px));
        return .{
            .width = fallback_box.width,
            .height = fallback_box.height,
            .advance = fallback_adv,
        };
    }

    fn uncachedMetrics(self: *const GlyphAtlas, codepoint: u21, clamped_px: u16, face_opt: ?*const ttf.TtfFace) ?GlyphMetrics {
        const phys_px = self.physicalPxHeight(clamped_px);
        if (ttf.glyphPixelBoxForFaceCodepoint(face_opt, codepoint, phys_px)) |box| {
            const logical_adv = ttf.glyphAdvanceForFaceCodepoint(face_opt, codepoint, @floatFromInt(clamped_px)) orelse (box.advance / self.scale_factor);
            return .{
                .width = box.width,
                .height = box.height,
                .advance = logical_adv,
            };
        }
        if (self.symbol_font.findGlyph(codepoint)) |vg| {
            const phys_adv = vg.advance_em * @as(f32, @floatFromInt(phys_px));
            const logical_adv = vg.advance_em * @as(f32, @floatFromInt(clamped_px));
            const w: u16 = @intCast(@max(4, @min(256, @as(u32, @intFromFloat(@ceil(phys_adv) + 2.0)))));
            return .{
                .width = w,
                .height = phys_px,
                .advance = logical_adv,
            };
        }
        return null;
    }

    pub fn measureCodepoint(cp: u21, px_height: u16) f32 {
        return measureCodepointForFace(null, cp, px_height);
    }

    /// Measures the advance of `cp` plus any pair kerning from `prev_cp` using the default bundled face.
    pub fn measurePairAdvanceDefault(prev_cp: ?u21, cp: u21, px_height: u16) f32 {
        var adv = measureCodepoint(cp, px_height);
        if (prev_cp) |p| {
            if (ttf.normalizeKernAscii(p)) |l_ch| {
                if (ttf.normalizeKernAscii(cp)) |r_ch| {
                    adv += ttf.kernAdvanceForFace(null, l_ch, r_ch, @floatFromInt(px_height));
                }
            }
        }
        return adv;
    }

    /// Measures the advance of `cp` plus any pair kerning from `prev_cp` using this atlas's loaded face and weight.
    pub fn measurePairAdvanceWeighted(
        self: *const GlyphAtlas,
        prev_cp: ?u21,
        cp: u21,
        px_height: u16,
        weight: ttf.FontWeight,
    ) f32 {
        return self.measureCodepointStep(prev_cp, cp, .{
            .family = .ui_sans,
            .weight = weight,
            .px_height = px_height,
            .tracking_px = 0.0,
        });
    }

    fn measureCodepointForFace(face_opt: ?*const ttf.TtfFace, cp: u21, px_height: u16) f32 {
        if (ttf.glyphAdvanceForFaceCodepoint(face_opt, cp, @floatFromInt(px_height))) |adv| {
            return adv;
        }
        if (symbolAdvanceEm(cp)) |em| {
            return em * @as(f32, @floatFromInt(px_height));
        }
        return ttf.glyphAdvanceForFace(face_opt, '?', @floatFromInt(px_height));
    }

    /// Measures UTF-8 text width using the bundled fallback face and built-in kerning.
    pub fn measureWidth(text: []const u8, px_height: u16) f32 {
        var total: f32 = 0.0;
        var prev_cp: ?u21 = null;
        var i: usize = 0;
        while (i < text.len) {
            const step = decodeOneUtf8(text[i..]);
            if (prev_cp) |p| {
                if (ttf.normalizeKernAscii(p)) |l_ch| {
                    if (ttf.normalizeKernAscii(step.cp)) |r_ch| {
                        total += ttf.kernAdvanceForFace(null, l_ch, r_ch, @floatFromInt(px_height));
                    }
                }
            }
            total += measureCodepoint(step.cp, px_height);
            prev_cp = step.cp;
            i += step.len;
        }
        return total;
    }

    /// Measures UTF-8 text width using this atlas's loaded face for `weight` and kerning settings.
    pub fn measureWidthWeighted(self: *const GlyphAtlas, text: []const u8, px_height: u16, weight: ttf.FontWeight) f32 {
        return self.measureTextStyled(text, .{
            .family = .ui_sans,
            .weight = weight,
            .px_height = px_height,
            .tracking_px = 0.0,
        });
    }

    pub fn effectiveWeight(style: TextStyle) ttf.FontWeight {
        return if (style.family == .display_serif and style.weight == .regular)
            .medium
        else
            style.weight;
    }

    pub fn measureCodepointStep(self: *const GlyphAtlas, prev_cp: ?u21, cp: u21, style: TextStyle) f32 {
        var eff_style = style;
        eff_style.px_height = clampFontPxHeight(style.px_height);
        const eff_weight = effectiveWeight(eff_style);
        const face_opt = if (eff_style.face) |f| &f.face else self.facePtr(eff_weight);
        const family_scale: f32 = if (eff_style.family == .display_serif) 1.04 else 1.0;
        var delta: f32 = 0.0;
        if (prev_cp != null) {
            delta += eff_style.tracking_px;
            if (eff_style.family != .tabular_mono and self.kerning_enabled) {
                if (ttf.normalizeKernAscii(prev_cp.?)) |l_ch| {
                    if (ttf.normalizeKernAscii(cp)) |r_ch| {
                        delta += ttf.kernAdvanceForFace(face_opt, l_ch, r_ch, @floatFromInt(eff_style.px_height)) * family_scale;
                    }
                }
            }
        }
        if (eff_style.family == .tabular_mono) {
            return delta + eff_style.tabularCellWidth();
        }
        const lookup_key: GlyphKey = .{
            .codepoint = cp,
            .px_height = eff_style.px_height,
            .weight = eff_weight,
            .face_id = if (eff_style.face) |f| f.id else 0,
        };
        if (self.lookup(lookup_key)) |entry| {
            return delta + entry.advance * family_scale;
        }
        const logical_adv: f32 = if (ttf.glyphAdvanceForFaceCodepoint(face_opt, cp, @floatFromInt(eff_style.px_height))) |adv|
            adv
        else if (symbolAdvanceEm(cp)) |em|
            em * @as(f32, @floatFromInt(eff_style.px_height))
        else if (self.lookup(.{
            .codepoint = '?',
            .px_height = eff_style.px_height,
            .weight = eff_weight,
            .face_id = if (eff_style.face) |f| f.id else 0,
        })) |q_entry|
            q_entry.advance
        else
            ttf.glyphAdvanceForFace(face_opt, '?', @floatFromInt(eff_style.px_height));
        return delta + logical_adv * family_scale;
    }

    /// Measures UTF-8 text width under a complete `TextStyle` (`family`, `weight`, `px_height`, `tracking_px`).
    pub fn measureTextStyled(self: *const GlyphAtlas, text: []const u8, style: TextStyle) f32 {
        if (text.len == 0) return 0.0;
        var total: f32 = 0.0;
        var prev_cp: ?u21 = null;
        var i: usize = 0;
        while (i < text.len) {
            const step = decodeOneUtf8(text[i..]);
            total += self.measureCodepointStep(prev_cp, step.cp, style);
            prev_cp = step.cp;
            i += step.len;
        }
        return @max(0.0, total);
    }

    pub fn measureChar(ch: u8, px_height: u16) f32 {
        return ttf.glyphAdvance(ch, @floatFromInt(px_height));
    }

    /// Appends glyph Instance records for UTF-8 `text` (Regular weight) into `out_instances`.
    pub fn emitText(
        self: *GlyphAtlas,
        out_instances: []instance.Instance,
        out_count: *u32,
        text: []const u8,
        x: f32,
        y: f32,
        px_height: u16,
        color: theme.Color,
        clip_rect: ?[4]f32,
    ) !void {
        return self.emitTextWeighted(out_instances, out_count, text, x, y, px_height, .regular, color, clip_rect);
    }

    /// Appends glyph Instance records for UTF-8 `text` at `weight`, applying kerning and
    /// mapping HiDPI physical atlas texels cleanly onto logical CSS pixel quads.
    pub fn emitTextWeighted(
        self: *GlyphAtlas,
        out_instances: []instance.Instance,
        out_count: *u32,
        text: []const u8,
        x: f32,
        y: f32,
        px_height: u16,
        weight: ttf.FontWeight,
        color: theme.Color,
        clip_rect: ?[4]f32,
    ) !void {
        return self.emitTextStyled(out_instances, out_count, text, x, y, .{
            .family = .ui_sans,
            .weight = weight,
            .px_height = px_height,
            .tracking_px = 0.0,
            .color = color,
        }, clip_rect);
    }

    /// Appends glyph Instance records for UTF-8 `text` (Regular weight), counting every
    /// visible non-space glyph omitted when `out_instances` reaches capacity.
    pub fn emitTextCountingDropped(
        self: *GlyphAtlas,
        out_instances: []instance.Instance,
        out_count: *u32,
        text: []const u8,
        x: f32,
        y: f32,
        px_height: u16,
        color: theme.Color,
        clip_rect: ?[4]f32,
        dropped_out: *u32,
    ) !void {
        return self.emitTextStyledInner(out_instances, out_count, text, x, y, .{
            .family = .ui_sans,
            .weight = .regular,
            .px_height = px_height,
            .tracking_px = 0.0,
            .color = color,
        }, clip_rect, dropped_out);
    }

    /// Appends glyph Instance records for UTF-8 `text` using `style`, counting every
    /// visible non-space glyph omitted when `out_instances` reaches capacity.
    pub fn emitTextStyledCountingDropped(
        self: *GlyphAtlas,
        out_instances: []instance.Instance,
        out_count: *u32,
        text: []const u8,
        x: f32,
        y: f32,
        style: TextStyle,
        clip_rect: ?[4]f32,
        dropped_out: *u32,
    ) !void {
        return self.emitTextStyledInner(out_instances, out_count, text, x, y, style, clip_rect, dropped_out);
    }

    /// Appends glyph Instance records for UTF-8 `text` using a complete `TextStyle`
    /// (`family`, `weight`, `px_height`, `tracking_px`, `color`).
    pub fn emitTextStyled(
        self: *GlyphAtlas,
        out_instances: []instance.Instance,
        out_count: *u32,
        text: []const u8,
        x: f32,
        y: f32,
        style: TextStyle,
        clip_rect: ?[4]f32,
    ) !void {
        return self.emitTextStyledInner(out_instances, out_count, text, x, y, style, clip_rect, null);
    }

    fn emitTextStyledInner(
        self: *GlyphAtlas,
        out_instances: []instance.Instance,
        out_count: *u32,
        text: []const u8,
        x: f32,
        y: f32,
        style: TextStyle,
        clip_rect: ?[4]f32,
        dropped_out: ?*u32,
    ) !void {
        return emitTextStyledImpl(self, out_instances, out_count, text, x, y, style, clip_rect, dropped_out);
    }
};

/// Stack-safe, metric-only glyph atlas for headless layout measurement, `ui_verifier` checks,
/// and mobile shims on bounded 512 KiB / 1 MiB stacks.
/// Omits the 1 MiB R8 pixel buffer, `GlyphEntry` table, `TtfFace` slots, `BandedFontCache`s,
/// and `VectorFont` stroke tables while matching default-face `GlyphAtlas` advances, kerning,
/// symbol metrics, and emitted glyph `Instance` geometry exactly.
pub const MetricGlyphAtlas = struct {
    scale_factor: f32 = 1.0,
    kerning_enabled: bool = true,

    pub fn init() MetricGlyphAtlas {
        return .{};
    }

    /// Sets HiDPI scale factor (validated to `[0.5, 4.0]`), matching `GlyphAtlas.setScaleFactor`.
    pub fn setScaleFactor(self: *MetricGlyphAtlas, scale: f32) error{InvalidScale}!void {
        if (!std.math.isFinite(scale) or scale < 0.5 or scale > 4.0) return error.InvalidScale;
        if (@abs(self.scale_factor - scale) > 1e-4) {
            self.scale_factor = scale;
        }
    }

    pub fn physicalPxHeight(self: *const MetricGlyphAtlas, logical_px_height: u16) u16 {
        const scaled = @round(@as(f32, @floatFromInt(logical_px_height)) * self.scale_factor);
        const clamped = std.math.clamp(scaled, 3.0, @as(f32, @floatFromInt(ATLAS_H - ATLAS_PADDING * 2)));
        return @intFromFloat(clamped);
    }

    /// Computes physical bitmap dimensions `(width, height)` and logical advance of `codepoint`
    /// at `logical_px_height` using the bundled fallback face and UI symbol metrics.
    pub fn glyphMetricsWeighted(
        self: *const MetricGlyphAtlas,
        codepoint: u21,
        logical_px_height: u16,
        weight: ttf.FontWeight,
    ) GlyphMetrics {
        _ = weight;
        const clamped_px = clampFontPxHeight(logical_px_height);
        const phys_px = self.physicalPxHeight(clamped_px);
        if (ttf.glyphPixelBoxForFaceCodepoint(null, codepoint, phys_px)) |box| {
            const logical_adv = ttf.glyphAdvanceForFaceCodepoint(null, codepoint, @floatFromInt(clamped_px)) orelse (box.advance / self.scale_factor);
            return .{
                .width = box.width,
                .height = box.height,
                .advance = logical_adv,
            };
        }
        if (GlyphAtlas.symbolAdvanceEm(codepoint)) |adv_em| {
            const phys_adv = adv_em * @as(f32, @floatFromInt(phys_px));
            const logical_adv = adv_em * @as(f32, @floatFromInt(clamped_px));
            const w: u16 = @intCast(@max(4, @min(256, @as(u32, @intFromFloat(@ceil(phys_adv) + 2.0)))));
            return .{
                .width = w,
                .height = phys_px,
                .advance = logical_adv,
            };
        }
        const fallback_box = ttf.glyphPixelBoxForFace(null, '?', phys_px);
        const fallback_adv = ttf.glyphAdvanceForFace(null, '?', @floatFromInt(clamped_px));
        return .{
            .width = fallback_box.width,
            .height = fallback_box.height,
            .advance = fallback_adv,
        };
    }

    pub fn measurePairAdvanceWeighted(
        self: *const MetricGlyphAtlas,
        prev_cp: ?u21,
        cp: u21,
        px_height: u16,
        weight: ttf.FontWeight,
    ) f32 {
        return self.measureCodepointStep(prev_cp, cp, .{
            .family = .ui_sans,
            .weight = weight,
            .px_height = px_height,
            .tracking_px = 0.0,
        });
    }

    pub fn measureWidthWeighted(
        self: *const MetricGlyphAtlas,
        text: []const u8,
        px_height: u16,
        weight: ttf.FontWeight,
    ) f32 {
        return self.measureTextStyled(text, .{
            .family = .ui_sans,
            .weight = weight,
            .px_height = px_height,
            .tracking_px = 0.0,
        });
    }

    pub fn measureCodepointStep(self: *const MetricGlyphAtlas, prev_cp: ?u21, cp: u21, style: TextStyle) f32 {
        var eff_style = style;
        eff_style.px_height = clampFontPxHeight(style.px_height);
        const family_scale: f32 = if (eff_style.family == .display_serif) 1.04 else 1.0;
        var delta: f32 = 0.0;
        if (prev_cp != null) {
            delta += eff_style.tracking_px;
            if (eff_style.family != .tabular_mono and self.kerning_enabled) {
                if (ttf.normalizeKernAscii(prev_cp.?)) |l_ch| {
                    if (ttf.normalizeKernAscii(cp)) |r_ch| {
                        delta += ttf.kernAdvanceForFace(null, l_ch, r_ch, @floatFromInt(eff_style.px_height)) * family_scale;
                    }
                }
            }
        }
        if (eff_style.family == .tabular_mono) {
            return delta + eff_style.tabularCellWidth();
        }
        const logical_adv: f32 = if (ttf.glyphAdvanceForFaceCodepoint(null, cp, @floatFromInt(eff_style.px_height))) |adv|
            adv
        else if (GlyphAtlas.symbolAdvanceEm(cp)) |em|
            em * @as(f32, @floatFromInt(eff_style.px_height))
        else
            ttf.glyphAdvanceForFace(null, '?', @floatFromInt(eff_style.px_height));
        return delta + logical_adv * family_scale;
    }

    pub fn measureTextStyled(self: *const MetricGlyphAtlas, text: []const u8, style: TextStyle) f32 {
        if (text.len == 0) return 0.0;
        var total: f32 = 0.0;
        var prev_cp: ?u21 = null;
        var i: usize = 0;
        while (i < text.len) {
            const step = decodeOneUtf8(text[i..]);
            total += self.measureCodepointStep(prev_cp, step.cp, style);
            prev_cp = step.cp;
            i += step.len;
        }
        return @max(0.0, total);
    }

    pub fn emitText(
        self: *const MetricGlyphAtlas,
        out_instances: []instance.Instance,
        out_count: *u32,
        text: []const u8,
        x: f32,
        y: f32,
        px_height: u16,
        color: theme.Color,
        clip_rect: ?[4]f32,
    ) error{InstanceBufferFull}!void {
        return self.emitTextWeighted(out_instances, out_count, text, x, y, px_height, .regular, color, clip_rect);
    }

    pub fn emitTextWeighted(
        self: *const MetricGlyphAtlas,
        out_instances: []instance.Instance,
        out_count: *u32,
        text: []const u8,
        x: f32,
        y: f32,
        px_height: u16,
        weight: ttf.FontWeight,
        color: theme.Color,
        clip_rect: ?[4]f32,
    ) error{InstanceBufferFull}!void {
        return self.emitTextStyled(out_instances, out_count, text, x, y, .{
            .family = .ui_sans,
            .weight = weight,
            .px_height = px_height,
            .tracking_px = 0.0,
            .color = color,
        }, clip_rect);
    }

    pub fn emitTextCountingDropped(
        self: *const MetricGlyphAtlas,
        out_instances: []instance.Instance,
        out_count: *u32,
        text: []const u8,
        x: f32,
        y: f32,
        px_height: u16,
        color: theme.Color,
        clip_rect: ?[4]f32,
        dropped_out: *u32,
    ) error{InstanceBufferFull}!void {
        return self.emitTextStyledInner(out_instances, out_count, text, x, y, .{
            .family = .ui_sans,
            .weight = .regular,
            .px_height = px_height,
            .tracking_px = 0.0,
            .color = color,
        }, clip_rect, dropped_out);
    }

    pub fn emitTextStyledCountingDropped(
        self: *const MetricGlyphAtlas,
        out_instances: []instance.Instance,
        out_count: *u32,
        text: []const u8,
        x: f32,
        y: f32,
        style: TextStyle,
        clip_rect: ?[4]f32,
        dropped_out: *u32,
    ) error{InstanceBufferFull}!void {
        return self.emitTextStyledInner(out_instances, out_count, text, x, y, style, clip_rect, dropped_out);
    }

    pub fn emitTextStyled(
        self: *const MetricGlyphAtlas,
        out_instances: []instance.Instance,
        out_count: *u32,
        text: []const u8,
        x: f32,
        y: f32,
        style: TextStyle,
        clip_rect: ?[4]f32,
    ) error{InstanceBufferFull}!void {
        return self.emitTextStyledInner(out_instances, out_count, text, x, y, style, clip_rect, null);
    }

    fn emitTextStyledInner(
        self: *const MetricGlyphAtlas,
        out_instances: []instance.Instance,
        out_count: *u32,
        text: []const u8,
        x: f32,
        y: f32,
        style: TextStyle,
        clip_rect: ?[4]f32,
        dropped_out: ?*u32,
    ) error{InstanceBufferFull}!void {
        return emitTextStyledImpl(self, out_instances, out_count, text, x, y, style, clip_rect, dropped_out);
    }
};

fn emitTextStyledImpl(
    atlas: anytype,
    out_instances: []instance.Instance,
    out_count: *u32,
    text: []const u8,
    x: f32,
    y: f32,
    style: TextStyle,
    clip_rect: ?[4]f32,
    dropped_out: ?*u32,
) !void {
    const is_full = @TypeOf(atlas) == *GlyphAtlas;
    theme.assertValidColor(style.color);
    var eff_style = style;
    eff_style.px_height = clampFontPxHeight(style.px_height);
    const eff_weight = GlyphAtlas.effectiveWeight(eff_style);
    const face_opt: ?*const ttf.TtfFace = if (is_full) (if (eff_style.face) |f| &f.face else atlas.facePtr(eff_weight)) else null;
    const inv_scale = 1.0 / atlas.scale_factor;
    const mono_adv = eff_style.tabularCellWidth();
    const family_scale: f32 = if (eff_style.family == .display_serif) 1.04 else 1.0;

    var run_x: f32 = 0.0;
    var prev_cp: ?u21 = null;
    var omitted_glyphs: u32 = 0;
    var i: usize = 0;
    while (i < text.len) {
        const step = decodeOneUtf8(text[i..]);
        i += step.len;
        var pre_kern: f32 = 0.0;
        if (eff_style.family != .tabular_mono and atlas.kerning_enabled) {
            if (prev_cp) |p| {
                if (ttf.normalizeKernAscii(p)) |l_ch| {
                    if (ttf.normalizeKernAscii(step.cp)) |r_ch| {
                        pre_kern = ttf.kernAdvanceForFace(face_opt, l_ch, r_ch, @floatFromInt(eff_style.px_height)) * family_scale;
                    }
                }
            }
        }
        const metrics = if (is_full) atlas.glyphMetricsFace(step.cp, eff_style.px_height, eff_weight, eff_style.face) else atlas.glyphMetricsWeighted(step.cp, eff_style.px_height, eff_weight);
        const raw_quad_w = @as(f32, @floatFromInt(metrics.width)) * inv_scale;
        const quad_w = if (eff_style.family == .tabular_mono and raw_quad_w > mono_adv) mono_adv else raw_quad_w;
        const quad_h = @as(f32, @floatFromInt(metrics.height)) * inv_scale;
        const pre_tracking: f32 = if (prev_cp != null) eff_style.tracking_px else 0.0;
        const x_offset: f32 = if (eff_style.family == .tabular_mono and mono_adv > quad_w)
            (mono_adv - quad_w) * 0.5
        else
            0.0;
        const gx = x + (run_x + pre_kern + pre_tracking + x_offset);
        const gy = y;
        const is_visible = if (clip_rect) |cr|
            (cr[2] > 0.0 and cr[3] > 0.0 and
                gx + quad_w > cr[0] and gx < cr[0] + cr[2] and
                gy + quad_h > cr[1] and gy < cr[1] + cr[3])
        else
            true;
        if (step.cp != ' ' and is_visible) {
            if (out_count.* >= out_instances.len) {
                if (dropped_out) |d| {
                    omitted_glyphs +|= 1;
                    d.* +|= 1;
                    run_x += atlas.measureCodepointStep(prev_cp, step.cp, eff_style);
                    prev_cp = step.cp;
                    continue;
                }
                return error.InstanceBufferFull;
            }
            const radii: [4]f32 = if (is_full) blk: {
                const g = try atlas.getOrRasterizeFace(step.cp, eff_style.px_height, eff_weight, eff_style.face);
                break :blk .{
                    @floatFromInt(g.atlas_x),
                    @floatFromInt(g.atlas_y),
                    @floatFromInt(g.atlas_x + g.width),
                    @floatFromInt(g.atlas_y + g.height),
                };
            } else .{
                0.0,
                0.0,
                @floatFromInt(metrics.width),
                @floatFromInt(metrics.height),
            };
            var flags: u32 = instance.Instance.packGlyphCodepoint(step.cp);
            var clip: [4]f32 = .{ 0, 0, 0, 0 };
            if (clip_rect) |cr| {
                flags |= instance.Instance.FLAG_CLIP_ENABLED;
                clip = cr;
            }
            const inst: instance.Instance = .{
                .rect = .{
                    gx,
                    gy,
                    quad_w,
                    quad_h,
                },
                .radii = radii,
                .fill_rgba = style.color,
                .clip_rect = clip,
                .kind = @backingInt(instance.Kind.glyph),
                .flags = flags,
                .z_order = out_count.*,
            };
            inst.assertValid();
            out_instances[out_count.*] = inst;
            out_count.* += 1;
        }
        run_x += atlas.measureCodepointStep(prev_cp, step.cp, eff_style);
        prev_cp = step.cp;
    }
    if (omitted_glyphs > 0) return error.InstanceBufferFull;
}

/// Exact compile-time byte footprint of a full R8 rasterizing `GlyphAtlas`.
/// Exceeds 1 MiB — always heap-allocate or place in static storage via `GlyphAtlas.initInPlace`.
pub const GLYPH_ATLAS_BYTES: usize = @sizeOf(GlyphAtlas);

/// Exact compile-time byte footprint of a single GPU `Instance` record.
pub const INSTANCE_BYTES: usize = @sizeOf(instance.Instance);

/// Exact compile-time byte footprint of a stack-safe, metric-only `MetricGlyphAtlas`.
pub const METRIC_GLYPH_ATLAS_BYTES: usize = @sizeOf(MetricGlyphAtlas);
comptime {
    if (METRIC_GLYPH_ATLAS_BYTES > 64) @compileError("MetricGlyphAtlas exceeded 64-byte stack budget");
}

fn copyR8Rect(
    dst: []u8,
    dst_stride: u32,
    ax: u32,
    ay: u32,
    w: u16,
    h: u16,
    src: []const u8,
    src_stride: u32,
) void {
    var row: u32 = 0;
    while (row < h) : (row += 1) {
        const dst_off: usize = @as(usize, ay + row) * @as(usize, dst_stride) + @as(usize, ax);
        const src_off: usize = @as(usize, row) * @as(usize, src_stride);
        @memcpy(dst[dst_off .. dst_off + w], src[src_off .. src_off + w]);
    }
}

pub fn decodeOneUtf8(bytes: []const u8) struct { cp: u21, len: usize } {
    if (bytes.len == 0) return .{ .cp = 0, .len = 0 };
    const seq_len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return .{ .cp = '?', .len = 1 };
    if (seq_len > bytes.len) return .{ .cp = '?', .len = 1 };
    const cp = std.unicode.utf8Decode(bytes[0..seq_len]) catch return .{ .cp = '?', .len = 1 };
    return .{ .cp = cp, .len = seq_len };
}

pub fn sdSegment(px: f32, py: f32, ax: f32, ay: f32, bx: f32, by: f32) f32 {
    const pax = px - ax;
    const pay = py - ay;
    const bax = bx - ax;
    const bay = by - ay;
    const denom = bax * bax + bay * bay;
    const h = if (denom > 1e-6) std.math.clamp((pax * bax + pay * bay) / denom, 0.0, 1.0) else 0.0;
    const dx = pax - bax * h;
    const dy = pay - bay * h;
    return @sqrt(dx * dx + dy * dy);
}

test "glyph shelf atlas packs and caches proportional truetype glyphs and UTF-8 UI symbols with zero allocations" {
    const gpa = std.testing.allocator;
    const atlas = try gpa.create(GlyphAtlas);
    defer gpa.destroy(atlas);
    atlas.reset();

    const g1 = try atlas.getOrRasterize('B', 20);
    const g2 = try atlas.getOrRasterize('B', 20);
    try std.testing.expectEqual(g1.atlas_x, g2.atlas_x);
    try std.testing.expectEqual(g1.atlas_y, g2.atlas_y);
    try std.testing.expectEqual(@as(u32, 1), atlas.entry_count);

    // Proportional typography: 'W' is wider than 'i'.
    const w_wide = GlyphAtlas.measureWidth("WWW", 20);
    const w_thin = GlyphAtlas.measureWidth("iii", 20);
    try std.testing.expect(w_wide > w_thin * 2.0);

    var insts: [32]instance.Instance = undefined;
    var count: u32 = 0;
    try atlas.emitText(&insts, &count, "BURIN 120HZ", 10, 10, 16, theme.DARK.text_primary, null);
    try std.testing.expectEqual(@as(u32, 10), count); // space is skipped

    // Verify all 10 common UI symbols rasterize into distinct non-fallback glyph slots.
    var sym_insts: [16]instance.Instance = undefined;
    var sym_count: u32 = 0;
    try atlas.emitText(&sym_insts, &sym_count, "·×−…‹↵↗✓↶↷", 10, 10, 18, theme.DARK.text_primary, null);
    try std.testing.expectEqual(@as(u32, 10), sym_count);
    const g_dot = try atlas.getOrRasterizeCodepoint(0x00B7, 18);
    const g_check = try atlas.getOrRasterizeCodepoint(0x2713, 18);
    try std.testing.expect(g_dot.atlas_x != g_check.atlas_x or g_dot.atlas_y != g_check.atlas_y);

    // Unknown high codepoints fall back cleanly to '?' without panicking.
    const unk1 = try atlas.getOrRasterizeCodepoint(0x1F600, 18);
    const unk2 = try atlas.getOrRasterizeCodepoint(0x1F601, 18);
    try std.testing.expectEqual(unk1.atlas_x, unk2.atlas_x);
}

test "glyph atlas supports 4 weights, 3 font families, letter tracking, external ttf slices, kerning, host glyph upload, and HiDPI scale" {
    const gpa = std.testing.allocator;
    const atlas = try gpa.create(GlyphAtlas);
    defer gpa.destroy(atlas);
    atlas.reset();

    // 1. Multi-weight slots produce distinct cached glyphs.
    const g_reg = try atlas.getOrRasterizeCodepointWeighted('H', 14, .regular);
    const g_bold = try atlas.getOrRasterizeCodepointWeighted('H', 14, .bold);
    try std.testing.expect(g_reg.atlas_x != g_bold.atlas_x or g_reg.atlas_y != g_bold.atlas_y);

    // 1b. Tabular mono gives identical width to "WWW" and "iii", and positive tracking increases width.
    const mono_style: TextStyle = .{ .family = .tabular_mono, .px_height = 14 };
    try std.testing.expectApproxEqAbs(
        atlas.measureTextStyled("WWW", mono_style),
        atlas.measureTextStyled("iii", mono_style),
        0.01,
    );
    const tracked_style: TextStyle = .{ .family = .ui_sans, .px_height = 14, .tracking_px = 2.0 };
    const untracked_style: TextStyle = .{ .family = .ui_sans, .px_height = 14, .tracking_px = 0.0 };
    try std.testing.expectApproxEqAbs(
        atlas.measureTextStyled("BURIN", untracked_style) + 8.0,
        atlas.measureTextStyled("BURIN", tracked_style),
        0.01,
    );

    // 2. Load synthetic .ttf slice into .semibold slot and verify kerning + metrics.
    var ttf_buf: [512]u8 = undefined;
    const ttf_len = ttf.buildSyntheticTestTtf(&ttf_buf);
    try atlas.loadTtfSlice(.semibold, ttf_buf[0..ttf_len]);
    try std.testing.expect(atlas.hasLoadedFace(.semibold));
    try std.testing.expect(!atlas.hasLoadedFace(.regular));

    const w_kern = atlas.measureWidthWeighted("AV", 20, .semibold);
    atlas.kerning_enabled = false;
    const w_nokern = atlas.measureWidthWeighted("AV", 20, .semibold);
    atlas.kerning_enabled = true;
    try std.testing.expect(w_kern < w_nokern - 1.5);

    // 3. HiDPI scale_factor = 2.0 rasterizes at 2x physical height while keeping logical quad size.
    try atlas.setScaleFactor(2.0);
    const g_hidpi = try atlas.getOrRasterizeCodepointWeighted('A', 12, .semibold);
    try std.testing.expectEqual(@as(u16, 24), g_hidpi.height);
    var insts: [4]instance.Instance = undefined;
    var count: u32 = 0;
    try atlas.emitTextWeighted(&insts, &count, "A", 10.0, 20.0, 12, .semibold, theme.DARK.text_primary, null);
    try std.testing.expectEqual(@as(u32, 1), count);
    try std.testing.expectApproxEqAbs(@as(f32, 12.0), insts[0].rect[3], 0.01); // logical height = 12
    try std.testing.expectApproxEqAbs(@as(f32, 24.0), insts[0].radii[3] - insts[0].radii[1], 0.01); // physical UV height = 24

    // 4. Host-provided pre-rasterized R8 glyph upload (DirectWrite / CoreText seam).
    const host_bitmap = [_]u8{
        0,   128, 255, 128,
        128, 255, 255, 128,
        0,   128, 255, 0,
        0,   0,   128, 0,
    };
    const uploaded = try atlas.uploadGlyphR8('Z', 12, .bold, 4, 4, 7.5, &host_bitmap, 4);
    try std.testing.expectEqual(@as(u16, 4), uploaded.width);
    try std.testing.expectEqual(@as(u16, 4), uploaded.height);
    try std.testing.expectApproxEqAbs(@as(f32, 7.5), uploaded.advance, 1e-4);
    const row1_off = @as(usize, uploaded.atlas_y + 1) * ATLAS_W + @as(usize, uploaded.atlas_x);
    try std.testing.expectEqual(@as(u8, 255), atlas.pixels[row1_off + 1]);

    // 5. Typographic punctuation (‘ ’ “ ” – —) renders into distinct non-fallback glyph slots
    // and loaded TTFs scale by unitsPerEm (650 / 1000 * 20px = 13.0px advance for 'A') even with tall hhea metrics.
    try atlas.setScaleFactor(1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 13.0), atlas.measureWidthWeighted("A", 20, .semibold), 0.01);
    const g_qmark = try atlas.getOrRasterizeCodepointWeighted('?', 16, .regular);
    const punct_cps = [_]u21{ 0x2013, 0x2014, 0x2018, 0x2019, 0x201C, 0x201D };
    for (punct_cps) |pcp| {
        const gp = try atlas.getOrRasterizeCodepointWeighted(pcp, 16, .regular);
        try std.testing.expect(gp.atlas_x != g_qmark.atlas_x or gp.atlas_y != g_qmark.atlas_y);
    }
}

test "measureTextStyled matches emitted advance for display_serif, fractional scale, and tabular_mono bounds" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();
    try std.testing.expect(ga.generation >= 1);
    const serif_style: TextStyle = .{ .family = .display_serif, .weight = .regular, .px_height = 20, .color = theme.DARK.text_primary };
    try ga.setScaleFactor(1.0);
    const w_at_1x = ga.measureTextStyled("Burin 120fps", serif_style);
    try ga.setScaleFactor(1.25);
    const before_w = ga.measureTextStyled("Burin 120fps", serif_style);
    try std.testing.expectApproxEqAbs(w_at_1x, before_w, 0.01);
    var insts: [64]instance.Instance = @splat(.{});
    var cnt: u32 = 0;
    try ga.emitTextStyled(&insts, &cnt, "Burin 120fps", 0, 0, serif_style, null);
    const after_w = ga.measureTextStyled("Burin 120fps", serif_style);
    try std.testing.expectApproxEqAbs(before_w, after_w, 0.01);

    // Wide glyphs in tabular_mono never exceed their cell width.
    const mono_style: TextStyle = .{ .family = .tabular_mono, .weight = .regular, .px_height = 14, .color = theme.DARK.text_primary };
    cnt = 0;
    try ga.emitTextStyled(&insts, &cnt, "WW", 0, 0, mono_style, null);
    try std.testing.expectEqual(@as(u32, 2), cnt);
    try std.testing.expect(insts[0].rect[0] + insts[0].rect[2] <= insts[1].rect[0] + 0.01);
}

test "uploadGlyphR8 reuses entry slot across size changes past MAX_GLYPHS" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    const bmp2 = [_]u8{ 255, 128 };
    var step: u32 = 0;
    while (step < MAX_GLYPHS + 16) : (step += 1) {
        const w: u16 = if ((step & 1) == 0) 1 else 2;
        _ = try ga.uploadGlyphR8('A', 12, .regular, w, 1, 7.0, bmp2[0..w], w);
    }
    try std.testing.expectEqual(@as(u32, 1), ga.entry_count);
    const a_entry = ga.lookup(.{ .codepoint = 'A', .px_height = 12, .weight = .regular });
    try std.testing.expect(a_entry != null);
    _ = try ga.uploadGlyphR8('Z', 12, .regular, 1, 1, 7.0, bmp2[0..1], 1);
    try std.testing.expectEqual(@as(u32, 2), ga.entry_count);
}

test "navigation arrows and dropdown triangle rasterize in 12-14px regular and semibold at 1x and 2x with consistent advances and directional shapes" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(GlyphAtlas);
    defer gpa.destroy(ga);

    const symbols = [_]struct { cp: u21, utf8: []const u8 }{
        .{ .cp = 0x2190, .utf8 = "←" },
        .{ .cp = 0x2191, .utf8 = "↑" },
        .{ .cp = 0x2192, .utf8 = "→" },
        .{ .cp = 0x2193, .utf8 = "↓" },
        .{ .cp = 0x25BE, .utf8 = "▾" },
    };
    const px_sizes = [_]u16{ 12, 13, 14 };
    const weights = [_]ttf.FontWeight{ .regular, .semibold };
    const scales = [_]f32{ 1.0, 2.0 };

    // Also test when a custom TTF face is loaded that lacks these symbols.
    var ttf_buf: [512]u8 = undefined;
    const ttf_len = ttf.buildSyntheticTestTtf(&ttf_buf);

    for (scales) |scale| {
        for ([_]bool{ false, true }) |load_external_ttf| {
            ga.reset();
            try ga.setScaleFactor(scale);
            if (load_external_ttf) {
                try ga.loadTtfSlice(.regular, ttf_buf[0..ttf_len]);
                try ga.loadTtfSlice(.semibold, ttf_buf[0..ttf_len]);
            }

            for (px_sizes) |px_h| {
                for (weights) |weight| {
                    const qmark = try ga.getOrRasterizeCodepointWeighted('?', px_h, weight);

                    for (symbols, 0..) |sym, s_idx| {
                        // 1. Pre-rasterization measurement matches post-rasterization measurement, glyph metrics, and emitted advance.
                        const style: TextStyle = .{ .family = .ui_sans, .weight = weight, .px_height = px_h };
                        const pre_w = ga.measureTextStyled(sym.utf8, style);
                        const pre_step = ga.measurePairAdvanceWeighted(null, sym.cp, px_h, weight);
                        const metrics = ga.glyphMetricsWeighted(sym.cp, px_h, weight);
                        try std.testing.expectApproxEqAbs(pre_w, pre_step, 1e-4);
                        try std.testing.expectApproxEqAbs(pre_w, metrics.advance, 1e-4);

                        const entry = try ga.getOrRasterizeCodepointWeighted(sym.cp, px_h, weight);
                        try std.testing.expectApproxEqAbs(pre_w, entry.advance, 1e-4);
                        try std.testing.expectEqual(metrics.width, entry.width);
                        try std.testing.expectEqual(metrics.height, entry.height);

                        // Distinct from '?' fallback slot and from every other symbol slot.
                        try std.testing.expect(entry.atlas_x != qmark.atlas_x or entry.atlas_y != qmark.atlas_y);
                        for (symbols[0..s_idx]) |other_sym| {
                            const other_entry = try ga.getOrRasterizeCodepointWeighted(other_sym.cp, px_h, weight);
                            try std.testing.expect(entry.atlas_x != other_entry.atlas_x or entry.atlas_y != other_entry.atlas_y);
                        }

                        // 2. Verify directional shape geometry in the rasterized R8 bitmap.
                        var left_mass: u32 = 0;
                        var right_mass: u32 = 0;
                        var top_mass: u32 = 0;
                        var bottom_mass: u32 = 0;
                        var top_span_sum: u32 = 0;
                        var bottom_span_sum: u32 = 0;
                        var lit_count: u32 = 0;

                        var py: u32 = 0;
                        while (py < entry.height) : (py += 1) {
                            const row_off = @as(usize, entry.atlas_y + py) * ATLAS_W + @as(usize, entry.atlas_x);
                            var row_min_x: u32 = entry.width;
                            var row_max_x: u32 = 0;
                            var row_lit: bool = false;
                            var px: u32 = 0;
                            while (px < entry.width) : (px += 1) {
                                const cov = ga.pixels[row_off + px];
                                if (cov >= 64) {
                                    lit_count += 1;
                                    row_lit = true;
                                    if (px < row_min_x) row_min_x = px;
                                    if (px > row_max_x) row_max_x = px;
                                }
                                if (px * 2 < entry.width) left_mass += cov else if (px * 2 > entry.width) right_mass += cov;
                                if (py * 2 < entry.height) top_mass += cov else if (py * 2 > entry.height) bottom_mass += cov;
                            }
                            if (row_lit) {
                                const span = (row_max_x - row_min_x) + 1;
                                if (py * 2 < entry.height) {
                                    top_span_sum += span;
                                } else {
                                    bottom_span_sum += span;
                                }
                            }
                        }
                        try std.testing.expect(lit_count >= 8);
                        switch (sym.cp) {
                            0x2190 => try std.testing.expect(left_mass > right_mass), // ← arrowhead on left
                            0x2192 => try std.testing.expect(right_mass > left_mass), // → arrowhead on right
                            0x2191 => try std.testing.expect(top_mass > bottom_mass), // ↑ arrowhead on top
                            0x2193 => try std.testing.expect(bottom_mass > top_mass), // ↓ arrowhead on bottom
                            0x25BE => try std.testing.expect(top_span_sum > bottom_span_sum), // ▾ wide top base, narrow bottom tip
                            else => unreachable,
                        }
                    }

                    // 3. Emit composite label "← Back  ↑  → Transfer  ↓  Actions ▾" and verify emitted cursor advances match measureTextStyled.
                    const label = "← Back → Actions ▾";
                    const measured_label_w = ga.measureWidthWeighted(label, px_h, weight);
                    var insts: [32]instance.Instance = undefined;
                    var cnt: u32 = 0;
                    try ga.emitTextWeighted(&insts, &cnt, label, 10.0, 12.0, px_h, weight, theme.DARK.text_primary, null);
                    try std.testing.expectEqual(@as(u32, 14), cnt); // 17 codepoints minus 3 spaces
                    const last_inst = insts[cnt - 1];
                    const tri_entry = try ga.getOrRasterizeCodepointWeighted(0x25BE, px_h, weight);
                    try std.testing.expectApproxEqAbs(10.0 + measured_label_w - tri_entry.advance, last_inst.rect[0], 0.02);
                }
            }
        }
    }
}

test "clipped and scrolled 8 KiB mixed-width UTF-8 text culls offscreen glyphs and matches unclipped reference pixels, kerning, and caret alignment" {
    const cpu_raster = @import("cpu_raster.zig");
    const kit = @import("kit.zig");
    const gpa = std.testing.allocator;
    const ga = try gpa.create(GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    // Build an 8 KiB mixed-width UTF-8 value containing kerning pairs ("AV", "WA", "To"), narrow/wide ASCII, and multi-byte symbols ("←", "→", "▾", "—").
    const pattern = "AV←Transfer→Actions▾To/Wave—8KiB_Field_Segment ";
    var long_buf: [8192]u8 = undefined;
    var filled: usize = 0;
    while (filled < long_buf.len) {
        const take = @min(pattern.len, long_buf.len - filled);
        @memcpy(long_buf[filled .. filled + take], pattern[0..take]);
        filled += take;
    }
    // Ensure we don't slice mid-UTF-8 sequence at the tail of 8192 bytes.
    var valid_len: usize = long_buf.len;
    while (valid_len > 0 and (long_buf[valid_len - 1] & 0xC0) == 0x80) {
        valid_len -= 1;
    }
    if (valid_len > 0 and long_buf[valid_len - 1] >= 0x80) {
        valid_len -= 1;
    }
    const text = long_buf[0..valid_len];
    try std.testing.expect(text.len >= 8180);

    const px_h: u16 = 13;
    const field_x: f32 = 16.0;
    const field_y: f32 = 8.0;
    const field_w: f32 = 112.0;
    const field_h: f32 = 20.0;
    const clip_rect = [4]f32{ field_x, field_y, field_w, field_h };

    const full_w = ga.measureWidthWeighted(text, px_h, .regular);
    try std.testing.expect(full_w > 40000.0);
    const max_scroll = @max(0.0, full_w - field_w);

    // Caret alignment positions at start, middle (on a valid UTF-8 boundary), and end.
    var mid_caret: usize = text.len / 2;
    while (mid_caret < text.len and (text[mid_caret] & 0xC0) == 0x80) : (mid_caret += 1) {}
    const scroll_positions = [_]f32{
        0.0,
        std.math.clamp(ga.measureWidthWeighted(text[0..mid_caret], px_h, .regular) - field_w * 0.5, 0.0, max_scroll),
        max_scroll,
    };

    const fb_w: u32 = 160;
    const fb_h: u32 = 36;
    const clipped_pixels = try gpa.alloc(u8, fb_w * fb_h * 4);
    defer gpa.free(clipped_pixels);
    const ref_pixels = try gpa.alloc(u8, fb_w * fb_h * 4);
    defer gpa.free(ref_pixels);
    const ref_instances = try gpa.alloc(instance.Instance, 8192);
    defer gpa.free(ref_instances);

    for (scroll_positions) |scroll_x| {
        // 1. Render through a tiny 32-slot instance buffer using DrawBuilder.textBox (.scroll).
        var small_buf: [32]instance.Instance = undefined;
        var ui = kit.DrawBuilder.init(&small_buf, &theme.DARK, ga);
        try ui.textBox(field_x, field_y, field_w, field_h, text, px_h, theme.DARK.text_primary, .scroll, scroll_x);
        try std.testing.expect(ui.len > 0 and ui.len <= 28);

        // Every emitted glyph instance must intersect `clip_rect` (zero fully-offscreen glyphs).
        var partially_clipped_count: u32 = 0;
        for (ui.slice()) |inst| {
            try std.testing.expect(inst.rect[0] + inst.rect[2] > clip_rect[0]);
            try std.testing.expect(inst.rect[0] < clip_rect[0] + clip_rect[2]);
            try std.testing.expect(inst.rect[1] + inst.rect[3] > clip_rect[1]);
            try std.testing.expect(inst.rect[1] < clip_rect[1] + clip_rect[3]);
            if (inst.rect[0] < clip_rect[0] or inst.rect[0] + inst.rect[2] > clip_rect[0] + clip_rect[2]) {
                partially_clipped_count += 1;
            }
        }
        if (scroll_x > 0.0 and scroll_x < max_scroll) {
            try std.testing.expect(partially_clipped_count >= 1);
        }

        // 2. Compare against an unclipped reference emission of the entire 8 KiB string into `ref_instances`.
        var ref_count: u32 = 0;
        try ga.emitText(ref_instances, &ref_count, text, field_x - scroll_x, field_y, px_h, theme.DARK.text_primary, null);
        try std.testing.expect(ref_count > 6000);

        // Verify that every visible glyph in `ui.slice()` has the exact same x/y/w/h/UVs as its counterpart in `ref_instances`.
        for (ui.slice()) |vis_inst| {
            var matched = false;
            for (ref_instances[0..ref_count]) |ref_inst| {
                if (@abs(vis_inst.rect[0] - ref_inst.rect[0]) < 1e-4 and
                    @abs(vis_inst.rect[1] - ref_inst.rect[1]) < 1e-4 and
                    @abs(vis_inst.rect[2] - ref_inst.rect[2]) < 1e-4 and
                    @abs(vis_inst.rect[3] - ref_inst.rect[3]) < 1e-4)
                {
                    matched = true;
                    break;
                }
            }
            try std.testing.expect(matched);
        }

        // 3. Rasterize both and compare pixels inside the cropped clip rectangle [16..128) x [8..28).
        var fb_clipped = cpu_raster.Framebuffer.init(fb_w, fb_h, clipped_pixels);
        cpu_raster.rasterizeWithAtlas(&fb_clipped, ui.slice(), theme.DARK.bg, ga, null);

        var fb_ref = cpu_raster.Framebuffer.init(fb_w, fb_h, ref_pixels);
        cpu_raster.rasterizeWithAtlas(&fb_ref, ref_instances[0..ref_count], theme.DARK.bg, ga, null);

        const cx0: u32 = @intFromFloat(clip_rect[0]);
        const cy0: u32 = @intFromFloat(clip_rect[1]);
        const cx1: u32 = @intFromFloat(clip_rect[0] + clip_rect[2]);
        const cy1: u32 = @intFromFloat(clip_rect[1] + clip_rect[3]);
        var py: u32 = 0;
        while (py < fb_h) : (py += 1) {
            var px: u32 = 0;
            while (px < fb_w) : (px += 1) {
                const off = (@as(usize, py) * fb_w + px) * 4;
                const inside = (px >= cx0 and px < cx1 and py >= cy0 and py < cy1);
                if (inside) {
                    try std.testing.expectEqualSlices(u8, ref_pixels[off .. off + 4], clipped_pixels[off .. off + 4]);
                }
            }
        }
    }
}

test "GlyphAtlas: emitTextStyled and measureTextStyled have zero float drift at large x offsets" {
    const gpa = std.testing.allocator;
    const atlas = try gpa.create(GlyphAtlas);
    defer gpa.destroy(atlas);
    atlas.* = .{};
    const style = TextStyle{ .px_height = 13 };
    const sample = "AVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAV";
    const base_x: f32 = 8192.0;

    var insts_zero: [256]instance.Instance = undefined;
    var count_zero: u32 = 0;
    try atlas.emitTextStyled(&insts_zero, &count_zero, sample, 0.0, 20.0, style, null);

    var insts_off: [256]instance.Instance = undefined;
    var count_off: u32 = 0;
    try atlas.emitTextStyled(&insts_off, &count_off, sample, base_x, 20.0, style, null);

    try std.testing.expectEqual(count_zero, count_off);
    try std.testing.expect(count_zero > 0);
    const last_zero = insts_zero[count_zero - 1].rect[0];
    const last_off = insts_off[count_off - 1].rect[0];
    try std.testing.expectEqual(base_x + last_zero, last_off);
}

test "GlyphAtlas: emitTextStyled applies tracking_px matching measureTextStyled" {
    const gpa = std.testing.allocator;
    const atlas = try gpa.create(GlyphAtlas);
    defer gpa.destroy(atlas);
    atlas.reset();

    var insts: [16]instance.Instance = undefined;
    var count: u32 = 0;
    const style: TextStyle = .{
        .family = .ui_sans,
        .weight = .regular,
        .px_height = 14,
        .tracking_px = 4.0,
        .color = .{ 1.0, 1.0, 1.0, 1.0 },
    };
    try atlas.emitTextStyled(&insts, &count, "ABC", 10.0, 20.0, style, null);
    try std.testing.expectEqual(@as(u32, 3), count);

    const w_a = atlas.measureTextStyled("A", style);
    const w_ab = atlas.measureTextStyled("AB", style);
    const w_b = atlas.measureCodepointStep('A', 'B', style) - style.tracking_px;
    const w_c = atlas.measureCodepointStep('B', 'C', style) - style.tracking_px;
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), insts[0].rect[0], 0.01);
    try std.testing.expectApproxEqAbs(10.0 + w_a + style.tracking_px + (w_b - atlas.measureCodepointStep(null, 'B', style)), insts[1].rect[0], 0.01);
    try std.testing.expectApproxEqAbs(10.0 + w_ab + style.tracking_px + (w_c - atlas.measureCodepointStep(null, 'C', style)), insts[2].rect[0], 0.01);

    // Also verify tabular_mono tracking parity.
    var mono_insts: [16]instance.Instance = undefined;
    var mono_count: u32 = 0;
    const mono_style: TextStyle = .{
        .family = .tabular_mono,
        .weight = .regular,
        .px_height = 14,
        .tracking_px = 4.0,
        .color = .{ 1.0, 1.0, 1.0, 1.0 },
    };
    try atlas.emitTextStyled(&mono_insts, &mono_count, "123", 10.0, 20.0, mono_style, null);
    try std.testing.expectEqual(@as(u32, 3), mono_count);
    const cell = mono_style.tabularCellWidth();
    const dx01 = (mono_insts[1].rect[0] + mono_insts[1].rect[2] * 0.5) - (mono_insts[0].rect[0] + mono_insts[0].rect[2] * 0.5);
    const dx12 = (mono_insts[2].rect[0] + mono_insts[2].rect[2] * 0.5) - (mono_insts[1].rect[0] + mono_insts[1].rect[2] * 0.5);
    try std.testing.expectApproxEqAbs(cell + 4.0, dx01, 0.05);
    try std.testing.expectApproxEqAbs(cell + 4.0, dx12, 0.05);
}

test "GlyphAtlas.initInPlace works on a bounded 512KB stack thread" {
    const StackRunner = struct {
        fn runWorkerOnBoundedStack(comptime Worker: type, worker: *Worker, stack_size: usize) !void {
            const builtin = @import("builtin");
            if (builtin.single_threaded) return error.SkipZigTest;
            if (builtin.os.tag == .windows) {
                const Win32 = struct {
                    const HANDLE = *anyopaque;
                    const DWORD = u32;
                    const BOOL = i32;
                    const STACK_SIZE_PARAM_IS_A_RESERVATION: DWORD = 0x00010000;
                    const INFINITE: DWORD = 0xFFFFFFFF;
                    const WAIT_OBJECT_0: DWORD = 0;

                    extern "kernel32" fn CreateThread(
                        lpThreadAttributes: ?*anyopaque,
                        dwStackSize: usize,
                        lpStartAddress: *const fn (?*anyopaque) callconv(.winapi) DWORD,
                        lpParameter: ?*anyopaque,
                        dwCreationFlags: DWORD,
                        lpThreadId: ?*DWORD,
                    ) callconv(.winapi) ?HANDLE;

                    extern "kernel32" fn WaitForSingleObject(
                        hHandle: HANDLE,
                        dwMilliseconds: DWORD,
                    ) callconv(.winapi) DWORD;

                    extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) BOOL;

                    fn entry(raw: ?*anyopaque) callconv(.winapi) DWORD {
                        const ctx: *Worker = @ptrCast(@alignCast(raw.?));
                        ctx.run();
                        return 0;
                    }
                };

                const handle = Win32.CreateThread(
                    null,
                    stack_size,
                    Win32.entry,
                    @ptrCast(worker),
                    Win32.STACK_SIZE_PARAM_IS_A_RESERVATION,
                    null,
                ) orelse return error.Win32CreateThreadFailed;
                defer _ = Win32.CloseHandle(handle);

                if (Win32.WaitForSingleObject(handle, Win32.INFINITE) != Win32.WAIT_OBJECT_0) {
                    return error.Win32WaitFailed;
                }
            } else {
                const thread = try std.Thread.spawn(.{ .stack_size = stack_size }, Worker.run, .{worker});
                thread.join();
            }
        }
    };
    const stack_budget: usize = 512 * 1024;
    try std.testing.expect(@sizeOf(GlyphAtlas) > stack_budget);

    const Worker = struct {
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            self.runInner() catch |e| {
                self.err = e;
            };
        }

        fn runInner(_: *@This()) !void {
            const alloc = std.testing.allocator;
            const atlas = try alloc.create(GlyphAtlas);
            defer alloc.destroy(atlas);
            atlas.initInPlace();
            try std.testing.expectEqual(@as(u32, 0), atlas.entry_count);
            try std.testing.expectEqual(@as(f32, 1.0), atlas.scale_factor);
            const g = try atlas.getOrRasterize('A', 16);
            try std.testing.expect(g.occupied);
            try std.testing.expectEqual(@as(u32, 1), atlas.entry_count);
        }
    };

    var worker: Worker = .{};
    try StackRunner.runWorkerOnBoundedStack(Worker, &worker, stack_budget);
    if (worker.err) |e| return e;
}

test "MetricGlyphAtlas compile-time size constants and default-face parity with GlyphAtlas" {
    try std.testing.expectEqual(@sizeOf(GlyphAtlas), GLYPH_ATLAS_BYTES);
    try std.testing.expectEqual(@sizeOf(instance.Instance), INSTANCE_BYTES);
    try std.testing.expectEqual(@sizeOf(MetricGlyphAtlas), METRIC_GLYPH_ATLAS_BYTES);
    try std.testing.expectEqual(@as(usize, 128), INSTANCE_BYTES);
    try std.testing.expect(GLYPH_ATLAS_BYTES > 1024 * 1024);
    try std.testing.expect(METRIC_GLYPH_ATLAS_BYTES <= 64);

    const alloc = std.testing.allocator;
    const full = try alloc.create(GlyphAtlas);
    defer alloc.destroy(full);
    full.initInPlace();
    try full.setScaleFactor(2.0);

    var metric = MetricGlyphAtlas.init();
    try metric.setScaleFactor(2.0);
    try std.testing.expectError(error.InvalidScale, metric.setScaleFactor(0.0));
    try std.testing.expectError(error.InvalidScale, metric.setScaleFactor(-1.0));
    try std.testing.expectError(error.InvalidScale, metric.setScaleFactor(0.1));
    try std.testing.expectError(error.InvalidScale, metric.setScaleFactor(std.math.nan(f32)));
    try std.testing.expectError(error.InvalidScale, metric.setScaleFactor(std.math.inf(f32)));

    const styles = [_]TextStyle{
        .{ .family = .ui_sans, .weight = .regular, .px_height = 14, .tracking_px = 0.0, .color = theme.DARK.text_primary },
        .{ .family = .display_serif, .weight = .regular, .px_height = 20, .tracking_px = 0.5, .color = theme.DARK.text_primary },
        .{ .family = .tabular_mono, .weight = .semibold, .px_height = 13, .tracking_px = 0.25, .color = theme.DARK.text_primary },
    };
    const sample = "AVATAR 123.45 ✓ → …";
    const clip: [4]f32 = .{ 8.0, 10.0, 220.0, 32.0 };

    for (styles) |style| {
        try std.testing.expectApproxEqAbs(
            full.measureTextStyled(sample, style),
            metric.measureTextStyled(sample, style),
            1e-4,
        );

        var full_buf: [64]instance.Instance = @splat(.{});
        var full_count: u32 = 0;
        try full.emitTextStyled(&full_buf, &full_count, sample, 12.0, 14.0, style, clip);

        var metric_buf: [64]instance.Instance = @splat(.{});
        var metric_count: u32 = 0;
        try metric.emitTextStyled(&metric_buf, &metric_count, sample, 12.0, 14.0, style, clip);

        try std.testing.expectEqual(full_count, metric_count);
        for (full_buf[0..full_count], metric_buf[0..metric_count]) |fi, mi| {
            try std.testing.expectEqualSlices(f32, &fi.rect, &mi.rect);
            try std.testing.expectEqualSlices(f32, &fi.clip_rect, &mi.clip_rect);
            try std.testing.expectEqual(fi.kind, mi.kind);
            try std.testing.expectEqual(fi.flags, mi.flags);
            try std.testing.expectEqual(fi.z_order, mi.z_order);
        }
    }

    // Verify kerning_enabled = false, invalid UTF-8 bytes, and whitespace-only parity.
    full.kerning_enabled = false;
    metric.kerning_enabled = false;
    const edge_samples = [_][]const u8{ "AVATAR", "   ", "ok\xff\xfe?" };
    const base_style: TextStyle = .{ .family = .ui_sans, .weight = .regular, .px_height = 14, .color = theme.DARK.text_primary };
    for (edge_samples) |edge| {
        try std.testing.expectApproxEqAbs(
            full.measureTextStyled(edge, base_style),
            metric.measureTextStyled(edge, base_style),
            1e-4,
        );
        var fb: [32]instance.Instance = @splat(.{});
        var fc: u32 = 0;
        try full.emitTextStyled(&fb, &fc, edge, 4.0, 4.0, base_style, null);
        var mb: [32]instance.Instance = @splat(.{});
        var mc: u32 = 0;
        try metric.emitTextStyled(&mb, &mc, edge, 4.0, 4.0, base_style, null);
        try std.testing.expectEqual(fc, mc);
    }

    // Verify overflow accounting matches GlyphAtlas.emitTextCountingDropped.
    var tiny: [2]instance.Instance = @splat(.{});
    var tiny_count: u32 = 0;
    var dropped: u32 = 0;
    try std.testing.expectError(
        error.InstanceBufferFull,
        metric.emitTextCountingDropped(&tiny, &tiny_count, "A B CDEF", 0.0, 0.0, 14, theme.DARK.text_primary, null, &dropped),
    );
    try std.testing.expectEqual(@as(u32, 2), tiny_count);
    try std.testing.expectEqual(@as(u32, 4), dropped);
}

test "MetricGlyphAtlas runs completely on a 512 KB stack thread with zero heap allocations" {
    const stack_budget: usize = 512 * 1024;
    const Worker = struct {
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            self.runInner() catch |e| {
                self.err = e;
            };
        }

        fn runInner(_: *@This()) !void {
            var metric = MetricGlyphAtlas.init();
            var buf: [128]instance.Instance = @splat(.{});
            var count: u32 = 0;
            try metric.emitText(&buf, &count, "Compact Stack-Safe Metrics ✓", 16.0, 20.0, 14, theme.DARK.text_primary, null);
            try std.testing.expect(count > 20);
        }
    };

    var worker: Worker = .{};
    if (@import("builtin").single_threaded) {
        worker.run();
    } else {
        const thread = try std.Thread.spawn(.{ .stack_size = stack_budget }, Worker.run, .{&worker});
        thread.join();
    }
    if (worker.err) |e| return e;
}

test "MetricGlyphAtlas and GlyphAtlas clamp out-of-range font heights and match 1e-4 DPI scale tolerance" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(GlyphAtlas);
    defer gpa.destroy(ga);
    ga.initInPlace();

    var ma = MetricGlyphAtlas.init();

    // Out-of-range font heights (0, 2, 2000) clamp safely to [MIN_FONT_PX_HEIGHT, MAX_FONT_PX_HEIGHT].
    for ([_]u16{ 0, 2, 2000 }) |bad_px| {
        const expected_px = clampFontPxHeight(bad_px);
        const m_bad = ma.glyphMetricsWeighted('A', bad_px, .regular);
        const m_exp = ma.glyphMetricsWeighted('A', expected_px, .regular);
        try std.testing.expectEqual(m_exp.width, m_bad.width);
        try std.testing.expectEqual(m_exp.height, m_bad.height);
        try std.testing.expectApproxEqAbs(m_exp.advance, m_bad.advance, 1e-4);

        var full_buf: [16]instance.Instance = @splat(.{});
        var metric_buf: [16]instance.Instance = @splat(.{});
        var full_n: u32 = 0;
        var metric_n: u32 = 0;
        const st: TextStyle = .{ .px_height = bad_px, .color = .{ 1, 1, 1, 1 } };
        try ga.emitTextStyled(&full_buf, &full_n, "Hi", 4.0, 6.0, st, null);
        try ma.emitTextStyled(&metric_buf, &metric_n, "Hi", 4.0, 6.0, st, null);
        try std.testing.expectEqual(full_n, metric_n);
        try std.testing.expect(metric_n == 2);
        for (full_buf[0..full_n], metric_buf[0..metric_n]) |fi, mi| {
            try std.testing.expectEqualSlices(f32, &fi.rect, &mi.rect);
        }
        const exp_st: TextStyle = .{ .px_height = expected_px, .color = .{ 1, 1, 1, 1 } };
        const ga_w_bad = ga.measureTextStyled("Hi", st);
        const ga_w_exp = ga.measureTextStyled("Hi", exp_st);
        const ma_w_bad = ma.measureTextStyled("Hi", st);
        try std.testing.expectApproxEqAbs(ga_w_exp, ga_w_bad, 1e-4);
        try std.testing.expectApproxEqAbs(ga_w_exp, ma_w_bad, 1e-4);
    }

    const r8_px: [16]u8 = @splat(255);
    try std.testing.expectError(
        error.InvalidGlyphParams,
        ga.uploadGlyphR8('A', MAX_FONT_PX_HEIGHT + 1, .regular, 4, 4, 4.0, &r8_px, 4),
    );

    // Small DPI scale delta (< 1e-4) must be ignored identically by both backends.
    try ga.setScaleFactor(1.12495);
    try ma.setScaleFactor(1.12495);
    try ga.setScaleFactor(1.125);
    try ma.setScaleFactor(1.125);
    try std.testing.expectEqual(ga.scale_factor, ma.scale_factor);
    try std.testing.expectEqual(ga.physicalPxHeight(12), ma.physicalPxHeight(12));

    var full_clip_buf: [8]instance.Instance = @splat(.{});
    var metric_clip_buf: [8]instance.Instance = @splat(.{});
    var full_clip_n: u32 = 0;
    var metric_clip_n: u32 = 0;
    const clip_1px: [4]f32 = .{ 0.0, 12.0, 100.0, 1.0 };
    try ga.emitText(&full_clip_buf, &full_clip_n, "A", 0.0, 0.0, 12, .{ 1, 1, 1, 1 }, clip_1px);
    try ma.emitText(&metric_clip_buf, &metric_clip_n, "A", 0.0, 0.0, 12, .{ 1, 1, 1, 1 }, clip_1px);
    try std.testing.expectEqual(full_clip_n, metric_clip_n);
}

test "prewarm preserves cold text metrics and coverage across repeated draws" {
    const ga = try std.testing.allocator.create(GlyphAtlas);
    defer std.testing.allocator.destroy(ga);
    ga.initInPlace();
    const heights = [_]u16{ 11, 12, 13 };
    const label = "AV Wi · — …";
    var extras = [_]u21{ '·', '—', '…', 'A', '…' };
    var rng = std.Random.DefaultPrng.init(0x51ef);
    const request: GlyphAtlas.Prewarm = .{ .printable_ascii = true, .codepoints = &extras };
    var widths: [3]f32 = undefined;
    var coverage: [3]u64 = undefined;
    for (0..3) |pass| {
        if (pass == 1) ga.clearShelf();
        const generation = ga.generation;
        const page = std.hash.Wyhash.hash(0, &ga.pixels);
        for (heights, 0..) |px, i| {
            const style: TextStyle = .{ .px_height = px };
            if (pass == 0) {
                widths[i] = ga.measureTextStyled(label, style);
            } else {
                if (pass == 2) rng.random().shuffleWithIndex(u21, &extras, u32);
                try std.testing.expectEqual(@as(u32, if (pass == 1) 98 else 0), try ga.prewarm(style, request));
            }
            const before = ga.entry_count;
            const gen = ga.generation;
            var buf: [16]instance.Instance = undefined;
            var n: u32 = 0;
            try ga.emitText(&buf, &n, label, 0, 0, px, theme.DARK.text_primary, null);
            try std.testing.expectEqual(7, n);
            try std.testing.expectEqual(@as(u32, if (pass == 0) 7 else 0), ga.entry_count - before);
            if (pass != 0) try std.testing.expectEqual(gen, ga.generation);
            try std.testing.expectEqual(widths[i], ga.measureTextStyled(label, style));
            var hash = std.hash.Wyhash.init(0);
            for (buf[0..n]) |glyph| {
                hash.update(std.mem.asBytes(&glyph.rect));
                const x: usize = @intFromFloat(glyph.radii[0]);
                const end: usize = @intFromFloat(glyph.radii[2]);
                const top: usize = @intFromFloat(glyph.radii[1]);
                const bottom: usize = @intFromFloat(glyph.radii[3]);
                for (top..bottom) |y| hash.update(ga.pixels[y * ATLAS_W + x .. y * ATLAS_W + end]);
            }
            if (pass == 0) coverage[i] = hash.final() else try std.testing.expectEqual(coverage[i], hash.final());
        }
        if (pass == 2) {
            try std.testing.expectEqual(generation, ga.generation);
            try std.testing.expectEqual(page, std.hash.Wyhash.hash(0, &ga.pixels));
        }
    }
}

test "prewarm rejects batches atomically and reuses repeated fallback keys" {
    const ga = try std.testing.allocator.create(GlyphAtlas);
    defer std.testing.allocator.destroy(ga);
    ga.initInPlace();
    const style: TextStyle = .{ .weight = .bold, .px_height = 12 };
    try std.testing.expectEqual(2, try ga.prewarm(style, .{ .codepoints = &.{ 'A', 'A', '🙂', '界' } }));
    const request: GlyphAtlas.Prewarm = .{ .codepoints = &.{ 'W', 'i' } };
    const initial = std.hash.Wyhash.hash(0, std.mem.asBytes(ga));
    try std.testing.expectError(error.InvalidCodepoint, ga.prewarm(style, .{ .codepoints = &.{ 'W', 0xd800 } }));
    try std.testing.expectError(error.RequestTooLarge, ga.prewarm(style, .{ .codepoints = &(@as([MAX_GLYPHS + 1]u21, @splat('i'))) }));
    try std.testing.expectEqual(initial, std.hash.Wyhash.hash(0, std.mem.asBytes(ga)));
    ga.entry_count = MAX_GLYPHS - 1;
    const full = std.hash.Wyhash.hash(0, std.mem.asBytes(ga));
    try std.testing.expectError(error.AtlasEntriesFull, ga.prewarm(style, request));
    try std.testing.expectEqual(full, std.hash.Wyhash.hash(0, std.mem.asBytes(ga)));
    ga.clearShelf();
    ga.shelf_y = ATLAS_H - ATLAS_PADDING - 12;
    ga.shelf_x = ATLAS_W - ATLAS_PADDING - ga.glyphMetricsWeighted('W', 12, .bold).width;
    const last = std.hash.Wyhash.hash(0, std.mem.asBytes(ga));
    try std.testing.expectError(error.AtlasPixelsFull, ga.prewarm(style, request));
    try std.testing.expectEqual(last, std.hash.Wyhash.hash(0, std.mem.asBytes(ga)));
}

test "unsupported scalars resolve to a cached fallback without spending a slot" {
    const ga = try std.testing.allocator.create(GlyphAtlas);
    defer std.testing.allocator.destroy(ga);
    ga.initInPlace();
    const style: TextStyle = .{ .weight = .semibold, .px_height = 14 };
    ga.entry_count = MAX_GLYPHS - 1;
    try std.testing.expectEqual(1, try ga.prewarm(style, .{ .codepoints = &.{'🙂'} }));
    try std.testing.expectEqual(MAX_GLYPHS, ga.entry_count);
    const q = &ga.entries[MAX_GLYPHS - 1];
    try std.testing.expectEqual(@as(u21, '?'), q.key.codepoint);
    const full = std.hash.Wyhash.hash(0, std.mem.asBytes(ga));
    try std.testing.expectEqual(0, try ga.prewarm(style, .{ .codepoints = &.{ '界', '🙂' } }));
    for ([_]u21{ '🙂', '界', '?' }) |cp| try std.testing.expectEqual(q, try ga.getOrRasterizeFace(cp, 14, .semibold, null));
    var buf: [4]instance.Instance = undefined;
    var n: u32 = 0;
    try ga.emitTextStyled(&buf, &n, "🙂界", 0, 0, style, null);
    try std.testing.expectEqual(2, n);
    try std.testing.expectEqual(full, std.hash.Wyhash.hash(0, std.mem.asBytes(ga)));
    try std.testing.expectError(error.AtlasEntriesFull, ga.getOrRasterizeFace('A', 14, .semibold, null));
    try std.testing.expectError(error.AtlasEntriesFull, ga.getOrRasterizeFace('🙂', 14, .regular, null));
    try std.testing.expectError(error.AtlasEntriesFull, ga.prewarm(style, .{ .codepoints = &.{'A'} }));
    try std.testing.expectEqual(full, std.hash.Wyhash.hash(0, std.mem.asBytes(ga)));
}
