const std = @import("std");
const html = @import("html.zig");
const ui = @import("components.zig");
const Writer = std.Io.Writer;
const Text = []const u8;

/// Where a document gets the output of `stylesheet`. Selectors count the
/// nodes of one app, so a server that builds a different app per page needs
/// a path per app, or `.embedded`.
pub const Styles = union(enum) {
    /// Root-relative path that serves this app's stylesheet.
    linked: Text,
    /// Writes the stylesheet into the document. Needs a content security
    /// policy that allows inline styles.
    embedded,
};

const shared_styles = "/_burin/components.css";

/// Order matters: a browser prefers the first of two.
pub const ColorScheme = enum {
    light,
    dark,
    light_dark,
    dark_light,

    fn content(self: ColorScheme) Text {
        return switch (self) {
            .light => "light",
            .dark => "dark",
            .light_dark => "light dark",
            .dark_light => "dark light",
        };
    }
};

/// Script-free by default. Enable only when serving the Burin navigation and Wasm assets.
/// A page with an embed or its actions always links a small host script, and an
/// app with a copy or toggle action links the navigation script on every page.
/// Without `navigation` that script serves only those buttons and needs no Wasm.
/// Serve both through `html.navigationAsset`. Other pages never mention them.
pub const DocumentOptions = struct {
    navigation: bool = false,
    session: bool = false,
    fragments: bool = false,
    audio: bool = false,
    /// For session or command navigation, hash the exact served _burin/views.wasm bytes.
    /// Omitting the digest keeps the static HTML fallback and disables client activation.
    wasm_sha256: ?[32]u8 = null,
    styles: Styles = .{ .linked = shared_styles },
    /// Icon of the page: a root-relative path or an https:// address.
    icon: ?Text = null,
    /// Color schemes the page supports, for form controls and scroll bars.
    color_scheme: ?ColorScheme = null,
    /// Color for the browser's own bars, as an opaque 0xRRGGBBAA.
    theme_color: ?u32 = null,

    /// Fails before any output.
    fn check(self: DocumentOptions) !void {
        if (self.navigation and self.fragments) return error.ConflictingRouters;
        if (self.icon) |address| try ui.sharedAsset(address);
        if (self.theme_color) |color| if (color & 0xff != 0xff) return error.InvalidThemeColor;
    }

    fn head(self: DocumentOptions, out: *Writer) !void {
        if (self.color_scheme) |scheme| {
            try out.writeAll("<meta name=\"color-scheme\"");
            try attribute(out, "content", scheme.content());
            try out.writeAll(">");
        }
        if (self.theme_color) |color| try out.print("<meta name=\"theme-color\" content=\"#{x:0>6}\">", .{color >> 8});
        if (self.icon) |address| {
            try out.writeAll("<link rel=\"icon\"");
            try attribute(out, "href", address);
            try out.writeAll(">");
        }
    }
};

fn usesControls(app: ui.App) bool {
    return for (app.pages) |page| {
        if (ui.usesControls(page.children)) break true;
    } else ui.usesControls(app.panel);
}

/// For apps with commands, use documentWithOptions and supply wasm_sha256
/// to enable client navigation and shortcuts. See examples/commands.md.
pub fn document(app: ui.App, state: *const ui.State, out: *Writer) !void {
    try documentWithOptions(app, state, out, .{ .navigation = true });
}

pub fn documentWithOptions(app: ui.App, state: *const ui.State, out: *Writer, options: DocumentOptions) !void {
    try ui.validate(app);
    if (state.page >= app.pages.len) return error.NativeRoute;
    const page = app.pages[state.page];
    try options.check();
    const surface = ui.usesSurface(page.children) or ui.usesSurface(app.panel);
    // A local update replaces the workspace, which would reload the embed.
    if (surface and options.session) return error.SurfaceInSession;
    const linked: ?Text = if (options.styles == .linked) options.styles.linked else null;
    if (linked) |path| try ui.local(path);
    const shared = linked != null and std.mem.eql(u8, linked.?, shared_styles);
    const doc: html.Document = .{
        .title = page.title,
        .navigation = options.navigation,
        .fragments = options.fragments,
        .surface = surface,
        .audio = options.audio,
        // A visit or fragment can bring a button to a page that had none.
        .controls = usesControls(app),
        .stylesheet = if (shared) shared_styles else null,
    };
    try doc.openHead(out);
    try options.head(out);
    // The marker lets a client update find a stylesheet at another address.
    if (!shared) if (linked) |path| {
        try out.writeAll("<link rel=\"stylesheet\" data-burin-styles");
        try attribute(out, "href", path);
        try out.writeAll(">");
    } else {
        try out.writeAll("<style data-burin-styles>");
        try writeStylesheet(app, out, surface);
        try out.writeAll("</style>");
    };
    try doc.openBody(out);
    try out.writeAll("<div class=\"burin\"");
    if (options.session) try out.writeAll(" data-burin-session");
    if (app.commands.len != 0) try out.writeAll(" data-burin-command-ui");
    if (options.wasm_sha256) |digest| {
        var encoded: [44]u8 = undefined;
        try out.print(" data-burin-wasm=\"sha256-{s}\"", .{std.base64.standard.Encoder.encode(&encoded, &digest)});
    }
    try out.writeAll(">");
    try workspace(app, state, out, options);
    try out.writeAll("</div>");
    try doc.end(out);
}

/// Contents of the mounted component root, including the persistent panel.
pub fn workspace(app: ui.App, state: *const ui.State, out: *Writer, options: DocumentOptions) !void {
    const page = app.pages[state.page];
    if (options.session and (ui.usesSurface(page.children) or ui.usesSurface(app.panel))) return error.SurfaceInSession;
    // Apps author every visible control. These legacy fields are plain content.
    if (app.show_name) try element(out, .{ .node = .{ .text = app.name } }, "p", app.name);
    if (app.navigation.len != 0) {
        try out.writeAll("<nav>");
        for (app.navigation) |item| try link(out, item, options.navigation);
        try out.writeAll("</nav>");
    }
    try out.writeAll(if (options.fragments) "<div class=\"workspace\"><main>" else "<div class=\"workspace\"><main data-burin-view>");
    var cursor = Cursor{ .scope = state.page, .navigation = options.navigation, .session = options.session };
    try nodes(out, page.children, state, &cursor);
    try out.writeAll("</main>");
    if (app.panel.len != 0) {
        try out.writeAll("<aside>");
        var panel_cursor = Cursor{ .scope = app.pages.len, .navigation = options.navigation, .session = options.session };
        try nodes(out, app.panel, state, &panel_cursor);
        try out.writeAll("</aside>");
    }
    try out.writeAll("</div>");
}

/// Clear even editors behind closed disclosures or outside the viewport.
pub fn clearPasswords(app: ui.App, state: *ui.State) void {
    const find = @import("component_control.zig").find;
    for (&state.entries) |*entry| {
        if (entry.id == 0) continue;
        const hit = find(app.pages[state.page].children, entry.id, null, null, null) orelse
            find(app.panel, entry.id, null, null, null) orelse continue;
        if (hit.node == .input and hit.node.input.kind == .password) {
            @memset(&entry.text, 0);
            entry.len = 0;
        }
    }
}

/// Only main is replaced on navigation. The persistent panel keeps its live controls.
/// A page with an embed or an action needs its own document, so it is a native
/// route: the router visits it as an ordinary link.
pub fn view(app: ui.App, route: Text, out: *Writer) !Text {
    return viewWithState(app, route, out, null);
}

pub fn viewWithState(app: ui.App, route: Text, out: *Writer, state: ?*const ui.State) !Text {
    try ui.validate(app);
    const index = ui.pageFor(app, route) orelse return error.NativeRoute;
    const page = app.pages[index];
    if (ui.usesSurface(page.children) or ui.usesSurface(app.panel)) return error.NativeRoute;
    var cursor = Cursor{ .scope = index };
    try nodes(out, page.children, state, &cursor);
    return page.title;
}

fn nodes(out: *Writer, children: []const ui.Node, state: ?*const ui.State, cursor: *Cursor) Writer.Error!void {
    for (children) |child| {
        const item = cursor.next(child);
        switch (item.node) {
            .styled => unreachable,
            .hidden => |f| {
                try out.writeAll("<input type=\"hidden\"");
                try attribute(out, "name", f.name);
                try attribute(out, "value", f.value);
                try out.writeAll(">");
            },
            .fragment => |f| {
                try out.writeAll("<section data-burin-region");
                try attribute(out, "id", f.id);
                try item.attributeStyle(out);
                try out.writeAll(">");
                try nodes(out, f.children, state, cursor);
                try out.writeAll("</section>");
            },
            .divider => {
                try out.writeAll("<hr");
                try item.attributeStyle(out);
                try out.writeAll(">");
            },
            .badge => |v| {
                try out.writeAll("<span class=\"badge\"");
                try item.attributeStyle(out);
                try out.writeAll(">");
                try escape(out, v);
                try out.writeAll("</span>");
            },
            inline .list, .list_row => |items, tag| {
                try out.writeAll(if (tag == .list) "<div class=\"column list\" role=\"list\"" else "<div class=\"row list-row\" role=\"listitem\"");
                try item.attributeStyle(out);
                try out.writeAll(">");
                try nodes(out, items, state, cursor);
                try out.writeAll("</div>");
            },
            .heading => |s| try element(out, item, "h1", s),
            .title => |s| try element(out, item, "h2", s),
            .text => |s| try element(out, item, "p", s),
            .image => |img| try media(out, item, img),
            .figure => |fig| {
                try out.writeAll("<figure>");
                try media(out, item, fig.image);
                if (fig.caption.len != 0) {
                    try out.writeAll("<figcaption>");
                    try escape(out, fig.caption);
                    try out.writeAll("</figcaption>");
                }
                try out.writeAll("</figure>");
            },
            .audio => |aud| try audioNode(out, item, aud),
            .audio_deck => |deck| try audioDeckNode(out, item, deck),
            .video => |v| try videoNode(out, item, v),
            .code => |c| {
                // Long lines scroll, which the keyboard needs focus for.
                try out.writeAll("<pre data-burin-code");
                try item.attributeStyle(out);
                try out.writeAll(" tabindex=\"0\"");
                if (c.label.len != 0) {
                    try out.writeAll(" role=\"region\"");
                    try attribute(out, "aria-label", c.label);
                }
                try out.writeAll("><code>");
                try escape(out, c.text);
                try out.writeAll("</code></pre>");
            },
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
                const slides = if (item.layout) |layout| layout.slides else null;
                if (slides) |projection| {
                    try attribute(out, "data-burin-layer", @tagName(projection));
                    if (projection == .clock) try out.print(" data-burin-clock=\"{d},{d}\"", .{ projection.clock.count, projection.clock.interval_ms });
                }
                try out.writeAll(">");
                if (slides != null and slides.? == .dots) {
                    for (items, 0..) |label, index| {
                        _ = cursor.next(label);
                        try out.writeAll("<span>");
                        // Alternate two native targets so selecting the last manually
                        // chosen slide again after an automatic advance restarts it.
                        for (0..2) |bank| {
                            try out.print("<label><input type=\"radio\" data-burin-slide name=\"burin-slide\" value=\"{d}\"", .{index * 2 + bank});
                            try attribute(out, "aria-label", label.caption);
                            if (bank == 0 and slides.?.dots.initial != null and slides.?.dots.initial.? == index) try out.writeAll(" checked");
                            try out.writeAll("></label>");
                        }
                        try out.writeAll("</span>");
                    }
                } else try nodes(out, items, state, cursor);
                try out.writeAll("</div>");
            },
            .link => |l| try link(out, l, cursor.navigation),
            .form => |form| {
                try out.writeAll(if (form.method == .get) "<form method=\"get\"" else "<form method=\"post\"");
                if (form.fragment) |id| try attribute(out, "data-burin-fragment", id);
                try item.attributeStyle(out);
                try attribute(out, "action", form.action);
                cursor.forms += 1;
                if (cursor.navigation) try out.writeAll(" data-burin-nav");
                try out.print(" data-burin-form=\"{d}-{d}\">", .{ cursor.scope, cursor.forms });
                try nodes(out, form.children, state, cursor);
                try out.writeAll("</form>");
            },
            .textarea => |field| {
                try out.writeAll("<label>");
                try escape(out, if (field.label.len == 0) field.name else field.label);
                try out.writeAll("<textarea");
                if (field.placeholder.len != 0) try attribute(out, "placeholder", field.placeholder);
                try item.attributeStyle(out);
                try identity(out, field.id);
                try attribute(out, "name", field.name);
                if (field.required) try out.writeAll(" required");
                try out.writeAll(">");
                const value = if (state) |s| s.fieldValue(item.node) else field.value;
                // The HTML parser discards the first normalized newline in a textarea.
                if (value.len != 0 and (value[0] == '\n' or value[0] == '\r')) try out.writeAll("\n");
                try escape(out, value);
                try out.writeAll("</textarea></label>");
            },
            .embed => |frame| {
                try out.writeAll("<div data-burin-surface");
                try item.attributeStyle(out);
                try identity(out, frame.id);
                try out.writeAll("><iframe");
                try attribute(out, "title", frame.title);
                if (frame.forward_location) try attribute(out, "data-burin-src", frame.src) else try attribute(out, "src", frame.src);
                try out.writeAll(" allow=\"");
                inline for (@typeInfo(ui.Embed.Allow).@"struct".field_names, 0..) |feature, i| {
                    try out.writeAll((if (i == 0) "" else "; ") ++ feature);
                    try out.writeAll(if (@field(frame.allow, feature)) " &#39;self&#39;" else " &#39;none&#39;");
                }
                try out.writeAll("\"");
                if (frame.focus) try out.writeAll(" data-burin-focus");
                try out.writeAll("></iframe>");
                if (frame.forward_location) {
                    try out.writeAll("<noscript><a");
                    try attribute(out, "href", frame.src);
                    try out.writeAll(">");
                    try escape(out, frame.title);
                    try out.writeAll("</a></noscript>");
                }
                try out.writeAll("</div>");
            },
            // The host script reveals it where the browser supports it.
            .action => |button| {
                try out.writeAll("<button type=\"button\"");
                try item.attributeStyle(out);
                try identity(out, button.id);
                switch (button.does) {
                    .copy => |copy| try exactAttribute(out, "data-burin-copy", copy.text),
                    .toggle => |toggle| try out.print(" data-burin-toggle=\"{d}\" aria-expanded=\"false\"", .{toggle.disclosure}),
                    .fullscreen, .pointer_lock => {
                        try attribute(out, "data-burin-action", @tagName(button.does));
                        try out.print(" data-burin-target=\"{d}\"", .{button.embed().?});
                    },
                }
                if (button.active_label.len != 0) {
                    try attribute(out, "data-burin-active-label", button.active_label);
                    if (button.embed() == null) try attribute(out, "data-burin-label", button.label);
                }
                if (button.does == .fullscreen) {
                    try attribute(out, "data-burin-hint", button.does.fullscreen.hint);
                    try attribute(out, "data-burin-touch-hint", button.does.fullscreen.touch_hint);
                }
                if (button.embed() != null) try out.writeAll(" aria-pressed=\"false\"");
                if (!button.enabled) try out.writeAll(" disabled");
                if (button.embed() != null) try out.writeAll(" hidden");
                try out.writeAll(">");
                try escape(out, button.label);
                try out.writeAll("</button>");
            },
            // Navigation reveals it once the command UI can open.
            .palette_button => |button| {
                try out.writeAll("<button type=\"button\" data-burin-palette");
                try item.attributeStyle(out);
                try identity(out, button.id);
                try out.writeAll(" aria-haspopup=\"dialog\" hidden>");
                try escape(out, button.label);
                try out.writeAll("</button>");
            },
            .submit => |button| {
                try out.writeAll("<button type=\"submit\"");
                try item.attributeStyle(out);
                try identity(out, button.id);
                if (button.include_value) {
                    try attribute(out, "name", button.name);
                    try attribute(out, "value", button.value);
                }
                if (!button.validate) try out.writeAll(" formnovalidate");
                try out.writeAll(">");
                try escape(out, button.label);
                try out.writeAll("</button>");
            },
            .input => |field| {
                try out.writeAll("<label>");
                try escape(out, if (field.label.len == 0) field.name else field.label);
                try out.writeAll("<input");
                try attribute(out, "type", @tagName(field.kind));
                try item.attributeStyle(out);
                try identity(out, field.id);
                try attribute(out, "name", field.name);
                const edited = if (state) |s| s.edited(field.id) else null;
                if (field.kind != .password) {
                    try attribute(out, "value", edited orelse field.value);
                } else if (cursor.session and edited != null) {
                    try out.writeAll(" data-burin-edited");
                }
                if (field.required) try out.writeAll(" required");
                try out.writeAll("></label>");
            },
            .select => |field| {
                try out.writeAll("<label>");
                try escape(out, if (field.label.len == 0) field.name else field.label);
                try out.writeAll("<select");
                try item.attributeStyle(out);
                try identity(out, field.id);
                try attribute(out, "name", field.name);
                if (field.required) try out.writeAll(" required");
                // Native disabled would exempt a required select from validation.
                if (field.options.len == 0) try out.writeAll(if (field.required) " aria-disabled=\"true\" tabindex=\"-1\"" else " disabled");
                try out.writeAll(">");
                const edited = if (state) |s| s.edited(field.id) else null;
                for (field.options) |option| {
                    try out.writeAll("<option");
                    try attribute(out, "value", option.value);
                    const selected = if (edited) |value| std.mem.eql(u8, value, option.value) else option.selected;
                    if (selected) try out.writeAll(" selected");
                    try out.writeAll(">");
                    try escape(out, option.label);
                    try out.writeAll("</option>");
                }
                try out.writeAll("</select></label>");
            },
            .checkbox => |field| {
                try out.writeAll("<label><input type=\"checkbox\"");
                try item.attributeStyle(out);
                try identity(out, field.id);
                try attribute(out, "name", field.name);
                try attribute(out, "value", field.value);
                const edited = if (state) |s| s.edited(field.id) else null;
                const checked = if (edited) |value| value.len != 0 and std.mem.eql(u8, value, field.value) else field.checked;
                if (checked) try out.writeAll(" checked");
                if (field.required) try out.writeAll(" required");
                try out.writeAll(">");
                try escape(out, if (field.label.len == 0) field.name else field.label);
                try out.writeAll("</label>");
            },
            .disclosure => |disclosure| {
                // Native <details> toggles without script in every case. An
                // identified one starts from the state and its focusable
                // summary carries the ID, so a command activates it by click.
                try out.writeAll(if (disclosure.overlay) "<details data-burin-overlay" else "<details");
                try item.attributeStyle(out);
                const open = if (state) |s| s.isOpen(disclosure) else disclosure.open;
                if (open) try out.writeAll(" open");
                try out.writeAll("><summary");
                if (disclosure.id != 0) try identity(out, disclosure.id);
                try out.writeAll(">");
                try escape(out, disclosure.summary);
                try out.writeAll("</summary>");
                if (disclosure.overlay) {
                    try out.writeAll("<div data-burin-box role=\"dialog\" tabindex=\"-1\"");
                    try attribute(out, "aria-label", disclosure.summary);
                    try out.writeAll(">");
                }
                try nodes(out, disclosure.children, state, cursor);
                try out.writeAll(if (disclosure.overlay) "</div></details>" else "</details>");
            },
            inline .alert, .status => |value, tag| {
                try out.writeAll("<div role=\"" ++ @tagName(tag) ++ "\"");
                try item.attributeStyle(out);
                try out.writeAll(">");
                try escape(out, value);
                try out.writeAll("</div>");
            },
        }
    }
}

