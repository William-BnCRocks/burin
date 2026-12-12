const std = @import("std");
const html = @import("html.zig");
const ui = @import("components.zig");
const Writer = std.Io.Writer;
const Text = []const u8;

pub fn document(app: ui.App, state: *const ui.State, out: *Writer) !void {
    try ui.validate(app);
    if (state.page >= app.pages.len) return error.NativeRoute;
    const page = app.pages[state.page];
    const doc: html.Document = .{
        .title = page.title,
        .navigation = true,
        .stylesheet = "/_burin/components.css",
    };
    try doc.begin(out);
    try out.writeAll("<div class=\"burin\">");
    if (app.show_name or app.navigation.len != 0) {
        try out.writeAll("<header>");
        if (app.show_name) try element(out, .{ .node = .{ .text = app.name } }, "b", app.name);
        if (app.navigation.len != 0) {
            try out.writeAll("<nav>");
            for (app.navigation) |item| try link(out, item);
            try out.writeAll("</nav>");
        }
        try out.writeAll("</header>");
    }
    try out.writeAll("<div class=\"workspace\"><main data-burin-view>");
    var cursor = Cursor{ .scope = state.page };
    try nodes(out, page.children, state, &cursor);
    try out.writeAll("</main>");
    if (app.panel.len != 0) {
        try out.writeAll("<aside>");
        var panel_cursor = Cursor{ .scope = app.pages.len };
        try nodes(out, app.panel, state, &panel_cursor);
        try out.writeAll("</aside>");
    }
    try out.writeAll("</div></div>");
    try doc.end(out);
}

/// Only main is replaced on navigation. The persistent panel keeps its live controls.
pub fn view(app: ui.App, route: Text, out: *Writer) !Text {
    try ui.validate(app);
    const index = ui.pageFor(app, route) orelse return error.NativeRoute;
    const page = app.pages[index];
    var cursor = Cursor{ .scope = index };
    try nodes(out, page.children, null, &cursor);
    return page.title;
}

fn nodes(out: *Writer, children: []const ui.Node, state: ?*const ui.State, cursor: *Cursor) Writer.Error!void {
    for (children) |child| {
        const item = cursor.next(child);
        switch (item.node) {
            .styled => unreachable,
            .heading => |s| try element(out, item, "h1", s),
            .title => |s| try element(out, item, "h2", s),
            .text => |s| try element(out, item, "p", s),
            .caption => |s| try element(out, item, "small", s),
            .card => |items| {
                try out.writeAll("<article");
                try item.attributeStyle(out);
                try out.writeAll(">");
                try nodes(out, items, state, cursor);
                try out.writeAll("</article>");
            },
            inline .row, .column => |items, tag| {
                try out.writeAll("<div class=\"" ++ @tagName(tag) ++ "\"");
                try item.attributeStyle(out);
                try out.writeAll(">");
                try nodes(out, items, state, cursor);
                try out.writeAll("</div>");
            },
            .link => |l| try link(out, l),
            .form => |form| {
                try out.writeAll("<form method=\"post\"");
                try item.attributeStyle(out);
                try attribute(out, "action", form.action);
                cursor.forms += 1;
                try out.print(" data-burin-nav data-burin-form=\"{d}-{d}\">", .{ cursor.scope, cursor.forms });
                try nodes(out, form.children, state, cursor);
                try out.writeAll("</form>");
            },
            .textarea => |field| {
                try out.writeAll("<label>");
                try escape(out, if (field.label.len == 0) field.name else field.label);
                try out.writeAll("<textarea");
                try item.attributeStyle(out);
                try identity(out, field.id);
                try attribute(out, "name", field.name);
                if (field.required) try out.writeAll(" required");
                try out.writeAll(">");
                const value = if (state) |s| s.value(field.id) else "";
                // The HTML parser discards the first normalized newline in a textarea.
                if (value.len != 0 and (value[0] == '\n' or value[0] == '\r')) try out.writeAll("\n");
                try escape(out, value);
                try out.writeAll("</textarea></label>");
            },
            .submit => |button| {
                try out.writeAll("<button type=\"submit\"");
                try item.attributeStyle(out);
                try identity(out, button.id);
                try attribute(out, "name", button.name);
                try attribute(out, "value", button.value);
                if (!button.validate) try out.writeAll(" formnovalidate");
                try out.writeAll(">");
                try escape(out, button.label);
                try out.writeAll("</button>");
            },
        }
    }
}

fn link(out: *Writer, item: ui.Link) !void {
    try out.writeAll("<a");
    try attribute(out, "href", item.path);
    try identity(out, item.id);
    try out.writeAll(if (item.external) " data-burin-reload>" else " data-burin-nav>");
    try escape(out, item.label);
    try out.writeAll("</a>");
}

fn identity(out: *Writer, id: u32) !void {
    try out.print(" data-burin-id=\"{d}\"", .{id});
}

