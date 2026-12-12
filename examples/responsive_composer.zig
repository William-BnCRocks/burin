const std = @import("std");
const burin = @import("burin");

pub const Policy = enum { inline_only, stacked_only, prefer_inline };
pub const Variant = enum { inline_row, stacked };
pub const Inputs = struct {
    viewport: burin.ViewportMetrics,
    policy: Policy = .prefer_inline,
    long_label: bool = false,
    split: bool = false,
};
pub const Result = struct {
    variant: Variant,
    instances: []const burin.instance.Instance,
    clear_color: [4]f32,
};
pub const Scratch = struct {
    instances: [48]burin.instance.Instance,
    actions: Surface,
};

const Surface = burin.a11y.ActionSurface;
const Action = burin.a11y.ActionItem;
const Rect = [4]f32;
const Style = burin.atlas.TextStyle;
const theme = burin.theme.LIGHT;
const title = "Message";
const notify = "Notify me";
const preview = "Burin UI";
const track_width = 36;
const gap = 12;

const Composer = struct {
    pane: Rect,
    mobile: burin.mobile.MobileState,
    heading: Style,
    body: Style,
    send: []const u8,

    fn init(input: Inputs) !Composer {
        const vp = input.viewport;
        const panes = try vp.foldPanes();
        if (@floor(vp.width_dp) != vp.width_dp or @floor(vp.height_dp) != vp.height_dp)
            return error.InvalidViewport;
        var pane = if (panes) |p| p[0] else vp.clampedRect();
        if (input.split) pane[2] = @min(pane[2], 320);
        const left = @ceil(pane[0]) + gap;
        const top = @ceil(pane[1]) + gap;
        const right = @floor(pane[0] + pane[2]) - gap;
        const bottom = @floor(pane[1] + pane[3]) - gap;
        return .{
            .pane = .{ left, top, right - left, bottom - top },
            .mobile = .{
                .width = @intFromFloat(vp.width_dp),
                .height = @intFromFloat(vp.height_dp),
                .scale_factor = vp.scale_factor,
                .safe_area = vp.safe_area,
                .keyboard_visible = vp.keyboard_inset > 0,
                .keyboard_inset_bottom = vp.keyboard_inset,
            },
            .heading = .{ .px_height = try vp.scaleFontPx(22), .weight = .bold, .color = theme.text_primary },
            .body = .{ .px_height = try vp.scaleFontPx(16), .color = theme.text_primary },
            .send = if (input.long_label) "Send now" else "Send",
        };
    }

    fn layout(self: *const Composer, metrics: *const burin.atlas.MetricGlyphAtlas, variant: Variant) Layout {
        const pad = 16;
        const row = @max(48, self.body.lineHeightPx() + 18);
        const head = self.heading.lineHeightPx();
        const stacked = variant == .stacked;
        const toggle = @ceil(metrics.measureTextStyled(notify, self.body)) + track_width + 3 * gap;
        const field = @ceil(metrics.measureTextStyled(preview, self.body)) + 28;
        const send = @ceil(metrics.measureTextStyled(self.send, self.body)) + 40;
        const minimum = if (stacked) @max(toggle, field, send) else toggle + field + send + 2 * gap;
        const w = @max(minimum, @min(720, self.pane[2]) - 2 * pad);
        const h = head + gap + row + if (stacked) 2 * (gap + row) else 0;
        const x = @round(self.pane[0] + (self.pane[2] - w) / 2);
        const y = @round(self.pane[1] + (self.pane[3] - h) / 2);
        const top = y + head + gap;
        return .{
            .panel = .{ x - pad, y - pad, w + 2 * pad, h + 2 * pad },
            .heading = .{ x, y, w, head },
            .toggle = .{ x, top, if (stacked) w else toggle, row },
            .field = if (stacked)
                .{ x, top + row + gap, w, row }
            else
                .{ x + toggle + gap, top, w - toggle - send - 2 * gap, row },
            .send = if (stacked)
                .{ x, top + 2 * (row + gap), w, row }
            else
                .{ x + w - send, top, send, row },
        };
    }
};

