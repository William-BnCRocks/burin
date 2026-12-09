const std = @import("std");
const spring = @import("spring.zig");
const anim_timeline = @import("anim_timeline.zig");
const instance = @import("instance.zig");
const fx = @import("fx.zig");

/// Maximum number of tiles supported without heap allocation.
pub const MAX_TILES: usize = 256;

/// Errors returned when grid morph inputs violate capacity or viewport invariants.
pub const GridMorphError = error{
    TooManyTiles,
    OutputBufferTooSmall,
    InvalidViewport,
};

/// Editorial contact-sheet layout presets for deterministic tile choreography.
pub const LayoutPreset = enum(u8) {
    hero_1x1 = 0,
    split_3pane = 1,
    grid_3x2 = 2,
    grid_5x5 = 3,
    chromatic_mosaic = 4,
    pinpoint_collapse = 5,
};

fn isValidViewport(viewport_w: f32, viewport_h: f32) bool {
    return std.math.isFinite(viewport_w) and std.math.isFinite(viewport_h) and
        viewport_w >= 16.0 and viewport_h >= 16.0 and
        viewport_w <= 65_536.0 and viewport_h <= 65_536.0;
}

fn fillGrid(
    cols: usize,
    rows: usize,
    count: usize,
    stage_x: f32,
    stage_y: f32,
    stage_w: f32,
    stage_h: f32,
    gap: f32,
    out_rects: [][4]f32,
    out_alpha: []f32,
) void {
    const visible_cap = cols * rows;
    const cols_f: f32 = @floatFromInt(cols);
    const rows_f: f32 = @floatFromInt(rows);
    const eff_gap_x = if (cols > 1) @min(gap, (stage_w * 0.5) / @as(f32, @floatFromInt(cols - 1))) else 0.0;
    const eff_gap_y = if (rows > 1) @min(gap, (stage_h * 0.5) / @as(f32, @floatFromInt(rows - 1))) else 0.0;
    const total_gap_x = if (cols > 1) @as(f32, @floatFromInt(cols - 1)) * eff_gap_x else 0.0;
    const total_gap_y = if (rows > 1) @as(f32, @floatFromInt(rows - 1)) * eff_gap_y else 0.0;
    const cell_w = (stage_w - total_gap_x) / cols_f;
    const cell_h = (stage_h - total_gap_y) / rows_f;
    const cx = stage_x + stage_w * 0.5;
    const cy = stage_y + stage_h * 0.5;
    const hidden_sz = @min(12.0, @min(stage_w, stage_h));

    var i: usize = 0;
    while (i < count) : (i += 1) {
        if (i < visible_cap) {
            const c = i % cols;
            const r = i / cols;
            const x = stage_x + @as(f32, @floatFromInt(c)) * (cell_w + eff_gap_x);
            const y = stage_y + @as(f32, @floatFromInt(r)) * (cell_h + eff_gap_y);
            out_rects[i] = .{ x, y, cell_w, cell_h };
            out_alpha[i] = 1.0;
        } else {
            out_rects[i] = .{ cx - hidden_sz * 0.5, cy - hidden_sz * 0.5, hidden_sz, hidden_sz };
            out_alpha[i] = 0.0;
        }
    }
}

