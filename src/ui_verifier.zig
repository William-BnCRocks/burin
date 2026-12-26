//! Headless UI invariant, geometric overlap (text-over-line / text-over-border / text-over-text),
//! composited WCAG 2.1 contrast, non-vacuous content density, structured diagnostics,
//! machine-readable layout dump, cursor, and randomized fuzz verifier.
//! Runs deterministically with zero heap allocations on any `Instance` stream + `Framebuffer`.

const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const theme = @import("theme.zig");
const kit = @import("kit.zig");
const atlas_mod = @import("atlas.zig");
const image_atlas_mod = @import("image_atlas.zig");
const cpu_raster = @import("cpu_raster.zig");
const a11y = @import("a11y.zig");
const mobile = @import("mobile.zig");

pub const MAX_DIAGNOSTICS: usize = 32;

pub const ViolationKind = enum(u8) {
    bounds = 0,
    clip = 1,
    contrast = 2,
    text_border_overlap = 3,
    text_segment_overlap = 4,
    text_text_overlap = 5,
    low_glyph_count = 6,
    excessive_empty_area = 7,
    low_cursor_coverage = 8,

    pub fn name(self: ViolationKind) []const u8 {
        return switch (self) {
            .bounds => "bounds",
            .clip => "clip",
            .contrast => "contrast",
            .text_border_overlap => "text_border_overlap",
            .text_segment_overlap => "text_segment_overlap",
            .text_text_overlap => "text_text_overlap",
            .low_glyph_count => "low_glyph_count",
            .excessive_empty_area => "excessive_empty_area",
            .low_cursor_coverage => "low_cursor_coverage",
        };
    }
};

/// Structured failure diagnostic identifying the exact instance index, colliding peer index,
/// bounding rectangle, and measured vs. required threshold (e.g. contrast ratio or density).
pub const Violation = struct {
    kind: ViolationKind = .bounds,
    instance_index: u32 = 0,
    other_index: u32 = 0,
    node_id: u32 = 0,
    rect: [4]f32 = .{ 0, 0, 0, 0 },
    measured: f32 = 0.0,
    required: f32 = 0.0,
};

/// Opt-in / configurable quality gates preventing vacuous `VerifyReport.ok()` passes on
/// blank screens, textless wireframes, or non-interactive stubs.
pub const DensityPolicy = struct {
    /// Minimum required visible glyphs (`0` disables the glyph-count gate).
    min_glyphs: u32 = 1,
    /// Maximum allowed fraction `[0.0, 1.0]` of the viewport left uncovered by non-background UI primitives.
    max_empty_area_ratio: f32 = 0.95,
    /// Minimum required interactive cursor regions (`0` disables the cursor gate).
    min_cursor_regions: u16 = 0,
    /// Actual cursor region count from `kit.DrawBuilder.cursor_count`.
    cursor_count: u16 = 0,
};

pub const VerifyReport = struct {
    checked_instances: u32 = 0,
    checked_glyphs: u32 = 0,
    clip_violations: u32 = 0,
    bounds_violations: u32 = 0,
    contrast_violations: u32 = 0,
    text_border_overlaps: u32 = 0,
    text_segment_overlaps: u32 = 0,
    text_text_overlaps: u32 = 0,
    density_violations: u32 = 0,
    min_contrast_ratio: f32 = 21.0,
    covered_area_ratio: f32 = 0.0,
    empty_area_ratio: f32 = 1.0,
    cursor_checks_passed: u32 = 0,
    diagnostics: [MAX_DIAGNOSTICS]Violation = @splat(.{}),
    diagnostic_count: u32 = 0,

    pub fn totalViolations(self: *const VerifyReport) u32 {
        return self.clip_violations +
            self.bounds_violations +
            self.contrast_violations +
            self.text_border_overlaps +
            self.text_segment_overlaps +
            self.text_text_overlaps +
            self.density_violations;
    }

    pub fn ok(self: *const VerifyReport) bool {
        return self.totalViolations() == 0;
    }

    pub fn diagnosticSlice(self: *const VerifyReport) []const Violation {
        return self.diagnostics[0..self.diagnostic_count];
    }

    pub fn recordDiagnostic(self: *VerifyReport, v: Violation) void {
        if (self.diagnostic_count < MAX_DIAGNOSTICS) {
            self.diagnostics[self.diagnostic_count] = v;
            self.diagnostic_count += 1;
        }
    }

    /// Writes a human- and agent-readable failure summary listing every recorded violation
    /// with its instance index, bounding rect, and measured vs. required value.
    pub fn writeSummaryText(self: *const VerifyReport, writer: anytype) !void {
        try writer.print(
            "VerifyReport(ok={}, total_violations={d}, instances={d}, glyphs={d}, min_contrast={d:.2}, empty_area={d:.2}, diags={d})",
            .{
                self.ok(),
                self.totalViolations(),
                self.checked_instances,
                self.checked_glyphs,
                self.min_contrast_ratio,
                self.empty_area_ratio,
                self.diagnostic_count,
            },
        );
        for (self.diagnosticSlice(), 0..) |d, i| {
            try writer.print(
                "\n  [{d}] {s} inst=#{d} peer=#{d} node={d} rect=[{d:.1},{d:.1},{d:.1},{d:.1}] measured={d:.2} req={d:.2}",
                .{
                    i,
                    d.kind.name(),
                    d.instance_index,
                    d.other_index,
                    d.node_id,
                    d.rect[0],
                    d.rect[1],
                    d.rect[2],
                    d.rect[3],
                    d.measured,
                    d.required,
                },
            );
        }
    }

    /// Writes a machine-readable JSON diagnostic report + compact layout dump of non-glyph containers
    /// so automated test runners and agents can pinpoint layout defects from `zig build test`.
    pub fn writeSummaryJson(
        self: *const VerifyReport,
        instances: []const instance.Instance,
        writer: anytype,
    ) !void {
        try writer.print(
            "{{\"ok\":{},\"total_violations\":{d},\"checked_instances\":{d},\"checked_glyphs\":{d},\"min_contrast_ratio\":{d:.2},\"covered_area_ratio\":{d:.3},\"empty_area_ratio\":{d:.3},\"counts\":{{\"bounds\":{d},\"clip\":{d},\"contrast\":{d},\"text_border\":{d},\"text_segment\":{d},\"text_text\":{d},\"density\":{d}}},\"diagnostics\":[",
            .{
                self.ok(),
                self.totalViolations(),
                self.checked_instances,
                self.checked_glyphs,
                self.min_contrast_ratio,
                self.covered_area_ratio,
                self.empty_area_ratio,
                self.bounds_violations,
                self.clip_violations,
                self.contrast_violations,
                self.text_border_overlaps,
                self.text_segment_overlaps,
                self.text_text_overlaps,
                self.density_violations,
            },
        );
        for (self.diagnosticSlice(), 0..) |d, i| {
            if (i > 0) try writer.writeByte(',');
            try writer.print(
                "{{\"kind\":\"{s}\",\"instance\":{d},\"other\":{d},\"node_id\":{d},\"rect\":[{d:.1},{d:.1},{d:.1},{d:.1}],\"measured\":{d:.2},\"required\":{d:.2}}}",
                .{
                    d.kind.name(),
                    d.instance_index,
                    d.other_index,
                    d.node_id,
                    d.rect[0],
                    d.rect[1],
                    d.rect[2],
                    d.rect[3],
                    d.measured,
                    d.required,
                },
            );
        }
        try writer.writeAll("],\"layout_boxes\":[");
        var emitted_boxes: u32 = 0;
        for (instances, 0..) |*inst, idx| {
            const k = std.enums.fromInt(instance.Kind, inst.kind) orelse continue;
            if (k == .glyph) continue;
            if (emitted_boxes >= 32) break;
            if (emitted_boxes > 0) try writer.writeByte(',');
            try writer.print(
                "{{\"index\":{d},\"kind\":{d},\"node_id\":{d},\"rect\":[{d:.1},{d:.1},{d:.1},{d:.1}]}}",
                .{ idx, inst.kind, inst.node_id, inst.rect[0], inst.rect[1], inst.rect[2], inst.rect[3] },
            );
            emitted_boxes += 1;
        }
        try writer.writeAll("]}");
    }
};

fn srgbToLinear(c: f32) f32 {
    const v = std.math.clamp(c, 0.0, 1.0);
    if (v <= 0.04045) return v / 12.92;
    return std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
}

/// WCAG 2.1 relative luminance in [0.0, 1.0].
pub fn relativeLuminance(rgb: [3]f32) f32 {
    return 0.2126 * srgbToLinear(rgb[0]) + 0.7152 * srgbToLinear(rgb[1]) + 0.0722 * srgbToLinear(rgb[2]);
}

/// WCAG 2.1 contrast ratio in [1.0, 21.0].
pub fn contrastRatio(fg: theme.Color, bg: theme.Color) f32 {
    const a = std.math.clamp(fg[3], 0.0, 1.0);
    const cr = fg[0] * a + bg[0] * (1.0 - a);
    const cg = fg[1] * a + bg[1] * (1.0 - a);
    const cb = fg[2] * a + bg[2] * (1.0 - a);
    const l1 = relativeLuminance(.{ cr, cg, cb });
    const l2 = relativeLuminance(.{ bg[0], bg[1], bg[2] });
    const hi = @max(l1, l2);
    const lo = @min(l1, l2);
    return (hi + 0.05) / (lo + 0.05);
}

fn effectiveGlyphBox(inst: *const instance.Instance) ?[4]f32 {
    var r = inst.rect;
    if (inst.clipEnabled()) {
        r = kit.intersectRects(r, inst.clip_rect);
    }
    if (r[2] <= 0.5 or r[3] <= 0.5) return null;
    return r;
}

fn isKernedNeighbor(left: *const instance.Instance, right: *const instance.Instance) bool {
    if (left.node_id != right.node_id or @abs(left.rect[1] - right.rect[1]) >= 0.5 or
        @abs(left.rect[3] - right.rect[3]) >= 0.5 or left.clipEnabled() != right.clipEnabled()) return false;
    if (left.clipEnabled() and !std.mem.eql(f32, &left.clip_rect, &right.clip_rect)) return false;

    // The atlas emits anonymous glyphs with codepoint tags and consecutive paint order.
    if (left.node_id == 0 and (left.glyphCodepoint() == 0 or right.glyphCodepoint() == 0 or
        right.z_order -| left.z_order != 1 or !std.mem.eql(f32, &left.fill_rgba, &right.fill_rgba))) return false;

    // Measure advance before clipping. Allow two texels of padding, one of rounding, and kerning.
    const advance = right.rect[0] - left.rect[0];
    const texel_height = left.radii[3] - left.radii[1];
    const texel = if (texel_height > 0.0) left.rect[3] / texel_height else 1.0;
    const allowance = 3.0 * texel + left.rect[3] * 0.125;
    return advance >= @max(1.5, left.rect[2] / 3.0) and left.rect[2] - advance <= allowance;
}

/// Returns true if an opaque `Kind.rect` (`fill_rgba[3] >= 0.99`) painted strictly between
/// `lo_idx` and `hi_idx` completely covers `box` (respecting the occluder's clip rect).
fn isOccludedBetween(instances: []const instance.Instance, lo_idx: usize, hi_idx: usize, box: [4]f32) bool {
    if (lo_idx + 1 >= hi_idx) return false;
    var m: usize = lo_idx + 1;
    while (m < hi_idx) : (m += 1) {
        const occ = &instances[m];
        const ok = std.enums.fromInt(instance.Kind, occ.kind) orelse continue;
        if (ok != .rect or occ.fill_rgba[3] < 0.99) continue;
        const eff = if (occ.clipEnabled()) kit.intersectRects(occ.rect, occ.clip_rect) else occ.rect;
        const max_r = @max(@max(occ.radii[0], occ.radii[1]), @max(occ.radii[2], occ.radii[3]));
        const corner_inset = @max(0.0, max_r * 0.293); // 1 - 1/sqrt(2)
        if (eff[0] + corner_inset <= box[0] + 0.01 and
            eff[1] + corner_inset <= box[1] + 0.01 and
            eff[0] + eff[2] - corner_inset >= box[0] + box[2] - 0.01 and
            eff[1] + eff[3] - corner_inset >= box[1] + box[3] - 0.01)
        {
            return true;
        }
    }
    return false;
}

fn glyphRectOverlap(g: [4]f32, inst: *const instance.Instance) ?[4]f32 {
    // Classify the original rectangle. A clip can shorten a divider or hide a border,
    // but never creates a new stroked edge.
    const r = inst.rect;
    const divider = (r[3] > 0.0 and r[3] <= 3.0 and r[2] > 16.0) or
        (r[2] > 0.0 and r[2] <= 3.0 and r[3] > 16.0);
    if (!divider and (inst.border_rgba[3] <= 0.05 or inst.border_width <= 0.01 or
        r[2] <= 4.0 or r[3] <= 4.0)) return null;

    var inter = kit.intersectRects(g, r);
    if (inst.clipEnabled()) inter = kit.intersectRects(inter, inst.clip_rect);
    if (divider) return if (inter[2] > 0.5 and inter[3] > 0.5) inter else null;
    if (inter[2] <= 0.0 or inter[3] <= 0.0) return null;

    const pad = @max(0.5, inst.border_width);
    if (inter[0] >= r[0] + pad and inter[0] + inter[2] <= r[0] + r[2] - pad and
        inter[1] >= r[1] + pad and inter[1] + inter[3] <= r[1] + r[3] - pad) return null;
    return inter;
}

fn glyphSegmentOverlap(g: [4]f32, seg: *const instance.Instance) ?[4]f32 {
    const ax, const ay, const bx, const by = seg.rect;
    const r = @max(0.5, seg.border_width * 0.5);
    const bounds: [4]f32 = .{ @min(ax, bx) - r, @min(ay, by) - r, @abs(bx - ax) + 2 * r, @abs(by - ay) + 2 * r };
    var visible = kit.intersectRects(g, bounds);
    if (seg.clipEnabled()) visible = kit.intersectRects(visible, seg.clip_rect);
    if (visible[2] <= 0.5 or visible[3] <= 0.5) return null;

    // Keep the glyph-center tolerance independent of how much the clip exposes.
    const d = atlas_mod.sdSegment(g[0] + g[2] * 0.5, g[1] + g[3] * 0.5, ax, ay, bx, by);
    if (d >= @min(g[2], g[3]) * 0.35 + r) return null;
    if (!seg.clipEnabled()) return visible;

    const x, const y, const w, const h = visible;
    const cx = x + w * 0.5;
    const cy = y + h * 0.5;
    const dx = bx - ax;
    const dy = by - ay;
    // Centerline intersection requires overlap on x, y and the segment normal.
    if (@max(ax, bx) >= x and @min(ax, bx) <= x + w and
        @max(ay, by) >= y and @min(ay, by) <= y + h and
        @abs((cx - ax) * dy - (cy - ay) * dx) <= (w * @abs(dy) + h * @abs(dx)) * 0.5) return visible;

    // Otherwise the closest pair includes a stroke endpoint or a box corner.
    if (cpu_raster.sdRoundedBox(ax - cx, ay - cy, w * 0.5, h * 0.5, 0) < r or
        cpu_raster.sdRoundedBox(bx - cx, by - cy, w * 0.5, h * 0.5, 0) < r) return visible;
    for ([_]f32{ x, x + w }) |px| {
        for ([_]f32{ y, y + h }) |py| {
            if (atlas_mod.sdSegment(px, py, ax, ay, bx, by) < r) return visible;
        }
    }
    return null;
}

