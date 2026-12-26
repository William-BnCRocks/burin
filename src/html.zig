const std = @import("std");
const Writer = std.Io.Writer;

const audio_path = "/_burin/audio-v1.js";
const fragments_path = "/_burin/fragments-v1.js";
const navigation_path = "/_burin/navigation-v1.js";
const surface_path = "/_burin/surface-v1.js";

pub const Asset = struct {
    content_type: []const u8,
    body: []const u8,
};

/// Call only for GET requests, passing the unmodified request target.
pub fn navigationAsset(path: []const u8) ?Asset {
    if (std.mem.eql(u8, path, audio_path)) return .{ .content_type = "text/javascript; charset=utf-8", .body = @embedFile("audio.js") };
    if (std.mem.eql(u8, path, fragments_path)) return .{ .content_type = "text/javascript; charset=utf-8", .body = @embedFile("fragments.js") };
    if (std.mem.eql(u8, path, surface_path)) return .{ .content_type = "text/javascript; charset=utf-8", .body = @embedFile("surface.js") };
    if (!std.mem.eql(u8, path, navigation_path)) return null;
    return .{ .content_type = "text/javascript; charset=utf-8", .body = @embedFile("navigation.js") };
}

pub const Document = struct {
    title: []const u8,
    stylesheet: ?[]const u8 = null,
    navigation: bool = false,
    fragments: bool = false,
    /// Host script for embedded pages and browser actions.
    surface: bool = false,
    audio: bool = false,
    /// Copy and toggle buttons. Without `navigation` its script serves only them.
    controls: bool = false,

    pub fn begin(self: Document, out: *Writer) !void {
        try self.openHead(out);
        try self.openBody(out);
    }

    /// Everything before `openBody`, which leaves room for more head content.
    pub fn openHead(self: Document, out: *Writer) !void {
        try out.writeAll(
            \\<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>
        );
        try escape(out, self.title);
        try out.writeAll("</title>");
        if (self.stylesheet) |href| {
            try out.writeAll("<link rel=\"stylesheet\"");
            try attribute(out, "href", href);
            try out.writeAll(">");
        }
        if (self.navigation) try out.writeAll("<script defer src=\"" ++ navigation_path ++ "\"></script>") else if (self.controls)
            try out.writeAll("<script defer src=\"" ++ navigation_path ++ "\" data-burin-controls></script>");
        if (self.fragments) try out.writeAll("<script defer src=\"" ++ fragments_path ++ "\"></script>");
        if (self.surface) try out.writeAll("<script defer src=\"" ++ surface_path ++ "\"></script>");
        if (self.audio) try out.writeAll("<script defer src=\"" ++ audio_path ++ "\"></script>");
    }

    pub fn openBody(_: Document, out: *Writer) !void {
        try out.writeAll("</head><body>");
    }

    pub fn end(_: Document, out: *Writer) !void {
        try out.writeAll("</body></html>");
    }
};

pub const Option = struct {
    value: []const u8,
    label: []const u8,
};

pub const Control = struct {
    name: []const u8,
    label: []const u8 = "",
    /// An empty checkbox value omits the attribute so a checked box submits "on".
    value: []const u8 = "",
    required: bool = false,
    checked: bool = false,
    options: []const Option = &.{},
};

pub const Field = union(enum) {
    text: Control,
    email: Control,
    password: Control,
    hidden: Control,
    checkbox: Control,
    select: Control,
    textarea: Control,

    fn control(self: Field) Control {
        return switch (self) {
            inline else => |c| c,
        };
    }

    fn write(self: Field, w: *Writer) !void {
        const c = self.control();
        if (self != .hidden) {
            try w.writeAll("<label>");
            try escape(w, if (c.label.len == 0) c.name else c.label);
        }
        switch (self) {
            .select => try w.writeAll("<select"),
            .textarea => try w.writeAll("<textarea"),
            else => {
                try w.writeAll("<input");
                try attribute(w, "type", @tagName(self));
            },
        }
        try attribute(w, "name", c.name);
        if (c.required and self != .hidden) try w.writeAll(" required");
        switch (self) {
            .select => {
                try w.writeAll(">");
                var selected = false;
                for (c.options) |option| {
                    try w.writeAll("<option");
                    try attribute(w, "value", option.value);
                    if (!selected and std.mem.eql(u8, option.value, c.value)) {
                        try w.writeAll(" selected");
                        selected = true;
                    }
                    try w.writeAll(">");
                    try escape(w, option.label);
                    try w.writeAll("</option>");
                }
                try w.writeAll("</select>");
            },
            .textarea => {
                try w.writeAll(">");
                // HTML normalizes CR and CRLF to LF before dropping the first LF.
                if (c.value.len != 0 and (c.value[0] == '\n' or c.value[0] == '\r'))
                    try w.writeAll("\n");
                try escape(w, c.value);
                try w.writeAll("</textarea>");
            },
            else => {
                if (self != .password and (self != .checkbox or c.value.len != 0))
                    try attribute(w, "value", c.value);
                if (self == .checkbox and c.checked) try w.writeAll(" checked");
                try w.writeAll(">");
            },
        }
        if (self != .hidden) try w.writeAll("</label>");
    }
};

