//! UI-thread storage for a single mounted application. See burin_components.h.
const std = @import("std");
const ui = @import("burin").ui;
const app = @import("application").app;
const Text = []const u8;
const Element = extern struct { role: ui.Role, id: u32, text: [*:0]const u8, value: [*:0]const u8, style: ui.Resolved };
var state: ui.State = .{};
const command_host = @import("component_command_exports.zig").ProjectedHost(&state, true);
comptime {
    command_host.expose(false);
}
/// The projected application: a mounted live view, or the linked `app`.
fn source() *const ui.App {
    return ui.runtime.current(&app, &state);
}
/// Fetch a live view's next tree. The linked `app` never changes.
fn pull() *const ui.App {
    const page = state.page;
    const application = ui.runtime.next(&app, &state);
    if (state.page != page) command_host.current.resize(application.*, &state, state.viewport_width);
    return application;
}
var items: [2048]Element = undefined;
// Keep the original BurinElement stride. A group can both occupy a track
// and independently control the layout of its own children.
const Layout = extern struct {
    scroll_id: u32 = 0,
    arranged: u16 = 0,
    scroll: u16 = 0,
    collapse_below: u16 = 0,
    viewport: u16 = 0,
    height: u16 = 0,
    tracked: u16 = 0,
    fixed: u16 = 0,
    weight: u16 = 0,
    min_size: u16 = 0,
    max_size: u16 = 0,

    fn setTrack(self: *Layout, t: ui.Track) void {
        self.tracked = 1;
        self.fixed = t.fixed orelse 0;
        self.weight = t.weight orelse 0;
        self.min_size = t.min;
        self.max_size = t.max orelse 0;
    }

    fn track(self: Layout) ui.Track {
        return .{
            .fixed = if (self.fixed == 0) null else self.fixed,
            .weight = if (self.weight == 0) null else self.weight,
            .min = self.min_size,
            .max = if (self.max_size == 0) null else self.max_size,
        };
    }
};
var layouts: [items.len]Layout = undefined;
var font_families: [items.len]?[*:0]const u8 = @splat(null);
export fn burin_ui_layouts() [*]const Layout {
    return &layouts;
}
export fn burin_ui_font_family(element: ?*align(1) const Element) ?[*:0]const u8 {
    const ptr = element orelse return null;
    const base = @intFromPtr(&items[0]);
    const addr = @intFromPtr(ptr);
    if (addr < base) return null;
    const offset = addr - base;
    if (offset % @sizeOf(Element) != 0) return null;
    const index = offset / @sizeOf(Element);
    if (index >= used) return null;
    return font_families[index];
}

export fn burin_ui_distribute(children: ?[*]const Layout, sizes: ?[*]f32, count: u32, available: f32) c_int {
    if (count == 0) return 1;
    if (count > items.len or !std.math.isFinite(available)) return 0;
    const input = (children orelse return 0)[0..count];
    const output = (sizes orelse return 0)[0..count];
    var tracks: [items.len]ui.Track = undefined;
    var remaining = available;
    var weighted = false;
    for (input, output, 0..) |child, natural, i| {
        if (!std.math.isFinite(natural) or natural < 0) return 0;
        const t = child.track();
        if ((t.fixed != null and t.weight != null) or (t.max orelse 65535) < t.min) return 0;
        tracks[i] = t;
        if (t.weight != null) {
            weighted = true;
        } else remaining -= t.clamp(if (t.fixed) |v| @floatFromInt(v) else natural);
    }
    const share = if (weighted and remaining > 0) ui.Track.unit(tracks[0..count], remaining, null) else 0;
    for (tracks[0..count], output) |t, *size| {
        const basis: f32 = if (t.fixed) |v| @floatFromInt(v) else if (available >= 0 and t.weight != null) share * @as(f32, @floatFromInt(t.weight.?)) else size.*;
        size.* = t.clamp(basis);
    }
    return 1;
}
var used: usize = 0;
var strings: [512 * 1024]u8 = undefined;
var pos: usize = 0;
// Sizes a projection through the same walker without touching any buffer.
var measuring = false;
// Measures a page as navigation leaves it, with every password cleared.
var routing = false;

// The mounted buffers can lag behind native edits. Track the size of the
// current model separately, until a page or visibility change needs a walk.
// A live view's next tree invalidates it as well.
const Fit = struct { page: usize, bytes: usize, generation: u64 };
var projection_fit: ?Fit = null;

fn fittedBytes() ?usize {
    const known = projection_fit orelse return null;
    return if (known.page == state.page and known.generation == ui.runtime.currentGeneration()) known.bytes else null;
}
fn recordFit() void {
    projection_fit = .{ .page = state.page, .bytes = pos, .generation = ui.runtime.currentGeneration() };
}

fn copy(parts: []const Text) ![*:0]const u8 {
    const start = pos;
    var cursor = start;
    for (parts) |part| {
        if (part.len >= strings.len - cursor) return error.Capacity;
        if (!measuring) @memcpy(strings[cursor..][0..part.len], part);
        cursor += part.len;
    }
    if (cursor == strings.len) return error.Capacity;
    pos = cursor + 1;
    if (measuring) return "";
    strings[cursor] = 0;
    return strings[start..cursor :0].ptr;
}
fn emit(role: ui.Role, id: u32, text: Text, value: Text, style: ui.Style) !void {
    try emitStyled(role, role, id, &.{text}, value, style);
}
fn emitStyled(role: ui.Role, style_role: ui.Role, id: u32, parts: []const Text, value: Text, style: ui.Style) !void {
    if (used == items.len) return error.Capacity;
    const start = pos;
    errdefer pos = start;
    const text = try copy(parts);
    const val = try copy(&.{value});
    const family: ?[*:0]const u8 = if (role == .end) null else if (ui.typography(source().*, style_role, style).family) |name| try copy(&.{name}) else null;
    if (!measuring) {
        items[used] = .{ .role = role, .id = id, .text = text, .value = val, .style = ui.resolve(source().*, style_role, style) };
        layouts[used] = .{};
        font_families[used] = family;
    }
    used += 1;
}
fn end() !void {
    try emit(.end, 0, "", "", .{});
}
fn link(l: ui.Link, style: ui.Style) !void {
    try emit(.link, l.id, l.label, l.path, ui.linkOverrides(source().*, l, style));
}
fn walk(nodes: []const ui.Node) error{Capacity}!void {
    try walkTracks(nodes, &.{});
}
fn walkTracks(nodes: []const ui.Node, tracks: []const ui.Track) !void {
    for (nodes, 0..) |initial, index| {
        if (!initial.inViewport(state.viewport_width)) continue;
        const first = used;
        var n = initial;
        var id: u32 = 0;
        var style: ui.Style = .{};
        var arrangement: ?ui.Layout = null;
        while (n == .styled) {
            if (arrangement == null) arrangement = n.styled.layout;
            if (id == 0) id = n.styled.id;
            style = n.styled.style.overlay(style);
            n = n.styled.child.*;
        }
        // Flattened nodes need a single native cell when they occupy a track.
        const wrap = tracks.len != 0 and (n == .fragment or n == .disclosure or n == .figure);
        if (wrap) try emit(.column, 0, "", "", .{ .gap = 0, .padding = 0 });
        if (n != .link) style = ui.nodeStyle(n).overlay(style);
        switch (n) {
            .styled => unreachable,
            .hidden => {},
            .badge => |v| try emit(.caption, 0, v, "", style),
            // Widget ABI v1 has no bitmap channel. Preserve the accessible
            // description and caption without exposing a file path as text.
            .image => |img| if (img.alt.len != 0 or tracks.len != 0) try emit(.text, 0, img.alt, "", style),
            .figure => |fig| {
                if (fig.image.alt.len != 0) try emit(.text, 0, fig.image.alt, "", style);
                // Like canvas and HTML, the caption keeps its own role style
                // and family instead of inheriting the figure override.
                if (fig.caption.len != 0) try emit(.caption, 0, fig.caption, "", .{});
            },
            .divider => try emit(.text, 0, "", "", style),
            .fragment => |f| try walk(f.children),
            .link => |l| try link(l, style),
            .textarea => |f| try emit(.textarea, f.id, f.label, state.fieldValue(n), style),
            // Existing platform adapters can project these controls without new ABI tags.
            .input => |f| try emitStyled(.textarea, .input, f.id, &.{f.label}, if (routing and f.kind == .password) "" else state.fieldValue(n), style),
            .disclosure => |d| {
                try emitStyled(.title, .disclosure, 0, &.{d.summary}, "", style);
                try walk(d.children);
            },
            inline .alert, .status => |s, tag| try emitStyled(.text, @field(ui.Role, @tagName(tag)), 0, &.{s}, "", style),
            inline .checkbox, .select => |f, tag| {
                const v = state.fieldValue(n);
                const choice = if (tag == .checkbox) (if (v.len == 0) "[ ]" else "[x]") else blk: {
                    for (f.options) |o| if (std.mem.eql(u8, o.value, v)) break :blk o.label;
                    break :blk "";
                };
                try emitStyled(.submit, @field(ui.Role, @tagName(tag)), f.id, &.{ f.label, ": ", choice }, "", style);
            },
            .submit => |b| try emit(.submit, b.id, b.label, b.value, style),
            .palette_button => |b| try emit(.submit, b.id, b.label, "", style),
            .form => |f| {
                try emit(.form, 0, "", f.action, style);
                try walk(f.children);
                try end();
            },
            .column, .card, .row, .list, .list_row => |group| {
                try emit(ui.nodeRole(n), 0, "", "", style);
                if (arrangement) |spec| if (!measuring) {
                    layouts[first] = .{
                        .arranged = 1,
                        .scroll_id = spec.scroll_id orelse 0,
                        .scroll = @intFromBool(spec.scroll),
                        .collapse_below = spec.collapse_below,
                        .viewport = @intFromBool(spec.height == .viewport),
                        .height = if (spec.height == .fixed) spec.height.fixed else 0,
                    };
                };
                try walkTracks(group, if (arrangement) |spec| spec.tracks else &.{});
                try end();
            },
            inline .text, .title, .caption, .heading => |s, tag| try emit(@field(ui.Role, @tagName(tag)), 0, s, "", style),
        }
        if (wrap) try end();
        // Validation admits IDs only where one record stands for the node.
        if (id != 0 and used > first and !measuring) items[first].id = id;
        if (used > first and tracks.len != 0 and !measuring) layouts[first].setTrack(tracks[index]);
    }
}
fn build(application: ui.App) !void {
    try ui.validate(application);
    try project(application);
    recordFit();
}
fn project(application: ui.App) error{Capacity}!void {
    used = 0;
    pos = 0;
    try emit(.app, 0, application.name, "", .{});
    if (application.show_name) try emit(.text, 0, application.name, "", .{});
    if (application.navigation.len > 0) {
        try emit(.nav, 0, "", "", .{});
        for (application.navigation) |l| try link(l, .{});
        try end();
    }
    const p = application.pages[state.page];
    try emit(.page, 0, p.title, p.path, .{});
    try walk(p.children);
    try end();
    if (application.panel.len > 0) {
        try emit(.panel, 0, "", "", .{});
        try walk(application.panel);
        try end();
    }
    try end();
}
// A host can avoid rebuilding its widgets unless a group actually changed.
fn changed(nodes: []const ui.Node, old: ?f32, width: f32) bool {
    for (nodes) |node| {
        const content = node.viewportContent(width);
        if (node.inViewport(old) != (content != null)) return true;
        const n = content orelse continue;
        const children = switch (n) {
            .column, .row, .card, .list, .list_row => |nodes_in_group| nodes_in_group,
            inline .fragment, .disclosure, .form => |v| v.children,
            else => continue,
        };
        if (changed(children, old, width)) return true;
    }
    return false;
}

