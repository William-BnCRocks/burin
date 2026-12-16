const std = @import("std");
const Text = []const u8;
/// Optional inputs to the role defaults. Apps own palette names, selection,
/// storage and any additional tokens they use when composing components.
/// Colors are 0xRRGGBBAA. Zero is transparent, never a missing value.
pub const Tokens = struct {
    ink: u32 = 0x172e35ff,
    paper: u32 = 0xfaf9f5ff,
    card: u32 = 0xffffffff,
    panel: u32 = 0xe7efebff,
    accent: u32 = 0x165d53ff,
    on_accent: u32 = 0xffffffff,
    focus: ?u32 = null,

    pub fn focusColor(self: Tokens) u32 {
        return self.focus orelse self.accent;
    }
};
pub const Link = struct { id: u32, label: Text, path: Text, external: bool = false, style: Style = .{} };
pub const Field = struct { id: u32, name: Text, label: Text, required: bool = false };
pub const Button = struct { id: u32, label: Text, name: Text, value: Text, validate: bool = true };
pub const Form = struct { action: Text, children: []const Node };
pub const InputKind = enum { text, email, search };
pub const Input = struct { id: u32, name: Text, label: Text, kind: InputKind = .text, value: Text = "", required: bool = false };
pub const Option = struct { value: Text, label: Text, selected: bool = false };
pub const Select = struct { id: u32, name: Text, label: Text, options: []const Option, required: bool = false };
pub const Checkbox = struct { id: u32, name: Text, label: Text, value: Text = "on", checked: bool = false, required: bool = false };
pub const Disclosure = struct { summary: Text, children: []const Node, open: bool = false };
pub const Node = union(enum) {
    styled: Styled,
    heading: Text,
    title: Text,
    text: Text,
    caption: Text,
    card: []const Node,
    column: []const Node,
    row: []const Node,
    link: Link,
    form: Form,
    textarea: Field,
    submit: Button,
    input: Input,
    select: Select,
    checkbox: Checkbox,
    disclosure: Disclosure,
    alert: Text,
    status: Text,
};
pub const Page = struct { path: Text, title: Text, children: []const Node };
pub const App = struct {
    name: Text,
    tokens: ?Tokens = null,
    styles: []const Rule = &.{},
    show_name: bool = true,
    navigation: []const Link = &.{},
    pages: []const Page,
    panel: []const Node = &.{},
};
pub const Role = enum(u32) { end, app, nav, page, panel, column, row, card, heading, title, text, caption, link, form, textarea, submit, input, select, checkbox, disclosure, alert, status };
pub const Align = enum(u16) { start, center, end };
/// Packed colors are 0xRRGGBBAA. Dimensions are logical units.
pub const Style = struct {
    foreground: ?u32 = null,
    background: ?u32 = null,
    border: ?u32 = null,
    font_size: ?u16 = null,
    weight: ?u16 = null,
    padding: ?u16 = null,
    gap: ?u16 = null,
    radius: ?u16 = null,
    border_width: ?u16 = null,
    min_height: ?u16 = null,
    alignment: ?Align = null,

    pub fn overlay(base: Style, overrides: Style) Style {
        var result = base;
        inline for (@typeInfo(Style).@"struct".field_names) |f| {
            if (@field(overrides, f)) |v| @field(result, f) = v;
        }
        return result;
    }
};
pub const Resolved = extern struct {
    foreground: u32,
    background: u32 = 0,
    border: u32 = 0,
    font_size: u16 = 16,
    weight: u16 = 400,
    padding: u16 = 0,
    gap: u16 = 0,
    radius: u16 = 0,
    border_width: u16 = 0,
    min_height: u16 = 0,
    alignment: Align = .start,
};
pub const Rule = struct { role: Role, style: Style };
pub const Styled = struct { style: Style, child: *const Node };

