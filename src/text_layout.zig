const std = @import("std");
const assert = std.debug.assert;
const atlas_mod = @import("atlas.zig");
const instance = @import("instance.zig");
const theme = @import("theme.zig");

pub const MAX_LINES: u32 = 256;

pub const ShapedLine = struct {
    start_byte: u32 = 0,
    end_byte: u32 = 0,
    width: f32 = 0.0,
    y_offset: f32 = 0.0,
};

/// Static-capacity multi-line UTF-8 word-wrapping text layout engine.
/// Uses `GlyphAtlas.measureCodepoint` / `decodeOneUtf8` so multi-byte UTF-8 sequences
/// never split mid-codepoint and proportional widths match rendered glyphs.
/// Zero recursion, zero heap allocations after startup.
pub const TextBlock = struct {
    lines: [MAX_LINES]ShapedLine = @splat(.{}),
    line_count: u32 = 0,
    max_line_width: f32 = 0.0,
    total_height: f32 = 0.0,
    px_height: u16 = 14,
    line_height: f32 = 20.0,

    pub fn layoutText(
        self: *TextBlock,
        text: []const u8,
        px_height: u16,
        line_height_mult: f32,
        max_width: f32,
    ) void {
        self.layoutTextWeighted(null, text, px_height, .regular, line_height_mult, max_width);
    }

    /// Word-wraps UTF-8 `text` using proportional codepoint advances from `ga_opt` (or the default face).
    pub fn layoutTextWeighted(
        self: *TextBlock,
        ga_opt: ?*const atlas_mod.GlyphAtlas,
        text: []const u8,
        px_height: u16,
        weight: atlas_mod.FontWeight,
        line_height_mult: f32,
        max_width: f32,
    ) void {
        assert(px_height >= 6 and px_height <= 96);
        assert(std.math.isFinite(line_height_mult) and line_height_mult >= 1.0);
        assert(std.math.isFinite(max_width) and max_width > 0.0);

        self.line_count = 0;
        self.max_line_width = 0.0;
        self.px_height = px_height;
        self.line_height = @as(f32, @floatFromInt(px_height)) * line_height_mult;

        var pos: usize = 0;
        while (pos < text.len and self.line_count < MAX_LINES) {
            const line_start = pos;
            var last_space: ?usize = null;
            var width_at_space: f32 = 0.0;
            var line_w: f32 = 0.0;
            var cp_count: u32 = 0;

            while (pos < text.len) {
                const step = atlas_mod.decodeOneUtf8(text[pos..]);
                if (step.len == 0) break;
                if (step.cp == '\n') break;

                const cw = if (ga_opt) |ga|
                    ga.measureWidthWeighted(text[pos .. pos + step.len], px_height, weight)
                else
                    atlas_mod.GlyphAtlas.measureCodepoint(step.cp, px_height);

                if (step.cp == ' ') {
                    last_space = pos;
                    width_at_space = line_w;
                }

                if (cp_count > 0 and line_w + cw > max_width) {
                    if (last_space) |sp| {
                        if (sp > line_start) {
                            pos = sp;
                            line_w = width_at_space;
                        }
                    }
                    break;
                }

                line_w += cw;
                pos += step.len;
                cp_count += 1;
            }

            const line_end = pos;
            const y_off: f32 = @as(f32, @floatFromInt(self.line_count)) * self.line_height;

            self.lines[self.line_count] = .{
                .start_byte = @intCast(line_start),
                .end_byte = @intCast(line_end),
                .width = line_w,
                .y_offset = y_off,
            };
            self.line_count += 1;
            if (line_w > self.max_line_width) self.max_line_width = line_w;

            // Advance past newline or wrapping space.
            if (pos < text.len and (text[pos] == '\n' or text[pos] == ' ')) {
                pos += 1;
            }
        }

        self.total_height = @as(f32, @floatFromInt(self.line_count)) * self.line_height;
    }

    /// Maps a local (x, y) point inside the text block back to a byte offset for caret placement.
    pub fn caretFromPoint(self: *const TextBlock, x: f32, y: f32) u32 {
        if (self.line_count == 0) return 0;
        const line_i_f = @floor(@max(0.0, y) / @max(1.0, self.line_height));
        const line_idx: u32 = @min(self.line_count - 1, @as(u32, @intFromFloat(line_i_f)));
        const line = self.lines[line_idx];
        const line_len = line.end_byte - line.start_byte;
        if (line_len == 0 or line.width <= 0.0) return line.start_byte;
        const ratio = std.math.clamp(x / line.width, 0.0, 1.0);
        const col: u32 = @min(line_len, @as(u32, @intFromFloat(@round(ratio * @as(f32, @floatFromInt(line_len))))));
        return line.start_byte + col;
    }

    /// Maps a local (x, y) point inside `text` to an exact UTF-8 codepoint boundary byte offset.
    pub fn caretFromPointInText(self: *const TextBlock, text: []const u8, x: f32, y: f32) u32 {
        if (self.line_count == 0) return 0;
        const line_i_f = @floor(@max(0.0, y) / @max(1.0, self.line_height));
        const line_idx: u32 = @min(self.line_count - 1, @as(u32, @intFromFloat(line_i_f)));
        const line = self.lines[line_idx];
        if (x <= 0.0) return line.start_byte;
        const end_b: usize = @min(@as(usize, line.end_byte), text.len);
        var pos: usize = @min(@as(usize, line.start_byte), end_b);
        var acc: f32 = 0.0;
        while (pos < end_b) {
            const step = atlas_mod.decodeOneUtf8(text[pos..end_b]);
            if (step.len == 0) break;
            const cw = atlas_mod.GlyphAtlas.measureCodepoint(step.cp, self.px_height);
            if (x < acc + cw * 0.5) return @intCast(pos);
            acc += cw;
            pos += step.len;
        }
        return @intCast(end_b);
    }

    /// Emits glyph `Instance` records for all laid-out lines into `out_instances`.
    pub fn emitInstances(
        self: *const TextBlock,
        ga: *atlas_mod.GlyphAtlas,
        text: []const u8,
        origin_x: f32,
        origin_y: f32,
        color: theme.Color,
        clip_rect: ?[4]f32,
        out_instances: []instance.Instance,
        out_count: *u32,
    ) !void {
        var i: u32 = 0;
        while (i < self.line_count) : (i += 1) {
            const line = self.lines[i];
            try ga.emitText(
                out_instances,
                out_count,
                text[line.start_byte..line.end_byte],
                origin_x,
                origin_y + line.y_offset,
                self.px_height,
                color,
                clip_rect,
            );
        }
    }
};