export fn burin_ui_set_viewport_width(width: f32) c_int {
    return setViewportWidth(source().*, width);
}
export fn burin_ui_viewport_width() f32 {
    return state.viewport_width orelse 0;
}
export fn burin_ui_max_width() u16 {
    return maxWidth(source().*);
}
/// Zero means unlimited, whether the app omits the cap or sets it to zero.
fn maxWidth(application: ui.App) u16 {
    return application.max_width orelse 0;
}
fn setViewportWidth(application: ui.App, width: f32) c_int {
    return resize(application, width) catch 0;
}
/// A rejected width preserves focus, commands and the mounted projection.
fn resize(application: ui.App, width: f32) error{Capacity}!c_int {
    if (!std.math.isFinite(width) or width <= 0) return 0;
    if (state.page >= application.pages.len) return 0;
    if (state.viewport_width == width and fittedBytes() != null) return 0;
    ui.validate(application) catch return 0;
    const old = state.viewport_width;
    const dirty = changed(application.pages[state.page].children, old, width) or changed(application.panel, old, width);
    if (dirty or old == null or fittedBytes() == null) try fits(application, width);
    command_host.current.resize(application, &state, width);
    return @intFromBool(dirty);
}
fn fits(application: ui.App, width: ?f32) error{Capacity}!void {
    const saved = .{ state.viewport_width, used, pos };
    defer {
        state.viewport_width, used, pos = saved;
        measuring = false;
    }
    state.viewport_width = width;
    measuring = true;
    try project(application);
    recordFit();
}
/// Even same-page navigation clears the passwords it can reach, and IDs are
/// unique, so every password measures empty: one on another page was cleared
/// when the host left it. Only the fit record changes, once the page fits.
fn routes(application: ui.App, page: usize, width: ?f32) error{Capacity}!void {
    const current = state.page;
    defer {
        state.page = current;
        routing = false;
    }
    state.page = page;
    routing = true;
    try fits(application, width);
}
export fn burin_ui_elements(count: *u32) ?[*]const Element {
    count.* = 0;
    build(pull().*) catch {
        used = 0;
        pos = 0;
        return null;
    };
    count.* = @intCast(used);
    return &items;
}
const Kind = @import("component_diff.zig").Kind;
const differ = @import("component_diff.zig").Diff(Element, Layout, items.len, strings.len);
var passwords: std.StaticBitSet(items.len) = undefined;
/// The revision of the tree the patching host holds, or zero for none.
var patched: u64 = 0;
export fn burin_ui_patches(since: u64, revision: *u64, count: *u32) ?[*]const differ.Patch {
    revision.* = since;
    count.* = 0;
    // Content reported while this runs must leave the counter ahead.
    const seen = ui.runtime.revision();
    build(pull().*) catch {
        used = 0;
        pos = 0;
        return null;
    };
    passwords = .empty;
    for (items[0..used], 0..) |item, i| {
        if (item.role == .textarea and state.isPassword(source().*, item.id)) passwords.set(i);
    }
    const tree: differ.Tree = .{
        .elements = items[0..used],
        .layouts = layouts[0..used],
        .families = font_families[0..used],
        .strings = strings[0..pos],
        .max_width = maxWidth(source().*),
        .passwords = &passwords,
    };
    const patches = if (since != 0 and since == patched) differ.update(tree) else differ.replace(tree);
    differ.keep(tree);
    patched = if (patches.len != 0 and seen == since) ui.runtime.advance(seen) else seen;
    revision.* = patched;
    count.* = @intCast(patches.len);
    return patches.ptr;
}
export fn burin_ui_revision() u64 {
    return ui.runtime.revision();
}
export fn burin_ui_set_wake(wake: ?ui.runtime.Wake, context: ?*anyopaque) void {
    ui.runtime.setWake(wake, context);
}
export fn burin_ui_password(id: u32) c_int {
    return @intFromBool(state.isPassword(source().*, id));
}
export fn burin_ui_edit(id: u32, data: ?[*]const u8, len: u32) c_int {
    return edit(source().*, id, data, len);
}
fn edit(application: ui.App, id: u32, data: ?[*]const u8, len: u32) c_int {
    if (len > ui.max_value_bytes or (data == null and len != 0)) return 0;
    if (state.page >= application.pages.len) return 0;
    const value = if (data) |ptr| ptr[0..len] else "";
    // Editors emit their value verbatim, including the declared default
    // before the first edit. Choices instead emit a display label.
    if (fittedBytes()) |bytes| {
        if (!state.isChoice(application, id)) {
            const base = bytes - state.currentValue(application, id).len;
            if (len > strings.len - base) return 0;
            state.edit(application, id, value) catch return 0;
            projection_fit.?.bytes = base + len;
            return 1;
        }
    }

    changeField(application, id, value) catch return 0;
    return 1;
}

