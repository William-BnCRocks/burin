//! Band-indexed TrueType quadratic Bezier text engine.
//! Evaluates exact quadratic curve roots per horizontal/vertical spatial band
//! with analytical pixel coverage, small-size stem darkening, kerning,
//! zero-I/O caller-supplied `.ttf` slice parsing, zero recursion, and zero heap allocations.

const std = @import("std");
const assert = std.debug.assert;
const font_data = @import("font_data.zig");
const theme = @import("theme.zig");

pub const NUM_BANDS: usize = 8;
pub const MAX_CURVES_PER_BAND: usize = 128;
pub const MAX_GLYPH_CURVES: usize = 128;

pub const MAX_FACE_CURVES: usize = 4096;
pub const MAX_FACE_KERN_PAIRS: usize = 512;
pub const MAX_SIMPLE_POINTS: usize = 256;
pub const MAX_SIMPLE_CONTOURS: usize = 32;
pub const MAX_COMPOUND_COMPONENTS: usize = 8;

/// Common typographic punctuation and UI symbol codepoints indexed by `TtfFace` in addition to ASCII 0x20..0x7E:
/// `–` (U+2013), `—` (U+2014), `‘` (U+2018), `’` (U+2019), `“` (U+201C), `”` (U+201D), `…` (U+2026),
/// `←` (U+2190), `↑` (U+2191), `→` (U+2192), `↓` (U+2193), `▾` (U+25BE).
pub const EXTRA_PUNCT_CPS = [_]u21{
    0x2013, // – en dash
    0x2014, // — em dash
    0x2018, // ‘ left single quote
    0x2019, // ’ right single quote / apostrophe
    0x201C, // “ left double quote
    0x201D, // ” right double quote
    0x2026, // … horizontal ellipsis
    0x2190, // ← leftwards arrow
    0x2191, // ↑ upwards arrow
    0x2192, // → rightwards arrow
    0x2193, // ↓ downwards arrow
    0x25BE, // ▾ black down-pointing small triangle
};
pub const FACE_GLYPH_COUNT: usize = font_data.GLYPH_COUNT + EXTRA_PUNCT_CPS.len;

/// Maps an ASCII or supported typographic punctuation codepoint to its `TtfFace` glyph index (`0..FACE_GLYPH_COUNT`).
pub fn codepointToFaceIndex(cp: u21) ?usize {
    if (cp >= font_data.FIRST_CODEPOINT and cp <= font_data.LAST_CODEPOINT) {
        return @intCast(cp - font_data.FIRST_CODEPOINT);
    }
    inline for (EXTRA_PUNCT_CPS, 0..) |pcp, idx| {
        if (cp == pcp) return font_data.GLYPH_COUNT + idx;
    }
    return null;
}

/// Maps a kerning codepoint (folding typographic quotes/dashes to their ASCII equivalents) for 16-bit pair keys.
pub fn normalizeKernAscii(cp: u21) ?u8 {
    if (cp >= font_data.FIRST_CODEPOINT and cp <= font_data.LAST_CODEPOINT) return @intCast(cp);
    return switch (cp) {
        0x2013, 0x2014 => '-',
        0x2018, 0x2019 => '\'',
        0x201C, 0x201D => '"',
        0x2026 => '.',
        else => null,
    };
}

/// Standard desktop UI font weight slots.
pub const FontWeight = enum(u8) {
    regular = 0,
    medium = 1,
    semibold = 2,
    bold = 3,

    /// Synthetic stem bias in pixel fractions when no dedicated `.ttf` file is loaded for this weight.
    /// Keeps Regular/Medium/SemiBold/Bold visually distinct out of the box.
    pub fn fallbackStemBiasPx(self: FontWeight) f32 {
        return switch (self) {
            .regular => -0.05,
            .medium => 0.02,
            .semibold => 0.08,
            .bold => 0.15,
        };
    }
};

pub const WEIGHT_COUNT: usize = 4;

pub const KernPair = struct {
    /// Packed `(left_ascii << 8) | right_ascii` for O(log N) binary search.
    key: u16 = 0,
    /// Kerning adjustment in font em units (negative tightens pair).
    value_em: i16 = 0,
};

inline fn packKernKey(left: u8, right: u8) u16 {
    return (@as(u16, left) << 8) | @as(u16, right);
}

/// Curated ASCII kerning pairs (in 2048-UPEM units) for the bundled fallback typeface.
/// Sorted strictly ascending by `key` for binary search.
pub const BUILTIN_KERN_PAIRS = [_]KernPair{
    .{ .key = packKernKey('A', 'T'), .value_em = -110 },
    .{ .key = packKernKey('A', 'V'), .value_em = -140 },
    .{ .key = packKernKey('A', 'W'), .value_em = -115 },
    .{ .key = packKernKey('A', 'Y'), .value_em = -135 },
    .{ .key = packKernKey('F', ','), .value_em = -150 },
    .{ .key = packKernKey('F', '.'), .value_em = -150 },
    .{ .key = packKernKey('F', 'A'), .value_em = -125 },
    .{ .key = packKernKey('L', 'T'), .value_em = -115 },
    .{ .key = packKernKey('L', 'V'), .value_em = -135 },
    .{ .key = packKernKey('L', 'W'), .value_em = -115 },
    .{ .key = packKernKey('L', 'Y'), .value_em = -140 },
    .{ .key = packKernKey('P', ','), .value_em = -165 },
    .{ .key = packKernKey('P', '.'), .value_em = -165 },
    .{ .key = packKernKey('P', 'A'), .value_em = -120 },
    .{ .key = packKernKey('T', ','), .value_em = -140 },
    .{ .key = packKernKey('T', '.'), .value_em = -140 },
    .{ .key = packKernKey('T', 'A'), .value_em = -110 },
    .{ .key = packKernKey('T', 'a'), .value_em = -95 },
    .{ .key = packKernKey('T', 'e'), .value_em = -105 },
    .{ .key = packKernKey('T', 'o'), .value_em = -105 },
    .{ .key = packKernKey('T', 'r'), .value_em = -85 },
    .{ .key = packKernKey('T', 'u'), .value_em = -85 },
    .{ .key = packKernKey('T', 'y'), .value_em = -85 },
    .{ .key = packKernKey('V', ','), .value_em = -150 },
    .{ .key = packKernKey('V', '.'), .value_em = -150 },
    .{ .key = packKernKey('V', 'A'), .value_em = -140 },
    .{ .key = packKernKey('V', 'a'), .value_em = -105 },
    .{ .key = packKernKey('V', 'e'), .value_em = -110 },
    .{ .key = packKernKey('V', 'o'), .value_em = -110 },
    .{ .key = packKernKey('W', ','), .value_em = -120 },
    .{ .key = packKernKey('W', '.'), .value_em = -120 },
    .{ .key = packKernKey('W', 'A'), .value_em = -115 },
    .{ .key = packKernKey('W', 'a'), .value_em = -85 },
    .{ .key = packKernKey('W', 'e'), .value_em = -90 },
    .{ .key = packKernKey('W', 'o'), .value_em = -90 },
    .{ .key = packKernKey('Y', ','), .value_em = -155 },
    .{ .key = packKernKey('Y', '.'), .value_em = -155 },
    .{ .key = packKernKey('Y', 'A'), .value_em = -135 },
    .{ .key = packKernKey('Y', 'a'), .value_em = -115 },
    .{ .key = packKernKey('Y', 'e'), .value_em = -120 },
    .{ .key = packKernKey('Y', 'o'), .value_em = -120 },
    .{ .key = packKernKey('f', '.'), .value_em = -45 },
    .{ .key = packKernKey('r', ','), .value_em = -85 },
    .{ .key = packKernKey('r', '.'), .value_em = -85 },
    .{ .key = packKernKey('v', '.'), .value_em = -85 },
    .{ .key = packKernKey('w', '.'), .value_em = -75 },
    .{ .key = packKernKey('y', '.'), .value_em = -85 },
};

pub const TtfLoadError = error{
    InvalidHeader,
    MissingRequiredTable,
    UnsupportedFormat,
    InvalidTableBounds,
    InvalidMetrics,
    CurveBufferFull,
};

