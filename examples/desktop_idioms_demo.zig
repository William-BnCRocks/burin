//! Runnable demo: Progressive 3-Tier Desktop Adoption (`PlatformIdiom` + `DesktopRuntime`).
//!
//! Demonstrates how a single shared Burin UI scene renders and verifies across:
//!   - Tier 1: Generic pixel-identical cross-platform core (`kit.DrawBuilder` + `ui_verifier`)
//!   - Tier 2: Automatic OS-native ergonomics (`PlatformIdiom`: `.macos_aqua`, `.windows_fluent`, `.linux_freedesktop`)
//!             adapting window chrome insets, shortcut chords (`Cmd+Z` vs `Ctrl+Z`), and dialog button order
//!   - Tier 3: Native OS surface integration (`DesktopRuntime`: multi-window roles, backdrop materials,
//!             focus-loss & Battery Saver / Low Power Mode solid-tint fallback, status menu items, and global hotkeys)

const std = @import("std");
const Io = std.Io;
const burin = @import("burin");

const IdiomSummary = struct {
    idiom: burin.platform.PlatformIdiom,
    instance_count: usize,
    checked_glyphs: u32,
    min_contrast: f32,
    chrome_leading_w: f32,
    chrome_trailing_w: f32,
    confirm_first: bool,
    undo_resolved: bool,
    redo_resolved: bool,
    edited_text_matches: bool,
    active_material: burin.platform.BackdropMaterial,
    low_power_solid_fallback: bool,
};

