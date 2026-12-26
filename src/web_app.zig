//! Browser page and host contract for a WebGL2 app written in Zig (`web_app.zig`)
//!
//! `renderHtml` and `renderCss` write the page, and `hosts/web/burin_app.mjs` runs it. The app
//! module decides everything. The host only moves bytes and performs the browser effects that
//! the app queues as `EffectCommand` records.
//!
//! Serve the page with `script-src 'self' 'wasm-unsafe-eval'` and `style-src 'self'`. Browsers
//! need the first token to compile any Wasm. The page has no inline script or style.
//!
//! The host calls the exports below when they exist. Only `memory` is required. Pointers and
//! lengths are `u32`, and every record table is little-endian.
//!
//!   App, shared with `wasm_api.zig`:
//!     burin_wasm_init(w, h) i32                            0 on success
//!     burin_wasm_etch_island_step(w: f32, h: f32, dt_ns: u64) u32   instance count
//!     burin_wasm_etch_island_instances_ptr() ptr
//!     burin_wasm_etch_drain_dom_patches() u32, burin_wasm_dom_patch_buf_ptr() ptr
//!     burin_wasm_etch_invoke_node(id), burin_wasm_etch_focus_node(id)
//!     burin_wasm_etch_set_value(id, ptr, len), burin_wasm_etch_navigate(ptr, len)
//!     burin_wasm_pointer_down(x, y), burin_wasm_pointer_move(x, y), burin_wasm_pointer_up()
//!     burin_wasm_wheel(dy), burin_wasm_key_char(byte), burin_wasm_key_enter()
//!     burin_wasm_key_backspace(), burin_wasm_cursor_kind() u32
//!   App:
//!     burin_app_resize(w: f32, h: f32, scale: f32)
//!     burin_app_key(key_code, down, modifiers) u32         nonzero when handled
//!     burin_app_glyph_atlas_ptr() ptr, burin_app_image_atlas_ptr() ptr
//!                                                          `wasm_bridge.AtlasTextureDescriptor`
//!     burin_app_overlay_ptr() ptr, burin_app_overlay_count() u32         `OverlayRect` table
//!     burin_app_effects_ptr() ptr, burin_app_effects_count() u32         `EffectCommand` table
//!     burin_app_effects_ack(count)                         the host has copied `count` commands
//!     burin_app_input_ptr() ptr, burin_app_input_cap() u32 buffer that the host fills
//!     burin_app_effect_done(request_id, `EffectOutcome`, value, len)
//!     burin_app_field_input(slot_index, len)
//!     burin_app_lock(`LockReason`)
//!   Companion, which shares no memory with the app:
//!     burin_companion_input_ptr() ptr, burin_companion_input_cap() u32
//!     burin_companion_output_ptr() ptr, burin_companion_output_cap() u32
//!     burin_companion_receive(`EffectOp`, slot_index, len) `.none` marks a field edit
//!     burin_companion_call_*(len) i32                      output length, or a negative error
//!     burin_companion_wipe()
//!
//! Input and output buffers are valid only during the call that announces them. The host zeroes
//! them afterwards.

const std = @import("std");
const assert = std.debug.assert;
const html = @import("html.zig");
const Writer = std.Io.Writer;

pub const max_field_slots: usize = 32;
pub const max_url_len: usize = 2048;
pub const max_text_len: usize = 1024;
/// Commands that one `burin_app_effects_count` call may announce.
pub const max_effects: usize = 16;
/// Browsers fill at most this many random bytes per call.
pub const max_random_bytes: u32 = 65536;

// ---------------------------------------------------------------------------
// Binary contract shared with hosts/web/burin_app.mjs
// ---------------------------------------------------------------------------

/// Edge-triggered: the host acts when the bit changes from 0 to 1.
pub const overlay_focus: u8 = 1 << 0;
pub const overlay_disabled: u8 = 1 << 1;
/// Edge-triggered: empties the field.
pub const overlay_clear: u8 = 1 << 2;

