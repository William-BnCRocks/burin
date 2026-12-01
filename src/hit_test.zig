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
/// Returns the topmost node whose presented rectangle contains `(x, y)`.
pub fn hitTestPoint(snapshot: *const a11y.A11ySnapshot, x: f32, y: f32) ?HitResult {
    assert(std.math.isFinite(x) and std.math.isFinite(y));
    var i: u32 = snapshot.count;
    while (i > 0) {
        i -= 1;
        const n = &snapshot.nodes[i];
        const r = n.rect;
        if (x >= r[0] and x <= r[0] + r[2] and y >= r[1] and y <= r[1] + r[3]) {
            return .{
                .node_id = n.id,
                .role = n.role,
                .focusable = n.focusable,
                .rect = r,
            };
        }
    }
    return null;
}

/// Reverse painter's order O(N) spatial hit test over a flat `Instance` draw list.
/// Respects `FLAG_CLIP_ENABLED` scissor rectangles and blocks click-through behind
/// opaque non-interactive modal rects (`node_id == 0`, `fill_rgba[3] >= 0.99`).
pub fn hitTestInstances(instances: []const instance.Instance, x: f32, y: f32) ?InstanceHitResult {
    assert(std.math.isFinite(x) and std.math.isFinite(y));
    var i: usize = instances.len;
    while (i > 0) {
        i -= 1;
        const inst = &instances[i];
        const k = std.enums.fromInt(instance.Kind, inst.kind) orelse continue;
        if (k != .rect and k != .backdrop_blur and k != .glyph and k != .glow and k != .image) continue;
        if (inst.clipEnabled()) {
            const cr = inst.clip_rect;
            if (x < cr[0] or x > cr[0] + cr[2] or y < cr[1] or y > cr[1] + cr[3]) continue;
        }
        const r = inst.rect;
        if (x >= r[0] and x <= r[0] + r[2] and y >= r[1] and y <= r[1] + r[3]) {
            if (inst.node_id != 0) {
                return .{
                    .node_id = inst.node_id,
                    .instance_index = @intCast(i),
                    .kind = k,
                    .rect = r,
                };
            }
            if ((k == .rect or k == .backdrop_blur) and inst.fill_rgba[3] >= 0.99) {
                return null;
            }
        }
    }
    return null;
}

/// Convenience helper returning only the topmost hit `node_id` (widget ID) at `(x, y)`.
pub fn hitTestWidgetId(instances: []const instance.Instance, x: f32, y: f32) ?u32 {
    const res = hitTestInstances(instances, x, y) orelse return null;
    return res.node_id;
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