// Choice activation (null) and direct edits both write through State.edit.
// Only the first matching or unused entry and focus can change.
fn changeField(application: ui.App, id: u32, value: ?Text) !void {
    for (&state.entries) |*entry| {
        if (entry.id != 0 and entry.id != id) continue;
        const saved = entry.*;
        const focus = state.focus;
        if (value) |text| {
            try state.edit(application, id, text);
        } else {
            _ = try state.activate(application, id);
        }
        errdefer {
            entry.* = saved;
            state.focus = focus;
        }
        return fits(application, state.viewport_width);
    }
    return error.TooManyFields;
}
var path: [2 * 1024 * 1024]u8 = @splat(0);
var body: [2 * 1024 * 1024]u8 = @splat(0);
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
/// Serialize every successful named control in form order. Viewport ranges
/// only govern presentation and interaction, so edits made at one width are
/// submitted at every width, as HTML submits undisplayed controls.
fn fields(out: *std.Io.Writer, nodes: []const ui.Node) std.Io.Writer.Error!void {
    for (nodes) |raw| {
        const n = raw.viewportContent(null).?;
        switch (n) {
            .column, .row, .card, .list, .list_row => |group| try fields(out, group),
            inline .fragment, .disclosure => |f| try fields(out, f.children),
            .hidden => |f| try pair(out, f.name, f.value),
            inline .textarea, .input => |f| try pair(out, f.name, state.fieldValue(n)),
            .select => |f| if (f.options.len != 0) try pair(out, f.name, state.fieldValue(n)),
            .checkbox => |f| if (state.fieldValue(n).len != 0) try pair(out, f.name, f.value),
            else => {},
        }
    }
}
fn target(s: Text) !void {
    if (s.len >= path.len) return error.Capacity;
    @memcpy(path[0..s.len], s);
    path[s.len] = 0;
}
fn activate(application: ui.App, id: u32) !c_int {
    return activateAt(application, id, null);
}
/// A finite positive `width` measures a link's page there and opens it with
/// that width, so a page that fits only at the host's width stays reachable.
fn activateAt(application: ui.App, id: u32, width: ?f32) !c_int {
    // Opening the palette is never a submit or navigation. The button is
    // the opener, so dismissal returns focus to it.
    if (state.isPaletteButton(application, id)) {
        return if (command_host.current.event(application, &state, 1, id, "") == 0) 0 else 4;
    }
    if (state.isChoice(application, id)) {
        try changeField(application, id, null);
        return 1;
    }
    // A page that cannot project at the current width is refused like a
    // width, so that width keeps fitting the page it reports for.
    const resized = if (width) |w| std.math.isFinite(w) and w > 0 else false;
    if (state.route(application, id)) |page| try routes(application, page, if (resized) width else state.viewport_width);
    switch (try state.activate(application, id)) {
        .none => return 0,
        .navigate => {
            if (resized) command_host.current.resize(application, &state, width);
            return 1;
        },
        .external => |s| {
            try target(s);
            return 2;
        },
        .submit => |f| {
            var out = std.Io.Writer.fixed(&body);
            try fields(&out, f.fields);
            if (f.button.include_value) try pair(&out, f.button.name, f.button.value);
            try out.writeByte(0);
            if (f.method == .get) {
                var url = std.Io.Writer.fixed(&path);
                try url.writeAll(f.action);
                try url.writeByte('?');
                try url.writeAll(out.buffered());
                body[0] = 0;
                return 2;
            }
            try target(f.action);
            return 3;
        },
    }
}
export fn burin_ui_submits_editor(submit_id: u32, editor_id: u32) c_int {
    return @intFromBool(state.submitsEditor(source().*, submit_id, editor_id));
}
export fn burin_ui_activate(id: u32) c_int {
    return activationResult(source().*, id);
}
export fn burin_ui_activate_at_width(id: u32, width: f32) c_int {
    return activationAt(source().*, id, width);
}
fn activationResult(application: ui.App, id: u32) c_int {
    return activationAt(application, id, null);
}
fn activationAt(application: ui.App, id: u32, width: ?f32) c_int {
    path[0] = 0;
    body[0] = 0;
    const old_page = state.page;
    defer if (state.page != old_page) {
        command_host.reset();
    };
    return activateAt(application, id, width) catch |err| {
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
    command_host.reset();
    state = .{};
    projection_fit = null;
    patched = 0;
    used = 0;
    pos = 0;
    font_families = @splat(null);
    path[0] = 0;
    body[0] = 0;
}

test "layout sidecar retains child tracks alongside nested scrolling metadata" {
    used = 0;
    pos = 0;
    try walk(&.{ui.arrange(.{ .height = .viewport, .collapse_below = 540, .tracks = &.{
        .{ .fixed = 100 }, .{ .weight = 1, .max = 120 }, .{ .weight = 2 },
    } }, .{ .row = &.{
        .{ .text = "label" },
        ui.arrange(.{ .height = .{ .fixed = 80 }, .scroll = true, .scroll_id = 17 }, .{ .column = &.{} }),
        .{ .text = "detail" },
    } })});
    const meta = burin_ui_layouts();
    try std.testing.expect(meta[0].viewport == 1 and meta[0].collapse_below == 540);
    try std.testing.expect(meta[2].height == 80 and meta[2].scroll_id == 17 and meta[2].scroll == 1);
    try std.testing.expect(meta[2].weight == 1 and meta[3].weight == 0);
    const cells = [_]Layout{ meta[1], meta[2], meta[4] };
    var sizes = [_]f32{ 12, 35, 61 };
    try std.testing.expect(burin_ui_distribute(&cells, &sizes, 3, 700) == 1);
    for (sizes, [_]f32{ 100, 120, 480 }) |actual, expected|
        try std.testing.expectApproxEqAbs(expected, actual, 0.0001);
    sizes = .{ 12, 35, -1 };
    try std.testing.expect(burin_ui_distribute(&cells, &sizes, 3, 700) == 0);
    try std.testing.expectEqualSlices(f32, &.{ 12, 35, -1 }, &sizes);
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
    try t.expectEqual(@as(c_int, 1), burin_ui_submits_editor(5, 4));
    try t.expectEqual(@as(c_int, 0), burin_ui_submits_editor(3, 4));
    try t.expectEqual(@as(u32, 6), state.focus);
    try t.expectEqualStrings("/messages", std.mem.span(burin_ui_path()));
    try t.expectEqualStrings("body=Caf%C3%A9+%2B%26%0D%0A%E7%8C%AB&intent=send", std.mem.span(burin_ui_body()));
    try t.expectEqual(@as(c_int, 2), burin_ui_activate(3));
    try t.expectEqualStrings("/account.html", std.mem.span(burin_ui_path()));
}

test "native form fields use declared defaults and omit unchecked boxes" {
    burin_ui_reset();
    defer burin_ui_reset();
    const controls = [_]ui.Node{
        .{ .input = .{ .id = 71, .name = "q", .label = "Search", .kind = .search, .value = "A & B" } },
        .{ .select = .{ .id = 72, .name = "sort", .label = "Order", .options = &.{
            .{ .value = "asc", .label = "Ascending" },
            .{ .value = "desc", .label = "Descending", .selected = true },
        } } },
        .{ .disclosure = .{ .summary = "Options", .children = &.{
            .{ .checkbox = .{ .id = 73, .name = "recent", .label = "Recent", .checked = true } },
            .{ .checkbox = .{ .id = 74, .name = "star", .label = "Starred" } },
        } } },
    };
    try walk(&controls);
    try std.testing.expectEqualStrings("Order: Descending", std.mem.span(items[1].text));
    try std.testing.expectEqualStrings("Recent: [x]", std.mem.span(items[3].text));
    var out = std.Io.Writer.fixed(&body);
    try fields(&out, &controls);
    try std.testing.expectEqualStrings("q=A+%26+B&sort=desc&recent=on", out.buffered());
}

test "choices redraw before building elements and preserve empty successful options" {
    const t = std.testing;
    const controls = [_]ui.Node{
        .{ .select = .{ .id = 81, .name = "absent", .label = "Empty", .options = &.{} } },
        .{ .select = .{ .id = 82, .name = "choice", .label = "Choice", .required = true, .options = &.{
            .{ .label = "A", .value = "a" }, .{ .label = "None", .value = "" },
        } } },
        .{ .checkbox = .{ .id = 83, .name = "box", .label = "Box" } },
        .{ .submit = .{ .id = 84, .label = "Save", .name = "do", .value = "save" } },
    };
    var example = app;
    example.panel = &.{.{ .form = .{ .action = "/save", .children = &controls } }};
    try ui.validate(example);
    try build(app);
    burin_ui_reset();
    defer burin_ui_reset();
    try t.expect(used == 0 and pos == 0);
    try t.expectEqual(@as(c_int, 1), try activate(example, 82));
    try t.expectEqual(@as(c_int, 1), try activate(example, 83));
    try t.expectEqual(@as(c_int, 3), try activate(example, 84));
    try t.expectEqualStrings("choice=&box=on&do=save", std.mem.span(burin_ui_body()));
}

test "native choice labels use the element string pool, independent of edit limits" {
    burin_ui_reset();
    defer burin_ui_reset();
    const label: [ui.max_value_bytes + 1]u8 = @splat('z');
    const controls = [_]ui.Node{
        .{ .select = .{ .id = 81, .name = "item", .label = "Item", .options = &.{.{ .value = "a", .label = &label }} } },
        .{ .checkbox = .{ .id = 82, .name = "ok", .label = &label } },
    };
    try walk(&controls);
    try std.testing.expectEqualStrings("Item: " ++ label, std.mem.span(items[0].text));
    try std.testing.expectEqualStrings(label ++ ": [ ]", std.mem.span(items[1].text));
    try std.testing.expectEqualStrings("", std.mem.span(items[1].value));
    pos = strings.len - 4;
    try std.testing.expectError(error.Capacity, walk(&controls));
}

test "GET URL and POST include hidden data, default textarea and the chosen key" {
    const t = std.testing;
    burin_ui_reset();
    defer burin_ui_reset();
    const example: ui.App = .{ .name = "Demo", .pages = &.{.{ .path = "/", .title = "Home", .children = &.{
        .{ .form = .{ .action = "/search", .method = .get, .children = &.{
            .{ .hidden = .{ .name = "list", .value = "1 & 2" } },
            .{ .textarea = .{ .name = "q", .id = 1, .label = "Query", .value = "first" } },
            .{ .submit = .{ .id = 2, .name = "intent", .label = "Search", .value = "go" } },
        } } },
        ui.optionCards(3, .{ .prompt = "Choose", .fragment = "choices", .action = "/pick", .mode = .radio, .options = &.{.{ .key = "a", .label = "A" }} }),
    } }} };
    try ui.validate(example);
    try t.expectEqual(2, try activate(example, 2));
    try t.expectEqualStrings("/search?list=1+%26+2&q=first&intent=go", std.mem.span(burin_ui_path()));
    try t.expectEqualStrings("", std.mem.span(burin_ui_body()));
    _ = try activate(example, 3);
    try t.expectEqual(3, try activate(example, 4));
    try t.expectEqualStrings("option=a", std.mem.span(burin_ui_body()));
}

test "navigation and content links share active emphasis and explicit weights" {
    burin_ui_reset();
    defer burin_ui_reset();
    const active = ui.Link{ .id = 1, .label = "Nav", .path = "/", .active = true };
    try link(active, .{});
    try link(.{ .id = 2, .label = "Default", .path = "/" }, .{});
    try walk(&.{
        .{ .link = active },
        .{ .link = .{ .id = 3, .label = "Custom", .path = "/", .active = true, .style = .{ .weight = 500 } } },
        ui.styled(.{ .weight = 800 }, .{ .link = .{ .id = 4, .label = "Wrapped", .path = "/", .active = true, .style = .{ .weight = 400 } } }),
    });
    try std.testing.expectEqual(5, used);
    for ([_]u16{ 700, 600, 700, 500, 800 }, 0..) |weight, index| try std.testing.expectEqual(weight, items[index].style.weight);
}

test "widget ABI preserves image/figure tracks and captions without leaking asset paths" {
    const t = std.testing;
    burin_ui_reset();
    defer burin_ui_reset();
    const caption_style = ui.resolve(app, .caption, .{});

    try walk(&.{
        .{ .image = .{ .src = "/assets/bg.png", .alt = "" } },
        .{ .image = .{ .src = "/assets/coast.png", .alt = "Coast" } },
        .{ .figure = .{ .image = .{ .src = "/assets/fig.png", .alt = "Diagram" }, .caption = "Fig 1" } },
        .{ .figure = .{ .image = .{ .src = "/assets/note.png", .alt = "" }, .caption = "Note" } },
    });
    try t.expectEqual(@as(usize, 4), used);
    try t.expectEqual(ui.Role.text, items[0].role);
    try t.expectEqualStrings("Coast", std.mem.span(items[0].text));
    try t.expectEqual(ui.Role.text, items[1].role);
    try t.expectEqualStrings("Diagram", std.mem.span(items[1].text));
    try t.expectEqual(ui.Role.caption, items[2].role);
    try t.expectEqualStrings("Fig 1", std.mem.span(items[2].text));
    try t.expectEqual(caption_style, items[2].style);
    try t.expectEqual(ui.Role.caption, items[3].role);
    try t.expectEqualStrings("Note", std.mem.span(items[3].text));
    try t.expectEqual(caption_style, items[3].style);
    for (items[0..used]) |item| {
        try t.expect(std.mem.find(u8, std.mem.span(item.text), "/assets/") == null);
        try t.expectEqualStrings("", std.mem.span(item.value));
    }

    burin_ui_reset();
    try walk(&.{ui.arrange(.{ .tracks = &.{
        .{ .fixed = 64 }, .{ .weight = 1, .max = 180 }, .{ .weight = 2 },
    } }, .{ .row = &.{
        .{ .image = .{ .src = "/assets/dot.png", .alt = "" } },
        .{ .figure = .{ .image = .{ .src = "/assets/map.png", .alt = "Map" }, .caption = "Figure 2" } },
        .{ .figure = .{ .image = .{ .src = "/assets/only.png", .alt = "" }, .caption = "Only note" } },
    } })});
    try t.expectEqual(@as(usize, 10), used);
    const meta = burin_ui_layouts();
    try t.expectEqual(ui.Role.text, items[1].role);
    try t.expectEqualStrings("", std.mem.span(items[1].text));
    try t.expect(meta[1].tracked == 1 and meta[1].fixed == 64);
    try t.expectEqual(ui.Role.column, items[2].role);
    try t.expect(meta[2].tracked == 1 and meta[2].weight == 1 and meta[2].max_size == 180);
    try t.expectEqualStrings("Map", std.mem.span(items[3].text));
    try t.expectEqual(ui.Role.caption, items[4].role);
    try t.expectEqualStrings("Figure 2", std.mem.span(items[4].text));
    try t.expectEqual(caption_style, items[4].style);
    try t.expect(meta[3].tracked == 0 and meta[4].tracked == 0);
    try t.expectEqual(ui.Role.end, items[5].role);
    try t.expectEqual(ui.Role.column, items[6].role);
    try t.expect(meta[6].tracked == 1 and meta[6].weight == 2);
    try t.expectEqual(ui.Role.caption, items[7].role);
    try t.expectEqualStrings("Only note", std.mem.span(items[7].text));
    try t.expectEqual(caption_style, items[7].style);
    try t.expectEqual(ui.Role.end, items[8].role);
    try t.expectEqual(ui.Role.end, items[9].role);

    const cells = [_]Layout{ meta[1], meta[2], meta[6] };
    var sizes = [_]f32{ 10, 20, 30 };
    try t.expectEqual(@as(c_int, 1), burin_ui_distribute(&cells, &sizes, 3, 664));
    for (sizes, [_]f32{ 64, 180, 420 }) |actual, expected|
        try t.expectApproxEqAbs(expected, actual, 0.001);
}

test "widget ABI keeps figure overrides off the caption record" {
    const t = std.testing;
    burin_ui_reset();
    defer burin_ui_reset();
    try walk(&.{ui.styled(.{ .foreground = 0x123456ff, .padding = 9, .font_family = "Figure Serif" }, .{
        .figure = .{ .image = .{ .src = "/assets/fig.png", .alt = "Alt" }, .caption = "Cap" },
    })});
    try t.expectEqual(@as(usize, 2), used);
    try t.expectEqual(@as(u32, 0x123456ff), items[0].style.foreground);
    try t.expectEqual(@as(u16, 9), items[0].style.padding);
    try t.expectEqualStrings("Alt", std.mem.span(items[0].text));
    try t.expectEqual(ui.Role.caption, items[1].role);
    try t.expectEqualStrings("Cap", std.mem.span(items[1].text));
    try t.expectEqualStrings("Figure Serif", std.mem.span(burin_ui_font_family(&items[0]).?));
    try t.expectEqual(ui.resolve(app, .caption, .{}), items[1].style);
    const family = burin_ui_font_family(&items[1]);
    if (ui.typography(app, .caption, .{}).family) |name| {
        try t.expectEqualStrings(name, std.mem.span(family.?));
    } else try t.expect(family == null);
}

test "widget commands reach rendered disclosure children after host reset" {
    burin_ui_reset();
    defer burin_ui_reset();
    const example: ui.App = .{ .name = "Test", .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
        .{ .disclosure = .{ .summary = "More", .children = &.{
            .{ .link = .{ .id = 2, .label = "Home", .path = "/" } },
        } } },
    } }}, .commands = &.{.{ .id = 1, .title = "Home", .action = .{ .activate = 2 } }} };
    try walk(example.pages[0].children);
    try std.testing.expectEqual(2, items[1].id);
    const c = &command_host.current;
    try std.testing.expectEqual(1, c.event(example, &state, 1, 0, ""));
    try std.testing.expectEqual(1, c.get(example, 4, 0));
    try std.testing.expectEqual(2, c.event(example, &state, 3, 0, ""));
    try std.testing.expectEqual(items[1].id, c.activation);
}

test "seeded resizes invalidate only visible changes and retain original track indices" {
    const t = std.testing;
    burin_ui_reset();
    defer burin_ui_reset();
    const tree = comptime [_]ui.Node{ui.arrange(.{ .tracks = &.{ .{ .fixed = 31 }, .{ .weight = 3 }, .{ .fixed = 97 } } }, .{ .row = &.{
        .{ .text = "First" },
        ui.styled(.{}, ui.arrange(.{ .visible_from = 400 }, .{ .column = &.{
            ui.arrange(.{ .visible_below = 500 }, .{ .row = &.{.{ .text = "Nested" }} }),
        } })),
        .{ .figure = .{ .image = .{ .src = "/image.png", .alt = "Last" }, .caption = "Caption" } },
    } })};
    const example: ui.App = .{ .name = "Test", .pages = &.{.{ .path = "/", .title = "Page", .children = &tree }}, .panel = &.{
        ui.arrange(.{ .visible_from = 300 }, .{ .column = &.{
            ui.arrange(.{ .visible_from = 200 }, .{ .row = &.{} }),
        } }),
    } };
    try ui.validate(example);
    var seed: u32 = 41;
    var previous: usize = 5;
    for (0..96) |_| {
        seed = seed *% 1664525 +% 1013904223;
        const widths = [_]f32{ 399.5, 400, 401, 499.5, 500, 501 };
        const w = widths[(seed >> 16) % widths.len];
        const offset: usize = if (w < 400) 0 else if (w < 500) 5 else 2;
        try t.expectEqual(@as(c_int, @intFromBool(previous != offset)), setViewportWidth(example, w));
        try t.expectEqual(0, setViewportWidth(example, w));
        previous = offset;
        used = 0;
        pos = 0;
        try walk(&tree);
        try t.expectEqual(7 + offset, used);
        try t.expectEqual(97, layouts[2 + offset].fixed);
        try t.expectEqualStrings("Last", std.mem.span(items[3 + offset].text));
    }
    _ = setViewportWidth(example, 299);
    // Zero also reports an accepted width that kept every group visible.
    try t.expectEqual(0, setViewportWidth(example, 199));
    try t.expectEqual(199, burin_ui_viewport_width());
    try t.expectEqual(1, setViewportWidth(example, 300));
    try t.expectEqual(300, burin_ui_viewport_width());
    const old = state.viewport_width;
    for ([_]f32{ 0, -1, std.math.nan(f32), std.math.inf(f32) }) |w| {
        try t.expectEqual(0, burin_ui_set_viewport_width(w));
        try t.expectEqual(old, state.viewport_width);
        try t.expectEqual(300, burin_ui_viewport_width());
    }
}

