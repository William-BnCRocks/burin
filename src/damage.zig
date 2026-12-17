const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");

pub const MAX_DAMAGE_RECTS: u32 = 16;

pub const RectF = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn area(self: RectF) f32 {
        return @max(0.0, self.w) * @max(0.0, self.h);
    }

    pub fn intersects(self: RectF, other: RectF) bool {
        return self.x < other.x + other.w and
            other.x < self.x + self.w and
            self.y < other.y + other.h and
            other.y < self.y + self.h;
    }

    pub fn unionWith(self: RectF, other: RectF) RectF {
        const x0 = @min(self.x, other.x);
        const y0 = @min(self.y, other.y);
        const x1 = @max(self.x + self.w, other.x + other.w);
        const y1 = @max(self.y + self.h, other.y + other.h);
        return .{ .x = x0, .y = y0, .w = @max(0.0, x1 - x0), .h = @max(0.0, y1 - y0) };
    }
};

/// Tracks dirty screen regions across frames for partial-present swapchains (`Present1`)
/// and dirty-region raster skipping. Zero heap allocations.
pub const DamageTracker = struct {
    rects: [MAX_DAMAGE_RECTS]RectF = @splat(.{ .x = 0, .y = 0, .w = 0, .h = 0 }),
    count: u32 = 0,
    full_damage: bool = false,
    has_atlas_baseline: bool = false,
    last_glyph_atlas_gen: u32 = 0,
    last_image_atlas_gen: u32 = 0,

    pub fn reset(self: *DamageTracker) void {
        self.count = 0;
        self.full_damage = false;
    }

    pub fn markFull(self: *DamageTracker, viewport_w: f32, viewport_h: f32) void {
        self.rects[0] = .{ .x = 0, .y = 0, .w = viewport_w, .h = viewport_h };
        self.count = 1;
        self.full_damage = true;
    }

    pub fn addRect(self: *DamageTracker, raw: RectF, viewport_w: f32, viewport_h: f32) void {
        if (self.full_damage) return;
        const x0 = std.math.clamp(raw.x, 0.0, viewport_w);
        const y0 = std.math.clamp(raw.y, 0.0, viewport_h);
        const x1 = std.math.clamp(raw.x + raw.w, 0.0, viewport_w);
        const y1 = std.math.clamp(raw.y + raw.h, 0.0, viewport_h);
        const clipped: RectF = .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
        if (clipped.w <= 0.0 or clipped.h <= 0.0) return;

        // Merge with an intersecting existing rect if present.
        var i: u32 = 0;
        while (i < self.count) : (i += 1) {
            if (self.rects[i].intersects(clipped)) {
                self.rects[i] = self.rects[i].unionWith(clipped);
                return;
            }
        }

        if (self.count < MAX_DAMAGE_RECTS) {
            self.rects[self.count] = clipped;
            self.count += 1;
        } else {
            // Keep a distant edit local. When all slots are occupied the
            // cheapest pair may be two old rectangles, leaving a new slot
            // for the incoming one. At most 136 pairs for the 16-slot list.
            var increase = std.math.inf(f32);
            var left: usize = 0;
            var right: usize = MAX_DAMAGE_RECTS;
            for (self.rects, 0..) |a, j| {
                for (j + 1..MAX_DAMAGE_RECTS + 1) |k| {
                    const b = if (k == MAX_DAMAGE_RECTS) clipped else self.rects[k];
                    const added = a.unionWith(b).area() - a.area() - b.area();
                    if (added < increase) {
                        increase = added;
                        left = j;
                        right = k;
                    }
                }
            }
            const other = if (right == MAX_DAMAGE_RECTS) clipped else self.rects[right];
            self.rects[left] = self.rects[left].unionWith(other);
            if (right != MAX_DAMAGE_RECTS) self.rects[right] = clipped;
        }
    }

    /// Computes damaged rects between previous and current draw lists.
    pub fn diffInstances(
        self: *DamageTracker,
        prev: []const instance.Instance,
        curr: []const instance.Instance,
        viewport_w: f32,
        viewport_h: f32,
    ) void {
        self.reset();
        const min_len = @min(prev.len, curr.len);
        var i: usize = 0;
        while (i < min_len) : (i += 1) {
            const a = std.mem.asBytes(&prev[i]);
            const b = std.mem.asBytes(&curr[i]);
            if (!std.mem.eql(u8, a, b)) {
                self.addRect(instanceBounds(&prev[i]), viewport_w, viewport_h);
                self.addRect(instanceBounds(&curr[i]), viewport_w, viewport_h);
            }
        }
        while (i < prev.len) : (i += 1) {
            self.addRect(instanceBounds(&prev[i]), viewport_w, viewport_h);
        }
        i = min_len;
        while (i < curr.len) : (i += 1) {
            self.addRect(instanceBounds(&curr[i]), viewport_w, viewport_h);
        }
    }

    /// Computes damaged rects between previous and current draw lists, and also invalidates
    /// `Kind.glyph` / `Kind.image` instances when the corresponding atlas generation changes.
    pub fn diffInstancesWithAtlases(
        self: *DamageTracker,
        prev: []const instance.Instance,
        curr: []const instance.Instance,
        viewport_w: f32,
        viewport_h: f32,
        glyph_atlas_gen: u32,
        image_atlas_gen: u32,
    ) void {
        self.diffInstances(prev, curr, viewport_w, viewport_h);
        const glyph_changed = self.has_atlas_baseline and self.last_glyph_atlas_gen != glyph_atlas_gen;
        const image_changed = self.has_atlas_baseline and self.last_image_atlas_gen != image_atlas_gen;
        self.has_atlas_baseline = true;
        self.last_glyph_atlas_gen = glyph_atlas_gen;
        self.last_image_atlas_gen = image_atlas_gen;
        if (glyph_changed or image_changed) {
            for (curr) |*inst| {
                const k = std.enums.fromInt(instance.Kind, inst.kind) orelse continue;
                if ((glyph_changed and k == .glyph) or (image_changed and k == .image)) {
                    self.addRect(instanceBounds(inst), viewport_w, viewport_h);
                }
            }
        }
    }

    pub fn damageRatio(self: *const DamageTracker, viewport_w: f32, viewport_h: f32) f32 {
        const vp_area = viewport_w * viewport_h;
        if (vp_area <= 0.0) return 0.0;
        var total: f32 = 0.0;
        var i: u32 = 0;
        while (i < self.count) : (i += 1) {
            total += self.rects[i].area();
        }
        return @min(1.0, total / vp_area);
    }
};

