const ui = @import("burin").ui;

const sample_image = ui.Node{ .image = .{
    .src = "/assets/sample.webp",
    .alt = "A sample",
    .width = 120,
    .height = 80,
    .fit = .cover,
    .blend = .multiply,
} };

const icon_figure = ui.Node{ .figure = .{
    .image = .{
        .src = "/assets/icons.webp",
        .alt = "Icon",
        .width = 32,
        .height = 32,
        .sprite = .{ .columns = 4, .rows = 3, .column = 3, .row = 2 },
    },
    .caption = "Selected icon",
} };

pub const app: ui.App = .{
    .name = "Media",
    .max_width = 960,
    .tokens = .{ .body_font = "Book", .display_font = "Display" },
    .font_faces = &.{
        .{ .family = "Book", .src = "/fonts/book.woff2" },
        .{ .family = "Display", .src = "/fonts/display.woff2", .weight = 700 },
    },
    .styles = &.{
        .{ .role = .heading, .style = .{ .letter_spacing = -0.045 } },
    },
    .navigation = &.{
        .{ .id = 1, .label = "Overview", .path = "/" },
        .{ .id = 2, .label = "Detail", .path = "/detail.html" },
    },
    .pages = &.{
        .{ .path = "/", .title = "Media", .children = &.{
            .{ .heading = "Media specimen" },
            .{ .text = "Typography, blended images, and sprite figures." },
            sample_image,
            icon_figure,
        } },
        .{ .path = "/detail.html", .title = "Detail", .children = &.{
            .{ .heading = "Detail" },
            .{ .text = "Client-rendered media route." },
            sample_image,
            icon_figure,
        } },
    },
};
