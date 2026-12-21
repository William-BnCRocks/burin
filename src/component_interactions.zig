//! Shared command reducer. The app owns descriptors. State retains only values
//! and stable IDs, never references into a previous component tree.
const std = @import("std");
const ui = @import("components.zig");
const commands = @import("component_commands.zig");
const overlays = @import("component_overlays.zig");
const keymap = @import("keymap.zig");
const fuzzy = @import("fuzzy.zig");
const Text = []const u8;

pub const Binding = struct { key: u8, mods: u8 = 2 };
pub const Command = struct {
    id: u32,
    title: Text,
    shortcut: Text = "",
    binding: ?Binding = null,
    enabled: bool = true,
    action: union(enum) {
        activate: u32,
        toast: struct { title: Text, detail: Text = "", ttl_ms: u32 = 3000, severity: @import("toast.zig").Severity = .info },
        popover: struct { title: Text, body: Text = "", anchor: u32 = 0, items: []const u32 = &.{} },
    },
};

fn find(app: ui.App, id: u32) ?Command {
    for (app.commands) |c| if (c.id == id) return c;
    return null;
}
fn key(k: u8) ?keymap.KeyCode {
    return switch (k) {
        'a'...'z' => @fromBackingInt(@intCast(k - 'a' + 1)),
        '0'...'9' => @fromBackingInt(@intCast(k - '0' + 30)),
        else => null,
    };
}
fn valid(s: Text, cap: usize) bool {
    return s.len <= cap and std.unicode.utf8ValidateSlice(s) and std.mem.findScalar(u8, s, 0) == null;
}
pub fn validate(app: ui.App) !void {
    if (app.commands.len == 0) return;
    if (app.commands.len > fuzzy.MAX_COMMANDS or app.command_label.len == 0 or !valid(app.command_label, 256)) return error.InvalidCommand;
    for (app.commands, 0..) |c, i| {
        if (c.id == 0 or c.title.len == 0 or !valid(c.title, 48) or !valid(c.shortcut, 16)) return error.InvalidCommand;
        if (c.binding) |b| {
            if (key(b.key) == null or b.mods & 14 == 0 or b.mods & ~keymap.MOD_MASK != 0) return error.InvalidShortcut;
            if (app.palette_key) |k| if (b.key == k and (b.mods == 2 or b.mods == 8)) return error.DuplicateShortcut;
        }
        for (app.commands[0..i]) |other| {
            if (c.id == other.id) return error.DuplicateCommand;
            if (c.binding != null and std.meta.eql(c.binding, other.binding)) return error.DuplicateShortcut;
        }
        switch (c.action) {
            .activate => |id| {
                for (0..app.pages.len) |page| {
                    if (ui.State.activationVisibility(app, page, id) != null) break;
                } else return error.UnknownControl;
            },
            .toast => |t| if (t.ttl_ms == 0 or t.title.len == 0 or !valid(t.title, 36) or !valid(t.detail, 48)) return error.InvalidNotification,
            .popover => |p| {
                if (p.title.len == 0 or !valid(p.title, 256) or !valid(p.body, 4096) or p.items.len > fuzzy.MAX_COMMANDS) return error.InvalidPopover;
                for (p.items) |id| if (find(app, id) == null) return error.UnknownCommand;
            },
        }
    }
    if (app.palette_key) |k| if (key(k) == null) return error.InvalidShortcut;
}

