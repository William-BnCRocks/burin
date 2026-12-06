const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const theme = @import("theme.zig");
const atlas_mod = @import("atlas.zig");
const kit = @import("kit.zig");
const syntax = @import("syntax.zig");
const a11y = @import("a11y.zig");

pub const MAX_DIFF_LINES: u32 = 256;
pub const MAX_LINE_BYTES: u32 = 160;
pub const MAX_HUNKS: u32 = 64;
pub const DEFAULT_LCS_WINDOW: u32 = 64;

pub const DiffConfig = struct {
    max_diff_lines: u32 = MAX_DIFF_LINES,
    max_line_bytes: u32 = MAX_LINE_BYTES,
    max_hunks: u32 = MAX_HUNKS,
    lcs_window_lines: u32 = DEFAULT_LCS_WINDOW,
};

pub const DiffOp = enum(u8) {
    equal,
    delete_old,
    insert_new,
};

pub const DiffHunk = struct {
    index: u32 = 0,
    start_row: u32 = 0,
    end_row: u32 = 0, // exclusive
    old_start: u32 = 0,
    old_count: u32 = 0,
    new_start: u32 = 0,
    new_count: u32 = 0,
    added: u32 = 0,
    removed: u32 = 0,
};

pub const EmitOptions = struct {
    first_row: u32 = 0,
    active_row: ?u32 = null,
    active_hunk: ?u32 = null,
    row_height: f32 = 25.0,
    show_controls: bool = true,
    action_id_base: u32 = 1000,
    /// When true, also emit `a11y.ActionItem` entries for visible diff rows after the 4 nav controls.
    emit_row_a11y: bool = true,
};

pub const EmitResult = struct {
    first_row: u32 = 0,
    visible_rows: u32 = 0,
    rows_per_page: u32 = 0,
    current_page: u32 = 0,
    total_pages: u32 = 1,
    hunk_count: u32 = 0,
    active_hunk: ?u32 = null,
    prev_hunk_row: ?u32 = null,
    next_hunk_row: ?u32 = null,
    prev_page_row: ?u32 = null,
    next_page_row: ?u32 = null,
    truncated: bool = false,
    hunks_truncated: bool = false,
    prev_hunk_rect: [4]f32 = .{ 0, 0, 0, 0 },
    next_hunk_rect: [4]f32 = .{ 0, 0, 0, 0 },
    prev_page_rect: [4]f32 = .{ 0, 0, 0, 0 },
    next_page_rect: [4]f32 = .{ 0, 0, 0, 0 },
    a11y_emitted: u32 = 0,
};

pub const ACTION_PREV_HUNK_OFFSET: u32 = 0;
pub const ACTION_NEXT_HUNK_OFFSET: u32 = 1;
pub const ACTION_PREV_PAGE_OFFSET: u32 = 2;
pub const ACTION_NEXT_PAGE_OFFSET: u32 = 3;
pub const ACTION_ROW_OFFSET: u32 = 4;

fn utf8TruncateLen(str: []const u8, max_bytes: usize) usize {
    if (str.len <= max_bytes) return str.len;
    var n = max_bytes;
    while (n > 0 and (str[n] & 0xC0) == 0x80) {
        n -= 1;
    }
    return n;
}

pub fn DiffLineOf(comptime max_line_bytes: u32) type {
    comptime {
        assert(max_line_bytes > 0);
        assert(max_line_bytes <= std.math.maxInt(u16));
    }
    return struct {
        const Self = @This();

        op: DiffOp = .equal,
        old_line_no: u32 = 0, // 0 if insert_new
        new_line_no: u32 = 0, // 0 if delete_old
        text: [max_line_bytes]u8 = @splat(0),
        text_len: u16 = 0,
        truncated: bool = false,

        pub fn init(op: DiffOp, old_no: u32, new_no: u32, str: []const u8) Self {
            var d: Self = .{
                .op = op,
                .old_line_no = old_no,
                .new_line_no = new_no,
            };
            const l = utf8TruncateLen(str, d.text.len);
            if (l > 0) @memcpy(d.text[0..l], str[0..l]);
            d.text_len = @intCast(l);
            d.truncated = l < str.len;
            return d;
        }

        pub fn textSlice(self: *const Self) []const u8 {
            return self.text[0..self.text_len];
        }
    };
}

pub const DiffLine = DiffLineOf(MAX_LINE_BYTES);

