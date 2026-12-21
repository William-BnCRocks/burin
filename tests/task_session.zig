const std = @import("std");
const t = std.testing;
const ui = @import("burin").ui;
const tasks = @import("application");
const Session = ui.Session(tasks);

fn progress(app: ui.App) []const u8 {
    return app.pages[0].children[0].row[2].text;
}

test "the interactive example can also ship as ordinary static pages" {
    try ui.validateStatic(tasks.app);
    try t.expectEqualStrings("0 of 2 completed", progress(tasks.app));
}

test "a host can restore hidden edits without activating controls or changing focus" {
    const app = @import("session_disclosures.zig").app;
    var state: ui.State = .{ .focus = 5 };
    try state.restoreControl(app, 4, .{ .field = "Original" });
    try state.restoreControl(app, 3, .{ .disclosure = false });
    try t.expect(state.edited(3) == null and state.edited(4) == null);
    try t.expectError(error.UnknownControl, state.edit(app, 4, "hidden"));
    try t.expectError(error.InvalidValue, state.restoreControl(app, 4, .{ .field = "two\nlines" }));
    try t.expectError(error.NotEditable, state.restoreControl(app, 5, .{ .field = "" }));
    try t.expectError(error.NotEditable, state.restoreControl(app, 4, .{ .disclosure = true }));
    try state.restoreControl(app, 4, .{ .field = "Restored" });
    try state.restoreControl(app, 3, .{ .disclosure = true });
    try t.expect(!state.hasControl(app, 4));
    try t.expect(state.edited(2) == null);
    try state.restoreControl(app, 2, .{ .disclosure = true });
    try t.expectEqualStrings("Restored", state.currentValue(app, 4));
    try t.expectEqual(5, state.focus);
}

test "static modules keep host activation and need no session storage" {
    const Static = ui.Session(struct {
        pub const app = tasks.app;
    });
    try t.expectEqual(0, @sizeOf(Static));
    var session: Static = .{};
    var state: ui.State = .{};
    session.reset();
    try t.expect(!try session.dispatch(&state, 2));
    try t.expectError(error.Required, state.activate(session.current(), 2));
}

test "only accepted updates publish model and view together" {
    const Broken = struct {
        pub const app = tasks.app;
        pub const Interaction = struct {
            pub const Model = struct { count: usize = 0, duplicate: bool = false };
            pub const View = struct {};
            pub fn update(m: *Model, id: u32, _: *const ui.State, _: ui.App) !?u32 {
                m.count += 1;
                if (id == 3) return error.Rejected;
                m.duplicate = id == 4;
                return 0;
            }
            pub fn view(m: *const Model, _: *View) !ui.App {
                if (m.count != 1) return error.LeakedMutation;
                var result = tasks.app;
                if (m.duplicate) result.navigation = &.{.{ .id = 7, .label = "Again", .path = "/" }};
                return result;
            }
        };
    };
    var session: ui.Session(Broken) = .{};
    var state: ui.State = .{};
    try state.edit(session.current(), 10, "draft");
    try t.expectError(error.Rejected, session.dispatch(&state, 3));
    try t.expectError(error.InvalidId, session.dispatch(&state, 4));
    try t.expectEqual(10, state.focus);
    try t.expectEqualStrings("draft", state.value(10));
    try t.expect(try session.dispatch(&state, 5));
}

test "reorder, filter, remove and restore follow task identity" {
    var session: Session = .{};
    var state: ui.State = .{};
    try ui.validate(tasks.app);
    try t.expect(!try session.dispatch(&state, 7));
    try state.edit(session.current(), 10, "discard");
    try state.edit(session.current(), 20, "keep");
    try t.expect(try session.dispatch(&state, 23));
    try t.expectEqual(20, session.current().pages[0].children[3].form.children[1].input.id);
    try t.expectEqual(20, state.focus);
    try t.expect(try session.dispatch(&state, 22));
    try t.expectEqualStrings("1 of 2 completed", progress(session.current()));
    try t.expect(try session.dispatch(&state, 4));
    try t.expectEqualStrings("1 of 2 completed", progress(session.current()));
    try t.expectEqual(0, state.focus);
    try t.expect(!try session.dispatch(&state, 21));
    try t.expect(try session.dispatch(&state, 3));
    try t.expectEqualStrings("keep", state.currentValue(session.current(), 20));
    try state.edit(session.current(), 10, "discard too");
    try t.expect(try session.dispatch(&state, 14));
    try t.expectEqualStrings("1 of 1 completed", progress(session.current()));
    try t.expectEqual(0, state.focus);
    try t.expect(state.edited(10) == null);
    try t.expect(try session.dispatch(&state, 6));
    try t.expectEqualStrings("1 of 2 completed", progress(session.current()));
    try t.expectEqualStrings("Pick up the prints", state.currentValue(session.current(), 10));
    try state.edit(session.current(), 20, " revised ");
    try t.expect(try session.dispatch(&state, 21));
    try t.expect(state.edited(20) == null);
    try state.edit(session.current(), 1, "   ");
    try t.expectError(error.InvalidTitle, session.dispatch(&state, 2));
    try t.expectEqualStrings("   ", state.value(1));
    try state.edit(session.current(), 1, "Walk");
    try t.expect(try session.dispatch(&state, 2));
    try t.expectEqualStrings("1 of 3 completed", progress(session.current()));
    try t.expect(state.edited(1) == null);
    try t.expectEqualStrings("Walk", state.currentValue(session.current(), 30));
    try t.expectEqualStrings("revised", state.currentValue(session.current(), 20));
    session.reset();
    try t.expect(!state.hasControl(session.current(), 30));
}