test "every width submits the same successful controls in declaration order" {
    const t = std.testing;
    burin_ui_reset();
    defer burin_ui_reset();
    const example: ui.App = .{ .name = "Test", .pages = &.{.{ .path = "/", .title = "Page", .children = &.{
        .{ .form = .{ .action = "/", .children = &.{
            .{ .hidden = .{ .name = "workspace", .value = "main" } },
            ui.arrange(.{ .tracks = &.{ .{ .fixed = 140 }, .{ .weight = 1 }, .{ .fixed = 190 } } }, .{ .row = &.{
                ui.arrange(.{ .visible_from = 600 }, .{ .column = &.{
                    .{ .link = .{ .id = 1, .label = "Sidebar", .path = "/" } },
                    ui.styled(.{}, ui.arrange(.{ .visible_below = 900 }, .{ .column = &.{
                        .{ .checkbox = .{ .id = 5, .name = "compact", .label = "Compact", .value = "yes" } },
                        .{ .hidden = .{ .name = "tag", .value = "a&b=c d" } },
                    } })),
                } }),
                .{ .column = &.{.{ .input = .{ .id = 2, .name = "draft", .label = "Draft" } }} },
                ui.arrange(.{ .visible_from = 900 }, .{ .column = &.{
                    .{ .fragment = .{ .id = "inspector", .children = &.{.{ .input = .{ .id = 3, .name = "note", .label = "Inspector" } }} } },
                } }),
            } }),
            .{ .submit = .{ .id = 4, .label = "Save", .name = "action", .value = "save" } },
        } } },
    } }} };
    try ui.validate(example);
    _ = setViewportWidth(example, 1000);
    try state.edit(example, 2, "kept");
    try state.edit(example, 3, "note");
    try t.expectEqual(3, try activate(example, 4));
    const unchecked = "workspace=main&tag=a%26b%3Dc+d&draft=kept&note=note&action=save";
    try t.expectEqualStrings(unchecked, std.mem.span(burin_ui_body()));
    for ([_]f32{ 599, 600, 899, 900, 320 }) |w| {
        _ = setViewportWidth(example, w);
        try t.expectEqual(3, try activate(example, 4));
        try t.expectEqualStrings(unchecked, std.mem.span(burin_ui_body()));
    }
    // Hidden controls stay non-interactive while their values persist.
    try t.expectError(error.UnknownControl, state.edit(example, 3, "lost"));
    try t.expectError(error.UnknownControl, activate(example, 5));
    _ = setViewportWidth(example, 600);
    try t.expectEqual(1, try activate(example, 5));
    const checked = "workspace=main&compact=yes&tag=a%26b%3Dc+d&draft=kept&note=note&action=save";
    for ([_]f32{ 599, 600, 899, 900, 1000 }) |w| {
        _ = setViewportWidth(example, w);
        try t.expectEqual(3, try activate(example, 4));
        try t.expectEqualStrings(checked, std.mem.span(burin_ui_body()));
    }
    _ = setViewportWidth(example, 899);
    _ = try activate(example, 5);
    _ = setViewportWidth(example, 599);
    try t.expectEqual(3, try activate(example, 4));
    try t.expectEqualStrings(unchecked, std.mem.span(burin_ui_body()));
}

test "required controls validate at every width like browser constraint validation" {
    const t = std.testing;
    burin_ui_reset();
    defer burin_ui_reset();
    const example: ui.App = .{ .name = "Test", .pages = &.{.{ .path = "/", .title = "Page", .children = &.{
        ui.arrange(.{ .visible_from = 600 }, .{ .column = &.{.{ .form = .{ .action = "/", .children = &.{
            ui.arrange(.{ .visible_from = 500 }, .{ .row = &.{
                .{ .input = .{ .id = 1, .name = "q", .label = "Query", .required = true } },
            } }),
            .{ .submit = .{ .id = 3, .name = "go", .value = "1", .label = "Go" } },
        } } }} }),
    } }} };
    try ui.validate(example);
    _ = setViewportWidth(example, 599);
    try t.expectError(error.UnknownControl, activate(example, 3));
    _ = setViewportWidth(example, 600);
    try t.expectError(error.Required, activate(example, 3));
    try t.expectEqual(1, state.focus);
    try state.edit(example, 1, "x");
    try t.expectEqual(3, try activate(example, 3));
    try t.expectEqualStrings("q=x&go=1", std.mem.span(burin_ui_body()));
}

const Oversized = struct {
    const narrow: ui.Node = .{ .column = &.{.{ .form = .{ .action = "/", .children = &.{
        .{ .link = .{ .id = 1, .label = "Narrow", .path = "/" } },
        .{ .input = .{ .id = 2, .name = "q", .label = "Query" } },
    } } }} };
    var texts: [items.len]ui.Node = @splat(.{ .text = "x" });
    var label: [strings.len]u8 = undefined;
    var wide: ui.Node = undefined;
    var children: [2]ui.Node = undefined;
    var pages: [1]ui.Page = undefined;

    /// A narrow interactive column and a wide group of `count` texts whose
    /// last one carries `bytes` bytes.
    fn tree(count: usize, bytes: usize) ui.App {
        @memset(&label, 'w');
        texts = @splat(.{ .text = "x" });
        if (count != 0) texts[count - 1] = .{ .text = label[0..bytes] };
        wide = .{ .column = texts[0..count] };
        children = .{
            ui.arrangeRuntime(.{ .visible_below = 800 }, &narrow),
            ui.arrangeRuntime(.{ .visible_from = 800 }, &wide),
        };
        pages = .{.{ .path = "/", .title = "Page", .children = &children }};
        return .{ .name = "Test", .pages = &pages, .commands = &.{.{ .id = 9, .title = "Go", .action = .{ .activate = 1 } }} };
    }
    /// Records and string bytes the wide projection needs.
    fn need(example: ui.App) struct { usize, usize } {
        const saved = .{ state.viewport_width, used, pos };
        defer state.viewport_width, used, pos = saved;
        state.viewport_width = 800;
        measuring = true;
        defer measuring = false;
        project(example) catch return .{ items.len + 1, strings.len + 1 };
        return .{ used, pos };
    }
    fn projected(id: u32) !*const Element {
        for (items[0..used]) |*element| {
            if (element.id == id) return element;
        }
        return error.MissingControl;
    }
    /// Mount narrow with focus, an edit and an open palette, reject 800,
    /// then accept 800 once the wide group shrinks to `fit` texts of `bytes`.
    /// Returns the records and string bytes of that accepted projection.
    fn reject(count: usize, bytes: usize, fit: usize, fit_bytes: usize) !struct { usize, usize } {
        const t = std.testing;
        burin_ui_reset();
        try t.expectEqual(0, burin_ui_viewport_width());
        const example = tree(count, bytes);
        try t.expectEqual(1, setViewportWidth(example, 400));
        try state.edit(example, 2, "kept");
        const c = &command_host.current;
        try t.expectEqual(1, c.event(example, &state, 1, 0, ""));
        state.focus = 1;
        try build(example);
        const records = used;
        const strings_used = pos;
        var before: [16]Element = undefined;
        @memcpy(before[0..records], items[0..records]);
        var text_before: [1024]u8 = undefined;
        @memcpy(text_before[0..strings_used], strings[0..strings_used]);
        var layout_before: [16]Layout = undefined;
        @memcpy(layout_before[0..records], layouts[0..records]);
        const narrow_link = try projected(1);
        const query = try projected(2);
        const family = burin_ui_font_family(narrow_link);
        const palette = .{ c.mode, c.count, c.selected, c.opener, c.activation, c.viewport_width };

        try t.expectError(error.Capacity, resize(example, 800));
        // A retry of the same width is rejected again, not mistaken for applied.
        try t.expectEqual(0, setViewportWidth(example, 800));
        try t.expectEqual(400, state.viewport_width.?);
        try t.expectEqual(400, burin_ui_viewport_width());
        try t.expectEqual(1, state.focus);
        try t.expectEqualStrings("kept", state.value(2));
        try t.expectEqual(palette, .{ c.mode, c.count, c.selected, c.opener, c.activation, c.viewport_width });
        try t.expect(records == used and strings_used == pos and !measuring);
        try t.expectEqualSlices(Element, before[0..records], items[0..records]);
        try t.expectEqualSlices(u8, text_before[0..strings_used], strings[0..strings_used]);
        try t.expectEqualSlices(Layout, layout_before[0..records], layouts[0..records]);
        try t.expectEqual(narrow_link, try projected(1));
        try t.expectEqual(query, try projected(2));
        try t.expectEqualStrings("Narrow", std.mem.span(narrow_link.text));
        try t.expectEqualStrings("kept", std.mem.span(query.value));
        try t.expectEqual(family, burin_ui_font_family(narrow_link));

        // The narrow tree stays interactive and a later fitting width applies.
        try t.expectEqual(1, c.event(example, &state, 4, 0, ""));
        try t.expectEqual(1, try activate(example, 1));
        try state.edit(example, 2, "again");
        try t.expectEqual(0, setViewportWidth(example, 700));
        try t.expectEqual(700, burin_ui_viewport_width());
        _ = tree(fit, fit_bytes);
        try t.expectEqual(1, setViewportWidth(example, 800));
        try t.expectEqual(800, burin_ui_viewport_width());
        try build(example);
        const accepted = .{ used, pos };
        try t.expectEqual(ui.Role.end, items[used - 1].role);
        try t.expectEqual(1, setViewportWidth(example, 400));
        try build(example);
        try t.expectEqualStrings("again", std.mem.span((try projected(2)).value));
        return accepted;
    }
};

test "an oversized width is rejected before any mounted state changes" {
    const t = std.testing;
    defer burin_ui_reset();
    burin_ui_reset();
    // Containers add their END records: the limit counts every record.
    const records, _ = Oversized.need(Oversized.tree(0, 1));
    const fit = items.len - records;
    try t.expectEqual(items.len, (try Oversized.reject(fit + 1, 1, fit, 1))[0]);
    try t.expectEqual(items.len, (try Oversized.reject(items.len, 1, fit, 1))[0]);

    // String bytes include every NUL, so the largest label fills the pool.
    _, const bytes = Oversized.need(Oversized.tree(1, 0));
    const room = strings.len - bytes;
    try t.expectEqual(strings.len, (try Oversized.reject(1, room + 1, 1, room))[1]);
    try t.expectEqual(strings.len, (try Oversized.reject(1, strings.len, 1, room))[1]);
}

test "choice activation rolls back a label that exceeds the remaining pool" {
    const t = std.testing;
    burin_ui_reset();
    defer burin_ui_reset();
    @memset(&Oversized.label, 'x');
    var children = [_]ui.Node{
        .{ .text = "x" },
        .{ .form = .{ .action = "/", .children = &.{
            .{ .select = .{ .id = 1, .name = "choice", .label = "Pick", .options = &.{
                .{ .value = "a", .label = "A" },
                .{ .value = "b", .label = "BB" },
                .{ .value = "c", .label = "CCC" },
            } } },
            .{ .input = .{ .id = 2, .name = "draft", .label = "Draft", .value = "xy" } },
            ui.arrange(.{ .visible_below = 600 }, .{ .column = &.{
                .{ .input = .{ .id = 3, .name = "hidden", .label = "Hidden" } },
            } }),
        } } },
    };
    const example: ui.App = .{ .name = "Test", .pages = &.{.{ .path = "/", .title = "Page", .children = &children }} };
    _, const bytes = Oversized.need(example);
    children[0] = .{ .text = Oversized.label[0 .. strings.len - bytes + 1] };
    try t.expectEqual(1, try resize(example, 800));
    try build(example);
    try t.expectEqual(strings.len, pos);
    try t.expectEqual(0, try activate(example, 2));
    try t.expectEqual(-3, activationResult(example, 1));
    try t.expectEqual(2, state.focus);
    try t.expectEqual(null, state.edited(1));
    try t.expectEqualStrings("Pick: A", std.mem.span((try Oversized.projected(1)).text));
    try build(example);
    try t.expectEqual(strings.len, pos);

    // A refused first edit leaves the declared default available as credit.
    try t.expectEqual(0, edit(example, 2, "xyz", 3));
    try t.expectEqual(null, state.edited(2));
    try t.expectEqualStrings("xy", state.currentValue(example, 2));
    try t.expectEqual(1, edit(example, 2, "x", 1));
    for ([_]u32{ 3, 99 }) |id| {
        try t.expectEqual(0, edit(example, id, "z", 1));
        try t.expectEqual(null, state.edited(id));
    }
    try t.expectEqual(0, try resize(example, 800));
    try t.expectEqual(0, try resize(example, 900));
    try t.expectEqual(900, burin_ui_viewport_width());
    try t.expectEqual(1, edit(example, 2, "xy", 2));
    try t.expectEqual(0, edit(example, 2, "xyz", 3));
    try t.expectEqual(1, edit(example, 2, "x", 1));
    try t.expectEqual(1, activationResult(example, 1));
    try t.expectEqual(-3, activationResult(example, 1));
    try t.expectEqualStrings("b", state.value(1));
    try t.expectEqualStrings("x", state.value(2));
    try build(example);
    try t.expectEqual(strings.len, pos);
    try t.expectEqualStrings("Pick: BB", std.mem.span((try Oversized.projected(1)).text));
    try t.expectEqual(1, edit(example, 1, "a", 1));
    try build(example);
    try t.expectEqual(strings.len - 1, pos);
}