pub fn resolve(app: App, role: Role, overrides: Style) Resolved {
    const palette = app.tokens orelse Tokens{};
    const ink = palette.ink;
    const accent = palette.accent;
    const paper = palette.paper;
    var r: Resolved = .{ .foreground = ink };
    switch (role) {
        .app => {
            r.background = paper;
            r.padding = 16;
            r.gap = 16;
            r.font_size = 23;
            r.weight = 700;
        },
        .row, .column, .nav, .page, .form => r.gap = 10,
        .card, .panel => {
            r.background = if (role == .panel) palette.panel else palette.card;
            r.padding = 16;
            r.gap = 8;
            r.radius = 12;
        },
        .heading => {
            r.font_size = 32;
            r.weight = 700;
        },
        .title => {
            r.font_size = 19;
            r.weight = 600;
        },
        .caption => {
            r.font_size = 12;
            r.weight = 600;
            r.foreground = accent;
        },
        .link => {
            r.foreground = accent;
            r.min_height = 44;
            r.weight = 600;
        },
        .textarea, .input, .select => {
            r.min_height = if (role == .textarea) 104 else 44;
            r.padding = 10;
            r.background = paper;
            r.border = accent;
            r.border_width = 1;
            r.radius = 6;
        },
        .submit => {
            r.min_height = 44;
            r.padding = 10;
            r.alignment = .center;
            r.weight = 600;
            r.background = accent;
            r.foreground = palette.on_accent;
            r.radius = 8;
        },
        .checkbox => {
            r.min_height = 44;
            r.gap = 8;
        },
        .disclosure => {
            r.min_height = 44;
            r.padding = 10;
            r.gap = 10;
            r.border = accent;
            r.border_width = 1;
            r.radius = 6;
        },
        .alert, .status => {
            r.background = palette.panel;
            r.padding = 10;
            r.radius = 6;
            if (role == .alert) {
                r.weight = 600;
                r.border = accent;
                r.border_width = 1;
            }
        },
        else => {},
    }
    var style: Style = .{};
    for (app.styles) |rule| if (rule.role == role) {
        style = style.overlay(rule.style);
    };
    style = style.overlay(overrides);
    inline for (@typeInfo(Style).@"struct".field_names) |f| {
        if (@field(style, f)) |v| @field(r, f) = v;
    }
    return r;
}

pub const Effect = union(enum) {
    none,
    navigate: Text,
    external: Text,
    submit: struct { action: Text, button: Button, fields: []const Node },
};

pub fn pageFor(app: App, path: Text) ?usize {
    const base = std.mem.sliceTo(path, '?');
    for (app.pages, 0..) |p, i| {
        if (std.mem.eql(u8, p.path, base) or
            (std.mem.eql(u8, base, "/index.html") and std.mem.eql(u8, p.path, "/"))) return i;
    }
    return null;
}

const max_fields = 8;
const max_ids = 128;
pub const max_value_bytes = 4096;
fn checkText(s: Text) !void {
    if (!std.unicode.utf8ValidateSlice(s) or std.mem.findScalar(u8, s, 0) != null) return error.InvalidText;
}
fn name(s: Text) !void {
    if (std.mem.trim(u8, s, " \r\n\t").len == 0) return error.EmptyName;
    try checkText(s);
}
fn local(path: Text) !void {
    if (path.len == 0 or path[0] != '/' or std.mem.find(u8, path, "//") != null) return error.InvalidPath;
    for (path) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.findScalar(u8, "-_./", ch) == null) return error.InvalidPath;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.InvalidPath;
}

const Check = struct {
    app: App,
    ids: [max_ids]u32 = undefined,
    count: usize = 0,
    fields: usize = 0,
    fn add(self: *Check, id: u32, label: Text) !void {
        try name(label);
        if (id == 0 or std.mem.findScalar(u32, self.ids[0..self.count], id) != null) return error.InvalidId;
        if (self.count == self.ids.len) return error.TooManyActions;
        self.ids[self.count] = id;
        self.count += 1;
    }
    fn field(self: *Check, id: u32, label: Text, field_name: Text, in_form: bool) !void {
        if (!in_form) return error.MissingForm;
        try self.add(id, label);
        try name(field_name);
        self.fields += 1;
        if (self.fields > max_fields) return error.TooManyFields;
    }
    fn link(self: *Check, l: Link) !void {
        try validStyle(l.style);
        try self.add(l.id, l.label);
        if (l.external and std.mem.startsWith(u8, l.path, "https://")) {
            try checkText(l.path);
            return;
        }
        try local(l.path);
        if (!l.external and pageFor(self.app, l.path) == null) return error.UnknownRoute;
    }
    fn walk(self: *Check, nodes: []const Node, depth: usize, in_form: bool) !void {
        if (depth > 12) return error.TooDeep;
        for (nodes) |n| switch (n) {
            .styled => |s| {
                try validStyle(s.style);
                try self.walk(s.child[0..1], depth + 1, in_form);
            },
            .heading, .title, .text, .caption, .alert, .status => |s| try checkText(s),
            .card, .column, .row => |group| try self.walk(group, depth + 1, in_form),
            .disclosure => |d| {
                try name(d.summary);
                try self.walk(d.children, depth + 1, in_form);
            },
            .link => |l| try self.link(l),
            .form => |f| {
                if (in_form) return error.NestedForm;
                try local(f.action);
                try self.walk(f.children, depth + 1, true);
            },
            .textarea => |f| try self.field(f.id, f.label, f.name, in_form),
            .input => |f| {
                try self.field(f.id, f.label, f.name, in_form);
                if (f.value.len > max_value_bytes) return error.ValueTooLong;
                try checkText(f.value);
                if (std.mem.findAny(u8, f.value, "\r\n") != null) return error.InvalidValue;
            },
            .select => |f| {
                try self.field(f.id, f.label, f.name, in_form);
                for (f.options, 0..) |option, i| {
                    if (option.value.len > max_value_bytes) return error.ValueTooLong;
                    try checkText(option.value);
                    // Edits identify an option by its submitted value.
                    for (f.options[0..i]) |prior| {
                        if (std.mem.eql(u8, prior.value, option.value)) return error.DuplicateOption;
                    }
                    try checkText(option.label);
                }
            },
            .checkbox => |f| {
                try self.field(f.id, f.label, f.name, in_form);
                if (f.value.len > max_value_bytes) return error.ValueTooLong;
                try name(f.value);
            },
            .submit => |b| {
                if (!in_form) return error.MissingForm;
                try self.add(b.id, b.label);
                try name(b.name);
                try checkText(b.value);
            },
        };
    }
};

