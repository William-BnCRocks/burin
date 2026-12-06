//! Blueprint: Checkbox, toggle switch, and radio group controls.
//! Copy into your app's `src/ui/` alongside `icons_studio.zig` and customize dimensions, radii, or colors freely.

const std = @import("std");
const burin = @import("burin");
const icons = @import("icons_studio.zig");

/// Emits a labeled checkbox with vector check icon, hover/pressed tint, disabled muting, and focus ring.
/// Returns the full interactive bounding box `[x, y, w, h]`.
pub fn checkbox(
    ui: *burin.kit.DrawBuilder,
    x: f32,
    y: f32,
    label: []const u8,
    checked: bool,
    px_height: u16,
    state: burin.contracts.WidgetState,
    node_id: u32,
) ![4]f32 {
    const box_s: f32 = @max(16.0, @as(f32, @floatFromInt(px_height)) + 2.0);
    const gap: f32 = 8.0;
    const text_color = if (state.disabled) ui.tokens.text_muted else ui.tokens.text_primary;
    const style = burin.atlas.TextStyle{
        .px_height = px_height,
        .color = text_color,
    };
    const tw = if (label.len > 0) ui.atlas.measureTextStyled(label, style) else 0.0;
    const total_w = if (label.len > 0) @ceil(box_s + gap + tw) else box_s;
    const total_h = @max(box_s, @as(f32, @floatFromInt(px_height)));

    ui.registerCursor(x, y, total_w, total_h, if (state.disabled) .not_allowed else .pointer);
    // Transparent full-control hit surface so clicking the gap or trailing label hits `node_id`.
    try ui.rectId(x, y, total_w, total_h, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 }, 0.0, 0.0, node_id);

    const box_y = y + (total_h - box_s) * 0.5;
    if (state.focused and !state.disabled) {
        try ui.focusRing(x, box_y, box_s, box_s, 5.0, ui.tokens.accent);
    }

    const base_fill = if (checked) ui.tokens.accent else ui.tokens.surface_elevated;
    const fill: burin.theme.Color = if (state.disabled)
        .{ base_fill[0] * 0.5, base_fill[1] * 0.5, base_fill[2] * 0.5, 0.55 }
    else if (state.pressed)
        .{ @max(0.0, base_fill[0] - 0.06), @max(0.0, base_fill[1] - 0.06), @max(0.0, base_fill[2] - 0.06), base_fill[3] }
    else if (state.hovered)
        .{ @min(1.0, base_fill[0] + 0.06), @min(1.0, base_fill[1] + 0.06), @min(1.0, base_fill[2] + 0.06), base_fill[3] }
    else
        base_fill;
    const border = if (checked) ui.tokens.accent else ui.tokens.border;

    try ui.rectId(x, box_y, box_s, box_s, fill, border, 1.5, 4.0, node_id);

    if (checked) {
        const icon_s = box_s * 0.68;
        const ix = x + (box_s - icon_s) * 0.5;
        const iy = box_y + (box_s - icon_s) * 0.5;
        try icons.emitIcon(ui.buf, &ui.len, .check, ix, iy, icon_s, ui.tokens.knob, ui.currentClip(), node_id);
    }

    if (label.len > 0) {
        const ty = y + (total_h - @as(f32, @floatFromInt(px_height))) * 0.5;
        try ui.atlas.emitTextStyled(ui.buf, &ui.len, label, x + box_s + gap, ty, style, ui.currentClip());
    }

    return .{ x, y, total_w, total_h };
}

