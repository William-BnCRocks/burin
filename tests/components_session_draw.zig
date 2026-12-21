const std = @import("std");
const t = std.testing;
const b = @import("burin");
const ui = b.ui;
const Application = @import("application");

const Canvas = struct {
    atlas: b.atlas.GlyphAtlas = undefined,
    buf: [8192]b.instance.Instance = undefined,
    surface: b.a11y.ActionSurface = undefined,
    state: ui.State = .{},
    input: ui.input.Input = undefined,
    bar_width: f32 = 0,
    used: usize = 0,

    fn init(self: *Canvas, session: anytype) void {
        self.atlas.initInPlace();
        self.surface.initInPlace(1);
        self.state = .{};
        self.input = .initSession(session, &self.state, &self.surface);
    }

    fn draw(self: *Canvas, width: f32, mixed: bool) !void {
        var builder = b.kit.DrawBuilder.init(&self.buf, &b.theme.LIGHT, &self.atlas);
        try render(self.input.app, &self.state, width, mixed, &builder, &self.surface);
        self.used = builder.slice().len;
        if (mixed) self.bar_width = self.buf[self.used - 1].rect[2];
    }

    fn render(app: ui.App, state: *const ui.State, width: f32, mixed: bool, builder: *b.kit.DrawBuilder, surface: *b.a11y.ActionSurface) !void {
        const height: f32 = if (mixed) 3992 else 4000;
        const vp = try b.viewport.ViewportMetrics.desktop(width, height, 1);
        try ui.draw.draw(app, state, vp, builder, surface);
        try t.expect(!surface.truncated and builder.slice().len != 0);
        if (mixed) {
            // Reserve the strip below the component viewport for a task count.
            var rows: u32 = 0;
            for (surface.items[0..surface.count]) |item| {
                if (item.action_id % 10 == 0) rows += 1;
            }
            const bar: f32 = @floatFromInt(rows * 10 + 1);
            try builder.rect(0, height, bar, 8, .{ 0, 0, 1, 1 }, .{ 0, 0, 0, 0 }, 0, 0);
            const list = builder.slice();
            const rect = list[list.len - 1].rect;
            try t.expectEqual(height, rect[1]);
        }
    }

    fn center(self: *Canvas, id: u32) ![2]f32 {
        const item = self.surface.findById(id) orelse return error.MissingAction;
        return item.centerLogical();
    }

    fn down(self: *Canvas, id: u32) ![2]f32 {
        const p = try self.center(id);
        _ = try self.input.desktop(.{ .pointer_down = .{ .x = p[0], .y = p[1], .button = 0 } });
        return p;
    }

    fn click(self: *Canvas, id: u32) !ui.Effect {
        const p = try self.down(id);
        return self.input.desktop(.{ .pointer_up = .{ .x = p[0], .y = p[1], .button = 0 } });
    }
};

test "task edits and selection survive mixed and fully drawn frames" {
    const Session = ui.Session(Application);
    try t.expect(Session.dynamic);
    const session = try t.allocator.create(Session);
    defer t.allocator.destroy(session);
    session.* = .{};
    const c = try t.allocator.create(Canvas);
    defer t.allocator.destroy(c);
    c.init(session);
    try c.draw(960, false);
    try t.expect(try c.click(1) == .none);
    _ = try c.input.desktop(.{ .text_input = "Check the forecast" });
    try t.expect(try c.click(2) == .none);
    try t.expectEqual(0, c.surface.count);
    try t.expectEqual(1, c.state.focus);
    try t.expectEqualStrings("", c.state.currentValue(session.current(), 1));

    _ = try c.input.desktop(.{ .resize = .{ .width = 390, .height = 4000, .scale_factor = 1 } });
    try c.draw(390, true);
    const title = for (c.surface.items[0..c.surface.count]) |item| {
        const id = item.action_id;
        if (id % 10 == 0 and std.mem.eql(u8, c.state.currentValue(session.current(), id), "Check the forecast")) break id;
    } else return error.MissingTask;
    const p = try c.center(title + 2);
    var device: b.mobile.MobileState = .{};
    var point: b.mobile.TouchPoint = .{ .logical_x = p[0], .logical_y = p[1] };
    _ = try c.input.touch(&device, point);
    point.phase = @backingInt(b.mobile.TouchPhase.ended);
    try t.expect(try c.input.touch(&device, point) == .none);
    try t.expectEqual(0, c.surface.count);
    try c.draw(390, true);
    c.state.focus = 4;
    try t.expect(try c.input.activateFocused() == .none);
    try c.draw(960, false);
    try t.expect(c.surface.findById(title) == null);
    try t.expect(try c.click(5) == .none);
    try c.draw(960, true);
    const before = c.bar_width;
    try t.expect(try c.click(title) == .none);
    try t.expectEqual(title, c.state.focus);
    try t.expect(try c.click(title + 4) == .none);
    try t.expectEqual(0, c.state.focus);
    try c.draw(960, true);
    try t.expectEqual(before - 10, c.bar_width);
    try c.draw(960, false);
    try t.expect(c.surface.findById(title) == null);
}

