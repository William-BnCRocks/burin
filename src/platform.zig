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

/// Surface placement policy for top-level desktop windows and borderless tray popups.
pub const SurfaceAnchor = enum(u8) {
    default = 0,
    primary_work_area_bottom_right = 1,
};

pub const DEFAULT_TRAY_INSET_PX: u32 = 12;
pub const MAX_SURFACE_DIM_PX: u32 = 8192;

pub fn sanitizeTrayScale(raw_scale: f32) f32 {
    if (!std.math.isFinite(raw_scale) or raw_scale <= 0.0) return 1.0;
    return std.math.clamp(raw_scale, 0.5, 5.0);
}

/// Physical screen or work-area rectangle in virtual-desktop coordinates.
pub const WorkAreaRect = struct {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,

    pub fn width64(self: WorkAreaRect) i64 {
        return @as(i64, self.right) - @as(i64, self.left);
    }

    pub fn height64(self: WorkAreaRect) i64 {
        return @as(i64, self.bottom) - @as(i64, self.top);
    }

    pub fn width(self: WorkAreaRect) i32 {
        return @intCast(std.math.clamp(self.width64(), std.math.minInt(i32), std.math.maxInt(i32)));
    }

    pub fn height(self: WorkAreaRect) i32 {
        return @intCast(std.math.clamp(self.height64(), std.math.minInt(i32), std.math.maxInt(i32)));
    }

    pub fn isValid(self: WorkAreaRect) bool {
        return self.width64() > 0 and self.height64() > 0;
    }

    pub fn containsPoint(self: WorkAreaRect, x: i32, y: i32) bool {
        return x >= self.left and x < self.right and y >= self.top and y < self.bottom;
    }

    pub fn containsRect(self: WorkAreaRect, x: i32, y: i32, w: u32, h: u32) bool {
        if (!self.isValid()) return false;
        const x0: i64 = @as(i64, x);
        const y0: i64 = @as(i64, y);
        const x1: i64 = x0 + @as(i64, w);
        const y1: i64 = y0 + @as(i64, h);
        return x0 >= @as(i64, self.left) and y0 >= @as(i64, self.top) and
            x1 <= @as(i64, self.right) and y1 <= @as(i64, self.bottom);
    }
};

/// Multi-monitor topology entry pairing a physical monitor rectangle, taskbar-adjusted work area,
/// per-monitor DPI scale factor, and primary-display flag.
pub const MonitorWorkAreaDesc = struct {
    monitor_rect: WorkAreaRect,
    work_area: WorkAreaRect,
    scale_factor: f32 = 1.0,
    is_primary: bool = false,
};

/// Resolved physical placement and DPI coordinate transform for a borderless tray surface
/// anchored to the primary monitor's work area.
pub const TrayPopupPlacement = struct {
    x: i32,
    y: i32,
    phys_width: u32,
    phys_height: u32,
    logical_width: u32,
    logical_height: u32,
    inset_phys_x: i64,
    inset_phys_y: i64,
    scale_factor: f32,

    /// Maps physical client-area pointer coordinates `(client_phys_x, client_phys_y)` into
    /// logical 96-DPI surface coordinates matching `DrawBuilder` / `hit_test` geometry.
    pub fn clientPhysToLogical(self: TrayPopupPlacement, client_phys_x: i32, client_phys_y: i32) [2]f32 {
        const sc = if (std.math.isFinite(self.scale_factor) and self.scale_factor > 0.01) self.scale_factor else 1.0;
        return .{
            @as(f32, @floatFromInt(client_phys_x)) / sc,
            @as(f32, @floatFromInt(client_phys_y)) / sc,
        };
    }

    /// Maps a logical control center `(logical_x, logical_y)` to physical client-area pixel coordinates.
    pub fn logicalToClientPhys(self: TrayPopupPlacement, logical_x: f32, logical_y: f32) [2]i32 {
        const sc = if (std.math.isFinite(self.scale_factor) and self.scale_factor > 0.01) self.scale_factor else 1.0;
        return .{
            @intFromFloat(@round(logical_x * sc)),
            @intFromFloat(@round(logical_y * sc)),
        };
    }

    pub fn isInsideWorkArea(self: TrayPopupPlacement, work_area: WorkAreaRect) bool {
        return work_area.containsRect(self.x, self.y, self.phys_width, self.phys_height);
    }
};

