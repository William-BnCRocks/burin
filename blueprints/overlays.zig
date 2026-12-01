//! Blueprint: Proportional scrollbar, viewport-clamped tooltip, and dimmed-scrim modal dialog.
//! Backed by `ScrollBarContract`, `TooltipContract`, and `ModalContract`.

const std = @import("std");
const burin = @import("burin");

/// Emits a vertical scrollbar track + proportional thumb for scroll containers.
pub fn scrollBar(
    ui: *burin.kit.DrawBuilder,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    scroll_y: f32,
    content_h: f32,
    viewport_h: f32,
    thumb_hovered: bool,
    node_id: u32,
) !void {
    const thumb = burin.contracts.ScrollBarContract.computeThumb(y, h, scroll_y, content_h, viewport_h);
    if (!thumb.visible) return;
    const r = w * 0.5;
    try ui.rect(x, y, w, h, .{ ui.tokens.surface[0], ui.tokens.surface[1], ui.tokens.surface[2], 0.45 }, .{ 0, 0, 0, 0 }, 0.0, r);
    ui.registerCursor(x, thumb.y, w, thumb.h, .grab);
    const thumb_col = if (thumb_hovered) ui.tokens.accent else ui.tokens.text_muted;
    try ui.rectId(x, thumb.y, w, thumb.h, thumb_col, .{ 0, 0, 0, 0 }, 0.0, r, node_id);
}

/// Emits a viewport-clamped floating tooltip near `(anchor_x, anchor_y)`.
pub fn tooltip(
    ui: *burin.kit.DrawBuilder,
    anchor_x: f32,
    anchor_y: f32,
    viewport_w: f32,
    viewport_h: f32,
    text: []const u8,
) !void {
    if (text.len == 0 or viewport_w <= 28.0 or viewport_h <= 28.0) return;
    const tw = ui.atlas.measureWidthWeighted(text, 12, .medium);
    const max_w = viewport_w - 12.0;
    const box_w = @min(tw + 16.0, max_w);
    const box_h: f32 = 24.0;
    const pos = burin.contracts.TooltipContract.computeOrigin(anchor_x, anchor_y, box_w, box_h, viewport_w, viewport_h);
    try ui.push(.{
        .rect = .{ pos[0], pos[1], box_w, box_h },
        .radii = .{ 6, 6, 6, 6 },
        .fill_rgba = .{ ui.tokens.surface_elevated[0], ui.tokens.surface_elevated[1], ui.tokens.surface_elevated[2], 1.0 },
        .border_rgba = ui.tokens.border,
        .border_width = 1.0,
        .shadow_rgba = ui.tokens.shadow,
        .shadow_blur = 8.0,
        .shadow_offset_y = 2.0,
    });
    try ui.textBox(pos[0] + 8.0, pos[1] + 6.0, @max(4.0, box_w - 16.0), 14.0, text, 12, ui.tokens.text_primary, .ellipsis, 0.0);
}

/// Emits a dimmed backdrop scrim and centered opaque modal dialog card when `contract.open` is true,
/// returning the dialog's `[x, y, w, h]` body rect (or `null` if closed).
pub fn modalDialog(
    ui: *burin.kit.DrawBuilder,
    viewport_w: f32,
    viewport_h: f32,
    dialog_w: f32,
    dialog_h: f32,
    title: []const u8,
    contract: *const burin.contracts.ModalContract,
    node_id: u32,
) !?[4]f32 {
    if (!contract.open) return null;
    try ui.rectId(0, 0, viewport_w, viewport_h, .{ 0.0, 0.0, 0.0, 0.55 }, .{ 0, 0, 0, 0 }, 0.0, 0.0, burin.contracts.ModalContract.SCRIM_NODE_ID);
    const dx = @max(12.0, (viewport_w - dialog_w) * 0.5);
    const dy = @max(12.0, (viewport_h - dialog_h) * 0.5);
    try ui.push(.{
        .rect = .{ dx, dy, dialog_w, dialog_h },
        .radii = .{ 12, 12, 12, 12 },
        .fill_rgba = .{ ui.tokens.surface[0], ui.tokens.surface[1], ui.tokens.surface[2], 1.0 },
        .border_rgba = ui.tokens.border,
        .border_width = 1.2,
        .shadow_rgba = ui.tokens.shadow,
        .shadow_blur = 18.0,
        .shadow_offset_y = 6.0,
        .node_id = node_id,
    });
    if (title.len > 0) {
        try ui.atlas.emitTextWeighted(ui.buf, &ui.len, title, dx + 18.0, dy + 16.0, 15, .semibold, ui.tokens.text_primary, ui.currentClip());
    }
    return .{ dx + 18.0, dy + 44.0, @max(0.0, dialog_w - 36.0), @max(0.0, dialog_h - 60.0) };
}

test "blueprint overlays pass ui_verifier" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(burin.atlas.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    var buf: [256]burin.instance.Instance = @splat(.{});
    const dark = burin.theme.resolve(true);
    var ui = burin.kit.DrawBuilder.init(&buf, dark, ga);

    try scrollBar(&ui, 444, 16, 8, 240, 60.0, 720.0, 240.0, true, 500);
    try tooltip(&ui, 120, 40, 640, 480, "Zoom 100%");

    var modal = burin.contracts.ModalContract{};
    modal.openModal(2);
    const body = (try modalDialog(&ui, 640, 480, 320, 180, "Export Project", &modal, 600)).?;
    try std.testing.expect(body[2] > 200.0 and body[3] > 100.0);

    try std.testing.expectEqual(@as(?u32, burin.contracts.ModalContract.SCRIM_NODE_ID), burin.hit_test.hitTestWidgetId(ui.slice(), 5.0, 5.0));
    const rep = burin.ui_verifier.verifyInstances(ui.slice(), 640.0, 480.0, dark.bg, 4.5);
    try std.testing.expect(rep.ok());
}
