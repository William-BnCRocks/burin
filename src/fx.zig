const std = @import("std");
const assert = std.debug.assert;
const spring = @import("spring.zig");
const instance = @import("instance.zig");
const effect_ir = @import("effect_ir.zig");

/// Maximum number of dock items supported without heap allocation.
pub const MAX_DOCK_ITEMS: usize = 32;

/// Errors returned when dock magnification inputs violate allocation-free capacity bounds.
pub const DockError = error{
    TooManyItems,
    OutputBufferTooSmall,
};

/// Configuration for deterministic Gaussian neighbor magnification on a floating dock.
pub const DockMagnifyConfig = struct {
    /// Resting icon width and height in logical pixels.
    base_size: f32 = 44.0,
    /// Peak scale factor when the pointer is directly over an icon center (>= 1.0).
    max_scale: f32 = 1.65,
    /// Gaussian falloff standard deviation in logical pixels (> 0.0).
    sigma_px: f32 = 68.0,
    /// Horizontal spacing between adjacent icons in logical pixels (>= 0.0).
    gap_px: f32 = 10.0,
    /// Horizontal inner padding inside the dock capsule (>= 0.0).
    padding_x: f32 = 14.0,
    /// Vertical inner padding inside the dock capsule (>= 0.0).
    padding_y: f32 = 10.0,
    /// Maximum vertical lift applied at peak magnification (>= 0.0).
    lift_px: f32 = 10.0,
    /// Analytic spring parameters for velocity-preserving scale transitions.
    spring_cfg: spring.SpringConfig = .{
        .duration_s = 0.22,
        .bounce = 0.14,
        .settle_pos_eps = 0.002,
        .settle_vel_eps = 0.005,
    },

    pub fn assertValid(self: DockMagnifyConfig) void {
        assert(std.math.isFinite(self.base_size) and self.base_size > 0.0);
        assert(std.math.isFinite(self.max_scale) and self.max_scale >= 1.0 and self.max_scale <= 4.0);
        assert(std.math.isFinite(self.sigma_px) and self.sigma_px > 0.0);
        assert(std.math.isFinite(self.gap_px) and self.gap_px >= 0.0);
        assert(std.math.isFinite(self.padding_x) and self.padding_x >= 0.0);
        assert(std.math.isFinite(self.padding_y) and self.padding_y >= 0.0);
        assert(std.math.isFinite(self.lift_px) and self.lift_px >= 0.0);
        self.spring_cfg.assertValid();
    }
};

/// Result of evaluating resting/magnified target scales for a dock row.
pub const TargetScaleResult = struct {
    /// Expanded capsule width (including horizontal padding) for the target scales.
    total_width: f32 = 0.0,
    /// Resting capsule width at scale 1.0 (including horizontal padding).
    resting_width: f32 = 0.0,
    /// Index of the icon nearest the pointer when inside the active hover span.
    active_index: ?usize = null,
};

/// Pure, allocation-free Gaussian falloff helper for a horizontal delta `dx` (in logical pixels).
pub fn gaussianScale(dx: f32, config: DockMagnifyConfig) f32 {
    config.assertValid();
    if (!std.math.isFinite(dx) or config.max_scale <= 1.0) return 1.0;
    const z: f64 = @as(f64, dx) / @as(f64, config.sigma_px);
    const weight: f64 = @exp(-0.5 * z * z);
    const scale: f64 = 1.0 + (@as(f64, config.max_scale) - 1.0) * weight;
    return @floatCast(std.math.clamp(scale, 1.0, @as(f64, config.max_scale)));
}

/// Computes deterministic target icon scales and expanded capsule width for `count` items
/// centered around `center_x` given an optional pointer coordinate `pointer_x`.
/// Writes `count` target scales into `out_scales[0..count]` without heap allocation.
pub fn computeTargetScales(
    count: usize,
    center_x: f32,
    pointer_x: ?f32,
    config: DockMagnifyConfig,
    out_scales: []f32,
) DockError!TargetScaleResult {
    config.assertValid();
    if (count > MAX_DOCK_ITEMS) return error.TooManyItems;
    if (out_scales.len < count) return error.OutputBufferTooSmall;

    if (count == 0) {
        const w = config.padding_x * 2.0;
        return .{ .total_width = w, .resting_width = w, .active_index = null };
    }

    const n_f: f32 = @floatFromInt(count);
    const gaps_w: f32 = if (count > 1) @as(f32, @floatFromInt(count - 1)) * config.gap_px else 0.0;
    const resting_inner: f32 = n_f * config.base_size + gaps_w;
    const resting_width: f32 = resting_inner + config.padding_x * 2.0;

    if (!std.math.isFinite(center_x)) {
        @memset(out_scales[0..count], 1.0);
        return .{ .total_width = resting_width, .resting_width = resting_width, .active_index = null };
    }

    const start_x: f32 = center_x - resting_inner * 0.5;
    const step_x: f32 = config.base_size + config.gap_px;

    const ptr_opt: ?f32 = if (pointer_x) |px| (if (std.math.isFinite(px)) px else null) else null;

    var inner_sum: f32 = gaps_w;
    var best_idx: ?usize = null;
    var best_dist: f32 = std.math.inf(f32);
    const hover_reach: f32 = config.base_size * 0.75 + config.gap_px * 0.5;

    var i: usize = 0;
    while (i < count) : (i += 1) {
        const item_cx = start_x + config.base_size * 0.5 + @as(f32, @floatFromInt(i)) * step_x;
        const scale = if (ptr_opt) |px| blk: {
            const dx = item_cx - px;
            const adx = @abs(dx);
            if (adx <= hover_reach and adx < best_dist) {
                best_dist = adx;
                best_idx = i;
            }
            break :blk gaussianScale(dx, config);
        } else 1.0;

        out_scales[i] = scale;
        inner_sum += config.base_size * scale;
    }

    return .{
        .total_width = inner_sum + config.padding_x * 2.0,
        .resting_width = resting_width,
        .active_index = best_idx,
    };
}

