const std = @import("std");
const assert = std.debug.assert;
const a11y = @import("a11y.zig");
const instance = @import("instance.zig");
const layout = @import("layout.zig");

pub const HitResult = struct {
    node_id: u32,
    role: layout.Role,
    focusable: bool,
    rect: [4]f32,
};

pub const InstanceHitResult = struct {
    node_id: u32,
    instance_index: u32,
    kind: instance.Kind,
    rect: [4]f32,
};

/// Reverse painter's order O(N) spatial hit test over a captured snapshot.
/// Uses visible bounds for picking and returns the full semantic rectangle.
pub fn hitTestPoint(snapshot: *const a11y.A11ySnapshot, x: f32, y: f32) ?HitResult {
    assert(std.math.isFinite(x) and std.math.isFinite(y));
    var i: u32 = snapshot.count;
    while (i > 0) {
        i -= 1;
        const n = snapshot.visualNode(i);
        if (layout.containsPoint(n.hitRect(), x, y)) {
            return .{
                .node_id = n.id,
                .role = n.role,
                .focusable = n.focusable,
                .rect = n.rect,
            };
        }
    }
    return null;
}

/// Reverse painter's order O(N) spatial hit test over a flat `Instance` draw list.
/// Respects `FLAG_CLIP_ENABLED` scissor rectangles and blocks click-through behind
/// opaque non-interactive modal rects (`node_id == 0`, `fill_rgba[3] >= 0.99`).
pub fn hitTestInstances(instances: []const instance.Instance, x: f32, y: f32) ?InstanceHitResult {
    if (!std.math.isFinite(x) or !std.math.isFinite(y)) return null;
    if (instances.len > std.math.maxInt(u32)) return null;
    var i: usize = instances.len;
    while (i > 0) {
        i -= 1;
        const inst = &instances[i];
        const k = std.enums.fromInt(instance.Kind, inst.kind) orelse continue;
        if (k != .rect and k != .backdrop_blur and k != .glyph and k != .glow and k != .image) continue;
        const edges: layout.HitEdges = if (inst.flags & layout.FLAG_LAYOUT_HIT != 0) .half_open else .inclusive;
        if (!edges.contains(inst.rect, x, y)) continue;
        if (inst.clipEnabled()) {
            if (!layout.containsPoint(inst.clip_rect, x, y)) continue;
            if (edges == .half_open) {
                // Match the rounded visible bounds retained by accessibility and Etch.
                if (!layout.containsPoint(layout.intersectRect(inst.rect, inst.clip_rect), x, y)) continue;
            } else {
                // Touching only the near edge of a clip leaves no visible area.
                if (inst.rect[0] + inst.rect[2] <= inst.clip_rect[0] or inst.rect[1] + inst.rect[3] <= inst.clip_rect[1]) continue;
            }
        }
        if (inst.node_id != 0) {
            return .{
                .node_id = inst.node_id,
                .instance_index = @intCast(i),
                .kind = k,
                .rect = inst.rect,
            };
        }
        if ((k == .rect or k == .backdrop_blur) and std.math.isFinite(inst.fill_rgba[3]) and inst.fill_rgba[3] >= 0.99) {
            return null;
        }
    }
    return null;
}

/// Zero-allocation hit test returning the topmost hit `node_id` (such as a `DrawBuilder.rectId`)
/// at `(x, y)` in reverse painter's order, respecting clips and opaque modal occluders.
pub fn hitTest(instances: []const instance.Instance, x: f32, y: f32) ?u32 {
    const res = hitTestInstances(instances, x, y) orelse return null;
    return res.node_id;
}

/// Convenience alias for `hitTest`, returning the topmost hit `node_id` at `(x, y)`.
pub fn hitTestWidgetId(instances: []const instance.Instance, x: f32, y: f32) ?u32 {
    return hitTest(instances, x, y);
}