fn element(out: *Writer, item: Item, comptime tag: Text, value: Text) !void {
    try out.writeAll("<" ++ tag);
    try item.attributeStyle(out);
    try out.writeAll(">");
    try escape(out, value);
    try out.writeAll("</" ++ tag ++ ">");
}

fn attribute(out: *Writer, comptime name: Text, value: Text) !void {
    try out.writeAll(" " ++ name ++ "=\"");
    try escape(out, value);
    try out.writeAll("\"");
}

fn escape(out: *Writer, value: Text) !void {
    var start: usize = 0;
    for (value, 0..) |byte, i| {
        const entity: Text = switch (byte) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            '\'' => "&#39;",
            else => continue,
        };
        try out.writeAll(value[start..i]);
        try out.writeAll(entity);
        start = i + 1;
    }
    try out.writeAll(value[start..]);
}

test "document and routed view share escaped main content and keep the shell separate" {
    const app: ui.App = .{
        .name = "A&B",
        .tokens = .{ .paper = 0x0c0914ff },
        .navigation = &.{
            .{ .id = 1, .path = "/", .label = "Home" },
            .{ .id = 2, .path = "https://example.org/other.html?a=1&b=2", .label = "<Other>", .external = true },
        },
        .pages = &.{.{ .path = "/", .title = "A < B", .children = &.{
            .{ .heading = "A < B" },
            .{ .column = &.{.{ .row = &.{.{ .card = &.{
                .{ .caption = "C" }, .{ .title = "D" }, .{ .text = "E & F" },
            } }} }} },
        } }},
        .panel = &.{ .{ .title = "Tools" }, .{ .form = .{
            .action = "/save",
            .children = &.{
                .{ .textarea = .{ .id = 3, .name = "notes", .label = "Notes", .required = true } },
                .{ .row = &.{
                    .{ .submit = .{ .id = 4, .label = "Skip", .name = "choice", .value = "skip", .validate = false } },
                    .{ .submit = .{ .id = 5, .label = "Save", .name = "choice", .value = "save" } },
                } },
            },
        } } },
    };
    var state: ui.State = .{};
    try state.edit(app, 3, "\n</textarea>&");
    var buf: [4096]u8 = undefined;
    var out = Writer.fixed(&buf);
    try document(app, &state, &out);
    const content = "<h1>A &lt; B</h1><div class=\"column\"><div class=\"row\"><article><small>C</small><h2>D</h2><p>E &amp; F</p></article></div></div>";
    for ([_]Text{
        "<title>A &lt; B</title>",
        "class=\"burin\"><header><b>A&amp;B</b><nav>",
        "data-burin-id=\"1\" data-burin-nav>Home",
        "href=\"https://example.org/other.html?a=1&amp;b=2\" data-burin-id=\"2\" data-burin-reload>&lt;Other&gt;",
        "<main data-burin-view>" ++ content ++ "</main><aside>",
        "<form method=\"post\" action=\"/save\" data-burin-nav data-burin-form=\"1-1\">",
        "<textarea data-burin-id=\"3\" name=\"notes\" required>\n\n&lt;/textarea&gt;&amp;</textarea>",
        "data-burin-id=\"4\" name=\"choice\" value=\"skip\" formnovalidate>Skip",
        "data-burin-id=\"5\" name=\"choice\" value=\"save\">Save",
    }) |part| try std.testing.expect(std.mem.find(u8, out.buffered(), part) != null);

    out = Writer.fixed(&buf);
    try std.testing.expectError(error.NativeRoute, view(app, "/missing", &out));
    try std.testing.expectEqualStrings("A < B", try view(app, "/?q=1", &out));
    try std.testing.expectEqualStrings(content, out.buffered());
}

test "control attributes are escaped even when rendered independently" {
    var buf: [512]u8 = undefined;
    var out = Writer.fixed(&buf);
    var cursor = Cursor{ .scope = 0 };
    try nodes(&out, &.{.{ .submit = .{ .id = 7, .name = "a\"", .value = "'&", .label = "<go>" } }}, null, &cursor);
    try std.testing.expectEqualStrings(
        \\<button type="submit" data-burin-id="7" name="a&quot;" value="&#39;&amp;">&lt;go&gt;</button>
    , out.buffered());
}

// A page has its own preorder sequence so a view never needs to render earlier
// pages to reproduce the stylesheet's selectors. The panel uses the last scope.
const Cursor = struct {
    scope: usize,
    ordinal: usize = 0,
    forms: usize = 0,

    fn next(self: *Cursor, child: ui.Node) Item {
        var item: Item = .{ .node = child };
        if (child == .styled) {
            self.ordinal += 1;
            item.key = self.*;
            while (item.node == .styled) {
                const wrapper = item.node.styled;
                item.style = wrapper.style.overlay(item.style);
                item.node = wrapper.child.*;
            }
        }
        return item;
    }
};

