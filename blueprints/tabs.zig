//! Blueprint: Horizontal segmented tab bar backed by `burin.contracts.TabsContract`.
//! Copy into your app's `src/ui/` and customize pill chrome, border, or typography freely.

const std = @import("std");
const burin = @import("burin");

/// Emits a horizontal segmented tab bar with active pill indicator, hover feedback, and per-tab `base_node_id + idx`.
pub fn tabBar(
    ui: *burin.kit.DrawBuilder,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    labels: []const []const u8,
    contract: *const burin.contracts.TabsContract,
    base_node_id: u32,
) !void {
    if (labels.len == 0 or w <= 8.0 or h <= 8.0) return;
    try ui.rect(x, y, w, h, ui.tokens.surface, ui.tokens.border, 1.0, 8.0);
    const pad: f32 = 3.0;
    const tab_w = @max(1.0, (w - pad * 2.0) / @as(f32, @floatFromInt(labels.len)));
    const tab_h = @max(1.0, h - pad * 2.0);
    for (labels, 0..) |lbl, idx| {
        const tx = x + pad + @as(f32, @floatFromInt(idx)) * tab_w;
        const ty = y + pad;
        const is_active = idx == contract.active_idx;
        const is_hovered = if (contract.hovered_idx) |hi| hi == idx else false;
        const is_focused = if (contract.focused_idx) |fi| fi == idx else false;
        ui.registerCursor(tx, ty, tab_w, tab_h, .pointer);
        if (is_active or is_hovered) {
            const fill: burin.theme.Color = if (is_active) ui.tokens.surface_elevated else .{ ui.tokens.surface_elevated[0], ui.tokens.surface_elevated[1], ui.tokens.surface_elevated[2], 0.5 };
            const border: burin.theme.Color = if (is_active) ui.tokens.accent else .{ 0, 0, 0, 0 };
            try ui.rectId(tx, ty, tab_w, tab_h, fill, border, if (is_active) 1.0 else 0.0, 6.0, base_node_id + @as(u32, @intCast(idx)));
        } else {
            try ui.rectId(tx, ty, tab_w, tab_h, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 }, 0.0, 6.0, base_node_id + @as(u32, @intCast(idx)));
        }
        if (is_focused) {
            try ui.focusRing(tx, ty, tab_w, tab_h, 6.0, ui.tokens.accent);
        }
        const fg = if (is_active) ui.tokens.text_primary else ui.tokens.text_muted;
        if (tab_w > 8.0) {
            const weight: burin.ttf.FontWeight = if (is_active) .semibold else .regular;
            const tw = ui.atlas.measureWidthWeighted(lbl, 12, weight);
            const inner_w = tab_w - 8.0;
            const lx = tx + @max(4.0, (tab_w - tw) * 0.5);
            const ly = ty + (tab_h - 12.0) * 0.5;
            ui.pushClip(.{ tx + 4.0, ty, inner_w, tab_h });
            defer ui.popClip();
            try ui.atlas.emitTextWeighted(ui.buf, &ui.len, lbl, lx, ly, 12, weight, fg, ui.currentClip());
        }
    }
}

test "blueprint tabs renders cleanly and passes ui_verifier" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(burin.atlas.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    var buf: [256]burin.instance.Instance = @splat(.{});
    const dark = burin.theme.resolve(true);
    var ui = burin.kit.DrawBuilder.init(&buf, dark, ga);

    const labels = [_][]const u8{ "Canvas", "Layers", "Export" };
    var contract = burin.contracts.TabsContract.init(labels.len, 0);
    _ = contract.moveNext(false);
    contract.hovered_idx = 2;

    try tabBar(&ui, 16, 16, 360, 32, &labels, &contract, 100);
    const rep = burin.ui_verifier.verifyInstances(ui.slice(), 400.0, 100.0, dark.bg, 4.5);
    try std.testing.expect(rep.ok());
}
