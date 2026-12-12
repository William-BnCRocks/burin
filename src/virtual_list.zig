const std = @import("std");
const assert = std.debug.assert;
const atlas_mod = @import("atlas.zig");
const instance = @import("instance.zig");
const theme = @import("theme.zig");

pub const MAX_VIRTUAL_ITEMS: u32 = 65536;

pub const VisibleRange = struct {
    first_index: u32,
    last_index: u32, // exclusive
    first_item_y: f32,
    total_height: f32,
};

/// Semantic token kind for selectable rich/monospace spans inside virtualized log, transcript,
/// unified-diff, and review-finding rows.
pub const RichSpanKind = enum(u8) {
    plain = 0,
    monospace = 1,
    code_keyword = 2,
    code_string = 3,
    code_comment = 4,
    diff_add = 5,
    diff_del = 6,
    finding_p0 = 7,
    finding_p1 = 8,
    finding_p2 = 9,
    finding_p3 = 10,

    pub fn resolveColor(self: RichSpanKind, tokens: *const theme.ThemeTokens) theme.Color {
        return switch (self) {
            .plain => tokens.text_primary,
            .monospace => tokens.text_muted,
            .code_keyword => tokens.accent,
            .code_string => tokens.success,
            .code_comment => tokens.text_muted,
            .diff_add => tokens.success,
            .diff_del => tokens.danger,
            .finding_p0 => tokens.danger,
            .finding_p1 => tokens.accent,
            .finding_p2 => tokens.accent,
            .finding_p3 => tokens.text_muted,
        };
    }
};

/// A styled text span within a virtualized row's UTF-8 text buffer.
pub const RichTextSpan = struct {
    start_byte: u32 = 0,
    end_byte: u32 = 0,
    kind: RichSpanKind = .plain,
    weight: atlas_mod.FontWeight = .regular,
    span_id: u32 = 0,
};

/// 2D selection anchor/focus cursor across virtualized list rows (`item_index`, `byte_offset`).
pub const VirtualCursor = struct {
    item_index: u32 = 0,
    byte_offset: u32 = 0,

    pub fn lessThan(a: VirtualCursor, b: VirtualCursor) bool {
        if (a.item_index != b.item_index) return a.item_index < b.item_index;
        return a.byte_offset < b.byte_offset;
    }
};

/// Ordered `[start..end)` selection range across a virtualized scroll list.
pub const VirtualSelection = struct {
    active: bool = false,
    anchor: VirtualCursor = .{},
    focus: VirtualCursor = .{},

    pub fn clear(self: *VirtualSelection) void {
        self.active = false;
        self.anchor = .{};
        self.focus = .{};
    }

    pub fn begin(self: *VirtualSelection, item_index: u32, byte_offset: u32) void {
        self.active = true;
        self.anchor = .{ .item_index = item_index, .byte_offset = byte_offset };
        self.focus = self.anchor;
    }

    pub fn update(self: *VirtualSelection, item_index: u32, byte_offset: u32) void {
        if (!self.active) {
            self.begin(item_index, byte_offset);
            return;
        }
        self.focus = .{ .item_index = item_index, .byte_offset = byte_offset };
    }

    pub fn hasNonEmptyRange(self: *const VirtualSelection) bool {
        if (!self.active) return false;
        return self.anchor.item_index != self.focus.item_index or self.anchor.byte_offset != self.focus.byte_offset;
    }

    pub fn ordered(self: *const VirtualSelection) struct { lo: VirtualCursor, hi: VirtualCursor } {
        if (VirtualCursor.lessThan(self.focus, self.anchor)) {
            return .{ .lo = self.focus, .hi = self.anchor };
        }
        return .{ .lo = self.anchor, .hi = self.focus };
    }

    /// Returns the selected byte slice `[lo_byte..hi_byte)` for `item_index` (clamped to `item_len`),
    /// or `null` if `item_index` is outside the active selection.
    pub fn itemSelectedByteRange(self: *const VirtualSelection, item_index: u32, item_len: u32) ?[2]u32 {
        if (!self.hasNonEmptyRange()) return null;
        const ord = self.ordered();
        if (item_index < ord.lo.item_index or item_index > ord.hi.item_index) return null;
        const lo_b: u32 = if (item_index == ord.lo.item_index) @min(ord.lo.byte_offset, item_len) else 0;
        const hi_b: u32 = if (item_index == ord.hi.item_index) @min(ord.hi.byte_offset, item_len) else item_len;
        if (hi_b < lo_b) return .{ lo_b, lo_b };
        return .{ lo_b, hi_b };
    }

    // A row refresh can leave either endpoint inside a code point. Trim inward for both copy and highlight.
    fn itemSelectedUtf8Range(self: *const VirtualSelection, item_index: u32, text: []const u8) ?[2]u32 {
        const range = self.itemSelectedByteRange(item_index, @intCast(text.len)) orelse return null;
        const hi: u32 = @intCast(utf8SafePrefixLen(text, range[1]));
        var lo = @min(range[0], hi);
        while (lo < hi and (text[lo] & 0xC0) == 0x80) lo += 1;
        return .{ lo, hi };
    }

    /// Copies the selected UTF-8 text across one or more virtualized rows (`item_texts`)
    /// into `out_buf` separated by `\n`, without splitting multi-byte UTF-8 codepoints.
    pub fn extractSelectedUtf8(
        self: *const VirtualSelection,
        item_texts: []const []const u8,
        out_buf: []u8,
    ) usize {
        if (!self.hasNonEmptyRange() or item_texts.len == 0 or out_buf.len == 0) return 0;
        const ord = self.ordered();
        const first_idx: usize = @min(@as(usize, ord.lo.item_index), item_texts.len - 1);
        const last_idx: usize = @min(@as(usize, ord.hi.item_index), item_texts.len - 1);

        var written: usize = 0;
        var idx: usize = first_idx;
        while (idx <= last_idx) : (idx += 1) {
            const row_text = item_texts[idx];
            const range = self.itemSelectedUtf8Range(@intCast(idx), row_text) orelse continue;
            if (idx > first_idx) {
                if (written + 1 > out_buf.len) break;
                out_buf[written] = '\n';
                written += 1;
            }
            const slice = row_text[range[0]..range[1]];
            const avail = out_buf.len - written;
            const to_copy = utf8SafePrefixLen(slice, avail);
            if (to_copy > 0) {
                @memcpy(out_buf[written .. written + to_copy], slice[0..to_copy]);
                written += to_copy;
            }
            if (to_copy < slice.len) break;
        }
        return written;
    }
};