/// Preserve route case for navigation, but never write two pages to the
/// same file when deploying the static fallback on case-insensitive hosts.
pub fn staticName(path: Text) Text {
    return if (std.mem.eql(u8, path, "/")) "index.html" else if (path.len > 0) path[1..] else "";
}

pub fn validateStatic(app: App) !void {
    try validate(app);
    for (app.pages, 0..) |page, i| {
        const output = staticName(page.path);
        if (!std.mem.endsWith(u8, output, ".html") or std.ascii.startsWithIgnoreCase(output, "_burin/")) return error.ExpectedStaticHtmlPath;
        for (app.pages[0..i]) |prior| {
            const other = staticName(prior.path);
            const n = @min(other.len, output.len);
            if (!std.ascii.eqlIgnoreCase(other[0..n], output[0..n])) continue;
            if (other.len == output.len or (if (other.len > n) other[n] else output[n]) == '/') return error.DuplicatePage;
        }
    }
}

pub fn validate(app: App) !void {
    try name(app.name);
    for (app.styles) |rule| try validStyle(rule.style);
    if (app.pages.len == 0) return error.MissingPage;
    var c = Check{ .app = app };
    for (app.navigation) |l| try c.link(l);
    for (app.pages, 0..) |p, i| {
        try local(p.path);
        try name(p.title);
        if (pageFor(app, p.path) != i or std.mem.eql(u8, p.path, "/index.html")) return error.DuplicatePage;
        try c.walk(p.children, 0, false);
    }
    try c.walk(app.panel, 0, false);
}

const Control = struct { node: Node, form: ?Form = null };
fn find(nodes: []const Node, id: u32, form: ?Form) ?Control {
    for (nodes) |n| switch (n) {
        .styled => |s| if (find(s.child[0..1], id, form)) |hit| return hit,
        .card, .column, .row => |children| if (find(children, id, form)) |hit| return hit,
        .disclosure => |d| if (find(d.children, id, form)) |hit| return hit,
        .form => |f| if (find(f.children, id, f)) |hit| return hit,
        .link => |l| if (l.id == id) return .{ .node = n },
        .textarea => |f| if (f.id == id) return .{ .node = n, .form = form },
        .input => |f| if (f.id == id) return .{ .node = n, .form = form },
        .select => |f| if (f.id == id) return .{ .node = n, .form = form },
        .checkbox => |f| if (f.id == id) return .{ .node = n, .form = form },
        .submit => |b| if (b.id == id) return .{ .node = n, .form = form },
        else => {},
    };
    return null;
}

/// A single select initially uses its last selected option, or its first
/// option when none is selected, matching the HTML single-select default.
fn selectedValue(f: Select) Text {
    var result: Text = if (f.options.len == 0) "" else f.options[0].value;
    for (f.options) |option| if (option.selected) {
        result = option.value;
    };
    return result;
}

const Entry = struct { id: u32 = 0, len: usize = 0, text: [max_value_bytes]u8 = undefined };

