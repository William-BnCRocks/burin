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

fn proportionalHostMeasure(
    _: ?*anyopaque,
    text_ptr: [*]const u8,
    text_len: u32,
    max_width_pt: f32,
    font_size_pt: f32,
    weight: u8,
    out_width_pt: *f32,
    out_height_pt: *f32,
) callconv(.c) i32 {
    _ = text_ptr;
    const char_w = font_size_pt * (if (weight >= 2) @as(f32, 0.80) else @as(f32, 0.72));
    const raw_w = @as(f32, @floatFromInt(text_len)) * char_w;
    const lines: f32 = if (max_width_pt > 0.0) @max(1.0, @ceil(raw_w / max_width_pt)) else 1.0;
    out_width_pt.* = if (max_width_pt > 0.0) @min(@ceil(raw_w), max_width_pt) else @ceil(raw_w);
    out_height_pt.* = @ceil(lines * font_size_pt * 1.45);
    return 0;
}

fn verifyTier1WrappedCardParity() !void {
    const arena = try std.heap.page_allocator.create(burin.layout.LayoutArena);
    defer std.heap.page_allocator.destroy(arena);
    arena.initInPlace();

    const scales = [_]f32{ 1.0, 2.0, 3.0 };
    const widths = [_]f32{ 320.0, 393.0, 768.0 };
    const card_copy = "Tier 1 native card copy wrapping across phone and tablet widths";

    for (scales) |scale| {
        var st = burin.mobile.MobileState.init(393, 852, scale) orelse return error.InvalidMobileConfig;
        st.setTextMeasurer(proportionalHostMeasure, null);

        var prev_card_h: f32 = std.math.inf(f32);
        for (widths) |vw| {
            arena.reset();
            arena.setTextMeasurer(proportionalHostMeasure, null);
            _ = try arena.upsertNode(1, burin.layout.ROOT_PARENT_ID, .{
                .dir = .column,
                .padding = 16.0,
                .gap = 8.0,
                .fill_w = true,
                .fill_h = true,
            }, "root");
            const card_idx = try arena.upsertNode(2, 1, .{
                .dir = .column,
                .padding = 12.0,
                .gap = 6.0,
                .fill_w = true,
            }, "card");
            const body_idx = try arena.upsertNode(3, 2, .{
                .role = .text,
                .fill_w = true,
                .font_size = 15.0,
                .font_weight = 2,
                .wrap_text = true,
            }, card_copy);

            arena.computeLayout(vw, 852.0);
            const expected_body = st.measureText(card_copy, vw - 56.0, 15.0, 2);
            const body_h = arena.nodes[body_idx].target_rect[3];
            const card_h = arena.nodes[card_idx].target_rect[3];
            try assertApproxEq(body_h, expected_body.height_pt);
            try assertApproxEq(card_h, expected_body.height_pt + 24.0);
            if (card_h > prev_card_h + 0.001) return error.WrappedHeightMonotonicityFailed;
            prev_card_h = card_h;
        }
    }
}