test "seeded toggle and reorder replay agrees with record keys" {
    var session: Session = .{};
    var state: ui.State = .{};
    var seed: u32 = 947;
    var done = [_]bool{ false, false };
    const counts = [_][]const u8{ "0 of 2 completed", "1 of 2 completed", "2 of 2 completed" };
    var first: u32 = 10;
    for (0..128) |_| {
        seed = seed *% 1664525 +% 1013904223;
        const index = seed >> 31;
        const id = (index + 1) * 10;
        const move = seed & 0x40000000 != 0;
        if (move) first = id else done[index] = !done[index];
        try t.expect(try session.dispatch(&state, id + @as(u32, if (move) 3 else 2)));
        const field = session.current().pages[0].children[3].form.children[1].input;
        const completed = @as(usize, @intFromBool(done[0])) + @intFromBool(done[1]);
        try t.expectEqualStrings(counts[completed], progress(session.current()));
        try t.expectEqual(first, field.id);
        try t.expectEqualStrings(if (done[first / 10 - 1]) "Done" else "Open", field.label);
    }
}

test "replacement in the same keyed slot cannot inherit a draft or focus" {
    const Slots = struct {
        pub const app = tasks.app;
        pub const Interaction = struct {
            pub const Model = struct { generation: u64 = 0 };
            pub const View = struct {};
            pub fn identity(model: *const Model, id: u32) u64 {
                return if (id == 10) model.generation else 0;
            }
            pub fn update(model: *Model, _: u32, _: *const ui.State, _: ui.App) !?u32 {
                model.generation += 1;
                return 0;
            }
            pub fn view(_: *const Model, _: *View) !ui.App {
                return tasks.app;
            }
        };
    };
    var session: ui.Session(Slots) = .{};
    var state: ui.State = .{};
    try state.edit(session.current(), 20, "keep");
    try state.edit(session.current(), 10, "private");
    try t.expect(try session.dispatch(&state, 3));
    try t.expectEqual(0, state.focus);
    try t.expect(state.edited(10) == null);
    try t.expectEqualStrings("keep", state.value(20));
}

test "host capacity rejection preserves the live frame and retry consumes the same draft" {
    const Host = struct {
        fn reject(candidate: ui.App, state: *const ui.State) error{Capacity}!void {
            std.debug.assert(state.viewport_width == 720 and state.page == 0);
            std.debug.assert(state.focus == 1 and state.edited(1) == null);
            std.debug.assert(std.mem.eql(u8, "Third", state.currentValue(candidate, 30)));
            std.debug.assert(std.mem.eql(u8, "draft", state.currentValue(candidate, 20)));
            return error.Capacity;
        }
        fn accept(candidate: ui.App, state: *const ui.State) error{WrongFrame}!void {
            if (state.hasControl(candidate, 40) or !state.hasControl(candidate, 30)) return error.WrongFrame;
        }
    };
    var session: Session = .{};
    var state: ui.State = .{ .viewport_width = 720 };
    try t.expect(try session.dispatch(&state, 12));
    const live = session.current();
    try state.edit(live, 1, "Third");
    try state.edit(live, 20, "draft");
    state.focus = 1;
    for (0..2) |_| {
        try t.expectError(error.Capacity, session.dispatchChecked(&state, 2, Host.reject));
        try t.expectEqual(live.pages.ptr, session.current().pages.ptr);
        try t.expect(!state.hasControl(live, 30));
        try t.expectEqualStrings("Third", state.value(1));
        try t.expectEqualStrings("draft", state.value(20));
        try t.expectEqual(1, state.focus);
    }
    try state.edit(live, 1, "Retry");
    try t.expect(try session.dispatchChecked(&state, 2, Host.accept));
    try t.expectEqualStrings("Retry", state.currentValue(session.current(), 30));
    try t.expect(state.edited(1) == null);
    try t.expectEqualStrings("draft", state.value(20));
}

