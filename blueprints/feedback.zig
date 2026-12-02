//! Blueprint: Determinate progress bar, status badge, and severity alert banner.
//! Copy into your app's `src/ui/` alongside `icons_studio.zig` and customize palette, radii, or typography freely.

const std = @import("std");
const burin = @import("burin");
const icons = @import("icons_studio.zig");

pub const Severity = enum {
    info,
    success,
    warning,
    danger,
};

fn severityColor(tokens: *const burin.theme.ThemeTokens, severity: Severity) burin.theme.Color {
    return switch (severity) {
        .info => tokens.accent,
        .success => tokens.success,
        .warning => .{ 0.92, 0.68, 0.16, 1.0 },
        .danger => tokens.danger,
    };
}

/// Emits a determinate horizontal progress bar (`progress` clamped to `[0.0, 1.0]`).
pub fn progressBar(
    ui: *burin.kit.DrawBuilder,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    progress: f32,
    accent: burin.theme.Color,
    node_id: u32,
) !void {
    const cw = if (std.math.isFinite(w)) @max(0.0, w) else 0.0;
    const ch = if (std.math.isFinite(h)) @max(0.0, h) else 0.0;
    if (cw <= 0.0 or ch <= 0.0) return;

    const p = if (std.math.isFinite(progress)) std.math.clamp(progress, 0.0, 1.0) else 0.0;
    const r = ch * 0.5;
    try ui.rectId(x, y, cw, ch, ui.tokens.surface_elevated, ui.tokens.border, 1.0, r, node_id);
    const fill_w = cw * p;
    if (fill_w > 0.0) {
        const fill_r = @min(r, fill_w * 0.5);
        try ui.rectId(x, y, @min(cw, fill_w), ch, accent, .{ 0, 0, 0, 0 }, 0.0, fill_r, node_id);
    }
}

/// Emits a compact status badge with a leading colored indicator dot and auto-measured label.
/// Returns the badge bounding box `[x, y, w, h]`.
pub fn statusBadge(
    ui: *burin.kit.DrawBuilder,
    x: f32,
    y: f32,
    label: []const u8,
    severity: Severity,
    px_height: u16,
    node_id: u32,
) ![4]f32 {
    const tone = severityColor(ui.tokens, severity);
    const pad_x: f32 = 10.0;
    const pad_y: f32 = 4.0;
    const dot_d: f32 = 7.0;
    const dot_gap: f32 = 6.0;
    const style = burin.atlas.TextStyle{
        .px_height = px_height,
        .color = ui.tokens.text_primary,
    };
    const tw = ui.atlas.measureTextStyled(label, style);
    const w = @ceil(pad_x * 2.0 + dot_d + dot_gap + tw);
    const h = @ceil(@as(f32, @floatFromInt(px_height)) + pad_y * 2.0);
    const r = h * 0.5;

    const border: burin.theme.Color = .{ tone[0], tone[1], tone[2], 0.55 };
    try ui.rectId(x, y, w, h, ui.tokens.surface_elevated, border, 1.0, r, node_id);

    const dx = x + pad_x;
    const dy = y + (h - dot_d) * 0.5;
    try ui.rectId(dx, dy, dot_d, dot_d, tone, .{ 0, 0, 0, 0 }, 0.0, dot_d * 0.5, node_id);

    const tx = dx + dot_d + dot_gap;
    const ty = y + (h - @as(f32, @floatFromInt(px_height))) * 0.5;
    try ui.atlas.emitTextStyled(ui.buf, &ui.len, label, tx, ty, style, ui.currentClip());

    return .{ x, y, w, h };
}