const MobileExplorerHarness = struct {
    atlas: *burin.atlas.GlyphAtlas,
    ms: burin.mobile.MobileState = .{},
    surface: burin.a11y.ActionSurface = undefined,
    inbox: burin.a11y.ActionInbox(32) = .{},
    instances: [512]burin.instance.Instance = @splat(.{}),
    toggle_on: bool = false,
    submit_count: u32 = 0,
    text_buf: [64]u8 = @splat(0),
    text_len: usize = 0,
    inject_keyboard_occlusion_bug: bool = false,

    fn init(atlas_ptr: *burin.atlas.GlyphAtlas, inject_bug: bool) MobileExplorerHarness {
        var self: MobileExplorerHarness = .{
            .atlas = atlas_ptr,
            .inject_keyboard_occlusion_bug = inject_bug,
        };
        self.reset();
        return self;
    }

    pub fn reset(self: *MobileExplorerHarness) void {
        const p = burin.ui_explorer.DEFAULT_PROFILES[0];
        self.ms = burin.mobile.MobileState.init(p.width, p.height, p.scale_factor).?;
        _ = self.ms.setSafeAreaInsets(p.safe_area, p.orientation, p.scale_factor);
        self.surface.initInPlace(1);
        self.inbox.reset();
        self.toggle_on = false;
        self.submit_count = 0;
        const init_txt = "Hello";
        @memcpy(self.text_buf[0..init_txt.len], init_txt);
        self.text_len = init_txt.len;
        self.publishActions();
    }

    pub fn mobileState(self: *MobileExplorerHarness) *burin.mobile.MobileState {
        return &self.ms;
    }

    pub fn actionSurface(self: *MobileExplorerHarness) *burin.a11y.ActionSurface {
        return &self.surface;
    }

    fn layoutRects(self: *const MobileExplorerHarness) struct {
        toggle: [4]f32,
        input: [4]f32,
        submit: [4]f32,
    } {
        const vp = self.ms.usableViewport();
        const pad: f32 = 16.0;
        const x = vp.x + pad;
        const w = @max(120.0, vp.w - pad * 2.0);
        const header_h: f32 = 44.0;
        const row_h: f32 = 40.0;
        const toggle_y = vp.y + pad + header_h + 10.0;
        const input_y = if (self.inject_keyboard_occlusion_bug)
            @as(f32, @floatFromInt(self.ms.height)) - self.ms.safe_area.bottom - row_h - 16.0
        else
            @min(toggle_y + row_h + 10.0, vp.y + vp.h - row_h - 6.0);
        const submit_y = @min(input_y + row_h + 10.0, vp.y + vp.h - row_h - 6.0);
        return .{
            .toggle = .{ x, toggle_y, w, row_h },
            .input = .{ x, input_y, w, row_h },
            .submit = .{ x, submit_y, w, row_h },
        };
    }

    fn publishActions(self: *MobileExplorerHarness) void {
        const r = self.layoutRects();
        var items = [_]burin.a11y.ActionItem{
            burin.a11y.ActionItem.initWithCaps(201, "Notifications", burin.a11y.ActionItem.DEFAULT_UI_TOGGLE_CAPS, true, r.toggle),
            burin.a11y.ActionItem.initWithCaps(202, "Composer", burin.a11y.ActionItem.DEFAULT_UI_INPUT_CAPS, true, r.input),
            burin.a11y.ActionItem.initWithCaps(203, "Send", burin.a11y.ActionItem.DEFAULT_UI_BUTTON_CAPS, true, r.submit),
        };
        items[0].checked = self.toggle_on;
        self.surface.publish(&items);
    }

    pub fn applyStep(self: *MobileExplorerHarness, step: burin.ui_explorer.ExplorerStep) void {
        switch (step.kind) {
            .invoke => {
                if (self.surface.invokeById(step.target_id, .uia_invoke, &self.inbox)) |_| {
                    while (self.inbox.popValidated(&self.surface)) |inv| {
                        if (inv.action_id == 203) self.submit_count += 1;
                        if (inv.action_id == 201) self.toggle_on = !self.toggle_on;
                    }
                } else |_| {}
            },
            .toggle => {
                if (step.target_id == 201) self.toggle_on = !self.toggle_on;
            },
            .set_text => {
                if (step.target_id == 202) {
                    const txt = step.corpusText();
                    const n = @min(txt.len, self.text_buf.len);
                    if (n > 0) @memcpy(self.text_buf[0..n], txt[0..n]);
                    self.text_len = n;
                    self.surface.focusById(202) catch {};
                }
            },
            else => {},
        }
        self.publishActions();
    }

    pub fn renderFrame(self: *MobileExplorerHarness) burin.ui_explorer.FrameView {
        const dark = burin.theme.DARK;
        const vw: f32 = @floatFromInt(self.ms.width);
        const vh: f32 = @floatFromInt(self.ms.height);
        const vp = self.ms.usableViewport();
        const r = self.layoutRects();

        var ui = burin.kit.DrawBuilder.init(&self.instances, &dark, self.atlas);
        ui.rect(0, 0, vw, vh, dark.bg, .{ 0, 0, 0, 0 }, 0, 0) catch {};

        const pad: f32 = 16.0;
        const hx = vp.x + pad;
        const hy = vp.y + pad;
        const hw = @max(120.0, vp.w - pad * 2.0);
        ui.rectId(hx, hy, hw, 44.0, dark.surface, dark.border, 1.0, 10.0, 200) catch {};
        ui.textBox(hx + 12.0, hy + 14.0, hw - 24.0, 20.0, "Mobile VOPR Demo", 14, dark.text_primary, .clip, 0.0) catch {};

        ui.rectId(r.toggle[0], r.toggle[1], r.toggle[2], r.toggle[3], dark.surface_elevated, dark.border, 1.0, 8.0, 201) catch {};
        ui.textBox(r.toggle[0] + 12.0, r.toggle[1] + 11.0, r.toggle[2] - 24.0, 20.0, if (self.toggle_on) "Alerts: ON" else "Alerts: OFF", 14, dark.text_primary, .clip, 0.0) catch {};

        if (r.input[1] >= r.toggle[1] + r.toggle[3] + 4.0) {
            ui.rectId(r.input[0], r.input[1], r.input[2], r.input[3], dark.surface, dark.accent, 1.0, 8.0, 202) catch {};
            const txt = if (self.text_len > 0) self.text_buf[0..self.text_len] else "Message";
            ui.textBox(r.input[0] + 12.0, r.input[1] + 11.0, r.input[2] - 24.0, 20.0, txt, 13, dark.text_primary, .clip, 0.0) catch {};
        }

        if (r.submit[1] >= r.input[1] + r.input[3] + 4.0) {
            ui.rectId(r.submit[0], r.submit[1], r.submit[2], r.submit[3], dark.accent, .{ 0, 0, 0, 0 }, 0.0, 8.0, 203) catch {};
            ui.textBox(r.submit[0] + 12.0, r.submit[1] + 11.0, r.submit[2] - 24.0, 20.0, "Send", 14, dark.bg, .clip, 0.0) catch {};
        }

        return .{
            .instances = ui.slice(),
            .clear_color = dark.bg,
            .inbox_dropped_count = self.inbox.droppedCount(),
        };
    }
};

