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
    /// Set by `diffInstancesWithAtlases` when both lists were identical and the
    /// only damage is atlas users added for lack of a generation baseline, as
    /// after `markFull`. A renderer that kept its own atlas baseline may skip
    /// it. Any later rect or full mark clears it.
    unknown_atlas_only: bool = false,

    pub fn reset(self: *DamageTracker) void {
        self.count = 0;
        self.full_damage = false;
        self.unknown_atlas_only = false;
    }

    pub fn markFull(self: *DamageTracker, viewport_w: f32, viewport_h: f32) void {
        self.rects[0] = .{ .x = 0, .y = 0, .w = viewport_w, .h = viewport_h };
        self.count = 1;
        self.full_damage = true;
        self.unknown_atlas_only = false;
        self.last_viewport = .{ viewport_w, viewport_h };
        // The full frame may come from atlases this tracker never saw.
        self.has_atlas_baseline = false;
    }

    pub fn addRect(self: *DamageTracker, raw: RectF, viewport_w: f32, viewport_h: f32) void {
        self.unknown_atlas_only = false;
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
        const head = self.diffLists(prev, curr, viewport_w, viewport_h);
        // This frame may draw from atlases this tracker never saw.
        self.has_atlas_baseline = false;
        // The unchanged leading run has no earlier change to sample.
        self.addOrderedDamage(curr, head, false, false, viewport_w, viewport_h);
    }

    /// Diffs the draw lists and returns the length of the unchanged leading run.
    fn diffLists(
        self: *DamageTracker,
        prev: []const instance.Instance,
        curr: []const instance.Instance,
        viewport_w: f32,
        viewport_h: f32,
    ) usize {
        self.reset();
        if (self.last_viewport) |vp| {
            if (vp[0] != viewport_w or vp[1] != viewport_h) {
                self.markFull(viewport_w, viewport_h);
                return curr.len;
            }
        }
        self.last_viewport = .{ viewport_w, viewport_h };
        // Unchanged leading and trailing runs paint the same pixels in the
        // same order, so an insertion or removal only damages the middle.
        const min_len = @min(prev.len, curr.len);
        var head: usize = 0;
        while (head < min_len and sameBytes(&prev[head], &curr[head])) head += 1;
        // Painting follows list order. A builder stamps `z_order` with the list
        // index, so the trailing run may instead shift it by the length change,
        // provided every instance in the run shifts alike.
        const shift = @as(u32, @truncate(curr.len)) -% @as(u32, @truncate(prev.len));
        var shifted: ?bool = null;
        var tail: usize = 0;
        while (tail < min_len - head) : (tail += 1) {
            const a = &prev[prev.len - 1 - tail];
            const b = &curr[curr.len - 1 - tail];
            const moved = if (sameBytes(a, b)) false else if (sameShifted(a, b, shift)) true else break;
            if (shifted == null) shifted = moved;
            if (shifted != moved) break;
        }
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
        return head;
    }

    /// Real backdrop blur reads pixels around its body, so an unchanged
    /// glass instance repaints when damage drawn before it reaches its sampled
    /// area. Walks `list` in painter order, adding the users of a changed atlas
    /// as it meets them. Damage already in the tracker counts from `list[from]`.
    /// Bounded by `list.len` times the rect count.
    fn addOrderedDamage(
        self: *DamageTracker,
        list: []const instance.Instance,
        from: usize,
        glyphs: bool,
        images: bool,
        viewport_w: f32,
        viewport_h: f32,
    ) void {
        if (self.full_damage or (!glyphs and !images and self.count == 0)) return;
        const declared = self.*;
        // Damage under the current instance. Merges only grow it.
        var below: DamageTracker = .{};
        const first = if (glyphs or images) 0 else @min(from, list.len);
        for (list[first..], first..) |*inst, i| {
            if (self.full_damage) return;
            if (i == from) {
                for (declared.rects[0..declared.count]) |d| below.addRect(d, viewport_w, viewport_h);
            }
            const k = std.enums.fromInt(instance.Kind, inst.kind) orelse continue;
            if ((glyphs and k == .glyph) or (images and k == .image)) {
                self.addRect(instanceBounds(inst), viewport_w, viewport_h);
                below.addRect(instanceBounds(inst), viewport_w, viewport_h);
                continue;
            }
            if (k != .backdrop_blur or below.count == 0) continue;
            const body = instanceBounds(inst);
            const reach = @max(1.0, inst.shadow_blur) + 1.0;
            const sampled: RectF = .{
                .x = body.x - reach,
                .y = body.y - reach,
                .w = body.w + reach * 2.0,
                .h = body.h + reach * 2.0,
            };
            for (below.rects[0..below.count]) |d| {
                if (below.full_damage or d.intersects(sampled)) {
                    self.addRect(body, viewport_w, viewport_h);
                    below.addRect(body, viewport_w, viewport_h);
                    break;
                }
            }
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
        const head = self.diffLists(prev, curr, viewport_w, viewport_h);
        const identical = !self.full_damage and prev.len == curr.len and head == curr.len;
        const unknown = !self.has_atlas_baseline;
        // Without a baseline (e.g. after markFull) atlas content is unknown.
        const glyph_changed = !self.has_atlas_baseline or self.last_glyph_atlas_gen != glyph_atlas_gen;
        const image_changed = !self.has_atlas_baseline or self.last_image_atlas_gen != image_atlas_gen;
        self.has_atlas_baseline = true;
        self.last_glyph_atlas_gen = glyph_atlas_gen;
        self.last_image_atlas_gen = image_atlas_gen;
        self.addOrderedDamage(curr, head, glyph_changed, image_changed, viewport_w, viewport_h);
        self.unknown_atlas_only = identical and unknown and !self.full_damage;
    }

    /// Adds the bounds of every `Kind.glyph` or `Kind.image` instance in `list`
    /// whose atlas content changed, plus any glass that samples damage drawn
    /// before it. Damage already in the tracker may come from anywhere in the
    /// list, so it reaches every pane. Does not touch the diff baseline.
    /// Bounded by `list.len` times the rect count.
    pub fn addAtlasDamage(
        self: *DamageTracker,
        list: []const instance.Instance,
        glyphs: bool,
        images: bool,
        viewport_w: f32,
        viewport_h: f32,
    ) void {
        self.addOrderedDamage(list, 0, glyphs, images, viewport_w, viewport_h);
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

/// Same instance except for a `z_order` moved by `shift`.
fn sameShifted(a: *const instance.Instance, b: *const instance.Instance, shift: u32) bool {
    if (shift == 0) return false;
    var moved = a.*;
    moved.z_order +%= shift;
    return sameBytes(&moved, b);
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

const GlassOracle = struct {
    const cpu_raster = @import("cpu_raster.zig");
    const image_atlas = @import("image_atlas.zig");
    const theme = @import("theme.zig");
    const W: u32 = 64;
    const H: u32 = 32;

    var before: [W * H * 4]u8 = undefined;
    var after: [W * H * 4]u8 = undefined;
    var scratch: [W * H * 4]u8 = undefined;

    const backdrop: instance.Instance = .{ .rect = .{ 0, 0, W, H }, .fill_rgba = .{ 0.1, 0.1, 0.1, 1 } };

    fn glass(rect: [4]f32, blur: f32) instance.Instance {
        return .{ .kind = @backingInt(instance.Kind.backdrop_blur), .rect = rect, .shadow_blur = blur, .fill_rgba = .{ 1, 1, 1, 0.1 } };
    }

    /// Full raster with real blur into `before` or `after`.
    fn paint(into: *[W * H * 4]u8, list: []const instance.Instance, images: ?*const image_atlas.ImageAtlas) void {
        var fb = cpu_raster.Framebuffer.init(W, H, into);
        cpu_raster.rasterizeWithAtlases(&fb, list, theme.DARK.bg, null, images, &scratch);
    }

    /// Changed pixels between the two rasters that no exported damage rect covers.
    fn missed(tracker: *const DamageTracker) !u32 {
        var out: [MAX_DAMAGE_RECTS]cpu_raster.PixelRect = undefined;
        const rects = try cpu_raster.damagePixelRects(tracker, W, H, 1, &out);
        var n: u32 = 0;
        for (0..H) |y| for (0..W) |x| {
            const o = (y * W + x) * 4;
            if (std.mem.eql(u8, before[o..][0..4], after[o..][0..4])) continue;
            for (rects) |r| {
                if (x >= r.x0 and x < r.x1 and y >= r.y0 and y < r.y1) break;
            } else n += 1;
        };
        return n;
    }

    fn diff(tracker: *DamageTracker, prev: []const instance.Instance, curr: []const instance.Instance) !u32 {
        tracker.diffInstances(prev, curr, W, H);
        paint(&before, prev, null);
        paint(&after, curr, null);
        return missed(tracker);
    }

    fn covers(tracker: *const DamageTracker, inst: *const instance.Instance) bool {
        const r = instanceBounds(inst);
        const x0 = @max(0, r.x);
        const y0 = @max(0, r.y);
        const x1 = @min(@as(f32, W), r.x + r.w);
        const y1 = @min(@as(f32, H), r.y + r.h);
        for (tracker.rects[0..tracker.count]) |d| {
            if (d.x <= x0 and d.y <= y0 and d.x + d.w >= x1 and d.y + d.h >= y1) return true;
        }
        return false;
    }
};

test "unchanged trailing glass repaints when an earlier instance changes under its blur" {
    const glass = GlassOracle.glass(.{ 20, 4, 30, 24 }, 6);
    const toast: instance.Instance = .{ .rect = .{ 10, 8, 12, 6 }, .fill_rgba = .{ 1, 0, 0, 1 } };
    var moved = toast;
    moved.rect[0] = 14;
    var tinted = toast;
    tinted.fill_rgba = .{ 0, 1, 0, 1 };
    const base = [_]instance.Instance{ GlassOracle.backdrop, glass };
    const shown = [_]instance.Instance{ GlassOracle.backdrop, toast, glass };
    const shifted = [_]instance.Instance{ GlassOracle.backdrop, moved, glass };
    const recolored = [_]instance.Instance{ GlassOracle.backdrop, tinted, glass };
    var tracker: DamageTracker = .{};
    tracker.markFull(GlassOracle.W, GlassOracle.H);
    const steps = [_][2][]const instance.Instance{
        .{ &base, &shown }, .{ &shown, &shifted }, .{ &shifted, &recolored }, .{ &recolored, &base },
    };
    for (steps) |s| {
        try std.testing.expectEqual(@as(u32, 0), try GlassOracle.diff(&tracker, s[0], s[1]));
        try std.testing.expect(GlassOracle.covers(&tracker, &glass));
    }
    // A static frame with glass stays idle.
    tracker.diffInstances(&shown, &shown, GlassOracle.W, GlassOracle.H);
    try std.testing.expectEqual(@as(u32, 0), tracker.count);
}

test "glass damage stays local for later or distant changes and follows stacked glass" {
    var tracker: DamageTracker = .{};
    tracker.markFull(GlassOracle.W, GlassOracle.H);
    const glass = GlassOracle.glass(.{ 40, 4, 20, 20 }, 2);
    const far: instance.Instance = .{ .rect = .{ 2, 2, 8, 8 }, .fill_rgba = .{ 1, 0, 0, 1 } };
    const top: instance.Instance = .{ .rect = .{ 44, 10, 6, 6 }, .fill_rgba = .{ 0, 0, 1, 1 } };
    const base = [_]instance.Instance{ GlassOracle.backdrop, glass };
    // A distant earlier change is outside the sampled area.
    const distant = [_]instance.Instance{ GlassOracle.backdrop, far, glass };
    try std.testing.expectEqual(@as(u32, 0), try GlassOracle.diff(&tracker, &base, &distant));
    try std.testing.expect(!GlassOracle.covers(&tracker, &glass));
    try std.testing.expectEqual(@as(u32, 1), tracker.count);
    // A change drawn after the glass is not sampled by it.
    const above = [_]instance.Instance{ GlassOracle.backdrop, glass, top };
    try std.testing.expectEqual(@as(u32, 0), try GlassOracle.diff(&tracker, &base, &above));
    try std.testing.expect(!GlassOracle.covers(&tracker, &glass));

    // The first pane repaints, so the pane sampling it repaints too.
    const left = GlassOracle.glass(.{ 4, 4, 34, 20 }, 4);
    const right = GlassOracle.glass(.{ 36, 6, 24, 18 }, 4);
    const edge: instance.Instance = .{ .rect = .{ 2, 12, 4, 4 }, .fill_rgba = .{ 1, 1, 0, 1 } };
    const panes = [_]instance.Instance{ GlassOracle.backdrop, left, right };
    const lit = [_]instance.Instance{ GlassOracle.backdrop, edge, left, right };
    try std.testing.expect(!instanceBounds(&edge).intersects(instanceBounds(&right)));
    try std.testing.expectEqual(@as(u32, 0), try GlassOracle.diff(&tracker, &panes, &lit));
    try std.testing.expect(GlassOracle.covers(&tracker, &left) and GlassOracle.covers(&tracker, &right));
    try std.testing.expectEqual(@as(u32, 0), try GlassOracle.diff(&tracker, &lit, &panes));
    tracker.diffInstances(&lit, &lit, GlassOracle.W, GlassOracle.H);
    try std.testing.expectEqual(@as(u32, 0), tracker.count);
}

test "atlas content under unchanged glass repaints the glass" {
    const a = std.testing.allocator;
    const images = try a.create(GlassOracle.image_atlas.ImageAtlas);
    defer a.destroy(images);
    images.reset();
    const tex = try images.uploadRgba(1, 1, &.{ 255, 40, 40, 255 });
    const quad: instance.Instance = .{
        .kind = @backingInt(instance.Kind.image),
        .rect = .{ 26, 10, 10, 10 },
        .radii = .{ @floatFromInt(tex.x), @floatFromInt(tex.y), @floatFromInt(tex.x + 1), @floatFromInt(tex.y + 1) },
        .fill_rgba = @splat(1),
    };
    const glass = GlassOracle.glass(.{ 16, 4, 32, 24 }, 6);
    const list = [_]instance.Instance{ GlassOracle.backdrop, quad, glass };
    var tracker: DamageTracker = .{};
    tracker.markFull(GlassOracle.W, GlassOracle.H);
    tracker.diffInstancesWithAtlases(&list, &list, GlassOracle.W, GlassOracle.H, 1, images.generation);
    tracker.diffInstancesWithAtlases(&list, &list, GlassOracle.W, GlassOracle.H, 1, images.generation);
    try std.testing.expectEqual(@as(u32, 0), tracker.count);

    GlassOracle.paint(&GlassOracle.before, &list, images);
    images.reset();
    const again = try images.uploadRgba(1, 1, &.{ 30, 200, 90, 255 });
    try std.testing.expectEqual(tex.x, again.x);
    GlassOracle.paint(&GlassOracle.after, &list, images);
    tracker.diffInstancesWithAtlases(&list, &list, GlassOracle.W, GlassOracle.H, 1, images.generation);
    try std.testing.expect(GlassOracle.covers(&tracker, &glass));
    try std.testing.expectEqual(@as(u32, 0), try GlassOracle.missed(&tracker));
    tracker.diffInstancesWithAtlases(&list, &list, GlassOracle.W, GlassOracle.H, 1, images.generation);
    try std.testing.expectEqual(@as(u32, 0), tracker.count);
}

test "seeded glass edits, inserts and removals keep exported damage over every changed pixel" {
    var lists: [2][12]instance.Instance = undefined;
    var lens: [2]usize = undefined;
    var tracker: DamageTracker = .{};
    var prng = std.Random.DefaultPrng.init(0x6A55);
    const random = prng.random();
    const Gen = struct {
        fn item(r: std.Random) instance.Instance {
            const rect: [4]f32 = .{ r.float(f32) * 56 - 4, r.float(f32) * 26 - 4, 4 + r.float(f32) * 30, 4 + r.float(f32) * 20 };
            if (r.uintLessThan(u8, 3) == 0) return GlassOracle.glass(rect, 1 + r.float(f32) * 9);
            return .{ .rect = rect, .radii = @splat(r.float(f32) * 3), .fill_rgba = .{ r.float(f32), r.float(f32), r.float(f32), 0.4 + r.float(f32) * 0.6 } };
        }
    };
    var checked_glass: u32 = 0;
    for (0..64) |round| {
        const cur = round % 2;
        const nxt = 1 - cur;
        if (round % 16 == 0) {
            lists[cur][0] = GlassOracle.backdrop;
            lens[cur] = 1 + random.uintLessThan(usize, 8);
            for (lists[cur][1..lens[cur]]) |*inst| inst.* = Gen.item(random);
            tracker.markFull(GlassOracle.W, GlassOracle.H);
        }
        const prev = lists[cur][0..lens[cur]];
        var n = prev.len;
        @memcpy(lists[nxt][0..n], prev);
        const next = &lists[nxt];
        const at = 1 + random.uintLessThan(usize, n);
        switch (random.uintLessThan(u8, 5)) {
            0 => if (n < next.len) {
                std.mem.copyBackwards(instance.Instance, next[at + 1 .. n + 1], next[at..n]);
                next[at] = Gen.item(random);
                n += 1;
            },
            1 => if (at < n) {
                std.mem.copyForwards(instance.Instance, next[at .. n - 1], next[at + 1 .. n]);
                n -= 1;
            },
            2 => if (at < n) {
                next[at].fill_rgba[0] = 1 - next[at].fill_rgba[0];
            },
            3 => if (at < n) {
                next[at].rect[0] += random.float(f32) * 8 - 4;
                next[at].rect[1] += random.float(f32) * 8 - 4;
            },
            else => {},
        }
        lens[nxt] = n;
        const curr = next[0..n];
        try std.testing.expectEqual(@as(u32, 0), try GlassOracle.diff(&tracker, prev, curr));
        for (curr) |*inst| {
            if (inst.kind == @backingInt(instance.Kind.backdrop_blur)) checked_glass += 1;
        }
        if (std.mem.eql(u8, std.mem.sliceAsBytes(prev), std.mem.sliceAsBytes(curr))) {
            try std.testing.expectEqual(@as(u32, 0), tracker.count);
        }
    }
    try std.testing.expect(checked_glass > 0);
}

test "a full mark forgets atlas generations so returning to earlier content repaints its users" {
    const a = std.testing.allocator;
    const first = try a.create(GlassOracle.image_atlas.ImageAtlas);
    defer a.destroy(first);
    const second = try a.create(GlassOracle.image_atlas.ImageAtlas);
    defer a.destroy(second);
    first.reset();
    second.reset();
    const tex = try first.uploadRgba(1, 1, &.{ 255, 40, 40, 255 });
    const other = try second.uploadRgba(1, 1, &.{ 30, 200, 90, 255 });
    try std.testing.expectEqual(tex.x, other.x);
    try std.testing.expect(first.generation != second.generation);
    const quad: instance.Instance = .{
        .kind = @backingInt(instance.Kind.image),
        .rect = .{ 6, 6, 12, 12 },
        .radii = .{ @floatFromInt(tex.x), @floatFromInt(tex.y), @floatFromInt(tex.x + 1), @floatFromInt(tex.y + 1) },
        .fill_rgba = @splat(1),
    };
    const glyph: instance.Instance = .{ .kind = @backingInt(instance.Kind.glyph), .rect = .{ 40, 8, 8, 12 }, .fill_rgba = @splat(1) };
    const list = [_]instance.Instance{ GlassOracle.backdrop, quad, glyph };
    var tracker: DamageTracker = .{};
    tracker.markFull(GlassOracle.W, GlassOracle.H);
    tracker.diffInstancesWithAtlases(&list, &list, GlassOracle.W, GlassOracle.H, 5, first.generation);
    tracker.diffInstancesWithAtlases(&list, &list, GlassOracle.W, GlassOracle.H, 5, first.generation);
    try std.testing.expectEqual(@as(u32, 0), tracker.count);

    // A full frame from other atlases, drawn without reporting their generations.
    tracker.markFull(GlassOracle.W, GlassOracle.H);
    GlassOracle.paint(&GlassOracle.before, &list, second);
    // The same instances drawn from the first atlases again.
    GlassOracle.paint(&GlassOracle.after, &list, first);
    tracker.diffInstancesWithAtlases(&list, &list, GlassOracle.W, GlassOracle.H, 5, first.generation);
    try std.testing.expect(!tracker.full_damage);
    try std.testing.expect(GlassOracle.covers(&tracker, &quad));
    try std.testing.expect(GlassOracle.covers(&tracker, &glyph));
    try std.testing.expectEqual(@as(u32, 0), try GlassOracle.missed(&tracker));
    tracker.diffInstancesWithAtlases(&list, &list, GlassOracle.W, GlassOracle.H, 5, first.generation);
    try std.testing.expectEqual(@as(u32, 0), tracker.count);

    // A plain diff with caller damage for the other atlases is unversioned too.
    tracker.diffInstances(&list, &list, GlassOracle.W, GlassOracle.H);
    try std.testing.expectEqual(@as(u32, 0), tracker.count);
    tracker.addRect(instanceBounds(&quad), GlassOracle.W, GlassOracle.H);
    tracker.addRect(instanceBounds(&glyph), GlassOracle.W, GlassOracle.H);
    tracker.diffInstancesWithAtlases(&list, &list, GlassOracle.W, GlassOracle.H, 5, first.generation);
    try std.testing.expect(GlassOracle.covers(&tracker, &quad));
    try std.testing.expect(GlassOracle.covers(&tracker, &glyph));
    try std.testing.expectEqual(@as(u32, 0), try GlassOracle.missed(&tracker));
    tracker.diffInstancesWithAtlases(&list, &list, GlassOracle.W, GlassOracle.H, 5, first.generation);
    try std.testing.expectEqual(@as(u32, 0), tracker.count);
}

const ShiftHud = struct {
    const kit = @import("kit.zig");

    /// A widget row, an optional toast and a status row, stamped by a real builder.
    fn build(buf: []instance.Instance, toast: bool, status_tint: f32) ![]const instance.Instance {
        var ui = kit.HeadlessDrawBuilder.initHeadless(buf, &ReplayHud.theme.DARK);
        try ui.push(.{ .rect = .{ 0, 0, ReplayHud.W, ReplayHud.H }, .fill_rgba = .{ 0.05, 0.06, 0.08, 1 } });
        for (0..8) |c| {
            try ui.push(.{
                .rect = .{ 12 + @as(f32, @floatFromInt(c)) * 76, 12, 64, 40 },
                .radii = @splat(6),
                .fill_rgba = .{ 0.12, 0.14, 0.2, 1 },
            });
        }
        if (toast) try ui.push(.{ .rect = .{ 460, 200, 160, 40 }, .radii = @splat(6), .fill_rgba = .{ 0.2, 0.25, 0.35, 0.95 } });
        for (0..20) |g| {
            try ui.push(.{
                .rect = .{ 16 + @as(f32, @floatFromInt(g)) * 30, 330, 24, 14 },
                .radii = @splat(3),
                .fill_rgba = .{ if (g == 2) status_tint else 0.8, 0.8, 0.8, 1 },
            });
        }
        return ui.slice();
    }

    fn covers(tracker: *const DamageTracker, inst: *const instance.Instance) bool {
        const r = instanceBounds(inst);
        for (tracker.rects[0..tracker.count]) |d| {
            if (d.x <= r.x and d.y <= r.y and d.x + d.w >= r.x + r.w and d.y + d.h >= r.y + r.h) return true;
        }
        return false;
    }
};

test "builder insertions and removals keep the index-shifted unchanged suffix clean" {
    var a: [64]instance.Instance = undefined;
    var b: [64]instance.Instance = undefined;
    var tracker: DamageTracker = .{};
    var grid = ReplayHud.spatial_grid.SpatialGrid.init(ReplayHud.W, ReplayHud.H);
    const w: f32 = @floatFromInt(ReplayHud.W);
    const h: f32 = @floatFromInt(ReplayHud.H);
    const base = try ShiftHud.build(&a, false, 0.8);
    tracker.markFull(w, h);
    try ReplayHud.render(&tracker, &grid, base, ReplayHud.W, ReplayHud.H);

    const shown = try ShiftHud.build(&b, true, 0.8);
    try std.testing.expect(shown[shown.len - 1].z_order == base[base.len - 1].z_order + 1);
    tracker.diffInstances(base, shown, w, h);
    try std.testing.expectEqual(@as(u32, 1), tracker.count);
    try std.testing.expect(ReplayHud.dirtyArea(&tracker) <= 166 * 46);
    try ReplayHud.render(&tracker, &grid, shown, ReplayHud.W, ReplayHud.H);

    tracker.diffInstances(shown, base, w, h);
    try std.testing.expectEqual(@as(u32, 1), tracker.count);
    try std.testing.expect(ReplayHud.dirtyArea(&tracker) <= 166 * 46);
    try ReplayHud.render(&tracker, &grid, base, ReplayHud.W, ReplayHud.H);

    // A pixel change in the shifted suffix is still damage.
    const tinted = try ShiftHud.build(&b, true, 0.2);
    tracker.diffInstances(base, tinted, w, h);
    try std.testing.expect(ShiftHud.covers(&tracker, &tinted[tinted.len - 18]));
    try ReplayHud.render(&tracker, &grid, tinted, ReplayHud.W, ReplayHud.H);

    // Swapping two widgets is a reorder, not a shift.
    var swapped: [64]instance.Instance = undefined;
    @memcpy(swapped[0..tinted.len], tinted);
    std.mem.swap([4]f32, &swapped[3].rect, &swapped[6].rect);
    tracker.diffInstances(tinted, swapped[0..tinted.len], w, h);
    try std.testing.expect(ShiftHud.covers(&tracker, &tinted[3]) and ShiftHud.covers(&tracker, &tinted[6]));
    try ReplayHud.render(&tracker, &grid, swapped[0..tinted.len], ReplayHud.W, ReplayHud.H);

    // A painter-order key changed without a matching length change is an edit.
    @memcpy(a[0..tinted.len], swapped[0..tinted.len]);
    a[tinted.len - 1].z_order += 1;
    tracker.diffInstances(swapped[0..tinted.len], a[0..tinted.len], w, h);
    try std.testing.expect(ShiftHud.covers(&tracker, &a[tinted.len - 1]));
    // Removing a widget shifts the suffix alike, so it stays clean.
    const list = swapped[0..tinted.len];
    var removed: [64]instance.Instance = undefined;
    removed[0] = list[0];
    @memcpy(removed[1 .. list.len - 1], list[2..]);
    const shorter = removed[0 .. list.len - 1];
    for (shorter[1..]) |*inst| inst.z_order -= 1;
    tracker.diffInstances(list, shorter, w, h);
    try std.testing.expect(!ShiftHud.covers(&tracker, &shorter[shorter.len - 2]));
    // A suffix whose keys shift unevenly is an edit.
    shorter[shorter.len - 1].z_order += 1;
    tracker.diffInstances(list, shorter, w, h);
    try std.testing.expect(ShiftHud.covers(&tracker, &shorter[shorter.len - 2]));
}

test "changed atlas content repaints only glass drawn above it in painter order" {
    const a = std.testing.allocator;
    const images = try a.create(GlassOracle.image_atlas.ImageAtlas);
    defer a.destroy(images);
    images.reset();
    const tex = try images.uploadRgba(1, 1, &.{ 255, 40, 40, 255 });
    const quad: instance.Instance = .{
        .kind = @backingInt(instance.Kind.image),
        .rect = .{ 10, 10, 8, 8 },
        .radii = .{ @floatFromInt(tex.x), @floatFromInt(tex.y), @floatFromInt(tex.x + 1), @floatFromInt(tex.y + 1) },
        .fill_rgba = @splat(1),
    };
    const left = GlassOracle.glass(.{ 4, 4, 30, 24 }, 4);
    const right = GlassOracle.glass(.{ 32, 6, 28, 20 }, 4);
    try std.testing.expect(!instanceBounds(&quad).intersects(instanceBounds(&right)));
    const above = [_]instance.Instance{ GlassOracle.backdrop, left, quad };
    const below = [_]instance.Instance{ GlassOracle.backdrop, quad, left, right };
    var tracker: DamageTracker = .{};
    for ([_][]const instance.Instance{ &above, &below }) |list| {
        images.reset();
        const old = try images.uploadRgba(1, 1, &.{ 255, 40, 40, 255 });
        try std.testing.expectEqual(tex.x, old.x);
        tracker.markFull(GlassOracle.W, GlassOracle.H);
        tracker.diffInstancesWithAtlases(list, list, GlassOracle.W, GlassOracle.H, 1, images.generation);
        GlassOracle.paint(&GlassOracle.before, list, images);
        images.reset();
        _ = try images.uploadRgba(1, 1, &.{ 30, 200, 90, 255 });
        GlassOracle.paint(&GlassOracle.after, list, images);
        tracker.diffInstancesWithAtlases(list, list, GlassOracle.W, GlassOracle.H, 1, images.generation);
        try std.testing.expect(GlassOracle.covers(&tracker, &quad));
        try std.testing.expectEqual(@as(u32, 0), try GlassOracle.missed(&tracker));
    }
    // The image sits on top of the pane, which samples nothing that changed.
    tracker.diffInstancesWithAtlases(&above, &above, GlassOracle.W, GlassOracle.H, 1, images.generation);
    images.reset();
    _ = try images.uploadRgba(1, 1, &.{ 255, 40, 40, 255 });
    tracker.diffInstancesWithAtlases(&above, &above, GlassOracle.W, GlassOracle.H, 1, images.generation);
    try std.testing.expect(!GlassOracle.covers(&tracker, &left));
    // Under the panes, the change reaches the left pane and through it the right one.
    images.reset();
    _ = try images.uploadRgba(1, 1, &.{ 30, 200, 90, 255 });
    tracker.diffInstancesWithAtlases(&below, &below, GlassOracle.W, GlassOracle.H, 1, images.generation);
    try std.testing.expect(GlassOracle.covers(&tracker, &left) and GlassOracle.covers(&tracker, &right));

    // Caller damage of unknown order still reaches every pane it overlaps.
    var declared: DamageTracker = .{};
    declared.addRect(instanceBounds(&quad), GlassOracle.W, GlassOracle.H);
    declared.addAtlasDamage(&above, false, true, GlassOracle.W, GlassOracle.H);
    try std.testing.expect(GlassOracle.covers(&declared, &left));
    var fresh: DamageTracker = .{};
    fresh.addAtlasDamage(&above, false, true, GlassOracle.W, GlassOracle.H);
    try std.testing.expect(!GlassOracle.covers(&fresh, &left));
}

test "only an unchanged list without an atlas baseline marks its damage as unknown atlas users" {
    const quad: instance.Instance = .{ .kind = @backingInt(instance.Kind.image), .rect = .{ 6, 6, 12, 12 }, .fill_rgba = @splat(1) };
    var moved = quad;
    moved.rect[0] = 30;
    const list = [_]instance.Instance{quad};
    const other = [_]instance.Instance{moved};
    var tracker: DamageTracker = .{};
    tracker.markFull(64, 64);
    try std.testing.expect(!tracker.unknown_atlas_only);
    tracker.diffInstancesWithAtlases(&list, &list, 64, 64, 1, 2);
    try std.testing.expect(tracker.unknown_atlas_only);
    try std.testing.expect(tracker.count > 0);
    // Once versioned, a new stamp is a known change.
    tracker.diffInstancesWithAtlases(&list, &list, 64, 64, 1, 3);
    try std.testing.expect(!tracker.unknown_atlas_only);
    try std.testing.expect(tracker.count > 0);
    tracker.diffInstancesWithAtlases(&list, &list, 64, 64, 1, 3);
    try std.testing.expect(!tracker.unknown_atlas_only and tracker.count == 0);

    tracker.markFull(64, 64);
    tracker.diffInstancesWithAtlases(&list, &other, 64, 64, 1, 3);
    try std.testing.expect(!tracker.unknown_atlas_only);

    // Caller damage after the diff, of any kind, is declared.
    for (0..3) |i| {
        tracker.markFull(64, 64);
        tracker.diffInstancesWithAtlases(&list, &list, 64, 64, 1, 3);
        try std.testing.expect(tracker.unknown_atlas_only);
        switch (i) {
            0 => tracker.addRect(.{ .x = 50, .y = 50, .w = 4, .h = 4 }, 64, 64),
            1 => tracker.addAtlasDamage(&list, false, true, 64, 64),
            else => tracker.markFull(64, 64),
        }
        try std.testing.expect(!tracker.unknown_atlas_only);
    }
    tracker.diffInstances(&list, &list, 64, 64);
    try std.testing.expect(!tracker.unknown_atlas_only);
    // A resize is full damage, not atlas damage.
    tracker.markFull(64, 64);
    tracker.diffInstancesWithAtlases(&list, &list, 32, 32, 1, 3);
    try std.testing.expect(tracker.full_damage and !tracker.unknown_atlas_only);
}
