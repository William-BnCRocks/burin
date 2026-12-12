const std = @import("std");
const burin = @import("burin");

pub const Policy = enum { inline_only, stacked_only, prefer_inline, compact_only };
pub const Variant = enum { inline_row, stacked, compact };
pub const max_text_len = 64;
pub const Inputs = struct {
    viewport: burin.ViewportMetrics,
    policy: Policy = .prefer_inline,
    long_label: bool = false,
    split: bool = false,
    checked: bool = true,
    /// Printable ASCII, up to max_text_len bytes per string.
    message: []const u8 = "Burin UI",
    /// A nonblank override with the same bound. Null uses long_label.
    send_label: ?[]const u8 = null,
};
pub const Result = struct {
    variant: Variant,
    instances: []const burin.instance.Instance,
    clear_color: [4]f32,
};
pub const Scratch = struct {
    instances: [6 + title.len + notify.len + 2 * max_text_len]burin.instance.Instance,
    actions: Surface,
};

const Surface = burin.a11y.ActionSurface;
const Action = burin.a11y.ActionItem;
const Rect = [4]f32;
const Style = burin.atlas.TextStyle;
const theme = burin.theme.LIGHT;
const title = "Message";
const notify = "Notify me";
const track_width = 36;
const gap = 12;

const Composer = struct {
    pane: Rect,
    mobile: burin.mobile.MobileState,
    heading: Style,
    body: Style,
    message: []const u8,
    send: []const u8,

    fn init(input: Inputs) !Composer {
        const vp = input.viewport;
        const panes = try vp.foldPanes();
        if (@floor(vp.width_dp) != vp.width_dp or @floor(vp.height_dp) != vp.height_dp)
            return error.InvalidViewport;
        const send = input.send_label orelse if (input.long_label) "Send now" else "Send";
        for ([_][]const u8{ input.message, send }) |text| {
            if (text.len > max_text_len) return error.TextTooLong;
            for (text) |ch| if (!std.ascii.isPrint(ch)) return error.UnsupportedText;
        }
        if (std.mem.trim(u8, send, " ").len == 0) return error.UnsupportedText;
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
            .message = input.message,
            .send = send,
        };
    }

    fn layout(self: *const Composer, metrics: *const burin.atlas.MetricGlyphAtlas, variant: Variant) Layout {
        const compact = variant == .compact;
        const pad: f32 = if (compact) 0 else 16;
        const spacing: f32 = if (compact) 5 else gap;
        const row = if (compact) 48 else @max(48, self.body.lineHeightPx() + 18);
        const head = self.heading.lineHeightPx();
        const stacked = variant != .inline_row;
        const toggle = @ceil(metrics.measureTextStyled(notify, self.body)) + track_width + 3 * gap;
        const field = @max(44, @ceil(metrics.measureTextStyled(self.message, self.body)) + 28);
        const send = @max(44, @ceil(metrics.measureTextStyled(self.send, self.body)) + 40);
        const minimum = if (stacked) @max(toggle, field, send) else toggle + field + send + 2 * gap;
        const w = @max(minimum, @min(720, self.pane[2]) - 2 * pad);
        const h = head + spacing + row + if (stacked) 2 * (spacing + row) else 0;
        const x = @round(self.pane[0] + (self.pane[2] - w) / 2);
        const y = @round(self.pane[1] + (self.pane[3] - h) / 2);
        const top = y + head + spacing;
        return .{
            .panel = if (compact) null else .{ x - pad, y - pad, w + 2 * pad, h + 2 * pad },
            .heading = .{ x, y, w, head },
            .toggle = .{ x, top, if (stacked) w else toggle, row },
            .field = if (stacked)
                .{ x, top + row + spacing, w, row }
            else
                .{ x + toggle + gap, top, w - toggle - send - 2 * gap, row },
            .send = if (stacked)
                .{ x, top + 2 * (row + spacing), w, row }
            else
                .{ x + w - send, top, send, row },
        };
    }
};

