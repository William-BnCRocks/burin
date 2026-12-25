//! Native input for a validated component app. Hit testing uses published
//! actions in logical coordinates. Tab follows component order. State owns focus and values.
const std = @import("std");
const ui = @import("components.zig");
const a11y = @import("a11y.zig");
const shell = @import("shell.zig");
const mobile = @import("mobile.zig");
const control_lookup = @import("component_control.zig");

const Kind = enum { field, command };

const Controls = struct {
    state: *const ui.State,
    width: ?f32 = null,
    id: u32,
    kind: ?Kind = null,
    first: u32 = 0,
    last: u32 = 0,
    previous: ?u32 = null,
    next: ?u32 = null,

    fn add(self: *Controls, id: u32, kind: Kind) void {
        if (self.first == 0) self.first = id;
        if (id == self.id) {
            self.kind = kind;
            if (self.last != 0) self.previous = self.last;
        } else if (self.kind != null and self.next == null) {
            self.next = id;
        }
        self.last = id;
    }

    fn walk(self: *Controls, nodes: []const ui.Node) void {
        for (nodes) |raw| switch (raw.viewportContent(self.width) orelse continue) {
            .styled => unreachable,
            .card, .column, .row, .list, .list_row => |children| self.walk(children),
            .fragment => |f| self.walk(f.children),
            .form => |form| self.walk(form.children),
            inline .textarea, .input => |field| self.add(field.id, .field),
            .select => |field| if (field.options.len != 0) self.add(field.id, .command),
            .checkbox => |field| self.add(field.id, .command),
            // An identified summary is a command whose children exist only
            // while it is open. Anonymous children are always reachable.
            .disclosure => |d| {
                if (d.id != 0) self.add(d.id, .command);
                if (d.id == 0 or self.state.isOpen(d)) self.walk(d.children);
            },
            inline .link, .embed => |link| self.add(link.id, .command),
            inline .submit, .palette_button => |button| self.add(button.id, .command),
            else => {},
        };
    }
};

const drag_threshold: f32 = 8;

const Press = struct {
    id: u32,
    page: usize,
    surface: u32,
    generation: u64,
    incarnation: u64,
    touch: ?u32,
};

const Binding = struct {
    context: *anyopaque,
    checker: ?*anyopaque,
    dispatch: *const fn (Binding, *ui.State, u32) anyerror!?ui.App,
};

