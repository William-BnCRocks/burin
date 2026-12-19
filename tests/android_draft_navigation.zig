const ui = @import("burin").ui;

// Leave about 2 KiB of the 512 KiB projection for the filter and labels.
// Use the button value so Android only lays out a short caption.
const payload: [510 * 1024]u8 = @splat('x');
const compact = ui.arrange(.{ .visible_below = 600 }, .{ .column = &.{
    .{ .submit = .{ .id = 6, .label = "Apply", .name = "filter", .value = &payload } },
} });

pub const app: ui.App = .{
    .name = "Draft navigation",
    .navigation = &.{
        .{ .id = 1, .label = "Home", .path = "/" },
        .{ .id = 7, .label = "Index", .path = "/index.html" },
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
            ui.arrange(.{ .visible_below = 600 }, .{ .column = &.{
                .{ .form = .{ .action = "/unlock", .children = &.{
                    .{ .input = .{ .id = 8, .name = "pin", .label = "PIN", .kind = .password } },
                } } },
            } }),
        } },
        .{ .path = "/archive", .title = "History", .children = &.{
            .{ .text = "Past entries" },
            .{ .form = .{ .action = "/archive", .children = &.{
                .{ .input = .{ .id = 5, .name = "query", .label = "Query" } },
                compact,
            } } },
        } },
    },
    .commands = &.{
        .{ .id = 10, .title = "Go home", .shortcut = "Ctrl+J", .binding = .{ .key = 'j' }, .action = .{ .activate = 1 } },
    },
};