/// Emits a structured alert banner with left accent stripe, severity icon, clipped/ellipsized title and body text,
/// and optional dismiss button (`dismiss_node_id != 0`) when width permits.
pub fn alertBanner(
    ui: *burin.kit.DrawBuilder,
    x: f32,
    y: f32,
    w: f32,
    title: []const u8,
    body: []const u8,
    severity: Severity,
    node_id: u32,
    dismiss_node_id: u32,
) ![4]f32 {
    const cw = if (std.math.isFinite(w)) @max(0.0, w) else 0.0;
    const tone = severityColor(ui.tokens, severity);
    const pad: f32 = 14.0;
    const title_px: u16 = 14;
    const body_px: u16 = 12;
    const h: f32 = if (body.len > 0) 64.0 else 44.0;

    if (cw <= 0.0) return .{ x, y, 0.0, h };

    try ui.rectId(x, y, cw, h, ui.tokens.surface_elevated, ui.tokens.border, 1.0, 8.0, node_id);
    if (cw >= 6.0) {
        try ui.rectId(x + 1.0, y + 6.0, 4.0, h - 12.0, tone, .{ 0, 0, 0, 0 }, 0.0, 2.0, node_id);
    }

    const icon_kind: icons.IconKind = switch (severity) {
        .info => .layers,
        .success => .check,
        .warning => .shield,
        .danger => .close,
    };
    const icon_s: f32 = 16.0;
    const ix = x + pad + 4.0;
    const iy = y + pad;
    const show_icon = (ix + icon_s) <= (x + cw - pad);
    if (show_icon) {
        try icons.emitIcon(ui.buf, &ui.len, icon_kind, ix, iy, icon_s, tone, ui.currentClip(), node_id);
    }

    const btn_s: f32 = 22.0;
    const bx = x + cw - pad - btn_s;
    const show_dismiss = dismiss_node_id != 0 and
        cw >= (pad * 2.0 + btn_s) and
        (!show_icon or bx >= (ix + icon_s + 8.0));

    const text_x = if (show_icon) ix + icon_s + 10.0 else x + pad + 4.0;
    const text_right = if (show_dismiss) bx - 8.0 else x + cw - pad;
    const text_w = @max(0.0, text_right - text_x);

    if (text_w > 0.0 and title.len > 0) {
        try ui.textBox(text_x, y + pad, text_w, @as(f32, @floatFromInt(title_px)) + 4.0, title, title_px, ui.tokens.text_primary, .ellipsis, 0.0);
    }

    if (text_w > 0.0 and body.len > 0) {
        try ui.textBox(text_x, y + pad + 22.0, text_w, @as(f32, @floatFromInt(body_px)) + 4.0, body, body_px, ui.tokens.text_muted, .ellipsis, 0.0);
    }

    if (show_dismiss) {
        const by = y + (h - btn_s) * 0.5;
        ui.registerCursor(bx, by, btn_s, btn_s, .pointer);
        try ui.rectId(bx, by, btn_s, btn_s, ui.tokens.surface, ui.tokens.border, 1.0, 6.0, dismiss_node_id);
        try icons.emitIcon(ui.buf, &ui.len, .close, bx + 5.0, by + 5.0, 12.0, ui.tokens.text_muted, ui.currentClip(), dismiss_node_id);
    }

    return .{ x, y, cw, h };
}

test "blueprint feedback controls pass ui_verifier, hit-testing, and edge cases" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(burin.atlas.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    var buf: [256]burin.instance.Instance = @splat(.{});
    const dark = burin.theme.resolve(true);
    var ui = burin.kit.DrawBuilder.init(&buf, dark, ga);

    try progressBar(&ui, 16, 16, 260, 10, 0.65, dark.accent, 500);
    const badge_box = try statusBadge(&ui, 16, 40, "Healthy", .success, 12, 501);
    try std.testing.expect(badge_box[2] > 50.0);

    // Long text inside a 240 px dismissible banner must clip/ellipsize cleanly without overlapping the border or dismiss button.
    const banner_box = try alertBanner(
        &ui,
        16,
        80,
        240,
        "Build Verification Completed Successfully",
        "All 145 deterministic checks passed without warnings or regressions across platforms.",
        .info,
        502,
        503,
    );
    try std.testing.expectEqual(@as(f32, 64.0), banner_box[3]);

    const rep = burin.ui_verifier.verifyInstances(ui.slice(), 420.0, 180.0, dark.bg, 4.5);
    try std.testing.expect(rep.ok());

    // Dismiss button center hits dismiss_node_id (503).
    try std.testing.expectEqual(@as(?u32, 503), burin.hit_test.hitTestWidgetId(ui.slice(), 16.0 + 240.0 - 14.0 - 11.0, 80.0 + 32.0));

    // Small positive progress value must not overstate fill width.
    var pbuf: [16]burin.instance.Instance = @splat(.{});
    var pui = burin.kit.DrawBuilder.init(&pbuf, dark, ga);
    try progressBar(&pui, 0, 0, 40, 10, 0.01, dark.accent, 510);
    try std.testing.expectEqual(@as(usize, 2), pui.len);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), pui.slice()[1].rect[2], 0.001);

    // Negative and ultra-narrow widths must not panic or misplace dismiss button outside banner.
    try progressBar(&pui, 0, 0, -20, 10, 0.5, dark.accent, 511);
    const neg_banner = try alertBanner(&pui, 10, 10, -15, "Err", "Details", .danger, 512, 513);
    try std.testing.expectEqual(@as(f32, 0.0), neg_banner[2]);
    const narrow_banner = try alertBanner(&pui, 10, 10, 24, "Err", "", .warning, 514, 515);
    try std.testing.expectEqual(@as(f32, 24.0), narrow_banner[2]);
    try std.testing.expectEqual(@as(?u32, null), burin.hit_test.hitTestWidgetId(pui.slice(), 2.0, 20.0));
}
