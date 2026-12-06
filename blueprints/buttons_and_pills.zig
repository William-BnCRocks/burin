//! Blueprint: Auto-sized pills, icon buttons, and stateful buttons.
//! Copy into your app's `src/ui/` and adapt colors, padding, or radii freely.

const std = @import("std");
const burin = @import("burin");
const icons = @import("icons_studio.zig");

/// Emits an auto-sized pill/tag container measuring `label` under `style` + `(pad_x, pad_y)`.
pub fn autoPill(
    ui: *burin.kit.DrawBuilder,
    x: f32,
    y: f32,
    label: []const u8,
    style: burin.atlas.TextStyle,
    pad_x: f32,
    pad_y: f32,
    fill: burin.theme.Color,
    border: burin.theme.Color,
    node_id: u32,
) ![4]f32 {
    const tw = ui.atlas.measureTextStyled(label, style);
    const w = @ceil(tw + pad_x * 2.0);
    const h = @ceil(@as(f32, @floatFromInt(style.px_height)) + pad_y * 2.0);
    const r = h * 0.5;
    try ui.rectId(x, y, w, h, fill, border, if (border[3] > 0.01) 1.0 else 0.0, r, node_id);
    const tx = x + (w - tw) * 0.5;
    const ty = y + (h - @as(f32, @floatFromInt(style.px_height))) * 0.5;
    try ui.atlas.emitTextStyled(ui.buf, &ui.len, label, tx, ty, style, ui.currentClip());
    return .{ x, y, w, h };
}

/// Emits an auto-sized button with optional leading vector icon, measured text width,
/// pointer cursor registration, and hit-test `node_id`.
pub fn autoButton(
    ui: *burin.kit.DrawBuilder,
    x: f32,
    y: f32,
    label: []const u8,
    icon_opt: ?icons.IconKind,
    style: burin.atlas.TextStyle,
    pad_x: f32,
    pad_y: f32,
    fill: burin.theme.Color,
    border: burin.theme.Color,
    radius: f32,
    node_id: u32,
) ![4]f32 {
    const tw = ui.atlas.measureTextStyled(label, style);
    const icon_s: f32 = @floatFromInt(style.px_height);
    const icon_extra: f32 = if (icon_opt != null) (if (label.len > 0) icon_s + 6.0 else icon_s) else 0.0;
    const w = @ceil(tw + icon_extra + pad_x * 2.0);
    const h = @ceil(@as(f32, @floatFromInt(style.px_height)) + pad_y * 2.0);
    ui.registerCursor(x, y, w, h, .pointer);
    try ui.rectId(x, y, w, h, fill, border, if (border[3] > 0.01) 1.0 else 0.0, radius, node_id);

    var content_x = x + pad_x;
    const content_y = y + (h - icon_s) * 0.5;
    if (icon_opt) |ic| {
        try icons.emitIcon(ui.buf, &ui.len, ic, content_x, content_y, icon_s, style.color, ui.currentClip(), node_id);
        content_x += icon_s + 6.0;
    }
    if (label.len > 0) {
        try ui.atlas.emitTextStyled(ui.buf, &ui.len, label, content_x, content_y, style, ui.currentClip());
    }
    return .{ x, y, w, h };
}