/// Places one native field over the canvas, in CSS pixels. Slots without a record stay hidden.
pub const OverlayRect = extern struct {
    slot_index: u16 = 0,
    visible: u8 = 0,
    flags: u8 = 0,
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,
    font_size: f32 = 16,
    reserved: [3]u32 = @splat(0),

    pub fn assertInvariants(self: *const OverlayRect, slot_count: usize) void {
        assert(slot_count <= max_field_slots);
        assert(self.slot_index < slot_count);
        assert(self.visible <= 1);
        assert(self.flags & ~(overlay_focus | overlay_disabled | overlay_clear) == 0);
        for ([_]f32{ self.x, self.y, self.w, self.h, self.font_size }) |value| assert(std.math.isFinite(value));
        assert(self.w >= 0 and self.h >= 0 and self.font_size > 0);
        assert(std.mem.allEqual(u32, &self.reserved, 0));
    }
};

pub const EffectOp = enum(u8) {
    none = 0,
    /// `target` URL, `meta` "Name: value" lines, `body`, and `value` as the response limit.
    /// Completes with the HTTP status and the raw body.
    http_fetch = 1,
    /// `value` bytes from the browser's secure generator.
    random_bytes = 2,
    /// Digest of `body`.
    sha256_digest = 3,
    /// `target` file name, `meta` MIME type, `body` contents.
    file_download = 4,
    /// Opens the file field `slot_index`. Completes with the byte count and the bytes.
    open_file_picker = 5,
    /// `body` as UTF-8.
    clipboard_write = 6,
    /// `value` milliseconds without input before a lock. 0 turns the timer off.
    idle_timer_config = 7,
    /// `target` export name below `companion_call_prefix`, `body` input.
    companion_call = 8,
};

pub const HttpMethod = enum(u8) {
    get = 0,
    post = 1,
    put = 2,
    patch = 3,
    delete = 4,
    head = 5,
};

/// How an effect ended. `value` and the bytes are meaningful only for `ok`.
pub const EffectOutcome = enum(u8) {
    ok = 0,
    /// The host refused the command.
    rejected = 1,
    /// The browser could not perform it.
    failed = 2,
    too_large = 3,
    /// The user dismissed it, or a lock came first.
    cancelled = 4,
};

pub const LockReason = enum(u8) {
    explicit = 0,
    pagehide = 1,
    blur = 2,
    idle = 3,
    dispose = 4,
};

pub const companion_call_prefix = "burin_companion_call_";

/// Lets `http_fetch` leave the page's origin. Such requests never carry credentials.
pub const effect_cross_origin: u8 = 1 << 0;
/// Sends the resulting bytes to the companion, along with `slot_index`. The app learns only
/// `value`. File fields marked `FieldFlags.companion` behave this way without the flag.
pub const effect_to_companion: u8 = 1 << 1;
/// Zeroes `body` in the app's memory once the host has copied it.
pub const effect_wipe_body: u8 = 1 << 2;
/// With `idle_timer_config`: also lock when the window loses focus.
pub const effect_lock_on_blur: u8 = 1 << 3;

/// A byte range in the app's own linear memory.
pub const WireSlice = extern struct {
    ptr: u32 = 0,
    len: u32 = 0,

    pub fn of(bytes: []const u8) error{AddressTooLarge}!WireSlice {
        if (bytes.len == 0) return .{};
        return .{
            .ptr = std.math.cast(u32, @intFromPtr(bytes.ptr)) orelse return error.AddressTooLarge,
            .len = std.math.cast(u32, bytes.len) orelse return error.AddressTooLarge,
        };
    }
};

/// One queued browser effect. The host copies all three slices before it calls
/// `burin_app_effects_ack`, so the app may reuse their memory from then on.
pub const EffectCommand = extern struct {
    op: EffectOp = .none,
    flags: u8 = 0,
    method: HttpMethod = .get,
    reserved0: u8 = 0,
    request_id: u32 = 0,
    slot_index: u16 = 0,
    reserved1: u16 = 0,
    value: u32 = 0,
    target: WireSlice = .{},
    meta: WireSlice = .{},
    body: WireSlice = .{},
    reserved2: [2]u32 = @splat(0),

    pub fn assertInvariants(self: *const EffectCommand) void {
        assert(self.reserved0 == 0 and self.reserved1 == 0);
        assert(std.mem.allEqual(u32, &self.reserved2, 0));
        assert(self.flags & effect_cross_origin == 0 or self.op == .http_fetch);
        assert(self.flags & effect_lock_on_blur == 0 or self.op == .idle_timer_config);
        assert(self.flags & effect_to_companion == 0 or switch (self.op) {
            .http_fetch, .random_bytes, .sha256_digest, .open_file_picker => true,
            else => false,
        });
        assert(self.op != .random_bytes or (self.value > 0 and self.value <= max_random_bytes));
        assert(self.target.len <= max_url_len);
    }
};

