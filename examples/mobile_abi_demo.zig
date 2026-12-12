//! Mobile C-ABI & Layout Verification Demo
//!
//! Exercises safe areas, fold panes and dynamic type with a responsive message
//! composer, then checks mobile input replay and accessibility actions.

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

    const metrics = st.viewportMetrics();
    try ui.beginSafeFrame(metrics, null);
    defer ui.endStack();
    try ui.beginCenteredColumn(960, 16, 12);
    defer ui.endStack();
    const px = try metrics.scaleFontPx(14);
    const header = ui.nextSlot(0, 52);
    try ui.rectId(header[0], header[1], header[2], header[3], dark.surface, dark.border, 1, 12, 100);
    _ = try ui.textStyled(header[0] + 14, header[1] + 18, label, .{
        .px_height = px,
        .weight = .semibold,
        .color = dark.text_primary,
    });

    const remaining = vp.h - 32 - header[3] - 12 - 44;
    if (remaining < 0) return error.NoLayoutSpace;
    ui.spacer(remaining);
    const button = ui.nextSlot(0, 44);
    try ui.rectId(button[0], button[1], button[2], button[3], dark.accent, .{ 0, 0, 0, 0 }, 0, 10, 101);
    _ = try ui.textStyled(button[0] + 14, button[1] + 14, "Submit", .{
        .px_height = px,
        .weight = .semibold,
        .color = dark.bg,
    });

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

const Rect = [4]f32;

const Composer = struct {
    header: Rect,
    toggle: Rect,
    input: Rect,
    submit: Rect,
    preview: ?Rect,
    px: u16,
};

fn layoutComposer(ui: anytype, vp: burin.ViewportMetrics, split: bool) !Composer {
    const panes = try vp.foldPanes();
    const bounds = if (panes) |p| p[0] else try vp.usableRect();
    try ui.beginSafeFrame(vp, if (panes != null) 0 else null);
    defer ui.endStack();

    // A narrow side pane and a physical fold share the same composer.
    var preview: ?Rect = if (panes) |p| p[1] else null;
    if (split) {
        if (panes != null or bounds[2] < 640) return error.InvalidSplit;
        const side = ui.nextSlot(320, bounds[3]);
        ui.beginVStack(side[0], side[1], side[2], side[3], 0, 0);
        preview = .{ side[0] + side[2], side[1], bounds[2] - side[2], bounds[3] };
    }
    defer if (split) ui.endStack();

    const short = burin.SizeClass.fromHeight(bounds[3]) == .compact;
    const compact = ui.containerWidthClass() == .compact;
    const pad: f32 = if (short) 8 else if (compact) 12 else 20;
    const gap: f32 = if (short) 6 else 12;
    const px = try vp.scaleFontPx(14);
    const row_h = @max(44, @as(f32, @floatFromInt(px)) + 24);
    try ui.beginCenteredColumn(960, pad, gap);
    defer ui.endStack();
    const header = ui.nextSlot(0, row_h);

    const cols = try ui.beginAutoGrid(240, 3, 0, gap);
    defer ui.endStack();
    const rows: f32 = @floatFromInt((3 + cols - 1) / cols);
    const free = bounds[3] - 2 * pad - row_h - rows * (row_h + gap);
    if (free < 0 or (ui.containerWidth() orelse 0) < 44) return error.NoLayoutSpace;
    if (preview) |p| {
        if (p[2] < 44 + 24 or p[3] < row_h + 24) return error.NoLayoutSpace;
        preview = .{ p[0] + 12, p[1] + 12, p[2] - 24, row_h };
    }
    ui.spacer(free);
    return .{
        .header = header,
        .toggle = ui.nextSlot(0, row_h),
        .input = ui.nextSlot(0, row_h),
        .submit = ui.nextSlot(0, row_h),
        .preview = preview,
        .px = px,
    };
}