fn link(out: *Writer, item: ui.Link, navigation: bool) !void {
    try out.writeAll("<a href=\"");
    for (item.target()) |part| try escape(out, part);
    try out.writeAll("\"");
    try identity(out, item.id);
    if (item.active) try out.writeAll(" aria-current=\"page\"");
    if (navigation) try out.writeAll(if (item.external) " data-burin-reload" else " data-burin-nav");
    try out.writeAll(">");
    try escape(out, item.label);
    try out.writeAll("</a>");
}

fn identity(out: *Writer, id: u32) !void {
    try out.print(" data-burin-id=\"{d}\"", .{id});
}

fn media(out: *Writer, item: Item, img: ui.Image) !void {
    if (img.href) |href| {
        try out.writeAll("<a data-burin-media");
        try attribute(out, "href", href);
        try out.writeAll(" target=\"_blank\" rel=\"noopener\">");
    }
    try picture(out, item, img);
    if (img.href != null) try out.writeAll("</a>");
}

fn picture(out: *Writer, item: Item, img: ui.Image) !void {
    try out.writeAll(if (img.sprite == null) "<img" else "<svg");
    try item.attributeStyle(out);
    try attribute(out, "data-burin-fit", @tagName(img.fit));
    if (img.blend != .normal) try attribute(out, "data-burin-blend", @tagName(img.blend));
    if (img.width) |w| try out.print(" width=\"{d}\"", .{w});
    if (img.height) |h| try out.print(" height=\"{d}\"", .{h});
    if (img.sprite) |grid| {
        if (img.alt.len == 0) {
            try out.writeAll(" aria-hidden=\"true\"");
        } else {
            try out.writeAll(" role=\"img\"");
            try attribute(out, "aria-label", img.alt);
        }
        const w: u32 = grid.cell_width;
        const h: u32 = grid.cell_height;
        try out.print(" viewBox=\"0 0 {d} {d}\"", .{ w, h });
        try attribute(out, "preserveAspectRatio", if (img.fit == .cover) "xMidYMid slice" else "xMidYMid meet");
        // A nested viewport clips neighbours even in contain's letterbox.
        // Clipping happens after filtering, so a smoothed sheet has already
        // blended neighbouring texels into the cell's edges, and mipmapped
        // downscales blend whole regions. Nearest sampling takes every pixel
        // whose centre lies in the cell from the cell alone, at any scale.
        // The tradeoff is blocky magnification and aliased downscales instead
        // of smooth ones. The attribute is a presentation hint, not inline
        // style, so it needs no CSP allowance.
        try out.print("><svg width=\"{d}\" height=\"{d}\" overflow=\"hidden\"><image x=\"-{d}\" y=\"-{d}\" width=\"{d}\" height=\"{d}\" preserveAspectRatio=\"none\" image-rendering=\"pixelated\"", .{ w, h, w * grid.column, h * grid.row, w * grid.columns, h * grid.rows });
        try attribute(out, "href", img.src);
        try out.writeAll("/></svg></svg>");
    } else {
        // Before the address, because some browsers start loading at once.
        if (img.lazy) try out.writeAll(" loading=\"lazy\"");
        try attribute(out, "src", img.src);
        try attribute(out, "alt", img.alt);
        try out.writeAll(">");
    }
}

fn formatTenths(out: *Writer, value: i16) !void {
    if (value < 0) try out.writeByte('-');
    const mag: u16 = @abs(value);
    try out.print("{d}.{d}", .{ mag / 10, mag % 10 });
}

fn audioNode(out: *Writer, item: Item, aud: ui.Audio) !void {
    try out.writeAll("<figure data-burin-audio");
    try item.attributeStyle(out);
    if (aud.group.len != 0) try attribute(out, "data-burin-audio-group", aud.group);
    if (aud.hotkey) |hk| {
        const hk_buf = [1]u8{std.ascii.toUpper(hk)};
        try attribute(out, "data-burin-audio-hotkey", &hk_buf);
    }
    if (aud.lufs_tenth) |v| {
        try out.writeAll(" data-burin-audio-lufs=\"");
        try formatTenths(out, v);
        try out.writeAll("\"");
    }
    if (aud.peak_dbfs_tenth) |v| {
        try out.writeAll(" data-burin-audio-peak=\"");
        try formatTenths(out, v);
        try out.writeAll("\"");
    }
    if (aud.target_lufs_tenth) |v| {
        try out.writeAll(" data-burin-audio-target=\"");
        try formatTenths(out, v);
        try out.writeAll("\"");
    }
    try attribute(out, "data-burin-audio-label", aud.label);
    try out.writeAll("><div data-burin-audio-track-head>");
    if (aud.group.len != 0) {
        try out.writeAll("<button type=\"button\" data-burin-audio-select aria-pressed=\"false\">");
        try escape(out, aud.label);
        if (aud.hotkey) |hk| {
            const hk_buf = [1]u8{std.ascii.toUpper(hk)};
            try out.writeAll(" [");
            try escape(out, &hk_buf);
            try out.writeAll("]");
        }
        try out.writeAll("</button>");
    } else {
        try out.writeAll("<small>");
        try escape(out, aud.label);
        try out.writeAll("</small>");
    }
    if (aud.lufs_tenth != null or aud.peak_dbfs_tenth != null) {
        try out.writeAll("<small data-burin-audio-metrics>");
        if (aud.lufs_tenth) |v| {
            try formatTenths(out, v);
            try out.writeAll(" LUFS");
        }
        if (aud.lufs_tenth != null and aud.peak_dbfs_tenth != null) try out.writeAll(" \xC2\xB7 ");
        if (aud.peak_dbfs_tenth) |v| {
            try formatTenths(out, v);
            try out.writeAll(" dBFS");
        }
        try out.writeAll("</small>");
    }
    if (aud.group.len != 0) try out.writeAll("<small data-burin-audio-gain></small>");
    try out.writeAll("</div><audio controls preload=\"metadata\"");
    try attribute(out, "src", aud.src);
    try out.writeAll("></audio>");
    if (aud.caption.len != 0) {
        try out.writeAll("<figcaption>");
        try escape(out, aud.caption);
        try out.writeAll("</figcaption>");
    }
    try out.writeAll("</figure>");
}

fn videoNode(out: *Writer, item: Item, video: ui.Video) !void {
    try out.writeAll("<figure data-burin-video");
    try item.attributeStyle(out);
    try out.writeAll("><video controls preload=\"metadata\" playsinline");
    try attribute(out, "src", video.src);
    if (video.poster.len != 0) try attribute(out, "poster", video.poster);
    try attribute(out, "aria-label", video.label);
    if (video.width) |w| try out.print(" width=\"{d}\"", .{w});
    if (video.height) |h| try out.print(" height=\"{d}\"", .{h});
    try out.writeAll("></video>");
    if (video.caption.len != 0) {
        try out.writeAll("<figcaption>");
        try escape(out, video.caption);
        try out.writeAll("</figcaption>");
    }
    try out.writeAll("</figure>");
}

