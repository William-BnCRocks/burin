const ui = @import("burin").ui;

const labels = [_]ui.Node{ .{ .caption = "Mint" }, .{ .caption = "Rose" }, .{ .caption = "Sky" } };
const captions = ui.arrange(.{ .slides = .captions }, .{ .column = &labels });
// A second caption group under the same clock shows different text.
const numbers = [_]ui.Node{ .{ .caption = "One" }, .{ .caption = "Two" }, .{ .caption = "Three" } };
const counts = ui.arrange(.{ .slides = .captions }, .{ .column = &numbers });
// The breakpoint applies to the slide layer itself rather than to a wrapper.
const narrow = ui.arrange(.{ .slides = .captions, .visible_below = 860 }, .{ .column = &labels });
const wide = ui.arrange(.{ .slides = .captions, .visible_from = 860 }, .{ .column = &labels });

fn swatch(color: u32) ui.Node {
    return ui.styled(.{ .background = color, .padding = 32 }, .{ .text = "" });
}

pub const app: ui.App = .{
    .name = "Swatches",
    .pages = &.{
        .{ .path = "/", .title = "Palette", .children = &.{
            ui.arrange(.{ .slides = .{ .clock = .{ .count = labels.len, .interval_ms = 1500, .fade_ms = 80 } } }, .{ .column = &.{
                ui.arrange(.{ .slides = .images }, .{ .column = &.{
                    swatch(0xbcead5ff), swatch(0xf8c8dcff), swatch(0x87ceebff),
                } }),
                narrow,
                wide,
                ui.arrange(.{ .visible_from = 860, .visible_below = 861 }, .{ .column = &.{.{ .text = "Boundary" }} }),
                ui.arrange(.{ .slides = .{ .dots = .{} } }, .{ .row = &labels }),
            } }),
            .{ .disclosure = .{ .summary = "Details", .children = &.{.{ .text = "Swatch notes" }} } },
            .{ .disclosure = .{ .summary = "Credits", .open = true, .children = &.{.{ .text = "Palette credits" }} } },
            .{ .form = .{ .method = .get, .action = "/saved.html", .children = &.{
                .{ .input = .{ .id = 1, .name = "title", .label = "Title" } },
                .{ .textarea = .{ .id = 2, .name = "note", .label = "Note" } },
                .{ .checkbox = .{ .id = 3, .name = "keep", .label = "Keep", .value = "yes" } },
                .{ .submit = .{ .id = 4, .name = "action", .value = "save", .label = "Save" } },
            } } },
        } },
        .{ .path = "/saved.html", .title = "Saved", .children = &.{.{ .heading = "Saved" }} },
        .{ .path = "/automatic.html", .title = "Automatic", .children = &.{
            ui.arrange(.{ .slides = .{ .clock = .{ .count = labels.len, .interval_ms = 1500, .fade_ms = 80 } } }, .{ .column = &.{
                captions,
                counts,
            } }),
        } },
    },
};