comptime {
    assert(@sizeOf(OverlayRect) == 36 and @alignOf(OverlayRect) == 4);
    assert(@offsetOf(OverlayRect, "slot_index") == 0);
    assert(@offsetOf(OverlayRect, "visible") == 2);
    assert(@offsetOf(OverlayRect, "flags") == 3);
    assert(@offsetOf(OverlayRect, "x") == 4);
    assert(@offsetOf(OverlayRect, "y") == 8);
    assert(@offsetOf(OverlayRect, "w") == 12);
    assert(@offsetOf(OverlayRect, "h") == 16);
    assert(@offsetOf(OverlayRect, "font_size") == 20);
    assert(@offsetOf(OverlayRect, "reserved") == 24);

    assert(@sizeOf(EffectCommand) == 48 and @alignOf(EffectCommand) == 4);
    assert(@offsetOf(EffectCommand, "op") == 0);
    assert(@offsetOf(EffectCommand, "flags") == 1);
    assert(@offsetOf(EffectCommand, "method") == 2);
    assert(@offsetOf(EffectCommand, "request_id") == 4);
    assert(@offsetOf(EffectCommand, "slot_index") == 8);
    assert(@offsetOf(EffectCommand, "value") == 12);
    assert(@offsetOf(EffectCommand, "target") == 16);
    assert(@offsetOf(EffectCommand, "meta") == 24);
    assert(@offsetOf(EffectCommand, "body") == 32);
    assert(@offsetOf(EffectCommand, "reserved2") == 40);
}

// ---------------------------------------------------------------------------
// Page description
// ---------------------------------------------------------------------------

/// Colors are `#rgb`, `#rgba`, `#rrggbb`, `#rrggbbaa` or `rgb(r, g, b)`.
pub const ThemeColors = struct {
    background: []const u8,
    surface: []const u8,
    text: []const u8,
    accent: []const u8,
    border: []const u8,
    danger: []const u8,

    pub const night: ThemeColors = .{
        .background = "#0f1216",
        .surface = "#161b22",
        .text = "#e6edf3",
        .accent = "#38bdf8",
        .border = "#2a323d",
        .danger = "#f87171",
    };
    pub const day: ThemeColors = .{
        .background = "#ffffff",
        .surface = "#f6f8fa",
        .text = "#1f2328",
        .accent = "#0969da",
        .border = "#d0d7de",
        .danger = "#cf222e",
    };

    fn isValid(self: ThemeColors) bool {
        inline for (@typeInfo(ThemeColors).@"struct".field_names) |name| {
            if (!isColor(@field(self, name))) return false;
        }
        return true;
    }

    fn write(self: ThemeColors, w: *Writer) Writer.Error!void {
        inline for (@typeInfo(ThemeColors).@"struct".field_names) |name| {
            assert(isColor(@field(self, name)));
            try w.writeAll("--burin-" ++ name ++ ":");
            try w.writeAll(@field(self, name));
            try w.writeAll(";");
        }
    }
};

pub const ThemeMode = enum { dark, light, system };

pub const FieldKind = enum { text, password, search, multiline, checkbox, file };

pub const FieldFlags = packed struct(u8) {
    /// The field's bytes go to the companion and never enter the app's memory.
    companion: bool = false,
    read_only: bool = false,
    spellcheck: bool = false,
    padding: u5 = 0,
};

