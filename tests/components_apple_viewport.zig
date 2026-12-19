const ui = @import("burin").ui;

// More records than one projection holds, so the account page refuses every
// width from 900. The report page fits there and shows a wide-only link.
const rows = blk: {
    @setEvalBranchQuota(10_000);
    var nodes: [2100]ui.Node = undefined;
    for (&nodes) |*node| node.* = .{ .text = "Row" };
    const final = nodes;
    break :blk final;
};

pub const app: ui.App = .{
    .name = "Viewport edits",
    .pages = &.{
        .{ .path = "/", .title = "Account", .children = &.{
            .{ .form = .{ .action = "/save", .children = &.{
                .{ .input = .{ .id = 1, .name = "pin", .label = "PIN", .kind = .password } },
                ui.arrange(.{ .visible_from = 600 }, .{ .column = &.{
                    .{ .input = .{ .id = 2, .name = "note", .label = "Note" } },
                } }),
                .{ .submit = .{ .id = 3, .label = "Save", .name = "action", .value = "save" } },
            } } },
            .{ .link = .{ .id = 4, .label = "Report", .path = "/report" } },
            ui.arrange(.{ .visible_from = 900 }, .{ .column = &rows }),
        } },
        .{ .path = "/report", .title = "Report", .children = &.{
            ui.arrange(.{ .visible_from = 900 }, .{ .column = &.{
                .{ .link = .{ .id = 5, .label = "Details", .path = "/" } },
            } }),
        } },
    },
};