/// Solved geometry for one dock icon at the current animation frame.
pub const DockItemLayout = struct {
    index: usize = 0,
    scale: f32 = 1.0,
    /// Bounding rectangle `[x, y, w, h]` in logical viewport pixels.
    rect: [4]f32 = .{ 0.0, 0.0, 0.0, 0.0 },
    /// Vertical lift above the resting icon baseline in logical pixels.
    lift: f32 = 0.0,
};

/// Solved geometry for the floating dock capsule and all icons.
pub const DockLayout = struct {
    /// Capsule bounding rectangle `[x, y, w, h]` in logical viewport pixels.
    capsule_rect: [4]f32 = .{ 0.0, 0.0, 0.0, 0.0 },
    item_count: usize = 0,
    items: [MAX_DOCK_ITEMS]DockItemLayout = @splat(.{}),
    hovered_index: ?usize = null,

    pub fn effectiveCount(self: *const DockLayout) usize {
        return @min(self.item_count, MAX_DOCK_ITEMS);
    }

    pub fn slice(self: *const DockLayout) []const DockItemLayout {
        return self.items[0..self.effectiveCount()];
    }
};

fn resolveHoveredFromItems(items: []const DockItemLayout, pointer_x: ?f32) ?usize {
    const px = pointer_x orelse return null;
    if (!std.math.isFinite(px) or items.len == 0) return null;

    // 1. Exact horizontal hit against solved magnified icon rectangles.
    for (items, 0..) |item, idx| {
        const left = item.rect[0];
        const right = left + item.rect[2];
        if (px >= left and px <= right) return idx;
    }

    // 2. Gap hit strictly between adjacent icons (no outer-edge overhang or ULP dead zone).
    if (items.len < 2) return null;
    var i: usize = 0;
    while (i + 1 < items.len) : (i += 1) {
        const right_i = items[i].rect[0] + items[i].rect[2];
        const left_next = items[i + 1].rect[0];
        if (px > right_i and px < left_next) {
            return if (px - right_i <= left_next - px) i else i + 1;
        }
    }
    return null;
}

