//! Mobile C-ABI & Layout Verification Demo
//!
//! Exercises Portrait (Dynamic Island safe-area), Landscape (cutout side insets), and
//! Soft-Keyboard-Open layouts through `burin.mobile.MobileState`, `kit.DrawBuilder`,
//! and `ui_verifier.verifyInstances`, then validates deterministic multi-touch, pinch,
//! pan, UTF-8 IME, and lifecycle event replay hash parity.

const std = @import("std");
const burin = @import("burin");

fn assertApproxEq(actual: f32, expected: f32) !void {
    if (@abs(actual - expected) > 0.001) return error.UnexpectedSafeAreaViewport;
}

fn verifyMobileLayout(
    label: []const u8,
    st: *const burin.mobile.MobileState,
    expected_vp: burin.mobile.UsableViewport,
    atlas: *burin.atlas.GlyphAtlas,
) !usize {
    const vp = st.usableViewport();
    try assertApproxEq(vp.x, expected_vp.x);
    try assertApproxEq(vp.y, expected_vp.y);
    try assertApproxEq(vp.w, expected_vp.w);
    try assertApproxEq(vp.h, expected_vp.h);
    if (vp.w <= 0 or vp.h <= 0) return error.EmptyUsableViewport;

    var buf: [2048]burin.instance.Instance = undefined;
    const dark = burin.theme.DARK;
    var ui = burin.kit.DrawBuilder.init(&buf, &dark, atlas);

    // Background canvas
    try ui.rect(0, 0, @floatFromInt(st.width), @floatFromInt(st.height), dark.bg, .{ 0, 0, 0, 0 }, 0, 0);

    // Safe-area content container
    const pad: f32 = 16.0;
    const card_x = vp.x + pad;
    const card_y = vp.y + pad;
    const card_w = @max(64.0, vp.w - pad * 2.0);
    const header_h: f32 = 52.0;

    try ui.rectId(card_x, card_y, card_w, header_h, dark.surface, dark.border, 1.0, 12.0, 100);
    _ = try ui.textStyled(card_x + 14.0, card_y + 18.0, label, .{
        .px_height = 14,
        .weight = .semibold,
        .color = dark.text_primary,
    });

    // Primary action button pinned inside usable viewport bottom (above home indicator or IME)
    const btn_h: f32 = 44.0;
    const btn_y = vp.y + vp.h - pad - btn_h;
    if (btn_y > card_y + header_h + 12.0) {
        try ui.rectId(card_x, btn_y, card_w, btn_h, dark.accent, .{ 0, 0, 0, 0 }, 0, 10.0, 101);
        _ = try ui.textStyled(card_x + 14.0, btn_y + 14.0, "Submit", .{
            .px_height = 14,
            .weight = .semibold,
            .color = dark.bg,
        });
    }

    const rep = burin.ui_verifier.verifyInstances(
        ui.slice(),
        @floatFromInt(st.width),
        @floatFromInt(st.height),
        dark.bg,
        4.5,
    );
    if (!rep.ok()) {
        std.debug.print(
            "[mobile-demo] layout '{s}' failed ui_verifier: clip={d} bounds={d} contrast={d} total={d}\n",
            .{ label, rep.clip_violations, rep.bounds_violations, rep.contrast_violations, rep.totalViolations() },
        );
        return error.LayoutVerificationFailed;
    }
    return ui.len;
}

fn runDeterministicReplay() !u64 {
    var st = burin.mobile.MobileState.init(393, 852, 3.0) orelse return error.InvalidMobileConfig;
    if (!st.setSafeAreaInsets(.{ .top = 59.0, .right = 0.0, .bottom = 34.0, .left = 0.0 }, 0, 3.0)) {
        return error.InvalidSafeArea;
    }
    if (!st.injectTouch(.{
        .touch_id = 1,
        .surface_id = 1,
        .phase = @backingInt(burin.mobile.TouchPhase.began),
        .is_primary = 1,
        .logical_x = 180.0,
        .logical_y = 420.0,
        .pressure = 0.8,
        .radius_px = 14.0,
    })) return error.InvalidTouch;
    if (!st.injectTouch(.{
        .touch_id = 2,
        .surface_id = 1,
        .phase = @backingInt(burin.mobile.TouchPhase.began),
        .is_primary = 0,
        .logical_x = 240.0,
        .logical_y = 440.0,
        .pressure = 0.7,
        .radius_px = 15.0,
    })) return error.InvalidTouch;
    if (!st.injectPinch(.{
        .surface_id = 1,
        .phase = @backingInt(burin.mobile.GesturePhase.changed),
        .focal_x = 210.0,
        .focal_y = 430.0,
        .scale = 1.35,
        .velocity = 0.25,
    })) return error.InvalidPinch;
    if (!st.injectPan(.{
        .surface_id = 1,
        .phase = @backingInt(burin.mobile.GesturePhase.changed),
        .finger_count = 2,
        .translation_x = -18.5,
        .translation_y = 32.0,
        .velocity_x = -90.0,
        .velocity_y = 140.0,
    })) return error.InvalidPan;
    if (!st.setKeyboardInset(336.0, true)) return error.InvalidKeyboardInset;
    if (!st.setImePreedit("mob", 3)) return error.InvalidIme;
    if (!st.commitIme("mobile")) return error.InvalidIme;
    if (!st.setLifecycle(@backingInt(burin.mobile.LifecycleState.background))) return error.InvalidLifecycle;
    if (st.active_touch_count != 0 or st.shouldTick()) return error.LifecycleInvariantFailed;
    return st.stateHash64();
}