fn drawRow(ui: *burin.kit.DrawBuilder, r: Rect, id: u32, label: []const u8, px: u16) !void {
    const dark = burin.theme.DARK;
    const primary = id == 203;
    const bg = if (primary) dark.accent else if (id == 201) dark.surface_elevated else dark.surface;
    try ui.rectId(r[0], r[1], r[2], r[3], bg, if (id == 202) dark.accent else dark.border, 1, 8, id);
    const y = r[1] + (r[3] - @as(f32, @floatFromInt(px))) * 0.5;
    try ui.textBox(r[0] + 12, y, r[2] - 24, r[3] - (y - r[1]), label, px, if (primary) dark.bg else dark.text_primary, .ellipsis, 0);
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
    display: ?burin.ViewportMetrics = null,
    split: bool = false,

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
        _ = self.renderFrame();
    }

    pub fn mobileState(self: *MobileExplorerHarness) *burin.mobile.MobileState {
        return &self.ms;
    }

    pub fn actionSurface(self: *MobileExplorerHarness) *burin.a11y.ActionSurface {
        return &self.surface;
    }

    fn layoutRects(self: *const MobileExplorerHarness, ui: anytype) !Composer {
        const vp = self.display orelse self.ms.viewportMetrics();
        var r = try layoutComposer(ui, vp, self.split);
        if (self.inject_keyboard_occlusion_bug) {
            r.input[1] = vp.height_dp - vp.safe_area.bottom - r.input[3] - 16;
        }
        return r;
    }

    fn submitLabel(self: *const MobileExplorerHarness) []const u8 {
        return if (self.submit_count > 0) "Sent" else "Send";
    }

    fn publishActions(self: *MobileExplorerHarness, r: Composer) void {
        var items = [_]burin.a11y.ActionItem{
            burin.a11y.ActionItem.initWithCaps(201, "Notifications", burin.a11y.ActionItem.DEFAULT_UI_TOGGLE_CAPS, true, r.toggle),
            burin.a11y.ActionItem.initWithCaps(202, "Composer", burin.a11y.ActionItem.DEFAULT_UI_INPUT_CAPS, true, r.input),
            burin.a11y.ActionItem.initWithCaps(203, self.submitLabel(), burin.a11y.ActionItem.DEFAULT_UI_BUTTON_CAPS, true, r.submit),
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
    }

    pub fn renderFrame(self: *MobileExplorerHarness) burin.ui_explorer.FrameView {
        return self.drawFrame() catch .{ .instances = &.{}, .clear_color = burin.theme.DARK.bg };
    }

    fn drawFrame(self: *MobileExplorerHarness) !burin.ui_explorer.FrameView {
        const vp = self.display orelse self.ms.viewportMetrics();
        const dark = burin.theme.DARK;
        var ui = burin.kit.DrawBuilder.init(&self.instances, &dark, self.atlas);
        const r = try self.layoutRects(&ui);
        try ui.rect(0, 0, vp.width_dp, vp.height_dp, dark.bg, .{ 0, 0, 0, 0 }, 0, 0);
        const txt = if (self.text_len > 0) self.text_buf[0..self.text_len] else "Message";
        try drawRow(&ui, r.header, 200, "New message", r.px);
        try drawRow(&ui, r.toggle, 201, if (self.toggle_on) "Alerts: ON" else "Alerts: OFF", r.px);
        try drawRow(&ui, r.input, 202, txt, r.px);
        try drawRow(&ui, r.submit, 203, self.submitLabel(), r.px);
        if (r.preview) |preview| try drawRow(&ui, preview, 0, txt, r.px);
        self.publishActions(r);

        return .{
            .instances = ui.slice(),
            .clear_color = dark.bg,
            .inbox_dropped_count = self.inbox.droppedCount(),
        };
    }
};

const Profile = struct {
    vp: burin.ViewportMetrics,
    columns: u16,
    width: burin.SizeClass,
    split: bool = false,
};

fn contains(outer: Rect, r: Rect) bool {
    return r[0] >= outer[0] and r[1] >= outer[1] and
        r[0] + r[2] <= outer[0] + outer[2] and r[1] + r[3] <= outer[1] + outer[3];
}

