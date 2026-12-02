const std = @import("std");
const builtin = @import("builtin");

/// Modifier bitmask shared across Zig core, C-ABI (`BURIN_MOD_*`), and native desktop/web hosts.
pub const MOD_SHIFT: u8 = 1 << 0;
pub const MOD_CTRL: u8 = 1 << 1;
pub const MOD_ALT: u8 = 1 << 2;
pub const MOD_SUPER: u8 = 1 << 3;

/// First-class operating system / host ergonomics profile.
/// Allows apps to share one deterministic layout, command, and rendering engine while
/// feeling like a native citizen on macOS Aqua, Windows Fluent, Linux Freedesktop, or Web DOM.
pub const PlatformIdiom = enum(u8) {
    macos_aqua = 0,
    windows_fluent = 1,
    linux_freedesktop = 2,
    web_dom = 3,

    pub fn nativeTarget() PlatformIdiom {
        return switch (builtin.os.tag) {
            .macos, .ios, .tvos, .watchos, .visionos => .macos_aqua,
            .windows => .windows_fluent,
            .freestanding, .wasi => .web_dom,
            else => .linux_freedesktop,
        };
    }

    pub fn spec(self: PlatformIdiom) IdiomSpec {
        return switch (self) {
            .macos_aqua => .{
                .idiom = .macos_aqua,
                .primary_shortcut_mod = MOD_SUPER,
                .word_jump_mod = MOD_ALT,
                .line_jump_uses_primary_mod = true,
                .redo_supports_ctrl_y = false,
                .dialog_button_order = .cancel_then_confirm,
                .window_controls_side = .leading_left,
                .default_backdrop = .macos_vibrancy_hud,
                .scroll_momentum = .apple_rubber_band,
                .menu_bar_placement = .global_system_bar,
                .status_item_kind = .macos_ns_status_item,
                .a11y_bridge_kind = .macos_ns_accessibility,
            },
            .windows_fluent => .{
                .idiom = .windows_fluent,
                .primary_shortcut_mod = MOD_CTRL,
                .word_jump_mod = MOD_CTRL,
                .line_jump_uses_primary_mod = false,
                .redo_supports_ctrl_y = true,
                .dialog_button_order = .confirm_then_cancel,
                .window_controls_side = .trailing_right,
                .default_backdrop = .windows_mica_acrylic,
                .scroll_momentum = .fluent_critically_damped,
                .menu_bar_placement = .window_title_or_header,
                .status_item_kind = .windows_notify_icon,
                .a11y_bridge_kind = .windows_uia,
            },
            .linux_freedesktop => .{
                .idiom = .linux_freedesktop,
                .primary_shortcut_mod = MOD_CTRL,
                .word_jump_mod = MOD_CTRL,
                .line_jump_uses_primary_mod = false,
                .redo_supports_ctrl_y = true,
                .dialog_button_order = .cancel_then_confirm,
                .window_controls_side = .trailing_right,
                .default_backdrop = .linux_xdg_blur_or_solid,
                .scroll_momentum = .freedesktop_kinetic,
                .menu_bar_placement = .window_title_or_header,
                .status_item_kind = .freedesktop_status_notifier,
                .a11y_bridge_kind = .linux_at_spi2,
            },
            .web_dom => .{
                .idiom = .web_dom,
                .primary_shortcut_mod = MOD_CTRL,
                .word_jump_mod = MOD_CTRL,
                .line_jump_uses_primary_mod = false,
                .redo_supports_ctrl_y = true,
                .dialog_button_order = .cancel_then_confirm,
                .window_controls_side = .trailing_right,
                .default_backdrop = .web_css_backdrop,
                .scroll_momentum = .browser_native,
                .menu_bar_placement = .none,
                .status_item_kind = .none,
                .a11y_bridge_kind = .web_aria_dom,
            },
        };
    }

    /// Translates a platform key chord (`mods` + `ShortcutKey`) into a semantic `ShortcutAction`
    /// following the active platform idiom (e.g., `Cmd+Z` / `Opt+Arrow` on macOS vs `Ctrl+Z` / `Ctrl+Arrow` on Windows/Linux).
    pub fn resolveShortcut(self: PlatformIdiom, mods: u8, key: ShortcutKey) ?ShortcutAction {
        const s = self.spec();
        const non_shift = mods & ~MOD_SHIFT;
        const has_shift = (mods & MOD_SHIFT) != 0;

        if (non_shift == s.primary_shortcut_mod) {
            switch (key) {
                .c => if (!has_shift) return .copy,
                .x => if (!has_shift) return .cut,
                .v => if (!has_shift) return .paste,
                .z => return if (has_shift) .redo else .undo,
                .y => if (!has_shift and s.redo_supports_ctrl_y) return .redo,
                .a => if (!has_shift) return .select_all,
                .w => if (!has_shift) return .close_surface,
                .q => if (!has_shift) return .quit_app,
                .comma => if (!has_shift) return .open_preferences,
                .i => if (has_shift) return .toggle_inspector,
                .backspace => if (!has_shift) {
                    return if (s.line_jump_uses_primary_mod) .delete_line_backward else .delete_word_backward;
                },
                .delete_forward => if (!has_shift and !s.line_jump_uses_primary_mod) return .delete_word_forward,
                .arrow_left => if (s.line_jump_uses_primary_mod) {
                    return if (has_shift) .select_line_start else .move_line_start;
                },
                .arrow_right => if (s.line_jump_uses_primary_mod) {
                    return if (has_shift) .select_line_end else .move_line_end;
                },
                else => {},
            }
        }

        if (non_shift == s.word_jump_mod) {
            switch (key) {
                .arrow_left => return if (has_shift) .select_word_left else .move_word_left,
                .arrow_right => return if (has_shift) .select_word_right else .move_word_right,
                .backspace => if (!has_shift) return .delete_word_backward,
                .delete_forward => if (!has_shift) return .delete_word_forward,
                else => {},
            }
        }

        if (non_shift == 0) {
            switch (key) {
                .home => return if (has_shift) .select_line_start else .move_line_start,
                .end => return if (has_shift) .select_line_end else .move_line_end,
                else => {},
            }
        }

        return null;
    }

    /// Computes platform-native window chrome geometry and titlebar traffic-light / caption-button safe insets,
    /// scaled by `scale_factor` (clamped to `[0.5, 4.0]`).
    pub fn chromeMetrics(self: PlatformIdiom, role: DesktopSurfaceRole, scale_factor: f32) WindowChromeMetrics {
        const scale = if (std.math.isFinite(scale_factor)) std.math.clamp(scale_factor, 0.5, 4.0) else 1.0;
        const base: WindowChromeMetrics = switch (self) {
            .macos_aqua => switch (role) {
                .primary_window, .inspector_utility => .{
                    .titlebar_height_px = 38.0,
                    .leading_controls_inset_px = 72.0,
                    .trailing_controls_inset_px = 12.0,
                    .corner_radius_px = 12.0,
                    .resize_border_px = 5.0,
                },
                .hud_panel, .popover_flyout, .status_menu_popup => .{
                    .titlebar_height_px = 28.0,
                    .leading_controls_inset_px = 12.0,
                    .trailing_controls_inset_px = 12.0,
                    .corner_radius_px = 10.0,
                    .resize_border_px = 4.0,
                },
            },
            .windows_fluent => switch (role) {
                .primary_window, .inspector_utility => .{
                    .titlebar_height_px = 36.0,
                    .leading_controls_inset_px = 12.0,
                    .trailing_controls_inset_px = 138.0,
                    .corner_radius_px = 8.0,
                    .resize_border_px = 6.0,
                },
                .hud_panel, .popover_flyout, .status_menu_popup => .{
                    .titlebar_height_px = 28.0,
                    .leading_controls_inset_px = 10.0,
                    .trailing_controls_inset_px = 10.0,
                    .corner_radius_px = 8.0,
                    .resize_border_px = 4.0,
                },
            },
            .linux_freedesktop => switch (role) {
                .primary_window, .inspector_utility => .{
                    .titlebar_height_px = 36.0,
                    .leading_controls_inset_px = 12.0,
                    .trailing_controls_inset_px = 96.0,
                    .corner_radius_px = 10.0,
                    .resize_border_px = 5.0,
                },
                .hud_panel, .popover_flyout, .status_menu_popup => .{
                    .titlebar_height_px = 28.0,
                    .leading_controls_inset_px = 10.0,
                    .trailing_controls_inset_px = 10.0,
                    .corner_radius_px = 8.0,
                    .resize_border_px = 4.0,
                },
            },
            .web_dom => .{
                .titlebar_height_px = 0.0,
                .leading_controls_inset_px = 0.0,
                .trailing_controls_inset_px = 0.0,
                .corner_radius_px = 0.0,
                .resize_border_px = 0.0,
            },
        };
        return .{
            .titlebar_height_px = base.titlebar_height_px * scale,
            .leading_controls_inset_px = base.leading_controls_inset_px * scale,
            .trailing_controls_inset_px = base.trailing_controls_inset_px * scale,
            .corner_radius_px = base.corner_radius_px * scale,
            .resize_border_px = base.resize_border_px * scale,
        };
    }

    /// Orders confirmation and cancellation dialog buttons according to platform human-interface guidelines.
    pub fn orderDialogButtons(self: PlatformIdiom, confirm_label: []const u8, cancel_label: []const u8) DialogButtonPair {
        return switch (self.spec().dialog_button_order) {
            .cancel_then_confirm => .{
                .leading_label = cancel_label,
                .leading_is_confirm = false,
                .trailing_label = confirm_label,
                .trailing_is_confirm = true,
            },
            .confirm_then_cancel => .{
                .leading_label = confirm_label,
                .leading_is_confirm = true,
                .trailing_label = cancel_label,
                .trailing_is_confirm = false,
            },
        };
    }
};