/// Static-capacity TrueType face populated from a caller-supplied `.ttf` binary slice.
/// Zero heap allocations and zero filesystem I/O: all extracted printable-ASCII outlines
/// and kerning pairs live inside fixed-size arrays so the caller may free the input slice
/// immediately after `loadFromSlice` returns.
pub const TtfFace = struct {
    loaded: bool = false,
    revision: u64 = 0,
    units_per_em: i16 = font_data.UNITS_PER_EM,
    ascender: i16 = font_data.ASCENDER,
    descender: i16 = font_data.DESCENDER,
    line_gap: i16 = font_data.LINE_GAP,
    glyphs: [FACE_GLYPH_COUNT]font_data.GlyphRecord = @splat(.{
        .advance = 0,
        .lsb = 0,
        .x_min = 0,
        .y_min = 0,
        .x_max = 0,
        .y_max = 0,
        .curve_start = 0,
        .curve_len = 0,
    }),
    curves: [MAX_FACE_CURVES]font_data.QuadCurve = @splat(.{
        .x0 = 0,
        .y0 = 0,
        .cx = 0,
        .cy = 0,
        .x1 = 0,
        .y1 = 0,
    }),
    curve_count: u32 = 0,
    kern_pairs: [MAX_FACE_KERN_PAIRS]KernPair = @splat(.{}),
    kern_count: u32 = 0,

    pub fn reset(self: *TtfFace) void {
        self.loaded = false;
        self.revision = 0;
        self.units_per_em = font_data.UNITS_PER_EM;
        self.ascender = font_data.ASCENDER;
        self.descender = font_data.DESCENDER;
        self.line_gap = font_data.LINE_GAP;
        self.curve_count = 0;
        self.kern_count = 0;
    }

    pub fn glyphRecord(self: *const TtfFace, ch: u8) font_data.GlyphRecord {
        const c: u8 = if (ch >= font_data.FIRST_CODEPOINT and ch <= font_data.LAST_CODEPOINT) ch else '?';
        return self.glyphs[c - font_data.FIRST_CODEPOINT];
    }

    pub fn glyphRecordCodepoint(self: *const TtfFace, cp: u21) ?font_data.GlyphRecord {
        const idx = codepointToFaceIndex(cp) orelse return null;
        const g = self.glyphs[idx];
        if (idx >= font_data.GLYPH_COUNT and g.curve_len == 0) return null;
        return g;
    }

    pub fn curveSlice(self: *const TtfFace) []const font_data.QuadCurve {
        return self.curves[0..self.curve_count];
    }

    pub fn lookupKernEm(self: *const TtfFace, left: u8, right: u8) i16 {
        return binarySearchKern(self.kern_pairs[0..self.kern_count], left, right);
    }

    /// Parses a TrueType (`.ttf`) binary slice into this static `TtfFace`.
    /// Validates all table offsets and bounds; never allocates or panics on malformed bytes.
    pub fn loadFromSlice(self: *TtfFace, bytes: []const u8) TtfLoadError!void {
        if (bytes.len < 12) return error.InvalidHeader;

        const sfnt = readU32Be(bytes, 0) orelse return error.InvalidHeader;
        // Accept standard TrueType (0x00010000) and Apple 'true' (0x74727565).
        if (sfnt != 0x00010000 and sfnt != 0x74727565) return error.UnsupportedFormat;

        const num_tables = readU16Be(bytes, 4) orelse return error.InvalidHeader;
        if (num_tables == 0 or num_tables > 64) return error.InvalidHeader;
        const dir_end: usize = 12 + @as(usize, num_tables) * 16;
        if (dir_end > bytes.len) return error.InvalidHeader;

        var tbl_head: ?TableSpan = null;
        var tbl_maxp: ?TableSpan = null;
        var tbl_hhea: ?TableSpan = null;
        var tbl_hmtx: ?TableSpan = null;
        var tbl_cmap: ?TableSpan = null;
        var tbl_loca: ?TableSpan = null;
        var tbl_glyf: ?TableSpan = null;
        var tbl_kern: ?TableSpan = null;

        var ti: usize = 0;
        while (ti < num_tables) : (ti += 1) {
            const off = 12 + ti * 16;
            const tag = bytes[off .. off + 4];
            const t_off = readU32Be(bytes, off + 8) orelse return error.InvalidTableBounds;
            const t_len = readU32Be(bytes, off + 12) orelse return error.InvalidTableBounds;
            const span = makeSpan(bytes.len, t_off, t_len) orelse return error.InvalidTableBounds;

            if (std.mem.eql(u8, tag, "head")) tbl_head = span else if (std.mem.eql(u8, tag, "maxp")) tbl_maxp = span else if (std.mem.eql(u8, tag, "hhea")) tbl_hhea = span else if (std.mem.eql(u8, tag, "hmtx")) tbl_hmtx = span else if (std.mem.eql(u8, tag, "cmap")) tbl_cmap = span else if (std.mem.eql(u8, tag, "loca")) tbl_loca = span else if (std.mem.eql(u8, tag, "glyf")) tbl_glyf = span else if (std.mem.eql(u8, tag, "kern")) tbl_kern = span;
        }

        const head_s = tbl_head orelse return error.MissingRequiredTable;
        const maxp_s = tbl_maxp orelse return error.MissingRequiredTable;
        const hhea_s = tbl_hhea orelse return error.MissingRequiredTable;
        const hmtx_s = tbl_hmtx orelse return error.MissingRequiredTable;
        const cmap_s = tbl_cmap orelse return error.MissingRequiredTable;
        const loca_s = tbl_loca orelse return error.MissingRequiredTable;
        const glyf_s = tbl_glyf orelse return error.MissingRequiredTable;

        const head = bytes[head_s.off .. head_s.off + head_s.len];
        const maxp = bytes[maxp_s.off .. maxp_s.off + maxp_s.len];
        const hhea = bytes[hhea_s.off .. hhea_s.off + hhea_s.len];
        const hmtx = bytes[hmtx_s.off .. hmtx_s.off + hmtx_s.len];
        const cmap = bytes[cmap_s.off .. cmap_s.off + cmap_s.len];
        const loca = bytes[loca_s.off .. loca_s.off + loca_s.len];
        const glyf = bytes[glyf_s.off .. glyf_s.off + glyf_s.len];

        if (head.len < 54 or maxp.len < 6 or hhea.len < 36) return error.InvalidTableBounds;

        const upem_u16 = readU16Be(head, 18) orelse return error.InvalidMetrics;
        const index_to_loc_fmt = readI16Be(head, 50) orelse return error.InvalidMetrics;
        if (upem_u16 < 16 or upem_u16 > 16384) return error.InvalidMetrics;
        if (index_to_loc_fmt != 0 and index_to_loc_fmt != 1) return error.UnsupportedFormat;

        const num_glyphs = readU16Be(maxp, 4) orelse return error.InvalidMetrics;
        if (num_glyphs == 0) return error.InvalidMetrics;

        const asc = readI16Be(hhea, 4) orelse return error.InvalidMetrics;
        const desc = readI16Be(hhea, 6) orelse return error.InvalidMetrics;
        const lgap = readI16Be(hhea, 8) orelse return error.InvalidMetrics;
        const num_hmetrics = readU16Be(hhea, 34) orelse return error.InvalidMetrics;
        if (asc <= desc or num_hmetrics == 0 or num_hmetrics > num_glyphs) return error.InvalidMetrics;
        const min_hmtx_len: usize = @as(usize, num_hmetrics) * 4 + @as(usize, num_glyphs - num_hmetrics) * 2;
        if (hmtx.len < min_hmtx_len) return error.InvalidTableBounds;
        const loca_entries: usize = @as(usize, num_glyphs) + 1;
        const min_loca_len: usize = if (index_to_loc_fmt == 1) loca_entries * 4 else loca_entries * 2;
        if (loca.len < min_loca_len) return error.InvalidTableBounds;
        var check_gid: u16 = 0;
        while (check_gid < num_glyphs) : (check_gid += 1) {
            _ = glyphLocaSpan(loca, glyf.len, index_to_loc_fmt == 1, num_glyphs, check_gid) orelse return error.InvalidTableBounds;
        }
        try validateCmapTable(cmap);

        // Parse into a fresh temporary workspace state before committing to `self` (atomic on error).
        var temp_glyphs: [FACE_GLYPH_COUNT]font_data.GlyphRecord = @splat(.{
            .advance = 0,
            .lsb = 0,
            .x_min = 0,
            .y_min = 0,
            .x_max = 0,
            .y_max = 0,
            .curve_start = 0,
            .curve_len = 0,
        });
        var temp_curves: [MAX_FACE_CURVES]font_data.QuadCurve = undefined;
        var temp_curve_count: u32 = 0;

        // Map ASCII 0x20..0x7E -> glyph IDs (also saved for kern lookup).
        var ascii_gids: [font_data.GLYPH_COUNT]u16 = @splat(0);
        var slot_gids: [FACE_GLYPH_COUNT]u16 = @splat(0xFFFF);

        var gi: usize = 0;
        while (gi < FACE_GLYPH_COUNT) : (gi += 1) {
            const cp: u21 = if (gi < font_data.GLYPH_COUNT)
                @intCast(font_data.FIRST_CODEPOINT + gi)
            else
                EXTRA_PUNCT_CPS[gi - font_data.GLYPH_COUNT];
            const gid = lookupCmapGlyphId(cmap, cp);
            const clamped_gid: u16 = if (gid < num_glyphs) gid else 0;
            if (gi < font_data.GLYPH_COUNT) {
                ascii_gids[gi] = clamped_gid;
            } else if (clamped_gid == 0) {
                // Extra typographic punctuation not present in this TTF's cmap; leave slot empty so VectorFont fallback renders it.
                continue;
            }
            slot_gids[gi] = clamped_gid;

            const hm = readHMetrics(hmtx, num_hmetrics, clamped_gid) orelse return error.InvalidTableBounds;

            var reused = false;
            var pj: usize = 0;
            while (pj < gi) : (pj += 1) {
                if (slot_gids[pj] == clamped_gid) {
                    const prev = temp_glyphs[pj];
                    temp_glyphs[gi] = .{
                        .advance = hm.advance,
                        .lsb = hm.lsb,
                        .x_min = prev.x_min,
                        .y_min = prev.y_min,
                        .x_max = prev.x_max,
                        .y_max = prev.y_max,
                        .curve_start = prev.curve_start,
                        .curve_len = prev.curve_len,
                    };
                    reused = true;
                    break;
                }
            }
            if (reused) continue;

            const curve_start: u16 = @intCast(temp_curve_count);

            var g_xmin: i16 = 0;
            var g_ymin: i16 = 0;
            var g_xmax: i16 = 0;
            var g_ymax: i16 = 0;

            extractGlyphCurves(
                loca,
                glyf,
                index_to_loc_fmt == 1,
                num_glyphs,
                clamped_gid,
                0,
                0,
                .{ 16384, 0, 0, 16384 },
                &temp_curves,
                &temp_curve_count,
                &g_xmin,
                &g_ymin,
                &g_xmax,
                &g_ymax,
                0,
            ) catch |err| {
                return switch (err) {
                    error.GlyphComplexityExceeded => error.InvalidTableBounds,
                    else => |e| e,
                };
            };

            const added = temp_curve_count - @as(u32, curve_start);
            if (added > 0) {
                expandBoundsFromCurves(temp_curves[curve_start .. curve_start + added], &g_xmin, &g_ymin, &g_xmax, &g_ymax);
            }
            temp_glyphs[gi] = .{
                .advance = hm.advance,
                .lsb = hm.lsb,
                .x_min = g_xmin,
                .y_min = g_ymin,
                .x_max = g_xmax,
                .y_max = g_ymax,
                .curve_start = curve_start,
                .curve_len = @intCast(added),
            };
        }

        // Parse optional `kern` table (Format 0) for ASCII pairs.
        var temp_kern: [MAX_FACE_KERN_PAIRS]KernPair = undefined;
        var temp_kern_count: u32 = 0;
        if (tbl_kern) |ks| {
            const kern = bytes[ks.off .. ks.off + ks.len];
            temp_kern_count = parseKernFormat0Ascii(kern, &ascii_gids, &temp_kern);
        }

        // Commit atomically.
        self.units_per_em = @intCast(upem_u16);
        self.ascender = asc;
        self.descender = desc;
        self.line_gap = lgap;
        self.glyphs = temp_glyphs;
        if (temp_curve_count > 0) {
            @memcpy(self.curves[0..temp_curve_count], temp_curves[0..temp_curve_count]);
        }
        self.curve_count = temp_curve_count;
        if (temp_kern_count > 0) {
            @memcpy(self.kern_pairs[0..temp_kern_count], temp_kern[0..temp_kern_count]);
        }
        self.kern_count = temp_kern_count;
        self.revision = if (self.revision == std.math.maxInt(u64)) 1 else self.revision + 1;
        self.loaded = true;
    }
};

const TableSpan = struct {
    off: usize,
    len: usize,
};

fn makeSpan(total_len: usize, off_u32: u32, len_u32: u32) ?TableSpan {
    const off: usize = @intCast(off_u32);
    const len: usize = @intCast(len_u32);
    if (off > total_len or len > total_len - off) return null;
    return .{ .off = off, .len = len };
}

fn readU16Be(buf: []const u8, off: usize) ?u16 {
    if (off + 2 > buf.len) return null;
    return std.mem.readInt(u16, buf[off..][0..2], .big);
}

fn readI16Be(buf: []const u8, off: usize) ?i16 {
    if (off + 2 > buf.len) return null;
    return std.mem.readInt(i16, buf[off..][0..2], .big);
}

fn readU32Be(buf: []const u8, off: usize) ?u32 {
    if (off + 4 > buf.len) return null;
    return std.mem.readInt(u32, buf[off..][0..4], .big);
}

fn readHMetrics(hmtx: []const u8, num_hmetrics: u16, gid: u16) ?struct { advance: u16, lsb: i16 } {
    if (num_hmetrics == 0) return null;
    if (gid < num_hmetrics) {
        const off: usize = @as(usize, gid) * 4;
        const adv = readU16Be(hmtx, off) orelse return null;
        const lsb = readI16Be(hmtx, off + 2) orelse return null;
        return .{ .advance = adv, .lsb = lsb };
    }
    const last_off: usize = @as(usize, num_hmetrics - 1) * 4;
    const adv = readU16Be(hmtx, last_off) orelse return null;
    const lsb_off: usize = @as(usize, num_hmetrics) * 4 + @as(usize, gid - num_hmetrics) * 2;
    const lsb = readI16Be(hmtx, lsb_off) orelse 0;
    return .{ .advance = adv, .lsb = lsb };
}

const MAX_CMAP_UNIQUE_SUBTABLES: usize = 32;
const MAX_CMAP_VALIDATE_ENTRIES: usize = 131_072;