fn checkComposer(app: *MobileExplorerHarness, profile: Profile, hash: *std.hash.Fnv1a_64) !void {
    const vp = profile.vp;
    const frame = try app.drawFrame();
    const report = burin.ui_verifier.verifyActionSurfaceFrame(frame.instances, &app.surface, &app.ms, frame.clear_color, frame.inbox_dropped_count, .{});
    if (!report.ok()) return error.InvalidComposerFrame;
    const actions = app.surface.slice();
    if (actions.len != 3 or frame.instances.len < 2) return error.MissingControl;
    if (actions[0].checked != app.toggle_on) return error.ToggleStateMismatch;
    const safe = try vp.usableRect();
    const panes = try vp.foldPanes();
    const main_pane = if (panes) |p| p[0] else if (profile.split) Rect{ safe[0], safe[1], 320, safe[3] } else safe;
    var first_row: u16 = 0;
    for (actions, 0..) |item, i| {
        const r = item.rect;
        if (!item.enabled or item.action_id != 201 + i or r[2] < 44 or r[3] < 44 or !contains(main_pane, r))
            return error.InvalidControl;
        const header = frame.instances[1].rect;
        if (r[1] < header[1] + header[3]) return error.HeaderOverlap;
        if (r[1] == actions[0].rect[1]) first_row += 1;
        for (actions[0..i]) |earlier| {
            const overlap = burin.kit.intersectRects(r, earlier.rect);
            if (overlap[2] > 0 and overlap[3] > 0) return error.OverlappingControls;
        }
        const hit = burin.kit.hitTest(frame.instances, r[0] + r[2] / 2, r[1] + r[3] / 2);
        if (hit != item.action_id) return error.DeadControl;
        hash.update(std.mem.asBytes(&item.action_id));
        hash.update(std.mem.asBytes(&item.rect));
        hash.update(std.mem.asBytes(&item.capabilities_mask));
        hash.update(&.{ @intFromBool(item.checked), @intFromBool(item.focused) });
    }
    if (first_row != profile.columns or try vp.widthClass() != profile.width) return error.WrongBreakpoint;

    // Every row must paint its complete label, including at large type.
    const message = app.text_buf[0..app.text_len];
    const labels = [_][]const u8{
        "New message",
        if (app.toggle_on) "Alerts: ON" else "Alerts: OFF",
        message,
        if (app.submit_count == 0) "Send" else "Sent",
        message,
    };
    if (!std.mem.eql(u8, actions[2].labelSlice(), labels[3])) return error.ActionMismatch;
    const count: usize = if (panes != null or profile.split) 5 else 4;
    var idx: usize = 1; // Skip the full-bleed background.
    for (labels[0..count], 0..) |label, i| {
        if (idx >= frame.instances.len) return error.MissingRow;
        const row = frame.instances[idx];
        const area = if (i < 4) main_pane else if (panes) |p| p[1] else Rect{ safe[0] + 320, safe[1], safe[2] - 320, safe[3] };
        if (row.kind != @backingInt(burin.instance.Kind.rect) or !contains(area, row.rect)) return error.RowSpill;
        if (i > 0 and i < 4 and (row.node_id != actions[i - 1].action_id or !std.meta.eql(row.rect, actions[i - 1].rect)))
            return error.ActionMismatch;
        idx += 1;
        for (label) |ch| {
            if (ch == ' ') continue;
            if (idx >= frame.instances.len) return error.MissingLabel;
            const glyph = frame.instances[idx];
            if (glyph.glyphCodepoint() != ch or !contains(row.rect, glyph.rect) or
                (glyph.clipEnabled() and !contains(glyph.clip_rect, glyph.rect))) return error.ClippedLabel;
            if (vp.font_scale == 2 and glyph.rect[3] < 28) return error.FontScaleIgnored;
            idx += 1;
        }
    }
    if (idx != frame.instances.len) return error.UnexpectedContent;
    hash.update(std.mem.sliceAsBytes(frame.instances));
}

fn runProfile(atlas: *burin.atlas.GlyphAtlas, profile: Profile) !u64 {
    const vp = profile.vp;
    try vp.validate();
    atlas.reset();
    try atlas.setScaleFactor(vp.scale_factor);
    var app = MobileExplorerHarness.init(atlas, false);
    app.ms = burin.mobile.MobileState.init(@intFromFloat(vp.width_dp), @intFromFloat(vp.height_dp), vp.scale_factor) orelse return error.InvalidMobileConfig;
    if (!app.ms.setSafeAreaInsets(vp.safe_area, 0, vp.scale_factor) or
        !app.ms.setKeyboardInset(vp.keyboard_inset, vp.keyboard_inset > 0)) return error.InvalidInsets;
    app.display = vp;
    app.split = profile.split;
    var hash = std.hash.Fnv1a_64.init();
    try checkComposer(&app, profile, &hash);
    for ([_]burin.ui_explorer.ExplorerStep{
        .{ .kind = .invoke, .target_id = 201 },
        .{ .kind = .set_text, .target_id = 202, .param_u8 = 2 },
        .{ .kind = .invoke, .target_id = 203 },
    }) |step| {
        app.applyStep(step);
        try checkComposer(&app, profile, &hash);
    }
    if (!app.toggle_on or app.submit_count != 1 or !std.mem.eql(u8, app.text_buf[0..app.text_len], "Burin UI"))
        return error.InputNotApplied;
    return hash.final();
}