/// Bind a state to a validated application. IDs, not positions, own edits.
/// Initial values remain in declarations; entries contain only edits.
pub const State = struct {
    page: usize = 0,
    focus: u32 = 0,
    entries: [max_fields]Entry = @splat(.{}),

    pub fn value(self: *const State, id: u32) Text {
        return self.edited(id) orelse "";
    }
    pub fn edited(self: *const State, id: u32) ?Text {
        if (id == 0) return null;
        for (&self.entries) |*e| if (e.id == id) return e.text[0..e.len];
        return null;
    }
    /// Value used for rendering and submission, including declared defaults.
    pub fn fieldValue(self: *const State, node: Node) Text {
        return switch (node) {
            .textarea => |f| self.value(f.id),
            .input => |f| self.edited(f.id) orelse f.value,
            .select => |f| self.edited(f.id) orelse selectedValue(f),
            .checkbox => |f| self.edited(f.id) orelse if (f.checked) f.value else "",
            else => "",
        };
    }
    pub fn currentValue(self: *const State, app: App, id: u32) Text {
        const hit = self.visible(app, id) orelse return "";
        return self.fieldValue(hit.node);
    }
    pub fn isChoice(self: *const State, app: App, id: u32) bool {
        const hit = self.visible(app, id) orelse return false;
        return hit.node == .checkbox or hit.node == .select;
    }
    fn visible(self: *const State, app: App, id: u32) ?Control {
        if (self.page >= app.pages.len or id == 0) return null;
        for (app.navigation) |l| if (l.id == id) return .{ .node = .{ .link = l } };
        return find(app.pages[self.page].children, id, null) orelse find(app.panel, id, null);
    }
    pub fn edit(self: *State, app: App, id: u32, text: Text) !void {
        const hit = self.visible(app, id) orelse return error.UnknownControl;
        switch (hit.node) {
            .textarea, .input, .select, .checkbox => {},
            else => return error.NotEditable,
        }
        if (text.len > max_value_bytes) return error.ValueTooLong;
        try checkText(text);
        if (hit.node == .input and std.mem.findAny(u8, text, "\r\n") != null) return error.InvalidValue;
        if (hit.node == .select) {
            for (hit.node.select.options) |option| {
                if (std.mem.eql(u8, option.value, text)) break;
            } else return error.InvalidValue;
        }
        if (hit.node == .checkbox and text.len != 0 and
            !std.mem.eql(u8, text, hit.node.checkbox.value)) return error.InvalidValue;
        for (&self.entries) |*e| {
            if (e.id != 0 and e.id != id) continue;
            @memmove(e.text[0..text.len], text);
            e.id = id;
            e.len = text.len;
            self.focus = id;
            return;
        }
        return error.TooManyFields;
    }
    fn required(self: *const State, nodes: []const Node) ?u32 {
        for (nodes) |n| switch (n) {
            .styled => |s| if (self.required(s.child[0..1])) |hit| return hit,
            .textarea => |f| if (f.required and self.value(f.id).len == 0) return f.id,
            .input => |f| if (f.required and (self.edited(f.id) orelse f.value).len == 0) return f.id,
            .select => |f| {
                // Only the first option can be the empty placeholder.
                if (f.required and (f.options.len == 0 or
                    (f.options[0].value.len == 0 and self.fieldValue(n).len == 0))) return f.id;
            },
            .checkbox => |f| {
                const checked = if (self.edited(f.id)) |v| v.len != 0 else f.checked;
                if (f.required and !checked) return f.id;
            },
            .card, .column, .row => |children| if (self.required(children)) |id| return id,
            .disclosure => |d| if (self.required(d.children)) |id| return id,
            else => {},
        };
        return null;
    }
    pub fn activate(self: *State, app: App, id: u32) !Effect {
        const hit = self.visible(app, id) orelse return error.UnknownControl;
        switch (hit.node) {
            .link => |l| {
                if (l.external) return .{ .external = l.path };
                self.page = pageFor(app, l.path) orelse return error.UnknownRoute;
                self.focus = 0;
                return .{ .navigate = l.path };
            },
            .select => |f| {
                const current = self.fieldValue(hit.node);
                for (f.options, 0..) |o, i| {
                    if (std.mem.eql(u8, o.value, current)) {
                        try self.edit(app, id, f.options[(i + 1) % f.options.len].value);
                        break;
                    }
                }
                return .none;
            },
            .textarea, .input => {
                self.focus = id;
                return .none;
            },
            .checkbox => |f| {
                const checked = if (self.edited(id)) |v| v.len != 0 else f.checked;
                try self.edit(app, id, if (checked) "" else f.value);
                return .none;
            },
            .submit => |b| {
                const form = hit.form orelse return error.MissingForm;
                if (b.validate) if (self.required(form.children)) |field| {
                    self.focus = field;
                    return error.Required;
                };
                self.focus = id;
                return .{ .submit = .{ .action = form.action, .button = b, .fields = form.children } };
            },
            else => return error.UnknownControl,
        }
    }
};

