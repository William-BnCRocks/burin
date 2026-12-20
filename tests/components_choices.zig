const ui = @import("burin").ui;
pub const app: ui.App = .{
    .name = "Choices",
    .pages = &.{
        .{ .title = "Home", .path = "/", .children = &.{
            .{ .form = .{ .action = "/save", .children = &.{
                .{ .checkbox = .{ .id = 1, .name = "flag", .value = "yes", .label = "猫: [ ]", .checked = true } },
                .{ .select = .{ .id = 2, .name = "sort", .label = "Sort: α", .options = &.{
                    .{ .value = "a&b", .label = "A: 猫" },
                    .{ .value = "z", .label = "Last", .selected = true },
                } } },
                ui.arrange(.{ .visible_below = 600 }, .{ .column = &.{
                    .{ .select = .{ .id = 3, .name = "empty", .label = "Empty", .options = &.{} } },
                } }),
                .{ .textarea = .{ .id = 4, .name = "note", .label = "Note" } },
                .{ .submit = .{ .id = 5, .label = "Save", .name = "action", .value = "save" } },
            } } },
            .{ .link = .{ .id = 6, .label = "Next", .path = "/next" } },
        } },
        .{ .title = "Next", .path = "/next", .children = &.{} },
    },
};