const Projection = struct {
    atlas: b.atlas.GlyphAtlas,
    buf: [8192]b.instance.Instance,
    surface: b.a11y.ActionSurface,
    width: f32,
    mixed: bool,
    limit: usize,
    used: usize,

    pub fn check(self: *Projection, app: ui.App, state: *const ui.State) !void {
        try t.expectEqualStrings("", state.currentValue(app, 1));
        try t.expectEqualStrings("Buy paper", state.currentValue(app, 30));
        var builder = b.kit.DrawBuilder.init(self.buf[0..self.limit], &b.theme.LIGHT, &self.atlas);
        try Canvas.render(app, state, self.width, self.mixed, &builder, &self.surface);
        self.used = builder.slice().len;
    }
};

test "a larger task frame can retry the same submit after mixed or full draw overflow" {
    const session = try t.allocator.create(ui.Session(Application));
    defer t.allocator.destroy(session);
    const c = try t.allocator.create(Canvas);
    defer t.allocator.destroy(c);
    const next = try t.allocator.create(Projection);
    defer t.allocator.destroy(next);

    for ([_]bool{ false, true }) |mixed| {
        session.* = .{};
        c.init(session);
        next.width = if (mixed) 390 else 960;
        next.mixed = mixed;
        next.surface.initInPlace(1);
        next.atlas.initInPlace();
        c.input = .initSessionChecked(session, &c.state, &c.surface, next);
        var commands: ui.CommandState = .{ .native_projection = true, .activation = 2 };
        commands.visibility[0] = .{ .target = 2, .visible = false };
        commands.visibility_count = 1;
        c.input.command_state = &commands;
        try c.draw(next.width, mixed);
        _ = try c.click(1);
        _ = try c.input.desktop(.{ .text_input = "Buy paper" });
        _ = try c.input.desktop(.{ .tab_key = .{ .shift = false } });
        try c.draw(next.width, mixed);
        try t.expectEqual(2, c.state.focus);
        const generation = c.surface.generation;
        const count = c.surface.count;
        const center = try c.center(2);
        next.limit = c.used;
        try t.expectError(error.BufferFull, c.click(2));
        try t.expectEqual(2, commands.activation);
        try t.expectEqual(1, commands.visibility_count);
        try t.expect(!commands.visibility[0].visible);
        try t.expectEqual(generation, c.surface.generation);
        try t.expectEqual(count, c.surface.count);
        try t.expectEqual(center, try c.center(2));
        try t.expectEqual(2, c.surface.focused_action_id);
        try t.expectEqual(2, c.state.focus);
        try t.expectEqualStrings("Buy paper", c.state.currentValue(c.input.app, 1));
        try t.expectEqualStrings("", c.state.currentValue(session.current(), 30));

        // Start both replacement draws with empty glyph caches so atlas
        // coordinates can be compared along with the rest of each instance.
        next.atlas.initInPlace();
        next.limit = next.buf.len;
        try t.expect(try c.input.activateFocused() == .none);
        try t.expect(commands.native_projection);
        try t.expectEqual(0, commands.activation);
        try t.expectEqual(0, commands.visibility_count);
        try t.expectEqual(next.width, commands.viewport_width.?);
        try t.expectEqual(0, c.surface.count);
        try t.expectEqualStrings("", c.state.currentValue(c.input.app, 1));
        try t.expectEqualStrings("Buy paper", c.state.currentValue(session.current(), 30));
        try t.expect(next.used > c.used);
        c.atlas.initInPlace();
        try c.draw(next.width, mixed);
        try t.expectEqualSlices(b.instance.Instance, next.buf[0..next.used], c.buf[0..c.used]);
        try t.expectEqual(next.surface.count, c.surface.count);
        try t.expect(c.surface.findById(30) != null);
        try t.expect(c.surface.findById(40) == null);
        if (mixed) try t.expectEqual(31, c.bar_width);
    }
}