pub const DialogButtonOrder = enum(u8) {
    cancel_then_confirm = 0,
    confirm_then_cancel = 1,
};

pub const WindowControlsSide = enum(u8) {
    leading_left = 0,
    trailing_right = 1,
};

pub const BackdropMaterial = enum(u8) {
    solid_surface = 0,
    macos_vibrancy_hud = 1,
    windows_mica_acrylic = 2,
    linux_xdg_blur_or_solid = 3,
    web_css_backdrop = 4,
};

pub const ScrollMomentumProfile = enum(u8) {
    apple_rubber_band = 0,
    fluent_critically_damped = 1,
    freedesktop_kinetic = 2,
    browser_native = 3,
};

pub const MenuBarPlacement = enum(u8) {
    none = 0,
    global_system_bar = 1,
    window_title_or_header = 2,
};

pub const StatusItemKind = enum(u8) {
    none = 0,
    macos_ns_status_item = 1,
    windows_notify_icon = 2,
    freedesktop_status_notifier = 3,
};

pub const A11yBridgeKind = enum(u8) {
    macos_ns_accessibility = 0,
    windows_uia = 1,
    linux_at_spi2 = 2,
    web_aria_dom = 3,
};

pub const DesktopSurfaceRole = enum(u8) {
    primary_window = 0,
    hud_panel = 1,
    popover_flyout = 2,
    status_menu_popup = 3,
    inspector_utility = 4,
};