/// Composites rectangle fills and backdrop tints below `before_idx` at the sample point.
pub fn sampleCompositedBg(
    instances: []const instance.Instance,
    before_idx: usize,
    clear_color: theme.Color,
    px: f32,
    py: f32,
) theme.Color {
    var col = clear_color;
    col[3] = 1.0;

    var i: usize = 0;
    while (i < before_idx) : (i += 1) {
        const inst = &instances[i];
        const k = std.enums.fromInt(instance.Kind, inst.kind) orelse continue;
        if (k != .rect and k != .backdrop_blur) continue;
        if (inst.clipEnabled()) {
            if (inst.clip_rect[2] <= 0.0 or inst.clip_rect[3] <= 0.0 or
                px < inst.clip_rect[0] or px > inst.clip_rect[0] + inst.clip_rect[2] or
                py < inst.clip_rect[1] or py > inst.clip_rect[1] + inst.clip_rect[3]) continue;
        }
        if (inst.rect[2] <= 0.0 or inst.rect[3] <= 0.0) continue;
        const half_w = inst.rect[2] * 0.5;
        const half_h = inst.rect[3] * 0.5;
        const dx = px - (inst.rect[0] + half_w);
        const dy = py - (inst.rect[1] + half_h);
        if (@abs(dx) >= half_w + 0.5 or @abs(dy) >= half_h + 0.5) continue;
        const max_r = @min(half_w, half_h);
        var radii: [4]f32 = undefined;
        for (&radii, inst.radii) |*r, raw| r.* = std.math.clamp(raw, 0.0, max_r);
        const sd = cpu_raster.sdRoundedBox4(dx, dy, half_w, half_h, radii);
        const coverage = std.math.clamp(0.5 - sd, 0.0, 1.0);
        if (coverage <= 0.001) continue;

        const fill = if (k == .rect and inst.gradientEnabled()) blk: {
            const nx = (px - inst.rect[0]) / @max(1.0, inst.rect[2]);
            const ny = (py - inst.rect[1]) / @max(1.0, inst.rect[3]);
            const cos_a = @cos(inst.shadow_offset_x);
            const sin_a = @sin(inst.shadow_offset_x);
            const t = std.math.clamp((nx - 0.5) * cos_a + (ny - 0.5) * sin_a + 0.5, 0.0, 1.0);
            break :blk theme.Color{
                inst.fill_rgba[0] + (inst.border_rgba[0] - inst.fill_rgba[0]) * t,
                inst.fill_rgba[1] + (inst.border_rgba[1] - inst.fill_rgba[1]) * t,
                inst.fill_rgba[2] + (inst.border_rgba[2] - inst.fill_rgba[2]) * t,
                inst.fill_rgba[3] + (inst.border_rgba[3] - inst.fill_rgba[3]) * t,
            };
        } else inst.fill_rgba;
        const a = fill[3] * coverage;
        col[0] = fill[0] * a + col[0] * (1.0 - a);
        col[1] = fill[1] * a + col[1] * (1.0 - a);
        col[2] = fill[2] * a + col[2] * (1.0 - a);
    }
    return col;
}

/// Estimates the fraction of the viewport covered by visible UI primitives using a 16x16 grid sample.
fn computeViewportCoverage(instances: []const instance.Instance, viewport_w: f32, viewport_h: f32, clear_color: theme.Color) f32 {
    const grid_n: u32 = 16;
    var covered: u32 = 0;
    var gy: u32 = 0;
    while (gy < grid_n) : (gy += 1) {
        const py = ((@as(f32, @floatFromInt(gy)) + 0.5) / @as(f32, @floatFromInt(grid_n))) * viewport_h;
        var gx: u32 = 0;
        while (gx < grid_n) : (gx += 1) {
            const px = ((@as(f32, @floatFromInt(gx)) + 0.5) / @as(f32, @floatFromInt(grid_n))) * viewport_w;
            var cell_hit = false;
            for (instances) |*inst| {
                const k = std.enums.fromInt(instance.Kind, inst.kind) orelse continue;
                if (inst.clipEnabled()) {
                    if (px < inst.clip_rect[0] or px > inst.clip_rect[0] + inst.clip_rect[2] or
                        py < inst.clip_rect[1] or py > inst.clip_rect[1] + inst.clip_rect[3])
                    {
                        continue;
                    }
                }
                if (k == .rect or k == .backdrop_blur or k == .glyph or k == .glow or k == .image) {
                    if (px >= inst.rect[0] and px <= inst.rect[0] + inst.rect[2] and
                        py >= inst.rect[1] and py <= inst.rect[1] + inst.rect[3])
                    {
                        const diff = @abs(inst.fill_rgba[0] - clear_color[0]) +
                            @abs(inst.fill_rgba[1] - clear_color[1]) +
                            @abs(inst.fill_rgba[2] - clear_color[2]);
                        if (k == .rect and inst.fill_rgba[3] >= 0.99 and diff <= 0.03 and inst.border_width <= 0.1) {
                            cell_hit = false;
                        } else if ((inst.fill_rgba[3] > 0.05 and diff > 0.03) or
                            (inst.border_width > 0.1 and inst.border_rgba[3] > 0.05) or
                            ((k == .glyph or k == .image) and inst.fill_rgba[3] > 0.05))
                        {
                            cell_hit = true;
                        }
                    }
                }
            }
            if (cell_hit) covered += 1;
        }
    }
    return @as(f32, @floatFromInt(covered)) / @as(f32, @floatFromInt(grid_n * grid_n));
}

/// Verifies structural bounds, scissor clip invariants, composited WCAG 2.1 text contrast,
/// AND geometric text-over-border / text-over-line / text-over-text collision invariants
/// (accounting for painter's-order opaque rect occlusion for modals and overlays).
pub fn verifyInstances(
    instances: []const instance.Instance,
    viewport_w: f32,
    viewport_h: f32,
    clear_color: theme.Color,
    min_aa_ratio: f32,
) VerifyReport {
    return verifyInstancesWithPolicy(
        instances,
        viewport_w,
        viewport_h,
        clear_color,
        min_aa_ratio,
        .{ .min_glyphs = 0, .max_empty_area_ratio = 1.0, .min_cursor_regions = 0, .cursor_count = 0 },
    );
}

/// Verifies all geometric/contrast invariants plus non-vacuous content density gates (`DensityPolicy`)
/// and populates `report.diagnostics` with structured `Violation` records.
pub fn verifyInstancesWithPolicy(
    instances: []const instance.Instance,
    viewport_w: f32,
    viewport_h: f32,
    clear_color: theme.Color,
    min_aa_ratio: f32,
    policy: DensityPolicy,
) VerifyReport {
    assert(viewport_w > 0.0 and viewport_h > 0.0);
    assert(min_aa_ratio >= 1.0 and min_aa_ratio <= 21.0);

    var rep: VerifyReport = .{};
    var visible_glyphs: u32 = 0;
    for (instances, 0..) |*inst, idx| {
        inst.assertValid();
        rep.checked_instances += 1;
        const idx_u32: u32 = @intCast(idx);

        const k = std.enums.fromInt(instance.Kind, inst.kind) orelse unreachable;
        if (k == .rect or k == .backdrop_blur or k == .glyph or k == .image) {
            if (inst.rect[2] < 0.0 or inst.rect[3] < 0.0) {
                rep.bounds_violations += 1;
                rep.recordDiagnostic(.{
                    .kind = .bounds,
                    .instance_index = idx_u32,
                    .node_id = inst.node_id,
                    .rect = inst.rect,
                });
            }
        }

        if (inst.clipEnabled()) {
            if (inst.clip_rect[2] < 0.0 or inst.clip_rect[3] < 0.0 or
                inst.clip_rect[0] < -viewport_w or inst.clip_rect[1] < -viewport_h)
            {
                rep.clip_violations += 1;
                rep.recordDiagnostic(.{
                    .kind = .clip,
                    .instance_index = idx_u32,
                    .node_id = inst.node_id,
                    .rect = inst.clip_rect,
                });
            }
        }

        if (k == .glyph) {
            rep.checked_glyphs += 1;
            const gbox = effectiveGlyphBox(inst) orelse continue;
            if (inst.fill_rgba[3] > 0.05 and
                gbox[0] + gbox[2] > 0.0 and gbox[0] < viewport_w and
                gbox[1] + gbox[3] > 0.0 and gbox[1] < viewport_h and
                !isOccludedBetween(instances, idx, instances.len, gbox))
            {
                visible_glyphs += 1;
            }

            // 1. Viewport containment check (no unclipped glyph spilling off-screen).
            if (gbox[0] < -0.5 or gbox[1] < -0.5 or gbox[0] + gbox[2] > viewport_w + 0.5 or gbox[1] + gbox[3] > viewport_h + 0.5) {
                rep.bounds_violations += 1;
                rep.recordDiagnostic(.{
                    .kind = .bounds,
                    .instance_index = idx_u32,
                    .node_id = inst.node_id,
                    .rect = gbox,
                    .measured = gbox[0] + gbox[2],
                    .required = viewport_w,
                });
            }

            // 2. Composited WCAG 2.1 contrast check.
            const cx = gbox[0] + gbox[2] * 0.5;
            const cy = gbox[1] + gbox[3] * 0.5;
            if (cx >= 0.0 and cx < viewport_w and cy >= 0.0 and cy < viewport_h) {
                const bg = sampleCompositedBg(instances, idx, clear_color, @floor(cx) + 0.5, @floor(cy) + 0.5);
                const ratio = contrastRatio(inst.fill_rgba, bg);
                if (ratio < rep.min_contrast_ratio) rep.min_contrast_ratio = ratio;
                const req = if (inst.rect[3] >= 18.0) @min(min_aa_ratio, 3.0) else min_aa_ratio;
                if (ratio < req) {
                    rep.contrast_violations += 1;
                    rep.recordDiagnostic(.{
                        .kind = .contrast,
                        .instance_index = idx_u32,
                        .node_id = inst.node_id,
                        .rect = gbox,
                        .measured = ratio,
                        .required = req,
                    });
                }
            }

            // 3. Text-over-border, text-over-divider, text-over-segment, and text-over-text checks
            // against earlier instances not occluded by an intervening opaque rect.
            var border_hit = false;
            var seg_hit = false;
            var text_hit = false;
            var j: usize = 0;
            while (j < idx) : (j += 1) {
                const other = &instances[j];
                const j_u32: u32 = @intCast(j);
                const okind = std.enums.fromInt(instance.Kind, other.kind) orelse continue;
                if (okind == .rect or okind == .backdrop_blur) {
                    if (border_hit) continue;
                    const inter = glyphRectOverlap(gbox, other) orelse continue;
                    if (isOccludedBetween(instances, j, idx, inter)) continue;
                    rep.text_border_overlaps += 1;
                    border_hit = true;
                    rep.recordDiagnostic(.{
                        .kind = .text_border_overlap,
                        .instance_index = idx_u32,
                        .other_index = j_u32,
                        .node_id = inst.node_id,
                        .rect = inter,
                    });
                } else if (okind == .segment) {
                    if (seg_hit or other.fill_rgba[3] <= 0.25) continue;
                    const inter = glyphSegmentOverlap(gbox, other) orelse continue;
                    if (isOccludedBetween(instances, j, idx, inter)) continue;
                    rep.text_segment_overlaps += 1;
                    seg_hit = true;
                    rep.recordDiagnostic(.{
                        .kind = .text_segment_overlap,
                        .instance_index = idx_u32,
                        .other_index = j_u32,
                        .node_id = inst.node_id,
                        .rect = inter,
                    });
                } else if (okind == .glyph) {
                    if (text_hit) continue;
                    const obox = effectiveGlyphBox(other) orelse continue;
                    const inter = kit.intersectRects(gbox, obox);
                    if (inter[2] > 2.5 and inter[3] > 2.5) {
                        if (idx == j + 1 and isKernedNeighbor(other, inst)) continue;
                        if (!isOccludedBetween(instances, j, idx, inter)) {
                            rep.text_text_overlaps += 1;
                            text_hit = true;
                            rep.recordDiagnostic(.{
                                .kind = .text_text_overlap,
                                .instance_index = idx_u32,
                                .other_index = j_u32,
                                .node_id = inst.node_id,
                                .rect = inter,
                            });
                        }
                    }
                }
            }
        }
    }

    rep.covered_area_ratio = computeViewportCoverage(instances, viewport_w, viewport_h, clear_color);
    rep.empty_area_ratio = 1.0 - rep.covered_area_ratio;

    if (policy.min_glyphs > 0 and visible_glyphs < policy.min_glyphs) {
        rep.density_violations += 1;
        rep.recordDiagnostic(.{
            .kind = .low_glyph_count,
            .measured = @floatFromInt(visible_glyphs),
            .required = @floatFromInt(policy.min_glyphs),
        });
    }
    if (policy.max_empty_area_ratio < 1.0 and rep.empty_area_ratio > policy.max_empty_area_ratio) {
        rep.density_violations += 1;
        rep.recordDiagnostic(.{
            .kind = .excessive_empty_area,
            .rect = .{ 0, 0, viewport_w, viewport_h },
            .measured = rep.empty_area_ratio,
            .required = policy.max_empty_area_ratio,
        });
    }
    if (policy.min_cursor_regions > 0 and policy.cursor_count < policy.min_cursor_regions) {
        rep.density_violations += 1;
        rep.recordDiagnostic(.{
            .kind = .low_cursor_coverage,
            .measured = @floatFromInt(policy.cursor_count),
            .required = @floatFromInt(policy.min_cursor_regions),
        });
    }

    return rep;
}

// Checks every node of a recorded sequence, where `verifyMotionSequence` follows one node or value.
const motion_verifier = @import("motion_verifier.zig");
pub const MotionNode = motion_verifier.MotionNode;
pub const NodeMotionRule = motion_verifier.NodeMotionRule;
pub const NodeMotionSeverity = motion_verifier.NodeMotionSeverity;
pub const NodeMotionFinding = motion_verifier.NodeMotionFinding;
pub const NodeMotionPolicy = motion_verifier.NodeMotionPolicy;
pub const NodeMotionReport = motion_verifier.NodeMotionReport;
pub const NodeMotionError = motion_verifier.NodeMotionError;
pub const verifyNodeMotion = motion_verifier.verifyNodeMotion;

