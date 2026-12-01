//! Blueprint: Dropdown trigger button + elevated popup listbox backed by `burin.contracts.DropdownContract`.
//! Copy into your app's `src/ui/` and customize row height, elevation, or icons freely.

const std = @import("std");
const burin = @import("burin");
const icons = @import("icons_studio.zig");

pub fn dropdown(
    ui: *burin.kit.DrawBuilder,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    options: []const []const u8,
    contract: *const burin.contracts.DropdownContract,
    base_node_id: u32,
) !void {
    const state = contract.state;
    const selected_label = if (options.len > 0)
        options[@min(contract.selected_idx, options.len - 1)]
    else
        "";

    ui.registerCursor(x, y, w, h, if (state.disabled) .not_allowed else .pointer);
    if (state.focused and !state.disabled) {
        try ui.focusRing(x, y, w, h, 7.0, ui.tokens.accent);
    }
    const border = if (contract.open or state.focused or state.hovered) ui.tokens.accent else ui.tokens.border;
    try ui.rectId(x, y, w, h, ui.tokens.surface_elevated, border, 1.0, 7.0, base_node_id);
    const ty = y + (h - 13.0) * 0.5;
    try ui.textBox(x + 10.0, ty, @max(8.0, w - 32.0), 15.0, selected_label, 13, ui.tokens.text_primary, .ellipsis, 0.0);
    try icons.emitIcon(ui.buf, &ui.len, .chevron_down, x + w - 22.0, y + (h - 12.0) * 0.5, 12.0, ui.tokens.text_muted, ui.currentClip(), 0);

    if (contract.open and options.len > 0) {
        const row_h: f32 = 28.0;
        const menu_h = @as(f32, @floatFromInt(options.len)) * row_h + 8.0;
        const menu_y = y + h + 4.0;
        try ui.push(.{
            .rect = .{ x, menu_y, w, menu_h },
            .radii = .{ 8, 8, 8, 8 },
            .fill_rgba = .{ ui.tokens.surface_elevated[0], ui.tokens.surface_elevated[1], ui.tokens.surface_elevated[2], 1.0 },
            .border_rgba = ui.tokens.border,
            .border_width = 1.0,
            .shadow_rgba = ui.tokens.shadow,
            .shadow_blur = 10.0,
            .shadow_offset_y = 4.0,
        });
        for (options, 0..) |opt, idx| {
            const ry = menu_y + 4.0 + @as(f32, @floatFromInt(idx)) * row_h;
            const is_hov = if (contract.hovered_idx) |ho| ho == idx else false;
            ui.registerCursor(x + 4.0, ry, w - 8.0, row_h, .pointer);
            if (is_hov) {
                try ui.rectId(x + 4.0, ry, w - 8.0, row_h, .{ ui.tokens.accent[0], ui.tokens.accent[1], ui.tokens.accent[2], 0.22 }, .{ 0, 0, 0, 0 }, 0.0, 5.0, base_node_id + 1 + @as(u32, @intCast(idx)));
            } else {
                try ui.rectId(x + 4.0, ry, w - 8.0, row_h, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 }, 0.0, 5.0, base_node_id + 1 + @as(u32, @intCast(idx)));
            }
            try ui.textBox(x + 12.0, ry + (row_h - 13.0) * 0.5, @max(8.0, w - 24.0), 15.0, opt, 13, ui.tokens.text_primary, .ellipsis, 0.0);
        }
    }
}

test "blueprint dropdown passes ui_verifier" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(burin.atlas.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    var buf: [256]burin.instance.Instance = @splat(.{});
    const dark = burin.theme.resolve(true);
    var ui = burin.kit.DrawBuilder.init(&buf, dark, ga);

    const opts = [_][]const u8{ "WebGPU", "WebGL2", "CPU Raster" };
    var contract = burin.contracts.DropdownContract.init(opts.len, 0);
    _ = contract.toggle();
    _ = contract.highlightNext();

    try dropdown(&ui, 16, 16, 220, 32, &opts, &contract, 400);
    const rep = burin.ui_verifier.verifyInstances(ui.slice(), 320.0, 200.0, dark.bg, 4.5);
    try std.testing.expect(rep.ok());
}
