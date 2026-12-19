const ui = @import("burin").ui;

// More records than one projection holds, so the account page refuses every
// width from 900. The report page fits there and shows a wide-only link, but
// shows the same records from 600 below 900, so it fits neither there.
// Both account forms post to the same endpoint. Below 400 the code form also
// shows a compact submit whose value leaves about 2 KiB of string capacity,
// so a long code refuses those widths until it is shortened.
const compact: [510 * 1024]u8 = @splat('x');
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
            .{ .form = .{ .action = "/save", .children = &.{
                .{ .input = .{ .id = 6, .name = "code", .label = "Code" } },
                .{ .submit = .{ .id = 7, .label = "Send", .name = "action", .value = "send" } },
                ui.arrange(.{ .visible_below = 400 }, .{ .column = &.{
                    .{ .submit = .{ .id = 9, .label = "Go", .name = "action", .value = &compact } },
                } }),
            } } },
            ui.arrange(.{ .visible_from = 900 }, .{ .column = &rows }),
        } },
        .{ .path = "/report", .title = "Report", .children = &.{
            .{ .link = .{ .id = 8, .label = "Account", .path = "/" } },
            ui.arrange(.{ .visible_from = 900 }, .{ .column = &.{
                .{ .link = .{ .id = 5, .label = "Details", .path = "/" } },
            } }),
            ui.arrange(.{ .visible_from = 600, .visible_below = 900 }, .{ .column = &rows }),
        } },
    },
};