/// Computes deterministic bottom-right primary-monitor work-area placement for a borderless tray popup.
/// Scales `logical_width`, `logical_height`, and `logical_inset_px` by `primary_scale` and clamps the
/// resulting physical window rectangle so it never escapes `primary_work_area` or `MAX_SURFACE_DIM_PX`.
pub fn computePrimaryWorkAreaPlacement(
    primary_work_area: WorkAreaRect,
    primary_scale: f32,
    logical_width: u32,
    logical_height: u32,
    logical_inset_px: u32,
) ?TrayPopupPlacement {
    const wa_w64 = primary_work_area.width64();
    const wa_h64 = primary_work_area.height64();
    if (wa_w64 <= 0 or wa_h64 <= 0) return null;

    const sc = sanitizeTrayScale(primary_scale);
    const log_w: u32 = if (logical_width > 0 and logical_width <= MAX_SURFACE_DIM_PX) logical_width else 360;
    const log_h: u32 = if (logical_height > 0 and logical_height <= MAX_SURFACE_DIM_PX) logical_height else 480;
    const log_inset: u32 = if (logical_inset_px > 0) logical_inset_px else DEFAULT_TRAY_INSET_PX;

    var raw_phys_w: u64 = @intFromFloat(@as(f64, @floatFromInt(log_w)) * @as(f64, sc) + 0.5);
    var raw_phys_h: u64 = @intFromFloat(@as(f64, @floatFromInt(log_h)) * @as(f64, sc) + 0.5);
    if (raw_phys_w == 0) raw_phys_w = 1;
    if (raw_phys_h == 0) raw_phys_h = 1;
    if (raw_phys_w > MAX_SURFACE_DIM_PX) raw_phys_w = MAX_SURFACE_DIM_PX;
    if (raw_phys_h > MAX_SURFACE_DIM_PX) raw_phys_h = MAX_SURFACE_DIM_PX;
    if (raw_phys_w > @as(u64, @intCast(wa_w64))) raw_phys_w = @intCast(wa_w64);
    if (raw_phys_h > @as(u64, @intCast(wa_h64))) raw_phys_h = @intCast(wa_h64);
    const phys_w: u32 = @intCast(raw_phys_w);
    const phys_h: u32 = @intCast(raw_phys_h);

    const max_inset_x64: i64 = @max(@as(i64, 0), wa_w64 - @as(i64, phys_w));
    const max_inset_y64: i64 = @max(@as(i64, 0), wa_h64 - @as(i64, phys_h));

    const scaled_inset_f: f64 = @as(f64, @floatFromInt(log_inset)) * @as(f64, sc) + 0.5;
    const inset_x64: i64 = if (scaled_inset_f >= @as(f64, @floatFromInt(max_inset_x64)))
        max_inset_x64
    else if (scaled_inset_f > 0.0)
        @intFromFloat(scaled_inset_f)
    else
        0;
    const inset_y64: i64 = if (scaled_inset_f >= @as(f64, @floatFromInt(max_inset_y64)))
        max_inset_y64
    else if (scaled_inset_f > 0.0)
        @intFromFloat(scaled_inset_f)
    else
        0;

    const min_x64: i64 = @as(i64, primary_work_area.left);
    const max_x64: i64 = @as(i64, primary_work_area.right) - @as(i64, phys_w);
    const min_y64: i64 = @as(i64, primary_work_area.top);
    const max_y64: i64 = @as(i64, primary_work_area.bottom) - @as(i64, phys_h);

    const x64 = std.math.clamp(max_x64 - inset_x64, min_x64, max_x64);
    const y64 = std.math.clamp(max_y64 - inset_y64, min_y64, max_y64);
    const inset_x: i64 = max_x64 - x64;
    const inset_y: i64 = max_y64 - y64;

    return .{
        .x = @intCast(x64),
        .y = @intCast(y64),
        .phys_width = phys_w,
        .phys_height = phys_h,
        .logical_width = log_w,
        .logical_height = log_h,
        .inset_phys_x = inset_x,
        .inset_phys_y = inset_y,
        .scale_factor = sc,
    };
}