pub const IdiomSpec = struct {
    idiom: PlatformIdiom,
    primary_shortcut_mod: u8,
    word_jump_mod: u8,
    line_jump_uses_primary_mod: bool,
    redo_supports_ctrl_y: bool,
    dialog_button_order: DialogButtonOrder,
    window_controls_side: WindowControlsSide,
    default_backdrop: BackdropMaterial,
    scroll_momentum: ScrollMomentumProfile,
    menu_bar_placement: MenuBarPlacement,
    status_item_kind: StatusItemKind,
    a11y_bridge_kind: A11yBridgeKind,
};

pub const WindowChromeMetrics = struct {
    titlebar_height_px: f32,
    leading_controls_inset_px: f32,
    trailing_controls_inset_px: f32,
    corner_radius_px: f32,
    resize_border_px: f32,
};

pub const DialogButtonPair = struct {
    leading_label: []const u8,
    leading_is_confirm: bool,
    trailing_label: []const u8,
    trailing_is_confirm: bool,
};

pub const ShortcutKey = enum(u8) {
    none = 0,
    a = 1,
    c = 2,
    v = 3,
    x = 4,
    z = 5,
    y = 6,
    w = 7,
    q = 8,
    i = 9,
    comma = 10,
    backspace = 11,
    delete_forward = 12,
    arrow_left = 13,
    arrow_right = 14,
    home = 15,
    end = 16,
};