/// Allocation-free, spring-driven Gaussian neighbor magnifier for floating docks.
/// Drives each icon scale through `burin.spring.SpringTrack` with velocity-preserving
/// retargeting and emits standard `burin.instance.Instance` primitives.
pub const DockMagnifier = struct {
    item_count: usize = 0,
    config: DockMagnifyConfig = .{},
    tracks: [MAX_DOCK_ITEMS]spring.SpringTrack = @splat(.{}),
    hovered_index: ?usize = null,
    pointer_x: ?f32 = null,
    last_center_x: f32 = 0.0,

    pub fn init(item_count: usize, config: DockMagnifyConfig) DockError!DockMagnifier {
        if (item_count > MAX_DOCK_ITEMS) return error.TooManyItems;
        config.assertValid();
        var mag: DockMagnifier = .{
            .item_count = item_count,
            .config = config,
            .hovered_index = null,
            .pointer_x = null,
            .last_center_x = 0.0,
        };
        var i: usize = 0;
        while (i < item_count) : (i += 1) {
            mag.tracks[i] = spring.SpringTrack.initSettled(1.0, config.spring_cfg);
        }
        return mag;
    }

    pub fn effectiveCount(self: *const DockMagnifier) usize {
        return @min(self.item_count, MAX_DOCK_ITEMS);
    }

    /// Updates magnification targets for `pointer_x` (or `null` when pointer leaves the dock).
    /// Existing per-icon spring velocities are preserved across retargeting, and
    /// `active_index` in the returned result matches the live solved `hovered_index`.
    pub fn setPointer(self: *DockMagnifier, center_x: f32, pointer_x: ?f32) TargetScaleResult {
        const count = self.effectiveCount();
        var targets: [MAX_DOCK_ITEMS]f32 = @splat(1.0);
        var res = computeTargetScales(
            count,
            center_x,
            pointer_x,
            self.config,
            targets[0..count],
        ) catch unreachable;

        if (!std.math.isFinite(center_x)) {
            self.pointer_x = null;
            self.hovered_index = null;
        } else {
            self.last_center_x = center_x;
            self.pointer_x = if (pointer_x) |px| (if (std.math.isFinite(px)) px else null) else null;
        }

        var i: usize = 0;
        while (i < count) : (i += 1) {
            self.tracks[i].retarget(targets[i], self.config.spring_cfg);
        }

        if (self.pointer_x != null) {
            const live_layout = self.solveLayout(self.last_center_x, 0.0);
            self.hovered_index = live_layout.hovered_index;
        } else {
            self.hovered_index = null;
        }
        res.active_index = self.hovered_index;
        return res;
    }

    /// Advances all per-icon spring tracks by `dt_ns` nanoseconds.
    /// Returns `true` if any track remains active after stepping.
    pub fn step(self: *DockMagnifier, dt_ns: u64) bool {
        const count = self.effectiveCount();
        var any_active = false;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            _ = self.tracks[i].step(dt_ns);
            if (self.tracks[i].active) any_active = true;
        }
        if (self.pointer_x != null) {
            const live_layout = self.solveLayout(self.last_center_x, 0.0);
            self.hovered_index = live_layout.hovered_index;
        } else {
            self.hovered_index = null;
        }
        return any_active;
    }

    pub fn isSettled(self: *const DockMagnifier) bool {
        const count = self.effectiveCount();
        var i: usize = 0;
        while (i < count) : (i += 1) {
            if (self.tracks[i].active) return false;
        }
        return true;
    }

    /// Solves the centered capsule rectangle and non-overlapping magnified icon rectangles
    /// anchored to `bottom_y` (bottom edge of the capsule in logical viewport pixels).
    /// Resolves `hovered_index` directly against the solved magnified item rectangles.
    pub fn solveLayout(self: *const DockMagnifier, center_x: f32, bottom_y: f32) DockLayout {
        self.config.assertValid();

        const count = self.effectiveCount();
        var layout: DockLayout = .{
            .item_count = count,
            .hovered_index = null,
        };

        if (!std.math.isFinite(center_x) or !std.math.isFinite(bottom_y)) {
            layout.item_count = 0;
            return layout;
        }

        const capsule_h = self.config.base_size + self.config.padding_y * 2.0;
        const capsule_y = bottom_y - capsule_h;

        if (count == 0) {
            const capsule_w = self.config.padding_x * 2.0;
            layout.capsule_rect = .{ center_x - capsule_w * 0.5, capsule_y, capsule_w, capsule_h };
            return layout;
        }

        const gaps_w: f32 = if (count > 1)
            @as(f32, @floatFromInt(count - 1)) * self.config.gap_px
        else
            0.0;

        var inner_w: f32 = gaps_w;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const s = std.math.clamp(self.tracks[i].value, 0.5, self.config.max_scale * 1.25);
            inner_w += self.config.base_size * s;
        }

        const capsule_w = inner_w + self.config.padding_x * 2.0;
        const capsule_x = center_x - capsule_w * 0.5;
        layout.capsule_rect = .{ capsule_x, capsule_y, capsule_w, capsule_h };

        const baseline_bottom = bottom_y - self.config.padding_y;
        const scale_span = @max(0.001, self.config.max_scale - 1.0);
        var cursor_x = capsule_x + self.config.padding_x;

        i = 0;
        while (i < count) : (i += 1) {
            const s = std.math.clamp(self.tracks[i].value, 0.5, self.config.max_scale * 1.25);
            const sz = self.config.base_size * s;
            const norm_boost = std.math.clamp((s - 1.0) / scale_span, 0.0, 1.0);
            const lift = norm_boost * self.config.lift_px;
            const item_y = baseline_bottom - sz - lift;

            layout.items[i] = .{
                .index = i,
                .scale = s,
                .rect = .{ cursor_x, item_y, sz, sz },
                .lift = lift,
            };
            cursor_x += sz + self.config.gap_px;
        }

        layout.hovered_index = resolveHoveredFromItems(
            layout.items[0..count],
            self.pointer_x,
        );

        return layout;
    }

    /// Emits standard `burin.instance.Instance` records for the dock capsule outline,
    /// magnified icon tiles, and optional active indicator dot.
    /// Returns the number of instances written into `out_instances`.
    pub fn emitInstances(
        self: *const DockMagnifier,
        layout: *const DockLayout,
        colors: []const [4]f32,
        z_base: u32,
        out_instances: []instance.Instance,
    ) usize {
        _ = self;
        var written: usize = 0;
        const count = layout.effectiveCount();

        // 1. Subtle specular capsule rim (the glass blur/refraction itself runs via MaterialPack/EffectRecipe).
        if (written < out_instances.len) {
            const cr = layout.capsule_rect;
            const pill_r = cr[3] * 0.48;
            out_instances[written] = .{
                .rect = cr,
                .radii = .{ pill_r, pill_r, pill_r, pill_r },
                .fill_rgba = .{ 0.12, 0.16, 0.24, 0.35 },
                .border_rgba = .{ 0.85, 0.92, 1.0, 0.45 },
                .border_width = 1.0,
                .z_order = z_base,
            };
            written += 1;
        }

        // 2. Standard Instance tiles for each dock item (monotonically non-decreasing z_order with saturation).
        for (layout.slice(), 0..) |item, idx| {
            if (written >= out_instances.len) break;
            const col: [4]f32 = if (idx < colors.len) colors[idx] else .{ 0.24, 0.56, 0.94, 1.0 };
            const r = item.rect[2] * 0.24;
            const is_hovered = if (layout.hovered_index) |hi| hi == idx else false;
            out_instances[written] = .{
                .rect = item.rect,
                .radii = .{ r, r, r, r },
                .fill_rgba = col,
                .border_rgba = if (is_hovered) .{ 1.0, 1.0, 1.0, 0.85 } else .{ 1.0, 1.0, 1.0, 0.28 },
                .border_width = if (is_hovered) 1.5 else 1.0,
                .z_order = z_base +| 2,
            };
            written += 1;
        }

        // 3. Active indicator pip below hovered icon (emitted after tiles to preserve non-decreasing z_order).
        if (layout.hovered_index) |hi| {
            if (hi < count and written < out_instances.len) {
                const item = layout.items[hi];
                const dot_sz: f32 = 4.0;
                const dot_x = item.rect[0] + (item.rect[2] - dot_sz) * 0.5;
                const dot_y = layout.capsule_rect[1] + layout.capsule_rect[3] - dot_sz - 2.0;
                out_instances[written] = .{
                    .rect = .{ dot_x, dot_y, dot_sz, dot_sz },
                    .radii = .{ 2.0, 2.0, 2.0, 2.0 },
                    .fill_rgba = .{ 0.94, 0.98, 1.0, 0.95 },
                    .z_order = z_base +| 3,
                };
                written += 1;
            }
        }

        return written;
    }
};