fn instanceBounds(inst: *const instance.Instance) RectF {
    const k = std.enums.fromInt(instance.Kind, inst.kind) orelse .rect;
    const pad = if (k == .rect) inst.rectVisualPad() else inst.border_width + inst.shadow_blur * 2.5 + @max(@abs(inst.shadow_offset_x), @abs(inst.shadow_offset_y)) + 2.0;
    return switch (k) {
        .segment => blk: {
            const seg_pad = @max(0.5, inst.border_width * 0.5) + inst.shadow_blur + 2.0;
            const min_x = @min(inst.rect[0], inst.rect[2]) - seg_pad;
            const min_y = @min(inst.rect[1], inst.rect[3]) - seg_pad;
            const max_x = @max(inst.rect[0], inst.rect[2]) + seg_pad;
            const max_y = @max(inst.rect[1], inst.rect[3]) + seg_pad;
            break :blk .{ .x = min_x, .y = min_y, .w = max_x - min_x, .h = max_y - min_y };
        },
        .shard => blk: {
            const sh_pad = @max(0.5, inst.border_width * 0.5) + 2.0;
            var min_x = @min(@min(inst.rect[0], inst.rect[2]), inst.radii[0]) - sh_pad;
            var min_y = @min(@min(inst.rect[1], inst.rect[3]), inst.radii[1]) - sh_pad;
            var max_x = @max(@max(inst.rect[0], inst.rect[2]), inst.radii[0]) + sh_pad;
            var max_y = @max(@max(inst.rect[1], inst.rect[3]), inst.radii[1]) + sh_pad;
            if (inst.clipEnabled()) {
                if (inst.clip_rect[2] <= 0.0 or inst.clip_rect[3] <= 0.0) {
                    break :blk .{ .x = 0.0, .y = 0.0, .w = 0.0, .h = 0.0 };
                }
                min_x = @max(min_x, inst.clip_rect[0]);
                min_y = @max(min_y, inst.clip_rect[1]);
                max_x = @min(max_x, inst.clip_rect[0] + inst.clip_rect[2]);
                max_y = @min(max_y, inst.clip_rect[1] + inst.clip_rect[3]);
                if (max_x <= min_x or max_y <= min_y) {
                    break :blk .{ .x = 0.0, .y = 0.0, .w = 0.0, .h = 0.0 };
                }
            }
            break :blk .{ .x = min_x, .y = min_y, .w = max_x - min_x, .h = max_y - min_y };
        },
        .arc => blk: {
            const r = inst.rect[2] + @max(0.5, inst.rect[3] * 0.5) + inst.radii[2] + pad;
            break :blk .{ .x = inst.rect[0] - r, .y = inst.rect[1] - r, .w = r * 2.0, .h = r * 2.0 };
        },
        else => .{
            .x = inst.rect[0] - pad,
            .y = inst.rect[1] - pad,
            .w = inst.rect[2] + pad * 2.0,
            .h = inst.rect[3] + pad * 2.0,
        },
    };
}