/// Emits a pill-shaped toggle switch with circular knob, optional trailing label, and focus ring.
/// Returns the full interactive bounding box `[x, y, w, h]`.
pub fn toggleSwitch(
    ui: *burin.kit.DrawBuilder,
    x: f32,
    y: f32,
    label: []const u8,
    on: bool,
    px_height: u16,
    state: burin.contracts.WidgetState,
    node_id: u32,
) ![4]f32 {
    const track_w: f32 = 40.0;
    const track_h: f32 = 22.0;
    const gap: f32 = 10.0;
    const text_color = if (state.disabled) ui.tokens.text_muted else ui.tokens.text_primary;
    const style = burin.atlas.TextStyle{
        .px_height = px_height,
        .color = text_color,
    };
    const tw = if (label.len > 0) ui.atlas.measureTextStyled(label, style) else 0.0;
    const total_w = if (label.len > 0) @ceil(track_w + gap + tw) else track_w;
    const total_h = @max(track_h, @as(f32, @floatFromInt(px_height)));

    ui.registerCursor(x, y, total_w, total_h, if (state.disabled) .not_allowed else .pointer);
    // Transparent full-control hit surface so clicking the gap or trailing label hits `node_id`.
    try ui.rectId(x, y, total_w, total_h, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 }, 0.0, 0.0, node_id);

    const track_y = y + (total_h - track_h) * 0.5;
    const track_r = track_h * 0.5;
    if (state.focused and !state.disabled) {
        try ui.focusRing(x, track_y, track_w, track_h, track_r, ui.tokens.accent);
    }

    const base_track = if (on) ui.tokens.accent else ui.tokens.control_off;
    const track_fill: burin.theme.Color = if (state.disabled)
        .{ base_track[0] * 0.5, base_track[1] * 0.5, base_track[2] * 0.5, 0.55 }
    else if (state.hovered)
        .{ @min(1.0, base_track[0] + 0.05), @min(1.0, base_track[1] + 0.05), @min(1.0, base_track[2] + 0.05), base_track[3] }
    else
        base_track;

    try ui.rectId(x, track_y, track_w, track_h, track_fill, ui.tokens.border, if (on) 0.0 else 1.0, track_r, node_id);

    const knob_pad: f32 = 3.0;
    const knob_d = track_h - knob_pad * 2.0;
    const knob_r = knob_d * 0.5;
    const knob_x = if (on) x + track_w - knob_pad - knob_d else x + knob_pad;
    const knob_y = track_y + knob_pad;
    try ui.push(.{
        .rect = .{ knob_x, knob_y, knob_d, knob_d },
        .radii = .{ knob_r, knob_r, knob_r, knob_r },
        .fill_rgba = ui.tokens.knob,
        .shadow_rgba = ui.tokens.shadow,
        .shadow_blur = 3.0,
        .shadow_offset_y = 1.0,
        .node_id = node_id,
    });

    if (label.len > 0) {
        const ty = y + (total_h - @as(f32, @floatFromInt(px_height))) * 0.5;
        try ui.atlas.emitTextStyled(ui.buf, &ui.len, label, x + track_w + gap, ty, style, ui.currentClip());
    }

    return .{ x, y, total_w, total_h };
}

/// Emits a vertical radio group backed by `burin.contracts.TabsContract` for roving selection.
/// Draws `@min(labels.len, contract.count)` rows so visual items stay synchronized with `contract`.
/// Returns the bounding box `[x, y, w, h]` covering all rows.
pub fn radioGroup(
    ui: *burin.kit.DrawBuilder,
    x: f32,
    y: f32,
    labels: []const []const u8,
    contract: *const burin.contracts.TabsContract,
    px_height: u16,
    row_gap: f32,
    base_node_id: u32,
) ![4]f32 {
    return radioGroupImpl(ui, x, y, labels, contract, false, px_height, row_gap, base_node_id);
}