pub fn utf8SafePrefixLen(slice: []const u8, max_bytes: usize) usize {
    if (slice.len <= max_bytes) return slice.len;
    var end = max_bytes;
    while (end > 0 and (slice[end] & 0xC0) == 0x80) {
        end -= 1;
    }
    return end;
}

/// Static-capacity Fenwick (Binary Indexed Tree) height index for variable-height virtualized
/// lists up to `max_items` rows. Zero recursion, zero heap allocations after startup,
/// O(log N) updates and scroll queries.
pub fn VirtualHeightIndexType(comptime max_items: u32) type {
    comptime {
        assert(max_items >= 1);
    }
    const max_step: usize = @as(usize, 1) << @intCast(std.math.log2_int(u32, max_items));
    return struct {
        const Self = @This();
        pub const MAX_ITEMS: u32 = max_items;

        heights: [max_items]f32 = @splat(0.0),
        /// 1-indexed Fenwick tree storing prefix sums in f64 for drift-free accumulation.
        bit: [max_items + 1]f64 = @splat(0.0),
        item_count: u32 = 0,
        total_height: f64 = 0.0,

        pub fn reset(self: *Self) void {
            @memset(&self.heights, 0.0);
            @memset(&self.bit, 0.0);
            self.item_count = 0;
            self.total_height = 0.0;
        }

        /// Initializes `count` items with a uniform estimated height in O(N).
        pub fn initUniform(self: *Self, count: u32, default_height: f32) void {
            assert(count <= max_items);
            assert(std.math.isFinite(default_height) and default_height >= 0.0);
            self.reset();
            self.item_count = count;
            const dh: f64 = @floatCast(default_height);
            self.total_height = dh * @as(f64, @floatFromInt(count));

            var i: u32 = 0;
            while (i < count) : (i += 1) {
                self.heights[i] = default_height;
                const idx: usize = i + 1;
                self.bit[idx] += dh;
                const parent = idx + (idx & (~idx +% 1));
                if (parent <= count) {
                    self.bit[parent] += self.bit[idx];
                }
            }
        }

        /// Updates the height of item `index` in O(log N).
        pub fn setHeight(self: *Self, index: u32, new_height: f32) void {
            assert(index < self.item_count);
            assert(std.math.isFinite(new_height) and new_height >= 0.0);

            const old_h: f64 = @floatCast(self.heights[index]);
            const new_h: f64 = @floatCast(new_height);
            const delta = new_h - old_h;
            self.heights[index] = new_height;
            self.total_height += delta;

            var idx: usize = index + 1;
            while (idx <= self.item_count) {
                self.bit[idx] += delta;
                idx += idx & (~idx +% 1);
            }
        }

        /// Returns the cumulative Y offset of item `index` (sum of heights[0..index]) in O(log N).
        pub fn offsetOf(self: *const Self, index: u32) f32 {
            assert(index <= self.item_count);
            var sum: f64 = 0.0;
            var idx: usize = index;
            while (idx > 0) {
                sum += self.bit[idx];
                idx -= idx & (~idx +% 1);
            }
            return @floatCast(sum);
        }

        /// Finds the first item whose bottom edge exceeds `y` via O(log N) binary lifting.
        pub fn findIndexAtY(self: *const Self, y: f32) u32 {
            assert(std.math.isFinite(y));
            if (self.item_count == 0 or y <= 0.0) return 0;
            const target: f64 = @floatCast(y);
            if (target >= self.total_height) return self.item_count - 1;

            var idx: usize = 0;
            var acc: f64 = 0.0;
            var step: usize = max_step;
            while (step > 0) : (step >>= 1) {
                const next = idx + step;
                if (next <= self.item_count and acc + self.bit[next] <= target) {
                    idx = next;
                    acc += self.bit[next];
                }
            }
            return @intCast(@min(idx, self.item_count - 1));
        }

        /// Computes the visible item slice `[first_index..last_index)` for a viewport with overscan.
        pub fn visibleRange(
            self: *const Self,
            scroll_y: f32,
            viewport_h: f32,
            overscan_items: u32,
        ) VisibleRange {
            assert(std.math.isFinite(scroll_y));
            assert(std.math.isFinite(viewport_h) and viewport_h >= 0.0);
            if (self.item_count == 0) {
                return .{ .first_index = 0, .last_index = 0, .first_item_y = 0.0, .total_height = 0.0 };
            }

            const raw_first = self.findIndexAtY(@max(0.0, scroll_y));
            const raw_last = self.findIndexAtY(@max(0.0, scroll_y + viewport_h));
            const first = if (raw_first > overscan_items) raw_first - overscan_items else 0;
            const last = @min(self.item_count, raw_last + 1 + overscan_items);

            return .{
                .first_index = first,
                .last_index = last,
                .first_item_y = self.offsetOf(first),
                .total_height = @floatCast(self.total_height),
            };
        }
    };
}

/// Default 65,536-row Fenwick height index for variable-height virtualized lists.
pub const VirtualHeightIndex = VirtualHeightIndexType(MAX_VIRTUAL_ITEMS);

