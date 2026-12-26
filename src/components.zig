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
    body_font: ?Text = null,
    display_font: ?Text = null,

    pub fn focusColor(self: Tokens) u32 {
        return self.focus orelse self.accent;
    }
};
pub const Link = struct {
    id: u32,
    label: Text,
    path: Text,
    /// Percent-encoded query for a local path, without the leading "?".
    /// An https:// path carries its own query instead.
    query: Text = "",
    external: bool = false,
    active: bool = false,
    style: Style = .{},

    /// Consecutive parts of the destination, for writing without a buffer.
    pub fn target(self: Link) [3]Text {
        return .{ self.path, if (self.query.len == 0) "" else "?", self.query };
    }
};
pub const Field = struct { id: u32, name: Text, label: Text, value: Text = "", placeholder: Text = "", required: bool = false };
pub const Button = struct {
    id: u32,
    label: Text,
    name: Text,
    value: Text,
    validate: bool = true,
    include_value: bool = true,
    variant: enum { primary, secondary, danger } = .primary,
    /// Always use ordinary host form handling, bypassing Interaction.update.
    delegate: bool = false,
};
pub const Method = enum { post, get };
pub const Hidden = struct { name: Text, value: Text };
pub const Fragment = struct { id: Text, children: []const Node };
pub const List = []const Node;
pub const ListRow = []const Node;
pub const Form = struct { action: Text, method: Method = .post, fragment: ?Text = null, children: []const Node };
pub const InputKind = enum { text, email, search, password };
pub const Input = struct { id: u32, name: Text, label: Text, kind: InputKind = .text, value: Text = "", required: bool = false };
pub const Option = struct { value: Text, label: Text, selected: bool = false };
pub const Select = struct { id: u32, name: Text, label: Text, options: []const Option, required: bool = false };
pub const Checkbox = struct { id: u32, name: Text, label: Text, value: Text = "on", checked: bool = false, required: bool = false };
/// An anonymous disclosure (`id` zero) keeps the legacy projection: HTML uses
/// browser-owned `<details>`, while canvas and native widgets always show its
/// children because nothing can toggle it there. A nonzero `id` makes the
/// summary a toggle in every tier. `open` is then only the initial state,
/// and children and their actions are published only while it is open.
pub const Disclosure = struct {
    summary: Text,
    children: []const Node,
    open: bool = false,
    id: u32 = 0,
    /// Browsers show open children in a box above the page. The summary, a
    /// press outside the box or a toggle action closes it, and Escape does
    /// where scripts run. Every other host opens the children in place.
    overlay: bool = false,
};
/// Zero-based cell in a regular sprite sheet. Cell aspect is width:height
/// (square icons by default), independent of the requested display size.
pub const Sprite = struct {
    columns: u8,
    rows: u8,
    column: u8,
    row: u8,
    cell_width: u16 = 1,
    cell_height: u16 = 1,
};

/// Same-origin static asset path. An empty alt explicitly marks decoration.
pub const Image = struct {
    src: Text,
    alt: Text,
    width: ?u16 = null,
    height: ?u16 = null,
    fit: enum { contain, cover } = .contain,
    blend: enum { normal, multiply } = .normal,
    sprite: ?Sprite = null,
    /// Let the browser wait with loading until the image is near the viewport.
    /// Set both sizes so that nothing moves then. A sprite always loads at once.
    lazy: bool = false,
    /// Address that a press on the image opens in a new tab, such as the full
    /// size. It needs an alt as its name. Only browsers offer it.
    href: ?Text = null,

    fn check(self: Image) !void {
        try checkText(self.alt);
        if (self.href) |href| {
            try name(self.alt);
            try mediaAddress(href);
        }
        if (self.src.len == 0 or self.src[self.src.len - 1] == '/') return error.InvalidPath;
        try assetPath(self.src);
        if (self.width == 0 or self.height == 0) return error.InvalidImageSize;
        if (self.sprite) |grid| {
            if (grid.column >= grid.columns or grid.row >= grid.rows or grid.cell_width == 0 or grid.cell_height == 0) return error.InvalidSprite;
        }
    }
};
pub const Figure = struct { image: Image, caption: Text = "" };
/// Same-origin or HTTPS audio track with optional group synchronization and loudness metadata.
/// Loudness values are integer tenths of a LUFS/dBFS unit (e.g. -140 means -14.0 LUFS).
pub const Audio = struct {
    src: Text,
    label: Text,
    group: Text = "",
    hotkey: ?u8 = null,
    lufs_tenth: ?i16 = null,
    peak_dbfs_tenth: ?i16 = null,
    target_lufs_tenth: ?i16 = null,
    caption: Text = "",

    fn check(self: Audio) !void {
        try name(self.label);
        try checkText(self.caption);
        try mediaAddress(self.src);
        if (self.group.len != 0) try validateFragment(self.group);
        if (self.hotkey) |hk| {
            const upper = std.ascii.toUpper(hk);
            if (!std.ascii.isAlphabetic(hk) or upper == 'L' or upper == 'R') {
                return error.InvalidAudioMetadata;
            }
        }
        if (self.lufs_tenth) |v| if (v < -1200 or v > 0) return error.InvalidAudioMetadata;
        if (self.peak_dbfs_tenth) |v| if (v < -1200 or v > 120) return error.InvalidAudioMetadata;
        if (self.target_lufs_tenth) |v| if (v < -1200 or v > 0) return error.InvalidAudioMetadata;
    }
};
/// Same-origin or HTTPS video with the browser's own controls. Other hosts show
/// the label and caption.
pub const Video = struct {
    src: Text,
    /// Accessible name of the player.
    label: Text,
    /// Picture shown before playback. Same rules as `src`.
    poster: Text = "",
    caption: Text = "",
    /// Reserve the frame before the video loads. Without a width it fills its track.
    width: ?u16 = null,
    height: ?u16 = null,

    fn check(self: Video) !void {
        try name(self.label);
        try checkText(self.caption);
        try mediaAddress(self.src);
        if (self.poster.len != 0) try mediaAddress(self.poster);
        if (self.width == 0 or self.height == 0) return error.InvalidVideoSize;
    }
};
/// Preformatted text such as JSON or a log. Browsers keep every line whole and
/// scroll sideways. Other hosts wrap long lines.
pub const Code = struct {
    text: Text,
    /// Accessible name of the scrolling region. Omit it for short text.
    label: Text = "",
};
/// Synchronized control bar for a named group of Audio nodes sharing `group`.
pub const AudioDeck = struct {
    group: Text,
    label: Text = "Audio comparison",
    target_lufs_tenth: ?i16 = -140,
    loudness_match: bool = true,
    hotkeys: bool = true,

    fn check(self: AudioDeck) !void {
        try validateFragment(self.group);
        try name(self.label);
        if (self.target_lufs_tenth) |v| if (v < -1200 or v > 0) return error.InvalidAudioMetadata;
    }
};
/// Ordinary push control that opens the command palette. Place and style it
/// anywhere, any number of times. Requires App.commands and cannot itself be
/// a command target. Apps without one keep keyboard access to the palette.
pub const PaletteButton = struct { id: u32, label: Text };
/// A same-origin page inside this one. Browsers show it in a frame that fills
/// its track. Every other host shows a link to it, labeled with the title.
/// A page with an embed or an action loads as a full document, never through
/// the client router, and neither node can be inside a fragment.
pub const Embed = struct {
    id: u32,
    src: Text,
    title: Text,
    /// Open `src` with the query and hash of the outer page, and pass on
    /// later hash changes. Without scripts the page offers a link instead.
    forward_location: bool = false,
    /// Take the keyboard once loaded, unless a control already has it.
    /// Pressing an action always hands the keyboard to its embed.
    focus: bool = true,
    /// Browser features the embedded page can use. Others are denied to it.
    allow: Allow = .{},

    pub const Allow = struct {
        fullscreen: bool = false,
        microphone: bool = false,
        gamepad: bool = false,
        autoplay: bool = false,
    };

    /// The projection for hosts that cannot embed a page.
    pub fn link(self: Embed) Link {
        return .{ .id = self.id, .label = self.title, .path = self.src, .external = true };
    }
};
/// A push button for something only a browser does. It stays hidden where the
/// browser or device cannot do it, and other hosts omit it. Its state follows
/// what the browser reports.
pub const Action = struct {
    id: u32,
    label: Text,
    /// Replaces the label while active, or for two seconds after a copy. Omit
    /// to keep one label.
    active_label: Text = "",
    /// Set to false to show the button greyed out.
    enabled: bool = true,
    does: union(enum) {
        /// Give the embed the whole screen, without the rest of the page.
        /// A short hint says how to leave, then fades out. Touch devices get
        /// a button instead, labeled with `touch_hint`.
        fullscreen: struct {
            embed: u32,
            hint: Text = "Press Esc to exit fullscreen",
            touch_hint: Text = "Exit fullscreen",
        },
        /// Lock the pointer to the embedded page's own lock target, or to its
        /// largest canvas. Disable it for pages that read absolute positions.
        pointer_lock: struct { embed: u32 },
        /// Put this text on the clipboard. Without the clipboard API, as on
        /// plain HTTP, it uses the older copy command. The label changes only
        /// after the text was copied.
        copy: struct { text: Text },
        /// Open or close the identified disclosure on the same page or in the
        /// panel. Opening also opens the disclosures around it.
        toggle: struct { disclosure: u32 },
    },

    /// The embed that this acts on. Copy and toggle need none, so they work
    /// inside fragments, sessions and pages that the client router opens.
    pub fn embed(self: Action) ?u32 {
        return switch (self.does) {
            inline .fullscreen, .pointer_lock => |does| does.embed,
            .copy, .toggle => null,
        };
    }
};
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
    badge: Text,
    divider,
    list: List,
    list_row: ListRow,
    fragment: Fragment,
    hidden: Hidden,
    image: Image,
    figure: Figure,
    audio: Audio,
    audio_deck: AudioDeck,
    palette_button: PaletteButton,
    embed: Embed,
    action: Action,
    video: Video,
    code: Code,

    /// Resolve a validated wrapper chain using the outermost layout.
    pub fn viewportContent(self: Node, width: ?f32) ?Node {
        var current = self;
        var arranged = false;
        while (current == .styled) {
            if (!arranged) if (current.styled.layout) |layout| {
                if (!layout.includes(width)) return null;
                arranged = true;
            };
            current = current.styled.child.*;
        }
        return current;
    }

    pub fn inViewport(self: Node, width: ?f32) bool {
        return self.viewportContent(width) != null;
    }
};
pub const Page = struct { path: Text, title: Text, children: []const Node };
/// Host-served asset. Use a root-relative path so every route loads the same face.
pub const FontFace = struct {
    family: Text,
    src: Text,
    weight: u16 = 400,
    max_weight: ?u16 = null,
    italic: bool = false,
};

pub const interactions = @import("component_interactions.zig");
pub const command_draw = @import("component_command_draw.zig");
pub const Command = interactions.Command;
pub const CommandState = interactions.State;
pub const Session = @import("component_session.zig").Session;
pub const Rows = @import("component_rows.zig").Rows;
pub const commands = @import("component_commands.zig");
pub const overlays = @import("component_overlays.zig");
pub const App = struct {
    font_faces: []const FontFace = &.{},
    commands: []const Command = &.{},
    /// Command dialog title.
    command_label: Text = "Commands",
    palette_key: ?u8 = 'k',
    /// Host metadata such as the window or document title.
    name: Text,
    tokens: ?Tokens = null,
    styles: []const Rule = &.{},
    /// Omit or set to zero for the entire available width.
    max_width: ?u16 = null,
    panel_width: ?u16 = null,
    panel_collapse_below: u16 = 0,
    panel_side: enum { start, end } = .end,
    /// Compatibility shorthand for one plain text control before navigation.
    /// Apps otherwise place every visible control in their own tree.
    show_name: bool = false,
    navigation: []const Link = &.{},
    pages: []const Page,
    panel: []const Node = &.{},
};
pub const Role = enum(u32) { end, app, nav, page, panel, column, row, card, heading, title, text, caption, link, form, textarea, submit, input, select, checkbox, disclosure, alert, status };
pub const Align = enum(u16) { start, center, end };
/// Web pointer feedback. Supplying a hover style replaces the default button
/// shadow. Focus-visible and linked-viewer focus remain independent.
pub const Hover = struct {
    foreground: ?u32 = null,
    background: ?u32 = null,
    underline: ?bool = null,
};

