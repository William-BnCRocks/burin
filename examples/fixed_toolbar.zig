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
    for (items) |item| {
        const r = item.rect;
        const primary = item.action_id == 12;
        try ui.button(r[0], r[1], r[2], r[3], item.labelSlice(), 16, if (primary) theme.text_primary else theme.surface_elevated, theme.border, if (primary) theme.bg else theme.text_primary, 12, item.action_id);
    }
    live.publish(&items);
}

pub const background = theme.bg;

pub fn sweepWidths() !void {
    const profiles = [_]burin.ViewportMetrics{
        .{ .width_dp = 320, .height_dp = 136 },
        .{ .width_dp = 320, .height_dp = 480, .scale_factor = 2, .safe_area = .{ .top = 32 }, .keyboard_inset = 230 },
    };
    var storage: [32]burin.instance.Instance = undefined;
    var live = Surface.init(9);
    var ui = burin.kit.HeadlessDrawBuilder.init(&storage, &theme);
    try draw(&ui, &live);
    var widths = try burin.ui_explorer.WidthSweep.init(320, 900, &profiles);
    while (try widths.next()) |case| {
        errdefer std.debug.print("fixed toolbar failed at {d}x{d} dp\n", .{ case.viewport.width_dp, case.viewport.height_dp });
        try burin.screen_test.verify(case.viewport, ui.slice(), background, &live);
    }
}

test "an immutable toolbar can use the same checks without choosing layout variants" {
    try sweepWidths();
}
