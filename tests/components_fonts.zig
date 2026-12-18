const ui = @import("burin").ui;
pub const app: ui.App = .{
    .name = "Font fixture",
    .show_name = false,
    .font_faces = &.{.{ .family = "DejaVu Sans Mono", .src = "/assets/mono.ttf" }},
    .tokens = .{ .body_font = "DejaVu Sans Mono" },
    .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
        .{ .text = "Body" },
        ui.styled(.{ .font_family = "DejaVu Serif" }, .{ .text = "Override" }),
    } }},
};