test "draft edits preserve projection capacity across width and page changes" {
    const t = std.testing;
    burin_ui_reset();
    defer burin_ui_reset();
    @memset(&Oversized.label, 'x');
    var children = [_]ui.Node{
        .{ .text = "x" },
        ui.arrange(.{ .visible_from = 800 }, .{ .column = &.{} }),
    };
    const pages = [_]ui.Page{
        .{ .path = "/", .title = "Page", .children = &children },
        .{ .path = "/next", .title = "Next", .children = children[0..1] },
    };
    const example: ui.App = .{ .name = "Test", .pages = &pages, .panel = &.{Oversized.narrow} };
    // The empty wide column adds two records with two NULs each.
    _, const wide = Oversized.need(example);
    children[0] = .{ .text = Oversized.label[0 .. strings.len - wide + 1] };
    try t.expectEqual(1, try resize(example, 400));
    try t.expectEqual(0, edit(example, 2, null, 1));
    try t.expectEqual(0, edit(example, 2, "x", ui.max_value_bytes + 1));
    try t.expectEqual(1, edit(example, 2, "abc", 3));
    try build(example);
    try t.expectEqual(strings.len - 1, pos);
    try t.expectEqual(1, edit(example, 2, "abcd", 4));
    state.focus = 1;
    try t.expectEqual(0, edit(example, 2, "abcde", 5));
    try t.expectEqual(1, state.focus);
    try t.expectEqualStrings("abcd", state.value(2));
    try t.expectEqualStrings("abc", std.mem.span((try Oversized.projected(2)).value));
    try t.expectEqual(0, try resize(example, 400));
    try t.expectEqual(0, try resize(example, 500));
    try t.expectEqual(500, burin_ui_viewport_width());
    try build(example);
    try t.expectEqual(strings.len, pos);
    try t.expectEqualStrings("abcd", std.mem.span((try Oversized.projected(2)).value));
    try t.expectError(error.Capacity, resize(example, 800));
    try t.expectEqual(500, burin_ui_viewport_width());
    try t.expectEqual(1, edit(example, 2, null, 0));
    try t.expectEqual(1, try resize(example, 800));
    try t.expectEqual(0, edit(example, 2, "x", 1));
    try build(example);
    try t.expectEqual(strings.len, pos);

    try t.expectEqual(1, try resize(example, 400));
    try t.expectEqual(1, edit(example, 2, "x", 1));
    // The longer page path consumes the four bytes saved by hiding the column.
    state.page = 1;
    state.focus = 1;
    try t.expectError(error.Capacity, resize(example, 400));
    try t.expectError(error.Capacity, resize(example, 500));
    try t.expectEqual(400, burin_ui_viewport_width());
    try t.expectEqual(0, edit(example, 2, "xx", 2));
    try t.expectEqualStrings("x", state.value(2));
    try t.expectEqual(1, state.focus);
    try t.expectEqual(1, edit(example, 2, null, 0));
    try t.expectEqual(0, try resize(example, 500));
    try t.expectEqual(500, burin_ui_viewport_width());
    try build(example);
    try t.expectEqual(strings.len, pos);
    state.page = pages.len;
    try t.expectEqual(0, edit(example, 2, "x", 1));
    try t.expectEqual(0, try resize(example, 900));
}

const Routed = struct {
    var text: [1]ui.Node = undefined;
    var wide: ui.Node = undefined;
    var next: [2]ui.Node = undefined;
    var pages: [2]ui.Page = undefined;
    /// The second page shows `bytes` more text below 800 points. Both pages
    /// share a panel with a draft and a password.
    fn tree(bytes: usize) ui.App {
        @memset(&Oversized.label, 'x');
        text = .{.{ .text = Oversized.label[0..bytes] }};
        wide = .{ .column = &text };
        next = .{ .{ .link = .{ .id = 3, .label = "Back", .path = "/" } }, ui.arrangeRuntime(.{ .visible_below = 800 }, &wide) };
        pages = .{
            .{ .path = "/", .title = "Page", .children = &.{.{ .form = .{ .action = "/", .children = &.{
                .{ .link = .{ .id = 1, .label = "Next", .path = "/next" } },
                .{ .link = .{ .id = 6, .label = "Home", .path = "/index.html" } },
                .{ .input = .{ .id = 2, .name = "pin", .label = "Pin", .kind = .password } },
            } } }} },
            .{ .path = "/next", .title = "Next", .children = &next },
        };
        return .{ .name = "Test", .pages = &pages, .panel = &.{.{ .form = .{ .action = "/", .children = &.{
            .{ .input = .{ .id = 4, .name = "note", .label = "Note" } },
            .{ .input = .{ .id = 5, .name = "key", .label = "Key", .kind = .password } },
        } } }}, .commands = &.{.{ .id = 9, .title = "Go", .action = .{ .activate = 1 } }} };
    }
    /// String bytes the second page leaves free at 700 points without text.
    fn room() usize {
        const saved = .{ state.page, state.viewport_width, used, pos };
        defer state.page, state.viewport_width, used, pos = saved;
        state.page = 1;
        state.viewport_width = 700;
        measuring = true;
        defer measuring = false;
        project(tree(0)) catch unreachable;
        return strings.len - pos;
    }
};

test "navigation is refused when the page cannot project at the current width" {
    const t = std.testing;
    burin_ui_reset();
    defer burin_ui_reset();
    const room = Routed.room();
    const c = &command_host.current;
    // The page text and the panel draft share the pool on the next page. The
    // panel password is cleared by navigation, so it never counts.
    for ([_]bool{ false, true }) |command| for ([_]struct { usize, Text, c_int }{ .{ room + 1, "", -3 }, .{ room, "x", -3 }, .{ room, "", 1 } }) |case| {
        const bytes, const draft, const result = case;
        burin_ui_reset();
        const example = Routed.tree(bytes);
        try t.expectEqual(0, setViewportWidth(example, 700));
        try t.expectEqual(1, edit(example, 2, "secret", 6));
        try t.expectEqual(1, edit(example, 5, "hunter2", 7));
        try t.expectEqual(1, edit(example, 4, draft.ptr, @intCast(draft.len)));
        try t.expectEqual(1, c.event(example, &state, 1, 0, ""));
        // A command closes the palette and hands its target to the host.
        if (command) try t.expectEqual(2, c.event(example, &state, 3, 0, ""));
        const id: u32 = if (command) c.get(example, 10, 0) else 1;
        try t.expectEqual(1, id);
        const mode = c.get(example, 1, 0);
        const focus = state.focus;
        try build(example);
        const records = used;
        const strings_used = pos;
        try t.expectEqual(strings_used, fittedBytes().?);
        var before: [16]Element = undefined;
        @memcpy(before[0..records], items[0..records]);
        var text_before: [256]u8 = undefined;
        @memcpy(text_before[0..strings_used], strings[0..strings_used]);

        try t.expectEqual(result, activationResult(example, id));
        if (result == 1) {
            // An exact fit navigates, clears both passwords and keeps the width.
            try t.expectEqual(1, state.page);
            try t.expectEqual(0, state.focus);
            try t.expectEqualStrings("", state.value(2));
            try t.expectEqualStrings("", state.value(5));
            try t.expectEqual(strings.len, fittedBytes().?);
            try t.expectEqual(0, setViewportWidth(example, 700));
            try t.expectEqual(700, burin_ui_viewport_width());
            try build(example);
            try t.expectEqual(strings.len, pos);
            try t.expectEqual(0, edit(example, 4, "x", 1));
        } else {
            // A refused page leaves the mounted page, its state and buffers.
            try t.expectEqual(0, state.page);
            try t.expectEqual(focus, state.focus);
            try t.expectEqualStrings("secret", state.value(2));
            try t.expectEqualStrings("hunter2", state.value(5));
            try t.expectEqualStrings(draft, state.value(4));
            try t.expectEqual(mode, c.get(example, 1, 0));
            try t.expect(records == used and strings_used == pos and !measuring and !routing);
            try t.expectEqualSlices(Element, before[0..records], items[0..records]);
            try t.expectEqualSlices(u8, text_before[0..strings_used], strings[0..strings_used]);
            // The width and the fit record still describe the mounted page.
            try t.expectEqual(strings_used, fittedBytes().?);
            try t.expectEqual(0, try resize(example, 700));
            try t.expectEqual(700, burin_ui_viewport_width());
            try t.expectEqual(1, edit(example, 2, "secret!", 7));
            try t.expectEqual(strings_used + 1, fittedBytes().?);
            if (draft.len != 0) {
                // Removing the one extra byte lets the same link navigate.
                try t.expectEqual(1, edit(example, 4, "", 0));
                try t.expectEqual(1, activationResult(example, id));
                try build(example);
                try t.expectEqual(strings.len, pos);
            } else {
                // Where the text is hidden the page fits. Returning to 700
                // is then refused visibly.
                try t.expectEqual(0, try resize(example, 900));
                try t.expectEqual(1, activationResult(example, id));
                try t.expectEqual(0, setViewportWidth(example, 700));
                try t.expectEqual(900, burin_ui_viewport_width());
                try t.expectEqual(0, setViewportWidth(example, 900));
                try t.expectEqual(900, burin_ui_viewport_width());
            }
        }
        // Going back always fits. A same-page alias clears the passwords
        // and records the page it projects.
        try t.expectEqual(1, activationResult(example, 3));
        try t.expectEqual(1, edit(example, 5, "hunter2", 7));
        try t.expectEqual(1, edit(example, 2, "secret", 6));
        try t.expectEqual(1, activationResult(example, 6));
        try t.expectEqual(0, state.page);
        try t.expectEqualStrings("", state.value(2));
        try t.expectEqualStrings("", state.value(5));
        const known = fittedBytes().?;
        try build(example);
        try t.expectEqual(known, pos);
    };
}

test "a page without a width navigates only where it can project" {
    const t = std.testing;
    burin_ui_reset();
    defer burin_ui_reset();
    const Crowded = struct {
        var nodes: [items.len]ui.Node = @splat(.{ .text = "x" });
    };
    Crowded.nodes[0] = .{ .link = .{ .id = 1, .label = "Next", .path = "/next" } };
    Crowded.nodes[1] = .{ .link = .{ .id = 2, .label = "Home", .path = "/index.html" } };
    const example: ui.App = .{ .name = "Test", .pages = &.{
        .{ .path = "/", .title = "Page", .children = &Crowded.nodes },
        .{ .path = "/next", .title = "Next", .children = &.{.{ .link = .{ .id = 3, .label = "Back", .path = "/" } }} },
    } };
    try t.expectError(error.Capacity, build(example));
    try t.expectEqual(-3, activationResult(example, 2));
    try t.expectEqual(0, state.page);
    try t.expectEqual(1, activationResult(example, 1));
    try t.expectEqual(1, state.page);
    try build(example);
    try t.expectEqual(-3, activationResult(example, 3));
    try t.expectEqual(1, state.page);
    try t.expectEqual(null, state.viewport_width);
}

