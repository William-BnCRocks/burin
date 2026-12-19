const ui = @import("burin").ui;

// Leave about 2 KiB of the 512 KiB projection for the editor and labels.
// Use the button value so Android only lays out a short caption.
// The unbounded initial Home projection fits until the test fills Note.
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
                ui.arrange(.{ .visible_from = 900 }, .{ .column = &.{
                    .{ .submit = .{ .id = 9, .label = "Export", .name = "export", .value = &payload } },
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
            ui.arrange(.{ .visible_from = 900 }, .{ .column = &.{
                .{ .text = "Wide archive" },
            } }),
            .{ .form = .{ .action = "/archive", .children = &.{
                .{ .input = .{ .id = 5, .name = "query", .label = "Query" } },
                compact,
            } } },
        } },
    },
    // Shared controls on every page. Memo shows only where Note is hidden,
    // and Access code only where Home also offers Export.
    .panel = &.{
        ui.arrange(.{ .visible_below = 600 }, .{ .column = &.{
            .{ .form = .{ .action = "/memo", .children = &.{
                .{ .input = .{ .id = 11, .name = "memo", .label = "Memo" } },
            } } },
        } }),
        ui.arrange(.{ .visible_from = 900 }, .{ .column = &.{
            .{ .form = .{ .action = "/access", .children = &.{
                .{ .input = .{ .id = 12, .name = "access", .label = "Access code", .kind = .password } },
            } } },
        } }),
    },
    .commands = &.{
        .{ .id = 10, .title = "Go home", .shortcut = "Ctrl+J", .binding = .{ .key = 'j' }, .action = .{ .activate = 1 } },
    },
};