/// Zero-storage O(1) virtualized viewport calculator for uniform-height lists and grids
/// (such as `DataGrid` and `VirtualDataGrid`). Supports arbitrary `u32` item counts without
/// allocating a 65,536-entry Fenwick height index.
pub const UniformVirtualViewport = struct {
    item_count: u32 = 0,
    row_height: f32 = 32.0,
    row_gap: f32 = 0.0,
    scroll_y: f64 = 0.0,
    overscan_items: u32 = 1,

    fn safeRowHeight(self: *const UniformVirtualViewport) f32 {
        return if (std.math.isFinite(self.row_height) and self.row_height > 0.0) self.row_height else 1.0;
    }

    fn safeRowGap(self: *const UniformVirtualViewport) f32 {
        return if (std.math.isFinite(self.row_gap) and self.row_gap >= 0.0) self.row_gap else 0.0;
    }

    pub fn stride(self: *const UniformVirtualViewport) f32 {
        return self.safeRowHeight() + self.safeRowGap();
    }

    pub fn strideF64(self: *const UniformVirtualViewport) f64 {
        return @as(f64, @floatCast(self.safeRowHeight())) + @as(f64, @floatCast(self.safeRowGap()));
    }

    pub fn totalHeight(self: *const UniformVirtualViewport) f64 {
        if (self.item_count == 0) return 0.0;
        const rh: f64 = @floatCast(self.safeRowHeight());
        const rg: f64 = @floatCast(self.safeRowGap());
        return @as(f64, @floatFromInt(self.item_count)) * rh +
            @as(f64, @floatFromInt(self.item_count - 1)) * rg;
    }

    pub fn maxScrollY(self: *const UniformVirtualViewport, viewport_h: f32) f64 {
        const vh: f64 = if (std.math.isFinite(viewport_h) and viewport_h > 0.0) @floatCast(viewport_h) else 0.0;
        return @max(0.0, self.totalHeight() - vh);
    }

    pub fn clampedScrollY(self: *const UniformVirtualViewport, viewport_h: f32) f64 {
        const cur = if (std.math.isFinite(self.scroll_y)) self.scroll_y else 0.0;
        return std.math.clamp(cur, 0.0, self.maxScrollY(viewport_h));
    }

    pub fn scrollTo(self: *UniformVirtualViewport, target_y: f64, viewport_h: f32) void {
        if (!std.math.isFinite(target_y)) return;
        self.scroll_y = std.math.clamp(target_y, 0.0, self.maxScrollY(viewport_h));
    }

    pub fn scrollBy(self: *UniformVirtualViewport, delta_y: f64, viewport_h: f32) void {
        if (!std.math.isFinite(delta_y)) return;
        const current = self.clampedScrollY(viewport_h);
        self.scrollTo(current + delta_y, viewport_h);
    }

    pub fn offsetOf(self: *const UniformVirtualViewport, index: u32) f64 {
        const clamped = @min(index, self.item_count);
        return @as(f64, @floatFromInt(clamped)) * self.strideF64();
    }

    /// Returns the row index covering `content_y`, or `null` if `content_y` falls outside
    /// `[0, totalHeight)` or inside an inter-row gap.
    pub fn indexAtY(self: *const UniformVirtualViewport, content_y: f64) ?u32 {
        if (self.item_count == 0 or !std.math.isFinite(content_y) or content_y < 0.0) return null;
        const st = self.strideF64();
        const idx_f = @floor(content_y / st);
        if (idx_f < 0.0 or idx_f >= @as(f64, @floatFromInt(self.item_count))) return null;
        const idx: u32 = @intFromFloat(idx_f);
        const local_y = content_y - @as(f64, @floatFromInt(idx)) * st;
        const rh: f64 = @floatCast(self.safeRowHeight());
        if (local_y >= rh) return null;
        return idx;
    }

    pub fn ensureIndexVisible(self: *UniformVirtualViewport, index: u32, viewport_h: f32) void {
        if (index >= self.item_count) return;
        const vh: f64 = if (std.math.isFinite(viewport_h) and viewport_h > 0.0) @floatCast(viewport_h) else 0.0;
        const rh: f64 = @floatCast(self.safeRowHeight());
        const top = self.offsetOf(index);
        if (rh >= vh) {
            self.scrollTo(top, viewport_h);
            return;
        }
        const cur = self.clampedScrollY(viewport_h);
        const bottom = top + rh;
        if (top < cur) {
            self.scrollTo(top, viewport_h);
        } else if (bottom > cur + vh) {
            self.scrollTo(bottom - vh, viewport_h);
        } else {
            self.scroll_y = cur;
        }
    }

    pub fn visibleRange(self: *const UniformVirtualViewport, viewport_h: f32) VisibleRange {
        const total_h = self.totalHeight();
        if (self.item_count == 0 or !std.math.isFinite(viewport_h) or viewport_h <= 0.0) {
            return .{ .first_index = 0, .last_index = 0, .first_item_y = 0.0, .total_height = @floatCast(total_h) };
        }
        const scroll64 = self.clampedScrollY(viewport_h);
        const st = self.strideF64();
        const rh: f64 = @floatCast(self.safeRowHeight());
        const bottom64: f64 = scroll64 + @as(f64, @floatCast(viewport_h));

        const first_vis: u32 = if (scroll64 < rh)
            0
        else blk: {
            const f = @floor((scroll64 - rh) / st) + 1.0;
            const capped = @min(f, @as(f64, @floatFromInt(self.item_count)));
            break :blk @intFromFloat(capped);
        };
        const end_vis_f = @ceil(bottom64 / st);
        const end_vis: u32 = @intFromFloat(@min(end_vis_f, @as(f64, @floatFromInt(self.item_count))));

        const first = @min(first_vis -| self.overscan_items, self.item_count);
        const last = @min(self.item_count, @max(first, end_vis +| self.overscan_items));
        return .{
            .first_index = first,
            .last_index = last,
            .first_item_y = @floatCast(self.offsetOf(first)),
            .total_height = @floatCast(total_h),
        };
    }
};