/// Resolution-independent 2D viewport camera transform (`tx`, `ty`, `scale`, `vignette`).
/// Keeps `src/instance.zig` and `shaders/uber.*` frozen by transforming rects and
/// `Instance` primitives on CPU before upload and emitting an optional `EffectRecipe.cameraVignette`.
pub const ViewportCamera = struct {
    /// Horizontal pan offset in logical viewport pixels.
    tx: f32 = 0.0,
    /// Vertical pan offset in logical viewport pixels.
    ty: f32 = 0.0,
    /// Uniform zoom scale around viewport center (`> 0.0`).
    scale: f32 = 1.0,
    /// Corner-darkening vignette strength in `[0.0, 1.0]`.
    vignette: f32 = 0.0,

    pub const identity: ViewportCamera = .{
        .tx = 0.0,
        .ty = 0.0,
        .scale = 1.0,
        .vignette = 0.0,
    };

    pub fn isIdentity(self: ViewportCamera) bool {
        return self.tx == 0.0 and self.ty == 0.0 and self.scale == 1.0 and self.vignette == 0.0;
    }

    pub fn assertValid(self: ViewportCamera) void {
        assert(std.math.isFinite(self.tx));
        assert(std.math.isFinite(self.ty));
        assert(std.math.isFinite(self.scale) and self.scale > 0.0);
        assert(std.math.isFinite(self.vignette) and self.vignette >= 0.0 and self.vignette <= 1.0);
    }

    /// Returns a sanitized copy with finite pan, positive clamped scale (`[0.01, 64.0]`),
    /// and clamped vignette (`[0.0, 1.0]`).
    pub fn sanitized(self: ViewportCamera) ViewportCamera {
        return .{
            .tx = if (std.math.isFinite(self.tx)) self.tx else 0.0,
            .ty = if (std.math.isFinite(self.ty)) self.ty else 0.0,
            .scale = if (std.math.isFinite(self.scale)) std.math.clamp(self.scale, 0.01, 64.0) else 1.0,
            .vignette = if (std.math.isFinite(self.vignette)) std.math.clamp(self.vignette, 0.0, 1.0) else 0.0,
        };
    }

    /// Returns the sanitized camera packed as `[tx, ty, scale, vignette]`.
    pub fn toUniform(self: ViewportCamera) [4]f32 {
        const cam = self.sanitized();
        return .{ cam.tx, cam.ty, cam.scale, cam.vignette };
    }

    /// Transforms a single logical 2D point `(x, y)` around the viewport center `(vp_w/2, vp_h/2)`.
    pub fn transformPoint(self: ViewportCamera, x: f32, y: f32, viewport_w: f32, viewport_h: f32) [2]f32 {
        const cam = self.sanitized();
        if (!std.math.isFinite(viewport_w) or !std.math.isFinite(viewport_h)) return .{ x, y };
        if (cam.tx == 0.0 and cam.ty == 0.0 and cam.scale == 1.0) return .{ x, y };
        const cx = viewport_w * 0.5;
        const cy = viewport_h * 0.5;
        return .{
            (x - cx) * cam.scale + cx + cam.tx,
            (y - cy) * cam.scale + cy + cam.ty,
        };
    }

    /// Transforms a logical `[x, y, w, h]` rectangle around the viewport center `(vp_w/2, vp_h/2)`.
    /// When the camera has no pan/zoom (`tx == 0`, `ty == 0`, `scale == 1`), returns `rect` bit-for-bit unchanged.
    pub fn transformRect(self: ViewportCamera, rect: [4]f32, viewport_w: f32, viewport_h: f32) [4]f32 {
        const cam = self.sanitized();
        if (!std.math.isFinite(viewport_w) or !std.math.isFinite(viewport_h)) return rect;
        if (cam.tx == 0.0 and cam.ty == 0.0 and cam.scale == 1.0) return rect;
        const cx = viewport_w * 0.5;
        const cy = viewport_h * 0.5;
        const x = (rect[0] - cx) * cam.scale + cx + cam.tx;
        const y = (rect[1] - cy) * cam.scale + cy + cam.ty;
        const w = rect[2] * cam.scale;
        const h = rect[3] * cam.scale;
        return .{ x, y, w, h };
    }

    /// Transforms one `Instance` into camera-space logical pixels using kind-aware geometry rules
    /// (preserving atlas/em UVs on glyphs/images, arc angles, and transforming segment/shard points).
    /// Identity pan/zoom is a bit-for-bit no-op; invalid camera fields are sanitized unconditionally.
    pub fn transformInstance(
        self: ViewportCamera,
        inst: instance.Instance,
        viewport_w: f32,
        viewport_h: f32,
    ) instance.Instance {
        const cam = self.sanitized();
        if (!std.math.isFinite(viewport_w) or !std.math.isFinite(viewport_h)) return inst;
        if (cam.tx == 0.0 and cam.ty == 0.0 and cam.scale == 1.0) return inst;
        const k = std.enums.fromInt(instance.Kind, inst.kind) orelse return inst;
        var out = inst;
        switch (k) {
            .rect, .backdrop_blur, .glow => {
                out.rect = cam.transformRect(inst.rect, viewport_w, viewport_h);
                out.radii = .{
                    inst.radii[0] * cam.scale,
                    inst.radii[1] * cam.scale,
                    inst.radii[2] * cam.scale,
                    inst.radii[3] * cam.scale,
                };
            },
            .glyph, .image, .bezier_glyph => {
                // Transform logical screen rect; preserve physical atlas UVs / em-space bounds in `radii`.
                out.rect = cam.transformRect(inst.rect, viewport_w, viewport_h);
            },
            .arc => {
                // rect = (cx, cy, radius, thickness); radii = (start_angle, sweep_angle, glow_radius, 0).
                const c = cam.transformPoint(inst.rect[0], inst.rect[1], viewport_w, viewport_h);
                out.rect = .{ c[0], c[1], inst.rect[2] * cam.scale, inst.rect[3] * cam.scale };
                out.radii[2] = inst.radii[2] * cam.scale;
            },
            .segment => {
                // rect = (x0, y0, x1, y1) endpoints in screen space.
                const p0 = cam.transformPoint(inst.rect[0], inst.rect[1], viewport_w, viewport_h);
                const p1 = cam.transformPoint(inst.rect[2], inst.rect[3], viewport_w, viewport_h);
                out.rect = .{ p0[0], p0[1], p1[0], p1[1] };
            },
            .shard => {
                // rect = (x0, y0, x1, y1), radii.xy = (x2, y2) triangle vertices in screen space.
                const p0 = cam.transformPoint(inst.rect[0], inst.rect[1], viewport_w, viewport_h);
                const p1 = cam.transformPoint(inst.rect[2], inst.rect[3], viewport_w, viewport_h);
                const p2 = cam.transformPoint(inst.radii[0], inst.radii[1], viewport_w, viewport_h);
                out.rect = .{ p0[0], p0[1], p1[0], p1[1] };
                out.radii = .{ p2[0], p2[1], inst.radii[2], inst.radii[3] };
            },
        }
        if (out.clipEnabled() or (inst.clip_rect[2] > 0.0 and inst.clip_rect[3] > 0.0)) {
            out.clip_rect = cam.transformRect(inst.clip_rect, viewport_w, viewport_h);
        }
        out.border_width = inst.border_width * cam.scale;
        out.shadow_blur = inst.shadow_blur * cam.scale;
        if (!out.gradientEnabled()) out.shadow_offset_x = inst.shadow_offset_x * cam.scale;
        if (!out.specularRimEnabled()) out.shadow_offset_y = inst.shadow_offset_y * cam.scale;
        return out;
    }

    /// Transforms a slice of `Instance` records in place. Identity pan/zoom is an immediate no-op.
    pub fn applyToInstances(
        self: ViewportCamera,
        instances: []instance.Instance,
        viewport_w: f32,
        viewport_h: f32,
    ) void {
        const cam = self.sanitized();
        if (!std.math.isFinite(viewport_w) or !std.math.isFinite(viewport_h)) return;
        if (cam.tx == 0.0 and cam.ty == 0.0 and cam.scale == 1.0) return;
        for (instances) |*inst| {
            inst.* = cam.transformInstance(inst.*, viewport_w, viewport_h);
        }
    }

    /// Returns a full-viewport `EffectRecipe.cameraVignette` when `vignette > 0.0`, or `null` when zero.
    pub fn vignetteRecipe(
        self: ViewportCamera,
        viewport_w: f32,
        viewport_h: f32,
        tint_rgb: [3]f32,
    ) error{InvalidEffectRecipe}!?effect_ir.EffectRecipe {
        const cam = self.sanitized();
        if (cam.vignette <= 0.0) return null;
        return try effect_ir.EffectRecipe.cameraVignette(
            .{ 0.0, 0.0, viewport_w, viewport_h },
            cam.vignette,
            tint_rgb,
        );
    }
};

