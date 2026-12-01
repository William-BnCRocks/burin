//! Blueprint: Single-line text input with placeholder, selection highlight, I-beam caret, and focus ring.
//! Copy into your app's `src/ui/` and bind to `burin.input.TextEdit` or your own buffer.

const std = @import("std");
const burin = @import("burin");

pub fn textInput(
    ui: *burin.kit.DrawBuilder,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    text: []const u8,
    placeholder: []const u8,
    caret_byte: usize,
    sel_start: usize,
    sel_end: usize,
    state: burin.contracts.WidgetState,
    node_id: u32,
) !void {
    ui.registerCursor(x, y, w, h, if (state.disabled) .not_allowed else .text);
    if (state.focused and !state.disabled) {
        try ui.focusRing(x, y, w, h, 7.0, ui.tokens.accent);
    }
    const border = if (state.focused) ui.tokens.accent else ui.tokens.border;
    try ui.rectId(x, y, w, h, ui.tokens.surface, border, 1.0, 7.0, node_id);

    const pad_x: f32 = 10.0;
    const px_h: u16 = 13;
    const ty = y + (h - @as(f32, @floatFromInt(px_h))) * 0.5;
    const inner_clip = if (ui.currentClip()) |cr|
        burin.kit.intersectRects(cr, .{ x + 4.0, y + 2.0, @max(0.0, w - 8.0), @max(0.0, h - 4.0) })
    else
        [4]f32{ x + 4.0, y + 2.0, @max(0.0, w - 8.0), @max(0.0, h - 4.0) };

    const visible_w = @max(1.0, w - pad_x * 2.0 - 4.0);
    const cb = @min(caret_byte, text.len);
    const caret_adv = if (text.len > 0) ui.atlas.measureWidthWeighted(text[0..cb], px_h, .regular) else 0.0;
    const scroll_x = if (state.focused and caret_adv > visible_w) caret_adv - visible_w else 0.0;

    if (text.len > 0) {
        const s0 = @min(@min(sel_start, sel_end), text.len);
        const s1 = @min(@max(sel_start, sel_end), text.len);
        if (s1 > s0) {
            const sx0 = x + pad_x + ui.atlas.measureWidthWeighted(text[0..s0], px_h, .regular) - scroll_x;
            const sx1 = x + pad_x + ui.atlas.measureWidthWeighted(text[0..s1], px_h, .regular) - scroll_x;
            try ui.push(.{
                .rect = .{ sx0, ty - 2.0, @max(2.0, sx1 - sx0), @as(f32, @floatFromInt(px_h)) + 4.0 },
                .radii = .{ 3, 3, 3, 3 },
                .fill_rgba = .{ ui.tokens.accent[0], ui.tokens.accent[1], ui.tokens.accent[2], 0.32 },
                .clip_rect = inner_clip,
                .flags = burin.instance.Instance.FLAG_CLIP_ENABLED,
            });
        }
        try ui.atlas.emitTextWeighted(ui.buf, &ui.len, text, x + pad_x - scroll_x, ty, px_h, .regular, ui.tokens.text_primary, inner_clip);
    } else if (placeholder.len > 0) {
        try ui.atlas.emitTextWeighted(ui.buf, &ui.len, placeholder, x + pad_x, ty, px_h, .regular, ui.tokens.text_muted, inner_clip);
    }

    if (state.focused and !state.disabled) {
        const cx = x + pad_x + caret_adv - scroll_x;
        try ui.push(.{
            .rect = .{ cx, ty - 1.0, 1.8, @as(f32, @floatFromInt(px_h)) + 2.0 },
            .fill_rgba = ui.tokens.accent,
            .clip_rect = inner_clip,
            .flags = burin.instance.Instance.FLAG_CLIP_ENABLED,
        });
    }
}

test "blueprint text_input passes ui_verifier" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(burin.atlas.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    var buf: [256]burin.instance.Instance = @splat(.{});
    const dark = burin.theme.resolve(true);
    var ui = burin.kit.DrawBuilder.init(&buf, dark, ga);

    try textInput(&ui, 16, 16, 320, 32, "burin_scene.zig", "Search...", 5, 0, 5, .{ .focused = true }, 200);
    try textInput(&ui, 16, 60, 320, 32, "", "Filter nodes...", 0, 0, 0, .{}, 201);

    const rep = burin.ui_verifier.verifyInstances(ui.slice(), 400.0, 120.0, dark.bg, 4.5);
    try std.testing.expect(rep.ok());
}
