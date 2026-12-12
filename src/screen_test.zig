const std = @import("std");
const a11y = @import("a11y.zig");
const cpu = @import("cpu_raster.zig");
const hit_test = @import("hit_test.zig");
const instance = @import("instance.zig");
const kit = @import("kit.zig");
const verifier = @import("ui_verifier.zig");
const viewport = @import("viewport.zig");
const Rect = [4]f32;
const testing = std.testing;

fn contains(outer: Rect, inner: Rect) bool {
    return inner[0] >= outer[0] and inner[1] >= outer[1] and
        inner[0] + inner[2] <= outer[0] + outer[2] and inner[1] + inner[3] <= outer[1] + outer[3];
}

fn shapeBounds(inst: *const instance.Instance, scale: f32) Rect {
    const r = inst.rect;
    // Both stroke kinds have a one-pixel minimum. Glow thresholds are
    // evaluated in physical pixels by the CPU rasterizer.
    const glow_alpha = inst.shadow_rgba[3] > 0.001;
    const half = @max(0.5 / scale, inst.border_width / 2) +
        (if (glow_alpha and inst.shadow_blur * scale > 0.1) inst.shadow_blur else 0);
    return switch (@as(instance.Kind, @fromBackingInt(inst.kind))) {
        .arc => blk: {
            const glow = if (glow_alpha and inst.radii[2] * scale > 0.1) inst.radii[2] else 0;
            const radius = r[2] + @max(0.5 / scale, r[3] / 2) + glow;
            break :blk .{ r[0] - radius, r[1] - radius, 2 * radius, 2 * radius };
        },
        .segment => .{ @min(r[0], r[2]) - half, @min(r[1], r[3]) - half, @abs(r[2] - r[0]) + half * 2, @abs(r[3] - r[1]) + half * 2 },
        .shard => blk: {
            const x = @min(r[0], r[2], inst.radii[0]);
            const y = @min(r[1], r[3], inst.radii[1]);
            const pad = if (inst.border_width * scale > 0.05 and inst.border_rgba[3] > 0.001) inst.border_width / 2 else 0;
            break :blk .{ x - pad, y - pad, @max(r[0], r[2], inst.radii[0]) - x + 2 * pad, @max(r[1], r[3], inst.radii[1]) - y + 2 * pad };
        },
        else => r,
    };
}

fn paintedBounds(inst: *const instance.Instance, scale: f32) Rect {
    const box = shapeBounds(inst, scale);
    return if (inst.clipEnabled()) kit.intersectRects(box, inst.clip_rect) else box;
}

fn checkBounds(screen: Rect, panes: [2]Rect, r: Rect) !void {
    if (r[2] <= 0 or r[3] <= 0) return;
    if (!contains(screen, r)) return error.OutOfBounds;
    if (!contains(panes[0], r) and !contains(panes[1], r)) return error.UnsafeContent;
}

// Check the offset shadow separately so a clip can reveal only the shadow
// and a large offset does not turn the gap into painted content.
fn shadowBounds(inst: *const instance.Instance, scale: f32) ?Rect {
    const r = inst.rect;
    if (inst.kind != @backingInt(instance.Kind.rect) or r[2] <= 0 or r[3] <= 0 or
        inst.shadow_rgba[3] <= 0.001 or inst.shadow_blur * scale <= 0.001) return null;
    const pad = @max(1 / scale, inst.shadow_blur);
    const dx = if (inst.gradientEnabled()) 0 else inst.shadow_offset_x;
    const dy = if (inst.specularRimEnabled()) 0 else inst.shadow_offset_y;
    const box: Rect = .{ r[0] + dx - pad, r[1] + dy - pad, r[2] + 2 * pad, r[3] + 2 * pad };
    return if (inst.clipEnabled()) kit.intersectRects(box, inst.clip_rect) else box;
}

fn hasInk(inst: *const instance.Instance, bg: [4]f32) bool {
    if (inst.fill_rgba[3] > 0.05 and !std.mem.eql(f32, inst.fill_rgba[0..3], bg[0..3])) return true;
    return (inst.border_width > 0 or inst.gradientEnabled()) and inst.border_rgba[3] > 0.05 and
        !std.mem.eql(f32, inst.border_rgba[0..3], bg[0..3]);
}

fn isOverlay(inst: *const instance.Instance) bool {
    return inst.kind == @backingInt(instance.Kind.rect) or inst.kind == @backingInt(instance.Kind.backdrop_blur) or
        inst.kind == @backingInt(instance.Kind.image);
}

// Half-open pixel indices. Keep the physical origin and extent separate
// until after scaling, as in cpu_raster. Both clip edges include equality.
const Pixels = struct {
    left: f32,
    top: f32,
    right: f32,
    bottom: f32,

    fn overlaps(a: Pixels, b: Pixels) bool {
        return a.left < b.right and b.left < a.right and a.top < b.bottom and b.top < a.bottom;
    }
};

fn samples(raw: *const instance.Instance, scale: f32, cover: bool) ?Pixels {
    const inst = cpu.tryScaleInstanceForFb(raw, scale) orelse return null;
    const image = inst.kind == @backingInt(instance.Kind.image);
    // drawImage and drawGlyph both skip quads without a positive UV area.
    if ((image or inst.kind == @backingInt(instance.Kind.glyph)) and
        (inst.radii[2] <= inst.radii[0] or inst.radii[3] <= inst.radii[1])) return null;
    const r = shapeBounds(&inst, 1);
    var inset: f32 = 0;
    if (cover) {
        // Rect, image and backdrop fills reach full coverage at signed
        // distance -0.5. Inscribe a box in that smaller rounded shape.
        const radius = if (image) inst.shadow_offset_x else @max(inst.radii[0], inst.radii[1], inst.radii[2], inst.radii[3]);
        const outer = std.math.clamp(radius, 0, @min(r[2], r[3]) / 2);
        inset = 0.5 + 0.293 * @max(0, outer - 0.5);
    }
    const clip = if (inst.clipEnabled()) inst.clip_rect else r;
    const left = @max(r[0] + inset, clip[0]);
    const top = @max(r[1] + inset, clip[1]);
    const right = @min(r[0] + r[2] - inset, clip[0] + clip[2]);
    const bottom = @min(r[1] + r[3] - inset, clip[1] + clip[3]);
    // A one-pixel fill can shrink to one fully covered center. The clip
    // itself must have positive area and both of its edges stay inclusive.
    if (clip[2] <= 0 or clip[3] <= 0) return null;
    if (!cover and (left >= right or top >= bottom)) return null;
    const box = Pixels{
        .left = @ceil(left - 0.5),
        .top = @ceil(top - 0.5),
        .right = @floor(right - 0.5) + 1,
        .bottom = @floor(bottom - 0.5) + 1,
    };
    return if (box.left < box.right and box.top < box.bottom) box else null;
}

