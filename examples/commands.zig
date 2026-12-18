const ui = @import("burin").ui;
pub const app: ui.App = .{
    .name = "Mailbox",
    .navigation = &.{ .{ .id = 1, .label = "Inbox", .path = "/" }, .{ .id = 2, .label = "Archive", .path = "/archive.html" } },
    .pages = &.{
        .{ .path = "/", .title = "Inbox", .children = &.{ .{ .palette_button = .{ .id = 4, .label = "Commands" } }, .{ .heading = "Inbox" }, .{ .form = .{ .action = "/", .children = &.{.{ .input = .{ .id = 3, .name = "note", .label = "Note" } }} } } } },
        .{ .path = "/archive.html", .title = "Archive", .children = &.{ .{ .heading = "Archive" }, .{ .palette_button = .{ .id = 5, .label = "Commands" } } } },
    },
    .commands = &.{
        .{ .id = 10, .title = "Open archive", .shortcut = "Ctrl+J", .binding = .{ .key = 'j' }, .action = .{ .activate = 2 } },
        .{ .id = 11, .title = "Show details", .shortcut = "Ctrl+D", .binding = .{ .key = 'd' }, .action = .{ .popover = .{ .title = "Details", .body = "Saved locally.", .items = &.{12} } } },
        .{ .id = 12, .title = "Send notice", .shortcut = "Ctrl+N", .binding = .{ .key = 'n' }, .action = .{ .toast = .{ .title = "Saved" } } },
        .{ .id = 13, .title = "Unavailable", .enabled = false, .action = .{ .activate = 1 } },
    },
};