pub const Submit = struct {
    name: []const u8,
    value: []const u8,
    label: []const u8,
    formnovalidate: bool = false,
};

pub const Form = struct {
    action: []const u8,
    fields: []const Field,
    submits: []const Submit,
    fragment: ?[]const u8 = null,
    navigation: bool = false,

    pub fn write(self: Form, w: *std.Io.Writer) !void {
        try validateAction(self.action);
        if (self.fragment) |id| {
            if (self.navigation) return error.AmbiguousNavigation;
            try validateFragment(id);
        }
        for (self.fields) |field| {
            if (field.control().name.len == 0) return error.InvalidName;
        }
        for (self.submits) |submit| {
            if (submit.name.len == 0) return error.InvalidName;
        }

        try w.writeAll("<form method=\"post\"");
        try attribute(w, "action", self.action);
        if (self.navigation) try w.writeAll(" data-burin-nav");
        if (self.fragment) |id| try attribute(w, "data-burin-fragment", id);
        try w.writeAll(">");
        for (self.fields) |field| try field.write(w);
        for (self.submits) |submit| {
            try w.writeAll("<button type=\"submit\"");
            try attribute(w, "name", submit.name);
            try attribute(w, "value", submit.value);
            if (submit.formnovalidate) try w.writeAll(" formnovalidate");
            try w.writeAll(">");
            try escape(w, submit.label);
            try w.writeAll("</button>");
        }
        try w.writeAll("</form>");
    }
};

fn validateAction(action: []const u8) !void {
    if (!std.mem.startsWith(u8, action, "/") or
        std.mem.find(u8, action, "//") != null) return error.InvalidAction;
    for (action) |byte| {
        if (byte == '\\' or byte <= ' ' or byte == 0x7f) return error.InvalidAction;
    }
}

fn validateFragment(id: []const u8) !void {
    if (id.len == 0) return error.InvalidFragment;
    for (id) |byte| {
        if (byte <= ' ' or byte == 0x7f) return error.InvalidFragment;
    }
}

/// Use the same stable ID on the original page and its replacement.
/// Links remain ordinary full-page links without progressive enhancement.
pub const Fragment = struct {
    id: []const u8,

    pub fn begin(self: Fragment, w: *Writer) !void {
        try validateFragment(self.id);
        try w.writeAll("<div");
        try attribute(w, "id", self.id);
        try w.writeAll(" data-burin-region>");
    }

    pub fn end(_: Fragment, w: *Writer) !void {
        try w.writeAll("</div>");
    }

    pub fn link(self: Fragment, w: *Writer, href: []const u8, label: []const u8) !void {
        try validateFragment(self.id);
        try validateAction(href);
        try w.writeAll("<a");
        try attribute(w, "href", href);
        try attribute(w, "data-burin-fragment", self.id);
        try w.writeAll(">");
        try escape(w, label);
        try w.writeAll("</a>");
    }
};

pub const ResponseBlock = union(enum) {
    options: OptionCards,

    pub fn write(self: ResponseBlock, w: *Writer) !void {
        switch (self) {
            inline else => |block| try block.write(w),
        }
    }
};

pub const OptionCard = struct {
    key: []const u8,
    label: []const u8,
    summary: []const u8 = "",
    recommended: bool = false,
};

