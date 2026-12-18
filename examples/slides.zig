//! See slides.md for the script-free controls and native fallback.
const ui = @import("burin").ui;

fn stripe(comptime color: u32) ui.Node {
    return ui.styled(.{ .background = color, .min_height = 72 }, .{ .column = &.{} });
}

fn flag(comptime top: u32, comptime middle: u32, comptime bottom: u32) ui.Node {
    return ui.styled(.{ .gap = 0 }, .{ .column = &.{ stripe(top), stripe(middle), stripe(bottom) } });
}

const images = [_]ui.Node{
    flag(0x0072ceff, 0x101010ff, 0xffffffff),
    flag(0xed2939ff, 0xffffffff, 0xed2939ff),
    flag(0xffb81cff, 0x006a44ff, 0xc1272dff),
};
const captions = [images.len]ui.Node{
    .{ .title = "Estonia  /  Tallinn" },
    .{ .title = "Austria  /  Vienna" },
    .{ .title = "Lithuania  /  Vilnius" },
};
const dots = [images.len]ui.Node{
    .{ .caption = "Estonia" },
    .{ .caption = "Austria" },
    .{ .caption = "Lithuania" },
};

pub const app: ui.App = .{
    .name = "Pocket atlas",
    .show_name = false,
    .max_width = 464,
    .tokens = .{ .paper = 0xf5f2eaff, .ink = 0x162c40ff, .accent = 0x175776ff },
    .pages = &.{
        .{ .path = "/", .title = "Pocket atlas", .children = &.{
            .{ .caption = "POCKET ATLAS   /   EUROPE" },
            .{ .heading = "Flags and capitals" },
            ui.arrange(.{ .slides = .{ .clock = .{ .count = images.len } } }, .{ .column = &.{
                ui.arrange(.{ .slides = .images }, .{ .column = &images }),
                ui.arrange(.{ .slides = .captions }, .{ .column = &captions }),
                ui.arrange(.{ .slides = .{ .dots = .{ .initial = 0 } } }, .{ .row = &dots }),
            } }),
            .{ .link = .{ .id = 1, .label = "Study tip", .path = "/study.html" } },
        } },
        .{ .path = "/study.html", .title = "Study tip", .children = &.{
            .{ .heading = "Try it from memory" },
            .{ .text = "Cover the caption. Name the country and its capital before the flag changes." },
            .{ .link = .{ .id = 2, .label = "Back to the flags", .path = "/" } },
        } },
    },
};