fn coverAlpha(inst: *const instance.Instance) f32 {
    // With blur scratch, the CPU replaces the backdrop before tinting.
    // Approximate this as lost ink even if the blurred result is legible.
    if (inst.kind == @backingInt(instance.Kind.backdrop_blur)) return 1;
    if (inst.kind == @backingInt(instance.Kind.rect) and inst.gradientEnabled())
        return @min(inst.fill_rgba[3], inst.border_rgba[3]);
    return inst.fill_rgba[3];
}

// Jump between sample runs with constant transmission. Rescanning the
// caller's slice at each edge avoids scratch storage proportional to depth.
fn covered(box: Pixels, later: []const instance.Instance, scale: f32) bool {
    var x = box.left;
    while (x < box.right) {
        var next_x = box.right;
        var y = box.top;
        while (y < box.bottom) {
            var next_y = box.bottom;
            var transmission: f32 = 1;
            for (later) |*inst| {
                if (!isOverlay(inst)) continue;
                const alpha = coverAlpha(inst);
                if (alpha <= 0.001) continue;
                const c = samples(inst, scale, true) orelse continue;
                if (!box.overlaps(c)) continue;
                if (c.left > x) next_x = @min(next_x, c.left);
                if (x < c.left or x >= c.right) continue;
                next_x = @min(next_x, c.right);
                if (c.top > y) next_y = @min(next_y, c.top);
                if (y < c.top or y >= c.bottom) continue;
                next_y = @min(next_y, c.bottom);
                transmission *= 1 - alpha;
                if (transmission <= 0.02) break;
            }
            if (transmission > 0.02) return false;
            y = next_y;
        }
        x = next_x;
    }
    return true;
}

fn checkTarget(scale: f32, instances: []const instance.Instance, item: *const a11y.ActionItem, clear_color: [4]f32) !void {
    const p = item.centerLogical();
    const hit = hit_test.hitTestInstances(instances, p[0], p[1]) orelse return error.MissingHit;
    if (hit.node_id != item.action_id) return error.WrongHit;
    if (!contains(item.rect, hit.rect)) return error.HitBoundsMismatch;

    // A knob or icon with the same ID can sit above the full hit region.
    for (instances[0 .. hit.instance_index + 1], 0..) |*inst, i| {
        if (inst.node_id != item.action_id or !std.meta.eql(inst.rect, item.rect)) continue;
        if (inst.clipEnabled() and !contains(inst.clip_rect, item.rect)) continue;
        if (hit_test.hitTest(instances[i..][0..1], p[0], p[1]) == null) continue;
        var visible = false;
        var hidden = false;
        children: for (instances[i..], i..) |*child, j| {
            if (child.node_id != 0 and child.node_id != item.action_id) continue;
            const label = child.kind == @backingInt(instance.Kind.glyph) and child.fill_rgba[3] > 0.05;
            if (!label and visible) continue;
            const r = paintedBounds(child, scale);
            const pixels = samples(child, scale, false) orelse {
                if (label and child.rect[2] > 0 and child.rect[3] > 0 and contains(item.rect, child.rect))
                    return error.UiVerificationFailed;
                continue;
            };
            if (!contains(item.rect, r)) continue;
            const under = verifier.sampleCompositedBg(instances, j, clear_color, r[0] + r[2] / 2, r[1] + r[3] / 2);
            if (!hasInk(child, under)) continue;
            if (covered(pixels, instances[j + 1 ..], scale)) {
                if (label) return error.UiVerificationFailed;
                hidden = true;
                continue;
            }
            // An anonymous cover cannot replace the ink it hid. Revisit
            // earlier candidates only when this would be our first witness.
            if (!visible and hidden and child.node_id == 0 and isOverlay(child)) {
                for (instances[i..j], i..) |*prior, k| {
                    if (prior.node_id != 0 and prior.node_id != item.action_id) continue;
                    const ink = samples(prior, scale, false) orelse continue;
                    if (!ink.overlaps(pixels)) continue;
                    const old = paintedBounds(prior, scale);
                    if (!contains(item.rect, old)) continue;
                    const bg = verifier.sampleCompositedBg(instances, k, clear_color, old[0] + old[2] / 2, old[1] + old[3] / 2);
                    if (hasInk(prior, bg) and covered(ink, instances[k + 1 ..], scale)) continue :children;
                }
            }
            visible = true;
        }
        if (visible) return;
        return error.InvisibleControl;
    }
    return error.HitBoundsMismatch;
}

/// Check geometry, labels and center hits for a published interactive frame.
/// Coverage counts only fully covered interiors and approximates images
/// by tint alpha and backdrop blur by replacement regardless of tint or scratch.
/// This structural check cannot establish pixel visibility. Compare rendered frames for that.
pub fn verify(vp: viewport.ViewportMetrics, instances: []const instance.Instance, clear_color: [4]f32, actions: *const a11y.ActionSurface) !void {
    const panes: [2]Rect = try vp.foldPanes() orelse @splat(vp.clampedRect());
    if (actions.count == 0 or actions.count > actions.items.len or actions.truncated or actions.dropped_count != 0)
        return error.InvalidActionSurface;
    if (actions.focused_action_id != 0 and actions.focusedItem() == null) return error.InvalidFocus;
    for (clear_color) |c| if (!(c >= 0 and c <= 1)) return error.InvalidColor;
    if (instances.len > std.math.maxInt(u32)) return error.InvalidInstance;
    const screen: Rect = .{ 0, 0, vp.width_dp, vp.height_dp };
    for (instances, 0..) |*inst, i| {
        if (!inst.isValid() or cpu.tryScaleInstanceForFb(inst, vp.scale_factor) == null) return error.InvalidInstance;
        const r = paintedBounds(inst, vp.scale_factor);
        if (shadowBounds(inst, vp.scale_factor)) |shadow| try checkBounds(screen, panes, shadow);
        // Corner rounding, inset strokes and rims stay within the background.
        if (i == 0 and inst.node_id == 0 and inst.kind == @backingInt(instance.Kind.rect) and
            inst.fill_rgba[3] == 1 and (!inst.gradientEnabled() or inst.border_rgba[3] == 1) and
            std.meta.eql(inst.rect, screen) and std.meta.eql(r, screen)) continue;
        try checkBounds(screen, panes, r);
    }

    var active = false;
    for (actions.slice(), 0..) |*item, i| {
        if (actions.findById(item.action_id) != item or item.label_len == 0 or item.label_len > item.label.len or
            !std.unicode.utf8ValidateSlice(item.labelSlice())) return error.InvalidAction;
        if (item.focused != (actions.focused_action_id == item.action_id)) return error.InvalidFocus;
        const r = item.rect;
        if (!(@min(r[2], r[3]) * vp.scale_factor >= 1) or
            (!contains(panes[0], r) and !contains(panes[1], r))) return error.UnsafeTarget;
        if (!item.enabled) continue;
        active = true;
        const p = item.centerLogical();
        if (item.capabilities_mask == 0 or !actions.isTopmostAtPoint(i, p[0], p[1])) return error.UnreachableControl;
        try checkTarget(vp.scale_factor, instances, item, clear_color);
    }
    if (!active) return error.NoEnabledActions;

    if (!verifier.verifyInstances(instances, vp.width_dp, vp.height_dp, clear_color, 4.5).ok())
        return error.UiVerificationFailed;
}

