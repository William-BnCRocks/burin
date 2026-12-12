//! The caller supplies the first three arguments. Only the last is a response.
const std = @import("std");
const ui = @import("event.zig");
const Layout = @import("repair.zig").Layout;
const Writer = std.Io.Writer;
const Text = []const u8;

const Action = enum {
    reserve,
    book,
    hold,

    fn label(self: Action) Text {
        return switch (self) {
            .reserve => ui.sample.action,
            .book => "Book seats",
            .hold => "Hold seats",
        };
    }
};

const Option = struct { id: Action, action: Text };
const Menu = struct {
    family: ui.Family,
    layout: Layout,
    choices: []const Option,

    fn poster(self: Menu, id: Action) ui.Event {
        var e = ui.sample;
        e.family = self.family;
        e.policy = std.meta.stringToEnum(ui.Policy, @tagName(self.layout)).?;
        e.action = id.label();
        return e;
    }
};

fn json(w: *Writer, value: anytype) !void {
    try std.json.Stringify.value(value, .{}, w);
    try w.writeByte('\n');
}

fn reject(w: *Writer, args: []const Text, code: Text, hint: Text, menu: ?Menu) !void {
    try json(w, .{ .@"error" = code, .hint = hint, .menu = menu, .replay = args });
    return error.InvalidDirection;
}

pub fn run(w: *Writer, args: []const Text) !void {
    // Keep arbitrary response text out of Zig. Replay is argv, never shell source.
    for (args) |arg| {
        if (!std.unicode.utf8ValidateSlice(arg)) return error.InvalidUtf8;
    }
    const a = args[1..];
    if (a.len < 3 or a.len > 4)
        return reject(w, args, "InvalidArguments", "Use direct FAMILY LAYOUT all|ID[,ID...] [ID]", null);
    const family = std.meta.stringToEnum(ui.Family, a[0]) orelse
        return reject(w, args, "UnknownFamily", "Choose editorial, instrument or gallery", null);
    const layout = std.meta.stringToEnum(Layout, a[1]) orelse
        return reject(w, args, "UnknownLayout", "Pin inline_row, compact or stacked", null);

    var allowed: std.EnumSet(Action) = .empty;
    if (std.mem.eql(u8, a[2], "all")) {
        allowed = .full;
    } else {
        var parts = std.mem.splitScalar(u8, a[2], ',');
        while (parts.next()) |part| {
            const id = std.meta.stringToEnum(Action, part) orelse
                return reject(w, args, "InvalidAllowList", "Use all or comma-separated reserve, book, hold", null);
            if (allowed.contains(id)) return reject(w, args, "DuplicateAction", "List each action once", null);
            allowed.insert(id);
        }
    }

    var options: [std.enums.values(Action).len]Option = undefined;
    var menu = Menu{ .family = family, .layout = layout, .choices = options[0..0] };
    for (std.enums.values(Action)) |id| {
        if (!allowed.contains(id)) continue;
        ui.verify(menu.poster(id)) catch |err| switch (err) {
            error.NoFit => continue,
            else => return err,
        };
        const n = menu.choices.len;
        options[n] = .{ .id = id, .action = id.label() };
        menu.choices = options[0 .. n + 1];
    }
    if (menu.choices.len == 0)
        return reject(w, args, "NoFit", "Allow book or hold for the 320 px row, or pin compact or stacked", menu);
    if (a.len == 3) return json(w, menu);

    const id = std.meta.stringToEnum(Action, a[3]) orelse
        return reject(w, args, "UnknownAction", "Reply with one exact ID from choices", menu);
    if (!allowed.contains(id)) return reject(w, args, "DisallowedAction", "Choose an ID permitted by the caller", menu);
    const e = menu.poster(id);
    ui.verify(e) catch |err| switch (err) {
        error.NoFit => return reject(w, args, "NoFit", "Choose a shorter action from choices for the 320 px row", menu),
        else => return err,
    };
    try w.print(
        \\const ui = @import("event.zig");
        \\pub const poster: ui.Event = .{{
        \\    .family = .{s},
        \\    .policy = .{s},
        \\    .title = ui.sample.title,
        \\    .detail = ui.sample.detail,
        \\    .label = ui.sample.label,
        \\    .action = "{s}",
        \\}};
        \\
    , .{ @tagName(e.family), @tagName(e.policy), e.action });
}

test "a directed row offers only permitted, verified actions in stable order" {
    var buf: [1024]u8 = undefined;
    var w = Writer.fixed(&buf);
    try run(&w, &.{ "direct", "gallery", "inline_row", "hold,reserve,book" });
    try std.testing.expectEqualStrings(
        \\{"family":"gallery","layout":"inline_row","choices":[{"id":"book","action":"Book seats"},{"id":"hold","action":"Hold seats"}]}
        \\
    , w.buffered());
    w = Writer.fixed(&buf);
    try std.testing.expectError(error.InvalidDirection, run(&w, &.{ "direct", "gallery", "inline_row", "book", "hold" }));
    try std.testing.expect(std.mem.find(u8, w.buffered(), "DisallowedAction") != null);
}