pub const Input = struct {
    app: ui.App,
    state: *ui.State,
    surface: *a11y.ActionSurface,
    press: ?Press = null,
    session: ?Binding = null,
    /// Borrowed for the lifetime of this input. Leave null without a command host.
    command_state: ?*ui.CommandState = null,
    /// Share with ui.draw.drawWithScroll. Redraw after consuming a wheel or drag.
    scroll_state: ?*ui.draw.ScrollState = null,
    pointer: ?[2]f32 = null,
    drag_contact: ?u32 = null,
    drag_page: usize = 0,
    drag_last_y: ?f32 = null,

    touch_x: f32 = 0,
    touch_y: f32 = 0,

    /// Borrow a stable ui.Session and its State. Draw input.app again after a
    /// handled submit. Rebind after resetting or dispatching outside this input.
    pub fn initSession(session: anytype, state: *ui.State, surface: *a11y.ActionSurface) Input {
        return initSessionChecked(session, state, surface, null);
    }

    /// Like initSession, also borrowing a stable checker pointer for the input's
    /// lifetime. Its pub fn check(*T, ui.App, *const ui.State) !void runs before
    /// commit. Draw into separate bounded storage, including a separate action
    /// surface. Never retain the candidate arguments or reenter the session.
    /// An error keeps the current view and actions available for retry.
    pub fn initSessionChecked(session: anytype, state: *ui.State, surface: *a11y.ActionSurface, checker: anytype) Input {
        const Adapter = struct {
            fn dispatch(binding: Binding, edits: *ui.State, id: u32) !?ui.App {
                const typed: @TypeOf(session) = @ptrCast(@alignCast(binding.context));
                if (@TypeOf(checker) == @TypeOf(null)) {
                    if (!try typed.dispatch(edits, id)) return null;
                } else {
                    const check: @TypeOf(checker) = @ptrCast(@alignCast(binding.checker.?));
                    if (!try typed.dispatchChecked(edits, id, check)) return null;
                }
                return typed.current();
            }
        };
        return .{
            .app = session.current(),
            .state = state,
            .surface = surface,
            .session = if (@TypeOf(session.*).dynamic) .{
                .context = session,
                .checker = checker,
                .dispatch = Adapter.dispatch,
            } else null,
        };
    }

    fn controls(self: Input, id: u32) Controls {
        var order: Controls = .{ .state = self.state, .id = id, .width = self.surface.component_width orelse self.state.viewport_width };
        if (self.state.page >= self.app.pages.len) return order;
        for (self.app.navigation) |link| order.add(link.id, .command);
        order.walk(self.app.pages[self.state.page].children);
        order.walk(self.app.panel);
        return order;
    }

    fn actionable(self: Input, item: *const a11y.ActionItem) bool {
        return switch (self.controls(item.action_id).kind orelse return false) {
            .field => item.canFocus(),
            .command => item.canInvoke(),
        };
    }

    fn hit(self: Input, x: f32, y: f32, contact: ?u32) ?Press {
        var i: usize = self.surface.count;
        while (i > 0) {
            i -= 1;
            const item = &self.surface.items[i];
            if (!item.containsPoint(x, y)) continue;
            if (!self.actionable(item)) return null;
            return .{ .id = item.action_id, .page = self.state.page, .surface = self.surface.surface_id, .generation = self.surface.generation, .incarnation = item.node_incarnation, .touch = contact };
        }
        return null;
    }

    fn release(self: *Input, x: f32, y: f32, contact: ?u32) !ui.Effect {
        const down = self.press orelse return .none;
        if (down.touch != contact) return .none;
        self.press = null;
        const up = self.hit(x, y, contact) orelse return .none;
        if (!std.meta.eql(down, up)) return .none;
        return self.activate(up.id);
    }

    fn syncFocus(self: Input) void {
        self.surface.focusById(self.state.focus) catch self.surface.clearFocus();
    }

    fn activate(self: *Input, id: u32) !ui.Effect {
        self.press = null;
        if (self.session) |binding| {
            const target = control_lookup.target(self.app, self.state.page, id, self.state.viewport_width);
            if (target) |control| if (control.node == .submit) {
                const form = control.form orelse return error.MissingForm;
                if (control.node.submit.validate and self.state.required(form.children) != null) {
                    // State owns validation focus, including hidden fields.
                    defer self.syncFocus();
                    return self.state.activate(self.app, id);
                }
                if (try binding.dispatch(binding, self.state, id)) |app| {
                    self.app = app;
                    if (self.command_state) |commands| {
                        commands.* = .{ .native_projection = commands.native_projection };
                        commands.resize(app, self.state, self.state.viewport_width);
                    }
                    self.drag_contact = null;
                    // A new view can reuse every action ID and rectangle.
                    self.surface.publish(&.{});
                    return .none;
                }
            };
        }
        defer self.syncFocus();
        if (self.state.isPaletteButton(self.app, id)) {
            const commands = self.command_state orelse return .none;
            _ = commands.event(self.app, self.state, 1, id, "");
            return .none;
        }
        return self.state.activate(self.app, id);
    }

    /// Host Enter/Space or accessibility activation.
    pub fn activateFocused(self: *Input) !ui.Effect {
        if (self.surface.component_width) |w| self.state.setViewportWidth(self.app, w);
        const item = self.surface.findById(self.state.focus) orelse return .none;
        if (!self.actionable(item)) return .none;
        return self.activate(item.action_id);
    }

    fn tab(self: *Input, reverse: bool) void {
        self.press = null;
        const order = self.controls(self.state.focus);
        self.state.focus = if (reverse) order.previous orelse order.last else order.next orelse order.first;
        self.syncFocus();
    }

    // null removes one UTF-8 scalar. Copy before edit because value borrows State.
    fn edit(self: Input, append: ?[]const u8) !ui.Effect {
        const id = self.state.focus;
        if (self.controls(id).kind != .field) return .none;
        const old = self.state.currentValue(self.app, id);
        var buf: [shell.MAX_CLIPBOARD_BYTES]u8 = undefined;
        var n = old.len;
        if (append) |bytes| {
            if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
            if (n > buf.len or bytes.len > buf.len - n) return error.TextTooLong;
            @memcpy(buf[n..][0..bytes.len], bytes);
            n += bytes.len;
        } else {
            if (n == 0) return .none;
            n -= 1;
            while (n > 0 and old[n] & 0xc0 == 0x80) n -= 1;
            if (n > buf.len) return error.TextTooLong;
        }
        const keep = @min(old.len, n);
        @memcpy(buf[0..keep], old[0..keep]);
        try self.state.edit(self.app, id, buf[0..n]);
        self.syncFocus();
        return .none;
    }

    pub fn desktop(self: *Input, event: shell.DesktopEvent) !ui.Effect {
        if (self.surface.component_width) |w| self.state.setViewportWidth(self.app, w);
        switch (event) {
            .pointer_move => |p| self.pointer = .{ p.x, p.y },
            .scroll_wheel => |s| if (self.scroll_state) |scrolls| {
                if (scrolls.page != self.state.page) return .none;
                const moved = if (s.node_id != 0 and scrolls.get(s.node_id) != null)
                    scrolls.scrollBy(s.node_id, s.dy)
                else if (self.pointer) |p|
                    scrolls.scrollAt(p[0], p[1], s.dy)
                else if (self.surface.findById(s.node_id)) |item|
                    scrolls.scrollAt(item.rect[0], item.rect[1], s.dy)
                else
                    scrolls.scrollBy(0, s.dy);
                if (moved) self.press = null;
            },
            .pointer_down => |p| if (p.button == 0) {
                self.pointer = .{ p.x, p.y };
                self.press = self.hit(p.x, p.y, null);
            },
            .pointer_up => |p| if (p.button == 0) {
                self.pointer = .{ p.x, p.y };
                return self.release(p.x, p.y, null);
            },
            .tab_key => |key| self.tab(key.shift),
            .text_input, .ime_commit, .clipboard_paste => |bytes| return self.edit(bytes),
            .backspace => return self.edit(null),
            .key_chord => |key| if (key.key == .backspace and key.mods == 0) return self.edit(null),
            .focus_changed => |change| if (!change.focused) {
                self.press = null;
            },
            .resize, .close_requested => {
                self.press = null;
                self.pointer = null;
            },
            else => {},
        }
        return .none;
    }

    /// Inject each raw contact once. A second finger cannot release the first.
    pub fn touch(self: *Input, device: *mobile.MobileState, point: mobile.TouchPoint) !ui.Effect {
        if (self.surface.component_width) |w| self.state.setViewportWidth(self.app, w);
        if (device.surface_id != self.surface.surface_id or
            (point.surface_id != 0 and point.surface_id != device.surface_id)) return .none;
        if (!device.shouldTick()) {
            self.drag_contact = null;
            self.press = null;
            return .none;
        }
        // A move can allocate a new slot after lifecycle cleanup.
        if (self.press) |down| {
            if (down.touch) |tracked| {
                for (device.touches) |slot| {
                    if (slot.surface_id == device.surface_id and slot.touch_id == tracked) break;
                } else self.press = null;
            }
        }
        if (self.drag_contact) |tracked| {
            for (device.touches) |slot| {
                if (slot.surface_id == device.surface_id and slot.touch_id == tracked) break;
            } else self.drag_contact = null;
        }
        if (!device.injectTouch(point)) return error.InvalidTouch;
        const phase: mobile.TouchPhase = @fromBackingInt(@intCast(point.phase));
        const x = point.logical_x;
        const y = point.logical_y;
        if (phase == .began) {
            if (device.active_touch_count == 1) {
                self.drag_contact = point.touch_id;
                self.drag_page = self.state.page;
                self.drag_last_y = null;
                self.press = self.hit(x, y, point.touch_id);
                self.touch_x = x;
                self.touch_y = y;
            }
            return .none;
        }
        if (self.drag_contact == point.touch_id) {
            if (phase == .cancelled or phase == .ended) self.drag_contact = null;
            if (self.scroll_state) |scrolls| {
                if (phase != .cancelled and scrolls.page == self.state.page and self.drag_page == self.state.page and
                    (self.drag_last_y != null or @abs(y - self.touch_y) > drag_threshold))
                {
                    self.press = null;
                    _ = scrolls.scrollAt(self.touch_x, self.touch_y, (self.drag_last_y orelse self.touch_y) - y);
                    self.drag_last_y = y;
                    return .none;
                }
            }
        }
        const down = self.press orelse return .none;
        if (down.touch != point.touch_id) return .none;
        const dx = x - self.touch_x;
        const dy = y - self.touch_y;
        if (phase == .cancelled or dx * dx + dy * dy > drag_threshold * drag_threshold) {
            self.press = null;
        } else if (phase == .ended) {
            return self.release(x, y, point.touch_id);
        } else if (!std.meta.eql(self.press, self.hit(x, y, point.touch_id))) {
            self.press = null;
        }
        return .none;
    }

    /// Drain after commitIme, before dispatching a change of focus.
    pub fn committedIme(self: *Input, device: *mobile.MobileState) !ui.Effect {
        if (self.surface.component_width) |w| self.state.setViewportWidth(self.app, w);
        if (device.surface_id != self.surface.surface_id or device.ime_committed_len == 0) return .none;
        if (!device.shouldTick()) return .none;
        defer _ = device.consumeCommittedIme(null);
        return self.edit(device.imeCommittedSlice());
    }
};