pub const State = struct {
    mode: u32 = 0,
    page: usize = 0,
    selected: u32 = 0,
    // A projection can temporarily remove the row. Keep its identity while
    // exposing the result count as the no-selection index.
    selected_id: u32 = 0,
    // Only a search with no matches may acquire its first selection on resize.
    awaiting_match: bool = false,
    opener: u32 = 0,
    popup: u32 = 0,
    activation: u32 = 0,
    query: [256]u8 = undefined,
    query_len: usize = 0,
    ids: [fuzzy.MAX_COMMANDS]u32 = undefined,
    count: u32 = 0,
    // Canvas and native widgets always render anonymous disclosure children.
    native_projection: bool = false,
    // Native projections own identified disclosure state, so their closed
    // targets are disabled regardless of host reports. Refreshed from the
    // component state on every event and resize.
    closed: [fuzzy.MAX_COMMANDS]u32 = undefined,
    closed_count: usize = 0,
    viewport_width: ?f32 = null,
    visibility: [fuzzy.MAX_COMMANDS]struct { target: u32, visible: bool } = undefined,
    visibility_count: usize = 0,
    announcement: ?overlays.Announcement = null,
    notices: overlays.Notifications = .{},
    message: [86]u8 = undefined,
    message_len: usize = 0,

    fn popupSpec(self: *const State, app: ui.App) ?Command {
        const c = find(app, self.popup) orelse return null;
        return if (self.mode == 2 and c.action == .popover) c else null;
    }
    fn results(self: *const State, app: ui.App) []const u32 {
        if (self.popupSpec(app)) |c| return c.action.popover.items;
        return if (self.mode == 1) self.ids[0..self.count] else &.{};
    }
    fn item(self: *const State, app: ui.App, index: u32) ?Command {
        const ids = self.results(app);
        return if (index < ids.len) find(app, ids[index]) else null;
    }
    pub fn get(self: *const State, app: ui.App, kind: u32, index: u32) u32 {
        const notices = self.notices.items();
        return switch (kind) {
            0 => @intFromBool(app.commands.len != 0),
            1 => self.mode,
            2 => @intCast(self.results(app).len),
            3 => self.selected,
            4 => if (self.item(app, index)) |c| @intFromBool(self.enabled(app, c)) else 0,
            5 => if (notices.len > 0) notices[0].id else 0,
            6 => @intFromBool(notices.len > 0 and notices[0].severity == .alert),
            7 => if (self.popupSpec(app)) |c| c.action.popover.anchor else 0,
            8 => if (notices.len > 0) self.notices.remaining_ms[0] else 0,
            9 => self.opener,
            10 => self.activation,
            11 => if (self.announcement) |a| a.id else 0,
            12 => @intFromBool(self.announcement != null and self.announcement.?.urgent),
            13 => @intCast(app.commands.len),
            14 => if (index < app.commands.len and app.commands[index].action == .activate) app.commands[index].action.activate else 0,
            15 => if (self.item(app, index)) |c| c.id else 0,
            else => 0,
        };
    }
    pub fn text(self: *const State, app: ui.App, kind: u32, index: u32) Text {
        return switch (kind) {
            0 => app.command_label,
            1 => if (self.popupSpec(app)) |c| c.action.popover.title else app.command_label,
            2 => if (self.item(app, index)) |c| c.title else "",
            3 => if (self.item(app, index)) |c| c.shortcut else "",
            4 => self.message[0..self.message_len],
            5 => if (self.popupSpec(app)) |c| c.action.popover.body else "",
            6 => self.query[0..self.query_len],
            7 => if (self.announcement) |*a| a.text[0..a.len] else "",
            else => "",
        };
    }
    fn outsideViewport(self: *const State, app: ui.App, c: Command) bool {
        if (self.viewport_width == null or c.action != .activate) return false;
        const id = c.action.activate;
        return ui.State.activationVisibility(app, self.page, id) != null and
            ui.State.activationVisibilityAt(app, self.page, id, self.viewport_width) == null;
    }

    pub fn resize(self: *State, app: ui.App, state: *ui.State, width: ?f32) void {
        if (width) |w| if (!std.math.isFinite(w) or w <= 0) return;
        state.setViewportWidth(app, width);
        const page_changed = self.page != state.page;
        if (self.viewport_width == width and !page_changed) return self.sync(app, state);
        self.disclose(app, state);
        const old_width = self.viewport_width;
        self.viewport_width = width;
        self.page = state.page;
        if (page_changed) self.visibility_count = 0 else self.keepProjectedReports(app, old_width);
        if (self.activation != 0 and !state.hasControl(app, self.activation)) self.activation = 0;
        if (self.opener != 0 and !state.hasControl(app, self.opener)) self.opener = 0;
        if (page_changed) {
            self.selected_id = 0;
            self.awaiting_match = false;
        }
        if (self.mode == 1) {
            _ = self.rebuild(app, self.query[0..self.query_len]);
            if (self.awaiting_match) return self.selectNext(app, 0, false);
        }
        self.restoreSelection(app);
    }

    /// A width-only change keeps host reports for targets projected at both
    /// widths. A target that leaves or enters the projection is rebuilt in
    /// its declared state, so its report no longer applies.
    fn keepProjectedReports(self: *State, app: ui.App, old_width: ?f32) void {
        var kept: usize = 0;
        for (self.visibility[0..self.visibility_count]) |report| {
            if (ui.State.activationVisibilityAt(app, self.page, report.target, old_width) == null or
                ui.State.activationVisibilityAt(app, self.page, report.target, self.viewport_width) == null) continue;
            self.visibility[kept] = report;
            kept += 1;
        }
        self.visibility_count = kept;
    }

    /// Apply identified disclosure state after the component state changes.
    pub fn sync(self: *State, app: ui.App, state: *const ui.State) void {
        self.disclose(app, state);
        if (self.native_projection and self.opener != 0 and !state.hasControl(app, self.opener)) self.opener = 0;
        self.restoreSelection(app);
    }

    // Native hosts know which controls are mounted even before the first
    // resize. An unbounded web host owns its disclosure state in the DOM.
    fn acceptsFocus(self: *const State, app: ui.App, state: *const ui.State, id: u32) bool {
        return id == 0 or (!self.native_projection and state.viewport_width == null) or state.hasControl(app, id);
    }

    fn restoreSelection(self: *State, app: ui.App) void {
        if (self.mode == 0) return;
        const ids = self.results(app);
        // A popover can name the same command more than once. Keep the
        // current occurrence while it still names the selected command.
        const previous = self.selected;
        self.selected = @intCast(ids.len);
        if (self.selected_id == 0) return;
        const index = if (previous < ids.len and ids[previous] == self.selected_id)
            previous
        else
            std.mem.findScalar(u32, ids, self.selected_id) orelse return;
        if (self.get(app, 4, @intCast(index)) != 0) self.selected = @intCast(index);
    }
    fn disclose(self: *State, app: ui.App, state: *const ui.State) void {
        self.closed_count = 0;
        if (!self.native_projection or app.commands.len > fuzzy.MAX_COMMANDS) return;
        for (app.commands) |c| if (c.action == .activate) {
            const id = c.action.activate;
            if (state.disclosedVisibility(app, id) != false) continue;
            if (std.mem.findScalar(u32, self.closed[0..self.closed_count], id) != null) continue;
            self.closed[self.closed_count] = id;
            self.closed_count += 1;
        };
    }
    fn enabled(self: *const State, app: ui.App, c: Command) bool {
        if (!c.enabled or c.action != .activate) return c.enabled;
        const controls = @import("component_control.zig");
        const hit = controls.target(app, self.page, c.action.activate, self.viewport_width) orelse return false;
        if (!controls.enabled(hit.node)) return false;
        if (std.mem.findScalar(u32, self.closed[0..self.closed_count], c.action.activate) != null) return false;
        for (self.visibility[0..self.visibility_count]) |report| {
            if (report.target == c.action.activate) return report.visible;
        }
        return self.native_projection or !hit.hidden;
    }
    fn targets(app: ui.App, id: u32) bool {
        for (app.commands) |cmd| {
            if (cmd.action == .activate and cmd.action.activate == id) return true;
        }
        return false;
    }
    fn reportVisibility(self: *State, app: ui.App, target: u32, visible: bool) void {
        if (!targets(app, target)) return;
        for (self.visibility[0..self.visibility_count]) |*report| {
            if (report.target == target) {
                report.visible = visible;
                return;
            }
        }
        if (self.visibility_count == self.visibility.len) {
            // A new target in a bounded command list implies a stale entry.
            for (&self.visibility) |*report| {
                if (!targets(app, report.target)) {
                    report.* = .{ .target = target, .visible = visible };
                    return;
                }
            }
            return;
        }
        self.visibility[self.visibility_count] = .{ .target = target, .visible = visible };
        self.visibility_count += 1;
    }
    fn selectNext(self: *State, app: ui.App, first: u32, reverse: bool) void {
        const n = self.get(app, 2, 0);
        self.selected = n;
        self.selected_id = 0;
        for (0..n) |step| {
            const delta: u32 = @intCast(step);
            const i = (first + if (reverse) n - delta else delta) % n;
            if (self.get(app, 4, i) != 0) {
                self.selected = i;
                self.selected_id = self.results(app)[i];
                self.awaiting_match = false;
                return;
            }
        }
    }
    fn filter(self: *State, app: ui.App, query: Text) u32 {
        if (self.rebuild(app, query) == 0) return 0;
        self.awaiting_match = self.count == 0;
        self.selectNext(app, 0, false);
        return 1;
    }
    fn rebuild(self: *State, app: ui.App, query: Text) u32 {
        if (!valid(query, self.query.len) or app.commands.len > fuzzy.MAX_COMMANDS) return 0;
        if (query.len == 0) {
            self.query_len = 0;
            self.count = 0;
            for (app.commands) |c| {
                if (self.outsideViewport(app, c)) continue;
                self.ids[self.count] = c.id;
                self.count += 1;
            }
            return 1;
        }
        var descriptors: [fuzzy.MAX_COMMANDS]commands.Command = undefined;
        // Exclude dormant targets before the bounded fuzzy ranking.
        var count: usize = 0;
        for (app.commands) |c| {
            if (self.outsideViewport(app, c)) continue;
            descriptors[count] = .{ .id = c.id, .title = c.title, .shortcut = c.shortcut, .enabled = c.enabled };
            count += 1;
        }
        var palette = commands.Adapter.init(descriptors[0..count]) catch return 0;
        const matches = palette.filter(query);
        @memmove(self.query[0..query.len], query);
        self.query_len = query.len;
        self.count = 0;
        for (matches) |m| {
            self.ids[self.count] = m.id;
            self.count += 1;
        }
        return 1;
    }
    fn close(self: *State, state: *ui.State) void {
        if (self.mode != 0) state.focus = self.opener;
        self.mode = 0;
        self.popup = 0;
        self.selected = 0;
        self.selected_id = 0;
        self.awaiting_match = false;
        self.query_len = 0;
    }
    fn syncToast(self: *State) void {
        self.message_len = 0;
        if (self.notices.items().len == 0) return;
        const t = &self.notices.items()[0];
        const s = std.fmt.bufPrint(&self.message, "{s}{s}{s}", .{ t.titleSlice(), if (t.detail_len != 0) ": " else "", t.detailSlice() }) catch return;
        self.message_len = s.len;
    }
    fn execute(self: *State, app: ui.App, state: *ui.State, c: Command) u32 {
        if (!self.enabled(app, c)) return 0;
        if (self.mode == 0) self.opener = state.focus;
        switch (c.action) {
            .activate => |id| {
                self.close(state);
                self.activation = id;
                return 2;
            },
            .popover => {
                self.popup = c.id;
                self.mode = 2;
                self.selectNext(app, 0, false);
                self.query_len = 0;
                state.focus = 0;
            },
            .toast => |t| {
                if (self.notices.items().len == @import("toast.zig").MAX_TOASTS) _ = self.notices.dismiss(self.notices.items()[self.notices.items().len - 1].id);
                self.announcement = self.notices.push(t.severity, t.title, t.detail, t.ttl_ms) catch return 0;
                self.syncToast();
                self.close(state);
            },
        }
        return 1;
    }
    pub fn event(self: *State, app: ui.App, state: *ui.State, kind: u32, arg: u32, data: Text) u32 {
        if (app.commands.len == 0) return 0;
        // An Enter that itself discovers a projection change must not invoke
        // a row that was absent from the previously presented results.
        const presented = self.get(app, 15, self.selected);
        if (self.viewport_width != state.viewport_width or self.page != state.page)
            self.resize(app, state, state.viewport_width)
        else
            self.sync(app, state);
        self.activation = 0;
        switch (kind) {
            1 => {
                if (self.mode != 0 or app.commands.len > fuzzy.MAX_COMMANDS) return 0;
                self.opener = if (self.acceptsFocus(app, state, arg)) arg else 0;
                self.mode = 1;
                _ = self.filter(app, "");
                state.focus = 0;
            },
            2 => return if (self.mode == 1) self.filter(app, data) else 0,
            3 => return self.execute(app, state, self.item(app, arg) orelse return 0),
            4 => {
                if (self.mode == 0) return 0;
                self.close(state);
            },
            5 => {
                if (arg & ~@as(u32, 8191) != 0) return 0;
                const k: u8 = @truncate(arg);
                const mods: u8 = @truncate((arg >> 8) & 15);
                if (self.mode != 0) {
                    if (mods != 0) return 0;
                    const n = self.get(app, 2, 0);
                    switch (k) {
                        27 => self.close(state),
                        13 => {
                            if (presented == 0 or presented != self.selected_id) return 0;
                            return self.execute(app, state, self.item(app, self.selected) orelse return 0);
                        },
                        38, 40 => if (n != 0) {
                            const first = if (k == 38) self.selected + n - 1 else if (self.selected < n) self.selected + 1 else 0;
                            self.selectNext(app, first, k == 38);
                        },
                        else => return 0,
                    }
                } else {
                    if (arg & 4096 != 0) return 0;
                    if (app.palette_key == k and (mods == 2 or mods == 8)) return self.event(app, state, 1, state.focus, "");
                    const code = key(k) orelse return 0;
                    var keys = keymap.KeymapStack.init();
                    for (app.commands) |c| if (c.binding) |b| {
                        keys.bindSingle(0, b.mods, key(b.key) orelse return 0, c.id) catch return 0;
                    };
                    return switch (keys.resolve(.{ .key = code, .mods = mods })) {
                        .matched => |m| self.execute(app, state, find(app, m.action_id) orelse return 0),
                        else => 0,
                    };
                }
            },
            6, 7 => {
                if (self.notices.items().len == 0) return 0;
                if (kind == 6) self.notices.advance(arg) else _ = self.notices.dismiss(self.notices.items()[0].id);
                self.syncToast();
            },
            8 => {
                if (self.get(app, 4, arg) == 0) return 0;
                self.selected = arg;
                self.selected_id = self.results(app)[arg];
                self.awaiting_match = false;
            },
            // Hosts can report native focus before a shortcut, including no control.
            9 => {
                if (self.mode != 0) return 0;
                if (!self.acceptsFocus(app, state, arg)) return 0;
                state.focus = arg;
            },
            // Runtime disclosure state belongs to the host. Never override page membership.
            10, 11 => {
                if (app.commands.len > fuzzy.MAX_COMMANDS) return 0;
                self.reportVisibility(app, arg, kind == 11);
                self.restoreSelection(app);
            },
            else => return 0,
        }
        return 1;
    }
};

