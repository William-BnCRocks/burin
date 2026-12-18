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
    /// Viewport of the last diff or full mark. A different size invalidates
    /// every retained pixel, so the next diff reports full damage.
    last_viewport: ?[2]f32 = null,

    pub fn reset(self: *DamageTracker) void {
        self.count = 0;
        self.full_damage = false;
    }

    pub fn markFull(self: *DamageTracker, viewport_w: f32, viewport_h: f32) void {
        self.rects[0] = .{ .x = 0, .y = 0, .w = viewport_w, .h = viewport_h };
        self.count = 1;
        self.full_damage = true;
        self.last_viewport = .{ viewport_w, viewport_h };
    }

    pub fn addRect(self: *DamageTracker, raw: RectF, viewport_w: f32, viewport_h: f32) void {
        if (self.full_damage) return;
        // An unusable viewport cannot bound the rect, so damage everything.
        if (!(viewport_w >= 0.0 and viewport_w <= std.math.floatMax(f32)) or
            !(viewport_h >= 0.0 and viewport_h <= std.math.floatMax(f32)))
        {
            self.markFull(viewport_w, viewport_h);
            return;
        }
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
        if (self.last_viewport) |vp| {
            if (vp[0] != viewport_w or vp[1] != viewport_h) {
                self.markFull(viewport_w, viewport_h);
                return;
            }
        }
        self.last_viewport = .{ viewport_w, viewport_h };
        // Unchanged leading and trailing runs paint the same pixels in the
        // same order, so an insertion or removal only damages the middle.
        const min_len = @min(prev.len, curr.len);
        var head: usize = 0;
        while (head < min_len and sameBytes(&prev[head], &curr[head])) head += 1;
        var tail: usize = 0;
        while (tail < min_len - head and
            sameBytes(&prev[prev.len - 1 - tail], &curr[curr.len - 1 - tail])) tail += 1;
        const old = prev[head .. prev.len - tail];
        const new = curr[head .. curr.len - tail];
        const pairs = @min(old.len, new.len);
        for (old[0..pairs], new[0..pairs]) |*a, *b| {
            if (!sameBytes(a, b)) {
                self.addRect(instanceBounds(a), viewport_w, viewport_h);
                self.addRect(instanceBounds(b), viewport_w, viewport_h);
            }
        }
        for (old[pairs..]) |*a| self.addRect(instanceBounds(a), viewport_w, viewport_h);
        for (new[pairs..]) |*b| self.addRect(instanceBounds(b), viewport_w, viewport_h);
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
        // Without a baseline (e.g. after markFull) atlas content is unknown.
        const glyph_changed = !self.has_atlas_baseline or self.last_glyph_atlas_gen != glyph_atlas_gen;
        const image_changed = !self.has_atlas_baseline or self.last_image_atlas_gen != image_atlas_gen;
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

fn sameBytes(a: *const instance.Instance, b: *const instance.Instance) bool {
    return std.mem.eql(u8, std.mem.asBytes(a), std.mem.asBytes(b));
}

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

const ReplayHud = struct {
    const cpu_raster = @import("cpu_raster.zig");
    const spatial_grid = @import("spatial_grid.zig");
    const theme = @import("theme.zig");
    const W: u32 = 640;
    const H: u32 = 360;

    var tiled: [W * H * 4]u8 = undefined;
    var full: [W * H * 4]u8 = undefined;

    /// Background, shadowed cards with labels, a shadowed transparent cutout,
    /// an optional toast before the status labels, and one mutable label.
    fn build(buf: []instance.Instance, seed: u64, toast: ?f32, label: f32) []instance.Instance {
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        var n: usize = 0;
        buf[n] = .{ .rect = .{ 0, 0, W, H }, .fill_rgba = .{ 0.05, 0.06, 0.08, 1 } };
        n += 1;
        for (0..4) |c| {
            const x = 12 + @as(f32, @floatFromInt(c)) * 156;
            buf[n] = .{
                .rect = .{ x, 12, 140, 64 },
                .radii = @splat(8),
                .fill_rgba = .{ 0.12, 0.14, 0.2, 0.92 },
                .shadow_rgba = .{ 0, 0, 0, 0.5 },
                .shadow_blur = 10,
                .shadow_offset_y = 4,
            };
            buf[n + 1] = .{
                .kind = @backingInt(instance.Kind.segment),
                .rect = .{ x + 10, 60, x + 10 + random.float(f32) * 100, 52 },
                .border_width = 2,
                .fill_rgba = .{ 0.3, 0.8, 0.5, 1 },
            };
            n += 2;
        }
        buf[n] = .{
            .rect = .{ 260, 140, 120, 80 },
            .radii = @splat(12),
            .border_rgba = .{ 0.6, 0.7, 1, 1 },
            .border_width = 2,
            .shadow_rgba = .{ 0, 0, 0, 0.6 },
            .shadow_blur = 14,
        };
        n += 1;
        if (toast) |y| {
            buf[n] = .{
                .rect = .{ 460, y, 160, 40 },
                .radii = @splat(6),
                .fill_rgba = .{ 0.2, 0.25, 0.35, 0.95 },
                .shadow_rgba = .{ 0, 0, 0, 0.4 },
                .shadow_blur = 8,
                .shadow_offset_y = 3,
            };
            n += 1;
        }
        for (0..20) |g| {
            buf[n] = .{
                .rect = .{ 16 + @as(f32, @floatFromInt(g)) * 30, 330, 24, 14 },
                .radii = @splat(3),
                .fill_rgba = .{ if (g == 3) label else 0.8, 0.8, 0.8, 1 },
            };
            n += 1;
        }
        return buf[0..n];
    }

    fn dirtyArea(tracker: *const DamageTracker) f32 {
        var total: f32 = 0;
        for (tracker.rects[0..tracker.count]) |r| total += r.area();
        return total;
    }

    fn render(
        tracker: *const DamageTracker,
        grid: *spatial_grid.SpatialGrid,
        insts: []const instance.Instance,
        w: u32,
        h: u32,
    ) !void {
        var fb_tiled = cpu_raster.Framebuffer.init(w, h, tiled[0 .. w * h * 4]);
        var fb_full = cpu_raster.Framebuffer.init(w, h, full[0 .. w * h * 4]);
        _ = cpu_raster.rasterizeTiledDamageWithAtlas(&fb_tiled, insts, theme.DARK.bg, null, null, grid, tracker);
        cpu_raster.rasterizeWithAtlas(&fb_full, insts, theme.DARK.bg, null, null);
        try std.testing.expectEqualSlices(u8, fb_full.pixels, fb_tiled.pixels);
    }
};

test "seeded HUD insert, remove and resize keep damage local and match a full raster" {
    var a: [64]instance.Instance = undefined;
    var b: [64]instance.Instance = undefined;
    var tracker: DamageTracker = .{};
    var grid = ReplayHud.spatial_grid.SpatialGrid.init(ReplayHud.W, ReplayHud.H);
    const w: f32 = @floatFromInt(ReplayHud.W);
    const h: f32 = @floatFromInt(ReplayHud.H);
    var prng = std.Random.DefaultPrng.init(0xD4A6);
    const random = prng.random();
    for (0..8) |round| {
        const seed = random.int(u64);
        const toast_y = 200 + random.float(f32) * 80;
        const label = random.float(f32);
        tracker.markFull(w, h);
        const base = ReplayHud.build(&a, seed, null, label);
        try ReplayHud.render(&tracker, &grid, base, ReplayHud.W, ReplayHud.H);

        // Insertion before the status labels damages only the toast.
        const shown = ReplayHud.build(&b, seed, toast_y, label);
        tracker.diffInstances(base, shown, w, h);
        try std.testing.expectEqual(@as(u32, 1), tracker.count);
        try std.testing.expect(ReplayHud.dirtyArea(&tracker) <= 187 * 67);
        try ReplayHud.render(&tracker, &grid, shown, ReplayHud.W, ReplayHud.H);

        // Removal restores the same pixels the toast covered.
        tracker.diffInstances(shown, base, w, h);
        try std.testing.expectEqual(@as(u32, 1), tracker.count);
        try ReplayHud.render(&tracker, &grid, base, ReplayHud.W, ReplayHud.H);

        // One label colour change stays within the label and its AA margin.
        const mutated = ReplayHud.build(&b, seed, null, 1 - label);
        tracker.diffInstances(base, mutated, w, h);
        try std.testing.expect(ReplayHud.dirtyArea(&tracker) <= 29 * 19);
        try ReplayHud.render(&tracker, &grid, mutated, ReplayHud.W, ReplayHud.H);

        // A new viewport has no retained pixels, even for the same draw list.
        const rw: u32 = if (round % 2 == 0) 600 else ReplayHud.W;
        const rh: u32 = if (round % 2 == 0) 340 else ReplayHud.H - 1;
        var resized = ReplayHud.spatial_grid.SpatialGrid.init(rw, rh);
        tracker.diffInstances(mutated, mutated, @floatFromInt(rw), @floatFromInt(rh));
        try std.testing.expect(tracker.full_damage);
        try ReplayHud.render(&tracker, &resized, mutated, rw, rh);
        tracker.diffInstances(mutated, mutated, @floatFromInt(rw), @floatFromInt(rh));
        try std.testing.expectEqual(@as(u32, 0), tracker.count);
        tracker.diffInstances(mutated, mutated, w, h);
        try std.testing.expect(tracker.full_damage);
    }
}

test "first atlas diff after a full mark invalidates atlas-backed instances" {
    var tracker: DamageTracker = .{};
    const list = [_]instance.Instance{
        .{ .rect = .{ 10, 10, 20, 20 }, .fill_rgba = @splat(1) },
        .{ .kind = @backingInt(instance.Kind.glyph), .rect = .{ 60, 10, 8, 12 }, .fill_rgba = @splat(1) },
    };
    tracker.markFull(100, 40);
    // The atlas may have changed since the full frame was drawn.
    tracker.diffInstancesWithAtlases(&list, &list, 100, 40, 7, 3);
    try std.testing.expectEqual(@as(u32, 1), tracker.count);
    try std.testing.expect(tracker.rects[0].x < 60 and tracker.rects[0].x + tracker.rects[0].w > 68);
    tracker.diffInstancesWithAtlases(&list, &list, 100, 40, 7, 3);
    try std.testing.expectEqual(@as(u32, 0), tracker.count);
    tracker.diffInstancesWithAtlases(&list, &list, 100, 40, 7, 4);
    try std.testing.expectEqual(@as(u32, 0), tracker.count);
    tracker.diffInstancesWithAtlases(&list, &list, 100, 40, 8, 4);
    try std.testing.expectEqual(@as(u32, 1), tracker.count);
}

test "prefix and suffix trimming still pairs every changed middle instance" {
    var tracker: DamageTracker = .{};
    const red: [4]f32 = .{ 1, 0, 0, 1 };
    const prev = [_]instance.Instance{
        .{ .rect = .{ 0, 0, 10, 10 }, .fill_rgba = red },
        .{ .rect = .{ 100, 0, 10, 10 }, .fill_rgba = red },
        .{ .rect = .{ 200, 0, 10, 10 }, .fill_rgba = red },
    };
    // Same tail as head: the trimmed runs must not cross.
    const curr = [_]instance.Instance{ prev[0], prev[0] };
    tracker.diffInstances(&prev, &curr, 400, 100);
    try std.testing.expect(tracker.count >= 1);
    for ([_]instance.Instance{ prev[1], prev[2], curr[1] }) |inst| {
        const r = instanceBounds(&inst);
        const x0 = @max(0, r.x);
        const y0 = @max(0, r.y);
        for (tracker.rects[0..tracker.count]) |d| {
            if (d.x <= x0 and d.y <= y0 and d.x + d.w >= r.x + r.w and d.y + d.h >= r.y + r.h) break;
        } else return error.DamageLost;
    }
}
