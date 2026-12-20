const ui = @import("burin").ui;

pub const app: ui.App = .{
    .name = "Disclosures",
    .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
        .{ .palette_button = .{ .id = 1, .label = "Commands" } },
        .{ .form = .{ .action = "/save", .children = &.{
            .{ .disclosure = .{ .id = 2, .summary = "Settings", .children = &.{
                .{ .disclosure = .{ .id = 3, .summary = "Preferences", .children = &.{
                    .{ .input = .{ .id = 4, .name = "note", .label = "Note" } },
                    .{ .select = .{ .id = 5, .name = "sort", .label = "Sort", .options = &.{
                        .{ .value = "name", .label = "Name", .selected = true },
                        .{ .value = "date", .label = "Date" },
                    } } },
                } } },
            } } },
        } } },
    } }},
    .commands = &.{
        .{ .id = 6, .title = "Cycle sort", .binding = .{ .key = 'j' }, .action = .{ .activate = 5 } },
        .{ .id = 7, .title = "Toggle preferences", .binding = .{ .key = 'i' }, .action = .{ .activate = 3 } },
        .{ .id = 8, .title = "Toggle settings", .binding = .{ .key = 'e' }, .action = .{ .activate = 2 } },
    },
};
