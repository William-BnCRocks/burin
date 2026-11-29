const std = @import("std");
const assert = std.debug.assert;
const layout = @import("layout.zig");

pub const A11ySnapshotNode = struct {
    id: u32 = 0,
    role: layout.Role = .container,
    focusable: bool = false,
    checked: bool = false,
    rect: [4]f32 = .{ 0, 0, 0, 0 },
    label: [32]u8 = @splat(0),
    label_len: u8 = 0,

    pub fn eql(self: *const A11ySnapshotNode, other: *const A11ySnapshotNode) bool {
        if (self.id != other.id or self.role != other.role or
            self.focusable != other.focusable or self.checked != other.checked or
            self.label_len != other.label_len)
        {
            return false;
        }
        if (!std.mem.eql(u8, self.label[0..self.label_len], other.label[0..other.label_len])) return false;
        for (self.rect, other.rect) |a, b| {
            if (@abs(a - b) > 0.25) return false;
        }
        return true;
    }
};

pub const A11yDiffSummary = struct {
    added: u32 = 0,
    updated: u32 = 0,
    removed: u32 = 0,
};

/// Static-capacity accessibility tree snapshot and incremental diff engine
/// for platform bridges (NSAccessibility, Windows UIA, Linux AT-SPI, Web DOM mirror).
pub const A11ySnapshot = struct {
    nodes: [layout.MAX_NODES]A11ySnapshotNode = @splat(.{}),
    count: u32 = 0,

    pub fn capture(self: *A11ySnapshot, arena: *const layout.LayoutArena) void {
        self.count = 0;
        const order = arena.order_buf[0..arena.order_len];
        for (order) |idx| {
            const n = &arena.nodes[idx];
            if (!n.alive) continue;
            var sn: A11ySnapshotNode = .{
                .id = n.id,
                .role = n.style.role,
                .focusable = n.style.focusable,
                .checked = n.style.checked,
                .rect = n.presentedRect(),
                .label_len = n.label_len,
            };
            @memcpy(sn.label[0..n.label_len], n.label[0..n.label_len]);
            self.nodes[self.count] = sn;
            self.count += 1;
        }
    }

    pub fn findById(self: *const A11ySnapshot, id: u32) ?*const A11ySnapshotNode {
        var i: u32 = 0;
        while (i < self.count) : (i += 1) {
            if (self.nodes[i].id == id) return &self.nodes[i];
        }
        return null;
    }

    pub fn diff(prev: *const A11ySnapshot, curr: *const A11ySnapshot) A11yDiffSummary {
        var out: A11yDiffSummary = .{};
        var i: u32 = 0;
        while (i < curr.count) : (i += 1) {
            const cn = &curr.nodes[i];
            if (prev.findById(cn.id)) |pn| {
                if (!pn.eql(cn)) out.updated += 1;
            } else {
                out.added += 1;
            }
        }
        i = 0;
        while (i < prev.count) : (i += 1) {
            if (curr.findById(prev.nodes[i].id) == null) out.removed += 1;
        }
        return out;
    }
};

test "a11y snapshot detects added, updated, and removed nodes cleanly" {
    const gpa = std.testing.allocator;
    const arena = try gpa.create(layout.LayoutArena);
    defer gpa.destroy(arena);
    arena.* = .{};

    const s1 = try gpa.create(A11ySnapshot);
    defer gpa.destroy(s1);
    const s2 = try gpa.create(A11ySnapshot);
    defer gpa.destroy(s2);

    _ = try arena.upsertNode(1, 0, .{ .fill_w = true, .fill_h = true }, "root");
    _ = try arena.upsertNode(2, 1, .{ .width = 80, .height = 30, .focusable = true }, "ok");
    arena.computeLayout(400, 300);
    s1.capture(arena);

    _ = try arena.upsertNode(2, 1, .{ .width = 80, .height = 30, .focusable = true, .checked = true }, "ok");
    _ = try arena.upsertNode(3, 1, .{ .width = 80, .height = 30, .focusable = true }, "cancel");
    arena.computeLayout(400, 300);
    s2.capture(arena);

    const d = A11ySnapshot.diff(s1, s2);
    try std.testing.expectEqual(@as(u32, 1), d.added);
    try std.testing.expectEqual(@as(u32, 1), d.updated);
    try std.testing.expectEqual(@as(u32, 0), d.removed);
}