fn audioDeckNode(out: *Writer, item: Item, deck: ui.AudioDeck) !void {
    try out.writeAll("<section data-burin-audio-deck");
    try item.attributeStyle(out);
    try attribute(out, "data-burin-audio-group", deck.group);
    try out.writeAll(if (deck.loudness_match) " data-burin-audio-match=\"on\"" else " data-burin-audio-match=\"off\"");
    try out.writeAll(if (deck.hotkeys) " data-burin-audio-hotkeys=\"on\"" else " data-burin-audio-hotkeys=\"off\"");
    if (deck.target_lufs_tenth) |v| {
        try out.writeAll(" data-burin-audio-target=\"");
        try formatTenths(out, v);
        try out.writeAll("\"");
    }
    try out.writeAll("><div data-burin-audio-head><strong>");
    try escape(out, deck.label);
    try out.writeAll("</strong><small data-burin-audio-status>Ready</small></div>");
    try out.writeAll("<div data-burin-audio-controls><button type=\"button\" data-burin-audio-toggle aria-pressed=\"false\">Play</button><button type=\"button\" data-burin-audio-restart>Restart</button><button type=\"button\" data-burin-audio-match-toggle aria-pressed=\"");
    try out.writeAll(if (deck.loudness_match) "true\">LUFS Match: ON" else "false\">LUFS Match: OFF");
    try out.writeAll("</button><span data-burin-audio-tabs role=\"group\" aria-label=\"Tracks\"></span></div>");
    if (deck.hotkeys) {
        try out.writeAll("<small data-burin-audio-legend>Hotkeys: 1-9 / A-Z switch \xC2\xB7 Space play/pause \xC2\xB7 L LUFS match \xC2\xB7 R restart</small>");
    }
    try out.writeAll("</section>");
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

/// Keeps carriage returns, which the HTML parser turns into newlines.
fn exactAttribute(out: *Writer, comptime name: Text, value: Text) !void {
    try out.writeAll(" " ++ name ++ "=\"");
    var lines = std.mem.splitScalar(u8, value, '\r');
    try escape(out, lines.first());
    while (lines.next()) |line| {
        try out.writeAll("&#13;");
        try escape(out, line);
    }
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
        .show_name = true,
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
        "class=\"burin\"><p>A&amp;B</p><nav>",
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

test "session markup carries panel drafts without serializing passwords" {
    const app: ui.App = .{
        .name = "Example",
        .pages = &.{.{ .path = "/", .title = "Page", .children = &.{} }},
        .panel = &.{.{ .form = .{ .action = "/save", .children = &.{
            .{ .input = .{ .id = 1, .name = "title", .label = "Title" } },
            .{ .disclosure = .{ .id = 4, .summary = "More", .open = true, .children = &.{
                .{ .input = .{ .id = 2, .name = "secret", .label = "Secret", .kind = .password } },
            } } },
            .{ .select = .{ .id = 5, .name = "choice", .label = "Choice", .options = &.{
                .{ .value = "a", .label = "A" }, .{ .value = "b", .label = "B" },
            } } },
            .{ .submit = .{ .id = 3, .name = "save", .label = "Save", .value = "yes" } },
        } } }},
    };
    var state: ui.State = .{};
    try state.edit(app, 1, "<draft>");
    try state.edit(app, 2, "sensitive");
    try state.edit(app, 5, "b");
    _ = try state.activate(app, 4);
    var buf: [4096]u8 = undefined;
    var out = Writer.fixed(&buf);
    try documentWithOptions(app, &state, &out, .{ .navigation = true, .session = true, .wasm_sha256 = @as([32]u8, @splat(0)) });
    for ([_]Text{ " data-burin-session data-burin-wasm=", "</main><aside>", "&lt;draft&gt;", " data-burin-edited" }) |part|
        try std.testing.expect(std.mem.find(u8, out.buffered(), part) != null);
    try std.testing.expect(std.mem.find(u8, out.buffered(), "sensitive") == null);
    try std.testing.expect(std.mem.find(u8, out.buffered(), "<option value=\"b\" selected>B") != null);
    clearPasswords(app, &state);
    try std.testing.expectEqual(false, state.disclosureOpen(app, 4).?);
    _ = try state.activate(app, 4);
    try std.testing.expectEqualStrings("b", state.currentValue(app, 5));
    try std.testing.expectEqualStrings("", state.currentValue(app, 2));
    try std.testing.expectEqualStrings("<draft>", state.currentValue(app, 1));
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
    navigation: bool = true,
    session: bool = false,

    fn next(self: *Cursor, child: ui.Node) Item {
        var item: Item = .{ .node = child };
        if (child == .styled) {
            self.ordinal += 1;
            item.key = self.*;
            while (item.node == .styled) {
                const wrapper = item.node.styled;
                if (item.layout == null) item.layout = wrapper.layout;
                item.style = wrapper.style.overlay(item.style);
                item.node = wrapper.child.*;
            }
        }
        const base = ui.nodeStyle(item.node);
        if (item.node != .link and !std.meta.eql(base, ui.Style{})) {
            if (item.key == null) {
                self.ordinal += 1;
                item.key = self.*;
            }
            item.style = base.overlay(item.style);
        }
        return item;
    }
};

const Item = struct {
    node: ui.Node,
    key: ?Cursor = null,
    layout: ?ui.Layout = null,
    style: ui.Style = .{},

    fn attributeStyle(self: Item, out: *Writer) !void {
        if (self.key) |key| {
            try out.writeAll(" ");
            try keyAttribute(out, key);
            if (self.layout) |layout| {
                if (layout.scroll) {
                    try out.writeAll(" tabindex=\"0\" data-burin-scroll=\"");
                    if (layout.scroll_id) |id|
                        try out.print("{d}", .{id})
                    else
                        try out.print("auto-{d}-{d}", .{ key.scope, key.ordinal });
                    try out.writeAll("\"");
                }
            }
        }
    }
};

fn keyAttribute(out: *Writer, key: Cursor) !void {
    try out.print("data-burin-style=\"{d}-{d}\"", .{ key.scope, key.ordinal });
}

/// Styles for every page. Includes the host styles for embeds and actions only
/// when some page has one.
pub fn stylesheet(app: ui.App, out: *Writer) !void {
    try ui.validate(app);
    const surface = for (app.pages) |page| {
        if (ui.usesSurface(page.children)) break true;
    } else ui.usesSurface(app.panel);
    try writeStylesheet(app, out, surface);
}

fn writeStylesheet(app: ui.App, out: *Writer, surface: bool) !void {
    try out.writeAll(@embedFile("components.css"));
    if (surface) try out.writeAll(@embedFile("surface.css"));
    for (app.font_faces) |face| {
        try out.print("@font-face{{font-family:\"{s}\";src:url(\"{s}\");font-weight:{d}", .{ face.family, face.src, face.weight });
        if (face.max_weight) |last| if (last != face.weight) {
            try out.print(" {d}", .{last});
        };
        try out.writeAll(if (face.italic) ";font-style:italic;" else ";font-style:normal;");
        try out.writeAll("font-display:swap;}\n");
    }
    const limit = app.max_width orelse 0;
    if (app.max_width != null) {
        try out.writeAll(".burin>:is(p,nav,.workspace){width:100%;");
        if (limit > 0) try out.print("max-width:{d}px;", .{limit});
        try out.writeAll("}\n");
    }
    if (app.panel_width) |width| {
        const gap = ui.resolve(app, .app, .{}).gap;
        // As on native, content narrower than both columns never splits.
        if (width > 0 and app.panel.len > 0 and (limit == 0 or limit > @as(u32, width) + gap)) {
            const start = app.panel_side == .start;
            const at = @max(app.panel_collapse_below, @as(u32, width) + gap + 2 * @as(u32, ui.resolve(app, .app, .{}).padding) + 1);
            try out.print("@media (min-width:{d}px){{.burin .workspace{{grid-template-columns:", .{at});
            if (!start) try out.writeAll("minmax(0,1fr) ");
            try out.print("{d}px", .{width});
            if (start) try out.writeAll(" minmax(0,1fr)}.burin .workspace>aside{grid-column:1;grid-row:1}.burin .workspace>main{grid-column:2;grid-row:1");
            try out.writeAll("}}\n");
        }
    }
    inline for (.{
        .{ ui.Role.app, ".burin" },                                         .{ ui.Role.nav, ".burin nav" },
        .{ ui.Role.page, ".burin main" },                                   .{ ui.Role.panel, ".burin aside" },
        .{ ui.Role.column, ".burin .column" },                              .{ ui.Role.row, ".burin .row" },
        .{ ui.Role.card, ".burin article,.burin [data-burin-audio-deck]" }, .{ ui.Role.heading, ".burin h1" },
        .{ ui.Role.title, ".burin h2" },                                    .{ ui.Role.text, ".burin [data-burin-fit],.burin :is([data-burin-audio],[data-burin-video]),.burin p" },
        .{ ui.Role.caption, ".burin :is(small,figcaption)" },               .{ ui.Role.link, ".burin a" },
        .{ ui.Role.form, ".burin form" },                                   .{ ui.Role.textarea, ".burin textarea" },
        .{ ui.Role.submit, ".burin button" },                               .{ ui.Role.input, ".burin input:where(:not([type=\"checkbox\"]))" },
        .{ ui.Role.select, ".burin select" },                               .{ ui.Role.checkbox, ".burin input:where([type=\"checkbox\"])" },
        .{ ui.Role.disclosure, ".burin details" },                          .{ ui.Role.alert, ".burin [role=\"alert\"]" },
        .{ ui.Role.status, ".burin [role=\"status\"]" },
    }) |entry| {
        try out.writeAll(entry[1]);
        if (try declarations(app, out, entry[0], .{})) |hover| {
            try out.print(":is({s}):hover", .{entry[1]});
            try hoverDeclarations(out, entry[0], hover);
        }
    }
    try checkboxLabel(app, out, null, .{});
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
        if (item.node == .hidden) continue;
        if (item.key) |key| {
            const role = ui.nodeRole(item.node);
            try out.writeAll(".burin [");
            try keyAttribute(out, key);
            try out.writeAll("]");
            if (try declarations(app, out, role, item.style)) |hover| {
                try styleSelector(out, key);
                try out.writeAll(":hover");
                try hoverDeclarations(out, role, hover);
            }
            if (item.node == .checkbox) try checkboxLabel(app, out, key, item.style);
            // Code ignores the body font of the app, but not a font of its own.
            if (item.node == .code) if (item.style.font_family) |family| {
                try styleSelector(out, key);
                try out.print(">code{{font-family:\"{s}\",ui-monospace,monospace}}\n", .{family});
            };
            if (item.layout) |layout| {
                try writeLayout(out, key, role, layout);
                if (layout.slides) |slides| try slideStyles(out, key, slides, switch (item.node) {
                    .row, .column => |items| items,
                    else => &.{},
                }, cursor.*, (app.tokens orelse ui.Tokens{}).accent);
                try writeVisibility(out, key, layout);
            }
        }
        switch (item.node) {
            .row, .column, .card, .list, .list_row => |items| try styles(app, out, items, cursor),
            .fragment => |f| try styles(app, out, f.children, cursor),
            .form => |form| try styles(app, out, form.children, cursor),
            .disclosure => |disclosure| try styles(app, out, disclosure.children, cursor),
            else => {},
        }
    }
}

fn styleSelector(out: *Writer, key: Cursor) !void {
    try out.writeAll(".burin [");
    try keyAttribute(out, key);
    try out.writeAll("]");
}

fn slideState(out: *Writer, index: usize, active: bool) !void {
    try out.print("--burin-visibility-{d}:{s};--burin-pointer-{d}:{s};", .{
        index, if (active) "visible" else "hidden", index, if (active) "auto" else "none",
    });
}

fn slideKeyframes(out: *Writer, name: Cursor, group: ?usize, choice: usize, n: usize) !void {
    try out.print("@keyframes burin-cycle-{d}-{d}", .{ name.scope, name.ordinal });
    if (group) |ordinal| try out.print("-{d}", .{ordinal});
    try out.print("-{d}{{", .{choice});
    for (0..n + 1) |i| {
        const percent = @as(f64, @floatFromInt(100 * i)) / @as(f64, @floatFromInt(n));
        const current = (i + choice / 2) % n;
        try out.print("{d}%{{--burin-step:{d};", .{ percent, current });
        // Only the outgoing and incoming layers change at a tick.
        // Visibility also removes nested links from the tab order.
        try slideState(out, (current + n - 1) % n, false);
        try slideState(out, current, true);
        try out.writeAll("}");
    }
    try out.writeAll("}");
}

/// Emits the clock choices for every dot group below the clock. Each group
/// names its own timelines, so a group choosing the slide another group
/// had checked still restarts the clock.
fn slideChoices(out: *Writer, key: Cursor, n: usize, children: []const ui.Node, cursor: *Cursor) !void {
    for (children) |child| {
        const item = cursor.next(child);
        if (item.layout) |layout| if (layout.slides) |slides| if (slides == .dots) {
            const group = item.key.?.ordinal;
            for (0..2 * n) |choice| {
                try styleSelector(out, key);
                try out.print(":has([data-burin-style=\"{d}-{d}\"] input[data-burin-slide][value=\"{d}\"]:checked){{--burin-step:{d};animation-name:burin-cycle-{d}-{d}-{d}-{d};", .{ key.scope, group, choice, choice / 2, key.scope, key.ordinal, group, choice });
                try slideState(out, choice / 2, true);
                try out.writeAll("}");
                try slideKeyframes(out, key, group, choice, n);
            }
        };
        switch (item.node) {
            .row, .column, .card, .list, .list_row => |items| try slideChoices(out, key, n, items, cursor),
            .fragment => |f| try slideChoices(out, key, n, f.children, cursor),
            .form => |form| try slideChoices(out, key, n, form.children, cursor),
            .disclosure => |disclosure| try slideChoices(out, key, n, disclosure.children, cursor),
            else => {},
        }
    }
}

fn slideStyles(out: *Writer, key: Cursor, slides: ui.Slides, children: []const ui.Node, cursor: Cursor, accent: u32) !void {
    const count = children.len;
    switch (slides) {
        .clock => |clock| {
            // Styles for all pages share one stylesheet. Keyframe names must
            // distinguish clocks with different periods and slide counts.
            const n: usize = clock.count;
            const duration = @as(u64, clock.count) * clock.interval_ms;
            try styleSelector(out, key);
            try out.print("{{--burin-fade:{d}ms;animation:burin-cycle-{d}-{d}-1 {d}ms steps(1,end) infinite;", .{ clock.fade_ms, key.scope, key.ordinal, duration });
            for (0..n) |i| try slideState(out, i, false);
            try out.writeAll("}");

            // Without a checked radio start in the alternate bank so the
            // first explicit choice of zero also restarts the timeline.
            try styleSelector(out, key);
            try out.writeAll(":not(:has(input[data-burin-slide]:checked)){--burin-step:0;");
            try slideState(out, 0, true);
            try out.writeAll("}");
            try slideKeyframes(out, key, null, 1, n);
            var groups = cursor;
            try slideChoices(out, key, n, children, &groups);
            // Keyboard navigation reflects the actual radio selection. Hold
            // the current frame while focus is inside its interactive content.
            try styleSelector(out, key);
            try out.writeAll(":has(input[data-burin-slide]:focus-visible){animation:none!important}");
            try styleSelector(out, key);
            try out.writeAll(":has(:is([data-burin-layer=images],[data-burin-layer=captions]):focus-within){animation-play-state:paused}");
            try out.writeAll("@media(prefers-reduced-motion:reduce){");
            try styleSelector(out, key);
            try out.writeAll("{animation:none!important;--burin-fade:0ms}}");
        },
        .images, .captions, .dots => {
            try styleSelector(out, key);
            if (slides == .dots) {
                try out.writeAll("{display:flex;justify-content:center;gap:0}");
                try styleSelector(out, key);
                try out.writeAll(">span{display:grid;position:relative;width:44px;height:44px;place-items:center}");
                try styleSelector(out, key);
                try out.writeAll(">span>label,");
                try styleSelector(out, key);
                try out.writeAll(">span>label>input{appearance:none;padding:0;position:absolute;inset:0;cursor:pointer;opacity:0;width:100%;height:100%;margin:0}");
                try styleSelector(out, key);
                try out.writeAll(">span:has(:focus-visible){outline:2px solid currentColor;border-radius:50%}");
                // Expose exactly one native radio per dot. An empty label
                // over the checked dot can still activate the other bank
                // without adding a duplicate to keyboard or screen reader order.
                try styleSelector(out, key);
                try out.writeAll(">span:not(:has(:checked))>label:nth-child(2){display:none}");
                try styleSelector(out, key);
                try out.writeAll(">span:has(:checked)>label>input:not(:checked){display:none}");
                try styleSelector(out, key);
                try out.writeAll(">span>label:has(:checked){pointer-events:none}");
            } else {
                try out.writeAll("{display:grid;grid-template-columns:minmax(0,1fr);grid-template-rows:minmax(0,1fr);align-items:center;gap:0;}");
            }
            for (0..count) |i| {
                try styleSelector(out, key);
                try out.print(">:nth-child({d})", .{i + 1});
                if (slides == .dots) try out.print("::before{{content:'';width:12px;height:12px;border-radius:50%;background:#{x:0>8};pointer-events:none;", .{accent}) else {
                    try out.print("{{grid-area:1/1;visibility:var(--burin-visibility-{d});pointer-events:var(--burin-pointer-{d});", .{ i, i });
                    if (slides == .images) try out.writeAll("width:100%;height:100%;min-height:0;");
                }
                try out.print("--burin-delta:calc(var(--burin-step,0) - {d});--burin-on:max(0,1 - max(var(--burin-delta),0 - var(--burin-delta)));", .{i});
                try out.writeAll(if (slides == .dots) "opacity:calc(.28 + .72 * var(--burin-on));" else "opacity:var(--burin-on);");
                try out.writeAll("transition:opacity var(--burin-fade) ease}");
            }
        },
    }
}

fn writeLayout(out: *Writer, key: Cursor, role: ui.Role, layout: ui.Layout) !void {
    if (layout.collapse_below > 0) {
        try out.writeAll(".burin [");
        try keyAttribute(out, key);
        try out.writeAll("]{display:flex;flex-flow:column nowrap;align-items:stretch}\n");
        try out.writeAll(".burin [");
        try keyAttribute(out, key);
        try out.writeAll("]>*{flex:none}\n");
        try out.print("@media (min-width:{d}px){{", .{layout.collapse_below});
    }
    try out.writeAll(".burin [");
    try keyAttribute(out, key);
    try out.writeAll("]{min-width:0;");
    if (layout.scroll) {
        try out.writeAll("overflow:auto;min-height:0;overscroll-behavior:contain;");
        if (role == .row and layout.tracks.len == 0) try out.writeAll("flex-flow:row nowrap;");
    }
    switch (layout.height) {
        .natural => {},
        .viewport => try out.writeAll("height:100vh;height:100dvh;"),
        .fixed => |size| try out.print("height:{d}px;", .{size}),
    }
    if (!layout.scroll and layout.tracks.len == 0 and layout.collapse_below > 0 and role == .row)
        try out.writeAll("flex-flow:row wrap;");
    if (layout.tracks.len > 0) {
        try out.writeAll("display:flex;align-items:stretch;flex-flow:");
        try out.writeAll(if (role == .row) "row nowrap;" else "column nowrap;");
    }
    try out.writeAll("}");
    if (layout.scroll) {
        try out.writeAll(".burin [");
        try keyAttribute(out, key);
        try out.writeAll("]>*{flex-shrink:0}");
    }
    const axis: Text = if (role == .row) "width" else "height";
    for (layout.tracks, 1..) |track, i| {
        try out.writeAll(".burin [");
        try keyAttribute(out, key);
        try out.print("]>:nth-child({d}){{flex:", .{i});
        if (track.weight) |weight| {
            try out.print("{d} 1 0px;", .{weight});
        } else if (track.fixed) |size| {
            try out.print("0 0 {d}px;", .{size});
        } else try out.writeAll(if (layout.scroll) "0 0 auto;" else "0 1 auto;");
        try out.print("min-{s}:{d}px;", .{ axis, track.min });
        if (track.max) |size| try out.print("max-{s}:{d}px;", .{ axis, size });
        try out.writeAll("}");
    }
    if (layout.collapse_below > 0) try out.writeAll("}");
}

// Visibility must win over every display rule, including slide grids and dots.
fn writeVisibility(out: *Writer, key: Cursor, layout: ui.Layout) !void {
    if (layout.visible_from) |min| {
        try out.print("@media not all and (min-width:{d}px){{.burin [", .{min});
        try keyAttribute(out, key);
        try out.writeAll("]{display:none}}");
    }
    if (layout.visible_below) |max| {
        try out.print("@media (min-width:{d}px){{.burin [", .{max});
        try keyAttribute(out, key);
        try out.writeAll("]{display:none}}");
    }
    try out.writeAll("\n");
}

fn linkStyle(app: ui.App, out: *Writer, l: ui.Link, overrides: ui.Style) !void {
    const style = ui.linkOverrides(app, l, overrides);
    if (std.meta.eql(style, ui.Style{})) return;
    try out.print(".burin [data-burin-id=\"{d}\"]", .{l.id});
    if (try declarations(app, out, .link, style)) |hover| {
        try out.print(".burin [data-burin-id=\"{d}\"]:hover", .{l.id});
        try hoverDeclarations(out, .link, hover);
    }
}

fn writeTypography(out: *Writer, font: ui.Typography) Writer.Error!void {
    if (font.family) |family| try out.print("font-family:\"{s}\",system-ui,sans-serif;", .{family});
    if (font.letter_spacing) |spacing| try out.print("letter-spacing:{d}em;", .{spacing});
}

// The visible checkbox label is the enclosing label's text, not the box.
// Carry only typography there so decoration stays on the box alone.
fn checkboxLabel(app: ui.App, out: *Writer, key: ?Cursor, overrides: ui.Style) !void {
    const font = ui.typography(app, .checkbox, overrides);
    if (font.family == null and font.letter_spacing == null) return;
    try out.writeAll(".burin label:has(>");
    if (key) |k| {
        try out.writeAll("[");
        try keyAttribute(out, k);
        try out.writeAll("]");
    } else try out.writeAll("input:where([type=\"checkbox\"])");
    try out.writeAll("){");
    try writeTypography(out, font);
    try out.writeAll("}\n");
}

fn underlineDeclaration(out: *Writer, underline: ?bool) Writer.Error!void {
    if (underline) |enabled| try out.writeAll(if (enabled) "text-decoration-line:underline;" else "text-decoration-line:none;");
}

fn hoverDeclarations(out: *Writer, role: ui.Role, hover: ui.Hover) Writer.Error!void {
    try out.writeAll("{");
    if (role == .submit) try out.writeAll("box-shadow:none;");
    if (hover.foreground) |color| try out.print("color:#{x:0>8};", .{color});
    if (hover.background) |color| try out.print("background-color:#{x:0>8};", .{color});
    try underlineDeclaration(out, hover.underline);
    try out.writeAll("}\n");
}

fn declarations(app: ui.App, out: *Writer, role: ui.Role, overrides: ui.Style) !?ui.Hover {
    const r = ui.resolve(app, role, overrides);
    try out.print("{{color:#{x:0>8};background-color:#{x:0>8};border:{d}px solid #{x:0>8};", .{
        r.foreground, r.background, r.border_width, r.border,
    });
    try out.print("font-size:{d}px;font-weight:{d};padding:{d}px;gap:{d}px;border-radius:{d}px;min-height:{d}px;text-align:{s};", .{
        r.font_size, r.weight, r.padding, r.gap, r.radius, r.min_height, @tagName(r.alignment),
    });
    try writeTypography(out, ui.typography(app, role, overrides));
    const style = ui.cascadedStyle(app, role, overrides);
    try underlineDeclaration(out, style.underline);
    switch (role) {
        .app => try out.print("--burin-focus-ring:3px solid #{x:0>8};--burin-focus-offset:3px;--burin-paper:#{x:0>8};", .{ (app.tokens orelse ui.Tokens{}).focusColor(), r.background }),
        // The summary covers this padding, so that all of it can be pressed.
        .disclosure => try out.print("--burin-inset:{d}px;", .{r.padding}),
        .row, .nav, .link => try out.print("justify-content:{s};", .{@tagName(r.alignment)}),
        else => {},
    }
    try out.writeAll("}\n");
    return style.hover;
}

test "app font assets, role families and per-node tracking are optional" {
    const t = std.testing;
    var buf: [24000]u8 = undefined;
    var out = Writer.fixed(&buf);
    var app: ui.App = .{
        .name = "Archive",
        .tokens = .{ .body_font = "Book", .display_font = "Display" },
        .font_faces = &.{ .{ .family = "Book", .src = "/fonts/book.woff2", .weight = 200, .max_weight = 800 }, .{ .family = "Display", .src = "/fonts/display.woff2", .weight = 700 } },
        .styles = &.{.{ .role = .heading, .style = .{ .letter_spacing = -0.045 } }},
        .pages = &.{.{ .title = "Index", .path = "/", .children = &.{
            ui.styled(.{ .font_family = "Book", .letter_spacing = 0 }, .{ .heading = "First" }),
        } }},
    };
    try stylesheet(app, &out);
    for ([_]Text{
        "@font-face{font-family:\"Book\";src:url(\"/fonts/book.woff2\");font-weight:200 800;",
        "font-family:\"Display\",system-ui,sans-serif;letter-spacing:-0.045em;",
        "font-family:\"Book\",system-ui,sans-serif;letter-spacing:0em;",
    }) |part| try t.expect(std.mem.find(u8, out.buffered(), part) != null);
    out = Writer.fixed(&buf);
    app.font_faces = &.{.{ .family = "Book", .src = "/../bad" }};
    try t.expectError(error.InvalidPath, stylesheet(app, &out));
    app.font_faces = &.{.{ .family = "Book", .src = "/font", .weight = 700, .max_weight = 400 }};
    try t.expectError(error.InvalidStyle, stylesheet(app, &out));
    app.font_faces = &.{};
    app.tokens = .{ .body_font = "Bad\"Name" };
    try t.expectError(error.InvalidStyle, stylesheet(app, &out));
    try t.expectEqual(0, out.buffered().len);
}

test "base headings, captions and cards carry no demo typography; tokens propagate with precedence and invalid spacing fails cleanly" {
    const t = std.testing;
    var buf: [24000]u8 = undefined;
    var out = Writer.fixed(&buf);
    const default_app: ui.App = .{
        .name = "Archive",
        .pages = &.{.{ .title = "Index", .path = "/", .children = &.{.{ .text = "Body" }} }},
        .panel = &.{.{ .title = "Tools" }},
    };
    try stylesheet(default_app, &out);
    const base_css = out.buffered();
    for ([_]Text{ "Georgia", "aside > h2", "letter-spacing: -.", "letter-spacing: .085em", "#102b28", "margin-bottom: .5rem" }) |demo| {
        try t.expect(std.mem.find(u8, base_css, demo) == null);
    }
    for ([_]Text{
        ".burin :is(h1, h2, p) { margin: 0 }",
        ".burin h1 { line-height: 1.15 }",
        ".burin h2 { line-height: 1.3 }",
        ".burin button:hover { box-shadow: 0 0 0 2px currentColor, 0 0 0 3px CanvasText }",
        ".burin :focus-visible { outline: var(--burin-focus-ring",
    }) |kept| try t.expect(std.mem.find(u8, base_css, kept) != null);
    const default_h2_pos = std.mem.find(u8, base_css, ".burin h2{") orelse return error.MissingStyle;
    const default_h2 = std.mem.sliceTo(base_css[default_h2_pos..], '}');
    try t.expect(std.mem.find(u8, default_h2, "font-family:") == null);

    out = Writer.fixed(&buf);
    const body_only: ui.App = .{
        .name = "Archive",
        .tokens = .{ .body_font = "Book" },
        .pages = &.{.{ .title = "Index", .path = "/", .children = &.{ .{ .heading = "Main" }, .{ .title = "Sub" }, .{ .text = "Copy" } } }},
        .panel = &.{.{ .title = "Tools" }},
    };
    try stylesheet(body_only, &out);
    const body_css = out.buffered();
    try t.expectEqual(1, std.mem.count(u8, body_css, ".burin{"));
    try t.expectEqual(1, std.mem.count(u8, body_css, "--burin-focus-ring:3px solid #"));
    for ([_]Text{ ".burin{", ".burin h1{", ".burin h2{", ".burin p{" }) |selector| {
        const pos = std.mem.find(u8, body_css, selector) orelse return error.MissingStyle;
        const rule = std.mem.sliceTo(body_css[pos..], '}');
        try t.expect(std.mem.find(u8, rule, "font-family:\"Book\",system-ui,sans-serif;") != null);
    }

    out = Writer.fixed(&buf);
    var app: ui.App = .{
        .name = "Archive",
        .tokens = .{ .body_font = "Book", .display_font = "Display" },
        .styles = &.{
            .{ .role = .heading, .style = .{ .letter_spacing = -0.03 } },
            .{ .role = .title, .style = .{ .font_family = "Editorial", .letter_spacing = 0.02 } },
        },
        .pages = &.{.{ .title = "Index", .path = "/", .children = &.{
            .{ .heading = "Main" },
            .{ .title = "Sub" },
            .{ .text = "Copy" },
        } }},
        .panel = &.{
            .{ .title = "Sidebar" },
            ui.styled(.{ .font_family = "Mono", .letter_spacing = 0 }, .{ .title = "Override" }),
        },
    };
    try stylesheet(app, &out);
    const css = out.buffered();
    try t.expect(std.mem.find(u8, css, "Georgia") == null);
    const h2_pos = std.mem.find(u8, css, ".burin h2{") orelse return error.MissingStyle;
    const override_pos = std.mem.find(u8, css, ".burin [data-burin-style=\"1-1\"]{") orelse return error.MissingStyle;
    try t.expect(h2_pos < override_pos);

    const expected = [_][2]Text{
        .{ ".burin h1{", "font-family:\"Display\",system-ui,sans-serif;letter-spacing:-0.03em;" },
        .{ ".burin h2{", "font-family:\"Editorial\",system-ui,sans-serif;letter-spacing:0.02em;" },
        .{ ".burin p{", "font-family:\"Book\",system-ui,sans-serif;" },
        .{ ".burin [data-burin-style=\"1-1\"]{", "font-family:\"Mono\",system-ui,sans-serif;letter-spacing:0em;" },
    };
    for (expected) |entry| {
        const pos = std.mem.find(u8, css, entry[0]) orelse return error.MissingStyle;
        const rule = std.mem.sliceTo(css[pos..], '}');
        try t.expect(std.mem.find(u8, rule, entry[1]) != null);
    }
    const p_pos = std.mem.find(u8, css, ".burin p{") orelse return error.MissingStyle;
    try t.expect(std.mem.find(u8, std.mem.sliceTo(css[p_pos..], '}'), "letter-spacing:") == null);

    for ([_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32) }) |bad| {
        const bad_rules = [_]ui.Rule{.{ .role = .title, .style = .{ .letter_spacing = bad } }};
        app.styles = &bad_rules;
        app.panel = &.{};
        out = Writer.fixed(&buf);
        try t.expectError(error.InvalidStyle, stylesheet(app, &out));
        try t.expectEqual(0, out.buffered().len);

        app.styles = &.{};
        const bad_panel = [_]ui.Node{ui.styled(.{ .letter_spacing = bad }, .{ .title = "Bad" })};
        app.panel = &bad_panel;
        out = Writer.fixed(&buf);
        try t.expectError(error.InvalidStyle, stylesheet(app, &out));
        try t.expectEqual(0, out.buffered().len);
    }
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

test "native controls render escaped declarations and explicit empty edits" {
    const app: ui.App = .{
        .name = "Controls",
        .pages = &.{.{ .path = "/", .title = "Controls", .children = &.{
            .{ .form = .{ .action = "/save", .children = &.{
                .{ .input = .{ .id = 1, .name = "text", .label = "<Text>", .value = "\"&", .required = true } },
                .{ .input = .{ .id = 2, .name = "email", .label = "Email", .kind = .email } },
                .{ .input = .{ .id = 3, .name = "search", .label = "search", .kind = .search } },
                .{ .select = .{ .id = 4, .name = "choice", .label = "Choice", .required = true, .options = &.{
                    .{ .value = "", .label = "<None>" },
                    .{ .value = "'&", .label = "A & B", .selected = true },
                } } },
                .{ .checkbox = .{ .id = 5, .name = "accept", .label = "Accept & agree", .value = "'&", .checked = true, .required = true } },
                .{ .checkbox = .{ .id = 6, .name = "extra", .label = "extra" } },
                .{ .disclosure = .{ .summary = "<More>", .open = true, .children = &.{
                    .{ .submit = .{ .id = 7, .name = "action", .value = "save", .label = "Save" } },
                } } },
            } } },
            .{ .alert = "<Problem>" },
            .{ .status = "Saved & ready" },
            .{ .disclosure = .{ .summary = "Closed", .children = &.{} } },
        } }},
    };
    var state: ui.State = .{};
    var buf: [16384]u8 = undefined;
    var out = Writer.fixed(&buf);
    try document(app, &state, &out);
    for ([_]Text{
        "<label>&lt;Text&gt;<input type=\"text\" data-burin-id=\"1\" name=\"text\" value=\"&quot;&amp;\" required></label>",
        "<label>Email<input type=\"email\" data-burin-id=\"2\" name=\"email\" value=\"\"></label>",
        "<label>search<input type=\"search\" data-burin-id=\"3\" name=\"search\" value=\"\"></label>",
        "<label>Choice<select data-burin-id=\"4\" name=\"choice\" required>",
        "<option value=\"\">&lt;None&gt;</option><option value=\"&#39;&amp;\" selected>A &amp; B</option>",
        "<label><input type=\"checkbox\" data-burin-id=\"5\" name=\"accept\" value=\"&#39;&amp;\" checked required>Accept &amp; agree</label>",
        "<label><input type=\"checkbox\" data-burin-id=\"6\" name=\"extra\" value=\"on\">extra</label>",
        "<details open><summary>&lt;More&gt;</summary><button type=\"submit\"",
        "</button></details></form>",
        "<div role=\"alert\">&lt;Problem&gt;</div>",
        "<div role=\"status\">Saved &amp; ready</div>",
        "<details><summary>Closed</summary></details>",
    }) |part| try std.testing.expect(std.mem.find(u8, out.buffered(), part) != null);

    try state.edit(app, 1, "");
    try state.edit(app, 4, "");
    try state.edit(app, 5, "");
    try state.edit(app, 6, "on");
    out = Writer.fixed(&buf);
    try document(app, &state, &out);
    for ([_]Text{
        "name=\"text\" value=\"\" required",
        "<option value=\"\" selected>&lt;None&gt;</option><option value=\"&#39;&amp;\">",
        "name=\"accept\" value=\"&#39;&amp;\" required>",
        "name=\"extra\" value=\"on\" checked>",
    }) |part| try std.testing.expect(std.mem.find(u8, out.buffered(), part) != null);

    try state.edit(app, 1, "<edited>&\"");
    try state.edit(app, 4, "'&");
    try state.edit(app, 5, "'&");
    out = Writer.fixed(&buf);
    try document(app, &state, &out);
    for ([_]Text{
        "name=\"text\" value=\"&lt;edited&gt;&amp;&quot;\" required",
        "<option value=\"&#39;&amp;\" selected>",
        "name=\"accept\" value=\"&#39;&amp;\" checked required>",
    }) |part| try std.testing.expect(std.mem.find(u8, out.buffered(), part) != null);

    out = Writer.fixed(&buf);
    _ = try view(app, "/", &out);
    try std.testing.expect(std.mem.find(u8, out.buffered(), "name=\"text\" value=\"&quot;&amp;\" required") != null);
    try std.testing.expect(std.mem.find(u8, out.buffered(), "name=\"accept\" value=\"&#39;&amp;\" checked required") != null);
}

test "document options keep native destinations and opt into navigation" {
    const app: ui.App = .{
        .name = "Navigation",
        .navigation = &.{.{ .id = 1, .path = "/", .label = "Home" }},
        .pages = &.{.{ .path = "/", .title = "Home", .children = &.{
            .{ .link = .{ .id = 2, .path = "https://example.org/?a=1&b=2", .label = "Outside", .external = true } },
            .{ .form = .{ .action = "/save", .children = &.{
                .{ .submit = .{ .id = 3, .name = "action", .value = "save", .label = "Save" } },
            } } },
        } }},
        .panel = &.{.{ .form = .{ .action = "/panel", .children = &.{
            .{ .submit = .{ .id = 4, .name = "action", .value = "save", .label = "Save" } },
        } } }},
    };
    var buf: [16384]u8 = undefined;
    var out = Writer.fixed(&buf);
    try documentWithOptions(app, &.{}, &out, .{});
    for ([_]Text{
        "href=\"/\" data-burin-id=\"1\">Home</a>",
        "href=\"https://example.org/?a=1&amp;b=2\" data-burin-id=\"2\">Outside</a>",
        "<form method=\"post\" action=\"/save\" data-burin-form=\"0-1\">",
        "<form method=\"post\" action=\"/panel\" data-burin-form=\"1-1\">",
    }) |part| try std.testing.expect(std.mem.find(u8, out.buffered(), part) != null);
    try std.testing.expect(std.mem.find(u8, out.buffered(), "data-burin-nav") == null);
    try std.testing.expect(std.mem.find(u8, out.buffered(), "data-burin-reload") == null);

    var interactive_buf: [16384]u8 = undefined;
    var interactive = Writer.fixed(&interactive_buf);
    try document(app, &.{}, &interactive);
    out = Writer.fixed(&buf);
    try documentWithOptions(app, &.{}, &out, .{ .navigation = true });
    try std.testing.expectEqualStrings(interactive.buffered(), out.buffered());
    try std.testing.expect(std.mem.find(u8, out.buffered(), "data-burin-nav data-burin-form=\"0-1\"") != null);
    try std.testing.expect(std.mem.find(u8, out.buffered(), "data-burin-nav data-burin-form=\"1-1\"") != null);
    try std.testing.expect(std.mem.find(u8, out.buffered(), "data-burin-reload>Outside") != null);
}

test "new roles and disclosure descendants share stylesheet preorder" {
    const app: ui.App = .{
        .name = "Styles",
        .pages = &.{.{ .path = "/", .title = "Styles", .children = &.{
            .{ .form = .{ .action = "/save", .children = &.{
                ui.styled(.{ .foreground = 0x010101ff }, .{ .disclosure = .{ .summary = "Fields", .children = &.{
                    ui.styled(.{ .foreground = 0x020202ff }, .{ .input = .{ .id = 1, .name = "text", .label = "Text" } }),
                    ui.styled(.{ .foreground = 0x030303ff }, .{ .select = .{ .id = 2, .name = "choice", .label = "Choice", .options = &.{
                        .{ .value = "a", .label = "A" },
                    } } }),
                    ui.styled(.{ .foreground = 0x040404ff }, .{ .checkbox = .{ .id = 3, .name = "check", .label = "Check" } }),
                    ui.styled(.{ .foreground = 0x050505ff }, .{ .submit = .{ .id = 4, .name = "action", .value = "save", .label = "Save" } }),
                    ui.styled(.{ .foreground = 0x060606ff }, .{ .link = .{ .id = 5, .path = "/", .label = "Home" } }),
                } } }),
            } } },
            ui.styled(.{ .foreground = 0x070707ff }, .{ .alert = "Alert" }),
            ui.styled(.{ .foreground = 0x080808ff }, .{ .status = "Status" }),
        } }},
    };
    var buf: [32768]u8 = undefined;
    var out = Writer.fixed(&buf);
    try stylesheet(app, &out);
    for ([_]Text{
        ".burin input:where(:not([type=\"checkbox\"])){",
        ".burin select{",
        ".burin input:where([type=\"checkbox\"]){",
        ".burin details{",
        ".burin [role=\"alert\"]{",
        ".burin [role=\"status\"]{",
        ".burin [data-burin-style=\"0-1\"]{color:#010101ff;",
        ".burin [data-burin-style=\"0-2\"]{color:#020202ff;",
        ".burin [data-burin-style=\"0-3\"]{color:#030303ff;",
        ".burin [data-burin-style=\"0-4\"]{color:#040404ff;",
        ".burin [data-burin-style=\"0-5\"]{color:#050505ff;",
        ".burin [data-burin-id=\"5\"]{color:#060606ff;",
        ".burin [data-burin-style=\"0-7\"]{color:#070707ff;",
        ".burin [data-burin-style=\"0-8\"]{color:#080808ff;",
    }) |part| try std.testing.expect(std.mem.find(u8, out.buffered(), part) != null);

    out = Writer.fixed(&buf);
    _ = try view(app, "/", &out);
    for ([_]Text{
        "<details data-burin-style=\"0-1\"><summary>Fields</summary>",
        "<input type=\"text\" data-burin-style=\"0-2\"",
        "<select data-burin-style=\"0-3\"",
        "<input type=\"checkbox\" data-burin-style=\"0-4\"",
        "<button type=\"submit\" data-burin-style=\"0-5\"",
        "<div role=\"alert\" data-burin-style=\"0-7\">Alert</div>",
        "<div role=\"status\" data-burin-style=\"0-8\">Status</div>",
    }) |part| try std.testing.expect(std.mem.find(u8, out.buffered(), part) != null);
    try std.testing.expectEqual(1, std.mem.count(u8, out.buffered(), "<form "));
    try std.testing.expect(std.mem.find(u8, out.buffered(), " style=") == null);
}

test "checkbox role and node typography reach the visible label without repeating box decoration" {
    const t = std.testing;
    const children = [_]ui.Node{.{ .form = .{ .action = "/save", .children = &.{
        ui.styled(.{ .font_family = "Serif", .letter_spacing = 0, .background = 0x112233ff }, .{ .checkbox = .{ .id = 1, .name = "check", .label = "Check" } }),
        ui.styled(.{ .foreground = 0x060606ff }, .{ .link = .{ .id = 2, .path = "/", .label = "Home" } }),
        ui.styled(.{ .foreground = 0x070707ff }, .{ .text = "After" }),
        .{ .input = .{ .id = 3, .name = "text", .label = "Text" } },
    } } }};
    var app: ui.App = .{
        .name = "Type",
        .styles = &.{.{ .role = .checkbox, .style = .{ .font_family = "Mono", .letter_spacing = 0.04 } }},
        .pages = &.{.{ .path = "/", .title = "Type", .children = &children }},
    };
    var buf: [32768]u8 = undefined;
    var out = Writer.fixed(&buf);
    try stylesheet(app, &out);
    const css = out.buffered();
    const role_label = ".burin label:has(>input:where([type=\"checkbox\"])){font-family:\"Mono\",system-ui,sans-serif;letter-spacing:0.04em;}\n";
    const node_label = ".burin label:has(>[data-burin-style=\"0-1\"]){font-family:\"Serif\",system-ui,sans-serif;letter-spacing:0em;}\n";
    const box_role = std.mem.find(u8, css, ".burin input:where([type=\"checkbox\"]){") orelse return error.MissingStyle;
    const role_pos = std.mem.find(u8, css, role_label) orelse return error.MissingLabelStyle;
    const node_pos = std.mem.find(u8, css, node_label) orelse return error.MissingLabelStyle;
    try t.expect(box_role < role_pos and role_pos < node_pos);
    try t.expectEqual(2, std.mem.count(u8, css, "label:has("));
    // The box keeps its own decoration and typography exactly once.
    try t.expectEqual(1, std.mem.count(u8, css, "background-color:#112233ff;"));
    const box_pos = std.mem.find(u8, css, ".burin [data-burin-style=\"0-1\"]{") orelse return error.MissingStyle;
    try t.expect(std.mem.find(u8, std.mem.sliceTo(css[box_pos..], '}'), "font-family:\"Serif\"") != null);
    // Following nodes keep their preorder keys and their own typography.
    const link_pos = std.mem.find(u8, css, ".burin [data-burin-id=\"2\"]{color:#060606ff;") orelse return error.MissingStyle;
    try t.expect(std.mem.find(u8, std.mem.sliceTo(css[link_pos..], '}'), "font-family:") == null);
    try t.expect(std.mem.find(u8, css, ".burin [data-burin-style=\"0-3\"]{color:#070707ff;") != null);
    const input_pos = std.mem.find(u8, css, ".burin input:where(:not([type=\"checkbox\"])){") orelse return error.MissingStyle;
    try t.expect(std.mem.find(u8, std.mem.sliceTo(css[input_pos..], '}'), "font-family:") == null);

    out = Writer.fixed(&buf);
    _ = try view(app, "/", &out);
    for ([_]Text{
        "<label><input type=\"checkbox\" data-burin-style=\"0-1\" data-burin-id=\"1\" name=\"check\" value=\"on\">Check</label>",
        "<a href=\"/\" data-burin-id=\"2\" data-burin-nav>Home</a>",
        "<p data-burin-style=\"0-3\">After</p>",
        "<label>Text<input type=\"text\" data-burin-id=\"3\" name=\"text\" value=\"\"></label>",
    }) |part| try t.expect(std.mem.find(u8, out.buffered(), part) != null);

    // Without checkbox typography no label rule is emitted.
    app.styles = &.{};
    const plain = [_]ui.Node{.{ .form = .{ .action = "/save", .children = &.{
        ui.styled(.{ .foreground = 0x010101ff }, .{ .checkbox = .{ .id = 1, .name = "check", .label = "Check" } }),
    } } }};
    app.pages = &.{.{ .path = "/", .title = "Type", .children = &plain }};
    out = Writer.fixed(&buf);
    try stylesheet(app, &out);
    try t.expect(std.mem.find(u8, out.buffered(), "label:has(") == null);
}

test "custom tracks use the same layout in a page and a routed view" {
    const child = ui.Node{ .column = &.{ .{ .text = "One" }, .{ .text = "Two" } } };
    var group = ui.arrangeRuntime(.{ .tracks = &.{ .{}, .{ .weight = 2, .min = 50, .max = 220 } }, .height = .{ .fixed = 480 }, .scroll = true }, &child);
    const app: ui.App = .{ .name = "Layout", .pages = &.{.{ .path = "/", .title = "Home", .children = (&group)[0..1] }} };
    var buf: [16384]u8 = undefined;
    var out = Writer.fixed(&buf);
    try stylesheet(app, &out);
    for ([_]Text{ "flex:0 0 auto;", "flex:2 1 0px;min-height:50px;max-height:220px;", "height:480px;", "overflow:auto;" }) |part| try std.testing.expect(std.mem.find(u8, out.buffered(), part) != null);
    out = Writer.fixed(&buf);
    _ = try view(app, "/", &out);
    try std.testing.expect(std.mem.find(u8, out.buffered(), "data-burin-style=\"0-1\"") != null);
    try std.testing.expect(std.mem.find(u8, out.buffered(), "tabindex=\"0\" data-burin-scroll=\"auto-0-1\"") != null);
    group = ui.arrangeRuntime(.{ .scroll = true, .scroll_id = 37 }, &child);
    out = Writer.fixed(&buf);
    _ = try view(app, "/", &out);
    try std.testing.expect(std.mem.find(u8, out.buffered(), "data-burin-scroll=\"37\"") != null);
    for ([_]ui.Layout{
        .{ .tracks = &.{.{ .fixed = 10 }} },
        .{ .tracks = &.{ .{}, .{ .weight = 0 } } },
        .{ .tracks = &.{ .{}, .{ .fixed = 10, .weight = 1 } } },
        .{ .tracks = &.{ .{}, .{ .min = 200, .max = 100 } } },
    }) |layout| {
        group = ui.arrangeRuntime(layout, &child);
        try std.testing.expectError(error.InvalidTracks, ui.validate(app));
    }
}

test "active link emphasis reaches navigation and page CSS without defeating overrides" {
    const active = ui.Link{ .id = 1, .label = "Home", .path = "/", .active = true };
    var app: ui.App = .{
        .name = "Links",
        .navigation = &.{active},
        .pages = &.{.{ .path = "/", .title = "Home", .children = &.{
            .{ .link = .{ .id = 2, .label = "Page", .path = "/", .active = true } },
            .{ .link = .{ .id = 3, .label = "Custom", .path = "/", .active = true, .style = .{ .weight = 500 } } },
            ui.styled(.{ .weight = 800 }, .{ .link = .{ .id = 4, .label = "Wrapped", .path = "/", .active = true, .style = .{ .weight = 400 } } }),
        } }},
    };
    var buf: [16384]u8 = undefined;
    var out = Writer.fixed(&buf);
    try stylesheet(app, &out);
    inline for (.{ "700", "700", "500", "800" }, 1..) |weight, id| {
        const selector = std.fmt.comptimePrint(".burin [data-burin-id=\"{d}\"]", .{id});
        const pos = std.mem.find(u8, out.buffered(), selector) orelse return error.MissingStyle;
        const rule = std.mem.sliceTo(out.buffered()[pos..], '}');
        try std.testing.expect(std.mem.find(u8, rule, "font-weight:" ++ weight ++ ";") != null);
    }
    app.styles = &.{.{ .role = .link, .style = .{ .weight = 400 } }};
    try std.testing.expectEqual(400, ui.resolve(app, .link, ui.linkOverrides(app, active, .{})).weight);
}

test "images, figures and non-square sprites share script-free document and view parity" {
    const t = std.testing;
    const app: ui.App = .{
        .name = "Media",
        .styles = &.{.{ .role = .caption, .style = .{ .foreground = 0x224466ff, .font_size = 13 } }},
        .pages = &.{.{ .path = "/", .title = "Gallery", .children = &.{
            .{ .image = .{ .src = "/assets/dot.png", .alt = "" } },
            .{ .image = .{ .src = "/assets/icons.png", .alt = "", .width = 32, .height = 16, .sprite = .{ .columns = 2, .rows = 1, .column = 1, .row = 0, .cell_width = 16, .cell_height = 8 } } },
            .{ .figure = .{ .image = .{ .src = "assets/hero.png", .alt = "A <B> & \"C\" 'D'", .width = 120, .height = 60, .fit = .cover, .blend = .multiply }, .caption = "Cap <1> & \"2\" '3'" } },
            .{ .figure = .{ .image = .{ .src = "/assets/sheet.png", .alt = "Cell <3,2> & \"last\"", .width = 96, .height = 32, .fit = .cover, .sprite = .{ .columns = 4, .rows = 3, .column = 3, .row = 2, .cell_width = 24, .cell_height = 16 } } } },
        } }},
    };
    var doc_buf: [8192]u8 = undefined;
    var doc_out = Writer.fixed(&doc_buf);
    try documentWithOptions(app, &.{}, &doc_out, .{});
    try t.expect(std.mem.find(u8, doc_out.buffered(), "<script") == null);

    var view_buf: [4096]u8 = undefined;
    var view_out = Writer.fixed(&view_buf);
    try t.expectEqualStrings("Gallery", try view(app, "/", &view_out));

    const marker = "<main data-burin-view>";
    const start = (std.mem.find(u8, doc_out.buffered(), marker) orelse return error.MissingMain) + marker.len;
    const end = std.mem.find(u8, doc_out.buffered()[start..], "</main>") orelse return error.MissingMainEnd;
    try t.expectEqualStrings(view_out.buffered(), doc_out.buffered()[start..][0..end]);

    const expected =
        "<img data-burin-fit=\"contain\" src=\"/assets/dot.png\" alt=\"\">" ++
        "<svg data-burin-fit=\"contain\" width=\"32\" height=\"16\" aria-hidden=\"true\" viewBox=\"0 0 16 8\" preserveAspectRatio=\"xMidYMid meet\"><svg width=\"16\" height=\"8\" overflow=\"hidden\"><image x=\"-16\" y=\"-0\" width=\"32\" height=\"8\" preserveAspectRatio=\"none\" image-rendering=\"pixelated\" href=\"/assets/icons.png\"/></svg></svg>" ++
        "<figure><img data-burin-fit=\"cover\" data-burin-blend=\"multiply\" width=\"120\" height=\"60\" src=\"assets/hero.png\" alt=\"A &lt;B&gt; &amp; &quot;C&quot; &#39;D&#39;\"><figcaption>Cap &lt;1&gt; &amp; &quot;2&quot; &#39;3&#39;</figcaption></figure>" ++
        "<figure><svg data-burin-fit=\"cover\" width=\"96\" height=\"32\" role=\"img\" aria-label=\"Cell &lt;3,2&gt; &amp; &quot;last&quot;\" viewBox=\"0 0 24 16\" preserveAspectRatio=\"xMidYMid slice\"><svg width=\"24\" height=\"16\" overflow=\"hidden\"><image x=\"-72\" y=\"-32\" width=\"96\" height=\"48\" preserveAspectRatio=\"none\" image-rendering=\"pixelated\" href=\"/assets/sheet.png\"/></svg></svg></figure>";
    try t.expectEqualStrings(expected, view_out.buffered());
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, view_out.buffered(), "<figcaption>"));

    var css_buf: [16384]u8 = undefined;
    var css_out = Writer.fixed(&css_buf);
    try stylesheet(app, &css_out);
    const cap_sel = ".burin :is(small,figcaption){";
    const cap_pos = std.mem.find(u8, css_out.buffered(), cap_sel) orelse return error.MissingFigcaptionStyle;
    const cap_rule = std.mem.sliceTo(css_out.buffered()[cap_pos..], '}');
    try t.expect(std.mem.find(u8, cap_rule, "color:#224466ff;") != null);
    try t.expect(std.mem.find(u8, cap_rule, "font-size:13px;font-weight:600;") != null);
}

