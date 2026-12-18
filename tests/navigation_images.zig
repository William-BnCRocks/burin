const ui = @import("burin").ui;

// Images without dimensions have no height until they load, so a restored
// offset is clamped both in the viewport and inside the data scroll region.
// The persistent panel below the view adds its own image to the page height.
pub const app: ui.App = .{
    .name = "Delayed images",
    .navigation = &.{
        .{ .id = 1, .label = "Overview", .path = "/" },
        .{ .id = 2, .label = "Other", .path = "/other.html" },
    },
    .pages = &.{
        .{ .path = "/", .title = "Overview", .children = &.{
            .{ .heading = "Overview" },
            ui.arrange(.{ .scroll = true, .scroll_id = 5, .height = .{ .fixed = 200 } }, .{ .column = &.{
                .{ .image = .{ .src = "/assets/pane.png", .alt = "" } },
                .{ .text = "Pane end" },
            } }),
            .{ .image = .{ .src = "/assets/tall.png", .alt = "" } },
            .{ .text = "Page end" },
        } },
        .{ .path = "/other.html", .title = "Other", .children = &.{
            .{ .heading = "Other" },
            .{ .image = .{ .src = "/assets/other.png", .alt = "" } },
        } },
    },
    .panel = &.{
        .{ .image = .{ .src = "/assets/aside.png", .alt = "" } },
    },
};
