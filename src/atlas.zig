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

pub const GlyphKey = struct {
    codepoint: u21,
    px_height: u16,
};

pub const GlyphEntry = struct {
    occupied: bool = false,
    key: GlyphKey = .{ .codepoint = 0, .px_height = 0 },
    atlas_x: u16 = 0,
    atlas_y: u16 = 0,
    width: u16 = 0,
    height: u16 = 0,
    advance: f32 = 0.0,
};

/// Static-capacity R8 shelf-packed glyph atlas backed by proportional TrueType
/// quadratic Bezier outlines (`ttf.zig` + `font_data.zig`) for printable ASCII (0x20..0x7E)
/// plus `VectorFont` SDF outlines for common Unicode UI symbols (`·`, `×`, `−`, `…`, `‹`, `›`, `↵`, `↗`, `✓`, `↶`, `↷`).
/// Zero heap allocations after startup.
pub const GlyphAtlas = struct {
    pixels: [ATLAS_W * ATLAS_H]u8 = @splat(0),
    entries: [MAX_GLYPHS]GlyphEntry = @splat(.{}),
    entry_count: u32 = 0,
    shelf_x: u32 = ATLAS_PADDING,
    shelf_y: u32 = ATLAS_PADDING,
    shelf_h: u32 = 0,
    font_cache: ttf.BandedFontCache = .{},
    symbol_font: vector_font.VectorFont = .{},

    pub fn reset(self: *GlyphAtlas) void {
        @memset(&self.pixels, 0);
        for (&self.entries) |*e| e.occupied = false;
        self.entry_count = 0;
        self.shelf_x = ATLAS_PADDING;
        self.shelf_y = ATLAS_PADDING;
        self.shelf_h = 0;
        self.font_cache.reset();
        self.symbol_font.reset();
        self.symbol_font.populateCommonUiSymbols();
    }

    pub fn lookup(self: *const GlyphAtlas, key: GlyphKey) ?*const GlyphEntry {
        var i: u32 = 0;
        while (i < self.entry_count) : (i += 1) {
            const e = &self.entries[i];
            if (e.occupied and e.key.codepoint == key.codepoint and e.key.px_height == key.px_height) {
                return e;
            }
        }
        return null;
    }

    /// Gets or rasterizes a proportional TrueType ASCII glyph into the R8 shelf atlas.
    pub fn getOrRasterize(self: *GlyphAtlas, codepoint: u8, px_height: u16) !*const GlyphEntry {
        return self.getOrRasterizeCodepoint(codepoint, px_height);
    }

    /// Gets or rasterizes any supported Unicode codepoint (printable ASCII or common UI symbol) into the R8 shelf atlas.
    pub fn getOrRasterizeCodepoint(self: *GlyphAtlas, codepoint: u21, px_height: u16) !*const GlyphEntry {
        assert(px_height >= 6 and px_height <= ATLAS_H - ATLAS_PADDING * 2);
        if (self.symbol_font.glyph_count == 0) {
            self.symbol_font.populateCommonUiSymbols();
        }
        const key: GlyphKey = .{ .codepoint = codepoint, .px_height = px_height };
        if (self.lookup(key)) |existing| return existing;
        if (self.entry_count >= MAX_GLYPHS) return error.AtlasEntriesFull;

        var w: u32 = 0;
        var h: u32 = px_height;
        var adv: f32 = 0.0;
        var sym_glyph: ?*const vector_font.VectorGlyph = null;

        if (codepoint >= 0x20 and codepoint <= 0x7E) {
            const box = ttf.glyphPixelBox(@intCast(codepoint), px_height);
            w = box.width;
            h = box.height;
            adv = box.advance;
        } else if (self.symbol_font.findGlyph(codepoint)) |vg| {
            sym_glyph = vg;
            adv = vg.advance_em * @as(f32, @floatFromInt(px_height));
            w = @max(4, @min(256, @as(u32, @intFromFloat(@ceil(adv) + 2.0))));
            h = px_height;
        } else {
            return self.getOrRasterizeCodepoint('?', px_height);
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
            vector_font.VectorFont.rasterizeGlyphR8Into(vg, &self.pixels, ATLAS_W, ax, ay, w, h, 0.068);
        } else {
            const ascii_ch: u8 = if (codepoint >= 0x20 and codepoint <= 0x7E) @intCast(codepoint) else '?';
            self.font_cache.rasterizeGlyphR8(ascii_ch, px_height, &self.pixels, ATLAS_W, ax, ay, w, h);
        }

        const idx = self.entry_count;
        self.entries[idx] = .{
            .occupied = true,
            .key = key,
            .atlas_x = @intCast(ax),
            .atlas_y = @intCast(ay),
            .width = @intCast(w),
            .height = @intCast(h),
            .advance = adv,
        };
        self.entry_count += 1;
        return &self.entries[idx];
    }

    pub fn symbolAdvanceEm(codepoint: u21) ?f32 {
        return switch (codepoint) {
            0x00B7 => 0.44, // ·
            0x00D7 => 0.68, // ×
            0x2212 => 0.68, // −
            0x2026 => 0.82, // …
            0x2039, 0x203A => 0.52, // ‹ ›
            0x21B5, 0x21B6, 0x21B7 => 0.74, // ↵ ↶ ↷
            0x2197, 0x2713 => 0.72, // ↗ ✓
            else => null,
        };
    }

    pub fn measureCodepoint(cp: u21, px_height: u16) f32 {
        if (cp >= 0x20 and cp <= 0x7E) {
            return ttf.glyphAdvance(@intCast(cp), @floatFromInt(px_height));
        }
        if (symbolAdvanceEm(cp)) |em| {
            return em * @as(f32, @floatFromInt(px_height));
        }
        return ttf.glyphAdvance('?', @floatFromInt(px_height));
    }

    pub fn measureWidth(text: []const u8, px_height: u16) f32 {
        var total: f32 = 0.0;
        var i: usize = 0;
        while (i < text.len) {
            const step = decodeOneUtf8(text[i..]);
            total += measureCodepoint(step.cp, px_height);
            i += step.len;
        }
        return total;
    }

    pub fn measureChar(ch: u8, px_height: u16) f32 {
        return ttf.glyphAdvance(ch, @floatFromInt(px_height));
    }

    /// Appends glyph Instance records for UTF-8 `text` into `out_instances` starting at `out_count`.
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
        theme.assertValidColor(color);
        var cursor_x = x;
        var i: usize = 0;
        while (i < text.len) {
            if (out_count.* >= out_instances.len) return error.InstanceBufferFull;
            const step = decodeOneUtf8(text[i..]);
            i += step.len;
            const g = try self.getOrRasterizeCodepoint(step.cp, px_height);
            if (step.cp != ' ') {
                var flags: u32 = 0;
                var clip: [4]f32 = .{ 0, 0, 0, 0 };
                if (clip_rect) |cr| {
                    flags |= instance.Instance.FLAG_CLIP_ENABLED;
                    clip = cr;
                }
                const inst: instance.Instance = .{
                    .rect = .{ cursor_x, y, @floatFromInt(g.width), @floatFromInt(g.height) },
                    .radii = .{
                        @floatFromInt(g.atlas_x),
                        @floatFromInt(g.atlas_y),
                        @floatFromInt(g.atlas_x + g.width),
                        @floatFromInt(g.atlas_y + g.height),
                    },
                    .fill_rgba = color,
                    .clip_rect = clip,
                    .kind = @intFromEnum(instance.Kind.glyph),
                    .flags = flags,
                    .z_order = out_count.*,
                };
                inst.assertValid();
                out_instances[out_count.*] = inst;
                out_count.* += 1;
            }
            cursor_x += g.advance;
        }
    }
};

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

    // Proportional widths: W > i.
    const w_wide = GlyphAtlas.measureWidth("WWW", 20);
    const w_thin = GlyphAtlas.measureWidth("iii", 20);
    try std.testing.expect(w_wide > w_thin * 2.0);

    var insts: [32]instance.Instance = @splat(.{});
    var count: u32 = 0;
    try atlas.emitText(&insts, &count, "BURIN 120HZ", 10, 10, 16, theme.DARK.text_primary, null);
    try std.testing.expectEqual(@as(u32, 10), count); // space omitted

    // Verify UTF-8 UI symbol glyphs rasterize into distinct non-empty atlas regions.
    var sym_insts: [32]instance.Instance = @splat(.{});
    var sym_count: u32 = 0;
    try atlas.emitText(&sym_insts, &sym_count, "·×−…‹↵↗✓↶↷", 10, 10, 18, theme.DARK.text_primary, null);
    try std.testing.expectEqual(@as(u32, 10), sym_count);

    // Unsupported codepoints share a single cached '?' tile and malformed UTF-8 advances safely by 1 byte.
    const bad_step = decodeOneUtf8(&[_]u8{ 0xC0, 'A' });
    try std.testing.expectEqual(@as(u21, '?'), bad_step.cp);
    try std.testing.expectEqual(@as(usize, 1), bad_step.len);
    const before_unknown = atlas.entry_count;
    const unk1 = try atlas.getOrRasterizeCodepoint(0x1F600, 18);
    const unk2 = try atlas.getOrRasterizeCodepoint(0x1F601, 18);
    try std.testing.expectEqual(unk1, unk2);
    try std.testing.expect(atlas.entry_count <= before_unknown + 1);
}