const Item = struct {
    node: ui.Node,
    key: ?Cursor = null,
    style: ui.Style = .{},

    fn attributeStyle(self: Item, out: *Writer) !void {
        if (self.key) |key| {
            try out.writeAll(" ");
            try keyAttribute(out, key);
        }
    }
};

fn keyAttribute(out: *Writer, key: Cursor) !void {
    try out.print("data-burin-style=\"{d}-{d}\"", .{ key.scope, key.ordinal });
}

pub fn stylesheet(app: ui.App, out: *Writer) !void {
    try ui.validate(app);
    try out.writeAll(@embedFile("components.css"));
    const palette = app.tokens orelse ui.Tokens{};
    try out.print(".burin :focus-visible{{outline-color:#{x:0>8};}}\n", .{palette.focusColor()});
    inline for (.{
        .{ ui.Role.app, ".burin" },            .{ ui.Role.nav, ".burin nav" },
        .{ ui.Role.page, ".burin main" },      .{ ui.Role.panel, ".burin aside" },
        .{ ui.Role.column, ".burin .column" }, .{ ui.Role.row, ".burin .row" },
        .{ ui.Role.card, ".burin article" },   .{ ui.Role.heading, ".burin h1" },
        .{ ui.Role.title, ".burin h2" },       .{ ui.Role.text, ".burin p" },
        .{ ui.Role.caption, ".burin small" },  .{ ui.Role.link, ".burin a" },
        .{ ui.Role.form, ".burin form" },      .{ ui.Role.textarea, ".burin textarea" },
        .{ ui.Role.submit, ".burin button" },
    }) |entry| {
        try out.writeAll(entry[1]);
        try declarations(out, entry[0], ui.resolve(app, entry[0], .{}));
    }
    for (app.navigation) |l| try linkStyle(app, out, l, .{});
    for (app.pages, 0..) |page, index| {
        var cursor = Cursor{ .scope = index };
        try styles(app, out, page.children, &cursor);
    }
    var panel_cursor = Cursor{ .scope = app.pages.len };
    try styles(app, out, app.panel, &panel_cursor);
}

fn styles(app: ui.App, out: *Writer, children: []const ui.Node, cursor: *Cursor) Writer.Error!void {
    for (children) |child| {
        const item = cursor.next(child);
        if (item.node == .link) {
            try linkStyle(app, out, item.node.link, item.style);
            continue;
        }
        if (item.key) |key| {
            const role: ui.Role = switch (item.node) {
                .styled => unreachable,
                inline else => |_, tag| @field(ui.Role, @tagName(tag)),
            };
            try out.writeAll(".burin [");
            try keyAttribute(out, key);
            try out.writeAll("]");
            try declarations(out, role, ui.resolve(app, role, item.style));
        }
        switch (item.node) {
            .row, .column, .card => |items| try styles(app, out, items, cursor),
            .form => |form| try styles(app, out, form.children, cursor),
            else => {},
        }
    }
}

fn linkStyle(app: ui.App, out: *Writer, l: ui.Link, overrides: ui.Style) !void {
    const style = l.style.overlay(overrides);
    if (std.meta.eql(style, ui.Style{})) return;
    try out.print(".burin [data-burin-id=\"{d}\"]", .{l.id});
    try declarations(out, .link, ui.resolve(app, .link, style));
}

fn declarations(out: *Writer, role: ui.Role, r: ui.Resolved) !void {
    try out.print("{{color:#{x:0>8};background-color:#{x:0>8};border:{d}px solid #{x:0>8};", .{
        r.foreground, r.background, r.border_width, r.border,
    });
    try out.print("font-size:{d}px;font-weight:{d};padding:{d}px;gap:{d}px;border-radius:{d}px;min-height:{d}px;text-align:{s};", .{
        r.font_size, r.weight, r.padding, r.gap, r.radius, r.min_height, @tagName(r.alignment),
    });
    switch (role) {
        .row, .nav, .link => try out.print("justify-content:{s};", .{@tagName(r.alignment)}),
        else => {},
    }
    try out.writeAll("}\n");
}