pub const MAX_MOTION_ANOMALIES: usize = 16;

pub const MotionViolationKind = enum(u8) {
    frame_invariant = 0,
    non_settling = 1,
    runaway_oscillation = 2,
    teleport_discontinuity = 3,
    safe_area_violation = 4,
    missing_tracked_node = 5,

    pub fn name(self: MotionViolationKind) []const u8 {
        return switch (self) {
            .frame_invariant => "frame_invariant",
            .non_settling => "non_settling",
            .runaway_oscillation => "runaway_oscillation",
            .teleport_discontinuity => "teleport_discontinuity",
            .safe_area_violation => "safe_area_violation",
            .missing_tracked_node => "missing_tracked_node",
        };
    }
};

pub const MotionAnomaly = struct {
    frame_index: u32 = 0,
    kind: MotionViolationKind = .frame_invariant,
    violations: u32 = 0,
    measured: f32 = 0.0,
    required: f32 = 0.0,
};

/// Kinematic, visual, and safe-area invariants evaluated across a multi-frame motion sequence.
pub const MotionPolicy = struct {
    /// Minimum WCAG 2.1 contrast ratio enforced on every frame (large glyphs >= 18px clamp to `@min(min_aa_ratio, 3.0)` per WCAG AA large-text rules).
    min_aa_ratio: f32 = 4.5,
    /// Per-frame density policy (default disables density gates unless configured by caller).
    density: DensityPolicy = .{
        .min_glyphs = 0,
        .max_empty_area_ratio = 1.0,
        .min_cursor_regions = 0,
        .cursor_count = 0,
    },
    /// Safe-area insets `[top, right, bottom, left]` in logical pixels.
    /// When any inset > 0, visible glyphs (and any `tracked_node_id` instance) must remain inside the safe box.
    safe_area: [4]f32 = .{ 0.0, 0.0, 0.0, 0.0 },
    /// Maximum allowed per-frame jump in logical pixels for `tracked_value` or `tracked_node_id` (`0` disables).
    max_frame_delta_px: f32 = 0.0,
    /// When true, the final frame must be settled (`!is_animating` and last step delta <= `settle_epsilon`).
    require_settled_final: bool = true,
    /// Tolerance for final-frame settling and noise filtering on oscillation sign reversals.
    settle_epsilon: f32 = 0.5,
    /// Maximum allowed direction reversals on `tracked_value` before flagging runaway oscillation.
    max_oscillation_reversals: u32 = 4,
};

/// Single frame sample produced by a caller's `renderFrame(frame_index)` callback.
pub const MotionFrame = struct {
    instances: []const instance.Instance,
    /// Optional continuous scalar (e.g. scroll offset or spring value) tracked for settling, oscillation, and teleports.
    tracked_value: ?f32 = null,
    /// Optional node ID whose first matching instance position `(rect[0], rect[1])` is tracked for teleport discontinuities and safe-area checks.
    /// Assign unique `node_id` values to tracked nodes; if non-zero and absent from `instances`, records a `missing_tracked_node` violation while retaining the last known position across gaps.
    tracked_node_id: u32 = 0,
    /// Whether the underlying spring/animation system still reports active motion on this frame.
    is_animating: bool = false,
    /// Optional cursor region count overriding `MotionPolicy.density.cursor_count` for this frame (`null` inherits policy default; `0` explicitly overrides to zero).
    cursor_count: ?u16 = null,
};

pub const MotionReport = struct {
    frames_checked: u32 = 0,
    failed_frames: u32 = 0,
    total_violations: u32 = 0,
    frame_invariant_violations: u32 = 0,
    safe_area_violations: u32 = 0,
    teleport_violations: u32 = 0,
    missing_tracked_node_violations: u32 = 0,
    oscillation_reversals: u32 = 0,
    max_step_delta: f32 = 0.0,
    non_settling: bool = false,
    runaway_oscillation: bool = false,
    first_anomaly_frame: ?u32 = null,
    worst_anomaly_frame: ?u32 = null,
    worst_anomaly_violations: u32 = 0,
    anomalies: [MAX_MOTION_ANOMALIES]MotionAnomaly = @splat(.{}),
    anomaly_count: u32 = 0,

    pub fn ok(self: *const MotionReport) bool {
        return self.frames_checked > 0 and self.total_violations == 0 and !self.non_settling and !self.runaway_oscillation;
    }

    pub fn anomalySlice(self: *const MotionReport) []const MotionAnomaly {
        return self.anomalies[0..self.anomaly_count];
    }

    pub fn recordAnomaly(self: *MotionReport, a: MotionAnomaly) void {
        if (self.anomaly_count < MAX_MOTION_ANOMALIES) {
            self.anomalies[self.anomaly_count] = a;
            self.anomaly_count += 1;
        }
    }

    /// Selects the initial and settled frames plus the first and worst violations, sorted without duplicates.
    pub fn captureFrames(self: *const MotionReport, out: *[4]u32) []const u32 {
        if (self.frames_checked == 0) return out[0..0];
        var len: usize = 0;
        const candidates = [_]?u32{
            0,
            self.first_anomaly_frame,
            self.worst_anomaly_frame,
            if (self.frames_checked > 1) self.frames_checked - 1 else null,
        };
        for (candidates) |cand_opt| {
            const c = cand_opt orelse continue;
            if (c >= self.frames_checked) continue;
            var dup = false;
            var i: usize = 0;
            while (i < len) : (i += 1) {
                if (out[i] == c) {
                    dup = true;
                    break;
                }
            }
            if (!dup and len < out.len) {
                out[len] = c;
                len += 1;
            }
        }
        // Insertion sort (at most 4 elements).
        var i: usize = 1;
        while (i < len) : (i += 1) {
            const key = out[i];
            var j = i;
            while (j > 0 and out[j - 1] > key) : (j -= 1) {
                out[j] = out[j - 1];
            }
            out[j] = key;
        }
        return out[0..len];
    }

    pub fn writeSummaryText(self: *const MotionReport, writer: anytype) !void {
        var cap_buf: [4]u32 = undefined;
        const caps = self.captureFrames(&cap_buf);
        try writer.print(
            "MotionReport(ok={}, frames={d}, failed_frames={d}, total_violations={d}, reversals={d}, max_delta={d:.2}, non_settling={}, runaway={}, capture=[",
            .{
                self.ok(),
                self.frames_checked,
                self.failed_frames,
                self.total_violations,
                self.oscillation_reversals,
                self.max_step_delta,
                self.non_settling,
                self.runaway_oscillation,
            },
        );
        for (caps, 0..) |f, idx| {
            if (idx > 0) try writer.writeByte(',');
            try writer.print("{d}", .{f});
        }
        try writer.writeAll("])");
        for (self.anomalySlice(), 0..) |a, idx| {
            try writer.print(
                "\n  [{d}] frame={d} {s} violations={d} measured={d:.2} req={d:.2}",
                .{ idx, a.frame_index, a.kind.name(), a.violations, a.measured, a.required },
            );
        }
    }

    fn writeJsonFiniteF32(writer: anytype, v: f32) !void {
        if (std.math.isFinite(v)) {
            try writer.print("{d:.2}", .{v});
        } else {
            try writer.writeAll("null");
        }
    }

    pub fn writeSummaryJson(self: *const MotionReport, writer: anytype) !void {
        var cap_buf: [4]u32 = undefined;
        const caps = self.captureFrames(&cap_buf);
        try writer.print(
            "{{\"ok\":{},\"frames_checked\":{d},\"failed_frames\":{d},\"total_violations\":{d},\"frame_invariant_violations\":{d},\"safe_area_violations\":{d},\"teleport_violations\":{d},\"missing_tracked_node_violations\":{d},\"oscillation_reversals\":{d},\"max_step_delta\":",
            .{
                self.ok(),
                self.frames_checked,
                self.failed_frames,
                self.total_violations,
                self.frame_invariant_violations,
                self.safe_area_violations,
                self.teleport_violations,
                self.missing_tracked_node_violations,
                self.oscillation_reversals,
            },
        );
        try writeJsonFiniteF32(writer, self.max_step_delta);
        try writer.print(
            ",\"non_settling\":{},\"runaway_oscillation\":{},\"capture_frames\":[",
            .{ self.non_settling, self.runaway_oscillation },
        );
        for (caps, 0..) |f, idx| {
            if (idx > 0) try writer.writeByte(',');
            try writer.print("{d}", .{f});
        }
        try writer.writeAll("],\"anomalies\":[");
        for (self.anomalySlice(), 0..) |a, idx| {
            if (idx > 0) try writer.writeByte(',');
            try writer.print(
                "{{\"frame\":{d},\"kind\":\"{s}\",\"violations\":{d},\"measured\":",
                .{ a.frame_index, a.kind.name(), a.violations },
            );
            try writeJsonFiniteF32(writer, a.measured);
            try writer.writeAll(",\"required\":");
            try writeJsonFiniteF32(writer, a.required);
            try writer.writeByte('}');
        }
        try writer.writeAll("]}");
    }
};

fn findTrackedNodePos(instances: []const instance.Instance, node_id: u32) ?[2]f32 {
    if (node_id == 0) return null;
    for (instances) |*inst| {
        if (inst.node_id == node_id) {
            return .{ inst.rect[0], inst.rect[1] };
        }
    }
    return null;
}

fn rectOutsideSafeArea(r: [4]f32, min_x: f32, min_y: f32, max_x: f32, max_y: f32) bool {
    if (!std.math.isFinite(r[0]) or !std.math.isFinite(r[1]) or !std.math.isFinite(r[2]) or !std.math.isFinite(r[3])) {
        return true;
    }
    return r[0] < min_x - 0.5 or r[1] < min_y - 0.5 or
        r[0] + r[2] > max_x + 0.5 or r[1] + r[3] > max_y + 0.5;
}

fn instanceBounds(inst: *const instance.Instance, k: instance.Kind) [4]f32 {
    const nan = std.math.nan(f32);
    return switch (k) {
        .segment => blk: {
            const x0 = inst.rect[0];
            const y0 = inst.rect[1];
            const x1 = inst.rect[2];
            const y1 = inst.rect[3];
            if (!std.math.isFinite(x0) or !std.math.isFinite(y0) or !std.math.isFinite(x1) or !std.math.isFinite(y1) or !std.math.isFinite(inst.border_width)) {
                break :blk .{ nan, nan, nan, nan };
            }
            const half_t = @max(0.0, inst.border_width * 0.5);
            const lo_x = @min(x0, x1) - half_t;
            const lo_y = @min(y0, y1) - half_t;
            const hi_x = @max(x0, x1) + half_t;
            const hi_y = @max(y0, y1) + half_t;
            break :blk .{ lo_x, lo_y, hi_x - lo_x, hi_y - lo_y };
        },
        .arc => blk: {
            const cx = inst.rect[0];
            const cy = inst.rect[1];
            const radius = inst.rect[2];
            const thickness = inst.rect[3];
            if (!std.math.isFinite(cx) or !std.math.isFinite(cy) or !std.math.isFinite(radius) or !std.math.isFinite(thickness)) {
                break :blk .{ nan, nan, nan, nan };
            }
            const outer = @max(0.0, radius) + @max(0.0, thickness) * 0.5;
            break :blk .{ cx - outer, cy - outer, outer * 2.0, outer * 2.0 };
        },
        .shard => blk: {
            const x0 = inst.rect[0];
            const y0 = inst.rect[1];
            const x1 = inst.rect[2];
            const y1 = inst.rect[3];
            const x2 = inst.radii[0];
            const y2 = inst.radii[1];
            if (!std.math.isFinite(x0) or !std.math.isFinite(y0) or !std.math.isFinite(x1) or !std.math.isFinite(y1) or !std.math.isFinite(x2) or !std.math.isFinite(y2)) {
                break :blk .{ nan, nan, nan, nan };
            }
            const lo_x = @min(@min(x0, x1), x2);
            const lo_y = @min(@min(y0, y1), y2);
            const hi_x = @max(@max(x0, x1), x2);
            const hi_y = @max(@max(y0, y1), y2);
            break :blk .{ lo_x, lo_y, hi_x - lo_x, hi_y - lo_y };
        },
        else => inst.rect,
    };
}

fn countSafeAreaViolations(
    instances: []const instance.Instance,
    tracked_node_id: u32,
    viewport_w: f32,
    viewport_h: f32,
    safe_area: [4]f32,
) u32 {
    for (safe_area) |inset| {
        if (!std.math.isFinite(inset) or inset < 0.0) return 1;
    }
    if (safe_area[0] == 0.0 and safe_area[1] == 0.0 and safe_area[2] == 0.0 and safe_area[3] == 0.0) {
        return 0;
    }
    const min_x = safe_area[3];
    const min_y = safe_area[0];
    const max_x = viewport_w - safe_area[1];
    const max_y = viewport_h - safe_area[2];
    if (max_x <= min_x or max_y <= min_y) return 1;

    var viols: u32 = 0;
    for (instances, 0..) |*inst, idx| {
        const k = std.enums.fromInt(instance.Kind, inst.kind) orelse continue;
        if (k == .glyph) {
            if (inst.fill_rgba[3] <= 0.05) continue;
            const gbox = effectiveGlyphBox(inst) orelse continue;
            if (isOccludedBetween(instances, idx, instances.len, gbox)) continue;
            if (rectOutsideSafeArea(gbox, min_x, min_y, max_x, max_y)) {
                viols += 1;
            }
        } else if (tracked_node_id != 0 and inst.node_id == tracked_node_id) {
            const raw = instanceBounds(inst, k);
            const r = if (inst.clipEnabled()) kit.intersectRects(raw, inst.clip_rect) else raw;
            if (!std.math.isFinite(r[0]) or !std.math.isFinite(r[1]) or !std.math.isFinite(r[2]) or !std.math.isFinite(r[3]) or (r[2] > 0.5 and r[3] > 0.5)) {
                if (rectOutsideSafeArea(r, min_x, min_y, max_x, max_y)) {
                    viols += 1;
                }
            }
        }
    }
    return viols;
}