/// Static-capacity code diff engine and windowed unified diff view emitter.
/// Computes line-level LCS diffs via prefix/suffix trimming plus bounded windowed
/// iterative dynamic programming (zero recursion, zero heap allocations), extracts
/// navigable hunk metadata, supports row/page windowing, and emits `a11y.ActionItem`s.
pub fn DiffBufferOf(comptime cfg: DiffConfig) type {
    comptime {
        assert(cfg.max_diff_lines > 0);
        assert(cfg.max_line_bytes > 0 and cfg.max_line_bytes <= std.math.maxInt(u16));
        assert(cfg.max_hunks > 0);
        assert(cfg.lcs_window_lines >= 8 and cfg.lcs_window_lines <= 128);
    }

    return struct {
        const Self = @This();
        pub const Line = DiffLineOf(cfg.max_line_bytes);
        pub const config = cfg;

        lines: [cfg.max_diff_lines]Line = @splat(.{}),
        line_count: u32 = 0,
        added_count: u32 = 0,
        removed_count: u32 = 0,
        hunks: [cfg.max_hunks]DiffHunk = @splat(.{}),
        hunk_count: u32 = 0,
        total_old_lines: u32 = 0,
        total_new_lines: u32 = 0,
        truncated: bool = false,
        hunks_truncated: bool = false,

        /// Stack-safe in-place initializer for heap-allocated large `DiffBufferOf` instances.
        pub fn initInPlace(self: *Self) void {
            self.line_count = 0;
            self.added_count = 0;
            self.removed_count = 0;
            self.hunk_count = 0;
            self.total_old_lines = 0;
            self.total_new_lines = 0;
            self.truncated = false;
            self.hunks_truncated = false;
        }

        pub fn reset(self: *Self) void {
            self.initInPlace();
        }

        fn pushLine(self: *Self, op: DiffOp, old_no: u32, new_no: u32, text: []const u8) void {
            if (self.line_count >= cfg.max_diff_lines) {
                self.truncated = true;
                return;
            }
            self.lines[self.line_count] = Line.init(op, old_no, new_no, text);
            self.line_count += 1;
            switch (op) {
                .insert_new => self.added_count += 1,
                .delete_old => self.removed_count += 1,
                .equal => {},
            }
        }

        const WindowAdvance = struct {
            old_consumed: usize,
            new_consumed: usize,
        };

        fn diffWindow(
            self: *Self,
            old_slice: []const []const u8,
            new_slice: []const []const u8,
            old_ahead: []const []const u8,
            new_ahead: []const []const u8,
            old_base: usize,
            new_base: usize,
            more_after: bool,
        ) WindowAdvance {
            const W: usize = cfg.lcs_window_lines;
            const m = old_slice.len;
            const n = new_slice.len;
            assert(m <= W and n <= W);

            var dp: [W + 1][W + 1]u16 = @splat(@splat(0));

            var i: usize = m;
            while (i > 0) {
                i -= 1;
                var j: usize = n;
                while (j > 0) {
                    j -= 1;
                    if (std.mem.eql(u8, old_slice[i], new_slice[j])) {
                        dp[i][j] = dp[i + 1][j + 1] + 1;
                    } else {
                        dp[i][j] = @max(dp[i + 1][j], dp[i][j + 1]);
                    }
                }
            }

            // When more lines follow this window and at least one LCS match exists,
            // stop right after the last matched equal line so unmatched tail lines
            // re-align cleanly with the next window instead of causing false splits.
            var stop_o: usize = m;
            var stop_n: usize = n;
            if (more_after and dp[0][0] > 0) {
                var ti: usize = 0;
                var tj: usize = 0;
                while (ti < m or tj < n) {
                    if (ti < m and tj < n and std.mem.eql(u8, old_slice[ti], new_slice[tj])) {
                        ti += 1;
                        tj += 1;
                        stop_o = ti;
                        stop_n = tj;
                    } else if (ti < m and (tj == n or dp[ti + 1][tj] >= dp[ti][tj + 1])) {
                        ti += 1;
                    } else {
                        tj += 1;
                    }
                }
            } else if (more_after and dp[0][0] == 0 and m > 0 and n > 0) {
                // Bounded look-ahead to avoid emitting false deletions when a full window
                // of pure insertions (or pure deletions) precedes an unchanged anchor line.
                const look_cap: usize = @min(@as(usize, cfg.max_diff_lines), W * 8);
                var new_match_dist: ?usize = null;
                const new_limit = @min(new_ahead.len, look_cap);
                for (0..new_limit) |k| {
                    if (std.mem.eql(u8, old_slice[0], new_ahead[k])) {
                        new_match_dist = k;
                        break;
                    }
                }
                var old_match_dist: ?usize = null;
                const old_limit = @min(old_ahead.len, look_cap);
                for (0..old_limit) |k| {
                    if (std.mem.eql(u8, new_slice[0], old_ahead[k])) {
                        old_match_dist = k;
                        break;
                    }
                }
                if (new_match_dist != null and (old_match_dist == null or new_match_dist.? <= old_match_dist.?)) {
                    for (0..n) |k| {
                        self.pushLine(.insert_new, 0, @intCast(new_base + k + 1), new_slice[k]);
                    }
                    return .{ .old_consumed = 0, .new_consumed = n };
                } else if (old_match_dist != null) {
                    for (0..m) |k| {
                        self.pushLine(.delete_old, @intCast(old_base + k + 1), 0, old_slice[k]);
                    }
                    return .{ .old_consumed = m, .new_consumed = 0 };
                }
            }

            var oi: usize = 0;
            var nj: usize = 0;
            while (oi < stop_o or nj < stop_n) {
                if (oi < stop_o and nj < stop_n and std.mem.eql(u8, old_slice[oi], new_slice[nj])) {
                    self.pushLine(.equal, @intCast(old_base + oi + 1), @intCast(new_base + nj + 1), old_slice[oi]);
                    oi += 1;
                    nj += 1;
                } else if (oi < stop_o and (nj == stop_n or dp[oi + 1][nj] >= dp[oi][nj + 1])) {
                    self.pushLine(.delete_old, @intCast(old_base + oi + 1), 0, old_slice[oi]);
                    oi += 1;
                } else {
                    self.pushLine(.insert_new, 0, @intCast(new_base + nj + 1), new_slice[nj]);
                    nj += 1;
                }
            }
            return .{ .old_consumed = stop_o, .new_consumed = stop_n };
        }

        fn buildHunks(self: *Self) void {
            self.hunk_count = 0;
            self.hunks_truncated = false;
            var i: u32 = 0;
            while (i < self.line_count) {
                if (self.lines[i].op == .equal) {
                    i += 1;
                    continue;
                }
                const start = i;
                var old_start: u32 = 0;
                var new_start: u32 = 0;
                var old_count: u32 = 0;
                var new_count: u32 = 0;
                var added: u32 = 0;
                var removed: u32 = 0;

                while (i < self.line_count and self.lines[i].op != .equal) : (i += 1) {
                    const dl = &self.lines[i];
                    if (dl.op == .delete_old) {
                        if (old_start == 0) old_start = dl.old_line_no;
                        old_count += 1;
                        removed += 1;
                    } else if (dl.op == .insert_new) {
                        if (new_start == 0) new_start = dl.new_line_no;
                        new_count += 1;
                        added += 1;
                    }
                }

                if (self.hunk_count < cfg.max_hunks) {
                    self.hunks[self.hunk_count] = .{
                        .index = self.hunk_count,
                        .start_row = start,
                        .end_row = i,
                        .old_start = old_start,
                        .old_count = old_count,
                        .new_start = new_start,
                        .new_count = new_count,
                        .added = added,
                        .removed = removed,
                    };
                    self.hunk_count += 1;
                } else {
                    self.hunks_truncated = true;
                }
            }
        }

        /// Computes a deterministic LCS line diff between arbitrarily large `old_lines`
        /// and `new_lines` using prefix/suffix trimming and bounded windowed DP
        /// (zero recursion, zero heap allocations). Records `truncated = true` if output
        /// exceeds `cfg.max_diff_lines`.
        pub fn computeDiff(self: *Self, old_lines: []const []const u8, new_lines: []const []const u8) void {
            self.reset();
            self.total_old_lines = @intCast(@min(old_lines.len, std.math.maxInt(u32)));
            self.total_new_lines = @intCast(@min(new_lines.len, std.math.maxInt(u32)));

            const m = old_lines.len;
            const n = new_lines.len;

            // 1. Common prefix.
            var prefix: usize = 0;
            while (prefix < m and prefix < n and std.mem.eql(u8, old_lines[prefix], new_lines[prefix])) {
                prefix += 1;
            }

            // 2. Common suffix (non-overlapping with prefix).
            var suffix: usize = 0;
            while (suffix < (m - prefix) and suffix < (n - prefix) and
                std.mem.eql(u8, old_lines[m - 1 - suffix], new_lines[n - 1 - suffix]))
            {
                suffix += 1;
            }

            // Emit common prefix.
            var p: usize = 0;
            while (p < prefix and !self.truncated) : (p += 1) {
                self.pushLine(.equal, @intCast(p + 1), @intCast(p + 1), old_lines[p]);
            }

            // 3. Diff the changed middle region in bounded LCS windows.
            const old_end = m - suffix;
            const new_end = n - suffix;
            const W: usize = cfg.lcs_window_lines;
            var oi: usize = prefix;
            var nj: usize = prefix;
            while ((oi < old_end or nj < new_end) and !self.truncated) {
                while (oi < old_end and nj < new_end and !self.truncated and std.mem.eql(u8, old_lines[oi], new_lines[nj])) {
                    self.pushLine(.equal, @intCast(oi + 1), @intCast(nj + 1), old_lines[oi]);
                    oi += 1;
                    nj += 1;
                }
                if (self.truncated or (oi >= old_end and nj >= new_end)) break;
                const o_chunk_end = @min(oi + W, old_end);
                const n_chunk_end = @min(nj + W, new_end);
                const more_after = (o_chunk_end < old_end) or (n_chunk_end < new_end);
                const adv = self.diffWindow(
                    old_lines[oi..o_chunk_end],
                    new_lines[nj..n_chunk_end],
                    old_lines[o_chunk_end..old_end],
                    new_lines[n_chunk_end..new_end],
                    oi,
                    nj,
                    more_after,
                );
                oi += adv.old_consumed;
                nj += adv.new_consumed;
            }

            // 4. Emit common suffix.
            var s: usize = 0;
            while (s < suffix and !self.truncated) : (s += 1) {
                const old_idx = old_end + s;
                const new_idx = new_end + s;
                self.pushLine(.equal, @intCast(old_idx + 1), @intCast(new_idx + 1), old_lines[old_idx]);
            }

            // 5. Extract hunk metadata for navigation & a11y.
            self.buildHunks();
        }

        pub fn hunkCount(self: *const Self) u32 {
            return self.hunk_count;
        }

        pub fn hunk(self: *const Self, index: u32) ?DiffHunk {
            if (index >= self.hunk_count) return null;
            return self.hunks[index];
        }

        pub fn hunkForRow(self: *const Self, row: u32) ?u32 {
            var i: u32 = 0;
            while (i < self.hunk_count) : (i += 1) {
                if (row >= self.hunks[i].start_row and row < self.hunks[i].end_row) {
                    return i;
                }
            }
            return null;
        }

        pub fn nextHunkRow(self: *const Self, current_row: u32) ?u32 {
            var i: u32 = 0;
            while (i < self.hunk_count) : (i += 1) {
                if (self.hunks[i].start_row > current_row) {
                    return self.hunks[i].start_row;
                }
            }
            return null;
        }

        pub fn prevHunkRow(self: *const Self, current_row: u32) ?u32 {
            var i: u32 = self.hunk_count;
            while (i > 0) {
                i -= 1;
                if (self.hunks[i].end_row <= current_row) {
                    return self.hunks[i].start_row;
                }
            }
            return null;
        }

        pub fn jumpToHunk(self: *const Self, hunk_idx: u32, context_lines: u32) u32 {
            if (hunk_idx >= self.hunk_count) return 0;
            const start = self.hunks[hunk_idx].start_row;
            return if (start > context_lines) start - context_lines else 0;
        }

        pub fn pageCount(self: *const Self, rows_per_page: u32) u32 {
            if (rows_per_page == 0 or self.line_count == 0) return 1;
            return 1 + (self.line_count - 1) / rows_per_page;
        }

        pub fn pageStartRow(self: *const Self, page_idx: u32, rows_per_page: u32) u32 {
            if (rows_per_page == 0 or self.line_count == 0) return 0;
            const total = self.pageCount(rows_per_page);
            const clamped_page = @min(page_idx, total - 1);
            const row = std.math.mul(u32, clamped_page, rows_per_page) catch (self.line_count - 1);
            return @min(row, self.line_count - 1);
        }

        pub fn clampedFirstRow(self: *const Self, first_row: u32, visible_rows: u32) u32 {
            if (self.line_count == 0 or visible_rows == 0) return 0;
            if (self.line_count <= visible_rows) return 0;
            const last_page_start = self.pageStartRow(self.pageCount(visible_rows) - 1, visible_rows);
            const max_start = @max(self.line_count - visible_rows, last_page_start);
            return @min(first_row, max_start);
        }

        pub fn emitWindowed(
            self: *const Self,
            ui: *kit.DrawBuilder,
            ga: *atlas_mod.GlyphAtlas,
            x: f32,
            y: f32,
            w: f32,
            h: f32,
            title: []const u8,
            opts: EmitOptions,
            a11y_out: ?[]a11y.ActionItem,
        ) !EmitResult {
            try ui.card(x, y, w, h, 16.0, true);
            try ga.emitText(ui.buf, &ui.len, title, x + 18.0, y + 16.0, 12, .{ 0.58, 0.64, 0.72, 1.0 }, .{ x + 16.0, y + 10.0, @max(0.0, w - 260.0), 26.0 });

            var add_buf: [20]u8 = undefined;
            const add_str = std.fmt.bufPrint(&add_buf, "+{d} ADDED", .{self.added_count}) catch "+0";
            var rem_buf: [20]u8 = undefined;
            const rem_str = std.fmt.bufPrint(&rem_buf, "-{d} REMOVED", .{self.removed_count}) catch "-0";
            try ui.badge(x + w - 236.0, y + 12.0, add_str, .{ 0.20, 0.83, 0.60, 1.0 });
            try ui.badge(x + w - 122.0, y + 12.0, rem_str, .{ 0.96, 0.45, 0.71, 1.0 });

            const row_h: f32 = if (std.math.isFinite(opts.row_height) and opts.row_height >= 16.0 and opts.row_height <= 128.0)
                opts.row_height
            else
                25.0;
            const row_stride: f32 = row_h + 2.0;
            const top_y = y + 46.0;
            const has_footer = opts.show_controls and std.math.isFinite(h) and std.math.isFinite(w) and h >= 120.0 and w >= 360.0;
            const footer_h: f32 = if (has_footer) 34.0 else 0.0;
            const bottom_limit = y + h - 10.0 - footer_h;
            const avail_h = if (std.math.isFinite(bottom_limit) and std.math.isFinite(top_y))
                @max(0.0, bottom_limit - top_y)
            else
                0.0;
            const rows_per_page: u32 = if (avail_h >= row_h) blk: {
                const raw = @floor((avail_h + 2.0) / row_stride);
                const max_f: f32 = @floatFromInt(cfg.max_diff_lines);
                break :blk @max(@as(u32, 1), @as(u32, @intFromFloat(@min(raw, max_f))));
            } else 0;

            const first_row = if (rows_per_page > 0) self.clampedFirstRow(opts.first_row, rows_per_page) else 0;
            const total_pages = self.pageCount(rows_per_page);
            const current_page: u32 = if (rows_per_page > 0) @min(first_row / rows_per_page, total_pages - 1) else 0;

            const nav_anchor = opts.active_row orelse first_row;
            const resolved_hunk: ?u32 = if (opts.active_hunk) |ah|
                (if (ah < self.hunk_count) ah else null)
            else
                self.hunkForRow(nav_anchor);
            const prev_hunk_row = self.prevHunkRow(nav_anchor);
            const next_hunk_row = self.nextHunkRow(nav_anchor);
            const prev_page_row: ?u32 = if (current_page > 0) self.pageStartRow(current_page - 1, rows_per_page) else null;
            const next_page_row: ?u32 = if (current_page + 1 < total_pages) self.pageStartRow(current_page + 1, rows_per_page) else null;

            var result: EmitResult = .{
                .first_row = first_row,
                .visible_rows = 0,
                .rows_per_page = rows_per_page,
                .current_page = current_page,
                .total_pages = total_pages,
                .hunk_count = self.hunk_count,
                .active_hunk = resolved_hunk,
                .prev_hunk_row = prev_hunk_row,
                .next_hunk_row = next_hunk_row,
                .prev_page_row = prev_page_row,
                .next_page_row = next_page_row,
                .truncated = self.truncated,
                .hunks_truncated = self.hunks_truncated,
            };

            const footer_y = y + h - 36.0;
            if (has_footer) {
                result.prev_hunk_rect = .{ x + 12.0, footer_y, 82.0, 24.0 };
                result.next_hunk_rect = .{ x + 100.0, footer_y, 82.0, 24.0 };
                result.prev_page_rect = .{ x + w - 168.0, footer_y, 74.0, 24.0 };
                result.next_page_rect = .{ x + w - 88.0, footer_y, 76.0, 24.0 };
            }

            var a11y_count: u32 = 0;
            if (has_footer) {
                if (a11y_out) |out| {
                    a11y_count = self.writeNavA11y(result, opts.action_id_base, out);
                }
            }

            var vis_idx: u32 = 0;
            while (vis_idx < rows_per_page and (first_row + vis_idx) < self.line_count) : (vis_idx += 1) {
                const row_idx = first_row + vis_idx;
                const ry = top_y + @as(f32, @floatFromInt(vis_idx)) * row_stride;
                if (ry + row_h > bottom_limit + 0.5) break;

                const dl = &self.lines[row_idx];
                const is_focus = if (opts.active_row) |ar| (ar == row_idx) else false;
                const in_active_hunk = if (resolved_hunk) |ah|
                    (ah < self.hunk_count and row_idx >= self.hunks[ah].start_row and row_idx < self.hunks[ah].end_row)
                else
                    false;

                const bg_col: theme.Color = switch (dl.op) {
                    .equal => if (is_focus) .{ 0.12, 0.22, 0.42, 0.70 } else .{ 0.05, 0.08, 0.15, 0.65 },
                    .insert_new => if (is_focus or in_active_hunk) .{ 0.08, 0.32, 0.24, 0.86 } else .{ 0.06, 0.26, 0.20, 0.78 },
                    .delete_old => if (is_focus or in_active_hunk) .{ 0.34, 0.10, 0.20, 0.86 } else .{ 0.28, 0.08, 0.16, 0.78 },
                };
                const border_col: theme.Color = switch (dl.op) {
                    .equal => if (is_focus) .{ 0.22, 0.74, 0.97, 0.65 } else .{ 1.0, 1.0, 1.0, 0.06 },
                    .insert_new => if (is_focus) .{ 0.35, 0.96, 0.72, 0.95 } else .{ 0.20, 0.83, 0.60, 0.75 },
                    .delete_old => if (is_focus) .{ 0.99, 0.60, 0.80, 0.95 } else .{ 0.96, 0.45, 0.71, 0.75 },
                };
                const row_rect = [4]f32{ x + 12.0, ry, w - 24.0, row_h };
                try ui.push(.{
                    .rect = row_rect,
                    .radii = .{ 6, 6, 6, 6 },
                    .fill_rgba = bg_col,
                    .border_rgba = border_col,
                    .border_width = 1.0,
                });

                const marker: []const u8 = switch (dl.op) {
                    .equal => " ",
                    .insert_new => "+",
                    .delete_old => "-",
                };
                const m_col: theme.Color = switch (dl.op) {
                    .equal => .{ 0.45, 0.52, 0.64, 1.0 },
                    .insert_new => .{ 0.20, 0.83, 0.60, 1.0 },
                    .delete_old => .{ 0.96, 0.45, 0.71, 1.0 },
                };

                var num_buf: [20]u8 = undefined;
                const lno: u32 = if (dl.new_line_no > 0) dl.new_line_no else dl.old_line_no;
                const num_str = if (lno >= 100)
                    std.fmt.bufPrint(&num_buf, "{d:0>3} {s}", .{ lno, marker }) catch marker
                else
                    std.fmt.bufPrint(&num_buf, "{d:0>2} {s}", .{ lno, marker }) catch marker;
                try ga.emitText(ui.buf, &ui.len, num_str, x + 20.0, ry + 7.0, 10, m_col, null);

                const code_x = if (lno >= 100) x + 70.0 else x + 64.0;
                const code_clip = [4]f32{ code_x - 4.0, ry, @max(0.0, (x + w - 16.0) - (code_x - 4.0)), row_h };
                const code_str = dl.textSlice();
                var spans: [syntax.MAX_TOKENS_PER_LINE]syntax.TokenSpan = undefined;
                const toks = syntax.tokenizeLine(code_str, &spans);
                const char_adv: f32 = 10.0 * 0.62;
                var rendered_end: usize = 0;
                for (toks) |tok| {
                    const sub = code_str[tok.start..tok.end];
                    const tx = code_x + @as(f32, @floatFromInt(tok.start)) * char_adv;
                    const tcol = syntax.colorForKind(tok.kind);
                    try ga.emitText(ui.buf, &ui.len, sub, tx, ry + 7.0, 10, tcol, code_clip);
                    if (tok.end > rendered_end) rendered_end = tok.end;
                }
                if (rendered_end < code_str.len) {
                    const tail = code_str[rendered_end..];
                    const tx = code_x + @as(f32, @floatFromInt(rendered_end)) * char_adv;
                    try ga.emitText(ui.buf, &ui.len, tail, tx, ry + 7.0, 10, syntax.colorForKind(.plain), code_clip);
                }

                if (opts.emit_row_a11y and opts.action_id_base != 0) {
                    if (a11y_out) |out| {
                        const row_offset = std.math.add(u32, ACTION_ROW_OFFSET, row_idx) catch null;
                        const row_action_id = if (row_offset) |ro|
                            (std.math.add(u32, opts.action_id_base, ro) catch null)
                        else
                            null;
                        if (row_action_id) |aid| {
                            if (a11y_count < out.len) {
                                var lbl_buf: [64]u8 = undefined;
                                const op_tag: []const u8 = switch (dl.op) {
                                    .equal => "Ctx",
                                    .insert_new => "Add",
                                    .delete_old => "Del",
                                };
                                const preview_len = utf8TruncateLen(code_str, 40);
                                const lbl = std.fmt.bufPrint(&lbl_buf, "L{d} {s}: {s}", .{
                                    lno,
                                    op_tag,
                                    code_str[0..preview_len],
                                }) catch op_tag;
                                var item = a11y.ActionItem.initWithCaps(
                                    aid,
                                    lbl,
                                    a11y.ActionItem.CAP_FOCUS | a11y.ActionItem.CAP_SELECT,
                                    true,
                                    row_rect,
                                );
                                item.focused = is_focus;
                                out[a11y_count] = item;
                                a11y_count += 1;
                            }
                        }
                    }
                }
            }
            result.visible_rows = vis_idx;

            if (has_footer) {
                try emitNavButton(ui, ga, result.prev_hunk_rect, "PREV HUNK", prev_hunk_row != null);
                try emitNavButton(ui, ga, result.next_hunk_rect, "NEXT HUNK", next_hunk_row != null);
                try emitNavButton(ui, ga, result.prev_page_rect, "PREV PG", prev_page_row != null);
                try emitNavButton(ui, ga, result.next_page_rect, "NEXT PG", next_page_row != null);

                var status_buf: [48]u8 = undefined;
                const hunk_disp: u32 = if (resolved_hunk) |ah| ah + 1 else 0;
                const status_str = if (self.truncated or self.hunks_truncated)
                    std.fmt.bufPrint(&status_buf, "HUNK {d}/{d}  PG {d}/{d}  TRUNC", .{
                        hunk_disp,
                        self.hunk_count,
                        current_page + 1,
                        total_pages,
                    }) catch "DIFF"
                else
                    std.fmt.bufPrint(&status_buf, "HUNK {d}/{d}  PG {d}/{d}", .{
                        hunk_disp,
                        self.hunk_count,
                        current_page + 1,
                        total_pages,
                    }) catch "DIFF";
                const status_x = x + 190.0;
                const status_w = @max(0.0, result.prev_page_rect[0] - status_x - 8.0);
                if (status_w >= 60.0) {
                    try ga.emitText(
                        ui.buf,
                        &ui.len,
                        status_str,
                        status_x,
                        footer_y + 7.0,
                        10,
                        .{ 0.64, 0.72, 0.84, 1.0 },
                        .{ status_x, footer_y, status_w, 24.0 },
                    );
                }
            }

            result.a11y_emitted = a11y_count;
            return result;
        }

        /// Writes the 4 diff navigation `a11y.ActionItem` controls (`Prev hunk`, `Next hunk`,
        /// `Prev page`, `Next page`) into `out` from an `EmitResult`, returning how many were written.
        pub fn writeNavA11y(
            self: *const Self,
            res: EmitResult,
            action_id_base: u32,
            out: []a11y.ActionItem,
        ) u32 {
            _ = self;
            if (action_id_base == 0) return 0;
            const id_prev_hunk = std.math.add(u32, action_id_base, ACTION_PREV_HUNK_OFFSET) catch return 0;
            const id_next_hunk = std.math.add(u32, action_id_base, ACTION_NEXT_HUNK_OFFSET) catch return 0;
            const id_prev_page = std.math.add(u32, action_id_base, ACTION_PREV_PAGE_OFFSET) catch return 0;
            const id_next_page = std.math.add(u32, action_id_base, ACTION_NEXT_PAGE_OFFSET) catch return 0;
            var n: u32 = 0;
            const nav_caps = a11y.ActionItem.DEFAULT_UI_BUTTON_CAPS | a11y.ActionItem.CAP_NAVIGATE;
            if (n < out.len) {
                out[n] = a11y.ActionItem.initWithCaps(
                    id_prev_hunk,
                    "Previous diff hunk",
                    nav_caps,
                    res.prev_hunk_row != null,
                    res.prev_hunk_rect,
                );
                n += 1;
            }
            if (n < out.len) {
                out[n] = a11y.ActionItem.initWithCaps(
                    id_next_hunk,
                    "Next diff hunk",
                    nav_caps,
                    res.next_hunk_row != null,
                    res.next_hunk_rect,
                );
                n += 1;
            }
            if (n < out.len) {
                out[n] = a11y.ActionItem.initWithCaps(
                    id_prev_page,
                    "Previous diff page",
                    nav_caps,
                    res.prev_page_row != null,
                    res.prev_page_rect,
                );
                n += 1;
            }
            if (n < out.len) {
                out[n] = a11y.ActionItem.initWithCaps(
                    id_next_page,
                    "Next diff page",
                    nav_caps,
                    res.next_page_row != null,
                    res.next_page_rect,
                );
                n += 1;
            }
            return n;
        }

        pub fn emit(
            self: *const Self,
            ui: *kit.DrawBuilder,
            ga: *atlas_mod.GlyphAtlas,
            x: f32,
            y: f32,
            w: f32,
            h: f32,
            title: []const u8,
            active_row: ?u32,
        ) !void {
            _ = try self.emitWindowed(ui, ga, x, y, w, h, title, .{
                .active_row = active_row,
                .show_controls = false,
            }, null);
        }
    };
}