/// Each POST contains exactly one selected key. Immediate mode uses the
/// submitter's name and value. Radio mode allows keyboard navigation before
/// explicit confirmation. Recommendations never select or submit a choice.
pub const OptionCards = struct {
    action: []const u8,
    prompt: []const u8,
    options: []const OptionCard,
    name: []const u8 = "option",
    mode: enum { immediate, radio } = .immediate,
    submit_label: []const u8 = "Submit choice",
    hidden: []const struct { name: []const u8, value: []const u8 } = &.{},
    note: ?Control = null,
    fragment: ?[]const u8 = null,

    pub fn validate(self: OptionCards) !void {
        try validateAction(self.action);
        if (self.fragment) |id| try validateFragment(id);
        if (self.name.len == 0) return error.InvalidName;
        if (self.prompt.len == 0 or (self.mode == .radio and self.submit_label.len == 0)) return error.InvalidLabel;
        if (self.options.len == 0) return error.EmptyOptions;
        for (self.options, 0..) |card, i| {
            if (card.key.len == 0 or std.mem.findAny(u8, card.key, "\r\n\x00") != null) return error.InvalidKey;
            if (card.label.len == 0) return error.InvalidLabel;
            for (self.options[0..i]) |prior| {
                if (std.mem.eql(u8, prior.key, card.key)) return error.DuplicateKey;
            }
        }
        if (self.note) |note| {
            if (note.name.len == 0 or std.mem.eql(u8, note.name, self.name)) return error.InvalidName;
        }
        for (self.hidden) |field| {
            if (field.name.len == 0 or std.mem.eql(u8, field.name, self.name)) return error.InvalidName;
            if (self.note) |note| {
                if (std.mem.eql(u8, field.name, note.name)) return error.InvalidName;
            }
        }
    }

    pub fn write(self: OptionCards, w: *Writer) !void {
        try self.validate();
        try w.writeAll("<form method=\"post\"");
        try attribute(w, "action", self.action);
        if (self.fragment) |id| try attribute(w, "data-burin-fragment", id);
        try w.writeAll(" data-burin-options>");
        for (self.hidden) |field| {
            const hidden: Field = .{ .hidden = .{ .name = field.name, .value = field.value } };
            try hidden.write(w);
        }
        try w.writeAll("<fieldset><legend>");
        try escape(w, self.prompt);
        try w.writeAll("</legend>");
        if (self.note) |note| try (Field{ .textarea = note }).write(w);
        for (self.options) |card| {
            try w.writeAll(if (self.mode == .radio)
                "<label data-burin-option><input type=\"radio\" required"
            else
                "<button data-burin-option type=\"submit\"");
            try attribute(w, "name", self.name);
            try attribute(w, "value", card.key);
            try w.writeAll("><strong>");
            try escape(w, card.label);
            try w.writeAll("</strong>");
            if (card.recommended) try w.writeAll(" <span data-burin-recommended>Recommended</span>");
            if (card.summary.len > 0) {
                try w.writeAll(" <span data-burin-summary>");
                try escape(w, card.summary);
                try w.writeAll("</span>");
            }
            try w.writeAll(if (self.mode == .radio) "</label>" else "</button>");
        }
        try w.writeAll("</fieldset>");
        if (self.mode == .radio) {
            try w.writeAll("<button type=\"submit\">");
            try escape(w, self.submit_label);
            try w.writeAll("</button>");
        }
        try w.writeAll("</form>");
    }
};

fn attribute(w: *Writer, comptime name: []const u8, value: []const u8) !void {
    try w.writeAll(" " ++ name ++ "=\"");
    try escape(w, value);
    try w.writeAll("\"");
}

fn escape(w: *Writer, bytes: []const u8) !void {
    var start: usize = 0;
    for (bytes, 0..) |byte, i| {
        const entity: []const u8 = switch (byte) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            '\'' => "&#39;",
            else => continue,
        };
        try w.writeAll(bytes[start..i]);
        try w.writeAll(entity);
        start = i + 1;
    }
    try w.writeAll(bytes[start..]);
}