const example: ui.App = .{
    .name = "Test",
    .navigation = &.{.{ .id = 1, .label = "Next", .path = "/next.html" }},
    .pages = &.{
        .{ .path = "/index.html", .title = "Home", .children = &.{.{ .form = .{ .action = "/post", .children = &.{
            .{ .textarea = .{ .id = 2, .name = "note", .label = "Body", .required = true } },
            .{ .submit = .{ .id = 3, .label = "Save", .name = "send", .value = "yes" } },
        } } }} },
        .{ .path = "/next.html", .title = "Next", .children = &.{} },
    },
};
const actions = [_]a11y.ActionItem{
    .init(1, "Next", true, .{ 0, 0, 10, 10 }),
    .initWithCaps(2, "Body", a11y.ActionItem.DEFAULT_UI_INPUT_CAPS, true, .{ 20, 0, 10, 10 }),
    .init(3, "Save", true, .{ 40, 0, 10, 10 }),
};

test "component input matches presses and rejects stale generation and hidden fields" {
    var state: ui.State = .{};
    var surface = a11y.ActionSurface.init(1);
    surface.publish(&actions);
    var input: Input = .{ .app = example, .state = &state, .surface = &surface };
    const down: shell.DesktopEvent = .{ .pointer_down = .{ .x = 5, .y = 5, .button = 0 } };
    const up: shell.DesktopEvent = .{ .pointer_up = .{ .x = 5, .y = 5, .button = 0 } };
    _ = try input.desktop(down);
    _ = try input.desktop(.{ .pointer_up = .{ .x = 25, .y = 5, .button = 0 } });
    try std.testing.expect(state.focus == 0 and state.page == 0);
    _ = try input.desktop(down);
    surface.publish(actions[0..2]);
    try std.testing.expect(try input.desktop(up) == .none);
    _ = try input.desktop(down);
    try std.testing.expect(try input.desktop(up) == .navigate);
    _ = try input.desktop(.{ .pointer_down = .{ .x = 25, .y = 5, .button = 0 } });
    _ = try input.desktop(.{ .pointer_up = .{ .x = 25, .y = 5, .button = 0 } });
    try std.testing.expect(state.focus == 0 and state.page == 1);
}