fn radioGroupImpl(
    ui: *burin.kit.DrawBuilder,
    x: f32,
    y: f32,
    labels: []const []const u8,
    contract: *const burin.contracts.TabsContract,
    disabled: bool,
    px_height: u16,
    row_gap: f32,
    base_node_id: u32,
) ![4]f32 {
    const outer_d: f32 = @max(16.0, @as(f32, @floatFromInt(px_height)) + 2.0);
    const outer_r = outer_d * 0.5;
    const label_gap: f32 = 8.0;
    const row_h = @max(outer_d, @as(f32, @floatFromInt(px_height)) + 4.0);
    const style = burin.atlas.TextStyle{
        .px_height = px_height,
        .color = if (disabled) ui.tokens.text_muted else ui.tokens.text_primary,
    };

    const count = @min(labels.len, contract.count);
    var max_w: f32 = if (count == 0) 0.0 else outer_d;
    var cur_y = y;
    for (labels[0..count], 0..) |lbl, idx| {
        const nid = base_node_id + @as(u32, @intCast(idx));
        const selected = idx == contract.active_idx;
        const focused = !disabled and contract.focused_idx != null and contract.focused_idx.? == idx;
        const hovered = !disabled and contract.hovered_idx != null and contract.hovered_idx.? == idx;
        const tw = ui.atlas.measureTextStyled(lbl, style);
        const rw = @ceil(outer_d + label_gap + tw);
        if (rw > max_w) max_w = rw;

        ui.registerCursor(x, cur_y, rw, row_h, if (disabled) .not_allowed else .pointer);
        // Transparent full-row hit surface so clicking the gap or radio label hits `nid`.
        try ui.rectId(x, cur_y, rw, row_h, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 }, 0.0, 0.0, nid);

        const cy = cur_y + (row_h - outer_d) * 0.5;
        if (focused) {
            try ui.focusRing(x, cy, outer_d, outer_d, outer_r, ui.tokens.accent);
        }

        const base_ring = ui.tokens.surface_elevated;
        const ring_fill: burin.theme.Color = if (disabled)
            .{ base_ring[0] * 0.5, base_ring[1] * 0.5, base_ring[2] * 0.5, 0.55 }
        else if (hovered)
            .{
                @min(1.0, base_ring[0] + 0.05),
                @min(1.0, base_ring[1] + 0.05),
                @min(1.0, base_ring[2] + 0.05),
                base_ring[3],
            }
        else
            base_ring;
        const ring_border = if (!disabled and selected) ui.tokens.accent else ui.tokens.border;

        try ui.rectId(x, cy, outer_d, outer_d, ring_fill, ring_border, if (selected) 2.0 else 1.5, outer_r, nid);

        if (selected) {
            const dot_d = outer_d * 0.45;
            const dot_r = dot_d * 0.5;
            const dx = x + (outer_d - dot_d) * 0.5;
            const dy = cy + (outer_d - dot_d) * 0.5;
            const dot_color: burin.theme.Color = if (disabled) ui.tokens.text_muted else ui.tokens.accent;
            try ui.rectId(dx, dy, dot_d, dot_d, dot_color, .{ 0, 0, 0, 0 }, 0.0, dot_r, nid);
        }

        const ty = cur_y + (row_h - @as(f32, @floatFromInt(px_height))) * 0.5;
        try ui.atlas.emitTextStyled(ui.buf, &ui.len, lbl, x + outer_d + label_gap, ty, style, ui.currentClip());

        cur_y += row_h + row_gap;
    }

    const total_h = if (count == 0) 0.0 else (cur_y - y - row_gap);
    return .{ x, y, max_w, total_h };
}

/// Thin styled checkbox layered directly over a headless `burin.contracts.ToggleContract`.
pub fn checkboxContract(
    ui: *burin.kit.DrawBuilder,
    x: f32,
    y: f32,
    label: []const u8,
    contract: *const burin.contracts.ToggleContract,
    px_height: u16,
    node_id: u32,
) ![4]f32 {
    return checkbox(ui, x, y, label, contract.checked, px_height, contract.state, node_id);
}

/// Thin styled toggle switch layered directly over a headless `burin.contracts.ToggleContract`.
pub fn toggleSwitchContract(
    ui: *burin.kit.DrawBuilder,
    x: f32,
    y: f32,
    label: []const u8,
    contract: *const burin.contracts.ToggleContract,
    px_height: u16,
    node_id: u32,
) ![4]f32 {
    return toggleSwitch(ui, x, y, label, contract.checked, px_height, contract.state, node_id);
}