test "external stylesheet covers every route, merged links and individual controls" {
    const app: ui.App = .{
        .name = "Sample",
        .styles = &.{.{ .role = .heading, .style = .{ .weight = 800 } }},
        .navigation = &.{.{ .id = 1, .path = "/", .label = "Home", .style = .{ .foreground = 0x001122ff } }},
        .pages = &.{
            .{ .path = "/", .title = "Home", .children = &.{
                ui.styled(.{ .foreground = 0x01020304 }, .{ .heading = "First" }),
            } },
            .{ .path = "/next", .title = "Next", .children = &.{
                .{ .card = &.{
                    ui.styled(.{ .foreground = 0x111111ff }, .{ .heading = "Second" }),
                    ui.styled(.{ .foreground = 0x223344ff }, .{ .link = .{
                        .id = 2,
                        .path = "/",
                        .label = "Return",
                        .style = .{ .background = 0xabcdef80, .foreground = 0xffffffff },
                    } }),
                } },
            } },
        },
        .panel = &.{.{ .form = .{ .action = "/save", .children = &.{
            ui.styled(.{ .foreground = 0x56789aff }, .{ .textarea = .{ .id = 3, .name = "q", .label = "Q" } }),
            .{ .row = &.{ui.styled(.{ .foreground = 0x987654ff }, .{ .submit = .{ .id = 4, .name = "action", .value = "go", .label = "Go" } })} },
        } } }},
    };
    var buf: [16384]u8 = undefined;
    var out = Writer.fixed(&buf);
    try stylesheet(app, &out);
    for ([_]Text{
        ".burin [data-burin-id=\"1\"]{color:#001122ff;",
        ".burin [data-burin-style=\"0-1\"]{color:#01020304;",
        ".burin [data-burin-style=\"1-1\"]{color:#111111ff;",
        ".burin [data-burin-id=\"2\"]{color:#223344ff;background-color:#abcdef80;",
        ".burin [data-burin-style=\"2-1\"]{color:#56789aff;",
        ".burin [data-burin-style=\"2-2\"]{color:#987654ff;",
        "font-size:32px;font-weight:800;",
    }) |part| try std.testing.expect(std.mem.find(u8, out.buffered(), part) != null);

    out = Writer.fixed(&buf);
    try document(app, &.{ .page = 1 }, &out);
    for ([_]Text{
        "href=\"/_burin/components.css\"",
        "<h1 data-burin-style=\"1-1\">Second</h1>",
        "<textarea data-burin-style=\"2-1\" data-burin-id=\"3\"",
        "<button type=\"submit\" data-burin-style=\"2-2\" data-burin-id=\"4\"",
    }) |part| try std.testing.expect(std.mem.find(u8, out.buffered(), part) != null);
    try std.testing.expect(std.mem.find(u8, out.buffered(), " style=") == null);
    out = Writer.fixed(&buf);
    _ = try view(app, "/next?q=1", &out);
    try std.testing.expect(std.mem.startsWith(u8, out.buffered(), "<article><h1 data-burin-style=\"1-1\">Second</h1><a "));
}

test "invalid styles fail before stylesheet output" {
    var buf: [16]u8 = undefined;
    var out = Writer.fixed(&buf);
    try std.testing.expectError(error.InvalidStyle, stylesheet(.{
        .name = "Test",
        .navigation = &.{},
        .pages = &.{.{ .path = "/", .title = "Home", .children = &.{} }},
        .styles = &.{.{ .role = .text, .style = .{ .font_size = 0 } }},
    }, &out));
    try std.testing.expectEqual(0, out.buffered().len);
}

test "runtime styling borrows dynamic content, copies overrides and validates them" {
    const t = std.testing;
    var child: ui.Node = .{ .title = "First" };
    var style: ui.Style = .{
        .foreground = 0x111122ff,
        .background = 0xaabbccff,
        .border = 0x445566ff,
        .border_width = 2,
        .radius = 17,
        .padding = 8,
        .alignment = .end,
    };
    var widgets = [_]ui.Node{ ui.styledRuntime(style, &child), ui.styled(style, .{ .text = "Static" }) };
    const app: ui.App = .{ .name = "Runtime", .styles = &.{.{ .role = .title, .style = .{ .radius = 3, .weight = 700 } }}, .pages = &.{.{ .path = "/", .title = "Page", .children = &widgets }} };
    child = .{ .title = "After & before" };
    style.radius = 0;
    var buf: [16384]u8 = undefined;
    var out = Writer.fixed(&buf);
    _ = try view(app, "/", &out);
    try t.expect(std.mem.find(u8, out.buffered(), "After &amp; before") != null);
    out = Writer.fixed(&buf);
    try stylesheet(app, &out);
    try t.expectEqual(2, std.mem.count(u8, out.buffered(), "color:#111122ff;background-color:#aabbccff;border:2px solid #445566ff;"));
    try t.expectEqual(2, std.mem.count(u8, out.buffered(), "padding:8px;gap:0px;border-radius:17px;min-height:0px;text-align:end;"));
    widgets[0] = ui.styledRuntime(style, &child);
    out = Writer.fixed(&buf);
    try stylesheet(app, &out);
    try t.expect(std.mem.find(u8, out.buffered(), "font-weight:700;padding:8px;gap:0px;border-radius:0px;") != null);
    widgets[0] = ui.styledRuntime(.{ .padding = 8193 }, &child);
    try t.expectError(error.InvalidStyle, ui.validate(app));
}
