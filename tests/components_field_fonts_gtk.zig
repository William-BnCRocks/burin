const ui = @import("burin").ui;
pub const app: ui.App = .{
    .name = "Field fonts",
    .tokens = .{ .body_font = "DejaVu Sans Mono" },
    .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
        .{ .form = .{ .action = "/post", .children = &.{
            ui.styled(.{ .font_family = "DejaVu Sans" }, .{
                .input = .{ .kind = .password, .id = 1, .name = "password", .label = "Password" },
            }),
            ui.styled(.{ .font_family = "DejaVu Serif", .padding = 13, .border_width = 3 }, .{
                .textarea = .{ .id = 2, .name = "note", .label = "Note" },
            }),
        } } },
    } }},
};
