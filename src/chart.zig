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
                .kind = @backingInt(instance.Kind.segment),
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

    /// Emits a smooth diagonal-triangulated filled area spectrum using `Kind.shard`
    /// topped with anti-aliased `Kind.segment` ridge lines.
    pub fn filledSpectrum(
        ui: *kit.DrawBuilder,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        values: []const f32,
        fill_color: theme.Color,
        stroke_color: theme.Color,
    ) !void {
        assert(values.len >= 2 and values.len <= MAX_SERIES_POINTS);
        assert(w > 4.0 and h > 4.0);

        const n_f = @as(f32, @floatFromInt(values.len - 1));
        const base_y = y + h;

        var i: usize = 0;
        while (i + 1 < values.len) : (i += 1) {
            const v0 = std.math.clamp(values[i], 0.0, 1.0);
            const v1 = std.math.clamp(values[i + 1], 0.0, 1.0);
            const x0 = x + (@as(f32, @floatFromInt(i)) / n_f) * w;
            const x1 = x + (@as(f32, @floatFromInt(i + 1)) / n_f) * w;
            const y0 = base_y - v0 * h;
            const y1 = base_y - v1 * h;

            // Lower-left and upper-right triangles covering the trapezoid under [x0, x1].
            try ui.push(.{
                .rect = .{ x0, base_y, x1, base_y },
                .radii = .{ x0, y0, 0, 0 },
                .fill_rgba = fill_color,
                .kind = @backingInt(instance.Kind.shard),
            });
            try ui.push(.{
                .rect = .{ x1, base_y, x1, y1 },
                .radii = .{ x0, y0, 0, 0 },
                .fill_rgba = fill_color,
                .kind = @backingInt(instance.Kind.shard),
            });
            try ui.push(.{
                .rect = .{ x0, y0, x1, y1 },
                .fill_rgba = stroke_color,
                .border_width = 1.6,
                .kind = @backingInt(instance.Kind.segment),
            });
        }
    }

    /// Emits back-to-front occluded 3D perspective waterfall ridges using `Kind.shard`
    /// opaque/translucent occluder bodies and `Kind.segment` bright ridge highlights.
    pub fn waterfallHistory(
        ui: *kit.DrawBuilder,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        rows: []const []const f32,
        occluder_color: theme.Color,
        ridge_color: theme.Color,
        depth_tilt_x: f32,
        depth_step_y: f32,
    ) !void {
        assert(rows.len >= 1 and rows.len <= 16);
        assert(w > 8.0 and h > 8.0);

        const row_count_f = @as(f32, @floatFromInt(rows.len));
        const max_tilt = @abs(depth_tilt_x) * (row_count_f - 1.0);
        const span_w = @max(8.0, w - max_tilt);
        const total_depth_y = depth_step_y * (row_count_f - 1.0);
        const ridge_h = @max(8.0, h - total_depth_y);

        // Paint back-to-front (index 0 = farthest back, rows.len - 1 = nearest foreground).
        for (rows, 0..) |slice, r_idx| {
            if (slice.len < 2 or slice.len > MAX_SERIES_POINTS) continue;
            const depth_f = @as(f32, @floatFromInt(r_idx));
            const rx = x + depth_f * depth_tilt_x;
            const base_y = y + ridge_h + depth_f * depth_step_y;
            const n_f = @as(f32, @floatFromInt(slice.len - 1));
            const alpha_fade = 0.35 + 0.65 * ((depth_f + 1.0) / row_count_f);
            const rcol: theme.Color = .{
                ridge_color[0],
                ridge_color[1],
                ridge_color[2],
                std.math.clamp(ridge_color[3] * alpha_fade, 0.0, 1.0),
            };

            var i: usize = 0;
            while (i + 1 < slice.len) : (i += 1) {
                const v0 = std.math.clamp(slice[i], 0.0, 1.0);
                const v1 = std.math.clamp(slice[i + 1], 0.0, 1.0);
                const x0 = rx + (@as(f32, @floatFromInt(i)) / n_f) * span_w;
                const x1 = rx + (@as(f32, @floatFromInt(i + 1)) / n_f) * span_w;
                const y0 = base_y - v0 * ridge_h;
                const y1 = base_y - v1 * ridge_h;

                try ui.push(.{
                    .rect = .{ x0, base_y, x1, base_y },
                    .radii = .{ x0, y0, 0, 0 },
                    .fill_rgba = occluder_color,
                    .kind = @backingInt(instance.Kind.shard),
                });
                try ui.push(.{
                    .rect = .{ x1, base_y, x1, y1 },
                    .radii = .{ x0, y0, 0, 0 },
                    .fill_rgba = occluder_color,
                    .kind = @backingInt(instance.Kind.shard),
                });
                try ui.push(.{
                    .rect = .{ x0, y0, x1, y1 },
                    .fill_rgba = rcol,
                    .border_width = 1.4,
                    .kind = @backingInt(instance.Kind.segment),
                });
            }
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

test "chart painter emits Kind.shard filledSpectrum and occluded waterfallHistory" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    var buf: [512]instance.Instance = @splat(.{});
    const dark = theme.resolve(true);
    var ui = kit.DrawBuilder.init(&buf, dark, ga);

    const spec = [_]f32{ 0.1, 0.45, 0.82, 0.60, 0.25 };
    try ChartPainter.filledSpectrum(&ui, 10, 10, 200, 80, &spec, .{ 0.9, 0.5, 0.2, 0.25 }, dark.accent);

    const r0 = [_]f32{ 0.2, 0.6, 0.4, 0.2 };
    const r1 = [_]f32{ 0.1, 0.3, 0.9, 0.5 };
    const rows = [_][]const f32{ &r0, &r1 };
    try ChartPainter.waterfallHistory(&ui, 10, 100, 200, 90, &rows, .{ 0.08, 0.09, 0.11, 1.0 }, dark.text_primary, 6.0, 10.0);

    var shards: usize = 0;
    for (ui.slice()) |inst| {
        if (inst.kind == @backingInt(instance.Kind.shard)) shards += 1;
    }
    try std.testing.expectEqual(@as(usize, 20), shards);
}
