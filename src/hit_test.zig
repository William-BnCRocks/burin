const std = @import("std");
const assert = std.debug.assert;
const a11y = @import("a11y.zig");
const layout = @import("layout.zig");

pub const HitResult = struct {
    node_id: u32,
    role: layout.Role,
    focusable: bool,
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

test "hit test picks topmost node and focus navigator cycles Tab and Shift+Tab" {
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
}