/// Deterministic keyboard focus manager supporting Tab / Shift+Tab cycling
/// over focusable nodes in snapshot order with zero heap allocations.
pub const FocusNavigator = struct {
    focused_id: u32 = 0,

    pub fn focusFirst(self: *FocusNavigator, snapshot: *const a11y.A11ySnapshot) ?u32 {
        var i: u32 = 0;
        while (i < snapshot.count) : (i += 1) {
            if (snapshot.nodes[i].focusable) {
                self.focused_id = snapshot.nodes[i].id;
                return self.focused_id;
            }
        }
        self.focused_id = 0;
        return null;
    }

    pub fn step(self: *FocusNavigator, snapshot: *const a11y.A11ySnapshot, forward: bool) ?u32 {
        var focusable_ids: [layout.MAX_NODES]u32 = undefined;
        var count: u32 = 0;
        var current_pos: ?u32 = null;

        var i: u32 = 0;
        while (i < snapshot.count) : (i += 1) {
            if (snapshot.nodes[i].focusable) {
                if (snapshot.nodes[i].id == self.focused_id) current_pos = count;
                focusable_ids[count] = snapshot.nodes[i].id;
                count += 1;
            }
        }
        if (count == 0) {
            self.focused_id = 0;
            return null;
        }
        const next_idx: u32 = if (current_pos) |pos|
            (if (forward) (pos + 1) % count else (pos + count - 1) % count)
        else
            (if (forward) 0 else count - 1);

        self.focused_id = focusable_ids[next_idx];
        return self.focused_id;
    }

    pub fn focusedRect(self: *const FocusNavigator, snapshot: *const a11y.A11ySnapshot) ?[4]f32 {
        if (self.focused_id == 0) return null;
        if (snapshot.findById(self.focused_id)) |n| return n.rect;
        return null;
    }
};

test "hit test picks topmost node, respects Instance clip and opaque modal occlusion, and cycles focus" {
    const gpa = std.testing.allocator;
    const arena = try gpa.create(layout.LayoutArena);
    defer gpa.destroy(arena);
    arena.* = .{};

    const snap = try gpa.create(a11y.A11ySnapshot);
    defer gpa.destroy(snap);

    _ = try arena.upsertNode(1, 0, .{ .fill_w = true, .fill_h = true, .dir = .row, .gap = 12, .padding = 12 }, "root");
    _ = try arena.upsertNode(2, 1, .{ .width = 100, .height = 40, .focusable = true, .role = .button }, "save");
    _ = try arena.upsertNode(3, 1, .{ .width = 100, .height = 40, .focusable = true, .role = .button }, "cancel");
    arena.computeLayout(400, 200);
    snap.capture(arena);

    const hit_save = hitTestPoint(snap, 25, 25) orelse return error.ExpectedHit;
    try std.testing.expectEqual(@as(u32, 2), hit_save.node_id);

    const hit_cancel = hitTestPoint(snap, 140, 25) orelse return error.ExpectedHit;
    try std.testing.expectEqual(@as(u32, 3), hit_cancel.node_id);

    var nav: FocusNavigator = .{};
    try std.testing.expectEqual(@as(?u32, 2), nav.step(snap, true));
    try std.testing.expectEqual(@as(?u32, 3), nav.step(snap, true));
    try std.testing.expectEqual(@as(?u32, 2), nav.step(snap, true));
    try std.testing.expectEqual(@as(?u32, 3), nav.step(snap, false));
    try std.testing.expect(nav.focusedRect(snap) != null);

    // Instance[] hit-testing respects painter's order, clip rects, and opaque modal blocking.
    const insts = [_]instance.Instance{
        .{ .rect = .{ 10, 10, 200, 80 }, .fill_rgba = .{ 0.2, 0.2, 0.2, 1.0 }, .node_id = 101 },
        .{ .rect = .{ 100, 10, 100, 80 }, .fill_rgba = .{ 0.1, 0.1, 0.1, 1.0 }, .node_id = 0 }, // opaque modal occluder
        .{
            .rect = .{ 110, 20, 80, 30 },
            .clip_rect = .{ 110, 20, 40, 30 },
            .flags = instance.Instance.FLAG_CLIP_ENABLED,
            .fill_rgba = .{ 0.3, 0.5, 0.9, 1.0 },
            .node_id = 202,
        },
    };
    try std.testing.expectEqual(@as(?u32, 101), hitTestWidgetId(&insts, 50, 40));
    try std.testing.expectEqual(@as(?u32, 202), hitTestWidgetId(&insts, 130, 30));
    // Clipped right half of 202 falls through to opaque modal (node_id=0), blocking click-through to 101.
    try std.testing.expectEqual(@as(?u32, null), hitTestWidgetId(&insts, 170, 30));
}

