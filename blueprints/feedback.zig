//! Blueprint: Determinate progress bar, status badge, and severity alert banner.
//! Copy into your app's `src/ui/` and customize palette, radii, or typography freely.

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
    const p = if (std.math.isFinite(progress)) std.math.clamp(progress, 0.0, 1.0) else 0.0;
    const r = h * 0.5;
    try ui.rectId(x, y, w, h, ui.tokens.surface_elevated, ui.tokens.border, 1.0, r, node_id);
    if (p > 0.0) {
        const fill_w = @max(h, w * p);
        try ui.rectId(x, y, @min(w, fill_w), h, accent, .{ 0, 0, 0, 0 }, 0.0, r, node_id);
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

/// Emits a structured alert banner with left accent stripe, severity icon, title, body text,
/// and optional dismiss button (`dismiss_node_id != 0`).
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
    const tone = severityColor(ui.tokens, severity);
    const pad: f32 = 14.0;
    const title_px: u16 = 14;
    const body_px: u16 = 12;
    const h: f32 = if (body.len > 0) 64.0 else 44.0;

    try ui.rectId(x, y, w, h, ui.tokens.surface_elevated, ui.tokens.border, 1.0, 8.0, node_id);
    // Left severity accent bar.
    try ui.rectId(x + 1.0, y + 6.0, 4.0, h - 12.0, tone, .{ 0, 0, 0, 0 }, 0.0, 2.0, node_id);

    const icon_kind: icons.IconKind = switch (severity) {
        .info => .layers,
        .success => .check,
        .warning => .shield,
        .danger => .close,
    };
    const icon_s: f32 = 16.0;
    const ix = x + pad + 4.0;
    const iy = y + pad;
    try icons.emitIcon(ui.buf, &ui.len, icon_kind, ix, iy, icon_s, tone, ui.currentClip(), node_id);

    const text_x = ix + icon_s + 10.0;
    const title_style = burin.atlas.TextStyle{
        .px_height = title_px,
        .color = ui.tokens.text_primary,
    };
    try ui.atlas.emitTextStyled(ui.buf, &ui.len, title, text_x, y + pad, title_style, ui.currentClip());

    if (body.len > 0) {
        const body_style = burin.atlas.TextStyle{
            .px_height = body_px,
            .color = ui.tokens.text_muted,
        };
        try ui.atlas.emitTextStyled(ui.buf, &ui.len, body, text_x, y + pad + 22.0, body_style, ui.currentClip());
    }

    if (dismiss_node_id != 0) {
        const btn_s: f32 = 22.0;
        const bx = x + w - pad - btn_s;
        const by = y + (h - btn_s) * 0.5;
        ui.registerCursor(bx, by, btn_s, btn_s, .pointer);
        try ui.rectId(bx, by, btn_s, btn_s, ui.tokens.surface, ui.tokens.border, 1.0, 6.0, dismiss_node_id);
        try icons.emitIcon(ui.buf, &ui.len, .close, bx + 5.0, by + 5.0, 12.0, ui.tokens.text_muted, ui.currentClip(), dismiss_node_id);
    }

    return .{ x, y, w, h };
}

test "blueprint feedback controls pass ui_verifier" {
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

    const banner_box = try alertBanner(
        &ui,
        16,
        80,
        360,
        "Build Verified",
        "All 145 deterministic checks passed.",
        .info,
        502,
        503,
    );
    try std.testing.expectEqual(@as(f32, 64.0), banner_box[3]);

    const rep = burin.ui_verifier.verifyInstances(ui.slice(), 420.0, 180.0, dark.bg, 4.5);
    try std.testing.expect(rep.ok());
}