/// High-level deterministic virtualized scroll container with 2D pointer hit-testing,
/// rich/monospace span rendering, and multi-row text selection.
pub const VirtualScrollContainer = struct {
    index: VirtualHeightIndex = .{},
    scroll_y: f32 = 0.0,
    viewport_x: f32 = 0.0,
    viewport_y: f32 = 0.0,
    viewport_w: f32 = 640.0,
    viewport_h: f32 = 360.0,
    padding_x: f32 = 12.0,
    px_height: u16 = 14,
    overscan_items: u32 = 2,
    selection: VirtualSelection = .{},
    atlas: ?*const atlas_mod.GlyphAtlas = null,

    pub fn initUniform(
        self: *VirtualScrollContainer,
        count: u32,
        row_height: f32,
        viewport_x: f32,
        viewport_y: f32,
        viewport_w: f32,
        viewport_h: f32,
    ) void {
        self.index.initUniform(count, row_height);
        self.scroll_y = 0.0;
        self.viewport_x = viewport_x;
        self.viewport_y = viewport_y;
        self.viewport_w = @max(1.0, viewport_w);
        self.viewport_h = @max(1.0, viewport_h);
        self.padding_x = 12.0;
        self.px_height = 14;
        self.overscan_items = 2;
        self.selection.clear();
        self.atlas = null;
    }

    /// Updates the height of row `index` in O(log N) and clamps `scroll_y` to the updated content bounds.
    pub fn setRowHeight(self: *VirtualScrollContainer, index: u32, new_height: f32) void {
        self.index.setHeight(index, new_height);
        self.scroll_y = std.math.clamp(self.scroll_y, 0.0, self.maxScrollY());
    }

    pub fn maxScrollY(self: *const VirtualScrollContainer) f32 {
        const total: f32 = @floatCast(self.index.total_height);
        return @max(0.0, total - self.viewport_h);
    }

    pub fn scrollTo(self: *VirtualScrollContainer, target_y: f32) void {
        if (!std.math.isFinite(target_y)) return;
        self.scroll_y = std.math.clamp(target_y, 0.0, self.maxScrollY());
    }

    pub fn scrollBy(self: *VirtualScrollContainer, delta_y: f32) void {
        if (!std.math.isFinite(delta_y)) return;
        self.scrollTo(self.scroll_y + delta_y);
    }

    pub fn ensureIndexVisible(self: *VirtualScrollContainer, item_index: u32) void {
        if (item_index >= self.index.item_count) return;
        const top = self.index.offsetOf(item_index);
        const bottom = top + self.index.heights[item_index];
        if (top < self.scroll_y) {
            self.scrollTo(top);
        } else if (bottom > self.scroll_y + self.viewport_h) {
            self.scrollTo(bottom - self.viewport_h);
        }
    }

    pub fn visibleRange(self: *const VirtualScrollContainer) VisibleRange {
        return self.index.visibleRange(self.scroll_y, self.viewport_h, self.overscan_items);
    }

    fn measureSegmentWidth(
        ga_opt: ?*const atlas_mod.GlyphAtlas,
        seg: []const u8,
        px_height: u16,
        weight: atlas_mod.FontWeight,
    ) f32 {
        if (seg.len == 0) return 0.0;
        if (ga_opt) |ga| return ga.measureWidthWeighted(seg, px_height, weight);
        var pos: usize = 0;
        var acc: f32 = 0.0;
        var prev_cp: ?u21 = null;
        while (pos < seg.len) {
            const step = atlas_mod.decodeOneUtf8(seg[pos..]);
            if (step.len == 0) break;
            acc += atlas_mod.GlyphAtlas.measurePairAdvanceDefault(prev_cp, step.cp, px_height);
            prev_cp = step.cp;
            pos += step.len;
        }
        return acc;
    }

    /// Computes the horizontal pixel offset of `target_byte` in `row_text` using the exact same
    /// run boundaries, font weights, and per-run advances used when drawing `row_spans`.
    pub fn measureRowByteOffsetX(
        self: *const VirtualScrollContainer,
        ga_opt: ?*const atlas_mod.GlyphAtlas,
        row_text: []const u8,
        row_spans: []const RichTextSpan,
        target_byte: u32,
    ) f32 {
        const clamped_target: usize = @min(row_text.len, @as(usize, target_byte));
        if (clamped_target == 0 or row_text.len == 0) return 0.0;
        if (row_spans.len == 0) {
            return measureSegmentWidth(ga_opt, row_text[0..clamped_target], self.px_height, .regular);
        }

        var acc: f32 = 0.0;
        var prev_end: usize = 0;
        for (row_spans) |sp| {
            const s_lo: usize = @max(prev_end, @min(row_text.len, @as(usize, sp.start_byte)));
            const s_hi: usize = @min(row_text.len, @as(usize, sp.end_byte));
            if (s_lo > prev_end) {
                const gap_hi = @min(clamped_target, s_lo);
                if (gap_hi > prev_end) {
                    acc += measureSegmentWidth(ga_opt, row_text[prev_end..gap_hi], self.px_height, .regular);
                }
                if (clamped_target <= s_lo) return acc;
            }
            if (s_hi <= s_lo) {
                prev_end = @max(prev_end, s_hi);
                continue;
            }
            const seg_hi = @min(clamped_target, s_hi);
            if (seg_hi > s_lo) {
                acc += measureSegmentWidth(ga_opt, row_text[s_lo..seg_hi], self.px_height, sp.weight);
            }
            if (clamped_target <= s_hi) return acc;
            prev_end = s_hi;
        }
        if (clamped_target > prev_end) {
            acc += measureSegmentWidth(ga_opt, row_text[prev_end..clamped_target], self.px_height, .regular);
        }
        return acc;
    }

    fn hitTestSegmentAtX(
        ga_opt: ?*const atlas_mod.GlyphAtlas,
        row_text: []const u8,
        seg_lo: usize,
        seg_hi: usize,
        weight: atlas_mod.FontWeight,
        px_height: u16,
        local_x: f32,
        acc_in: *f32,
    ) ?u32 {
        var pos: usize = seg_lo;
        var prev_cp: ?u21 = null;
        while (pos < seg_hi) {
            const step = atlas_mod.decodeOneUtf8(row_text[pos..seg_hi]);
            if (step.len == 0) break;
            const cw = if (ga_opt) |ga|
                ga.measurePairAdvanceWeighted(prev_cp, step.cp, px_height, weight)
            else
                atlas_mod.GlyphAtlas.measurePairAdvanceDefault(prev_cp, step.cp, px_height);
            if (local_x < acc_in.* + cw * 0.5) return @intCast(pos);
            acc_in.* += cw;
            prev_cp = step.cp;
            pos += step.len;
        }
        return null;
    }

    /// Maps a viewport-space pointer coordinate `(px, py)` to a `VirtualCursor` (`item_index`, `byte_offset`).
    pub fn hitTestCursor(
        self: *const VirtualScrollContainer,
        item_texts: []const []const u8,
        px: f32,
        py: f32,
    ) ?VirtualCursor {
        return self.hitTestCursorWithAtlasAndSpans(self.atlas, item_texts, null, px, py);
    }

    /// Maps a viewport-space pointer coordinate `(px, py)` to a `VirtualCursor` respecting styled row spans.
    pub fn hitTestCursorWithSpans(
        self: *const VirtualScrollContainer,
        item_texts: []const []const u8,
        item_spans: ?[]const []const RichTextSpan,
        px: f32,
        py: f32,
    ) ?VirtualCursor {
        return self.hitTestCursorWithAtlasAndSpans(self.atlas, item_texts, item_spans, px, py);
    }

    /// Maps a viewport-space pointer coordinate `(px, py)` to a `VirtualCursor` using `ga_opt` (or the default face).
    pub fn hitTestCursorWithAtlas(
        self: *const VirtualScrollContainer,
        ga_opt: ?*const atlas_mod.GlyphAtlas,
        item_texts: []const []const u8,
        px: f32,
        py: f32,
    ) ?VirtualCursor {
        return self.hitTestCursorWithAtlasAndSpans(ga_opt, item_texts, null, px, py);
    }

    /// Maps a viewport-space pointer coordinate `(px, py)` to a `VirtualCursor` using the exact same
    /// run boundaries, font weights, and advances as `emitVisibleRowInstances`.
    pub fn hitTestCursorWithAtlasAndSpans(
        self: *const VirtualScrollContainer,
        ga_opt: ?*const atlas_mod.GlyphAtlas,
        item_texts: []const []const u8,
        item_spans: ?[]const []const RichTextSpan,
        px: f32,
        py: f32,
    ) ?VirtualCursor {
        if (self.index.item_count == 0 or item_texts.len == 0) return null;
        const content_y = @max(0.0, (py - self.viewport_y) + self.scroll_y);
        const item_idx = @min(self.index.findIndexAtY(content_y), @as(u32, @intCast(item_texts.len - 1)));
        const row_text = item_texts[item_idx];
        const local_x = (px - self.viewport_x) - self.padding_x;
        if (local_x <= 0.0) return .{ .item_index = item_idx, .byte_offset = 0 };

        const row_spans: []const RichTextSpan = if (item_spans) |all_spans|
            (if (item_idx < all_spans.len) all_spans[item_idx] else &.{})
        else
            &.{};

        var acc: f32 = 0.0;
        if (row_spans.len == 0) {
            if (hitTestSegmentAtX(ga_opt, row_text, 0, row_text.len, .regular, self.px_height, local_x, &acc)) |b| {
                return .{ .item_index = item_idx, .byte_offset = b };
            }
            return .{ .item_index = item_idx, .byte_offset = @intCast(row_text.len) };
        }

        var prev_end: usize = 0;
        for (row_spans) |sp| {
            const s_lo: usize = @max(prev_end, @min(row_text.len, @as(usize, sp.start_byte)));
            const s_hi: usize = @min(row_text.len, @as(usize, sp.end_byte));
            if (s_lo > prev_end) {
                if (hitTestSegmentAtX(ga_opt, row_text, prev_end, s_lo, .regular, self.px_height, local_x, &acc)) |b| {
                    return .{ .item_index = item_idx, .byte_offset = b };
                }
            }
            if (s_hi <= s_lo) {
                prev_end = @max(prev_end, s_hi);
                continue;
            }
            if (hitTestSegmentAtX(ga_opt, row_text, s_lo, s_hi, sp.weight, self.px_height, local_x, &acc)) |b| {
                return .{ .item_index = item_idx, .byte_offset = b };
            }
            prev_end = s_hi;
        }
        if (prev_end < row_text.len) {
            if (hitTestSegmentAtX(ga_opt, row_text, prev_end, row_text.len, .regular, self.px_height, local_x, &acc)) |b| {
                return .{ .item_index = item_idx, .byte_offset = b };
            }
        }
        return .{ .item_index = item_idx, .byte_offset = @intCast(row_text.len) };
    }

    /// Emits visible row selection highlight rectangles and rich/monospace styled glyph instances
    /// clipped to `[viewport_x, viewport_y, viewport_w, viewport_h]`.
    pub fn emitVisibleRowInstances(
        self: *const VirtualScrollContainer,
        ga: *atlas_mod.GlyphAtlas,
        tokens: *const theme.ThemeTokens,
        item_texts: []const []const u8,
        item_spans: ?[]const []const RichTextSpan,
        out_instances: []instance.Instance,
        out_count: *u32,
    ) !VisibleRange {
        const range = self.visibleRange();
        if (range.first_index >= range.last_index or item_texts.len == 0) return range;

        const clip: [4]f32 = .{ self.viewport_x, self.viewport_y, self.viewport_w, self.viewport_h };
        const px_f: f32 = @floatFromInt(self.px_height);
        const last_clamped = @min(range.last_index, @as(u32, @intCast(item_texts.len)));

        var idx: u32 = range.first_index;
        while (idx < last_clamped) : (idx += 1) {
            const row_top = self.viewport_y + (self.index.offsetOf(idx) - self.scroll_y);
            const row_h = self.index.heights[idx];
            if (row_top + row_h <= self.viewport_y or row_top >= self.viewport_y + self.viewport_h) continue;

            const row_text = item_texts[idx];
            const text_x = self.viewport_x + self.padding_x;
            const text_y = row_top + (row_h - px_f) * 0.5;
            const row_spans: []const RichTextSpan = if (item_spans) |all_spans|
                (if (idx < all_spans.len) all_spans[idx] else &.{})
            else
                &.{};

            // 1. Emit selection highlight rect if this row is selected, measuring both endpoints
            // with the row's styled span boundaries/weights and taking sw = x1 - x0.
            if (self.selection.itemSelectedUtf8Range(idx, row_text)) |sel| {
                if (sel[1] > sel[0]) {
                    const x0 = self.measureRowByteOffsetX(ga, row_text, row_spans, sel[0]);
                    const x1 = self.measureRowByteOffsetX(ga, row_text, row_spans, sel[1]);
                    const sw = @max(0.0, x1 - x0);
                    if (sw > 0.0) {
                        if (out_count.* >= out_instances.len) return error.OutOfInstanceCapacity;
                        out_instances[out_count.*] = .{
                            .rect = .{ text_x + x0, row_top + 2.0, sw, @max(4.0, row_h - 4.0) },
                            .radii = .{ 3.0, 3.0, 3.0, 3.0 },
                            .fill_rgba = .{ tokens.accent[0], tokens.accent[1], tokens.accent[2], 0.28 },
                            .clip_rect = clip,
                            .kind = @backingInt(instance.Kind.rect),
                            .flags = instance.Instance.FLAG_CLIP_ENABLED,
                            .node_id = idx + 1,
                            .z_order = out_count.*,
                        };
                        out_count.* += 1;
                    }
                }
            }

            // 2. Emit rich/monospace spans (or plain row text if no spans provided for this row).
            if (row_spans.len == 0) {
                try ga.emitText(out_instances, out_count, row_text, text_x, text_y, self.px_height, tokens.text_primary, clip);
            } else {
                var cur_x = text_x;
                var prev_end: usize = 0;
                for (row_spans) |sp| {
                    const s_lo: usize = @max(prev_end, @min(row_text.len, @as(usize, sp.start_byte)));
                    const s_hi: usize = @min(row_text.len, @as(usize, sp.end_byte));
                    if (s_lo > prev_end) {
                        const gap_seg = row_text[prev_end..s_lo];
                        try ga.emitTextWeighted(out_instances, out_count, gap_seg, cur_x, text_y, self.px_height, .regular, tokens.text_primary, clip);
                        cur_x += ga.measureWidthWeighted(gap_seg, self.px_height, .regular);
                    }
                    if (s_hi <= s_lo) {
                        prev_end = @max(prev_end, s_hi);
                        continue;
                    }
                    const seg = row_text[s_lo..s_hi];
                    const col = sp.kind.resolveColor(tokens);
                    try ga.emitTextWeighted(out_instances, out_count, seg, cur_x, text_y, self.px_height, sp.weight, col, clip);
                    cur_x += ga.measureWidthWeighted(seg, self.px_height, sp.weight);
                    prev_end = s_hi;
                }
                if (prev_end < row_text.len) {
                    const tail_seg = row_text[prev_end..row_text.len];
                    try ga.emitTextWeighted(out_instances, out_count, tail_seg, cur_x, text_y, self.px_height, .regular, tokens.text_primary, clip);
                }
            }
        }
        return range;
    }
};