test "palette skips disabled and off-page actions including shortcuts" {
    const t = std.testing;
    const app: ui.App = .{ .name = "Commands", .pages = &.{
        .{ .title = "One", .path = "/", .children = &.{.{ .link = .{ .id = 4, .label = "Next", .path = "/two" } }} },
        .{ .title = "Two", .path = "/two", .children = &.{} },
    }, .commands = &.{
        .{ .id = 1, .title = "Disabled", .enabled = false, .action = .{ .activate = 4 } },
        .{ .id = 2, .title = "Next", .binding = .{ .key = 'j' }, .action = .{ .activate = 4 } },
        .{ .id = 3, .title = "Notice", .action = .{ .toast = .{ .title = "Done", .ttl_ms = 100 } } },
    } };
    try ui.validate(app);
    var state: ui.State = .{ .focus = 4 };
    var c: State = .{};
    try t.expectEqual(0, c.event(app, &state, 5, 4096 | 512 | 'k', ""));
    try t.expectEqual(1, c.event(app, &state, 5, 512 | 'k', ""));
    try t.expectEqual(1, c.selected);
    try t.expectEqual(0, c.event(app, &state, 8, 0, ""));
    try t.expectEqual(1, c.event(app, &state, 5, 38, ""));
    try t.expectEqual(2, c.selected);
    try t.expectEqual(1, c.event(app, &state, 5, 13, ""));
    try t.expectEqual(4, state.focus);
    try t.expectEqualStrings("Done", c.text(app, 4, 0));
    try t.expectEqual(1, c.event(app, &state, 6, 100, ""));
    try t.expectEqual(0, c.get(app, 5, 0));
    try t.expectEqual(2, c.event(app, &state, 5, 512 | 'j', ""));
    _ = try state.activate(app, c.get(app, 10, 0));
    try t.expectEqual(0, c.event(app, &state, 5, 512 | 'j', ""));
    try t.expectEqual(1, c.event(app, &state, 1, 0, ""));
    try t.expectEqual(0, c.get(app, 4, 1));
    try t.expectEqual(2, c.selected);
    try t.expectEqual(0, c.event(app, &state, 3, 1, ""));
    try t.expectEqual(1, c.event(app, &state, 2, 0, "Next"));
    try t.expectEqual(0, c.event(app, &state, 5, 13, ""));
    try t.expectEqual(1, c.mode);
}