test "component input keyboard and mobile share focus and committed text" {
    var state: ui.State = .{};
    var surface = a11y.ActionSurface.init(1);
    surface.publish(&actions);
    var input: Input = .{ .app = example, .state = &state, .surface = &surface };
    var device: mobile.MobileState = .{};
    const point: mobile.TouchPoint = .{ .logical_x = 25, .logical_y = 5 };
    var end = point;
    end.phase = @backingInt(mobile.TouchPhase.cancelled);
    _ = try input.touch(&device, point);
    _ = try input.touch(&device, end);
    try std.testing.expectEqual(0, state.focus);
    end.phase = @backingInt(mobile.TouchPhase.ended);
    _ = try input.touch(&device, point);
    _ = try input.touch(&device, end);
    try std.testing.expectEqual(2, state.focus);
    _ = try input.desktop(.{ .tab_key = .{ .shift = false } });
    try std.testing.expectError(error.Required, input.activateFocused());
    state.focus = 0;
    _ = try input.desktop(.{ .tab_key = .{ .shift = true } });
    _ = try input.desktop(.{ .tab_key = .{ .shift = true } });
    try std.testing.expectEqual(2, state.focus);
    _ = try input.desktop(.{ .text_input = "a🙂" });
    _ = try input.desktop(.backspace);
    try std.testing.expect(device.commitIme("界"));
    _ = try input.committedIme(&device);
    _ = try input.committedIme(&device);
    try std.testing.expectEqualStrings("a界", state.value(2));
}