const Layout = struct {
    panel: Rect,
    heading: Rect,
    toggle: Rect,
    field: Rect,
    send: Rect,

    fn stage(self: Layout, actions: *Surface, send: []const u8) void {
        // Publishing a trial would allocate node incarnations even on rejection.
        actions.count = 3;
        actions.items[0] = Action.initWithCaps(201, notify, Action.DEFAULT_UI_TOGGLE_CAPS, true, self.toggle);
        actions.items[0].checked = true;
        actions.items[1] = Action.initWithCaps(202, title, Action.DEFAULT_UI_INPUT_CAPS, true, self.field);
        actions.items[2] = Action.init(203, send, true, self.send);
        actions.focusById(202) catch unreachable;
    }
};

fn contains(outer: Rect, inner: Rect) bool {
    return inner[0] >= outer[0] and inner[1] >= outer[1] and
        inner[0] + inner[2] <= outer[0] + outer[2] and inner[1] + inner[3] <= outer[1] + outer[3];
}

fn label(ui: anytype, r: Rect, inset: ?f32, text: []const u8, style: Style) !bool {
    const x = r[0] + (inset orelse @round((r[2] - ui.atlas.measureTextStyled(text, style)) / 2));
    const y = r[1] + @round((r[3] - @as(f32, @floatFromInt(style.px_height))) / 2);
    const start = ui.len;
    try ui.emitTextStyled(text, x, y, style, null);
    for (ui.slice()[start..]) |glyph| if (!contains(r, glyph.rect)) return false;
    return ui.len - start == text.len - std.mem.countScalar(u8, text, ' ');
}

fn paint(ui: anytype, c: *const Composer, r: Layout) !bool {
    try ui.push(.{
        .rect = r.panel,
        .radii = @splat(20),
        .fill_rgba = theme.surface,
        .border_rgba = theme.border,
        .border_width = 1,
        .shadow_rgba = theme.shadow,
        .shadow_blur = 6,
        .shadow_offset_y = 3,
    });
    const t = r.toggle;
    try ui.rectId(t[0], t[1], t[2], t[3], theme.surface_elevated, theme.border, 0, 11, 201);
    const sx = t[0] + t[2] - track_width - gap;
    const sy = t[1] + @floor(t[3] / 2) - 11;
    try ui.rectId(sx, sy, track_width, 22, theme.accent, theme.border, 0, 11, 201);
    try ui.rectId(sx + 17, sy + 3, 16, 16, theme.knob, theme.border, 0, 8, 201);
    const f = r.field;
    try ui.rectId(f[0], f[1], f[2], f[3], theme.surface, theme.accent, 1.5, 11, 202);
    const s = r.send;
    try ui.rectId(s[0], s[1], s[2], s[3], theme.accent, theme.border, 0, 11, 203);

    var primary = c.body;
    primary.color = theme.surface;
    primary.weight = .semibold;
    return try label(ui, r.heading, 0, title, c.heading) and
        try label(ui, .{ t[0], t[1], sx - t[0], t[3] }, gap, notify, c.body) and
        try label(ui, f, 14, preview, c.body) and
        try label(ui, s, null, c.send, primary);
}