pub const ShortcutAction = enum(u8) {
    copy = 0,
    cut = 1,
    paste = 2,
    undo = 3,
    redo = 4,
    select_all = 5,
    delete_word_backward = 6,
    delete_word_forward = 7,
    delete_line_backward = 8,
    move_word_left = 9,
    move_word_right = 10,
    select_word_left = 11,
    select_word_right = 12,
    move_line_start = 13,
    move_line_end = 14,
    select_line_start = 15,
    select_line_end = 16,
    close_surface = 17,
    quit_app = 18,
    open_preferences = 19,
    toggle_inspector = 20,
};

/// Cross-platform pointer cursor shape with OS-native identifier mappings.
pub const CursorShape = enum(u8) {
    arrow = 0,
    pointer_hand = 1,
    ibeam_text = 2,
    resize_ew = 3,
    resize_ns = 4,
    grab = 5,
    grabbing = 6,
    crosshair = 7,
    not_allowed = 8,

    pub fn win32ResourceId(self: CursorShape) u16 {
        return switch (self) {
            .arrow => 32512, // IDC_ARROW
            .pointer_hand => 32649, // IDC_HAND
            .ibeam_text => 32513, // IDC_IBEAM
            .resize_ew => 32644, // IDC_SIZEWE
            .resize_ns => 32645, // IDC_SIZENS
            .grab, .grabbing => 32646, // IDC_SIZEALL
            .crosshair => 32515, // IDC_CROSS
            .not_allowed => 32648, // IDC_NO
        };
    }

    pub fn macosSelectorName(self: CursorShape) [:0]const u8 {
        return switch (self) {
            .arrow => "arrowCursor",
            .pointer_hand => "pointingHandCursor",
            .ibeam_text => "IBeamCursor",
            .resize_ew => "resizeLeftRightCursor",
            .resize_ns => "resizeUpDownCursor",
            .grab => "openHandCursor",
            .grabbing => "closedHandCursor",
            .crosshair => "crosshairCursor",
            .not_allowed => "operationNotAllowedCursor",
        };
    }

    pub fn waylandXcursorName(self: CursorShape) [:0]const u8 {
        return switch (self) {
            .arrow => "default",
            .pointer_hand => "pointer",
            .ibeam_text => "text",
            .resize_ew => "ew-resize",
            .resize_ns => "ns-resize",
            .grab => "grab",
            .grabbing => "grabbing",
            .crosshair => "crosshair",
            .not_allowed => "not-allowed",
        };
    }

    pub fn cssName(self: CursorShape) [:0]const u8 {
        return self.waylandXcursorName();
    }
};

