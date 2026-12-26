//! Fixture app for the browser test of media, code, copy and toggle nodes.
//! It has no client router, as when a server renders every page.
const ui = @import("burin").ui;

pub const document_options: ui.web.DocumentOptions = .{
    .icon = "/media/icon.svg",
    .color_scheme = .light_dark,
    .theme_color = 0x165d53ff,
    .styles = .{ .linked = "/assets/site.css" },
};

const main_page = [_]ui.Node{
    .{ .heading = "Controls" },
    .{ .link = .{ .id = 90, .label = "Nested page", .path = "/nested/page.html" } },
    .{ .row = &.{
        .{ .action = .{ .id = 1, .label = "Copy key", .active_label = "Copied", .does = .{ .copy = .{ .text = "one\r\n\"<two>\" & 'three'\n" } } } },
        .{ .action = .{ .id = 2, .label = "Copy plain", .does = .{ .copy = .{ .text = "plain" } } } },
        .{ .action = .{ .id = 3, .label = "Copy never", .active_label = "Wrong", .enabled = false, .does = .{ .copy = .{ .text = "never" } } } },
    } },
    .{ .row = &.{
        .{ .action = .{ .id = 4, .label = "Show filters", .active_label = "Hide filters", .does = .{ .toggle = .{ .disclosure = 10 } } } },
        .{ .action = .{ .id = 5, .label = "Show inner", .does = .{ .toggle = .{ .disclosure = 12 } } } },
        .{ .action = .{ .id = 6, .label = "Open settings", .does = .{ .toggle = .{ .disclosure = 20 } } } },
    } },
    .{ .disclosure = .{ .id = 10, .summary = "Filters", .children = &.{.{ .text = "Every filter" }} } },
    .{ .disclosure = .{ .id = 11, .summary = "Outer", .children = &.{
        .{ .disclosure = .{ .id = 12, .summary = "Inner", .children = &.{.{ .text = "Innermost" }} } },
    } } },
    ui.styled(.{ .padding = 0, .border_width = 0, .font_size = 12 }, .{ .disclosure = .{ .summary = "Bare", .children = &.{.{ .text = "Unpadded" }} } }),
    .{ .disclosure = .{ .id = 20, .summary = "Settings", .overlay = true, .children = &.{
        .{ .title = "Every setting" },
        .{ .action = .{ .id = 21, .label = "Close settings", .does = .{ .toggle = .{ .disclosure = 20 } } } },
    } } },
    .{ .image = .{ .src = "/media/small.svg", .alt = "Plan", .width = 160, .height = 90, .href = "/media/full.svg" } },
    .{ .figure = .{ .image = .{ .src = "/media/small.svg", .alt = "Cell", .width = 64, .height = 36, .href = "/media/full.svg", .sprite = .{ .columns = 1, .rows = 1, .column = 0, .row = 0, .cell_width = 16, .cell_height = 9 } }, .caption = "One cell" } },
    .{ .video = .{ .src = "/media/tour.mp4", .label = "Tour of the \"site\"", .poster = "/media/small.svg", .caption = "Two <minutes>", .width = 320, .height = 180 } },
    .{ .code = .{ .label = "Response", .text = "\n{\n  \"html\": \"<b>&amp;</b>\",\n  \"line\": \"" ++ @as([600]u8, @splat('x')) ++ "\"\n}" } },
    // Far enough down that the browser has no reason to load the last image.
    ui.styled(.{ .min_height = 8000 }, .{ .column = &.{.{ .text = "Long way" }} }),
    .{ .image = .{ .src = "/media/late.svg", .alt = "Late", .width = 160, .height = 90, .lazy = true } },
};

const nested_page = [_]ui.Node{
    .{ .heading = "Nested" },
    .{ .link = .{ .id = 91, .label = "Controls page", .path = "/" } },
    .{ .action = .{ .id = 30, .label = "Copy nested", .active_label = "Done", .does = .{ .copy = .{ .text = "nested" } } } },
    .{ .action = .{ .id = 31, .label = "More", .active_label = "Less", .does = .{ .toggle = .{ .disclosure = 32 } } } },
    .{ .disclosure = .{ .id = 32, .summary = "Notes", .open = true, .children = &.{.{ .text = "Nested notes" }} } },
    .{ .image = .{ .src = "/media/small.svg", .alt = "Plan", .href = "/media/full.svg" } },
    .{ .video = .{ .src = "/media/tour.mp4", .label = "Tour", .poster = "/media/small.svg" } },
};

/// Each overlay shows on one side of 700 pixels only. The wide one comes last.
const overlays_page = [_]ui.Node{
    .{ .heading = "Overlays" },
    ui.arrange(.{ .visible_below = 700 }, .{ .column = &.{
        .{ .disclosure = .{ .id = 40, .summary = "Narrow panel", .overlay = true, .children = &.{.{ .text = "Narrow content" }} } },
    } }),
    ui.arrange(.{ .visible_from = 700 }, .{ .column = &.{
        .{ .disclosure = .{ .id = 41, .summary = "Wide panel", .overlay = true, .children = &.{.{ .text = "Wide content" }} } },
    } }),
};

pub const app: ui.App = .{
    .name = "Controls",
    .font_faces = &.{.{ .family = "Fixture", .src = "/fonts/fixture.woff2" }},
    .pages = &.{
        .{ .path = "/", .title = "Controls", .children = &main_page },
        .{ .path = "/nested/page.html", .title = "Nested", .children = &nested_page },
        .{ .path = "/overlays.html", .title = "Overlays", .children = &overlays_page },
        .{ .path = "/plain.html", .title = "Plain", .children = &.{.{ .link = .{ .id = 92, .label = "Nested page", .path = "/nested/page.html" } }} },
    },
};