test "independent shared-edge hits follow painter order inside a half-open scissor" {
    const first: instance.Instance = .{ .node_id = 1, .rect = .{ 0, 0, 20, 20 } };
    for ([_][2]f32{ .{ 20, 0 }, .{ 0, 20 } }) |offset| {
        const second: instance.Instance = .{ .node_id = 2, .rect = .{ offset[0], offset[1], 20, 20 } };
        const x = 10 + offset[0] / 2;
        const y = 10 + offset[1] / 2;
        var pair = [_]instance.Instance{ first, second };
        for ([_]bool{ false, true }) |clipped| {
            for (&pair) |*inst| {
                inst.flags = if (clipped) instance.Instance.FLAG_CLIP_ENABLED else 0;
                inst.clip_rect = .{ 0, 0, 30, 30 };
            }
            try std.testing.expectEqual(@as(?u32, 2), hitTest(&pair, x, y));
            try std.testing.expectEqual(@as(?u32, 1), hitTest(&.{ pair[1], pair[0] }, x, y));
            const far_hit: ?u32 = if (clipped) null else 2;
            try std.testing.expectEqual(far_hit, hitTest(&pair, 10 + offset[0], 10 + offset[1]));
        }

        // Abutting the clip from outside leaves an empty intersection.
        var touching = first;
        touching.flags = instance.Instance.FLAG_CLIP_ENABLED;
        touching.clip_rect = second.rect;
        try std.testing.expectEqual(@as(?u32, null), hitTest(&.{touching}, x, y));
    }
}

test "hitTest handles empty slices, non-finite inputs, degenerate rects, and translucent overlays" {
    const empty = [_]instance.Instance{};
    try std.testing.expectEqual(@as(?u32, null), hitTest(&empty, 10, 10));

    const insts = [_]instance.Instance{
        .{ .rect = .{ 0, 0, 100, 50 }, .fill_rgba = .{ 0.2, 0.3, 0.4, 1.0 }, .node_id = 10 },
        .{ .rect = .{ 0, 0, 0, 50 }, .fill_rgba = .{ 0.5, 0.5, 0.5, 1.0 }, .node_id = 11 },
        .{ .rect = .{ 0, 0, -10, 50 }, .fill_rgba = .{ 0.5, 0.5, 0.5, 1.0 }, .node_id = 12 },
        .{ .rect = .{ std.math.nan(f32), 0, 50, 50 }, .fill_rgba = .{ 0.5, 0.5, 0.5, 1.0 }, .node_id = 13 },
        .{
            .rect = .{ 0, 0, 100, 50 },
            .clip_rect = .{ 0, 0, 0, 50 },
            .flags = instance.Instance.FLAG_CLIP_ENABLED,
            .fill_rgba = .{ 0.6, 0.6, 0.6, 1.0 },
            .node_id = 14,
        },
        .{ .rect = .{ 0, 0, 100, 50 }, .fill_rgba = .{ 0.0, 0.0, 0.0, 0.5 }, .node_id = 0 },
    };

    try std.testing.expectEqual(@as(?u32, null), hitTest(&insts, std.math.nan(f32), 10));
    try std.testing.expectEqual(@as(?u32, null), hitTest(&insts, 10, std.math.inf(f32)));
    try std.testing.expectEqual(@as(?u32, 10), hitTest(&insts, 25, 25));
    try std.testing.expectEqual(@as(?u32, null), hitTest(&insts, 150, 25));

    // Overflowing origin + extent sums in rect or clip_rect must not register phantom hits.
    const overflow_insts = [_]instance.Instance{
        .{ .rect = .{ 2.0e38, 0.0, 2.0e38, 10.0 }, .fill_rgba = .{ 0.5, 0.5, 0.5, 1.0 }, .node_id = 15 },
        .{ .rect = .{ 0.0, 2.0e38, 10.0, 2.0e38 }, .fill_rgba = .{ 0.5, 0.5, 0.5, 1.0 }, .node_id = 16 },
        .{
            .rect = .{ 2.0e38, 0.0, 1.0e38, 10.0 },
            .clip_rect = .{ 2.0e38, 0.0, 2.0e38, 10.0 },
            .flags = instance.Instance.FLAG_CLIP_ENABLED,
            .fill_rgba = .{ 0.5, 0.5, 0.5, 1.0 },
            .node_id = 17,
        },
    };
    try std.testing.expectEqual(@as(?u32, null), hitTest(&overflow_insts, 3.0e38, 5.0));
    try std.testing.expectEqual(@as(?u32, null), hitTest(&overflow_insts, 5.0, 3.0e38));
    try std.testing.expectEqual(@as(?u32, null), hitTest(&overflow_insts, 2.5e38, 5.0));
}