fn renderIdiomWorkspace(
    arena: std.mem.Allocator,
    ga: *burin.atlas.GlyphAtlas,
    idiom: burin.platform.PlatformIdiom,
    out_instances: []burin.instance.Instance,
) !IdiomSummary {
    const spec = idiom.spec();
    const chrome = idiom.chromeMetrics(.primary_window, 1.0);
    const tokens = burin.theme.resolve(true);

    const k = try arena.create(burin.kernel.Kernel);
    k.initInPlace(960, 540);
    const rt = try arena.create(burin.shell.DesktopRuntime);
    rt.initWithIdiom(idiom);

    var ui = burin.kit.DrawBuilder.init(out_instances, tokens, ga);

    // 1. OS-idiomatic titlebar chrome.
    const title_h = chrome.titlebar_height_px;
    try ui.rect(0, 0, 960, title_h, tokens.surface_elevated, tokens.border, 1.0, 0);

    if (spec.window_controls_side == .leading_left) {
        // macOS Aqua traffic lights on left, title offset after leading inset.
        try ui.rectId(14, 13, 12, 12, tokens.danger, .{ 0, 0, 0, 0 }, 0, 6, 101);
        try ui.rectId(32, 13, 12, 12, .{ 0.92, 0.68, 0.16, 1.0 }, .{ 0, 0, 0, 0 }, 0, 6, 102);
        try ui.rectId(50, 13, 12, 12, tokens.success, .{ 0, 0, 0, 0 }, 0, 6, 103);
    } else if (spec.window_controls_side == .trailing_right) {
        // Windows Fluent / Linux headerbar caption buttons on right.
        try ui.rectId(960 - 110, 6, 30, title_h - 12, tokens.surface, tokens.border, 1.0, 4, 101);
        try ui.rectId(960 - 74, 6, 30, title_h - 12, tokens.surface, tokens.border, 1.0, 4, 102);
        try ui.rectId(960 - 38, 6, 30, title_h - 12, tokens.danger, .{ 0, 0, 0, 0 }, 0, 4, 103);
    }

    const title_x: f32 = 20.0 + chrome.leading_controls_inset_px;
    try ui.textBox(title_x, 8, 420, 20, "Burin Studio - Progressive Native Idioms", 14, tokens.text_primary, .clip, 0);

    // 2. Main workspace cards inside the shared deterministic layout.
    const content_y = title_h + 16.0;
    try ui.card(24, content_y, 580, 440, chrome.corner_radius_px, false);
    try ui.textBox(44, content_y + 20, 520, 24, "Shared Deterministic Canvas + Layout Kernel", 15, tokens.text_primary, .clip, 0);
    try ui.textBox(44, content_y + 56, 520, 24, "Same Zig scene graph and 128-byte Instance stream across all targets", 14, tokens.text_primary, .clip, 0);
    try ui.textBox(44, content_y + 90, 520, 24, "Automatic OS shortcut, chrome inset, and material adaptation", 13, tokens.text_muted, .clip, 0);
    try ui.textBox(44, content_y + 116, 520, 20, "← Back   ↑ Up   → Transfer   ↓ Queue   Actions ▾", 13, tokens.text_primary, .clip, 0);
    try ui.progressBar(44, content_y + 146, 520, 12, 0.82, tokens.accent, tokens.success);
    try ui.radialGauge(140, content_y + 260, 48, 8, 0.88, tokens.accent);
    try ui.radialGauge(320, content_y + 260, 48, 8, 1.0, tokens.success);

    // 3. OS-adapted inspector & confirmation dialog card.
    try ui.card(628, content_y, 308, 440, chrome.corner_radius_px, false);
    try ui.textBox(648, content_y + 20, 268, 24, "Platform Idiom Inspector", 15, tokens.text_primary, .clip, 0);
    const pair = idiom.orderDialogButtons("Apply", "Cancel");

    const left_border = if (pair.leading_is_confirm) tokens.accent else tokens.border;
    const right_border = if (!pair.leading_is_confirm) tokens.accent else tokens.border;

    try ui.rectId(648, content_y + 360, 126, 36, tokens.surface_elevated, left_border, 1.5, 6.0, 201);
    try ui.textBox(668, content_y + 370, 86, 20, pair.leading_label, 13, tokens.text_primary, .clip, 0);

    try ui.rectId(790, content_y + 360, 126, 36, tokens.surface_elevated, right_border, 1.5, 6.0, 202);
    try ui.textBox(810, content_y + 370, 86, 20, pair.trailing_label, 13, tokens.text_primary, .clip, 0);

    const rep = burin.ui_verifier.verifyInstances(ui.slice(), 960.0, 540.0, tokens.bg, 4.5);
    if (!rep.ok()) return error.UiVerificationFailed;

    // 4. Verify Tier 2 shortcut resolution and DesktopRuntime text editing undo/redo round-trip.
    const primary_mod = spec.primary_shortcut_mod;
    const undo_ok = (idiom.resolveShortcut(primary_mod, .z) == .undo);
    const redo_mods = if (spec.redo_supports_ctrl_y)
        primary_mod
    else
        primary_mod | burin.platform.MOD_SHIFT;
    const redo_key: burin.platform.ShortcutKey = if (spec.redo_supports_ctrl_y) .y else .z;
    const redo_ok = (idiom.resolveShortcut(redo_mods, redo_key) == .redo);

    try rt.dispatch(k, .{ .text_input = "alpha" });
    try rt.dispatch(k, .{ .text_input = " beta" });
    try rt.dispatch(k, .{ .key_chord = .{ .mods = primary_mod, .key = .z } });
    const after_undo = std.mem.eql(u8, rt.text_edit.slice(), "alpha");
    try rt.dispatch(k, .{ .key_chord = .{ .mods = redo_mods, .key = redo_key } });
    const after_redo = std.mem.eql(u8, rt.text_edit.slice(), "alpha beta");

    // 5. Verify Tier 3 power-mode backdrop solid-tint fallback.
    _ = rt.drainActions();
    try rt.dispatch(k, .{ .power_mode_changed = .{ .low_power_mode = true } });
    const actions = rt.drainActions();
    var backdrop_updated = false;
    for (actions) |a| {
        switch (a) {
            .update_backdrop => |ub| {
                if (ub.solid_fallback) backdrop_updated = true;
            },
            else => {},
        }
    }

    return .{
        .idiom = idiom,
        .instance_count = ui.len,
        .checked_glyphs = rep.checked_glyphs,
        .min_contrast = rep.min_contrast_ratio,
        .chrome_leading_w = chrome.leading_controls_inset_px,
        .chrome_trailing_w = chrome.trailing_controls_inset_px,
        .confirm_first = pair.leading_is_confirm,
        .undo_resolved = undo_ok,
        .redo_resolved = redo_ok,
        .edited_text_matches = (after_undo and after_redo),
        .active_material = rt.backdrop_material,
        .low_power_solid_fallback = (rt.usingSolidBackdropFallback() and backdrop_updated),
    };
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;

    var stdout_buf: [8192]u8 = undefined;
    var stdout_fw: Io.File.Writer = .init(.stdout(), io, &stdout_buf);
    const out = &stdout_fw.interface;

    const ga = try arena.create(burin.atlas.GlyphAtlas);
    ga.reset();

    var inst_buf: [1024]burin.instance.Instance = @splat(.{});
    const idioms = [_]burin.platform.PlatformIdiom{
        .macos_aqua,
        .windows_fluent,
        .linux_freedesktop,
    };

    try out.print("Burin Hybrid PlatformIdiom + DesktopRuntime Demo\n", .{});
    for (idioms) |idiom| {
        const summary = try renderIdiomWorkspace(arena, ga, idiom, &inst_buf);
        if (!summary.undo_resolved or !summary.redo_resolved or !summary.edited_text_matches) {
            return error.ShortcutResolutionFailed;
        }
        if (!summary.low_power_solid_fallback) {
            return error.LowPowerBackdropFallbackFailed;
        }
        try out.print(
            "  [{s}] instances={d} glyphs={d} min_contrast={d:.2} chrome_insets=({d:.0},{d:.0}) confirm_first={} material={s} low_power_solid={}\n",
            .{
                @tagName(summary.idiom),
                summary.instance_count,
                summary.checked_glyphs,
                summary.min_contrast,
                summary.chrome_leading_w,
                summary.chrome_trailing_w,
                summary.confirm_first,
                @tagName(summary.active_material),
                summary.low_power_solid_fallback,
            },
        );
    }

    // Verify Win32 primary-monitor work-area borderless tray placement across two displays, shifted taskbar, and primary switch.
    var monitors = [2]burin.platform.MonitorWorkAreaDesc{
        .{
            .monitor_rect = .{ .left = 0, .top = 0, .right = 2560, .bottom = 1440 },
            .work_area = .{ .left = 0, .top = 0, .right = 2560, .bottom = 1380 },
            .scale_factor = 1.25,
            .is_primary = true,
        },
        .{
            .monitor_rect = .{ .left = 2560, .top = 0, .right = 6400, .bottom = 2160 },
            .work_area = .{ .left = 2560, .top = 0, .right = 6400, .bottom = 2064 },
            .scale_factor = 2.0,
            .is_primary = false,
        },
    };
    const p1 = burin.platform.resolveMultiMonitorPrimaryPlacement(&monitors, 6200, 2040, 320, 420, 12) orelse return error.TrayPlacementFailed;
    if (!p1.isInsideWorkArea(monitors[0].work_area)) return error.TrayPlacementOutOfBounds;
    if (p1.x != 2145 or p1.y != 840 or p1.phys_width != 400 or p1.phys_height != 525) return error.TrayPlacementMismatch;
    monitors[0].is_primary = false;
    monitors[1].is_primary = true;
    const p2 = burin.platform.resolveMultiMonitorPrimaryPlacement(&monitors, 100, 100, 320, 420, 12) orelse return error.TrayPlacementFailed;
    if (!p2.isInsideWorkArea(monitors[1].work_area)) return error.TrayPlacementOutOfBounds;
    if (p2.x != 5736 or p2.y != 1200 or p2.phys_width != 640 or p2.phys_height != 840) return error.TrayPlacementMismatch;
    try out.print(
        "  [win32-tray-anchor-calc] primary_125%=({d},{d} {d}x{d}) primary_200%=({d},{d} {d}x{d}) work_area_clamped=true\n",
        .{ p1.x, p1.y, p1.phys_width, p1.phys_height, p2.x, p2.y, p2.phys_width, p2.phys_height },
    );

    // Verify 8 KiB scrolled UTF-8 field rendering in a bounded 32-instance buffer across start/mid/end scroll offsets.
    const pattern = "AV←Transfer→Actions▾To/Wave—8KiB_Field_Segment ";
    var long_buf: [8192]u8 = undefined;
    var filled: usize = 0;
    while (filled < long_buf.len) {
        const take = @min(pattern.len, long_buf.len - filled);
        @memcpy(long_buf[filled .. filled + take], pattern[0..take]);
        filled += take;
    }
    var valid_len: usize = long_buf.len;
    while (valid_len > 0 and (long_buf[valid_len - 1] & 0xC0) == 0x80) : (valid_len -= 1) {}
    if (valid_len > 0 and long_buf[valid_len - 1] >= 0x80) valid_len -= 1;
    const long_text = long_buf[0..valid_len];
    const full_w = ga.measureWidthWeighted(long_text, 13, .regular);
    const max_scroll = @max(0.0, full_w - 112.0);
    const scroll_offsets = [_]f32{ 0.0, max_scroll * 0.5, max_scroll };
    for (scroll_offsets) |sx| {
        var small_insts: [32]burin.instance.Instance = @splat(.{});
        var field_ui = burin.kit.DrawBuilder.init(&small_insts, &burin.theme.DARK, ga);
        try field_ui.textBox(16.0, 8.0, 112.0, 20.0, long_text, 13, burin.theme.DARK.text_primary, .scroll, sx);
        if (field_ui.len == 0 or field_ui.len > 28) return error.ScrolledFieldCullingFailed;
    }
    try out.print("  [text-atlas] 8KiB scrolled field culling + navigation symbols (← ↑ → ↓ ▾) verified\n", .{});

    // Verify popup canvas action exposure by stable ID: non-pointer navigation and invocation,
    // disabled command rejection, progress-repaint focus preservation, and stale command removal on screen change.
    var popup_actions = burin.a11y.ActionSurface.init(2);
    var action_inbox: burin.a11y.ActionInbox(16) = .{};
    const popup_screen1 = [_]burin.a11y.ActionItem{
        burin.a11y.ActionItem.init(401, "Pause Transfer", false, .{ 16, 68, 288, 36 }),
        burin.a11y.ActionItem.init(402, "Send File", true, .{ 16, 116, 288, 36 }),
        burin.a11y.ActionItem.init(403, "Open Settings", true, .{ 16, 164, 288, 36 }),
    };
    popup_actions.publish(&popup_screen1);
    const gen_screen1 = popup_actions.generation;
    if (popup_actions.focused_action_id != 402) return error.PopupInitialFocusMismatch;

    // 1. Disabled command (401) cannot run.
    if (popup_actions.invokeById(401, .uia_invoke, &action_inbox)) |_| {
        return error.DisabledCommandShouldNotRun;
    } else |err| switch (err) {
        error.ActionDisabled => {},
        else => return err,
    }

    // 2. Navigate without a pointer (402 -> 403) and verify progress repaints preserve focus.
    if (popup_actions.navigate(.next) != 403) return error.PopupKeyNavigationFailed;
    const prog_frames = [_]f32{ 0.25, 0.50, 0.75, 1.00 };
    var popup_insts: [256]burin.instance.Instance = @splat(.{});
    for (prog_frames) |pf| {
        var pui = burin.kit.DrawBuilder.init(&popup_insts, &burin.theme.DARK, ga);
        try pui.rect(0, 0, 320, 240, burin.theme.DARK.surface, burin.theme.DARK.border, 1.0, 8.0);
        try pui.progressBar(16, 28, 288, 12, pf, burin.theme.DARK.accent, burin.theme.DARK.success);
        for (popup_screen1) |act| {
            try pui.rectId(act.rect[0], act.rect[1], act.rect[2], act.rect[3], burin.theme.DARK.surface_elevated, burin.theme.DARK.border, 1.0, 6.0, act.action_id);
        }
        popup_actions.publish(&popup_screen1);
        if (popup_actions.focused_action_id != 403 or popup_actions.generation != gen_screen1) {
            return error.ProgressRepaintLostFocus;
        }
    }

    // 3. Invoke without a pointer and route through the exact same hit-test action handler as pointer input.
    _ = try popup_actions.invokeFocused(.keyboard, &action_inbox);
    const invoked = action_inbox.popValidated(&popup_actions) orelse return error.PopupActionNotDelivered;
    var pui_hit = burin.kit.DrawBuilder.init(&popup_insts, &burin.theme.DARK, ga);
    for (popup_screen1) |act| {
        try pui_hit.rectId(act.rect[0], act.rect[1], act.rect[2], act.rect[3], burin.theme.DARK.surface_elevated, burin.theme.DARK.border, 1.0, 6.0, act.action_id);
    }
    const hit_node = burin.hit_test.hitTestInstances(pui_hit.slice(), invoked.logical_x, invoked.logical_y) orelse return error.PopupHitRouteFailed;
    if (hit_node.node_id != 403 or invoked.action_id != 403) return error.PopupActionRouteMismatch;
    _ = try popup_actions.invokeAtPoint(invoked.logical_x, invoked.logical_y, &action_inbox);
    const ptr_invoked = action_inbox.popValidated(&popup_actions) orelse return error.PopupPointerActionNotDelivered;
    if (ptr_invoked.action_id != 403 or ptr_invoked.source != .pointer) return error.PopupPointerActionRouteMismatch;

    // 4. Screen change removes stale commands and rejects queued pre-transition invocations.
    _ = try popup_actions.invokeById(402, .uia_invoke, &action_inbox);
    const popup_screen2 = [_]burin.a11y.ActionItem{
        burin.a11y.ActionItem.init(501, "Copy Link", true, .{ 16, 92, 288, 36 }),
        burin.a11y.ActionItem.init(502, "Close Popup", true, .{ 16, 140, 288, 36 }),
    };
    popup_actions.publish(&popup_screen2);
    if (popup_actions.findById(402) != null) return error.StaleCommandStillPresent;
    if (popup_actions.invokeById(402, .uia_invoke, &action_inbox)) |_| {
        return error.StaleCommandShouldNotRun;
    } else |err| switch (err) {
        error.ActionNotFound => {},
        else => return err,
    }
    _ = try popup_actions.invokeById(501, .uia_invoke, &action_inbox);
    const screen2_inv = action_inbox.popValidated(&popup_actions) orelse return error.Screen2ActionMissing;
    if (screen2_inv.action_id != 501 or action_inbox.staleRejectedCount() != 1) {
        return error.StaleGenerationNotRejected;
    }
    try out.print(
        "  [win32-uia-actions] invoked_no_pointer={d} disabled_blocked=true focus_preserved_across_repaints=true stale_rejected={d}\n",
        .{ invoked.action_id, action_inbox.staleRejectedCount() },
    );

    // 5. Verify focus-scoped KeymapStack dispatch tied directly to ActionSurface:
    //    - global shortcut invokes enabled ActionSurface command via .keyboard source
    //    - disabled ActionSurface command is rejected cleanly
    //    - multi-chord sequence (Ctrl+K -> Ctrl+C) dispatches into ActionSurface
    //    - modal barrier shadows background/global shortcuts until popped
    const CTX_MODAL: burin.keymap.ContextTag = 10;
    var km = burin.keymap.KeymapStack.init();
    try km.bindSingle(burin.keymap.CONTEXT_GLOBAL, burin.platform.MOD_CTRL, .c, 501);
    try km.bindSingle(burin.keymap.CONTEXT_GLOBAL, burin.platform.MOD_CTRL, .p, 503);
    try km.bindPair(
        burin.keymap.CONTEXT_GLOBAL,
        burin.keymap.KeyChord.init(burin.platform.MOD_CTRL, .k),
        burin.keymap.KeyChord.init(burin.platform.MOD_CTRL, .w),
        502,
    );
    try km.bindSingle(CTX_MODAL, 0, .escape, 502);

    const popup_screen3 = [_]burin.a11y.ActionItem{
        burin.a11y.ActionItem.init(501, "Copy Link", true, .{ 16, 92, 288, 36 }),
        burin.a11y.ActionItem.init(502, "Close Popup", true, .{ 16, 140, 288, 36 }),
        burin.a11y.ActionItem.init(503, "Pause", false, .{ 16, 188, 288, 36 }),
    };
    popup_actions.publish(&popup_screen3);

    switch (km.dispatch(burin.keymap.KeyChord.init(burin.platform.MOD_CTRL, .c), &popup_actions, &action_inbox)) {
        .invoked => |km_inv| {
            if (km_inv.action_id != 501 or km_inv.source != .keyboard) return error.KeymapDispatchMismatch;
        },
        else => return error.KeymapDispatchFailed,
    }
    _ = action_inbox.popValidated(&popup_actions) orelse return error.KeymapActionNotDelivered;

    switch (km.dispatch(burin.keymap.KeyChord.init(burin.platform.MOD_CTRL, .p), &popup_actions, &action_inbox)) {
        .action_disabled => |aid| {
            if (aid != 503) return error.KeymapDisabledMismatch;
        },
        else => return error.KeymapDisabledShouldNotRun,
    }

    // Multi-chord Ctrl+K -> Ctrl+W invokes Close Popup (502).
    switch (km.dispatch(burin.keymap.KeyChord.init(burin.platform.MOD_CTRL, .k), &popup_actions, &action_inbox)) {
        .pending_prefix => {},
        else => return error.KeymapPrefixExpected,
    }
    switch (km.dispatch(burin.keymap.KeyChord.init(burin.platform.MOD_CTRL, .w), &popup_actions, &action_inbox)) {
        .invoked => |km_inv| {
            if (km_inv.action_id != 502) return error.KeymapPairDispatchMismatch;
        },
        else => return error.KeymapPairDispatchFailed,
    }
    _ = action_inbox.popValidated(&popup_actions) orelse return error.KeymapPairActionNotDelivered;

    // Modal barrier blocks global Ctrl+C while allowing modal Escape (502).
    try km.pushModalContext(CTX_MODAL, 502);
    if (km.dispatch(burin.keymap.KeyChord.init(burin.platform.MOD_CTRL, .c), &popup_actions, &action_inbox) != .unhandled) {
        return error.KeymapModalBarrierLeaked;
    }
    switch (km.dispatch(burin.keymap.KeyChord.init(0, .escape), &popup_actions, &action_inbox)) {
        .invoked => |km_inv| {
            if (km_inv.action_id != 502) return error.KeymapModalEscapeMismatch;
        },
        else => return error.KeymapModalEscapeFailed,
    }
    _ = action_inbox.popValidated(&popup_actions) orelse return error.KeymapModalActionNotDelivered;
    _ = km.popContext();
    try out.print("  [keymap-stack] action_surface_dispatch=501 multi_chord=502 modal_barrier=true disabled_blocked=503\n", .{});

    try out.flush();
}