fn verifyResponsiveScreens(atlas: *burin.atlas.GlyphAtlas) !void {
    const phone: burin.ViewportMetrics = .{ .width_dp = 393, .height_dp = 852, .scale_factor = 3, .safe_area = .{ .top = 59, .bottom = 34 } };
    var keyboard = phone;
    keyboard.keyboard_inset = 336;
    var large_type = phone;
    large_type.font_scale = 2;
    const tablet: burin.ViewportMetrics = .{ .width_dp = 1180, .height_dp = 820, .scale_factor = 2, .safe_area = .{ .top = 24, .bottom = 20 } };
    const landscape: burin.ViewportMetrics = .{
        .width_dp = 852,
        .height_dp = 393,
        .scale_factor = 3,
        .safe_area = .{ .left = 59, .right = 59, .bottom = 21 },
    };
    const book: burin.ViewportMetrics = .{
        .width_dp = 717,
        .height_dp = 841,
        .scale_factor = 2.6,
        .safe_area = .{ .top = 28, .bottom = 24 },
        .fold_posture = .book,
        .hinge_rect = .{ 346, 0, 24, 841 },
    };
    const profiles = [_]Profile{
        .{ .vp = phone, .columns = 1, .width = .compact },
        .{ .vp = keyboard, .columns = 1, .width = .compact },
        .{ .vp = large_type, .columns = 1, .width = .compact },
        .{ .vp = landscape, .columns = 2, .width = .medium },
        .{ .vp = book, .columns = 1, .width = .medium },
        .{ .vp = tablet, .columns = 1, .width = .expanded, .split = true },
        .{ .vp = tablet, .columns = 3, .width = .expanded },
        .{ .vp = try burin.ViewportMetrics.desktop(1280, 800, 2), .columns = 3, .width = .expanded },
    };
    for (profiles, 0..) |profile, i| {
        errdefer std.debug.print("[mobile-demo] responsive profile {d} failed\n", .{i});
        const first = try runProfile(atlas, profile);
        if (first != try runProfile(atlas, profile)) return error.ColdReplayMismatch;
    }
    // Failed layout and failed glyph emission must both leave the last frame live.
    var app = MobileExplorerHarness.init(atlas, false);
    const before = app.surface;
    app.display = try burin.ViewportMetrics.desktop(320, 1, 1);
    app.applyStep(.{ .kind = .toggle, .target_id = 201 });
    if (app.renderFrame().instances.len != 0 or !std.meta.eql(before, app.surface))
        return error.FailedRenderChangedActions;
    app.display = null;
    atlas.clearShelf();
    atlas.entry_count = burin.atlas.MAX_GLYPHS;
    if (app.renderFrame().instances.len != 0 or !std.meta.eql(before, app.surface))
        return error.FailedRenderChangedActions;
    atlas.clearShelf();
    if (app.renderFrame().instances.len == 0 or !app.surface.items[0].checked) return error.RecoveryFailed;

    std.debug.print("[mobile-demo] responsive profiles={d}, cold replay matched\n", .{profiles.len});
}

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

    try verifyResponsiveScreens(atlas);

    std.debug.print(
        "[mobile-demo] PASS portrait={d} insts, landscape={d} insts, keyboard={d} insts, vopr_states={d}, kbd_bug_shrunk={d} ({d:.2}ms), replay_hash=0x{x:0>16}, fixtures_xor=0x{x:0>16}\n",
        .{ n_portrait, n_landscape, n_keyboard, vopr.states_explored, vopr.shrunk_steps, vopr.detect_ms, h1, fixture_hash_xor },
    );
}