test "media shares text role styles with empty wrappers and preserves explicit overrides" {
    const bitmap: ui.Node = .{ .image = .{ .src = "/photo.webp", .alt = "Photo" } };
    const sprite: ui.Node = .{ .figure = .{ .image = .{
        .src = "/icons.webp",
        .alt = "Icon",
        .sprite = .{ .columns = 2, .rows = 1, .column = 1, .row = 0 },
    } } };
    var app: ui.App = .{
        .name = "Media",
        .tokens = .{ .body_font = "Book" },
        .pages = &.{.{ .path = "/", .title = "Media", .children = &.{
            bitmap, ui.styled(.{}, bitmap), sprite, ui.styled(.{}, sprite), ui.styled(.{ .radius = 3 }, sprite),
        } }},
    };
    var buf: [16384]u8 = undefined;
    for ([_]Text{ "border-radius:0px;", "border-radius:12px;" }) |radius| {
        var out = Writer.fixed(&buf);
        try stylesheet(app, &out);
        var css = std.mem.splitSequence(u8, out.buffered(), ".burin [data-burin-fit],.burin :is([data-burin-audio],[data-burin-video]),.burin p{");
        _ = css.first();
        const rules = css.next() orelse return error.MissingMediaRule;
        const base = std.mem.sliceTo(rules, '}');
        try std.testing.expect(std.mem.find(u8, base, radius) != null);
        inline for (.{ "1", "2", "3" }) |n| {
            const key = ".burin [data-burin-style=\"0-" ++ n ++ "\"]{";
            const pos = std.mem.find(u8, rules, key) orelse return error.MissingMediaStyle;
            const local = std.mem.sliceTo(rules[pos + key.len ..], '}');
            if (n[0] == '3') try std.testing.expect(std.mem.find(u8, local, "border-radius:3px;") != null) else try std.testing.expectEqualStrings(base, local);
        }
        app.styles = &.{.{ .role = .text, .style = .{ .radius = 12 } }};
    }
}