pub const Difference = struct {
    changed: usize,
    /// Physical [x, y, width, height], all zero when identical.
    bounds: [4]u32,
    action_id: u32,
};

fn actionAt(actions: *const a11y.ActionSurface, x: u32, y: u32, scale: f32) u32 {
    const px = (@as(f32, @floatFromInt(x)) + 0.5) / scale;
    const py = (@as(f32, @floatFromInt(y)) + 0.5) / scale;
    var items = std.mem.reverseIterator(actions.slice());
    while (items.nextPtr()) |item| if (item.containsPoint(px, py)) return item.action_id;
    return 0;
}

fn overlaps(a: []const u8, b: []const u8) bool {
    return @intFromPtr(a.ptr) < @intFromPtr(b.ptr) + b.len and @intFromPtr(b.ptr) < @intFromPtr(a.ptr) + a.len;
}

/// Compare packed RGBA8 in row order. Optional output must be separate from both inputs.
pub fn compare(actual: *const cpu.Framebuffer, expected: []const u8, actions: *const a11y.ActionSurface, diff_rgba: ?[]u8) !Difference {
    const w = actual.width;
    const h = actual.height;
    if (w == 0 or h == 0 or w > cpu.MAX_FB_DIM or h > cpu.MAX_FB_DIM) return error.InvalidDimensions;
    if (!(actual.scale_factor >= viewport.min_scale_factor and actual.scale_factor <= viewport.max_scale_factor))
        return error.InvalidScale;
    if (actions.count > actions.items.len) return error.InvalidActionSurface;
    const len = w * h * 4;
    if (actual.pixels.len != len or expected.len != len) return error.InvalidLength;
    if (diff_rgba) |out| {
        if (out.len != len) return error.InvalidLength;
        if (overlaps(out, actual.pixels) or overlaps(out, expected)) return error.AliasedOutput;
    }

    var result = Difference{ .changed = 0, .bounds = @splat(0), .action_id = 0 };
    var left = w;
    var top = h;
    var right: u32 = 0;
    var bottom: u32 = 0;
    var off: u32 = 0;
    while (off < len) : (off += 4) {
        const pixel = actual.pixels[off..][0..4];
        const changed = !std.mem.eql(u8, pixel, expected[off..][0..4]);
        if (diff_rgba) |out| {
            const gray: u8 = @intCast((@as(u16, pixel[0]) + 2 * @as(u16, pixel[1]) + pixel[2]) / 12);
            out[off..][0..4].* = if (changed) .{ 255, 48, 0, 255 } else .{ gray, gray, gray, 255 };
        }
        if (!changed) continue;
        const x = off / 4 % w;
        const y = off / 4 / w;
        result.changed += 1;
        left = @min(left, x);
        top = @min(top, y);
        right = @max(right, x + 1);
        bottom = @max(bottom, y + 1);
        if (result.action_id == 0) result.action_id = actionAt(actions, x, y, actual.scale_factor);
    }
    if (result.changed != 0) result.bounds = .{ left, top, right - left, bottom - top };
    return result;
}

test "fixed controls fit a sparse desktop but collide with a narrow window, insets and a hinge" {
    const t = @import("theme.zig").LIGHT;
    var buf: [32]instance.Instance = undefined;
    var ui = kit.HeadlessDrawBuilder.init(&buf, &t);
    try ui.atlas.setScaleFactor(2);
    try ui.button(60, 40, 100, 36, "Alerts", 14, t.accent, t.border, t.surface, 6, 73);
    try ui.rectId(180, 40, 120, 36, t.surface, t.border, 1, 6, 9);
    try ui.textBox(190, 50, 100, 20, "Hi", 14, t.text_primary, .clip, 0);
    const Item = a11y.ActionItem;
    var toggle = Item.initWithCaps(73, "Alerts", Item.DEFAULT_UI_TOGGLE_CAPS, true, .{ 60, 40, 100, 36 });
    toggle.checked = true;
    var actions = a11y.ActionSurface.init(1);
    actions.publish(&.{ toggle, Item.initWithCaps(9, "Message", Item.DEFAULT_UI_INPUT_CAPS, true, .{ 180, 40, 120, 36 }) });
    try actions.focusById(9);
    const vp = try viewport.ViewportMetrics.desktop(1920.5, 1080, 2);
    try verify(vp, ui.slice(), t.bg, &actions);
    var small = try viewport.ViewportMetrics.desktop(299, 160, 2);
    try testing.expectError(error.OutOfBounds, verify(small, ui.slice(), t.bg, &actions));
    small.width_dp = 360;
    small.keyboard_inset = 85;
    try testing.expectError(error.UnsafeContent, verify(small, ui.slice(), t.bg, &actions));
    small.keyboard_inset = 0;
    small.safe_area.top = 41;
    try testing.expectError(error.UnsafeContent, verify(small, ui.slice(), t.bg, &actions));
    small.safe_area.top = 0;
    small.fold_posture = .book;
    small.hinge_rect = .{ 166, 0, 8, 160 };
    try verify(small, ui.slice(), t.bg, &actions);
    small.hinge_rect[0] = 250;
    try testing.expectError(error.UnsafeContent, verify(small, ui.slice(), t.bg, &actions));

    actions.items[0].rect[2] -= 1;
    try testing.expectError(error.HitBoundsMismatch, verify(vp, ui.slice(), t.bg, &actions));
    actions.items[0].rect = toggle.rect;
    buf[0].node_id = 11;
    try testing.expectError(error.WrongHit, verify(vp, ui.slice(), t.bg, &actions));
    buf[0].node_id = 73;
    buf[1].fill_rgba = t.accent;
    try testing.expectError(error.UiVerificationFailed, verify(vp, ui.slice(), t.bg, &actions));
    buf[1].fill_rgba = t.surface;
    try ui.rect(90, 45, 40, 24, t.bg, t.border, 0, 0);
    try testing.expectError(error.MissingHit, verify(vp, ui.slice(), t.bg, &actions));
}

