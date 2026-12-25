const ui = @import("burin").ui;

// Four siblings, with independent horizontal and vertical descendants.
const block = ui.styled(.{ .min_height = 160 }, .{ .text = "Proof" });
const stack: [9]ui.Node = @splat(block);
const reel = ui.arrange(.{
    .scroll = true,
    .scroll_id = 42,
    .tracks = &.{ .{ .fixed = 370 }, .{ .fixed = 350 }, .{ .fixed = 360 } },
}, .{ .row = &.{ .{ .text = "Left" }, .{ .text = "Middle" }, .{ .text = "Right" } } });
const pane = ui.arrange(.{ .scroll = true, .scroll_id = 23 }, .{ .column = &.{
    .{ .title = "Inspector" },
    ui.arrange(.{ .scroll = true, .scroll_id = 37, .height = .{ .fixed = 180 } }, .{ .column = &([_]ui.Node{
        .{ .link = .{ .id = 1, .label = "Inspect", .path = "/detail.html" } },
        reel,
    } ++ stack) }),
    .{ .column = &stack },
} });
const layout = ui.arrange(.{
    .height = .{ .fixed = 430 },
    .collapse_below = 700,
    .tracks = &.{ .{ .fixed = 92 }, .{ .weight = 1 }, .{ .weight = 2 }, .{ .fixed = 100 } },
}, .{ .row = &.{
    .{ .text = "First" },
    ui.arrange(.{ .scroll = true }, .{ .column = &stack }),
    pane,
    ui.arrange(.{ .scroll = true, .scroll_id = 9 }, .{ .column = &stack }),
} });

pub const app: ui.App = .{
    .name = "Scroll regions",
    .show_name = false,
    .pages = &.{
        .{ .path = "/", .title = "Regions", .children = &.{layout} },
        .{ .path = "/detail.html", .title = "Detail", .children = &.{
            ui.arrange(.{ .scroll = true, .scroll_id = 61, .height = .{ .fixed = 210 } }, .{ .column = &stack }),
            .{ .link = .{ .id = 2, .label = "All regions", .path = "/" } },
            .{ .link = .{ .id = 3, .label = "More regions", .path = "/", .query = "page=2" } },
        } },
    },
};
