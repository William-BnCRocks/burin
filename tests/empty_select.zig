// zig test -j2 --dep burin -Mroot=tests/empty_select.zig -Mburin=src/root.zig
const std = @import("std");
const t = std.testing;
const burin = @import("burin");
const ui = burin.ui;
const choices = @import("components_choices.zig").app;

test "empty select stays identifiable but skips Tab, pointer and accessibility activation" {
    const ga = try t.allocator.create(burin.atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    var buf: [2048]burin.instance.Instance = undefined;
    var b = burin.kit.DrawBuilder.init(&buf, &burin.theme.LIGHT, ga);
    var actions = burin.a11y.ActionSurface.init(1);
    var state: ui.State = .{ .focus = 3 };
    var input: ui.input.Input = .{ .app = choices, .state = &state, .surface = &actions };
    try ui.draw.draw(choices, &state, try burin.viewport.ViewportMetrics.desktop(599, 900, 1), &b, &actions);
    const empty = actions.findById(3).?;
    try t.expectEqualStrings("Empty: ", empty.labelSlice());
    try t.expect(!empty.enabled and !empty.canFocus() and !empty.canInvoke());
    try t.expectEqual(0, actions.focused_action_id);
    try t.expectError(error.ActionDisabled, actions.focusById(3));
    state.focus = 2;
    var inbox: burin.a11y.ActionInbox(2) = .{};
    try t.expectError(error.ActionDisabled, actions.invokeById(3, .uia_invoke, &inbox));
    _ = try input.desktop(.{ .tab_key = .{ .shift = false } });
    try t.expectEqual(4, state.focus);
    _ = try input.desktop(.{ .tab_key = .{ .shift = true } });
    try t.expectEqual(2, state.focus);
    for ([_]u32{ 3, 2 }) |id| {
        const p = actions.findById(id).?.centerLogical();
        _ = try input.desktop(.{ .pointer_down = .{ .x = p[0], .y = p[1], .button = 0 } });
        try t.expectEqual(id == 2, input.press != null);
        _ = try input.desktop(.{ .pointer_up = .{ .x = p[0], .y = p[1], .button = 0 } });
    }
    try t.expectEqualStrings("a&b", state.currentValue(choices, 2));
}

test "empty select matches commands but cannot be enabled by a visibility report" {
    var app = choices;
    app.commands = &.{
        .{ .id = 10, .title = "Empty", .binding = .{ .key = 'e' }, .action = .{ .activate = 3 } },
        .{ .id = 11, .title = "Sort", .action = .{ .activate = 2 } },
    };
    try ui.validate(app);
    var state: ui.State = .{};
    var c: ui.CommandState = .{ .native_projection = true };
    c.resize(app, &state, 599);
    try t.expect(state.hasControl(app, 3));
    try t.expect(!ui.State.canActivate(app, 0, 3));
    try t.expectEqual(1, c.event(app, &state, 11, 3, ""));
    try t.expectEqual(0, c.event(app, &state, 5, 512 | 'e', ""));
    try t.expectEqual(1, c.event(app, &state, 1, 0, ""));
    try t.expectEqual(2, c.count);
    try t.expectEqual(0, c.get(app, 4, 0));
    try t.expectEqual(1, c.selected);
    try t.expectEqual(0, c.event(app, &state, 3, 0, ""));
    try t.expectEqual(2, c.event(app, &state, 5, 13, ""));
    try t.expectEqual(2, c.activation);
    c.resize(app, &state, 600);
    try t.expectEqual(1, c.event(app, &state, 1, 0, ""));
    try t.expectEqual(1, c.count);
    try t.expectEqual(11, c.get(app, 15, 0));
}

test "empty select HTML keeps required validation and a real empty-valued option" {
    const app: ui.App = .{ .name = "Test", .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
        .{ .form = .{ .action = "/save", .children = &.{
            .{ .select = .{ .id = 1, .name = "absent", .label = "Absent", .options = &.{} } },
            .{ .select = .{ .id = 2, .name = "needed", .label = "Needed", .required = true, .options = &.{} } },
            .{ .select = .{ .id = 3, .name = "blank", .label = "Blank", .options = &.{.{ .label = "None", .value = "" }} } },
            .{ .submit = .{ .id = 4, .name = "save", .label = "Save", .value = "yes" } },
        } } },
    } }} };
    var state: ui.State = .{};
    var buf: [16384]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try ui.web.documentWithOptions(app, &state, &out, .{});
    for ([_][]const u8{
        "name=\"absent\" disabled></select>",
        "name=\"needed\" required aria-disabled=\"true\" tabindex=\"-1\"></select>",
        "name=\"blank\"><option value=\"\">None</option></select>",
    }) |part| try t.expect(std.mem.find(u8, out.buffered(), part) != null);
    try t.expect(ui.State.canActivate(app, 0, 3));
    _ = try state.activate(app, 3);
    try t.expectEqualStrings("", state.edited(3).?);
    try t.expectError(error.Required, state.activate(app, 4));
    try t.expectEqual(4, state.focus);
}