test "invalid surfaces and invisible controls fail closed" {
    var actions = a11y.ActionSurface.init(1);
    const vp = try viewport.ViewportMetrics.desktop(100, 100, 1);
    const clear = [4]f32{ 0, 0, 0, 1 };
    var draw = [_]instance.Instance{.{ .node_id = 7, .rect = .{ 10, 10, 70, 50 } }};
    try testing.expectError(error.InvalidActionSurface, verify(vp, &draw, clear, &actions));
    actions.publish(&.{a11y.ActionItem.init(7, "Open", true, draw[0].rect)});
    try testing.expectError(error.InvisibleControl, verify(vp, &draw, clear, &actions));
    draw[0].fill_rgba = @splat(1);
    try verify(vp, &draw, clear, &actions);
    draw[0].flags = instance.Instance.FLAG_CLIP_ENABLED;
    draw[0].clip_rect = .{ 11, 10, 69, 50 };
    try testing.expectError(error.HitBoundsMismatch, verify(vp, &draw, clear, &actions));
    actions.truncated = true;
    try testing.expectError(error.InvalidActionSurface, verify(vp, &draw, clear, &actions));
    actions.truncated = false;
    draw[0].kind = 999;
    try testing.expectError(error.InvalidInstance, verify(vp, &draw, clear, &actions));
}

test "physical differences map pixel centers to the first changed logical control at 2x" {
    var pixels: [12 * 8 * 4]u8 = @splat(180);
    var expected = pixels;
    var out: [pixels.len]u8 = undefined;
    const fb = cpu.Framebuffer.initScaled(12, 8, 2, &pixels);
    var actions = a11y.ActionSurface.init(1);
    actions.publish(&.{ a11y.ActionItem.init(6, "A", true, .{ 3.1, 2.1, 1, 1 }), a11y.ActionItem.init(8, "B", true, .{ 5, 3, 1, 1 }) });
    const same = try compare(&fb, &expected, &actions, &out);
    try testing.expectEqual(Difference{ .changed = 0, .bounds = @splat(0), .action_id = 0 }, same);
    try testing.expectEqualSlices(u8, &.{ 60, 60, 60, 255 }, out[0..4]);
    expected[(12 + 2) * 4 + 3] += 1;
    try testing.expectEqual(Difference{ .changed = 1, .bounds = .{ 2, 1, 1, 1 }, .action_id = 0 }, try compare(&fb, &expected, &actions, null));
    expected[(4 * 12 + 6) * 4] = 0;
    expected[expected.len - 1] = 255;
    const diff = try compare(&fb, &expected, &actions, &out);
    try testing.expectEqual(Difference{ .changed = 3, .bounds = .{ 2, 1, 10, 7 }, .action_id = 6 }, diff);
    try testing.expectEqualSlices(u8, &.{ 255, 48, 0, 255 }, out[out.len - 4 ..]);
}

test "comparison validates sizes, scale and output separation before writing" {
    const actions = a11y.ActionSurface.init(1);
    var bytes: [5]u8 = @splat(7);
    var out: [4]u8 = @splat(42);
    var fb = cpu.Framebuffer.init(1, 1, &bytes);
    try testing.expectError(error.AliasedOutput, compare(&fb, fb.pixels, &actions, bytes[1..]));
    try testing.expectError(error.InvalidLength, compare(&fb, &bytes, &actions, &out));
    try testing.expectError(error.InvalidLength, compare(&fb, fb.pixels, &actions, out[1..]));
    fb.pixels = bytes[0..3];
    try testing.expectError(error.InvalidLength, compare(&fb, bytes[0..4], &actions, &out));
    fb.pixels = bytes[0..4];
    for ([_]f32{ 0, 4.1, std.math.nan(f32) }) |scale| {
        fb.scale_factor = scale;
        try testing.expectError(error.InvalidScale, compare(&fb, fb.pixels, &actions, &out));
    }
    fb = .{ .width = std.math.maxInt(u32), .height = 1, .pixels = bytes[0..4] };
    try testing.expectError(error.InvalidDimensions, compare(&fb, fb.pixels, &actions, &out));
    try testing.expectEqual([4]u8{ 42, 42, 42, 42 }, out);
}

test "a matching border or child cannot make a hidden button visible, a gradient can" {
    const black = [4]f32{ 0, 0, 0, 1 };
    const vp = try viewport.ViewportMetrics.desktop(100, 100, 1);
    var live = a11y.ActionSurface.init(1);
    var scene = [_]instance.Instance{
        .{ .node_id = 7, .rect = .{ 10, 10, 70, 50 }, .fill_rgba = black, .border_rgba = black, .border_width = 2 },
        .{ .rect = .{ 13, 14, 8, 8 }, .fill_rgba = black },
    };
    live.publish(&.{a11y.ActionItem.init(7, "Open", true, scene[0].rect)});
    try testing.expectError(error.InvisibleControl, verify(vp, scene[0..1], black, &live));
    scene[0].border_width = 0;
    try testing.expectError(error.InvisibleControl, verify(vp, &scene, black, &live));
    scene[0].flags = instance.Instance.FLAG_GRADIENT;
    scene[0].border_rgba = @splat(1);
    try verify(vp, scene[0..1], black, &live);
}