test "native inputs and submit buttons" {
    const form: Form = .{
        .action = "/save?a=1&b=2",
        .fields = &.{
            .{ .hidden = .{ .name = "id", .value = "1", .label = "ignored" } },
            .{ .text = .{ .name = "a\"", .label = "<A>", .value = "O'Brien" } },
            .{ .email = .{ .name = "mail", .required = true } },
            .{ .password = .{ .name = "pw", .value = "secret" } },
            .{ .checkbox = .{ .name = "ok", .value = "yes", .checked = true } },
        },
        .submits = &.{
            .{ .name = "do", .value = "save", .label = "Save" },
            .{ .name = "do", .value = "x\"", .label = "A&B", .formnovalidate = true },
        },
    };
    var buf: [1024]u8 = undefined;
    var w = Writer.fixed(&buf);
    try form.write(&w);
    try std.testing.expectEqualStrings(
        \\<form method="post" action="/save?a=1&amp;b=2"><input type="hidden" name="id" value="1">
    ++
        \\<label>&lt;A&gt;<input type="text" name="a&quot;" value="O&#39;Brien"></label>
    ++
        \\<label>mail<input type="email" name="mail" required value=""></label><label>pw<input type="password" name="pw"></label>
    ++
        \\<label>ok<input type="checkbox" name="ok" value="yes" checked></label>
    ++
        \\<button type="submit" name="do" value="save">Save</button><button type="submit" name="do" value="x&quot;" formnovalidate>A&amp;B</button></form>
    , w.buffered());
}

test "select matches the original value and textarea stays text" {
    const form: Form = .{
        .action = "/",
        .fields = &.{
            .{ .select = .{ .name = "s", .value = "&", .options = &.{
                .{ .value = "a", .label = "A" },
                .{ .value = "&", .label = "<B>" },
            } } },
            .{ .textarea = .{ .name = "t", .value = "\n</textarea>&" } },
        },
        .submits = &.{},
    };
    var buf: [512]u8 = undefined;
    var w = Writer.fixed(&buf);
    try form.write(&w);
    try std.testing.expectEqualStrings(
        \\<form method="post" action="/"><label>s<select name="s"><option value="a">A</option><option value="&amp;" selected>&lt;B&gt;</option></select></label><label>t<textarea name="t">
        \\
        \\&lt;/textarea&gt;&amp;</textarea></label></form>
    , w.buffered());
}

test "validation precedes output" {
    var buf: [512]u8 = undefined;
    var w = Writer.fixed(&buf);
    var form: Form = .{ .action = "/", .fields = &.{}, .submits = &.{} };
    for ([_][]const u8{ "", "save", "https://example.org", "//host", "/a//b", "/\\host", "/\t/host" }) |action| {
        form.action = action;
        try std.testing.expectError(error.InvalidAction, form.write(&w));
    }
    form.action = "/";
    form.fields = &.{.{ .text = .{ .name = "" } }};
    try std.testing.expectError(error.InvalidName, form.write(&w));
    form.fields = &.{};
    form.submits = &.{.{ .name = "", .value = "save", .label = "Save" }};
    try std.testing.expectError(error.InvalidName, form.write(&w));
    try std.testing.expectEqual(0, w.buffered().len);
}

test "textarea protects leading LF, CR and CRLF only" {
    inline for (.{ "\n", "\r", "\r\n", "", "a\n" }, .{ "\n", "\n", "\n", "", "" }) |prefix, padding| {
        var buf: [128]u8 = undefined;
        var w = Writer.fixed(&buf);
        const field: Field = .{ .textarea = .{ .name = "t", .value = prefix ++ "body" } };
        try field.write(&w);
        try std.testing.expectEqualStrings("<label>t<textarea name=\"t\">" ++ padding ++ prefix ++ "body</textarea></label>", w.buffered());
    }
}

test "checkbox uses native on unless given a nonempty value" {
    var buf: [256]u8 = undefined;
    var w = Writer.fixed(&buf);
    const fields = [_]Field{
        .{ .checkbox = .{ .name = "a", .checked = true } },
        .{ .checkbox = .{ .name = "b", .value = "" } },
        .{ .checkbox = .{ .name = "c", .value = "x&y" } },
    };
    for (fields) |field| try field.write(&w);
    try std.testing.expectEqualStrings(
        \\<label>a<input type="checkbox" name="a" checked></label><label>b<input type="checkbox" name="b"></label><label>c<input type="checkbox" name="c" value="x&amp;y"></label>
    , w.buffered());
}