pub fn main() !void {
    const atlas = try std.heap.page_allocator.create(burin.atlas.GlyphAtlas);
    defer std.heap.page_allocator.destroy(atlas);
    atlas.reset();

    // 1. Portrait with Dynamic Island (59pt top) + Home Indicator (34pt bottom)
    var portrait = burin.mobile.MobileState.init(393, 852, 3.0) orelse return error.InvalidMobileConfig;
    if (!portrait.setSafeAreaInsets(.{ .top = 59.0, .right = 0.0, .bottom = 34.0, .left = 0.0 }, 0, 3.0)) {
        return error.InvalidSafeArea;
    }
    const n_portrait = try verifyMobileLayout(
        "Portrait Safe Area",
        &portrait,
        .{ .x = 0.0, .y = 59.0, .w = 393.0, .h = 759.0 },
        atlas,
    );

    // 2. Landscape with side display cutouts (59pt left/right) + home bar (21pt bottom)
    var landscape = burin.mobile.MobileState.init(852, 393, 3.0) orelse return error.InvalidMobileConfig;
    if (!landscape.setSafeAreaInsets(.{ .top = 0.0, .right = 59.0, .bottom = 21.0, .left = 59.0 }, 1, 3.0)) {
        return error.InvalidSafeArea;
    }
    const n_landscape = try verifyMobileLayout(
        "Landscape Cutout",
        &landscape,
        .{ .x = 59.0, .y = 0.0, .w = 734.0, .h = 372.0 },
        atlas,
    );

    // 3. Portrait with Soft Keyboard Open (336pt IME inset overrides 34pt home indicator)
    var keyboard_open = portrait;
    if (!keyboard_open.setKeyboardInset(336.0, true)) return error.InvalidKeyboardInset;
    const n_keyboard = try verifyMobileLayout(
        "Soft Keyboard Open",
        &keyboard_open,
        .{ .x = 0.0, .y = 59.0, .w = 393.0, .h = 457.0 },
        atlas,
    );

    // 3b. Verify Tier 3 GPU instanced shader exports & 3x HiDPI GlyphAtlas generation tracking
    try atlas.setScaleFactor(3.0);
    const gen_before = atlas.generation;
    var gpu_glyph_buf: [128]burin.instance.Instance = undefined;
    var gpu_glyph_count: u32 = 0;
    try atlas.emitTextWeighted(
        &gpu_glyph_buf,
        &gpu_glyph_count,
        "Burin Tier 3 \xE2\x80\x94 3x HiDPI \xE2\x80\xA2 GPU",
        16.0,
        64.0,
        16,
        .semibold,
        burin.theme.DARK.text_primary,
        null,
    );
    if (gpu_glyph_count == 0 or atlas.generation == gen_before) return error.AtlasGenerationDidNotAdvance;
    const metal_shader = comptime burin.shader_gen.comptimeEmit(.native_metal);
    const gles3_vs = comptime burin.shader_gen.comptimeEmit(.webgl2_vertex);
    const gles3_fs = comptime burin.shader_gen.comptimeEmit(.webgl2_fragment);
    if (metal_shader.len < 1024 or gles3_vs.len < 256 or gles3_fs.len < 512) return error.InvalidEmbeddedShaders;

    // 4. Deterministic event replay hash parity
    const h1 = try runDeterministicReplay();
    const h2 = try runDeterministicReplay();
    if (h1 == 0 or h1 != h2) return error.ReplayParityMismatch;

    std.debug.print(
        "[mobile-demo] PASS portrait={d} insts, landscape={d} insts, keyboard={d} insts, replay_hash=0x{x:0>16}\n",
        .{ n_portrait, n_landscape, n_keyboard, h1 },
    );
}