test "empty search exposes every command even with identical titles" {
    var items: [40]Command = undefined;
    for (&items, 0..) |*c, i| c.* = .{ .id = @intCast(i + 1), .title = "Repeat", .action = .{ .toast = .{ .title = "Ready" } } };
    const app: ui.App = .{ .name = "Test", .pages = &.{.{ .title = "Home", .path = "/", .children = &.{} }}, .commands = &items };
    var state: ui.State = .{};
    var c: State = .{};
    try std.testing.expectEqual(1, c.event(app, &state, 1, 0, ""));
    try std.testing.expectEqual(40, c.get(app, 2, 0));
    try std.testing.expectEqual(1, c.event(app, &state, 3, 39, ""));
    items[0].binding = .{ .key = 'x', .mods = 0 };
    try std.testing.expectError(error.InvalidShortcut, ui.validate(app));
    items[0].binding = null;
    items[0].action = .{ .activate = 99 };
    try std.testing.expectError(error.UnknownControl, ui.validate(app));
}

test "expiry and dismissal reveal older notices without publishing them again" {
    const t = std.testing;
    const app: ui.App = .{ .name = "Test", .pages = &.{.{ .title = "Home", .path = "/", .children = &.{} }}, .commands = &.{
        .{ .id = 1, .title = "Long", .binding = .{ .key = 'l' }, .action = .{ .toast = .{ .title = "Long", .ttl_ms = 500 } } },
        .{ .id = 2, .title = "Short", .binding = .{ .key = 's' }, .action = .{ .toast = .{ .title = "Short", .detail = "Alert", .severity = .alert, .ttl_ms = 50 } } },
    } };
    var state: ui.State = .{};
    var c: State = .{};
    try t.expectEqual(1, c.event(app, &state, 5, 512 | 'l', ""));
    const first = c.get(app, 5, 0);
    try t.expectEqual(1, c.event(app, &state, 6, 100, ""));
    var last = first;
    for ([_]u32{ 6, 7 }) |kind| {
        try t.expectEqual(1, c.event(app, &state, 5, 512 | 's', ""));
        try t.expect(c.get(app, 11, 0) != last);
        last = c.get(app, 11, 0);
        try t.expectEqual(1, c.event(app, &state, kind, 50, ""));
        try t.expectEqual(first, c.get(app, 5, 0));
        try t.expectEqualStrings("Long", c.text(app, 4, 0));
        try t.expectEqual(last, c.get(app, 11, 0));
        try t.expectEqual(1, c.get(app, 12, 0));
        try t.expectEqualStrings("Short: Alert", c.text(app, 7, 0));
    }
}

test "native focus and disclosure visibility override stale state" {
    const t = std.testing;
    const app: ui.App = .{ .name = "Test", .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
        .{ .link = .{ .id = 3, .label = "Home", .path = "/" } },
        .{ .disclosure = .{ .summary = "More", .children = &.{.{ .link = .{ .id = 2, .label = "Hidden", .path = "/" } }} } },
    } }}, .commands = &.{
        .{ .id = 1, .title = "Hidden", .binding = .{ .key = 'j' }, .action = .{ .activate = 2 } },
    } };
    try ui.validate(app);
    var state: ui.State = .{ .focus = 2 };
    var c: State = .{};
    try t.expect(!ui.State.canActivate(app, 0, 2));
    try t.expectEqual(0, c.event(app, &state, 5, 512 | 'j', ""));
    try t.expectEqual(1, c.event(app, &state, 9, 3, ""));
    try t.expectEqual(1, c.event(app, &state, 5, 512 | 'k', ""));
    try t.expectEqual(0, c.get(app, 4, 0));
    try t.expectEqual(0, c.event(app, &state, 3, 0, ""));
    try t.expectEqual(1, c.event(app, &state, 5, 27, ""));
    try t.expectEqual(3, state.focus);
    try t.expectEqual(1, c.get(app, 13, 0));
    try t.expectEqual(2, c.get(app, 14, 0));
    try t.expectEqual(1, c.event(app, &state, 11, 2, ""));
    try t.expectEqual(2, c.event(app, &state, 5, 512 | 'j', ""));
    try t.expectEqual(1, c.event(app, &state, 10, 2, ""));
    try t.expectEqual(0, c.event(app, &state, 5, 512 | 'j', ""));
}

