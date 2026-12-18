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

const route_photo = ui.Node{ .image = .{
    .src = "assets/photo.webp",
    .alt = "Route photo",
    .width = 48,
    .height = 48,
} };

const route_sprite = ui.Node{ .image = .{
    .src = "assets/sprite.webp",
    .alt = "Route sprite",
    .width = 32,
    .height = 32,
    .sprite = .{ .columns = 4, .rows = 3, .column = 3, .row = 2 },
} };

const panel_photo = ui.Node{ .image = .{
    .src = "assets/panel.webp",
    .alt = "Panel photo",
    .width = 32,
    .height = 32,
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
        .{ .id = 2, .label = "Detail", .path = "/gallery/detail.html" },
    },
    .pages = &.{
        .{ .path = "/", .title = "Media", .children = &.{
            .{ .heading = "Media specimen" },
            .{ .text = "Typography, blended images, and sprite figures." },
            sample_image,
            icon_figure,
            route_sprite,
        } },
        .{ .path = "/gallery/detail.html", .title = "Detail", .children = &.{
            .{ .heading = "Detail" },
            .{ .text = "Client-rendered media route." },
            sample_image,
            icon_figure,
            route_photo,
            route_sprite,
        } },
    },
    .panel = &.{
        .{ .title = "Persistent" },
        panel_photo,
    },
};