fn validStyle(s: Style) !void {
    if (s.font_size) |size| if (size == 0 or size > 512) return error.InvalidStyle;
    if (s.weight) |weight| if (weight == 0 or weight > 1000) return error.InvalidStyle;
    for ([_]?u16{ s.padding, s.gap, s.radius, s.border_width, s.min_height }) |size| if ((size orelse 0) > 8192) return error.InvalidStyle;
}

/// Copies the current style and borrows the node without allocating.
/// Keep child and its referenced data alive at stable addresses for as long
/// as the returned tree is used. Rewrap to apply a different style.
pub fn styledRuntime(style: Style, child: *const Node) Node {
    return .{ .styled = .{ .style = style, .child = child } };
}

/// A static child needs no caller-managed storage. Style may still vary per frame.
pub fn styled(style: Style, comptime node: Node) Node {
    const Static = struct {
        const child = node;
    };
    return styledRuntime(style, &Static.child);
}

pub const web = @import("component_html.zig");
pub const draw = @import("component_native.zig");
pub const input = @import("component_input.zig");
test {
    _ = web;
    _ = draw;
    _ = input;
}

test "optional client tokens compose with role rules and local styles" {
    const t = std.testing;
    if (@hasDecl(@This(), "Theme") or @hasField(App, "theme")) @compileError("select palettes in client code and pass optional tokens");
    if (@TypeOf(@as(App, undefined).tokens) != ?Tokens) @compileError("App.tokens must remain optional");
    var app: App = .{ .name = "Sample", .pages = &.{.{ .path = "/", .title = "Open", .children = &.{} }} };
    try validate(app);
    try t.expect(app.tokens == null);
    const base = resolve(app, .submit, .{});
    // Clients can map their own vocabulary and choose any number of palettes.
    const Brand = struct { mark: u32, sheet: u32 };
    const palettes = [_]Brand{
        .{ .mark = 0x112233ff, .sheet = 0xeeffffff },
        .{ .mark = 0x8899aaff, .sheet = 0x223344ff },
        .{ .mark = 0x772222ff, .sheet = 0xdeadbeff },
        .{ .mark = 0, .sheet = 0 },
    };
    for (palettes) |brand| {
        app.tokens = .{ .accent = brand.mark, .paper = brand.sheet };
        try t.expectEqual(brand.sheet, resolve(app, .app, .{}).background);
        try t.expectEqual(brand.mark, resolve(app, .submit, .{}).background);
        try t.expectEqual(brand.mark, app.tokens.?.focusColor());
        try t.expectEqual(base.foreground, resolve(app, .submit, .{}).foreground);
    }
    app.tokens = .{ .accent = 0x7a1100ff, .focus = 0x33aaffff };
    app.styles = &.{ .{ .role = .submit, .style = .{ .radius = 15, .background = 0x428e8eff } }, .{ .role = .submit, .style = .{ .radius = 11 } } };
    try t.expectEqual(@as(u32, 0x33aaffff), app.tokens.?.focusColor());
    try t.expectEqual(@as(u32, 0x428e8eff), resolve(app, .submit, .{}).background);
    const local_style = resolve(app, .submit, .{ .background = 0 });
    try t.expectEqual(@as(u16, 11), local_style.radius);
    try t.expectEqual(@as(u32, 0), local_style.background);
}

test "static generation rejects case aliases and file-directory collisions before writing" {
    const cases = [_][2]Text{ .{ "/", "/INDEX.html" }, .{ "/News.html", "/news.html" }, .{ "/news.html/details.html", "/News.html" }, .{ "/news.html", "/news.html/details.html" } };
    for (cases) |paths| {
        const pages = [_]Page{ .{ .path = paths[0], .title = "A", .children = &.{} }, .{ .path = paths[1], .title = "B", .children = &.{} } };
        const app: App = .{ .name = "Example", .pages = &pages };
        try validate(app);
        try std.testing.expectError(error.DuplicatePage, validateStatic(app));
    }
}