test "command document intent survives an omitted digest" {
    const app: ui.App = .{
        .name = "Commands",
        .pages = &.{.{ .path = "/", .title = "Home", .children = &.{} }},
        .commands = &.{.{ .id = 1, .title = "Notice", .action = .{ .toast = .{ .title = "Done" } } }},
    };
    var buf: [4096]u8 = undefined;
    var out = Writer.fixed(&buf);
    try document(app, &.{}, &out);
    try std.testing.expect(std.mem.find(u8, out.buffered(), "data-burin-command-ui") != null);
    try std.testing.expect(std.mem.find(u8, out.buffered(), "data-burin-wasm") == null);
    out = Writer.fixed(&buf);
    var plain = app;
    plain.commands = &.{};
    try document(plain, &.{}, &out);
    try std.testing.expect(std.mem.find(u8, out.buffered(), "data-burin-command-ui") == null);
}

test "script-free slideshow emits a shared clock and stable accessible controls" {
    const labels = [_]ui.Node{ .{ .caption = "A & B" }, .{ .caption = "Other" } };
    const app: ui.App = .{ .name = "Slides", .pages = &.{.{ .title = "Slides", .path = "/", .children = &.{
        ui.arrange(.{ .slides = .{ .clock = .{ .count = 2 } } }, .{ .column = &.{
            ui.arrange(.{ .slides = .captions, .visible_below = 860 }, .{ .column = &labels }),
            ui.arrange(.{ .slides = .{ .dots = .{ .initial = 1 } }, .visible_from = 600 }, .{ .row = &labels }),
        } }),
    } }} };
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try documentWithOptions(app, &.{}, &out.writer, .{});
    const t = std.testing;
    try t.expect(std.mem.find(u8, out.written(), "<script") == null);
    try t.expectEqual(1, std.mem.count(u8, out.written(), "data-burin-layer=\"clock\" data-burin-clock=\"2,6000\""));
    try t.expectEqual(1, std.mem.count(u8, out.written(), "data-burin-layer=\"captions\""));
    try t.expectEqual(1, std.mem.count(u8, out.written(), "data-burin-layer=\"dots\""));
    try t.expectEqual(1, std.mem.count(u8, out.written(), " checked"));
    try t.expect(std.mem.find(u8, out.written(), "value=\"2\" aria-label=\"Other\" checked></label>") != null);
    // Two radio banks per dot share one label.
    try t.expectEqual(2, std.mem.count(u8, out.written(), "aria-label=\"A &amp; B\""));
    try stylesheet(app, &out.writer);
    try t.expect(std.mem.find(u8, out.written(), ":has([data-burin-style=\"0-3\"] input[data-burin-slide][value=\"3\"]:checked){--burin-step:1;") != null);
    try t.expect(std.mem.find(u8, out.written(), "transition:opacity") != null);
    const grid = std.mem.find(u8, out.written(), "{display:grid;grid-template-columns:minmax(0,1fr)") orelse return error.MissingGrid;
    const dots = std.mem.find(u8, out.written(), "{display:flex;justify-content:center;gap:0}") orelse return error.MissingDots;
    const below = std.mem.find(u8, out.written(), "@media (min-width:860px)") orelse return error.MissingUpperBound;
    const from = std.mem.find(u8, out.written(), "@media not all and (min-width:600px)") orelse return error.MissingLowerBound;
    try t.expect(grid < below and below < dots and dots < from);
}

