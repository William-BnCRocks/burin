//! UI-thread storage for a single mounted application. See burin_components.h.
const std = @import("std");
const ui = @import("burin").ui;
const app = @import("application").app;
const Session = ui.Session(@import("application"));
var session: Session = .{};

fn currentApp() ui.App {
    return session.current();
}

const Text = []const u8;
const Element = extern struct { role: ui.Role, id: u32, text: [*:0]const u8, value: [*:0]const u8, style: ui.Resolved };
var state: ui.State = .{};
const command_host = @import("component_command_exports.zig").BoundHost(&state, true, currentApp);
comptime {
    command_host.expose(false);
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
const Fit = struct { page: usize, bytes: usize };
var projection_fit: ?Fit = null;

fn fittedBytes() ?usize {
    const known = projection_fit orelse return null;
    return if (known.page == state.page) known.bytes else null;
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
// Only the projection walk borrows a candidate view and its reconciled drafts.
var projecting: *const ui.App = &app;
var reading: *const ui.State = &state;

fn emit(role: ui.Role, id: u32, text: Text, value: Text, style: ui.Style) !void {
    try emitStyled(role, role, id, &.{text}, value, style);
}
fn emitStyled(role: ui.Role, style_role: ui.Role, id: u32, parts: []const Text, value: Text, style: ui.Style) !void {
    try emitParts(role, style_role, id, parts, &.{value}, style);
}
fn emitParts(role: ui.Role, style_role: ui.Role, id: u32, parts: []const Text, value: []const Text, style: ui.Style) !void {
    if (used == items.len) return error.Capacity;
    const start = pos;
    errdefer pos = start;
    const text = try copy(parts);
    const val = try copy(value);
    const family: ?[*:0]const u8 = if (role == .end) null else if (ui.typography(projecting.*, style_role, style).family) |name| try copy(&.{name}) else null;
    if (!measuring) {
        items[used] = .{ .role = role, .id = id, .text = text, .value = val, .style = ui.resolve(projecting.*, style_role, style) };
        layouts[used] = .{};
        font_families[used] = family;
    }
    used += 1;
}
fn end() !void {
    try emit(.end, 0, "", "", .{});
}
fn link(l: ui.Link, style: ui.Style) !void {
    try emitParts(.link, .link, l.id, &.{l.label}, &l.target(), ui.linkOverrides(projecting.*, l, style));
}
fn walk(nodes: []const ui.Node) error{Capacity}!void {
    try walkTracks(nodes, &.{});
}
fn walkTracks(nodes: []const ui.Node, tracks: []const ui.Track) !void {
    for (nodes, 0..) |initial, index| {
        if (!initial.inViewport(reading.viewport_width)) continue;
        const first = used;
        var n = initial;
        var style: ui.Style = .{};
        var arrangement: ?ui.Layout = null;
        while (n == .styled) {
            if (arrangement == null) arrangement = n.styled.layout;
            style = n.styled.style.overlay(style);
            n = n.styled.child.*;
        }
        // Flattened nodes need a single native cell when they occupy a track.
        const wrap = tracks.len != 0 and (n == .fragment or n == .disclosure or n == .figure or n == .audio or n == .video);
        if (wrap) try emit(.column, 0, "", "", .{ .gap = 0, .padding = 0 });
        if (n != .link) style = ui.nodeStyle(n).overlay(style);
        switch (n) {
            .styled => unreachable,
            // Only a browser can perform an action, so no host shows one.
            .hidden, .action => {},
            // A frame's own box does not carry over to the link in its place.
            .embed => |e| try link(e.link(), .{}),
            .badge => |v| try emit(.caption, 0, v, "", style),
            // Widget ABI v1 has no bitmap, audio or video channel. Preserve the accessible
            // description and caption without exposing a file path as text.
            .image => |img| if (img.alt.len != 0 or tracks.len != 0) try emit(.text, 0, img.alt, "", style),
            .figure => |fig| {
                if (fig.image.alt.len != 0) try emit(.text, 0, fig.image.alt, "", style);
                // Like canvas and HTML, the caption keeps its own role style
                // and family instead of inheriting the figure override.
                if (fig.caption.len != 0) try emit(.caption, 0, fig.caption, "", .{});
            },
            inline .audio, .video => |clip| {
                try emit(.text, 0, clip.label, "", style);
                if (clip.caption.len != 0) try emit(.caption, 0, clip.caption, "", .{});
            },
            .code => |code| try emit(.text, 0, code.text, "", style),
            .audio_deck => |deck| try emitStyled(.title, ui.nodeRole(n), 0, &.{deck.label}, "", style),
            .divider => try emit(.text, 0, "", "", style),
            .fragment => |f| try walk(f.children),
            .link => |l| try link(l, style),
            .textarea => |f| try emit(.textarea, f.id, f.label, reading.fieldValue(n), style),
            // Existing platform adapters can project these controls without new ABI tags.
            .input => |f| try emitStyled(.textarea, .input, f.id, &.{f.label}, if (routing and f.kind == .password) "" else reading.fieldValue(n), style),
            // Anonymous disclosures stay expanded. An identified summary
            // projects as a button whose value is "open" or empty, and its
            // children follow only while it is open.
            .disclosure => |d| if (d.id == 0) {
                try emitStyled(.title, .disclosure, 0, &.{d.summary}, "", style);
                try walk(d.children);
            } else {
                const open = reading.isOpen(d);
                try emitStyled(.submit, .disclosure, d.id, &.{d.summary}, if (open) "open" else "", style);
                if (open) try walk(d.children);
            },
            inline .alert, .status => |s, tag| try emitStyled(.text, @field(ui.Role, @tagName(tag)), 0, &.{s}, "", style),
            inline .checkbox, .select => |f, tag| {
                const v = reading.fieldValue(n);
                if (!measuring) {
                    if (choice_count == choices.len) return error.Capacity;
                    choices[choice_count] = n;
                    choice_count += 1;
                }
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
        if (used > first and tracks.len != 0 and !measuring) layouts[first].setTrack(tracks[index]);
    }
}
fn build(application: ui.App) !void {
    try ui.validate(application);
    try project(application);
    projection_fit = .{ .page = state.page, .bytes = pos };
}
fn project(application: ui.App) error{Capacity}!void {
    return projectState(application, &state);
}

fn projectState(application: ui.App, source: *const ui.State) error{Capacity}!void {
    if (source.page >= application.pages.len) return error.Capacity;
    projecting = if (Session.dynamic) &application else &app;
    reading = source;
    defer {
        projecting = &app;
        reading = &state;
    }
    used = 0;
    pos = 0;
    if (!measuring) choice_count = 0;
    try emit(.app, 0, application.name, "", .{});
    if (application.show_name) try emit(.text, 0, application.name, "", .{});
    if (application.navigation.len > 0) {
        try emit(.nav, 0, "", "", .{});
        for (application.navigation) |l| try link(l, .{});
        try end();
    }
    const p = application.pages[source.page];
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
            .disclosure => |d| if (d.id == 0 or state.isOpen(d)) d.children else continue,
            inline .fragment, .form => |v| v.children,
            else => continue,
        };
        if (changed(children, old, width)) return true;
    }
    return false;
}

export fn burin_ui_set_viewport_width(width: f32) c_int {
    return setViewportWidth(currentApp(), width);
}
export fn burin_ui_viewport_width() f32 {
    return state.viewport_width orelse 0;
}
export fn burin_ui_max_width() u16 {
    return maxWidth(currentApp());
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
    if (dirty) choice_count = 0;
    return @intFromBool(dirty);
}
fn fits(application: ui.App, width: ?f32) error{Capacity}!void {
    const old = state.viewport_width;
    defer state.viewport_width = old;
    state.viewport_width = width;
    // Do not write even the page index until the entire candidate fits.
    const bytes = try measure(application, &state);
    projection_fit = .{ .page = state.page, .bytes = bytes };
}

fn measure(application: ui.App, source: *const ui.State) error{Capacity}!usize {
    const saved = .{ used, pos };
    defer {
        used, pos = saved;
        measuring = false;
    }
    measuring = true;
    try projectState(application, source);
    return pos;
}

fn preflight(application: ui.App, source: *const ui.State) error{Capacity}!void {
    _ = try measure(application, source);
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
    build(currentApp()) catch {
        choice_count = 0;
        used = 0;
        pos = 0;
        return null;
    };
    count.* = @intCast(used);
    return &items;
}
// Cache only immutable declarations from the mounted projection. Validation
// bounds all fields together, and measurement must never replace this index.
var choices: [ui.max_fields]ui.Node = undefined;
var choice_count: usize = 0;
fn choiceNode(id: u32) ?ui.Node {
    for (choices[0..choice_count]) |node| switch (node) {
        inline .select, .checkbox => |f| if (f.id == id) return node,
        else => unreachable,
    };
    return null;
}

const Choice = extern struct {
    kind: u32,
    checked: u32,
    selected: u32,
    count: u32,
    label: ?[*]const u8,
    label_len: usize,
};

export fn burin_ui_disclosure_state(id: u32) c_int {
    return disclosureState(currentApp(), id);
}

fn disclosureState(application: ui.App, id: u32) c_int {
    return @intFromBool(state.disclosureOpen(application, id) orelse return -1);
}

export fn burin_ui_choice(id: u32, output: ?*Choice) c_int {
    const out = output orelse return 0;
    out.* = std.mem.zeroes(Choice);
    const node = choiceNode(id) orelse return 0;
    const value = state.fieldValue(node);
    out.selected = std.math.maxInt(u32);
    const label = switch (node) {
        .checkbox => |f| blk: {
            out.kind = 1;
            out.checked = @intFromBool(value.len != 0);
            break :blk f.label;
        },
        .select => |f| blk: {
            out.kind = 2;
            out.count = @intCast(f.options.len);
            for (f.options, 0..) |option, i| {
                if (std.mem.eql(u8, option.value, value)) {
                    out.selected = @intCast(i);
                    break;
                }
            }
            break :blk f.label;
        },
        else => unreachable,
    };
    out.label = label.ptr;
    out.label_len = label.len;
    return 1;
}

fn choiceOption(id: u32, index: u32) ?ui.Option {
    const node = choiceNode(id) orelse return null;
    if (node != .select or index >= node.select.options.len) return null;
    return node.select.options[index];
}

export fn burin_ui_option_label(id: u32, index: u32, length: ?*usize) ?[*]const u8 {
    const len = length orelse return null;
    len.* = 0;
    const option = choiceOption(id, index) orelse return null;
    len.* = option.label.len;
    return option.label.ptr;
}

export fn burin_ui_select(id: u32, index: u32) c_int {
    return selectOption(currentApp(), id, index);
}

fn selectOption(application: ui.App, id: u32, index: u32) c_int {
    const option = choiceOption(id, index) orelse return 0;
    changeField(application, id, option.value) catch return 0;
    return 1;
}

export fn burin_ui_owner(id: u32) u64 {
    return session.owner(id);
}
export fn burin_ui_password(id: u32) c_int {
    return @intFromBool(state.isPassword(currentApp(), id));
}
export fn burin_ui_edit(id: u32, data: ?[*]const u8, len: u32) c_int {
    return edit(currentApp(), id, data, len);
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
    return activateAt(&session, application, id, null);
}
/// A finite positive `width` measures a link's page there and opens it with
/// that width, so a page that fits only at the host's width stays reachable.
fn activateAt(active_session: anytype, application: ui.App, id: u32, width: ?f32) !c_int {
    // Opening the palette is never a submit or navigation. The button is
    // the opener, so dismissal returns focus to it.
    if (state.isPaletteButton(application, id)) {
        return if (command_host.current.event(application, &state, 1, id, "") == 0) 0 else 4;
    }
    if (state.isChoice(application, id)) {
        try changeField(application, id, null);
        return 1;
    }
    if (state.disclosureOpen(application, id) != null) {
        try changeField(application, id, null);
        choice_count = 0;
        // Commands read identified disclosure state, never host reports.
        command_host.current.sync(application, &state);
        return 1;
    }
    if (try active_session.dispatchChecked(&state, id, preflight)) {
        choice_count = 0;
        projection_fit = null;
        // Command results and visibility reports belong to the old view.
        command_host.reset();
        command_host.current.resize(active_session.current(), &state, state.viewport_width);
        return 1;
    }
    // A page that cannot project at the current width is refused like a
    // width, so that width keeps fitting the page it reports for.
    const resized = if (width) |w| std.math.isFinite(w) and w > 0 else false;
    if (state.route(application, id)) |page| try routes(application, page, if (resized) width else state.viewport_width);
    const old_page = state.page;
    switch (try state.activate(application, id)) {
        .none => return 0,
        .navigate => {
            choice_count = 0;
            if (resized) command_host.current.resize(application, &state, width);
            if (state.page != old_page) command_host.reset();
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
    return @intFromBool(state.submitsEditor(currentApp(), submit_id, editor_id));
}
export fn burin_ui_activate(id: u32) c_int {
    return activationResult(currentApp(), id);
}
export fn burin_ui_activate_at_width(id: u32, width: f32) c_int {
    return activationAt(currentApp(), id, width);
}
fn activationResult(application: ui.App, id: u32) c_int {
    return activationAt(application, id, null);
}
fn activationAt(application: ui.App, id: u32, width: ?f32) c_int {
    return activationFor(&session, application, id, width);
}
fn activationFor(active_session: anytype, application: ui.App, id: u32, width: ?f32) c_int {
    path[0] = 0;
    body[0] = 0;
    return activateAt(active_session, application, id, width) catch |err| {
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
    choice_count = 0;
    command_host.reset();
    session.reset();
    state = .{};
    projection_fit = null;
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
    try t.expectEqual(0, selectOption(example, 1, 2));
    var choice: Choice = undefined;
    try t.expectEqual(1, burin_ui_choice(1, &choice));
    try t.expectEqual(0, choice.selected);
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

test "removing the current page publishes command disclosure and width before another event" {
    const t = std.testing;
    const Example = struct {
        const Self = @This();
        pub const app: ui.App = .{ .name = "Review", .pages = &.{
            .{ .path = "/", .title = "Home", .children = &.{.{ .disclosure = .{
                .id = 1,
                .summary = "More",
                .children = &.{.{ .link = .{ .id = 2, .label = "Home", .path = "/" } }},
            } }} },
            .{ .path = "/review", .title = "Review", .children = &.{.{ .form = .{
                .action = "/finish",
                .children = &.{.{ .submit = .{ .id = 3, .label = "Finish", .name = "do", .value = "finish" } }},
            } }} },
        } };
        pub const Interaction = struct {
            pub const Model = struct {};
            pub const View = struct {};
            pub fn update(_: *Model, _: u32, _: *const ui.State, _: ui.App) !?u32 {
                return 0;
            }
            pub fn view(_: *const Model, _: *View) !ui.App {
                var next = Self.app;
                next.pages = next.pages[0..1];
                next.commands = &.{.{ .id = 10, .title = "Home", .action = .{ .activate = 2 } }};
                return next;
            }
        };
    };
    burin_ui_reset();
    defer burin_ui_reset();
    var review: ui.Session(Example) = .{};
    state.page = 1;
    const commands = &command_host.current;
    commands.resize(review.current(), &state, 960);
    commands.activation = 3;
    try t.expectEqual(1, activationFor(&review, review.current(), 3, 720));
    try t.expectEqual(0, state.page);
    try t.expectEqual(0, commands.page);
    try t.expectEqual(0, commands.activation);
    try t.expectEqual(960, commands.viewport_width.?);
    try t.expectEqualSlices(u32, &.{2}, commands.closed[0..commands.closed_count]);
}

test "identified disclosures project a toggle and gate children, commands and edits" {
    const t = std.testing;
    burin_ui_reset();
    defer burin_ui_reset();
    const example: ui.App = .{ .name = "Disclose", .commands = &.{.{ .id = 1, .title = "Note", .action = .{ .activate = 5 } }}, .pages = &.{.{ .path = "/", .title = "Home", .children = &.{
        .{ .form = .{ .action = "/save", .children = &.{
            .{ .disclosure = .{ .id = 3, .summary = "More", .children = &.{
                .{ .input = .{ .id = 4, .name = "note", .label = "Note", .value = "kept" } },
                .{ .checkbox = .{ .id = 5, .name = "flag", .label = "Flag" } },
            } } },
            .{ .disclosure = .{ .summary = "Legacy", .children = &.{.{ .text = "Shown" }} } },
            .{ .submit = .{ .id = 6, .label = "Save", .name = "do", .value = "save" } },
        } } },
    } }} };
    const Seen = struct {
        fn find(id: u32) ?Element {
            for (items[0..used]) |item| if (item.id == id) return item;
            return null;
        }
    };
    _ = setViewportWidth(example, 600);
    try build(example);
    const summary = Seen.find(3).?;
    try t.expectEqual(ui.Role.submit, summary.role);
    try t.expectEqualStrings("More", std.mem.span(summary.text));
    try t.expectEqualStrings("", std.mem.span(summary.value));
    try t.expect(Seen.find(4) == null and Seen.find(5) == null);
    // Anonymous summaries stay titles with their children expanded.
    var legacy = false;
    for (items[0..used], 0..) |item, i| if (item.role == .title and std.mem.eql(u8, std.mem.span(item.text), "Legacy")) {
        legacy = std.mem.eql(u8, std.mem.span(items[i + 1].text), "Shown");
    };
    try t.expect(legacy);
    const c = &command_host.current;
    const Palette = struct {
        fn enabled(application: ui.App) !u32 {
            if (command_host.current.event(application, &state, 1, 0, "") != 1) return error.PaletteClosed;
            defer _ = command_host.current.event(application, &state, 4, 0, "");
            return command_host.current.get(application, 4, 0);
        }
    };
    try t.expectEqual(0, try Palette.enabled(example));
    try t.expectEqual(0, edit(example, 4, "x", 1));
    try t.expectError(error.UnknownControl, activate(example, 5));

    try t.expectEqual(1, try activate(example, 3));
    try build(example);
    try t.expectEqualStrings("open", std.mem.span(Seen.find(3).?.value));
    var choice: Choice = undefined;
    try t.expectEqual(1, burin_ui_choice(5, &choice));
    try t.expectEqual(0, choice.checked);
    try t.expectEqualStrings("kept", std.mem.span(Seen.find(4).?.value));
    try t.expectEqual(3, state.focus);
    try t.expectEqual(1, try Palette.enabled(example));
    try t.expectEqual(1, edit(example, 4, "draft", 5));
    try t.expectEqual(1, try activate(example, 5));
    // Closing keeps edits, which the form still submits.
    try t.expectEqual(1, try activate(example, 3));
    try t.expectEqual(0, burin_ui_choice(5, &choice));
    try t.expectEqual(0, try Palette.enabled(example));
    try build(example);
    try t.expect(Seen.find(4) == null);
    const count = used;
    try build(example);
    try t.expectEqual(count, used);
    try t.expectEqual(3, try activate(example, 6));
    try t.expectEqualStrings("note=draft&flag=on&do=save", std.mem.span(burin_ui_body()));
    // A resize keeps the hidden report for the closed target.
    try t.expectEqual(0, setViewportWidth(example, 700));
    try t.expectEqual(0, try Palette.enabled(example));
    try t.expectEqual(0, c.activation);
}

test "one nested form drives script-free HTML, widget choices and canvas actions" {
    const t = std.testing;
    const burin = @import("burin");
    const src = "/tests/fixtures/dot.png";
    const example: ui.App = .{ .name = "Settings", .pages = &.{.{ .path = "/", .title = "Home", .children = &.{
        .{ .form = .{ .action = "/save", .children = &.{
            .{ .disclosure = .{ .id = 1, .summary = "More", .children = &.{
                .{ .disclosure = .{ .id = 2, .summary = "Display", .children = &.{
                    .{ .checkbox = .{ .id = 3, .name = "grid", .label = "Show grid" } },
                    .{ .select = .{ .id = 4, .name = "size", .label = "Grid size", .options = &.{
                        .{ .value = "s", .label = "Small" },
                        .{ .value = "l", .label = "Large" },
                    } } },
                    .{ .link = .{ .id = 5, .label = "Help", .path = "/" } },
                    .{ .image = .{ .src = src, .alt = "Blue dot" } },
                } } },
            } } },
        } } },
    } }} };
    try ui.validate(example);
    burin_ui_reset();
    defer burin_ui_reset();

    var html: [8192]u8 = undefined;
    var out = std.Io.Writer.fixed(&html);
    try ui.web.documentWithOptions(example, &state, &out, .{ .navigation = false });
    try t.expect(std.mem.find(u8, out.buffered(), "<script") == null);
    for ([_]Text{
        "<details><summary data-burin-id=\"1\">More</summary><details><summary data-burin-id=\"2\">Display</summary>",
        "<input type=\"checkbox\" data-burin-id=\"3\" name=\"grid\" value=\"on\">Show grid</label>",
        "Grid size<select data-burin-id=\"4\" name=\"size\">",
        "<option value=\"l\">Large</option>",
        "<a href=\"/\" data-burin-id=\"5\">Help</a>",
        "<img data-burin-fit=\"contain\" src=\"" ++ src ++ "\" alt=\"Blue dot\"></details></details>",
    }) |part| try t.expect(std.mem.find(u8, out.buffered(), part) != null);

    // This exact 1x1 RGBA PNG has one stored DEFLATE block and filter None.
    // Check the entire file before taking its literal pixel from the scanline.
    var bytes: [74]u8 = undefined;
    const png = try std.Io.Dir.cwd().readFile(t.io, src[1..], &bytes);
    try t.expectEqual(73, png.len);
    try t.expectEqual(0x962bc134, std.hash.Crc32.hash(png));
    const images = try t.allocator.create(burin.image_atlas.ImageAtlas);
    defer t.allocator.destroy(images);
    images.* = .{};
    const assets = [_]ui.draw.ImageAsset{.{ .src = src, .entry = (try images.uploadRgba(1, 1, png[49..53])).* }};
    const glyphs = try t.allocator.create(burin.atlas.GlyphAtlas);
    defer t.allocator.destroy(glyphs);
    glyphs.initInPlace();
    const vp = try burin.ViewportMetrics.desktop(600, 800, 1);
    var buf: [512]burin.instance.Instance = undefined;
    var actions = burin.a11y.ActionSurface.init(1);
    var choice: Choice = undefined;
    const Stage = enum { closed, outer_open, both_open, edited, reclosed };
    for ([_]Stage{ .closed, .outer_open, .both_open, .edited, .reclosed }) |step| {
        try build(example);
        var b = burin.kit.DrawBuilder.init(&buf, &burin.theme.LIGHT, glyphs);
        _ = try ui.draw.drawWithImages(example, &state, vp, &b, &actions, null, &assets);
        const visible = step == .both_open or step == .edited;
        const outer_open = step == .outer_open or visible;
        try t.expectEqual(outer_open, actions.findById(1).?.checked);
        if (outer_open) {
            try t.expectEqual(visible, actions.findById(2).?.checked);
        } else {
            try t.expect(actions.findById(2) == null);
            try t.expectError(error.UnknownControl, activate(example, 2));
        }
        var quads: usize = 0;
        for (b.slice()) |inst| {
            if (inst.kind == @backingInt(burin.instance.Kind.image)) quads += 1;
        }
        try t.expectEqual(@intFromBool(visible), quads);
        // The C widget stream offers a text description only.
        var description = false;
        var help = false;
        for (items[0..used]) |item| {
            if (item.role == .link and item.id == 5) help = std.mem.eql(u8, std.mem.span(item.text), "Help");
            if (item.role == .text and std.mem.eql(u8, std.mem.span(item.text), "Blue dot")) description = true;
            if (!visible) try t.expect(item.id < 3);
        }
        try t.expectEqual(visible, description);
        try t.expectEqual(visible, help);
        if (!visible) {
            for ([_]u32{ 3, 4, 5 }) |id| {
                try t.expect(actions.findById(id) == null);
                try t.expectError(error.UnknownControl, activate(example, id));
            }
            try t.expectEqual(0, burin_ui_choice(3, &choice));
            try t.expectEqual(0, selectOption(example, 4, 1));
        } else {
            for ([_]Text{ "Show grid", "Grid size", "Help" }, 3..) |label, id| {
                const canvas_label = if (id == 4)
                    (if (step == .edited) "Grid size: Large" else "Grid size: Small")
                else
                    label;
                try t.expectEqualStrings(canvas_label, actions.findById(@intCast(id)).?.labelSlice());
                if (id == 5) continue;
                try t.expectEqual(1, burin_ui_choice(@intCast(id), &choice));
                try t.expectEqualStrings(label, choice.label.?[0..choice.label_len]);
                try t.expectEqual(@intFromBool(step == .edited), if (id == 3) choice.checked else choice.selected);
            }
            var len: usize = undefined;
            const label = burin_ui_option_label(4, 1, &len).?;
            try t.expectEqualStrings("Large", label[0..len]);
            try t.expect(actions.findById(4).?.capabilities_mask & burin.a11y.ActionItem.CAP_SELECT != 0);
            try t.expectEqual(step == .edited, actions.findById(3).?.checked);
        }
        switch (step) {
            .closed => try t.expectEqual(1, try activate(example, 1)),
            .edited => {
                out = std.Io.Writer.fixed(&html);
                try ui.web.documentWithOptions(example, &state, &out, .{ .navigation = false });
                for ([_]Text{
                    "<details open><summary data-burin-id=\"2\">Display</summary>",
                    " checked>Show grid</label>",
                    "<option value=\"l\" selected>Large</option>",
                }) |part| try t.expect(std.mem.find(u8, out.buffered(), part) != null);
                try t.expectEqual(1, try activate(example, 1));
            },
            .outer_open => try t.expectEqual(1, try activate(example, 2)),
            .both_open => {
                try t.expectEqual(1, try activate(example, 3));
                try t.expectEqual(1, selectOption(example, 4, 1));
            },
            .reclosed => {},
        }
    }
}

test "disclosure state distinguishes matching submits and follows current projection" {
    const t = std.testing;
    burin_ui_reset();
    defer burin_ui_reset();
    const example: ui.App = .{ .name = "Details", .pages = &.{
        .{ .path = "/", .title = "Home", .children = &.{
            .{ .form = .{ .action = "/save", .children = &.{
                .{ .disclosure = .{ .id = 1, .summary = "More", .children = &.{
                    ui.arrange(.{ .visible_from = 600 }, .{ .column = &.{
                        .{ .disclosure = .{ .id = 2, .summary = "More", .open = true, .children = &.{} } },
                    } }),
                } } },
                .{ .submit = .{ .id = 3, .label = "More", .name = "action", .value = "open" } },
                .{ .submit = .{ .id = 4, .label = "More", .name = "action", .value = "" } },
            } } },
            .{ .link = .{ .id = 5, .label = "Next", .path = "/next" } },
        } },
        .{ .path = "/next", .title = "Next", .children = &.{} },
    }, .panel = &.{.{ .disclosure = .{ .summary = "Legacy", .children = &.{
        .{ .disclosure = .{ .id = 6, .summary = "Panel", .open = true, .children = &.{} } },
    } } }} };
    try ui.validate(example);
    _ = try resize(example, 600);
    try build(example);
    try t.expectEqual(-1, burin_ui_disclosure_state(0));
    for ([_]u32{ 0, 2, 3, 4, 5, 99 }) |id| try t.expectEqual(-1, disclosureState(example, id));
    try t.expectEqual(0, disclosureState(example, 1));
    try t.expectEqual(1, try activate(example, 1));
    try t.expectEqual(1, disclosureState(example, 1));
    try t.expectEqual(1, disclosureState(example, 2));
    try t.expectEqual(-1, disclosureState(example, 3));
    try t.expectEqual(1, try resize(example, 599));
    try t.expectEqual(-1, disclosureState(example, 2));
    try t.expectEqual(1, try resize(example, 600));
    try t.expectEqual(1, try activate(example, 2));
    try t.expectEqual(0, disclosureState(example, 2));
    try t.expectEqual(1, try activate(example, 1));
    try t.expectEqual(-1, disclosureState(example, 2));
    try t.expectEqual(1, try activate(example, 5));
    try t.expectEqual(-1, disclosureState(example, 1));
    try t.expectEqual(1, disclosureState(example, 6));
}

test "1,200 controls and a long wrapper chain reach the widget stream" {
    const t = std.testing;
    burin_ui_reset();
    defer burin_ui_reset();
    var chain: [101]ui.Node = undefined;
    chain[0] = .{ .link = .{ .id = 1, .label = "Open", .path = "/" } };
    for (1..chain.len) |i| chain[i] = ui.styledRuntime(.{ .padding = @intCast(i) }, &chain[i - 1]);
    var children: [1200]ui.Node = undefined;
    children[0] = chain[100];
    for (children[1..], 2..) |*node, id| node.* = .{ .link = .{ .id = @intCast(id), .label = "Open", .path = "/next" } };
    const example: ui.App = .{ .name = "Scale", .pages = &.{
        .{ .path = "/", .title = "Home", .children = &children },
        .{ .path = "/next", .title = "Next", .children = &.{} },
    } };
    try build(example);
    var controls: usize = 0;
    for (items[0..used]) |item| {
        if (item.id == 0) continue;
        controls += 1;
        try t.expectEqual(controls, item.id);
        if (item.id == 1) try t.expectEqual(100, item.style.padding);
    }
    try t.expectEqual(children.len, controls);
    try t.expectEqual(1, try activate(example, 1200));
    try t.expectEqual(1, state.page);
}

test "widgets show an embed as a link, omit actions and keep link queries" {
    const t = std.testing;
    burin_ui_reset();
    defer burin_ui_reset();
    const example: ui.App = .{ .name = "Station", .pages = &.{.{ .path = "/", .title = "Station", .children = &.{
        ui.arrange(.{ .tracks = &.{ .{}, .{}, .{ .weight = 1 } } }, .{ .column = &.{
            .{ .action = .{ .id = 1, .label = "Full screen", .does = .{ .fullscreen = .{ .embed = 3 } } } },
            .{ .link = .{ .id = 2, .label = "Sign in", .path = "/sign-in", .query = "to=/", .external = true } },
            ui.styled(.{ .min_height = 600 }, .{ .embed = .{ .id = 3, .src = "/signal", .title = "Signal" } }),
        } }),
    } }} };
    try build(example);
    var links: usize = 0;
    for (items[0..used], layouts[0..used]) |item, layout| {
        try t.expect(item.id != 1);
        if (item.role != .link) continue;
        links += 1;
        try t.expectEqualStrings(if (item.id == 2) "/sign-in?to=/" else "/signal", std.mem.span(item.value));
        if (item.id == 3) {
            try t.expectEqualStrings("Signal", std.mem.span(item.text));
            try t.expectEqual(44, item.style.min_height);
            // The omitted action does not shift later tracks.
            try t.expectEqual(1, layout.weight);
        }
    }
    try t.expectEqual(2, links);
    try t.expectEqual(2, activationResult(example, 3));
    try t.expectEqualStrings("/signal", std.mem.span(burin_ui_path()));
    try t.expectEqual(2, activationResult(example, 2));
    try t.expectEqualStrings("/sign-in?to=/", std.mem.span(burin_ui_path()));
    try t.expectEqual(-1, activationResult(example, 1));
}

test "widget ABI names a video, keeps code as text and omits copy and toggle" {
    const t = std.testing;
    burin_ui_reset();
    defer burin_ui_reset();
    try walk(&.{
        .{ .video = .{ .src = "/tour.mp4", .label = "Tour", .poster = "/tour.png", .caption = "Two minutes" } },
        .{ .code = .{ .text = "{\n  \"a\": 1\n}", .label = "JSON" } },
        .{ .action = .{ .id = 1, .label = "Copy", .does = .{ .copy = .{ .text = "a" } } } },
        .{ .action = .{ .id = 2, .label = "More", .does = .{ .toggle = .{ .disclosure = 3 } } } },
        .{ .disclosure = .{ .id = 3, .summary = "More", .overlay = true, .children = &.{.{ .text = "Hidden" }} } },
        .{ .image = .{ .src = "/a.png", .alt = "Plan", .href = "/full.png", .lazy = true } },
    });
    try t.expectEqual(@as(usize, 5), used);
    for ([_]ui.Role{ .text, .caption, .text, .submit, .text }, [_]Text{ "Tour", "Two minutes", "{\n  \"a\": 1\n}", "More", "Plan" }, items[0..used]) |role, text, item| {
        try t.expectEqual(role, item.role);
        try t.expectEqualStrings(text, std.mem.span(item.text));
        try t.expectEqualStrings("", std.mem.span(item.value));
    }
}