test "visibility follows the target across command reordering and expires on navigation" {
    const t = std.testing;
    var items = [_]Command{
        .{ .id = 10, .title = "A", .action = .{ .activate = 2 } },
        .{ .id = 11, .title = "B", .action = .{ .activate = 3 } },
    };
    const app: ui.App = .{ .name = "Test", .pages = &.{
        .{ .title = "Home", .path = "/", .children = &.{.{ .disclosure = .{ .summary = "More", .children = &.{
            .{ .link = .{ .id = 2, .label = "A", .path = "/" } },
            .{ .link = .{ .id = 3, .label = "B", .path = "/" } },
        } } }} },
        .{ .title = "Other", .path = "/other", .children = &.{} },
    }, .commands = &items };
    var state: ui.State = .{};
    var c: State = .{};
    try t.expectEqual(1, c.event(app, &state, 11, 2, ""));
    std.mem.swap(Command, &items[0], &items[1]);
    try t.expectEqual(1, c.event(app, &state, 1, 0, ""));
    try t.expectEqual(0, c.get(app, 4, 0));
    try t.expectEqual(1, c.get(app, 4, 1));
    state.page = 1;
    _ = c.event(app, &state, 11, 2, "");
    try t.expectEqual(0, c.get(app, 4, 1));
    state.page = 0;
    _ = c.event(app, &state, 8, 1, "");
    try t.expectEqual(0, c.get(app, 4, 1));
}

test "filtered command identity is independent of title and index" {
    const t = std.testing;
    const app: ui.App = .{ .name = "Test", .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
        ui.arrange(.{ .visible_from = 600 }, .{ .column = &.{.{ .link = .{ .id = 2, .label = "Project", .path = "/" } }} }),
        .{ .link = .{ .id = 3, .label = "Folder", .path = "/" } },
    } }}, .commands = &.{
        .{ .id = 10, .title = "Open", .action = .{ .activate = 2 } },
        .{ .id = 11, .title = "Open", .action = .{ .activate = 3 } },
    } };
    try ui.validate(app);
    var state: ui.State = .{};
    var c: State = .{ .native_projection = true };
    c.resize(app, &state, 600);
    try t.expectEqual(1, c.event(app, &state, 1, 0, ""));
    try t.expectEqual(10, c.get(app, 15, 0));
    try t.expectEqual(11, c.get(app, 15, 1));
    try t.expectEqual(1, c.event(app, &state, 8, 1, ""));
    c.resize(app, &state, 599);
    try t.expectEqualStrings("Open", c.text(app, 2, 0));
    try t.expectEqual(11, c.get(app, 15, 0));
    try t.expectEqual(0, c.get(app, 15, 1));
    try t.expectEqual(2, c.event(app, &state, 5, 13, ""));
    try t.expectEqual(3, c.activation);
}

test "resizing removes hidden targets from open search and shortcuts" {
    const t = std.testing;
    const app: ui.App = .{ .name = "Test", .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
        ui.arrange(.{ .visible_from = 600 }, .{ .column = &.{.{ .link = .{ .id = 2, .label = "More", .path = "/" } }} }),
    } }}, .commands = &.{.{ .id = 1, .title = "More", .binding = .{ .key = 'j' }, .action = .{ .activate = 2 } }} };
    var state: ui.State = .{ .focus = 2 };
    var c: State = .{ .native_projection = true };
    c.resize(app, &state, 600);
    try t.expectEqual(1, c.event(app, &state, 1, 2, ""));
    try t.expectEqual(1, c.event(app, &state, 2, 0, "mor"));
    try t.expectEqual(1, c.count);
    c.resize(app, &state, 599);
    try t.expectEqual(0, c.count);
    try t.expectEqual(1, c.event(app, &state, 4, 0, ""));
    try t.expectEqual(0, state.focus);
    try t.expectEqual(0, c.event(app, &state, 5, 512 | 'j', ""));
    c.resize(app, &state, 601);
    try t.expectEqual(2, c.event(app, &state, 5, 512 | 'j', ""));
    c.resize(app, &state, std.math.nan(f32));
    try t.expectEqual(601, state.viewport_width.?);
    try t.expectEqual(601, c.viewport_width.?);
    try t.expectEqual(2, c.activation);
    c.resize(app, &state, 599);
    try t.expectEqual(0, c.activation);
}

test "initially empty search selects its first eligible match on resize" {
    const t = std.testing;
    const app: ui.App = .{ .name = "Test", .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
        ui.arrange(.{ .visible_from = 600, .visible_below = 900 }, .{ .column = &.{
            .{ .link = .{ .id = 5, .label = "Compact", .path = "/" } },
        } }),
    } }}, .commands = &.{.{ .id = 10, .title = "Toggle compact", .action = .{ .activate = 5 } }} };
    try ui.validate(app);
    var state: ui.State = .{};
    var c: State = .{};
    c.resize(app, &state, 901);
    try t.expectEqual(1, c.event(app, &state, 1, 0, ""));
    try t.expectEqual(1, c.event(app, &state, 2, 0, "compact"));
    try t.expectEqual(0, c.count);
    try t.expectEqual(0, c.event(app, &state, 5, 13, ""));
    c.resize(app, &state, 899);
    try t.expectEqual(1, c.event(app, &state, 11, 5, ""));
    try t.expectEqual(10, c.get(app, 15, c.selected));
    c.resize(app, &state, 599);
    try t.expectEqual(0, c.count);
    c.resize(app, &state, 600);
    try t.expectEqual(10, c.get(app, 15, c.selected));
    try t.expectEqual(2, c.event(app, &state, 5, 13, ""));
    try t.expectEqual(5, c.activation);

    // A disabled match is still a result. Losing it must not arm a new selection.
    try t.expectEqual(1, c.event(app, &state, 10, 5, ""));
    try t.expectEqual(1, c.event(app, &state, 1, 0, ""));
    try t.expectEqual(1, c.event(app, &state, 2, 0, "compact"));
    try t.expectEqual(1, c.count);
    try t.expectEqual(0, c.get(app, 4, 0));
    c.resize(app, &state, 599);
    c.resize(app, &state, 600);
    try t.expectEqual(1, c.get(app, 4, 0));
    try t.expectEqual(c.count, c.selected);
    try t.expectEqual(0, c.event(app, &state, 5, 13, ""));
}