test "new roles append to existing tags and compose style defaults" {
    const t = std.testing;
    try t.expectEqual(@as(u32, 15), @backingInt(Role.submit));
    try t.expectEqual(@as(u32, 16), @backingInt(Role.input));
    try t.expectEqual(@as(u32, 21), @backingInt(Role.status));
    try t.expectEqual(@as(usize, 11), @as(usize, @backingInt(std.meta.activeTag(@as(Node, .{ .submit = .{ .id = 1, .label = "Save", .name = "save", .value = "" } })))));
    try t.expectEqual(@as(usize, 12), @as(usize, @backingInt(std.meta.activeTag(@as(Node, .{ .input = .{ .id = 1, .name = "name", .label = "Name" } })))));
    const app: App = .{
        .name = "Sample",
        .tokens = .{ .paper = 0x123456ff, .accent = 0xabcdef00, .panel = 0x556677ff },
        .styles = &.{.{ .role = .input, .style = .{ .radius = 9 } }},
        .pages = &.{.{ .path = "/", .title = "Open", .children = &.{} }},
    };
    for ([_]Role{ .input, .select }) |role| {
        const s = resolve(app, role, .{});
        try t.expectEqual(@as(u16, 44), s.min_height);
        try t.expectEqual(@as(u32, 0x123456ff), s.background);
        try t.expectEqual(@as(u32, 0xabcdef00), s.border);
    }
    try t.expectEqual(@as(u16, 9), resolve(app, .input, .{}).radius);
    try t.expectEqual(@as(u16, 2), resolve(app, .input, .{ .radius = 2 }).radius);
    try t.expectEqual(@as(u16, 44), resolve(app, .checkbox, .{}).min_height);
    try t.expectEqual(@as(u16, 10), resolve(app, .disclosure, .{}).gap);
    for ([_]Role{ .alert, .status }) |role| {
        try t.expectEqual(@as(u32, 0x556677ff), resolve(app, role, .{}).background);
        try t.expectEqual(@as(u32, 0), resolve(app, role, .{ .background = 0 }).background);
    }
}

test "declaration defaults and empty edits validate through nested disclosures" {
    const t = std.testing;
    const fields = [_]Node{
        styled(.{}, .{ .input = .{ .id = 1, .name = "email", .label = "Email", .kind = .email, .value = "a@example.com", .required = true } }),
        .{ .select = .{ .id = 2, .name = "choice", .label = "Choice", .options = &.{
            .{ .value = "", .label = "Choose" },
            .{ .value = "b", .label = "B", .selected = true },
        }, .required = true } },
        .{ .checkbox = .{ .id = 3, .name = "accept", .label = "Accept", .value = "yes", .checked = true, .required = true } },
        .{ .disclosure = .{ .summary = "Actions", .children = &.{
            .{ .submit = .{ .id = 4, .label = "Save", .name = "save", .value = "save" } },
            .{ .submit = .{ .id = 5, .label = "Draft", .name = "save", .value = "draft", .validate = false } },
        } } },
    };
    const children = [_]Node{.{ .form = .{ .action = "/save", .children = &.{.{ .disclosure = .{ .summary = "Details", .children = &fields } }} } }};
    const app: App = .{ .name = "Example", .pages = &.{.{ .path = "/", .title = "Home", .children = &children }} };
    try validate(app);
    var state: State = .{};
    try t.expect(state.edited(0) == null);
    for ([_]u32{ 1, 2, 3 }) |id| {
        try t.expect(state.edited(id) == null);
        try t.expectEqualStrings("", state.value(id));
    }
    const initial = try state.activate(app, 4);
    try t.expect(initial == .submit);
    try t.expectEqualStrings("/save", initial.submit.action);
    try t.expectEqual(children[0].form.children.ptr, initial.submit.fields.ptr);
    try t.expect((try state.activate(app, 1)) == .none);
    try t.expectEqual(@as(u32, 1), state.focus);
    try t.expect(state.edited(1) == null);
    try state.edit(app, 1, "");
    try t.expectEqualStrings("", state.edited(1).?);
    try t.expectError(error.Required, state.activate(app, 4));
    try t.expectEqual(@as(u32, 1), state.focus);
    try t.expect((try state.activate(app, 5)) == .submit);
    try state.edit(app, 1, "b@example.com");
    try state.edit(app, 2, "");
    try t.expectError(error.Required, state.activate(app, 4));
    try t.expectEqual(@as(u32, 2), state.focus);
    try t.expectError(error.InvalidValue, state.edit(app, 2, "missing"));
    try t.expectError(error.InvalidValue, state.edit(app, 1, "two\nlines"));
    _ = try state.activate(app, 2);
    try t.expectEqualStrings("b", state.currentValue(app, 2));
    try t.expect((try state.activate(app, 3)) == .none);
    try t.expectEqualStrings("", state.edited(3).?);
    try t.expectError(error.Required, state.activate(app, 4));
    try t.expectEqual(@as(u32, 3), state.focus);
    _ = try state.activate(app, 3);
    try t.expectEqualStrings("yes", state.value(3));
    try t.expect((try state.activate(app, 4)) == .submit);
    try t.expectError(error.InvalidValue, state.edit(app, 3, "on"));
    try t.expectEqualStrings("yes", state.value(3));
    try t.expectError(error.NotEditable, state.edit(app, 4, "save"));
    try t.expectError(error.UnknownControl, state.edit(app, 99, ""));
    try t.expectError(error.InvalidText, state.edit(app, 1, "\xff"));
    const too_long: [max_value_bytes + 1]u8 = @splat('a');
    try t.expectError(error.ValueTooLong, state.edit(app, 1, &too_long));
    try t.expectEqualStrings("b@example.com", state.value(1));
}