fn verifyVoprExplorer(io: std.Io, atlas: *burin.atlas.GlyphAtlas) !struct {
    states_explored: u32,
    shrunk_steps: u32,
    detect_ms: f64,
} {
    const gpa = std.heap.page_allocator;
    const harness = try gpa.create(MobileExplorerHarness);
    defer gpa.destroy(harness);
    const log = try gpa.create(burin.transport.CommandLog);
    defer gpa.destroy(log);

    // 1. Clean mobile app passes seeded ActionSurface + MobileState exploration.
    harness.* = MobileExplorerHarness.init(atlas, false);
    const clean_res = burin.ui_explorer.explore(MobileExplorerHarness, harness, .{
        .base_seed = 0xB041_3001,
        .seed_count = 6,
        .steps_per_seed = 36,
    }, null);
    if (!clean_res.passed) return error.CleanMobileVoprFailed;

    // 2. Intentionally injected soft-keyboard occlusion bug must be caught, shrunk, and replayed < 20 ms.
    harness.* = MobileExplorerHarness.init(atlas, true);
    const t0 = std.Io.Timestamp.now(io, .awake);
    const bug_res = burin.ui_explorer.explore(MobileExplorerHarness, harness, .{
        .base_seed = 0xB041_3002,
        .seed_count = 8,
        .steps_per_seed = 48,
        .enable_shrink = true,
    }, log);
    const t1 = std.Io.Timestamp.now(io, .awake);
    const elapsed_ns = t0.durationTo(t1).nanoseconds;
    const detect_ms: f64 = @as(f64, @floatFromInt(elapsed_ns)) / 1_000_000.0;

    if (bug_res.passed) return error.ExpectedKeyboardOcclusionBug;
    if (bug_res.failure_report.first_violation != .keyboard_occlusion) return error.WrongVoprViolationKind;
    if (bug_res.shrunk_len == 0 or bug_res.shrunk_len > 4) return error.VoprShrinkNotMinimal;

    const replay_rep = try burin.ui_explorer.replayCommandLog(
        MobileExplorerHarness,
        harness,
        log,
        &burin.ui_explorer.DEFAULT_PROFILES,
        .{},
    );
    if (replay_rep.ok() or replay_rep.first_violation != .keyboard_occlusion) {
        return error.VoprCommandLogReplayFailed;
    }

    return .{
        .states_explored = clean_res.states_explored,
        .shrunk_steps = bug_res.shrunk_len,
        .detect_ms = detect_ms,
    };
}

pub fn main(init: std.process.Init) !void {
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

    // 3c. Verify Tier 1 multi-line wrapped card layout parity across 1x/2x/3x and compact/tablet widths
    try verifyTier1WrappedCardParity();

    // 4. Deterministic event replay hash parity
    const h1 = try runDeterministicReplay();
    const h2 = try runDeterministicReplay();
    if (h1 == 0 or h1 != h2) return error.ReplayParityMismatch;

    // 5. Zero-script ActionSurface VOPR explorer + keyboard-occlusion fault detection
    const vopr = try verifyVoprExplorer(init.io, atlas);

    // 6. Unified 128-byte CommandLog trace replay & harvested OS keyboard/safe-area reality fixtures
    var trace_wire: [16384]u8 = undefined;
    var fixture_hash_xor: u64 = 0;
    const reality_fixtures = [_]burin.mobile_trace.RealityFixtureId{
        .iphone_se_keyboard_spring,
        .iphone_pro_dynamic_island_rotate,
        .ipad_split_view_ime,
        .android_gesture_nav_foldable,
    };
    for (reality_fixtures) |fid| {
        const bytes = try burin.mobile_trace.encodeRealityFixtureBytes(fid, &trace_wire);
        var ms_a = burin.mobile.MobileState.init(390, 844, 3.0) orelse return error.InvalidMobileConfig;
        var ms_b = burin.mobile.MobileState.init(390, 844, 3.0) orelse return error.InvalidMobileConfig;
        const rep_a = try burin.mobile_trace.replayBytesIntoMobileState(&ms_a, bytes);
        const rep_b = try burin.mobile_trace.replayBytesIntoMobileState(&ms_b, bytes);
        if (rep_a.state_hash == 0 or rep_a.state_hash != rep_b.state_hash or rep_a.commands_applied != rep_b.commands_applied) {
            return error.ReplayParityMismatch;
        }
        fixture_hash_xor ^= rep_a.state_hash;
    }

    std.debug.print(
        "[mobile-demo] PASS portrait={d} insts, landscape={d} insts, keyboard={d} insts, vopr_states={d}, kbd_bug_shrunk={d} ({d:.2}ms), replay_hash=0x{x:0>16}, fixtures_xor=0x{x:0>16}\n",
        .{ n_portrait, n_landscape, n_keyboard, vopr.states_explored, vopr.shrunk_steps, vopr.detect_ms, h1, fixture_hash_xor },
    );
}
