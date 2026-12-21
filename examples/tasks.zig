const std = @import("std");
const ui = @import("burin").ui;
const Node = ui.Node;
const Text = []const u8;

pub const app: ui.App = initial: {
    @setEvalBranchQuota(20000);
    var storage: Interaction.View = .{};
    break :initial Interaction.view(&.{}, &storage) catch unreachable;
};

pub const Interaction = struct {
    const capacity = 24;
    const Filter = enum { all, open, done };
    const Task = struct {
        key: u32,
        done: bool = false,
        title: [96]u8 = undefined,
        len: usize = 0,

        fn init(key: u32, text: Text) !Task {
            var task = Task{ .key = key };
            try task.rename(text);
            return task;
        }

        fn rename(self: *Task, text: Text) !void {
            const trimmed = std.mem.trim(u8, text, " \t");
            if (trimmed.len == 0 or trimmed.len > self.title.len) return error.InvalidTitle;
            @memcpy(self.title[0..trimmed.len], trimmed);
            self.len = trimmed.len;
        }

        fn visible(self: *const Task, filter: Filter) bool {
            return switch (filter) {
                .all => true,
                .open => !self.done,
                .done => self.done,
            };
        }
    };

    pub const Model = struct {
        tasks: [capacity]Task = initial: {
            var tasks: [capacity]Task = undefined;
            tasks[0] = Task.init(1, "Pick up the prints") catch unreachable;
            tasks[1] = Task.init(2, "Frame the map") catch unreachable;
            break :initial tasks;
        },
        len: usize = 2,
        next_key: u32 = 3,
        filter: Filter = .all,
        removed: ?Task = null,

        fn find(self: *const Model, key: u32) ?usize {
            for (self.tasks[0..self.len], 0..) |*task, i| {
                if (task.key == key) return i;
            }
            return null;
        }

        fn append(self: *Model, task: Task) !void {
            if (self.len == capacity) return error.Full;
            self.tasks[self.len] = task;
            self.len += 1;
            self.filter = .all;
        }
    };

    pub fn retainsDraft(model: *const Model, id: u32) bool {
        return id % 10 == 0 and model.find(id / 10) != null;
    }

    pub fn update(model: *Model, id: u32, state: *const ui.State, current: ui.App) !?u32 {
        switch (id) {
            2 => {
                if (model.next_key > (std.math.maxInt(u32) - 4) / 10) return error.KeyLimit;
                try model.append(try Task.init(model.next_key, state.currentValue(current, 1)));
                model.next_key += 1;
                return 1;
            },
            3 => model.filter = .all,
            4 => model.filter = .open,
            5 => model.filter = .done,
            6 => {
                const removed = model.removed orelse return error.NothingRemoved;
                try model.append(removed);
                model.removed = null;
            },
            else => {
                const i = model.find(id / 10) orelse return null;
                const task = &model.tasks[i];
                switch (id % 10) {
                    1 => {
                        try task.rename(state.currentValue(current, id - 1));
                        return id - 1;
                    },
                    2 => task.done = !task.done,
                    3 => {
                        var above = i;
                        while (above > 0) {
                            above -= 1;
                            if (!model.tasks[above].visible(model.filter)) continue;
                            std.mem.swap(Task, task, &model.tasks[above]);
                            break;
                        }
                    },
                    4 => {
                        model.removed = task.*;
                        model.len -= 1;
                        @memmove(model.tasks[i..model.len], model.tasks[i + 1 .. model.len + 1]);
                    },
                    else => return null,
                }
            },
        }
        return 0;
    }

    const Row = struct { key: [10]u8, actions: [4]Node, fields: [3]Node };
    pub const View = struct {
        progress: [32]u8 = undefined,
        header: [3]Node = undefined,
        rows: [capacity]Row = undefined,
        body: [capacity + 3]Node = undefined,
        filters: [4]Node = undefined,
        toolbar: [1]Node = undefined,
        pages: [2]ui.Page = undefined,
    };

    // Freeze each array for the static declaration. Live views borrow the session's arrays.
    fn freeze(array: anytype) *const @TypeOf(array.*) {
        if (@inComptime()) {
            const copy = array.*;
            return &copy;
        }
        return array;
    }

    fn button(id: u32, label: Text, value: Text) Node {
        return .{ .submit = .{ .id = id, .name = "task_action", .value = value, .label = label, .variant = .secondary } };
    }

    pub fn view(model: *const Model, storage: *View) !ui.App {
        var completed: usize = 0;
        for (model.tasks[0..model.len]) |*task| completed += @intFromBool(task.done);
        const progress = try std.fmt.bufPrint(&storage.progress, "{d} of {d} completed", .{ completed, model.len });
        storage.header = .{
            .{ .heading = "Tasks" },
            .{ .link = .{ .id = 7, .path = "/help.html", .label = "Help" } },
            .{ .text = freeze(&storage.progress)[0..progress.len] },
        };
        storage.body[0] = .{ .row = freeze(&storage.header) };
        storage.body[1] = .{ .form = .{ .action = "/", .children = &.{
            .{ .input = .{ .id = 1, .name = "task_title", .label = "New task", .required = true } },
            .{ .submit = .{ .id = 2, .label = "Add", .name = "task_action", .value = "add" } },
        } } };
        storage.filters = .{ button(3, "All", "all"), button(4, "Open", "open"), button(5, "Done", "done"), button(6, "Restore", "restore") };
        storage.filters[@backingInt(model.filter)].submit.variant = .primary;
        const buttons: usize = if (model.removed == null) 3 else 4;
        storage.toolbar = .{.{ .row = freeze(&storage.filters)[0..buttons] }};
        storage.body[2] = .{ .form = .{ .action = "/", .children = freeze(&storage.toolbar) } };
        var count: usize = 3;
        for (model.tasks[0..model.len], 0..) |*task, i| {
            if (!task.visible(model.filter)) continue;
            const row = &storage.rows[i];
            const id = task.key * 10;
            row.actions = .{
                button(id + 1, "Save", "save"),
                button(id + 2, if (task.done) "Reopen" else "Finish", "toggle"),
                button(id + 3, "Up", "up"),
                button(id + 4, "Remove", "remove"),
            };
            row.actions[3].submit.variant = .danger;
            const key = try std.fmt.bufPrint(&row.key, "{d}", .{task.key});
            row.fields = .{
                .{ .hidden = .{ .name = "key", .value = freeze(&row.key)[0..key.len] } },
                .{ .input = .{ .id = id, .name = "task_title", .label = if (task.done) "Done" else "Open", .value = task.title[0..task.len] } },
                .{ .row = freeze(&row.actions) },
            };
            storage.body[count] = .{ .form = .{ .action = "/", .children = freeze(&row.fields) } };
            count += 1;
        }
        storage.pages = .{
            .{ .path = "/", .title = "Tasks", .children = freeze(&storage.body)[0..count] },
            .{ .path = "/help.html", .title = "Task help", .children = &.{
                .{ .heading = "Task help" },
                .{ .text = "Edit a title and choose Save. Up moves a task above the previous visible task. Restore brings back the last removed task." },
                .{ .link = .{ .id = 8, .path = "/", .label = "Back to tasks" } },
            } },
        };
        return .{
            .name = "Tasks",
            .max_width = 640,
            .tokens = .{ .ink = 0x23243aff, .accent = 0x45438aff, .panel = 0xececf7ff, .paper = 0xfafafcff },
            .styles = &.{
                .{ .role = .app, .style = .{ .padding = 16 } },
                .{ .role = .page, .style = .{ .gap = 18 } },
                .{ .role = .row, .style = .{ .gap = 8 } },
                .{ .role = .heading, .style = .{ .font_size = 28, .letter_spacing = -0.035 } },
                .{ .role = .input, .style = .{ .background = 0xffffffff, .border = 0x85859dff } },
                .{ .role = .submit, .style = .{ .font_size = 14, .padding = 8 } },
            },
            .pages = freeze(&storage.pages),
        };
    }
};
