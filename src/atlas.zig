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

pub var last_active_atlas: ?*const GlyphAtlas = null;

pub const FontWeight = ttf.FontWeight;

/// Semantic font families for editorial headers, body UI sans, and fixed-width tabular data/code.
pub const FontFamily = enum(u8) {
    ui_sans = 0,
    display_serif = 1,
    tabular_mono = 2,
};

/// Complete typographic style descriptor covering font family, weight, pixel size,
/// letter-spacing (`tracking_px`), line-height multiplier, and foreground RGBA color.
pub const TextStyle = struct {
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
    codepoint: u21,
    /// Logical CSS pixel height used as the lookup key (physical rasterized texel dimensions live on `GlyphEntry`).
    px_height: u16,
    weight: ttf.FontWeight = .regular,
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
        last_active_atlas = self;
        @memset(&self.pixels, 0);
        for (&self.entries) |*e| e.occupied = false;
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
                e.key.weight == key.weight)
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
        last_active_atlas = self;
        if (logical_px_height < 6 or width == 0 or height == 0 or width > 256 or height > 256) {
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
                e.key.weight == key.weight)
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
        assert(logical_px_height >= 6 and logical_px_height <= ATLAS_H - ATLAS_PADDING * 2);
        if (self.symbol_font.glyph_count == 0) {
            self.symbol_font.populateCommonUiSymbols();
        }
        const phys_px = self.physicalPxHeight(logical_px_height);
        const key: GlyphKey = .{ .codepoint = codepoint, .px_height = logical_px_height, .weight = weight };
        if (self.lookup(key)) |existing| return existing;
        if (self.entry_count >= MAX_GLYPHS) return error.AtlasEntriesFull;

        const face_opt = self.facePtr(weight);

        var w: u32 = 0;
        var h: u32 = phys_px;
        var logical_adv: f32 = 0.0;
        var sym_glyph: ?*const vector_font.VectorGlyph = null;

        if (ttf.glyphPixelBoxForFaceCodepoint(face_opt, codepoint, phys_px)) |box| {
            w = box.width;
            h = box.height;
            logical_adv = ttf.glyphAdvanceForFaceCodepoint(face_opt, codepoint, @floatFromInt(logical_px_height)) orelse (box.advance / self.scale_factor);
        } else if (self.symbol_font.findGlyph(codepoint)) |vg| {
            sym_glyph = vg;
            const phys_adv = vg.advance_em * @as(f32, @floatFromInt(phys_px));
            logical_adv = vg.advance_em * @as(f32, @floatFromInt(logical_px_height));
            w = @max(4, @min(256, @as(u32, @intFromFloat(@ceil(phys_adv) + 2.0))));
            h = phys_px;
        } else {
            return self.getOrRasterizeCodepointWeighted('?', logical_px_height, weight);
        }

        // Shelf pack.
        if (self.shelf_x + w + ATLAS_PADDING > ATLAS_W) {
            self.shelf_x = ATLAS_PADDING;
            self.shelf_y += self.shelf_h + ATLAS_PADDING;
            self.shelf_h = 0;
        }
        if (self.shelf_y + h + ATLAS_PADDING > ATLAS_H) {
            return error.AtlasPixelsFull;
        }

        const ax = self.shelf_x;
        const ay = self.shelf_y;
        self.shelf_x += w + ATLAS_PADDING;
        if (h > self.shelf_h) self.shelf_h = h;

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
            0x21B5, 0x21B6, 0x21B7 => 0.74, // ↵ ↶ ↷
            0x2197, 0x2713 => 0.72, // ↗ ✓
            else => null,
        };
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
        const eff_weight = effectiveWeight(style);
        const face_opt = self.facePtr(eff_weight);
        const family_scale: f32 = if (style.family == .display_serif) 1.04 else 1.0;
        var delta: f32 = 0.0;
        if (prev_cp != null) {
            delta += style.tracking_px;
            if (style.family != .tabular_mono and self.kerning_enabled) {
                if (ttf.normalizeKernAscii(prev_cp.?)) |l_ch| {
                    if (ttf.normalizeKernAscii(cp)) |r_ch| {
                        delta += ttf.kernAdvanceForFace(face_opt, l_ch, r_ch, @floatFromInt(style.px_height)) * family_scale;
                    }
                }
            }
        }
        if (style.family == .tabular_mono) {
            return delta + style.tabularCellWidth();
        }
        const lookup_key: GlyphKey = .{
            .codepoint = cp,
            .px_height = style.px_height,
            .weight = eff_weight,
        };
        if (self.lookup(lookup_key)) |entry| {
            return delta + entry.advance * family_scale;
        }
        const logical_adv: f32 = if (ttf.glyphAdvanceForFaceCodepoint(face_opt, cp, @floatFromInt(style.px_height))) |adv|
            adv
        else if (symbolAdvanceEm(cp)) |em|
            em * @as(f32, @floatFromInt(style.px_height))
        else
            ttf.glyphAdvanceForFace(face_opt, '?', @floatFromInt(style.px_height));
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
        last_active_atlas = self;
        theme.assertValidColor(style.color);
        const eff_weight = effectiveWeight(style);
        const face_opt = self.facePtr(eff_weight);
        const inv_scale = 1.0 / self.scale_factor;
        const mono_adv = style.tabularCellWidth();
        const family_scale: f32 = if (style.family == .display_serif) 1.04 else 1.0;

        var cursor_x = x;
        var prev_cp: ?u21 = null;
        var i: usize = 0;
        while (i < text.len) {
            if (out_count.* >= out_instances.len) return error.InstanceBufferFull;
            const step = decodeOneUtf8(text[i..]);
            i += step.len;
            if (style.family != .tabular_mono and self.kerning_enabled) {
                if (prev_cp) |p| {
                    if (ttf.normalizeKernAscii(p)) |l_ch| {
                        if (ttf.normalizeKernAscii(step.cp)) |r_ch| {
                            cursor_x += ttf.kernAdvanceForFace(face_opt, l_ch, r_ch, @floatFromInt(style.px_height)) * family_scale;
                        }
                    }
                }
            }
            const g = try self.getOrRasterizeCodepointWeighted(step.cp, style.px_height, eff_weight);
            const raw_quad_w = @as(f32, @floatFromInt(g.width)) * inv_scale;
            const quad_w = if (style.family == .tabular_mono and raw_quad_w > mono_adv) mono_adv else raw_quad_w;
            const quad_h = @as(f32, @floatFromInt(g.height)) * inv_scale;
            const x_offset: f32 = if (style.family == .tabular_mono and mono_adv > quad_w)
                (mono_adv - quad_w) * 0.5
            else
                0.0;
            if (step.cp != ' ') {
                var flags: u32 = 0;
                var clip: [4]f32 = .{ 0, 0, 0, 0 };
                if (clip_rect) |cr| {
                    flags |= instance.Instance.FLAG_CLIP_ENABLED;
                    clip = cr;
                }
                const inst: instance.Instance = .{
                    .rect = .{
                        cursor_x + x_offset,
                        y,
                        quad_w,
                        quad_h,
                    },
                    .radii = .{
                        @floatFromInt(g.atlas_x),
                        @floatFromInt(g.atlas_y),
                        @floatFromInt(g.atlas_x + g.width),
                        @floatFromInt(g.atlas_y + g.height),
                    },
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
            if (style.family == .tabular_mono) {
                cursor_x += mono_adv + style.tracking_px;
            } else {
                cursor_x += g.advance * family_scale + style.tracking_px;
            }
            prev_cp = step.cp;
        }
    }
};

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