test "initially empty search cannot activate unseen results or follow a page change" {
    const t = std.testing;
    const app: ui.App = .{ .name = "Test", .pages = &.{
        .{ .title = "Home", .path = "/", .children = &.{
            ui.arrange(.{ .visible_from = 600 }, .{ .column = &.{
                .{ .disclosure = .{ .id = 1, .summary = "More", .children = &.{
                    .{ .link = .{ .id = 2, .label = "Hidden", .path = "/" } },
                } } },
                .{ .link = .{ .id = 3, .label = "Visible", .path = "/" } },
            } }),
        } },
        .{ .title = "Other", .path = "/other", .children = &.{} },
    }, .commands = &.{
        .{ .id = 10, .title = "Open", .action = .{ .activate = 2 } },
        .{ .id = 11, .title = "Open", .action = .{ .activate = 3 } },
    } };
    try ui.validate(app);
    for ([_]bool{ false, true }) |change_page| {
        var state: ui.State = .{};
        var c: State = .{};
        c.resize(app, &state, 599);
        try t.expectEqual(1, c.event(app, &state, 1, 0, ""));
        try t.expectEqual(1, c.event(app, &state, 2, 0, "Open"));
        try t.expectEqual(0, c.count);
        if (change_page) {
            state.page = 1;
            c.resize(app, &state, 599);
            state.page = 0;
            c.resize(app, &state, 599);
        }
        state.setViewportWidth(app, 600);
        try t.expectEqual(0, c.event(app, &state, 5, 13, ""));
        try t.expectEqual(0, c.activation);
        try t.expectEqual(0, c.get(app, 4, 0));
        try t.expectEqual(1, c.get(app, 4, 1));
        try t.expectEqual(@as(u32, if (change_page) 0 else 11), c.get(app, 15, c.selected));
    }
}

test "hidden matches cannot crowd out visible commands or restore stale focus" {
    const t = std.testing;
    var list: [fuzzy.MAX_MATCHES + 1]Command = undefined;
    for (&list, 0..) |*cmd, i| cmd.* = .{ .id = @intCast(i + 1), .title = "Find", .action = .{ .activate = 7 } };
    list[fuzzy.MAX_MATCHES] = .{ .id = 100, .title = "Find more", .action = .{ .activate = 8 } };
    const app: ui.App = .{ .name = "Test", .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
        ui.arrange(.{ .visible_from = 600 }, .{ .column = &.{.{ .link = .{ .id = 7, .label = "More", .path = "/" } }} }),
        .{ .link = .{ .id = 8, .label = "Home", .path = "/" } },
    } }}, .commands = &list };
    try ui.validate(app);
    var state: ui.State = .{};
    var c: State = .{};
    c.resize(app, &state, 599);
    try t.expectEqual(0, c.event(app, &state, 9, 7, ""));
    try t.expectEqual(1, c.event(app, &state, 1, 7, ""));
    try t.expectEqual(1, c.event(app, &state, 2, 0, "Find"));
    for (0..3) |_| {
        c.resize(app, &state, 600);
        try t.expectEqual(fuzzy.MAX_MATCHES, c.count);
        try t.expectEqual(0, c.event(app, &state, 5, 13, ""));
        c.resize(app, &state, 599);
        try t.expectEqual(1, c.count);
        try t.expectEqualStrings("Find more", c.text(app, 2, 0));
    }
    try t.expectEqual(2, c.event(app, &state, 5, 13, ""));
    try t.expectEqual(8, c.activation);
    try t.expectEqual(0, state.focus);
}

test "width-only resizes keep host visibility reports for targets that stay projected" {
    const t = std.testing;
    const more: ui.Node = .{ .disclosure = .{ .summary = "More", .children = &.{.{ .link = .{ .id = 2, .label = "Inner", .path = "/" } }} } };
    const wide: ui.Node = ui.arrange(.{ .visible_from = 600 }, .{ .column = &.{.{ .disclosure = .{ .summary = "Wide", .children = &.{
        .{ .link = .{ .id = 5, .label = "Wide", .path = "/" } },
    } } }} });
    const app: ui.App = .{ .name = "Test", .navigation = &.{.{ .id = 3, .label = "Home", .path = "/" }}, .pages = &.{
        .{ .title = "Home", .path = "/", .children = &.{ more, wide } },
        .{ .title = "Other", .path = "/other", .children = &.{} },
    }, .commands = &.{
        .{ .id = 10, .title = "Home", .action = .{ .activate = 3 } },
        .{ .id = 11, .title = "Inner", .action = .{ .activate = 2 } },
        .{ .id = 12, .title = "Wide", .action = .{ .activate = 5 } },
    } };
    try ui.validate(app);

    // Native hosts render disclosure children until they report otherwise.
    var state: ui.State = .{};
    var c: State = .{ .native_projection = true };
    c.resize(app, &state, 800);
    try t.expectEqual(1, c.event(app, &state, 10, 2, ""));
    try t.expectEqual(1, c.event(app, &state, 10, 5, ""));
    c.resize(app, &state, 700);
    try t.expectEqual(1, c.event(app, &state, 1, 0, ""));
    try t.expectEqual(3, c.get(app, 2, 0));
    try t.expectEqual(1, c.get(app, 4, 0));
    try t.expectEqual(0, c.get(app, 4, 1));
    try t.expectEqual(0, c.get(app, 4, 2));
    // The new width still excludes a target that leaves the projection, and
    // its widget comes back in its declared state.
    c.resize(app, &state, 599);
    try t.expectEqual(2, c.count);
    try t.expectEqual(0, c.get(app, 4, 1));
    c.resize(app, &state, 800);
    try t.expectEqual(3, c.count);
    try t.expectEqual(0, c.get(app, 4, 1));
    try t.expectEqual(1, c.get(app, 4, 2));
    // A page change invalidates reports even for a target on every page.
    try t.expectEqual(1, c.event(app, &state, 10, 3, ""));
    try t.expectEqual(0, c.get(app, 4, 0));
    state.page = 1;
    c.resize(app, &state, 800);
    try t.expectEqual(1, c.get(app, 4, 0));

    // Browser hosts start from the declared closed state; a user-opened
    // disclosure keeps its selected command through a width-only resize.
    state = .{};
    c = .{};
    c.resize(app, &state, 800);
    try t.expectEqual(1, c.event(app, &state, 1, 0, ""));
    try t.expectEqual(0, c.get(app, 4, 1));
    try t.expectEqual(1, c.event(app, &state, 11, 2, ""));
    try t.expectEqual(1, c.event(app, &state, 8, 1, ""));
    c.resize(app, &state, 700);
    try t.expectEqual(1, c.selected);
    try t.expectEqual(1, c.get(app, 4, 1));
    try t.expectEqual(2, c.event(app, &state, 5, 13, ""));
    try t.expectEqual(2, c.activation);
}