/// Computes deterministic target tile rectangles and opacities for `preset` without heap allocation.
pub fn computePresetLayout(
    preset: LayoutPreset,
    tile_count: usize,
    viewport_w: f32,
    viewport_h: f32,
    padding_px: f32,
    gap_px: f32,
    out_rects: [][4]f32,
    out_alpha: []f32,
) GridMorphError!void {
    if (tile_count > MAX_TILES) return error.TooManyTiles;
    if (out_rects.len < tile_count or out_alpha.len < tile_count) return error.OutputBufferTooSmall;
    if (!isValidViewport(viewport_w, viewport_h)) return error.InvalidViewport;
    if (tile_count == 0) return;

    const pad = if (std.math.isFinite(padding_px)) std.math.clamp(padding_px, 0.0, @min(viewport_w, viewport_h) * 0.25) else 0.0;
    const gap = if (std.math.isFinite(gap_px)) std.math.clamp(gap_px, 0.0, 64.0) else 0.0;
    const stage_x = pad;
    const stage_y = pad;
    const stage_w = @max(4.0, viewport_w - pad * 2.0);
    const stage_h = @max(4.0, viewport_h - pad * 2.0);
    const cx = viewport_w * 0.5;
    const cy = viewport_h * 0.5;

    switch (preset) {
        .hero_1x1 => {
            out_rects[0] = .{ stage_x, stage_y, stage_w, stage_h };
            out_alpha[0] = 1.0;
            const hidden_sz = @min(16.0, @min(stage_w, stage_h));
            var i: usize = 1;
            while (i < tile_count) : (i += 1) {
                out_rects[i] = .{ cx - hidden_sz * 0.5, cy - hidden_sz * 0.5, hidden_sz, hidden_sz };
                out_alpha[i] = 0.0;
            }
        },
        .split_3pane => {
            const gap_x = @min(gap, stage_w * 0.5);
            const gap_y = @min(gap, stage_h * 0.5);
            const left_w = (stage_w - gap_x) * 0.58;
            const right_w = (stage_w - gap_x) - left_w;
            const right_x = stage_x + left_w + gap_x;
            const half_h = (stage_h - gap_y) * 0.5;
            const hidden_sz = @min(12.0, @min(right_w, half_h));

            out_rects[0] = .{ stage_x, stage_y, left_w, stage_h };
            out_alpha[0] = 1.0;
            if (tile_count > 1) {
                out_rects[1] = .{ right_x, stage_y, right_w, half_h };
                out_alpha[1] = 1.0;
            }
            if (tile_count > 2) {
                out_rects[2] = .{ right_x, stage_y + half_h + gap_y, right_w, half_h };
                out_alpha[2] = 1.0;
            }
            var i: usize = 3;
            while (i < tile_count) : (i += 1) {
                out_rects[i] = .{
                    right_x + right_w * 0.5 - hidden_sz * 0.5,
                    stage_y + half_h + gap_y + half_h * 0.5 - hidden_sz * 0.5,
                    hidden_sz,
                    hidden_sz,
                };
                out_alpha[i] = 0.0;
            }
        },
        .grid_3x2 => fillGrid(3, 2, tile_count, stage_x, stage_y, stage_w, stage_h, gap, out_rects, out_alpha),
        .grid_5x5 => fillGrid(5, 5, tile_count, stage_x, stage_y, stage_w, stage_h, gap, out_rects, out_alpha),
        .chromatic_mosaic => {
            // Deterministic dense contact-sheet mosaic showing all active tiles cleanly inside the stage.
            var cols: usize = 1;
            while (cols * cols < tile_count) : (cols += 1) {}
            const rows: usize = (tile_count + cols - 1) / cols;
            fillGrid(cols, rows, tile_count, stage_x, stage_y, stage_w, stage_h, gap * 0.75, out_rects, out_alpha);
        },
        .pinpoint_collapse => {
            const pin_sz: f32 = @min(18.0, @min(stage_w, stage_h) * 0.12);
            const px = cx - pin_sz * 0.5;
            const py = cy - pin_sz * 0.5;
            var i: usize = 0;
            while (i < tile_count) : (i += 1) {
                out_rects[i] = .{ px, py, pin_sz, pin_sz };
                out_alpha[i] = if (i == 0) 1.0 else 0.0;
            }
        },
    }
}