/// A native field that the app places over its canvas. Its index in `ShellSpec.field_slots` is
/// the `slot_index` of the binary records.
pub const FieldSlot = struct {
    /// Letters, digits, `-` and `_`. Also the field's form name.
    id: []const u8,
    kind: FieldKind = .text,
    aria_label: []const u8,
    placeholder: []const u8 = "",
    /// Empty turns autocomplete off.
    autocomplete: []const u8 = "",
    /// File types for `.file`, such as ".json,image/png".
    accept: []const u8 = "",
    /// UTF-16 units for text, bytes for files.
    max_len: u32 = 4096,
    tab_index: i16 = 0,
    flags: FieldFlags = .{},

    fn isValid(self: FieldSlot) bool {
        if (self.id.len == 0 or self.id.len > 64) return false;
        for (self.id) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
        if (self.aria_label.len == 0 or !isText(self.aria_label)) return false;
        if (!isText(self.placeholder) or !isText(self.autocomplete) or !isText(self.accept)) return false;
        if (self.accept.len != 0 and self.kind != .file) return false;
        // HTML has no read-only checkbox or file input.
        if (self.flags.read_only and (self.kind == .checkbox or self.kind == .file)) return false;
        return self.max_len > 0 and self.tab_index >= -1 and self.flags.padding == 0;
    }

    fn write(self: FieldSlot, w: *Writer, index: usize) Writer.Error!void {
        assert(index < max_field_slots);
        assert(self.isValid());
        try w.writeAll(switch (self.kind) {
            .multiline => "<textarea",
            .text => "<input type=\"text\"",
            .password => "<input type=\"password\"",
            .search => "<input type=\"search\"",
            .checkbox => "<input type=\"checkbox\"",
            .file => "<input type=\"file\"",
        });
        try w.print(" data-burin-slot=\"{d}\"", .{index});
        try html.attribute(w, "id", self.id);
        try html.attribute(w, "name", self.id);
        try html.attribute(w, "aria-label", self.aria_label);
        try html.attribute(w, "autocomplete", if (self.autocomplete.len == 0) "off" else self.autocomplete);
        if (self.placeholder.len != 0) try html.attribute(w, "placeholder", self.placeholder);
        if (self.accept.len != 0) try html.attribute(w, "accept", self.accept);
        switch (self.kind) {
            .checkbox => {},
            .file => try w.print(" data-burin-max-bytes=\"{d}\"", .{self.max_len}),
            else => {
                try w.print(" maxlength=\"{d}\"", .{self.max_len});
                try html.attribute(w, "spellcheck", if (self.flags.spellcheck) "true" else "false");
            },
        }
        if (self.tab_index != 0) try w.print(" tabindex=\"{d}\"", .{self.tab_index});
        if (self.flags.companion) try w.writeAll(" data-burin-companion");
        if (self.flags.read_only) try w.writeAll(" readonly");
        try w.writeAll(" hidden>");
        if (self.kind == .multiline) try w.writeAll("</textarea>");
    }
};

/// Every URL is a path on the page's own origin: "/burin_app.mjs" or "./burin_app.mjs".
pub const ShellSpec = struct {
    title: []const u8,
    lang: []const u8 = "en",
    app_wasm_url: []const u8,
    /// Isolated module for secrets and cryptography.
    companion_wasm_url: ?[]const u8 = null,
    dom_host_url: []const u8 = "/burin_dom.mjs",
    app_host_url: []const u8 = "/burin_app.mjs",
    stylesheet_url: []const u8 = "/burin_app.css",
    night_theme: ThemeColors = .night,
    day_theme: ThemeColors = .day,
    field_slots: []const FieldSlot = &.{},
    noscript_message: []const u8 = "This app needs JavaScript and WebAssembly.",
    initial_theme_mode: ThemeMode = .system,

    pub fn isValid(self: ShellSpec) bool {
        if (self.title.len == 0 or !isText(self.title) or !isText(self.noscript_message)) return false;
        if (self.lang.len == 0 or self.lang.len > 35) return false;
        for (self.lang) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-') return false;
        for ([_][]const u8{ self.app_wasm_url, self.dom_host_url, self.app_host_url, self.stylesheet_url }) |url| {
            if (!isLocalUrl(url)) return false;
        }
        if (self.companion_wasm_url) |url| if (!isLocalUrl(url)) return false;
        if (!self.night_theme.isValid() or !self.day_theme.isValid()) return false;
        if (self.field_slots.len > max_field_slots) return false;
        for (self.field_slots, 0..) |slot, i| {
            if (!slot.isValid()) return false;
            if (slot.flags.companion and self.companion_wasm_url == null) return false;
            for (self.field_slots[0..i]) |prior| if (std.mem.eql(u8, prior.id, slot.id)) return false;
        }
        return true;
    }
};

pub const RenderError = error{ InvalidSpec, NoSpaceLeft };

pub fn assertInvariants(spec: ShellSpec) void {
    assert(spec.isValid());
    assert(spec.field_slots.len <= max_field_slots);
}

/// Writes the whole page into `out` and returns the written part.
pub fn renderHtml(spec: ShellSpec, out: []u8) RenderError![]const u8 {
    if (!spec.isValid()) return error.InvalidSpec;
    assertInvariants(spec);
    var w = Writer.fixed(out);
    writeHtml(&w, spec) catch return error.NoSpaceLeft;
    return w.buffered();
}