fn accepts(c: *const Composer, instances: []const burin.instance.Instance, actions: *const Surface) bool {
    // A single capped panel can occupy a small fraction of a desktop viewport.
    const report = burin.ui_verifier.verifyActionSurfaceFrame(instances, actions, &c.mobile, theme.bg, 0, .{
        .density = .{ .max_empty_area_ratio = 1 },
    });
    if (!report.ok()) return false;
    // This composer paints all labels last. A later overlay could hide one
    // letter while leaving the action center and the rest of the label clear.
    var labels_started = false;
    for (instances) |inst| {
        if (!contains(c.pane, inst.rect)) return false;
        if (inst.kind == @backingInt(burin.instance.Kind.glyph)) {
            labels_started = true;
        } else if (labels_started) return false;
    }
    for (actions.slice(), 0..) |*item, i| {
        const p = item.centerLogical();
        const hit = burin.hit_test.hitTestInstances(instances, p[0], p[1]) orelse return false;
        if (item.rect[2] < 44 or item.rect[3] < 44 or !contains(c.pane, item.rect) or
            !actions.isTopmostAtPoint(i, p[0], p[1]) or
            hit.node_id != item.action_id or !std.mem.eql(f32, &hit.rect, &item.rect)) return false;
        for (actions.slice()[0..i]) |other| {
            const overlap = burin.kit.intersectRects(item.rect, other.rect);
            if (overlap[2] > 0 and overlap[3] > 0) return false;
        }
    }
    return true;
}

/// The returned instances borrow scratch until the next render. Pass null for a metric-only frame.
/// This example uses the same bundled faces and default text settings for measurement and painting.
pub fn render(input: Inputs, scratch: *Scratch, live: *Surface, atlas: ?*burin.atlas.GlyphAtlas) !Result {
    const c = try Composer.init(input);
    const variants: []const Variant = switch (input.policy) {
        .inline_only => &.{.inline_row},
        .stacked_only => &.{.stacked},
        .prefer_inline => &.{ .inline_row, .stacked },
    };
    scratch.actions.initInPlace(live.surface_id);
    var dry = burin.kit.HeadlessDrawBuilder.init(&scratch.instances, &theme);
    try dry.atlas.setScaleFactor(input.viewport.scale_factor);
    for (variants) |variant| {
        const r = c.layout(&dry.atlas, variant);
        r.stage(&scratch.actions, c.send);
        dry.len = 0;
        if (!try paint(&dry, &c, r) or !accepts(&c, dry.slice(), &scratch.actions)) continue;

        var instances = dry.slice();
        if (atlas) |glyphs| {
            try glyphs.setScaleFactor(input.viewport.scale_factor);
            var ui = burin.kit.DrawBuilder.init(&scratch.instances, &theme, glyphs);
            if (!try paint(&ui, &c, r) or !accepts(&c, ui.slice(), &scratch.actions)) return error.NoLayoutSpace;
            instances = ui.slice();
        }
        live.publish(scratch.actions.slice());
        return .{ .variant = variant, .instances = instances, .clear_color = theme.bg };
    }
    return error.NoLayoutSpace;
}

const testing = std.testing;
const phone: Inputs = .{
    .viewport = .{
        .width_dp = 320,
        .height_dp = 760,
        .safe_area = .{ .top = 24, .bottom = 16 },
        .keyboard_inset = 300,
        .font_scale = 2,
        .scale_factor = 2,
    },
    .long_label = true,
};

test "fixed layouts, ordered fallback and focused resize replay from cold" {
    var scratch: Scratch = undefined;
    var live = Surface.init(1);
    var wide: Inputs = .{ .viewport = .{ .width_dp = 900, .height_dp = 760 }, .policy = .stacked_only };
    try testing.expectEqual(.stacked, (try render(wide, &scratch, &live, null)).variant);
    wide.policy = .prefer_inline;
    try testing.expectEqual(.inline_row, (try render(wide, &scratch, &live, null)).variant);
    try live.focusById(203);
    const before = live;
    var forced = phone;
    forced.policy = .inline_only;
    try testing.expectError(error.NoLayoutSpace, render(forced, &scratch, &live, null));
    try testing.expectEqualDeep(before, live);

    const resized = try render(phone, &scratch, &live, null);
    try testing.expectEqual(.stacked, resized.variant);
    try testing.expectEqual(203, live.focused_action_id);
    try testing.expectEqual(before.generation, live.generation);
    for (live.slice(), before.slice()) |after, prior|
        try testing.expectEqual(prior.node_incarnation, after.node_incarnation);

    var fresh: Scratch = undefined;
    var cold = Surface.init(1);
    const replay = try render(phone, &fresh, &cold, null);
    try testing.expectEqualDeep(resized, replay);
    try testing.expect(cold.findById(201).?.checked);
    try testing.expectEqual(202, cold.focused_action_id);
    try testing.expect(cold.findById(202).?.focused);
}