test "damage tracker isolates single moved quad and merges overlapping rects" {
    var dt: DamageTracker = .{};
    const prev = [_]instance.Instance{
        .{ .rect = .{ 0, 0, 800, 600 }, .fill_rgba = .{ 0.1, 0.1, 0.1, 1.0 } },
        .{ .rect = .{ 100, 100, 40, 20 }, .fill_rgba = .{ 0.2, 0.5, 0.9, 1.0 } },
    };
    const curr = [_]instance.Instance{
        .{ .rect = .{ 0, 0, 800, 600 }, .fill_rgba = .{ 0.1, 0.1, 0.1, 1.0 } },
        .{ .rect = .{ 110, 100, 40, 20 }, .fill_rgba = .{ 0.2, 0.5, 0.9, 1.0 } },
    };
    dt.diffInstances(&prev, &curr, 800, 600);
    // The two overlapping positions of quad 1 should coalesce into 1 small dirty rect (< 1% of screen).
    try std.testing.expectEqual(@as(u32, 1), dt.count);
    try std.testing.expect(dt.damageRatio(800, 600) < 0.02);
}

test "overflow keeps distant edits separate and covers every input rectangle" {
    var tracker = DamageTracker{};
    var inputs: [MAX_DAMAGE_RECTS + 2]RectF = undefined;
    for (inputs[0..MAX_DAMAGE_RECTS], 0..) |*r, i| {
        r.* = .{ .x = 10 + @as(f32, @floatFromInt(i)) * 20, .y = 5, .w = 8, .h = 10 };
    }
    inputs[MAX_DAMAGE_RECTS] = .{ .x = 1860, .y = 1060, .w = 12, .h = 10 };
    inputs[MAX_DAMAGE_RECTS + 1] = .{ .x = 1882, .y = 1060, .w = 12, .h = 10 };
    for (inputs) |r| tracker.addRect(r, 1920, 1080);
    try std.testing.expectEqual(MAX_DAMAGE_RECTS, tracker.count);
    try std.testing.expect(tracker.damageRatio(1920, 1080) < 0.001);
    for (inputs) |r| {
        for (tracker.rects[0..tracker.count]) |b| {
            if (b.x <= r.x and b.y <= r.y and b.x + b.w >= r.x + r.w and b.y + b.h >= r.y + r.h) break;
        } else return error.DamageLost;
    }
}
