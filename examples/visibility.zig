const ui = @import("burin").ui;

// The compact option only appears while the sidebar is open without the inspector.
const compact = ui.arrange(.{ .visible_below = 900 }, .{ .column = &.{
    .{ .checkbox = .{ .id = 5, .name = "compact", .label = "Compact", .value = "yes" } },
} });

const sidebar = ui.arrange(.{ .visible_from = 600 }, .{ .column = &.{
    .{ .link = .{ .id = 1, .label = "Sidebar", .path = "/" } },
    compact,
} });

const draft: ui.Node = .{ .column = &.{
    .{ .input = .{ .id = 2, .name = "draft", .label = "Draft" } },
} };

const inspector = ui.arrange(.{ .visible_from = 900 }, .{ .column = &.{
    .{ .input = .{ .id = 3, .name = "note", .label = "Inspector" } },
} });

const panes = ui.arrange(.{
    .tracks = &.{ .{ .fixed = 140 }, .{ .weight = 1 }, .{ .fixed = 190 } },
}, .{ .row = &.{ sidebar, draft, inspector } });

const workspace: ui.Node = .{ .form = .{
    .action = "/",
    .children = &.{
        .{ .hidden = .{ .name = "workspace", .value = "main" } },
        panes,
        .{ .submit = .{ .id = 4, .label = "Save", .name = "action", .value = "save" } },
    },
} };

pub const app: ui.App = .{
    .name = "Visibility",
    .tokens = .{ .body_font = "Source Sans 3" },
    .pages = &.{.{
        .path = "/",
        .title = "Workspace",
        .children = &.{ .{ .palette_button = .{ .id = 6, .label = "Commands" } }, workspace },
    }},
    .commands = &.{
        .{
            .id = 10,
            .title = "Toggle compact",
            .shortcut = "Ctrl+J",
            .binding = .{ .key = 'j' },
            .action = .{ .activate = 5 },
        },
        .{
            .id = 11,
            .title = "Draft options",
            .shortcut = "Ctrl+D",
            .binding = .{ .key = 'd' },
            .action = .{ .popover = .{
                .title = "Draft options",
                .anchor = 2,
                .items = &.{10},
            } },
        },
    },
};
