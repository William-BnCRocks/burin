//! Copy the field journal and edit its layout. See workspace.md.
const ui = @import("burin").ui;

// Project-owned palette and spacing. Nothing outside this file reads them.
const moss = 0x2f5d50ff;
const bark = 0x7a5530ff;
const lichen = 0xe3ece6ff;
const space = 16;

/// Each page reserves ten IDs. Its two links use id + 1 and id + 2.
const Route = struct { id: u32, path: []const u8, label: []const u8 };
const today: Route = .{ .id = 10, .path = "/", .label = "Today" };
const sites: Route = .{ .id = 20, .path = "/sites.html", .label = "Sites" };

fn link(comptime id: u32, comptime to: Route, comptime here: Route) ui.Node {
    return .{ .link = .{ .id = id, .label = to.label, .path = to.path, .active = to.id == here.id } };
}

/// Move this group anywhere on either page, or leave it out.
fn controls(comptime here: Route) ui.Node {
    return ui.styled(.{ .background = lichen, .padding = space, .radius = 12, .gap = 12 }, .{ .column = &.{
        .{ .row = &.{ link(here.id + 1, today, here), link(here.id + 2, sites, here) } },
        .{ .disclosure = .{ .summary = "Field checklist", .children = &.{
            .{ .text = "Pack binoculars, a notebook and a tide table. Stay on the paths near nesting birds." },
        } } },
    } });
}

fn entry(comptime when: []const u8, comptime title: []const u8, comptime note: []const u8) ui.Node {
    return .{ .card = &.{
        ui.styled(.{ .foreground = bark }, .{ .caption = when }),
        .{ .title = title },
        .{ .text = note },
    } };
}

/// Compose one page. The controls sit beside the content and stack above it
/// below 720 units. To move or drop them, rewrite the line after the heading
/// (workspace.md lists above, below and omitted).
fn page(comptime here: Route, comptime heading: []const u8, comptime content: []const ui.Node) ui.Page {
    return .{ .path = here.path, .title = here.label, .children = &.{
        .{ .heading = heading },
        ui.arrange(.{ .collapse_below = 720, .tracks = &.{ .{ .weight = 1, .min = 240, .max = 320 }, .{ .weight = 3 } } }, .{ .row = &.{ controls(here), .{ .column = content } } }),
    } };
}

pub const app: ui.App = .{
    .name = "Field journal",
    .max_width = 1080,
    .tokens = .{ .ink = 0x1e2a25ff, .paper = 0xf6f3ebff, .accent = moss },
    .styles = &.{
        .{ .role = .app, .style = .{ .padding = space, .gap = space } },
        .{ .role = .heading, .style = .{ .font_size = 30 } },
        .{ .role = .column, .style = .{ .gap = 12, .padding = 0 } },
        .{ .role = .card, .style = .{ .padding = space, .radius = 12, .gap = 6 } },
        .{ .role = .link, .style = .{ .min_height = 44, .padding = 8, .radius = 6, .underline = true, .hover = .{ .foreground = 0xffffffff, .background = moss, .underline = false } } },
    },
    .pages = &.{
        page(today, "Today at the marsh", &.{
            entry("06:40   /   NORTH HIDE", "Two herons on the far bank", "Both fishing at the reed line. One left toward the estuary at 06:55."),
            entry("08:15   /   BOARDWALK", "Water level up 4 cm", "Overnight rain. The lower path is wet but passable in boots."),
            entry("10:30   /   MEADOW", "First orchid spikes", "Six spikes near the gate post, none open yet. Recheck Friday."),
        }),
        page(sites, "Sites", &.{
            entry("SITE 1   /   NORTH HIDE", "Reed bed and open water", "Best before 08:00. Bring the long lens; the bank is 120 m out."),
            entry("SITE 2   /   MEADOW", "Wet grassland", "Keep to the mown edge from April to July."),
        }),
    },
};