test "closing a disclosure retires its command opener without a resize" {
    const t = std.testing;
    const app: ui.App = .{ .name = "Test", .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
        .{ .disclosure = .{ .id = 5, .open = true, .summary = "More", .children = &.{
            .{ .palette_button = .{ .id = 2, .label = "Commands" } },
        } } },
    } }}, .commands = &.{.{ .id = 10, .title = "More", .action = .{ .activate = 5 } }} };
    try ui.validate(app);
    for ([_]?f32{ null, 600 }) |width| {
        var state: ui.State = .{};
        var c: State = .{ .native_projection = true };
        c.resize(app, &state, width);
        try t.expectEqual(1, c.event(app, &state, 1, 2, ""));
        try t.expectEqual(2, c.get(app, 9, 0));
        _ = try state.activate(app, 5);
        c.sync(app, &state);
        try t.expectEqual(0, c.get(app, 9, 0));
        try t.expectEqual(1, c.event(app, &state, 4, 0, ""));
        try t.expectEqual(0, state.focus);
        // A stale host notification cannot restore a hidden opener.
        try t.expectEqual(0, c.event(app, &state, 9, 2, ""));
        try t.expectEqual(1, c.event(app, &state, 1, 2, ""));
        try t.expectEqual(0, c.get(app, 9, 0));
        try t.expectEqual(1, c.event(app, &state, 4, 0, ""));
        _ = try state.activate(app, 5);
        try t.expectEqual(1, c.event(app, &state, 1, 2, ""));
        try t.expectEqual(1, c.event(app, &state, 4, 0, ""));
        try t.expectEqual(2, state.focus);
    }
}

test "identified disclosure state gates native commands without touching host reports" {
    const t = std.testing;
    const app: ui.App = .{ .name = "Test", .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
        .{ .disclosure = .{ .id = 5, .summary = "More", .children = &.{.{ .link = .{ .id = 2, .label = "Inner", .path = "/" } }} } },
        .{ .disclosure = .{ .summary = "Legacy", .children = &.{.{ .link = .{ .id = 3, .label = "Old", .path = "/" } }} } },
    } }}, .commands = &.{
        .{ .id = 10, .title = "Inner", .action = .{ .activate = 2 } },
        .{ .id = 11, .title = "Old", .action = .{ .activate = 3 } },
    } };
    try ui.validate(app);
    var state: ui.State = .{};
    var c: State = .{ .native_projection = true };
    // A host collapses the anonymous disclosure and reports its target.
    try t.expectEqual(1, c.event(app, &state, 10, 3, ""));
    // A show report cannot revive a target the closed summary hides.
    try t.expectEqual(1, c.event(app, &state, 11, 2, ""));
    try t.expectEqual(1, c.event(app, &state, 1, 0, ""));
    try t.expectEqual(0, c.get(app, 4, 0));
    try t.expectEqual(0, c.get(app, 4, 1));
    try t.expectEqual(1, c.event(app, &state, 4, 0, ""));
    _ = try state.activate(app, 5);
    c.sync(app, &state);
    try t.expectEqual(1, c.event(app, &state, 1, 0, ""));
    try t.expectEqual(1, c.get(app, 4, 0));
    try t.expectEqual(0, c.get(app, 4, 1));
    try t.expectEqual(0, c.selected);
    try t.expectEqual(2, c.event(app, &state, 5, 13, ""));
    try t.expectEqual(2, c.activation);
    try t.expectEqual(2, c.visibility_count);

    // Browsers own <details>, so web commands still follow host reports.
    state = .{};
    var web: State = .{};
    try t.expectEqual(1, web.event(app, &state, 11, 2, ""));
    try t.expectEqual(1, web.event(app, &state, 1, 0, ""));
    try t.expectEqual(1, web.get(app, 4, 0));
}

test "stale Enter cannot choose a replacement after visibility reports or responsive rebuilds" {
    const t = std.testing;
    const app: ui.App = .{ .name = "Test", .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
        .{ .link = .{ .id = 1, .label = "Other", .path = "/" } },
        ui.arrange(.{ .visible_from = 600 }, .{ .column = &.{.{ .link = .{ .id = 2, .label = "Wide", .path = "/" } }} }),
    } }}, .commands = &.{
        .{ .id = 10, .title = "Open", .action = .{ .activate = 1 } },
        .{ .id = 11, .title = "Open", .action = .{ .activate = 2 } },
        .{ .id = 12, .title = "Menu", .action = .{ .popover = .{ .title = "Menu", .items = &.{ 10, 11 } } } },
    } };
    try ui.validate(app);
    for (0..5) |variant| {
        var state: ui.State = .{};
        var c: State = .{ .native_projection = variant != 0 };
        c.resize(app, &state, 700);
        try t.expectEqual(1, c.event(app, &state, 1, 0, ""));
        if (variant == 4) try t.expectEqual(1, c.event(app, &state, 3, 2, ""));
        try t.expectEqual(1, c.event(app, &state, 8, 1, ""));
        switch (variant) {
            0, 1 => {
                try t.expectEqual(1, c.event(app, &state, 10, 2, ""));
                if (variant == 1) c.resize(app, &state, 650);
            },
            2 => c.resize(app, &state, 500),
            else => state.setViewportWidth(app, 500),
        }
        try t.expectEqual(0, c.event(app, &state, 5, 13, ""));
        try t.expectEqual(0, c.activation);
        try t.expectEqual(@as(u32, if (variant == 4) 2 else 1), c.mode);
        try t.expectEqual(c.get(app, 2, 0), c.selected);
        c.resize(app, &state, if (variant < 2) 700 else 499);
        try t.expectEqual(0, c.event(app, &state, 5, 13, ""));
        if (variant == 0) {
            try t.expectEqual(1, c.event(app, &state, 8, 0, ""));
        } else {
            try t.expectEqual(1, c.event(app, &state, 5, 40, ""));
        }
        if (variant < 2) try t.expectEqual(1, c.event(app, &state, 11, 2, ""));
        c.resize(app, &state, 700);
        try t.expectEqual(10, c.get(app, 15, c.selected));
        try t.expectEqual(2, c.event(app, &state, 5, 13, ""));
        try t.expectEqual(1, c.activation);
    }
}