test "slideshow controls are native radios only and preserve style ordinals" {
    const labels = [_]ui.Node{ .{ .caption = "First" }, .{ .caption = "Last" } };
    const dots = comptime ui.arrange(.{ .slides = .{ .dots = .{} } }, .{ .row = &labels });
    const app: ui.App = .{ .name = "Gallery", .pages = &.{.{ .title = "Gallery", .path = "/", .children = &.{
        ui.arrange(.{ .slides = .{ .clock = .{ .count = 2 } } }, .{ .column = &.{
            dots,
            ui.arrange(.{ .slides = .captions }, .{ .column = &.{
                .{ .link = .{ .id = 1, .path = "/", .label = "Home" } },
                .{ .column = &.{.{ .link = .{ .id = 2, .path = "/", .label = "Return" } }} },
            } }),
            dots,
            ui.styled(.{ .padding = 17 }, .{ .text = "After" }),
        } }),
    } }} };
    const t = std.testing;
    var markup = std.Io.Writer.Allocating.init(t.allocator);
    defer markup.deinit();
    _ = try view(app, "/", &markup.writer);
    try t.expectEqual(0, std.mem.count(u8, markup.written(), " checked"));
    // Each dot carries two radios and no link, target or hidden anchor.
    try t.expectEqual(2, std.mem.count(u8, markup.written(), "data-burin-layer=\"dots\""));
    try t.expectEqual(8, std.mem.count(u8, markup.written(), "name=\"burin-slide\""));
    try t.expectEqual(2, std.mem.count(u8, markup.written(), "<a "));
    for ([_]Text{ "burin-frame", "href=\"#", " id=", "<i " }) |gone| try t.expect(std.mem.find(u8, markup.written(), gone) == null);
    try t.expect(std.mem.find(u8, markup.written(), "data-burin-style=\"0-5\">After") != null);

    var css = std.Io.Writer.Allocating.init(t.allocator);
    defer css.deinit();
    try stylesheet(app, &css.writer);
    for ([_]Text{
        ".burin [data-burin-style=\"0-1\"]:has([data-burin-style=\"0-2\"] input[data-burin-slide][value=\"3\"]:checked){--burin-step:1;animation-name:burin-cycle-0-1-2-3;--burin-visibility-1:visible;--burin-pointer-1:auto;}",
        ".burin [data-burin-style=\"0-1\"]:has([data-burin-style=\"0-4\"] input[data-burin-slide][value=\"3\"]:checked){--burin-step:1;animation-name:burin-cycle-0-1-4-3;--burin-visibility-1:visible;--burin-pointer-1:auto;}",
        ".burin [data-burin-style=\"0-1\"]:has(input[data-burin-slide]:focus-visible){animation:none!important}",
        "[data-burin-style=\"0-3\"]>:nth-child(2){grid-area:1/1;visibility:var(--burin-visibility-1);pointer-events:var(--burin-pointer-1)",
        "[data-burin-style=\"0-4\"]>span:has(:focus-visible){outline:",
        "[data-burin-style=\"0-4\"]>span:has(:checked)>label>input:not(:checked){display:none}",
        "[data-burin-style=\"0-4\"]>span>label:has(:checked){pointer-events:none}",
        "[data-burin-style=\"0-5\"]{color:",
        ":has(:is([data-burin-layer=images],[data-burin-layer=captions]):focus-within){animation-play-state:paused}",
    }) |rule| try t.expect(std.mem.find(u8, css.written(), rule) != null);
    for ([_]Text{ ":target", "burin-frame", ">a{", ":is(label,a)" }) |gone| try t.expect(std.mem.find(u8, css.written(), gone) == null);
    try t.expect(std.mem.find(u8, css.written(), ".burin input[data-burin-slide]") == null);
    try t.expect(std.mem.find(u8, css.written(), "input:checked{display:none}") == null);
}

test "slide controls ignore same-name fields and image layers keep image choices" {
    const labels = [_]ui.Node{ .{ .caption = "First" }, .{ .caption = "Last" } };
    const app: ui.App = .{ .name = "Gallery", .pages = &.{.{ .title = "Gallery", .path = "/", .children = &.{
        ui.arrange(.{ .slides = .{ .clock = .{ .count = 2 } } }, .{ .column = &.{
            ui.arrange(.{ .slides = .images }, .{ .column = &.{
                .{ .image = .{ .src = "a.png", .alt = "A", .fit = .cover } },
                .{ .image = .{ .src = "b.png", .alt = "B" } },
            } }),
            ui.arrange(.{ .slides = .{ .dots = .{ .initial = 1 } } }, .{ .row = &labels }),
            .{ .form = .{ .action = "/save", .children = &.{
                .{ .checkbox = .{ .id = 1, .name = "burin-slide", .label = "Pick", .value = "0", .checked = true } },
                .{ .input = .{ .id = 2, .name = "burin-slide", .label = "Note" } },
            } } },
        } }),
    } }} };
    const t = std.testing;
    var markup = std.Io.Writer.Allocating.init(t.allocator);
    defer markup.deinit();
    _ = try view(app, "/", &markup.writer);
    // Only the generated radios carry the marker; caller fields keep their names.
    try t.expectEqual(4, std.mem.count(u8, markup.written(), "data-burin-slide"));
    try t.expectEqual(4, std.mem.count(u8, markup.written(), "<input type=\"radio\" data-burin-slide name=\"burin-slide\""));
    try t.expect(std.mem.find(u8, markup.written(), "<input type=\"checkbox\" data-burin-id=\"1\" name=\"burin-slide\" value=\"0\" checked>") != null);
    try t.expect(std.mem.find(u8, markup.written(), "value=\"2\" aria-label=\"Last\" checked></label>") != null);
    try t.expect(std.mem.find(u8, markup.written(), "data-burin-fit=\"cover\" src=\"a.png\"") != null);

    var css = std.Io.Writer.Allocating.init(t.allocator);
    defer css.deinit();
    try stylesheet(app, &css.writer);
    const sheet = css.written();
    for ([_]Text{
        ".burin [data-burin-style=\"0-1\"]:not(:has(input[data-burin-slide]:checked)){--burin-step:0;",
        ".burin [data-burin-style=\"0-1\"]:has([data-burin-style=\"0-3\"] input[data-burin-slide][value=\"0\"]:checked){--burin-step:0;",
        ".burin [data-burin-style=\"0-1\"]:has(input[data-burin-slide]:focus-visible){animation:none!important}",
        "[data-burin-style=\"0-2\"]{display:grid;grid-template-columns:minmax(0,1fr);grid-template-rows:minmax(0,1fr);align-items:center;gap:0;}",
        "[data-burin-style=\"0-2\"]>:nth-child(1){grid-area:1/1;visibility:var(--burin-visibility-0);pointer-events:var(--burin-pointer-0);width:100%;height:100%;min-height:0;--burin-delta:",
    }) |rule| try t.expect(std.mem.find(u8, sheet, rule) != null);
    // A caller field named burin-slide can neither stop nor select a slide.
    try t.expect(std.mem.find(u8, sheet, "name=burin-slide") == null);
    // Fit and blend come only from each image's own data-burin-fit and data-burin-blend.
    try t.expectEqual(1, std.mem.count(u8, sheet, "mix-blend-mode"));
    try t.expectEqual(2, std.mem.count(u8, sheet, "object-fit"));
    try t.expect(std.mem.find(u8, sheet, ".burin [data-burin-blend=\"multiply\"] { mix-blend-mode: multiply }") != null);
    try t.expect(std.mem.find(u8, sheet, ".burin [data-burin-fit=\"cover\"] { object-fit: cover }") != null);
}

test "slide clocks keep separate timelines and use wide durations" {
    var css = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer css.deinit();
    const labels = [_]ui.Node{ .{ .caption = "One" }, .{ .caption = "Two" }, .{ .caption = "Three" }, .{ .caption = "Four" } };
    const dots = comptime ui.arrange(.{ .slides = .{ .dots = .{} } }, .{ .row = &labels });
    for (0..2) |scope| {
        try slideStyles(&css.writer, .{ .scope = scope, .ordinal = 1 }, .{ .clock = .{
            .count = if (scope == 0) 2 else 4,
            .interval_ms = std.math.maxInt(u32),
        } }, &.{dots}, .{ .scope = scope, .ordinal = 1 }, 0);
    }
    for ([_]Text{
        "burin-cycle-0-1-1 8589934590ms",
        "burin-cycle-1-1-1 17179869180ms",
        "[data-burin-style=\"1-2\"] input[data-burin-slide][value=\"6\"]:checked){--burin-step:3;animation-name:burin-cycle-1-1-2-6;",
        "[data-burin-style=\"1-2\"] input[data-burin-slide][value=\"7\"]:checked){--burin-step:3;animation-name:burin-cycle-1-1-2-7;",
        "@keyframes burin-cycle-1-1-2-7{0%{--burin-step:3;",
        "25%{--burin-step:0;--burin-visibility-3:hidden;--burin-pointer-3:none;--burin-visibility-0:visible;--burin-pointer-0:auto;",
        "100%{--burin-step:3;",
        "@media(prefers-reduced-motion:reduce){.burin [data-burin-style=\"1-1\"]{animation:none!important;--burin-fade:0ms}}",
    }) |rule| try std.testing.expect(std.mem.find(u8, css.written(), rule) != null);
}

