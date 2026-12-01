//! Headless behavioral contracts for interactive UI controls.
//! Pure, zero-allocation state machines and geometry helpers with zero visual
//! styling, color, or layout-chrome assumptions. Apps and copyable `blueprints/`
//! bind these contracts to whatever visual aesthetic they choose while keeping
//! keyboard navigation, focus traps, clamping, and ARIA state deterministic.

const std = @import("std");
const assert = std.debug.assert;

/// Shared interactive state flags for focus rings, hover/press feedback, active selection, and disabled gating.
pub const WidgetState = packed struct(u8) {
    hovered: bool = false,
    focused: bool = false,
    pressed: bool = false,
    active: bool = false,
    disabled: bool = false,
    _pad: u3 = 0,
};

/// Headless roving-tabindex / segmented-tab state machine.
pub const TabsContract = struct {
    count: usize = 0,
    active_idx: usize = 0,
    focused_idx: ?usize = null,
    hovered_idx: ?usize = null,

    pub fn init(count: usize, initial_active: usize) TabsContract {
        return .{
            .count = count,
            .active_idx = if (count == 0) 0 else @min(initial_active, count - 1),
        };
    }

    pub fn select(self: *TabsContract, idx: usize) bool {
        if (self.count == 0 or idx >= self.count) return false;
        const changed = self.active_idx != idx;
        self.active_idx = idx;
        self.focused_idx = idx;
        return changed;
    }

    pub fn moveNext(self: *TabsContract, activate: bool) usize {
        if (self.count == 0) return 0;
        const cur = self.focused_idx orelse self.active_idx;
        const next = (cur + 1) % self.count;
        self.focused_idx = next;
        if (activate) self.active_idx = next;
        return next;
    }

    pub fn movePrev(self: *TabsContract, activate: bool) usize {
        if (self.count == 0) return 0;
        const cur = self.focused_idx orelse self.active_idx;
        const prev = if (cur == 0) self.count - 1 else cur - 1;
        self.focused_idx = prev;
        if (activate) self.active_idx = prev;
        return prev;
    }

    pub fn moveHome(self: *TabsContract, activate: bool) usize {
        if (self.count == 0) return 0;
        self.focused_idx = 0;
        if (activate) self.active_idx = 0;
        return 0;
    }

    pub fn moveEnd(self: *TabsContract, activate: bool) usize {
        if (self.count == 0) return 0;
        const last = self.count - 1;
        self.focused_idx = last;
        if (activate) self.active_idx = last;
        return last;
    }

    pub fn activateFocused(self: *TabsContract) bool {
        const fi = self.focused_idx orelse return false;
        return self.select(fi);
    }
};

/// Headless continuous or stepped `[0.0, 1.0]` slider state machine.
pub const SliderContract = struct {
    value: f32 = 0.0,
    step: f32 = 0.05,
    page_step: f32 = 0.2,
    state: WidgetState = .{},

    pub fn init(initial: f32, step: f32) SliderContract {
        const v = if (std.math.isFinite(initial)) std.math.clamp(initial, 0.0, 1.0) else 0.0;
        const s = if (std.math.isFinite(step) and step > 0.0) std.math.clamp(step, 0.001, 1.0) else 0.05;
        return .{ .value = v, .step = s };
    }

    pub fn setValue(self: *SliderContract, next_val: f32) bool {
        if (self.state.disabled or !std.math.isFinite(next_val)) return false;
        const clamped = std.math.clamp(next_val, 0.0, 1.0);
        const changed = @abs(clamped - self.value) > 1e-6;
        self.value = clamped;
        return changed;
    }

    pub fn setFromPointer(self: *SliderContract, pointer_x: f32, track_x: f32, track_w: f32) bool {
        if (self.state.disabled or !std.math.isFinite(pointer_x) or !std.math.isFinite(track_x) or track_w <= 0.0) {
            return false;
        }
        return self.setValue((pointer_x - track_x) / track_w);
    }

    pub fn increment(self: *SliderContract) bool {
        return self.setValue(self.value + self.step);
    }

    pub fn decrement(self: *SliderContract) bool {
        return self.setValue(self.value - self.step);
    }

    pub fn pageUp(self: *SliderContract) bool {
        return self.setValue(self.value + self.page_step);
    }

    pub fn pageDown(self: *SliderContract) bool {
        return self.setValue(self.value - self.page_step);
    }

    pub fn toMin(self: *SliderContract) bool {
        return self.setValue(0.0);
    }

    pub fn toMax(self: *SliderContract) bool {
        return self.setValue(1.0);
    }
};

