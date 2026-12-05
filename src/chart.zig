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
    /// Emits a single clip-bounded `Kind.shard` triangle covering the trapezoid
    /// `[clip_x0, clip_x1] x [top_line(x), base_y]` with analytical SDF anti-aliasing
    /// along the sloped top ridge `(x0, y0) -> (x1, y1)` and zero internal seam blending.
    fn emitTrapezoidFill(
        ui: *kit.DrawBuilder,
        x0: f32,
        y0: f32,
        x1: f32,
        y1: f32,
        base_y: f32,
        clip_x0: f32,
        clip_x1: f32,
        fill_color: theme.Color,
    ) !void {
        const clip_w = clip_x1 - clip_x0;
        if (clip_w <= 0.0) return;
        if (y0 >= base_y - 1e-4 and y1 >= base_y - 1e-4) return;

        const seg_dx = x1 - x0;
        const seg_dy = y1 - y0;
        const seg_len = @sqrt(seg_dx * seg_dx + seg_dy * seg_dy);
        if (seg_len <= 1e-4 or seg_dx <= 1e-4) return;

        // Unit tangent along the top edge and unit downward normal into the fill.
        const tx = seg_dx / seg_len;
        const ty = seg_dy / seg_len;
        const nx = -ty;
        const ny = tx;

        const slope = seg_dy / seg_dx;
        const y_at_c0 = y0 + (clip_x0 - x0) * slope;
        const y_at_c1 = y0 + (clip_x1 - x0) * slope;
        const top_y = @min(@min(y0, y1), @min(y_at_c0, y_at_c1)) - 1.5;
        const clip_h = base_y - top_y;
        if (clip_h <= 0.0) return;

        // Right-isosceles triangle whose top edge is collinear with (x0, y0)->(x1, y1)
        // and whose other two edges lie >3px outside the clip rectangle on every side.
        const mid_x = (x0 + x1) * 0.5;
        const mid_y = (y0 + y1) * 0.5;
        const span = @max(clip_w, seg_dx) + clip_h + 8.0;
        const half_base = span * 2.0;

        ui.pushClip(.{ clip_x0, top_y, clip_w, clip_h });
        defer ui.popClip();
        try ui.push(.{
            .rect = .{
                mid_x - tx * half_base,
                mid_y - ty * half_base,
                mid_x + tx * half_base,
                mid_y + ty * half_base,
            },
            .radii = .{
                mid_x + nx * half_base,
                mid_y + ny * half_base,
                0,
                0,
            },
            .fill_rgba = fill_color,
            .kind = @backingInt(instance.Kind.shard),
        });
    }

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

    /// Emits a smooth seamless filled area spectrum using clip-bounded `Kind.shard`
    /// trapezoids topped with anti-aliased `Kind.segment` ridge lines.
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
        const x_end = x + w;

        var i: usize = 0;
        while (i + 1 < values.len) : (i += 1) {
            const v0 = std.math.clamp(values[i], 0.0, 1.0);
            const v1 = std.math.clamp(values[i + 1], 0.0, 1.0);
            const x0 = x + (@as(f32, @floatFromInt(i)) / n_f) * w;
            const x1 = x + (@as(f32, @floatFromInt(i + 1)) / n_f) * w;
            const y0 = base_y - v0 * h;
            const y1 = base_y - v1 * h;

            // Snap internal vertical clip boundaries to integer coordinates so half-integer
            // pixel centers belong to exactly one trapezoid with zero gap and zero overlap.
            const clip_x0 = if (i == 0) x0 else std.math.clamp(@round(x0), x, x_end);
            const clip_x1 = if (i + 2 == values.len) x1 else std.math.clamp(@round(x1), x, x_end);
            try emitTrapezoidFill(ui, x0, y0, x1, y1, base_y, clip_x0, clip_x1, fill_color);

            try ui.push(.{
                .rect = .{ x0, y0, x1, y1 },
                .fill_rgba = stroke_color,
                .border_width = 1.6,
                .kind = @backingInt(instance.Kind.segment),
            });
        }
    }

    /// Emits back-to-front occluded 3D perspective waterfall ridges using clip-bounded `Kind.shard`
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
            const rx_end = rx + span_w;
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

                const clip_x0 = if (i == 0) x0 else std.math.clamp(@round(x0), rx, rx_end);
                const clip_x1 = if (i + 2 == slice.len) x1 else std.math.clamp(@round(x1), rx, rx_end);
                try emitTrapezoidFill(ui, x0, y0, x1, y1, base_y, clip_x0, clip_x1, occluder_color);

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
    try std.testing.expectEqual(@as(usize, 10), shards);
}