/// Resolves primary-monitor work-area placement across a multi-monitor setup, deliberately ignoring
/// pointer or tray-icon coordinates on secondary displays on both initial show and reopen.
pub fn resolveMultiMonitorPrimaryPlacement(
    monitors: []const MonitorWorkAreaDesc,
    pointer_x: i32,
    pointer_y: i32,
    logical_width: u32,
    logical_height: u32,
    logical_inset_px: u32,
) ?TrayPopupPlacement {
    _ = pointer_x;
    _ = pointer_y;
    if (monitors.len == 0) return null;

    var primary_opt: ?MonitorWorkAreaDesc = null;
    for (monitors) |m| {
        if (m.is_primary) {
            primary_opt = m;
            break;
        }
    }
    if (primary_opt == null) {
        for (monitors) |m| {
            if (m.monitor_rect.containsPoint(0, 0)) {
                primary_opt = m;
                break;
            }
        }
    }
    const primary = primary_opt orelse monitors[0];
    return computePrimaryWorkAreaPlacement(
        primary.work_area,
        primary.scale_factor,
        logical_width,
        logical_height,
        logical_inset_px,
    );
}

test "Win32 primary-monitor work-area tray anchor handles two displays, shifted taskbars, primary changes, and overflow bounds" {
    const instance = @import("instance.zig");
    const theme = @import("theme.zig");
    const atlas_mod = @import("atlas.zig");
    const kit = @import("kit.zig");
    const hit_test = @import("hit_test.zig");
    const cpu_raster = @import("cpu_raster.zig");

    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    // 1. Two displays with different DPI scaling:
    var monitors = [2]MonitorWorkAreaDesc{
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

    const first_show = resolveMultiMonitorPrimaryPlacement(&monitors, 6200, 2040, 320, 420, 12).?;
    try std.testing.expect(first_show.isInsideWorkArea(monitors[0].work_area));
    try std.testing.expect(!monitors[1].work_area.containsPoint(first_show.x, first_show.y));
    try std.testing.expectEqual(@as(u32, 400), first_show.phys_width);
    try std.testing.expectEqual(@as(u32, 525), first_show.phys_height);
    try std.testing.expectEqual(@as(i64, 15), first_show.inset_phys_x);
    try std.testing.expectEqual(@as(i32, 2560 - 400 - 15), first_show.x);
    try std.testing.expectEqual(@as(i32, 1380 - 525 - 15), first_show.y);

    const reopen = resolveMultiMonitorPrimaryPlacement(&monitors, -400, 500, 320, 420, 12).?;
    try std.testing.expectEqual(first_show.x, reopen.x);
    try std.testing.expectEqual(first_show.y, reopen.y);

    // 2. Shifted taskbar work area on primary display:
    monitors[0].work_area = .{ .left = 0, .top = 48, .right = 2472, .bottom = 1440 };
    const shifted = resolveMultiMonitorPrimaryPlacement(&monitors, 5000, 1000, 320, 420, 12).?;
    try std.testing.expect(shifted.isInsideWorkArea(monitors[0].work_area));
    try std.testing.expectEqual(@as(i32, 2472 - 400 - 15), shifted.x);
    try std.testing.expectEqual(@as(i32, 1440 - 525 - 15), shifted.y);

    // 3. Primary-display change: Display B becomes primary (200% scaling, work_area [0, 0, 3840, 2064]).
    monitors[0].is_primary = false;
    monitors[0].monitor_rect = .{ .left = -2560, .top = 0, .right = 0, .bottom = 1440 };
    monitors[0].work_area = .{ .left = -2560, .top = 0, .right = 0, .bottom = 1380 };
    monitors[1].is_primary = true;
    monitors[1].monitor_rect = .{ .left = 0, .top = 0, .right = 3840, .bottom = 2160 };
    monitors[1].work_area = .{ .left = 0, .top = 0, .right = 3840, .bottom = 2064 };

    const after_primary_change = resolveMultiMonitorPrimaryPlacement(&monitors, -1200, 700, 320, 420, 12).?;
    try std.testing.expect(after_primary_change.isInsideWorkArea(monitors[1].work_area));
    try std.testing.expectEqual(@as(u32, 640), after_primary_change.phys_width);
    try std.testing.expectEqual(@as(u32, 840), after_primary_change.phys_height);

    // 4. Extreme work areas, huge insets (1 << 30), 500% DPI (480 DPI = 5.0x), and 8192 framebuffer cap:
    const extreme_wa: WorkAreaRect = .{ .left = std.math.minInt(i32), .top = 0, .right = 1920, .bottom = 1080 };
    const huge_inset = computePrimaryWorkAreaPlacement(extreme_wa, 2.0, 320, 420, (1 << 30) + 2048).?;
    try std.testing.expect(huge_inset.isInsideWorkArea(extreme_wa));
    try std.testing.expectEqual(extreme_wa.left, huge_inset.x);
    try std.testing.expectEqual(@as(i32, 0), huge_inset.y);
    try std.testing.expectEqual(@as(i64, 1920) - @as(i64, 640) - @as(i64, extreme_wa.left), huge_inset.inset_phys_x);

    const dpi500 = computePrimaryWorkAreaPlacement(.{ .left = 0, .top = 0, .right = 16000, .bottom = 9000 }, 5.0, 320, 420, 12).?;
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), dpi500.scale_factor, 0.001);
    try std.testing.expectEqual(@as(u32, 1600), dpi500.phys_width);
    try std.testing.expectEqual(@as(u32, 2100), dpi500.phys_height);

    const capped8192 = computePrimaryWorkAreaPlacement(.{ .left = 0, .top = 0, .right = 16000, .bottom = 9000 }, 2.0, 4500, 300, 12).?;
    try std.testing.expectEqual(@as(u32, MAX_SURFACE_DIM_PX), capped8192.phys_width);

    var inf_pl = first_show;
    inf_pl.scale_factor = std.math.inf(f32);
    const inf_log = inf_pl.clientPhysToLogical(80, -40);
    try std.testing.expectApproxEqAbs(@as(f32, 80.0), inf_log[0], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, -40.0), inf_log[1], 0.001);

    // 5. Verify painted controls inside the borderless tray surface match physical client pointer coordinates:
    const placements = [_]TrayPopupPlacement{ first_show, after_primary_change };
    for (placements) |pl| {
        try ga.setScaleFactor(pl.scale_factor);
        var inst_buf: [64]instance.Instance = @splat(.{});
        var ui = kit.DrawBuilder.init(&inst_buf, &theme.DARK, ga);

        try ui.rect(0, 0, @floatFromInt(pl.logical_width), @floatFromInt(pl.logical_height), theme.DARK.surface, theme.DARK.border, 1.0, 8.0);
        try ui.rectId(16, 60, 288, 36, theme.DARK.accent, theme.DARK.border, 1.0, 6.0, 401);
        try ui.rectId(16, 108, 288, 36, theme.DARK.surface_elevated, theme.DARK.border, 1.0, 6.0, 402);

        const bgra_len = @as(usize, pl.phys_width) * @as(usize, pl.phys_height) * 4;
        const bgra = try gpa.alloc(u8, bgra_len);
        defer gpa.free(bgra);
        var fb = cpu_raster.Framebuffer.init(pl.phys_width, pl.phys_height, bgra);
        fb.scale_factor = pl.scale_factor;
        cpu_raster.rasterizeBgraPremulWithAtlas(
            &fb,
            ui.slice(),
            theme.DARK.bg,
            ga,
            null,
        );

        const btn1_phys = pl.logicalToClientPhys(160.0, 78.0);
        const btn1_log = pl.clientPhysToLogical(btn1_phys[0], btn1_phys[1]);
        try std.testing.expectEqual(@as(u32, 401), hit_test.hitTestInstances(ui.slice(), btn1_log[0], btn1_log[1]).?.node_id);

        const btn2_phys = pl.logicalToClientPhys(160.0, 126.0);
        const btn2_log = pl.clientPhysToLogical(btn2_phys[0], btn2_phys[1]);
        try std.testing.expectEqual(@as(u32, 402), hit_test.hitTestInstances(ui.slice(), btn2_log[0], btn2_log[1]).?.node_id);

        const gap_phys = pl.logicalToClientPhys(160.0, 102.0);
        const btn1_idx = (@as(usize, @intCast(btn1_phys[1])) * @as(usize, pl.phys_width) + @as(usize, @intCast(btn1_phys[0]))) * 4;
        const gap_idx = (@as(usize, @intCast(gap_phys[1])) * @as(usize, pl.phys_width) + @as(usize, @intCast(gap_phys[0]))) * 4;
        try std.testing.expect(!std.mem.eql(u8, bgra[btn1_idx .. btn1_idx + 4], bgra[gap_idx .. gap_idx + 4]));
    }
}
