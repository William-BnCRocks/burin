//! Native component frames use logical dp. Keep the atlas and action surface
//! across frames, and start each frame with a fresh DrawBuilder.
//! Pass builder.slice() and the updated glyph atlas to the chosen backend.
//! Dispatch actions by model ID via State.edit / State.activate. The host
//! supplies editing, selection and IME. Only visible controls are published.
//!
//! Groups lay out full-width cells with their own spacing and decoration.
//! Text alignment applies within leaves. Font weights map to four atlas
//! faces at 8–64 logical pixels. Controls have a 44 dp minimum and textareas grow with their value.
//! Layout uses the first usable fold pane and up to 2048 boxes per frame.
const std = @import("std");
const ui = @import("components.zig");
const kit = @import("kit.zig");
const atlas = @import("atlas.zig");
const theme = @import("theme.zig");
const viewport = @import("viewport.zig");
const a11y = @import("a11y.zig");
const Rect = [4]f32;
const Text = []const u8;
const Item = a11y.ActionItem;

pub const Scroll = struct { offset: f32, max_offset: f32 };

/// Start at the top, revealing the focused control if necessary.
pub fn draw(app: ui.App, state: *const ui.State, vp: viewport.ViewportMetrics, builder: *kit.DrawBuilder, actions: *a11y.ActionSurface) !void {
    _ = try frame(app, state, vp, builder, actions, null);
}

/// Pass the previous offset plus the wheel or drag delta. Explicit scrolling
/// takes precedence over focus, including while a textarea owns the keyboard.
pub fn drawScrolled(app: ui.App, state: *const ui.State, vp: viewport.ViewportMetrics, builder: *kit.DrawBuilder, actions: *a11y.ActionSurface, offset: f32) !Scroll {
    if (!std.math.isFinite(offset)) return error.InvalidScroll;
    return frame(app, state, vp, builder, actions, offset);
}

fn frame(app: ui.App, state: *const ui.State, vp: viewport.ViewportMetrics, b: *kit.DrawBuilder, actions: *a11y.ActionSurface, offset: ?f32) !Scroll {
    try ui.validate(app);
    if (state.page >= app.pages.len) return error.InvalidPage;
    var area = try vp.usableRect();
    if (try vp.foldPanes()) |panes| area = panes[0];
    if (b.clip_depth >= kit.MAX_CLIP_DEPTH) return error.ClipDepthExceeded;
    b.pushClip(area);
    defer b.popClip();
    const palette = app.tokens orelse ui.Tokens{};
    var f: Frame = .{ .app = app, .state = state, .b = b, .focus_color = rgba(palette.focusColor()), .scale = vp.font_scale, .clip = b.currentClip().? };
    const height = try f.layout(area);
    const limit = @max(0, height - area[3]);
    const scroll = std.math.clamp(offset orelse f.reveal, 0, limit);
    try f.decorate(area, ui.resolve(app, .app, .{}), 0);
    f.paint = true;
    f.box_index = 0;
    area[1] -= scroll;
    _ = try f.layout(area);
    if (b.truncated) return error.BufferFull;
    actions.publish(f.items[0..f.count]);
    actions.clearFocus();
    if (actions.findById(state.focus) != null) try actions.focusById(state.focus);
    return .{ .offset = scroll, .max_offset = limit };
}

fn dp(n: u16) f32 {
    return @floatFromInt(n);
}

fn padding(s: ui.Resolved, w: f32) f32 {
    return @min(w / 3, dp(s.padding));
}

fn rgba(v: u32) theme.Color {
    var color: theme.Color = undefined;
    inline for (0..4) |i| color[i] = @as(f32, @floatFromInt((v >> ((3 - i) * 8)) & 255)) / 255;
    return color;
}