/// Static-capacity contact-sheet layout morph engine driven by `SpringTrack`.
/// Zero heap allocations, bounded to `MAX_TILES` (256), with smooth mid-flight preset retargeting.
pub const GridMorph = struct {
    tile_count: usize = 0,
    preset: LayoutPreset = .grid_5x5,
    padding_px: f32 = 16.0,
    gap_px: f32 = 8.0,
    spring_cfg: spring.SpringConfig = .{
        .duration_s = 0.34,
        .bounce = 0.08,
        .settle_pos_eps = 0.002,
        .settle_vel_eps = 0.005,
    },
    progress: spring.SpringTrack = .{},
    start_rects: [MAX_TILES][4]f32 = @splat(.{ 0.0, 0.0, 0.0, 0.0 }),
    target_rects: [MAX_TILES][4]f32 = @splat(.{ 0.0, 0.0, 0.0, 0.0 }),
    current_rects: [MAX_TILES][4]f32 = @splat(.{ 0.0, 0.0, 0.0, 0.0 }),
    start_alpha: [MAX_TILES]f32 = @splat(0.0),
    target_alpha: [MAX_TILES]f32 = @splat(0.0),
    current_alpha: [MAX_TILES]f32 = @splat(0.0),

    pub fn init(
        tile_count: usize,
        initial_preset: LayoutPreset,
        viewport_w: f32,
        viewport_h: f32,
        padding_px: f32,
        gap_px: f32,
    ) GridMorphError!GridMorph {
        if (tile_count > MAX_TILES) return error.TooManyTiles;
        if (!isValidViewport(viewport_w, viewport_h)) return error.InvalidViewport;

        var morph: GridMorph = .{
            .tile_count = tile_count,
            .preset = initial_preset,
            .padding_px = padding_px,
            .gap_px = gap_px,
        };
        morph.progress = spring.SpringTrack.initSettled(1.0, morph.spring_cfg);

        try computePresetLayout(
            initial_preset,
            tile_count,
            viewport_w,
            viewport_h,
            padding_px,
            gap_px,
            morph.target_rects[0..tile_count],
            morph.target_alpha[0..tile_count],
        );
        if (tile_count > 0) {
            @memcpy(morph.start_rects[0..tile_count], morph.target_rects[0..tile_count]);
            @memcpy(morph.current_rects[0..tile_count], morph.target_rects[0..tile_count]);
            @memcpy(morph.start_alpha[0..tile_count], morph.target_alpha[0..tile_count]);
            @memcpy(morph.current_alpha[0..tile_count], morph.target_alpha[0..tile_count]);
        }
        return morph;
    }

    pub fn effectiveCount(self: *const GridMorph) usize {
        return @min(self.tile_count, MAX_TILES);
    }

    /// Retargets the tile choreography smoothly from its current interpolated state to `next_preset`.
    pub fn morphTo(self: *GridMorph, next_preset: LayoutPreset, viewport_w: f32, viewport_h: f32) GridMorphError!void {
        const count = self.effectiveCount();
        if (!isValidViewport(viewport_w, viewport_h)) return error.InvalidViewport;

        if (count > 0) {
            @memcpy(self.start_rects[0..count], self.current_rects[0..count]);
            @memcpy(self.start_alpha[0..count], self.current_alpha[0..count]);
        }

        try computePresetLayout(
            next_preset,
            count,
            viewport_w,
            viewport_h,
            self.padding_px,
            self.gap_px,
            self.target_rects[0..count],
            self.target_alpha[0..count],
        );
        self.preset = next_preset;

        // Restart normalized interpolation 0 -> 1 while preserving bounded forward momentum.
        const carried_vel = std.math.clamp(@abs(self.progress.velocity) * 0.35, 0.0, 2.5);
        self.progress = spring.SpringTrack.initSettled(0.0, self.spring_cfg);
        self.progress.velocity = carried_vel;
        self.progress.retarget(1.0, self.spring_cfg);
    }

    /// Advances the spring choreography by `dt_ns` nanoseconds.
    /// Returns `true` if the transition is still active.
    pub fn step(self: *GridMorph, dt_ns: u64) bool {
        if (!self.progress.active) return false;
        _ = self.progress.step(dt_ns);
        const count = self.effectiveCount();
        if (!self.progress.active) {
            if (count > 0) {
                @memcpy(self.current_rects[0..count], self.target_rects[0..count]);
                @memcpy(self.current_alpha[0..count], self.target_alpha[0..count]);
            }
            return false;
        }
        const t = std.math.clamp(self.progress.value, -0.15, 1.15);
        const alpha_t = std.math.clamp(self.progress.value, 0.0, 1.0);

        var i: usize = 0;
        while (i < count) : (i += 1) {
            const sr = self.start_rects[i];
            const tr = self.target_rects[i];
            self.current_rects[i] = .{
                sr[0] + (tr[0] - sr[0]) * t,
                sr[1] + (tr[1] - sr[1]) * t,
                @max(0.01, sr[2] + (tr[2] - sr[2]) * t),
                @max(0.01, sr[3] + (tr[3] - sr[3]) * t),
            };
            self.current_alpha[i] = std.math.clamp(
                self.start_alpha[i] + (self.target_alpha[i] - self.start_alpha[i]) * alpha_t,
                0.0,
                1.0,
            );
        }
        return true;
    }

    pub fn isSettled(self: *const GridMorph) bool {
        return !self.progress.active;
    }

    pub fn rects(self: *const GridMorph) []const [4]f32 {
        return self.current_rects[0..self.effectiveCount()];
    }

    pub fn alphas(self: *const GridMorph) []const f32 {
        return self.current_alpha[0..self.effectiveCount()];
    }

    /// Emits standard 128-byte `Instance` tiles transformed through `camera` into `out_instances`.
    /// Skips fully faded tiles (`alpha <= 0.01`). Returns the number of instances written.
    pub fn emitInstances(
        self: *const GridMorph,
        camera: fx.ViewportCamera,
        viewport_w: f32,
        viewport_h: f32,
        colors: []const [4]f32,
        z_base: u32,
        out_instances: []instance.Instance,
    ) usize {
        const count = self.effectiveCount();
        var written: usize = 0;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            if (written >= out_instances.len) break;
            const alpha = self.current_alpha[i];
            if (alpha <= 0.01) continue;

            const base_col: [4]f32 = if (colors.len > 0)
                colors[i % colors.len]
            else
                .{ 0.22, 0.54, 0.90, 1.0 };

            const r = self.current_rects[i];
            const corner = @min(10.0, @min(r[2], r[3]) * 0.16);
            const raw: instance.Instance = .{
                .rect = r,
                .radii = .{ corner, corner, corner, corner },
                .fill_rgba = .{ base_col[0], base_col[1], base_col[2], base_col[3] * alpha },
                .border_rgba = .{ 1.0, 1.0, 1.0, 0.26 * alpha },
                .border_width = 1.0,
                .z_order = z_base +| 1,
                .node_id = @intCast(i + 1),
            };
            out_instances[written] = camera.transformInstance(raw, viewport_w, viewport_h);
            written += 1;
        }
        return written;
    }
};