test "virtual height index handles 65536 variable-height rows in O(log N)" {
    const gpa = std.testing.allocator;
    const vhi = try gpa.create(VirtualHeightIndex);
    defer gpa.destroy(vhi);

    vhi.initUniform(65536, 32.0);
    try std.testing.expectApproxEqAbs(@as(f32, 32.0 * 1000.0), vhi.offsetOf(1000), 0.01);

    // Grow item 500 from 32px to 132px (+100px).
    vhi.setHeight(500, 132.0);
    try std.testing.expectApproxEqAbs(@as(f32, 32.0 * 1000.0 + 100.0), vhi.offsetOf(1000), 0.01);

    const range = vhi.visibleRange(32.0 * 1000.0 + 100.0, 320.0, 2);
    try std.testing.expectEqual(@as(u32, 998), range.first_index);
    try std.testing.expectEqual(@as(u32, 1013), range.last_index);
}

test "virtual selection excludes a partial code point after a row refresh" {
    var selection: VirtualSelection = .{};
    selection.begin(0, 0);
    selection.update(0, 1);

    var buf: [16]u8 = undefined;
    const before = selection.extractSelectedUtf8(&.{"eclair"}, &buf);
    try std.testing.expectEqualStrings("e", buf[0..before]);

    const after = selection.extractSelectedUtf8(&.{"éclair"}, &buf);
    try std.testing.expect(std.unicode.utf8ValidateSlice(buf[0..after]));
    try std.testing.expectEqual(@as(usize, 0), after);

    selection.begin(0, 1);
    selection.update(0, 2);
    try std.testing.expectEqual(@as(usize, 0), selection.extractSelectedUtf8(&.{"界"}, &buf));
}