test "a hairline across a book hinge is still visible" {
    var live = a11y.ActionSurface.init(1);
    const scene = [_]instance.Instance{
        .{ .node_id = 7, .rect = .{ 5, 10, 30, 50 }, .fill_rgba = @splat(1) },
        .{ .kind = @backingInt(instance.Kind.segment), .rect = .{ 12, 85, 88, 85 }, .fill_rgba = @splat(1) },
    };
    live.publish(&.{a11y.ActionItem.init(7, "Open", true, scene[0].rect)});
    const vp: viewport.ViewportMetrics = .{ .width_dp = 100, .height_dp = 100, .fold_posture = .book, .hinge_rect = .{ 45, 0, 10, 100 } };
    try testing.expectError(error.UnsafeContent, verify(vp, &scene, .{ 0, 0, 0, 1 }, &live));
}

test "shadow and glow bounds respect the fold, clipping and enabled effects" {
    const vp: viewport.ViewportMetrics = .{ .width_dp = 100, .height_dp = 100, .fold_posture = .book, .hinge_rect = .{ 45, 0, 10, 100 } };
    const clear = [4]f32{ 0, 0, 0, 1 };
    var live = a11y.ActionSurface.init(1);
    var scene = [_]instance.Instance{
        .{ .node_id = 7, .rect = .{ 5, 10, 30, 30 }, .fill_rgba = @splat(1) },
        undefined,
    };
    live.publish(&.{a11y.ActionItem.init(7, "Open", true, scene[0].rect)});
    const effect = &scene[1];
    for ([_]instance.Instance{
        .{ .rect = .{ 20, 60, 20, 10 }, .shadow_blur = 3, .shadow_offset_x = 5 },
        .{ .kind = @backingInt(instance.Kind.segment), .rect = .{ 20, 60, 42, 60 }, .shadow_blur = 4 },
        .{ .kind = @backingInt(instance.Kind.arc), .rect = .{ 30, 60, 12, 2 }, .radii = .{ 0, 6, 4, 0 } },
    }) |base| {
        effect.* = base;
        effect.fill_rgba = @splat(1);
        try verify(vp, &scene, clear, &live);
        effect.shadow_rgba = @splat(1);
        try testing.expectError(error.UnsafeContent, verify(vp, &scene, clear, &live));
        effect.flags = instance.Instance.FLAG_CLIP_ENABLED;
        effect.clip_rect = .{ 0, 0, 45, 100 };
        try verify(vp, &scene, clear, &live);
        effect.clip_rect = vp.hinge_rect;
        try testing.expectError(error.UnsafeContent, verify(vp, &scene, clear, &live));
    }
    effect.* = .{ .rect = .{ 20, 60, 20, 10 }, .shadow_blur = 3, .shadow_offset_y = 30, .shadow_rgba = @splat(1) };
    try testing.expectError(error.OutOfBounds, verify(vp, &scene, clear, &live));
    effect.flags = instance.Instance.FLAG_SPECULAR_RIM | instance.Instance.FLAG_GRADIENT;
    effect.shadow_offset_x = 5;
    try verify(vp, &scene, clear, &live);
}

test "only the background can span insets and off-center labels must survive overlays" {
    const vp: viewport.ViewportMetrics = .{ .width_dp = 100, .height_dp = 100, .safe_area = .{ .top = 5 } };
    const black = [4]f32{ 0, 0, 0, 1 };
    var live = a11y.ActionSurface.init(1);
    var scene = [_]instance.Instance{
        .{ .rect = .{ 0, 0, 100, 100 }, .fill_rgba = black },
        .{ .node_id = 7, .rect = .{ 10, 10, 70, 50 }, .fill_rgba = @splat(1) },
        .{ .kind = @backingInt(instance.Kind.glyph), .rect = .{ 15, 20, 10, 12 }, .radii = .{ 0, 0, 10, 12 }, .fill_rgba = black },
        .{ .rect = .{ 0, 0, 100, 100 }, .fill_rgba = .{ 0, 0, 0, 0.5 } },
    };
    live.publish(&.{a11y.ActionItem.init(7, "A", true, scene[1].rect)});
    try verify(vp, scene[0..3], black, &live);
    try testing.expectError(error.UnsafeContent, verify(vp, &scene, black, &live));
    scene[3] = .{ .rect = scene[2].rect, .fill_rgba = @splat(1) };
    try testing.expectError(error.UiVerificationFailed, verify(vp, &scene, black, &live));
    scene[3].flags = instance.Instance.FLAG_CLIP_ENABLED;
    scene[3].clip_rect = .{ 25, 20, 10, 12 };
    try verify(vp, &scene, black, &live);
}

test "shard strokes are clipped after expansion and background shadows are checked independently" {
    const vp: viewport.ViewportMetrics = .{ .width_dp = 100, .height_dp = 100, .scale_factor = 2, .fold_posture = .book, .hinge_rect = .{ 45, 0, 10, 100 } };
    const black = [4]f32{ 0, 0, 0, 1 };
    var live = a11y.ActionSurface.init(1);
    var scene = [_]instance.Instance{
        .{ .rect = .{ 0, 0, 100, 100 }, .fill_rgba = black, .shadow_rgba = black },
        .{ .node_id = 7, .rect = .{ 5, 10, 30, 30 }, .fill_rgba = @splat(1) },
        .{ .kind = @backingInt(instance.Kind.shard), .rect = .{ 10, 60, 44, 60 }, .radii = .{ 44, 85, 0, 0 }, .fill_rgba = @splat(1), .border_width = 4 },
    };
    live.publish(&.{a11y.ActionItem.init(7, "Open", true, scene[1].rect)});
    try verify(vp, &scene, black, &live);
    scene[2].border_rgba = @splat(1);
    try testing.expectError(error.UnsafeContent, verify(vp, &scene, black, &live));
    scene[2].flags = instance.Instance.FLAG_CLIP_ENABLED;
    scene[2].clip_rect = .{ 0, 0, 45, 100 };
    try verify(vp, &scene, black, &live);
    scene[2].clip_rect = vp.hinge_rect;
    try testing.expectError(error.UnsafeContent, verify(vp, &scene, black, &live));
    scene[0].shadow_blur = 5;
    try testing.expectError(error.OutOfBounds, verify(vp, scene[0..2], black, &live));
    scene[0].flags = instance.Instance.FLAG_CLIP_ENABLED;
    scene[0].clip_rect = scene[0].rect;
    try testing.expectError(error.UnsafeContent, verify(vp, scene[0..2], black, &live));
    scene[0].shadow_blur = -1;
    try testing.expectError(error.InvalidInstance, verify(vp, scene[0..2], black, &live));
}