test "required checks precede update and a nonvalidating submit can change pages" {
    const Forms = struct {
        pub const app: ui.App = .{ .name = "Notes", .pages = &.{
            .{ .path = "/", .title = "Home", .children = &.{} },
            .{ .path = "/edit", .title = "Edit", .children = &.{
                .{ .form = .{ .action = "/", .children = &.{
                    .{ .input = .{ .id = 1, .name = "title", .label = "Title", .required = true } },
                    .{ .checkbox = .{ .id = 2, .name = "agree", .label = "Agree", .required = true } },
                    .{ .submit = .{ .id = 3, .name = "action", .value = "save", .label = "Save" } },
                    .{ .submit = .{ .id = 4, .name = "action", .value = "cancel", .label = "Cancel", .validate = false } },
                } } },
            } },
        } };
        pub const Interaction = struct {
            pub const Model = struct {};
            pub const View = struct {};
            pub fn update(_: *Model, id: u32, _: *const ui.State, _: ui.App) !?u32 {
                if (id == 3) return null;
                return 0;
            }
            pub fn view(_: *const Model, _: *View) !ui.App {
                var result = app;
                result.pages = app.pages[0..1];
                return result;
            }
        };
        fn reject(candidate: ui.App, state: *const ui.State) error{Capacity}!void {
            std.debug.assert(candidate.pages.len == 1 and state.page == 0);
            std.debug.assert(state.focus == 0 and state.edited(1) == null);
            return error.Capacity;
        }
    };
    var session: ui.Session(Forms) = .{};
    var state: ui.State = .{ .page = 1, .focus = 4 };
    try ui.validate(Forms.app);
    try t.expectError(error.Required, session.dispatchChecked(&state, 3, Forms.reject));
    try t.expectEqual(4, state.focus);
    try state.edit(Forms.app, 1, "title");
    try t.expectError(error.Required, session.dispatch(&state, 3));
    try t.expectError(error.Capacity, session.dispatchChecked(&state, 4, Forms.reject));
    try t.expectEqual(1, state.page);
    try t.expectEqual(1, state.focus);
    try t.expectEqualStrings("title", state.value(1));
    try state.edit(Forms.app, 2, "on");
    try t.expect(!try session.dispatchChecked(&state, 3, Forms.reject));
    try t.expect(try session.dispatch(&state, 4));
    try t.expectEqual(0, state.page);
    try t.expectEqual(0, state.focus);
    try t.expect(state.edited(1) == null);
}

const Editors = struct {
    const note: ui.Node = .{ .textarea = .{ .id = 1, .name = "note", .label = "Note" } };
    const actions = [_]ui.Node{
        .{ .submit = .{ .id = 3, .name = "action", .value = "hide", .label = "Hide" } },
        .{ .submit = .{ .id = 4, .name = "action", .value = "show", .label = "Show" } },
        .{ .submit = .{ .id = 5, .name = "action", .value = "change", .label = "Change" } },
        .{ .submit = .{ .id = 6, .name = "action", .value = "replace", .label = "Replace" } },
        .{ .submit = .{ .id = 7, .name = "action", .value = "save", .label = "Save" } },
    };

    fn page(comptime fields: []const ui.Node) ui.App {
        return .{ .name = "Editors", .pages = &.{.{ .path = "/", .title = "Edit", .children = &.{
            .{ .form = .{ .action = "/", .children = fields ++ actions } },
        } }} };
    }

    pub const app = page(&.{
        note,
        .{ .checkbox = .{ .id = 2, .name = "enabled", .label = "Enabled" } },
        .{ .select = .{ .id = 8, .name = "color", .label = "Color", .options = &.{.{ .value = "red", .label = "Red" }} } },
        .{ .input = .{ .id = 9, .name = "title", .label = "Title" } },
        .{ .input = .{ .id = 10, .name = "password", .label = "Password", .kind = .password } },
    });
    const changed = page(&.{
        .{ .input = .{ .id = 1, .name = "note", .label = "Note" } },
        .{ .checkbox = .{ .id = 2, .name = "enabled", .label = "Enabled", .value = "yes" } },
        .{ .select = .{ .id = 8, .name = "color", .label = "Color", .options = &.{.{ .value = "blue", .label = "Blue" }} } },
        .{ .input = .{ .id = 9, .name = "subtitle", .label = "Title" } },
    });

    pub const Interaction = struct {
        pub const Model = struct { action: u32 = 4, generation: u64 = 0 };
        pub const View = struct {};
        pub fn identity(m: *const Model, id: u32) u64 {
            return if (id == 1) m.generation else 0;
        }
        pub fn retainsDraft(_: *const Model, _: u32) bool {
            return true;
        }
        pub fn update(m: *Model, id: u32, _: *const ui.State, _: ui.App) !?u32 {
            m.action = id;
            if (id == 6) m.generation += 1;
            return if (id == 7) 1 else 0;
        }
        pub fn view(m: *const Model, _: *View) !ui.App {
            return switch (m.action) {
                4 => app,
                5 => changed,
                else => comptime page(&.{}),
            };
        }
    };
};