test "virtual selection keeps whole UTF-8 code points across refreshed rows in either direction" {
    var buf: [16]u8 = undefined;
    for ([_]bool{ false, true }) |reverse| {
        var selection: VirtualSelection = .{};
        if (reverse) {
            selection.begin(1, 4);
            selection.update(0, 1);
        } else {
            selection.begin(0, 1);
            selection.update(1, 4);
        }

        const before = selection.extractSelectedUtf8(&.{ "abcd", "efgh" }, &buf);
        try std.testing.expectEqualStrings("bcd\nefgh", buf[0..before]);

        const rows = [_][]const u8{ "🌍é", "界→" };
        const short = selection.extractSelectedUtf8(&rows, buf[0..5]);
        try std.testing.expectEqualStrings("é\n", buf[0..short]);

        const after = selection.extractSelectedUtf8(&rows, &buf);
        try std.testing.expect(std.unicode.utf8ValidateSlice(buf[0..after]));
        try std.testing.expectEqualStrings("é\n界", buf[0..after]);
    }
}

test "virtual scroll container renders bounded visible window, hit-tests 2D cursors, and extracts multi-row selected UTF-8" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    const vsc = try gpa.create(VirtualScrollContainer);
    defer gpa.destroy(vsc);
    vsc.initUniform(5, 24.0, 0.0, 0.0, 480.0, 72.0);
    vsc.overscan_items = 0;

    const rows = [_][]const u8{
        "[P0] auth/token.zig:42 missing signature check",
        "+ const verified = try token.verify(key);",
        "- const verified = true;",
        "[P2] net/pump.zig:108 idle connection timeout",
        "Done: 4 checks completed",
    };

    const row0_spans = [_]RichTextSpan{
        .{ .start_byte = 0, .end_byte = 4, .kind = .finding_p0, .weight = .bold },
        .{ .start_byte = 4, .end_byte = 46, .kind = .monospace, .weight = .regular },
    };
    const row1_spans = [_]RichTextSpan{
        .{ .start_byte = 0, .end_byte = 41, .kind = .diff_add, .weight = .regular },
    };
    const all_spans = [_][]const RichTextSpan{
        &row0_spans,
        &row1_spans,
        &.{},
        &.{},
        &.{},
    };

    // Select from byte 5 of row 0 ("auth/token.zig:42 missing signature check") through byte 16 of row 1 ("+ const verified")
    vsc.selection.begin(0, 5);
    vsc.selection.update(1, 16);

    var clip_out: [256]u8 = undefined;
    const copied_len = vsc.selection.extractSelectedUtf8(&rows, &clip_out);
    try std.testing.expectEqualStrings("auth/token.zig:42 missing signature check\n+ const verified", clip_out[0..copied_len]);

    // Hit-test pointer inside row 1
    const cur = vsc.hitTestCursor(&rows, 40.0, 30.0);
    try std.testing.expect(cur != null);
    try std.testing.expectEqual(@as(u32, 1), cur.?.item_index);

    // Emit visible rows (only 3 rows visible in 72px viewport with 24px row height and 0 overscan)
    const dark = theme.resolve(true);
    var instances: [256]instance.Instance = @splat(.{});
    var inst_count: u32 = 0;
    const vis = try vsc.emitVisibleRowInstances(ga, dark, &rows, &all_spans, &instances, &inst_count);
    try std.testing.expectEqual(@as(u32, 0), vis.first_index);
    try std.testing.expectEqual(@as(u32, 4), vis.last_index);
    try std.testing.expect(inst_count > 30);
}