test "a modal may cover body text but its enabled action label must survive clipped and stacked fills" {
    const vp = try viewport.ViewportMetrics.desktop(100, 100, 1);
    const black = [4]f32{ 0, 0, 0, 1 };
    var live = a11y.ActionSurface.init(1);
    var scene = [_]instance.Instance{
        .{ .kind = @backingInt(instance.Kind.glyph), .rect = .{ 15, 20, 10, 12 }, .radii = .{ 0, 0, 10, 12 }, .fill_rgba = @splat(1) },
        .{ .rect = .{ 5, 5, 90, 90 }, .fill_rgba = black },
        .{ .node_id = 7, .rect = .{ 10, 10, 70, 50 }, .fill_rgba = @splat(1) },
        .{ .kind = @backingInt(instance.Kind.glyph), .rect = .{ 15, 20, 10, 12 }, .radii = .{ 0, 0, 10, 12 }, .fill_rgba = black },
        .{ .rect = .{ 15, 20, 10, 12 }, .fill_rgba = .{ 1, 1, 1, 0.98 } },
        undefined,
    };
    live.publish(&.{a11y.ActionItem.init(7, "A", true, scene[2].rect)});
    try verify(vp, scene[0..4], black, &live);
    try testing.expectError(error.UiVerificationFailed, verify(vp, scene[0..5], black, &live));
    scene[4].fill_rgba[3] = 0.9;
    scene[5] = scene[4];
    try verify(vp, scene[0..5], black, &live);
    try testing.expectError(error.UiVerificationFailed, verify(vp, &scene, black, &live));
    scene[4].fill_rgba[3] = 1;
    scene[4].flags = instance.Instance.FLAG_CLIP_ENABLED;
    scene[4].clip_rect = .{ 15, 20, 5, 12 };
    scene[5] = scene[4];
    scene[5].clip_rect[0] = 20.25;
    try testing.expectError(error.UiVerificationFailed, verify(vp, &scene, black, &live));
    try verify(try viewport.ViewportMetrics.desktop(100, 100, 4), &scene, black, &live);
    scene[5].clip_rect[0] = 20;
    try testing.expectError(error.UiVerificationFailed, verify(vp, &scene, black, &live));
}

test "an anonymous cover cannot replace the only visible icon or target ink" {
    const vp = try viewport.ViewportMetrics.desktop(100, 100, 1);
    const black = [4]f32{ 0, 0, 0, 1 };
    var live = a11y.ActionSurface.init(1);
    var scene = [_]instance.Instance{
        .{ .node_id = 7, .rect = .{ 10, 10, 70, 50 } },
        .{ .rect = .{ 15, 20, 10, 12 }, .fill_rgba = @splat(1) },
        .{ .rect = .{ 15, 20, 10, 12 }, .fill_rgba = black },
    };
    live.publish(&.{a11y.ActionItem.init(7, "Open", true, scene[0].rect)});
    try verify(vp, scene[0..2], black, &live);
    try testing.expectError(error.InvisibleControl, verify(vp, &scene, black, &live));
    scene[2].rect[3] = 11;
    try verify(vp, &scene, black, &live);
    scene[1].node_id = 7;
    scene[2].rect[3] = 12;
    scene[2].fill_rgba[3] = 0.98;
    try testing.expectError(error.InvisibleControl, verify(vp, &scene, black, &live));
    scene[0].fill_rgba = @splat(1);
    scene[1].fill_rgba = black;
    try verify(vp, &scene, black, &live);
    scene[2].rect = scene[0].rect;
    try testing.expectError(error.InvisibleControl, verify(vp, &scene, black, &live));
}

test "separate covered icons do not turn their anonymous tiles into control ink" {
    const vp = try viewport.ViewportMetrics.desktop(100, 100, 1);
    const black = [4]f32{ 0, 0, 0, 1 };
    var live = a11y.ActionSurface.init(1);
    var scene = [_]instance.Instance{
        .{ .node_id = 7, .rect = .{ 10, 10, 70, 50 } },
        .{ .rect = .{ 15, 20, 10, 12 }, .fill_rgba = @splat(1) },
        .{ .node_id = 7, .rect = .{ 60, 20, 10, 12 }, .fill_rgba = @splat(1) },
        .{ .rect = .{ 15, 20, 5, 12 }, .fill_rgba = black },
        .{ .rect = .{ 20, 20, 5, 12 }, .fill_rgba = black },
        .{ .rect = .{ 60, 20, 10, 12 }, .fill_rgba = black },
    };
    live.publish(&.{a11y.ActionItem.init(7, "Open", true, scene[0].rect)});
    try verify(vp, scene[0..5], black, &live);
    try testing.expectError(error.InvisibleControl, verify(vp, &scene, black, &live));
    scene[3].rect[2] = 4;
    try verify(vp, &scene, black, &live);
}

test "enabled labels reject empty clips and opaque image covers but allow visible ink" {
    const vp = try viewport.ViewportMetrics.desktop(100, 100, 1);
    const black = [4]f32{ 0, 0, 0, 1 };
    var live = a11y.ActionSurface.init(1);
    var scene = [_]instance.Instance{
        .{ .node_id = 7, .rect = .{ 10, 10, 70, 50 }, .fill_rgba = @splat(1) },
        .{ .kind = @backingInt(instance.Kind.glyph), .rect = .{ 15, 20, 10, 12 }, .radii = .{ 0, 0, 10, 12 }, .fill_rgba = black, .flags = instance.Instance.FLAG_CLIP_ENABLED, .clip_rect = .{ 25, 20, 10, 12 } },
        .{ .kind = @backingInt(instance.Kind.image), .rect = .{ 15, 20, 10, 12 }, .radii = .{ 60, 80, 70, 92 }, .fill_rgba = @splat(1) },
    };
    live.publish(&.{a11y.ActionItem.init(7, "A", true, scene[0].rect)});
    try testing.expectError(error.UiVerificationFailed, verify(vp, scene[0..2], black, &live));
    scene[1].clip_rect = scene[1].rect;
    try testing.expectError(error.UiVerificationFailed, verify(vp, &scene, black, &live));
    scene[2].fill_rgba[3] = 0.5;
    try verify(vp, &scene, black, &live);
    scene[2].fill_rgba[3] = 1;
    scene[2].flags = instance.Instance.FLAG_CLIP_ENABLED;
    scene[2].clip_rect = .{ 15, 20, 5, 12 };
    try verify(vp, &scene, black, &live);
}