const Frame = struct {
    const Box = struct { height: f32, text_height: f32 };
    app: ui.App,
    state: *const ui.State,
    b: *kit.DrawBuilder,
    focus_color: theme.Color,
    scale: f32,
    clip: Rect,
    paint: bool = false,
    reveal: f32 = 0,
    items: [a11y.MAX_SURFACE_ACTIONS]Item = undefined,
    count: usize = 0,
    // Preorder heights let the paint pass emit backgrounds first
    // without remeasuring subtrees at every nesting level.
    boxes: [2048]Box = undefined,
    box_index: usize = 0,

    fn px(self: *Frame, size: f32) u16 {
        return atlas.clampFontPxHeight(@intFromFloat(std.math.clamp(@round(size * self.scale), 8, 64)));
    }

    fn layout(self: *Frame, area: Rect) !f32 {
        const root = ui.resolve(self.app, .app, .{});
        const pad = padding(root, area[2]);
        const gap = dp(root.gap);
        const w = @min(1200, area[2] - 2 * pad);
        const x = area[0] + (area[2] - w) / 2;
        var y = area[1] + pad;
        const nav = self.app.navigation;
        const n: f32 = @floatFromInt(nav.len);
        const beside = self.app.show_name and w >= 720 and w >= n * 120 + gap + 240 and n > 0;
        const nav_w = if (beside) n * 120 else w;
        const brand = if (!self.app.show_name) 0 else try self.paragraph(self.app.name, x, y, if (beside) w - nav_w - gap else w, root);
        if (nav.len > 0) {
            const nav_y = if (beside or !self.app.show_name) y else y + brand + gap;
            const nav_h = try self.group(nav, .nav, .{}, x + w - nav_w, nav_y, nav_w);
            y = @max(y + brand, nav_y + nav_h);
        } else y += brand;
        if (self.app.show_name or nav.len > 0) y += gap;
        const side = w >= 760 + gap and self.app.panel.len > 0;
        const panel_w = if (side) @min(400, (w - gap) * 0.36) else w;
        const main_w = if (side) w - panel_w - gap else w;
        var bottom = y + try self.group(self.app.pages[self.state.page].children, .page, .{}, x, y, main_w);
        if (self.app.panel.len > 0) {
            const top = if (side) y else bottom + gap;
            bottom = @max(bottom, top + try self.group(self.app.panel, .panel, .{}, x + w - panel_w, top, panel_w));
        }
        return @max(dp(root.min_height), bottom + pad - area[1]);
    }

    fn box(self: *Frame) !*Box {
        if (self.box_index == self.boxes.len) return error.TooManyBoxes;
        const h = &self.boxes[self.box_index];
        self.box_index += 1;
        return h;
    }

    fn decorate(self: *Frame, r: Rect, s: ui.Resolved, id: u32) !void {
        if (id == 0 and s.background & 255 == 0 and s.border_width == 0) return;
        try self.b.rectId(r[0], r[1], r[2], r[3], rgba(s.background), rgba(s.border), dp(s.border_width), dp(s.radius), id);
    }

    fn group(self: *Frame, children: anytype, role: ui.Role, overrides: ui.Style, x: f32, y: f32, w: f32) anyerror!f32 {
        return self.groupWithSummary(children, role, overrides, x, y, w, null);
    }

    fn groupWithSummary(self: *Frame, children: anytype, role: ui.Role, overrides: ui.Style, x: f32, y: f32, w: f32, summary: ?Text) anyerror!f32 {
        const s = ui.resolve(self.app, role, overrides);
        const bounds = try self.box();
        if (self.paint and self.visible(y, bounds.height)) try self.decorate(.{ x, y, w, bounds.height }, s, 0);
        const pad = padding(s, w);
        const gap = dp(s.gap);
        const inner = w - 2 * pad;
        const n: f32 = @floatFromInt(children.len);
        const across = (role == .row or role == .nav) and n > 0 and inner + gap >= n * (80 + gap);
        const cell = if (across) (inner + gap) / n - gap else inner;
        var h: f32 = if (summary) |label| try self.paragraph(label, x + pad, y + pad, inner, s) else 0;
        for (children, 0..) |child, i| {
            if (!across and (i > 0 or summary != null)) h += gap;
            const left = x + pad + if (across) @as(f32, @floatFromInt(i)) * (cell + gap) else 0;
            const top = y + pad + if (across) @as(f32, 0) else h;
            const node: ui.Node = if (@TypeOf(child) == ui.Link) .{ .link = child } else child;
            const size = try self.render(node, left, top, cell);
            h = if (across) @max(h, size) else h + size;
        }
        bounds.height = @max(dp(s.min_height), h + 2 * pad);
        return bounds.height;
    }

    fn render(self: *Frame, raw: ui.Node, x: f32, y: f32, w: f32) !f32 {
        var node = raw;
        var overrides: ui.Style = .{};
        while (node == .styled) {
            overrides = node.styled.style.overlay(overrides);
            node = node.styled.child.*;
        }
        if (node == .link) overrides = node.link.style.overlay(overrides);
        const role: ui.Role = switch (node) {
            .styled => unreachable,
            inline else => |_, tag| @field(ui.Role, @tagName(tag)),
        };
        switch (node) {
            .column, .row, .card => |children| return self.group(children, role, overrides, x, y, w),
            .disclosure => |d| return self.groupWithSummary(d.children, role, overrides, x, y, w, d.summary),
            .form => |form| return self.group(form.children, role, overrides, x, y, w),
            else => {},
        }
        const s = ui.resolve(self.app, role, overrides);
        const bounds = try self.box();
        const pad = padding(s, w);
        const inner = w - 2 * pad;
        const id: u32 = switch (node) {
            inline .textarea, .input, .select, .checkbox => |v| v.id,
            .submit => |v| v.id,
            .link => |v| v.id,
            else => 0,
        };
        const label = switch (node) {
            .heading, .title, .text, .caption, .alert, .status => |v| v,
            inline .textarea, .input, .select, .checkbox => |v| v.label,
            .submit => |v| v.label,
            .link => |v| v.label,
            else => unreachable,
        };
        const caps: u16 = switch (node) {
            .textarea, .input => Item.DEFAULT_UI_INPUT_CAPS,
            .link => Item.DEFAULT_UI_LINK_CAPS,
            else => Item.DEFAULT_UI_BUTTON_CAPS,
        };
        const value = switch (node) {
            .textarea, .input => self.state.fieldValue(node),
            .checkbox => if (self.state.fieldValue(node).len > 0) "[x]" else "[ ]",
            .select => |f| blk: {
                for (f.options) |o| if (std.mem.eql(u8, o.value, self.state.fieldValue(node))) break :blk o.label;
                break :blk "";
            },
            else => label,
        };
        var top = y;
        if (node == .textarea or node == .input or node == .select or node == .checkbox) {
            const required = switch (node) {
                inline .textarea, .input, .select, .checkbox => |f| f.required,
                else => unreachable,
            };
            const mark = if (required) @min(w / 3, dp(s.font_size) * self.scale) else 0;
            const lh = try self.paragraph(label, x, y, w - mark, s);
            if (mark > 0) _ = try self.paragraph("*", x + w - mark, y, mark, s);
            top += lh + @max(4, dp(s.gap));
        }
        if (self.paint and self.visible(top, bounds.height)) {
            const r: Rect = .{ x, top, w, bounds.height };
            try self.decorate(r, s, id);
            if (id != 0 and try self.target(id, label, caps, r)) {
                self.b.registerCursor(x, top, w, bounds.height, if (node == .textarea or node == .input) .text else .pointer);
                if (id == self.state.focus) try self.b.focusRing(x, top, w, bounds.height, dp(s.radius), self.focus_color);
                if (node == .link and !node.link.external and ui.pageFor(self.app, node.link.path) == self.state.page)
                    try self.b.rectId(x, top + bounds.height - 2, w, 2, rgba(s.foreground), rgba(s.foreground), 0, 1, id);
            }
        }
        const center = node == .submit or node == .link;
        const content_y = if (self.paint and center) top + (bounds.height - bounds.text_height) / 2 else top + pad;
        const text_h = try self.paragraph(value, x + pad, content_y, inner, s);
        bounds.text_height = text_h;
        bounds.height = @max(if (id != 0) @as(f32, 44) else 0, dp(s.min_height), 2 * pad + text_h);
        if (!self.paint and id != 0 and id == self.state.focus) self.reveal = @max(0, top + bounds.height + 8 - self.clip[1] - self.clip[3]);
        return top - y + bounds.height;
    }

    fn visible(self: *Frame, y: f32, h: f32) bool {
        return y + h > self.clip[1] and y < self.clip[1] + self.clip[3];
    }

    // Use the same atlas advances for measurement and painting. Always
    // consume a whole codepoint, even when a single glyph exceeds the column.
    fn paragraph(self: *Frame, s: Text, x: f32, y: f32, w: f32, r: ui.Resolved) !f32 {
        const style: atlas.TextStyle = .{ .px_height = self.px(dp(r.font_size)), .color = rgba(r.foreground), .weight = if (r.weight >= 700) .bold else if (r.weight >= 600) .semibold else if (r.weight >= 500) .medium else .regular };
        const line = style.lineHeightPx();
        var pos: usize = 0;
        var h: f32 = 0;
        while (pos < s.len) {
            const start = pos;
            var last_space = start;
            var width: f32 = 0;
            var prev: ?u21 = null;
            while (pos < s.len and s[pos] != '\n') {
                const step = atlas.decodeOneUtf8(s[pos..]);
                width += self.b.atlas.measureCodepointStep(prev, step.cp, style);
                if (width > w and pos > start) {
                    if (last_space > start) pos = last_space;
                    break;
                }
                pos += step.len;
                if (step.cp == ' ') last_space = pos;
                prev = step.cp;
            }
            if (self.paint and self.visible(y + h, line) and pos > start) {
                const remaining = @max(0, w - self.b.atlas.measureTextStyled(s[start..pos], style));
                const dx = switch (r.alignment) {
                    .start => 0,
                    .center => remaining / 2,
                    .end => remaining,
                };
                try self.b.emitTextStyled(s[start..pos], x + dx, y + h, style, .{ x, y + h, w, line });
            }
            if (pos < s.len and s[pos] == '\n') pos += 1;
            h += line;
        }
        if (s.len > 0 and s[s.len - 1] == '\n') h += line;
        return h;
    }

    fn target(self: *Frame, id: u32, label: Text, caps: u16, r: Rect) !bool {
        const hit = kit.intersectRects(self.clip, r);
        if (hit[2] <= 0 or hit[3] <= 0) return false;
        if (self.count == self.items.len) return error.TooManyActions;
        var end = @min(label.len, 64);
        while (end > 0 and end < label.len and label[end] & 0xc0 == 0x80) end -= 1;
        self.items[self.count] = Item.initWithCaps(id, label[0..end], caps, true, hit);
        self.count += 1;
        return true;
    }
};

