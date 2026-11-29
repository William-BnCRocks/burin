const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const theme = @import("theme.zig");
const atlas_mod = @import("atlas.zig");
const kit = @import("kit.zig");

pub const MAX_DOCK_NODES: u32 = 31;
pub const MAX_DOCK_LEAVES: u32 = 16;

pub const SplitAxis = enum(u8) {
    horizontal, // Left / Right split
    vertical,   // Top / Bottom split
};

pub const DockNode = struct {
    occupied: bool = false,
    is_leaf: bool = true,
    pane_id: u32 = 0,
    axis: SplitAxis = .horizontal,
    ratio: f32 = 0.5,
    left_child: u16 = 0,
    right_child: u16 = 0,
    rect: [4]f32 = .{ 0, 0, 0, 0 },
    title: [32]u8 = @splat(0),
    title_len: u8 = 0,
    accent: theme.Color = .{ 0.22, 0.74, 0.97, 1.0 },

    pub fn titleSlice(self: *const DockNode) []const u8 {
        return self.title[0..self.title_len];
    }
};

pub const DividerHit = struct {
    node_index: u16,
    axis: SplitAxis,
    rect: [4]f32,
};

/// Static-capacity binary docking split-pane workspace solver.
/// Zero recursion (uses bounded explicit work stack), zero heap allocations,
/// interactive divider hit testing, and smooth ratio resizing.
pub const DockTree = struct {
    nodes: [MAX_DOCK_NODES]DockNode = @splat(.{}),
    node_count: u16 = 0,
    root_index: u16 = 0,
    gap: f32 = 8.0,

    pub fn initRoot(self: *DockTree, pane_id: u32, title_str: []const u8, accent: theme.Color) u16 {
        for (&self.nodes) |*n| n.* = .{};
        self.nodes[0] = makeLeaf(pane_id, title_str, accent);
        self.node_count = 1;
        self.root_index = 0;
        return 0;
    }

    pub fn splitLeaf(
        self: *DockTree,
        leaf_index: u16,
        axis: SplitAxis,
        ratio: f32,
        new_pane_id: u32,
        new_title: []const u8,
        new_accent: theme.Color,
    ) error{DockTreeFull}!struct { first: u16, second: u16 } {
        assert(leaf_index < self.node_count);
        assert(self.nodes[leaf_index].occupied and self.nodes[leaf_index].is_leaf);
        assert(std.math.isFinite(ratio));
        if (self.node_count + 2 > MAX_DOCK_NODES) return error.DockTreeFull;

        const old_leaf = self.nodes[leaf_index];
        const left_idx = self.node_count;
        const right_idx = self.node_count + 1;
        self.node_count += 2;

        self.nodes[left_idx] = old_leaf;
        self.nodes[right_idx] = makeLeaf(new_pane_id, new_title, new_accent);

        self.nodes[leaf_index].is_leaf = false;
        self.nodes[leaf_index].axis = axis;
        self.nodes[leaf_index].ratio = std.math.clamp(ratio, 0.12, 0.88);
        self.nodes[leaf_index].left_child = left_idx;
        self.nodes[leaf_index].right_child = right_idx;

        return .{ .first = left_idx, .second = right_idx };
    }

    pub fn setRatio(self: *DockTree, node_index: u16, new_ratio: f32) void {
        assert(node_index < self.node_count);
        assert(!self.nodes[node_index].is_leaf);
        self.nodes[node_index].ratio = std.math.clamp(new_ratio, 0.12, 0.88);
    }

    /// Iterative (zero-recursion) top-down layout pass computing exact rectangles for all nodes.
    pub fn solve(self: *DockTree, x: f32, y: f32, w: f32, h: f32) void {
        assert(std.math.isFinite(x) and std.math.isFinite(y));
        assert(std.math.isFinite(w) and w >= 0.0);
        assert(std.math.isFinite(h) and h >= 0.0);
        if (self.node_count == 0) return;

        self.nodes[self.root_index].rect = .{ x, y, w, h };

        var stack: [MAX_DOCK_NODES]u16 = undefined;
        var sp: u32 = 0;
        stack[sp] = self.root_index;
        sp += 1;

        while (sp > 0) {
            sp -= 1;
            const idx = stack[sp];
            const n = self.nodes[idx];
            if (!n.occupied or n.is_leaf) continue;

            const r = n.rect;
            const g = self.gap;
            switch (n.axis) {
                .horizontal => {
                    const avail = @max(0.0, r[2] - g);
                    const lw = @floor(avail * n.ratio);
                    const rw = @max(0.0, avail - lw);
                    self.nodes[n.left_child].rect = .{ r[0], r[1], lw, r[3] };
                    self.nodes[n.right_child].rect = .{ r[0] + lw + g, r[1], rw, r[3] };
                },
                .vertical => {
                    const avail = @max(0.0, r[3] - g);
                    const th = @floor(avail * n.ratio);
                    const bh = @max(0.0, avail - th);
                    self.nodes[n.left_child].rect = .{ r[0], r[1], r[2], th };
                    self.nodes[n.right_child].rect = .{ r[0], r[1] + th + g, r[2], bh };
                },
            }

            stack[sp] = n.right_child;
            sp += 1;
            stack[sp] = n.left_child;
            sp += 1;
        }
    }

    pub fn rectForPane(self: *const DockTree, pane_id: u32) ?[4]f32 {
        var i: u16 = 0;
        while (i < self.node_count) : (i += 1) {
            const n = &self.nodes[i];
            if (n.occupied and n.is_leaf and n.pane_id == pane_id) return n.rect;
        }
        return null;
    }

    pub fn hitTestDivider(self: *const DockTree, px: f32, py: f32) ?DividerHit {
        var i: u16 = 0;
        while (i < self.node_count) : (i += 1) {
            const n = &self.nodes[i];
            if (!n.occupied or n.is_leaf) continue;
            const drect = self.dividerRect(i);
            if (px >= drect[0] - 3.0 and px <= drect[0] + drect[2] + 3.0 and
                py >= drect[1] - 3.0 and py <= drect[1] + drect[3] + 3.0)
            {
                return .{ .node_index = i, .axis = n.axis, .rect = drect };
            }
        }
        return null;
    }

    pub fn dividerRect(self: *const DockTree, node_index: u16) [4]f32 {
        const n = &self.nodes[node_index];
        const lr = self.nodes[n.left_child].rect;
        return switch (n.axis) {
            .horizontal => .{ lr[0] + lr[2], lr[1], self.gap, lr[3] },
            .vertical => .{ lr[0], lr[1] + lr[3], lr[2], self.gap },
        };
    }

    pub fn emitFrames(self: *const DockTree, ui: *kit.DrawBuilder, ga: *atlas_mod.GlyphAtlas) !void {
        var i: u16 = 0;
        while (i < self.node_count) : (i += 1) {
            const n = &self.nodes[i];
            if (!n.occupied) continue;
            if (n.is_leaf) {
                const r = n.rect;
                try ui.card(r[0], r[1], r[2], r[3], 14.0, true);
                try ui.push(.{
                    .rect = .{ r[0] + 1.0, r[1] + 1.0, r[2] - 2.0, 28.0 },
                    .radii = .{ 13.0, 13.0, 2.0, 2.0 },
                    .fill_rgba = .{ n.accent[0], n.accent[1], n.accent[2], 0.22 },
                    .border_rgba = .{ n.accent[0], n.accent[1], n.accent[2], 0.55 },
                    .border_width = 1.0,
                });
                try ga.emitText(ui.buf, &ui.len, n.titleSlice(), r[0] + 12.0, r[1] + 9.0, 11, .{ 0.94, 0.97, 1.0, 1.0 }, null);
            } else {
                const dr = self.dividerRect(i);
                const handle_w = if (n.axis == .horizontal) 2.5 else @min(36.0, dr[2] * 0.25);
                const handle_h = if (n.axis == .vertical) 2.5 else @min(36.0, dr[3] * 0.25);
                try ui.push(.{
                    .rect = .{
                        dr[0] + (dr[2] - handle_w) * 0.5,
                        dr[1] + (dr[3] - handle_h) * 0.5,
                        handle_w,
                        handle_h,
                    },
                    .radii = .{ 1.5, 1.5, 1.5, 1.5 },
                    .fill_rgba = .{ 0.45, 0.78, 0.98, 0.65 },
                });
            }
        }
    }
};