/// Steps a caller-supplied scene (`ctx.renderFrame(frame_index) !MotionFrame`) for `frame_count`
/// deterministic frames and verifies per-frame geometric/contrast invariants, safe-area clearance,
/// spring settling, oscillation bounds, and teleport discontinuities with zero heap allocations.
pub fn verifyMotionSequence(
    ctx: anytype,
    frame_count: u32,
    viewport_w: f32,
    viewport_h: f32,
    clear_color: theme.Color,
    policy: MotionPolicy,
) !MotionReport {
    if (frame_count == 0) return error.EmptyMotionSequence;
    if (!std.math.isFinite(viewport_w) or !std.math.isFinite(viewport_h) or viewport_w <= 0.0 or viewport_h <= 0.0) {
        return error.InvalidViewport;
    }
    if (!std.math.isFinite(policy.min_aa_ratio) or policy.min_aa_ratio < 1.0 or policy.min_aa_ratio > 21.0 or
        !std.math.isFinite(policy.max_frame_delta_px) or policy.max_frame_delta_px < 0.0 or
        !std.math.isFinite(policy.settle_epsilon) or policy.settle_epsilon < 0.0)
    {
        return error.InvalidMotionPolicy;
    }

    var rep: MotionReport = .{};
    var prev_value: ?f32 = null;
    var prev_sign: i8 = 0;
    var prev_node_pos: ?[2]f32 = null;
    var prev_node_id: u32 = 0;

    var frame_idx: u32 = 0;
    while (frame_idx < frame_count) : (frame_idx += 1) {
        const frame: MotionFrame = try ctx.renderFrame(frame_idx);
        rep.frames_checked += 1;
        var frame_step_delta: f32 = 0.0;

        var frame_density = policy.density;
        if (frame.cursor_count) |cc| frame_density.cursor_count = cc;

        const frame_rep = verifyInstancesWithPolicy(
            frame.instances,
            viewport_w,
            viewport_h,
            clear_color,
            policy.min_aa_ratio,
            frame_density,
        );
        var frame_viols: u32 = frame_rep.totalViolations();
        if (frame_viols > 0) {
            rep.frame_invariant_violations += frame_viols;
            rep.recordAnomaly(.{
                .frame_index = frame_idx,
                .kind = .frame_invariant,
                .violations = frame_viols,
                .measured = @floatFromInt(frame_viols),
                .required = 0.0,
            });
        }

        const sa_viols = countSafeAreaViolations(
            frame.instances,
            frame.tracked_node_id,
            viewport_w,
            viewport_h,
            policy.safe_area,
        );
        if (sa_viols > 0) {
            rep.safe_area_violations += sa_viols;
            frame_viols += sa_viols;
            rep.recordAnomaly(.{
                .frame_index = frame_idx,
                .kind = .safe_area_violation,
                .violations = sa_viols,
                .measured = @floatFromInt(sa_viols),
                .required = 0.0,
            });
        }

        if (frame.tracked_value) |val| {
            if (!std.math.isFinite(val)) {
                rep.teleport_violations += 1;
                frame_viols += 1;
                rep.recordAnomaly(.{
                    .frame_index = frame_idx,
                    .kind = .teleport_discontinuity,
                    .violations = 1,
                    .measured = 0.0,
                    .required = policy.max_frame_delta_px,
                });
            } else {
                if (prev_value) |pv| {
                    const diff = val - pv;
                    const abs_diff = @abs(diff);
                    if (!std.math.isFinite(abs_diff)) {
                        rep.teleport_violations += 1;
                        frame_viols += 1;
                        rep.recordAnomaly(.{
                            .frame_index = frame_idx,
                            .kind = .teleport_discontinuity,
                            .violations = 1,
                            .measured = 0.0,
                            .required = policy.max_frame_delta_px,
                        });
                    } else {
                        if (abs_diff > frame_step_delta) frame_step_delta = abs_diff;
                        if (abs_diff > rep.max_step_delta) rep.max_step_delta = abs_diff;
                        if (policy.max_frame_delta_px > 0.0 and abs_diff > policy.max_frame_delta_px) {
                            rep.teleport_violations += 1;
                            frame_viols += 1;
                            rep.recordAnomaly(.{
                                .frame_index = frame_idx,
                                .kind = .teleport_discontinuity,
                                .violations = 1,
                                .measured = abs_diff,
                                .required = policy.max_frame_delta_px,
                            });
                        }
                        const noise_floor = @max(1e-3, policy.settle_epsilon * 0.1);
                        if (abs_diff > noise_floor) {
                            const curr_sign: i8 = if (diff > 0.0) 1 else -1;
                            if (prev_sign != 0 and curr_sign != prev_sign) {
                                rep.oscillation_reversals += 1;
                                if (rep.oscillation_reversals > policy.max_oscillation_reversals and !rep.runaway_oscillation) {
                                    rep.runaway_oscillation = true;
                                    frame_viols += 1;
                                    rep.recordAnomaly(.{
                                        .frame_index = frame_idx,
                                        .kind = .runaway_oscillation,
                                        .violations = 1,
                                        .measured = @floatFromInt(rep.oscillation_reversals),
                                        .required = @floatFromInt(policy.max_oscillation_reversals),
                                    });
                                }
                            }
                            prev_sign = curr_sign;
                        }
                    }
                }
                prev_value = val;
            }
        } else {
            prev_value = null;
            prev_sign = 0;
        }

        if (frame.tracked_node_id != 0) {
            if (findTrackedNodePos(frame.instances, frame.tracked_node_id)) |pos| {
                if (!std.math.isFinite(pos[0]) or !std.math.isFinite(pos[1])) {
                    rep.teleport_violations += 1;
                    frame_viols += 1;
                    rep.recordAnomaly(.{
                        .frame_index = frame_idx,
                        .kind = .teleport_discontinuity,
                        .violations = 1,
                        .measured = 0.0,
                        .required = policy.max_frame_delta_px,
                    });
                } else {
                    if (prev_node_pos) |ppos| {
                        if (prev_node_id == frame.tracked_node_id) {
                            const dx: f64 = @as(f64, pos[0]) - @as(f64, ppos[0]);
                            const dy: f64 = @as(f64, pos[1]) - @as(f64, ppos[1]);
                            const dist_f64 = @sqrt(dx * dx + dy * dy);
                            const dist: f32 = @floatCast(dist_f64);
                            if (!std.math.isFinite(dist)) {
                                rep.teleport_violations += 1;
                                frame_viols += 1;
                                rep.recordAnomaly(.{
                                    .frame_index = frame_idx,
                                    .kind = .teleport_discontinuity,
                                    .violations = 1,
                                    .measured = 0.0,
                                    .required = policy.max_frame_delta_px,
                                });
                            } else {
                                if (dist > frame_step_delta) frame_step_delta = dist;
                                if (dist > rep.max_step_delta) rep.max_step_delta = dist;
                                if (policy.max_frame_delta_px > 0.0 and dist > policy.max_frame_delta_px) {
                                    rep.teleport_violations += 1;
                                    frame_viols += 1;
                                    rep.recordAnomaly(.{
                                        .frame_index = frame_idx,
                                        .kind = .teleport_discontinuity,
                                        .violations = 1,
                                        .measured = dist,
                                        .required = policy.max_frame_delta_px,
                                    });
                                }
                            }
                        }
                    }
                    prev_node_pos = pos;
                    prev_node_id = frame.tracked_node_id;
                }
            } else {
                rep.missing_tracked_node_violations += 1;
                frame_viols += 1;
                rep.recordAnomaly(.{
                    .frame_index = frame_idx,
                    .kind = .missing_tracked_node,
                    .violations = 1,
                    .measured = 0.0,
                    .required = @floatFromInt(frame.tracked_node_id),
                });
                if (prev_node_id != frame.tracked_node_id) {
                    prev_node_pos = null;
                    prev_node_id = frame.tracked_node_id;
                }
            }
        } else {
            prev_node_pos = null;
            prev_node_id = 0;
        }

        if (frame_idx + 1 == frame_count and policy.require_settled_final) {
            if (frame.is_animating or frame_step_delta > policy.settle_epsilon) {
                rep.non_settling = true;
                frame_viols += 1;
                rep.recordAnomaly(.{
                    .frame_index = frame_idx,
                    .kind = .non_settling,
                    .violations = 1,
                    .measured = frame_step_delta,
                    .required = policy.settle_epsilon,
                });
            }
        }

        if (frame_viols > 0) {
            rep.failed_frames += 1;
            rep.total_violations += frame_viols;
            if (rep.first_anomaly_frame == null) rep.first_anomaly_frame = frame_idx;
            if (frame_viols > rep.worst_anomaly_violations) {
                rep.worst_anomaly_violations = frame_viols;
                rep.worst_anomaly_frame = frame_idx;
            }
        }
    }

    return rep;
}

/// Encodes the frames selected by `report.captureFrames` in memory and passes each PNG to `sink.onFramePng`.
/// Callers must ensure `ctx.renderFrame(frame_index)` is idempotent / random-access by `frame_index`.
pub fn captureAnomalyPngs(
    ctx: anytype,
    report: *const MotionReport,
    fb: *cpu_raster.Framebuffer,
    clear_color: theme.Color,
    atlas_opt: ?*const atlas_mod.GlyphAtlas,
    image_atlas_opt: ?*const image_atlas_mod.ImageAtlas,
    scratch: ?[]u8,
    png_buf: []u8,
    sink: anytype,
) !usize {
    var frame_buf: [4]u32 = undefined;
    const targets = report.captureFrames(&frame_buf);
    for (targets) |frame_idx| {
        const frame: MotionFrame = try ctx.renderFrame(frame_idx);
        cpu_raster.rasterizeWithAtlases(fb, frame.instances, clear_color, atlas_opt, image_atlas_opt, scratch);
        const png_bytes = try cpu_raster.encodePng(fb, png_buf);
        try sink.onFramePng(frame_idx, png_bytes);
    }
    return targets.len;
}

pub const ActionSurfaceViolationKind = enum(u8) {
    none = 0,
    ui_verifier = 1,
    safe_area_clearance = 2,
    keyboard_occlusion = 3,
    action_inbox_drop = 4,
    deadlock = 5,
    invalid_action_rect = 6,

    pub fn name(self: ActionSurfaceViolationKind) []const u8 {
        return switch (self) {
            .none => "none",
            .ui_verifier => "ui_verifier",
            .safe_area_clearance => "safe_area_clearance",
            .keyboard_occlusion => "keyboard_occlusion",
            .action_inbox_drop => "action_inbox_drop",
            .deadlock => "deadlock",
            .invalid_action_rect => "invalid_action_rect",
        };
    }
};

pub const ActionSurfaceMobilePolicy = struct {
    min_aa_ratio: f32 = 4.5,
    density: DensityPolicy = .{},
    require_safe_area_clearance: bool = true,
    require_keyboard_clearance_for_focused_input: bool = true,
    check_action_inbox_drops: bool = true,
    forbid_all_disabled_deadlock: bool = true,
    edge_epsilon: f32 = 0.5,
};

pub const ActionSurfaceVerifyReport = struct {
    ui_report: VerifyReport = .{},
    safe_area_violations: u32 = 0,
    keyboard_occlusion_violations: u32 = 0,
    action_inbox_drops: u64 = 0,
    invalid_action_rects: u32 = 0,
    deadlock_detected: bool = false,
    first_violation: ActionSurfaceViolationKind = .none,
    offending_action_id: u32 = 0,
    offending_rect: [4]f32 = .{ 0, 0, 0, 0 },
    measured_edge: f32 = 0.0,
    allowed_limit: f32 = 0.0,

    pub fn totalViolations(self: *const ActionSurfaceVerifyReport) u32 {
        const drop_viols: u32 = if (self.action_inbox_drops > 0) 1 else 0;
        const deadlock_viols: u32 = if (self.deadlock_detected) 1 else 0;
        return self.ui_report.totalViolations() +
            self.safe_area_violations +
            self.keyboard_occlusion_violations +
            self.invalid_action_rects +
            drop_viols +
            deadlock_viols;
    }

    pub fn ok(self: *const ActionSurfaceVerifyReport) bool {
        return self.totalViolations() == 0;
    }

    pub fn writeSummaryText(self: *const ActionSurfaceVerifyReport, writer: anytype) !void {
        try writer.print(
            "ActionSurfaceVerifyReport(ok={}, first={s}, total={d}, ui={d}, safe_area={d}, kbd_occl={d}, inbox_drops={d}, invalid_rect={d}, deadlock={}, action_id={d}, measured={d:.1}, limit={d:.1})",
            .{
                self.ok(),
                self.first_violation.name(),
                self.totalViolations(),
                self.ui_report.totalViolations(),
                self.safe_area_violations,
                self.keyboard_occlusion_violations,
                self.action_inbox_drops,
                self.invalid_action_rects,
                self.deadlock_detected,
                self.offending_action_id,
                self.measured_edge,
                self.allowed_limit,
            },
        );
    }
};

fn isFiniteRect(r: [4]f32) bool {
    return std.math.isFinite(r[0]) and
        std.math.isFinite(r[1]) and
        std.math.isFinite(r[2]) and
        std.math.isFinite(r[3]) and
        r[2] > 0.0 and
        r[3] > 0.0;
}