const Layout = struct {
    panel: ?Rect,
    heading: Rect,
    toggle: Rect,
    field: Rect,
    send: Rect,

    fn stage(self: Layout, actions: *Surface, send: []const u8, checked: bool, focus: u32) void {
        // Publishing a trial would allocate node incarnations even on rejection.
        actions.count = 3;
        actions.items[0] = Action.initWithCaps(201, notify, Action.DEFAULT_UI_TOGGLE_CAPS, true, self.toggle);
        actions.items[0].checked = checked;
        actions.items[1] = Action.initWithCaps(202, title, Action.DEFAULT_UI_INPUT_CAPS, true, self.field);
        actions.items[2] = Action.init(203, send, true, self.send);
        actions.focusById(focus) catch {
            actions.focusById(202) catch unreachable;
        };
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

fn control(ui: anytype, item: *const Action, fill: burin.theme.Color) !void {
    const ring = if (item.action_id == 203) theme.text_primary else theme.accent;
    try ui.push(.{
        .rect = item.rect,
        .radii = @splat(11),
        .fill_rgba = fill,
        .border_rgba = if (item.focused) ring else theme.border,
        .border_width = if (item.action_id == 202) 1.5 else if (item.focused) 3 else 0,
        .node_id = item.action_id,
    });
}

fn paint(ui: anytype, c: *const Composer, r: Layout, actions: *const Surface) !bool {
    if (r.panel) |panel| try ui.push(.{
        .rect = panel,
        .radii = @splat(20),
        .fill_rgba = theme.surface,
        .border_rgba = theme.border,
        .border_width = 1,
        .shadow_rgba = theme.shadow,
        .shadow_blur = 6,
        .shadow_offset_y = 3,
    });
    const checked = actions.items[0].checked;
    const t = r.toggle;
    try control(ui, &actions.items[0], theme.surface_elevated);
    const sx = t[0] + t[2] - track_width - gap;
    const sy = t[1] + @floor(t[3] / 2) - 11;
    try ui.rectId(sx, sy, track_width, 22, if (checked) theme.accent else theme.control_off, theme.border, 0, 11, 201);
    const knob_x = if (checked) sx + 17 else sx + 3;
    try ui.rectId(knob_x, sy + 3, 16, 16, theme.knob, theme.border, 0, 8, 201);
    try control(ui, &actions.items[1], theme.surface);
    try control(ui, &actions.items[2], theme.accent);

    var primary = c.body;
    primary.color = theme.surface;
    primary.weight = .semibold;
    return try label(ui, r.heading, 0, title, c.heading) and
        try label(ui, .{ t[0], t[1], sx - t[0], t[3] }, gap, notify, c.body) and
        try label(ui, r.field, 14, c.message, c.body) and
        try label(ui, r.send, null, c.send, primary);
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
        .compact_only => &.{.compact},
        .prefer_inline => &.{ .inline_row, .stacked },
    };
    scratch.actions.initInPlace(live.surface_id);
    var dry = burin.kit.HeadlessDrawBuilder.init(&scratch.instances, &theme);
    // Composer.init validated the scale. Use it exactly on both paths, even
    // across sub-epsilon changes that can cross a glyph rounding boundary.
    const scale = input.viewport.scale_factor;
    dry.atlas.scale_factor = scale;
    for (variants) |variant| {
        const r = c.layout(&dry.atlas, variant);
        r.stage(&scratch.actions, c.send, input.checked, live.focused_action_id);
        dry.len = 0;
        if (!try paint(&dry, &c, r, &scratch.actions) or !accepts(&c, dry.slice(), &scratch.actions)) continue;

        var instances = dry.slice();
        if (atlas) |glyphs| {
            if (glyphs.scale_factor != scale) {
                glyphs.scale_factor = scale;
                glyphs.clearShelf();
            }
            var ui = burin.kit.DrawBuilder.init(&scratch.instances, &theme, glyphs);
            if (!try paint(&ui, &c, r, &scratch.actions) or !accepts(&c, ui.slice(), &scratch.actions)) return error.NoLayoutSpace;
            instances = ui.slice();
        }
        live.publish(scratch.actions.slice());
        return .{ .variant = variant, .instances = instances, .clear_color = theme.bg };
    }
    return error.NoLayoutSpace;
}

const testing = std.testing;
const cpu = burin.cpu_raster;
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
    try testing.expectEqual(203, scratch.actions.focused_action_id);
    try testing.expectEqual(203, live.focused_action_id);
    try testing.expectEqual(before.generation, live.generation);
    for (live.slice(), before.slice()) |after, prior|
        try testing.expectEqual(prior.node_incarnation, after.node_incarnation);

    var fresh: Scratch = undefined;
    var cold = Surface.init(1);
    _ = try render(phone, &fresh, &cold, null);
    try testing.expect(cold.findById(201).?.checked);
    try testing.expectEqual(202, cold.focused_action_id);
    try testing.expect(cold.findById(202).?.focused);
    try testing.expectEqual(203, cold.navigate(.next));
    const replay = try render(phone, &fresh, &cold, null);
    try testing.expectEqualDeep(resized, replay);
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
    input = phone;
    input.message = "Hi\n";
    try testing.expectError(error.UnsupportedText, render(input, &scratch, &live, null));
    const long: [max_text_len + 1]u8 = @splat('a');
    input.message = &long;
    try testing.expectError(error.TextTooLong, render(input, &scratch, &live, null));
    input.message = "";
    input.send_label = "   ";
    try testing.expectError(error.UnsupportedText, render(input, &scratch, &live, null));
    input.send_label = "Envoyé";
    try testing.expectError(error.UnsupportedText, render(input, &scratch, &live, null));
    input.send_label = &long;
    try testing.expectError(error.TextTooLong, render(input, &scratch, &live, null));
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

fn testAtlas() !*burin.atlas.GlyphAtlas {
    const atlas = try testing.allocator.create(burin.atlas.GlyphAtlas);
    atlas.initInPlace();
    return atlas;
}

test "only the chosen layout reaches the atlas and matches metric geometry" {
    const atlas = try testAtlas();
    defer testing.allocator.destroy(atlas);
    var live = Surface.init(1);
    var scratch: Scratch = undefined;
    var forced = phone;
    forced.policy = .inline_only;
    try testing.expectError(error.NoLayoutSpace, render(forced, &scratch, &live, atlas));
    try testing.expectEqual(0, atlas.entry_count);
    try testing.expectEqual(1, atlas.scale_factor);

    _ = try expectParity(phone, &scratch, &live, atlas);
    try testing.expect(atlas.entry_count > 0);
    const before = live;
    atlas.clearShelf();
    atlas.entry_count = burin.atlas.MAX_GLYPHS;
    try testing.expectError(error.AtlasEntriesFull, render(phone, &scratch, &live, atlas));
    try testing.expectEqualDeep(before, live);
}

fn expectParity(input: Inputs, scratch: *Scratch, live: *Surface, atlas: *burin.atlas.GlyphAtlas) !Result {
    var metric: Scratch = undefined;
    var copy = live.*;
    const dry = try render(input, &metric, &copy, null);
    const real = try render(input, scratch, live, atlas);
    try testing.expectEqual(dry.variant, real.variant);
    try testing.expectEqual(3, live.count);
    try testing.expectEqual(live.focused_action_id, scratch.actions.focused_action_id);
    for (metric.actions.slice(), live.slice(), 201..) |expected, actual, id| {
        try testing.expectEqual(id, actual.action_id);
        try testing.expectEqual(expected.focused, actual.focused);
        try testing.expectEqual(expected.checked, actual.checked);
        try testing.expectEqual(expected.rect, actual.rect);
    }
    try testing.expectEqual(dry.instances.len, real.instances.len);
    for (dry.instances, real.instances) |a, b| {
        try testing.expectEqual(a.node_id, b.node_id);
        try testing.expectEqual(a.kind, b.kind);
        try testing.expectEqual(a.flags, b.flags);
        try testing.expectEqual(a.rect, b.rect);
        try testing.expectEqual(a.fill_rgba, b.fill_rgba);
        try testing.expectEqual(a.border_rgba, b.border_rgba);
        try testing.expectEqual(a.border_width, b.border_width);
    }
    return real;
}

fn expectText(frame: Result, rect: Rect, text: []const u8, height: f32) !void {
    var i: usize = 0;
    for (frame.instances) |glyph| {
        if (glyph.kind != @backingInt(burin.instance.Kind.glyph) or !contains(rect, glyph.rect)) continue;
        try testing.expect(!glyph.clipEnabled());
        try testing.expectEqual(height, glyph.rect[3]);
        while (i < text.len and text[i] == ' ') i += 1;
        try testing.expect(i < text.len);
        try testing.expectEqual(text[i], glyph.glyphCodepoint());
        i += 1;
    }
    try testing.expectEqual(text.len, i);
}

test "short keyboard screens keep all controls and full-size labels in explicit compact mode" {
    const atlas = try testAtlas();
    defer testing.allocator.destroy(atlas);
    var live = Surface.init(1);
    var scratch: Scratch = undefined;
    var input = phone;
    for ([_]f32{ 568, 640 }) |height| {
        input.viewport.height_dp = height;
        for ([_]f32{ 1, 2 }) |font| {
            input.viewport.font_scale = font;
            input.policy = .prefer_inline;
            if (height == 568 or font == 2) {
                try testing.expectError(error.NoLayoutSpace, render(input, &scratch, &live, atlas));
            } else {
                try testing.expectEqual(.stacked, (try render(input, &scratch, &live, atlas)).variant);
            }
            input.policy = .compact_only;
            const frame = try expectParity(input, &scratch, &live, atlas);
            try testing.expectEqual(.compact, frame.variant);
            const usable = try input.viewport.usableRect();
            const top = live.items[0].rect[1];
            try expectText(frame, .{ usable[0], usable[1], usable[2], top - usable[1] }, title, 22 * font);
            for (live.slice(), [_][]const u8{ notify, "Burin UI", "Send now" }) |*item, text| {
                try testing.expect(item.rect[2] >= 44 and item.rect[3] >= 44 and contains(usable, item.rect));
                try expectText(frame, item.rect, text, 16 * font);
            }
        }
    }
    const before = live;
    input.viewport.height_dp = 440;
    try testing.expectError(error.NoLayoutSpace, render(input, &scratch, &live, atlas));
    try testing.expectError(error.NoLayoutSpace, render(input, &scratch, &live, null));
    try testing.expectEqualDeep(before, live);
}

fn pixelMatches(fb: *const cpu.Framebuffer, x: f32, y: f32, color: burin.theme.Color) bool {
    const px: usize = @intFromFloat(x);
    const py: usize = @intFromFloat(y);
    const offset = 4 * (py * fb.width + px);
    for (fb.pixels[offset..][0..4], color) |actual, channel| {
        if (actual != @as(u8, @intFromFloat(@round(255 * channel)))) return false;
    }
    return true;
}

fn switchMatches(fb: *const cpu.Framebuffer, toggle: *const Action) bool {
    const left = toggle.rect[0] + toggle.rect[2] - track_width - gap;
    const y = toggle.centerLogical()[1];
    return pixelMatches(fb, left + 11, y, if (toggle.checked) theme.accent else theme.knob) and
        pixelMatches(fb, left + 25, y, if (toggle.checked) theme.knob else theme.control_off);
}

test "raster shows the focused control through resize and the correct switch position and color" {
    const atlas = try testAtlas();
    defer testing.allocator.destroy(atlas);
    const pixels = try testing.allocator.alloc(u8, 320 * 760 * 4);
    defer testing.allocator.free(pixels);
    var live = Surface.init(1);
    var scratch: Scratch = undefined;
    var input = phone;
    input.viewport.scale_factor = 1;
    for ([_]u32{ 202, 203, 201 }) |focus| {
        if (focus != 202) {
            try testing.expectEqual(focus, live.navigate(.next));
            input.viewport.height_dp = 568;
            input.policy = .compact_only;
        }
        for ([_]bool{ true, false }) |checked| {
            input.checked = checked;
            const frame = try expectParity(input, &scratch, &live, atlas);
            try testing.expectEqual(focus, live.focused_action_id);
            var fb = cpu.Framebuffer.init(320, @intFromFloat(input.viewport.height_dp), pixels);
            cpu.rasterizeWithAtlas(&fb, frame.instances, frame.clear_color, atlas, null);
            for (live.slice()) |*item| {
                try testing.expectEqual(focus == item.action_id, item.focused);
                const ring = if (item.action_id == 203) theme.text_primary else theme.accent;
                try testing.expectEqual(item.focused, pixelMatches(&fb, item.rect[0], item.centerLogical()[1], ring));
            }
            const toggle = live.findById(201).?;
            try testing.expectEqual(input.checked, toggle.checked);
            try testing.expect(switchMatches(&fb, toggle));
            if (checked and focus == 202) {
                for (scratch.instances[0..frame.instances.len]) |*inst| {
                    if (inst.node_id == 201 and inst.rect[2] == 16) inst.rect[0] -= 14;
                }
                cpu.rasterizeWithAtlas(&fb, frame.instances, frame.clear_color, atlas, null);
                try testing.expect(!switchMatches(&fb, toggle));
            }
        }
    }
}

test "edited text, toggle state and queued Send survive keyboard resize and rotation" {
    const atlas = try testAtlas();
    defer testing.allocator.destroy(atlas);
    var live = Surface.init(1);
    var scratch: Scratch = undefined;
    var inbox: burin.a11y.ActionInbox(4) = .{};
    var edit: burin.input.TextEdit = undefined;
    edit.init();
    try edit.insert("Meet?");
    var input = phone;
    input.policy = .compact_only;
    input.viewport.height_dp = 568;
    input.send_label = "Enviar";
    input.message = edit.slice();
    const initial = try expectParity(input, &scratch, &live, atlas);
    try expectText(initial, live.findById(202).?.rect, "Meet?", 32);
    try testing.expectEqual(201, live.navigate(.prev));
    _ = try live.invokeFocused(.keyboard, &inbox);
    try testing.expectEqual(201, inbox.popValidated(&live).?.action_id);
    input.checked = !live.findById(201).?.checked;
    try testing.expectEqual(202, live.navigate(.next));
    edit.backspace();
    try edit.insert(" up!");
    input.message = edit.slice();
    const edited = try expectParity(input, &scratch, &live, atlas);
    try expectText(edited, live.findById(202).?.rect, "Meet up!", 32);
    const point = live.findById(203).?.centerLogical();
    const queued = try live.invokeAtPoint(point[0], point[1], &inbox);
    try testing.expectEqual(203, queued.action_id);

    input.policy = .prefer_inline;
    input.viewport.height_dp = 760;
    const resized = try expectParity(input, &scratch, &live, atlas);
    try testing.expectEqual(.stacked, resized.variant);
    try testing.expectEqual(203, live.focused_action_id);
    try testing.expect(!live.findById(201).?.checked);
    // The old Send point is now on Notify. Dispatch must resolve the original action again.
    try testing.expect(live.findById(201).?.containsPoint(point[0], point[1]));
    const delivered = inbox.popValidated(&live).?;
    try testing.expectEqual(203, delivered.action_id);
    try testing.expect(live.findById(203).?.containsPoint(delivered.logical_x, delivered.logical_y));

    std.mem.swap(f32, &input.viewport.width_dp, &input.viewport.height_dp);
    input.viewport.keyboard_inset = 100;
    const rotated = try expectParity(input, &scratch, &live, atlas);
    try testing.expectEqual(.inline_row, rotated.variant);
    try testing.expectEqual(203, live.focused_action_id);
    try testing.expect(!live.findById(201).?.checked);
    try expectText(rotated, live.findById(202).?.rect, "Meet up!", 32);
    try testing.expectEqualStrings("Enviar", live.findById(203).?.labelSlice());
    try expectText(rotated, live.findById(203).?.rect, "Enviar", 32);
}

test "metric and reused full atlas honor small density changes exactly" {
    const atlas = try testAtlas();
    defer testing.allocator.destroy(atlas);
    var live = Surface.init(1);
    var scratch: Scratch = undefined;
    var input = phone;
    for ([_]f32{ 1.0312, 1.03125, 1.00005, 1 }) |scale| {
        input.viewport.scale_factor = scale;
        _ = try expectParity(input, &scratch, &live, atlas);
        try testing.expectEqual(scale, atlas.scale_factor);
    }
}