test "select defaults use declared selection or first option" {
    const t = std.testing;
    const options = [_]Option{
        .{ .value = "first", .label = "First" },
        .{ .value = "second", .label = "Second", .selected = true },
        .{ .value = "last", .label = "Last", .selected = true },
    };
    var field: Select = .{ .id = 1, .name = "choice", .label = "Choice", .options = &options, .required = true };
    try t.expectEqualStrings("last", selectedValue(field));
    field.options = options[0..1];
    try t.expectEqualStrings("first", selectedValue(field));
    var state: State = .{};
    try t.expect(state.required(&.{.{ .select = field }}) == null);
    field.options = &.{};
    try t.expectEqualStrings("", selectedValue(field));
    try t.expectEqual(@as(?u32, 1), state.required(&.{.{ .select = field }}));
}

test "validation covers new text and controls inside disclosures" {
    const t = std.testing;
    const invalid = [_]Node{
        .{ .input = .{ .id = 1, .name = "input", .label = "Input", .value = "\x00" } },
        .{ .select = .{ .id = 1, .name = "select", .label = "Select", .options = &.{.{ .value = "\xff", .label = "Option" }} } },
        .{ .select = .{ .id = 1, .name = "select", .label = "Select", .options = &.{.{ .value = "ok", .label = "\x00" }} } },
        .{ .checkbox = .{ .id = 1, .name = "checkbox", .label = "Checkbox", .value = "\xff" } },
        .{ .alert = "\x00" },
        .{ .status = "\xff" },
        .{ .disclosure = .{ .summary = "\xff", .children = &.{} } },
    };
    for (invalid) |node| {
        const nodes = [_]Node{node};
        const children = [_]Node{.{ .form = .{ .action = "/save", .children = &.{.{ .disclosure = .{ .summary = "Details", .children = &nodes } }} } }};
        const app: App = .{ .name = "Example", .pages = &.{.{ .path = "/", .title = "Home", .children = &children }} };
        try t.expectError(error.InvalidText, validate(app));
    }
    const controls = [_]Node{
        .{ .input = .{ .id = 1, .name = "input", .label = "Input" } },
        .{ .select = .{ .id = 2, .name = "select", .label = "Select", .options = &.{} } },
        .{ .checkbox = .{ .id = 3, .name = "checkbox", .label = "Checkbox" } },
        .{ .submit = .{ .id = 4, .label = "Save", .name = "save", .value = "" } },
    };
    for (controls) |node| {
        const nodes = [_]Node{node};
        const children = [_]Node{.{ .disclosure = .{ .summary = "Details", .children = &nodes } }};
        const app: App = .{ .name = "Example", .pages = &.{.{ .path = "/", .title = "Home", .children = &children }} };
        try t.expectError(error.MissingForm, validate(app));
    }
    const nested: App = .{ .name = "Example", .pages = &.{.{ .path = "/", .title = "Home", .children = &.{
        .{ .form = .{ .action = "/save", .children = &.{
            .{ .disclosure = .{ .summary = "Details", .children = &.{
                .{ .form = .{ .action = "/nested", .children = &.{} } },
            } } },
        } } },
    } }} };
    try t.expectError(error.NestedForm, validate(nested));
}