test "opaque decorative backgrounds may span both folds and insets" {
    const black = [4]f32{ 0, 0, 0, 1 };
    var live = a11y.ActionSurface.init(1);
    var scene = [_]instance.Instance{
        .{ .rect = .{ 0, 0, 100, 100 }, .fill_rgba = black, .border_rgba = .{ 0.1, 0.2, 0.3, 1 }, .radii = @splat(8), .border_width = 2 },
        .{ .node_id = 7, .rect = .{ 5, 10, 30, 30 }, .fill_rgba = @splat(1) },
    };
    live.publish(&.{a11y.ActionItem.init(7, "Open", true, scene[1].rect)});
    for ([_]viewport.ViewportMetrics{
        .{ .width_dp = 100, .height_dp = 100, .safe_area = .{ .top = 5 } },
        .{ .width_dp = 100, .height_dp = 100, .fold_posture = .book, .hinge_rect = .{ 45, 0, 10, 100 } },
    }) |vp| {
        const bg = &scene[0];
        bg.flags = instance.Instance.FLAG_SPECULAR_RIM;
        try verify(vp, &scene, black, &live);
        bg.flags |= instance.Instance.FLAG_GRADIENT;
        try verify(vp, &scene, black, &live);
        bg.border_rgba[3] = 0.99;
        try testing.expectError(error.UnsafeContent, verify(vp, &scene, black, &live));
        bg.border_rgba[3] = 1;
        bg.fill_rgba[3] = 0.99;
        try testing.expectError(error.UnsafeContent, verify(vp, &scene, black, &live));
        bg.fill_rgba[3] = 1;
        bg.node_id = 9;
        try testing.expectError(error.UnsafeContent, verify(vp, &scene, black, &live));
        bg.node_id = 0;
    }
}

test "fractional clips agree with CPU samples on either inclusive edge" {
    const black = [4]f32{ 0, 0, 0, 1 };
    const vp = try viewport.ViewportMetrics.desktop(100, 100, 1.5);
    var live = a11y.ActionSurface.init(1);
    var scene = [_]instance.Instance{
        .{ .node_id = 7, .rect = .{ 10, 10, 70, 50 }, .fill_rgba = @splat(1) },
        .{ .kind = @backingInt(instance.Kind.glyph), .rect = .{ 15, 20, 10, 12 }, .radii = .{ 0, 0, 10, 12 }, .fill_rgba = black },
        .{ .rect = .{ 10, 15, 20, 20 }, .fill_rgba = @splat(1), .flags = instance.Instance.FLAG_CLIP_ENABLED, .clip_rect = .{ 12, 15, 8.333333, 20 } },
        undefined,
    };
    live.publish(&.{a11y.ActionItem.init(7, "A", true, scene[0].rect)});
    scene[3] = scene[2];
    var pixels: [150 * 150 * 4]u8 = undefined;
    var fb = cpu.Framebuffer.initScaled(150, 150, vp.scale_factor, &pixels);
    // 12 * 1.5 + 8.333333 * 1.5 rounds to 30.5. Scaling the sum loses this pixel.
    for ([_]f32{ 8.333333, 8.3, 8.3 }, [_]f32{ 20.5, 20.5, 20.333334 }, [_]bool{ true, false, true }) |width, start, blocked| {
        scene[2].clip_rect[2] = width;
        scene[3].clip_rect[0] = start;
        cpu.rasterize(&fb, scene[2..], black);
        try testing.expectEqual(blocked, pixels[(36 * 150 + 30) * 4] == 255);
        if (blocked) {
            try testing.expectError(error.UiVerificationFailed, verify(vp, &scene, black, &live));
        } else try verify(vp, &scene, black, &live);
    }
    scene[1].flags = instance.Instance.FLAG_CLIP_ENABLED;
    scene[1].clip_rect = .{ 20, 20, 0.25, 12 };
    try testing.expectError(error.UiVerificationFailed, verify(vp, scene[0..2], black, &live));
    try verify(try viewport.ViewportMetrics.desktop(100, 100, 4), scene[0..2], black, &live);
}

test "deep translucent stacks and untinted backdrop replacement over a label" {
    const black = [4]f32{ 0, 0, 0, 1 };
    const vp = try viewport.ViewportMetrics.desktop(100, 100, 1);
    var live = a11y.ActionSurface.init(1);
    var scene: [68]instance.Instance = undefined;
    scene[0] = .{ .node_id = 7, .rect = .{ 10, 10, 70, 50 }, .fill_rgba = @splat(1) };
    scene[1] = .{ .kind = @backingInt(instance.Kind.glyph), .rect = .{ 15, 20, 10, 12 }, .radii = .{ 0, 0, 10, 12 }, .fill_rgba = black };
    live.publish(&.{a11y.ActionItem.init(7, "A", true, scene[0].rect)});
    @memset(scene[2..], .{ .rect = scene[1].rect, .fill_rgba = .{ 1, 1, 1, 0.058 } });
    try verify(vp, scene[0..67], black, &live);
    try testing.expectError(error.UiVerificationFailed, verify(vp, &scene, black, &live));
    scene[2] = .{ .kind = @backingInt(instance.Kind.backdrop_blur), .rect = scene[1].rect, .shadow_blur = 4 };
    try testing.expectError(error.UiVerificationFailed, verify(vp, scene[0..3], black, &live));
    scene[2].flags = instance.Instance.FLAG_CLIP_ENABLED;
    scene[2].clip_rect = .{ 15, 20, 5, 12 };
    try verify(vp, scene[0..3], black, &live);
}

test "65 hidden icons cannot prove visibility or exclude a separate visible icon" {
    const black = [4]f32{ 0, 0, 0, 1 };
    const vp = try viewport.ViewportMetrics.desktop(200, 100, 1);
    var live = a11y.ActionSurface.init(1);
    var scene: [132]instance.Instance = undefined;
    scene[0] = .{ .node_id = 7, .rect = .{ 10, 10, 180, 60 } };
    live.publish(&.{a11y.ActionItem.init(7, "Open", true, scene[0].rect)});
    for (0..65) |i| {
        const r = Rect{ @floatFromInt(12 + i * 2), 15, 1, 5 };
        scene[1 + i] = .{ .rect = r, .fill_rgba = @splat(1) };
        scene[66 + i] = .{ .rect = r, .fill_rgba = black };
    }
    try testing.expectError(error.InvisibleControl, verify(vp, scene[0..131], black, &live));
    scene[131] = .{ .rect = .{ 170, 15, 10, 10 }, .fill_rgba = @splat(1) };
    try verify(vp, &scene, black, &live);
}