test "documents escape titles and load navigation only on request" {
    for ([_]bool{ false, true }) |enabled| {
        var buf: [512]u8 = undefined;
        var out = Writer.fixed(&buf);
        var page: Document = .{ .title = "</title>&" };
        if (enabled) page.navigation = true;
        try page.begin(&out);
        try page.end(&out);
        const bytes = out.buffered();
        try std.testing.expect(std.mem.startsWith(u8, bytes, "<!doctype html>"));
        try std.testing.expect(std.mem.find(u8, bytes, "<title>&lt;/title&gt;&amp;</title>") != null);
        try std.testing.expect(std.mem.endsWith(u8, bytes, "</head><body></body></html>"));
        try std.testing.expectEqual(@as(usize, @intFromBool(enabled)), std.mem.count(u8, bytes, "<script"));
        if (enabled) try std.testing.expect(std.mem.find(u8, bytes,
            \\<script defer src="/_burin/navigation-v1.js"></script>
        ) != null);
    }
}

test "navigation asset matches the exact target" {
    const asset = navigationAsset("/_burin/navigation-v1.js").?;
    try std.testing.expectEqualStrings("text/javascript; charset=utf-8", asset.content_type);
    try std.testing.expectEqualStrings(@embedFile("navigation.js"), asset.body);
    try std.testing.expect(navigationAsset("/_burin/navigation-v1.js?x") == null);
    try std.testing.expect(navigationAsset("/_burin/navigation.js") == null);
}

test "form opts into navigation" {
    var buf: [128]u8 = undefined;
    var out = Writer.fixed(&buf);
    const form: Form = .{ .action = "/", .fields = &.{}, .submits = &.{}, .navigation = true };
    try form.write(&out);
    try std.testing.expectEqualStrings(
        \\<form method="post" action="/" data-burin-nav></form>
    , out.buffered());
}

fn ViewClient(comptime render: fn ([]const u8, *Writer) anyerror![]const u8, comptime capacity: usize) type {
    return struct {
        var route: [2048]u8 = undefined;
        var content: [capacity]u8 = undefined;
        var title: [512]u8 = undefined;
        var title_len: usize = 0;
        var status: enum { failed, native, rendered } = .failed;

        fn routePtr() callconv(.c) usize {
            return @intFromPtr(&route);
        }
        fn routeCap() callconv(.c) usize {
            return route.len;
        }
        fn bodyPtr() callconv(.c) usize {
            return @intFromPtr(&content);
        }
        fn titlePtr() callconv(.c) usize {
            return @intFromPtr(&title);
        }
        fn titleLen() callconv(.c) usize {
            return title_len;
        }
        fn viewOk() callconv(.c) u32 {
            return @intFromBool(status == .rendered);
        }
        fn viewNative() callconv(.c) u32 {
            return @intFromBool(status == .native);
        }
        fn view(len: usize) callconv(.c) usize {
            status = .failed;
            title_len = 0;
            if (len == 0 or len > route.len) return 0;
            var out = Writer.fixed(&content);
            const name = render(route[0..len], &out) catch |err| {
                if (err == error.NativeRoute) status = .native;
                return 0;
            };
            if (name.len > title.len) return 0;
            @memcpy(title[0..name.len], name);
            title_len = name.len;
            status = .rendered;
            return out.buffered().len;
        }
    };
}

/// Export a client-rendered view from a freestanding Zig application.
/// The callback gets the local path + query and writes trusted main content.
/// Return a title on success. Only error.NativeRoute sets view_native,
/// so a session can distinguish unsupported routes from failed renders.
/// render_view returns a byte count. view_ok disambiguates a successful
/// empty page from an error without adding a placeholder to the document.
pub fn exportViews(comptime render: fn ([]const u8, *Writer) anyerror![]const u8, comptime capacity: usize) void {
    const Client = ViewClient(render, capacity);
    @export(&Client.routePtr, .{ .name = "route_ptr" });
    @export(&Client.routeCap, .{ .name = "route_cap" });
    @export(&Client.bodyPtr, .{ .name = "body_ptr" });
    @export(&Client.titlePtr, .{ .name = "title_ptr" });
    @export(&Client.titleLen, .{ .name = "title_len" });
    @export(&Client.view, .{ .name = "render_view" });
    @export(&Client.viewOk, .{ .name = "view_ok" });
    @export(&Client.viewNative, .{ .name = "view_native" });
}