fn validateCmapTable(cmap: []const u8) TtfLoadError!void {
    if (cmap.len < 4) return error.InvalidTableBounds;
    const num_tables = readU16Be(cmap, 2) orelse return error.InvalidTableBounds;
    if (num_tables == 0) return error.InvalidTableBounds;
    const records_end = 4 + @as(usize, num_tables) * 8;
    if (records_end > cmap.len) return error.InvalidTableBounds;

    var seen_subs: [MAX_CMAP_UNIQUE_SUBTABLES]usize = undefined;
    var seen_sub_count: usize = 0;
    var total_entries: usize = 0;

    var i: usize = 0;
    while (i < num_tables) : (i += 1) {
        const rec_off = 4 + i * 8;
        const platform = readU16Be(cmap, rec_off) orelse return error.InvalidTableBounds;
        const encoding = readU16Be(cmap, rec_off + 2) orelse return error.InvalidTableBounds;
        const sub_off: usize = readU32Be(cmap, rec_off + 4) orelse return error.InvalidTableBounds;
        if (sub_off >= cmap.len) return error.InvalidTableBounds;
        const is_unicode = (platform == 3 and (encoding == 1 or encoding == 10)) or platform == 0;
        if (!is_unicode) continue;
        var already_seen = false;
        for (seen_subs[0..seen_sub_count]) |prev_off| {
            if (prev_off == sub_off) {
                already_seen = true;
                break;
            }
        }
        if (already_seen) continue;
        if (seen_sub_count >= MAX_CMAP_UNIQUE_SUBTABLES) return error.InvalidTableBounds;
        seen_subs[seen_sub_count] = sub_off;
        seen_sub_count += 1;

        const fmt = readU16Be(cmap, sub_off) orelse return error.InvalidTableBounds;
        if (fmt == 12) {
            const decl_len = readU32Be(cmap, sub_off + 4) orelse return error.InvalidTableBounds;
            if (decl_len < 16 or decl_len > cmap.len - sub_off) return error.InvalidTableBounds;
            const n_groups = readU32Be(cmap, sub_off + 12) orelse return error.InvalidTableBounds;
            if (@as(u64, 16) + @as(u64, n_groups) * 12 > decl_len) return error.InvalidTableBounds;
            if (n_groups > MAX_CMAP_VALIDATE_ENTRIES - total_entries) return error.InvalidTableBounds;
            total_entries += @intCast(n_groups);
            var gi: usize = 0;
            var prev_end_cp: u32 = 0;
            while (gi < @as(usize, n_groups)) : (gi += 1) {
                const goff = sub_off + 16 + gi * 12;
                const start_cp = readU32Be(cmap, goff) orelse return error.InvalidTableBounds;
                const end_cp = readU32Be(cmap, goff + 4) orelse return error.InvalidTableBounds;
                if (start_cp > end_cp) return error.InvalidTableBounds;
                if (gi > 0 and start_cp <= prev_end_cp) return error.InvalidTableBounds;
                prev_end_cp = end_cp;
            }
        } else if (fmt == 4) {
            const decl_len = readU16Be(cmap, sub_off + 2) orelse return error.InvalidTableBounds;
            if (decl_len < 14 or decl_len > cmap.len - sub_off) return error.InvalidTableBounds;
            const seg_count_x2 = readU16Be(cmap, sub_off + 6) orelse return error.InvalidTableBounds;
            if (seg_count_x2 < 2 or (seg_count_x2 & 1) != 0) return error.InvalidTableBounds;
            const min_header_bytes: usize = 16 + @as(usize, seg_count_x2) * 4;
            if (min_header_bytes > decl_len) return error.InvalidTableBounds;
            const seg_count: usize = seg_count_x2 / 2;
            if (seg_count > MAX_CMAP_VALIDATE_ENTRIES - total_entries) return error.InvalidTableBounds;
            total_entries += seg_count;
            const end_off: usize = sub_off + 14;
            const start_off: usize = end_off + seg_count_x2 + 2;
            const delta_off: usize = start_off + seg_count_x2;
            const range_off: usize = delta_off + seg_count_x2;
            var si: usize = 0;
            var prev_end_code: u16 = 0;
            while (si < seg_count) : (si += 1) {
                const end_code = readU16Be(cmap, end_off + si * 2) orelse return error.InvalidTableBounds;
                const start_code = readU16Be(cmap, start_off + si * 2) orelse return error.InvalidTableBounds;
                if (start_code > end_code) return error.InvalidTableBounds;
                if (si > 0 and start_code <= prev_end_code) return error.InvalidTableBounds;
                prev_end_code = end_code;
                const id_range_pos = range_off + si * 2;
                const id_range = readU16Be(cmap, id_range_pos) orelse return error.InvalidTableBounds;
                if (id_range != 0) {
                    const rel_range_pos = id_range_pos - sub_off;
                    const first_idx_off = rel_range_pos + @as(usize, id_range);
                    const span_bytes = (@as(usize, end_code - start_code) + 1) * 2;
                    if (first_idx_off < min_header_bytes or
                        first_idx_off > decl_len or
                        span_bytes > decl_len - first_idx_off)
                    {
                        return error.InvalidTableBounds;
                    }
                }
            }
        }
    }
}

fn lookupCmapGlyphId(cmap: []const u8, cp: u21) u16 {
    if (cmap.len < 4) return 0;
    const num_tables = readU16Be(cmap, 2) orelse return 0;
    const clamped_tables: usize = @min(@as(usize, num_tables), 32);

    var best_fmt12: ?usize = null;
    var best_fmt4: ?usize = null;

    var i: usize = 0;
    while (i < clamped_tables) : (i += 1) {
        const rec_off = 4 + i * 8;
        if (rec_off + 8 > cmap.len) break;
        const platform_id = readU16Be(cmap, rec_off) orelse break;
        const encoding_id = readU16Be(cmap, rec_off + 2) orelse break;
        const sub_off_u32 = readU32Be(cmap, rec_off + 4) orelse break;
        const sub_off: usize = @intCast(sub_off_u32);
        if (sub_off > cmap.len or cmap.len - sub_off < 2) continue;
        const fmt = readU16Be(cmap, sub_off) orelse continue;

        const is_unicode = (platform_id == 0) or (platform_id == 3 and (encoding_id == 1 or encoding_id == 10));
        if (!is_unicode) continue;
        if (fmt == 12 and best_fmt12 == null) best_fmt12 = sub_off;
        if (fmt == 4 and best_fmt4 == null) best_fmt4 = sub_off;
    }

    if (best_fmt12) |sub| {
        if (cmap.len - sub >= 16) {
            const decl_len = readU32Be(cmap, sub + 4) orelse 0;
            const end_off = sub + @min(cmap.len - sub, @as(usize, decl_len));
            if (end_off >= sub + 16) {
                const gid = lookupCmapFormat12(cmap[sub..end_off], cp);
                if (gid != 0) return gid;
            }
        }
    }
    if (best_fmt4) |sub| {
        if (cmap.len - sub >= 14) {
            const decl_len = readU16Be(cmap, sub + 2) orelse 0;
            const end_off = sub + @min(cmap.len - sub, @as(usize, decl_len));
            if (end_off >= sub + 14) {
                return lookupCmapFormat4(cmap[sub..end_off], cp);
            }
        }
    }
    return 0;
}

fn lookupCmapFormat12(sub: []const u8, cp: u21) u16 {
    if (sub.len < 16) return 0;
    const n_groups = readU32Be(sub, 12) orelse return 0;
    const max_groups: usize = @min(@as(usize, n_groups), (sub.len - 16) / 12);
    const target: u32 = @intCast(cp);
    var lo: usize = 0;
    var hi: usize = max_groups;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const off = 16 + mid * 12;
        const start_cp = readU32Be(sub, off) orelse return 0;
        const end_cp = readU32Be(sub, off + 4) orelse return 0;
        if (target < start_cp) {
            hi = mid;
        } else if (target > end_cp) {
            lo = mid + 1;
        } else {
            const start_gid = readU32Be(sub, off + 8) orelse return 0;
            const gid = std.math.add(u32, start_gid, target - start_cp) catch return 0;
            return if (gid <= 0xFFFF) @intCast(gid) else 0;
        }
    }
    return 0;
}

fn lookupCmapFormat4(sub: []const u8, cp: u21) u16 {
    if (cp > 0xFFFF or sub.len < 14) return 0;
    const seg_count_x2 = readU16Be(sub, 6) orelse return 0;
    if (seg_count_x2 < 2 or (seg_count_x2 & 1) != 0) return 0;
    const seg_count: usize = seg_count_x2 / 2;

    const end_off: usize = 14;
    const start_off: usize = end_off + seg_count_x2 + 2;
    const delta_off: usize = start_off + seg_count_x2;
    const range_off: usize = delta_off + seg_count_x2;
    if (range_off + seg_count_x2 > sub.len) return 0;

    const c: u16 = @intCast(cp);
    var i: usize = 0;
    while (i < seg_count) : (i += 1) {
        const end_code = readU16Be(sub, end_off + i * 2) orelse return 0;
        if (c > end_code) continue;
        const start_code = readU16Be(sub, start_off + i * 2) orelse return 0;
        if (c < start_code) return 0;
        const id_delta = readI16Be(sub, delta_off + i * 2) orelse return 0;
        const id_range_pos = range_off + i * 2;
        const id_range = readU16Be(sub, id_range_pos) orelse return 0;
        if (id_range == 0) {
            const sum: i32 = @as(i32, c) + @as(i32, id_delta);
            return @intCast(@as(u32, @bitCast(sum)) & 0xFFFF);
        }
        const glyph_idx_off = id_range_pos + @as(usize, id_range) + @as(usize, c - start_code) * 2;
        const raw_gid = readU16Be(sub, glyph_idx_off) orelse return 0;
        if (raw_gid == 0) return 0;
        const sum: i32 = @as(i32, raw_gid) + @as(i32, id_delta);
        return @intCast(@as(u32, @bitCast(sum)) & 0xFFFF);
    }
    return 0;
}

fn glyphLocaSpan(loca: []const u8, glyf_len: usize, long_loca: bool, num_glyphs: u16, gid: u16) ?TableSpan {
    if (gid >= num_glyphs) return null;
    if (long_loca) {
        const o0 = readU32Be(loca, @as(usize, gid) * 4) orelse return null;
        const o1 = readU32Be(loca, (@as(usize, gid) + 1) * 4) orelse return null;
        if (o1 < o0 or o1 > glyf_len) return null;
        return .{ .off = o0, .len = o1 - o0 };
    } else {
        const o0 = @as(usize, readU16Be(loca, @as(usize, gid) * 2) orelse return null) * 2;
        const o1 = @as(usize, readU16Be(loca, (@as(usize, gid) + 1) * 2) orelse return null) * 2;
        if (o1 < o0 or o1 > glyf_len) return null;
        return .{ .off = o0, .len = o1 - o0 };
    }
}

fn clampI16(v: i32) i16 {
    return @intCast(std.math.clamp(v, std.math.minInt(i16), std.math.maxInt(i16)));
}

const ExtractError = TtfLoadError || error{GlyphComplexityExceeded};

fn midpointI32(a: i32, b: i32) i32 {
    return @intCast(@divTrunc(@as(i64, a) + @as(i64, b), 2));
}

fn validateCoordI16(v: i64) ExtractError!i32 {
    if (v < std.math.minInt(i16) or v > std.math.maxInt(i16)) {
        return error.InvalidTableBounds;
    }
    return @intCast(v);
}

fn expandBoundsFromCurves(curves: []const font_data.QuadCurve, x_min: *i16, y_min: *i16, x_max: *i16, y_max: *i16) void {
    var min_x: i16 = curves[0].x0;
    var min_y: i16 = curves[0].y0;
    var max_x: i16 = curves[0].x0;
    var max_y: i16 = curves[0].y0;
    for (curves) |c| {
        min_x = @min(min_x, @min(c.x0, @min(c.cx, c.x1)));
        min_y = @min(min_y, @min(c.y0, @min(c.cy, c.y1)));
        max_x = @max(max_x, @max(c.x0, @max(c.cx, c.x1)));
        max_y = @max(max_y, @max(c.y0, @max(c.cy, c.y1)));
    }
    if (x_min.* == 0 and y_min.* == 0 and x_max.* == 0 and y_max.* == 0) {
        x_min.* = min_x;
        y_min.* = min_y;
        x_max.* = max_x;
        y_max.* = max_y;
    } else {
        x_min.* = @min(x_min.*, min_x);
        y_min.* = @min(y_min.*, min_y);
        x_max.* = @max(x_max.*, max_x);
        y_max.* = @max(y_max.*, max_y);
    }
}

fn mulF2Dot14(a: i32, b: i32) ExtractError!i32 {
    const prod = @divTrunc(@as(i64, a) * @as(i64, b) + 8192, 16384);
    if (prod < std.math.minInt(i32) or prod > std.math.maxInt(i32)) {
        return error.InvalidTableBounds;
    }
    return @intCast(prod);
}

fn transformPointF2Dot14(x: i32, y: i32, mat: [4]i32, dx: i32, dy: i32) ExtractError![2]i32 {
    const tx = @divTrunc(@as(i64, x) * @as(i64, mat[0]) + @as(i64, y) * @as(i64, mat[2]) + 8192, 16384) + @as(i64, dx);
    const ty = @divTrunc(@as(i64, x) * @as(i64, mat[1]) + @as(i64, y) * @as(i64, mat[3]) + 8192, 16384) + @as(i64, dy);
    return .{
        try validateCoordI16(tx),
        try validateCoordI16(ty),
    };
}

