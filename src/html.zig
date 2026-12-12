const std = @import("std");
const Writer = std.Io.Writer;

const navigation_path = "/_burin/navigation-v1.js";

pub const Asset = struct {
    content_type: []const u8,
    body: []const u8,
};

/// Call only for GET requests, passing the unmodified request target.
pub fn navigationAsset(path: []const u8) ?Asset {
    if (!std.mem.eql(u8, path, navigation_path)) return null;
    return .{ .content_type = "text/javascript; charset=utf-8", .body = @embedFile("navigation.js") };
}

pub const Document = struct {
    title: []const u8,
    stylesheet: ?[]const u8 = null,
    navigation: bool = false,

    pub fn begin(self: Document, out: *Writer) !void {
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
        if (self.navigation) try out.writeAll("<script defer src=\"" ++ navigation_path ++ "\"></script>");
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
    navigation: bool = false,

    pub fn write(self: Form, w: *std.Io.Writer) !void {
        if (!std.mem.startsWith(u8, self.action, "/") or
            std.mem.find(u8, self.action, "//") != null) return error.InvalidAction;
        for (self.action) |byte| {
            if (byte == '\\' or byte <= ' ' or byte == 0x7f) return error.InvalidAction;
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

/// Export a client-rendered view from a freestanding Zig application.
/// The callback gets the local path + query and writes trusted main content.
/// Return a title on success. Unknown routes or exhausted buffers stay native.
pub fn exportViews(comptime render: fn ([]const u8, *Writer) anyerror![]const u8, comptime capacity: usize) void {
    const Client = struct {
        var route: [2048]u8 = undefined;
        var content: [capacity]u8 = undefined;
        var title: [512]u8 = undefined;
        var title_len: usize = 0;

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
        fn view(len: usize) callconv(.c) usize {
            if (len == 0 or len > route.len) return 0;
            var out = Writer.fixed(&content);
            const name = render(route[0..len], &out) catch return 0;
            if (name.len > title.len) return 0;
            @memcpy(title[0..name.len], name);
            title_len = name.len;
            return out.buffered().len;
        }
    };
    @export(&Client.routePtr, .{ .name = "route_ptr" });
    @export(&Client.routeCap, .{ .name = "route_cap" });
    @export(&Client.bodyPtr, .{ .name = "body_ptr" });
    @export(&Client.titlePtr, .{ .name = "title_ptr" });
    @export(&Client.titleLen, .{ .name = "title_len" });
    @export(&Client.view, .{ .name = "render_view" });
}