test "an empty client view succeeds and a failed render never reuses its status" {
    const Fixture = struct {
        fn render(path: []const u8, out: *Writer) ![]const u8 {
            switch (path[0]) {
                'e' => return "Empty",
                'b' => try out.writeAll("beyond capacity"),
                't' => return &@as([513]u8, @splat('x')),
                'v' => try out.writeAll("ok"),
                else => return error.NativeRoute,
            }
            return "Page";
        }
    };
    const Client = ViewClient(Fixture.render, 2);
    const t = std.testing;
    for ("?bt") |bad| {
        Client.route[0] = 'e';
        try t.expectEqual(0, Client.view(1));
        try t.expectEqual(1, Client.viewOk());
        try t.expectEqual(0, Client.viewNative());
        try t.expectEqualStrings("Empty", Client.title[0..Client.titleLen()]);
        Client.route[0] = bad;
        try t.expectEqual(0, Client.view(1));
        try t.expectEqual(0, Client.viewOk());
        try t.expectEqual(@as(u32, @intFromBool(bad == '?')), Client.viewNative());
        try t.expectEqual(0, Client.titleLen());
    }
    Client.route[0] = 'v';
    try t.expectEqual(2, Client.view(1));
    try t.expectEqual(1, Client.viewOk());
    try t.expectEqual(0, Client.viewNative());
    try t.expectEqualStrings("ok", &Client.content);
    try t.expectEqual(0, Client.view(0));
    try t.expectEqual(0, Client.viewOk());
    try t.expectEqual(0, Client.viewNative());
    Client.route[0] = '?';
    try t.expectEqual(0, Client.view(1));
    try t.expectEqual(1, Client.viewNative());
    try t.expectEqual(0, Client.view(Client.routeCap() + 1));
    try t.expectEqual(0, Client.viewNative());
    try t.expectEqual(0, Client.viewOk());
}

test "response blocks escape app data and submit exactly one immediate choice" {
    const block: ResponseBlock = .{ .options = .{
        .action = "/reply?x=1&y=2",
        .prompt = "Select <one>",
        .fragment = "thread",
        .hidden = &.{.{ .name = "thread", .value = "a&b" }},
        .note = .{ .name = "note", .label = "Note", .value = "</textarea>" },
        .options = &.{
            .{ .key = "a\"", .label = "A & B", .summary = "<fast>", .recommended = true },
            .{ .key = "c", .label = "C" },
        },
    } };
    var buf: [1024]u8 = undefined;
    var w = Writer.fixed(&buf);
    try block.write(&w);
    try std.testing.expectEqualStrings(
        \\<form method="post" action="/reply?x=1&amp;y=2" data-burin-fragment="thread" data-burin-options><input type="hidden" name="thread" value="a&amp;b"><fieldset><legend>Select &lt;one&gt;</legend><label>Note<textarea name="note">&lt;/textarea&gt;</textarea></label><button data-burin-option type="submit" name="option" value="a&quot;"><strong>A &amp; B</strong> <span data-burin-recommended>Recommended</span> <span data-burin-summary>&lt;fast&gt;</span></button><button data-burin-option type="submit" name="option" value="c"><strong>C</strong></button></fieldset></form>
    , w.buffered());
}

test "radio cards require a deliberate choice and have one unnamed submit" {
    const cards: OptionCards = .{
        .action = "/pick",
        .prompt = "Pick",
        .mode = .radio,
        .name = "choice",
        .submit_label = "Save & continue",
        .options = &.{ .{ .key = "1", .label = "One", .recommended = true }, .{ .key = "2", .label = "Two" } },
    };
    var buf: [1024]u8 = undefined;
    var w = Writer.fixed(&buf);
    try cards.write(&w);
    const bytes = w.buffered();
    try std.testing.expectEqual(2, std.mem.count(u8, bytes, "<label data-burin-option><input type=\"radio\" required name=\"choice\""));
    try std.testing.expectEqual(1, std.mem.count(u8, bytes, "<button"));
    try std.testing.expect(std.mem.endsWith(u8, bytes, "<button type=\"submit\">Save &amp; continue</button></form>"));
    inline for (.{ " checked", "<textarea", "data-burin-fragment", "<script" }) |absent|
        try std.testing.expect(std.mem.find(u8, bytes, absent) == null);
}