test "gaussianScale is symmetric, peaks at center, and decays monotonically" {
    const cfg: DockMagnifyConfig = .{ .max_scale = 1.7, .sigma_px = 60.0 };
    const peak = gaussianScale(0.0, cfg);
    try std.testing.expectApproxEqAbs(@as(f32, 1.7), peak, 1e-5);

    const s_pos = gaussianScale(35.0, cfg);
    const s_neg = gaussianScale(-35.0, cfg);
    try std.testing.expectApproxEqAbs(s_pos, s_neg, 1e-6);
    try std.testing.expect(s_pos < peak and s_pos > 1.0);

    const s_far = gaussianScale(120.0, cfg);
    try std.testing.expect(s_far < s_pos and s_far >= 1.0);

    // Non-finite inputs safely fall back to 1.0.
    try std.testing.expectEqual(@as(f32, 1.0), gaussianScale(std.math.nan(f32), cfg));
}

test "computeTargetScales expands dock width on hover and identifies active icon" {
    const cfg: DockMagnifyConfig = .{
        .base_size = 40.0,
        .max_scale = 1.6,
        .sigma_px = 56.0,
        .gap_px = 8.0,
        .padding_x = 12.0,
    };
    var resting: [5]f32 = undefined;
    const rest_res = try computeTargetScales(5, 400.0, null, cfg, &resting);
    try std.testing.expectEqual(@as(?usize, null), rest_res.active_index);
    try std.testing.expectApproxEqAbs(rest_res.resting_width, rest_res.total_width, 1e-4);
    for (resting) |s| try std.testing.expectEqual(@as(f32, 1.0), s);

    var hovered: [5]f32 = undefined;
    const hover_res = try computeTargetScales(5, 400.0, 400.0, cfg, &hovered);
    try std.testing.expectEqual(@as(?usize, 2), hover_res.active_index);
    try std.testing.expect(hover_res.total_width > rest_res.resting_width + 20.0);
    try std.testing.expectApproxEqAbs(@as(f32, 1.6), hovered[2], 1e-5);
    try std.testing.expectApproxEqAbs(hovered[1], hovered[3], 1e-5);
    try std.testing.expect(hovered[2] > hovered[1] and hovered[1] > hovered[0]);
}