/// The clock timeline a checked slide radio selects, as its animation-name.
fn slideTimeline(sheet: Text, clock: Text, group: Text, value: usize) !Text {
    var buf: [256]u8 = undefined;
    const rule = try std.fmt.bufPrint(&buf, ".burin [data-burin-style=\"{s}\"]:has([data-burin-style=\"{s}\"] input[data-burin-slide][value=\"{d}\"]:checked){{", .{ clock, group, value });
    try std.testing.expectEqual(1, std.mem.count(u8, sheet, rule));
    const body = sheet[std.mem.find(u8, sheet, rule).? + rule.len ..];
    const start = (std.mem.find(u8, body, "animation-name:") orelse return error.MissingTimeline) + "animation-name:".len;
    const name = body[start..][0..std.mem.findScalar(u8, body[start..], ';').?];
    // Each timeline has exactly one definition.
    const keyframes = try std.fmt.bufPrint(&buf, "@keyframes {s}{{", .{name});
    try std.testing.expectEqual(1, std.mem.count(u8, sheet, keyframes));
    return name;
}

test "slide dot groups across a breakpoint restart the one clock with their own timelines" {
    const labels = [_]ui.Node{ .{ .caption = "One" }, .{ .caption = "Two" }, .{ .caption = "Three" } };
    const app: ui.App = .{ .name = "Slides", .pages = &.{.{ .title = "Slides", .path = "/", .children = &.{
        ui.arrange(.{ .slides = .{ .clock = .{ .count = 3 } } }, .{ .column = &.{
            ui.arrange(.{ .slides = .captions }, .{ .column = &labels }),
            ui.arrange(.{ .slides = .{ .dots = .{ .initial = 0 } }, .visible_from = 700 }, .{ .row = &labels }),
            ui.arrange(.{ .slides = .{ .dots = .{} }, .visible_below = 700 }, .{ .row = &labels }),
        } }),
    } }} };
    const t = std.testing;
    var markup = std.Io.Writer.Allocating.init(t.allocator);
    defer markup.deinit();
    _ = try view(app, "/", &markup.writer);
    const page = markup.written();
    try t.expectEqual(1, std.mem.count(u8, page, "data-burin-clock="));
    try t.expect(std.mem.find(u8, page, "<script") == null);
    // Both groups share one radio name, so a choice in either unchecks the other.
    try t.expectEqual(12, std.mem.count(u8, page, "<input type=\"radio\" data-burin-slide name=\"burin-slide\""));
    try t.expectEqual(1, std.mem.count(u8, page, " checked"));
    const wide = std.mem.find(u8, page, "data-burin-style=\"0-3\" data-burin-layer=\"dots\"") orelse return error.MissingWide;
    const narrow = std.mem.find(u8, page, "data-burin-style=\"0-4\" data-burin-layer=\"dots\"") orelse return error.MissingNarrow;
    const checked = std.mem.find(u8, page, "value=\"0\" aria-label=\"One\" checked>").?;
    try t.expect(wide < checked and checked < narrow);

    var css = std.Io.Writer.Allocating.init(t.allocator);
    defer css.deinit();
    try stylesheet(app, &css.writer);
    const sheet = css.written();
    try t.expect(std.mem.find(u8, sheet, "@media (min-width:700px)") != null);
    try t.expect(std.mem.find(u8, sheet, "@media not all and (min-width:700px)") != null);
    // The one clock declares its period once and no rule matches a radio by value alone.
    try t.expectEqual(1, std.mem.count(u8, sheet, "animation:burin-cycle-"));
    try t.expect(std.mem.find(u8, sheet, ":has(input[data-burin-slide][value=") == null);

    // Replay the checked radio: the wide initial choice, a resize while the
    // clock advances, then repeated clicks on the first dot of each group.
    // A dot exposes its second bank only while its own group holds the check.
    const Group = enum { wide, narrow };
    var held: Group = .wide;
    var value: usize = 0;
    var playing = try slideTimeline(sheet, "0-1", "0-3", value);
    try t.expectEqualStrings("burin-cycle-0-1-3-0", playing);
    try t.expect(!std.mem.eql(u8, playing, "burin-cycle-0-1-1"));
    for ([_]Group{ .narrow, .narrow, .narrow, .wide, .wide, .narrow }) |clicked| {
        value = if (clicked == held) value ^ 1 else 0;
        held = clicked;
        const next = try slideTimeline(sheet, "0-1", if (held == .wide) "0-3" else "0-4", value);
        // A new animation-name is what restarts the CSS clock at this slide.
        try t.expect(!std.mem.eql(u8, playing, next));
        var buf: [64]u8 = undefined;
        const start = try std.fmt.bufPrint(&buf, "@keyframes {s}{{0%{{--burin-step:0;", .{next});
        try t.expect(std.mem.find(u8, sheet, start) != null);
        playing = next;
    }
}

test "commands add no shell controls and an authored launcher is an ordinary node" {
    const t = std.testing;
    var app: ui.App = .{
        .name = "Commands",
        .pages = &.{.{ .path = "/", .title = "Home", .children = &.{.{ .text = "Only" }} }},
        .commands = &.{.{ .id = 1, .title = "Notice", .binding = .{ .key = 'n' }, .action = .{ .toast = .{ .title = "Done" } } }},
    };
    var buf: [24000]u8 = undefined;
    var out = Writer.fixed(&buf);
    try document(app, &.{}, &out);
    try t.expect(std.mem.find(u8, out.buffered(), "data-burin-command-ui><div class=\"workspace\"><main data-burin-view><p>Only</p></main></div></div>") != null);
    for ([_]Text{ "<header", "<nav", "<button", "data-burin-commands", ">Commands<" }) |absent|
        try t.expect(std.mem.find(u8, out.buffered(), absent) == null);

    app.pages = &.{.{ .path = "/", .title = "Home", .children = &.{
        .{ .row = &.{ .{ .text = "Lead" }, ui.styled(.{ .radius = 3 }, .{ .palette_button = .{ .id = 4, .label = "<Run & \"go\">" } }) } },
        .{ .form = .{ .action = "/save", .children = &.{.{ .palette_button = .{ .id = 5, .label = "Commands" } }} } },
    } }};
    out = Writer.fixed(&buf);
    try document(app, &.{}, &out);
    for ([_]Text{
        "<div class=\"row\"><p>Lead</p><button type=\"button\" data-burin-palette data-burin-style=\"0-1\" data-burin-id=\"4\" aria-haspopup=\"dialog\" hidden>&lt;Run &amp; &quot;go&quot;&gt;</button></div>",
        "data-burin-form=\"0-1\"><button type=\"button\" data-burin-palette data-burin-id=\"5\" aria-haspopup=\"dialog\" hidden>Commands</button></form>",
    }) |part| try t.expect(std.mem.find(u8, out.buffered(), part) != null);
    out = Writer.fixed(&buf);
    try stylesheet(app, &out);
    const css = out.buffered();
    const pos = std.mem.find(u8, css, ".burin [data-burin-style=\"0-1\"]{") orelse return error.MissingStyle;
    const rule = std.mem.sliceTo(css[pos..], '}');
    const submit = ui.resolve(app, .submit, .{});
    var expected: [64]u8 = undefined;
    try t.expect(std.mem.find(u8, rule, try std.fmt.bufPrint(&expected, "background-color:#{x:0>8};", .{submit.background})) != null);
    try t.expect(std.mem.find(u8, rule, "border-radius:3px;") != null);
    try t.expect(std.mem.find(u8, css, "header") == null);
}

test "legacy name and navigation are plain content without a header" {
    const t = std.testing;
    var app: ui.App = .{
        .name = "A&B <\"x\">",
        .show_name = false,
        .navigation = &.{.{ .id = 1, .path = "/", .label = "<Home>" }},
        .pages = &.{.{ .path = "/", .title = "T", .children = &.{} }},
    };
    var buf: [4096]u8 = undefined;
    var out = Writer.fixed(&buf);
    try document(app, &.{}, &out);
    try t.expect(std.mem.find(u8, out.buffered(), "class=\"burin\"><nav><a href=\"/\" data-burin-id=\"1\" data-burin-nav>&lt;Home&gt;</a></nav><div class=\"workspace\">") != null);
    try t.expect(std.mem.find(u8, out.buffered(), "A&amp;B") == null);
    app.show_name = true;
    app.navigation = &.{};
    out = Writer.fixed(&buf);
    try document(app, &.{}, &out);
    try t.expect(std.mem.find(u8, out.buffered(), "class=\"burin\"><p>A&amp;B &lt;&quot;x&quot;&gt;</p><div class=\"workspace\">") != null);
    try t.expect(std.mem.find(u8, out.buffered(), "<header") == null);
}

test "a content width too narrow for the side panel stays one column" {
    const t = std.testing;
    var app: ui.App = .{
        .name = "Narrow",
        .max_width = 300,
        .panel_width = 280,
        .panel_collapse_below = 200,
        .styles = &.{.{ .role = .app, .style = .{ .gap = 20 } }},
        .pages = &.{.{ .path = "/", .title = "T", .children = &.{} }},
        .panel = &.{.{ .text = "Side" }},
    };
    var buf: [16384]u8 = undefined;
    for ([_]u16{ 300, 301, 0 }) |width| {
        app.max_width = width;
        var out = Writer.fixed(&buf);
        try stylesheet(app, &out);
        try t.expect(std.mem.find(u8, out.buffered(), ".burin>:is(p,nav,.workspace){width:100%;") != null);
        try t.expectEqual(width != 300, std.mem.find(u8, out.buffered(), "grid-template-columns:minmax(0,1fr) 280px") != null);
    }
}

test "typed hover and underline styles preserve focus and unstyled host defaults" {
    var buf: [32000]u8 = undefined;
    var out = Writer.fixed(&buf);
    const app: ui.App = .{
        .name = "Catalogue",
        .styles = &.{
            .{ .role = .link, .style = .{ .underline = false, .hover = .{ .foreground = 0x117755ff, .underline = true } } },
            .{ .role = .link, .style = .{ .hover = .{ .background = 0x00000000 } } },
        },
        .pages = &.{.{ .title = "Index", .path = "/", .children = &.{
            .{ .link = .{ .id = 1, .path = "/", .label = "Index", .style = .{ .underline = true, .hover = .{ .foreground = 0x102030ff, .underline = false } } } },
            .{ .form = .{ .action = "/save", .children = &.{
                ui.styled(.{ .hover = .{ .background = 0xdeadbeff } }, .{ .submit = .{ .id = 2, .name = "save", .value = "1", .label = "Save" } }),
            } } },
        } }},
    };
    try stylesheet(app, &out);
    for ([_]Text{
        ":is(.burin a):hover{color:#117755ff;background-color:#00000000;text-decoration-line:underline;}",
        "text-decoration-line:underline;",
        "[data-burin-id=\"1\"]:hover{color:#102030ff;background-color:#00000000;text-decoration-line:none;}",
        "[data-burin-style=\"0-1\"]:hover{box-shadow:none;background-color:#deadbeff;}",
        "button:hover { box-shadow: 0 0 0 2px",
        ".burin :focus-visible { outline: var(--burin-focus-ring,",
    }) |fragment| try std.testing.expect(std.mem.find(u8, out.buffered(), fragment) != null);
}

test "identified disclosures render their state on a focusable summary" {
    const app: ui.App = .{ .name = "Disclose", .pages = &.{.{ .path = "/", .title = "Home", .children = &.{
        .{ .disclosure = .{ .id = 7, .summary = "<More>", .children = &.{.{ .link = .{ .id = 8, .label = "Inner", .path = "/" } }} } },
        .{ .disclosure = .{ .id = 9, .summary = "Open", .open = true, .children = &.{} } },
        .{ .disclosure = .{ .summary = "Legacy", .open = true, .children = &.{} } },
    } }} };
    var state: ui.State = .{};
    var buf: [8192]u8 = undefined;
    for (0..3) |step| {
        if (step != 0) _ = try state.activate(app, 7);
        var out = Writer.fixed(&buf);
        try document(app, &state, &out);
        const markup = out.buffered();
        // Closed children stay in the document for the browser to reveal.
        const first = if (step == 1)
            "<details open><summary data-burin-id=\"7\">&lt;More&gt;</summary><a href=\"/\" data-burin-id=\"8\""
        else
            "<details><summary data-burin-id=\"7\">&lt;More&gt;</summary><a href=\"/\" data-burin-id=\"8\"";
        for ([_]Text{ first, "<details open><summary data-burin-id=\"9\">Open</summary></details>", "<details open><summary>Legacy</summary></details>" }) |part|
            try std.testing.expect(std.mem.find(u8, markup, part) != null);
    }
}

const surface_app: ui.App = .{
    .name = "Station",
    .pages = &.{
        .{ .path = "/", .title = "Station", .children = &.{
            .{ .link = .{ .id = 1, .label = "Room", .path = "/room", .query = "q=it's&n=%26" } },
        } },
        .{ .path = "/room", .title = "Room", .children = &.{
            .{ .action = .{ .id = 2, .label = "Full \"screen\"", .active_label = "Exit <full>", .does = .{ .fullscreen = .{ .embed = 4 } } } },
            .{ .action = .{ .id = 3, .label = "Lock", .enabled = false, .does = .{ .pointer_lock = .{ .embed = 4 } } } },
            .{ .embed = .{ .id = 4, .src = "/signal", .title = "Signal & noise", .allow = .{ .fullscreen = true } } },
            .{ .embed = .{ .id = 5, .src = "/map", .title = "<Map>", .forward_location = true, .focus = false } },
        } },
    },
};

test "embeds and actions escape their attributes and start inert" {
    var buf: [8192]u8 = undefined;
    var out = Writer.fixed(&buf);
    try documentWithOptions(surface_app, &.{ .page = 1 }, &out, .{});
    for ([_]Text{
        "<button type=\"button\" data-burin-id=\"2\" data-burin-action=\"fullscreen\" data-burin-target=\"4\"" ++
            " data-burin-active-label=\"Exit &lt;full&gt;\" data-burin-hint=\"Press Esc to exit fullscreen\"" ++
            " data-burin-touch-hint=\"Exit fullscreen\" aria-pressed=\"false\" hidden>Full &quot;screen&quot;</button>",
        "<button type=\"button\" data-burin-id=\"3\" data-burin-action=\"pointer_lock\" data-burin-target=\"4\"" ++
            " aria-pressed=\"false\" disabled hidden>Lock</button>",
        "<div data-burin-surface data-burin-style=\"1-1\" data-burin-id=\"4\"><iframe title=\"Signal &amp; noise\" src=\"/signal\"" ++
            " allow=\"fullscreen &#39;self&#39;; microphone &#39;none&#39;; gamepad &#39;none&#39;; autoplay &#39;none&#39;\"" ++
            " data-burin-focus></iframe></div>",
        "data-burin-id=\"5\"><iframe title=\"&lt;Map&gt;\" data-burin-src=\"/map\" allow=",
        "></iframe><noscript><a href=\"/map\">&lt;Map&gt;</a></noscript></div>",
    }) |part| try std.testing.expect(std.mem.find(u8, out.buffered(), part) != null);
}