/// Packed colors are 0xRRGGBBAA. Dimensions are logical units.
pub const Style = struct {
    /// Optional web text decoration and pointer feedback. Omit for host defaults.
    underline: ?bool = null,
    hover: ?Hover = null,
    foreground: ?u32 = null,
    background: ?u32 = null,
    border: ?u32 = null,
    font_size: ?u16 = null,
    font_family: ?Text = null,
    /// Relative to the current type size, in em. Zero explicitly clears tracking.
    letter_spacing: ?f32 = null,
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
        // Hover declarations cascade independently, just like the resting state.
        if (base.hover) |prior| {
            if (overrides.hover) |next| {
                var merged = prior;
                inline for (@typeInfo(Hover).@"struct".field_names) |f| {
                    if (@field(next, f)) |v| @field(merged, f) = v;
                }
                result.hover = merged;
            }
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
pub const Styled = struct { style: Style, child: *const Node, layout: ?Layout = null };

/// Select fixed logical units, a share of remaining space, or content
/// sizing (neither field supplied). Min and max constrain the result.
pub const Track = struct {
    fixed: ?u16 = null,
    weight: ?u16 = null,
    min: u16 = 0,
    max: ?u16 = null,

    pub fn clamp(self: Track, value: f32) f32 {
        const lower: f32 = @floatFromInt(self.min);
        return @max(lower, if (self.max) |upper| @min(value, @as(f32, @floatFromInt(upper))) else value);
    }

    /// Split the space left after fixed and content tracks. Saturated
    /// tracks stop growing so other siblings receive the remainder.
    pub fn unit(tracks: []const Track, available: f32, measured: ?[]const f32) f32 {
        return unitVisible(tracks, available, measured, null);
    }

    pub fn unitVisible(tracks: []const Track, available: f32, measured: ?[]const f32, visible: ?[]const bool) f32 {
        var low: f32 = 0;
        var high = available;
        for (0..32) |_| {
            const share = low + (high - low) * 0.5;
            var used: f32 = 0;
            for (tracks, 0..) |track, i| {
                if (visible) |mask| if (!mask[i]) continue;
                if (track.weight) |weight| used += @max(if (measured) |sizes| sizes[i] else 0, track.clamp(share * @as(f32, @floatFromInt(weight))));
            }
            if (used > available) high = share else low = share;
        }
        return low;
    }
};

/// Script-free web slideshow. Put one clock on a common ancestor of
/// image, caption and control groups with exactly `count` children each.
/// A rendered page, together with the shared panel, holds at most one
/// clock, and slide groups never nest inside one another or wrap a clock.
/// Controls take nonblank plain captions as accessible labels, stay outside
/// forms, and at most one control group per clock selects an initial slide.
/// The full cycle, `count * interval_ms`, fits in 32 bits.
/// Other projections retain ordinary groups.
pub const Slides = union(enum) {
    clock: struct { count: u8, interval_ms: u32 = 6000, fade_ms: u16 = 400 },
    images,
    captions,
    dots: struct { initial: ?u8 = null },
};

/// Optional geometry for arbitrary rows and columns. The layout borrows
/// its tracks, with one entry per child when specified.
/// A narrow viewport restores vertical document flow and natural height.
pub const Layout = struct {
    tracks: []const Track = &.{},
    collapse_below: u16 = 0,
    slides: ?Slides = null,
    /// Logical viewport width, inclusive lower bound and exclusive upper bound.
    /// Both are optional. Hiding a group preserves its values and form membership.
    /// Keep required, email and password fields visible whenever their form is
    /// visible. Wrap the whole form to hide those fields at a breakpoint.
    visible_from: ?u16 = null,
    visible_below: ?u16 = null,
    height: union(enum) { natural, viewport, fixed: u16 } = .natural,
    scroll: bool = false,
    /// Optional stable key for independent scrolling across sibling reorders.
    scroll_id: ?u32 = null,

    pub fn includes(self: Layout, width: ?f32) bool {
        const w = width orelse return true;
        if (self.visible_from) |min| if (w < @as(f32, @floatFromInt(min))) return false;
        if (self.visible_below) |max| if (w >= @as(f32, @floatFromInt(max))) return false;
        return true;
    }

    fn narrow(self: Layout, range: Range) Range {
        var out = range;
        if (self.visible_from) |min| out.from = @max(out.from, min);
        if (self.visible_below) |max| out.below = @min(out.below, max);
        return out;
    }

    fn check(self: Layout, node: Node) !void {
        if (self.visible_below) |max| if (max <= (self.visible_from orelse 0)) return error.InvalidVisibility;
        if (self.scroll_id) |id| {
            if (!self.scroll or id == 0) return error.InvalidScrollId;
        }
        const children = switch (node) {
            .row, .column => |items| items,
            else => return error.ExpectedLayoutGroup,
        };
        if (self.slides) |slides| switch (slides) {
            .clock => |c| {
                if (c.count < 2 or c.count > 32 or c.fade_ms >= c.interval_ms) return error.InvalidSlides;
                _ = std.math.mul(u32, c.count, c.interval_ms) catch return error.InvalidSlides;
            },
            .dots => |d| {
                if (d.initial) |i| if (i >= children.len) return error.InvalidSlides;
                for (children) |child| {
                    if (child != .caption) return error.InvalidSlides;
                    try name(child.caption);
                }
            },
            else => {},
        };
        if (self.tracks.len != 0 and self.tracks.len != children.len) return error.InvalidTracks;
        for (self.tracks) |track| {
            if ((track.weight orelse 1) == 0 or (track.fixed orelse 1) == 0 or
                (track.weight != null and track.fixed != null) or (track.max orelse 65535) < @max(1, track.min)) return error.InvalidTracks;
        }
        if (self.height == .fixed and self.height.fixed == 0) return error.InvalidHeight;
    }
};

test "scroll keys are optional, nonzero and unique within the app" {
    const group = Node{ .column = &.{} };
    try std.testing.expectError(error.InvalidScrollId, (Layout{ .scroll_id = 1 }).check(group));
    try std.testing.expectError(error.InvalidScrollId, (Layout{ .scroll = true, .scroll_id = 0 }).check(group));
    const pane = arrange(.{ .scroll = true, .scroll_id = 3 }, group);
    try std.testing.expectError(error.DuplicateScrollId, validate(.{ .name = "keys", .pages = &.{.{
        .title = "keys",
        .path = "/",
        .children = &.{ pane, pane },
    }} }));
}

/// Compose layout and visual style independently. The outermost layout wins.
pub fn arrange(layout: Layout, comptime node: Node) Node {
    const Static = struct {
        const child = node;
    };
    return arrangeRuntime(layout, &Static.child);
}

pub fn arrangeRuntime(layout: Layout, child: *const Node) Node {
    return .{ .styled = .{ .style = .{}, .child = child, .layout = layout } };
}

/// Merge role rules in order, then apply the node's explicit overrides.
pub fn cascadedStyle(app: App, role: Role, overrides: Style) Style {
    var result: Style = .{};
    for (app.styles) |rule| if (rule.role == role) {
        result = result.overlay(rule.style);
    };
    return result.overlay(overrides);
}

pub fn resolve(app: App, role: Role, overrides: Style) Resolved {
    const palette = app.tokens orelse Tokens{};
    const ink = palette.ink;
    const accent = palette.accent;
    const paper = palette.paper;
    var r: Resolved = .{ .foreground = ink };
    switch (role) {
        .app => r.background = paper,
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
    const style = cascadedStyle(app, role, overrides);
    inline for (@typeInfo(Resolved).@"struct".field_names) |f| {
        if (@field(style, f)) |v| @field(r, f) = v;
    }
    return r;
}

/// Borrowed text stays out of the fixed-size C style record.
pub const Typography = struct { family: ?Text, letter_spacing: ?f32 };

pub fn typography(app: App, role: Role, overrides: Style) Typography {
    const tokens = app.tokens orelse Tokens{};
    var result = Typography{
        .family = switch (role) {
            .heading, .title => tokens.display_font orelse tokens.body_font,
            else => tokens.body_font,
        },
        .letter_spacing = null,
    };
    for (app.styles) |rule| {
        if (rule.role != role) continue;
        if (rule.style.font_family) |family| result.family = family;
        if (rule.style.letter_spacing) |spacing| result.letter_spacing = spacing;
    }
    if (overrides.font_family) |family| result.family = family;
    if (overrides.letter_spacing) |spacing| result.letter_spacing = spacing;
    return result;
}

pub const Effect = union(enum) {
    none,
    navigate: Text,
    external: Text,
    submit: struct { action: Text, method: Method = .post, button: Button, fields: []const Node },
};

pub fn nodeRole(node: Node) Role {
    return switch (node) {
        .styled, .hidden => unreachable,
        .badge => .caption,
        .divider, .image, .figure, .audio, .video, .code => .text,
        .audio_deck => .card,
        .palette_button, .action => .submit,
        .list, .fragment, .embed => .column,
        .list_row => .row,
        inline else => |_, tag| @field(Role, @tagName(tag)),
    };
}
/// Active emphasis is a default. Role rules, Link.style and enclosing
/// styled nodes can override it, in that order, on every host.
pub fn linkOverrides(app: App, link: Link, wrappers: Style) Style {
    var base = nodeStyle(.{ .link = link });
    if (link.active) for (app.styles) |rule| {
        if (rule.role == .link and rule.style.weight != null) {
            base.weight = null;
            break;
        }
    };
    return base.overlay(link.style).overlay(wrappers);
}

pub fn nodeStyle(node: Node) Style {
    return switch (node) {
        .badge => .{ .radius = 12, .padding = 4, .weight = 600, .border_width = 1, .border = 0x809090ff },
        .divider => .{ .min_height = 1, .border_width = 1, .border = 0x809090ff, .padding = 0 },
        .list, .list_row => .{ .gap = 4, .padding = 0 },
        .link => |l| if (l.active) .{ .weight = 700 } else .{},
        // A frame has no natural height. A track or explicit style overrides it.
        .embed => .{ .min_height = 240 },
        .code => .{ .background = 0x80909026, .padding = 12, .radius = 6, .font_size = 14 },
        .submit => |b| switch (b.variant) {
            .primary => .{},
            .secondary => .{ .background = 0xe7efebff, .foreground = 0x172e35ff },
            .danger => .{ .background = 0x982c20ff, .foreground = 0xffffffff },
        },
        else => .{},
    };
}

pub fn pageFor(app: App, path: Text) ?usize {
    const base = std.mem.sliceTo(path, '?');
    for (app.pages, 0..) |p, i| {
        if (std.mem.eql(u8, p.path, base) or
            (std.mem.eql(u8, base, "/index.html") and std.mem.eql(u8, p.path, "/"))) return i;
    }
    return null;
}

pub const max_fields = 64;
pub const max_value_bytes = 4096;
/// Limit for a link's path and query together.
pub const max_target_bytes = 2048;
fn checkText(s: Text) !void {
    if (!std.unicode.utf8ValidateSlice(s) or std.mem.findScalar(u8, s, 0) != null) return error.InvalidText;
}
fn name(s: Text) !void {
    if (std.mem.trim(u8, s, " \r\n\t").len == 0) return error.EmptyName;
    try checkText(s);
}
/// Accept a root-relative path of plain segments, as every local link uses.
pub fn local(path: Text) !void {
    if (path.len == 0 or path[0] != '/') return error.InvalidPath;
    try assetPath(path);
}
fn assetPath(path: Text) !void {
    if (std.mem.find(u8, path, "//") != null) return error.InvalidPath;
    for (path) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.findScalar(u8, "-_./", ch) == null) return error.InvalidPath;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.InvalidPath;
}
/// A same-origin asset path or a complete https:// address.
fn mediaAddress(address: Text) !void {
    if (address.len == 0 or address[address.len - 1] == '/') return error.InvalidPath;
    if (!std.mem.startsWith(u8, address, "https://")) return mediaPath(address);
    try checkText(address);
    try httpsAddress(address["https://".len..]);
}
/// Everything after https://. It needs a host and then a path or a query,
/// because the bare host names no file. Browsers refuse credentials in media.
fn httpsAddress(rest: Text) !void {
    const end = std.mem.findAny(u8, rest, "/?#") orelse return error.InvalidPath;
    if (rest[end] == '#') return error.InvalidPath;
    try authority(rest[0..end]);
    for (rest[end..], end..) |ch, i| switch (ch) {
        0...0x20, 0x7f, '\\' => return error.InvalidPath,
        '%' => if (rest.len - i < 3 or !isHexDigit(rest[i + 1]) or !isHexDigit(rest[i + 2])) return error.InvalidPath,
        else => {},
    };
}
/// A host name, IPv4 address or bracketed IPv6 address, and maybe a port.
fn authority(text: Text) !void {
    var host = text;
    if (std.mem.startsWith(u8, text, "[")) {
        const close = std.mem.findScalar(u8, text, ']') orelse return error.InvalidPath;
        try ip6(text[1..close]);
        if (close + 1 == text.len) return;
        if (text[close + 1] != ':') return error.InvalidPath;
        return port(text[close + 2 ..]);
    }
    if (std.mem.findScalar(u8, text, ':')) |colon| {
        try port(text[colon + 1 ..]);
        host = text[0..colon];
    }
    // One final dot marks a fully qualified name.
    if (std.mem.endsWith(u8, host, ".")) host = host[0 .. host.len - 1];
    if (host.len == 0 or host.len > 253) return error.InvalidPath;
    var labels = std.mem.splitScalar(u8, host, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63) return error.InvalidPath;
        // Browsers encode an international name themselves.
        for (label) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_' and ch < 0x80) return error.InvalidPath;
    }
}
/// Eight groups of hex digits, or fewer around one double colon.
fn ip6(text: Text) !void {
    const gap = std.mem.find(u8, text, "::") orelse {
        if (try hexGroups(text) != 8) return error.InvalidPath;
        return;
    };
    if (try hexGroups(text[0..gap]) + try hexGroups(text[gap + 2 ..]) > 7) return error.InvalidPath;
}
fn hexGroups(text: Text) !usize {
    if (text.len == 0) return 0;
    var count: usize = 0;
    var groups = std.mem.splitScalar(u8, text, ':');
    while (groups.next()) |group| : (count += 1) {
        if (group.len == 0 or group.len > 4) return error.InvalidPath;
        for (group) |ch| if (!isHexDigit(ch)) return error.InvalidPath;
    }
    return count;
}
fn port(digits: Text) !void {
    if (digits.len == 0) return error.InvalidPath;
    for (digits) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidPath;
    _ = std.fmt.parseInt(u16, digits, 10) catch return error.InvalidPath;
}
/// Accept an asset that every page of a site can name the same way: a
/// root-relative path or a complete https:// address.
pub fn sharedAsset(address: Text) !void {
    if (!std.mem.startsWith(u8, address, "https://") and !std.mem.startsWith(u8, address, "/")) return error.InvalidPath;
    try mediaAddress(address);
}
fn isHexDigit(ch: u8) bool {
    return std.ascii.isHex(ch);
}
fn hexVal(ch: u8) u8 {
    return if (ch >= '0' and ch <= '9') ch - '0' else std.ascii.toLower(ch) - 'a' + 10;
}
fn mediaPath(path: Text) !void {
    if (std.mem.find(u8, path, "//") != null) return error.InvalidPath;
    var i: usize = 0;
    while (i < path.len) : (i += 1) {
        const ch = path[i];
        if (ch == '%') {
            if (i + 2 >= path.len or !isHexDigit(path[i + 1]) or !isHexDigit(path[i + 2])) return error.InvalidPath;
            const decoded = (hexVal(path[i + 1]) << 4) | hexVal(path[i + 2]);
            if (decoded == 0 or decoded == '/' or decoded == '\\' or decoded == '.') return error.InvalidPath;
            i += 2;
            continue;
        }
        if (!std.ascii.isAlphanumeric(ch) and std.mem.findScalar(u8, "-_./", ch) == null) return error.InvalidPath;
    }
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.InvalidPath;
}

fn checkQuery(query: Text) !void {
    var i: usize = 0;
    while (i < query.len) : (i += 1) switch (query[i]) {
        'A'...'Z', 'a'...'z', '0'...'9' => {},
        '-', '.', '_', '~', '!', '$', '&', '\'', '(', ')', '*', '+', ',', ';', '=', ':', '@', '/', '?' => {},
        '%' => {
            if (query.len - i < 3 or !std.ascii.isHex(query[i + 1]) or !std.ascii.isHex(query[i + 2])) return error.InvalidQuery;
            i += 2;
        },
        else => return error.InvalidQuery,
    };
}

/// Children of an unwrapped group.
fn childrenOf(node: Node) []const Node {
    return switch (node) {
        .styled => unreachable,
        .card, .column, .row, .list, .list_row => |group| group,
        inline .fragment, .form, .disclosure => |group| group.children,
        else => &.{},
    };
}

/// Whether a validated tree needs the browser host for embeds and their actions.
pub fn usesSurface(nodes: []const Node) bool {
    for (nodes) |raw| {
        const n = raw.viewportContent(null).?;
        if (n == .embed or (n == .action and n.action.embed() != null) or usesSurface(childrenOf(n))) return true;
    }
    return false;
}

/// Whether a validated tree has a copy or toggle action.
pub fn usesControls(nodes: []const Node) bool {
    for (nodes) |raw| {
        const n = raw.viewportContent(null).?;
        if ((n == .action and n.action.embed() == null) or usesControls(childrenOf(n))) return true;
    }
    return false;
}

fn hasDisclosure(nodes: []const Node, id: u32) bool {
    for (nodes) |raw| {
        const n = raw.viewportContent(null).?;
        if ((n == .disclosure and n.disclosure.id == id) or hasDisclosure(childrenOf(n), id)) return true;
    }
    return false;
}

fn hasEmbed(nodes: []const Node, id: u32) bool {
    for (nodes) |raw| {
        const n = raw.viewportContent(null).?;
        if ((n == .embed and n.embed.id == id) or hasEmbed(childrenOf(n), id)) return true;
    }
    return false;
}

/// Every action needs its target in the same document: a page and the panel.
fn checkActions(nodes: []const Node, page: Page, panel: []const Node) error{ UnknownEmbed, UnknownDisclosure }!void {
    for (nodes) |raw| {
        const n = raw.viewportContent(null).?;
        if (n == .action) {
            if (n.action.embed()) |id| {
                if (!hasEmbed(page.children, id) and !hasEmbed(panel, id)) return error.UnknownEmbed;
            } else if (n.action.does == .toggle) {
                const id = n.action.does.toggle.disclosure;
                if (id == 0 or (!hasDisclosure(page.children, id) and !hasDisclosure(panel, id))) return error.UnknownDisclosure;
            }
        }
        try checkActions(childrenOf(n), page, panel);
    }
}

fn validateFragment(id: Text) !void {
    try name(id);
    for (id) |c| if (c <= ' ' or c == 127) return error.InvalidFragment;
}

/// Slideshow facts for one rendered document: a page plus the shared panel.
const SlideDocument = struct {
    clocks: u8 = 0,
    selected: bool = false,

    fn clock(self: *SlideDocument) !void {
        if (self.clocks != 0) return error.CompetingSlideClocks;
        self.clocks = 1;
    }
    /// Radios share one name per document, so only one may start checked.
    fn initial(self: *SlideDocument) !void {
        if (self.selected) return error.DuplicateInitialSlide;
        self.selected = true;
    }
    /// Pages share no document with each other, only with the panel.
    fn combine(pages: SlideDocument, panel: SlideDocument) !void {
        if (pages.clocks != 0 and panel.clocks != 0) return error.CompetingSlideClocks;
    }
};

/// Effective viewport range, inclusive from and exclusive below.
const Range = struct {
    from: u16 = 0,
    below: u32 = std.math.maxInt(u16) + 1,

    fn narrower(self: Range, outer: Range) bool {
        return self.from > outer.from or self.below < outer.below;
    }
};

/// Walk context inherited by nested nodes.
const Scope = struct {
    form: ?Range = null,
    range: Range = .{},
    fragment: bool = false,
};

/// Finds duplicates among any number of IDs in fixed memory. Each pass keeps
/// one window and compares every later ID with it, so the earlier ID of any
/// duplicate pair is kept in exactly one pass.
const UniqueIds = struct {
    const window = 512;

    seen: [window]u32 = undefined,
    kept: usize = 0,
    /// IDs already compared by earlier passes.
    skip: usize = 0,
    total: usize = 0,

    /// Returns false for a duplicate.
    fn add(self: *UniqueIds, id: u32) bool {
        const index = self.total;
        self.total += 1;
        if (index < self.skip) return true;
        if (std.mem.findScalar(u32, self.seen[0..self.kept], id) != null) return false;
        if (self.kept < window) {
            self.seen[self.kept] = id;
            self.kept += 1;
        }
        return true;
    }
    fn pending(self: *const UniqueIds) bool {
        return self.skip + window < self.total;
    }
    fn nextPass(self: *UniqueIds) void {
        self.skip += window;
        self.kept = 0;
        self.total = 0;
    }
};

/// Skip a wrapper chain of any length. A fast and a slow pointer can only
/// meet again when the chain loops.
fn unwrapped(node: *const Node) error{CyclicTree}!*const Node {
    var slow = node;
    var fast = node;
    while (fast.* == .styled) {
        fast = fast.styled.child;
        if (fast.* != .styled) break;
        fast = fast.styled.child;
        slow = slow.styled.child;
        if (fast == slow) return error.CyclicTree;
    }
    return fast;
}

const Check = struct {
    app: App,
    slides: SlideDocument = .{},
    /// Child count of the enclosing clock, if any.
    clock: ?u8 = null,
    in_slide_group: bool = false,
    ids: UniqueIds = .{},
    scroll_ids: UniqueIds = .{},
    fields: usize = 0,
    actions: usize = 0,
    method: Method = .post,
    fn add(self: *Check, id: u32, label: Text) !void {
        try name(label);
        if (id == 0 or !self.ids.add(id)) return error.InvalidId;
    }
    fn field(self: *Check, id: u32, label: Text, field_name: Text, scope: Scope) !void {
        if (scope.form == null) return error.MissingForm;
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
            if (l.query.len != 0) return error.InvalidQuery;
            return;
        }
        try local(l.path);
        try checkQuery(l.query);
        if (l.query.len != 0 and l.path.len + 1 + l.query.len > max_target_bytes) return error.QueryTooLong;
        if (!l.external and pageFor(self.app, l.path) == null) return error.UnknownRoute;
    }
    fn slide(self: *Check, slides: Slides, group: Node, shadowed: bool, in_form: bool) !void {
        if (shadowed or self.in_slide_group) return error.MisplacedSlides;
        switch (slides) {
            .clock => |c| {
                if (self.clock != null) return error.MisplacedSlides;
                try self.slides.clock();
                self.clock = c.count;
            },
            .images, .captions, .dots => {
                const count = self.clock orelse return error.MisplacedSlides;
                const items = switch (group) {
                    .row, .column => |items| items,
                    else => unreachable,
                };
                if (items.len != count) return error.InvalidSlides;
                if (slides == .dots) {
                    // Native radios would otherwise join the form submission.
                    if (in_form) return error.MisplacedSlides;
                    if (slides.dots.initial != null) try self.slides.initial();
                }
                self.in_slide_group = true;
            },
        }
    }
    /// Reject a validation-capable control that a narrower range than its
    /// form's could hide while the form still submits.
    fn conditional(scope: Scope, validates: bool, comptime err: anyerror) !void {
        const form = scope.form orelse return;
        if (validates and scope.range.narrower(form)) return err;
    }
    /// Compare the IDs beyond the first window. Runs only on a tree that
    /// `walk` accepted, so wrapper chains end and depth is bounded.
    fn remainingIds(self: *Check) !void {
        while (self.ids.pending() or self.scroll_ids.pending()) {
            const ids = self.ids.total;
            const scroll_ids = self.scroll_ids.total;
            self.ids.nextPass();
            self.scroll_ids.nextPass();
            for (self.app.navigation) |l| if (!self.ids.add(l.id)) return error.InvalidId;
            for (self.app.pages) |p| try self.walkIds(p.children);
            try self.walkIds(self.app.panel);
            // Both walks must visit the same IDs, or a window would shift.
            std.debug.assert(self.ids.total == ids and self.scroll_ids.total == scroll_ids);
        }
    }
    fn walkIds(self: *Check, nodes: []const Node) error{ InvalidId, DuplicateScrollId }!void {
        for (nodes) |*raw| {
            var n = raw;
            while (n.* == .styled) : (n = n.styled.child) {
                const layout = n.styled.layout orelse continue;
                if (layout.scroll_id) |id| if (!self.scroll_ids.add(id)) return error.DuplicateScrollId;
            }
            switch (n.*) {
                .styled => unreachable,
                .card, .column, .row, .list, .list_row => |group| try self.walkIds(group),
                inline .fragment, .form => |group| try self.walkIds(group.children),
                .disclosure => |d| {
                    if (d.id != 0 and !self.ids.add(d.id)) return error.InvalidId;
                    try self.walkIds(d.children);
                },
                inline .link, .textarea, .input, .select, .checkbox, .submit, .palette_button, .embed, .action => |c| {
                    if (!self.ids.add(c.id)) return error.InvalidId;
                },
                .heading, .title, .text, .caption, .alert, .status, .badge, .divider, .hidden, .image, .figure, .audio, .audio_deck, .video, .code => {},
            }
        }
    }
    /// Depth counts nested groups. Wrappers add none, because every renderer
    /// unwraps them in a loop.
    fn walk(self: *Check, nodes: []const Node, depth: usize, scope: Scope) !void {
        if (depth > 12) return error.TooDeep;
        const in_form = scope.form != null;
        for (nodes) |n| switch (n) {
            .styled => {
                const outer_clock = self.clock;
                const outer_group = self.in_slide_group;
                defer {
                    self.clock = outer_clock;
                    self.in_slide_group = outer_group;
                }
                const content = try unwrapped(&n);
                var inner = scope;
                // Only the outermost layout of a chain applies, matching
                // `Node.viewportContent`.
                var arranged = false;
                var wrapper = &n;
                while (wrapper.* == .styled) : (wrapper = wrapper.styled.child) {
                    const s = wrapper.styled;
                    try validStyle(s.style);
                    const layout = s.layout orelse continue;
                    try layout.check(content.*);
                    if (layout.scroll_id) |id| if (!self.scroll_ids.add(id)) return error.DuplicateScrollId;
                    if (layout.slides) |slides| try self.slide(slides, content.*, arranged, in_form);
                    if (!arranged) inner.range = layout.narrow(scope.range);
                    arranged = true;
                }
                try self.walk(content[0..1], depth, inner);
            },
            .divider => {},
            .image => |img| try img.check(),
            .figure => |fig| {
                try fig.image.check();
                try checkText(fig.caption);
            },
            .audio => |aud| try aud.check(),
            .audio_deck => |deck| try deck.check(),
            .video => |v| try v.check(),
            .code => |c| {
                try checkText(c.text);
                try checkText(c.label);
            },
            .fragment => |f| {
                try validateFragment(f.id);
                var body = scope;
                body.fragment = true;
                try self.walk(f.children, depth + 1, body);
            },
            // Replacing a region would reload the embedded page.
            .embed => |e| {
                if (scope.fragment) return error.SurfaceInFragment;
                try self.add(e.id, e.title);
                try local(e.src);
            },
            .action => |a| {
                if (scope.fragment and a.embed() != null) return error.SurfaceInFragment;
                try self.add(a.id, a.label);
                try checkText(a.active_label);
                switch (a.does) {
                    .fullscreen => |f| {
                        try name(f.hint);
                        try name(f.touch_hint);
                    },
                    .copy => |c| {
                        if (c.text.len == 0) return error.EmptyCopyText;
                        try checkText(c.text);
                    },
                    .pointer_lock, .toggle => {},
                }
                self.actions += 1;
            },
            .hidden => |f| {
                if (!in_form) return error.MissingForm;
                try name(f.name);
                try checkText(f.value);
                if (f.value.len > max_value_bytes) return error.ValueTooLong;
            },
            .badge, .heading, .title, .text, .caption, .alert, .status => |s| try checkText(s),
            .card, .column, .row, .list, .list_row => |group| try self.walk(group, depth + 1, scope),
            .disclosure => |d| {
                if (d.id == 0) try name(d.summary) else {
                    // Open state shares the bounded edit entries.
                    try self.add(d.id, d.summary);
                    self.fields += 1;
                    if (self.fields > max_fields) return error.TooManyFields;
                }
                try self.walk(d.children, depth + 1, scope);
            },
            .link => |l| try self.link(l),
            .form => |f| {
                if (in_form) return error.NestedForm;
                try local(f.action);
                self.method = f.method;
                if (f.fragment) |id| try validateFragment(id);
                var body = scope;
                body.form = scope.range;
                try self.walk(f.children, depth + 1, body);
            },
            .textarea => |f| {
                try self.field(f.id, f.label, f.name, scope);
                try conditional(scope, f.required, error.ConditionalValidation);
                try checkText(f.value);
                try checkText(f.placeholder);
                if (f.value.len > max_value_bytes) return error.ValueTooLong;
            },
            .input => |f| {
                if (f.kind == .password and (f.value.len != 0 or self.method == .get)) return error.InvalidPasswordField;
                try self.field(f.id, f.label, f.name, scope);
                try conditional(scope, f.kind == .password, error.ConditionalPassword);
                try conditional(scope, f.required or f.kind == .email, error.ConditionalValidation);
                if (f.value.len > max_value_bytes) return error.ValueTooLong;
                try checkText(f.value);
                if (std.mem.findAny(u8, f.value, "\r\n") != null) return error.InvalidValue;
            },
            .select => |f| {
                try self.field(f.id, f.label, f.name, scope);
                try conditional(scope, f.required, error.ConditionalValidation);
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
                try self.field(f.id, f.label, f.name, scope);
                try conditional(scope, f.required, error.ConditionalValidation);
                if (f.value.len > max_value_bytes) return error.ValueTooLong;
                try name(f.value);
            },
            .palette_button => |b| {
                if (self.app.commands.len == 0) return error.MissingCommands;
                try self.add(b.id, b.label);
            },
            .submit => |b| {
                if (!in_form) return error.MissingForm;
                try self.add(b.id, b.label);
                if (b.include_value) try name(b.name);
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
    if (app.tokens) |tokens| {
        if (tokens.body_font) |family| try validFamily(family);
        if (tokens.display_font) |family| try validFamily(family);
    }
    for (app.font_faces) |face| {
        try validFamily(face.family);
        try local(face.src);
        if (face.src[face.src.len - 1] == '/') return error.InvalidPath;
        const last = face.max_weight orelse face.weight;
        if (face.weight == 0 or last < face.weight or last > 1000) return error.InvalidStyle;
    }
    for (app.styles) |rule| try validStyle(rule.style);
    if (app.pages.len == 0) return error.MissingPage;
    var c = Check{ .app = app };
    for (app.navigation) |l| try c.link(l);
    var pages: SlideDocument = .{};
    for (app.pages, 0..) |p, i| {
        try local(p.path);
        try name(p.title);
        if (pageFor(app, p.path) != i or std.mem.eql(u8, p.path, "/index.html")) return error.DuplicatePage;
        c.slides = .{};
        try c.walk(p.children, 0, .{});
        pages.clocks |= c.slides.clocks;
    }
    c.slides = .{};
    try c.walk(app.panel, 0, .{});
    for (app.pages) |p| try validateAudioDocument(p.children, app.panel);
    try pages.combine(c.slides);
    try c.remainingIds();
    if (c.actions != 0) for (app.pages) |p| {
        try checkActions(p.children, p, app.panel);
        try checkActions(app.panel, p, app.panel);
    };
    // Command targets use recursive lookup only after the depth check.
    try interactions.validate(app);
}

const AudioDeckWindow = struct {
    const window = 64;
    skip: usize = 0,
    kept: usize = 0,
    total: usize = 0,
    seen: [window]Text = undefined,

    fn add(self: *AudioDeckWindow, group: Text) bool {
        const index = self.total;
        self.total += 1;
        if (index < self.skip) return true;
        for (self.seen[0..self.kept]) |s| {
            if (std.mem.eql(u8, s, group)) return false;
        }
        if (self.kept < window) {
            self.seen[self.kept] = group;
            self.kept += 1;
        }
        return true;
    }

    fn pending(self: *const AudioDeckWindow) bool {
        return self.skip + window < self.total;
    }

    fn nextPass(self: *AudioDeckWindow) void {
        self.skip += window;
        self.kept = 0;
        self.total = 0;
    }
};

const AudioHotkeyWindow = struct {
    const window = 64;
    const Pair = struct { group: Text, hotkey: u8 };
    skip: usize = 0,
    kept: usize = 0,
    total: usize = 0,
    seen: [window]Pair = undefined,

    fn add(self: *AudioHotkeyWindow, group: Text, hotkey: u8) bool {
        const index = self.total;
        self.total += 1;
        if (index < self.skip) return true;
        for (self.seen[0..self.kept]) |s| {
            if (s.hotkey == hotkey and std.mem.eql(u8, s.group, group)) return false;
        }
        if (self.kept < window) {
            self.seen[self.kept] = .{ .group = group, .hotkey = hotkey };
            self.kept += 1;
        }
        return true;
    }

    fn pending(self: *const AudioHotkeyWindow) bool {
        return self.skip + window < self.total;
    }

    fn nextPass(self: *AudioHotkeyWindow) void {
        self.skip += window;
        self.kept = 0;
        self.total = 0;
    }
};

fn walkAudioDecks(nodes: []const Node, decks: *AudioDeckWindow) !void {
    for (nodes) |n| {
        switch (n) {
            .styled => |s| try walkAudioDecks(s.child[0..1], decks),
            .audio_deck => |deck| {
                if (!decks.add(deck.group)) return error.InvalidAudioMetadata;
            },
            .fragment => |f| try walkAudioDecks(f.children, decks),
            .card, .column, .row, .list, .list_row => |group| try walkAudioDecks(group, decks),
            .disclosure => |d| try walkAudioDecks(d.children, decks),
            .form => |f| try walkAudioDecks(f.children, decks),
            else => {},
        }
    }
}

fn walkAudioHotkeys(nodes: []const Node, hotkeys: *AudioHotkeyWindow) !void {
    for (nodes) |n| {
        switch (n) {
            .styled => |s| try walkAudioHotkeys(s.child[0..1], hotkeys),
            .audio => |aud| {
                if (aud.group.len != 0) {
                    if (aud.hotkey) |hk| {
                        if (!hotkeys.add(aud.group, std.ascii.toUpper(hk))) return error.InvalidAudioMetadata;
                    }
                }
            },
            .fragment => |f| try walkAudioHotkeys(f.children, hotkeys),
            .card, .column, .row, .list, .list_row => |group| try walkAudioHotkeys(group, hotkeys),
            .disclosure => |d| try walkAudioHotkeys(d.children, hotkeys),
            .form => |f| try walkAudioHotkeys(f.children, hotkeys),
            else => {},
        }
    }
}

fn validateAudioDocument(page_children: []const Node, panel: []const Node) !void {
    var decks: AudioDeckWindow = .{};
    while (true) {
        try walkAudioDecks(page_children, &decks);
        try walkAudioDecks(panel, &decks);
        if (!decks.pending()) break;
        decks.nextPass();
    }
    var hotkeys: AudioHotkeyWindow = .{};
    while (true) {
        try walkAudioHotkeys(page_children, &hotkeys);
        try walkAudioHotkeys(panel, &hotkeys);
        if (!hotkeys.pending()) break;
        hotkeys.nextPass();
    }
}

const control_lookup = @import("component_control.zig");
const Control = control_lookup.Control;
const find = control_lookup.find;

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
    viewport_width: ?f32 = null,
    page: usize = 0,
    focus: u32 = 0,
    entries: [max_fields]Entry = @splat(.{}),
    /// Backs the destination of the last activated link that has a query.
    destination: [max_target_bytes]u8 = @splat(0),

    /// Reset focus when the target leaves the layout. Edits remain keyed by ID.
    pub fn setViewportWidth(self: *State, app: App, width: ?f32) void {
        if (width) |w| if (!std.math.isFinite(w) or w <= 0) return;
        self.viewport_width = width;
        if (self.focus != 0 and self.visible(app, self.focus) == null) self.focus = 0;
    }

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
            .textarea => |f| self.edited(f.id) orelse f.value,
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
    pub fn isPassword(self: *const State, app: App, id: u32) bool {
        const hit = self.visible(app, id) orelse return false;
        return hit.node == .input and hit.node.input.kind == .password;
    }
    /// Hosts open the palette for these IDs instead of calling activate.
    pub fn isPaletteButton(self: *const State, app: App, id: u32) bool {
        const hit = self.visible(app, id) orelse return false;
        return hit.node == .palette_button;
    }
    /// Match activation visibility for the button, but submission includes
    /// all fields in its form, even those outside the current viewport.
    pub fn submitsEditor(self: *const State, app: App, submit_id: u32, editor_id: u32) bool {
        const hit = self.visible(app, submit_id) orelse return false;
        if (hit.node != .submit) return false;
        const form = hit.form orelse return false;
        const editor = find(form.children, editor_id, form, null, null) orelse return false;
        return editor.node == .input or editor.node == .textarea;
    }
    pub fn isChoice(self: *const State, app: App, id: u32) bool {
        const hit = self.visible(app, id) orelse return false;
        return hit.node == .checkbox or hit.node == .select;
    }
    /// Commands can only invoke controls on the active page or persistent shell.
    pub fn canActivate(app: App, page: usize, id: u32) bool {
        const hit = control_lookup.target(app, page, id, null) orelse return false;
        return !hit.hidden and control_lookup.enabled(hit.node);
    }
    /// Null means the control is not an activation target on this page.
    pub fn activationVisibility(app: App, page: usize, id: u32) ?bool {
        return activationVisibilityAt(app, page, id, null);
    }
    pub fn activationVisibilityAt(app: App, page: usize, id: u32, width: ?f32) ?bool {
        const hit = control_lookup.target(app, page, id, width) orelse return null;
        return !hit.hidden;
    }
    pub fn hasControl(self: *const State, app: App, id: u32) bool {
        return self.visible(app, id) != null;
    }
    /// The page an internal link opens, without navigating. Null otherwise.
    pub fn route(self: *const State, app: App, id: u32) ?usize {
        const hit = self.visible(app, id) orelse return null;
        if (hit.node != .link or hit.node.link.external) return null;
        return pageFor(app, hit.node.link.path);
    }
    fn visible(self: *const State, app: App, id: u32) ?Control {
        return self.lookup(app, id, self.viewport_width);
    }
    /// Whether an identified disclosure is open. Anonymous ones report
    /// their declaration; canvas and native widgets still show their children.
    pub fn isOpen(self: *const State, d: Disclosure) bool {
        return if (self.edited(d.id)) |v| v.len != 0 else d.open;
    }
    /// Null unless the current projection contains this disclosure toggle.
    pub fn disclosureOpen(self: *const State, app: App, id: u32) ?bool {
        const hit = self.visible(app, id) orelse return null;
        return if (hit.node == .disclosure) self.isOpen(hit.node.disclosure) else null;
    }
    /// Null unless an identified disclosure encloses the control at the
    /// current width. Otherwise whether every such disclosure is open.
    pub fn disclosedVisibility(self: *const State, app: App, id: u32) ?bool {
        const hit = self.locate(app, id, self.viewport_width) orelse return null;
        return if (hit.gated) !hit.closed else null;
    }
    // Controls inside a closed identified disclosure are absent.
    fn lookup(self: *const State, app: App, id: u32, width: ?f32) ?Control {
        const hit = self.locate(app, id, width) orelse return null;
        return if (hit.closed) null else hit;
    }
    fn locate(self: *const State, app: App, id: u32, width: ?f32) ?Control {
        if (self.page >= app.pages.len or id == 0) return null;
        for (app.navigation) |l| if (l.id == id) return .{ .node = .{ .link = l } };
        return find(app.pages[self.page].children, id, null, width, self) orelse find(app.panel, id, null, width, self);
    }
    pub fn edit(self: *State, app: App, id: u32, text: Text) !void {
        const hit = self.visible(app, id) orelse return error.UnknownControl;
        return self.editField(hit, id, text);
    }

    /// Synchronize a mounted form, including controls inside closed disclosures
    /// or responsive groups. Unchanged defaults remain unedited. This never
    /// activates a control, opens its ancestors or moves focus.
    pub fn restoreControl(self: *State, app: App, id: u32, restored: union(enum) { field: Text, disclosure: bool }) !void {
        const hit = self.locate(app, id, null) orelse return error.UnknownControl;
        const focus = self.focus;
        defer self.focus = focus;
        switch (restored) {
            .disclosure => |open| {
                if (hit.node != .disclosure) return error.NotEditable;
                if (self.isOpen(hit.node.disclosure) != open) try self.store(id, if (open) "open" else "");
            },
            .field => |text| {
                switch (hit.node) {
                    .textarea, .input, .select, .checkbox => {},
                    else => return error.NotEditable,
                }
                if (!std.mem.eql(u8, self.fieldValue(hit.node), text)) try self.editField(hit, id, text);
            },
        }
    }

    fn editField(self: *State, hit: Control, id: u32, text: Text) !void {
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
        return self.store(id, text);
    }
    fn store(self: *State, id: u32, text: Text) !void {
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
    /// First missing required control in a form, in declaration order.
    /// Like browser constraint validation, this ignores viewport ranges.
    /// `validate` rejects forms where that could block on an unseen control.
    pub fn required(self: *const State, nodes: []const Node) ?u32 {
        for (nodes) |raw| {
            const n = raw.viewportContent(null).?;
            switch (n) {
                .styled => unreachable,
                .fragment => |f| if (self.required(f.children)) |hit| return hit,
                .textarea => |f| if (f.required and self.fieldValue(n).len == 0) return f.id,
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
                .card, .column, .row, .list, .list_row => |children| if (self.required(children)) |id| return id,
                .disclosure => |d| if (self.required(d.children)) |id| return id,
                else => {},
            }
        }
        return null;
    }
    fn linkTarget(self: *State, l: Link) error{QueryTooLong}!Text {
        if (l.query.len == 0) return l.path;
        return std.fmt.bufPrint(&self.destination, "{s}?{s}", .{ l.path, l.query }) catch error.QueryTooLong;
    }
    /// A returned destination stays valid until the next activation.
    pub fn activate(self: *State, app: App, id: u32) !Effect {
        const hit = self.visible(app, id) orelse return error.UnknownControl;
        switch (hit.node) {
            .link => |l| {
                const destination = try self.linkTarget(l);
                if (l.external) return .{ .external = destination };
                const next_page = pageFor(app, l.path) orelse return error.UnknownRoute;
                for (&self.entries) |*entry| {
                    // Navigation clears passwords even in a dormant group.
                    const control = self.locate(app, entry.id, null) orelse continue;
                    if (control.node == .input and control.node.input.kind == .password) {
                        @memset(&entry.text, 0);
                        entry.len = 0;
                    }
                }
                self.page = next_page;
                self.focus = 0;
                return .{ .navigate = destination };
            },
            .embed => |e| return .{ .external = e.src },
            .select => |f| {
                if (!control_lookup.enabled(hit.node)) return error.UnknownControl;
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
            .disclosure => |d| {
                try self.store(id, if (self.isOpen(d)) "" else "open");
                return .none;
            },
            .submit => |b| {
                const form = hit.form orelse return error.MissingForm;
                if (b.validate) if (self.required(form.children)) |field| {
                    // Keep focus on the submitter for hidden or disabled fields.
                    self.focus = id;
                    if (self.visible(app, field)) |invalid| {
                        if (control_lookup.enabled(invalid.node)) self.focus = field;
                    }
                    return error.Required;
                };
                self.focus = id;
                return .{ .submit = .{ .action = form.action, .method = form.method, .button = b, .fields = form.children } };
            },
            else => return error.UnknownControl,
        }
    }
};

fn validFamily(family: Text) !void {
    if (std.mem.trim(u8, family, " ").len == 0 or !std.unicode.utf8ValidateSlice(family)) return error.InvalidStyle;
    for (family) |c| switch (c) {
        0...31, 127, '"', '\\', '<', '>' => return error.InvalidStyle,
        else => {},
    };
}

fn validStyle(s: Style) !void {
    if (s.font_family) |family| try validFamily(family);
    if (s.letter_spacing) |spacing| if (!std.math.isFinite(spacing)) return error.InvalidStyle;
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

/// Lower an HTML choice contract to ordinary shared controls. Reserve a
/// contiguous ID range from first_id for the optional note and controls.
/// Radio mode is a required choice followed by an unnamed confirmation.
pub fn optionCards(comptime first_id: u32, comptime cards: @import("html.zig").OptionCards) Node {
    comptime cards.validate() catch |err| @compileError(@errorName(err));
    const Content = struct {
        const choices = blk: {
            var values: [cards.options.len + 1]Option = undefined;
            values[0] = .{ .value = "", .label = cards.prompt };
            for (cards.options, 1..) |card, i| {
                values[i] = .{ .value = card.key, .label = choiceLabel(card) };
            }
            break :blk values;
        };
        fn choiceLabel(comptime card: @import("html.zig").OptionCard) Text {
            return card.label ++ (if (card.recommended) " (recommended)" else "") ++
                (if (card.summary.len != 0) " — " ++ card.summary else "");
        }
        const children = blk: {
            @setEvalBranchQuota(100000);
            var items: [1 + cards.hidden.len + @as(usize, @intFromBool(cards.note != null)) + (if (cards.mode == .radio) 2 else cards.options.len)]Node = undefined;
            items[0] = .{ .title = cards.prompt };
            var at: usize = 1;
            var id = first_id;
            for (cards.hidden) |field| {
                items[at] = .{ .hidden = .{ .name = field.name, .value = field.value } };
                at += 1;
            }
            if (cards.note) |note| {
                items[at] = .{ .textarea = .{ .id = id, .label = if (note.label.len == 0) note.name else note.label, .name = note.name, .value = note.value, .required = note.required } };
                at += 1;
                id += 1;
            }
            if (cards.mode == .radio) {
                items[at] = .{ .select = .{ .id = id, .label = cards.prompt, .name = cards.name, .required = true, .options = &choices } };
                items[at + 1] = .{ .submit = .{ .id = id + 1, .label = cards.submit_label, .name = "", .value = "", .include_value = false } };
            } else for (cards.options, 0..) |card, i| {
                items[at + i] = .{ .submit = .{ .id = id + @as(u32, @intCast(i)), .label = choiceLabel(card), .name = cards.name, .value = card.key } };
            }
            break :blk items;
        };
        const nodes = [_]Node{.{ .form = .{ .action = cards.action, .fragment = cards.fragment, .children = &children } }};
    };
    if (cards.fragment) |id| return .{ .fragment = .{ .id = id, .children = &Content.nodes } };
    return Content.nodes[0];
}

pub fn responseBlock(comptime first_id: u32, comptime block: @import("html.zig").ResponseBlock) Node {
    return switch (block) {
        .options => |cards| optionCards(first_id, cards),
    };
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

test "typography precedence composes optional tokens, role rules and local overrides and rejects invalid spacing" {
    const t = std.testing;
    const base_pages = [_]Page{.{ .path = "/", .title = "Home", .children = &.{} }};
    var app: App = .{ .name = "Type", .pages = &base_pages };
    try validate(app);
    for ([_]Role{ .app, .heading, .title, .text }) |role| {
        const default_type = typography(app, role, .{});
        try t.expect(default_type.family == null);
        try t.expect(default_type.letter_spacing == null);
    }

    app.tokens = .{ .body_font = "Book" };
    try validate(app);
    for ([_]Role{ .app, .heading, .title, .text }) |role| {
        const body_only = typography(app, role, .{});
        try t.expectEqualStrings("Book", body_only.family.?);
        try t.expect(body_only.letter_spacing == null);
    }

    app.tokens = .{ .display_font = "Display" };
    try validate(app);
    try t.expectEqualStrings("Display", typography(app, .heading, .{}).family.?);
    try t.expectEqualStrings("Display", typography(app, .title, .{}).family.?);
    try t.expect(typography(app, .text, .{}).family == null);

    app.tokens = .{ .body_font = "Book", .display_font = "Display" };
    app.styles = &.{
        .{ .role = .title, .style = .{ .font_family = "Editorial", .letter_spacing = -0.02 } },
        .{ .role = .title, .style = .{ .font_family = "Serif" } },
    };
    try validate(app);
    try t.expectEqualStrings("Display", typography(app, .heading, .{}).family.?);
    try t.expect(typography(app, .heading, .{}).letter_spacing == null);
    try t.expectEqualStrings("Book", typography(app, .text, .{}).family.?);
    const title_role = typography(app, .title, .{});
    try t.expectEqualStrings("Serif", title_role.family.?);
    try t.expectEqual(@as(?f32, -0.02), title_role.letter_spacing);

    const cleared = typography(app, .title, .{ .letter_spacing = 0 });
    try t.expectEqualStrings("Serif", cleared.family.?);
    try t.expectEqual(@as(?f32, 0), cleared.letter_spacing);

    const local_override = typography(app, .title, .{ .font_family = "Mono", .letter_spacing = 0.05 });
    try t.expectEqualStrings("Mono", local_override.family.?);
    try t.expectEqual(@as(?f32, 0.05), local_override.letter_spacing);

    for ([_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32) }) |bad| {
        const bad_rules = [_]Rule{.{ .role = .title, .style = .{ .letter_spacing = bad } }};
        try t.expectError(error.InvalidStyle, validate(.{
            .name = "Type",
            .styles = &bad_rules,
            .pages = &base_pages,
        }));
        const bad_nodes = [_]Node{styled(.{ .letter_spacing = bad }, .{ .title = "Bad" })};
        const bad_pages = [_]Page{.{ .path = "/", .title = "Home", .children = &bad_nodes }};
        try t.expectError(error.InvalidStyle, validate(.{
            .name = "Type",
            .pages = &bad_pages,
        }));
        try t.expectError(error.InvalidStyle, validate(.{
            .name = "Type",
            .pages = &base_pages,
            .panel = &bad_nodes,
        }));
        const bad_nav = [_]Link{.{ .id = 1, .label = "Home", .path = "/", .style = .{ .letter_spacing = bad } }};
        try t.expectError(error.InvalidStyle, validate(.{
            .name = "Type",
            .navigation = &bad_nav,
            .pages = &base_pages,
        }));
    }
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

test "shared choice blocks preserve one successful key and explicit confirmation" {
    const t = std.testing;
    const app: App = .{ .name = "Choices", .pages = &.{.{ .path = "/", .title = "Home", .children = &.{
        responseBlock(1, .{ .options = .{ .action = "/choose", .prompt = "Choose", .fragment = "choices", .options = &.{.{ .key = "a", .label = "Alpha", .recommended = true, .summary = "One" }}, .note = .{ .name = "note", .value = "hello" }, .hidden = &.{.{ .name = "thread", .value = "42" }} } }),
        optionCards(3, .{ .action = "/select", .prompt = "Pick", .mode = .radio, .options = &.{.{ .key = "b", .label = "Bravo" }} }),
    } }} };
    try validate(app);
    var state: State = .{};
    try t.expectEqualStrings("hello", state.currentValue(app, 1));
    try t.expectEqualStrings("a", (try state.activate(app, 2)).submit.button.value);
    try t.expectError(error.Required, state.activate(app, 4));
    _ = try state.activate(app, 3);
    try t.expectEqualStrings("b", state.currentValue(app, 3));
    try t.expect(!(try state.activate(app, 4)).submit.button.include_value);
    var buffer: [8192]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    try web.documentWithOptions(app, &state, &out, .{ .fragments = true });
    for ([_]Text{ "fragments-v1.js", "<section data-burin-region id=\"choices\"", "data-burin-fragment=\"choices\"", "type=\"hidden\" name=\"thread\" value=\"42\"", "Alpha (recommended)", "<select", " selected" }) |expected| try t.expect(std.mem.find(u8, out.buffered(), expected) != null);
}

test "larger apps, active links, list semantics and password defaults" {
    const t = std.testing;
    const controls = [_]Node{
        .{ .input = .{ .kind = .password, .id = 1, .name = "password", .label = "Password" } },
        .{ .textarea = .{ .id = 2, .name = "note", .label = "Note", .value = "hello", .placeholder = "Write", .required = true } },
        .{ .submit = .{ .id = 3, .label = "Remove", .name = "cmd", .value = "remove", .variant = .danger } },
    };
    var children = [_]Node{
        .{ .form = .{ .action = "/post", .children = &controls } },
        .{ .list = &.{.{ .list_row = &.{ .{ .link = .{ .id = 4, .active = true, .label = "Home", .path = "/" } }, .{ .badge = "New" } } }} },
        .divider,
    };
    const app: App = .{ .name = "Example", .pages = &.{.{ .path = "/", .title = "Home", .children = &children }} };
    try validate(app);
    var state: State = .{};
    try state.edit(app, 1, "sensitive");
    try t.expect(state.isPassword(app, 1));
    _ = try state.activate(app, 3);
    var buffer: [4096]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    try web.document(app, &state, &out);
    try t.expect(std.mem.find(u8, out.buffered(), "sensitive") == null);
    for ([_]Text{ "type=\"password\"", "placeholder=\"Write\"", ">hello</textarea>", "aria-current=\"page\"", "role=\"listitem\"", "class=\"badge\"", "<hr" }) |expected| try t.expect(std.mem.find(u8, out.buffered(), expected) != null);
    _ = try state.activate(app, 4);
    try t.expectEqualStrings("", state.currentValue(app, 1));
    children[0].form.method = .get;
    try t.expectError(error.InvalidPasswordField, validate(app));
    try t.expect(max_fields >= 64);
}

test "1,200 unique actions and 64 edited fields coexist without aliasing" {
    const t = std.testing;
    var items: [1200]Node = undefined;
    for (&items, 0..) |*n, i| {
        const id: u32 = @intCast(i + 1);
        n.* = if (i < max_fields) .{ .input = .{ .id = id, .name = "input", .label = "Input" } } else .{ .submit = .{ .id = id, .name = "choice", .label = "Send", .value = "value" } };
    }
    const form = [_]Node{.{ .form = .{ .action = "/submit", .children = &items } }};
    const app: App = .{ .name = "Scale", .pages = &.{.{ .path = "/", .title = "Home", .children = &form }} };
    try validate(app);
    var state: State = .{};
    for (1..max_fields + 1) |i| try state.edit(app, @intCast(i), if (i == 1) "first" else "other");
    try t.expectEqualStrings("first", state.currentValue(app, 1));
    try t.expectEqualStrings("other", state.currentValue(app, max_fields));
    try t.expectEqual(items.len, (try state.activate(app, items.len)).submit.button.id);
}

test "IDs stay unique at any count and across every window" {
    const t = std.testing;
    const Kind = enum { control, scroll };
    const Fixture = struct {
        fn check(nodes: []const Node) !void {
            return validate(.{ .name = "Scale", .pages = &.{.{ .path = "/", .title = "Home", .children = nodes }} });
        }
        fn set(kind: Kind, node: *Node, id: u32) void {
            const empty: Node = .{ .column = &.{} };
            node.* = switch (kind) {
                .control => .{ .link = .{ .id = id, .label = "Open", .path = "/" } },
                .scroll => arrange(.{ .scroll = true, .scroll_id = id }, empty),
            };
        }
    };
    const nodes = try t.allocator.alloc(Node, 5000);
    defer t.allocator.free(nodes);
    for ([_]Kind{ .control, .scroll }) |kind| {
        const duplicate = if (kind == .control) error.InvalidId else error.DuplicateScrollId;
        for (nodes, 1..) |*node, id| Fixture.set(kind, node, @intCast(id));
        for ([_]usize{ 512, 513, 1024, 1025, 1200, 5000 }) |n| try Fixture.check(nodes[0..n]);
        for ([_][2]u32{ .{ 0, 1 }, .{ 0, 1199 }, .{ 10, 900 }, .{ 511, 512 }, .{ 512, 1024 }, .{ 1023, 1024 }, .{ 1198, 1199 } }) |pair| {
            Fixture.set(kind, &nodes[pair[1]], pair[0] + 1);
            try t.expectError(duplicate, Fixture.check(nodes[0..1200]));
            // The pair is legal again once its later half is out of the tree.
            try Fixture.check(nodes[0..pair[1]]);
            Fixture.set(kind, &nodes[pair[1]], pair[1] + 1);
        }
        // Compare with a map on random trees that hold few or no duplicates.
        var prng = std.Random.DefaultPrng.init(0x1d5);
        const random = prng.random();
        var outcomes = [_]usize{ 0, 0 };
        for (0..60) |_| {
            const n = random.intRangeAtMost(usize, 1, 2000);
            var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
            defer seen.deinit(t.allocator);
            var unique = true;
            for (nodes[0..n]) |*node| {
                const id = random.intRangeAtMost(u32, 1, 1_000_000);
                if ((try seen.getOrPut(t.allocator, id)).found_existing) unique = false;
                Fixture.set(kind, node, id);
            }
            outcomes[@intFromBool(unique)] += 1;
            if (unique) try Fixture.check(nodes[0..n]) else try t.expectError(duplicate, Fixture.check(nodes[0..n]));
        }
        try t.expect(outcomes[0] > 5 and outcomes[1] > 5);
    }
}

test "every kind of control keeps its ID unique across navigation, pages and the panel" {
    const t = std.testing;
    var filler: [600]Node = undefined;
    for (&filler, 1000..) |*node, id| node.* = .{ .link = .{ .id = @intCast(id), .label = "Open", .path = "/" } };
    var nav = [_]Link{.{ .id = 1, .label = "Home", .path = "/" }};
    var fields = [_]Node{
        .{ .textarea = .{ .id = 2, .name = "a", .label = "A" } },
        .{ .input = .{ .id = 3, .name = "b", .label = "B" } },
        .{ .select = .{ .id = 4, .name = "c", .label = "C", .options = &.{} } },
        .{ .checkbox = .{ .id = 5, .name = "d", .label = "D" } },
        .{ .submit = .{ .id = 6, .name = "e", .label = "E", .value = "e" } },
    };
    const form = [_]Node{.{ .fragment = .{ .id = "form", .children = &.{.{ .form = .{ .action = "/", .children = &fields } }} } }};
    var inside = [_]Node{.{ .link = .{ .id = 8, .label = "Inside", .path = "/" } }};
    var second = [_]Node{
        .{ .disclosure = .{ .id = 7, .summary = "More", .children = &inside } },
        .{ .disclosure = .{ .summary = "Anonymous", .children = &.{.{ .text = "Text" }} } },
    };
    const groups = [_]Node{
        .{ .card = &form },                              .{ .list = &.{.{ .list_row = &second }} },
        .{ .row = &.{ .{ .heading = "H" }, .divider } }, .{ .image = .{ .src = "/a.png", .alt = "" } },
    };
    const panel = [_]Node{.{ .palette_button = .{ .id = 9, .label = "Commands" } }};
    const app: App = .{
        .name = "Everything",
        .navigation = &nav,
        .commands = &.{.{ .id = 1, .title = "Home", .action = .{ .activate = 1 } }},
        .pages = &.{ .{ .path = "/", .title = "Home", .children = &filler }, .{ .path = "/two", .title = "Two", .children = &groups } },
        .panel = &panel,
    };
    try validate(app);
    // Each later control in turn repeats an ID from the second window.
    const repeated = filler[550].link.id;
    const ids = [_]*u32{
        &fields[0].textarea.id, &fields[1].input.id,  &fields[2].select.id,
        &fields[3].checkbox.id, &fields[4].submit.id, &second[0].disclosure.id,
        &inside[0].link.id,
    };
    for (ids) |id| {
        const original = id.*;
        id.* = repeated;
        try t.expectError(error.InvalidId, validate(app));
        id.* = original;
        try validate(app);
    }
    var clash = app;
    clash.panel = &.{.{ .palette_button = .{ .id = repeated, .label = "Commands" } }};
    try t.expectError(error.InvalidId, validate(clash));
    nav[0].id = repeated;
    try t.expectError(error.InvalidId, validate(app));
}

test "image and figure append node tags and validate paths, sizes, sprites and text" {
    const t = std.testing;
    try t.expectEqual(@as(usize, 24), @as(usize, @backingInt(std.meta.activeTag(@as(Node, .{ .image = .{ .src = "/a.png", .alt = "" } })))));
    try t.expectEqual(@as(usize, 25), @as(usize, @backingInt(std.meta.activeTag(@as(Node, .{ .figure = .{ .image = .{ .src = "/a.png", .alt = "" } } })))));
    const ok: App = .{ .name = "Media", .pages = &.{.{ .path = "/", .title = "Home", .children = &.{
        .{ .image = .{ .src = "/assets/dot.png", .alt = "" } },
        .{ .image = .{ .src = "assets/sheet_1-2.webp", .alt = "Tile", .width = 96, .height = 32, .fit = .cover, .blend = .multiply, .sprite = .{ .columns = 4, .rows = 3, .column = 3, .row = 2, .cell_width = 24, .cell_height = 16 } } },
        .{ .figure = .{ .image = .{ .src = "/assets/photo.png", .alt = "" } } },
        .{ .figure = .{ .image = .{ .src = "/assets/photo.png", .alt = "View" }, .caption = "Figure 1" } },
    } }} };
    try validate(ok);

    for ([_]Text{
        "",
        "/",
        "assets/",
        "https://evil.example/a.png",
        "//evil.example/a.png",
        "javascript:alert(1)",
        "data:image/svg+xml,<svg/>",
        "../secret.png",
        "/assets/../secret.png",
        "./dot.png",
        "/a/./b.png",
        "/assets//a.png",
        "/a.png?x=1",
        "/a.png#top",
        "/a b.png",
        "/a\"b.png",
        "assets\\a.png",
    }) |bad_src| {
        const nodes = [_]Node{.{ .image = .{ .src = bad_src, .alt = "x" } }};
        try t.expectError(error.InvalidPath, validate(.{ .name = "M", .pages = &.{.{ .path = "/", .title = "H", .children = &nodes }} }));
    }
    for ([_]Image{
        .{ .src = "/a.png", .alt = "", .width = 0 },
        .{ .src = "/a.png", .alt = "", .height = 0 },
    }) |bad_size| {
        const nodes = [_]Node{.{ .figure = .{ .image = bad_size } }};
        try t.expectError(error.InvalidImageSize, validate(.{ .name = "M", .pages = &.{.{ .path = "/", .title = "H", .children = &nodes }} }));
    }
    for ([_]Sprite{
        .{ .columns = 0, .rows = 1, .column = 0, .row = 0 },
        .{ .columns = 1, .rows = 0, .column = 0, .row = 0 },
        .{ .columns = 4, .rows = 3, .column = 4, .row = 0 },
        .{ .columns = 4, .rows = 3, .column = 0, .row = 3 },
        .{ .columns = 4, .rows = 3, .column = 0, .row = 0, .cell_width = 0 },
        .{ .columns = 4, .rows = 3, .column = 0, .row = 0, .cell_height = 0 },
    }) |bad_sprite| {
        const nodes = [_]Node{.{ .image = .{ .src = "/sheet.png", .alt = "s", .sprite = bad_sprite } }};
        try t.expectError(error.InvalidSprite, validate(.{ .name = "M", .pages = &.{.{ .path = "/", .title = "H", .children = &nodes }} }));
    }
    for ([_]Node{
        .{ .image = .{ .src = "/a.png", .alt = "\x00" } },
        .{ .image = .{ .src = "/a.png", .alt = "\xff" } },
        .{ .figure = .{ .image = .{ .src = "/a.png", .alt = "" }, .caption = "\x00" } },
        .{ .figure = .{ .image = .{ .src = "/a.png", .alt = "" }, .caption = "\xff" } },
    }) |bad_text| {
        const nodes = [_]Node{bad_text};
        try t.expectError(error.InvalidText, validate(.{ .name = "M", .pages = &.{.{ .path = "/", .title = "H", .children = &nodes }} }));
    }
}

test {
    _ = command_draw;
    _ = interactions;
    _ = commands;
    _ = overlays;
}

test "validate tree depth before traversing command targets" {
    var nodes: [15]Node = undefined;
    nodes[0] = .{ .text = "leaf" };
    for (1..nodes.len) |i| nodes[i] = .{ .column = nodes[i - 1 .. i] };
    const app: App = .{ .name = "Deep", .pages = &.{.{ .title = "Page", .path = "/", .children = nodes[14..] }}, .commands = &.{.{ .id = 9, .title = "Action", .action = .{ .activate = 7 } }} };
    try std.testing.expectError(error.TooDeep, validate(app));
}

/// Validate one node as a page, then as a panel.
fn expectTree(expected: ?anyerror, node: *const Node) !void {
    const page: App = .{ .name = "Tree", .pages = &.{.{ .path = "/", .title = "Home", .children = node[0..1] }} };
    const panel: App = .{ .name = "Tree", .pages = &.{.{ .path = "/", .title = "Home", .children = &.{} }}, .panel = node[0..1] };
    for ([_]App{ page, panel }) |app| {
        if (expected) |err| try std.testing.expectError(err, validate(app)) else try validate(app);
    }
}

test "wrappers add no depth, while nested groups stop after twelve" {
    // Each level is a column inside three wrappers, one of them a layout.
    var nodes: [1 + 13 * 4]Node = undefined;
    nodes[0] = .{ .text = "Leaf" };
    for (0..13) |level| {
        const at = 1 + level * 4;
        nodes[at] = .{ .column = nodes[at - 1 .. at] };
        nodes[at + 1] = styledRuntime(.{ .padding = 1 }, &nodes[at]);
        nodes[at + 2] = arrangeRuntime(.{ .collapse_below = 100 }, &nodes[at + 1]);
        nodes[at + 3] = styledRuntime(.{}, &nodes[at + 2]);
    }
    try expectTree(null, &nodes[12 * 4]);
    try expectTree(error.TooDeep, &nodes[13 * 4]);
}

test "a long wrapper chain renders like its single merged wrapper" {
    const t = std.testing;
    var chain: [101]Node = undefined;
    chain[0] = .{ .text = "Leaf" };
    for (1..chain.len) |i| chain[i] = styledRuntime(.{ .padding = @intCast(i) }, &chain[i - 1]);
    try expectTree(null, &chain[100]);
    var bytes: [2][16 * 1024]u8 = undefined;
    var rendered: [2]Text = undefined;
    for ([_]Node{ chain[100], styledRuntime(.{ .padding = 100 }, &chain[0]) }, &bytes, &rendered) |node, *buffer, *result| {
        const app: App = .{ .name = "Tree", .pages = &.{.{ .path = "/", .title = "Home", .children = &.{node} }} };
        const state: State = .{};
        var out = std.Io.Writer.fixed(buffer);
        try web.document(app, &state, &out);
        try web.stylesheet(app, &out);
        result.* = out.buffered();
    }
    try t.expectEqualStrings(rendered[1], rendered[0]);

    // Every wrapper is still checked, and only the outermost layout applies.
    chain[1] = styledRuntime(.{ .weight = 0 }, &chain[0]);
    try expectTree(error.InvalidStyle, &chain[100]);
    chain[0] = .{ .column = &.{} };
    chain[1] = arrangeRuntime(.{ .scroll_id = 1 }, &chain[0]);
    try expectTree(error.InvalidScrollId, &chain[100]);
    chain[1] = arrangeRuntime(.{ .slides = .{ .clock = .{ .count = 2, .interval_ms = 1000, .fade_ms = 100 } } }, &chain[0]);
    try expectTree(null, &chain[100]);
    chain[100] = arrangeRuntime(.{}, &chain[99]);
    try expectTree(error.MisplacedSlides, &chain[100]);
}

test "cyclic trees are rejected instead of looping" {
    var loop: [5]Node = undefined;
    // The last wrapper of each chain returns to every possible earlier one.
    for (1..loop.len + 1) |len| for (0..len) |back| {
        for (loop[0..len], 0..) |*node, i| {
            const child = &loop[if (i + 1 == len) back else i + 1];
            node.* = if (i % 2 == 0) styledRuntime(.{}, child) else arrangeRuntime(.{}, child);
        }
        try expectTree(error.CyclicTree, &loop[0]);
        const column: Node = .{ .column = loop[0..1] };
        try expectTree(error.CyclicTree, &column);
    };
    // A group that contains itself, directly or through a wrapper.
    loop[0] = .{ .column = loop[0..1] };
    try expectTree(error.TooDeep, &loop[0]);
    loop[0] = .{ .column = loop[1..2] };
    loop[1] = styledRuntime(.{}, &loop[0]);
    try expectTree(error.TooDeep, &loop[0]);
}

test "bounded group retains edit, rejects empty ranges and clears hidden focus" {
    const t = std.testing;
    const app: App = .{ .name = "Edit", .pages = &.{.{ .title = "Main", .path = "/", .children = &.{
        arrange(.{ .visible_from = 420, .visible_below = 860 }, .{ .column = &.{.{ .form = .{ .action = "/", .children = &.{
            .{ .input = .{ .id = 9, .name = "title", .label = "Title" } },
        } } }} }),
    } }} };
    try validate(app);
    var state: State = .{};
    state.setViewportWidth(app, 420);
    try state.edit(app, 9, "Draft");
    state.focus = 9;
    state.setViewportWidth(app, 860);
    try t.expectEqual(0, state.focus);
    try t.expectError(error.UnknownControl, state.edit(app, 9, "Hidden"));
    state.setViewportWidth(app, 859.9);
    try t.expectEqualStrings("Draft", state.currentValue(app, 9));
    try t.expectError(error.InvalidVisibility, (Layout{ .visible_from = 420, .visible_below = 420 }).check(.{ .row = &.{} }));
}

test "slideshows validate per rendered document and keep ordinary apps unchanged" {
    const t = std.testing;
    @setEvalBranchQuota(10000);
    const labels = comptime [_]Node{ .{ .caption = "One" }, .{ .caption = "Two" } };
    const layers = comptime [_]Node{ .{ .image = .{ .src = "/a.png", .alt = "A" } }, .{ .image = .{ .src = "/b.png", .alt = "B" } } };
    const images = comptime arrange(.{ .slides = .images }, .{ .column = &layers });
    const captions = comptime arrange(.{ .slides = .captions }, .{ .column = &labels });
    const dots = comptime arrange(.{ .slides = .{ .dots = .{} } }, .{ .row = &labels });
    const first = comptime arrange(.{ .slides = .{ .dots = .{ .initial = 0 } } }, .{ .row = &labels });
    const clock: Layout = .{ .slides = .{ .clock = .{ .count = 2 } } };
    // Two responsive presentations share one clock; only one selects a slide.
    const show = comptime arrange(clock, .{ .column = &.{
        arrange(.{ .collapse_below = 600 }, .{ .row = &.{ images, .{ .column = &.{ captions, first } } } }),
        .{ .card = &.{ images, captions, dots } },
    } });
    const fragment = comptime Node{ .fragment = .{ .id = "burin-frame-0", .children = &.{} } };
    var one: [1]Page = undefined;
    const page = struct {
        fn app(pages: *[1]Page, children: []const Node, panel: []const Node) App {
            pages[0] = .{ .path = "/", .title = "S", .children = children };
            return .{ .name = "S", .pages = pages, .panel = panel };
        }
    }.app;
    try validate(page(&one, &.{show}, &.{}));
    try validate(page(&one, &.{.{ .disclosure = .{ .summary = "More", .children = &.{show} } }}, &.{.{ .text = "Panel" }}));
    try validate(.{ .name = "S", .pages = &.{
        .{ .path = "/", .title = "A", .children = &.{show} },
        .{ .path = "/b", .title = "B", .children = &.{show} },
    } });
    // Slides reserve no fragment IDs, with or without a clock.
    try validate(page(&one, &.{fragment}, &.{fragment}));
    try validate(page(&one, &.{ fragment, show }, &.{fragment}));
    try validate(page(&one, &.{fragment}, &.{show}));
    try validate(page(&one, &.{arrange(.{ .slides = .{ .clock = .{ .count = 2, .interval_ms = std.math.maxInt(u32) / 2 } } }, .{ .row = &.{} })}, &.{}));

    const misplaced = [_][]const Node{
        &.{captions},
        &.{arrange(clock, .{ .row = &.{arrange(clock, .{ .row = &.{} })} })},
        &.{arrange(clock, .{ .row = &.{arrange(.{ .slides = .captions }, .{ .column = &.{ captions, .{ .caption = "Two" } } })} })},
        &.{arrange(clock, .{ .row = &.{arrange(.{ .collapse_below = 600 }, captions)} })},
        &.{arrange(clock, .{ .row = &.{.{ .form = .{ .action = "/", .children = &.{dots} } }} })},
    };
    for (misplaced) |children| try t.expectError(error.MisplacedSlides, validate(page(&one, children, &.{})));
    const invalid = [_]Node{
        arrange(clock, .{ .row = &.{arrange(.{ .slides = .captions }, .{ .column = labels[0..1] })} }),
        arrange(.{ .slides = .{ .clock = .{ .count = 3 } } }, .{ .row = &.{dots} }),
        arrange(.{ .slides = .{ .clock = .{ .count = 32, .interval_ms = std.math.maxInt(u32) / 16, .fade_ms = 0 } } }, .{ .row = &.{} }),
        arrange(.{ .slides = .{ .clock = .{ .count = 2, .fade_ms = 6000 } } }, .{ .row = &.{} }),
        arrange(clock, .{ .row = &.{arrange(.{ .slides = .{ .dots = .{} } }, .{ .row = &.{ styled(.{}, .{ .caption = "One" }), .{ .caption = "Two" } } })} }),
    };
    for (invalid) |node| try t.expectError(error.InvalidSlides, validate(page(&one, &.{node}, &.{})));
    try t.expectError(error.EmptyName, validate(page(&one, &.{arrange(clock, .{ .row = &.{arrange(.{ .slides = .{ .dots = .{} } }, .{ .row = &.{ .{ .caption = " " }, .{ .caption = "Two" } } })} })}, &.{})));
    try t.expectError(error.CompetingSlideClocks, validate(page(&one, &.{ show, show }, &.{})));
    try t.expectError(error.CompetingSlideClocks, validate(page(&one, &.{show}, &.{show})));
    try t.expectError(error.DuplicateInitialSlide, validate(page(&one, &.{arrange(clock, .{ .row = &.{ first, first } })}, &.{})));
    // A clock on one page competes with a panel clock on every route.
    try t.expectError(error.CompetingSlideClocks, validate(.{ .name = "S", .pages = &.{
        .{ .path = "/", .title = "A", .children = &.{} },
        .{ .path = "/b", .title = "B", .children = &.{show} },
    }, .panel = &.{arrange(clock, .{ .row = &.{} })} }));
}

test "seeded slideshow timing and lengths match their arithmetic contract" {
    var prng = std.Random.DefaultPrng.init(0x51_1de5);
    const random = prng.random();
    var labels: [40]Node = undefined;
    for (&labels) |*label| label.* = .{ .caption = "Slide" };
    for (0..2000) |_| {
        const count = random.uintAtMost(u8, 40);
        const interval = switch (random.uintLessThan(u8, 3)) {
            0 => random.int(u32),
            1 => random.uintAtMost(u32, 20000),
            else => std.math.maxInt(u32) / @max(1, @as(u32, count)) +| random.uintAtMost(u32, 1),
        };
        const fade = random.int(u16);
        const length = if (random.boolean()) @min(count, 40) else random.uintAtMost(u8, 40);
        const initial: ?u8 = if (random.boolean()) random.uintAtMost(u8, 41) else null;
        const group = Node{ .row = labels[0..length] };
        const dots = arrangeRuntime(.{ .slides = .{ .dots = .{ .initial = initial } } }, &group);
        const body = Node{ .column = (&dots)[0..1] };
        const show = arrangeRuntime(.{ .slides = .{ .clock = .{ .count = count, .interval_ms = interval, .fade_ms = fade } } }, &body);
        const app: App = .{ .name = "S", .pages = &.{.{ .path = "/", .title = "S", .children = (&show)[0..1] }} };
        const cycle = @as(u64, count) * interval;
        const ok = count >= 2 and count <= 32 and fade < interval and cycle <= std.math.maxInt(u32) and
            length == count and (initial orelse 0) < length;
        const first = validate(app);
        // Validation is pure, so a replay reports the same outcome.
        try std.testing.expectEqual(first, validate(app));
        if (first) |_| try std.testing.expect(ok) else |err| {
            try std.testing.expect(!ok);
            try std.testing.expectEqual(error.InvalidSlides, err);
        }
    }
}

test "viewport ranges never hide validation or passwords inside a submittable form" {
    const t = std.testing;
    const wide: Layout = .{ .visible_from = 600 };
    const Case = struct { children: []const Node, err: ?anyerror = null };
    const required: Node = .{ .input = .{ .id = 1, .name = "q", .label = "Query", .required = true } };
    const cases = [_]Case{
        .{ .children = &.{arrange(wide, .{ .row = &.{.{ .form = .{ .action = "/", .children = &.{required} } }} })} },
        .{ .children = &.{.{ .form = .{ .action = "/", .children = &.{arrange(wide, .{ .row = &.{required} })} } }}, .err = error.ConditionalValidation },
        .{ .children = &.{.{ .form = .{ .action = "/", .children = &.{arrange(.{ .visible_below = 900 }, .{ .column = &.{
            .{ .fragment = .{ .id = "f", .children = &.{.{ .disclosure = .{ .summary = "More", .children = &.{
                .{ .input = .{ .id = 1, .name = "mail", .label = "Mail", .kind = .email } },
            } } }} } },
        } })} } }}, .err = error.ConditionalValidation },
        .{ .children = &.{.{ .form = .{ .action = "/", .children = &.{arrange(wide, .{ .row = &.{
            .{ .input = .{ .id = 1, .name = "secret", .label = "Secret", .kind = .password } },
        } })} } }}, .err = error.ConditionalPassword },
        .{ .children = &.{.{ .form = .{ .action = "/", .children = &.{arrange(wide, .{ .row = &.{
            .{ .textarea = .{ .id = 1, .name = "t", .label = "T", .required = true } },
        } })} } }}, .err = error.ConditionalValidation },
        .{ .children = &.{.{ .form = .{ .action = "/", .children = &.{arrange(wide, .{ .row = &.{
            .{ .select = .{ .id = 1, .name = "s", .label = "S", .required = true, .options = &.{.{ .value = "a", .label = "A" }} } },
        } })} } }}, .err = error.ConditionalValidation },
        .{ .children = &.{.{ .form = .{ .action = "/", .children = &.{arrange(wide, .{ .row = &.{
            .{ .checkbox = .{ .id = 1, .name = "c", .label = "C", .required = true } },
        } })} } }}, .err = error.ConditionalValidation },
        // Equal and enclosing ranges inside a conditional form change nothing.
        .{ .children = &.{arrange(.{ .visible_from = 600, .visible_below = 900 }, .{ .column = &.{.{ .form = .{ .action = "/", .children = &.{
            arrange(.{ .visible_from = 600, .visible_below = 900 }, .{ .row = &.{arrange(.{ .visible_from = 400 }, .{ .row = &.{required} })} }),
        } } }} })} },
        // Only the outermost layout of a wrapper chain applies.
        .{ .children = &.{.{ .form = .{ .action = "/", .children = &.{
            styled(.{}, arrange(.{}, styled(.{}, arrange(wide, .{ .row = &.{required} })))),
        } } }} },
        .{ .children = &.{.{ .form = .{ .action = "/", .children = &.{
            styled(.{}, arrange(wide, styled(.{}, arrange(.{}, .{ .row = &.{required} })))),
        } } }}, .err = error.ConditionalValidation },
        // Optional ordinary edits, checkboxes and submits may be conditional.
        .{ .children = &.{.{ .form = .{ .action = "/", .children = &.{arrange(wide, .{ .row = &.{
            .{ .input = .{ .id = 1, .name = "q", .label = "Q", .kind = .search } },
            .{ .textarea = .{ .id = 2, .name = "t", .label = "T" } },
            .{ .checkbox = .{ .id = 3, .name = "c", .label = "C", .checked = true } },
            .{ .select = .{ .id = 4, .name = "s", .label = "S", .options = &.{.{ .value = "a", .label = "A" }} } },
            .{ .hidden = .{ .name = "h", .value = "<&\"" } },
            .{ .submit = .{ .id = 5, .label = "Go", .name = "go", .value = "1" } },
        } })} } }} },
        // Unrelated layout outside forms is unaffected.
        .{ .children = &.{ arrange(wide, .{ .row = &.{.{ .text = "Wide" }} }), .{ .form = .{ .action = "/", .children = &.{required} } } } },
    };
    for (cases) |case| {
        const app: App = .{ .name = "Forms", .pages = &.{.{ .path = "/", .title = "Home", .children = case.children }} };
        if (case.err) |err| try t.expectError(err, validate(app)) else try validate(app);
    }
}

test "submit membership follows the active form even for dormant editors" {
    const t = std.testing;
    const page = [_]Node{
        .{ .form = .{ .action = "/save", .children = &.{
            arrange(.{ .visible_from = 600 }, .{ .column = &.{
                .{ .input = .{ .id = 1, .name = "title", .label = "Title" } },
                .{ .submit = .{ .id = 2, .name = "save", .value = "wide", .label = "Save" } },
            } }),
            .{ .disclosure = .{ .summary = "Actions", .children = &.{
                .{ .submit = .{ .id = 3, .name = "save", .value = "all", .label = "Save all" } },
            } } },
            .{ .checkbox = .{ .id = 4, .name = "notify", .label = "Notify" } },
            .{ .palette_button = .{ .id = 5, .label = "Commands" } },
        } } },
    };
    const cmds = [_]Command{.{ .id = 1, .title = "Save", .action = .{ .activate = 7 } }};
    const app: App = .{ .name = "Forms", .commands = &cmds, .pages = &.{
        .{ .path = "/", .title = "Home", .children = &page },
        .{ .path = "/other", .title = "Other", .children = &.{} },
    }, .panel = &.{.{ .form = .{ .action = "/save", .children = &.{
        .{ .textarea = .{ .id = 6, .name = "body", .label = "Body" } },
        .{ .submit = .{ .id = 7, .name = "save", .value = "panel", .label = "Save" } },
    } } }} };
    try validate(app);
    var state: State = .{ .viewport_width = 400 };
    try t.expect(!state.hasControl(app, 1));
    // Hosts can expand a disclosure without changing its initial open flag.
    try t.expect(state.submitsEditor(app, 3, 1));
    try t.expect(!state.submitsEditor(app, 2, 1));
    try t.expect(!state.submitsEditor(app, 3, 6));
    try t.expect(!state.submitsEditor(app, 7, 1));
    try t.expect(!state.submitsEditor(app, 3, 4));
    for ([_]u32{ 4, 5, 99 }) |id| try t.expect(!state.submitsEditor(app, id, 1));
    try t.expect(!state.submitsEditor(app, 3, 99));
    state.viewport_width = 800;
    try t.expect(state.submitsEditor(app, 2, 1));
    state.page = 1;
    try t.expect(!state.submitsEditor(app, 3, 1));
    try t.expect(state.submitsEditor(app, 7, 6));
}

test "apps own every visible control and the app root has no implicit chrome" {
    const t = std.testing;
    const app: App = .{ .name = "Bare", .pages = &.{.{ .path = "/", .title = "One", .children = &.{.{ .text = "Hello" }} }} };
    try validate(app);
    try t.expect(!app.show_name);
    const root = resolve(app, .app, .{});
    try t.expectEqual((Tokens{}).paper, root.background);
    try t.expectEqual(@as(u16, 0), root.padding);
    try t.expectEqual(@as(u16, 0), root.gap);
    const text = resolve(app, .text, .{});
    try t.expectEqual(text.font_size, root.font_size);
    try t.expectEqual(text.weight, root.weight);
    var empty = app;
    empty.name = " ";
    try t.expectError(error.EmptyName, validate(empty));
}

test "palette buttons are ordinary submit-styled controls that open commands" {
    const t = std.testing;
    const cmds = [_]Command{.{ .id = 1, .title = "Save", .action = .{ .activate = 3 } }};
    const page_one = [_]Node{
        styled(.{ .radius = 2 }, .{ .palette_button = .{ .id = 4, .label = "Commands" } }),
        .{ .heading = "One" },
        .{ .form = .{ .action = "/save", .children = &.{
            .{ .palette_button = .{ .id = 6, .label = "More" } },
            .{ .submit = .{ .id = 3, .label = "Save", .name = "", .value = "", .include_value = false } },
        } } },
    };
    const page_two = [_]Node{.{ .palette_button = .{ .id = 5, .label = "Commands" } }};
    const pages = [_]Page{ .{ .path = "/", .title = "One", .children = &page_one }, .{ .path = "/two.html", .title = "Two", .children = &page_two } };
    var app: App = .{ .name = "Cmd", .commands = &cmds, .pages = &pages };
    try validate(app);
    try t.expectEqual(Role.submit, nodeRole(.{ .palette_button = .{ .id = 4, .label = "Commands" } }));
    var state: State = .{};
    try t.expect(state.isPaletteButton(app, 4) and state.isPaletteButton(app, 6));
    try t.expect(!state.isPaletteButton(app, 5) and !state.isPaletteButton(app, 3) and !state.isPaletteButton(app, 0));
    // Never a submit or command target, so activation cannot recurse.
    try t.expectError(error.UnknownControl, state.activate(app, 6));
    try t.expect(State.activationVisibility(app, 0, 4) == null);
    try t.expect((try state.activate(app, 3)) == .submit);
    state.page = 1;
    try t.expect(state.isPaletteButton(app, 5) and !state.isPaletteButton(app, 4));

    app.commands = &.{};
    try t.expectError(error.MissingCommands, validate(app));
    app.commands = &.{.{ .id = 1, .title = "Open", .action = .{ .activate = 4 } }};
    try t.expectError(error.UnknownControl, validate(app));
    app.commands = &cmds;
    const bad = [_][]const Node{
        &.{.{ .palette_button = .{ .id = 0, .label = "Commands" } }},
        &.{.{ .palette_button = .{ .id = 4, .label = " " } }},
        &.{ .{ .palette_button = .{ .id = 4, .label = "A" } }, .{ .palette_button = .{ .id = 4, .label = "B" } } },
        &.{ .{ .palette_button = .{ .id = 4, .label = "A" } }, .{ .link = .{ .id = 4, .label = "B", .path = "/" } } },
    };
    for (bad, [_]anyerror{ error.InvalidId, error.EmptyName, error.InvalidId, error.InvalidId }) |nodes, expected| {
        const note = [_]Command{.{ .id = 1, .title = "Note", .action = .{ .toast = .{ .title = "Hi" } } }};
        try t.expectError(expected, validate(.{ .name = "Cmd", .commands = &note, .pages = &.{.{ .path = "/", .title = "One", .children = &.{} }}, .panel = nodes }));
        try t.expectError(expected, validate(.{ .name = "Cmd", .commands = &note, .pages = &.{.{ .path = "/", .title = "One", .children = nodes }} }));
    }
}

test "identified disclosures own their open state and gate their controls" {
    const t = std.testing;
    const inner: Node = .{ .disclosure = .{ .id = 12, .summary = "Inner", .open = true, .children = &.{
        .{ .checkbox = .{ .id = 13, .name = "c", .label = "C" } },
    } } };
    const page = [_]Node{
        .{ .form = .{ .action = "/save", .children = &.{
            .{ .disclosure = .{ .id = 10, .summary = "Advanced", .children = &.{
                .{ .input = .{ .id = 11, .name = "note", .label = "Note" } },
                inner,
            } } },
            .{ .disclosure = .{ .summary = "Legacy", .children = &.{.{ .submit = .{ .id = 14, .label = "Old", .name = "a", .value = "old" } }} } },
            arrange(.{ .visible_from = 600 }, .{ .column = &.{.{ .disclosure = .{ .id = 16, .summary = "Wide", .children = &.{} } }} }),
            .{ .submit = .{ .id = 15, .label = "Save", .name = "a", .value = "save" } },
        } } },
    };
    const app: App = .{ .name = "Disclose", .pages = &.{.{ .path = "/", .title = "Home", .children = &page }} };
    try validate(app);
    var state: State = .{};
    try t.expectEqual(false, state.disclosureOpen(app, 10).?);
    // Closed children are absent, so stale activations and edits fail.
    for ([_]u32{ 11, 12, 13 }) |id| try t.expect(!state.hasControl(app, id));
    try t.expectError(error.UnknownControl, state.activate(app, 13));
    try t.expectError(error.UnknownControl, state.edit(app, 11, "x"));
    try t.expectError(error.NotEditable, state.edit(app, 10, "open"));
    try t.expectEqual(false, state.disclosedVisibility(app, 11).?);
    // Anonymous disclosures keep their legacy, ungated controls.
    try t.expect(state.hasControl(app, 14) and state.disclosedVisibility(app, 14) == null);
    try t.expectEqual(true, State.activationVisibility(app, 0, 10).?);
    try t.expectEqual(false, State.activationVisibility(app, 0, 13).?);
    // The submit still includes editors a closed disclosure hides.
    try t.expect(state.submitsEditor(app, 15, 11));

    try t.expect(try state.activate(app, 10) == .none);
    try t.expectEqual(10, state.focus);
    for ([_]u32{ 11, 12, 13 }) |id| try t.expect(state.hasControl(app, id));
    try t.expectEqual(true, state.disclosedVisibility(app, 13).?);
    try state.edit(app, 11, "draft");
    _ = try state.activate(app, 12);
    try t.expect(!state.hasControl(app, 13) and state.hasControl(app, 11));
    // Closing twice and reopening restores each level and keeps the edit.
    _ = try state.activate(app, 10);
    try t.expect(!state.hasControl(app, 11) and !state.hasControl(app, 12));
    try t.expectEqualStrings("draft", state.value(11));
    _ = try state.activate(app, 10);
    try t.expectEqualStrings("draft", state.currentValue(app, 11));
    try t.expect(!state.hasControl(app, 13));
    _ = try state.activate(app, 12);
    try t.expect(state.hasControl(app, 13));

    // Viewport ranges apply to the summary like any control.
    state.setViewportWidth(app, 400);
    try t.expectError(error.UnknownControl, state.activate(app, 16));
    state.setViewportWidth(app, 800);
    _ = try state.activate(app, 16);
    try t.expect(state.isOpen(.{ .id = 16, .summary = "Wide", .children = &.{} }));

    // IDs are shared with every control and the open state is bounded.
    const duplicate: App = .{ .name = "Disclose", .pages = &.{.{ .path = "/", .title = "Home", .children = &.{
        .{ .link = .{ .id = 3, .label = "Home", .path = "/" } },
        .{ .disclosure = .{ .id = 3, .summary = "More", .children = &.{} } },
    } }} };
    try t.expectError(error.InvalidId, validate(duplicate));
    const blank: App = .{ .name = "Disclose", .pages = &.{.{ .path = "/", .title = "Home", .children = &.{
        .{ .disclosure = .{ .id = 3, .summary = " ", .children = &.{} } },
    } }} };
    try t.expectError(error.EmptyName, validate(blank));
    var nodes: [max_fields]Node = undefined;
    for (&nodes, 1..) |*n, i| n.* = .{ .checkbox = .{ .id = @intCast(i), .name = "c", .label = "C" } };
    const full: App = .{ .name = "Disclose", .pages = &.{.{ .path = "/", .title = "Home", .children = &.{
        .{ .form = .{ .action = "/", .children = &nodes } },
        .{ .disclosure = .{ .id = 999, .summary = "More", .children = &.{} } },
    } }} };
    try t.expectError(error.TooManyFields, validate(full));
}

fn surfacePage(comptime children: []const Node) App {
    return .{ .name = "Station", .pages = &.{.{ .path = "/", .title = "Station", .children = children }} };
}

test "embeds and actions validate their paths, labels, IDs and placement" {
    const t = std.testing;
    const embed: Node = .{ .embed = .{ .id = 1, .src = "/signal/index.html", .title = "Signal" } };
    const lock: Node = .{ .action = .{ .id = 2, .label = "Lock", .does = .{ .pointer_lock = .{ .embed = 1 } } } };
    try validate(surfacePage(&.{ .{ .row = &.{styled(.{ .gap = 1 }, lock)} }, styled(.{ .min_height = 400 }, embed) }));
    inline for (.{ "", "signal", "//host/x", "https://example.org/", "/a?b=1", "/../a" }) |src|
        try t.expectError(error.InvalidPath, validate(surfacePage(&.{.{ .embed = .{ .id = 1, .src = src, .title = "Signal" } }})));
    try t.expectError(error.EmptyName, validate(surfacePage(&.{.{ .embed = .{ .id = 1, .src = "/a", .title = " " } }})));
    try t.expectError(error.EmptyName, validate(surfacePage(&.{ embed, .{ .action = .{ .id = 2, .label = "Full", .does = .{ .fullscreen = .{ .embed = 1, .hint = "" } } } } })));
    try t.expectError(error.InvalidId, validate(surfacePage(&.{ embed, embed })));
    try t.expectError(error.InvalidId, validate(surfacePage(&.{ embed, lock, lock })));
    try t.expectError(error.UnknownEmbed, validate(surfacePage(&.{lock})));
    try t.expectError(error.UnknownEmbed, validate(surfacePage(&.{ lock, .{ .link = .{ .id = 1, .label = "Home", .path = "/" } } })));
    try t.expectError(error.SurfaceInFragment, validate(surfacePage(&.{.{ .fragment = .{ .id = "live", .children = &.{.{ .column = &.{embed} }} } }})));
    try t.expectError(error.SurfaceInFragment, validate(surfacePage(&.{ embed, .{ .fragment = .{ .id = "live", .children = &.{lock} } } })));

    // The panel shares every document. Another page shares none.
    var app = surfacePage(&.{lock});
    app.panel = &.{embed};
    try validate(app);
    try t.expectError(error.UnknownEmbed, validate(.{ .name = "Station", .pages = &.{
        .{ .path = "/", .title = "Bar", .children = &.{lock} },
        .{ .path = "/room", .title = "Room", .children = &.{embed} },
    } }));
    // A command cannot press something that only some hosts show.
    app.commands = &.{.{ .id = 1, .title = "Lock", .action = .{ .activate = 2 } }};
    if (validate(app)) |_| return error.TestExpectedError else |_| {}
}

test "an embed opens as a link and an action does nothing outside a browser" {
    const t = std.testing;
    const app = surfacePage(&.{
        .{ .embed = .{ .id = 1, .src = "/signal", .title = "Signal" } },
        .{ .action = .{ .id = 2, .label = "Lock", .does = .{ .pointer_lock = .{ .embed = 1 } } } },
    });
    var state: State = .{};
    try t.expectEqualStrings("/signal", (try state.activate(app, 1)).external);
    try t.expect(!state.hasControl(app, 2));
    try t.expectError(error.UnknownControl, state.activate(app, 2));
}

test "link queries are encoded, bounded and reach activation" {
    const t = std.testing;
    const app = surfacePage(&.{
        .{ .link = .{ .id = 1, .label = "Page", .path = "/", .query = "page=2&sort=a+b%2Fc" } },
        .{ .link = .{ .id = 2, .label = "Sign in", .path = "/sign-in", .query = "return_to=/?x=1", .external = true } },
        .{ .link = .{ .id = 3, .label = "Home", .path = "/" } },
    });
    try validate(app);
    var state: State = .{};
    try t.expectEqualStrings("/?page=2&sort=a+b%2Fc", (try state.activate(app, 1)).navigate);
    try t.expectEqualStrings("/sign-in?return_to=/?x=1", (try state.activate(app, 2)).external);
    try t.expectEqualStrings("/", (try state.activate(app, 3)).navigate);
    inline for (.{ "a b", "a=\"", "<b>", "a#b", "%", "%2", "%zz", "a\nb", "caf\xc3\xa9", "a\\b", "a|b" }) |query|
        try t.expectError(error.InvalidQuery, validate(surfacePage(&.{.{ .link = .{ .id = 1, .label = "Page", .path = "/", .query = query } }})));
    try t.expectError(error.InvalidQuery, validate(surfacePage(&.{.{ .link = .{ .id = 1, .label = "Out", .path = "https://example.org/", .query = "a=1", .external = true } }})));
    const long: [max_target_bytes - 1]u8 = @splat('x');
    try validate(surfacePage(&.{.{ .link = .{ .id = 1, .label = "Page", .path = "/", .query = long[1..] } }}));
    try t.expectError(error.QueryTooLong, validate(surfacePage(&.{.{ .link = .{ .id = 1, .label = "Page", .path = "/", .query = &long } }})));
}

test "audio and audio_deck nodes validate asset paths, groups, hotkeys, and loudness bounds" {
    const t = std.testing;
    const ok: App = .{
        .name = "Audio",
        .pages = &.{.{
            .path = "/",
            .title = "Listen",
            .children = &.{
                .{ .audio_deck = .{ .group = "compare", .label = "Track compare", .target_lufs_tenth = -140 } },
                .{ .audio = .{ .src = "/api/v1/assets/take%201.wav", .label = "Take A", .group = "compare", .hotkey = 'A', .lufs_tenth = -142, .peak_dbfs_tenth = -12, .target_lufs_tenth = -140, .caption = "Warm room" } },
                .{ .audio = .{ .src = "https://media.example.org/take-b.mp3", .label = "Take B", .group = "compare", .hotkey = 'B', .lufs_tenth = -160, .peak_dbfs_tenth = 0 } },
            },
        }},
    };
    try validate(ok);
    try t.expectEqual(Role.text, nodeRole(.{ .audio = .{ .src = "/a.wav", .label = "A" } }));
    try t.expectEqual(Role.card, nodeRole(.{ .audio_deck = .{ .group = "compare" } }));

    for ([_]Text{ "", "/a/", "//evil.example/a.wav", "javascript:alert(1)", "/../a.wav", "/a/%2e%2e/b.wav", "/a/%2fb.wav", "/a/%5cb.wav", "/a/%00.wav", "https://", "https://bad host/a.wav" }) |bad_src| {
        const bad: App = .{ .name = "Audio", .pages = &.{.{ .path = "/", .title = "Listen", .children = &.{
            .{ .audio = .{ .src = bad_src, .label = "A" } },
        } }} };
        try t.expectError(error.InvalidPath, validate(bad));
    }
    for ([_]u8{ '!', '0', '1', '9', 'L', 'l', 'R', 'r' }) |bad_hk| {
        const bad_hotkey: App = .{ .name = "Audio", .pages = &.{.{ .path = "/", .title = "Listen", .children = &.{
            .{ .audio = .{ .src = "/a.wav", .label = "A", .hotkey = bad_hk } },
        } }} };
        try t.expectError(error.InvalidAudioMetadata, validate(bad_hotkey));
    }
    const bad_lufs: App = .{ .name = "Audio", .pages = &.{.{ .path = "/", .title = "Listen", .children = &.{
        .{ .audio = .{ .src = "/a.wav", .label = "A", .lufs_tenth = 10 } },
    } }} };
    try t.expectError(error.InvalidAudioMetadata, validate(bad_lufs));
    const bad_peak: App = .{ .name = "Audio", .pages = &.{.{ .path = "/", .title = "Listen", .children = &.{
        .{ .audio = .{ .src = "/a.wav", .label = "A", .peak_dbfs_tenth = 121 } },
    } }} };
    try t.expectError(error.InvalidAudioMetadata, validate(bad_peak));
    const bad_deck: App = .{ .name = "Audio", .pages = &.{.{ .path = "/", .title = "Listen", .children = &.{
        .{ .audio_deck = .{ .group = "" } },
    } }} };
    try t.expectError(error.EmptyName, validate(bad_deck));
    const bad_deck_lufs: App = .{ .name = "Audio", .pages = &.{.{ .path = "/", .title = "Listen", .children = &.{
        .{ .audio_deck = .{ .group = "compare", .target_lufs_tenth = -1201 } },
    } }} };
    try t.expectError(error.InvalidAudioMetadata, validate(bad_deck_lufs));

    // Duplicate AudioDeck for the same group on one page or across page + panel is rejected.
    const dup_deck_page: App = .{ .name = "Audio", .pages = &.{.{ .path = "/", .title = "Listen", .children = &.{
        .{ .audio_deck = .{ .group = "compare" } },
        .{ .audio_deck = .{ .group = "compare" } },
    } }} };
    try t.expectError(error.InvalidAudioMetadata, validate(dup_deck_page));

    const dup_deck_panel: App = .{
        .name = "Audio",
        .pages = &.{.{ .path = "/", .title = "Listen", .children = &.{
            .{ .audio_deck = .{ .group = "compare" } },
        } }},
        .panel = &.{
            .{ .audio_deck = .{ .group = "compare" } },
        },
    };
    try t.expectError(error.InvalidAudioMetadata, validate(dup_deck_panel));

    // Case-insensitively duplicate Audio hotkey within the same group is rejected.
    const dup_hk: App = .{ .name = "Audio", .pages = &.{.{ .path = "/", .title = "Listen", .children = &.{
        .{ .audio_deck = .{ .group = "compare" } },
        .{ .audio = .{ .src = "/a.wav", .label = "A", .group = "compare", .hotkey = 'A' } },
        .{ .audio = .{ .src = "/b.wav", .label = "B", .group = "compare", .hotkey = 'a' } },
    } }} };
    try t.expectError(error.InvalidAudioMetadata, validate(dup_hk));

    // Same group name and hotkey on separate pages is valid.
    const multi_page: App = .{ .name = "Audio", .pages = &.{
        .{ .path = "/", .title = "One", .children = &.{
            .{ .audio_deck = .{ .group = "compare" } },
            .{ .audio = .{ .src = "/a.wav", .label = "A", .group = "compare", .hotkey = 'A' } },
        } },
        .{ .path = "/two", .title = "Two", .children = &.{
            .{ .audio_deck = .{ .group = "compare" } },
            .{ .audio = .{ .src = "/b.wav", .label = "B", .group = "compare", .hotkey = 'A' } },
        } },
    } };
    try validate(multi_page);
}

test "images link, videos and code validate their addresses, names and sizes" {
    const t = std.testing;
    const image: Image = .{ .src = "/a.png", .alt = "Chart", .lazy = true, .href = "/full/a%20b.png" };
    const video: Video = .{ .src = "https://media.example.org/a.mp4?v=1", .label = "Tour", .poster = "/a.png", .width = 640, .height = 360 };
    const Fixture = struct {
        fn check(node: Node) !void {
            return validate(.{ .name = "Media", .pages = &.{.{ .path = "/", .title = "Media", .children = &.{node} }} });
        }
    };
    try Fixture.check(.{ .image = image });
    try Fixture.check(.{ .figure = .{ .image = image, .caption = "Chart" } });
    try Fixture.check(.{ .video = video });
    try Fixture.check(.{ .code = .{ .text = "" } });
    try t.expectEqual(Role.text, nodeRole(.{ .video = video }));
    try t.expectEqual(Role.text, nodeRole(.{ .code = .{ .text = "" } }));
    for ([_]Text{ "", "/full/", "//host/a.png", "javascript:alert(1)", "http://host/a.png", "data:image/png,x", "/../a.png", "/a.png\"", "/%2e%2e/a.png", "https://", "https://bad host/a.png" }) |bad| {
        var link = image;
        link.href = bad;
        try t.expectError(error.InvalidPath, Fixture.check(.{ .image = link }));
        try t.expectError(error.InvalidPath, Fixture.check(.{ .figure = .{ .image = link } }));
        var movie = video;
        movie.src = bad;
        try t.expectError(error.InvalidPath, Fixture.check(.{ .video = movie }));
        if (bad.len == 0) continue; // Without a poster there is nothing to check.
        movie = video;
        movie.poster = bad;
        try t.expectError(error.InvalidPath, Fixture.check(.{ .video = movie }));
        try t.expectError(error.InvalidPath, sharedAsset(bad));
    }
    try sharedAsset("/icon.svg");
    try sharedAsset("https://cdn.example.org/icon.svg?v=2");
    try t.expectError(error.InvalidPath, sharedAsset("icon.svg"));
    try t.expectError(error.EmptyName, Fixture.check(.{ .image = .{ .src = "/a.png", .alt = " ", .href = "/a.png" } }));
    try t.expectError(error.EmptyName, Fixture.check(.{ .video = .{ .src = "/a.mp4", .label = "" } }));
    try t.expectError(error.InvalidVideoSize, Fixture.check(.{ .video = .{ .src = "/a.mp4", .label = "A", .width = 0 } }));
    try t.expectError(error.InvalidText, Fixture.check(.{ .code = .{ .text = "\xff" } }));
    try t.expectError(error.InvalidText, Fixture.check(.{ .code = .{ .text = "a", .label = "\x00" } }));
}

test "an https:// address of media or metadata needs a well-formed host and a file" {
    const t = std.testing;
    const Fixture = struct {
        fn check(node: Node) !void {
            return validate(.{ .name = "Media", .pages = &.{.{ .path = "/", .title = "Media", .children = &.{node} }} });
        }
        fn all(address: Text) ![5]?anyerror {
            var out: [5]?anyerror = @splat(null);
            for ([_]Node{
                .{ .image = .{ .src = "/a.png", .alt = "A", .href = address } },
                .{ .video = .{ .src = address, .label = "A" } },
                .{ .video = .{ .src = "/a.mp4", .label = "A", .poster = address } },
                .{ .audio = .{ .src = address, .label = "A" } },
            }, out[0..4]) |node, *result| check(node) catch |err| {
                result.* = err;
            };
            sharedAsset(address) catch |err| {
                out[4] = err;
            };
            return out;
        }
    };
    const long: [64]u8 = @splat('a');
    const no_host = [_]Text{ "https://", "https:///a.png", "https://?a.png", "https://#a.png", "https://:443/a.png", "https://./a.png" };
    const no_file = [_]Text{ "https://example.org", "https://example.org#a", "https://example.org:443" };
    const bad_host = [_]Text{
        "https://.org/a.png",    "https://a..org/a.png", "https://a.org../a.png",        "https://a b/a.png",
        "https://a%20b/a.png",   "https://@a.org/a.png", "https://me:pw@a.org/a.png",    "https://a.org\\@b.org/a.png",
        "https://[/a.png",       "https://[]/a.png",     "https://[::1/a.png",           "https://[::1]x/a.png",
        "https://[a.org]/a.png", "https://::1/a.png",    "https://[fe80::1%eth0]/a.png", "https://" ++ long ++ ".org/a.png",
    };
    const bad_ip = [_]Text{ "https://[1:2:3:4:5:6:7]/a.png", "https://[1:2:3:4:5:6:7:8:9]/a.png", "https://[1::2::3]/a.png", "https://[:::]/a.png", "https://[1:2:3:4::5:6:7:8]/a.png", "https://[12345::]/a.png", "https://[:1]/a.png" };
    const bad_port = [_]Text{ "https://a.org:/a.png", "https://a.org:x/a.png", "https://a.org:+1/a.png", "https://a.org:65536/a.png", "https://[::1]:/a.png" };
    const bad_path = [_]Text{ "https://a.org/a\\b.png", "https://a.org/a%2.png", "https://a.org/a%zz.png", "https://a.org/a.png%", "https://a.org/\x7f.png" };
    for (no_host ++ no_file ++ bad_host ++ bad_ip ++ bad_port ++ bad_path) |bad| for (try Fixture.all(bad)) |result| {
        errdefer std.debug.print("accepted {s}\n", .{bad});
        try t.expectEqual(@as(?anyerror, error.InvalidPath), result);
    };
    for ([_]Text{
        "https://localhost/a.png", "https://a.org./a.png",                   "https://a-b.my_cdn.org:8443/a.png",                 "https://a.org?id=1",
        "https://127.0.0.1/a.png", "https://[2001:db8::1]/a.png",            "https://[::1]:8443/a.png",                          "https://[1:2:3:4:5:6:7:8]/a.png",
        "https://[fe80::]/a.png",  "https://b\u{fc}cher.example/\u{fc}.png", "https://a.org/a%20b.png?u=https://b.org/x@y:z#t=1", "https://" ++ long[1..] ++ ".org/a.png",
    }) |good| for (try Fixture.all(good)) |result| {
        errdefer std.debug.print("rejected {s}\n", .{good});
        try t.expectEqual(@as(?anyerror, null), result);
    };
}

test "copy and toggle actions need text or a disclosure and no embed" {
    const t = std.testing;
    const copy: Node = .{ .action = .{ .id = 1, .label = "Copy", .active_label = "Copied", .does = .{ .copy = .{ .text = "a" } } } };
    const toggle: Node = .{ .action = .{ .id = 2, .label = "Filters", .does = .{ .toggle = .{ .disclosure = 3 } } } };
    const box: Node = .{ .disclosure = .{ .id = 3, .summary = "Filters", .overlay = true, .children = &.{.{ .text = "All" }} } };
    // A fragment can replace them, unlike an embed.
    try validate(surfacePage(&.{ .{ .fragment = .{ .id = "live", .children = &.{ copy, toggle } } }, .{ .card = &.{box} } }));
    try t.expect(!usesSurface(&.{ copy, toggle, box }) and usesControls(&.{.{ .card = &.{copy} }}) and usesControls(&.{toggle}));
    try t.expect(!usesControls(&.{ box, .{ .action = .{ .id = 4, .label = "Lock", .does = .{ .pointer_lock = .{ .embed = 5 } } } } }));
    try t.expectError(error.EmptyCopyText, validate(surfacePage(&.{.{ .action = .{ .id = 1, .label = "Copy", .does = .{ .copy = .{ .text = "" } } } }})));
    try t.expectError(error.InvalidText, validate(surfacePage(&.{.{ .action = .{ .id = 1, .label = "Copy", .does = .{ .copy = .{ .text = "\xff" } } } }})));
    try t.expectError(error.UnknownDisclosure, validate(surfacePage(&.{toggle})));
    try t.expectError(error.UnknownDisclosure, validate(surfacePage(&.{ toggle, .{ .link = .{ .id = 3, .label = "Home", .path = "/" } } })));
    // Zero is every anonymous disclosure.
    try t.expectError(error.UnknownDisclosure, validate(surfacePage(&.{
        .{ .action = .{ .id = 2, .label = "Filters", .does = .{ .toggle = .{ .disclosure = 0 } } } },
        .{ .disclosure = .{ .summary = "Filters", .children = &.{} } },
    })));
    // The panel shares every document. Another page shares none.
    var app = surfacePage(&.{toggle});
    app.panel = &.{box};
    try validate(app);
    try t.expectError(error.UnknownDisclosure, validate(.{ .name = "Station", .pages = &.{
        .{ .path = "/", .title = "Bar", .children = &.{toggle} },
        .{ .path = "/room", .title = "Room", .children = &.{box} },
    } }));
    // Other hosts omit the button and still have the summary.
    var state: State = .{};
    try t.expectError(error.UnknownControl, state.activate(app, 2));
    _ = try state.activate(app, 3);
    try t.expectEqual(true, state.disclosureOpen(app, 3).?);
}
