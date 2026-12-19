//! Internal adapter for a validated component app. The caller owns single-key
//! bindings, query text and command execution. Command IDs are not control IDs.
const std = @import("std");
const ui = @import("components.zig");
const keymap = @import("keymap.zig");
const fuzzy = @import("fuzzy.zig");
const platform = @import("platform.zig");

pub const Command = struct {
    id: u32,
    title: []const u8,
    shortcut: []const u8 = "",
    enabled: bool = true,
};

pub const KeyDown = struct {
    key: keymap.KeyCode,
    mods: u8 = 0,
    composing: bool = false,
    repeat: bool = false,
};

pub const Result = union(enum) { ignored, consumed, command: u32 };

pub const Adapter = struct {
    commands: []const Command,
    palette: fuzzy.CommandPalette = .{},
    saved: ?struct { page: usize, focus: u32 } = null,

    /// Borrow stable descriptors. The caller may update enabled at any time.
    pub fn init(commands: []const Command) !Adapter {
        var self: Adapter = .{ .commands = commands };
        for (commands, 0..) |cmd, i| {
            if (cmd.id == 0) return error.InvalidCommand;
            for (commands[0..i]) |prior| if (prior.id == cmd.id) return error.DuplicateCommand;
            try self.palette.register(cmd.id, cmd.title, cmd.shortcut);
        }
        return self;
    }

    fn route(self: *const Adapter, id: u32) Result {
        for (self.commands) |cmd| {
            if (cmd.id == id) return if (cmd.enabled) .{ .command = id } else .consumed;
        }
        return .consumed;
    }

    /// Zero focus leaves the host's search editor in charge of text events.
    pub fn open(self: *Adapter, state: *ui.State) void {
        if (self.saved != null) return;
        self.saved = .{ .page = state.page, .focus = state.focus };
        state.focus = 0;
        _ = self.filter("");
    }

    pub fn close(self: *Adapter, app: ui.App, state: *ui.State) void {
        const saved = self.saved orelse return;
        self.saved = null;
        if (state.focus == 0 and state.page == saved.page and state.hasControl(app, saved.focus))
            state.focus = saved.focus;
    }

    pub fn filter(self: *Adapter, query: []const u8) []const fuzzy.ScoredMatch {
        if (query.len > self.palette.entries[0].title.len) {
            self.palette.match_count = 0;
            self.palette.selected_index = 0;
            return &.{};
        }
        return self.palette.filter(query);
    }

    /// While open, forward ignored keys only to the search editor.
    pub fn keyDown(self: *Adapter, app: ui.App, state: *ui.State, keys: *const keymap.KeymapStack, event: KeyDown) Result {
        if (event.composing or event.repeat or event.mods & ~keymap.MOD_MASK != 0) return .ignored;
        if (self.saved) |saved| {
            if (saved.page != state.page or state.focus != 0) {
                self.close(app, state);
                return .ignored;
            }
            if (event.mods != 0) return .ignored;
            switch (event.key) {
                .escape => self.close(app, state),
                .arrow_up, .arrow_down => {
                    _ = self.palette.moveSelection(if (event.key == .arrow_up) -1 else 1);
                },
                .enter => {
                    const id = self.palette.moveSelection(0) orelse return .consumed;
                    const result = self.route(id);
                    if (result == .command) self.close(app, state);
                    return result;
                },
                else => return .ignored,
            }
            return .consumed;
        }
        if (state.page >= app.pages.len) return .ignored;
        // Disclosure state belongs to the host. Both boolean values identify
        // non-editable controls in the current viewport.
        if (state.focus != 0 and ui.State.activationVisibilityAt(app, state.page, state.focus, state.viewport_width) == null)
            return .ignored;
        return switch (keys.resolve(.{ .key = event.key, .mods = event.mods })) {
            .matched => |match| self.route(match.action_id),
            .consumed_noop => .consumed,
            else => .ignored,
        };
    }
};

const app_fixture: ui.App = .{
    .name = "Test",
    .pages = &.{.{ .path = "/", .title = "Page", .children = &.{
        .{ .form = .{ .action = "/", .children = &.{
            .{ .input = .{ .id = 1, .name = "q", .label = "Query" } },
            .{ .checkbox = .{ .id = 2, .name = "x", .label = "Check" } },
        } } },
    } }},
    .panel = &.{.{ .textarea = .{ .id = 3, .name = "body", .label = "Body" } }},
};
const expect = std.testing.expect;

test "focused bindings precede global and respect text, modifiers and disabled commands" {
    var commands = [_]Command{ .{ .id = 40, .title = "First" }, .{ .id = 70, .title = "Second" } };
    var adapter = try Adapter.init(&commands);
    var keys = keymap.KeymapStack.init();
    try keys.bindSingle(0, platform.MOD_CTRL, .k, 40);
    try keys.bindSingle(9, platform.MOD_CTRL, .k, 70);
    var state: ui.State = .{ .focus = 2 };
    const event: KeyDown = .{ .key = .k, .mods = platform.MOD_CTRL };
    try expect(adapter.keyDown(app_fixture, &state, &keys, event).command == 40);
    try keys.pushContext(9, 2);
    try expect(adapter.keyDown(app_fixture, &state, &keys, event).command == 70);
    try expect(state.focus == 2);
    for ([_]KeyDown{
        .{ .key = .k },
        .{ .key = .k, .mods = platform.MOD_CTRL | platform.MOD_SHIFT },
        .{ .key = .k, .mods = platform.MOD_CTRL | 128 },
        .{ .key = .k, .mods = platform.MOD_CTRL, .repeat = true },
        .{ .key = .k, .mods = platform.MOD_CTRL, .composing = true },
    }) |blocked| try expect(adapter.keyDown(app_fixture, &state, &keys, blocked) == .ignored);
    commands[1].enabled = false;
    try expect(adapter.keyDown(app_fixture, &state, &keys, event) == .consumed);
    for ([_]u32{ 1, 3, 999 }) |id| {
        state.focus = id;
        try expect(adapter.keyDown(app_fixture, &state, &keys, event) == .ignored);
    }
}

