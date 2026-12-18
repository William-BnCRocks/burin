const ui = @import("burin").ui;
pub const app: ui.App = .{
    .name = "Plain",
    .navigation = &.{.{ .id = 2, .label = "Archive", .path = "/archive.html" }},
    .pages = &.{
        .{ .title = "Home", .path = "/", .children = &.{.{ .heading = "Home" }} },
        .{ .title = "Archive", .path = "/archive.html", .children = &.{.{ .heading = "Archive" }} },
    },
};