test "only a page with an embed or an action carries their script and styles" {
    const t = std.testing;
    const traces = [_]Text{ "surface-v1", "data-burin-surface", "data-burin-action", "burin-exit", "requestFullscreen" };
    var buf: [96000]u8 = undefined;
    var out = Writer.fixed(&buf);
    for ([_]Styles{ .embedded, .{ .linked = shared_styles } }) |choice| for ([_]bool{ false, true }) |navigation| {
        const options: DocumentOptions = .{ .styles = choice, .navigation = navigation };
        out.end = 0;
        try documentWithOptions(surface_app, &.{}, &out, options);
        for (traces) |trace| try t.expect(std.mem.find(u8, out.buffered(), trace) == null);
        out.end = 0;
        try documentWithOptions(surface_app, &.{ .page = 1 }, &out, options);
        try t.expectEqual(1, std.mem.count(u8, out.buffered(), "<script defer src=\"/_burin/surface-v1.js\"></script>"));
        try t.expectEqual(choice == .embedded, std.mem.find(u8, out.buffered(), "@keyframes burin-exit") != null);
    };
    // An app without these nodes has none of their styles at all.
    const text: ui.App = .{ .name = "Plain", .pages = &.{.{ .path = "/", .title = "Plain", .children = &.{.{ .text = "Hi" }} }} };
    out.end = 0;
    try stylesheet(text, &out);
    for (traces) |trace| try t.expect(std.mem.find(u8, out.buffered(), trace) == null);
    // The panel belongs to every document.
    var shell = text;
    shell.panel = surface_app.pages[1].children;
    out.end = 0;
    try documentWithOptions(shell, &.{}, &out, .{});
    try t.expect(std.mem.find(u8, out.buffered(), traces[0]) != null);

    const asset = html.navigationAsset("/_burin/surface-v1.js").?;
    try t.expectEqualStrings("text/javascript; charset=utf-8", asset.content_type);
    try t.expect(std.mem.find(u8, asset.body, "requestFullscreen") != null);
}

test "the client router leaves embedded pages to full documents" {
    const t = std.testing;
    var buf: [4096]u8 = undefined;
    var out = Writer.fixed(&buf);
    try t.expectError(error.NativeRoute, view(surface_app, "/room?band=7", &out));
    try t.expectError(error.SurfaceInSession, documentWithOptions(surface_app, &.{ .page = 1 }, &out, .{ .navigation = true, .session = true }));
    try t.expectError(error.SurfaceInSession, workspace(surface_app, &.{ .page = 1 }, &out, .{ .navigation = true, .session = true }));
    // An embed in the panel would otherwise keep the previous page's query.
    var shell = surface_app;
    shell.pages = &.{.{ .path = "/", .title = "Station", .children = &.{} }};
    shell.panel = &.{.{ .embed = .{ .id = 9, .src = "/map", .title = "Map", .forward_location = true } }};
    try t.expectError(error.NativeRoute, view(shell, "/?room=2", &out));
    try t.expectEqual(0, out.buffered().len);
    try t.expectEqualStrings("Station", try view(surface_app, "/", &out));
    try t.expectEqualStrings("<a href=\"/room?q=it&#39;s&amp;n=%26\" data-burin-id=\"1\" data-burin-nav>Room</a>", out.buffered());
}

test "documents link a custom stylesheet or embed exactly the served one" {
    const t = std.testing;
    var buf: [48000]u8 = undefined;
    var css_buf: [32000]u8 = undefined;
    var out = Writer.fixed(&buf);
    var css = Writer.fixed(&css_buf);
    const state: ui.State = .{ .page = 1 };
    try documentWithOptions(surface_app, &state, &out, .{});
    try t.expect(std.mem.find(u8, out.buffered(), "</title><link rel=\"stylesheet\" href=\"/_burin/components.css\"><script") != null);
    try t.expect(std.mem.find(u8, out.buffered(), "data-burin-styles") == null);

    out.end = 0;
    try documentWithOptions(surface_app, &state, &out, .{ .styles = .{ .linked = "/styles/room-4f1c.css" } });
    try t.expectEqual(1, std.mem.count(u8, out.buffered(), "rel=\"stylesheet\""));
    try t.expect(std.mem.find(u8, out.buffered(), "<link rel=\"stylesheet\" data-burin-styles href=\"/styles/room-4f1c.css\"></head><body>") != null);

    out.end = 0;
    try stylesheet(surface_app, &css);
    try documentWithOptions(surface_app, &state, &out, .{ .styles = .embedded });
    try t.expect(std.mem.find(u8, out.buffered(), "rel=\"stylesheet\"") == null);
    const open = "<style data-burin-styles>";
    const start = (std.mem.find(u8, out.buffered(), open) orelse return error.MissingStyle) + open.len;
    const len = std.mem.find(u8, out.buffered()[start..], "</style></head><body>") orelse return error.MissingStyle;
    try t.expectEqualStrings(css.buffered(), out.buffered()[start..][0..len]);

    out.end = 0;
    for ([_]Text{ "", "styles.css", "//cdn.example/a.css", "/a/../b.css", "/a.css\"><script>" }) |path|
        try t.expectError(error.InvalidPath, documentWithOptions(surface_app, &state, &out, .{ .styles = .{ .linked = path } }));
    try t.expectEqual(0, out.buffered().len);
}

test "audio and audio_deck emit escaped semantic markup and load audio script only when enabled" {
    const app: ui.App = .{
        .name = "Listen",
        .pages = &.{.{
            .path = "/",
            .title = "Audio compare",
            .children = &.{
                .{ .audio_deck = .{ .group = "ab", .label = "A/B <Deck>", .target_lufs_tenth = -140, .loudness_match = true, .hotkeys = true } },
                .{ .audio = .{ .src = "/media/take%20a.wav", .label = "Take <A>", .group = "ab", .hotkey = 'A', .lufs_tenth = -5, .peak_dbfs_tenth = 12, .target_lufs_tenth = -140, .caption = "Note & \"detail\"" } },
                .{ .audio = .{ .src = "/media/solo.wav", .label = "Solo", .lufs_tenth = 0 } },
            },
        }},
    };
    var state: ui.State = .{};
    var buf: [16384]u8 = undefined;
    var out = Writer.fixed(&buf);
    try documentWithOptions(app, &state, &out, .{ .fragments = true, .audio = true });
    const markup = out.buffered();
    for ([_]Text{
        "<script defer src=\"/_burin/audio-v1.js\"></script>",
        "<section data-burin-audio-deck data-burin-audio-group=\"ab\" data-burin-audio-match=\"on\" data-burin-audio-hotkeys=\"on\" data-burin-audio-target=\"-14.0\">",
        "<strong>A/B &lt;Deck&gt;</strong>",
        "<button type=\"button\" data-burin-audio-toggle aria-pressed=\"false\">Play</button>",
        "<button type=\"button\" data-burin-audio-match-toggle aria-pressed=\"true\">LUFS Match: ON</button>",
        "data-burin-audio-lufs=\"-0.5\"",
        "data-burin-audio-peak=\"1.2\"",
        "data-burin-audio-hotkey=\"A\"",
        "Take &lt;A&gt; [A]</button>",
        "<small data-burin-audio-metrics>-0.5 LUFS \xC2\xB7 1.2 dBFS</small>",
        "<audio controls preload=\"metadata\" src=\"/media/take%20a.wav\"></audio>",
        "<figcaption>Note &amp; &quot;detail&quot;</figcaption>",
        "<small>Solo</small><small data-burin-audio-metrics>0.0 LUFS</small>",
    }) |part| {
        try std.testing.expect(std.mem.find(u8, markup, part) != null);
    }
    try std.testing.expect(std.mem.find(u8, markup, " style=") == null);
    try std.testing.expect(std.mem.find(u8, markup, "<script>") == null);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, markup, "class=\"audio"));

    var styled_app = app;
    styled_app.styles = &.{
        .{ .role = .card, .style = .{ .radius = 9 } },
        .{ .role = .text, .style = .{ .radius = 5 } },
    };
    var css_buf: [16384]u8 = undefined;
    var css_out = Writer.fixed(&css_buf);
    try stylesheet(styled_app, &css_out);
    const css = css_out.buffered();
    try std.testing.expect(std.mem.find(u8, css, ".burin article,.burin [data-burin-audio-deck]{") != null);
    try std.testing.expect(std.mem.find(u8, css, ".burin [data-burin-fit],.burin :is([data-burin-audio],[data-burin-video]),.burin p{") != null);
    try std.testing.expect(std.mem.find(u8, css, "border-radius:9px;") != null);
    try std.testing.expect(std.mem.find(u8, css, "border-radius:5px;") != null);
}

test "documents validate and write an icon, color schemes and a theme color" {
    const t = std.testing;
    const app: ui.App = .{ .name = "Head", .pages = &.{.{ .path = "/", .title = "Head", .children = &.{} }} };
    var buf: [2048]u8 = undefined;
    var out = Writer.fixed(&buf);
    try documentWithOptions(app, &.{}, &out, .{});
    for ([_]Text{ "color-scheme", "theme-color", "rel=\"icon\"", "<script" }) |absent| try t.expect(std.mem.find(u8, out.buffered(), absent) == null);

    out.end = 0;
    try documentWithOptions(app, &.{}, &out, .{ .icon = "https://cdn.example.org/icon.svg?a=1&b='2'", .color_scheme = .light_dark, .theme_color = 0x00aaffff });
    const head = "<meta name=\"color-scheme\" content=\"light dark\"><meta name=\"theme-color\" content=\"#00aaff\">" ++
        "<link rel=\"icon\" href=\"https://cdn.example.org/icon.svg?a=1&amp;b=&#39;2&#39;\"></head>";
    try t.expect(std.mem.find(u8, out.buffered(), head) != null);

    out.end = 0;
    for ([_]Text{ "", "icon.svg", "//cdn.example/icon.svg", "javascript:alert(1)", "data:image/svg+xml,x", "/icons/", "/a/../icon.svg", "/icon.svg\"><script>" }) |bad|
        try t.expectError(error.InvalidPath, documentWithOptions(app, &.{}, &out, .{ .icon = bad }));
    for ([_]u32{ 0, 0x00aaff00, 0x00aafffe }) |bad|
        try t.expectError(error.InvalidThemeColor, documentWithOptions(app, &.{}, &out, .{ .theme_color = bad }));
    try t.expectEqual(0, out.buffered().len);
}

test "lazy and linked images, videos and code escape their markup" {
    const t = std.testing;
    const app: ui.App = .{ .name = "Media", .pages = &.{.{ .path = "/", .title = "Media", .children = &.{
        .{ .image = .{ .src = "/a.png", .alt = "Plan <A>", .lazy = true, .href = "https://cdn.example.org/a.png?w=1&h='2'" } },
        .{ .figure = .{ .image = .{ .src = "/s.png", .alt = "Cell", .href = "/full.png", .sprite = .{ .columns = 1, .rows = 1, .column = 0, .row = 0 } }, .caption = "One" } },
        .{ .video = .{ .src = "/tour.mp4", .label = "Tour \"1\"", .poster = "/tour.png", .caption = "A & B", .width = 640, .height = 360 } },
        .{ .video = .{ .src = "https://media.example.org/b.webm?x&y", .label = "B" } },
        .{ .code = .{ .text = "\n{\"a\": \"<b>&\"}\n", .label = "JSON" } },
        ui.styled(.{ .font_family = "Mono" }, .{ .code = .{ .text = "x" } }),
    } }} };
    var buf: [4096]u8 = undefined;
    var out = Writer.fixed(&buf);
    _ = try view(app, "/", &out);
    for ([_]Text{
        "<a data-burin-media href=\"https://cdn.example.org/a.png?w=1&amp;h=&#39;2&#39;\" target=\"_blank\" rel=\"noopener\">" ++
            "<img data-burin-fit=\"contain\" loading=\"lazy\" src=\"/a.png\" alt=\"Plan &lt;A&gt;\"></a>",
        "<figure><a data-burin-media href=\"/full.png\" target=\"_blank\" rel=\"noopener\"><svg ",
        "</svg></svg></a><figcaption>One</figcaption></figure>",
        "<figure data-burin-video><video controls preload=\"metadata\" playsinline src=\"/tour.mp4\" poster=\"/tour.png\"" ++
            " aria-label=\"Tour &quot;1&quot;\" width=\"640\" height=\"360\"></video><figcaption>A &amp; B</figcaption></figure>",
        "<video controls preload=\"metadata\" playsinline src=\"https://media.example.org/b.webm?x&amp;y\" aria-label=\"B\"></video></figure>",
        "<pre data-burin-code data-burin-style=\"0-1\" tabindex=\"0\" role=\"region\" aria-label=\"JSON\"><code>\n{&quot;a&quot;: &quot;&lt;b&gt;&amp;&quot;}\n</code></pre>",
        "<pre data-burin-code data-burin-style=\"0-2\" tabindex=\"0\"><code>x</code></pre>",
    }) |part| try t.expect(std.mem.find(u8, out.buffered(), part) != null);

    var css_buf: [32000]u8 = undefined;
    var css = Writer.fixed(&css_buf);
    try stylesheet(app, &css);
    try t.expect(std.mem.find(u8, css.buffered(), ".burin [data-burin-style=\"0-2\"]>code{font-family:\"Mono\",ui-monospace,monospace}") != null);
    try t.expect(std.mem.find(u8, css.buffered(), ".burin [data-burin-style=\"0-1\"]>code") == null);
}

test "copy and toggle buttons link one script and stay routable" {
    const t = std.testing;
    const app: ui.App = .{ .name = "Controls", .pages = &.{
        .{ .path = "/", .title = "Controls", .children = &.{
            .{ .action = .{ .id = 1, .label = "Copy", .active_label = "Copied!", .does = .{ .copy = .{ .text = "a\r\n\"<b>\" & 'c'" } } } },
            .{ .action = .{ .id = 2, .label = "Filters", .enabled = false, .does = .{ .toggle = .{ .disclosure = 3 } } } },
            .{ .disclosure = .{ .id = 3, .summary = "All \"filters\"", .overlay = true, .children = &.{.{ .text = "None" }} } },
        } },
        .{ .path = "/plain", .title = "Plain", .children = &.{} },
    } };
    var buf: [16384]u8 = undefined;
    var out = Writer.fixed(&buf);
    const markup = "<button type=\"button\" data-burin-id=\"1\" data-burin-copy=\"a&#13;\n&quot;&lt;b&gt;&quot; &amp; &#39;c&#39;\"" ++
        " data-burin-active-label=\"Copied!\" data-burin-label=\"Copy\">Copy</button>" ++
        "<button type=\"button\" data-burin-id=\"2\" data-burin-toggle=\"3\" aria-expanded=\"false\" disabled>Filters</button>" ++
        "<details data-burin-overlay><summary data-burin-id=\"3\">All &quot;filters&quot;</summary>" ++
        "<div data-burin-box role=\"dialog\" tabindex=\"-1\" aria-label=\"All &quot;filters&quot;\"><p>None</p></div></details>";
    try t.expectEqualStrings("Controls", try view(app, "/", &out));
    try t.expectEqualStrings(markup, out.buffered());

    // Every page links it, because a visit can bring the buttons in.
    for ([_]DocumentOptions{ .{}, .{ .fragments = true }, .{ .navigation = true }, .{ .navigation = true, .session = true } }) |options| for (0..2) |page| {
        out.end = 0;
        try documentWithOptions(app, &.{ .page = page }, &out, options);
        try t.expectEqual(1, std.mem.count(u8, out.buffered(), "navigation-v1.js"));
        const only = std.mem.find(u8, out.buffered(), "<script defer src=\"/_burin/navigation-v1.js\" data-burin-controls></script>") != null;
        try t.expectEqual(!options.navigation, only);
        try t.expect(std.mem.find(u8, out.buffered(), "surface-v1") == null);
    };

    out.end = 0;
    try stylesheet(app, &out);
    // The summary covers the padding of its disclosure, whatever the app sets.
    const rule = std.mem.find(u8, out.buffered(), ".burin details{") orelse return error.MissingStyle;
    try t.expect(std.mem.find(u8, std.mem.sliceTo(out.buffered()[rule..], '}'), "padding:10px;") != null);
    try t.expect(std.mem.find(u8, std.mem.sliceTo(out.buffered()[rule..], '}'), "--burin-inset:10px;") != null);
}
