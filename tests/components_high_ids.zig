const ui = @import("burin").ui;
pub const app: ui.App = .{
    .name = "High IDs",
    .navigation = &.{ .{ .id = 1, .label = "Home", .path = "/" }, .{ .id = 0x80000000, .label = "Archive", .path = "/archive.html" } },
    .pages = &.{
        .{ .title = "Home", .path = "/", .children = &.{ .{ .palette_button = .{ .id = 0x80000003, .label = "Commands" } }, .{ .fragment = .{ .id = "burin-command-title", .children = &.{.{ .text = "App title region" }} } }, .{ .fragment = .{ .id = "burin-command-results", .children = &.{} } }, .{ .fragment = .{ .id = "burin-command-0", .children = &.{} } }, .{ .form = .{ .action = "/", .children = &.{
            .{ .input = .{ .id = 0xffffffff, .name = "note", .label = "Note" } },
            .{ .checkbox = .{ .id = 0x80000001, .name = "enabled", .label = "Enabled" } },
        } } } } },
        .{ .title = "Archive", .path = "/archive.html", .children = &.{ .{ .heading = "Archive" }, .{ .palette_button = .{ .id = 0x80000004, .label = "Commands" } }, .{ .fragment = .{ .id = "burin-command-title-0", .children = &.{} } }, .{ .fragment = .{ .id = "burin-command-results-1", .children = &.{} } } } },
    },
    .commands = &.{
        .{ .id = 0x80000002, .title = "Open archive", .binding = .{ .key = 'j' }, .action = .{ .activate = 0x80000000 } },
        .{ .id = 0xffffffff, .title = "Toggle enabled", .binding = .{ .key = 'e' }, .action = .{ .activate = 0x80000001 } },
        .{ .id = 0xfffffffe, .title = "Details", .binding = .{ .key = 'd' }, .action = .{ .popover = .{ .title = "Details", .body = "Anchored", .anchor = 0xffffffff } } },
    },
};
