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

// A length an image leaves out follows its own ratio, never the flex line.
// The wide image is 160x80 and the banner 800x400. The cell is declared 2:1.
const wide = "/assets/wide.webp";
const wide_cell: ui.Sprite = .{ .columns = 4, .rows = 3, .column = 3, .row = 2, .cell_width = 2, .cell_height = 1 };

const sizing_column = ui.arrange(.{ .tracks = &.{ .{ .fixed = 400 }, .{ .weight = 1 } }, .collapse_below = 700 }, .{ .row = &.{
    .{ .column = &.{
        .{ .image = .{ .src = wide, .alt = "Cover by height", .height = 40, .fit = .cover } },
        .{ .image = .{ .src = wide, .alt = "Contain by height", .height = 40 } },
        .{ .image = .{ .src = wide, .alt = "By width", .width = 100 } },
        .{ .image = .{ .src = wide, .alt = "Natural" } },
        .{ .image = .{ .src = "/assets/banner.webp", .alt = "Clamped natural" } },
        .{ .image = .{ .src = "/assets/icons.webp", .alt = "Sprite by height", .height = 40, .fit = .cover, .sprite = wide_cell } },
        .{ .image = .{ .src = "/assets/icons.webp", .alt = "Sprite by width", .width = 60, .sprite = wide_cell } },
    } },
    .{ .text = "Images keep their ratio in a 400px column." },
} });

const sizing_tracks = ui.arrange(.{ .tracks = &.{ .{ .fixed = 120 }, .{ .weight = 1 } }, .collapse_below = 700 }, .{ .row = &.{
    .{ .image = .{ .src = wide, .alt = "Track natural" } },
    .{ .image = .{ .src = wide, .alt = "Track by height", .height = 100 } },
} });

const sizing_row = ui.Node{ .row = &.{
    .{ .image = .{ .src = wide, .alt = "Row by width", .width = 40 } },
    .{ .image = .{ .src = wide, .alt = "Row by height", .height = 80 } },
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
            .{ .title = "Sizing" },
            sizing_column,
            sizing_tracks,
            sizing_row,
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
