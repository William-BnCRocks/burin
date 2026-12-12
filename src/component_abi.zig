//! UI-thread storage for a single mounted application. See burin_components.h.
const std = @import("std");
const ui = @import("burin").ui;
const app = @import("application").app;
const Text = []const u8;
const Element = extern struct { role: ui.Role, id: u32, text: [*:0]const u8, value: [*:0]const u8, style: ui.Resolved };
var state: ui.State = .{};
var items: [2048]Element = undefined;
var used: usize = 0;
var strings: [256 * 1024]u8 = undefined;
var pos: usize = 0;
fn copy(s: Text) ![*:0]const u8 {
    if (s.len >= strings.len - pos) return error.Capacity;
    const start = pos;
    @memcpy(strings[pos..][0..s.len], s);
    pos += s.len;
    strings[pos] = 0;
    pos += 1;
    return strings[start .. pos - 1 :0].ptr;
}
fn emit(role: ui.Role, id: u32, text: Text, value: Text, style: ui.Style) !void {
    if (used == items.len) return error.Capacity;
    items[used] = .{ .role = role, .id = id, .text = try copy(text), .value = try copy(value), .style = ui.resolve(app, role, style) };
    used += 1;
}
fn end() !void {
    try emit(.end, 0, "", "", .{});
}
fn link(l: ui.Link, style: ui.Style) !void {
    try emit(.link, l.id, l.label, l.path, l.style.overlay(style));
}
fn walk(nodes: []const ui.Node) !void {
    for (nodes) |initial| {
        var n = initial;
        var style: ui.Style = .{};
        while (n == .styled) {
            style = n.styled.style.overlay(style);
            n = n.styled.child.*;
        }
        switch (n) {
            .styled => unreachable,
            .link => |l| try link(l, style),
            .textarea => |f| try emit(.textarea, f.id, f.label, state.value(f.id), style),
            .submit => |b| try emit(.submit, b.id, b.label, b.value, style),
            .form => |f| {
                try emit(.form, 0, "", f.action, style);
                try walk(f.children);
                try end();
            },
            inline .column, .card, .row => |group, tag| {
                try emit(@field(ui.Role, @tagName(tag)), 0, "", "", style);
                try walk(group);
                try end();
            },
            inline .text, .title, .caption, .heading => |s, tag| try emit(@field(ui.Role, @tagName(tag)), 0, s, "", style),
        }
    }
}
fn build() !void {
    try ui.validate(app);
    used = 0;
    pos = 0;
    try emit(.app, 0, app.name, @tagName(app.theme), .{});
    if (app.show_name) {
        const root = ui.resolve(app, .app, .{});
        try emit(.text, 0, app.name, "", .{ .foreground = root.foreground, .weight = root.weight, .font_size = root.font_size, .alignment = root.alignment });
    }
    if (app.navigation.len > 0) {
        try emit(.nav, 0, "", "", .{});
        for (app.navigation) |l| try link(l, .{});
        try end();
    }
    const p = app.pages[state.page];
    try emit(.page, 0, p.title, p.path, .{});
    try walk(p.children);
    try end();
    if (app.panel.len > 0) {
        try emit(.panel, 0, "", "", .{});
        try walk(app.panel);
        try end();
    }
    try end();
}
export fn burin_ui_elements(count: *u32) ?[*]const Element {
    count.* = 0;
    build() catch return null;
    count.* = @intCast(used);
    return &items;
}
export fn burin_ui_edit(id: u32, data: ?[*]const u8, len: u32) c_int {
    if (len > ui.max_value_bytes or (data == null and len != 0)) return 0;
    state.edit(app, id, if (data) |ptr| ptr[0..len] else "") catch return 0;
    return 1;
}
var path: [8192]u8 = @splat(0);
var body: [256 * 1024]u8 = @splat(0);
fn encode(out: *std.Io.Writer, s: Text) !void {
    const hex = "0123456789ABCDEF";
    for (s, 0..) |c, i| {
        if (c == '\n' or c == '\r') {
            if (c == '\n' and i > 0 and s[i - 1] == '\r') continue;
            try out.writeAll("%0D%0A");
        } else if (c == ' ') try out.writeByte('+') else if (std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "*-._", c) != null) try out.writeByte(c) else try out.writeAll(&.{ '%', hex[c >> 4], hex[c & 15] });
    }
}
fn pair(out: *std.Io.Writer, key: Text, value: Text) !void {
    if (out.end != 0) try out.writeByte('&');
    try encode(out, key);
    try out.writeByte('=');
    try encode(out, value);
}
fn fields(out: *std.Io.Writer, nodes: []const ui.Node) std.Io.Writer.Error!void {
    for (nodes) |n| switch (n) {
        .styled => |s| try fields(out, s.child[0..1]),
        .column, .row, .card => |group| try fields(out, group),
        .textarea => |f| try pair(out, f.name, state.value(f.id)),
        else => {},
    };
}
fn target(s: Text) !void {
    if (s.len >= path.len) return error.Capacity;
    @memcpy(path[0..s.len], s);
    path[s.len] = 0;
}
fn activate(id: u32) !c_int {
    switch (try state.activate(app, id)) {
        .none => return 0,
        .navigate => return 1,
        .external => |s| {
            try target(s);
            return 2;
        },
        .submit => |f| {
            var out = std.Io.Writer.fixed(&body);
            try fields(&out, f.fields);
            try pair(&out, f.button.name, f.button.value);
            try out.writeByte(0);
            try target(f.action);
            return 3;
        },
    }
}
export fn burin_ui_activate(id: u32) c_int {
    path[0] = 0;
    body[0] = 0;
    return activate(id) catch |err| {
        body[0] = 0;
        return switch (err) {
            error.Required => -2,
            error.Capacity, error.WriteFailed => -3,
            else => -1,
        };
    };
}
export fn burin_ui_path() [*:0]const u8 {
    return @ptrCast(&path);
}
export fn burin_ui_body() [*:0]const u8 {
    return @ptrCast(&body);
}
export fn burin_ui_reset() void {
    state = .{};
    path[0] = 0;
    body[0] = 0;
}

