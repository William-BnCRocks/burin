const ui = @import("burin").ui;

// Images without dimensions have no height until they load, so a restored
// offset is clamped both in the viewport and inside the data scroll region.
// The persistent panel below the view adds its own image to the page height.
// The text page has no image of its own. Only its web font, served much wider
// than the fallback, makes the page and its region tall enough to restore.
pub const app: ui.App = .{
    .name = "Delayed images",
    .font_faces = &.{
        .{ .family = "Wide", .src = "/fonts/wide.woff2" },
    },
    .navigation = &.{
        .{ .id = 1, .label = "Overview", .path = "/" },
        .{ .id = 2, .label = "Other", .path = "/other.html" },
        .{ .id = 3, .label = "Text", .path = "/text.html" },
    },
    .pages = &.{
        .{ .path = "/", .title = "Overview", .children = &.{
            .{ .heading = "Overview" },
            ui.arrange(.{ .scroll = true, .scroll_id = 5, .height = .{ .fixed = 200 } }, .{ .column = &.{
                .{ .image = .{ .src = "/assets/pane.png", .alt = "" } },
                .{ .text = "Pane end" },
            } }),
            .{ .image = .{ .src = "/assets/tall.png", .alt = "" } },
            .{ .text = "Page end" },
        } },
        .{ .path = "/other.html", .title = "Other", .children = &.{
            .{ .heading = "Other" },
            .{ .image = .{ .src = "/assets/other.png", .alt = "" } },
        } },
        .{ .path = "/text.html", .title = "Text", .children = &.{
            .{ .heading = "Text" },
            ui.arrange(.{ .scroll = true, .scroll_id = 6, .height = .{ .fixed = 200 } }, .{ .column = &.{
                ui.styled(.{ .font_family = "Wide" }, .{ .text = repeat("pane ", 160) }),
            } }),
            ui.styled(.{ .font_family = "Wide" }, .{ .text = repeat("page ", 240) }),
        } },
    },
    .panel = &.{
        .{ .image = .{ .src = "/assets/aside.png", .alt = "" } },
    },
};

fn repeat(comptime word: []const u8, comptime count: usize) []const u8 {
    const text = comptime blk: {
        var buf: [word.len * count]u8 = undefined;
        for (0..count) |i| @memcpy(buf[i * word.len ..][0..word.len], word);
        break :blk buf;
    };
    return &text;
}
