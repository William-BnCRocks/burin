const ui = @import("burin").ui;

// The wide projection has less than 2 KiB left for labels and the draft.
// The initial unbounded projection fits with A. Selecting B at 400dp makes
// 800dp refuse until the short label is selected again.
const payload: [510 * 1024]u8 = @splat('x');
const long_label: [4096]u8 = @splat('B');
const identified = @hasField(ui.Disclosure, "id");
const cycle: ui.Command = .{ .id = 10, .title = "Cycle sort", .binding = .{ .key = 'j' }, .action = .{ .activate = 2 } };

pub const app: ui.App = .{
    .name = "Android choices",
    .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
        .{ .palette_button = .{ .id = 1, .label = "Commands" } },
        .{ .form = .{ .action = "/save", .children = &.{
            .{ .select = .{ .id = 2, .name = "sort", .label = "Sort", .options = &.{
                .{ .value = "a", .label = "A", .selected = true },
                .{ .value = "b", .label = &long_label },
            } } },
            if (identified) .{ .disclosure = .{
                .id = 3,
                .summary = "Details",
                .children = &.{.{ .text = "Expanded content" }},
            } } else .{ .text = "Legacy disclosure ABI" },
            .{ .textarea = .{ .id = 4, .name = "note", .label = "Note" } },
            .{ .submit = .{ .id = 5, .label = "Save", .name = "action", .value = "save" } },
            ui.arrange(.{ .visible_from = 600 }, .{ .column = &.{
                .{ .submit = .{ .id = 6, .label = "Wide", .name = "wide", .value = &payload } },
            } }),
        } } },
    } }},
    .commands = if (identified) &.{
        .{ .id = 11, .title = "Toggle details", .action = .{ .activate = 3 } },
        cycle,
    } else &.{cycle},
};