test "native components responsive Postmark, focus and keyboard scroll" {
    const message = "A longer message that wraps at phone width and stays within the bounds of the card. ";
    const content: []const ui.Node = &.{ .{ .caption = "Today" }, .{ .title = "Welcome" }, .{ .text = message ++ message ++ message } };
    var app: ui.App = .{ .name = "Postmark", .navigation = &.{
        .{ .id = 1, .label = "Inbox", .path = "/index.html" },
        .{ .id = 2, .label = "Sent", .path = "/sent.html" },
        .{ .id = 3, .label = "Account", .path = "/account.html" },
    }, .pages = &.{
        .{ .path = "/", .title = "Inbox", .children = &.{ .{ .heading = "Inbox" }, .{ .card = content }, .{ .card = content } } },
        .{ .path = "/sent.html", .title = "Sent", .children = &.{.{ .heading = "Sent" }} },
        .{ .path = "/account.html", .title = "Account", .children = &.{.{ .heading = "Account" }} },
    }, .panel = &.{ .{ .title = "Compose" }, .{ .text = "New message" }, .{ .form = .{ .action = "/send", .children = &.{
        .{ .textarea = .{ .id = 4, .name = "message", .label = "Message", .required = true } },
        .{ .row = &.{ .{ .submit = .{ .id = 5, .label = "Draft", .name = "intent", .value = "draft", .validate = false } }, .{ .submit = .{ .id = 6, .label = "Send", .name = "intent", .value = "send" } } } },
    } } } } };
    const alloc = std.testing.allocator;
    const ga = try alloc.create(atlas.GlyphAtlas);
    defer alloc.destroy(ga);
    ga.initInPlace();
    const buf = try alloc.alloc(@import("instance.zig").Instance, 4096);
    defer alloc.free(buf);
    var actions = a11y.ActionSurface.init(1);
    var state: ui.State = .{};
    var b = kit.DrawBuilder.init(buf, &theme.DARK, ga);
    try draw(app, &state, try viewport.ViewportMetrics.desktop(1280, 800, 1), &b, &actions);
    try std.testing.expectEqual(6, actions.count);
    try std.testing.expect(actions.findById(4).?.rect[0] > 750);
    try std.testing.expectEqual(rgba(ui.resolve(app, .app, .{}).background), b.slice()[0].fill_rgba);
    try std.testing.expect(actions.findById(4).?.capabilities_mask == Item.DEFAULT_UI_INPUT_CAPS);
    app.tokens = .{ .paper = 0x161331ff, .ink = 0xefdcffff, .accent = 0xdf48baff };
    var vp: viewport.ViewportMetrics = .{ .width_dp = 390, .height_dp = 844, .safe_area = .{ .top = 44, .bottom = 34, .left = 8, .right = 8 } };
    b = kit.DrawBuilder.init(buf, &theme.LIGHT, ga);
    const first = try drawScrolled(app, &state, vp, &b, &actions, 0);
    try std.testing.expect(first.max_offset > 0 and actions.findById(1) != null);
    try std.testing.expectEqual(rgba(ui.resolve(app, .app, .{}).background), b.slice()[0].fill_rgba);
    try state.edit(app, 4, "First line\nRésumé");
    state.focus = 4;
    vp.height_dp = 540;
    vp.keyboard_inset = 280;
    b = kit.DrawBuilder.init(buf, &theme.LIGHT, ga);
    try draw(app, &state, vp, &b, &actions);
    try std.testing.expectEqual(4, actions.focused_action_id);
    // Exceed the textarea minimum so every extra line changes its hit bounds.
    const lines = "1\n2\n3\n4\n5\n6";
    const style = ui.resolve(app, .textarea, .{});
    const line = (atlas.TextStyle{ .px_height = style.font_size }).lineHeightPx();
    inline for (.{ lines, lines ++ "\n", lines ++ "\n\n" }, 6..) |value, count| {
        try state.edit(app, 4, value);
        b = kit.DrawBuilder.init(buf, &theme.LIGHT, ga);
        try draw(app, &state, vp, &b, &actions);
        const field = actions.findById(4).?;
        try std.testing.expect(field.focused);
        const height = 2 * dp(style.padding) + line * @as(f32, @floatFromInt(count));
        try std.testing.expectApproxEqAbs(height, field.rect[3], 0.001);
        try std.testing.expectEqual(4, b.hitTest(field.rect[0] + 20, field.rect[1] + height - 4).?);
    }
    try state.edit(app, 4, "First line\nRésumé");
    b = kit.DrawBuilder.init(buf, &theme.LIGHT, ga);
    const end = try drawScrolled(app, &state, vp, &b, &actions, 1e6);
    try std.testing.expectEqual(end.max_offset, end.offset);
    try std.testing.expect(actions.findById(1) == null);
    try std.testing.expect(actions.findById(5).?.rect[0] < actions.findById(6).?.rect[0]);
    for (actions.slice()) |item| {
        const r = item.rect;
        try std.testing.expect(r[0] >= 8 and r[1] >= 44 and r[0] + r[2] <= 382 and r[1] + r[3] <= 260);
        try std.testing.expectEqual(item.action_id, b.hitTest(r[0] + r[2] / 2, r[1] + r[3] / 2).?);
    }
    b = kit.DrawBuilder.init(buf[0..1], &theme.LIGHT, ga);
    try std.testing.expectError(error.BufferFull, draw(app, &state, vp, &b, &actions));
    try std.testing.expectEqual(0, b.clip_depth);
}

