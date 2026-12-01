//! Blueprint: Continuous horizontal slider backed by `burin.contracts.SliderContract`.
//! Copy into your app's `src/ui/` and customize track thickness, thumb knob, or tick marks freely.

const std = @import("std");
const burin = @import("burin");

pub fn slider(
    ui: *burin.kit.DrawBuilder,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    contract: *const burin.contracts.SliderContract,
    accent: burin.theme.Color,
    node_id: u32,
) !void {
    const v = std.math.clamp(contract.value, 0.0, 1.0);
    const state = contract.state;
    ui.registerCursor(x, y, w, h, if (state.disabled) .not_allowed else .ew_resize);
    if (state.focused and !state.disabled) {
        try ui.focusRing(x, y, w, h, h * 0.5, accent);
    }
    const track_h: f32 = 6.0;
    const track_y = y + (h - track_h) * 0.5;
    try ui.rectId(x, track_y, w, track_h, ui.tokens.surface_elevated, ui.tokens.border, 1.0, 3.0, node_id);
    const fill_w = @max(track_h, w * v);
    try ui.rectId(x, track_y, fill_w, track_h, accent, .{ 0, 0, 0, 0 }, 0.0, 3.0, node_id);

    const knob_r: f32 = if (state.hovered or state.pressed) 8.0 else 7.0;
    const knob_x = std.math.clamp(x + w * v - knob_r, x, x + @max(0.0, w - knob_r * 2.0));
    const knob_y = y + h * 0.5 - knob_r;
    try ui.push(.{
        .rect = .{ knob_x, knob_y, knob_r * 2.0, knob_r * 2.0 },
        .radii = .{ knob_r, knob_r, knob_r, knob_r },
        .fill_rgba = ui.tokens.knob,
        .border_rgba = accent,
        .border_width = 1.5,
        .shadow_rgba = ui.tokens.shadow,
        .shadow_blur = 4.0,
        .shadow_offset_y = 1.5,
        .node_id = node_id,
    });
}

test "blueprint slider passes ui_verifier" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(burin.atlas.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    var buf: [128]burin.instance.Instance = @splat(.{});
    const dark = burin.theme.resolve(true);
    var ui = burin.kit.DrawBuilder.init(&buf, dark, ga);

    var contract = burin.contracts.SliderContract.init(0.72, 0.05);
    contract.state.hovered = true;
    contract.state.focused = true;
    try slider(&ui, 16, 20, 260, 24, &contract, dark.accent, 300);

    const rep = burin.ui_verifier.verifyInstances(ui.slice(), 320.0, 80.0, dark.bg, 4.5);
    try std.testing.expect(rep.ok());
}