/// Headless dropdown / select listbox state machine with keyboard traversal and dismissal.
pub const DropdownContract = struct {
    option_count: usize = 0,
    selected_idx: usize = 0,
    hovered_idx: ?usize = null,
    open: bool = false,
    state: WidgetState = .{},

    pub fn init(option_count: usize, initial_selected: usize) DropdownContract {
        return .{
            .option_count = option_count,
            .selected_idx = if (option_count == 0) 0 else @min(initial_selected, option_count - 1),
        };
    }

    pub fn toggle(self: *DropdownContract) bool {
        if (self.state.disabled or self.option_count == 0) return false;
        self.open = !self.open;
        if (self.open) {
            self.hovered_idx = self.selected_idx;
        } else {
            self.hovered_idx = null;
        }
        return self.open;
    }

    pub fn close(self: *DropdownContract) void {
        self.open = false;
        self.hovered_idx = null;
    }

    pub fn highlightNext(self: *DropdownContract) ?usize {
        if (self.state.disabled or self.option_count == 0) return null;
        if (!self.open) self.open = true;
        const cur = self.hovered_idx orelse self.selected_idx;
        const next = (cur + 1) % self.option_count;
        self.hovered_idx = next;
        return next;
    }

    pub fn highlightPrev(self: *DropdownContract) ?usize {
        if (self.state.disabled or self.option_count == 0) return null;
        if (!self.open) self.open = true;
        const cur = self.hovered_idx orelse self.selected_idx;
        const prev = if (cur == 0) self.option_count - 1 else cur - 1;
        self.hovered_idx = prev;
        return prev;
    }

    pub fn commitHighlighted(self: *DropdownContract) bool {
        if (!self.open or self.option_count == 0) return false;
        const idx = self.hovered_idx orelse self.selected_idx;
        return self.select(idx);
    }

    pub fn select(self: *DropdownContract, idx: usize) bool {
        if (self.state.disabled or idx >= self.option_count) return false;
        const changed = self.selected_idx != idx;
        self.selected_idx = idx;
        self.open = false;
        self.hovered_idx = null;
        return changed;
    }
};

/// Headless modal dialog focus-trap and Escape dismissal contract.
pub const ModalContract = struct {
    pub const SCRIM_NODE_ID: u32 = 0xFFFF_FFE0;
    open: bool = false,
    focusable_count: usize = 0,
    focused_slot: usize = 0,
    dismiss_on_escape: bool = true,
    dismiss_on_scrim: bool = true,

    pub fn openModal(self: *ModalContract, focusable_count: usize) void {
        self.open = true;
        self.focusable_count = focusable_count;
        self.focused_slot = 0;
    }

    pub fn closeModal(self: *ModalContract) void {
        self.open = false;
        self.focused_slot = 0;
    }

    pub fn handleEscape(self: *ModalContract) bool {
        if (!self.open or !self.dismiss_on_escape) return false;
        self.closeModal();
        return true;
    }

    pub fn handleScrimClick(self: *ModalContract) bool {
        if (!self.open or !self.dismiss_on_scrim) return false;
        self.closeModal();
        return true;
    }

    pub fn focusNext(self: *ModalContract) usize {
        if (!self.open or self.focusable_count == 0) return 0;
        self.focused_slot = (self.focused_slot + 1) % self.focusable_count;
        return self.focused_slot;
    }

    pub fn focusPrev(self: *ModalContract) usize {
        if (!self.open or self.focusable_count == 0) return 0;
        self.focused_slot = if (self.focused_slot == 0) self.focusable_count - 1 else self.focused_slot - 1;
        return self.focused_slot;
    }
};