test "bounds checks and non-finite coordinates hold unconditionally across optimization modes" {
    const cfg: DockMagnifyConfig = .{};
    var small_buf: [2]f32 = undefined;
    try std.testing.expectError(error.TooManyItems, computeTargetScales(MAX_DOCK_ITEMS + 1, 400.0, null, cfg, &small_buf));
    try std.testing.expectError(error.OutputBufferTooSmall, computeTargetScales(4, 400.0, null, cfg, &small_buf));
    try std.testing.expectError(error.TooManyItems, DockMagnifier.init(MAX_DOCK_ITEMS + 1, cfg));

    // Non-finite center_x falls back cleanly to resting scales without UB.
    var scales: [3]f32 = undefined;
    const nan_res = try computeTargetScales(3, std.math.nan(f32), 100.0, cfg, &scales);
    try std.testing.expectEqual(@as(?usize, null), nan_res.active_index);
    for (scales) |s| try std.testing.expectEqual(@as(f32, 1.0), s);

    // Mutating item_count past MAX_DOCK_ITEMS on DockLayout/DockMagnifier stays safely clamped.
    var bad_layout: DockLayout = .{
        .item_count = MAX_DOCK_ITEMS + 9,
        .hovered_index = MAX_DOCK_ITEMS + 3,
    };
    try std.testing.expectEqual(MAX_DOCK_ITEMS, bad_layout.slice().len);

    var mag = try DockMagnifier.init(3, cfg);
    _ = mag.setPointer(std.math.inf(f32), 400.0);
    try std.testing.expectEqual(@as(?usize, null), mag.hovered_index);
    try std.testing.expectEqual(@as(?f32, null), mag.pointer_x);

    const bad_coord_layout = mag.solveLayout(std.math.nan(f32), 700.0);
    try std.testing.expectEqual(@as(usize, 0), bad_coord_layout.item_count);
    try std.testing.expectEqual(@as(?usize, null), bad_coord_layout.hovered_index);

    var inst_buf: [MAX_DOCK_ITEMS + 4]instance.Instance = undefined;
    const written = mag.emitInstances(&bad_layout, &.{}, 10, &inst_buf);
    // Capsule + MAX_DOCK_ITEMS tiles; OOB hovered_index must be ignored.
    try std.testing.expectEqual(MAX_DOCK_ITEMS + 1, written);
}

test "hovered_index tracks solved magnified item rects, interior gaps, and pointer leave" {
    const cfg: DockMagnifyConfig = .{};
    var mag = try DockMagnifier.init(7, cfg);

    // Pointer x=264 sits closer to resting item 0 (cx=238) than resting item 1 (cx=292),
    // but after magnification settles, x=264 falls inside solved item 1's rect.
    _ = mag.setPointer(400.0, 264.0);
    const frame_ns: u64 = 16_666_666;
    var steps: u32 = 0;
    while (steps < 240) : (steps += 1) {
        if (!mag.step(frame_ns)) break;
    }
    try std.testing.expect(mag.isSettled());

    const layout = mag.solveLayout(400.0, 700.0);
    const item1 = layout.items[1].rect;
    try std.testing.expect(264.0 >= item1[0] and 264.0 <= item1[0] + item1[2]);
    try std.testing.expectEqual(@as(?usize, 1), layout.hovered_index);
    try std.testing.expectEqual(@as(?usize, 1), mag.hovered_index);

    // Gap strictly between items 0 and 1 picks the closer edge; outer padding returns null.
    const item0 = layout.items[0].rect;
    const gap_near_0 = item0[0] + item0[2] + 2.0;
    const gap_near_1 = item1[0] - 2.0;
    try std.testing.expectEqual(@as(?usize, 0), resolveHoveredFromItems(layout.slice(), gap_near_0));
    try std.testing.expectEqual(@as(?usize, 1), resolveHoveredFromItems(layout.slice(), gap_near_1));
    try std.testing.expectEqual(@as(?usize, null), resolveHoveredFromItems(layout.slice(), item0[0] - 1.0));
    const last = layout.items[6].rect;
    try std.testing.expectEqual(@as(?usize, null), resolveHoveredFromItems(layout.slice(), last[0] + last[2] + 1.0));

    // Pointer leave clears hovered_index immediately and stays null across step().
    const leave_res = mag.setPointer(400.0, null);
    try std.testing.expectEqual(@as(?usize, null), leave_res.active_index);
    try std.testing.expectEqual(@as(?usize, null), mag.hovered_index);
    _ = mag.step(frame_ns);
    try std.testing.expectEqual(@as(?usize, null), mag.hovered_index);
    try std.testing.expectEqual(@as(?usize, null), mag.solveLayout(400.0, 700.0).hovered_index);
}

