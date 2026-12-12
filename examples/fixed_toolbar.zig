const std = @import("std");
const burin = @import("burin");

const Surface = burin.a11y.ActionSurface;
const Item = burin.a11y.ActionItem;
const theme = burin.theme.DARK;

// The toolbar has no viewport argument. Its coordinates are part of the design.
pub fn draw(ui: anytype, live: *Surface) !void {
    const items = [_]Item{
        Item.init(11, "Back", true, .{ 20, 44, 80, 48 }),
        Item.init(12, "Play", true, .{ 112, 44, 96, 48 }),
        Item.init(13, "Next", true, .{ 220, 44, 80, 48 }),
    };
    const focus = for (items) |item| {
        if (item.action_id == live.focused_action_id) break item.action_id;
    } else items[0].action_id;
    for (items) |item| {
        const r = item.rect;
        if (item.action_id == focus)
            try ui.rect(r[0] - 4, r[1] - 4, r[2] + 8, r[3] + 8, @splat(0), theme.success, 2, 16);
        const primary = item.action_id == 12;
        try ui.button(r[0], r[1], r[2], r[3], item.labelSlice(), 16, if (primary) theme.text_primary else theme.surface_elevated, theme.border, if (primary) theme.bg else theme.text_primary, 12, item.action_id);
    }
    if (ui.truncated) return error.BufferFull;
    live.publish(&items);
    if (live.count != items.len) return error.MissingToolbarAction;
    for (live.slice(), items) |actual, expected| {
        if (actual.action_id != expected.action_id or !actual.canInvoke() or !actual.canFocus() or
            !std.mem.eql(u8, actual.labelSlice(), expected.labelSlice())) return error.InvalidToolbarAction;
    }
}

pub const background = theme.bg;

pub fn sweepWidths() !usize {
    const profiles = [_]burin.ViewportMetrics{
        .{ .width_dp = 320, .height_dp = 136 },
        .{ .width_dp = 320, .height_dp = 480, .scale_factor = 2, .safe_area = .{ .top = 32 }, .keyboard_inset = 230 },
    };
    var storage: [32]burin.instance.Instance = undefined;
    var live = Surface.init(9);
    var ui = burin.kit.HeadlessDrawBuilder.init(&storage, &theme);
    try draw(&ui, &live);
    var widths = try burin.ui_explorer.WidthSweep.init(320, 900, &profiles);
    var count: usize = 0;
    while (try widths.next()) |case| {
        errdefer std.debug.print("fixed toolbar failed at {d}x{d} dp\n", .{ case.viewport.width_dp, case.viewport.height_dp });
        try burin.screen_test.verify(case.viewport, ui.slice(), background, &live);
        count += 1;
    }
    return count;
}

test "an immutable toolbar can use the same checks without choosing layout variants" {
    try std.testing.expectEqual(1162, try sweepWidths());
}

test "the focus ring moves while toolbar hit targets stay fixed" {
    var live = Surface.init(9);
    var storage: [32]burin.instance.Instance = undefined;
    live.publish(&.{Item.init(90, "Other", true, .{ 0, 0, 40, 40 })});
    const before = live;
    var tiny = burin.kit.HeadlessDrawBuilder.initTruncating(storage[0..2], &theme);
    try std.testing.expectError(error.BufferFull, draw(&tiny, &live));
    try std.testing.expectEqualDeep(before, live);
    for ([_]u32{ 11, 12, 13 }) |id| {
        var ui = burin.kit.HeadlessDrawBuilder.init(&storage, &theme);
        try draw(&ui, &live);
        try std.testing.expectEqual(id, live.focused_action_id);
        const r = live.findById(id).?.rect;
        var rings: usize = 0;
        for (ui.slice()) |inst| {
            if (!std.meta.eql(inst.border_rgba, theme.success)) continue;
            try std.testing.expectEqual([4]f32{ r[0] - 4, r[1] - 4, r[2] + 8, r[3] + 8 }, inst.rect);
            rings += 1;
        }
        try std.testing.expectEqual(1, rings);
        _ = live.navigate(.next);
    }
}