test "component input tabs through clipped controls and retains paused IME" {
    var app = example;
    app.panel = &.{.{ .column = &.{.{ .styled = .{ .style = .{}, .child = &.{ .row = &.{.{ .link = .{ .id = 4, .label = "Home", .path = "/index.html" } }} } } }} }};
    var state: ui.State = .{};
    var surface = a11y.ActionSurface.init(1);
    surface.publish(actions[2..]);
    var input: Input = .{ .app = app, .state = &state, .surface = &surface };
    for ([_]u32{ 1, 2, 3, 4, 1 }) |id| {
        _ = try input.desktop(.{ .tab_key = .{ .shift = false } });
        try std.testing.expectEqual(id, state.focus);
    }
    for ([_]u32{ 4, 3, 2 }) |id| {
        _ = try input.desktop(.{ .tab_key = .{ .shift = true } });
        try std.testing.expectEqual(id, state.focus);
    }
    _ = try input.desktop(.{ .text_input = "a🙂" });
    _ = try input.desktop(.backspace);
    var device: mobile.MobileState = .{};
    try std.testing.expect(device.commitIme("界"));
    try std.testing.expect(device.setLifecycle(@backingInt(mobile.LifecycleState.background)));
    _ = try input.committedIme(&device);
    try std.testing.expectEqualStrings("a", state.value(2));
    try std.testing.expect(device.setLifecycle(@backingInt(mobile.LifecycleState.foreground)));
    _ = try input.committedIme(&device);
    _ = try input.committedIme(&device);
    try std.testing.expectEqualStrings("a界", state.value(2));
    state.page = 1;
    _ = try input.desktop(.{ .text_input = "ignored" });
    try std.testing.expectEqualStrings("a界", state.value(2));
    input.tab(true);
    try std.testing.expectEqual(4, state.focus);
    input.tab(true);
    try std.testing.expectEqual(1, state.focus);
}

fn testContact(id: u32, phase: mobile.TouchPhase, x: f32) mobile.TouchPoint {
    return .{ .touch_id = id, .phase = @backingInt(phase), .logical_x = x, .logical_y = 5 };
}

test "component input touch cannot revive a lost contact or a cancelled drag" {
    var state: ui.State = .{};
    var surface = a11y.ActionSurface.init(1);
    surface.publish(&.{.init(1, "Next", true, .{ 0, 0, 100, 10 })});
    var input: Input = .{ .app = example, .state = &state, .surface = &surface };
    var device: mobile.MobileState = .{};
    const begin = testContact(1, .began, 5);
    const end = testContact(1, .ended, 5);
    _ = try input.touch(&device, begin);
    try std.testing.expect(device.setLifecycle(@backingInt(mobile.LifecycleState.low_memory)));
    _ = try input.touch(&device, testContact(1, .moved, 5));
    try std.testing.expect(try input.touch(&device, end) == .none);

    for ([_]f32{ -1, 30 }) |x| {
        _ = try input.touch(&device, begin);
        _ = try input.touch(&device, testContact(1, .moved, x));
        _ = try input.touch(&device, testContact(1, .moved, 5));
        try std.testing.expect(try input.touch(&device, end) == .none);
    }
    _ = try input.touch(&device, begin);
    try std.testing.expect(try input.touch(&device, testContact(1, .ended, 30)) == .none);
    _ = try input.touch(&device, begin);
    surface.publish(&actions);
    try std.testing.expect(try input.touch(&device, end) == .none);

    _ = try input.touch(&device, begin);
    _ = try input.touch(&device, testContact(2, .began, 5));
    _ = try input.touch(&device, testContact(2, .moved, 50));
    _ = try input.touch(&device, testContact(2, .ended, 5));
    _ = try input.touch(&device, testContact(1, .moved, 6));
    try std.testing.expect(try input.touch(&device, end) == .navigate);
}

