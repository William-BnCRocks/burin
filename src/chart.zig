const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const theme = @import("theme.zig");
const atlas_mod = @import("atlas.zig");
const kit = @import("kit.zig");

pub const MAX_SERIES_POINTS: u32 = 64;

/// Zero-allocation SDF data-visualization primitives emitting 128-byte `Instance` records:
/// - `areaSparkline`: baseline-filled bar columns + anti-aliased capsule line + peak callout dot
/// - `barChart`: multi-column rounded bars with peak accent highlighting
/// - `ringChart`: multi-segment concentric radial progress rings
pub const ChartPainter = struct {
    pub fn areaSparkline(
        ui: *kit.DrawBuilder,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        values: []const f32,
        stroke_color: theme.Color,
        fill_color: theme.Color,
    ) !void {
        assert(values.len >= 2 and values.len <= MAX_SERIES_POINTS);
        assert(w > 4.0 and h > 4.0);

        const n_f = @as(f32, @floatFromInt(values.len - 1));
        const col_w = @max(2.0, (w / @as(f32, @floatFromInt(values.len))) - 1.5);
        var max_v: f32 = -1.0;
        var max_idx: usize = 0;

        // Vertical translucent area columns under each sample.
        var i: usize = 0;
        while (i < values.len) : (i += 1) {
            const v = std.math.clamp(values[i], 0.0, 1.0);
            if (v > max_v) {
                max_v = v;
                max_idx = i;
            }
            const px = x + (@as(f32, @floatFromInt(i)) / n_f) * (w - col_w);
            const col_h = @max(2.0, v * h);
            const py = y + h - col_h;
            try ui.push(.{
                .rect = .{ px, py, col_w, col_h },
                .radii = .{ 2, 2, 0, 0 },
                .fill_rgba = fill_color,
            });
        }

        // Anti-aliased capsule segments connecting consecutive samples.
        i = 0;
        while (i + 1 < values.len) : (i += 1) {
            const v0 = std.math.clamp(values[i], 0.0, 1.0);
            const v1 = std.math.clamp(values[i + 1], 0.0, 1.0);
            const x0 = x + (@as(f32, @floatFromInt(i)) / n_f) * w;
            const x1 = x + (@as(f32, @floatFromInt(i + 1)) / n_f) * w;
            const y0 = y + h - v0 * h;
            const y1 = y + h - v1 * h;
            try ui.push(.{
                .rect = .{ x0, y0, x1, y1 },
                .radii = .{ 2.2, 0, 0, 0 },
                .fill_rgba = stroke_color,
                .kind = @intFromEnum(instance.Kind.segment),
            });
        }

        // Peak marker dot.
        const pk_x = x + (@as(f32, @floatFromInt(max_idx)) / n_f) * w;
        const pk_y = y + h - std.math.clamp(max_v, 0.0, 1.0) * h;
        try ui.push(.{
            .rect = .{ pk_x - 4.0, pk_y - 4.0, 8.0, 8.0 },
            .radii = .{ 4, 4, 4, 4 },
            .fill_rgba = stroke_color,
            .border_rgba = .{ 1.0, 1.0, 1.0, 0.9 },
            .border_width = 1.5,
        });
    }

    pub fn barChart(
        ui: *kit.DrawBuilder,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        values: []const f32,
        base_color: theme.Color,
        peak_color: theme.Color,
    ) !void {
        assert(values.len >= 1 and values.len <= MAX_SERIES_POINTS);
        const gap: f32 = 4.0;
        const n_f = @as(f32, @floatFromInt(values.len));
        const total_gaps = if (values.len > 1) gap * (n_f - 1.0) else 0.0;
        const bar_w = @max(2.0, (w - total_gaps) / n_f);

        var i: usize = 0;
        while (i < values.len) : (i += 1) {
            const v = std.math.clamp(values[i], 0.0, 1.0);
            const bh = @max(3.0, v * h);
            const bx = x + @as(f32, @floatFromInt(i)) * (bar_w + gap);
            const by = y + h - bh;
            const col = if (v >= 0.80) peak_color else base_color;
            try ui.push(.{
                .rect = .{ bx, by, bar_w, bh },
                .radii = .{ 4, 4, 2, 2 },
                .fill_rgba = col,
            });
        }
    }

    pub fn concentricRings(
        ui: *kit.DrawBuilder,
        cx: f32,
        cy: f32,
        outer_radius: f32,
        thickness: f32,
        ratios: []const f32,
        colors: []const theme.Color,
    ) !void {
        assert(ratios.len == colors.len and ratios.len <= 8);
        var i: usize = 0;
        while (i < ratios.len) : (i += 1) {
            const r = outer_radius - @as(f32, @floatFromInt(i)) * (thickness + 4.0);
            if (r <= thickness) break;
            try ui.radialGauge(cx, cy, r, thickness, ratios[i], colors[i]);
        }
    }
};

test "chart painter emits area sparkline, bar chart, and concentric radial rings" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    var buf: [256]instance.Instance = @splat(.{});
    const dark = theme.resolve(true);
    var ui = kit.DrawBuilder.init(&buf, dark, ga);

    const series = [_]f32{ 0.25, 0.40, 0.65, 0.92, 0.55, 0.70 };
    try ChartPainter.areaSparkline(&ui, 10, 10, 180, 60, &series, dark.accent, .{ 0.2, 0.6, 1.0, 0.2 });
    try ChartPainter.barChart(&ui, 10, 80, 180, 50, &series, dark.accent, dark.success);
    try ChartPainter.concentricRings(
        &ui,
        260,
        60,
        36,
        5,
        &.{ 0.88, 0.64, 0.42 },
        &.{ dark.accent, dark.success, dark.text_primary },
    );

    try std.testing.expect(ui.slice().len >= 22);
}
