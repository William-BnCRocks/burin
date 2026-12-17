const ui = @import("burin").ui;
pub const app: ui.App = .{
    .name = "Test",
    .show_name = false,
    .command_label = "Open every available command and search through all tools",
    .pages = &.{.{ .title = "Home", .path = "/", .children = &.{.{ .form = .{ .action = "/", .children = &.{.{ .input = .{ .id = 1, .name = "note", .label = "Note" } }} } }} }},
    .commands = &.{.{ .id = 5, .title = "Save", .action = .{ .toast = .{ .title = "Saved" } } }},
};