/// Writes the stylesheet for `ShellSpec.stylesheet_url` into `out` and returns the written part.
pub fn renderCss(spec: ShellSpec, out: []u8) RenderError![]const u8 {
    if (!spec.isValid()) return error.InvalidSpec;
    assertInvariants(spec);
    var w = Writer.fixed(out);
    writeCss(&w, spec) catch return error.NoSpaceLeft;
    return w.buffered();
}

fn writeHtml(w: *Writer, spec: ShellSpec) Writer.Error!void {
    try w.writeAll("<!doctype html><html");
    try html.attribute(w, "lang", spec.lang);
    if (spec.initial_theme_mode != .system) try html.attribute(w, "data-theme", @tagName(spec.initial_theme_mode));
    try w.writeAll("><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1,viewport-fit=cover\"><title>");
    try html.escape(w, spec.title);
    try w.writeAll("</title><link rel=\"stylesheet\"");
    try html.attribute(w, "href", spec.stylesheet_url);
    try w.writeAll("><script type=\"module\"");
    try html.attribute(w, "src", spec.app_host_url);
    try html.attribute(w, "data-burin-app-wasm", spec.app_wasm_url);
    if (spec.companion_wasm_url) |url| try html.attribute(w, "data-burin-companion-wasm", url);
    try html.attribute(w, "data-burin-dom-host", spec.dom_host_url);
    try w.writeAll("></script></head><body><canvas data-burin-canvas aria-hidden=\"true\"></canvas>" ++
        "<div data-burin-mirror><main></main></div><div data-burin-fields>");
    for (spec.field_slots, 0..) |slot, i| try slot.write(w, i);
    try w.writeAll("</div><noscript><p data-burin-noscript>");
    try html.escape(w, spec.noscript_message);
    try w.writeAll("</p></noscript></body></html>");
}

fn writeCss(w: *Writer, spec: ShellSpec) Writer.Error!void {
    try w.writeAll(":root{color-scheme:light;");
    try spec.day_theme.write(w);
    try w.writeAll("}\n@media (prefers-color-scheme:dark){:root:not([data-theme=\"light\"]){color-scheme:dark;");
    try spec.night_theme.write(w);
    try w.writeAll("}}\n:root[data-theme=\"dark\"]{color-scheme:dark;");
    try spec.night_theme.write(w);
    try w.writeAll("}\n:root[data-theme=\"light\"]{color-scheme:light;");
    try spec.day_theme.write(w);
    try w.writeAll("}\n" ++
        \\html,body{width:100%;height:100%;margin:0;overflow:hidden;background:var(--burin-background);color:var(--burin-text);font-family:system-ui,sans-serif}
        \\[data-burin-canvas]{position:fixed;inset:0;display:block;width:100%;height:100%;touch-action:none}
        \\[data-burin-mirror]{position:fixed;width:1px;height:1px;overflow:hidden;clip-path:inset(50%);white-space:nowrap}
        \\[data-burin-fields]{position:fixed;inset:0;overflow:hidden;pointer-events:none}
        \\[data-burin-slot]{position:absolute;left:0;top:0;box-sizing:border-box;margin:0;padding:0 .5em;border:1px solid var(--burin-border);border-radius:6px;background:var(--burin-surface);color:var(--burin-text);accent-color:var(--burin-accent);font-family:inherit;pointer-events:auto}
        \\textarea[data-burin-slot]{padding:.5em;resize:none}
        \\[data-burin-slot]:focus-visible{outline:2px solid var(--burin-accent);outline-offset:1px}
        \\[data-burin-slot][aria-invalid="true"]{border-color:var(--burin-danger)}
        \\[data-burin-slot][hidden]{display:none}
        \\[data-burin-noscript]{position:relative;margin:0;padding:24px;background:var(--burin-background)}
        \\
    );
}

fn isText(bytes: []const u8) bool {
    if (bytes.len > max_text_len or !std.unicode.utf8ValidateSlice(bytes)) return false;
    for (bytes) |byte| if (std.ascii.isControl(byte)) return false;
    return true;
}

/// Accepts "/path" and "./path". That leaves out every scheme and other hosts.
fn isLocalUrl(url: []const u8) bool {
    if (url.len > max_url_len) return false;
    if (!std.mem.startsWith(u8, url, "/") and !std.mem.startsWith(u8, url, "./")) return false;
    if (std.mem.startsWith(u8, url, "//")) return false;
    for (url) |byte| switch (byte) {
        0...' ', 0x7f...0xff, '"', '\'', '<', '>', '`', '\\' => return false,
        else => {},
    };
    return true;
}