test "only accepted removal discards a password while retaining ordinary edits" {
    const Host = struct {
        fn reject(candidate: ui.App, state: *const ui.State) !void {
            try t.expect(!state.hasControl(candidate, 10));
            try t.expect(state.edited(10) == null);
            try t.expectEqualStrings("draft", state.value(9));
            return error.Capacity;
        }
    };
    var session: ui.Session(Editors) = .{};
    var state: ui.State = .{};
    try state.edit(session.current(), 9, "draft");
    try state.edit(session.current(), 10, "placeholder");
    try t.expect(try session.dispatch(&state, 4));
    try t.expectEqualStrings("placeholder", state.value(10));

    try t.expectError(error.Capacity, session.dispatchChecked(&state, 3, Host.reject));
    try t.expect(state.hasControl(session.current(), 10));
    try t.expectEqual(10, state.focus);
    try t.expectEqualStrings("placeholder", state.value(10));

    try t.expect(try session.dispatch(&state, 3));
    try t.expect(state.edited(10) == null);
    try t.expect(try session.dispatch(&state, 4));
    try t.expect(state.hasControl(session.current(), 10));
    try t.expect(state.edited(10) == null);
    try t.expectEqualStrings("draft", state.value(9));
}

test "filtered drafts require compatible controls even after rejected projection" {
    const Host = struct {
        calls: usize = 0,
        pub fn check(self: *@This(), candidate: ui.App, state: *const ui.State) !void {
            self.calls += 1;
            try t.expect(state.hasControl(candidate, 1));
            try t.expect(state.edited(1) == null);
            return error.Capacity;
        }
    };
    var host: Host = .{};
    var session: ui.Session(Editors) = .{};
    var state: ui.State = .{};
    try state.edit(session.current(), 1, "two\nlines");
    try state.edit(session.current(), 2, "");
    try state.edit(session.current(), 8, "red");
    try state.edit(session.current(), 9, "draft");
    for (0..3) |_| try t.expect(try session.dispatch(&state, 3));
    try t.expectError(error.Capacity, session.dispatchChecked(&state, 5, &host));
    try t.expectEqual(1, host.calls);
    try t.expect(!state.hasControl(session.current(), 1));
    try t.expect(try session.dispatch(&state, 4));
    try t.expectEqualStrings("two\nlines", state.value(1));
    try t.expectEqualStrings("", state.edited(2).?);
    try t.expectEqualStrings("red", state.value(8));
    try t.expectEqualStrings("draft", state.value(9));
    try t.expect(try session.dispatch(&state, 3));
    try t.expect(try session.dispatch(&state, 5));
    for ([_]u32{ 1, 2, 8, 9 }) |id| try t.expect(state.edited(id) == null);
}

test "replacement and consumption while filtered compact the surviving drafts" {
    var session: ui.Session(Editors) = .{};
    var state: ui.State = .{};
    for ([_]u32{ 6, 7 }) |action| {
        try state.edit(session.current(), 1, "private");
        try state.edit(session.current(), 9, "keep");
        try t.expect(try session.dispatch(&state, 3));
        try t.expect(try session.dispatch(&state, action));
        try t.expectEqual(9, state.entries[0].id);
        try t.expect(try session.dispatch(&state, 4));
        try t.expect(state.edited(1) == null);
        try t.expectEqualStrings("keep", state.value(9));
        session.reset();
        state = .{};
    }
}

test "oversized filtered names reject the update without losing edits" {
    const LongNames = struct {
        pub const Interaction = Editors.Interaction;
        pub const app = Editors.page(&.{
            .{ .textarea = .{ .id = 1, .name = &@as([16 * 1024 + 1]u8, @splat('n')), .label = "Note" } },
            .{ .input = .{ .id = 9, .name = "title", .label = "Title" } },
        });
    };
    var session: ui.Session(LongNames) = .{};
    var state: ui.State = .{};
    try ui.validate(session.current());
    try state.edit(session.current(), 1, "oversized name");
    try state.edit(session.current(), 9, "keep");
    try t.expectError(error.Capacity, session.dispatch(&state, 3));
    try t.expect(state.hasControl(session.current(), 1));
    try t.expectEqual(9, state.focus);
    try t.expectEqualStrings("oversized name", state.value(1));
    try t.expectEqualStrings("keep", state.value(9));
}