/// Headless proportional scrollbar thumb geometry and drag-to-scroll mapping.
pub const ScrollBarContract = struct {
    pub const ThumbSpan = struct {
        y: f32,
        h: f32,
        visible: bool,
    };

    pub fn computeThumb(track_y: f32, track_h: f32, scroll_y: f32, content_h: f32, viewport_h: f32) ThumbSpan {
        if (content_h <= viewport_h or track_h <= 8.0 or viewport_h <= 0.0) {
            return .{ .y = track_y, .h = 0.0, .visible = false };
        }
        const ratio = std.math.clamp(viewport_h / content_h, 0.08, 1.0);
        const thumb_h = @min(track_h, @max(18.0, track_h * ratio));
        const max_scroll = content_h - viewport_h;
        const t = std.math.clamp(scroll_y / max_scroll, 0.0, 1.0);
        return .{
            .y = track_y + (track_h - thumb_h) * t,
            .h = thumb_h,
            .visible = true,
        };
    }

    pub fn scrollFromThumbY(thumb_y: f32, track_y: f32, track_h: f32, thumb_h: f32, content_h: f32, viewport_h: f32) f32 {
        if (content_h <= viewport_h) return 0.0;
        const travel = track_h - thumb_h;
        if (travel <= 0.0) return 0.0;
        const t = std.math.clamp((thumb_y - track_y) / travel, 0.0, 1.0);
        return t * (content_h - viewport_h);
    }
};

/// Headless viewport-clamped tooltip anchor placement solver.
pub const TooltipContract = struct {
    pub fn computeOrigin(anchor_x: f32, anchor_y: f32, box_w: f32, box_h: f32, viewport_w: f32, viewport_h: f32) [2]f32 {
        assert(box_w >= 0.0 and box_h >= 0.0);
        const tx = std.math.clamp(anchor_x, 6.0, @max(6.0, viewport_w - box_w - 6.0));
        const max_y = @max(4.0, viewport_h - box_h - 4.0);
        const raw_ty = if (anchor_y - box_h - 6.0 >= 4.0)
            anchor_y - box_h - 6.0
        else
            anchor_y + 18.0;
        const ty = std.math.clamp(raw_ty, 4.0, max_y);
        return .{ tx, ty };
    }
};

test "headless contracts: tabs, slider, dropdown, modal focus trap, scrollbar, and tooltip placement" {
    // Tabs wrap-around and activation
    var tabs = TabsContract.init(3, 0);
    try std.testing.expectEqual(@as(usize, 1), tabs.moveNext(false));
    try std.testing.expectEqual(@as(usize, 0), tabs.active_idx);
    try std.testing.expect(tabs.activateFocused());
    try std.testing.expectEqual(@as(usize, 1), tabs.active_idx);
    try std.testing.expectEqual(@as(usize, 0), tabs.movePrev(true));
    try std.testing.expectEqual(@as(usize, 2), tabs.movePrev(true));

    // Slider clamping and disabled guard
    var sl = SliderContract.init(0.5, 0.1);
    try std.testing.expect(sl.setFromPointer(150.0, 100.0, 200.0));
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), sl.value, 1e-4);
    try std.testing.expect(sl.increment());
    try std.testing.expectApproxEqAbs(@as(f32, 0.35), sl.value, 1e-4);
    sl.state.disabled = true;
    try std.testing.expect(!sl.increment());

    // Dropdown open, traverse, commit
    var dd = DropdownContract.init(3, 0);
    try std.testing.expect(dd.toggle());
    try std.testing.expectEqual(@as(?usize, 1), dd.highlightNext());
    try std.testing.expect(dd.commitHighlighted());
    try std.testing.expectEqual(@as(usize, 1), dd.selected_idx);
    try std.testing.expect(!dd.open);

    // Modal focus trap + Escape dismissal
    var modal = ModalContract{};
    modal.openModal(3);
    try std.testing.expectEqual(@as(usize, 1), modal.focusNext());
    try std.testing.expectEqual(@as(usize, 2), modal.focusNext());
    try std.testing.expectEqual(@as(usize, 0), modal.focusNext());
    try std.testing.expectEqual(@as(usize, 2), modal.focusPrev());
    try std.testing.expect(modal.handleEscape());
    try std.testing.expect(!modal.open);

    // ScrollBar proportional thumb & drag round-trip
    const thumb = ScrollBarContract.computeThumb(10.0, 200.0, 250.0, 1000.0, 500.0);
    try std.testing.expect(thumb.visible);
    try std.testing.expectApproxEqAbs(@as(f32, 100.0), thumb.h, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 60.0), thumb.y, 1e-3);
    const back = ScrollBarContract.scrollFromThumbY(thumb.y, 10.0, 200.0, thumb.h, 1000.0, 500.0);
    try std.testing.expectApproxEqAbs(@as(f32, 250.0), back, 1e-2);

    // Tooltip clamping near top-right edge
    const origin = TooltipContract.computeOrigin(790.0, 8.0, 120.0, 24.0, 800.0, 600.0);
    try std.testing.expect(origin[0] + 120.0 <= 800.0);
    try std.testing.expect(origin[1] >= 4.0);
}