test "virtual scroll container aligns hit-testing and selection highlights with mixed regular and bold UTF-8 spans" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    // Upload wider bold glyph overrides so .bold and .regular advances differ significantly.
    const dummy_bmp: [16]u8 = @splat(255);
    for ([_]u21{ '[', 'A', 'L', 'E', 'R', 'T', 0x2192, ']', ' ' }) |cp| {
        const reg_adv = atlas_mod.GlyphAtlas.measureCodepoint(cp, 14);
        _ = try ga.uploadGlyphR8(cp, 14, .bold, 4, 4, reg_adv + 4.0, &dummy_bmp, 4);
    }

    const vsc = try gpa.create(VirtualScrollContainer);
    defer gpa.destroy(vsc);
    vsc.initUniform(1, 24.0, 10.0, 20.0, 480.0, 48.0);
    vsc.overscan_items = 0;
    vsc.atlas = ga;

    // Mixed bold + regular UTF-8 row with multi-byte symbol "→" across a span boundary:
    // Bytes 0..10: "[ALERT→] " (bold, 11 bytes: '['=1, 'A'=1, 'L'=1, 'E'=1, 'R'=1, 'T'=1, '→'=3, ']'=1, ' '=1)
    // Bytes 11..23: "AV token ok" (regular, 11 bytes)
    const row0 = "[ALERT→] AV token ok";
    const rows = [_][]const u8{row0};
    const row0_spans = [_]RichTextSpan{
        .{ .start_byte = 0, .end_byte = 11, .kind = .finding_p0, .weight = .bold },
        .{ .start_byte = 11, .end_byte = @intCast(row0.len), .kind = .monospace, .weight = .regular },
    };
    const all_spans = [_][]const RichTextSpan{&row0_spans};

    const text_x = vsc.viewport_x + vsc.padding_x;
    // Measure exact endpoint positions across the bold->regular boundary (from "ERT→] " into "AV"):
    // "E" starts at byte 3; "V" ends at byte 13 ("AV" is bytes 11..13).
    const x_byte3 = vsc.measureRowByteOffsetX(ga, row0, &row0_spans, 3);
    const x_byte11 = vsc.measureRowByteOffsetX(ga, row0, &row0_spans, 11);
    const x_byte13 = vsc.measureRowByteOffsetX(ga, row0, &row0_spans, 13);

    // Bold width for 0..11 must be strictly larger than regular width for 0..11.
    const reg_byte11 = ga.measureWidthWeighted(row0[0..11], vsc.px_height, .regular);
    try std.testing.expect(x_byte11 > reg_byte11 + 5.0);

    // Click/drag hit-testing at the exact rendered positions must resolve to byte 3 and byte 13.
    const hit_start = vsc.hitTestCursorWithSpans(&rows, &all_spans, text_x + x_byte3 + 1.0, 30.0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 0), hit_start.item_index);
    try std.testing.expectEqual(@as(u32, 3), hit_start.byte_offset);

    const hit_end = vsc.hitTestCursorWithSpans(&rows, &all_spans, text_x + x_byte13 + 1.0, 30.0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 0), hit_end.item_index);
    try std.testing.expectEqual(@as(u32, 13), hit_end.byte_offset);

    // Select via the hit-tested click/drag byte offsets across the bold/regular span boundary.
    vsc.selection.begin(hit_start.item_index, hit_start.byte_offset);
    vsc.selection.update(hit_end.item_index, hit_end.byte_offset);

    var clip_out: [128]u8 = undefined;
    const copied_len = vsc.selection.extractSelectedUtf8(&rows, &clip_out);
    try std.testing.expectEqualStrings("ERT→] AV", clip_out[0..copied_len]);

    // Emit instances and verify the selection highlight rect (instance 0) matches x0 and x1 - x0,
    // and aligns with the drawn glyph positions of 'E' and the glyph following 'V' (' ').
    const dark = theme.resolve(true);
    var instances: [128]instance.Instance = @splat(.{});
    var inst_count: u32 = 0;
    _ = try vsc.emitVisibleRowInstances(ga, dark, &rows, &all_spans, &instances, &inst_count);
    try std.testing.expect(inst_count > 5);

    const sel_inst = instances[0];
    try std.testing.expectEqual(@backingInt(instance.Kind.rect), sel_inst.kind);
    try std.testing.expectApproxEqAbs(text_x + x_byte3, sel_inst.rect[0], 0.01);
    try std.testing.expectApproxEqAbs(x_byte13 - x_byte3, sel_inst.rect[2], 0.01);

    // A stale end inside the arrow must leave it out of both the copy and the highlight.
    vsc.selection.update(0, 8);
    const trimmed_len = vsc.selection.extractSelectedUtf8(&rows, &clip_out);
    try std.testing.expectEqualStrings("ERT", clip_out[0..trimmed_len]);
    inst_count = 0;
    _ = try vsc.emitVisibleRowInstances(ga, dark, &rows, &all_spans, &instances, &inst_count);
    const x_byte6 = vsc.measureRowByteOffsetX(ga, row0, &row0_spans, 6);
    try std.testing.expectEqual(@backingInt(instance.Kind.rect), instances[0].kind);
    try std.testing.expectApproxEqAbs(x_byte6 - x_byte3, instances[0].rect[2], 0.01);
}

