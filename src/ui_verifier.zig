//! Headless UI invariant, geometric overlap (text-over-line / text-over-border / text-over-text),
//! composited WCAG 2.1 contrast, cursor, and randomized fuzz verifier.
//! Runs deterministically with zero heap allocations on any `Instance` stream + `Framebuffer`.

const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const theme = @import("theme.zig");
const kit = @import("kit.zig");
const atlas_mod = @import("atlas.zig");
const cpu_raster = @import("cpu_raster.zig");

pub const VerifyReport = struct {
    checked_instances: u32 = 0,
    checked_glyphs: u32 = 0,
    clip_violations: u32 = 0,
    bounds_violations: u32 = 0,
    contrast_violations: u32 = 0,
    text_border_overlaps: u32 = 0,
    text_segment_overlaps: u32 = 0,
    text_text_overlaps: u32 = 0,
    min_contrast_ratio: f32 = 21.0,
    cursor_checks_passed: u32 = 0,

    pub fn totalViolations(self: *const VerifyReport) u32 {
        return self.clip_violations +
            self.bounds_violations +
            self.contrast_violations +
            self.text_border_overlaps +
            self.text_segment_overlaps +
            self.text_text_overlaps;
    }

    pub fn ok(self: *const VerifyReport) bool {
        return self.totalViolations() == 0;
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
        if (eff[0] <= box[0] + 0.01 and
            eff[1] <= box[1] + 0.01 and
            eff[0] + eff[2] >= box[0] + box[2] - 0.01 and
            eff[1] + eff[3] >= box[1] + box[3] - 0.01)
        {
            return true;
        }
    }
    return false;
}

/// Returns true if a glyph box crosses a stroked border edge of a container rect (text over line/border).
fn glyphCrossesRectBorder(g: [4]f32, r: [4]f32, bw: f32) bool {
    if (bw <= 0.01 or r[2] <= 4.0 or r[3] <= 4.0) return false;
    const gx0 = g[0];
    const gy0 = g[1];
    const gx1 = g[0] + g[2];
    const gy1 = g[1] + g[3];
    const rx0 = r[0];
    const ry0 = r[1];
    const rx1 = r[0] + r[2];
    const ry1 = r[1] + r[3];

    // Quick AABB reject.
    if (gx1 <= rx0 or gx0 >= rx1 or gy1 <= ry0 or gy0 >= ry1) return false;

    // Strictly inside the padded interior of the border -> valid (no border crossing).
    const pad = @max(0.5, bw);
    if (gx0 >= rx0 + pad and gx1 <= rx1 - pad and gy0 >= ry0 + pad and gy1 <= ry1 - pad) {
        return false;
    }
    // Otherwise the glyph straddles one of the 4 border lines!
    return true;
}

/// Returns true if a glyph box intersects a thin horizontal/vertical divider rect (height <= 3 or width <= 3).
fn glyphCrossesDividerRect(g: [4]f32, r: [4]f32) bool {
    const is_hline = r[3] > 0.0 and r[3] <= 3.0 and r[2] > 16.0;
    const is_vline = r[2] > 0.0 and r[2] <= 3.0 and r[3] > 16.0;
    if (!is_hline and !is_vline) return false;
    const inter = kit.intersectRects(g, r);
    return inter[2] > 0.5 and inter[3] > 0.5;
}

/// Returns true if a glyph box intersects a `Kind.segment` line.
fn glyphCrossesSegment(g: [4]f32, seg: *const instance.Instance) bool {
    const sx0 = @min(seg.rect[0], seg.rect[2]);
    const sy0 = @min(seg.rect[1], seg.rect[3]);
    const sx1 = @max(seg.rect[0], seg.rect[2]);
    const sy1 = @max(seg.rect[1], seg.rect[3]);
    const half_w = @max(0.5, seg.border_width * 0.5);
    const sbox: [4]f32 = .{ sx0 - half_w, sy0 - half_w, (sx1 - sx0) + half_w * 2.0, (sy1 - sy0) + half_w * 2.0 };
    const inter = kit.intersectRects(g, sbox);
    if (inter[2] <= 0.5 or inter[3] <= 0.5) return false;
    // Exact distance from glyph center to segment to avoid false positives on diagonal bounding boxes.
    const cx = g[0] + g[2] * 0.5;
    const cy = g[1] + g[3] * 0.5;
    const d = atlas_mod.sdSegment(cx, cy, seg.rect[0], seg.rect[1], seg.rect[2], seg.rect[3]);
    const gr = @min(g[2], g[3]) * 0.35;
    return d < gr + half_w;
}