/// Evaluates universal per-frame invariants across rendered instances, `ActionSurface` interactive
/// targets, `MobileState` safe-area & soft-keyboard insets, and `ActionInbox` drop counters.
pub fn verifyActionSurfaceFrame(
    instances: []const instance.Instance,
    surface: *const a11y.ActionSurface,
    mobile_state: *const mobile.MobileState,
    clear_color: [4]f32,
    inbox_dropped_count: u64,
    policy: ActionSurfaceMobilePolicy,
) ActionSurfaceVerifyReport {
    var rep: ActionSurfaceVerifyReport = .{};
    const vw: f32 = @floatFromInt(mobile_state.width);
    const vh: f32 = @floatFromInt(mobile_state.height);
    const eps_valid = std.math.isFinite(policy.edge_epsilon) and policy.edge_epsilon >= 0.0;
    const eps: f32 = if (eps_valid) policy.edge_epsilon else 0.5;

    const aa_valid = std.math.isFinite(policy.min_aa_ratio) and
        policy.min_aa_ratio >= 1.0 and
        policy.min_aa_ratio <= 21.0;
    const viewport_valid = mobile_state.width > 0 and mobile_state.height > 0;
    var instances_valid = instances.len <= std.math.maxInt(u32);
    if (instances_valid) {
        for (instances) |*inst| {
            if (!inst.isValid()) {
                instances_valid = false;
                break;
            }
        }
    }

    if (viewport_valid and aa_valid and eps_valid and instances_valid) {
        rep.ui_report = verifyInstancesWithPolicy(
            instances,
            vw,
            vh,
            clear_color,
            policy.min_aa_ratio,
            policy.density,
        );
        if (!rep.ui_report.ok() and rep.first_violation == .none) {
            rep.first_violation = .ui_verifier;
        }
    } else {
        rep.ui_report.bounds_violations += 1;
        if (rep.first_violation == .none) {
            rep.first_violation = .ui_verifier;
        }
    }

    const sa_valid = mobile_state.safe_area.isValid();
    const raw_safe_left: f32 = if (sa_valid) mobile_state.safe_area.left else 0.0;
    const raw_safe_top: f32 = if (sa_valid) mobile_state.safe_area.top else 0.0;
    const raw_safe_right: f32 = vw - (if (sa_valid) mobile_state.safe_area.right else 0.0);
    const raw_safe_bottom: f32 = vh - (if (sa_valid) mobile_state.safe_area.bottom else 0.0);
    const sa_box_valid = sa_valid and raw_safe_right > raw_safe_left and raw_safe_bottom > raw_safe_top;
    if (policy.require_safe_area_clearance and !sa_box_valid) {
        rep.safe_area_violations += 1;
        if (rep.first_violation == .none or rep.first_violation == .ui_verifier) {
            rep.first_violation = .safe_area_clearance;
        }
    }
    const safe_left: f32 = std.math.clamp(raw_safe_left, 0.0, vw);
    const safe_top: f32 = std.math.clamp(raw_safe_top, 0.0, vh);
    const safe_right: f32 = std.math.clamp(raw_safe_right, safe_left, vw);
    const safe_bottom: f32 = std.math.clamp(raw_safe_bottom, safe_top, vh);

    const kbd_inset_valid = std.math.isFinite(mobile_state.keyboard_inset_bottom) and
        mobile_state.keyboard_inset_bottom >= 0.0;
    if (policy.require_keyboard_clearance_for_focused_input and
        mobile_state.keyboard_visible and
        !kbd_inset_valid)
    {
        rep.keyboard_occlusion_violations += 1;
        if (rep.first_violation == .none or rep.first_violation == .ui_verifier) {
            rep.first_violation = .keyboard_occlusion;
        }
    }
    const kbd_active = policy.require_keyboard_clearance_for_focused_input and
        mobile_state.keyboard_visible and
        kbd_inset_valid and
        mobile_state.keyboard_inset_bottom > 0.0;
    const keyboard_bottom_limit: f32 = if (kbd_active)
        @max(0.0, vh - mobile_state.keyboard_inset_bottom)
    else
        vh;

    var enabled_count: u32 = 0;
    for (surface.slice()) |item| {
        if (!item.enabled) continue;
        enabled_count += 1;

        if (!isFiniteRect(item.rect)) {
            rep.invalid_action_rects += 1;
            if (rep.first_violation == .none or rep.first_violation == .ui_verifier) {
                rep.first_violation = .invalid_action_rect;
                rep.offending_action_id = item.action_id;
                rep.offending_rect = item.rect;
            }
            continue;
        }

        const x0 = item.rect[0];
        const y0 = item.rect[1];
        const x1 = x0 + item.rect[2];
        const y1 = y0 + item.rect[3];

        if (kbd_active and (item.capabilities_mask & a11y.ActionItem.CAP_SET_VALUE) != 0) {
            const is_focused = item.focused or
                (surface.focused_action_id != 0 and item.action_id == surface.focused_action_id);
            if (is_focused and y1 > keyboard_bottom_limit + eps) {
                rep.keyboard_occlusion_violations += 1;
                if (rep.first_violation == .none or rep.first_violation == .ui_verifier) {
                    rep.first_violation = .keyboard_occlusion;
                    rep.offending_action_id = item.action_id;
                    rep.offending_rect = item.rect;
                    rep.measured_edge = y1;
                    rep.allowed_limit = keyboard_bottom_limit;
                }
            }
        }

        if (policy.require_safe_area_clearance and sa_box_valid) {
            var violated = false;
            var measured: f32 = 0.0;
            var limit: f32 = 0.0;
            if (x0 < safe_left - eps) {
                violated = true;
                measured = x0;
                limit = safe_left;
            } else if (y0 < safe_top - eps) {
                violated = true;
                measured = y0;
                limit = safe_top;
            } else if (x1 > safe_right + eps) {
                violated = true;
                measured = x1;
                limit = safe_right;
            } else if (y1 > safe_bottom + eps) {
                violated = true;
                measured = y1;
                limit = safe_bottom;
            }
            if (violated) {
                rep.safe_area_violations += 1;
                if (rep.first_violation == .none or rep.first_violation == .ui_verifier) {
                    rep.first_violation = .safe_area_clearance;
                    rep.offending_action_id = item.action_id;
                    rep.offending_rect = item.rect;
                    rep.measured_edge = measured;
                    rep.allowed_limit = limit;
                }
            }
        }
    }

    if (policy.check_action_inbox_drops and inbox_dropped_count > 0) {
        rep.action_inbox_drops = inbox_dropped_count;
        if (rep.first_violation == .none or rep.first_violation == .ui_verifier) {
            rep.first_violation = .action_inbox_drop;
            rep.measured_edge = @floatFromInt(inbox_dropped_count);
            rep.allowed_limit = 0.0;
        }
    }

    if (policy.forbid_all_disabled_deadlock and
        mobile_state.lifecycle_state == @backingInt(mobile.LifecycleState.foreground) and
        surface.count > 0 and
        enabled_count == 0)
    {
        rep.deadlock_detected = true;
        if (rep.first_violation == .none or rep.first_violation == .ui_verifier) {
            rep.first_violation = .deadlock;
        }
    }

    return rep;
}

/// Supplement screen_test.verify's logical bounds and center hits with a check
/// of the final RGBA8 samples, including antialiasing. Supply an independent
/// full-frame reference without the overlay and a half-open physical pixel
/// rectangle. Returns the first changed (x, y) in row order, or null.
/// Identical composited colors cannot reveal drawing or prove hit ownership.
pub fn firstCutoutChange(
    actual: *const cpu_raster.Framebuffer,
    reference: []const u8,
    cutout: cpu_raster.PixelRect,
) !?[2]u32 {
    const w = actual.width;
    const h = actual.height;
    if (w == 0 or h == 0 or w > cpu_raster.MAX_FB_DIM or h > cpu_raster.MAX_FB_DIM)
        return error.InvalidDimensions;
    const len = w * h * 4;
    if (actual.pixels.len != len or reference.len != len) return error.InvalidLength;
    const a = @intFromPtr(actual.pixels.ptr);
    const b = @intFromPtr(reference.ptr);
    if (@max(a, b) - @min(a, b) < len) return error.AliasedReference;
    if (cutout.x0 >= cutout.x1 or cutout.y0 >= cutout.y1 or cutout.x1 > w or cutout.y1 > h)
        return error.InvalidCutout;

    var y = cutout.y0;
    while (y < cutout.y1) : (y += 1) {
        var x = cutout.x0;
        while (x < cutout.x1) : (x += 1) {
            const off = (y * w + x) * 4;
            if (!std.mem.eql(u8, actual.pixels[off..][0..4], reference[off..][0..4]))
                return .{ x, y };
        }
    }
    return null;
}

fn splitMix64(state: *u64) u64 {
    state.* +%= 0x9E3779B97F4A7C15;
    var z = state.*;
    z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
    z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
    return z ^ (z >> 31);
}

test "ui verifier catches text crossing borders/dividers/text, respects opaque modal occlusion, and emits structured diagnostics and density checks" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    var buf: [256]instance.Instance = @splat(.{});
    const dark = theme.resolve(true);

    // 1. Clean padded card -> 0 violations.
    var ui_ok = kit.DrawBuilder.init(&buf, dark, ga);
    try ui_ok.card(20, 20, 300, 100, 12, false);
    try ui_ok.textBox(36, 40, 260, 24, "CLEAN PADDED LABEL", 14, dark.text_primary, .clip, 0.0);
    const rep_ok = verifyInstances(ui_ok.slice(), 640, 360, dark.bg, 4.5);
    try std.testing.expect(rep_ok.ok());
    try std.testing.expectEqual(@as(u32, 0), rep_ok.diagnostic_count);

    // 2. Unclipped text spilling across the right border of a narrow card -> MUST fail with text_border_overlaps > 0 and record diagnostic!
    var ui_bad = kit.DrawBuilder.init(&buf, dark, ga);
    try ui_bad.card(20, 20, 90, 50, 8, false);
    try ui_bad.textBox(28, 34, 80, 20, "THIS TEXT SPILLS OVER THE BORDER LINE", 14, dark.text_primary, .visible, 0.0);
    const rep_bad = verifyInstances(ui_bad.slice(), 640, 360, dark.bg, 4.5);
    try std.testing.expect(rep_bad.text_border_overlaps > 0);
    try std.testing.expect(rep_bad.diagnostic_count > 0);
    try std.testing.expectEqual(ViolationKind.text_border_overlap, rep_bad.diagnosticSlice()[0].kind);
    try std.testing.expect(!rep_bad.ok());

    var summary_buf: [2048]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&summary_buf);
    try rep_bad.writeSummaryJson(ui_bad.slice(), &fbs);
    try std.testing.expect(std.mem.indexOf(u8, fbs.buffered(), "\"text_border_overlap\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, fbs.buffered(), "\"layout_boxes\"") != null);

    // 3. Text overlapping a horizontal divider line -> MUST fail with text_border_overlaps > 0!
    var ui_div = kit.DrawBuilder.init(&buf, dark, ga);
    try ui_div.push(.{ .rect = .{ 20, 48, 280, 2 }, .fill_rgba = dark.border });
    try ui_div.textBox(24, 42, 260, 20, "TEXT OVER DIVIDER LINE", 14, dark.text_primary, .clip, 0.0);
    const rep_div = verifyInstances(ui_div.slice(), 640, 360, dark.bg, 4.5);
    try std.testing.expect(rep_div.text_border_overlaps > 0);

    // 4. Directly overlapping unoccluded text -> MUST fail with text_text_overlaps > 0!
    var ui_tt = kit.DrawBuilder.init(&buf, dark, ga);
    try ui_tt.textBox(30, 30, 200, 24, "BACKGROUND TEXT", 16, dark.text_primary, .clip, 0.0);
    try ui_tt.textBox(30, 30, 200, 24, "COLLIDING TEXT", 16, dark.text_primary, .clip, 0.0);
    const rep_tt = verifyInstances(ui_tt.slice(), 640, 360, dark.bg, 4.5);
    try std.testing.expect(rep_tt.text_text_overlaps > 0);

    // 5. Opaque modal overlay painted over background text -> 0 text_text_overlaps!
    var ui_modal = kit.DrawBuilder.init(&buf, dark, ga);
    try ui_modal.textBox(30, 30, 240, 24, "OCCLUDED CHAT HISTORY", 16, dark.text_primary, .clip, 0.0);
    try ui_modal.push(.{
        .rect = .{ 20, 20, 300, 100 },
        .radii = .{ 10, 10, 10, 10 },
        .fill_rgba = .{ dark.surface[0], dark.surface[1], dark.surface[2], 1.0 },
        .border_rgba = dark.border,
        .border_width = 1.0,
    });
    try ui_modal.textBox(30, 30, 240, 24, "COMMAND PALETTE", 16, dark.text_primary, .clip, 0.0);
    const rep_modal = verifyInstances(ui_modal.slice(), 640, 360, dark.bg, 4.5);
    try std.testing.expectEqual(@as(u32, 0), rep_modal.text_text_overlaps);
    try std.testing.expect(rep_modal.ok());

    // 6. Vacuous empty or zero-glyph screen is rejected when DensityPolicy is active.
    var ui_empty = kit.DrawBuilder.init(&buf, dark, ga);
    const rep_empty = verifyInstancesWithPolicy(ui_empty.slice(), 640, 360, dark.bg, 4.5, .{
        .min_glyphs = 1,
        .max_empty_area_ratio = 0.90,
        .min_cursor_regions = 1,
        .cursor_count = ui_empty.cursor_count,
    });
    try std.testing.expect(!rep_empty.ok());
    try std.testing.expectEqual(@as(u32, 3), rep_empty.density_violations);
}

test "ui verifier randomized fuzz across all 5 overflow modes, nested clips, and cursors" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    const pixels = try gpa.alloc(u8, 320 * 180 * 4);
    defer gpa.free(pixels);
    var fb = cpu_raster.Framebuffer.init(320, 180, pixels);

    var buf: [512]instance.Instance = @splat(.{});
    const dark = theme.resolve(true);
    var rng: u64 = 0xB012_2026_1818;

    const samples = [_][]const u8{
        "BURIN ENGINE",
        "PROPORTIONAL TRUETYPE QUADRATIC BEZIER",
        "OVERFLOW ELLIPSIS FIT SCROLL CLIP",
        "0-ALLOC DETERMINISTIC UI",
    };

    var iter: u32 = 0;
    while (iter < 64) : (iter += 1) {
        var ui = kit.DrawBuilder.init(&buf, dark, ga);
        const box_x: f32 = @floatFromInt(10 + (splitMix64(&rng) % 60));
        const box_y: f32 = @floatFromInt(10 + (splitMix64(&rng) % 40));
        const box_w: f32 = @floatFromInt(60 + (splitMix64(&rng) % 180));
        const box_h: f32 = @floatFromInt(24 + (splitMix64(&rng) % 56));
        const px_h: u16 = @intCast(10 + (splitMix64(&rng) % 24));
        const mode: kit.Overflow = @fromBackingInt(@intCast(@as(u8, @intCast(1 + (splitMix64(&rng) % 4))))); // clip, ellipsis, fit, scroll
        const scroll_x: f32 = @floatFromInt(splitMix64(&rng) % 120);
        const text = samples[splitMix64(&rng) % samples.len];

        try ui.push(.{
            .rect = .{ box_x, box_y, box_w, box_h },
            .radii = .{ 6, 6, 6, 6 },
            .fill_rgba = dark.surface,
            .border_rgba = dark.border,
            .border_width = 1.0,
        });
        ui.registerCursor(box_x, box_y, box_w, box_h, .pointer);

        ui.pushClip(.{ 0, 0, 320, 180 });
        ui.pushClip(.{ box_x + 2, box_y + 2, box_w - 4, box_h - 4 });
        try ui.textBox(box_x + 4, box_y + 4, @max(4.0, box_w - 8.0), @max(8.0, box_h - 8.0), text, px_h, dark.text_primary, mode, scroll_x);
        ui.popClip();
        ui.popClip();

        const rep = verifyInstances(ui.slice(), 320, 180, dark.bg, 4.5);
        try std.testing.expect(rep.ok());
        try std.testing.expectEqual(kit.CursorKind.pointer, ui.resolveCursor(box_x + box_w * 0.5, box_y + box_h * 0.5));

        if (iter % 16 == 0) {
            cpu_raster.rasterizeWithAtlas(&fb, ui.slice(), dark.bg, ga, null);
        }
    }
}

test "ui verifier regression: glyph in the uncovered corner has white on white contrast" {
    const white: theme.Color = .{ 1, 1, 1, 1 };
    const items = [_]instance.Instance{
        .{ .rect = .{ 0, 0, 100, 100 }, .radii = @splat(50), .fill_rgba = .{ 0, 0, 0, 1 } },
        .{ .kind = @backingInt(instance.Kind.glyph), .rect = .{ 2, 2, 8, 8 }, .fill_rgba = white },
    };
    const report = verifyInstances(&items, 100, 100, white, 4.5);
    try std.testing.expectEqual(1, report.contrast_violations);
    try std.testing.expectEqual(1.0, report.min_contrast_ratio);
    try std.testing.expectEqual(ViolationKind.contrast, report.diagnosticSlice()[0].kind);
}