const Review = struct {
    pub const app: ui.App = .{ .name = "Review", .pages = &.{.{ .path = "/", .title = "Review", .children = &.{
        .{ .form = .{ .action = "/send", .children = &.{
            .{ .input = .{ .id = 1, .name = "title", .label = "Title", .required = true } },
            .{ .submit = .{ .id = 2, .name = "send", .value = "yes", .label = "Send" } },
            .{ .submit = .{ .id = 3, .name = "save", .value = "yes", .label = "Save" } },
        } } },
    } }} };

    pub const Interaction = struct {
        pub const Model = struct { saved: bool = false };
        pub const View = struct {};

        pub fn update(model: *Model, id: u32, state: *const ui.State, _: ui.App) !?u32 {
            if (id == 2) return null;
            if (id != 3 or model.saved) return error.UnexpectedDispatch;
            model.saved = true;
            if (!std.mem.eql(u8, state.value(1), "ok")) return error.InvalidTitle;
            return 0;
        }

        pub fn view(model: *const Model, _: *View) !ui.App {
            var next = app;
            if (model.saved) next.name = "Saved";
            return next;
        }
    };
};

test "rejected submits retain actions and successful submits retire even identical targets" {
    var session: ui.Session(Review) = .{};
    const c = try t.allocator.create(Canvas);
    defer t.allocator.destroy(c);
    c.init(&session);
    var commands: ui.CommandState = .{ .native_projection = true, .activation = 3 };
    c.input.command_state = &commands;
    try c.draw(640, false);
    const generation = c.surface.generation;
    try t.expectError(error.Required, c.click(3));
    try t.expectEqual(1, c.state.focus);
    _ = try c.input.desktop(.{ .text_input = "o" });
    try t.expectError(error.InvalidTitle, c.click(3));
    try t.expectEqual(3, commands.activation);
    try t.expectEqual(generation, c.surface.generation);
    try t.expectEqual(1, c.surface.focused_action_id);
    try t.expectEqualStrings("Review", session.current().name);
    _ = try c.input.desktop(.{ .text_input = "k" });
    try t.expect(try c.click(2) == .submit);
    try t.expectEqual(3, commands.activation);

    _ = try c.input.desktop(.{ .tab_key = .{ .shift = false } });
    try t.expectEqual(3, c.state.focus);
    const p = try c.down(3);
    var pending = c.input;
    try t.expect(try c.input.activateFocused() == .none);
    try t.expectEqualStrings("Saved", c.input.app.name);
    try t.expectEqual(0, commands.activation);
    try t.expectEqual(640, commands.viewport_width.?);
    try t.expectEqual(0, c.surface.count);
    try c.draw(640, false);
    try t.expect(c.surface.generation != generation);
    pending.app = session.current();
    try t.expect(try pending.desktop(.{ .pointer_up = .{ .x = p[0], .y = p[1], .button = 0 } }) == .none);
    try t.expectEqual(3, c.surface.count);
}