/// Timeline track IDs used by `CameraChoreography`.
pub const TRACK_CAMERA_TX: u32 = 1;
pub const TRACK_CAMERA_TY: u32 = 2;
pub const TRACK_CAMERA_SCALE: u32 = 3;
pub const TRACK_CAMERA_VIGNETTE: u32 = 4;

/// Deterministic timeline helper driving `ViewportCamera` pan, zoom, and vignette collapse.
pub const CameraChoreography = struct {
    timeline: anim_timeline.Timeline = .{},

    pub fn initZoomCollapse(duration_s: f32) error{ TracksFull, KeyframesFull }!CameraChoreography {
        var choreo: CameraChoreography = .{};
        const dur = if (std.math.isFinite(duration_s) and duration_s > 0.1) duration_s else 2.4;
        choreo.timeline.reset(dur, false);

        const tx = try choreo.timeline.addTrack(TRACK_CAMERA_TX);
        try tx.addKeyframe(0.0, 0.0, .linear);
        try tx.addKeyframe(dur * 0.45, 14.0, .cubic_in_out);
        try tx.addKeyframe(dur, 0.0, .expo_out);

        const ty = try choreo.timeline.addTrack(TRACK_CAMERA_TY);
        try ty.addKeyframe(0.0, 0.0, .linear);
        try ty.addKeyframe(dur * 0.45, -8.0, .cubic_in_out);
        try ty.addKeyframe(dur, 0.0, .expo_out);

        const sc = try choreo.timeline.addTrack(TRACK_CAMERA_SCALE);
        try sc.addKeyframe(0.0, 1.0, .linear);
        try sc.addKeyframe(dur * 0.55, 1.08, .cubic_in_out);
        try sc.addKeyframe(dur, 0.62, .expo_out);

        const vig = try choreo.timeline.addTrack(TRACK_CAMERA_VIGNETTE);
        try vig.addKeyframe(0.0, 0.0, .linear);
        try vig.addKeyframe(dur * 0.5, 0.18, .quad_out);
        try vig.addKeyframe(dur, 0.52, .cubic_in_out);

        return choreo;
    }

    pub fn advance(self: *CameraChoreography, dt_s: f32) void {
        if (!std.math.isFinite(dt_s) or dt_s < 0.0) return;
        self.timeline.advance(dt_s);
    }

    pub fn sampleCamera(self: *const CameraChoreography) fx.ViewportCamera {
        const cam: fx.ViewportCamera = .{
            .tx = self.timeline.sample(TRACK_CAMERA_TX),
            .ty = self.timeline.sample(TRACK_CAMERA_TY),
            .scale = self.timeline.sample(TRACK_CAMERA_SCALE),
            .vignette = self.timeline.sample(TRACK_CAMERA_VIGNETTE),
        };
        return cam.sanitized();
    }
};