test "ui verifier regression: asymmetric rounded gradient coverage matches CPU pixel centers" {
    const white: theme.Color = .{ 1, 1, 1, 1 };
    const items = [_]instance.Instance{ .{
        .rect = .{ 0, 0, 16, 16 },
        .radii = .{ 12, 0, 5, 2 },
        .flags = instance.Instance.FLAG_GRADIENT,
        .fill_rgba = .{ 0, 0, 0, 1 },
        .border_rgba = .{ 0, 0.5, 1, 0.5 },
    }, .{
        .kind = @backingInt(instance.Kind.glyph),
        .rect = .{ 0, 0, 4, 4 },
        .fill_rgba = white,
    } };
    var pixels: [16 * 16 * 4]u8 = undefined;
    var fb = cpu_raster.Framebuffer.init(16, 16, &pixels);
    cpu_raster.rasterize(&fb, items[0..1], white);
    const points = [_][2]usize{ .{ 2, 2 }, .{ 15, 0 }, .{ 15, 15 }, .{ 0, 15 }, .{ 8, 8 } };
    for (points) |point| {
        const x, const y = point;
        const sx = @as(f32, @floatFromInt(x)) + 0.5;
        const sy = @as(f32, @floatFromInt(y)) + 0.5;
        const bg = sampleCompositedBg(&items, 1, white, sx, sy);
        for (bg, 0..) |channel, i| {
            const rendered = @as(f32, @floatFromInt(pixels[(y * 16 + x) * 4 + i])) / 255.0;
            try std.testing.expectApproxEqAbs(rendered, channel, 0.5 / 255.0);
        }
    }
    const report = verifyInstances(&items, 16, 16, white, 4.5);
    const center = sampleCompositedBg(&items, 1, white, 2.5, 2.5);
    try std.testing.expectEqual(contrastRatio(white, center), report.min_contrast_ratio);
}

test "ui verifier regression: adjacent labels and severe same-node overlap are reported deterministically" {
    const white: theme.Color = .{ 1, 1, 1, 1 };
    const black: theme.Color = .{ 0, 0, 0, 1 };
    var items = [_]instance.Instance{
        .{ .node_id = 15, .kind = @backingInt(instance.Kind.glyph), .rect = .{ 10, 10, 20, 16 }, .fill_rgba = white },
        .{ .node_id = 16, .kind = @backingInt(instance.Kind.glyph), .rect = .{ 12, 10, 20, 16 }, .fill_rgba = white },
    };
    const report = verifyInstances(&items, 100, 100, black, 4.5);
    try std.testing.expectEqual(1, report.text_text_overlaps);
    const hit = report.diagnosticSlice()[0];
    try std.testing.expectEqual(ViolationKind.text_text_overlap, hit.kind);
    try std.testing.expectEqual(1, hit.instance_index);
    try std.testing.expectEqual(0, hit.other_index);
    try std.testing.expectEqual(16, hit.node_id);
    try std.testing.expectEqual([4]f32{ 12, 10, 18, 16 }, hit.rect);
    const replay = verifyInstances(&items, 100, 100, black, 4.5);
    try std.testing.expectEqualDeep(report, replay);

    items[1].node_id = 15;
    try std.testing.expectEqual(1, verifyInstances(&items, 100, 100, black, 4.5).text_text_overlaps);
    items[1].rect[0] = 27;
    try std.testing.expect(verifyInstances(&items, 100, 100, black, 4.5).ok());
    items[1].node_id = 16;
    try std.testing.expectEqual(1, verifyInstances(&items, 100, 100, black, 4.5).text_text_overlaps);
}

test "ui verifier regression: atlas kerning needs adjacent glyphs in a compatible run" {
    const atlas = atlas_mod.MetricGlyphAtlas.init();
    const black: theme.Color = .{ 0, 0, 0, 1 };
    var items: [3]instance.Instance = @splat(.{});
    var count: u32 = 0;
    try atlas.emitText(&items, &count, "AV", 10, 10, 32, .{ 1, 1, 1, 1 }, null);
    try std.testing.expectEqual(2, count);
    try std.testing.expect(kit.intersectRects(items[0].rect, items[1].rect)[2] > 2.5);
    try std.testing.expect(verifyInstances(items[0..2], 100, 100, black, 4.5).ok());
    items[2] = items[1];
    items[1] = .{};
    try std.testing.expectEqual(1, verifyInstances(&items, 100, 100, black, 4.5).text_text_overlaps);
    items[1] = items[2];
    items[1].z_order = 0;
    try std.testing.expectEqual(1, verifyInstances(items[0..2], 100, 100, black, 4.5).text_text_overlaps);
    items[1] = items[2];
    items[1].rect[0] = 12;
    try std.testing.expectEqual(1, verifyInstances(items[0..2], 100, 100, black, 4.5).text_text_overlaps);
}

test "ui verifier regression: clipped divider and segment only collide at visible crossings" {
    const black: theme.Color = .{ 0, 0, 0, 1 };
    var items = [_]instance.Instance{
        .{ .flags = instance.Instance.FLAG_CLIP_ENABLED, .fill_rgba = .{ 1, 0, 0, 1 } },
        .{ .kind = @backingInt(instance.Kind.glyph), .rect = .{ 65, 8, 8, 10 }, .fill_rgba = .{ 1, 1, 1, 1 } },
    };
    const line = &items[0];
    for ([_]instance.Kind{ .rect, .segment }) |kind| {
        line.kind = @backingInt(kind);
        line.rect = if (kind == .rect) .{ 0, 12, 100, 1 } else .{ 0, 12, 100, 12 };
        line.clip_rect = .{ 0, 0, 20, 20 };
        try std.testing.expect(verifyInstances(&items, 100, 100, black, 4.5).ok());
        line.clip_rect = .{ 60, 14, 20, 4 };
        try std.testing.expect(verifyInstances(&items, 100, 100, black, 4.5).ok());
        line.clip_rect = .{ 66, 0, 3, 20 };
        const visible = verifyInstances(&items, 100, 100, black, 4.5);
        try std.testing.expectEqual(1, visible.totalViolations());
        const hit = visible.diagnosticSlice()[0];
        const expected: ViolationKind = if (kind == .rect) .text_border_overlap else .text_segment_overlap;
        try std.testing.expectEqual(expected, hit.kind);
        try std.testing.expectEqual(66.0, hit.rect[0]);
        try std.testing.expectEqual(3.0, hit.rect[2]);
    }

    line.kind = @backingInt(instance.Kind.segment);
    line.rect = .{ 57, 0, 97, 40 };
    line.clip_rect = .{ 65, 14, 3, 4 };
    try std.testing.expect(verifyInstances(&items, 100, 100, black, 4.5).ok());
    line.clip_rect = .{ 65, 8, 2, 10 };
    try std.testing.expectEqual(1, verifyInstances(&items, 100, 100, black, 4.5).text_segment_overlaps);

    // Only the stroke thickness or the round end cap reaches the clip.
    line.border_width = 4;
    line.clip_rect = .{ 65, 13, 3, 4 };
    try std.testing.expectEqual(1, verifyInstances(&items, 100, 100, black, 4.5).text_segment_overlaps);
    line.rect = .{ 0, 12, 67, 12 };
    line.clip_rect = .{ 68, 11, 2, 2 };
    try std.testing.expectEqual(1, verifyInstances(&items, 100, 100, black, 4.5).text_segment_overlaps);
    line.clip_rect = .{ 68.45, 13.45, 1, 1 };
    try std.testing.expect(verifyInstances(&items, 100, 100, black, 4.5).ok());
}

test "ui verifier regression: clipping a border does not create a new edge" {
    const black: theme.Color = .{ 0, 0, 0, 1 };
    var items = [_]instance.Instance{
        .{
            .rect = .{ 0, 12, 100, 32 },
            .border_rgba = .{ 1, 0, 0, 1 },
            .border_width = 2,
            .flags = instance.Instance.FLAG_CLIP_ENABLED,
            .clip_rect = .{ 0, 14, 100, 25 },
        },
        .{ .kind = @backingInt(instance.Kind.glyph), .rect = .{ 65, 8, 8, 10 }, .fill_rgba = .{ 1, 1, 1, 1 } },
    };
    try std.testing.expect(verifyInstances(&items, 100, 100, black, 4.5).ok());
    items[0].clip_rect[1] = 13;
    try std.testing.expectEqual(1, verifyInstances(&items, 100, 100, black, 4.5).text_border_overlaps);
}

test "ui_verifier flags low-contrast white text over white end of gradient rect" {
    const insts = [_]instance.Instance{
        .{
            .rect = .{ 0, 0, 200, 40 },
            .fill_rgba = .{ 0, 0, 0, 1 },
            .border_rgba = .{ 1, 1, 1, 1 },
            .shadow_offset_x = 0.0,
            .flags = instance.Instance.FLAG_GRADIENT,
            .kind = @backingInt(instance.Kind.rect),
        },
        .{
            .rect = .{ 180, 10, 12, 16 },
            .fill_rgba = .{ 1, 1, 1, 1 },
            .kind = @backingInt(instance.Kind.glyph),
        },
    };
    const rep = verifyInstances(&insts, 200, 40, .{ 0, 0, 0, 1 }, 4.5);
    try std.testing.expect(rep.contrast_violations > 0);
}

test "verifyMotionSequence passes clean 60-step spring settle and captures only frames 0 and 60" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    const dark = theme.resolve(true);
    const Scene = struct {
        atlas: *atlas_mod.GlyphAtlas,
        dark: *const theme.ThemeTokens,
        buf: [128]instance.Instance = @splat(.{}),
        inject_overlap_frame: ?u32 = null,

        pub fn renderFrame(self: *@This(), frame_idx: u32) !MotionFrame {
            const t: f32 = @min(1.0, @as(f32, @floatFromInt(frame_idx)) / 40.0);
            const eased = 1.0 - (1.0 - t) * (1.0 - t);
            const y = 24.0 + eased * 40.0;
            var ui = kit.DrawBuilder.init(&self.buf, self.dark, self.atlas);
            try ui.card(20.0, y, 200.0, 44.0, 8.0, false);
            try ui.textBox(32.0, y + 12.0, 176.0, 20.0, "SMOOTH CARD", 14, self.dark.text_primary, .clip, 0.0);
            if (self.inject_overlap_frame) |bad_f| {
                if (frame_idx == bad_f) {
                    try ui.textBox(32.0, y + 12.0, 176.0, 20.0, "INJECTED COLLISION", 14, self.dark.text_primary, .clip, 0.0);
                }
            }
            return .{
                .instances = ui.slice(),
                .tracked_value = y,
                .is_animating = frame_idx < 45,
            };
        }
    };

    var clean_scene: Scene = .{ .atlas = ga, .dark = dark };
    const clean_rep = try verifyMotionSequence(&clean_scene, 61, 320, 180, dark.bg, .{
        .min_aa_ratio = 4.5,
        .safe_area = .{ 8, 8, 8, 8 },
        .max_frame_delta_px = 8.0,
        .require_settled_final = true,
    });
    try std.testing.expect(clean_rep.ok());
    var cap_clean: [4]u32 = undefined;
    try std.testing.expectEqualSlices(u32, &.{ 0, 60 }, clean_rep.captureFrames(&cap_clean));

    // Inject transient overlap on frame 12 -> fails fast and captures ONLY frames 0, 12, and 60.
    var bad_scene: Scene = .{ .atlas = ga, .dark = dark, .inject_overlap_frame = 12 };
    const bad_rep = try verifyMotionSequence(&bad_scene, 61, 320, 180, dark.bg, .{
        .min_aa_ratio = 4.5,
        .safe_area = .{ 8, 8, 8, 8 },
        .max_frame_delta_px = 8.0,
        .require_settled_final = true,
    });
    try std.testing.expect(!bad_rep.ok());
    try std.testing.expectEqual(@as(?u32, 12), bad_rep.first_anomaly_frame);
    try std.testing.expectEqual(@as(?u32, 12), bad_rep.worst_anomaly_frame);

    const pixels = try gpa.alloc(u8, 320 * 180 * 4);
    defer gpa.free(pixels);
    const png_buf = try gpa.alloc(u8, cpu_raster.pngBufferSize(320, 180));
    defer gpa.free(png_buf);
    var fb = cpu_raster.Framebuffer.init(320, 180, pixels);

    const Sink = struct {
        frames: [4]u32 = @splat(0),
        count: usize = 0,
        pub fn onFramePng(self: *@This(), frame_idx: u32, png_bytes: []const u8) !void {
            try std.testing.expect(png_bytes.len > 8);
            try std.testing.expectEqualSlices(u8, &.{ 137, 80, 78, 71, 13, 10, 26, 10 }, png_bytes[0..8]);
            self.frames[self.count] = frame_idx;
            self.count += 1;
        }
    };
    var sink: Sink = .{};
    const captured = try captureAnomalyPngs(&bad_scene, &bad_rep, &fb, dark.bg, ga, null, null, png_buf, &sink);
    try std.testing.expectEqual(@as(usize, 3), captured);
    try std.testing.expectEqualSlices(u32, &.{ 0, 12, 60 }, sink.frames[0..sink.count]);

    var json_buf: [2048]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&json_buf);
    try bad_rep.writeSummaryJson(&fbs);
    try std.testing.expect(std.mem.indexOf(u8, fbs.buffered(), "\"capture_frames\":[0,12,60]") != null);
}

test "verifyMotionSequence catches teleport discontinuities, runaway oscillation, non-settling, and safe-area violations" {
    const dark = theme.resolve(true);
    const ChaosScene = struct {
        buf: [2]instance.Instance = @splat(.{}),

        pub fn renderFrame(self: *@This(), frame_idx: u32) !MotionFrame {
            // Oscillate violently with a teleport jump on frame 5 and intrude into top safe area.
            const y: f32 = switch (frame_idx) {
                0 => 20.0,
                1 => 25.0,
                2 => 18.0,
                3 => 26.0,
                4 => 17.0,
                5 => 95.0, // teleport!
                6 => 2.0, // safe-area intrusion (top inset = 12)!
                else => 20.0 + @as(f32, @floatFromInt(frame_idx % 2)) * 5.0,
            };
            self.buf[0] = .{
                .rect = .{ 20.0, y, 80.0, 20.0 },
                .fill_rgba = theme.DARK.accent,
                .kind = @backingInt(instance.Kind.rect),
                .node_id = 7,
            };
            return .{
                .instances = self.buf[0..1],
                .tracked_value = y,
                .tracked_node_id = 7,
                .is_animating = true,
            };
        }
    };
    var scene: ChaosScene = .{};
    const rep = try verifyMotionSequence(&scene, 10, 200, 140, dark.bg, .{
        .safe_area = .{ 12, 8, 8, 8 },
        .max_frame_delta_px = 20.0,
        .require_settled_final = true,
        .max_oscillation_reversals = 3,
    });
    try std.testing.expect(!rep.ok());
    try std.testing.expect(rep.teleport_violations > 0);
    try std.testing.expect(rep.safe_area_violations > 0);
    try std.testing.expect(rep.runaway_oscillation);
    try std.testing.expect(rep.non_settling);
}

