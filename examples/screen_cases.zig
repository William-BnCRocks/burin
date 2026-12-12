const std = @import("std");
const burin = @import("burin");
const composer = @import("responsive_composer.zig");
const sweep = @import("screen_sweep.zig");
const fixed = @import("fixed_toolbar.zig");

const Surface = burin.a11y.ActionSurface;

// Only this application chooses to trade the heading for usable keyboard space.
pub fn render(input: composer.Inputs, scratch: *composer.Scratch, live: *Surface, atlas: ?*burin.atlas.GlyphAtlas) !composer.Result {
    return composer.render(input, scratch, live, atlas) catch |err| {
        if (err != error.NoLayoutSpace or input.policy != .prefer_inline or input.viewport.keyboard_inset == 0) return err;
        var recovery = input;
        recovery.policy = .compact_only;
        return composer.render(recovery, scratch, live, atlas);
    };
}

pub const width_cases = 621 * 4 * 2;
const widths = [_]u16{ 320, 360, 393, 480, 600, 840 };
const heights = [_]u16{ 568, 640, 760, 900 };
const text = [_]f32{ 1, 1.5, 2 };
const scales = [_]f32{ 1, 2, 2.625 };
const keys = [_]u16{ 0, 300 };
const labels = [_][]const u8{ "Send", "Enviar", "Envoyer" };
pub const extra_cases = widths.len * heights.len * text.len * scales.len * keys.len * labels.len;

fn take(index: *usize, values: anytype) @TypeOf(values[0]) {
    const value = values[index.* % values.len];
    index.* /= values.len;
    return value;
}

pub fn inputFor(index: usize) !composer.Inputs {
    if (index >= width_cases + extra_cases) return error.InvalidCase;
    if (index < width_cases) {
        const profile = index / (621 * 2);
        return .{ .long_label = index % 2 == 1, .viewport = .{
            .width_dp = @floatFromInt(280 + (index / 2) % 621),
            .height_dp = 760,
            .font_scale = if (profile >= 2) 2 else 1,
            .keyboard_inset = if (profile % 2 == 1) 300 else 0,
            .safe_area = .{ .top = 24, .bottom = 16 },
        } };
    }
    var ordinal = index - width_cases;
    const label = take(&ordinal, labels);
    const keyboard = take(&ordinal, keys);
    const scale = take(&ordinal, scales);
    const font = take(&ordinal, text);
    const height = take(&ordinal, heights);
    const width = take(&ordinal, widths);
    return .{ .send_label = label, .viewport = .{
        .width_dp = @floatFromInt(width),
        .height_dp = @floatFromInt(height),
        .font_scale = font,
        .scale_factor = scale,
        .keyboard_inset = @floatFromInt(keyboard),
        .safe_area = .{ .top = 24, .bottom = 16 },
    } };
}

pub fn checkExtra(alloc: std.mem.Allocator, only: ?usize) !void {
    const scratch = try alloc.create(composer.Scratch);
    defer alloc.destroy(scratch);
    var surface = Surface.init(1);
    var recoveries: usize = 0;
    const start = only orelse width_cases;
    const end = if (only != null) start + 1 else width_cases + extra_cases;
    for (start..end) |i| {
        const input = try inputFor(i);
        const vp = input.viewport;
        errdefer std.debug.print("replay --case {d} ({d}x{d}, text {d}, scale {d}, keyboard {d}, {s})\n", .{
            i, vp.width_dp, vp.height_dp, vp.font_scale, vp.scale_factor, vp.keyboard_inset, input.send_label.?,
        });
        surface.initInPlace(1);
        const frame = try render(input, scratch, &surface, null);
        try burin.screen_test.verify(vp, frame.instances, frame.clear_color, &surface);
        if (surface.count != 3 or surface.focused_action_id != 202 or
            !std.mem.eql(u8, surface.items[2].labelSlice(), input.send_label.?)) return error.UnexpectedControls;
        if (frame.variant == .compact) recoveries += 1;
    }
    if (only == null) std.debug.print("[screens] {d} additional cases, {d} compact recoveries\n", .{ extra_cases, recoveries });
}

pub fn run(alloc: std.mem.Allocator) ![8]sweep.Boundary {
    const boundaries = try sweep.run(alloc);
    try checkExtra(alloc, null);
    try fixed.sweepWidths();
    std.debug.print("[screens] fixed toolbar, 1242 viewports\n", .{});
    return boundaries;
}

test "single case replay includes insets and the last keyboard, text and label combination" {
    const w = try inputFor(width_cases - 1);
    try std.testing.expect(w.long_label);
    try std.testing.expectEqual(900, w.viewport.width_dp);
    try std.testing.expectEqual(300, w.viewport.keyboard_inset);
    const c = try inputFor(width_cases + extra_cases - 1);
    try std.testing.expectEqual(840, c.viewport.width_dp);
    try std.testing.expectEqual(900, c.viewport.height_dp);
    try std.testing.expectEqualStrings("Envoyer", c.send_label.?);
    try std.testing.expectError(error.InvalidCase, inputFor(width_cases + extra_cases));
}