/// Thin styled vertical radio group layered directly over a headless `burin.contracts.RadioGroupContract`.
pub fn radioGroupContract(
    ui: *burin.kit.DrawBuilder,
    x: f32,
    y: f32,
    labels: []const []const u8,
    contract: *const burin.contracts.RadioGroupContract,
    px_height: u16,
    row_gap: f32,
    base_node_id: u32,
) ![4]f32 {
    const as_tabs: burin.contracts.TabsContract = .{
        .count = contract.count,
        .active_idx = contract.selected_idx,
        .focused_idx = if (contract.disabled) null else contract.focused_idx,
        .hovered_idx = if (contract.disabled) null else contract.hovered_idx,
    };
    return radioGroupImpl(ui, x, y, labels, &as_tabs, contract.disabled, px_height, row_gap, base_node_id);
}

test "blueprint toggles pass ui_verifier, hit-testing, and TabsContract transitions" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(burin.atlas.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    var buf: [256]burin.instance.Instance = @splat(.{});
    const dark = burin.theme.resolve(true);
    var ui = burin.kit.DrawBuilder.init(&buf, dark, ga);

    var cb_contract = burin.contracts.ToggleContract.init(true, false);
    cb_contract.state.focused = true;
    const cb_box = try checkboxContract(&ui, 16, 16, "Enable hardware acceleration", &cb_contract, 14, 400);
    try std.testing.expect(cb_box[2] > 40.0);

    var sw_contract = burin.contracts.ToggleContract.init(true, false);
    sw_contract.state.hovered = true;
    const sw_box = try toggleSwitchContract(&ui, 16, 52, "Live reload", &sw_contract, 14, 401);
    try std.testing.expect(sw_box[2] > 60.0);

    var radio = burin.contracts.TabsContract.init(3, 1);
    radio.focused_idx = 1;
    const opts = [_][]const u8{ "Balanced", "Performance", "Battery Saver" };
    const rg_box = try radioGroup(&ui, 16, 92, &opts, &radio, 14, 8.0, 410);
    try std.testing.expect(rg_box[3] > 60.0);

    const rep = burin.ui_verifier.verifyInstances(ui.slice(), 400.0, 220.0, dark.bg, 4.5);
    try std.testing.expect(rep.ok());

    // Clicking over trailing labels must hit the owning control ID rather than falling through.
    try std.testing.expectEqual(@as(?u32, 400), burin.hit_test.hitTestWidgetId(ui.slice(), cb_box[0] + cb_box[2] - 6.0, cb_box[1] + cb_box[3] * 0.5));
    try std.testing.expectEqual(@as(?u32, 401), burin.hit_test.hitTestWidgetId(ui.slice(), sw_box[0] + sw_box[2] - 6.0, sw_box[1] + sw_box[3] * 0.5));
    const third_row_hit = burin.hit_test.hitTestWidgetId(ui.slice(), rg_box[0] + 60.0, rg_box[1] + rg_box[3] - 6.0);
    try std.testing.expectEqual(@as(?u32, 412), third_row_hit);

    // TabsContract selection round-trip and count clamping when labels.len > contract.count.
    try std.testing.expect(radio.select(2));
    try std.testing.expectEqual(@as(usize, 2), radio.active_idx);

    var short_contract = burin.contracts.TabsContract.init(2, 0);
    var buf2: [128]burin.instance.Instance = @splat(.{});
    var ui2 = burin.kit.DrawBuilder.init(&buf2, dark, ga);
    const rg2 = try radioGroup(&ui2, 16, 16, &opts, &short_contract, 14, 8.0, 420);
    try std.testing.expect(rg2[3] < rg_box[3]);
    try std.testing.expectEqual(@as(?u32, null), burin.hit_test.hitTestWidgetId(ui2.slice(), 24.0, rg2[1] + rg2[3] + 10.0));

    // RadioGroupContract enabled and disabled painter parity
    var rg_contract = burin.contracts.RadioGroupContract.init(3, 1);
    rg_contract.setDisabled(true);
    var buf3: [128]burin.instance.Instance = @splat(.{});
    var ui3 = burin.kit.DrawBuilder.init(&buf3, dark, ga);
    const rg3 = try radioGroupContract(&ui3, 16, 16, &opts, &rg_contract, 14, 8.0, 430);
    try std.testing.expect(rg3[3] > 60.0);
    try std.testing.expectEqual(burin.kit.CursorKind.not_allowed, ui3.resolveCursor(24.0, 24.0));
}