test "verifyMotionSequence validates empty sequences, viewport, and policy unconditionally" {
    const dark = theme.resolve(true);
    const EmptyScene = struct {
        pub fn renderFrame(_: *@This(), _: u32) !MotionFrame {
            return .{ .instances = &.{} };
        }
    };
    var scene: EmptyScene = .{};

    // Default-initialized MotionReport must not pass ok().
    const blank_rep: MotionReport = .{};
    try std.testing.expect(!blank_rep.ok());

    try std.testing.expectError(error.EmptyMotionSequence, verifyMotionSequence(&scene, 0, 100, 100, dark.bg, .{}));
    try std.testing.expectError(error.InvalidViewport, verifyMotionSequence(&scene, 2, 0, 100, dark.bg, .{}));
    try std.testing.expectError(error.InvalidViewport, verifyMotionSequence(&scene, 2, std.math.nan(f32), 100, dark.bg, .{}));
    try std.testing.expectError(error.InvalidMotionPolicy, verifyMotionSequence(&scene, 2, 100, 100, dark.bg, .{ .min_aa_ratio = 0.5 }));
    try std.testing.expectError(error.InvalidMotionPolicy, verifyMotionSequence(&scene, 2, 100, 100, dark.bg, .{ .max_frame_delta_px = -1.0 }));
    try std.testing.expectError(error.InvalidMotionPolicy, verifyMotionSequence(&scene, 2, 100, 100, dark.bg, .{ .settle_epsilon = std.math.nan(f32) }));
}

test "verifyMotionSequence catches node-only teleport, missing tracked node across gap, and final-frame step delta when is_animating=false" {
    const dark = theme.resolve(true);
    const NodeOnlyScene = struct {
        buf: [1]instance.Instance = @splat(.{}),
        pub fn renderFrame(self: *@This(), frame_idx: u32) !MotionFrame {
            if (frame_idx == 1) {
                // Missing tracked_node_id=9 on frame 1; prev_node_pos from frame 0 must be retained.
                return .{ .instances = &.{}, .tracked_node_id = 9, .is_animating = false };
            }
            const x: f32 = switch (frame_idx) {
                0 => 20.0,
                2 => 90.0, // teleport jump across gap from frame 0 (dx = 70 > 20)
                3 => 95.0, // final frame has is_animating=false but step delta=5.0 > settle_epsilon=0.5
                else => 95.0,
            };
            self.buf[0] = .{
                .rect = .{ x, 20.0, 24.0, 24.0 },
                .fill_rgba = theme.DARK.accent,
                .kind = @backingInt(instance.Kind.rect),
                .node_id = 9,
            };
            return .{
                .instances = self.buf[0..1],
                .tracked_value = null,
                .tracked_node_id = 9,
                .is_animating = false,
            };
        }
    };
    var scene: NodeOnlyScene = .{};
    const rep = try verifyMotionSequence(&scene, 4, 200, 140, dark.bg, .{
        .max_frame_delta_px = 20.0,
        .require_settled_final = true,
        .settle_epsilon = 0.5,
    });
    try std.testing.expect(!rep.ok());
    try std.testing.expectEqual(@as(u32, 1), rep.missing_tracked_node_violations);
    try std.testing.expectEqual(@as(u32, 1), rep.teleport_violations);
    try std.testing.expect(rep.non_settling);
}

test "verifyMotionSequence safe-area handles segment/arc/shard bounds, occluded/transparent glyphs, and cursor_count=0 override" {
    const dark = theme.resolve(true);

    // 1. Segment, arc, and shard strictly inside safe area [10, 10, 10, 10] of 200x140 pass.
    //    Plus an occluded glyph and transparent glyph outside safe area must be ignored.
    const CleanKindScene = struct {
        buf: [6]instance.Instance = @splat(.{}),
        pub fn renderFrame(self: *@This(), _: u32) !MotionFrame {
            self.buf[0] = .{
                .rect = .{ 30, 30, 80, 50 }, // segment endpoints inside [10..190, 10..130]
                .fill_rgba = theme.DARK.accent,
                .border_width = 4.0,
                .kind = @backingInt(instance.Kind.segment),
                .node_id = 11,
            };
            self.buf[1] = .{
                .rect = .{ 120, 60, 12, 4 }, // arc cx=120, cy=60, r=12, t=4 -> [106..134, 46..74]
                .fill_rgba = theme.DARK.accent,
                .kind = @backingInt(instance.Kind.arc),
                .node_id = 11,
            };
            self.buf[2] = .{
                .rect = .{ 40, 80, 70, 90 }, // shard v0=(40,80), v1=(70,90), v2=(55,110)
                .radii = .{ 55, 110, 0, 0 },
                .fill_rgba = theme.DARK.accent,
                .kind = @backingInt(instance.Kind.shard),
                .node_id = 11,
            };
            // Transparent glyph in top safe-area inset -> ignored.
            self.buf[3] = .{
                .rect = .{ 2, 2, 10, 10 },
                .fill_rgba = .{ 1, 1, 1, 0.02 },
                .kind = @backingInt(instance.Kind.glyph),
            };
            // Glyph in left safe-area inset completely occluded by opaque modal rect above it -> ignored.
            self.buf[4] = .{
                .rect = .{ 2, 120, 10, 10 },
                .fill_rgba = .{ 1, 1, 1, 1.0 },
                .kind = @backingInt(instance.Kind.glyph),
            };
            self.buf[5] = .{
                .rect = .{ 0, 0, 200, 140 },
                .fill_rgba = .{ 0.08, 0.09, 0.12, 1.0 },
                .kind = @backingInt(instance.Kind.rect),
            };
            return .{
                .instances = self.buf[0..6],
                .tracked_node_id = 11,
                .is_animating = false,
            };
        }
    };
    var clean: CleanKindScene = .{};
    const clean_rep = try verifyMotionSequence(&clean, 2, 200, 140, dark.bg, .{
        .min_aa_ratio = 1.0,
        .safe_area = .{ 10, 10, 10, 10 },
    });
    try std.testing.expectEqual(@as(u32, 0), clean_rep.safe_area_violations);
    try std.testing.expect(clean_rep.ok());

    // 2. Arc whose outer radius protrudes into top safe-area inset must fail, and cursor_count=0 overrides policy default.
    const BadArcScene = struct {
        buf: [1]instance.Instance = @splat(.{}),
        pub fn renderFrame(self: *@This(), _: u32) !MotionFrame {
            self.buf[0] = .{
                .rect = .{ 60, 14, 10, 2 }, // top = 14 - 11 = 3 < safe_area top 10!
                .fill_rgba = theme.DARK.accent,
                .kind = @backingInt(instance.Kind.arc),
                .node_id = 12,
            };
            return .{
                .instances = self.buf[0..1],
                .tracked_node_id = 12,
                .is_animating = false,
                .cursor_count = 0, // explicitly overrides policy.density.cursor_count=2
            };
        }
    };
    var bad_arc: BadArcScene = .{};
    const bad_rep = try verifyMotionSequence(&bad_arc, 1, 200, 140, dark.bg, .{
        .safe_area = .{ 10, 10, 10, 10 },
        .density = .{ .min_glyphs = 0, .max_empty_area_ratio = 1.0, .min_cursor_regions = 1, .cursor_count = 2 },
    });
    try std.testing.expect(!bad_rep.ok());
    try std.testing.expectEqual(@as(u32, 1), bad_rep.safe_area_violations);
    try std.testing.expect(bad_rep.frame_invariant_violations >= 1);
}

test "captureAnomalyPngs forwards ImageAtlas into rasterizeWithAtlases" {
    const gpa = std.testing.allocator;
    const img_atlas = try gpa.create(image_atlas_mod.ImageAtlas);
    defer gpa.destroy(img_atlas);
    img_atlas.reset();

    // Upload a solid bright green 4x4 RGBA sprite.
    var sprite_px: [64]u8 = @splat(0);
    var p_idx: usize = 0;
    while (p_idx < sprite_px.len) : (p_idx += 4) {
        sprite_px[p_idx + 1] = 255;
        sprite_px[p_idx + 3] = 255;
    }
    const region = try img_atlas.uploadRgba(4, 4, &sprite_px);

    const ImgScene = struct {
        buf: [1]instance.Instance = @splat(.{}),
        uv: [4]f32,
        pub fn renderFrame(self: *@This(), _: u32) !MotionFrame {
            self.buf[0] = .{
                .rect = .{ 4, 4, 8, 8 },
                .radii = self.uv,
                .fill_rgba = .{ 1, 1, 1, 1 },
                .kind = @backingInt(instance.Kind.image),
            };
            return .{ .instances = self.buf[0..1], .is_animating = false };
        }
    };
    var scene: ImgScene = .{ .uv = .{
        @floatFromInt(region.x),
        @floatFromInt(region.y),
        @floatFromInt(region.x + region.w),
        @floatFromInt(region.y + region.h),
    } };
    const rep = try verifyMotionSequence(&scene, 1, 16, 16, .{ 0, 0, 0, 1 }, .{});
    try std.testing.expect(rep.ok());

    var pixels: [16 * 16 * 4]u8 = @splat(0);
    var fb = cpu_raster.Framebuffer.init(16, 16, &pixels);
    const png_buf = try gpa.alloc(u8, cpu_raster.pngBufferSize(16, 16));
    defer gpa.free(png_buf);

    const Sink = struct {
        count: usize = 0,
        pub fn onFramePng(self: *@This(), _: u32, png_bytes: []const u8) !void {
            try std.testing.expect(png_bytes.len > 8);
            self.count += 1;
        }
    };
    var sink: Sink = .{};
    const captured = try captureAnomalyPngs(&scene, &rep, &fb, .{ 0, 0, 0, 1 }, null, img_atlas, null, png_buf, &sink);
    try std.testing.expectEqual(@as(usize, 1), captured);
    // Center of the 8x8 image at (4,4) -> pixel (8,8) must be green (0, 255, 0, 255).
    const center_off = (8 * 16 + 8) * 4;
    try std.testing.expectEqual(@as(u8, 0), pixels[center_off + 0]);
    try std.testing.expectEqual(@as(u8, 255), pixels[center_off + 1]);
    try std.testing.expectEqual(@as(u8, 0), pixels[center_off + 2]);
}

test "verifyActionSurfaceFrame enforces safe-area clearance, keyboard occlusion, inbox drops, and deadlock" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    var buf: [256]instance.Instance = @splat(.{});
    const dark = theme.resolve(true);

    var ms = mobile.MobileState.init(393, 852, 3.0).?;
    try std.testing.expect(ms.setSafeAreaInsets(.{ .top = 59.0, .right = 0.0, .bottom = 34.0, .left = 0.0 }, 0, 3.0));

    var ui = kit.DrawBuilder.init(&buf, dark, ga);
    try ui.rect(0, 0, 393, 852, dark.bg, .{ 0, 0, 0, 0 }, 0, 0);
    try ui.card(16, 75, 361, 60, 10, false);
    try ui.textBox(28, 92, 320, 24, "Mobile Input Field", 14, dark.text_primary, .clip, 0.0);

    var surface = a11y.ActionSurface.init(1);
    const clean_items = [_]a11y.ActionItem{
        a11y.ActionItem.initWithCaps(10, "Message", a11y.ActionItem.DEFAULT_UI_INPUT_CAPS, true, .{ 16, 200, 361, 44 }),
        a11y.ActionItem.initWithCaps(11, "Send", a11y.ActionItem.DEFAULT_UI_BUTTON_CAPS, true, .{ 16, 740, 361, 44 }),
    };
    surface.publish(&clean_items);
    try surface.focusById(10);

    // Clean portrait frame passes.
    const clean_rep = verifyActionSurfaceFrame(ui.slice(), &surface, &ms, dark.bg, 0, .{});
    try std.testing.expect(clean_rep.ok());

    // Open keyboard (336pt) while focused input sits at y=600..644 (bottom 644 > 852 - 336 = 516) -> keyboard_occlusion!
    try std.testing.expect(ms.setKeyboardInset(336.0, true));
    const occluded_items = [_]a11y.ActionItem{
        a11y.ActionItem.initWithCaps(10, "Message", a11y.ActionItem.DEFAULT_UI_INPUT_CAPS, true, .{ 16, 600, 361, 44 }),
    };
    surface.publish(&occluded_items);
    try surface.focusById(10);
    const kbd_rep = verifyActionSurfaceFrame(ui.slice(), &surface, &ms, dark.bg, 0, .{});
    try std.testing.expect(!kbd_rep.ok());
    try std.testing.expectEqual(ActionSurfaceViolationKind.keyboard_occlusion, kbd_rep.first_violation);
    try std.testing.expectEqual(@as(u32, 10), kbd_rep.offending_action_id);
    try std.testing.expectEqual(@as(u32, 1), kbd_rep.keyboard_occlusion_violations);

    // Safe-area violation: button placed in top Dynamic Island (y=12 < top=59).
    try std.testing.expect(ms.setKeyboardInset(0.0, false));
    const notch_items = [_]a11y.ActionItem{
        a11y.ActionItem.initWithCaps(12, "TopBtn", a11y.ActionItem.DEFAULT_UI_BUTTON_CAPS, true, .{ 16, 12, 120, 40 }),
    };
    surface.publish(&notch_items);
    const sa_rep = verifyActionSurfaceFrame(ui.slice(), &surface, &ms, dark.bg, 0, .{});
    try std.testing.expect(!sa_rep.ok());
    try std.testing.expectEqual(ActionSurfaceViolationKind.safe_area_clearance, sa_rep.first_violation);
    try std.testing.expectEqual(@as(u32, 12), sa_rep.offending_action_id);

    // ActionInbox drop violation.
    surface.publish(&clean_items);
    const drop_rep = verifyActionSurfaceFrame(ui.slice(), &surface, &ms, dark.bg, 2, .{});
    try std.testing.expect(!drop_rep.ok());
    try std.testing.expectEqual(ActionSurfaceViolationKind.action_inbox_drop, drop_rep.first_violation);
    try std.testing.expectEqual(@as(u64, 2), drop_rep.action_inbox_drops);

    // All-disabled foreground deadlock violation.
    const disabled_items = [_]a11y.ActionItem{
        a11y.ActionItem.initWithCaps(11, "Send", a11y.ActionItem.DEFAULT_UI_BUTTON_CAPS, false, .{ 16, 740, 361, 44 }),
    };
    surface.publish(&disabled_items);
    const dead_rep = verifyActionSurfaceFrame(ui.slice(), &surface, &ms, dark.bg, 0, .{});
    try std.testing.expect(!dead_rep.ok());
    try std.testing.expectEqual(ActionSurfaceViolationKind.deadlock, dead_rep.first_violation);
}

