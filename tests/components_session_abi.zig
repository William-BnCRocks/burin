// A valid app can still exceed the native element budget.
const ui = @import("burin").ui;

pub const app: ui.App = .{
    .name = "Capacity",
    .command_label = "Before",
    .commands = &.{.{ .id = 10, .title = "Apply", .action = .{ .activate = 3 } }},
    .pages = &.{.{ .path = "/", .title = "Editor", .children = &.{
        .{ .form = .{ .action = "/save", .children = &.{
            .{ .input = .{ .id = 1, .label = "Title", .name = "title" } },
            .{ .submit = .{ .id = 2, .label = "Expand", .name = "do", .value = "expand" } },
            .{ .submit = .{ .id = 3, .label = "Apply", .name = "do", .value = "apply" } },
            .{ .submit = .{ .id = 4, .label = "Send", .name = "do", .value = "send" } },
            .{ .checkbox = .{ .id = 5, .label = "Flag", .name = "flag" } },
        } } },
    } }},
};

pub const Interaction = struct {
    const extra: [2048]ui.Node = @splat(.{ .text = "More" });
    pub const Model = struct { expanded: bool = false, generation: u64 = 0x100000005 };
    pub const View = struct { label: [5]u8 = undefined };

    pub fn identity(model: *const Model, id: u32) u64 {
        return if (id == 1) model.generation else 0;
    }

    pub fn update(model: *Model, id: u32, _: *const ui.State, _: ui.App) !?u32 {
        switch (id) {
            2 => model.expanded = true,
            3 => {},
            else => return null,
        }
        model.generation += 0x100000000;
        return 1;
    }

    pub fn view(model: *const Model, storage: *View) !ui.App {
        var result = app;
        storage.label = "After".*;
        result.command_label = &storage.label;
        result.commands = &.{.{ .id = 10, .title = "Send", .action = .{ .activate = 4 } }};
        if (model.expanded) result.panel = &extra;
        return result;
    }
};