test "filledSpectrum and waterfallHistory render seamless interiors with zero diagonal or vertical AA seams" {
    const cpu_raster = @import("cpu_raster.zig");
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    const w: u32 = 48;
    const h: u32 = 48;
    const pixels = try gpa.alloc(u8, w * h * 4);
    defer gpa.free(pixels);
    var fb = cpu_raster.Framebuffer{ .width = w, .height = h, .pixels = pixels };

    var buf: [128]instance.Instance = @splat(.{});
    const dark = theme.resolve(true);

    // 1. Opaque white filledSpectrum over black with half-integer internal boundary (x1 = 20.5).
    var ui = kit.DrawBuilder.init(&buf, dark, ga);
    try ChartPainter.filledSpectrum(
        &ui,
        10,
        10,
        21,
        20,
        &.{ 1.0, 1.0, 1.0 },
        .{ 1.0, 1.0, 1.0, 1.0 },
        .{ 0.0, 0.0, 0.0, 0.0 },
    );
    cpu_raster.rasterize(&fb, ui.slice(), .{ 0.0, 0.0, 0.0, 1.0 });

    var py: u32 = 12;
    while (py < 29) : (py += 1) {
        var px: u32 = 11;
        while (px < 30) : (px += 1) {
            const off = (@as(usize, py) * w + px) * 4;
            try std.testing.expectEqual(@as(u8, 255), pixels[off + 0]);
            try std.testing.expectEqual(@as(u8, 255), pixels[off + 1]);
            try std.testing.expectEqual(@as(u8, 255), pixels[off + 2]);
            try std.testing.expectEqual(@as(u8, 255), pixels[off + 3]);
        }
    }

    // 2. Translucent filledSpectrum over black: uniform interior without double-blend stripes.
    ui = kit.DrawBuilder.init(&buf, dark, ga);
    try ChartPainter.filledSpectrum(
        &ui,
        10,
        10,
        21,
        20,
        &.{ 1.0, 1.0, 1.0 },
        .{ 1.0, 1.0, 1.0, 0.5 },
        .{ 0.0, 0.0, 0.0, 0.0 },
    );
    cpu_raster.rasterize(&fb, ui.slice(), .{ 0.0, 0.0, 0.0, 1.0 });

    const ref_r = pixels[(20 * w + 15) * 4];
    try std.testing.expect(ref_r >= 126 and ref_r <= 129);
    py = 12;
    while (py < 29) : (py += 1) {
        var px: u32 = 11;
        while (px < 30) : (px += 1) {
            const off = (@as(usize, py) * w + px) * 4;
            try std.testing.expectEqual(ref_r, pixels[off]);
        }
    }

    // 3. Opaque waterfallHistory occluder body: solid occlusion with zero internal seams.
    ui = kit.DrawBuilder.init(&buf, dark, ga);
    const r0 = [_]f32{ 1.0, 1.0, 1.0 };
    const rows = [_][]const f32{&r0};
    try ChartPainter.waterfallHistory(
        &ui,
        10,
        10,
        21,
        20,
        &rows,
        .{ 0.0, 0.0, 1.0, 1.0 },
        .{ 0.0, 0.0, 0.0, 0.0 },
        0.0,
        0.0,
    );
    cpu_raster.rasterize(&fb, ui.slice(), .{ 1.0, 0.0, 0.0, 1.0 });

    py = 12;
    while (py < 29) : (py += 1) {
        var px: u32 = 11;
        while (px < 30) : (px += 1) {
            const off = (@as(usize, py) * w + px) * 4;
            try std.testing.expectEqual(@as(u8, 0), pixels[off + 0]);
            try std.testing.expectEqual(@as(u8, 0), pixels[off + 1]);
            try std.testing.expectEqual(@as(u8, 255), pixels[off + 2]);
        }
    }
}