/// Emits a stateful button with hover elevation, pressed tint, disabled muting, optional icon, and focus ring.
pub fn statefulButton(
    ui: *burin.kit.DrawBuilder,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    label: []const u8,
    icon_opt: ?icons.IconKind,
    px_height: u16,
    state: burin.contracts.WidgetState,
    radius: f32,
    node_id: u32,
) !void {
    ui.registerCursor(x, y, w, h, if (state.disabled) .not_allowed else .pointer);
    const base_fill = if (state.active) ui.tokens.accent else ui.tokens.surface_elevated;
    const fill: burin.theme.Color = if (state.disabled)
        .{ base_fill[0] * 0.5, base_fill[1] * 0.5, base_fill[2] * 0.5, 0.5 }
    else if (state.pressed)
        .{ @max(0.0, base_fill[0] - 0.06), @max(0.0, base_fill[1] - 0.06), @max(0.0, base_fill[2] - 0.06), base_fill[3] }
    else if (state.hovered)
        .{ @min(1.0, base_fill[0] + 0.06), @min(1.0, base_fill[1] + 0.06), @min(1.0, base_fill[2] + 0.06), base_fill[3] }
    else
        base_fill;

    const border = if (!state.disabled and (state.hovered or state.active)) ui.tokens.accent else ui.tokens.border;
    const fg = if (state.disabled) ui.tokens.text_muted else if (state.active) ui.tokens.bg else ui.tokens.text_primary;

    if (state.focused and !state.disabled) {
        try ui.focusRing(x, y, w, h, radius, ui.tokens.accent);
    }
    try ui.rectId(x, y, w, h, fill, border, 1.0, radius, node_id);

    const icon_s: f32 = @floatFromInt(px_height);
    const tw = ui.atlas.measureWidthWeighted(label, px_height, .medium);
    const total_w = tw + (if (icon_opt != null) (if (label.len > 0) icon_s + 6.0 else icon_s) else 0.0);
    var cx = x + @max(8.0, (w - total_w) * 0.5);
    const cy = y + (h - icon_s) * 0.5;
    ui.pushClip(.{ x + 4.0, y + 2.0, @max(0.0, w - 8.0), @max(0.0, h - 4.0) });
    defer ui.popClip();
    if (icon_opt) |ic| {
        try icons.emitIcon(ui.buf, &ui.len, ic, cx, cy, icon_s, fg, ui.currentClip(), node_id);
        cx += icon_s + 6.0;
    }
    if (label.len > 0 and w > 16.0) {
        try ui.textBox(cx, cy, @max(4.0, (x + w - 8.0) - cx), icon_s + 2.0, label, px_height, fg, .ellipsis, 0.0);
    }
}

/// Thin styled painter layered directly over a headless `burin.contracts.ButtonContract`.
pub fn statefulButtonContract(
    ui: *burin.kit.DrawBuilder,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    label: []const u8,
    icon_opt: ?icons.IconKind,
    px_height: u16,
    contract: *const burin.contracts.ButtonContract,
    radius: f32,
    node_id: u32,
) !void {
    return statefulButton(ui, x, y, w, h, label, icon_opt, px_height, contract.state, radius, node_id);
}

test "blueprint buttons_and_pills pass ui_verifier" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(burin.atlas.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    var buf: [256]burin.instance.Instance = @splat(.{});
    const dark = burin.theme.resolve(true);
    var ui = burin.kit.DrawBuilder.init(&buf, dark, ga);

    const style: burin.atlas.TextStyle = .{ .family = .ui_sans, .weight = .semibold, .px_height = 13, .color = dark.text_primary };
    const pill = try autoPill(&ui, 16, 16, "READY", style, 10, 5, dark.surface_elevated, dark.border, 10);
    try std.testing.expect(pill[2] > 40.0);

    const accent_style: burin.atlas.TextStyle = .{ .family = .ui_sans, .weight = .semibold, .px_height = 13, .color = dark.bg };
    const btn = try autoButton(&ui, 16, 56, "Render", .play, accent_style, 12, 7, dark.accent, dark.border, 8, 20);
    try std.testing.expect(btn[2] > 50.0 and btn[3] >= 25.0);

    var btn_contract = burin.contracts.ButtonContract.init(false);
    btn_contract.state.hovered = true;
    btn_contract.state.focused = true;
    try statefulButtonContract(&ui, 16, 104, 140, 32, "Export", .copy, 13, &btn_contract, 8, 30);

    const rep = burin.ui_verifier.verifyInstances(ui.slice(), 400.0, 200.0, dark.bg, 4.5);
    try std.testing.expect(rep.ok());
}