test "empty and reversed image UVs neither cover labels nor provide control ink" {
    const black = [4]f32{ 0, 0, 0, 1 };
    const vp = try viewport.ViewportMetrics.desktop(100, 100, 1);
    var live = a11y.ActionSurface.init(1);
    var scene = [_]instance.Instance{
        .{ .node_id = 7, .rect = .{ 10, 10, 70, 50 }, .fill_rgba = @splat(1) },
        .{ .kind = @backingInt(instance.Kind.glyph), .rect = .{ 15, 20, 10, 12 }, .radii = .{ 0, 0, 10, 12 }, .fill_rgba = black },
        .{ .kind = @backingInt(instance.Kind.image), .rect = .{ 15, 20, 10, 12 }, .fill_rgba = @splat(1) },
    };
    live.publish(&.{a11y.ActionItem.init(7, "A", true, scene[0].rect)});
    var data: [32 * 40 * 4]u8 = undefined;
    var fb = cpu.Framebuffer.init(32, 40, &data);
    const target = instance.Instance{ .node_id = 7, .rect = scene[0].rect };
    for ([_]Rect{ .{ 2, 2, 2, 8 }, .{ 2, 2, 1, 8 }, .{ 2, 2, 8, 2 }, .{ 2, 2, 8, 1 } }) |uv| {
        scene[2].radii = uv;
        cpu.rasterize(&fb, scene[2..], black);
        try testing.expectEqual(0, data[(25 * 32 + 20) * 4]);
        try verify(vp, &scene, black, &live);
        try testing.expectError(error.InvisibleControl, verify(vp, &.{ target, scene[2] }, black, &live));
    }
    scene[2].radii = .{ 2, 2, 8, 8 };
    try verify(vp, &.{ target, scene[2] }, black, &live);
    try testing.expectError(error.UiVerificationFailed, verify(vp, &scene, black, &live));
}

test "antialiased edges leave label ink visible while aligned fills cover it" {
    const black = [4]f32{ 0, 0, 0, 1 };
    const vp = try viewport.ViewportMetrics.desktop(100, 100, 1);
    var live = a11y.ActionSurface.init(1);
    var scene = [_]instance.Instance{
        .{ .node_id = 7, .rect = .{ 10, 10, 70, 50 }, .fill_rgba = @splat(1) },
        .{ .kind = @backingInt(instance.Kind.glyph), .rect = .{ 15, 20, 10, 12 }, .radii = .{ 0, 0, 10, 12 }, .fill_rgba = black },
        undefined,
    };
    live.publish(&.{a11y.ActionItem.init(7, "A", true, scene[0].rect)});
    var data: [32 * 40 * 4]u8 = undefined;
    var scratch: [data.len]u8 = undefined;
    var fb = cpu.Framebuffer.init(32, 40, &data);
    for ([_]instance.Kind{ .rect, .image, .backdrop_blur }) |kind| {
        scene[2] = .{ .kind = @backingInt(kind), .rect = .{ 15.5, 20, 9, 12 }, .fill_rgba = @splat(1) };
        if (kind == .image) scene[2].radii = .{ 0, 0, 10, 12 };
        cpu.rasterizeWithAtlas(&fb, scene[2..], black, null, &scratch);
        for ([_]usize{ 15, 24 }) |x| {
            const edge = data[(25 * 32 + x) * 4];
            // Backdrop blur adds a sheen after applying the tint.
            if (kind == .backdrop_blur) try testing.expect(edge > 0 and edge < 255) else try testing.expectEqual(128, edge);
        }
        try testing.expectEqual(255, data[(25 * 32 + 20) * 4]);
        try verify(vp, &scene, black, &live);
        scene[2].rect = scene[1].rect;
        cpu.rasterizeWithAtlas(&fb, scene[2..], black, null, &scratch);
        try testing.expectEqual(255, data[(25 * 32 + 15) * 4]);
        try testing.expectError(error.UiVerificationFailed, verify(vp, &scene, black, &live));
    }
}

test "empty or reversed glyph UVs cannot provide control ink or a visible label" {
    const atlas = try testing.allocator.create(@import("atlas.zig").GlyphAtlas);
    defer testing.allocator.destroy(atlas);
    atlas.initInPlace();
    const black = [4]f32{ 0, 0, 0, 1 };
    const vp = try viewport.ViewportMetrics.desktop(64, 48, 1);
    var live = a11y.ActionSurface.init(1);
    var scene = [_]instance.Instance{
        .{ .node_id = 7, .rect = .{ 4, 4, 56, 40 } },
        undefined,
    };
    live.publish(&.{a11y.ActionItem.init(7, "A", true, scene[0].rect)});
    var count: u32 = 0;
    try atlas.emitText(scene[1..], &count, "A", 16, 12, 16, @splat(1), null);
    try testing.expectEqual(1, count);
    const uv = scene[1].radii;
    var pixels: [64 * 48 * 4]u8 = undefined;
    var fb = cpu.Framebuffer.init(64, 48, &pixels);
    fb.clear(black);
    const blank = pixels;
    cpu.rasterizeWithAtlas(&fb, scene[1..], black, atlas, null);
    try testing.expect(!std.mem.eql(u8, &blank, &pixels));

    // Check both a glyph-only control and a button with its own visible fill.
    for ([_][4]f32{ @splat(0), .{ 0, 0, 0.5, 1 } }) |fill| {
        scene[0].fill_rgba = fill;
        scene[1].radii = uv;
        try verify(vp, &scene, black, &live);
        for (0..2) |axis| {
            for ([_]f32{ 0, -1 }) |span| {
                scene[1].radii = uv;
                scene[1].radii[axis + 2] = uv[axis] + span;
                cpu.rasterizeWithAtlas(&fb, scene[1..], black, atlas, null);
                try testing.expectEqualSlices(u8, &blank, &pixels);
                try testing.expectError(error.UiVerificationFailed, verify(vp, &scene, black, &live));
            }
        }
    }
}
