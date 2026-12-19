const ui = @import("burin").ui;

pub const app: ui.App = .{
    .name = "Draft navigation",
    .navigation = &.{
        .{ .id = 1, .label = "Home", .path = "/" },
        .{ .id = 2, .label = "Archive", .path = "/archive" },
    },
    .pages = &.{
        .{ .path = "/", .title = "Workspace", .children = &.{
            .{ .form = .{ .action = "/save", .children = &.{
                ui.arrange(.{ .visible_from = 600 }, .{ .column = &.{
                    .{ .input = .{ .id = 3, .name = "note", .label = "Note" } },
                } }),
                .{ .submit = .{ .id = 4, .label = "Save", .name = "action", .value = "save" } },
            } } },
        } },
        .{ .path = "/archive", .title = "History", .children = &.{.{ .text = "Past entries" }} },
    },
    .commands = &.{
        .{ .id = 10, .title = "Go home", .shortcut = "Ctrl+J", .binding = .{ .key = 'j' }, .action = .{ .activate = 1 } },
    },
};
