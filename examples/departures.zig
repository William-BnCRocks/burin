//! A custom departure board built from the same primitives as Postmark.
const ui = @import("burin").ui;
const ink = 0x121314ff;
const acid = 0xd7ff44ff;
const mist = 0xe8ecefff;

fn stop(comptime time: []const u8, comptime destination: []const u8, comptime platform: []const u8, comptime next: bool) ui.Node {
    const color = if (next) ink else mist;
    return ui.styled(.{ .background = if (next) acid else 0x222528ff, .radius = 0, .padding = 18, .gap = 12 }, .{ .card = &.{
        ui.styled(.{ .foreground = color, .font_size = 14, .weight = 700 }, .{ .caption = platform }),
        ui.styled(.{ .gap = 16 }, .{ .row = &.{
            ui.styled(.{ .foreground = color, .font_size = 22, .weight = 400 }, .{ .text = time }),
            ui.styled(.{ .foreground = color, .font_size = 22, .weight = 800 }, .{ .title = destination }),
        } }),
    } });
}

pub const app: ui.App = .{
    .name = "Track 06",
    .show_name = false,
    .styles = &.{
        .{ .role = .app, .style = .{ .background = ink, .padding = 12 } },
        .{ .role = .page, .style = .{ .gap = 4 } },
        .{ .role = .heading, .style = .{ .foreground = mist, .font_size = 32, .weight = 800, .padding = 12 } },
    },
    .pages = &.{.{ .path = "/", .title = "Northbound", .children = &.{
        .{ .heading = "Northbound" },
        stop("08:17", "Harbor", "06   /   BOARDING", true),
        stop("08:28", "Museum", "04   /   ON TIME", false),
        stop("08:42", "Gardens", "02   /   ON TIME", false),
    } }},
};
