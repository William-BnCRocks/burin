const ui = @import("burin").ui;

pub const app: ui.App = .{
    .name = "Empty selects",
    .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
        .{ .palette_button = .{ .id = 6, .label = "Commands" } },
        .{ .form = .{ .action = "/save", .children = &.{
            .{ .select = .{ .id = 5, .name = "sort", .label = "Sort", .options = &.{
                .{ .label = "Name", .value = "name" },
                .{ .label = "Date", .value = "date" },
            } } },
            .{ .select = .{ .id = 1, .name = "absent", .label = "Absent", .options = &.{} } },
            .{ .select = .{ .id = 2, .name = "needed", .label = "Needed", .required = true, .options = &.{} } },
            .{ .select = .{ .id = 3, .name = "blank", .label = "Blank", .options = &.{.{ .label = "None", .value = "" }} } },
            .{ .submit = .{ .id = 4, .name = "save", .label = "Save", .value = "yes" } },
        } } },
    } }},
    .commands = &.{
        .{ .id = 10, .title = "Cycle absent", .action = .{ .activate = 1 } },
        .{ .id = 11, .title = "Cycle needed", .action = .{ .activate = 2 } },
        .{ .id = 12, .title = "Cycle sort", .action = .{ .activate = 5 } },
    },
};
