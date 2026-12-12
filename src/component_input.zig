//! Native input for a validated component app. Publish actions in tab order,
//! using component IDs and logical coordinates. State owns focus and values.
const std = @import("std");
const ui = @import("components.zig");
const a11y = @import("a11y.zig");
const shell = @import("shell.zig");
const mobile = @import("mobile.zig");

const Kind = enum { field, command };

fn lookup(nodes: []const ui.Node, id: u32) ?Kind {
    for (nodes) |node| switch (node) {
        .styled => |s| if (lookup(s.child[0..1], id)) |kind| return kind,
        .card, .column, .row => |children| if (lookup(children, id)) |kind| return kind,
        .form => |form| if (lookup(form.children, id)) |kind| return kind,
        .textarea => |field| if (field.id == id) return .field,
        .link => |link| if (link.id == id) return .command,
        .submit => |button| if (button.id == id) return .command,
        else => {},
    };
    return null;
}

const Press = struct {
    id: u32,
    page: usize,
    surface: u32,
    generation: u64,
    incarnation: u64,
    touch: ?u32,
};

pub const Input = struct {
    app: ui.App,
    state: *ui.State,
    surface: *a11y.ActionSurface,
    press: ?Press = null,

    fn visible(self: Input, id: u32) ?Kind {
        if (id == 0 or self.state.page >= self.app.pages.len) return null;
        for (self.app.navigation) |link| if (link.id == id) return .command;
        return lookup(self.app.pages[self.state.page].children, id) orelse lookup(self.app.panel, id);
    }

    fn actionable(self: Input, item: *const a11y.ActionItem) bool {
        return switch (self.visible(item.action_id) orelse return false) {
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
        defer self.syncFocus();
        return self.state.activate(self.app, id);
    }

    /// Host Enter/Space or accessibility activation.
    pub fn activateFocused(self: *Input) !ui.Effect {
        const item = self.surface.findById(self.state.focus) orelse return .none;
        if (!self.actionable(item)) return .none;
        return self.activate(item.action_id);
    }

    fn tab(self: *Input, reverse: bool) void {
        self.press = null;
        const items = self.surface.items[0..self.surface.count];
        var index: usize = if (reverse) 0 else items.len -| 1;
        for (items, 0..) |item, i| if (item.action_id == self.state.focus) {
            index = i;
            break;
        };
        self.state.focus = 0;
        for (0..items.len) |_| {
            index = (index + (if (reverse) items.len - 1 else 1)) % items.len;
            const item = &items[index];
            if (item.canFocus() and self.visible(item.action_id) != null) {
                self.state.focus = item.action_id;
                break;
            }
        }
        self.syncFocus();
    }

    // null removes one UTF-8 scalar. Copy before edit because value borrows State.
    fn edit(self: Input, append: ?[]const u8) !ui.Effect {
        const id = self.state.focus;
        const item = self.surface.findById(id) orelse return .none;
        if (!item.canFocus() or self.visible(id) != .field) return .none;
        const old = self.state.value(id);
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
        switch (event) {
            .pointer_down => |p| if (p.button == 0) {
                self.press = self.hit(p.x, p.y, null);
            },
            .pointer_up => |p| if (p.button == 0) return self.release(p.x, p.y, null),
            .tab_key => |key| self.tab(key.shift),
            .text_input, .ime_commit, .clipboard_paste => |bytes| return self.edit(bytes),
            .backspace => return self.edit(null),
            .key_chord => |key| if (key.key == .backspace and key.mods == 0) return self.edit(null),
            .focus_changed => |change| if (!change.focused) {
                self.press = null;
            },
            .resize, .close_requested => self.press = null,
            else => {},
        }
        return .none;
    }

    /// Inject each raw contact once. A second finger cannot release the first.
    pub fn touch(self: *Input, device: *mobile.MobileState, point: mobile.TouchPoint) !ui.Effect {
        if (device.surface_id != self.surface.surface_id or
            (point.surface_id != 0 and point.surface_id != device.surface_id)) return .none;
        if (!device.shouldTick()) {
            self.press = null;
            return .none;
        }
        var active = false;
        for (device.touches) |slot| {
            if (slot.surface_id == device.surface_id and slot.touch_id == point.touch_id) active = true;
        }
        if (!device.injectTouch(point)) return error.InvalidTouch;
        switch (@as(mobile.TouchPhase, @fromBackingInt(@intCast(point.phase)))) {
            .began => if (device.active_touch_count == 1) {
                self.press = self.hit(point.logical_x, point.logical_y, point.touch_id);
            },
            .ended => if (active) return self.release(point.logical_x, point.logical_y, point.touch_id),
            .cancelled => if (self.press) |down| {
                if (down.touch == point.touch_id) self.press = null;
            },
            .moved => {},
        }
        return .none;
    }

    /// Drain after commitIme, before dispatching a change of focus.
    pub fn committedIme(self: *Input, device: *mobile.MobileState) !ui.Effect {
        if (device.surface_id != self.surface.surface_id or device.ime_committed_len == 0) return .none;
        defer _ = device.consumeCommittedIme(null);
        if (!device.shouldTick()) return .none;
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