test "emitInstances saturates z_order safely near maxInt(u32)" {
    const cfg: DockMagnifyConfig = .{};
    var mag = try DockMagnifier.init(3, cfg);
    _ = mag.setPointer(400.0, 400.0);
    const layout = mag.solveLayout(400.0, 700.0);

    var inst_buf: [8]instance.Instance = undefined;
    const z_near_max: u32 = std.math.maxInt(u32) - 1;
    const count = mag.emitInstances(&layout, &.{}, z_near_max, &inst_buf);
    try std.testing.expectEqual(@as(usize, 5), count);
    try std.testing.expectEqual(z_near_max, inst_buf[0].z_order);
    try std.testing.expectEqual(std.math.maxInt(u32), inst_buf[1].z_order);
    try std.testing.expectEqual(std.math.maxInt(u32), inst_buf[4].z_order);
}

test "DockMagnifier retargets mid-flight preserving velocity and produces non-overlapping centered layout" {
    const cfg: DockMagnifyConfig = .{};
    var mag = try DockMagnifier.init(7, cfg);
    try std.testing.expect(mag.isSettled());

    // Hover item 1 (left of center).
    const r1 = mag.setPointer(640.0, 520.0);
    try std.testing.expect(r1.active_index != null);
    try std.testing.expect(!mag.isSettled());

    const frame_ns: u64 = 16_666_666;
    _ = mag.step(frame_ns);
    _ = mag.step(frame_ns);

    const active_idx = r1.active_index.?;
    const vel_before = mag.tracks[active_idx].velocity;
    try std.testing.expect(vel_before > 0.0);

    // Mid-flight retarget to right side of dock: velocity on prior icon must be preserved.
    _ = mag.setPointer(640.0, 760.0);
    try std.testing.expectEqual(vel_before, mag.tracks[active_idx].velocity);

    // Step until settled and verify layout invariants.
    var steps: u32 = 0;
    while (steps < 240) : (steps += 1) {
        if (!mag.step(frame_ns)) break;
    }
    try std.testing.expect(mag.isSettled());

    const layout = mag.solveLayout(640.0, 700.0);
    try std.testing.expectEqual(@as(usize, 7), layout.item_count);

    // Capsule is horizontally centered around 640.0.
    const cap_cx = layout.capsule_rect[0] + layout.capsule_rect[2] * 0.5;
    try std.testing.expectApproxEqAbs(@as(f32, 640.0), cap_cx, 1e-3);

    // Adjacent icons never overlap and maintain exact gap_px spacing.
    var i: usize = 0;
    while (i + 1 < layout.item_count) : (i += 1) {
        const right_edge = layout.items[i].rect[0] + layout.items[i].rect[2];
        const next_left = layout.items[i + 1].rect[0];
        try std.testing.expectApproxEqAbs(cfg.gap_px, next_left - right_edge, 1e-3);
    }

    // Standard Instance emission works without widening Instance.
    var inst_buf: [16]instance.Instance = undefined;
    const colors = [_][4]f32{
        .{ 0.2, 0.5, 0.95, 1.0 },
        .{ 0.3, 0.8, 0.55, 1.0 },
    };
    const count = mag.emitInstances(&layout, &colors, 20, &inst_buf);
    try std.testing.expect(count >= 8);
}

test "ViewportCamera identity is a bit-for-bit no-op on rects and instances" {
    const cam = ViewportCamera.identity;
    try std.testing.expect(cam.isIdentity());
    try std.testing.expectEqual([4]f32{ 0.0, 0.0, 1.0, 0.0 }, cam.toUniform());
    try std.testing.expect((try cam.vignetteRecipe(1280.0, 720.0, .{ 0.0, 0.0, 0.0 })) == null);

    const orig: instance.Instance = .{
        .rect = .{ 120.5, 84.25, 320.0, 180.0 },
        .radii = .{ 12.0, 12.0, 12.0, 12.0 },
        .border_width = 1.5,
        .clip_rect = .{ 100.0, 60.0, 400.0, 300.0 },
    };
    const after = cam.transformInstance(orig, 1280.0, 720.0);
    try std.testing.expectEqual(orig, after);
}

test "ViewportCamera scales around viewport center, pans, and emits vignette recipe" {
    const cam: ViewportCamera = .{
        .tx = 40.0,
        .ty = -20.0,
        .scale = 2.0,
        .vignette = 0.45,
    };
    // Centered rect (540, 260, 200, 200) on 1280x720 has center (640, 360).
    // At scale 2.0 around center -> (440, 160, 400, 400), plus pan (+40, -20) -> (480, 140, 400, 400).
    const r = cam.transformRect(.{ 540.0, 260.0, 200.0, 200.0 }, 1280.0, 720.0);
    try std.testing.expectApproxEqAbs(@as(f32, 480.0), r[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 140.0), r[1], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 400.0), r[2], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 400.0), r[3], 1e-4);

    var insts = [_]instance.Instance{.{
        .rect = .{ 540.0, 260.0, 200.0, 200.0 },
        .radii = .{ 8.0, 8.0, 8.0, 8.0 },
        .border_width = 1.0,
    }};
    cam.applyToInstances(&insts, 1280.0, 720.0);
    try std.testing.expectApproxEqAbs(@as(f32, 16.0), insts[0].radii[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), insts[0].border_width, 1e-4);

    const vig = (try cam.vignetteRecipe(1280.0, 720.0, .{ 0.02, 0.03, 0.05 })).?;
    try std.testing.expect(vig.isValid());
    try std.testing.expectEqual(effect_ir.OpKind.vignette, vig.ops[0].kind);
    try std.testing.expectApproxEqAbs(@as(f32, 0.45), vig.ops[0].p0, 1e-6);
}