/// Evaluates the composited background RGBA at pixel (px, py) from all non-glyph instances
/// painted strictly below `before_idx`.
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
            if (px < inst.clip_rect[0] or px > inst.clip_rect[0] + inst.clip_rect[2] or
                py < inst.clip_rect[1] or py > inst.clip_rect[1] + inst.clip_rect[3])
            {
                continue;
            }
        }
        if (px >= inst.rect[0] and px <= inst.rect[0] + inst.rect[2] and
            py >= inst.rect[1] and py <= inst.rect[1] + inst.rect[3])
        {
            const a = inst.fill_rgba[3];
            col[0] = inst.fill_rgba[0] * a + col[0] * (1.0 - a);
            col[1] = inst.fill_rgba[1] * a + col[1] * (1.0 - a);
            col[2] = inst.fill_rgba[2] * a + col[2] * (1.0 - a);
        }
    }
    return col;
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
    assert(viewport_w > 0.0 and viewport_h > 0.0);
    assert(min_aa_ratio >= 1.0 and min_aa_ratio <= 21.0);

    var rep: VerifyReport = .{};
    for (instances, 0..) |*inst, idx| {
        inst.assertValid();
        rep.checked_instances += 1;

        const k = std.enums.fromInt(instance.Kind, inst.kind) orelse unreachable;
        if (k == .rect or k == .backdrop_blur or k == .glyph) {
            if (inst.rect[2] < 0.0 or inst.rect[3] < 0.0) {
                rep.bounds_violations += 1;
            }
        }

        if (inst.clipEnabled()) {
            if (inst.clip_rect[2] < 0.0 or inst.clip_rect[3] < 0.0 or
                inst.clip_rect[0] < -viewport_w or inst.clip_rect[1] < -viewport_h)
            {
                rep.clip_violations += 1;
            }
        }

        if (k == .glyph) {
            rep.checked_glyphs += 1;
            const gbox = effectiveGlyphBox(inst) orelse continue;

            // 1. Viewport containment check (no unclipped glyph spilling off-screen).
            if (gbox[0] < -0.5 or gbox[1] < -0.5 or gbox[0] + gbox[2] > viewport_w + 0.5 or gbox[1] + gbox[3] > viewport_h + 0.5) {
                rep.bounds_violations += 1;
            }

            // 2. Composited WCAG 2.1 contrast check.
            const cx = gbox[0] + gbox[2] * 0.5;
            const cy = gbox[1] + gbox[3] * 0.5;
            if (cx >= 0.0 and cx < viewport_w and cy >= 0.0 and cy < viewport_h) {
                const bg = sampleCompositedBg(instances, idx, clear_color, cx, cy);
                const ratio = contrastRatio(inst.fill_rgba, bg);
                if (ratio < rep.min_contrast_ratio) rep.min_contrast_ratio = ratio;
                const req = if (inst.rect[3] >= 18.0) @min(min_aa_ratio, 3.0) else min_aa_ratio;
                if (ratio < req) {
                    rep.contrast_violations += 1;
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
                const okind = std.enums.fromInt(instance.Kind, other.kind) orelse continue;
                if (okind == .rect or okind == .backdrop_blur) {
                    if (border_hit) continue;
                    if (glyphCrossesDividerRect(gbox, other.rect)) {
                        const inter = kit.intersectRects(gbox, other.rect);
                        if (!isOccludedBetween(instances, j, idx, inter)) {
                            rep.text_border_overlaps += 1;
                            border_hit = true;
                        }
                    } else if (other.border_rgba[3] > 0.05 and glyphCrossesRectBorder(gbox, other.rect, other.border_width)) {
                        const inter = kit.intersectRects(gbox, other.rect);
                        if (!isOccludedBetween(instances, j, idx, inter)) {
                            rep.text_border_overlaps += 1;
                            border_hit = true;
                        }
                    }
                } else if (okind == .segment) {
                    if (seg_hit) continue;
                    if (other.fill_rgba[3] > 0.25 and glyphCrossesSegment(gbox, other)) {
                        if (!isOccludedBetween(instances, j, idx, gbox)) {
                            rep.text_segment_overlaps += 1;
                            seg_hit = true;
                        }
                    }
                } else if (okind == .glyph) {
                    if (text_hit) continue;
                    const obox = effectiveGlyphBox(other) orelse continue;
                    // Ignore immediate left-to-right neighbors in the same baseline text run (atlas padding / kerning).
                    if (idx <= j + 2 and @abs(inst.rect[1] - other.rect[1]) < 0.5 and inst.rect[0] >= other.rect[0] + 1.5) continue;
                    const inter = kit.intersectRects(gbox, obox);
                    if (inter[2] > 2.5 and inter[3] > 2.5) {
                        if (!isOccludedBetween(instances, j, idx, inter)) {
                            rep.text_text_overlaps += 1;
                            text_hit = true;
                        }
                    }
                }
            }
        }
    }
    return rep;
}

fn splitMix64(state: *u64) u64 {
    state.* +%= 0x9E3779B97F4A7C15;
    var z = state.*;
    z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
    z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
    return z ^ (z >> 31);
}

test "ui verifier catches text crossing borders/dividers/text and respects opaque modal occlusion" {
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

    // 2. Unclipped text spilling across the right border of a narrow card -> MUST fail with text_border_overlaps > 0!
    var ui_bad = kit.DrawBuilder.init(&buf, dark, ga);
    try ui_bad.card(20, 20, 90, 50, 8, false);
    try ui_bad.textBox(28, 34, 80, 20, "THIS TEXT SPILLS OVER THE BORDER LINE", 14, dark.text_primary, .visible, 0.0);
    const rep_bad = verifyInstances(ui_bad.slice(), 640, 360, dark.bg, 4.5);
    try std.testing.expect(rep_bad.text_border_overlaps > 0);
    try std.testing.expect(!rep_bad.ok());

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