const Opposite = struct {
    var crowd: ui.Node = undefined;
    var text: [1]ui.Node = undefined;
    var bulk: ui.Node = undefined;
    var first: [6]ui.Node = undefined;
    var second: [2]ui.Node = undefined;
    var pages: [2]ui.Page = undefined;
    /// The first page overflows from 800 points and the second below 800.
    fn tree() ui.App {
        @memset(&Oversized.label, 'x');
        Oversized.texts = @splat(.{ .text = "x" });
        crowd = .{ .column = &Oversized.texts };
        text = .{.{ .text = &Oversized.label }};
        bulk = .{ .column = &text };
        first = .{
            ui.arrange(.{ .visible_below = 800 }, .{ .column = &.{.{ .link = .{ .id = 1, .label = "Near", .path = "/next" } }} }),
            ui.arrange(.{ .visible_from = 800 }, .{ .column = &.{.{ .link = .{ .id = 5, .label = "Far", .path = "/next" } }} }),
            .{ .link = .{ .id = 6, .label = "Home", .path = "/index.html" } },
            .{ .link = .{ .id = 7, .label = "Out", .path = "https://example.com/", .external = true } },
            .{ .form = .{ .action = "/save", .children = &.{
                .{ .input = .{ .id = 2, .name = "pin", .label = "Pin", .kind = .password } },
                .{ .submit = .{ .id = 8, .label = "Save", .name = "do", .value = "save" } },
            } } },
            ui.arrangeRuntime(.{ .visible_from = 800 }, &crowd),
        };
        second = .{ .{ .link = .{ .id = 3, .label = "Back", .path = "/" } }, ui.arrangeRuntime(.{ .visible_below = 800 }, &bulk) };
        pages = .{
            .{ .path = "/", .title = "Page", .children = &first },
            .{ .path = "/next", .title = "Next", .children = &second },
        };
        return .{ .name = "Test", .pages = &pages, .panel = &.{.{ .form = .{ .action = "/", .children = &.{
            .{ .input = .{ .id = 4, .name = "note", .label = "Note" } },
            .{ .input = .{ .id = 9, .name = "key", .label = "Key", .kind = .password } },
        } } }}, .commands = &.{.{ .id = 20, .title = "Go", .action = .{ .activate = 1 } }} };
    }
    /// Draft a note and both passwords on the first page at 700 points.
    fn mount(example: ui.App) !void {
        const t = std.testing;
        burin_ui_reset();
        _ = try resize(example, 700);
        try t.expectEqual(1, edit(example, 4, "note", 4));
        try t.expectEqual(1, edit(example, 2, "pin", 3));
        try t.expectEqual(1, edit(example, 9, "key", 3));
    }
};

test "a link opens its page at the host width when no width fits both pages" {
    const t = std.testing;
    defer burin_ui_reset();
    const example = Opposite.tree();
    try Opposite.mount(example);
    // The host is 1000 points wide. Only the second page fits there and the
    // first refuses it, so neither call alone can reach the second page.
    try t.expectError(error.Capacity, resize(example, 1000));
    try t.expectEqual(-3, activationResult(example, 1));
    // A link the mounted page hides is unknown, even where it would show.
    try t.expectEqual(-1, activationAt(example, 5, 1000));
    try t.expectEqual(0, state.page);
    try t.expectEqual(700, burin_ui_viewport_width());
    // The mounted link opens its page at 1000, where it is itself hidden.
    try t.expectEqual(1, activationAt(example, 1, 1000));
    try t.expectEqual(1, state.page);
    try t.expectEqual(1000, burin_ui_viewport_width());
    try t.expectEqual(0, state.focus);
    try t.expectEqualStrings("note", state.value(4));
    try t.expectEqualStrings("", state.value(2));
    try t.expectEqualStrings("", state.value(9));
    const known = fittedBytes().?;
    try build(example);
    try t.expectEqual(known, pos);
    // The window narrows to 700 and the way back opens the same way.
    try t.expectError(error.Capacity, resize(example, 700));
    try t.expectEqual(-3, activationResult(example, 3));
    try t.expectEqual(1, activationAt(example, 3, 700));
    try t.expectEqual(0, state.page);
    try t.expectEqual(700, burin_ui_viewport_width());
    try build(example);
    try t.expectEqual(fittedBytes().?, pos);

    // A command hands its target to the host, which passes its width.
    try Opposite.mount(example);
    const c = &command_host.current;
    try t.expectEqual(1, c.event(example, &state, 1, 0, ""));
    try t.expectEqual(2, c.event(example, &state, 3, 0, ""));
    try t.expectEqual(1, c.get(example, 10, 0));
    try t.expectEqual(1, activationAt(example, c.get(example, 10, 0), 1000));
    try t.expectEqual(1, state.page);
    try t.expectEqual(1000, burin_ui_viewport_width());
    try t.expectEqual(0, c.get(example, 1, 0));
    try t.expectEqual(0, c.activation);
}

test "a refused or ordinary activation at a width leaves the mounted width" {
    const t = std.testing;
    defer burin_ui_reset();
    const example = Opposite.tree();
    try Opposite.mount(example);
    const c = &command_host.current;
    try t.expectEqual(1, c.event(example, &state, 1, 0, ""));
    state.focus = 4;
    try build(example);
    const records = used;
    const strings_used = pos;
    var before: [32]Element = undefined;
    @memcpy(before[0..records], items[0..records]);
    var text_before: [256]u8 = undefined;
    @memcpy(text_before[0..strings_used], strings[0..strings_used]);
    const palette = .{ c.mode, c.count, c.selected, c.opener, c.activation, c.viewport_width };

    // The second page does not fit just below 800, and an invalid width
    // measures at the mounted 700 like burin_ui_activate.
    for ([_]f32{ 799, 0, -1, -0.0, std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32) }) |w| {
        try t.expectEqual(-3, activationAt(example, 1, w));
        try t.expectEqual(0, state.page);
        try t.expectEqual(4, state.focus);
        try t.expectEqual(700, burin_ui_viewport_width());
        try t.expectEqualStrings("note", state.value(4));
        try t.expectEqualStrings("pin", state.value(2));
        try t.expectEqualStrings("key", state.value(9));
        try t.expectEqual(palette, .{ c.mode, c.count, c.selected, c.opener, c.activation, c.viewport_width });
        try t.expect(records == used and strings_used == pos and !measuring and !routing);
        try t.expectEqualSlices(Element, before[0..records], items[0..records]);
        try t.expectEqualSlices(u8, text_before[0..strings_used], strings[0..strings_used]);
        try t.expectEqual(strings_used, fittedBytes().?);
    }
    // The same-page alias cannot open at 1000, where the page overflows.
    try t.expectEqual(-3, activationAt(example, 6, 1000));
    try t.expectEqualStrings("pin", state.value(2));
    try t.expectEqual(1, c.event(example, &state, 4, 0, ""));

    // Other actions ignore the width.
    try t.expectEqual(0, activationAt(example, 2, 1000));
    try t.expectEqual(2, state.focus);
    try t.expectEqual(2, activationAt(example, 7, 1000));
    try t.expectEqualStrings("https://example.com/", std.mem.span(burin_ui_path()));
    try t.expectEqual(3, activationAt(example, 8, 1000));
    try t.expectEqualStrings("pin=pin&do=save", std.mem.span(burin_ui_body()));
    try t.expectEqual(-1, activationAt(example, 99, 1000));
    try t.expectEqual(0, state.page);
    try t.expectEqual(700, burin_ui_viewport_width());

    // An invalid width follows the alias like burin_ui_activate.
    try t.expectEqual(1, activationAt(example, 6, std.math.nan(f32)));
    try t.expectEqual(700, burin_ui_viewport_width());
    try t.expectEqualStrings("", state.value(2));
    // At a valid width the alias clears passwords and keeps its page, and
    // the commands follow the new width.
    try t.expectEqual(1, edit(example, 2, "pin", 3));
    try t.expectEqual(1, edit(example, 9, "key", 3));
    try t.expectEqual(1, activationAt(example, 6, 750));
    try t.expectEqual(0, state.page);
    try t.expectEqual(750, burin_ui_viewport_width());
    try t.expectEqual(750, c.viewport_width.?);
    try t.expectEqualStrings("", state.value(2));
    try t.expectEqualStrings("", state.value(9));
    try t.expectEqualStrings("note", state.value(4));
    const known = fittedBytes().?;
    try build(example);
    try t.expectEqual(known, pos);
}

test "the first width is measured even when it hides nothing" {
    const t = std.testing;
    defer burin_ui_reset();
    const Flat = struct {
        var texts: [items.len]ui.Node = @splat(.{ .text = "x" });
        var pages: [1]ui.Page = undefined;
        fn app(count: usize) ui.App {
            pages = .{.{ .path = "/", .title = "Page", .children = texts[0..count] }};
            return .{ .name = "Test", .pages = &pages };
        }
    };
    // APP, PAGE and two END records surround the unconditional texts.
    const fit = items.len - 4;
    for ([_]usize{ items.len, fit + 1 }) |count| {
        burin_ui_reset();
        const example = Flat.app(count);
        try t.expectError(error.Capacity, resize(example, 800));
        try t.expectEqual(0, setViewportWidth(example, 800));
        try t.expectEqual(0, burin_ui_viewport_width());
        try t.expectEqual(null, command_host.current.viewport_width);
        try t.expectError(error.Capacity, build(example));

        // A fitting tree accepts the width without asking for a new projection.
        const fitting = Flat.app(fit);
        try t.expectEqual(0, setViewportWidth(fitting, 800));
        try t.expectEqual(800, burin_ui_viewport_width());
        try t.expectEqual(800, command_host.current.viewport_width.?);
        try t.expectEqual(0, setViewportWidth(fitting, 700));
        try t.expectEqual(700, burin_ui_viewport_width());
        try build(fitting);
        try t.expectEqual(items.len, used);
        try t.expectEqual(ui.Role.end, items[used - 1].role);
    }
}

test "bare apps project only authored content and opt-in name text" {
    const t = std.testing;
    burin_ui_reset();
    defer burin_ui_reset();
    var bare: ui.App = .{ .name = "Bare", .pages = &.{.{ .path = "/", .title = "One", .children = &.{.{ .text = "Hello" }} }} };
    try build(bare);
    try t.expectEqual(5, used);
    for ([_]ui.Role{ .app, .page, .text, .end, .end }, items[0..used]) |role, item| try t.expectEqual(role, item.role);
    try t.expectEqualStrings("Bare", std.mem.span(items[0].text));
    try t.expectEqualStrings("Hello", std.mem.span(items[2].text));
    bare.show_name = true;
    bare.navigation = &.{.{ .id = 1, .label = "One", .path = "/" }};
    try build(bare);
    try t.expectEqual(ui.Role.text, items[1].role);
    try t.expectEqualStrings("Bare", std.mem.span(items[1].text));
    try t.expectEqual(ui.resolve(app, .text, .{}), items[1].style);
    try t.expectEqual(ui.Role.nav, items[2].role);
}

test "the app width cap reports the authored limit, or zero when unlimited" {
    const t = std.testing;
    var capped: ui.App = .{ .name = "Cap", .pages = &.{.{ .path = "/", .title = "One", .children = &.{} }} };
    try t.expectEqual(0, maxWidth(capped));
    capped.max_width = 0;
    try t.expectEqual(0, maxWidth(capped));
    capped.max_width = 1080;
    try t.expectEqual(1080, maxWidth(capped));
    capped.max_width = std.math.maxInt(u16);
    try t.expectEqual(std.math.maxInt(u16), maxWidth(capped));
    // The export reads the linked app and does not depend on mounted state.
    burin_ui_reset();
    try t.expectEqual(maxWidth(app), burin_ui_max_width());
}

test "palette buttons project as submits and open commands without submitting" {
    const t = std.testing;
    burin_ui_reset();
    defer burin_ui_reset();
    const cmds = [_]ui.Command{.{ .id = 1, .title = "Save", .action = .{ .activate = 3 } }};
    const example: ui.App = .{ .name = "Cmd", .commands = &cmds, .pages = &.{.{ .path = "/", .title = "One", .children = &.{
        ui.styled(.{ .radius = 3 }, .{ .palette_button = .{ .id = 4, .label = "Commands" } }),
        .{ .form = .{ .action = "/save", .children = &.{
            .{ .palette_button = .{ .id = 6, .label = "More" } },
            .{ .submit = .{ .id = 3, .label = "Save", .name = "do", .value = "save" } },
        } } },
    } }} };
    try build(example);
    try t.expectEqual(ui.Role.submit, items[2].role);
    try t.expectEqual(4, items[2].id);
    try t.expectEqualStrings("Commands", std.mem.span(items[2].text));
    try t.expectEqualStrings("", std.mem.span(items[2].value));
    try t.expectEqual(ui.resolve(app, .submit, .{ .radius = 3 }), items[2].style);
    try t.expectEqual(ui.Role.submit, items[4].role);
    try t.expectEqual(6, items[4].id);
    const c = &command_host.current;
    for ([_]u32{ 4, 6 }) |id| {
        state.focus = 3;
        try t.expectEqual(4, try activate(example, id));
        try t.expectEqualStrings("", std.mem.span(burin_ui_body()));
        try t.expectEqual(1, c.get(example, 1, 0));
        try t.expectEqual(id, c.get(example, 9, 0));
        try t.expectEqual(0, try activate(example, id));
        try t.expectEqual(1, c.event(example, &state, 4, 0, ""));
        try t.expectEqual(id, state.focus);
    }
    try t.expectEqual(0, state.page);
    try t.expectEqual(3, try activate(example, 3));
    try t.expectEqualStrings("do=save", std.mem.span(burin_ui_body()));
    try t.expectEqual(0, c.get(example, 1, 0));
    try t.expectError(error.UnknownControl, activate(example, 5));
}