test "no fit and invalid inputs preserve the previous frame's actions" {
    var scratch: Scratch = undefined;
    var live = Surface.init(1);
    _ = try render(phone, &scratch, &live, null);
    try live.focusById(201);
    const before = live;
    var input: Inputs = .{ .viewport = .{ .width_dp = 280, .height_dp = 40 } };
    try testing.expectError(error.NoLayoutSpace, render(input, &scratch, &live, null));
    input.viewport.width_dp = 280.5;
    try testing.expectError(error.InvalidViewport, render(input, &scratch, &live, null));
    input.viewport = phone.viewport;
    input.viewport.font_scale = std.math.nan(f32);
    try testing.expectError(error.InvalidScale, render(input, &scratch, &live, null));
    try testing.expectEqualDeep(before, live);
}

test "candidate check rejects low contrast and an opaque obstruction over Send" {
    var scratch: Scratch = undefined;
    var live = Surface.init(1);
    const frame = try render(phone, &scratch, &live, null);
    const c = try Composer.init(phone);
    const n = frame.instances.len;
    const glyph = &scratch.instances[n - 1];
    glyph.fill_rgba = theme.accent;
    try testing.expect(!accepts(&c, frame.instances, &scratch.actions));
    glyph.fill_rgba = theme.surface;
    try testing.expect(accepts(&c, frame.instances, &scratch.actions));
    const p = live.findById(203).?.centerLogical();
    // Cover only the final letter of "Send now", well away from the hit point.
    try testing.expect(glyph.rect[0] > p[0]);
    scratch.instances[n] = .{ .rect = glyph.rect, .fill_rgba = theme.accent };
    try testing.expect(!accepts(&c, scratch.instances[0 .. n + 1], &scratch.actions));
    scratch.instances[n] = .{ .rect = .{ p[0] - 5, p[1] - 5, 10, 10 }, .fill_rgba = theme.surface };
    try testing.expect(!accepts(&c, scratch.instances[0 .. n + 1], &scratch.actions));
}

test "only the chosen layout reaches the atlas and matches metric geometry" {
    const atlas = try testing.allocator.create(burin.atlas.GlyphAtlas);
    defer testing.allocator.destroy(atlas);
    atlas.initInPlace();
    var live = Surface.init(1);
    var scratch: Scratch = undefined;
    var forced = phone;
    forced.policy = .inline_only;
    try testing.expectError(error.NoLayoutSpace, render(forced, &scratch, &live, atlas));
    try testing.expectEqual(0, atlas.entry_count);
    try testing.expectEqual(1, atlas.scale_factor);

    var metric: Scratch = undefined;
    const dry = try render(phone, &metric, &live, null);
    const real = try render(phone, &scratch, &live, atlas);
    try testing.expectEqual(dry.variant, real.variant);
    try testing.expectEqual(3, live.count);
    for (metric.actions.slice(), live.slice(), 201..) |expected, actual, id| {
        try testing.expectEqual(id, actual.action_id);
        try testing.expectEqual(expected.rect, actual.rect);
    }
    try testing.expectEqual(dry.instances.len, real.instances.len);
    for (dry.instances, real.instances) |a, b| {
        try testing.expectEqual(a.node_id, b.node_id);
        try testing.expectEqual(a.rect, b.rect);
    }
    try testing.expect(atlas.entry_count > 0);
    const before = live;
    atlas.clearShelf();
    atlas.entry_count = burin.atlas.MAX_GLYPHS;
    try testing.expectError(error.AtlasEntriesFull, render(phone, &scratch, &live, atlas));
    try testing.expectEqualDeep(before, live);
}