test "platform idioms resolve macOS Aqua vs Windows Fluent shortcuts, dialog order, and chrome insets" {
    const mac = PlatformIdiom.macos_aqua;
    const win = PlatformIdiom.windows_fluent;
    const lin = PlatformIdiom.linux_freedesktop;

    // macOS uses Cmd (MOD_SUPER) for primary actions, Cmd+Shift+Z for redo, Opt+Arrow for word jump, Cmd+Arrow for line jump.
    try std.testing.expectEqual(@as(?ShortcutAction, .copy), mac.resolveShortcut(MOD_SUPER, .c));
    try std.testing.expectEqual(@as(?ShortcutAction, null), mac.resolveShortcut(MOD_CTRL, .c));
    try std.testing.expectEqual(@as(?ShortcutAction, .undo), mac.resolveShortcut(MOD_SUPER, .z));
    try std.testing.expectEqual(@as(?ShortcutAction, .redo), mac.resolveShortcut(MOD_SUPER | MOD_SHIFT, .z));
    try std.testing.expectEqual(@as(?ShortcutAction, null), mac.resolveShortcut(MOD_SUPER, .y));
    try std.testing.expectEqual(@as(?ShortcutAction, .move_word_left), mac.resolveShortcut(MOD_ALT, .arrow_left));
    try std.testing.expectEqual(@as(?ShortcutAction, .move_line_start), mac.resolveShortcut(MOD_SUPER, .arrow_left));
    try std.testing.expectEqual(@as(?ShortcutAction, .delete_line_backward), mac.resolveShortcut(MOD_SUPER, .backspace));
    try std.testing.expectEqual(@as(?ShortcutAction, .open_preferences), mac.resolveShortcut(MOD_SUPER, .comma));

    // Windows Fluent uses Ctrl (MOD_CTRL) for primary actions and word jump, and supports both Ctrl+Y and Ctrl+Shift+Z for redo.
    try std.testing.expectEqual(@as(?ShortcutAction, .copy), win.resolveShortcut(MOD_CTRL, .c));
    try std.testing.expectEqual(@as(?ShortcutAction, .undo), win.resolveShortcut(MOD_CTRL, .z));
    try std.testing.expectEqual(@as(?ShortcutAction, .redo), win.resolveShortcut(MOD_CTRL, .y));
    try std.testing.expectEqual(@as(?ShortcutAction, .redo), win.resolveShortcut(MOD_CTRL | MOD_SHIFT, .z));
    try std.testing.expectEqual(@as(?ShortcutAction, .move_word_right), win.resolveShortcut(MOD_CTRL, .arrow_right));
    try std.testing.expectEqual(@as(?ShortcutAction, .delete_word_backward), win.resolveShortcut(MOD_CTRL, .backspace));

    // Dialog button ordering: Cancel/Save on macOS & Linux vs Save/Cancel on Windows.
    const mac_dlg = mac.orderDialogButtons("Save", "Cancel");
    try std.testing.expect(!mac_dlg.leading_is_confirm);
    try std.testing.expect(mac_dlg.trailing_is_confirm);

    const win_dlg = win.orderDialogButtons("Save", "Cancel");
    try std.testing.expect(win_dlg.leading_is_confirm);
    try std.testing.expect(!win_dlg.trailing_is_confirm);

    const lin_dlg = lin.orderDialogButtons("Save", "Cancel");
    try std.testing.expect(!lin_dlg.leading_is_confirm);
    try std.testing.expect(lin_dlg.trailing_is_confirm);

    // Extra modifiers must not falsely match single-modifier chords.
    try std.testing.expectEqual(@as(?ShortcutAction, null), mac.resolveShortcut(MOD_SUPER | MOD_CTRL, .c));
    try std.testing.expectEqual(@as(?ShortcutAction, null), mac.resolveShortcut(MOD_SUPER | MOD_ALT, .arrow_left));
    try std.testing.expectEqual(@as(?ShortcutAction, null), win.resolveShortcut(MOD_CTRL | MOD_ALT, .arrow_left));
    try std.testing.expectEqual(@as(?ShortcutAction, null), win.resolveShortcut(MOD_CTRL | MOD_SUPER, .c));

    // Chrome safe insets: macOS reserves leading left inset for traffic lights; Windows reserves trailing right for caption buttons,
    // and scale_factor scales physical pixel metrics proportionally.
    const mac_1x = mac.chromeMetrics(.primary_window, 1.0);
    const mac_2x = mac.chromeMetrics(.primary_window, 2.0);
    const win_chrome = win.chromeMetrics(.primary_window, 1.5);
    try std.testing.expectApproxEqAbs(@as(f32, 38.0), mac_1x.titlebar_height_px, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 76.0), mac_2x.titlebar_height_px, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 144.0), mac_2x.leading_controls_inset_px, 0.001);
    try std.testing.expect(mac_2x.leading_controls_inset_px > mac_2x.trailing_controls_inset_px);
    try std.testing.expect(win_chrome.trailing_controls_inset_px > win_chrome.leading_controls_inset_px);
}