test "popover traversal keeps repeated command positions through sync and resize" {
    const t = std.testing;
    const app: ui.App = .{ .name = "Test", .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
        .{ .link = .{ .id = 1, .label = "First", .path = "/" } },
        .{ .link = .{ .id = 2, .label = "Last", .path = "/" } },
    } }}, .commands = &.{
        .{ .id = 10, .title = "First", .action = .{ .activate = 1 } },
        .{ .id = 11, .title = "Last", .action = .{ .activate = 2 } },
        .{ .id = 12, .title = "Menu", .action = .{ .popover = .{ .title = "Menu", .items = &.{ 10, 10, 11 } } } },
    } };
    try ui.validate(app);
    var state: ui.State = .{};
    var c: State = .{ .native_projection = true };
    c.resize(app, &state, 390);
    try t.expectEqual(1, c.event(app, &state, 1, 0, ""));
    try t.expectEqual(1, c.event(app, &state, 3, 2, ""));
    try t.expectEqual(1, c.event(app, &state, 5, 40, ""));
    try t.expectEqual(1, c.selected);
    c.resize(app, &state, 901);
    try t.expectEqual(1, c.selected);
    for ([_]u32{ 40, 38, 38, 38 }, [_]u32{ 2, 1, 0, 2 }) |arrow, index| {
        try t.expectEqual(1, c.event(app, &state, 5, arrow, ""));
        try t.expectEqual(index, c.selected);
    }
    try t.expectEqual(2, c.event(app, &state, 5, 13, ""));
    try t.expectEqual(2, c.activation);
}

test "popover restores only its selected command across viewport bands" {
    const t = std.testing;
    const app: ui.App = .{ .name = "Test", .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
        ui.arrange(.{ .visible_from = 600, .visible_below = 900 }, .{ .column = &.{.{ .link = .{ .id = 2, .label = "Compact", .path = "/" } }} }),
    } }}, .commands = &.{
        .{ .id = 10, .title = "Compact", .action = .{ .activate = 2 } },
        .{ .id = 11, .title = "Menu", .action = .{ .popover = .{ .title = "Menu", .items = &.{10} } } },
    } };
    try ui.validate(app);
    var state: ui.State = .{};
    var c: State = .{ .native_projection = true };
    c.resize(app, &state, 600);
    try t.expectEqual(1, c.event(app, &state, 1, 0, ""));
    try t.expectEqual(1, c.event(app, &state, 3, 1, ""));
    c.resize(app, &state, 899);
    try t.expectEqual(0, c.get(app, 3, 0));
    for ([_]f32{ 599, 900 }) |width| {
        c.resize(app, &state, width);
        try t.expectEqual(1, c.get(app, 3, 0));
        try t.expectEqual(0, c.event(app, &state, 5, 13, ""));
        try t.expectEqual(2, c.mode);
        try t.expectEqual(0, c.activation);
    }
    c.resize(app, &state, 600);
    try t.expectEqual(0, c.get(app, 3, 0));
    try t.expectEqual(10, c.get(app, 15, c.selected));
    try t.expectEqual(2, c.event(app, &state, 5, 13, ""));
    try t.expectEqual(2, c.activation);
}

test "same-index replacement cannot inherit Enter or a selection from another context" {
    const t = std.testing;
    const app: ui.App = .{ .name = "Test", .pages = &.{
        .{ .title = "Home", .path = "/", .children = &.{
            ui.arrange(.{ .visible_from = 600 }, .{ .column = &.{.{ .link = .{ .id = 1, .label = "Wide", .path = "/" } }} }),
            ui.arrange(.{ .visible_below = 600 }, .{ .column = &.{.{ .link = .{ .id = 2, .label = "Narrow", .path = "/" } }} }),
        } },
        .{ .title = "Other", .path = "/other", .children = &.{} },
    }, .commands = &.{
        .{ .id = 10, .title = "Open", .action = .{ .activate = 1 } },
        .{ .id = 11, .title = "Open", .action = .{ .activate = 2 } },
    } };
    try ui.validate(app);
    for (0..4) |variant| {
        var state: ui.State = .{};
        var c: State = .{};
        c.resize(app, &state, 600);
        try t.expectEqual(1, c.event(app, &state, 1, 0, ""));
        try t.expectEqual(10, c.get(app, 15, c.selected));
        try t.expectEqual(1, c.event(app, &state, 10, 1, ""));
        try t.expectEqual(0, c.event(app, &state, 5, 13, ""));
        c.resize(app, &state, 599);
        try t.expectEqual(11, c.get(app, 15, 0));
        try t.expectEqual(1, c.get(app, 4, 0));
        try t.expectEqual(0, c.event(app, &state, 5, 13, ""));
        switch (variant) {
            0 => {
                c.resize(app, &state, 600);
                try t.expectEqual(10, c.get(app, 15, c.selected));
                try t.expectEqual(2, c.event(app, &state, 5, 13, ""));
                try t.expectEqual(1, c.activation);
                continue;
            },
            1 => {
                try t.expectEqual(1, c.event(app, &state, 4, 0, ""));
                try t.expectEqual(1, c.event(app, &state, 1, 0, ""));
            },
            2 => try t.expectEqual(1, c.event(app, &state, 2, 0, "Open")),
            else => {
                state.page = 1;
                c.resize(app, &state, 599);
                state.page = 0;
            },
        }
        c.resize(app, &state, 600);
        try t.expectEqual(0, c.event(app, &state, 5, 13, ""));
        try t.expectEqual(0, c.activation);
    }
}
