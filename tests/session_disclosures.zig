const ui = @import("burin").ui;

pub const app = declaration(false, false);

fn declaration(comptime expanded: bool, comptime second: bool) ui.App {
    const launcher = if (second) [_]ui.Node{.{ .palette_button = .{ .id = 12, .label = "Record commands" } }} else [_]ui.Node{};
    return .{ .name = "Notes", .commands = if (second) &.{
        .{ .id = 13, .title = "Return to first", .action = .{ .activate = 10 } },
    } else &.{}, .pages = &.{
        .{ .path = "/", .title = "Notes", .children = &([_]ui.Node{
            .{ .link = .{ .id = 1, .path = "/help.html", .label = "Help" } },
            .{ .form = .{ .action = "/", .children = &.{
                .{ .disclosure = .{ .id = 2, .summary = "Options", .open = expanded, .children = &.{
                    .{ .disclosure = .{ .id = 3, .summary = "Details", .open = expanded, .children = &.{
                        .{ .input = .{ .id = 4, .name = "note", .label = "Note", .value = "Original" } },
                    } } },
                } } },
                .{ .disclosure = .{ .id = 7, .summary = "Preview", .open = !expanded, .children = &.{
                    .{ .text = "Preview text" },
                } } },
                .{ .submit = .{ .id = 5, .label = "Change defaults", .name = "action", .value = "change" } },
                .{ .submit = .{ .id = 6, .label = "Reject", .name = "action", .value = "reject" } },
            } } },
            .{ .form = .{ .action = "/", .children = &.{
                .{ .input = .{ .id = 8, .name = "record", .label = "Record", .value = if (second) "Second" else "First" } },
                .{ .submit = .{ .id = 9, .label = "Refresh", .name = "action", .value = "refresh" } },
                .{ .submit = .{ .id = 10, .label = "Switch record", .name = "action", .value = "switch" } },
                .{ .submit = .{ .id = 14, .label = "Send", .name = "action", .value = "send", .delegate = true } },
            } } },
        } ++ launcher) },
        .{ .path = "/help.html", .title = "Help", .children = &.{
            .{ .text = "Help" },
            .{ .form = .{ .action = "/help.html", .children = &.{
                .{ .submit = .{ .id = 11, .label = if (second) "Show first" else "Show second", .name = "action", .value = "switch" } },
            } } },
        } },
    } };
}

pub const Interaction = struct {
    pub const Model = struct { changes: u32 = 0, second: bool = false };
    pub const View = struct {};

    pub fn identity(model: *const Model, id: u32) u64 {
        if (id == 0) @trap();
        if (id != 8) return 0;
        return if (model.second) 0x80000001_fedcba99 else 0x80000000_fedcba99;
    }

    pub fn update(model: *Model, id: u32, state: *const ui.State, current: ui.App) !?u32 {
        if (id == 6 or id == 10 or id == 11) {
            model.second = !model.second;
            if (id == 6) return error.Rejected;
            return 0;
        }
        if (id == 9) return 0;
        if (id != 5) return null;
        if (model.changes == 0 and (state.edited(2) != null or state.edited(3) != null or
            state.edited(4) != null or state.edited(7) != null or state.hasControl(current, 4))) return error.UnexpectedEdit;
        if (model.changes == 1 and (state.disclosureOpen(current, 2) != false or
            state.hasControl(current, 4))) return error.UnexpectedVisibility;
        model.changes += 1;
        return 0;
    }

    pub fn view(model: *const Model, _: *View) !ui.App {
        const expanded = model.changes % 2 == 1;
        if (model.second) return if (expanded) declaration(true, true) else declaration(false, true);
        return if (expanded) declaration(true, false) else app;
    }
};