fn extractGlyphCurves(
    loca: []const u8,
    glyf: []const u8,
    long_loca: bool,
    num_glyphs: u16,
    gid: u16,
    dx: i32,
    dy: i32,
    mat: [4]i32,
    out_curves: *[MAX_FACE_CURVES]font_data.QuadCurve,
    out_count: *u32,
    out_xmin: *i16,
    out_ymin: *i16,
    out_xmax: *i16,
    out_ymax: *i16,
    depth: u8,
) ExtractError!void {
    const span = glyphLocaSpan(loca, glyf.len, long_loca, num_glyphs, gid) orelse return error.InvalidTableBounds;
    if (span.len == 0) return;
    if (span.len < 10) return error.InvalidTableBounds;

    const g = glyf[span.off .. span.off + span.len];
    const num_contours = readI16Be(g, 0) orelse return error.InvalidTableBounds;
    const xmin = readI16Be(g, 2) orelse return error.InvalidTableBounds;
    const ymin = readI16Be(g, 4) orelse return error.InvalidTableBounds;
    const xmax = readI16Be(g, 6) orelse return error.InvalidTableBounds;
    const ymax = readI16Be(g, 8) orelse return error.InvalidTableBounds;

    if (depth == 0) {
        out_xmin.* = xmin;
        out_ymin.* = ymin;
        out_xmax.* = xmax;
        out_ymax.* = ymax;
    }

    if (num_contours > 0) {
        try extractSimpleGlyph(g, @intCast(num_contours), dx, dy, mat, out_curves, out_count);
        return;
    }

    // Compound glyph (bounded depth up to 4 levels, with 2x2 F2Dot14 transform matrix).
    if (num_contours < 0) {
        if (depth >= 4) return error.GlyphComplexityExceeded;
        var pos: usize = 10;
        var comp_idx: usize = 0;
        while (comp_idx < MAX_COMPOUND_COMPONENTS) : (comp_idx += 1) {
            const flags = readU16Be(g, pos) orelse return error.InvalidTableBounds;
            const comp_gid = readU16Be(g, pos + 2) orelse return error.InvalidTableBounds;
            pos += 4;

            var arg1: i32 = 0;
            var arg2: i32 = 0;
            const args_are_words = (flags & 0x0001) != 0;
            const args_are_xy = (flags & 0x0002) != 0;
            if (args_are_words) {
                arg1 = readI16Be(g, pos) orelse return error.InvalidTableBounds;
                arg2 = readI16Be(g, pos + 2) orelse return error.InvalidTableBounds;
                pos += 4;
            } else {
                if (pos + 2 > g.len) return error.InvalidTableBounds;
                arg1 = @as(i8, @bitCast(g[pos]));
                arg2 = @as(i8, @bitCast(g[pos + 1]));
                pos += 2;
            }

            var c_mat: [4]i32 = .{ 16384, 0, 0, 16384 };
            if ((flags & 0x0008) != 0) {
                const s = readI16Be(g, pos) orelse return error.InvalidTableBounds;
                pos += 2;
                c_mat = .{ s, 0, 0, s };
            } else if ((flags & 0x0040) != 0) {
                const sx = readI16Be(g, pos) orelse return error.InvalidTableBounds;
                const sy = readI16Be(g, pos + 2) orelse return error.InvalidTableBounds;
                pos += 4;
                c_mat = .{ sx, 0, 0, sy };
            } else if ((flags & 0x0080) != 0) {
                const m00 = readI16Be(g, pos) orelse return error.InvalidTableBounds;
                const m01 = readI16Be(g, pos + 2) orelse return error.InvalidTableBounds;
                const m10 = readI16Be(g, pos + 4) orelse return error.InvalidTableBounds;
                const m11 = readI16Be(g, pos + 6) orelse return error.InvalidTableBounds;
                pos += 8;
                c_mat = .{ m00, m01, m10, m11 };
            }
            if (pos > g.len) return error.InvalidTableBounds;

            if (comp_gid >= num_glyphs) return error.InvalidTableBounds;
            if (!args_are_xy) return error.UnsupportedFormat;
            const off = try transformPointF2Dot14(arg1, arg2, mat, dx, dy);
            const m0 = @as(i64, try mulF2Dot14(c_mat[0], mat[0])) + @as(i64, try mulF2Dot14(c_mat[1], mat[2]));
            const m1 = @as(i64, try mulF2Dot14(c_mat[0], mat[1])) + @as(i64, try mulF2Dot14(c_mat[1], mat[3]));
            const m2 = @as(i64, try mulF2Dot14(c_mat[2], mat[0])) + @as(i64, try mulF2Dot14(c_mat[3], mat[2]));
            const m3 = @as(i64, try mulF2Dot14(c_mat[2], mat[1])) + @as(i64, try mulF2Dot14(c_mat[3], mat[3]));
            if (m0 < std.math.minInt(i32) or m0 > std.math.maxInt(i32) or
                m1 < std.math.minInt(i32) or m1 > std.math.maxInt(i32) or
                m2 < std.math.minInt(i32) or m2 > std.math.maxInt(i32) or
                m3 < std.math.minInt(i32) or m3 > std.math.maxInt(i32))
            {
                return error.InvalidTableBounds;
            }
            const combined_mat: [4]i32 = .{
                @intCast(m0),
                @intCast(m1),
                @intCast(m2),
                @intCast(m3),
            };
            var dummy: i16 = 0;
            try extractGlyphCurves(
                loca,
                glyf,
                long_loca,
                num_glyphs,
                comp_gid,
                off[0],
                off[1],
                combined_mat,
                out_curves,
                out_count,
                &dummy,
                &dummy,
                &dummy,
                &dummy,
                depth + 1,
            );

            if ((flags & 0x0020) == 0) break; // MORE_COMPONENTS
            if (comp_idx + 1 == MAX_COMPOUND_COMPONENTS) return error.GlyphComplexityExceeded;
        }
    }
}

fn extractSimpleGlyph(
    g: []const u8,
    num_contours: usize,
    dx: i32,
    dy: i32,
    mat: [4]i32,
    out_curves: *[MAX_FACE_CURVES]font_data.QuadCurve,
    out_count: *u32,
) ExtractError!void {
    if (num_contours > MAX_SIMPLE_CONTOURS) return error.GlyphComplexityExceeded;
    const end_pts_bytes = num_contours * 2;
    if (10 + end_pts_bytes + 2 > g.len) return error.InvalidTableBounds;

    var end_pts: [MAX_SIMPLE_CONTOURS]u16 = undefined;
    var prev_end: i32 = -1;
    var ci: usize = 0;
    while (ci < num_contours) : (ci += 1) {
        const ep = readU16Be(g, 10 + ci * 2) orelse return error.InvalidTableBounds;
        if (@as(i32, ep) <= prev_end) return error.InvalidTableBounds;
        end_pts[ci] = ep;
        prev_end = ep;
    }

    const num_points: usize = @as(usize, end_pts[num_contours - 1]) + 1;
    if (num_points == 0) return error.InvalidTableBounds;
    if (num_points > MAX_SIMPLE_POINTS) return error.GlyphComplexityExceeded;

    const instr_len = readU16Be(g, 10 + end_pts_bytes) orelse return error.InvalidTableBounds;
    var pos: usize = 10 + end_pts_bytes + 2 + @as(usize, instr_len);
    if (pos > g.len) return error.InvalidTableBounds;

    // Decode flags (with repeat flag 0x08).
    var flags: [MAX_SIMPLE_POINTS]u8 = undefined;
    var pi: usize = 0;
    while (pi < num_points) {
        if (pos >= g.len) return error.InvalidTableBounds;
        const f = g[pos];
        pos += 1;
        flags[pi] = f;
        pi += 1;
        if ((f & 0x08) != 0) {
            if (pos >= g.len) return error.InvalidTableBounds;
            const repeat_count: usize = g[pos];
            pos += 1;
            if (pi + repeat_count > num_points) return error.InvalidTableBounds;
            var r: usize = 0;
            while (r < repeat_count) : (r += 1) {
                flags[pi] = f;
                pi += 1;
            }
        }
    }

    // Decode X coordinates.
    var raw_xs: [MAX_SIMPLE_POINTS]i32 = undefined;
    var cur_x: i32 = 0;
    pi = 0;
    while (pi < num_points) : (pi += 1) {
        const f = flags[pi];
        if ((f & 0x02) != 0) {
            if (pos >= g.len) return error.InvalidTableBounds;
            const mag: i32 = g[pos];
            pos += 1;
            cur_x += if ((f & 0x10) != 0) mag else -mag;
        } else if ((f & 0x10) == 0) {
            const delta = readI16Be(g, pos) orelse return error.InvalidTableBounds;
            pos += 2;
            cur_x += delta;
        }
        raw_xs[pi] = cur_x;
    }

    // Decode Y coordinates and apply 2x2 F2Dot14 transform + translation.
    var xs: [MAX_SIMPLE_POINTS]i32 = undefined;
    var ys: [MAX_SIMPLE_POINTS]i32 = undefined;
    var cur_y: i32 = 0;
    pi = 0;
    while (pi < num_points) : (pi += 1) {
        const f = flags[pi];
        if ((f & 0x04) != 0) {
            if (pos >= g.len) return error.InvalidTableBounds;
            const mag: i32 = g[pos];
            pos += 1;
            cur_y += if ((f & 0x20) != 0) mag else -mag;
        } else if ((f & 0x20) == 0) {
            const delta = readI16Be(g, pos) orelse return error.InvalidTableBounds;
            pos += 2;
            cur_y += delta;
        }
        const pt = try transformPointF2Dot14(raw_xs[pi], cur_y, mat, dx, dy);
        xs[pi] = pt[0];
        ys[pi] = pt[1];
    }

    // Emit quadratic Bezier segments per contour.
    var start_pt: usize = 0;
    ci = 0;
    while (ci < num_contours) : (ci += 1) {
        const end_pt: usize = end_pts[ci];
        const count = end_pt - start_pt + 1;
        if (count >= 2) {
            const first_on = (flags[start_pt] & 1) != 0;
            const last_on = (flags[end_pt] & 1) != 0;

            var sx: i32 = undefined;
            var sy: i32 = undefined;
            var iter_start: usize = start_pt;
            var iter_count: usize = count;

            if (first_on) {
                sx = xs[start_pt];
                sy = ys[start_pt];
                iter_start = start_pt + 1;
                iter_count = count - 1;
            } else if (last_on) {
                sx = xs[end_pt];
                sy = ys[end_pt];
                iter_start = start_pt;
                iter_count = count - 1;
            } else {
                sx = midpointI32(xs[start_pt], xs[end_pt]);
                sy = midpointI32(ys[start_pt], ys[end_pt]);
                iter_start = start_pt;
                iter_count = count;
            }

            var prev_x = sx;
            var prev_y = sy;
            var has_ctrl = false;
            var ctrl_x: i32 = 0;
            var ctrl_y: i32 = 0;

            var k: usize = 0;
            while (k < iter_count) : (k += 1) {
                const idx = start_pt + ((iter_start - start_pt + k) % count);
                const px = xs[idx];
                const py = ys[idx];
                const on_curve = (flags[idx] & 1) != 0;

                if (on_curve) {
                    if (has_ctrl) {
                        try appendCurve(out_curves, out_count, prev_x, prev_y, ctrl_x, ctrl_y, px, py);
                        has_ctrl = false;
                    } else {
                        const mx = midpointI32(prev_x, px);
                        const my = midpointI32(prev_y, py);
                        try appendCurve(out_curves, out_count, prev_x, prev_y, mx, my, px, py);
                    }
                    prev_x = px;
                    prev_y = py;
                } else {
                    if (has_ctrl) {
                        const mx = midpointI32(ctrl_x, px);
                        const my = midpointI32(ctrl_y, py);
                        try appendCurve(out_curves, out_count, prev_x, prev_y, ctrl_x, ctrl_y, mx, my);
                        prev_x = mx;
                        prev_y = my;
                    }
                    ctrl_x = px;
                    ctrl_y = py;
                    has_ctrl = true;
                }
            }

            // Close contour back to (sx, sy).
            if (has_ctrl) {
                try appendCurve(out_curves, out_count, prev_x, prev_y, ctrl_x, ctrl_y, sx, sy);
            } else if (prev_x != sx or prev_y != sy) {
                const mx = midpointI32(prev_x, sx);
                const my = midpointI32(prev_y, sy);
                try appendCurve(out_curves, out_count, prev_x, prev_y, mx, my, sx, sy);
            }
        }
        start_pt = end_pt + 1;
    }
}

fn appendCurve(
    out_curves: *[MAX_FACE_CURVES]font_data.QuadCurve,
    out_count: *u32,
    x0: i32,
    y0: i32,
    cx: i32,
    cy: i32,
    x1: i32,
    y1: i32,
) TtfLoadError!void {
    if (out_count.* >= MAX_FACE_CURVES) return error.CurveBufferFull;
    out_curves[out_count.*] = .{
        .x0 = clampI16(x0),
        .y0 = clampI16(y0),
        .cx = clampI16(cx),
        .cy = clampI16(cy),
        .x1 = clampI16(x1),
        .y1 = clampI16(y1),
    };
    out_count.* += 1;
}