test "UniformVirtualViewport handles 100k rows with zero array storage and exact range math" {
    var vp: UniformVirtualViewport = .{
        .item_count = 100_000,
        .row_height = 32.0,
        .row_gap = 4.0,
        .overscan_items = 0,
    };

    try std.testing.expectApproxEqAbs(@as(f32, 36.0), vp.stride(), 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 100_000.0 * 32.0 + 99_999.0 * 4.0), vp.totalHeight(), 1.0);

    // Exact 2-row viewport [0..72) covers rows 0 ([0..32)) and 1 ([36..68)).
    const r0 = vp.visibleRange(72.0);
    try std.testing.expectEqual(@as(u32, 0), r0.first_index);
    try std.testing.expectEqual(@as(u32, 2), r0.last_index);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), r0.first_item_y, 0.001);

    // Scroll to row 0's bottom edge (y=32): only row 1 is visible in [32..72).
    vp.scrollTo(32.0, 40.0);
    const r1 = vp.visibleRange(40.0);
    try std.testing.expectEqual(@as(u32, 1), r1.first_index);
    try std.testing.expectEqual(@as(u32, 2), r1.last_index);

    // Hit-test distinguishes row body from inter-row gap.
    try std.testing.expectEqual(@as(?u32, 0), vp.indexAtY(31.9));
    try std.testing.expectEqual(@as(?u32, null), vp.indexAtY(32.5));
    try std.testing.expectEqual(@as(?u32, 1), vp.indexAtY(36.0));

    // Jump deep into the list (row 50,000) and verify ensureIndexVisible + clamping.
    vp.ensureIndexVisible(50_000, 360.0);
    const r_mid = vp.visibleRange(360.0);
    try std.testing.expect(r_mid.first_index <= 50_000 and 50_000 < r_mid.last_index);

    // Non-finite scroll inputs are ignored safely.
    const saved = vp.scroll_y;
    vp.scrollTo(std.math.nan(f64), 360.0);
    vp.scrollBy(std.math.inf(f64), 360.0);
    try std.testing.expectApproxEqAbs(saved, vp.scroll_y, 0.001);
}

test "VirtualHeightIndexType supports compact capacities without 65k allocation" {
    const SmallIndex = VirtualHeightIndexType(64);
    try std.testing.expect(@sizeOf(SmallIndex) < 2048);

    var idx: SmallIndex = .{};
    idx.initUniform(10, 20.0);
    idx.setHeight(3, 50.0);
    try std.testing.expectApproxEqAbs(@as(f32, 230.0), @as(f32, @floatCast(idx.total_height)), 0.001);
    try std.testing.expectEqual(@as(u32, 3), idx.findIndexAtY(85.0));
    try std.testing.expectEqual(@as(u32, 4), idx.findIndexAtY(115.0));
}

test "UniformVirtualViewport preserves final-row reachability at 100M rows, shrink-scroll delta, and tall-row stability" {
    // 1. 100M rows: f64 scroll/offset math keeps the final row reachable and hit-testable.
    var huge: UniformVirtualViewport = .{
        .item_count = 100_000_000,
        .row_height = 32.0,
        .row_gap = 4.0,
        .overscan_items = 0,
    };
    const max_s = huge.maxScrollY(92.0);
    huge.scrollTo(max_s, 92.0);
    const r_end = huge.visibleRange(92.0);
    try std.testing.expect(r_end.last_index == 100_000_000);
    try std.testing.expect(r_end.first_index < r_end.last_index);
    try std.testing.expectEqual(@as(?u32, 99_999_999), huge.indexAtY(huge.offsetOf(99_999_999) + 10.0));

    // 2. Shrinking item_count clamps the starting scroll before applying an upward delta.
    var shrink: UniformVirtualViewport = .{
        .item_count = 100,
        .row_height = 32.0,
        .row_gap = 0.0,
        .overscan_items = 0,
    };
    shrink.scrollTo(shrink.maxScrollY(100.0), 100.0);
    shrink.item_count = 20;
    const new_max = shrink.maxScrollY(100.0);
    shrink.scrollBy(-32.0, 100.0);
    try std.testing.expectApproxEqAbs(new_max - 32.0, shrink.scroll_y, 0.001);

    // 3. Tall row (row_height > viewport_h) aligns consistently to row top without oscillating.
    var tall: UniformVirtualViewport = .{
        .item_count = 5,
        .row_height = 32.0,
        .row_gap = 0.0,
        .overscan_items = 0,
    };
    tall.ensureIndexVisible(0, 10.0);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), tall.scroll_y, 0.001);
    tall.ensureIndexVisible(0, 10.0);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), tall.scroll_y, 0.001);
}