test "Postmark widget stream, styles and browser-compatible form submission" {
    const t = std.testing;
    burin_ui_reset();
    var count: u32 = 0;
    const list = burin_ui_elements(&count) orelse return error.NoTree;
    try t.expectEqual(ui.Role.app, list[0].role);
    try t.expectEqual(ui.Role.end, list[count - 1].role);
    var found = false;
    for (list[0..count]) |item| if (item.id == 6) {
        found = true;
        try t.expectEqual(@as(u32, 0x143f3fff), item.style.background);
        try t.expectEqual(@as(u16, 14), item.style.radius);
    };
    try t.expect(found);
    try t.expectEqual(@as(c_int, -2), burin_ui_activate(6));
    try t.expectEqual(@as(c_int, 3), burin_ui_activate(5));
    try t.expectEqualStrings("body=&intent=draft", std.mem.span(burin_ui_body()));
    const message = "Café +&\n猫";
    try t.expectEqual(@as(c_int, 1), burin_ui_edit(4, message.ptr, message.len));
    try t.expectEqual(@as(c_int, 0), burin_ui_edit(4, "\xff", 1));
    try t.expectEqual(@as(c_int, 1), burin_ui_activate(2));
    try t.expectEqual(@as(c_int, 3), burin_ui_activate(6));
    try t.expectEqualStrings("/messages", std.mem.span(burin_ui_path()));
    try t.expectEqualStrings("body=Caf%C3%A9+%2B%26%0D%0A%E7%8C%AB&intent=send", std.mem.span(burin_ui_body()));
    try t.expectEqual(@as(c_int, 2), burin_ui_activate(3));
    try t.expectEqualStrings("/account.html", std.mem.span(burin_ui_path()));
}