test "ViewportCamera preserves kind-specific fields across non-rect primitives and scales shadows" {
    const cam: ViewportCamera = .{ .tx = 10.0, .ty = -5.0, .scale = 2.0, .vignette = 0.25 };
    const vw: f32 = 200.0;
    const vh: f32 = 100.0;

    // .glyph preserves atlas UV coordinates in radii.
    const glyph: instance.Instance = .{
        .kind = @backingInt(instance.Kind.glyph),
        .rect = .{ 100.0, 50.0, 12.0, 16.0 },
        .radii = .{ 32.0, 48.0, 44.0, 64.0 },
    };
    const tg = cam.transformInstance(glyph, vw, vh);
    try std.testing.expectEqual(glyph.radii, tg.radii);
    try std.testing.expectApproxEqAbs(@as(f32, 110.0), tg.rect[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 24.0), tg.rect[2], 1e-4);

    // .image preserves atlas UV coordinates in radii and scales corner radius in shadow_offset_x.
    const img: instance.Instance = .{
        .kind = @backingInt(instance.Kind.image),
        .rect = .{ 90.0, 40.0, 20.0, 20.0 },
        .radii = .{ 0.0, 0.0, 64.0, 64.0 },
        .shadow_offset_x = 6.0,
        .shadow_blur = 4.0,
    };
    const ti = cam.transformInstance(img, vw, vh);
    try std.testing.expectEqual(img.radii, ti.radii);
    try std.testing.expectApproxEqAbs(@as(f32, 12.0), ti.shadow_offset_x, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 8.0), ti.shadow_blur, 1e-4);

    // .arc transforms center as point, scales radius/thickness/glow, preserves start/sweep angles.
    const arc: instance.Instance = .{
        .kind = @backingInt(instance.Kind.arc),
        .rect = .{ 100.0, 50.0, 20.0, 4.0 },
        .radii = .{ 0.5, 2.2, 6.0, 0.0 },
    };
    const ta = cam.transformInstance(arc, vw, vh);
    try std.testing.expectApproxEqAbs(@as(f32, 110.0), ta.rect[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 45.0), ta.rect[1], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 40.0), ta.rect[2], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 8.0), ta.rect[3], 1e-4);
    try std.testing.expectEqual(@as(f32, 0.5), ta.radii[0]);
    try std.testing.expectEqual(@as(f32, 2.2), ta.radii[1]);
    try std.testing.expectApproxEqAbs(@as(f32, 12.0), ta.radii[2], 1e-4);

    // .segment transforms both endpoints as points and scales border_width/shadow_blur.
    const seg: instance.Instance = .{
        .kind = @backingInt(instance.Kind.segment),
        .rect = .{ 100.0, 50.0, 110.0, 60.0 },
        .border_width = 2.0,
        .shadow_blur = 3.0,
    };
    const ts = cam.transformInstance(seg, vw, vh);
    try std.testing.expectApproxEqAbs(@as(f32, 110.0), ts.rect[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 45.0), ts.rect[1], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 130.0), ts.rect[2], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 65.0), ts.rect[3], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 4.0), ts.border_width, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 6.0), ts.shadow_blur, 1e-4);

    // .shard transforms all 3 triangle vertices as points.
    const shard: instance.Instance = .{
        .kind = @backingInt(instance.Kind.shard),
        .rect = .{ 100.0, 50.0, 110.0, 50.0 },
        .radii = .{ 105.0, 60.0, 0.0, 0.0 },
    };
    const tsh = cam.transformInstance(shard, vw, vh);
    try std.testing.expectApproxEqAbs(@as(f32, 110.0), tsh.rect[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 45.0), tsh.rect[1], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 130.0), tsh.rect[2], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 45.0), tsh.rect[3], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 120.0), tsh.radii[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 65.0), tsh.radii[1], 1e-4);

    // .rect with FLAG_GRADIENT / FLAG_SPECULAR_RIM preserves angle & rim strength in shadow_offset_x/y.
    const grad_rect: instance.Instance = .{
        .rect = .{ 90.0, 40.0, 20.0, 20.0 },
        .flags = instance.Instance.FLAG_GRADIENT | instance.Instance.FLAG_SPECULAR_RIM,
        .shadow_offset_x = 1.57,
        .shadow_offset_y = 0.65,
    };
    const tgr = cam.transformInstance(grad_rect, vw, vh);
    try std.testing.expectEqual(@as(f32, 1.57), tgr.shadow_offset_x);
    try std.testing.expectEqual(@as(f32, 0.65), tgr.shadow_offset_y);
}

test "ViewportCamera sanitizes invalid inputs unconditionally without UB across optimization modes" {
    const bad: ViewportCamera = .{
        .tx = std.math.nan(f32),
        .ty = std.math.inf(f32),
        .scale = -1.0,
        .vignette = 5.0,
    };
    const u = bad.toUniform();
    try std.testing.expectEqual(@as(f32, 0.0), u[0]);
    try std.testing.expectEqual(@as(f32, 0.0), u[1]);
    try std.testing.expectApproxEqAbs(@as(f32, 0.01), u[2], 1e-6);
    try std.testing.expectEqual(@as(f32, 1.0), u[3]);

    var insts = [_]instance.Instance{.{ .rect = .{ 10.0, 10.0, 40.0, 40.0 } }};
    bad.applyToInstances(&insts, 200.0, 100.0);
    for (insts[0].rect) |v| try std.testing.expect(std.math.isFinite(v));

    const vig = (try bad.vignetteRecipe(200.0, 100.0, .{ 0.0, 0.0, 0.0 })).?;
    try std.testing.expect(vig.isValid());
    try std.testing.expectEqual(@as(f32, 1.0), vig.ops[0].p0);
}