fn emitNavButton(
    ui: *kit.DrawBuilder,
    ga: *atlas_mod.GlyphAtlas,
    rect: [4]f32,
    label: []const u8,
    enabled: bool,
) !void {
    const fill: theme.Color = if (enabled) .{ 0.11, 0.18, 0.30, 0.92 } else .{ 0.06, 0.09, 0.14, 0.55 };
    const border: theme.Color = if (enabled) .{ 0.22, 0.74, 0.97, 0.55 } else .{ 1.0, 1.0, 1.0, 0.08 };
    const text_col: theme.Color = if (enabled) .{ 0.90, 0.95, 1.0, 1.0 } else .{ 0.42, 0.48, 0.58, 0.75 };
    try ui.push(.{
        .rect = rect,
        .radii = .{ 6, 6, 6, 6 },
        .fill_rgba = fill,
        .border_rgba = border,
        .border_width = 1.0,
    });
    try ga.emitText(ui.buf, &ui.len, label, rect[0] + 8.0, rect[1] + 7.0, 10, text_col, rect);
}

pub const DiffBuffer = DiffBufferOf(.{});

test "diff buffer computes exact LCS additions, deletions, and unchanged lines" {
    var db: DiffBuffer = .{};
    const old_src = [_][]const u8{
        "pub fn step(dt: f32) void {",
        "    const v = dt * 2.0;",
        "    return;",
        "}",
    };
    const new_src = [_][]const u8{
        "pub fn step(dt: f32) void {",
        "    const v = dt * 4.0;",
        "    const w = v + 1.0;",
        "    return;",
        "}",
    };
    db.computeDiff(&old_src, &new_src);

    try std.testing.expectEqual(@as(u32, 2), db.added_count);
    try std.testing.expectEqual(@as(u32, 1), db.removed_count);
    try std.testing.expectEqual(@as(u32, 6), db.line_count);
    try std.testing.expectEqual(DiffOp.equal, db.lines[0].op);
    try std.testing.expectEqual(DiffOp.delete_old, db.lines[1].op);
    try std.testing.expectEqual(DiffOp.insert_new, db.lines[2].op);
    try std.testing.expectEqual(@as(u32, 1), db.hunkCount());
    const h0 = db.hunk(0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 1), h0.start_row);
    try std.testing.expectEqual(@as(u32, 4), h0.end_row);
    try std.testing.expectEqual(@as(u32, 2), h0.added);
    try std.testing.expectEqual(@as(u32, 1), h0.removed);
}

