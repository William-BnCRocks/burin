//! See tracks.md for sizing, scrolling and native host integration.
const ui = @import("burin").ui;

// The same content serves the job queue and its detailed proof sheets.
const Proof = struct { folio: []const u8, title: []const u8, note: []const u8, paper: u32 };
const jobs = [_]Proof{
    .{ .folio = "01", .title = "First frost", .note = "Keep the pale blue on uncoated stock. Check the shadow under the bridge before signing off.", .paper = 0xdbe9f6ff },
    .{ .folio = "02", .title = "The night ferry", .note = "Lift the midtones so the ropes still read against the water.", .paper = 0xe5e1f7ff },
    .{ .folio = "03", .title = "Orchard notes", .note = "Match the red pencil marks to the cover swatch.", .paper = 0xffddc9ff },
    .{ .folio = "04", .title = "Salt marsh", .note = "Leave the white border intact on both halves of the spread.", .paper = 0xd4ebdeff },
    .{ .folio = "05", .title = "Field recordings", .note = "Use a single black plate for the transcript and time codes.", .paper = 0xf7e7baff },
    .{ .folio = "06", .title = "After the thaw", .note = "Open the gutter by two millimeters along the fold.", .paper = 0xe5e1f7ff },
    .{ .folio = "07", .title = "House lights", .note = "Recheck the copper ink under warm light.", .paper = 0xffddc9ff },
    .{ .folio = "08", .title = "A short history of ice", .note = "Align all eight glacier images with the baseline grid.", .paper = 0xdbe9f6ff },
    .{ .folio = "09", .title = "Pocket atlas", .note = "Set the smallest place names one point larger.", .paper = 0xd4ebdeff },
    .{ .folio = "10", .title = "Colophon", .note = "Confirm the paper weights and the final print run.", .paper = 0xf7e7baff },
};

fn sheets(comptime detail: bool) [jobs.len]ui.Node {
    var nodes: [jobs.len]ui.Node = undefined;
    inline for (jobs, 0..) |job, i| {
        nodes[i] = if (detail)
            ui.styled(.{ .background = job.paper, .padding = 24, .radius = 8 }, .{ .card = &.{
                .{ .caption = "FOLIO   /   " ++ job.folio },
                ui.styled(.{ .font_size = 26 }, .{ .title = job.title }),
                .{ .text = job.note },
            } })
        else
            ui.styled(.{ .radius = 6, .min_height = 108 }, .{ .card = &.{
                .{ .caption = job.folio ++ "    /    " ++ (if (i < 4) "IN REVIEW" else "QUEUED") },
                .{ .title = job.title },
            } });
    }
    return nodes;
}

const queue = sheets(false);
const details = sheets(true);
const light = ui.Style{ .foreground = 0xffffffff };

pub const app: ui.App = .{
    .name = "Proof room",
    .show_name = false,
    .tokens = .{ .ink = 0x192132ff, .paper = 0xf3f4f7ff, .accent = 0x394764ff },
    .styles = &.{
        .{ .role = .app, .style = .{ .padding = 0 } },
        .{ .role = .column, .style = .{ .padding = 12 } },
    },
    .pages = &.{.{
        .title = "Proof room",
        .path = "/",
        .children = &.{
            ui.arrange(.{ .height = .viewport, .collapse_below = 700, .tracks = &.{
                .{ .fixed = 180 }, .{ .weight = 1, .min = 220, .max = 480 }, .{ .weight = 2 },
            } }, .{ .row = &.{
                ui.styled(.{ .background = 0x192132ff, .padding = 18, .gap = 20 }, ui.arrange(.{ .scroll = true, .scroll_id = 1 }, .{ .column = &.{
                    ui.styled(.{ .foreground = 0xb1e9deff }, .{ .caption = "PRINT SHOP   /   04" }),
                    ui.styled(light, .{ .heading = "Proofs" }),
                    ui.styled(light, .{ .text = "In review   04" }),
                    ui.styled(.{ .foreground = 0xb6c3daff }, .{ .text = "Queued   06" }),
                } })),
                ui.arrange(.{ .scroll = true, .scroll_id = 2 }, .{ .column = &([_]ui.Node{.{ .caption = "PRODUCTION   /   10 SHEETS" }} ++ queue) }),
                ui.arrange(.{ .scroll = true, .scroll_id = 3 }, .{ .column = &([_]ui.Node{
                    .{ .caption = "PROJECT   /   04" },
                    .{ .heading = "The winter issue" },
                    ui.arrange(.{ .tracks = &.{ .{}, .{ .weight = 1 } } }, .{ .row = &.{
                        .{ .caption = "EDITOR" }, .{ .text = "Sam Reed" },
                    } }),
                } ++ details) }),
            } }),
        },
    }},
};