test "stacked layouts use the rendered range for Tab, stale hits and password lifetime" {
    const t = std.testing;
    const form: ui.Node = .{ .form = .{ .action = "/", .children = &.{
        .{ .input = .{ .id = 2, .name = "p", .label = "Field", .kind = .password, .required = true } },
        .{ .submit = .{ .id = 3, .label = "Save", .name = "go", .value = "1" } },
    } } };
    // The outer layout controls the whole form. The inner range is shadowed.
    const section = comptime ui.arrange(.{ .visible_below = 500 }, .{ .column = &.{form} });
    const app: ui.App = .{ .name = "Test", .pages = &.{.{ .path = "/", .title = "Home", .children = &.{
        .{ .link = .{ .id = 1, .label = "Home", .path = "/" } },
        ui.arrange(.{ .visible_from = 500 }, ui.styled(.{}, section)),
        .{ .link = .{ .id = 4, .label = "Help", .path = "/" } },
    } }} };
    try ui.validate(app);
    var state: ui.State = .{};
    var surface = a11y.ActionSurface.init(1);
    const visible_actions = actions ++ [_]a11y.ActionItem{.init(4, "Help", true, .{ 60, 0, 10, 10 })};
    surface.publish(&visible_actions);
    var input: Input = .{ .app = app, .state = &state, .surface = &surface };
    surface.component_width = 500;
    for ([_]u32{ 1, 2, 3 }) |id| {
        _ = try input.desktop(.{ .tab_key = .{ .shift = false } });
        try t.expectEqual(id, state.focus);
    }
    try t.expectError(error.Required, input.activateFocused());
    try state.edit(app, 2, "sample");
    surface.component_width = 499;
    _ = try input.desktop(.{ .pointer_down = .{ .x = 25, .y = 5, .button = 0 } });
    _ = try input.desktop(.{ .pointer_up = .{ .x = 25, .y = 5, .button = 0 } });
    try t.expectEqual(0, state.focus);
    for ([_]u32{ 4, 1, 4 }) |id| {
        _ = try input.desktop(.{ .tab_key = .{ .shift = true } });
        try t.expectEqual(id, state.focus);
    }
    try t.expectEqualStrings("sample", state.value(2));
    _ = try state.activate(app, 1);
    state.setViewportWidth(app, null);
    try t.expectEqualStrings("", state.currentValue(app, 2));
}

test "a wheel naming a dormant scrollport scrolls the pane under the pointer" {
    const t = std.testing;
    const kit = @import("kit.zig");
    const atlas = @import("atlas.zig");
    const viewport = @import("viewport.zig");
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    const links = comptime blk: {
        var nodes: [6]ui.Node = undefined;
        for (&nodes, 0..) |*node, i| node.* = .{ .link = .{ .id = 10 + i, .path = "/", .label = "Open" } };
        break :blk nodes;
    };
    const pane: ui.Layout = .{ .scroll = true, .height = .{ .fixed = 100 } };
    const narrow = comptime ui.arrange(.{ .visible_below = 500, .scroll = true, .scroll_id = 90, .height = .{ .fixed = 100 } }, .{ .column = links[0..3] });
    const app: ui.App = .{ .name = "Wheel", .show_name = false, .pages = &.{.{ .path = "/", .title = "Home", .children = &.{
        narrow, comptime ui.arrange(pane, .{ .column = links[3..] }),
    } }} };
    var buf: [512]@import("instance.zig").Instance = undefined;
    var surface = a11y.ActionSurface.init(1);
    var scrolls: ui.draw.ScrollState = .{};
    var state: ui.State = .{};
    var input: Input = .{ .app = app, .state = &state, .surface = &surface, .scroll_state = &scrolls };
    const wheel = shell.DesktopEvent{ .scroll_wheel = .{ .dy = 20, .dx = 0, .vx = 0, .vy = 0, .node_id = 90 } };
    for ([_]f32{ 390, 610, 390 }, 0..) |width, step| {
        var b = kit.DrawBuilder.init(&buf, &@import("theme.zig").LIGHT, ga);
        _ = try ui.draw.drawWithScroll(app, &state, try viewport.ViewportMetrics.desktop(width, 600, 1), &b, &surface, &scrolls);
        switch (step) {
            0 => {
                _ = try input.desktop(wheel);
                try t.expectEqual(20, scrolls.get(90).?.offset);
            },
            1 => {
                try t.expect(scrolls.get(90) == null);
                const clip = scrolls.entries[0].clip;
                _ = try input.desktop(.{ .pointer_move = .{ .x = clip[0] + 1, .y = clip[1] + 1 } });
                _ = try input.desktop(wheel);
                try t.expectEqual(20, scrolls.entries[0].scroll.offset);
            },
            2 => {
                try t.expectEqual(20, scrolls.get(90).?.offset);
                try t.expectEqual(20, scrolls.entries[1].scroll.offset);
            },
            else => unreachable,
        }
    }
}