test "diff buffer handles >48 lines per side, >56-byte UTF-8 lines, hunk navigation, and paging" {
    var db: DiffBuffer = .{};
    var old_storage: [100][96]u8 = undefined;
    var new_storage: [102][96]u8 = undefined;
    var old_slices: [100][]const u8 = undefined;
    var new_slices: [102][]const u8 = undefined;

    for (0..100) |i| {
        old_slices[i] = try std.fmt.bufPrint(
            &old_storage[i],
            "const line_{d:0>3}_long_identifier_exceeding_fifty_six_bytes_payload = {d};",
            .{ i, i * 3 },
        );
    }
    var ni: usize = 0;
    for (0..100) |i| {
        if (i == 10) {
            new_slices[ni] = try std.fmt.bufPrint(
                &new_storage[ni],
                "const line_010_modified_with_utf8_ellipsis_\xe2\x80\xa6_beyond_56_bytes_check = 999;",
                .{},
            );
            ni += 1;
            new_slices[ni] = try std.fmt.bufPrint(
                &new_storage[ni],
                "const inserted_after_010_long_line_payload_over_fifty_six_bytes = 1001;",
                .{},
            );
            ni += 1;
        } else if (i == 75) {
            new_slices[ni] = try std.fmt.bufPrint(
                &new_storage[ni],
                "const line_075_second_hunk_far_past_48_lines_per_side_boundary = 7500;",
                .{},
            );
            ni += 1;
            new_slices[ni] = try std.fmt.bufPrint(
                &new_storage[ni],
                "const inserted_after_075_second_hunk_extra_line_for_paging_check = 7501;",
                .{},
            );
            ni += 1;
        } else {
            new_slices[ni] = old_slices[i];
            ni += 1;
        }
    }

    db.computeDiff(&old_slices, &new_slices);
    try std.testing.expect(!db.truncated);
    try std.testing.expectEqual(@as(u32, 100), db.total_old_lines);
    try std.testing.expectEqual(@as(u32, 102), db.total_new_lines);
    try std.testing.expectEqual(@as(u32, 4), db.added_count);
    try std.testing.expectEqual(@as(u32, 2), db.removed_count);
    try std.testing.expectEqual(@as(u32, 2), db.hunkCount());

    // Verify >56-byte line preserved without truncation.
    try std.testing.expect(db.lines[0].textSlice().len > 56);
    try std.testing.expect(!db.lines[0].truncated);

    // Verify hunk navigation across both hunks.
    const h0 = db.hunk(0) orelse return error.TestUnexpectedResult;
    const h1 = db.hunk(1) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 10), h0.start_row);
    try std.testing.expect(h1.start_row > 70);
    try std.testing.expectEqual(@as(?u32, h0.start_row), db.nextHunkRow(0));
    try std.testing.expectEqual(@as(?u32, h1.start_row), db.nextHunkRow(h0.start_row));
    try std.testing.expectEqual(@as(?u32, null), db.nextHunkRow(h1.start_row));
    try std.testing.expectEqual(@as(?u32, h0.start_row), db.prevHunkRow(h1.start_row));
    try std.testing.expectEqual(@as(?u32, h0.start_row), db.prevHunkRow(h1.start_row + 1));
    try std.testing.expectEqual(@as(?u32, null), db.prevHunkRow(h0.start_row));
    try std.testing.expectEqual(@as(?u32, null), db.prevHunkRow(h0.start_row + 1));
    try std.testing.expectEqual(@as(u32, h1.start_row - 3), db.jumpToHunk(1, 3));

    // Verify paging math.
    try std.testing.expectEqual(@as(u32, 11), db.pageCount(10));
    try std.testing.expectEqual(@as(u32, 20), db.pageStartRow(2, 10));
}

