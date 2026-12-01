const std = @import("std");
const assert = std.debug.assert;

pub const MAX_VIRTUAL_ITEMS: u32 = 65536;

pub const VisibleRange = struct {
    first_index: u32,
    last_index: u32, // exclusive
    first_item_y: f32,
    total_height: f32,
};

/// Static-capacity Fenwick (Binary Indexed Tree) height index for virtualized lists
/// up to 65,536 variable-height rows.
/// Zero recursion, zero heap allocations after startup, O(log N) updates and scroll queries.
pub const VirtualHeightIndex = struct {
    heights: [MAX_VIRTUAL_ITEMS]f32 = @splat(0.0),
    /// 1-indexed Fenwick tree storing prefix sums in f64 for drift-free accumulation.
    bit: [MAX_VIRTUAL_ITEMS + 1]f64 = @splat(0.0),
    item_count: u32 = 0,
    total_height: f64 = 0.0,

    pub fn reset(self: *VirtualHeightIndex) void {
        @memset(&self.heights, 0.0);
        @memset(&self.bit, 0.0);
        self.item_count = 0;
        self.total_height = 0.0;
    }

    /// Initializes `count` items with a uniform estimated height in O(N).
    pub fn initUniform(self: *VirtualHeightIndex, count: u32, default_height: f32) void {
        assert(count <= MAX_VIRTUAL_ITEMS);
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
    pub fn setHeight(self: *VirtualHeightIndex, index: u32, new_height: f32) void {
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
    pub fn offsetOf(self: *const VirtualHeightIndex, index: u32) f32 {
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
    pub fn findIndexAtY(self: *const VirtualHeightIndex, y: f32) u32 {
        assert(std.math.isFinite(y));
        if (self.item_count == 0 or y <= 0.0) return 0;
        const target: f64 = @floatCast(y);
        if (target >= self.total_height) return self.item_count - 1;

        var idx: usize = 0;
        var acc: f64 = 0.0;
        // Highest power of two <= MAX_VIRTUAL_ITEMS is 65536.
        var step: usize = MAX_VIRTUAL_ITEMS;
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
        self: *const VirtualHeightIndex,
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