test "computePresetLayout enforces unconditional bounds and non-overlapping grids" {
    var rects_buf: [25][4]f32 = undefined;
    var alpha_buf: [25]f32 = undefined;

    try std.testing.expectError(
        error.TooManyTiles,
        computePresetLayout(.grid_5x5, MAX_TILES + 1, 480.0, 320.0, 12.0, 8.0, &rects_buf, &alpha_buf),
    );
    try std.testing.expectError(
        error.OutputBufferTooSmall,
        computePresetLayout(.grid_5x5, 25, 480.0, 320.0, 12.0, 8.0, rects_buf[0..4], &alpha_buf),
    );
    try std.testing.expectError(
        error.InvalidViewport,
        computePresetLayout(.grid_5x5, 25, std.math.nan(f32), 320.0, 12.0, 8.0, &rects_buf, &alpha_buf),
    );

    const presets = [_]LayoutPreset{
        .hero_1x1,
        .split_3pane,
        .grid_3x2,
        .grid_5x5,
        .chromatic_mosaic,
        .pinpoint_collapse,
    };
    for (presets) |preset| {
        try computePresetLayout(preset, 25, 480.0, 320.0, 12.0, 6.0, &rects_buf, &alpha_buf);
        for (rects_buf, alpha_buf) |r, a| {
            try std.testing.expect(std.math.isFinite(r[0]) and std.math.isFinite(r[1]));
            try std.testing.expect(r[2] > 0.0 and r[3] > 0.0);
            try std.testing.expect(r[0] >= 0.0 and r[0] + r[2] <= 480.01);
            try std.testing.expect(r[1] >= 0.0 and r[1] + r[3] <= 320.01);
            try std.testing.expect(a >= 0.0 and a <= 1.0);
        }
    }

    // Verify grid_5x5 has 25 visible non-overlapping tiles.
    try computePresetLayout(.grid_5x5, 25, 480.0, 320.0, 12.0, 6.0, &rects_buf, &alpha_buf);
    for (0..25) |i| {
        try std.testing.expectEqual(@as(f32, 1.0), alpha_buf[i]);
        for (i + 1..25) |j| {
            const a = rects_buf[i];
            const b = rects_buf[j];
            const overlap_x = a[0] < b[0] + b[2] - 0.01 and b[0] < a[0] + a[2] - 0.01;
            const overlap_y = a[1] < b[1] + b[3] - 0.01 and b[1] < a[1] + a[3] - 0.01;
            try std.testing.expect(!(overlap_x and overlap_y));
        }
    }
}

test "GridMorph transitions smoothly across presets and emits camera-transformed instances" {
    var morph = try GridMorph.init(25, .hero_1x1, 480.0, 320.0, 12.0, 6.0);
    try std.testing.expect(morph.isSettled());

    try morph.morphTo(.grid_5x5, 480.0, 320.0);
    try std.testing.expect(!morph.isSettled());

    const frame_ns: u64 = 16_666_666;
    _ = morph.step(frame_ns);
    _ = morph.step(frame_ns);
    try std.testing.expect(morph.progress.velocity > 0.0);

    // Mid-flight retarget to chromatic_mosaic preserves bounded positive velocity.
    try morph.morphTo(.chromatic_mosaic, 480.0, 320.0);
    try std.testing.expect(morph.progress.velocity > 0.0);

    var steps: u32 = 0;
    while (steps < 300) : (steps += 1) {
        if (!morph.step(frame_ns)) break;
    }
    try std.testing.expect(morph.isSettled());

    var choreo = try CameraChoreography.initZoomCollapse(2.0);
    choreo.advance(2.0);
    const cam = choreo.sampleCamera();
    try std.testing.expectApproxEqAbs(@as(f32, 0.62), cam.scale, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 0.52), cam.vignette, 1e-3);

    var inst_buf: [32]instance.Instance = undefined;
    const written = morph.emitInstances(cam, 480.0, 320.0, &.{}, std.math.maxInt(u32), &inst_buf);
    try std.testing.expectEqual(@as(usize, 25), written);
    try std.testing.expectEqual(std.math.maxInt(u32), inst_buf[0].z_order);
}

test "small 16x16 viewport keeps all presets in bounds and step does not mutate settled pinpoint_collapse" {
    var rects_buf: [25][4]f32 = undefined;
    var alpha_buf: [25]f32 = undefined;
    const presets = [_]LayoutPreset{
        .hero_1x1,
        .split_3pane,
        .grid_3x2,
        .grid_5x5,
        .chromatic_mosaic,
        .pinpoint_collapse,
    };
    for (presets) |preset| {
        try computePresetLayout(preset, 25, 16.0, 16.0, 4.0, 8.0, &rects_buf, &alpha_buf);
        for (rects_buf) |r| {
            try std.testing.expect(r[2] > 0.0 and r[3] > 0.0);
            try std.testing.expect(r[0] >= 3.99 and r[0] + r[2] <= 12.01);
            try std.testing.expect(r[1] >= 3.99 and r[1] + r[3] <= 12.01);
        }
    }

    var morph = try GridMorph.init(4, .pinpoint_collapse, 16.0, 16.0, 4.0, 8.0);
    const before = morph.rects()[0];
    try std.testing.expect(!morph.step(0));
    try std.testing.expectEqual(before, morph.rects()[0]);
}