test "diff buffer emitWindowed emits paging metadata and a11y action items" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.initInPlace();

    const LargeDiff = DiffBufferOf(.{ .max_diff_lines = 64, .max_line_bytes = 128 });
    const db = try gpa.create(LargeDiff);
    defer gpa.destroy(db);
    db.initInPlace();

    var old_storage: [30][32]u8 = undefined;
    var new_storage: [30][32]u8 = undefined;
    var old_slices: [30][]const u8 = undefined;
    var new_slices: [30][]const u8 = undefined;
    for (0..30) |i| {
        old_slices[i] = try std.fmt.bufPrint(&old_storage[i], "old line {d}", .{i});
        new_slices[i] = if (i == 2 or i == 20)
            try std.fmt.bufPrint(&new_storage[i], "new line {d}", .{i})
        else
            old_slices[i];
    }
    db.computeDiff(&old_slices, &new_slices);

    var inst_buf: [2048]instance.Instance = undefined;
    var ui = kit.DrawBuilder.init(&inst_buf, theme.resolve(true), ga);
    var actions: [a11y.MAX_SURFACE_ACTIONS]a11y.ActionItem = @splat(.{});

    const res = try db.emitWindowed(&ui, ga, 0, 0, 560, 320, "CHANGES", .{
        .first_row = 0,
        .active_row = 2,
        .show_controls = true,
        .action_id_base = 500,
    }, &actions);

    try std.testing.expectEqual(@as(u32, 2), res.hunk_count);
    try std.testing.expectEqual(@as(?u32, 0), res.active_hunk);
    try std.testing.expect(res.total_pages >= 2);
    try std.testing.expectEqual(@as(?u32, null), res.prev_page_row);
    try std.testing.expect(res.next_page_row != null);
    try std.testing.expectEqual(@as(?u32, null), res.prev_hunk_row);
    try std.testing.expect(res.next_hunk_row != null);
    try std.testing.expect(res.a11y_emitted >= 4);

    // Nav action items: prev hunk disabled, next hunk enabled, prev page disabled, next page enabled.
    try std.testing.expectEqual(@as(u32, 500), actions[0].action_id);
    try std.testing.expect(!actions[0].enabled);
    try std.testing.expectEqual(@as(u32, 501), actions[1].action_id);
    try std.testing.expect(actions[1].enabled);
    try std.testing.expectEqual(@as(u32, 502), actions[2].action_id);
    try std.testing.expect(!actions[2].enabled);
    try std.testing.expectEqual(@as(u32, 503), actions[3].action_id);
    try std.testing.expect(actions[3].enabled);

    // Publish into ActionSurface and verify keyboard navigation / invocation works cleanly.
    var surf = a11y.ActionSurface.init(1);
    var inbox: a11y.ActionInbox(8) = .{};
    surf.publish(actions[0..res.a11y_emitted]);
    try std.testing.expect(surf.slice().len >= 4);
    const inv = try surf.invokeById(501, .keyboard, &inbox);
    try std.testing.expectEqual(@as(u32, 501), inv.action_id);
    // Disabled prev-hunk button must reject invocation.
    try std.testing.expectError(error.ActionDisabled, surf.invokeById(500, .keyboard, &inbox));
}