test "verifyActionSurfaceFrame fails closed on invalid inputs, bad safe-area/keyboard insets, and separates keyboard from safe-area" {
    const dark = theme.resolve(true);
    var ms = mobile.MobileState.init(393, 852, 3.0).?;
    try std.testing.expect(ms.setSafeAreaInsets(.{ .top = 59.0, .right = 0.0, .bottom = 34.0, .left = 0.0 }, 0, 3.0));

    var surface = a11y.ActionSurface.init(1);
    const items = [_]a11y.ActionItem{
        a11y.ActionItem.initWithCaps(10, "Message", a11y.ActionItem.DEFAULT_UI_INPUT_CAPS, true, .{ 16, 200, 361, 44 }),
    };
    surface.publish(&items);
    try surface.focusById(10);

    // 1. Invalid instance kind (255) must fail closed in all build modes (Debug/ReleaseSafe/ReleaseFast).
    const bad_insts = [_]instance.Instance{
        .{ .kind = 255, .rect = .{ 0, 0, 10, 10 }, .fill_rgba = dark.bg },
    };
    const bad_inst_rep = verifyActionSurfaceFrame(&bad_insts, &surface, &ms, dark.bg, 0, .{});
    try std.testing.expect(!bad_inst_rep.ok());
    try std.testing.expectEqual(ActionSurfaceViolationKind.ui_verifier, bad_inst_rep.first_violation);

    // 2. Non-finite min_aa_ratio must fail closed.
    const nan_aa_rep = verifyActionSurfaceFrame(&.{}, &surface, &ms, dark.bg, 0, .{
        .min_aa_ratio = std.math.nan(f32),
    });
    try std.testing.expect(!nan_aa_rep.ok());
    try std.testing.expectEqual(ActionSurfaceViolationKind.ui_verifier, nan_aa_rep.first_violation);

    // 3. Invalid safe_area (negative top) must fail closed with safe_area_clearance.
    var bad_sa_ms = ms;
    bad_sa_ms.safe_area.top = -1.0;
    const bad_sa_rep = verifyActionSurfaceFrame(&.{}, &surface, &bad_sa_ms, dark.bg, 0, .{});
    try std.testing.expect(!bad_sa_rep.ok());
    try std.testing.expectEqual(ActionSurfaceViolationKind.safe_area_clearance, bad_sa_rep.first_violation);
    try std.testing.expect(bad_sa_rep.safe_area_violations > 0);

    // 4. Collapsed safe_area (left + right >= width) must fail closed.
    var collapsed_sa_ms = ms;
    collapsed_sa_ms.safe_area = .{ .top = 0.0, .right = 200.0, .bottom = 0.0, .left = 200.0 };
    const collapsed_rep = verifyActionSurfaceFrame(&.{}, &surface, &collapsed_sa_ms, dark.bg, 0, .{});
    try std.testing.expect(!collapsed_rep.ok());
    try std.testing.expectEqual(ActionSurfaceViolationKind.safe_area_clearance, collapsed_rep.first_violation);

    // 5. Non-finite keyboard inset while keyboard_visible == true must fail closed with keyboard_occlusion.
    var bad_kbd_ms = ms;
    bad_kbd_ms.keyboard_visible = true;
    bad_kbd_ms.keyboard_inset_bottom = std.math.nan(f32);
    const bad_kbd_rep = verifyActionSurfaceFrame(&.{}, &surface, &bad_kbd_ms, dark.bg, 0, .{});
    try std.testing.expect(!bad_kbd_rep.ok());
    try std.testing.expectEqual(ActionSurfaceViolationKind.keyboard_occlusion, bad_kbd_rep.first_violation);

    // 6. Safe-area bottom > keyboard_inset_bottom must NOT trigger keyboard_occlusion when require_safe_area_clearance == false.
    var sep_ms = ms;
    sep_ms.safe_area = .{ .top = 0.0, .right = 0.0, .bottom = 100.0, .left = 0.0 };
    try std.testing.expect(sep_ms.setKeyboardInset(20.0, true));
    // Input bottom = 770 + 44 = 814 <= 852 - 20 = 832 (clear of keyboard), even though > 852 - 100 = 752 (safe area).
    const low_items = [_]a11y.ActionItem{
        a11y.ActionItem.initWithCaps(10, "Message", a11y.ActionItem.DEFAULT_UI_INPUT_CAPS, true, .{ 16, 770, 361, 44 }),
    };
    surface.publish(&low_items);
    try surface.focusById(10);
    const bg_inst = [_]instance.Instance{
        .{ .rect = .{ 0, 0, 393, 852 }, .fill_rgba = dark.bg },
    };
    const sep_rep = verifyActionSurfaceFrame(&bg_inst, &surface, &sep_ms, dark.bg, 0, .{
        .density = .{ .min_glyphs = 0, .max_empty_area_ratio = 1.0, .min_cursor_regions = 0, .cursor_count = 0 },
        .require_safe_area_clearance = false,
        .require_keyboard_clearance_for_focused_input = true,
    });
    try std.testing.expect(sep_rep.ok());
    try std.testing.expectEqual(@as(u32, 0), sep_rep.keyboard_occlusion_violations);
}

const screen_test = @import("screen_test.zig");
const ViewportMetrics = @import("viewport.zig").ViewportMetrics;

test "interaction: draw order can block a center despite passing geometry" {
    const t = std.testing;
    var buf: [4]instance.Instance = undefined;
    const dark = theme.preset(.dark);
    var ui = kit.HeadlessDrawBuilder.initHeadless(&buf, dark);
    try ui.rectId(10, 10, 40, 20, dark.surface, dark.border, 1, 2, 101);
    try ui.rectId(25, 15, 20, 10, dark.accent, dark.border, 1, 2, 202);
    try t.expect(verifyInstances(ui.slice(), 64, 64, dark.surface, 4.5).ok());
    try t.expectEqual(@as(?u32, 202), ui.hitTest(30, 20));

    const vp = try ViewportMetrics.desktop(64, 64, 1);
    var actions = a11y.ActionSurface.init(1);
    const back = a11y.ActionItem.init(101, "Back", true, buf[0].rect);
    var front = a11y.ActionItem.init(202, "Front", true, buf[1].rect);
    actions.publish(&.{ back, front });
    try t.expectError(error.UnreachableControl, screen_test.verify(vp, ui.slice(), dark.bg, &actions));

    // A disabled item still intercepts input above an enabled action.
    front.enabled = false;
    actions.publish(&.{ back, front });
    try t.expectError(error.UnreachableControl, screen_test.verify(vp, ui.slice(), dark.bg, &actions));
    actions.publish(&.{ front, back });
    try t.expect(actions.isTopmostAtPoint(1, 30, 20));
    try t.expectError(error.WrongHit, screen_test.verify(vp, ui.slice(), dark.bg, &actions));
    std.mem.swap(instance.Instance, &buf[0], &buf[1]);
    try screen_test.verify(vp, ui.slice(), dark.bg, &actions);
    try t.expectEqual(@as(?u32, 101), ui.hitTest(30, 20));
}

test "interaction: tracked body clears inset but shadow paints inside it" {
    const t = std.testing;
    const shadow: instance.Instance = .{
        .node_id = 7,
        .rect = .{ 10, 12, 20, 10 },
        .fill_rgba = .{ 1, 1, 1, 1 },
        .shadow_rgba = .{ 0, 0, 0, 1 },
        .shadow_blur = 4,
        .shadow_offset_y = -5,
    };
    try t.expectEqual(0, countSafeAreaViolations(&.{shadow}, 7, 64, 64, .{ 10, 0, 0, 0 }));
    var pixels: [64 * 64 * 4]u8 = @splat(0);
    var fb = cpu_raster.Framebuffer.init(64, 64, &pixels);
    cpu_raster.rasterizeOverlayWithAtlas(&fb, &.{shadow}, null, null);
    const reference: [64 * 64 * 4]u8 = @splat(0);
    const top: cpu_raster.PixelRect = .{ .x0 = 0, .y0 = 0, .x1 = 64, .y1 = 10 };
    try t.expect(try firstCutoutChange(&fb, &reference, top) != null);
    try t.expect(pixels[(8 * 64 + 20) * 4 + 3] > 0);
    try t.expectEqual(@as(?u32, null), kit.hitTest(&.{shadow}, 20, 8));

    var actions = a11y.ActionSurface.init(1);
    actions.publish(&.{a11y.ActionItem.init(7, "Open", true, shadow.rect)});
    var vp = try ViewportMetrics.desktop(64, 64, 1);
    vp.safe_area.top = 10;
    const clear = [4]f32{ 0, 0, 0, 0 };
    try t.expectError(error.UnsafeContent, screen_test.verify(vp, &.{shadow}, clear, &actions));
    var clipped = shadow;
    clipped.flags = instance.Instance.FLAG_CLIP_ENABLED;
    clipped.clip_rect = .{ 0, 10, 64, 54 };
    try screen_test.verify(vp, &.{clipped}, clear, &actions);
    fb.clear(clear);
    cpu_raster.rasterizeOverlayWithAtlas(&fb, &.{clipped}, null, null);
    try t.expect(try firstCutoutChange(&fb, &reference, top) == null);
}

test "interaction: anonymous button glyph passes through, tagged glyph takes the center" {
    const t = std.testing;
    const clear = [4]f32{ 0, 0, 0, 1 };
    var actions = a11y.ActionSurface.init(1);
    actions.publish(&.{a11y.ActionItem.init(5, "X", true, .{ 10, 10, 60, 32 })});
    for ([_]f32{ 1, 1.5, 2 }) |scale| {
        var buf: [8]instance.Instance = undefined;
        var ui = kit.HeadlessDrawBuilder.initHeadless(&buf, theme.preset(.dark));
        try ui.atlas.setScaleFactor(scale);
        try ui.button(10, 10, 60, 32, "X", 16, @splat(1), @splat(0), clear, 2, 5);
        const vp = try ViewportMetrics.desktop(80, 64, scale);
        try t.expectEqual(@backingInt(instance.Kind.glyph), buf[1].kind);
        try t.expectEqual(@as(?u32, 5), ui.hitTest(40, 26));
        try screen_test.verify(vp, ui.slice(), clear, &actions);
        buf[1].node_id = 9;
        try t.expectEqual(@as(?u32, 9), ui.hitTest(40, 26));
        try t.expectError(error.WrongHit, screen_test.verify(vp, ui.slice(), clear, &actions));
        try t.expectError(error.MissingHit, screen_test.verify(vp, &.{}, clear, &actions));

        // Picking the correct ID alone cannot establish visible control ink.
        buf[0].fill_rgba = @splat(0);
        try t.expectEqual(@as(?u32, 5), kit.hitTest(buf[0..1], 40, 26));
        try t.expectError(error.InvisibleControl, screen_test.verify(vp, buf[0..1], clear, &actions));
    }
}

test "interaction: fractional inset at the nominal edge of an antialiased stroke" {
    const t = std.testing;
    var actions = a11y.ActionSurface.init(1);
    const button: instance.Instance = .{ .node_id = 1, .rect = .{ 8, 24, 32, 24 }, .fill_rgba = @splat(1) };
    actions.publish(&.{a11y.ActionItem.init(1, "Open", true, button.rect)});
    const stroke: instance.Instance = .{ .kind = @backingInt(instance.Kind.segment), .rect = .{ 8, 10.75, 40, 10.75 }, .border_width = 2, .fill_rgba = @splat(1) };
    const draw = [_]instance.Instance{ button, stroke };
    var vp = try ViewportMetrics.desktop(64, 64, 1);
    vp.safe_area.top = 10;
    try t.expectError(error.UnsafeContent, screen_test.verify(vp, &draw, @splat(0), &actions));
    vp.safe_area.top = 9.75;
    try screen_test.verify(vp, &draw, @splat(0), &actions);
    var pixels: [64 * 64 * 4]u8 = @splat(0);
    var fb = cpu_raster.Framebuffer.init(64, 64, &pixels);
    cpu_raster.rasterizeOverlayWithAtlas(&fb, &draw, null, null);
    const reference: [64 * 64 * 4]u8 = @splat(0);
    const changed = try firstCutoutChange(&fb, &reference, .{ .x0 = 20, .y0 = 0, .x1 = 40, .y1 = 10 });
    try t.expectEqual([2]u32{ 20, 9 }, changed.?);
    try t.expectEqual(64, pixels[(9 * 64 + 20) * 4 + 3]);

    // At 2x the last sample strictly above 9.75 dp is at 9.25 dp.
    var large: [128 * 128 * 4]u8 = @splat(0);
    const blank = large;
    var scaled = cpu_raster.Framebuffer.initScaled(128, 128, 2, &large);
    cpu_raster.rasterizeOverlayWithAtlas(&scaled, &draw, null, null);
    try t.expect(try firstCutoutChange(&scaled, &blank, .{ .x0 = 40, .y0 = 0, .x1 = 80, .y1 = 19 }) == null);
    try t.expect(large[(19 * 128 + 40) * 4 + 3] > 0);
}

test "interaction: cutout uses physical half-open bounds and rejects invalid references" {
    const t = std.testing;
    var seed: u64 = 0xa8c7_061d;
    var reference: [16 * 8 * 4]u8 = undefined;
    for (&reference) |*v| v.* = @truncate(splitMix64(&seed));
    var pixels = reference;
    const fb = cpu_raster.Framebuffer.initScaled(16, 8, 2, &pixels);
    const area: cpu_raster.PixelRect = .{ .x0 = 3, .y0 = 1, .x1 = 12, .y1 = 6 };
    for (0..128) |_| {
        const i: usize = @intCast(splitMix64(&seed) % pixels.len);
        pixels[i] ^= 1;
        const x: u32 = @intCast((i / 4) % 16);
        const y: u32 = @intCast(i / 64);
        const expected: ?[2]u32 = if (x >= 3 and x < 12 and y >= 1 and y < 6) .{ x, y } else null;
        try t.expectEqual(expected, try firstCutoutChange(&fb, &reference, area));
        pixels[i] ^= 1;
    }
    try t.expectError(error.AliasedReference, firstCutoutChange(&fb, &pixels, area));
    try t.expectError(error.InvalidLength, firstCutoutChange(&fb, reference[1..], area));
    try t.expectError(error.InvalidCutout, firstCutoutChange(&fb, &reference, .{ .x0 = 3, .x1 = 3, .y0 = 0, .y1 = 1 }));
    try t.expectError(error.InvalidCutout, firstCutoutChange(&fb, &reference, .{ .x0 = 0, .x1 = 17, .y0 = 0, .y1 = 1 }));
}