test "palette query names projected palette buttons by ID without side effects" {
    const t = std.testing;
    burin_ui_reset();
    defer burin_ui_reset();
    const example: ui.App = .{ .name = "Q", .navigation = &.{.{ .id = 1, .label = "Save", .path = "/" }}, .commands = &.{.{ .id = 20, .title = "Save", .action = .{ .activate = 3 } }}, .pages = &.{
        .{ .path = "/", .title = "One", .children = &.{.{ .form = .{ .action = "/save", .children = &.{
            .{ .input = .{ .id = 2, .name = "note", .label = "Note" } },
            ui.arrange(.{ .visible_from = 600 }, .{ .column = &.{.{ .palette_button = .{ .id = 4, .label = "Save" } }} }),
            .{ .disclosure = .{ .summary = "More", .children = &.{.{ .palette_button = .{ .id = 8, .label = "Save" } }} } },
            .{ .submit = .{ .id = 3, .label = "Save", .name = "do", .value = "" } },
        } } }} },
        .{ .path = "/two.html", .title = "Two", .children = &.{.{ .palette_button = .{ .id = 7, .label = "Save" } }} },
    } };
    const q = command_host.query;
    _ = setViewportWidth(example, 700);
    try build(example);
    try state.edit(example, 2, "draft");
    state.focus = 2;
    try t.expectEqual(1, command_host.current.event(example, &state, 1, 2, ""));
    const before = state.focus;
    // Same label and empty value: only the ID distinguishes the submit.
    for ([_]u32{ 4, 8 }) |id| try t.expectEqual(1, q(example, 16, id));
    for ([_]u32{ 0, 1, 2, 3, 5, 7, 20, 0x7fffffff, 0x80000000, 0xffffffff }) |id| try t.expectEqual(0, q(example, 16, id));
    try t.expectEqual(before, state.focus);
    try t.expectEqualStrings("", std.mem.span(burin_ui_path()));
    try t.expectEqualStrings("", std.mem.span(burin_ui_body()));
    try t.expectEqual(1, q(example, 1, 0));
    try t.expectEqual(2, q(example, 9, 0));
    try t.expectEqualStrings("draft", state.currentValue(example, 2));
    // At 599 the track disappears. The native disclosure stays expanded.
    try t.expectEqual(1, setViewportWidth(example, 599));
    try t.expectEqual(0, q(example, 16, 4));
    try t.expectEqual(1, q(example, 16, 8));
    try t.expectEqual(1, setViewportWidth(example, 600));
    try t.expectEqual(1, q(example, 16, 4));
    // The ordinary submit keeps its behavior and fields.
    try t.expectEqual(1, command_host.current.event(example, &state, 4, 0, ""));
    try t.expectEqual(3, try activate(example, 3));
    try t.expectEqualStrings("note=draft&do=", std.mem.span(burin_ui_body()));
    // A stale ID from the previous page and a foreign-page ID swap answers.
    state.page = 1;
    command_host.reset();
    for ([_]u32{ 4, 8, 3 }) |id| try t.expectEqual(0, q(example, 16, id));
    try t.expectEqual(1, q(example, 16, 7));
    try t.expectEqual(4, try activate(example, 7));
    try t.expectEqual(7, command_host.current.get(example, 9, 0));
    // Other kinds are unchanged.
    try t.expectEqual(1, q(example, 0, 0));
    try t.expectEqual(1, q(example, 13, 0));
    try t.expectEqual(0, q(example, 17, 4));
}

/// Applies patches the way a host does and checks the result record by record.
const Mirror = struct {
    arena: std.heap.ArenaAllocator = .init(std.testing.allocator),
    elements: std.ArrayList(Element) = .empty,
    layouts: std.ArrayList(Layout) = .empty,
    revision: u64 = 0,
    patches: []const differ.Patch = &.{},

    fn deinit(self: *Mirror) void {
        self.arena.deinit();
    }
    fn own(self: *Mirror, text: [*:0]const u8) ![*:0]const u8 {
        return (try self.arena.allocator().dupeSentinel(u8, std.mem.span(text), 0)).ptr;
    }
    fn pull(self: *Mirror) !void {
        const t = std.testing;
        const a = self.arena.allocator();
        var count: u32 = 0;
        const list = burin_ui_patches(self.revision, &self.revision, &count) orelse return error.NoTree;
        self.patches = list[0..count];
        for (self.patches) |p| switch (p.kind) {
            .insert => {
                if (p.index == 0) {
                    self.elements.clearRetainingCapacity();
                    self.layouts.clearRetainingCapacity();
                }
                const run: [*]const Element = @ptrCast(p.element.?);
                const specs: [*]const Layout = @ptrCast(p.layout.?);
                try self.elements.insertSlice(a, p.index, run[0..p.count]);
                try self.layouts.insertSlice(a, p.index, specs[0..p.count]);
                for (self.elements.items[p.index..][0..p.count]) |*e| {
                    e.text = try self.own(e.text);
                    e.value = try self.own(e.value);
                }
            },
            .remove => {
                try t.expectEqual(null, p.element);
                try t.expectEqual(p.id, self.elements.items[p.index].id);
                self.elements.replaceRangeAssumeCapacity(p.index, p.count, &.{});
                self.layouts.replaceRangeAssumeCapacity(p.index, p.count, &.{});
            },
            .move => {
                try t.expectEqual(p.id, self.elements.items[p.from].id);
                const run = try a.dupe(Element, self.elements.items[p.from..][0..p.count]);
                const specs = try a.dupe(Layout, self.layouts.items[p.from..][0..p.count]);
                self.elements.replaceRangeAssumeCapacity(p.from, p.count, &.{});
                self.layouts.replaceRangeAssumeCapacity(p.from, p.count, &.{});
                try self.elements.insertSlice(a, p.index, run);
                try self.layouts.insertSlice(a, p.index, specs);
            },
            .set_text, .set_state, .set_style => {
                const e = &self.elements.items[p.index];
                try t.expectEqual(p.id, e.id);
                try t.expectEqual(p.element.?.role, e.role);
                switch (p.kind) {
                    .set_text => e.text = try self.own(p.element.?.text),
                    .set_state => e.value = try self.own(p.element.?.value),
                    else => {
                        e.style = p.element.?.style;
                        self.layouts.items[p.index] = p.layout.?.*;
                    },
                }
            },
        };
        try t.expectEqual(used, self.elements.items.len);
        try t.expectEqualSlices(Layout, layouts[0..used], self.layouts.items);
        for (items[0..used], self.elements.items) |want, have| {
            try t.expect(want.role == have.role and want.id == have.id);
            try t.expectEqual(want.style, have.style);
            try t.expectEqualStrings(std.mem.span(want.text), std.mem.span(have.text));
            try t.expectEqualStrings(std.mem.span(want.value), std.mem.span(have.value));
        }
    }
    const Op = struct { Kind, u32 };
    fn expect(self: *const Mirror, ops: []const Op) !void {
        errdefer for (self.patches) |p| std.debug.print("{t} {d} at {d}\n", .{ p.kind, p.id, p.index });
        try std.testing.expectEqual(ops.len, self.patches.len);
        for (ops, self.patches) |op, p| try std.testing.expect(op[0] == p.kind and op[1] == p.id);
    }
};

/// A live view over whatever application the test last assigned.
const Live = struct {
    var application: ui.App = undefined;
    var calls: usize = 0;
    /// Content can arrive while the host is projecting.
    var racing = false;
    fn view(_: ?*anyopaque) ui.App {
        calls += 1;
        if (racing) ui.runtime.invalidate();
        return application;
    }
    fn mount(first: ui.App) void {
        burin_ui_reset();
        application = first;
        racing = false;
        ui.runtime.mountProvider(.{ .view = view });
    }
    fn unmount() void {
        ui.runtime.mountProvider(null);
        burin_ui_reset();
    }
};

const composer: ui.Node = .{ .form = .{ .action = "/send", .children = &.{
    .{ .textarea = .{ .id = 900, .name = "body", .label = "Message" } },
    .{ .submit = .{ .id = 901, .name = "do", .label = "Send", .value = "send" } },
} } };

test "a live view replaces the linked app through every export and restores it" {
    const t = std.testing;
    burin_ui_reset();
    defer Live.unmount();
    var count: u32 = 0;
    _ = burin_ui_elements(&count) orelse return error.NoTree;
    const linked_count = count;
    const linked_bytes = try t.allocator.dupe(u8, strings[0..pos]);
    defer t.allocator.free(linked_bytes);

    var children = [_]ui.Node{ .{ .text = "first" }, composer, .{ .form = .{ .action = "/", .children = &.{
        .{ .input = .{ .id = 5, .name = "pin", .label = "Pin", .kind = .password } },
    } } } };
    var pages = [_]ui.Page{.{ .path = "/", .title = "Live", .children = &children }};
    Live.mount(.{ .name = "Live", .max_width = 640, .tokens = .{ .ink = 0x010203ff }, .pages = &pages, .commands = &.{
        .{ .id = 1, .title = "Send it", .action = .{ .activate = 901 } },
    } });
    // Lookups before the first projection already use the live view.
    try t.expectEqual(1, burin_ui_password(5));
    try t.expectEqual(640, burin_ui_max_width());
    try t.expectEqual(0, burin_ui_set_viewport_width(500));
    try t.expectEqual(1, Live.calls);
    const list = burin_ui_elements(&count) orelse return error.NoTree;
    try t.expectEqualStrings("first", std.mem.span(list[2].text));
    try t.expectEqual(0x010203ff, list[2].style.foreground);
    try t.expectEqual(1, burin_ui_edit(900, "hi", 2));
    try t.expectEqual(1, burin_ui_submits_editor(901, 900));
    try t.expectEqual(1, command_host.current.event(source().*, &state, 1, 0, ""));
    try t.expectEqualStrings("Send it", command_host.current.text(source().*, 2, 0));
    try t.expectEqual(1, command_host.current.event(source().*, &state, 4, 0, ""));
    try t.expectEqual(3, burin_ui_activate(901));
    try t.expectEqualStrings("body=hi&do=send", std.mem.span(burin_ui_body()));

    children[0] = .{ .text = "second, and longer" };
    _ = burin_ui_elements(&count) orelse return error.NoTree;
    try t.expectEqualStrings("second, and longer", std.mem.span(items[2].text));
    try t.expectEqualStrings("hi", state.value(900));

    Live.unmount();
    _ = burin_ui_elements(&count) orelse return error.NoTree;
    try t.expectEqual(linked_count, count);
    try t.expectEqualStrings(linked_bytes, strings[0..pos]);
}

test "fifty streamed chunks only set the text of one bubble beside a focused composer" {
    const t = std.testing;
    defer Live.unmount();
    var mirror: Mirror = .{};
    defer mirror.deinit();
    var buffer: [2048]u8 = undefined;
    var len: usize = 0;
    var bubble: ui.Node = .{ .text = "" };
    var group = [_]ui.Node{ui.keyed(12, &bubble)};
    const transcript = [_]ui.Node{ ui.keyed(10, &.{ .card = &.{.{ .text = "Question" }} }), .{ .column = &group } };
    const children = [_]ui.Node{ .{ .column = &transcript }, composer };
    const pages = [_]ui.Page{.{ .path = "/", .title = "Chat", .children = &children }};
    Live.mount(.{ .name = "Chat", .pages = &pages });
    try mirror.pull();
    try mirror.expect(&.{.{ .insert, 0 }});
    try t.expectEqual(1, burin_ui_edit(900, "draft", 5));
    try mirror.pull();
    try mirror.expect(&.{.{ .set_state, 900 }});
    for (0..50) |i| {
        len += (try std.fmt.bufPrint(buffer[len..], "chunk {d} ", .{i})).len;
        bubble = .{ .text = buffer[0..len] };
        ui.runtime.invalidate();
        try t.expect(burin_ui_revision() != mirror.revision);
        try mirror.pull();
        try mirror.expect(&.{.{ .set_text, 12 }});
        try t.expectEqualStrings(buffer[0..len], std.mem.span(mirror.patches[0].element.?.text));
        try t.expectEqual(burin_ui_revision(), mirror.revision);
        try t.expectEqual(900, state.focus);
        try t.expectEqualStrings("draft", state.value(900));
    }
    try mirror.pull();
    try mirror.expect(&.{});
}