test "native components merge role, link and wrapper styles without changing identity" {
    const link: ui.Node = .{ .link = .{ .id = 17, .label = "Go", .path = "/", .style = .{ .background = 0xaaaaaaff, .radius = 13 } } };
    var nodes = [_]ui.Node{ui.styledRuntime(.{ .background = 0x112233ff, .alignment = .end }, &link)};
    const app: ui.App = .{
        .name = "Example",
        .navigation = &.{},
        .styles = &.{.{ .role = .link, .style = .{ .min_height = 68, .radius = 6, .border_width = 2, .border = 0xff00ffff } }},
        .pages = &.{.{ .title = "Home", .path = "/", .children = &.{.{ .card = &nodes }} }},
    };
    const alloc = std.testing.allocator;
    const ga = try alloc.create(atlas.GlyphAtlas);
    defer alloc.destroy(ga);
    ga.initInPlace();
    var buf: [256]@import("instance.zig").Instance = undefined;
    var actions = a11y.ActionSurface.init(1);
    const state: ui.State = .{ .focus = 17 };
    const vp = try viewport.ViewportMetrics.desktop(390, 844, 1);
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try draw(app, &state, vp, &b, &actions);
    const item = actions.findById(17).?.*;
    try std.testing.expect(item.focused and item.capabilities_mask == Item.DEFAULT_UI_LINK_CAPS);
    try std.testing.expectEqual(68, item.rect[3]);
    for (b.slice()) |inst| {
        if (inst.node_id != 17) continue;
        try std.testing.expectEqual(rgba(0x112233ff), inst.fill_rgba);
        try std.testing.expectEqual(13, inst.radii[0]);
        try std.testing.expectEqual(2, inst.border_width);
        break;
    } else return error.MissingLink;
    const previous = try alloc.dupe(@import("instance.zig").Instance, b.slice());
    defer alloc.free(previous);
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try draw(app, &state, vp, &b, &actions);
    try std.testing.expectEqual(item.node_incarnation, actions.findById(17).?.node_incarnation);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(previous), std.mem.sliceAsBytes(b.slice()));

    // A new frame can change decoration without reassigning the action.
    nodes[0] = ui.styledRuntime(.{ .background = 0xcc5522ff, .radius = 0, .border_width = 3, .border = 0x112233ff, .padding = 6, .alignment = .center }, &link);
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try draw(app, &state, vp, &b, &actions);
    try std.testing.expectEqual(item.node_incarnation, actions.findById(17).?.node_incarnation);
    for (b.slice()) |inst| {
        if (inst.node_id != 17) continue;
        try std.testing.expectEqual(rgba(0xcc5522ff), inst.fill_rgba);
        try std.testing.expectEqual(0, inst.radii[0]);
        try std.testing.expectEqual(3, inst.border_width);
        break;
    } else return error.MissingLink;
}

test "expanded disclosure summary uses its resolved foreground" {
    const t = std.testing;
    const app: ui.App = .{
        .name = "Example",
        .show_name = false,
        .styles = &.{.{ .role = .disclosure, .style = .{ .padding = 6, .foreground = 0x998877ff } }},
        .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
            ui.styled(.{ .foreground = 0x123456ff }, .{ .disclosure = .{ .summary = "Summary", .children = &.{} } }),
        } }},
    };
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    var buf: [256]@import("instance.zig").Instance = undefined;
    var actions = a11y.ActionSurface.init(1);
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try draw(app, &.{}, try viewport.ViewportMetrics.desktop(390, 844, 1), &b, &actions);
    for (b.slice()) |inst| if (std.mem.eql(f32, &inst.fill_rgba, &rgba(0x123456ff))) return;
    return error.MissingSummaryColor;
}
