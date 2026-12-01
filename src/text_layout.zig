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

/// Static-capacity multi-line word-wrapping text layout engine.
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
        assert(px_height >= 6 and px_height <= 96);
        assert(std.math.isFinite(line_height_mult) and line_height_mult >= 1.0);
        assert(std.math.isFinite(max_width) and max_width > 0.0);

        self.line_count = 0;
        self.max_line_width = 0.0;
        self.px_height = px_height;
        self.line_height = @as(f32, @floatFromInt(px_height)) * line_height_mult;

        const char_adv: f32 = @as(f32, @floatFromInt(px_height)) * 0.62;
        const max_chars_per_line: u32 = @max(1, @as(u32, @intFromFloat(@floor(max_width / char_adv))));

        var pos: usize = 0;
        while (pos < text.len and self.line_count < MAX_LINES) {
            const line_start = pos;
            var last_space: ?usize = null;
            var chars_on_line: u32 = 0;

            while (pos < text.len) {
                const ch = text[pos];
                if (ch == '\n') {
                    break;
                }
                if (ch == ' ') {
                    last_space = pos;
                }
                if (chars_on_line >= max_chars_per_line) {
                    if (last_space) |sp| {
                        if (sp > line_start) {
                            pos = sp;
                        }
                    }
                    break;
                }
                pos += 1;
                chars_on_line += 1;
            }

            const line_end = pos;
            const lw: f32 = @as(f32, @floatFromInt(line_end - line_start)) * char_adv;
            const y_off: f32 = @as(f32, @floatFromInt(self.line_count)) * self.line_height;

            self.lines[self.line_count] = .{
                .start_byte = @intCast(line_start),
                .end_byte = @intCast(line_end),
                .width = lw,
                .y_offset = y_off,
            };
            self.line_count += 1;
            if (lw > self.max_line_width) self.max_line_width = lw;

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
        const char_adv: f32 = @as(f32, @floatFromInt(self.px_height)) * 0.62;
        const col_f = @round(@max(0.0, x) / @max(1.0, char_adv));
        const line_len = line.end_byte - line.start_byte;
        const col: u32 = @min(line_len, @as(u32, @intFromFloat(col_f)));
        return line.start_byte + col;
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

test "text block wraps paragraphs cleanly and maps points to caret offsets" {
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
}