fn isColor(text: []const u8) bool {
    if (std.mem.startsWith(u8, text, "#")) {
        const digits = text[1..];
        for (digits) |byte| if (!std.ascii.isHex(byte)) return false;
        return digits.len == 3 or digits.len == 4 or digits.len == 6 or digits.len == 8;
    }
    if (text.len > 32 or !std.mem.startsWith(u8, text, "rgb(") or !std.mem.endsWith(u8, text, ")")) return false;
    var parts = std.mem.splitScalar(u8, text["rgb(".len .. text.len - 1], ',');
    var count: usize = 0;
    while (parts.next()) |part| : (count += 1) {
        const digits = std.mem.trim(u8, part, " ");
        if (digits.len == 0) return false;
        // parseInt alone would also accept signs and underscores.
        for (digits) |byte| if (!std.ascii.isDigit(byte)) return false;
        _ = std.fmt.parseInt(u8, digits, 10) catch return false;
    }
    return count == 3;
}

const testing = std.testing;

const test_spec: ShellSpec = .{
    .title = "Notes",
    .app_wasm_url = "/app.wasm",
    .companion_wasm_url = "/vault.wasm",
    .field_slots = &.{
        .{ .id = "query", .kind = .search, .aria_label = "Search", .placeholder = "Find", .max_len = 80 },
        .{ .id = "secret", .kind = .password, .aria_label = "Password", .autocomplete = "current-password", .flags = .{ .companion = true } },
        .{ .id = "body", .kind = .multiline, .aria_label = "Text", .flags = .{ .spellcheck = true } },
        .{ .id = "keep", .kind = .checkbox, .aria_label = "Keep" },
        .{ .id = "upload", .kind = .file, .aria_label = "Upload", .accept = ".json", .max_len = 1024, .tab_index = -1 },
    },
};

/// Asserts what a strict policy needs, by reading the page tag by tag.
fn expectStrictPage(page: []const u8) !void {
    var rest = page;
    var scripts: usize = 0;
    while (std.mem.findScalar(u8, rest, '<')) |open| {
        const close = std.mem.findScalarPos(u8, rest, open, '>') orelse return error.UnclosedTag;
        const tag = rest[open + 1 .. close];
        rest = rest[close + 1 ..];
        if (std.mem.startsWith(u8, tag, "script")) {
            scripts += 1;
            try testing.expect(std.mem.find(u8, tag, " src=\"") != null);
            try testing.expect(std.mem.startsWith(u8, rest, "</script>"));
        }
        try testing.expect(!std.mem.startsWith(u8, tag, "style"));
        // Attribute values are quoted, so every second piece lies outside them.
        var pieces = std.mem.splitScalar(u8, tag, '"');
        while (pieces.next()) |names| {
            try testing.expect(std.mem.find(u8, names, "style") == null);
            try testing.expect(std.mem.find(u8, names, " on") == null);
            _ = pieces.next();
        }
    }
    try testing.expectEqual(1, scripts);
}

test "the page declares every field and follows a strict policy" {
    var buf: [4096]u8 = undefined;
    const page = try renderHtml(test_spec, &buf);
    try expectStrictPage(page);
    try testing.expectEqual(test_spec.field_slots.len, std.mem.count(u8, page, " data-burin-slot="));
    for ([_][]const u8{
        "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\">",
        "<link rel=\"stylesheet\" href=\"/burin_app.css\">",
        "<script type=\"module\" src=\"/burin_app.mjs\" data-burin-app-wasm=\"/app.wasm\" data-burin-companion-wasm=\"/vault.wasm\" data-burin-dom-host=\"/burin_dom.mjs\"></script>",
        "<input type=\"search\" data-burin-slot=\"0\" id=\"query\" name=\"query\" aria-label=\"Search\" autocomplete=\"off\" placeholder=\"Find\" maxlength=\"80\" spellcheck=\"false\" hidden>",
        "<input type=\"password\" data-burin-slot=\"1\" id=\"secret\" name=\"secret\" aria-label=\"Password\" autocomplete=\"current-password\" maxlength=\"4096\" spellcheck=\"false\" data-burin-companion hidden>",
        "maxlength=\"4096\" spellcheck=\"true\" hidden></textarea>",
        "<input type=\"checkbox\" data-burin-slot=\"3\"",
        " accept=\".json\" data-burin-max-bytes=\"1024\" tabindex=\"-1\" hidden>",
        "<noscript><p data-burin-noscript>This app needs",
    }) |part| try testing.expect(std.mem.find(u8, page, part) != null);

    var plain = test_spec;
    plain.companion_wasm_url = null;
    plain.field_slots = &.{};
    plain.initial_theme_mode = .dark;
    const small = try renderHtml(plain, &buf);
    try testing.expect(std.mem.find(u8, small, "companion") == null);
    try testing.expect(std.mem.find(u8, small, "<html lang=\"en\" data-theme=\"dark\">") != null);
}