fn parseKernFormat0Ascii(
    kern: []const u8,
    ascii_gids: *const [font_data.GLYPH_COUNT]u16,
    out_pairs: *[MAX_FACE_KERN_PAIRS]KernPair,
) u32 {
    if (kern.len < 4) return 0;
    const version = readU16Be(kern, 0) orelse return 0;
    if (version != 0) return 0;
    const n_tables = readU16Be(kern, 2) orelse return 0;

    var count: u32 = 0;
    var pos: usize = 4;
    var t: usize = 0;
    while (t < @min(@as(usize, n_tables), 16)) : (t += 1) {
        if (pos + 6 > kern.len) break;
        const sub_len = readU16Be(kern, pos + 2) orelse break;
        const coverage = readU16Be(kern, pos + 4) orelse break;
        if (sub_len < 6 or pos + sub_len > kern.len) break;

        const fmt = coverage >> 8;
        const is_horiz = (coverage & 0x0001) != 0;
        if (fmt == 0 and is_horiz and sub_len >= 14) {
            const n_pairs = readU16Be(kern, pos + 6) orelse 0;
            const max_pairs = @min(@as(usize, n_pairs), (sub_len - 14) / 6);
            var p: usize = 0;
            while (p < max_pairs and count < MAX_FACE_KERN_PAIRS) : (p += 1) {
                const poff = pos + 14 + p * 6;
                const lgid = readU16Be(kern, poff) orelse break;
                const rgid = readU16Be(kern, poff + 2) orelse break;
                const val = readI16Be(kern, poff + 4) orelse break;
                if (val == 0) continue;

                const l_ch = findAsciiForGid(ascii_gids, lgid) orelse continue;
                const r_ch = findAsciiForGid(ascii_gids, rgid) orelse continue;
                out_pairs[count] = .{ .key = packKernKey(l_ch, r_ch), .value_em = val };
                count += 1;
            }
        }
        pos += sub_len;
    }

    // Insertion-sort by key for binary search.
    var i: usize = 1;
    while (i < count) : (i += 1) {
        const kv = out_pairs[i];
        var j: usize = i;
        while (j > 0 and out_pairs[j - 1].key > kv.key) : (j -= 1) {
            out_pairs[j] = out_pairs[j - 1];
        }
        out_pairs[j] = kv;
    }
    return count;
}

fn findAsciiForGid(ascii_gids: *const [font_data.GLYPH_COUNT]u16, gid: u16) ?u8 {
    if (gid == 0) return null;
    var i: usize = 0;
    while (i < font_data.GLYPH_COUNT) : (i += 1) {
        if (ascii_gids[i] == gid) return @intCast(font_data.FIRST_CODEPOINT + i);
    }
    return null;
}

fn binarySearchKern(pairs: []const KernPair, left: u8, right: u8) i16 {
    if (pairs.len == 0) return 0;
    const target = packKernKey(left, right);
    var lo: usize = 0;
    var hi: usize = pairs.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const k = pairs[mid].key;
        if (target < k) {
            hi = mid;
        } else if (target > k) {
            lo = mid + 1;
        } else {
            return pairs[mid].value_em;
        }
    }
    return 0;
}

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
    var ki: usize = 1;
    while (ki < BUILTIN_KERN_PAIRS.len) : (ki += 1) {
        assert(BUILTIN_KERN_PAIRS[ki - 1].key < BUILTIN_KERN_PAIRS[ki].key);
    }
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
        self.buildFromFace(null, codepoint);
    }

    pub fn buildFromFace(self: *BandedGlyph, face_opt: ?*const TtfFace, codepoint: u8) void {
        self.buildFromFaceCodepoint(face_opt, codepoint);
    }

    pub fn buildFromFaceCodepoint(self: *BandedGlyph, face_opt: ?*const TtfFace, codepoint: u21) void {
        const idx = codepointToFaceIndex(codepoint) orelse @as(usize, '?' - font_data.FIRST_CODEPOINT);
        const use_face = face_opt != null and face_opt.?.loaded;
        const g = if (use_face)
            face_opt.?.glyphs[idx]
        else if (idx < font_data.GLYPH_COUNT)
            font_data.GLYPHS[idx]
        else
            font_data.GLYPHS['?' - font_data.FIRST_CODEPOINT];
        const curves: []const font_data.QuadCurve = if (use_face)
            face_opt.?.curveSlice()
        else
            &font_data.CURVES;

        self.codepoint = if (codepoint >= 0x20 and codepoint <= 0x7E) @intCast(codepoint) else '?';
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

        if (g.curve_len == 0 or @as(usize, g.curve_start) + @as(usize, g.curve_len) > curves.len) {
            self.curve_len = 0;
            self.ready = true;
            return;
        }

        var bx_min: i16 = g.x_min;
        var by_min: i16 = g.y_min;
        var bx_max: i16 = g.x_max;
        var by_max: i16 = g.y_max;
        expandBoundsFromCurves(curves[g.curve_start .. g.curve_start + g.curve_len], &bx_min, &by_min, &bx_max, &by_max);
        self.x_min = @floatFromInt(bx_min);
        self.y_min = @floatFromInt(by_min);
        self.x_max = @floatFromInt(bx_max);
        self.y_max = @floatFromInt(by_max);

        const span_x = @max(1.0, self.x_max - self.x_min);
        const span_y = @max(1.0, self.y_max - self.y_min);
        const nb_f: f32 = @floatFromInt(NUM_BANDS);

        var ci: u16 = 0;
        while (ci < g.curve_len) : (ci += 1) {
            const c = curves[g.curve_start + ci];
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
            sortBandByMaxX(curves, &self.h_bands[bi], g.curve_start);
            sortBandByMaxY(curves, &self.v_bands[bi], g.curve_start);
        }

        self.ready = true;
    }

    /// Evaluates analytical anti-aliased coverage in [0.0, 1.0] at em-space coordinate (em_x, em_y).
    pub fn evalCoverage(self: *const BandedGlyph, em_x: f32, em_y: f32, em_per_px: f32) f32 {
        return self.evalCoverageFromCurves(&font_data.CURVES, em_x, em_y, em_per_px);
    }

    pub fn evalCoverageFromCurves(
        self: *const BandedGlyph,
        curves: []const font_data.QuadCurve,
        em_x: f32,
        em_y: f32,
        em_per_px: f32,
    ) f32 {
        assert(self.ready);
        if (self.curve_len == 0) return 0.0;
        const pad = em_per_px * 1.25;
        if (em_x < self.x_min - pad or em_x > self.x_max + pad or
            em_y < self.y_min - pad or em_y > self.y_max + pad)
        {
            return 0.0;
        }

        const inv_em_px = 1.0 / @max(1.0, em_per_px);
        const h_cov = self.evalHorizontalBand(curves, em_x, em_y, inv_em_px);
        const v_cov = self.evalVerticalBand(curves, em_x, em_y, inv_em_px);
        const eff_v = if (h_cov == 0.0 and v_cov >= 0.5) @as(f32, 0.0) else v_cov;
        const eff_h = if (v_cov == 0.0 and h_cov >= 0.5) @as(f32, 0.0) else h_cov;
        return std.math.clamp((eff_h + eff_v) * 0.5, 0.0, 1.0);
    }

    /// Analytical small-size stem darkening + optional synthetic weight bias.
    /// Boosts sub-pixel stem contrast at 10-22px UI sizes while smoothly tapering to 0 at >= 32px.
    pub fn applyStemDarkening(cov: f32, px_height_phys: u16, stem_darkening: bool, weight_bias_px: f32) f32 {
        if (cov <= 0.0) return 0.0;
        var out = cov;
        if (stem_darkening and px_height_phys < 32) {
            const px_f: f32 = @floatFromInt(px_height_phys);
            // Smoothly taper darkening from ~0.18 at 10px down to 0.0 at 32px.
            const t = std.math.clamp((32.0 - px_f) / 22.0, 0.0, 1.0);
            const gamma = 1.0 - 0.24 * t;
            out = std.math.pow(f32, std.math.clamp(out, 0.0, 1.0), gamma);
        }
        if (weight_bias_px != 0.0) {
            // Subtle coverage contrast shift for synthetic weight hierarchy when no custom TTF is loaded.
            if (weight_bias_px > 0.0) {
                const boost = 1.0 + weight_bias_px * 1.4;
                out = std.math.clamp(out * boost, 0.0, 1.0);
            } else {
                const gamma = 1.0 + (-weight_bias_px) * 3.0;
                out = std.math.pow(f32, std.math.clamp(out, 0.0, 1.0), gamma);
            }
        }
        return std.math.clamp(out, 0.0, 1.0);
    }

    fn evalHorizontalBand(self: *const BandedGlyph, curves: []const font_data.QuadCurve, em_x: f32, em_y: f32, inv_em_px: f32) f32 {
        const span_y = @max(1.0, self.y_max - self.y_min);
        const nb_f: f32 = @floatFromInt(NUM_BANDS);
        const bf = @floor(((em_y - self.y_min) / span_y) * nb_f);
        const bi: usize = @min(NUM_BANDS - 1, @as(usize, @intFromFloat(@max(0.0, bf))));
        const band = &self.h_bands[bi];

        var xcov: f32 = 0.0;
        var i: u16 = 0;
        while (i < band.count) : (i += 1) {
            const c = curves[self.curve_start + band.indices[i]];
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
                const t = std.math.clamp(roots[0], 0.0, 1.0);
                const ax = (1.0 - t) * (1.0 - t) * p0x + 2.0 * (1.0 - t) * t * p1x + t * t * p2x;
                xcov += std.math.clamp(ax * inv_em_px + 0.5, 0.0, 1.0);
            }
            if ((code & 2) != 0) {
                const t = std.math.clamp(roots[1], 0.0, 1.0);
                const ax = (1.0 - t) * (1.0 - t) * p0x + 2.0 * (1.0 - t) * t * p1x + t * t * p2x;
                xcov -= std.math.clamp(ax * inv_em_px + 0.5, 0.0, 1.0);
            }
        }
        return std.math.clamp(@abs(xcov), 0.0, 1.0);
    }

    fn evalVerticalBand(self: *const BandedGlyph, curves: []const font_data.QuadCurve, em_x: f32, em_y: f32, inv_em_px: f32) f32 {
        const span_x = @max(1.0, self.x_max - self.x_min);
        const nb_f: f32 = @floatFromInt(NUM_BANDS);
        const bf = @floor(((em_x - self.x_min) / span_x) * nb_f);
        const bi: usize = @min(NUM_BANDS - 1, @as(usize, @intFromFloat(@max(0.0, bf))));
        const band = &self.v_bands[bi];

        var ycov: f32 = 0.0;
        var i: u16 = 0;
        while (i < band.count) : (i += 1) {
            const c = curves[self.curve_start + band.indices[i]];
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
                const t = std.math.clamp(roots[0], 0.0, 1.0);
                const ay = (1.0 - t) * (1.0 - t) * p0y + 2.0 * (1.0 - t) * t * p1y + t * t * p2y;
                ycov -= std.math.clamp(ay * inv_em_px + 0.5, 0.0, 1.0);
            }
            if ((code & 2) != 0) {
                const t = std.math.clamp(roots[1], 0.0, 1.0);
                const ay = (1.0 - t) * (1.0 - t) * p0y + 2.0 * (1.0 - t) * t * p1y + t * t * p2y;
                ycov += std.math.clamp(ay * inv_em_px + 0.5, 0.0, 1.0);
            }
        }
        return std.math.clamp(@abs(ycov), 0.0, 1.0);
    }
};