test "identified disclosures operate through Tab, pointer, Enter and touch" {
    const t = std.testing;
    const app: ui.App = .{ .name = "Test", .pages = &.{.{ .path = "/", .title = "Home", .children = &.{
        .{ .disclosure = .{ .id = 1, .summary = "More", .children = &.{
            .{ .link = .{ .id = 2, .label = "Inner", .path = "/" } },
            .{ .disclosure = .{ .id = 4, .summary = "Nested", .children = &.{.{ .link = .{ .id = 5, .label = "Deep", .path = "/" } }} } },
        } } },
        .{ .link = .{ .id = 3, .label = "After", .path = "/" } },
        .{ .disclosure = .{ .summary = "Legacy", .children = &.{.{ .link = .{ .id = 6, .label = "Old", .path = "/" } }} } },
    } }} };
    try ui.validate(app);
    const caps = a11y.ActionItem.DEFAULT_UI_TOGGLE_CAPS;
    // A stale frame can still publish hidden descendants.
    const frame = [_]a11y.ActionItem{
        .initWithCaps(1, "More", caps, true, .{ 0, 0, 10, 10 }),
        .init(2, "Inner", true, .{ 0, 20, 10, 10 }),
        .initWithCaps(4, "Nested", caps, true, .{ 0, 40, 10, 10 }),
        .init(5, "Deep", true, .{ 0, 60, 10, 10 }),
        .init(3, "After", true, .{ 0, 80, 10, 10 }),
        .init(6, "Old", true, .{ 0, 100, 10, 10 }),
    };
    var state: ui.State = .{};
    var surface = a11y.ActionSurface.init(1);
    surface.publish(&frame);
    var input: Input = .{ .app = app, .state = &state, .surface = &surface };
    const More: ui.Disclosure = .{ .id = 1, .summary = "More", .children = &.{} };
    const Nested: ui.Disclosure = .{ .id = 4, .summary = "Nested", .children = &.{} };
    const tab: shell.DesktopEvent = .{ .tab_key = .{ .shift = false } };
    // Closed: the summary, then the next visible control. The anonymous
    // disclosure keeps its always-reachable children.
    for ([_]u32{ 1, 3, 6, 1 }) |id| {
        _ = try input.desktop(tab);
        try t.expectEqual(id, state.focus);
    }
    // Hidden descendants neither take a click nor a press.
    _ = try input.desktop(.{ .pointer_down = .{ .x = 5, .y = 25, .button = 0 } });
    try t.expect(try input.desktop(.{ .pointer_up = .{ .x = 5, .y = 25, .button = 0 } }) == .none);
    try t.expectEqual(1, state.focus);
    // Enter opens the focused summary and Tab enters it, past a closed child.
    try t.expect(try input.activateFocused() == .none);
    try t.expect(state.isOpen(More) and surface.focused_action_id == 1);
    for ([_]u32{ 2, 4, 3 }) |id| {
        _ = try input.desktop(tab);
        try t.expectEqual(id, state.focus);
    }
    // A pointer click on the summary closes it.
    _ = try input.desktop(.{ .pointer_down = .{ .x = 5, .y = 5, .button = 0 } });
    _ = try input.desktop(.{ .pointer_up = .{ .x = 5, .y = 5, .button = 0 } });
    try t.expect(!state.isOpen(More) and state.focus == 1);
    // A touch tap reopens it, and a nested summary is reachable again.
    var device: mobile.MobileState = .{};
    var touch: mobile.TouchPoint = .{ .logical_x = 5, .logical_y = 5 };
    _ = try input.touch(&device, touch);
    touch.phase = @backingInt(mobile.TouchPhase.ended);
    _ = try input.touch(&device, touch);
    try t.expect(state.isOpen(More));
    touch = .{ .logical_x = 5, .logical_y = 45, .touch_id = 2 };
    _ = try input.touch(&device, touch);
    touch.phase = @backingInt(mobile.TouchPhase.ended);
    _ = try input.touch(&device, touch);
    try t.expect(state.isOpen(Nested) and state.focus == 4);
    _ = try input.desktop(tab);
    try t.expectEqual(5, state.focus);
}