test "hostile text is escaped" {
    const hostile = "</title><script>alert(1)</script>\"' onload=x style=y &";
    var spec = test_spec;
    spec.title = hostile;
    spec.noscript_message = hostile;
    spec.field_slots = &.{.{ .id = "a", .aria_label = hostile, .placeholder = hostile, .autocomplete = hostile }};
    var buf: [4096]u8 = undefined;
    const page = try renderHtml(spec, &buf);
    try expectStrictPage(page);
    const escaped = "&lt;/title&gt;&lt;script&gt;alert(1)&lt;/script&gt;&quot;&#39; onload=x style=y &amp;";
    try testing.expectEqual(5, std.mem.count(u8, page, escaped));

    for ([_][]const u8{ "", "a\x00b", "a\nb", "\xff", &@as([max_text_len + 1]u8, @splat('a')) }) |title| {
        spec.title = title;
        try testing.expectError(error.InvalidSpec, renderHtml(spec, &buf));
    }
}

test "only paths on the same origin are accepted" {
    for ([_][]const u8{ "/app.wasm", "./app.wasm", "/a/b.wasm?v=1&w=2" }) |url| try testing.expect(isLocalUrl(url));
    var long_url: [max_url_len + 1]u8 = @splat('a');
    long_url[0] = '/';
    var buf: [4096]u8 = undefined;
    for ([_][]const u8{
        "",              "app.wasm", "javascript:alert(1)", "data:text/javascript,1", "https://example.org/a",
        "//example.org", "/\\host",  "/a b",                "/a\"b",                  "/a'b",
        "/a<b",          "/a>b",     "/a`b",                "/a\tb",                  "/a\nb",
        "/a\x7fb",       "/a\x80b",  " /a",                 &long_url,
    }) |url| {
        inline for (.{ "app_wasm_url", "companion_wasm_url", "dom_host_url", "app_host_url", "stylesheet_url" }) |name| {
            var spec = test_spec;
            @field(spec, name) = url;
            try testing.expectError(error.InvalidSpec, renderHtml(spec, &buf));
            try testing.expectError(error.InvalidSpec, renderCss(spec, &buf));
        }
    }
}

test "colors cannot carry CSS" {
    for ([_][]const u8{ "#abc", "#abcd", "#A1b2C3", "#a1b2c3d4", "rgb(0,0,0)", "rgb(255, 128, 1)" }) |color| try testing.expect(isColor(color));
    var buf: [8192]u8 = undefined;
    for ([_][]const u8{
        "",             "#",           "#ab",          "#abcde",       "#ggg",        "red",
        "#fff;}*{",     "rgb(1,2)",    "rgb(1,2,3,4)", "rgb(256,0,0)", "rgb(-1,0,0)", "rgb(+1,0,0)",
        "rgb(1_0,0,0)", "rgb(1,2,3)}", "url(/x)",      "rgb(,,)",
    }) |color| {
        inline for (.{ "night_theme", "day_theme" }) |name| {
            var spec = test_spec;
            @field(spec, name).danger = color;
            try testing.expectError(error.InvalidSpec, renderCss(spec, &buf));
        }
    }
}

test "the stylesheet covers both themes and every page part" {
    var buf: [8192]u8 = undefined;
    const css = try renderCss(test_spec, &buf);
    try testing.expectEqual(2, std.mem.count(u8, css, "--burin-background:#0f1216;"));
    try testing.expectEqual(2, std.mem.count(u8, css, "--burin-background:#ffffff;"));
    try testing.expectEqual(std.mem.countScalar(u8, css, '{'), std.mem.countScalar(u8, css, '}'));
    for ([_][]const u8{
        "prefers-color-scheme:dark", "[data-theme=\"dark\"]", "[data-theme=\"light\"]",    "[data-burin-canvas]",
        "[data-burin-mirror]",       "[data-burin-fields]",   "[data-burin-slot][hidden]",
    }) |part| try testing.expect(std.mem.find(u8, css, part) != null);
}

