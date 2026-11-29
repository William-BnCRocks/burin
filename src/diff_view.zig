const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const theme = @import("theme.zig");
const atlas_mod = @import("atlas.zig");
const kit = @import("kit.zig");
const syntax = @import("syntax.zig");

pub const MAX_DIFF_LINES: u32 = 128;
pub const MAX_LINE_BYTES: u32 = 56;

pub const DiffOp = enum(u8) {
    equal,
    delete_old,
    insert_new,
};

pub const DiffLine = struct {
    op: DiffOp = .equal,
    old_line_no: u16 = 0, // 0 if insert_new
    new_line_no: u16 = 0, // 0 if delete_old
    text: [MAX_LINE_BYTES]u8 = @splat(0),
    text_len: u8 = 0,

    pub fn init(op: DiffOp, old_no: u16, new_no: u16, str: []const u8) DiffLine {
        var d: DiffLine = .{
            .op = op,
            .old_line_no = old_no,
            .new_line_no = new_no,
        };
        const l: u8 = @intCast(@min(str.len, d.text.len));
        @memcpy(d.text[0..l], str[0..l]);
        d.text_len = l;
        return d;
    }

    pub fn textSlice(self: *const DiffLine) []const u8 {
        return self.text[0..self.text_len];
    }
};

/// Static-capacity code diff engine and unified/split diff view emitter.
/// Computes line-level LCS diffs via an iterative dynamic programming table
/// (zero recursion, zero heap allocations) and emits syntax-highlighted diff rows.
pub const DiffBuffer = struct {
    lines: [MAX_DIFF_LINES]DiffLine = @splat(.{}),
    line_count: u32 = 0,
    added_count: u32 = 0,
    removed_count: u32 = 0,

    pub fn reset(self: *DiffBuffer) void {
        self.line_count = 0;
        self.added_count = 0;
        self.removed_count = 0;
    }

    /// Computes a deterministic LCS line diff between `old_lines` and `new_lines`
    /// (up to 48 lines each) with zero recursion and zero heap allocations.
    pub fn computeDiff(self: *DiffBuffer, old_lines: []const []const u8, new_lines: []const []const u8) void {
        assert(old_lines.len <= 48 and new_lines.len <= 48);
        self.reset();

        const m = old_lines.len;
        const n = new_lines.len;
        var dp: [49][49]u16 = @splat(@splat(0));

        // Bottom-up iterative LCS table construction.
        var i: usize = m;
        while (i > 0) {
            i -= 1;
            var j: usize = n;
            while (j > 0) {
                j -= 1;
                if (std.mem.eql(u8, old_lines[i], new_lines[j])) {
                    dp[i][j] = dp[i + 1][j + 1] + 1;
                } else {
                    dp[i][j] = @max(dp[i + 1][j], dp[i][j + 1]);
                }
            }
        }

        // Forward iterative traceback through `dp`.
        var oi: usize = 0;
        var nj: usize = 0;
        while ((oi < m or nj < n) and self.line_count < MAX_DIFF_LINES) {
            if (oi < m and nj < n and std.mem.eql(u8, old_lines[oi], new_lines[nj])) {
                self.lines[self.line_count] = DiffLine.init(.equal, @intCast(oi + 1), @intCast(nj + 1), old_lines[oi]);
                self.line_count += 1;
                oi += 1;
                nj += 1;
            } else if (oi < m and (nj == n or dp[oi + 1][nj] >= dp[oi][nj + 1])) {
                self.lines[self.line_count] = DiffLine.init(.delete_old, @intCast(oi + 1), 0, old_lines[oi]);
                self.line_count += 1;
                self.removed_count += 1;
                oi += 1;
            } else {
                self.lines[self.line_count] = DiffLine.init(.insert_new, 0, @intCast(nj + 1), new_lines[nj]);
                self.line_count += 1;
                self.added_count += 1;
                nj += 1;
            }
        }
    }

    pub fn emit(
        self: *const DiffBuffer,
        ui: *kit.DrawBuilder,
        ga: *atlas_mod.GlyphAtlas,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        title: []const u8,
        active_row: ?u32,
    ) !void {
        try ui.card(x, y, w, h, 16.0, true);
        try ga.emitText(ui.buf, &ui.len, title, x + 18.0, y + 16.0, 12, .{ 0.58, 0.64, 0.72, 1.0 }, null);

        var add_buf: [20]u8 = undefined;
        const add_str = std.fmt.bufPrint(&add_buf, "+{d} ADDED", .{self.added_count}) catch "+0";
        var rem_buf: [20]u8 = undefined;
        const rem_str = std.fmt.bufPrint(&rem_buf, "-{d} REMOVED", .{self.removed_count}) catch "-0";
        try ui.badge(x + w - 236.0, y + 12.0, add_str, .{ 0.20, 0.83, 0.60, 1.0 });
        try ui.badge(x + w - 122.0, y + 12.0, rem_str, .{ 0.96, 0.45, 0.71, 1.0 });

        const row_h: f32 = 25.0;
        const top_y = y + 46.0;
        var i: u32 = 0;
        while (i < self.line_count) : (i += 1) {
            const ry = top_y + @as(f32, @floatFromInt(i)) * (row_h + 2.0);
            if (ry + row_h > y + h - 10.0) break;

            const dl = &self.lines[i];
            const is_focus = if (active_row) |ar| (ar == i) else false;
            const bg_col: theme.Color = switch (dl.op) {
                .equal => if (is_focus) .{ 0.12, 0.22, 0.42, 0.70 } else .{ 0.05, 0.08, 0.15, 0.65 },
                .insert_new => .{ 0.06, 0.26, 0.20, 0.78 },
                .delete_old => .{ 0.28, 0.08, 0.16, 0.78 },
            };
            const border_col: theme.Color = switch (dl.op) {
                .equal => if (is_focus) .{ 0.22, 0.74, 0.97, 0.65 } else .{ 1.0, 1.0, 1.0, 0.06 },
                .insert_new => .{ 0.20, 0.83, 0.60, 0.75 },
                .delete_old => .{ 0.96, 0.45, 0.71, 0.75 },
            };
            try ui.push(.{
                .rect = .{ x + 12.0, ry, w - 24.0, row_h },
                .radii = .{ 6, 6, 6, 6 },
                .fill_rgba = bg_col,
                .border_rgba = border_col,
                .border_width = 1.0,
            });

            // Left diff marker pill (+ / - / space).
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

            var num_buf: [16]u8 = undefined;
            const lno: u16 = if (dl.new_line_no > 0) dl.new_line_no else dl.old_line_no;
            const num_str = std.fmt.bufPrint(&num_buf, "{d:0>2} {s}", .{ lno, marker }) catch marker;
            try ga.emitText(ui.buf, &ui.len, num_str, x + 20.0, ry + 7.0, 10, m_col, null);

            // Syntax-highlighted code line.
            const code_str = dl.textSlice();
            var spans: [syntax.MAX_TOKENS_PER_LINE]syntax.TokenSpan = undefined;
            const toks = syntax.tokenizeLine(code_str, &spans);
            const char_adv: f32 = 10.0 * 0.62;
            for (toks) |tok| {
                const sub = code_str[tok.start..tok.end];
                const tx = x + 64.0 + @as(f32, @floatFromInt(tok.start)) * char_adv;
                const tcol = syntax.colorForKind(tok.kind);
                try ga.emitText(ui.buf, &ui.len, sub, tx, ry + 7.0, 10, tcol, .{ x + 60.0, ry, w - 76.0, row_h });
            }
        }
    }
};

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
    try std.testing.expectEqual(DiffOp.insert_new, db.lines[3].op);
}
