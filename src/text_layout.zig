const std = @import("std");
const assert = std.debug.assert;
const atlas_mod = @import("atlas.zig");
const instance = @import("instance.zig");
const theme = @import("theme.zig");
const kit = @import("kit.zig");
const ui_verifier = @import("ui_verifier.zig");

pub const MAX_LINES: u32 = 256;
pub const MAX_SPAN_RECTS: u32 = 128;

pub const ShapedLine = struct {
    start_byte: u32 = 0,
    end_byte: u32 = 0,
    width: f32 = 0.0,
    y_offset: f32 = 0.0,
};

/// Describes an inline styled run or interactive pill span over a byte range `[start_byte..end_byte)`
/// of a UTF-8 paragraph.
pub const TextSpanStyle = struct {
    start_byte: u32 = 0,
    end_byte: u32 = 0,
    weight: atlas_mod.FontWeight = .regular,
    text_color: theme.Color = .{ 0.94, 0.93, 0.91, 1.0 },
    is_pill: bool = false,
    pill_fill: theme.Color = .{ 0.16, 0.15, 0.14, 1.0 },
    pill_border: theme.Color = .{ 0.32, 0.30, 0.28, 1.0 },
    pill_border_width: f32 = 1.0,
    pill_radius: f32 = 6.0,
    pill_pad_x: f32 = 6.0,
    pill_pad_y: f32 = 2.0,
    span_id: u32 = 0,
};

/// Computed layout bounding rectangle for a styled span or inline pill on a single visual line.
pub const LaidOutSpanRect = struct {
    span_index: u16 = 0,
    span_id: u32 = 0,
    line_index: u16 = 0,
    start_byte: u32 = 0,
    end_byte: u32 = 0,
    /// Bounding rectangle `[x, y, width, height]` in TextBlock-local coordinates.
    rect: [4]f32 = .{ 0, 0, 0, 0 },
    /// Text origin X inside `rect` (offset by `pill_pad_x + pill_border_width` for pills).
    text_x: f32 = 0.0,
    is_pill: bool = false,
};

pub const MAX_STYLE_SPANS: usize = 1024;

const ValidSpanEntry = struct {
    orig_index: u16,
    start_byte: u32,
    end_byte: u32,
};

fn isUtf8Boundary(text: []const u8, offset: usize) bool {
    if (offset == 0 or offset == text.len) return true;
    if (offset > text.len) return false;
    return (text[offset] & 0xC0) != 0x80;
}

/// Validates and sorts up to `MAX_STYLE_SPANS` spans once per layout pass, filtering out
/// out-of-range, empty, inverted, or mid-UTF-8-codepoint spans, and exposes an O(1) amortized
/// monotonic cursor so glyph loops never rescan all spans.
const SpanTable = struct {
    entries: [MAX_STYLE_SPANS]ValidSpanEntry = undefined,
    len: usize = 0,

    fn build(text: []const u8, spans: []const TextSpanStyle) SpanTable {
        var out: SpanTable = .{};
        const text_len_u32 = std.math.cast(u32, text.len) orelse return out;
        const limit = @min(spans.len, MAX_STYLE_SPANS);
        var i: usize = 0;
        while (i < limit) : (i += 1) {
            const orig_idx = std.math.cast(u16, i) orelse break;
            const s = spans[i];
            if (s.start_byte >= s.end_byte or s.end_byte > text_len_u32) continue;
            if (!isUtf8Boundary(text, s.start_byte) or !isUtf8Boundary(text, s.end_byte)) continue;
            // Insertion-sort by (start_byte, orig_index) so cursor scans are monotonic and preserve first-match precedence.
            var j = out.len;
            while (j > 0 and out.entries[j - 1].start_byte > s.start_byte) : (j -= 1) {
                out.entries[j] = out.entries[j - 1];
            }
            out.entries[j] = .{
                .orig_index = orig_idx,
                .start_byte = s.start_byte,
                .end_byte = s.end_byte,
            };
            out.len += 1;
        }
        return out;
    }

    fn findAt(self: *const SpanTable, cursor: *usize, byte_pos: u32) ?u16 {
        while (cursor.* < self.len and self.entries[cursor.*].end_byte <= byte_pos) {
            cursor.* += 1;
        }
        var best: ?u16 = null;
        var k = cursor.*;
        while (k < self.len and self.entries[k].start_byte <= byte_pos) : (k += 1) {
            if (byte_pos < self.entries[k].end_byte) {
                const idx = self.entries[k].orig_index;
                if (best == null or idx < best.?) best = idx;
            }
        }
        return best;
    }

    fn activeSegmentEnd(
        self: *const SpanTable,
        cursor: usize,
        byte_pos: u32,
        active_orig_idx: u16,
        span_end: u32,
        line_end: u32,
    ) usize {
        var end_b: u32 = @min(line_end, span_end);
        var k = cursor;
        while (k < self.len and self.entries[k].start_byte < end_b) : (k += 1) {
            const e = self.entries[k];
            if (e.orig_index < active_orig_idx and e.start_byte > byte_pos) {
                end_b = @min(end_b, e.start_byte);
            }
        }
        return @intCast(end_b);
    }

    fn nextSpanStartAfter(self: *const SpanTable, cursor: usize, byte_pos: u32, line_end: u32) u32 {
        var k = cursor;
        while (k < self.len) : (k += 1) {
            if (self.entries[k].end_byte <= byte_pos) continue;
            if (self.entries[k].start_byte <= byte_pos) return byte_pos;
            return @min(line_end, self.entries[k].start_byte);
        }
        return line_end;
    }
};

