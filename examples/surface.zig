//! See surface.md. One page embeds another and places the browser controls.
const ui = @import("burin").ui;

const bar = [_]ui.Node{
    .{ .link = .{ .id = 1, .label = "All stations", .path = "/", .query = "from=console" } },
    .{ .action = .{
        .id = 2,
        .label = "Full screen",
        .active_label = "Exit full screen",
        .does = .{ .fullscreen = .{ .embed = 4 } },
    } },
    .{ .action = .{
        .id = 3,
        .label = "Lock mouse",
        .active_label = "Mouse locked",
        .does = .{ .pointer_lock = .{ .embed = 4 } },
    } },
};

const console = [_]ui.Node{
    ui.styled(.{ .padding = 8 }, .{ .row = &bar }),
    .{ .embed = .{
        .id = 4,
        .src = "/signal.html",
        .title = "Signal room",
        .forward_location = true,
        .allow = .{ .fullscreen = true, .gamepad = true, .autoplay = true },
    } },
};

// The chart reads absolute positions, so its lock stays visible but disabled.
const chart = [_]ui.Node{
    ui.styled(.{ .padding = 8 }, .{ .row = &.{
        .{ .link = .{ .id = 5, .label = "All stations", .path = "/", .query = "from=chart" } },
        .{ .action = .{ .id = 6, .label = "Lock mouse", .enabled = false, .does = .{ .pointer_lock = .{ .embed = 7 } } } },
    } }),
    .{ .embed = .{ .id = 7, .src = "/signal.html", .title = "Signal chart", .focus = false } },
};

/// The bar keeps its own row and the embed takes the rest of the viewport.
const frame: ui.Layout = .{ .height = .viewport, .tracks = &.{ .{}, .{ .weight = 1 } } };

pub const app: ui.App = .{
    .name = "Station",
    .styles = &.{.{ .role = .column, .style = .{ .gap = 0 } }},
    .pages = &.{
        .{ .path = "/", .title = "Station", .children = &.{
            .{ .heading = "Station" },
            .{ .text = "Pick a room. This page loads no script or style for embeds." },
            .{ .link = .{ .id = 8, .label = "Console", .path = "/console.html", .query = "band=7&note=a%20b" } },
            .{ .link = .{ .id = 9, .label = "Chart", .path = "/chart.html" } },
        } },
        .{ .path = "/console.html", .title = "Console", .children = &.{ui.arrange(frame, .{ .column = &console })} },
        .{ .path = "/chart.html", .title = "Chart", .children = &.{ui.arrange(frame, .{ .column = &chart })} },
        .{ .path = "/signal.html", .title = "Signal", .children = &.{
            .{ .heading = "Signal" },
            .{ .text = "This page also works on its own." },
        } },
    },
};