test "search ranks matches, preserves ties and restores focus before dispatch" {
    var commands = [_]Command{
        .{ .id = 8, .title = "Reopen" },
        .{ .id = 7, .title = "Open" },
        .{ .id = 4, .title = "Open" },
    };
    var adapter = try Adapter.init(&commands);
    const keys = keymap.KeymapStack.init();
    var state: ui.State = .{ .focus = 3 };
    adapter.open(&state);
    adapter.open(&state);
    try expect(state.focus == 0 and adapter.palette.matches[0].id == 8);
    const hits = adapter.filter("op");
    try expect(hits.len == 3 and hits[0].id == 7 and hits[1].id == 4 and hits[2].id == 8);
    commands[1].enabled = false;
    try expect(adapter.keyDown(app_fixture, &state, &keys, .{ .key = .enter }) == .consumed);
    try expect(state.focus == 0);
    _ = adapter.keyDown(app_fixture, &state, &keys, .{ .key = .arrow_down });
    try expect(adapter.keyDown(app_fixture, &state, &keys, .{ .key = .enter }).command == 4);
    try expect(state.focus == 3 and adapter.saved == null);
}

test "empty results cannot dispatch and plain Escape restores focus only while owned" {
    var adapter = try Adapter.init(&.{.{ .id = 42, .title = "Open" }});
    const keys = keymap.KeymapStack.init();
    var state: ui.State = .{ .focus = 1 };
    adapter.open(&state);
    try expect(adapter.filter("missing").len == 0);
    try expect(adapter.filter(&@as([49]u8, @splat('x'))).len == 0);
    for ([_]keymap.KeyCode{ .arrow_up, .enter }) |key|
        try expect(adapter.keyDown(app_fixture, &state, &keys, .{ .key = key }) == .consumed);
    try expect(adapter.keyDown(app_fixture, &state, &keys, .{ .key = .escape, .composing = true }) == .ignored);
    try expect(state.focus == 0);
    try expect(adapter.keyDown(app_fixture, &state, &keys, .{ .key = .escape }) == .consumed);
    try expect(state.focus == 1);
    adapter.open(&state);
    state.focus = 2;
    adapter.close(app_fixture, &state);
    try expect(state.focus == 2);
}

test "palette restoration and focused shortcuts follow current viewport and page" {
    const app: ui.App = .{
        .name = "Test",
        .pages = &.{
            .{ .path = "/", .title = "Home", .children = &.{
                ui.arrange(.{ .visible_from = 420 }, .{ .column = &.{
                    ui.styled(.{}, ui.arrange(.{ .visible_below = 860 }, .{ .row = app_fixture.pages[0].children })),
                } }),
            } },
            .{ .path = "/next", .title = "Next", .children = &.{} },
        },
        .panel = &.{ui.arrange(.{ .visible_below = 860 }, .{ .column = &.{
            .{ .form = .{ .action = "/", .children = app_fixture.panel } },
        } })},
    };
    try ui.validate(app);
    var adapter = try Adapter.init(&.{.{ .id = 42, .title = "Open" }});
    var keys = keymap.KeymapStack.init();
    try keys.bindSingle(0, platform.MOD_CTRL, .k, 42);
    const shortcut: KeyDown = .{ .key = .k, .mods = platform.MOD_CTRL };
    var state: ui.State = .{};
    for ([_]f32{ 419, 420, 859, 860 }) |width| {
        const visible = width >= 420 and width < 860;
        for ([_]u32{ 1, 2, 3 }) |id| {
            state.setViewportWidth(app, 420);
            state.focus = id;
            adapter.open(&state);
            state.setViewportWidth(app, width);
            try expect(adapter.keyDown(app, &state, &keys, .{ .key = .enter }).command == 42);
            const restore = if (id == 3) width < 860 else visible;
            try expect(state.focus == if (restore) id else 0);

            state.focus = id;
            const result = adapter.keyDown(app, &state, &keys, shortcut);
            if (id == 2 and visible) try expect(result.command == 42) else try expect(result == .ignored);
            try expect(state.focus == id);
        }
    }
    state.setViewportWidth(app, 420);
    state.focus = 3;
    adapter.open(&state);
    state.page = 1;
    try expect(adapter.keyDown(app, &state, &keys, .{ .key = .escape }) == .ignored);
    try expect(state.focus == 0 and adapter.saved == null);
    state.focus = 2;
    try expect(adapter.keyDown(app, &state, &keys, shortcut) == .ignored);
}