test "response and fragment validation cannot leave partial markup" {
    var buf: [512]u8 = undefined;
    var out = Writer.fixed(&buf);
    const option: OptionCard = .{ .key = "x", .label = "X" };
    var cards: OptionCards = .{ .action = "/", .prompt = "Pick", .options = &.{} };
    try std.testing.expectError(error.EmptyOptions, cards.write(&out));
    cards.options = &.{ option, option };
    try std.testing.expectError(error.DuplicateKey, cards.write(&out));
    cards.options = &.{.{ .key = "a\rb", .label = "X" }};
    try std.testing.expectError(error.InvalidKey, cards.write(&out));
    cards.options = &.{option};
    cards.hidden = &.{.{ .name = "option", .value = "duplicate" }};
    try std.testing.expectError(error.InvalidName, cards.write(&out));
    cards.hidden = &.{};
    cards.note = .{ .name = "option" };
    try std.testing.expectError(error.InvalidName, cards.write(&out));
    cards.note = null;
    cards.fragment = "bad id";
    try std.testing.expectError(error.InvalidFragment, cards.write(&out));
    cards.action = "//external";
    try std.testing.expectError(error.InvalidAction, cards.write(&out));
    const form: Form = .{ .action = "/", .fields = &.{}, .submits = &.{}, .navigation = true, .fragment = "thread" };
    try std.testing.expectError(error.AmbiguousNavigation, form.write(&out));
    try std.testing.expectError(error.InvalidFragment, (Fragment{ .id = "" }).begin(&out));
    try std.testing.expectError(error.InvalidAction, (Fragment{ .id = "thread" }).link(&out, "javascript:foo()", "Next"));
    try std.testing.expectEqual(0, out.buffered().len);
}

test "fragment assets, links and forms work independently of local views" {
    var buf: [1024]u8 = undefined;
    var out = Writer.fixed(&buf);
    try (Document{ .title = "Page", .fragments = true }).begin(&out);
    try std.testing.expectEqual(1, std.mem.count(u8, out.buffered(), "<script"));
    try std.testing.expect(std.mem.find(u8, out.buffered(), fragments_path) != null);
    const asset = navigationAsset(fragments_path).?;
    try std.testing.expectEqualStrings(@embedFile("fragments.js"), asset.body);
    try std.testing.expect(navigationAsset(fragments_path ++ "?q") == null);
    out.end = 0;
    const region: Fragment = .{ .id = "thread" };
    try region.begin(&out);
    try region.link(&out, "/?a&b", "A < B");
    try (Form{ .action = "/reply", .fields = &.{}, .submits = &.{}, .fragment = region.id }).write(&out);
    try region.end(&out);
    try std.testing.expectEqualStrings(
        \\<div id="thread" data-burin-region><a href="/?a&amp;b" data-burin-fragment="thread">A &lt; B</a><form method="post" action="/reply" data-burin-fragment="thread"></form></div>
    , out.buffered());
}

test "audio asset matches exact target and emits script only when enabled" {
    var buf: [1024]u8 = undefined;
    var out = Writer.fixed(&buf);
    try (Document{ .title = "Audio", .audio = false }).begin(&out);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, out.buffered(), "<script"));
    out.end = 0;
    try (Document{ .title = "Audio", .audio = true }).begin(&out);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.buffered(), "<script"));
    try std.testing.expect(std.mem.find(u8, out.buffered(), audio_path) != null);
    const asset = navigationAsset(audio_path).?;
    try std.testing.expectEqualStrings("text/javascript; charset=utf-8", asset.content_type);
    try std.testing.expectEqualStrings(@embedFile("audio.js"), asset.body);
    try std.testing.expect(navigationAsset(audio_path ++ "?x") == null);
}

test "a document without navigation marks the script of its buttons" {
    const marked = "<script defer src=\"" ++ navigation_path ++ "\" data-burin-controls></script>";
    for ([_]Document{ .{ .title = "A" }, .{ .title = "A", .controls = true }, .{ .title = "A", .controls = true, .navigation = true } }, [_]usize{ 0, 1, 1 }, [_]usize{ 0, 1, 0 }) |page, scripts, marks| {
        var buf: [512]u8 = undefined;
        var out = Writer.fixed(&buf);
        try page.begin(&out);
        try std.testing.expectEqual(scripts, std.mem.count(u8, out.buffered(), "<script"));
        try std.testing.expectEqual(marks, std.mem.count(u8, out.buffered(), marked));
    }
}