test "every smaller buffer reports NoSpaceLeft" {
    var buf: [8192]u8 = undefined;
    const page_len = (try renderHtml(test_spec, &buf)).len;
    for (0..page_len) |len| try testing.expectError(error.NoSpaceLeft, renderHtml(test_spec, buf[0..len]));
    _ = try renderHtml(test_spec, buf[0..page_len]);
    const css_len = (try renderCss(test_spec, &buf)).len;
    for (0..css_len) |len| try testing.expectError(error.NoSpaceLeft, renderCss(test_spec, buf[0..len]));
    _ = try renderCss(test_spec, buf[0..css_len]);
}

test "field slots are bounded and checked" {
    const names = "abcdefghijklmnopqrstuvwxyzABCDEFG";
    var slots: [max_field_slots + 1]FieldSlot = undefined;
    for (&slots, 0..) |*slot, i| slot.* = .{ .id = names[i..][0..1], .aria_label = "Field" };
    var spec = test_spec;
    var buf: [16384]u8 = undefined;
    for (0..max_field_slots + 1) |count| {
        spec.field_slots = slots[0..count];
        const page = try renderHtml(spec, &buf);
        try testing.expectEqual(count, std.mem.count(u8, page, " data-burin-slot="));
    }
    spec.field_slots = &slots;
    try testing.expectError(error.InvalidSpec, renderHtml(spec, &buf));

    for ([_]FieldSlot{
        .{ .id = "", .aria_label = "Field" },
        .{ .id = "a b", .aria_label = "Field" },
        .{ .id = "a\"", .aria_label = "Field" },
        .{ .id = "a", .aria_label = "" },
        .{ .id = "a", .aria_label = "Field", .accept = ".json" },
        .{ .id = "a", .aria_label = "Field", .max_len = 0 },
        .{ .id = "a", .aria_label = "Field", .kind = .file, .flags = .{ .read_only = true } },
        .{ .id = "a", .aria_label = "Field", .tab_index = -2 },
    }) |slot| {
        spec.field_slots = &.{slot};
        try testing.expectError(error.InvalidSpec, renderHtml(spec, &buf));
    }
    spec.field_slots = &.{ slots[0], slots[0] };
    try testing.expectError(error.InvalidSpec, renderHtml(spec, &buf));
    // A secret field without a companion would otherwise have nowhere safe to go.
    spec.field_slots = &.{.{ .id = "a", .aria_label = "Field", .flags = .{ .companion = true } }};
    spec.companion_wasm_url = null;
    try testing.expectError(error.InvalidSpec, renderHtml(spec, &buf));
}

test "records have the bytes that the browser host reads" {
    const rect: OverlayRect = .{ .slot_index = 0x0102, .visible = 1, .flags = overlay_focus | overlay_clear, .x = 1, .w = 2 };
    const rect_bytes = std.mem.toBytes(rect);
    try testing.expectEqualSlices(u8, &.{ 2, 1, 1, 5, 0, 0, 0x80, 0x3f, 0, 0, 0, 0, 0, 0, 0, 0x40 }, rect_bytes[0..16]);
    (OverlayRect{ .slot_index = 3, .visible = 1, .w = 10, .h = 5 }).assertInvariants(4);

    const command: EffectCommand = .{
        .op = .http_fetch,
        .flags = effect_cross_origin,
        .method = .post,
        .request_id = 7,
        .slot_index = 9,
        .value = 0x01020304,
        .target = .{ .ptr = 16, .len = 5 },
        .body = .{ .ptr = 32, .len = 6 },
    };
    command.assertInvariants();
    const expected = [_]u8{ 1, 1, 1, 0, 7, 0, 0, 0, 9, 0, 0, 0, 4, 3, 2, 1, 16, 0, 0, 0, 5, 0, 0, 0 } ++
        @as([8]u8, @splat(0)) ++ [_]u8{ 32, 0, 0, 0, 6, 0, 0, 0 } ++ @as([8]u8, @splat(0));
    try testing.expectEqualSlices(u8, &expected, &std.mem.toBytes(command));
    try testing.expectEqual(WireSlice{}, try WireSlice.of(""));
}