test "diff line truncates UTF-8 safely without splitting multi-byte sequences" {
    const SmallLine = DiffLineOf(6);
    // 5 ASCII bytes + 3-byte UTF-8 ellipsis (U+2026: E2 80 A6) = 8 bytes total.
    const line = SmallLine.init(.insert_new, 0, 1, "hello\xe2\x80\xa6");
    try std.testing.expect(line.truncated);
    try std.testing.expectEqualStrings("hello", line.textSlice());
    try std.testing.expect(std.unicode.utf8ValidateSlice(line.textSlice()));
}

test "diff_view review regressions: overflow safety, partial final page, look-ahead sync, trailing tokens, and stable a11y IDs" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.initInPlace();

    // 1. Large page size must not overflow pageCount or pageStartRow.
    var small_db: DiffBuffer = .{};
    const a2 = [_][]const u8{ "line0", "line1" };
    small_db.computeDiff(&a2, &a2);
    try std.testing.expectEqual(@as(u32, 1), small_db.pageCount(std.math.maxInt(u32)));
    try std.testing.expectEqual(@as(u32, 0), small_db.pageStartRow(1, std.math.maxInt(u32)));

    // 2. Full window of 64 insertions before unchanged ["A", "B"] must report 0 removals.
    var ins_db: DiffBuffer = .{};
    const old_ab = [_][]const u8{ "A", "B" };
    var new_ins: [67][]const u8 = undefined;
    for (0..64) |i| new_ins[i] = "inserted";
    new_ins[64] = "A";
    new_ins[65] = "B";
    new_ins[66] = "tail";
    ins_db.computeDiff(&old_ab, &new_ins);
    try std.testing.expectEqual(@as(u32, 0), ins_db.removed_count);
    try std.testing.expectEqual(@as(u32, 65), ins_db.added_count);

    // 3. Partial final page must be reachable and not clamp back to page 0.
    var p11_db: DiffBuffer = .{};
    const lines11 = [_][]const u8{
        "l0", "l1", "l2", "l3", "l4", "l5", "l6", "l7", "l8", "l9", "l10",
    };
    p11_db.computeDiff(&lines11, &lines11);
    var inst_buf: [2048]instance.Instance = undefined;
    var ui = kit.DrawBuilder.init(&inst_buf, theme.resolve(true), ga);
    var actions: [a11y.MAX_SURFACE_ACTIONS]a11y.ActionItem = @splat(.{});

    // Out-of-range active_hunk and overflowing/zero action_id_base must not panic.
    const r0 = try p11_db.emitWindowed(&ui, ga, 0, 0, 560, 360, "P11", .{
        .first_row = 0,
        .active_hunk = std.math.maxInt(u32),
        .show_controls = true,
        .action_id_base = std.math.maxInt(u32) - 3,
    }, &actions);
    try std.testing.expectEqual(@as(?u32, null), r0.active_hunk);
    // maxInt(u32) - 3 fits the 4 nav buttons (+0..+3) and safely skips overflowing row IDs (+4..).
    try std.testing.expectEqual(@as(u32, 4), r0.a11y_emitted);
    ui.len = 0;
    const r_zero = try p11_db.emitWindowed(&ui, ga, 0, 0, 560, 360, "P11", .{
        .show_controls = true,
        .action_id_base = 0,
    }, &actions);
    try std.testing.expectEqual(@as(u32, 0), r_zero.a11y_emitted);
    try std.testing.expectEqual(@as(?u32, 10), r0.next_page_row);

    // Advance to partial final page (row 10).
    ui.len = 0;
    const r1 = try p11_db.emitWindowed(&ui, ga, 0, 0, 560, 360, "P11", .{
        .first_row = r0.next_page_row.?,
        .show_controls = true,
        .action_id_base = 100,
    }, &actions);
    try std.testing.expectEqual(@as(u32, 10), r1.first_row);
    try std.testing.expectEqual(@as(u32, 1), r1.current_page);
    try std.testing.expectEqual(@as(?u32, 0), r1.prev_page_row);
    try std.testing.expectEqual(@as(?u32, null), r1.next_page_row);
    // Row 10 action ID must use absolute row_idx (100 + 4 + 10 = 114), not vis_idx (0).
    try std.testing.expectEqual(@as(u32, 114), actions[4].action_id);

    // Hidden controls must not emit nav a11y items.
    ui.len = 0;
    const r_hidden = try p11_db.emitWindowed(&ui, ga, 0, 0, 560, 120, "HIDDEN", .{
        .show_controls = false,
        .action_id_base = 200,
    }, &actions);
    try std.testing.expect(r_hidden.a11y_emitted > 0);
    try std.testing.expectEqual(@as(u32, 204), actions[0].action_id);

    // 4. Lines with >64 syntax tokens must emit trailing characters beyond token 64.
    var tok_db: DiffBuffer = .{};
    const tok_line = [_][]const u8{"a+a+a+a+a+a+a+a+a+a+a+a+a+a+a+a+a+a+a+a+a+a+a+a+a+a+a+a+a+a+a+a+Z"};
    tok_db.computeDiff(&tok_line, &tok_line);
    ui.len = 0;
    _ = try tok_db.emitWindowed(&ui, ga, 0, 0, 800, 140, "TOK", .{ .show_controls = false }, null);
    var glyph_count: u32 = 0;
    for (inst_buf[0..ui.len]) |inst| {
        if (inst.kind == @backingInt(instance.Kind.glyph) and inst.rect[1] >= 46.0) glyph_count += 1;
    }
    // Line number ("01  " -> 2 visible glyphs) + 65 code glyphs = 67 glyphs.
    try std.testing.expect(glyph_count >= 67);
}