test "text block wraps UTF-8 paragraphs proportionally without splitting multi-byte codepoints" {
    var tb: TextBlock = .{};
    const sample = "Deterministic zero allocation UI layout engine\nLine two wraps here";
    tb.layoutText(sample, 14, 1.4, 180.0);

    try std.testing.expect(tb.line_count >= 3);
    try std.testing.expect(tb.max_line_width <= 180.1);
    try std.testing.expect(tb.total_height > 40.0);

    // Point at top-left resolves to byte 0.
    try std.testing.expectEqual(@as(u32, 0), tb.caretFromPoint(0.0, 2.0));
    // Point on second line resolves to a byte past line 0.
    const c2 = tb.caretFromPoint(10.0, tb.line_height + 2.0);
    try std.testing.expect(c2 >= tb.lines[1].start_byte);

    // Multi-byte UTF-8 punctuation (em-dashes and curly quotes) must never split mid-codepoint.
    const utf8_sample = "“Alpha”—“Beta”—“Gamma”—“Delta”";
    tb.layoutText(utf8_sample, 14, 1.4, 52.0);
    try std.testing.expect(tb.line_count >= 2);
    var li: u32 = 0;
    while (li < tb.line_count) : (li += 1) {
        const seg = utf8_sample[tb.lines[li].start_byte..tb.lines[li].end_byte];
        try std.testing.expect(std.unicode.utf8ValidateSlice(seg));
    }
    const exact_caret = tb.caretFromPointInText(utf8_sample, 20.0, 2.0);
    try std.testing.expect(std.unicode.utf8ValidateSlice(utf8_sample[0..exact_caret]));
}