test "64-point filledSpectrum clips shard bounds in spatial grid, damage tracker, and WGSL vertex shader" {
    const spatial_grid = @import("spatial_grid.zig");
    const damage = @import("damage.zig");
    const shader_gen = @import("shader_gen.zig");
    const wgsl_eval = @import("wgsl_eval.zig");

    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    var values_a: [MAX_SERIES_POINTS]f32 = undefined;
    var values_b: [MAX_SERIES_POINTS]f32 = undefined;
    for (0..MAX_SERIES_POINTS) |i| {
        const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(MAX_SERIES_POINTS - 1));
        values_a[i] = 0.25 + 0.55 * @sin(t * std.math.pi);
        values_b[i] = values_a[i];
    }
    // Single-point edit in the middle of the spectrum.
    values_b[32] = 0.95;

    const dark = theme.resolve(true);
    var buf_a: [256]instance.Instance = @splat(.{});
    var ui_a = kit.DrawBuilder.init(&buf_a, dark, ga);
    try ChartPainter.filledSpectrum(&ui_a, 80, 80, 600, 300, &values_a, .{ 0.2, 0.7, 1.0, 0.5 }, dark.accent);

    var buf_b: [256]instance.Instance = @splat(.{});
    var ui_b = kit.DrawBuilder.init(&buf_b, dark, ga);
    try ChartPainter.filledSpectrum(&ui_b, 80, 80, 600, 300, &values_b, .{ 0.2, 0.7, 1.0, 0.5 }, dark.accent);

    // 1. SpatialGrid.build must succeed without BinOverflow on a 960x544 viewport.
    var grid = spatial_grid.SpatialGrid.init(960, 544);
    try grid.build(ui_a.slice());
    try std.testing.expect(grid.entry_count < 2048);

    // 2. Single-point edit must localize damage instead of marking the entire viewport dirty.
    var dt: damage.DamageTracker = .{};
    dt.diffInstances(ui_a.slice(), ui_b.slice(), 960.0, 544.0);
    try std.testing.expect(dt.damageRatio(960.0, 544.0) < 0.15);

    // 3. Emitted WGSL vertex shader must clamp clipped shard quads to clip_rect and match CPU raster.
    const cpu_raster = @import("cpu_raster.zig");
    const wgsl_buf = try gpa.alloc(u8, 32 * 1024);
    defer gpa.free(wgsl_buf);
    const wgsl_src = try shader_gen.emitToBuf(.native_wgsl, wgsl_buf);
    try std.testing.expect(std.mem.indexOf(u8, wgsl_src, "min_p = max(min_p, c0);") != null);
    try std.testing.expect(std.mem.indexOf(u8, wgsl_src, "max_p = max(min_p, min(max_p, c1));") != null);

    const prog = try gpa.create(wgsl_eval.WgslProgram);
    defer gpa.destroy(prog);
    try prog.parseInto(wgsl_src);

    var small_buf: [64]instance.Instance = @splat(.{});
    var small_ui = kit.DrawBuilder.init(&small_buf, dark, ga);
    try ChartPainter.filledSpectrum(&small_ui, 4, 4, 40, 24, &.{ 0.2, 0.9, 0.4, 0.7 }, .{ 0.2, 0.7, 1.0, 1.0 }, .{ 0, 0, 0, 0 });

    const rw: u32 = 48;
    const rh: u32 = 32;
    const cpu_px = try gpa.alloc(u8, rw * rh * 4);
    defer gpa.free(cpu_px);
    const gpu_px = try gpa.alloc(u8, rw * rh * 4);
    defer gpa.free(gpu_px);
    var cpu_fb = cpu_raster.Framebuffer{ .width = rw, .height = rh, .pixels = cpu_px };
    var gpu_fb = cpu_raster.Framebuffer{ .width = rw, .height = rh, .pixels = gpu_px };
    cpu_raster.rasterize(&cpu_fb, small_ui.slice(), .{ 0, 0, 0, 1 });
    try prog.rasterize(&gpu_fb, small_ui.slice(), .{ 0, 0, 0, 1 }, null, null);
    for (cpu_px, gpu_px) |c, g| {
        const diff = if (c > g) c - g else g - c;
        try std.testing.expect(diff <= 1);
    }
}