test "new fields share global IDs and field capacity" {
    const t = std.testing;
    var nodes: [max_fields + 1]Node = undefined;
    for (&nodes, 0..) |*node, i| {
        const id: u32 = @intCast(i + 1);
        node.* = switch (i % 3) {
            0 => .{ .input = .{ .id = id, .name = "input", .label = "Input" } },
            1 => .{ .select = .{ .id = id, .name = "select", .label = "Select", .options = &.{} } },
            else => .{ .checkbox = .{ .id = id, .name = "checkbox", .label = "Checkbox" } },
        };
    }
    const children = [_]Node{.{ .form = .{ .action = "/save", .children = &nodes } }};
    const app: App = .{ .name = "Example", .pages = &.{.{ .path = "/", .title = "Home", .children = &children }} };
    try t.expectError(error.TooManyFields, validate(app));
    nodes[1] = .{ .select = .{ .id = 1, .name = "select", .label = "Select", .options = &.{} } };
    try t.expectError(error.InvalidId, validate(app));
    nodes[1] = .{ .select = .{ .id = 0, .name = "select", .label = "Select", .options = &.{} } };
    try t.expectError(error.InvalidId, validate(app));
}

test "host state finds panel fields and preserves edits across navigation" {
    const t = std.testing;
    const app: App = .{
        .name = "Example",
        .navigation = &.{
            .{ .id = 10, .label = "Home", .path = "/" },
            .{ .id = 11, .label = "Next", .path = "/next.html" },
        },
        .pages = &.{
            .{ .path = "/", .title = "Home", .children = &.{
                .{ .form = .{ .action = "/save", .children = &.{
                    .{ .input = .{ .id = 1, .name = "query", .label = "Query", .kind = .search } },
                } } },
            } },
            .{ .path = "/next.html", .title = "Next", .children = &.{} },
        },
        .panel = &.{
            .{ .disclosure = .{ .summary = "Preferences", .children = &.{
                .{ .form = .{ .action = "/preferences", .children = &.{
                    .{ .checkbox = .{ .id = 2, .name = "enabled", .label = "Enabled" } },
                } } },
            } } },
        },
    };
    try validate(app);
    var state: State = .{};
    try state.edit(app, 1, "query");
    _ = try state.activate(app, 11);
    try t.expectEqual(@as(u32, 0), state.focus);
    try t.expectError(error.UnknownControl, state.edit(app, 1, "hidden"));
    _ = try state.activate(app, 2);
    try t.expectEqualStrings("on", state.value(2));
    _ = try state.activate(app, 10);
    try t.expectEqualStrings("query", state.value(1));
    try t.expectEqualStrings("on", state.value(2));
}

test "choice values are distinct and fit the native edit buffer" {
    const t = std.testing;
    const bytes: [max_value_bytes + 1]u8 = @splat('x');
    var options = [_]Option{
        .{ .value = "a", .label = "A" },
        .{ .value = "b", .label = "B" },
        .{ .value = "a", .label = "Again" },
    };
    var controls = [_]Node{
        .{ .select = .{ .id = 1, .name = "choice", .label = "Choice", .options = &options } },
        .{ .checkbox = .{ .id = 2, .name = "box", .label = "Box", .value = &bytes } },
    };
    const app: App = .{ .name = "Choices", .pages = &.{.{ .path = "/", .title = "Home", .children = &.{.{ .form = .{ .action = "/save", .children = &controls } }} }} };
    try t.expectError(error.DuplicateOption, validate(app));
    options[2].value = &bytes;
    try t.expectError(error.ValueTooLong, validate(app));
    options[2].value = bytes[0..max_value_bytes];
    try t.expectError(error.ValueTooLong, validate(app));
    controls[1].checkbox.value = bytes[0..max_value_bytes];
    try validate(app);
    var state: State = .{};
    _ = try state.activate(app, 1);
    _ = try state.activate(app, 1);
    _ = try state.activate(app, 2);
    try t.expectEqual(max_value_bytes, state.value(1).len);
    try t.expectEqual(max_value_bytes, state.value(2).len);
}

test "single line defaults fit the native edit buffer" {
    const bytes: [max_value_bytes + 2]u8 = @splat('x');
    var fields = [_]Node{.{ .input = .{ .id = 1, .label = "Name", .name = "name", .value = &bytes } }};
    const app: App = .{ .name = "Profile", .pages = &.{.{ .path = "/", .title = "Home", .children = &.{.{ .form = .{ .action = "/save", .children = &fields } }} }} };
    try std.testing.expectError(error.ValueTooLong, validate(app));
    fields[0].input.value = bytes[0..max_value_bytes];
    try validate(app);
    var state: State = .{};
    try state.edit(app, 1, state.currentValue(app, 1)[0 .. max_value_bytes - 1]);
    try std.testing.expectEqual(max_value_bytes - 1, state.value(1).len);
}