/// Static-capacity multi-line UTF-8 word-wrapping text layout engine with inline styled runs
/// and interactive pill spans.
/// Uses `GlyphAtlas.measureCodepoint` / `decodeOneUtf8` so multi-byte UTF-8 sequences
/// never split mid-codepoint and proportional widths match rendered glyphs.
/// Zero recursion, zero heap allocations after startup.
pub const TextBlock = struct {
    lines: [MAX_LINES]ShapedLine = @splat(.{}),
    line_count: u32 = 0,
    span_rects: [MAX_SPAN_RECTS]LaidOutSpanRect = @splat(.{}),
    span_rect_count: u32 = 0,
    max_line_width: f32 = 0.0,
    total_height: f32 = 0.0,
    px_height: u16 = 14,
    line_height: f32 = 20.0,
    atlas: ?*const atlas_mod.GlyphAtlas = null,
    default_weight: atlas_mod.FontWeight = .regular,

    pub fn measureRangeWidth(self: *const TextBlock, text: []const u8, start_b: usize, end_b: usize) f32 {
        if (end_b <= start_b or start_b >= text.len) return 0.0;
        const hi = @min(end_b, text.len);
        const slice = text[start_b..hi];
        return if (self.atlas) |ga|
            ga.measureWidthWeighted(slice, self.px_height, self.default_weight)
        else
            measureSliceDefault(slice, self.px_height);
    }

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
        self.span_rect_count = 0;
        self.max_line_width = 0.0;
        self.px_height = px_height;
        self.line_height = @as(f32, @floatFromInt(px_height)) * line_height_mult;
        self.atlas = ga_opt;
        self.default_weight = weight;

        var pos: usize = 0;
        while (pos < text.len and self.line_count < MAX_LINES) {
            const line_start = pos;
            var last_space: ?usize = null;
            var width_at_space: f32 = 0.0;
            var line_w: f32 = 0.0;
            var cp_count: u32 = 0;
            var prev_cp: ?u21 = null;

            while (pos < text.len) {
                const step = atlas_mod.decodeOneUtf8(text[pos..]);
                if (step.len == 0) break;
                if (step.cp == '\n') break;

                const cw = measurePairAdvance(ga_opt, prev_cp, step.cp, px_height, weight);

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
                prev_cp = step.cp;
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

        if (text.len > 0 and text[text.len - 1] == '\n' and self.line_count < MAX_LINES) {
            self.lines[self.line_count] = .{
                .start_byte = @intCast(text.len),
                .end_byte = @intCast(text.len),
                .width = 0.0,
                .y_offset = @as(f32, @floatFromInt(self.line_count)) * self.line_height,
            };
            self.line_count += 1;
        }

        self.total_height = @as(f32, @floatFromInt(self.line_count)) * self.line_height;
    }

    /// Lays out wrapped UTF-8 `text` with inline styled runs and interactive pill spans (`spans`).
    /// Inline pills (`is_pill = true`) reserve horizontal padding (`pill_pad_x * 2 + pill_border_width * 2`)
    /// during line breaking, wrap atomically onto the next line when they would overflow `max_width`,
    /// and record exact hit-test rectangles in `self.span_rects[0..self.span_rect_count]`.
    pub fn layoutStyledRuns(
        self: *TextBlock,
        ga_opt: ?*const atlas_mod.GlyphAtlas,
        text: []const u8,
        px_height: u16,
        line_height_mult: f32,
        max_width: f32,
        spans: []const TextSpanStyle,
    ) void {
        assert(px_height >= 6 and px_height <= 96);
        assert(std.math.isFinite(line_height_mult) and line_height_mult >= 1.0);
        assert(std.math.isFinite(max_width) and max_width > 0.0);

        self.line_count = 0;
        self.span_rect_count = 0;
        self.max_line_width = 0.0;
        self.px_height = px_height;
        self.line_height = @as(f32, @floatFromInt(px_height)) * line_height_mult;
        self.atlas = ga_opt;
        self.default_weight = .regular;

        const text_len_u32 = std.math.cast(u32, text.len) orelse {
            self.total_height = 0.0;
            return;
        };
        const span_table = SpanTable.build(text, spans);
        var wrap_cursor: usize = 0;
        var rect_cursor: usize = 0;

        var pos: usize = 0;
        while (pos < text_len_u32 and self.line_count < MAX_LINES) {
            const line_start = pos;
            var last_break_pos: ?usize = null;
            var last_break_cursor: usize = wrap_cursor;
            var width_at_break: f32 = 0.0;
            var line_w: f32 = 0.0;
            var token_count: u32 = 0;
            var prev_cp: ?u21 = null;
            var prev_span_idx: ?u16 = null;
            var cached_span_opt: ?u16 = null;
            var cached_span_end: usize = 0;

            while (pos < text_len_u32) {
                const pos_u32 = std.math.cast(u32, pos) orelse break;
                if (pos >= cached_span_end) {
                    cached_span_opt = span_table.findAt(&wrap_cursor, pos_u32);
                    if (cached_span_opt) |s_idx| {
                        cached_span_end = span_table.activeSegmentEnd(wrap_cursor, pos_u32, s_idx, spans[s_idx].end_byte, text_len_u32);
                    } else {
                        cached_span_end = @intCast(span_table.nextSpanStartAfter(wrap_cursor, pos_u32, text_len_u32));
                    }
                }
                const s_idx_opt = cached_span_opt;
                if (s_idx_opt != prev_span_idx) {
                    prev_cp = null;
                    prev_span_idx = s_idx_opt;
                }
                if (s_idx_opt) |s_idx| {
                    const sp = spans[s_idx];
                    if (sp.is_pill) {
                        var pill_end: usize = cached_span_end;
                        if (std.mem.indexOfScalar(u8, text[pos..pill_end], '\n')) |nl_off| {
                            pill_end = pos + nl_off;
                        }
                        if (pill_end > pos) {
                            const text_w = if (ga_opt) |ga|
                                ga.measureWidthWeighted(text[pos..pill_end], px_height, sp.weight)
                            else
                                measureSliceDefault(text[pos..pill_end], px_height);
                            const pad_total = (sp.pill_pad_x + sp.pill_border_width) * 2.0;
                            const pill_w = text_w + pad_total;

                            if (token_count > 0 and line_w + pill_w > max_width) {
                                if (last_break_pos) |bp| {
                                    if (bp > line_start) {
                                        pos = bp;
                                        wrap_cursor = last_break_cursor;
                                        line_w = width_at_break;
                                    }
                                }
                                break;
                            }
                            line_w += pill_w;
                            pos = pill_end;
                            prev_cp = null;
                            prev_span_idx = null;
                            token_count += 1;
                            last_break_pos = pos;
                            last_break_cursor = wrap_cursor;
                            width_at_break = line_w;
                            continue;
                        }
                    }
                }

                const step = atlas_mod.decodeOneUtf8(text[pos..]);
                if (step.len == 0) break;
                if (step.cp == '\n') break;

                const weight = if (s_idx_opt) |s_idx| spans[s_idx].weight else .regular;
                const cw = measurePairAdvance(ga_opt, prev_cp, step.cp, px_height, weight);

                if (step.cp == ' ') {
                    last_break_pos = pos;
                    last_break_cursor = wrap_cursor;
                    width_at_break = line_w;
                }

                if (token_count > 0 and line_w + cw > max_width) {
                    if (last_break_pos) |bp| {
                        if (bp > line_start) {
                            pos = bp;
                            wrap_cursor = last_break_cursor;
                            line_w = width_at_break;
                        }
                    }
                    break;
                }

                line_w += cw;
                prev_cp = step.cp;
                pos += step.len;
                token_count += 1;
            }

            const line_end = pos;
            const line_idx = self.line_count;
            const line_idx_u16 = std.math.cast(u16, line_idx) orelse break;
            const line_start_u32 = std.math.cast(u32, line_start) orelse break;
            const line_end_u32 = std.math.cast(u32, line_end) orelse break;
            const y_off: f32 = @as(f32, @floatFromInt(line_idx)) * self.line_height;

            self.lines[line_idx] = .{
                .start_byte = line_start_u32,
                .end_byte = line_end_u32,
                .width = line_w,
                .y_offset = y_off,
            };
            self.line_count += 1;
            if (line_w > self.max_line_width) self.max_line_width = line_w;

            // Compute per-span hit-test boxes along this visual line using the monotonic span cursor.
            self.recordLineSpanRects(ga_opt, text, spans, &span_table, &rect_cursor, line_idx_u16, line_start_u32, line_end_u32, y_off);

            if (pos < text_len_u32 and (text[pos] == '\n' or text[pos] == ' ')) {
                pos += 1;
            }
        }

        self.total_height = @as(f32, @floatFromInt(self.line_count)) * self.line_height;
    }

    fn recordLineSpanRects(
        self: *TextBlock,
        ga_opt: ?*const atlas_mod.GlyphAtlas,
        text: []const u8,
        spans: []const TextSpanStyle,
        span_table: *const SpanTable,
        rect_cursor: *usize,
        line_idx: u16,
        line_start: u32,
        line_end: u32,
        y_off: f32,
    ) void {
        var cur_b: usize = line_start;
        var cur_x: f32 = 0.0;
        const px_f: f32 = @floatFromInt(self.px_height);

        while (cur_b < line_end) {
            const cur_u32 = std.math.cast(u32, cur_b) orelse break;
            if (span_table.findAt(rect_cursor, cur_u32)) |s_idx| {
                const sp = spans[s_idx];
                const seg_end: usize = span_table.activeSegmentEnd(rect_cursor.*, cur_u32, s_idx, sp.end_byte, line_end);
                if (seg_end <= cur_b) break;
                const text_w = if (ga_opt) |ga|
                    ga.measureWidthWeighted(text[cur_b..seg_end], self.px_height, sp.weight)
                else
                    measureSliceDefault(text[cur_b..seg_end], self.px_height);

                if (sp.is_pill) {
                    const inset_x = sp.pill_pad_x + sp.pill_border_width;
                    const pill_w = text_w + inset_x * 2.0;
                    const pill_h = px_f + (sp.pill_pad_y + sp.pill_border_width) * 2.0;
                    const pill_y = y_off + (self.line_height - pill_h) * 0.5;
                    if (self.span_rect_count < MAX_SPAN_RECTS) {
                        self.span_rects[self.span_rect_count] = .{
                            .span_index = s_idx,
                            .span_id = sp.span_id,
                            .line_index = line_idx,
                            .start_byte = cur_u32,
                            .end_byte = std.math.cast(u32, seg_end) orelse line_end,
                            .rect = .{ cur_x, pill_y, pill_w, pill_h },
                            .text_x = cur_x + inset_x,
                            .is_pill = true,
                        };
                        self.span_rect_count += 1;
                    }
                    cur_x += pill_w;
                } else {
                    if (self.span_rect_count < MAX_SPAN_RECTS) {
                        self.span_rects[self.span_rect_count] = .{
                            .span_index = s_idx,
                            .span_id = sp.span_id,
                            .line_index = line_idx,
                            .start_byte = cur_u32,
                            .end_byte = std.math.cast(u32, seg_end) orelse line_end,
                            .rect = .{ cur_x, y_off, text_w, self.line_height },
                            .text_x = cur_x,
                            .is_pill = false,
                        };
                        self.span_rect_count += 1;
                    }
                    cur_x += text_w;
                }
                cur_b = seg_end;
            } else {
                const plain_end: usize = span_table.nextSpanStartAfter(rect_cursor.*, cur_u32, line_end);
                const plain_w = if (ga_opt) |ga|
                    ga.measureWidthWeighted(text[cur_b..plain_end], self.px_height, .regular)
                else
                    measureSliceDefault(text[cur_b..plain_end], self.px_height);
                cur_x += plain_w;
                cur_b = plain_end;
            }
        }
    }

    pub fn spanRectSlice(self: *const TextBlock) []const LaidOutSpanRect {
        return self.span_rects[0..self.span_rect_count];
    }

    /// Hit-tests a TextBlock-local `(local_x, local_y)` coordinate against laid-out styled runs and pills.
    pub fn hitTestSpan(self: *const TextBlock, local_x: f32, local_y: f32) ?LaidOutSpanRect {
        for (self.spanRectSlice()) |sr| {
            if (local_x >= sr.rect[0] and local_x <= sr.rect[0] + sr.rect[2] and
                local_y >= sr.rect[1] and local_y <= sr.rect[1] + sr.rect[3])
            {
                return sr;
            }
        }
        return null;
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
        return self.byteOffsetFromXOnLine(text, line_idx, x) orelse line.start_byte;
    }

    /// Resolves a horizontal X coordinate on visual line `line_idx` to the nearest UTF-8 codepoint byte offset.
    pub fn byteOffsetFromXOnLine(self: *const TextBlock, text: []const u8, line_idx: u32, x: f32) ?u32 {
        if (line_idx >= self.line_count) return null;
        const line = self.lines[line_idx];
        if (x <= 0.0) return line.start_byte;
        const end_b: usize = @min(@as(usize, line.end_byte), text.len);
        var pos: usize = @min(@as(usize, line.start_byte), end_b);
        var acc: f32 = 0.0;
        var prev_cp: ?u21 = null;
        while (pos < end_b) {
            const step = atlas_mod.decodeOneUtf8(text[pos..end_b]);
            if (step.len == 0) break;
            const cw = measurePairAdvance(self.atlas, prev_cp, step.cp, self.px_height, self.default_weight);
            if (x < acc + cw * 0.5) return @intCast(pos);
            acc += cw;
            prev_cp = step.cp;
            pos += step.len;
        }
        return @intCast(end_b);
    }

    pub const VisualPos = struct {
        line_index: u32,
        x: f32,
        y: f32,
    };

    /// Returns the visual line index and local `(x, y)` offset for `byte_offset` inside `text`.
    pub fn visualPosForByte(self: *const TextBlock, text: []const u8, byte_offset: u32) VisualPos {
        return self.visualPosForByteWithAffinity(text, byte_offset, null);
    }

    /// Returns the visual line index and local `(x, y)` offset for `byte_offset`, honoring `prefer_line`
    /// when `byte_offset` sits on a soft-wrap boundary shared between `line.end_byte` and `next_line.start_byte`.
    pub fn visualPosForByteWithAffinity(
        self: *const TextBlock,
        text: []const u8,
        byte_offset: u32,
        prefer_line: ?u32,
    ) VisualPos {
        if (self.line_count == 0) return .{ .line_index = 0, .x = 0.0, .y = 0.0 };
        if (prefer_line) |pl| {
            if (pl < self.line_count) {
                const pline = self.lines[pl];
                if (byte_offset >= pline.start_byte and byte_offset <= pline.end_byte) {
                    const start_b: usize = @min(@as(usize, pline.start_byte), text.len);
                    const target_b: usize = @min(@as(usize, @min(byte_offset, pline.end_byte)), text.len);
                    const x = self.measureRangeWidth(text, start_b, target_b);
                    return .{ .line_index = pl, .x = x, .y = pline.y_offset };
                }
            }
        }
        var chosen_line: u32 = self.line_count - 1;
        var li: u32 = 0;
        while (li < self.line_count) : (li += 1) {
            const line = self.lines[li];
            if (byte_offset >= line.start_byte and byte_offset <= line.end_byte) {
                if (byte_offset == line.end_byte and li + 1 < self.line_count and self.lines[li + 1].start_byte == byte_offset) {
                    chosen_line = li + 1;
                } else {
                    chosen_line = li;
                }
                break;
            }
            if (byte_offset < line.start_byte) {
                chosen_line = if (li > 0) li - 1 else 0;
                break;
            }
        }
        const line = self.lines[chosen_line];
        const start_b: usize = @min(@as(usize, line.start_byte), text.len);
        const target_b: usize = @min(@as(usize, @min(byte_offset, line.end_byte)), text.len);
        const x = self.measureRangeWidth(text, start_b, target_b);
        return .{ .line_index = chosen_line, .x = x, .y = line.y_offset };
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
            if (line.start_byte > line.end_byte or line.end_byte > text.len) continue;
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

    /// Emits pill background/border `Instance` records (`Kind.rect` with `node_id = span_id`)
    /// followed by styled/weighted glyph instances for all laid-out lines and spans.
    /// Ensures pill glyphs are inset inside their border so `ui_verifier` reports 0 overlaps.
    pub fn emitStyledInstances(
        self: *const TextBlock,
        ga: *atlas_mod.GlyphAtlas,
        text: []const u8,
        spans: []const TextSpanStyle,
        origin_x: f32,
        origin_y: f32,
        default_color: theme.Color,
        clip_rect: ?[4]f32,
        out_instances: []instance.Instance,
        out_count: *u32,
    ) !void {
        // 1. First pass: emit all inline pill background/border rects so glyphs paint cleanly on top.
        for (self.spanRectSlice()) |sr| {
            if (!sr.is_pill) continue;
            if (sr.span_index >= spans.len) continue;
            const sp = spans[sr.span_index];
            if (out_count.* >= out_instances.len) return error.OutOfInstanceCapacity;
            var flags: u32 = 0;
            var clip: [4]f32 = .{ 0, 0, 0, 0 };
            if (clip_rect) |cr| {
                flags |= instance.Instance.FLAG_CLIP_ENABLED;
                clip = cr;
            }
            const r = sp.pill_radius;
            out_instances[out_count.*] = .{
                .rect = .{ origin_x + sr.rect[0], origin_y + sr.rect[1], sr.rect[2], sr.rect[3] },
                .radii = .{ r, r, r, r },
                .fill_rgba = sp.pill_fill,
                .border_rgba = sp.pill_border,
                .border_width = sp.pill_border_width,
                .clip_rect = clip,
                .kind = @backingInt(instance.Kind.rect),
                .flags = flags,
                .node_id = sp.span_id,
                .z_order = out_count.*,
            };
            out_count.* += 1;
        }

        // 2. Second pass: emit glyphs along each visual line, respecting span weights, colors, and pill insets.
        const span_table = SpanTable.build(text, spans);
        var emit_cursor: usize = 0;
        const px_f: f32 = @floatFromInt(self.px_height);
        var li: u32 = 0;
        while (li < self.line_count) : (li += 1) {
            const line = self.lines[li];
            if (line.start_byte > line.end_byte or line.end_byte > text.len) continue;
            const glyph_y = origin_y + line.y_offset + (self.line_height - px_f) * 0.5;
            var cur_b: usize = line.start_byte;
            var cur_x: f32 = origin_x;

            while (cur_b < line.end_byte) {
                const cur_u32 = std.math.cast(u32, cur_b) orelse break;
                if (span_table.findAt(&emit_cursor, cur_u32)) |s_idx| {
                    const sp = spans[s_idx];
                    const seg_end: usize = span_table.activeSegmentEnd(emit_cursor, cur_u32, s_idx, sp.end_byte, line.end_byte);
                    if (seg_end <= cur_b) break;
                    const seg_slice = text[cur_b..seg_end];
                    const text_w = ga.measureWidthWeighted(seg_slice, self.px_height, sp.weight);
                    if (sp.is_pill) {
                        const inset_x = sp.pill_pad_x + sp.pill_border_width;
                        try ga.emitTextWeighted(
                            out_instances,
                            out_count,
                            seg_slice,
                            cur_x + inset_x,
                            glyph_y,
                            self.px_height,
                            sp.weight,
                            sp.text_color,
                            clip_rect,
                        );
                        cur_x += text_w + inset_x * 2.0;
                    } else {
                        try ga.emitTextWeighted(
                            out_instances,
                            out_count,
                            seg_slice,
                            cur_x,
                            glyph_y,
                            self.px_height,
                            sp.weight,
                            sp.text_color,
                            clip_rect,
                        );
                        cur_x += text_w;
                    }
                    cur_b = seg_end;
                } else {
                    const plain_end: usize = span_table.nextSpanStartAfter(emit_cursor, cur_u32, line.end_byte);
                    if (plain_end <= cur_b) break;
                    const plain_slice = text[cur_b..plain_end];
                    try ga.emitTextWeighted(
                        out_instances,
                        out_count,
                        plain_slice,
                        cur_x,
                        glyph_y,
                        self.px_height,
                        .regular,
                        default_color,
                        clip_rect,
                    );
                    cur_x += ga.measureWidthWeighted(plain_slice, self.px_height, .regular);
                    cur_b = plain_end;
                }
            }
        }
    }
};

pub fn measurePairAdvance(
    ga_opt: ?*const atlas_mod.GlyphAtlas,
    prev_cp: ?u21,
    cp: u21,
    px_height: u16,
    weight: atlas_mod.FontWeight,
) f32 {
    return if (ga_opt) |ga|
        ga.measurePairAdvanceWeighted(prev_cp, cp, px_height, weight)
    else
        atlas_mod.GlyphAtlas.measurePairAdvanceDefault(prev_cp, cp, px_height);
}

pub fn measureSliceDefault(text: []const u8, px_height: u16) f32 {
    return atlas_mod.GlyphAtlas.measureWidth(text, px_height);
}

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

test "text block lays out inline styled runs and interactive pill spans with hit-test rects and zero verifier overlaps" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    const dark = theme.resolve(true);
    const msg = "Send message to [EMAIL_1] via [API_KEY_2] right now";
    const email_start: u32 = @intCast(std.mem.indexOf(u8, msg, "[EMAIL_1]").?);
    const email_end: u32 = email_start + 9;
    const key_start: u32 = @intCast(std.mem.indexOf(u8, msg, "[API_KEY_2]").?);
    const key_end: u32 = key_start + 11;

    const spans = [_]TextSpanStyle{
        .{
            .start_byte = email_start,
            .end_byte = email_end,
            .weight = .semibold,
            .text_color = dark.text_primary,
            .is_pill = true,
            .pill_fill = dark.surface,
            .pill_border = dark.accent,
            .pill_border_width = 1.0,
            .pill_radius = 6.0,
            .pill_pad_x = 6.0,
            .pill_pad_y = 2.0,
            .span_id = 701,
        },
        .{
            .start_byte = key_start,
            .end_byte = key_end,
            .weight = .bold,
            .text_color = dark.text_primary,
            .is_pill = true,
            .pill_fill = dark.surface,
            .pill_border = dark.border,
            .pill_border_width = 1.0,
            .pill_radius = 6.0,
            .pill_pad_x = 6.0,
            .pill_pad_y = 2.0,
            .span_id = 702,
        },
    };

    var tb: TextBlock = .{};
    tb.layoutStyledRuns(ga, msg, 14, 1.6, 220.0, &spans);
    try std.testing.expect(tb.line_count >= 2);
    try std.testing.expectEqual(@as(u32, 2), tb.span_rect_count);

    // Verify neither pill was split across lines and both can be hit-tested directly.
    for (tb.spanRectSlice()) |sr| {
        try std.testing.expect(sr.is_pill);
        const hit = tb.hitTestSpan(sr.rect[0] + sr.rect[2] * 0.5, sr.rect[1] + sr.rect[3] * 0.5);
        try std.testing.expect(hit != null);
        try std.testing.expectEqual(sr.span_id, hit.?.span_id);
    }

    // Emit into an Instance buffer and verify with ui_verifier (zero border/text overlaps and valid contrast).
    var instances: [256]instance.Instance = @splat(.{});
    var count: u32 = 0;
    try tb.emitStyledInstances(ga, msg, &spans, 24.0, 24.0, dark.text_primary, null, &instances, &count);
    try std.testing.expect(count > 20);

    const rep = ui_verifier.verifyInstances(instances[0..count], 400.0, 200.0, dark.bg, 4.5);
    try std.testing.expect(rep.ok());
}

test "TextBlock validates UTF-8 span boundaries and handles large span counts with bounded cursor lookup" {
    // "é" is 2 bytes (0xC3 0xA9), followed by " ok" -> total 5 bytes.
    const utf8_text = "\xC3\xA9 ok";
    const spans = [_]TextSpanStyle{
        // Invalid: starts on UTF-8 continuation byte 1
        .{ .start_byte = 1, .end_byte = 5, .span_id = 10, .is_pill = true },
        // Invalid: end_byte past text.len
        .{ .start_byte = 0, .end_byte = 99, .span_id = 11 },
        // Invalid: inverted range
        .{ .start_byte = 4, .end_byte = 2, .span_id = 12 },
        // Valid UTF-8 boundary span covering "ok" (bytes 3..5)
        .{ .start_byte = 3, .end_byte = 5, .span_id = 42, .is_pill = true },
    };

    var tb: TextBlock = .{};
    tb.layoutStyledRuns(null, utf8_text, 14, 1.3, 400.0, &spans);
    try std.testing.expectEqual(@as(u32, 1), tb.line_count);
    try std.testing.expectEqual(@as(u32, 1), tb.span_rect_count);
    try std.testing.expectEqual(@as(u32, 42), tb.span_rects[0].span_id);
    try std.testing.expectEqual(@as(u32, 3), tb.span_rects[0].start_byte);
    try std.testing.expectEqual(@as(u32, 5), tb.span_rects[0].end_byte);

    // Scaling test: 1200 spans (> MAX_STYLE_SPANS) over a multi-word string stays bounded and completes quickly.
    var long_buf: [2400]u8 = undefined;
    var many_spans: [1200]TextSpanStyle = undefined;
    var i: usize = 0;
    while (i < 1200) : (i += 1) {
        long_buf[i * 2] = 'a';
        long_buf[i * 2 + 1] = ' ';
        many_spans[i] = .{
            .start_byte = @intCast(i * 2),
            .end_byte = @intCast(i * 2 + 1),
            .span_id = @intCast(i + 1),
        };
    }
    var tb_big: TextBlock = .{};
    tb_big.layoutStyledRuns(null, &long_buf, 12, 1.2, 600.0, &many_spans);
    try std.testing.expect(tb_big.line_count > 0);
    try std.testing.expect(tb_big.span_rect_count <= MAX_SPAN_RECTS);

    // Out-of-order overlapping spans preserve caller first-match precedence (pill [5,9) before plain [0,9)).
    const overlap_text = "abcd\nEFGH";
    const overlap_spans = [_]TextSpanStyle{
        .{ .start_byte = 5, .end_byte = 9, .span_id = 77, .is_pill = true },
        .{ .start_byte = 0, .end_byte = 9, .span_id = 88, .is_pill = false },
    };
    var tb_overlap: TextBlock = .{};
    tb_overlap.layoutStyledRuns(null, overlap_text, 14, 1.3, 400.0, &overlap_spans);
    try std.testing.expectEqual(@as(u32, 2), tb_overlap.line_count);
    try std.testing.expectEqual(@as(u32, 2), tb_overlap.span_rect_count);
    try std.testing.expectEqual(@as(u32, 88), tb_overlap.span_rects[0].span_id);
    try std.testing.expect(!tb_overlap.span_rects[0].is_pill);
    try std.testing.expectEqual(@as(u32, 77), tb_overlap.span_rects[1].span_id);
    try std.testing.expect(tb_overlap.span_rects[1].is_pill);

    // Split pill around a higher-priority inner span and pill whose start is covered by a higher-priority span
    // both measure pill padding on every active pill fragment so line width and wrapping match span_rects.
    const split_text = "abcd";
    const split_spans = [_]TextSpanStyle{
        .{ .start_byte = 2, .end_byte = 3, .span_id = 1, .is_pill = false },
        .{ .start_byte = 0, .end_byte = 4, .span_id = 2, .is_pill = true },
    };
    var tb_split: TextBlock = .{};
    tb_split.layoutStyledRuns(null, split_text, 14, 1.3, 400.0, &split_spans);
    try std.testing.expectEqual(@as(u32, 1), tb_split.line_count);
    try std.testing.expectEqual(@as(u32, 3), tb_split.span_rect_count);
    const total_rect_w = tb_split.span_rects[0].rect[2] + tb_split.span_rects[1].rect[2] + tb_split.span_rects[2].rect[2];
    try std.testing.expectApproxEqAbs(total_rect_w, tb_split.lines[0].width, 0.01);

    // With a 50 px wrap limit, the second pill fragment wraps onto line 2 instead of overflowing 50 px.
    var tb_split_wrap: TextBlock = .{};
    tb_split_wrap.layoutStyledRuns(null, split_text, 14, 1.3, 50.0, &split_spans);
    try std.testing.expect(tb_split_wrap.line_count >= 2);
    for (tb_split_wrap.lines[0..tb_split_wrap.line_count]) |ln| {
        try std.testing.expect(ln.width <= 50.01);
    }

    // Higher-priority plain span covering the pill's start [0, 2) still measures pill padding on [2, 4).
    const prefix_spans = [_]TextSpanStyle{
        .{ .start_byte = 0, .end_byte = 2, .span_id = 3, .is_pill = false },
        .{ .start_byte = 0, .end_byte = 4, .span_id = 4, .is_pill = true },
    };
    var tb_prefix: TextBlock = .{};
    tb_prefix.layoutStyledRuns(null, split_text, 14, 1.3, 400.0, &prefix_spans);
    try std.testing.expectEqual(@as(u32, 1), tb_prefix.line_count);
    try std.testing.expectEqual(@as(u32, 2), tb_prefix.span_rect_count);
    const prefix_rect_w = tb_prefix.span_rects[0].rect[2] + tb_prefix.span_rects[1].rect[2];
    try std.testing.expectApproxEqAbs(prefix_rect_w, tb_prefix.lines[0].width, 0.01);
}