test "keyed siblings insert, remove and move with the fewest patches" {
    defer Live.unmount();
    var mirror: Mirror = .{};
    defer mirror.deinit();
    const Row = struct {
        fn list(comptime ids: []const u32) []const ui.Node {
            return comptime blk: {
                var out: [ids.len + 1]ui.Node = undefined;
                for (ids, out[0..ids.len]) |id, *node| node.* = ui.keyed(id, &.{ .card = &.{.{ .text = "row" }} });
                out[ids.len] = composer;
                const done = out;
                break :blk &done;
            };
        }
    };
    var pages = [_]ui.Page{.{ .path = "/", .title = "Rows", .children = Row.list(&.{ 1, 2, 3, 4 }) }};
    Live.mount(.{ .name = "Rows", .pages = &pages });
    try mirror.pull();
    const Step = struct { []const ui.Node, []const Mirror.Op };
    for ([_]Step{
        .{ Row.list(&.{ 1, 2, 5, 3, 4 }), &.{.{ .insert, 5 }} },
        .{ Row.list(&.{ 1, 5, 3, 4 }), &.{.{ .remove, 2 }} },
        .{ Row.list(&.{ 5, 3, 4, 1 }), &.{.{ .move, 1 }} },
        .{ Row.list(&.{ 1, 5, 3, 4 }), &.{.{ .move, 1 }} },
        .{ Row.list(&.{ 4, 3, 5, 1 }), &.{ .{ .move, 4 }, .{ .move, 3 }, .{ .move, 5 } } },
        .{ Row.list(&.{ 6, 5, 4, 1 }), &.{ .{ .remove, 3 }, .{ .insert, 6 }, .{ .move, 5 } } },
        .{ Row.list(&.{}), &.{ .{ .remove, 6 }, .{ .remove, 5 }, .{ .remove, 4 }, .{ .remove, 1 } } },
    }) |step| {
        pages[0].children = step[0];
        try mirror.pull();
        try mirror.expect(step[1]);
    }
}

test "style, layout, password and width limit changes stay on their own element" {
    defer Live.unmount();
    var mirror: Mirror = .{};
    defer mirror.deinit();
    const text: ui.Node = .{ .text = "Label" };
    const pane: ui.Node = .{ .column = &.{} };
    var field: ui.Input = .{ .id = 3, .name = "key", .label = "Key" };
    var inputs = [_]ui.Node{.{ .input = field }};
    var children = [_]ui.Node{ ui.keyed(1, &text), ui.keyed(2, &pane), .{ .form = .{ .action = "/", .children = &inputs } } };
    const pages = [_]ui.Page{.{ .path = "/", .title = "Page", .children = &children }};
    Live.mount(.{ .name = "Test", .pages = &pages });
    try mirror.pull();
    children[0].styled.style = .{ .foreground = 0xff0000ff };
    try mirror.pull();
    try mirror.expect(&.{.{ .set_style, 1 }});
    children[0].styled.style.font_family = "Serif";
    try mirror.pull();
    try mirror.expect(&.{.{ .set_style, 1 }});
    try std.testing.expectEqualStrings("Serif", std.mem.span(burin_ui_font_family(mirror.patches[0].element).?));
    children[1].styled.layout = .{ .scroll = true };
    try mirror.pull();
    try mirror.expect(&.{.{ .set_style, 2 }});
    Live.application.max_width = 720;
    try mirror.pull();
    try mirror.expect(&.{.{ .set_style, 0 }});
    try std.testing.expectEqual(ui.Role.app, mirror.patches[0].element.?.role);
    field.kind = .password;
    inputs[0] = .{ .input = field };
    try mirror.pull();
    try mirror.expect(&.{ .{ .remove, 3 }, .{ .insert, 3 } });
}

test "seeded trees converge exactly and move no more siblings than necessary" {
    const t = std.testing;
    defer Live.unmount();
    var random_state = std.Random.DefaultPrng.init(0x6275_7269);
    const random = random_state.random();
    const texts = [_]Text{ "", "a", "bb", "a longer line" };
    for (0..40) |_| {
        var mirror: Mirror = .{};
        defer mirror.deinit();
        var leaves: [14][3]ui.Node = undefined;
        var bodies: [14]ui.Node = undefined;
        var children: [14]ui.Node = undefined;
        var pages = [_]ui.Page{.{ .path = "/", .title = "Page", .children = &.{} }};
        Live.mount(.{ .name = "Seeded", .pages = &pages });
        var before: [14]u32 = undefined;
        var before_len: usize = 0;
        for (0..25) |step| {
            // Even IDs are groups and odd ones text, so an ID keeps its role.
            var ids: [20]u32 = undefined;
            for (&ids, 1..) |*id, i| id.* = @intCast(i);
            random.shuffle(u32, &ids);
            const n = random.uintAtMost(usize, children.len);
            if (step % 2 == 0) std.mem.sort(u32, ids[0..n], {}, std.sort.asc(u32));
            for (ids[0..n], 0..) |id, i| {
                for (&leaves[i]) |*leaf| leaf.* = if (random.boolean()) .{ .text = texts[random.uintLessThan(usize, 4)] } else .{ .column = &.{.{ .caption = "c" }} };
                bodies[i] = if (id % 2 == 0) .{ .card = leaves[i][0..random.uintAtMost(usize, 3)] } else .{ .text = texts[random.uintLessThan(usize, 4)] };
                children[i] = ui.keyed(id, &bodies[i]);
            }
            pages[0].children = children[0..n];
            try mirror.pull();
            if (step != 0) {
                var counts = std.enums.EnumArray(Kind, usize).initFill(0);
                for (mirror.patches) |p| if (p.id != 0) {
                    counts.getPtr(p.kind).* += 1;
                };
                var shared: usize = 0;
                var longest: usize = 0;
                var runs: [14]usize = @splat(0);
                for (ids[0..n], 0..) |id, i| {
                    const old = std.mem.findScalar(u32, before[0..before_len], id) orelse continue;
                    shared += 1;
                    runs[i] = 1;
                    for (ids[0..i], runs[0..i]) |prior, run| {
                        const prior_old = std.mem.findScalar(u32, before[0..before_len], prior) orelse continue;
                        if (prior_old < old) runs[i] = @max(runs[i], run + 1);
                    }
                    longest = @max(longest, runs[i]);
                }
                try t.expectEqual(before_len - shared, counts.get(.remove));
                try t.expectEqual(n - shared, counts.get(.insert));
                try t.expectEqual(shared - longest, counts.get(.move));
            }
            before = ids[0..14].*;
            before_len = n;
        }
    }
}

test "an invalid or oversized view keeps the draft, page and held revision" {
    const t = std.testing;
    defer Live.unmount();
    var mirror: Mirror = .{};
    defer mirror.deinit();
    const good = [_]ui.Page{
        .{ .path = "/", .title = "Home", .children = &.{.{ .link = .{ .id = 1, .label = "Chat", .path = "/chat" } }} },
        .{ .path = "/chat", .title = "Chat", .children = &.{composer} },
    };
    Live.mount(.{ .name = "Test", .pages = &good });
    try mirror.pull();
    try t.expectEqual(1, burin_ui_activate(1));
    try t.expectEqual(1, burin_ui_edit(900, "draft", 5));
    try mirror.pull();
    // The page is new, so its widgets are too.
    try mirror.expect(&.{ .{ .remove, 0 }, .{ .insert, 0 } });
    const held = mirror.revision;
    const Crowd = struct {
        var nodes: [items.len]ui.Node = @splat(.{ .text = "x" });
    };
    const full = [_]ui.Page{ good[0], .{ .path = "/chat", .title = "Chat", .children = &.{ composer, .{ .column = &Crowd.nodes } } } };
    const duplicate = [_]ui.Page{ good[0], .{ .path = "/chat", .title = "Chat", .children = &.{ composer, composer } } };
    for ([_][]const ui.Page{ &duplicate, &full }) |pages| {
        Live.application.pages = pages;
        var count: u32 = 7;
        var revision: u64 = 0;
        try t.expectEqual(null, burin_ui_patches(held, &revision, &count));
        try t.expect(revision == held and count == 0);
        if (pages.ptr == &duplicate) try t.expectEqual(0, burin_ui_edit(900, "lost", 4));
        try t.expectEqualStrings("draft", state.value(900));
        Live.application.pages = &good;
        try mirror.pull();
        try mirror.expect(&.{});
        try t.expectEqual(1, state.page);
    }
    // A host that lost its place gets the whole tree and can go on from there.
    mirror.revision = 1;
    try mirror.pull();
    try mirror.expect(&.{.{ .insert, 0 }});
    burin_ui_reset();
    try mirror.pull();
    try mirror.expect(&.{.{ .insert, 0 }});
    try t.expect(mirror.revision != 0);
}

test "a live view keeps its open page by path as pages come and go" {
    const t = std.testing;
    defer Live.unmount();
    const home: ui.Page = .{ .path = "/", .title = "Home", .children = &.{.{ .link = .{ .id = 1, .label = "Chat", .path = "/chat" } }} };
    const chat: ui.Page = .{ .path = "/chat", .title = "Chat", .children = &.{composer} };
    const other: ui.Page = .{ .path = "/new", .title = "New", .children = &.{} };
    Live.mount(.{ .name = "Test", .pages = &.{ home, chat } });
    var count: u32 = 0;
    _ = burin_ui_elements(&count);
    try t.expectEqual(1, burin_ui_activate(1));
    try t.expectEqual(1, burin_ui_edit(900, "draft", 5));
    Live.application.pages = &.{ other, home, chat };
    _ = burin_ui_elements(&count);
    try t.expectEqual(2, state.page);
    try t.expectEqualStrings("Chat", std.mem.span(items[1].text));
    try t.expectEqual(900, state.focus);
    Live.application.pages = &.{other};
    // Until the host projects again, its controls act on what it shows.
    try t.expectEqual(3, burin_ui_activate(901));
    _ = burin_ui_elements(&count);
    try t.expectEqualStrings("New", std.mem.span(items[1].text));
    try t.expect(state.page == 0 and state.focus == 0 and state.edited(900) == null);
}

test "patches also serve the linked app without a live view" {
    const t = std.testing;
    burin_ui_reset();
    defer burin_ui_reset();
    var mirror: Mirror = .{};
    defer mirror.deinit();
    try mirror.pull();
    try mirror.pull();
    try mirror.expect(&.{});
    try t.expectEqual(1, burin_ui_edit(4, "hello", 5));
    // A full projection in between does not disturb the patching host.
    var count: u32 = 0;
    _ = burin_ui_elements(&count);
    try mirror.pull();
    try mirror.expect(&.{.{ .set_state, 4 }});
    try mirror.pull();
    try mirror.expect(&.{});
}

test "wake and revision announce content, including any that arrives mid-pull" {
    const t = std.testing;
    defer Live.unmount();
    defer burin_ui_set_wake(null, null);
    const Host = struct {
        fn wake(context: ?*anyopaque) callconv(.c) void {
            const count: *u32 = @ptrCast(@alignCast(context.?));
            // Callbacks never overlap, so a plain counter is safe here.
            if (burin_ui_revision() != 0) count.* += 1;
        }
        fn report() void {
            for (0..500) |_| ui.runtime.invalidate();
        }
    };
    var wakes: u32 = 0;
    var mirror: Mirror = .{};
    defer mirror.deinit();
    Live.mount(.{ .name = "Test", .pages = &.{.{ .path = "/", .title = "One", .children = &.{} }} });
    try mirror.pull();
    burin_ui_set_wake(Host.wake, &wakes);
    try t.expectEqual(0, wakes);
    var threads: [4]std.Thread = undefined;
    for (&threads) |*thread| thread.* = try .spawn(.{}, Host.report, .{});
    for (threads) |thread| thread.join();
    try t.expectEqual(2000, wakes);
    try mirror.pull();
    try mirror.expect(&.{});
    try t.expectEqual(burin_ui_revision(), mirror.revision);

    // Changed without a report: the pull itself names a new revision.
    Live.application.name = "Two";
    const held = mirror.revision;
    try mirror.pull();
    try mirror.expect(&.{.{ .set_text, 0 }});
    try t.expect(mirror.revision > held and burin_ui_revision() == mirror.revision);
    for ([_]Text{ "Three", "Three" }) |name| {
        Live.racing = true;
        Live.application.name = name;
        try mirror.pull();
        try t.expect(burin_ui_revision() > mirror.revision);
    }
    Live.racing = false;
    burin_ui_set_wake(null, null);
    wakes = 0;
    ui.runtime.invalidate();
    try t.expectEqual(0, wakes);
}