fn makeLeaf(pane_id: u32, title_str: []const u8, accent: theme.Color) DockNode {
    var n: DockNode = .{
        .occupied = true,
        .is_leaf = true,
        .pane_id = pane_id,
        .accent = accent,
    };
    const tl: u8 = @intCast(@min(title_str.len, n.title.len));
    @memcpy(n.title[0..tl], title_str[0..tl]);
    n.title_len = tl;
    return n;
}

test "dock tree splits panes iteratively, solves rectangles, and hit-tests dividers" {
    var dt: DockTree = .{ .gap = 10.0 };
    const dark = theme.resolve(true);
    const root = dt.initRoot(1, "EDITOR", dark.accent);
    const sp1 = try dt.splitLeaf(root, .horizontal, 0.25, 2, "VIEWPORT", dark.success);
    _ = try dt.splitLeaf(sp1.second, .vertical, 0.70, 3, "TERMINAL", dark.text_primary);

    dt.solve(0.0, 0.0, 1010.0, 610.0);

    // 1010 - 10 gap = 1000 -> left pane 250, right branch 750.
    const r1 = dt.rectForPane(1) orelse return error.MissingPane;
    try std.testing.expectApproxEqAbs(@as(f32, 250.0), r1[2], 0.01);

    // Right branch height: 610 - 10 gap = 600 -> top 420, bottom 180.
    const r2 = dt.rectForPane(2) orelse return error.MissingPane;
    const r3 = dt.rectForPane(3) orelse return error.MissingPane;
    try std.testing.expectApproxEqAbs(@as(f32, 750.0), r2[2], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 420.0), r2[3], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 180.0), r3[3], 0.01);

    // Divider 0 is at x = 250..260.
    const hit = dt.hitTestDivider(254.0, 200.0) orelse return error.ExpectedDivider;
    try std.testing.expectEqual(@as(u16, 0), hit.node_index);
    try std.testing.expectEqual(SplitAxis.horizontal, hit.axis);
}