/// Static-capacity cache of band-indexed TrueType glyphs for printable ASCII + common typographic punctuation.
pub const BandedFontCache = struct {
    glyphs: [FACE_GLYPH_COUNT]BandedGlyph = @splat(.{}),
    bound_face_ptr: usize = 0,
    bound_face_rev: u64 = 0,

    pub fn reset(self: *BandedFontCache) void {
        for (&self.glyphs) |*g| g.ready = false;
        self.bound_face_ptr = 0;
        self.bound_face_rev = 0;
    }

    pub fn getOrBuild(self: *BandedFontCache, codepoint: u8) *const BandedGlyph {
        return self.getOrBuildFromFace(null, codepoint);
    }

    pub fn getOrBuildFromFace(self: *BandedFontCache, face_opt: ?*const TtfFace, codepoint: u8) *const BandedGlyph {
        return self.getOrBuildFromFaceCodepoint(face_opt, codepoint);
    }

    pub fn getOrBuildFromFaceCodepoint(self: *BandedFontCache, face_opt: ?*const TtfFace, codepoint: u21) *const BandedGlyph {
        const use_face = face_opt != null and face_opt.?.loaded;
        const fptr: usize = if (use_face) @intFromPtr(face_opt.?) else 0;
        const frev: u64 = if (use_face) face_opt.?.revision else 0;
        if (self.bound_face_ptr != fptr or self.bound_face_rev != frev) {
            for (&self.glyphs) |*g| g.ready = false;
            self.bound_face_ptr = fptr;
            self.bound_face_rev = frev;
        }
        const idx = codepointToFaceIndex(codepoint) orelse @as(usize, '?' - font_data.FIRST_CODEPOINT);
        if (!self.glyphs[idx].ready) {
            self.glyphs[idx].buildFromFaceCodepoint(face_opt, codepoint);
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
        self.rasterizeGlyphR8WithOptions(null, codepoint, px_height, out_pixels, stride, ax, ay, w, h, true, 0.0);
    }

    /// Rasterizes a glyph from either a loaded `TtfFace` or the bundled fallback face,
    /// with optional analytical stem darkening and synthetic weight bias.
    pub fn rasterizeGlyphR8WithOptions(
        self: *BandedFontCache,
        face_opt: ?*const TtfFace,
        codepoint: u8,
        px_height: u16,
        out_pixels: []u8,
        stride: u32,
        ax: u32,
        ay: u32,
        w: u32,
        h: u32,
        stem_darkening: bool,
        weight_bias_px: f32,
    ) void {
        self.rasterizeCodepointR8WithOptions(face_opt, codepoint, px_height, out_pixels, stride, ax, ay, w, h, stem_darkening, weight_bias_px);
    }

    pub const RasterizeError = error{
        InvalidDestinationBuffer,
        InvalidFontSize,
    };

    pub fn validateR8Destination(
        out_pixels: []const u8,
        stride: u32,
        ax: u32,
        ay: u32,
        w: u32,
        h: u32,
    ) RasterizeError!void {
        if (w == 0 or h == 0) return;
        const x_end = std.math.add(usize, @as(usize, ax), @as(usize, w)) catch return error.InvalidDestinationBuffer;
        if (x_end > @as(usize, stride)) return error.InvalidDestinationBuffer;
        const last_row = std.math.add(usize, @as(usize, ay), @as(usize, h - 1)) catch return error.InvalidDestinationBuffer;
        const last_row_off = std.math.mul(usize, last_row, @as(usize, stride)) catch return error.InvalidDestinationBuffer;
        const needed_end = std.math.add(usize, last_row_off, x_end) catch return error.InvalidDestinationBuffer;
        if (needed_end > out_pixels.len) return error.InvalidDestinationBuffer;
    }

    pub fn tryRasterizeCodepointR8WithOptions(
        self: *BandedFontCache,
        face_opt: ?*const TtfFace,
        codepoint: u21,
        px_height: u16,
        out_pixels: []u8,
        stride: u32,
        ax: u32,
        ay: u32,
        w: u32,
        h: u32,
        stem_darkening: bool,
        weight_bias_px: f32,
    ) RasterizeError!void {
        if (px_height < 3) return error.InvalidFontSize;
        try validateR8Destination(out_pixels, stride, ax, ay, w, h);
        if (w == 0 or h == 0) return;
        const bg = self.getOrBuildFromFaceCodepoint(face_opt, codepoint);
        if (bg.curve_len == 0) return;

        const use_face = face_opt != null and face_opt.?.loaded;
        const upem_i: i32 = if (use_face) face_opt.?.units_per_em else font_data.UNITS_PER_EM;
        const asc_i: i32 = if (use_face) face_opt.?.ascender else font_data.ASCENDER;
        const desc_i: i32 = if (use_face) face_opt.?.descender else font_data.DESCENDER;
        const curves: []const font_data.QuadCurve = if (use_face) face_opt.?.curveSlice() else &font_data.CURVES;

        const em_denom: f32 = if (use_face) @floatFromInt(upem_i) else @floatFromInt(asc_i - desc_i);
        const scale: f32 = @as(f32, @floatFromInt(px_height)) / @max(1.0, em_denom);
        const em_per_px: f32 = 1.0 / scale;
        const asc_f: f32 = if (use_face)
            faceBaselineTopEm(upem_i, asc_i)
        else
            @floatFromInt(asc_i);
        const x_origin: f32 = @min(0.0, bg.x_min) - em_per_px;

        var py: u32 = 0;
        while (py < h) : (py += 1) {
            const em_y = asc_f - (@as(f32, @floatFromInt(py)) + 0.5) * em_per_px;
            const row_off: usize = (@as(usize, ay) + @as(usize, py)) * @as(usize, stride) + @as(usize, ax);
            var px: u32 = 0;
            while (px < w) : (px += 1) {
                const em_x = x_origin + (@as(f32, @floatFromInt(px)) + 0.5) * em_per_px;
                const raw_cov = bg.evalCoverageFromCurves(curves, em_x, em_y, em_per_px);
                const cov = BandedGlyph.applyStemDarkening(raw_cov, px_height, stem_darkening, weight_bias_px);
                out_pixels[row_off + @as(usize, px)] = @intFromFloat(@round(cov * 255.0));
            }
        }
    }

    pub fn rasterizeCodepointR8WithOptions(
        self: *BandedFontCache,
        face_opt: ?*const TtfFace,
        codepoint: u21,
        px_height: u16,
        out_pixels: []u8,
        stride: u32,
        ax: u32,
        ay: u32,
        w: u32,
        h: u32,
        stem_darkening: bool,
        weight_bias_px: f32,
    ) void {
        self.tryRasterizeCodepointR8WithOptions(
            face_opt,
            codepoint,
            px_height,
            out_pixels,
            stride,
            ax,
            ay,
            w,
            h,
            stem_darkening,
            weight_bias_px,
        ) catch return;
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
        var prev_ch: ?u8 = null;
        for (text) |ch| {
            if (prev_ch) |p| {
                cursor_x += kernAdvanceForFace(null, p, ch, px_height);
            }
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
            prev_ch = ch;
        }
    }
};

/// Returns exact proportional pixel advance for a single ASCII character at `px_height`.
pub fn glyphAdvance(codepoint: u8, px_height: f32) f32 {
    return glyphAdvanceForFace(null, codepoint, px_height);
}

pub fn glyphAdvanceForFace(face_opt: ?*const TtfFace, codepoint: u8, px_height: f32) f32 {
    const ch: u8 = if (codepoint >= font_data.FIRST_CODEPOINT and codepoint <= font_data.LAST_CODEPOINT) codepoint else '?';
    if (face_opt) |f| {
        if (f.loaded) {
            const g = f.glyphRecord(ch);
            const upem: f32 = @floatFromInt(@as(i32, f.units_per_em));
            return @as(f32, @floatFromInt(g.advance)) * (px_height / @max(1.0, upem));
        }
    }
    const g = font_data.GLYPHS[ch - font_data.FIRST_CODEPOINT];
    const em_total: f32 = @floatFromInt(font_data.ASCENDER - font_data.DESCENDER);
    return @as(f32, @floatFromInt(g.advance)) * (px_height / em_total);
}

pub fn glyphAdvanceForFaceCodepoint(face_opt: ?*const TtfFace, codepoint: u21, px_height: f32) ?f32 {
    if (face_opt) |f| {
        if (f.loaded) {
            const g = f.glyphRecordCodepoint(codepoint) orelse return null;
            const upem: f32 = @floatFromInt(@as(i32, f.units_per_em));
            return @as(f32, @floatFromInt(g.advance)) * (px_height / @max(1.0, upem));
        }
    }
    if (codepoint >= font_data.FIRST_CODEPOINT and codepoint <= font_data.LAST_CODEPOINT) {
        return glyphAdvanceForFace(null, @intCast(codepoint), px_height);
    }
    return null;
}

/// Returns kerning adjustment in pixels between two characters for `face_opt` (or bundled face).
pub fn kernAdvanceForFace(face_opt: ?*const TtfFace, left: u8, right: u8, px_height: f32) f32 {
    if (left < font_data.FIRST_CODEPOINT or left > font_data.LAST_CODEPOINT) return 0.0;
    if (right < font_data.FIRST_CODEPOINT or right > font_data.LAST_CODEPOINT) return 0.0;
    if (face_opt) |f| {
        if (f.loaded) {
            const k_em = f.lookupKernEm(left, right);
            if (k_em == 0) return 0.0;
            const upem: f32 = @floatFromInt(@as(i32, f.units_per_em));
            return @as(f32, @floatFromInt(k_em)) * (px_height / @max(1.0, upem));
        }
    }
    const k_em = binarySearchKern(&BUILTIN_KERN_PAIRS, left, right);
    if (k_em == 0) return 0.0;
    const em_total: f32 = @floatFromInt(font_data.ASCENDER - font_data.DESCENDER);
    return @as(f32, @floatFromInt(k_em)) * (px_height / em_total);
}

/// Returns exact proportional pixel width of `text` at `px_height` (with kerning).
pub fn measureText(text: []const u8, px_height: f32) f32 {
    return measureTextForFace(null, text, px_height, true);
}

pub fn measureTextForFace(face_opt: ?*const TtfFace, text: []const u8, px_height: f32, kerning: bool) f32 {
    var total: f32 = 0.0;
    var prev_ch: ?u8 = null;
    for (text) |ch| {
        if (kerning) {
            if (prev_ch) |p| {
                total += kernAdvanceForFace(face_opt, p, ch, px_height);
            }
        }
        total += glyphAdvanceForFace(face_opt, ch, px_height);
        prev_ch = ch;
    }
    return total;
}

/// Computes the exact pixel bounding box (width, height) for rasterizing `codepoint` into an R8 atlas.
pub fn glyphPixelBox(codepoint: u8, px_height: u16) GlyphPixelBox {
    return glyphPixelBoxForFace(null, codepoint, px_height);
}

pub const GlyphPixelBox = struct { width: u16, height: u16, advance: f32 };

pub fn glyphPixelBoxForFace(face_opt: ?*const TtfFace, codepoint: u8, px_height: u16) GlyphPixelBox {
    return glyphPixelBoxForFaceCodepoint(face_opt, codepoint, px_height) orelse
        glyphPixelBoxForFaceCodepoint(face_opt, '?', px_height).?;
}

pub fn glyphPixelBoxForFaceCodepoint(face_opt: ?*const TtfFace, codepoint: u21, px_height: u16) ?GlyphPixelBox {
    const use_face = face_opt != null and face_opt.?.loaded;
    const g = if (use_face)
        (face_opt.?.glyphRecordCodepoint(codepoint) orelse return null)
    else if (codepoint >= font_data.FIRST_CODEPOINT and codepoint <= font_data.LAST_CODEPOINT)
        font_data.GLYPHS[@as(usize, @intCast(codepoint)) - font_data.FIRST_CODEPOINT]
    else
        return null;

    const em_denom: f32 = if (use_face)
        @floatFromInt(@as(i32, face_opt.?.units_per_em))
    else
        @floatFromInt(font_data.ASCENDER - font_data.DESCENDER);
    const scale: f32 = @as(f32, @floatFromInt(px_height)) / @max(1.0, em_denom);
    const adv: f32 = @as(f32, @floatFromInt(g.advance)) * scale;
    if (g.curve_len == 0) {
        return .{ .width = 2, .height = px_height, .advance = adv };
    }
    const min_x: f32 = @min(0.0, @as(f32, @floatFromInt(g.x_min)));
    const max_x: f32 = @max(@as(f32, @floatFromInt(g.advance)), @as(f32, @floatFromInt(g.x_max)));
    const w_f = @ceil((max_x - min_x) * scale) + 2.0;
    const w: u16 = @intCast(@max(4, @min(256, @as(u32, @intFromFloat(w_f)))));
    var h: u16 = px_height;
    if (use_face) {
        const base_top = faceBaselineTopEm(face_opt.?.units_per_em, face_opt.?.ascender);
        const ymin_f: f32 = @floatFromInt(g.y_min);
        const req_h_f = @ceil((base_top - ymin_f) * scale) + 1.0;
        if (req_h_f > @as(f32, @floatFromInt(px_height))) {
            h = @intCast(@min(256, @as(u32, @intFromFloat(req_h_f))));
        }
    }
    return .{ .width = w, .height = h, .advance = adv };
}

fn faceBaselineTopEm(upem_i: i32, asc_i: i32) f32 {
    const upem_f: f32 = @floatFromInt(upem_i);
    return std.math.clamp(@as(f32, @floatFromInt(asc_i)), upem_f * 0.72, upem_f * 0.80);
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

fn sortBandByMaxX(curves: []const font_data.QuadCurve, band: *Band, curve_start: u16) void {
    var i: usize = 1;
    while (i < band.count) : (i += 1) {
        const key = band.indices[i];
        const kc = curves[curve_start + key];
        const kmax = @max(kc.x0, @max(kc.cx, kc.x1));
        var j: usize = i;
        while (j > 0) {
            const pc = curves[curve_start + band.indices[j - 1]];
            const pmax = @max(pc.x0, @max(pc.cx, pc.x1));
            if (pmax >= kmax) break;
            band.indices[j] = band.indices[j - 1];
            j -= 1;
        }
        band.indices[j] = key;
    }
}

fn sortBandByMaxY(curves: []const font_data.QuadCurve, band: *Band, curve_start: u16) void {
    var i: usize = 1;
    while (i < band.count) : (i += 1) {
        const key = band.indices[i];
        const kc = curves[curve_start + key];
        const kmax = @max(kc.y0, @max(kc.cy, kc.y1));
        var j: usize = i;
        while (j > 0) {
            const pc = curves[curve_start + band.indices[j - 1]];
            const pmax = @max(pc.y0, @max(pc.cy, pc.y1));
            if (pmax >= kmax) break;
            band.indices[j] = band.indices[j - 1];
            j -= 1;
        }
        band.indices[j] = key;
    }
}

/// Builds a minimal valid TrueType binary in `out` with two simple square glyphs ('A' gid 1, 'V' gid 2)
/// and a Format 0 `kern` pair ('A','V') = -120 em, for deterministic zero-I/O unit tests.
pub fn buildSyntheticTestTtf(out: []u8) usize {
    @memset(out, 0);
    const num_tables: u16 = 8;
    std.mem.writeInt(u32, out[0..4], 0x00010000, .big);
    std.mem.writeInt(u16, out[4..6], num_tables, .big);

    // Table payloads placed sequentially after 12 + 8*16 = 140 bytes.
    var cursor: usize = 140;
    const writeDir = struct {
        fn put(buf: []u8, idx: usize, tag: *const [4]u8, off: usize, len: usize) void {
            const d = 12 + idx * 16;
            @memcpy(buf[d..][0..4], tag);
            std.mem.writeInt(u32, buf[d + 8 ..][0..4], @intCast(off), .big);
            std.mem.writeInt(u32, buf[d + 12 ..][0..4], @intCast(len), .big);
        }
    }.put;

    // 0: head (54 bytes): upem=1000, indexToLocFormat=0 (short)
    const head_off = cursor;
    std.mem.writeInt(u16, out[head_off + 18 ..][0..2], 1000, .big);
    std.mem.writeInt(i16, out[head_off + 50 ..][0..2], 0, .big);
    writeDir(out, 0, "head", head_off, 54);
    cursor += 56;

    // 1: maxp (6 bytes): numGlyphs = 3 (0=.notdef, 1='A', 2='V')
    const maxp_off = cursor;
    std.mem.writeInt(u32, out[maxp_off..][0..4], 0x00010000, .big);
    std.mem.writeInt(u16, out[maxp_off + 4 ..][0..2], 3, .big);
    writeDir(out, 1, "maxp", maxp_off, 6);
    cursor += 8;

    // 2: hhea (36 bytes): asc=1100, desc=-300 (span 1400 > upem 1000, like Segoe UI), gap=0, numHMetrics=3
    const hhea_off = cursor;
    std.mem.writeInt(i16, out[hhea_off + 4 ..][0..2], 1100, .big);
    std.mem.writeInt(i16, out[hhea_off + 6 ..][0..2], -300, .big);
    std.mem.writeInt(u16, out[hhea_off + 34 ..][0..2], 3, .big);
    writeDir(out, 2, "hhea", hhea_off, 36);
    cursor += 36;

    // 3: hmtx (3 * 4 = 12 bytes)
    const hmtx_off = cursor;
    std.mem.writeInt(u16, out[hmtx_off + 0 ..][0..2], 500, .big); // gid 0
    std.mem.writeInt(u16, out[hmtx_off + 4 ..][0..2], 650, .big); // gid 1 ('A')
    std.mem.writeInt(u16, out[hmtx_off + 8 ..][0..2], 620, .big); // gid 2 ('V')
    writeDir(out, 3, "hmtx", hmtx_off, 12);
    cursor += 12;

    // 4: cmap (Format 4 with 3 segments: 'A'->1, 'V'->2, 0xFFFF sentinel)
    const cmap_off = cursor;
    std.mem.writeInt(u16, out[cmap_off + 0 ..][0..2], 0, .big); // version
    std.mem.writeInt(u16, out[cmap_off + 2 ..][0..2], 1, .big); // numTables
    std.mem.writeInt(u16, out[cmap_off + 4 ..][0..2], 3, .big); // platform Windows
    std.mem.writeInt(u16, out[cmap_off + 6 ..][0..2], 1, .big); // Unicode BMP
    std.mem.writeInt(u32, out[cmap_off + 8 ..][0..4], 12, .big); // subtable offset
    const sub = cmap_off + 12;
    const seg_cnt: u16 = 3;
    const seg_x2: u16 = seg_cnt * 2;
    const sub_len: u16 = 14 + seg_x2 * 4 + 2;
    std.mem.writeInt(u16, out[sub + 0 ..][0..2], 4, .big); // format 4
    std.mem.writeInt(u16, out[sub + 2 ..][0..2], sub_len, .big);
    std.mem.writeInt(u16, out[sub + 6 ..][0..2], seg_x2, .big);
    // endCodes: 'A'(65), 'V'(86), 0xFFFF
    std.mem.writeInt(u16, out[sub + 14 ..][0..2], 'A', .big);
    std.mem.writeInt(u16, out[sub + 16 ..][0..2], 'V', .big);
    std.mem.writeInt(u16, out[sub + 18 ..][0..2], 0xFFFF, .big);
    // reservedPad = 0 at sub+20
    // startCodes: 'A', 'V', 0xFFFF
    const st = sub + 22;
    std.mem.writeInt(u16, out[st + 0 ..][0..2], 'A', .big);
    std.mem.writeInt(u16, out[st + 2 ..][0..2], 'V', .big);
    std.mem.writeInt(u16, out[st + 4 ..][0..2], 0xFFFF, .big);
    // idDeltas: (1 - 65) = -64, (2 - 86) = -84, 1
    const dl = st + 6;
    std.mem.writeInt(i16, out[dl + 0 ..][0..2], 1 - @as(i16, 'A'), .big);
    std.mem.writeInt(i16, out[dl + 2 ..][0..2], 2 - @as(i16, 'V'), .big);
    std.mem.writeInt(i16, out[dl + 4 ..][0..2], 1, .big);
    // idRangeOffsets: all 0
    const cmap_len = 12 + sub_len;
    writeDir(out, 4, "cmap", cmap_off, cmap_len);
    cursor += cmap_len + (cmap_len & 1);

    // 5: glyf (gid 0 empty; gid 1 = simple 4-point square [50..550, 0..700]; gid 2 = same)
    const glyf_off = cursor;
    // Simple glyph: 10B header + 2B endPts + 2B instrLen + 4B flags + 8B x + 8B y = 34 bytes
    const writeSquareGlyph = struct {
        fn put(buf: []u8, off: usize) void {
            std.mem.writeInt(i16, buf[off + 0 ..][0..2], 1, .big); // 1 contour
            std.mem.writeInt(i16, buf[off + 2 ..][0..2], 50, .big); // xmin
            std.mem.writeInt(i16, buf[off + 4 ..][0..2], 0, .big); // ymin
            std.mem.writeInt(i16, buf[off + 6 ..][0..2], 550, .big); // xmax
            std.mem.writeInt(i16, buf[off + 8 ..][0..2], 700, .big); // ymax
            std.mem.writeInt(u16, buf[off + 10 ..][0..2], 3, .big); // endPt = 3 (4 pts)
            std.mem.writeInt(u16, buf[off + 12 ..][0..2], 0, .big); // instrLen = 0
            // 4 on-curve points using 16-bit deltas (flag = 0x01)
            buf[off + 14] = 0x01;
            buf[off + 15] = 0x01;
            buf[off + 16] = 0x01;
            buf[off + 17] = 0x01;
            // dx: +50, +500, 0, -500 -> x = 50, 550, 550, 50
            std.mem.writeInt(i16, buf[off + 18 ..][0..2], 50, .big);
            std.mem.writeInt(i16, buf[off + 20 ..][0..2], 500, .big);
            std.mem.writeInt(i16, buf[off + 22 ..][0..2], 0, .big);
            std.mem.writeInt(i16, buf[off + 24 ..][0..2], -500, .big);
            // dy: 0, 0, +700, 0 -> y = 0, 0, 700, 700
            std.mem.writeInt(i16, buf[off + 26 ..][0..2], 0, .big);
            std.mem.writeInt(i16, buf[off + 28 ..][0..2], 0, .big);
            std.mem.writeInt(i16, buf[off + 30 ..][0..2], 700, .big);
            std.mem.writeInt(i16, buf[off + 32 ..][0..2], 0, .big);
        }
    }.put;
    writeSquareGlyph(out, glyf_off);
    writeSquareGlyph(out, glyf_off + 34);
    writeDir(out, 5, "glyf", glyf_off, 68);
    cursor += 68;

    // 6: loca (short format: 4 u16 entries = 8 bytes -> offsets / 2: 0, 0, 17, 34)
    const loca_off = cursor;
    std.mem.writeInt(u16, out[loca_off + 0 ..][0..2], 0, .big);
    std.mem.writeInt(u16, out[loca_off + 2 ..][0..2], 0, .big);
    std.mem.writeInt(u16, out[loca_off + 4 ..][0..2], 17, .big);
    std.mem.writeInt(u16, out[loca_off + 6 ..][0..2], 34, .big);
    writeDir(out, 6, "loca", loca_off, 8);
    cursor += 8;

    // 7: kern (Format 0, 1 pair: gid 1 ('A') + gid 2 ('V') => -120)
    const kern_off = cursor;
    std.mem.writeInt(u16, out[kern_off + 0 ..][0..2], 0, .big); // version 0
    std.mem.writeInt(u16, out[kern_off + 2 ..][0..2], 1, .big); // 1 subtable
    std.mem.writeInt(u16, out[kern_off + 4 ..][0..2], 0, .big); // subtable version
    std.mem.writeInt(u16, out[kern_off + 6 ..][0..2], 20, .big); // subtable length = 14 + 6
    std.mem.writeInt(u16, out[kern_off + 8 ..][0..2], 0x0001, .big); // format 0, horizontal
    std.mem.writeInt(u16, out[kern_off + 10 ..][0..2], 1, .big); // nPairs = 1
    std.mem.writeInt(u16, out[kern_off + 18 ..][0..2], 1, .big); // left gid = 1 ('A')
    std.mem.writeInt(u16, out[kern_off + 20 ..][0..2], 2, .big); // right gid = 2 ('V')
    std.mem.writeInt(i16, out[kern_off + 22 ..][0..2], -120, .big); // value = -120 em
    writeDir(out, 7, "kern", kern_off, 24);
    cursor += 24;

    return cursor;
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

test "zero-io ttf slice parser loads cmap, glyf, hmtx, kern and rejects malformed bytes safely" {
    const gpa = std.testing.allocator;
    const face = try gpa.create(TtfFace);
    defer gpa.destroy(face);
    face.reset();

    var ttf_buf: [512]u8 = undefined;
    const ttf_len = buildSyntheticTestTtf(&ttf_buf);
    try face.loadFromSlice(ttf_buf[0..ttf_len]);
    try std.testing.expect(face.loaded);
    try std.testing.expectEqual(@as(i16, 1000), face.units_per_em);
    try std.testing.expectEqual(@as(u16, 650), face.glyphRecord('A').advance);
    try std.testing.expectEqual(@as(u16, 620), face.glyphRecord('V').advance);
    try std.testing.expectEqual(@as(u16, 4), face.glyphRecord('A').curve_len);
    try std.testing.expectEqual(@as(i16, -120), face.lookupKernEm('A', 'V'));

    // Kerning reduces "AV" width relative to unkerned measurement.
    const w_kerned = measureTextForFace(face, "AV", 20.0, true);
    const w_unkerned = measureTextForFace(face, "AV", 20.0, false);
    try std.testing.expect(w_kerned < w_unkerned - 1.5);

    // Built-in fallback kerning also tightens "AV".
    const fb_kerned = measureTextForFace(null, "AV", 20.0, true);
    const fb_unkerned = measureTextForFace(null, "AV", 20.0, false);
    try std.testing.expect(fb_kerned < fb_unkerned - 0.5);

    // Analytical stem darkening boosts mid-gray coverage at small UI sizes (12px) and tapers off at 36px.
    const boosted = BandedGlyph.applyStemDarkening(0.5, 12, true, 0.0);
    const large = BandedGlyph.applyStemDarkening(0.5, 36, true, 0.0);
    try std.testing.expect(boosted > 0.55);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), large, 1e-4);

    // Malformed/truncated buffers return clean errors without mutating existing loaded state.
    try std.testing.expectError(error.InvalidHeader, face.loadFromSlice("short"));
    try std.testing.expectError(error.UnsupportedFormat, face.loadFromSlice("OTTO\x00\x01\x00\x00\x00\x00\x00\x00"));
    try std.testing.expect(face.loaded);
}

test "TTF: midpointI32 and transformPointF2Dot14 guard against i32 overflow and out-of-i16 coordinates" {
    try std.testing.expectEqual(@as(i32, 20000), midpointI32(20000, 20000));
    try std.testing.expectEqual(@as(i32, -20000), midpointI32(-20000, -20000));
    try std.testing.expectError(error.InvalidTableBounds, transformPointF2Dot14(20000, 0, .{ 16384, 0, 0, 16384 }, 20000, 0));
    const box: GlyphPixelBox = glyphPixelBox('A', 16);
    try std.testing.expect(box.width > 0 and box.height > 0);
}

test "TTF: 4-level composite leaf and point-matched compound components do not fail extraction" {
    const gpa = std.testing.allocator;
    const curves = try gpa.alloc(font_data.QuadCurve, MAX_FACE_CURVES);
    defer gpa.free(curves);

    // Build glyf with:
    // gid 0: simple 4-point square (34 bytes)
    // gid 1: compound referencing gid 0 (depth 3 -> leaf at depth 4) (18 bytes)
    // gid 2: compound referencing gid 1 (depth 2) (18 bytes)
    // gid 3: compound referencing gid 2 (depth 1) (18 bytes)
    // gid 4: compound referencing gid 3 (depth 0) (18 bytes)
    // gid 5: compound with 1 point-matched (!args_are_xy) component + 1 xy component referencing gid 0 (26 bytes)
    var glyf: [256]u8 = @splat(0);
    var loca: [14]u8 = @splat(0); // 7 short entries (num_glyphs = 6)

    // gid 0 at 0..34
    std.mem.writeInt(i16, glyf[0..2], 1, .big); // numContours = 1
    std.mem.writeInt(i16, glyf[2..4], 0, .big);
    std.mem.writeInt(i16, glyf[4..6], 0, .big);
    std.mem.writeInt(i16, glyf[6..8], 500, .big);
    std.mem.writeInt(i16, glyf[8..10], 700, .big);
    std.mem.writeInt(u16, glyf[10..12], 3, .big); // endPtsOfContours[0] = 3
    std.mem.writeInt(u16, glyf[12..14], 0, .big); // instructionLength = 0
    glyf[14] = 0x01;
    glyf[15] = 0x01;
    glyf[16] = 0x01;
    glyf[17] = 0x01;
    std.mem.writeInt(i16, glyf[18..20], 0, .big);
    std.mem.writeInt(i16, glyf[20..22], 500, .big);
    std.mem.writeInt(i16, glyf[22..24], 0, .big);
    std.mem.writeInt(i16, glyf[24..26], -500, .big);
    std.mem.writeInt(i16, glyf[26..28], 0, .big);
    std.mem.writeInt(i16, glyf[28..30], 0, .big);
    std.mem.writeInt(i16, glyf[30..32], 700, .big);
    std.mem.writeInt(i16, glyf[32..34], 0, .big);

    var off: usize = 34;
    var offs: [7]usize = undefined;
    offs[0] = 0;
    offs[1] = off;

    // gid 1..4: each 18 bytes (10-byte header + 2-byte flags + 2-byte gid + 4-byte i16 xy)
    var ref_gid: u16 = 0;
    while (ref_gid < 4) : (ref_gid += 1) {
        std.mem.writeInt(i16, glyf[off..][0..2], -1, .big);
        std.mem.writeInt(i16, glyf[off + 6 ..][0..2], 500, .big);
        std.mem.writeInt(i16, glyf[off + 8 ..][0..2], 700, .big);
        std.mem.writeInt(u16, glyf[off + 10 ..][0..2], 0x0003, .big); // ARGS_ARE_WORDS | ARGS_ARE_XY
        std.mem.writeInt(u16, glyf[off + 12 ..][0..2], ref_gid, .big);
        std.mem.writeInt(i16, glyf[off + 14 ..][0..2], 10, .big);
        std.mem.writeInt(i16, glyf[off + 16 ..][0..2], 0, .big);
        off += 18;
        offs[ref_gid + 2] = off;
    }

    // gid 5: point-matched component (flags=0x0020 MORE_COMPONENTS, !args_are_xy, byte args) + xy component (flags=0x0003)
    std.mem.writeInt(i16, glyf[off..][0..2], -1, .big);
    std.mem.writeInt(i16, glyf[off + 6 ..][0..2], 500, .big);
    std.mem.writeInt(i16, glyf[off + 8 ..][0..2], 700, .big);
    std.mem.writeInt(u16, glyf[off + 10 ..][0..2], 0x0020, .big); // MORE_COMPONENTS, !args_are_xy
    std.mem.writeInt(u16, glyf[off + 12 ..][0..2], 0, .big);
    glyf[off + 14] = 0;
    glyf[off + 15] = 0;
    std.mem.writeInt(u16, glyf[off + 16 ..][0..2], 0x0003, .big); // ARGS_ARE_WORDS | ARGS_ARE_XY
    std.mem.writeInt(u16, glyf[off + 18 ..][0..2], 0, .big);
    std.mem.writeInt(i16, glyf[off + 20 ..][0..2], 0, .big);
    std.mem.writeInt(i16, glyf[off + 22 ..][0..2], 0, .big);
    off += 24;
    offs[6] = off;

    for (offs, 0..) |o, idx| {
        std.mem.writeInt(u16, loca[idx * 2 ..][0..2], @intCast(o / 2), .big);
    }

    var count: u32 = 0;
    var xmin: i16 = 0;
    var ymin: i16 = 0;
    var xmax: i16 = 0;
    var ymax: i16 = 0;

    // 4-level composite (gid 4 -> 3 -> 2 -> 1 -> leaf gid 0 at depth 4) must succeed.
    try extractGlyphCurves(&loca, glyf[0..off], false, 6, 4, 0, 0, .{ 16384, 0, 0, 16384 }, curves[0..MAX_FACE_CURVES], &count, &xmin, &ymin, &xmax, &ymax, 0);
    try std.testing.expectEqual(@as(u32, 4), count);

    // Point-matched component in gid 5 (!args_are_xy) fails closed with error.UnsupportedFormat so point-matched cycles cannot bypass depth/cycle checks.
    count = 0;
    try std.testing.expectError(
        error.UnsupportedFormat,
        extractGlyphCurves(&loca, glyf[0..off], false, 6, 5, 0, 0, .{ 16384, 0, 0, 16384 }, curves[0..MAX_FACE_CURVES], &count, &xmin, &ymin, &xmax, &ymax, 0),
    );
}

test "TTF: loadFromSlice rejects malformed cmap format-4 idRangeOffset and truncated loca table" {
    const gpa = std.testing.allocator;
    const face = try gpa.create(TtfFace);
    defer gpa.destroy(face);
    face.reset();

    var base_ttf: [512]u8 = undefined;
    const ttf_len = buildSyntheticTestTtf(&base_ttf);

    // 1. Out-of-bounds format-4 idRangeOffset (0xFFFF) must fail up front.
    var bad_cmap = base_ttf;
    const cmap_dir_off = 12 + 4 * 16;
    const cmap_off = std.mem.readInt(u32, bad_cmap[cmap_dir_off + 8 ..][0..4], .big);
    const sub_off = cmap_off + 12;
    const range_off = sub_off + 14 + 6 + 2 + 6 + 6; // first segment idRangeOffset
    std.mem.writeInt(u16, bad_cmap[range_off..][0..2], 0xFFFF, .big);
    try std.testing.expectError(error.InvalidTableBounds, face.loadFromSlice(bad_cmap[0..ttf_len]));
    try std.testing.expect(!face.loaded);

    // 2. Truncated short loca table (4 bytes instead of (3 + 1) * 2 = 8 bytes) must fail up front.
    var bad_loca = base_ttf;
    const loca_dir_off = 12 + 6 * 16;
    std.mem.writeInt(u32, bad_loca[loca_dir_off + 12 ..][0..4], 4, .big);
    try std.testing.expectError(error.InvalidTableBounds, face.loadFromSlice(bad_loca[0..ttf_len]));
    try std.testing.expect(!face.loaded);

    // 3. Unordered or overlapping format-4 cmap segments (segment 1 startCode <= segment 0 endCode) must fail up front.
    var unordered_cmap = base_ttf;
    const st_off = sub_off + 22;
    std.mem.writeInt(u16, unordered_cmap[st_off + 2 ..][0..2], 'A', .big);
    try std.testing.expectError(error.InvalidTableBounds, face.loadFromSlice(unordered_cmap[0..ttf_len]));
    try std.testing.expect(!face.loaded);
}

test "BandedFontCache validates R8 destination buffer bounds before writing" {
    const gpa = std.testing.allocator;
    const cache = try gpa.create(BandedFontCache);
    defer gpa.destroy(cache);
    cache.reset();

    var sentinel_buf: [64]u8 = @splat(0xAA);
    // Stride smaller than ax + w
    try std.testing.expectError(
        error.InvalidDestinationBuffer,
        cache.tryRasterizeCodepointR8WithOptions(null, 'A', 16, &sentinel_buf, 8, 4, 0, 8, 4, true, 0.0),
    );
    // Destination slice too small for (ay + h) * stride
    try std.testing.expectError(
        error.InvalidDestinationBuffer,
        cache.tryRasterizeCodepointR8WithOptions(null, 'A', 16, &sentinel_buf, 16, 0, 2, 8, 4, true, 0.0),
    );
    // Integer overflow in ay + h
    try std.testing.expectError(
        error.InvalidDestinationBuffer,
        cache.tryRasterizeCodepointR8WithOptions(null, 'A', 16, &sentinel_buf, 16, 0, std.math.maxInt(u32), 4, 4, true, 0.0),
    );
    // Buffer must be completely untouched on rejected calls.
    for (sentinel_buf) |b| try std.testing.expectEqual(@as(u8, 0xAA), b);

    // Valid bounded call succeeds.
    try cache.tryRasterizeCodepointR8WithOptions(null, 'A', 16, &sentinel_buf, 8, 0, 0, 8, 8, true, 0.0);
}

test "validateCmapTable deduplicates shared subtables and bounds unique subtable count" {
    var dup_buf: [4 + 40 * 8 + 24]u8 = @splat(0);
    std.mem.writeInt(u16, dup_buf[2..4], 40, .big);
    const shared_off: u32 = 4 + 40 * 8;
    for (0..40) |idx| {
        const roff = 4 + idx * 8;
        std.mem.writeInt(u16, dup_buf[roff..][0..2], 3, .big);
        std.mem.writeInt(u16, dup_buf[roff + 2 ..][0..2], 1, .big);
        std.mem.writeInt(u32, dup_buf[roff + 4 ..][0..4], shared_off, .big);
    }
    std.mem.writeInt(u16, dup_buf[shared_off..][0..2], 4, .big);
    std.mem.writeInt(u16, dup_buf[shared_off + 2 ..][0..2], 24, .big);
    std.mem.writeInt(u16, dup_buf[shared_off + 6 ..][0..2], 2, .big);
    std.mem.writeInt(u16, dup_buf[shared_off + 14 ..][0..2], 0xFFFF, .big);
    std.mem.writeInt(u16, dup_buf[shared_off + 18 ..][0..2], 0xFFFF, .big);
    try validateCmapTable(&dup_buf);

    var uniq_buf: [4 + 33 * 8 + 33 * 24]u8 = @splat(0);
    std.mem.writeInt(u16, uniq_buf[2..4], 33, .big);
    for (0..33) |idx| {
        const roff = 4 + idx * 8;
        const soff: u32 = @intCast(4 + 33 * 8 + idx * 24);
        std.mem.writeInt(u16, uniq_buf[roff..][0..2], 3, .big);
        std.mem.writeInt(u16, uniq_buf[roff + 2 ..][0..2], 1, .big);
        std.mem.writeInt(u32, uniq_buf[roff + 4 ..][0..4], soff, .big);
        std.mem.writeInt(u16, uniq_buf[soff..][0..2], 4, .big);
        std.mem.writeInt(u16, uniq_buf[soff + 2 ..][0..2], 24, .big);
        std.mem.writeInt(u16, uniq_buf[soff + 6 ..][0..2], 2, .big);
        std.mem.writeInt(u16, uniq_buf[soff + 14 ..][0..2], 0xFFFF, .big);
        std.mem.writeInt(u16, uniq_buf[soff + 18 ..][0..2], 0xFFFF, .big);
    }
    try std.testing.expectError(error.InvalidTableBounds, validateCmapTable(&uniq_buf));
}
