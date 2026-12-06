//! Headless behavioral contracts for interactive UI controls.
//! Pure, zero-allocation state machines and geometry helpers with zero visual
//! styling, color, or layout-chrome assumptions. Apps and copyable `blueprints/`
//! bind these contracts to whatever visual aesthetic they choose while keeping
//! keyboard navigation, focus traps, clamping, and `ActionSurface` ARIA state
//! deterministic.

const std = @import("std");
const assert = std.debug.assert;
const a11y = @import("a11y.zig");

fn checkedActionId(base: u32, offset: usize) ?u32 {
    if (base == 0) return null;
    if (offset > @as(usize, std.math.maxInt(u32) - base)) return null;
    return base + @as(u32, @intCast(offset));
}

fn stepNextClamped(raw_cur: usize, count: usize) usize {
    if (count == 0) return 0;
    const cur = @min(raw_cur, count - 1);
    return if (cur + 1 >= count) 0 else cur + 1;
}

fn stepPrevClamped(raw_cur: usize, count: usize) usize {
    if (count == 0) return 0;
    const cur = @min(raw_cur, count - 1);
    return if (cur == 0) count - 1 else cur - 1;
}

/// Shared interactive state flags for focus rings, hover/press feedback, active selection, and disabled gating.
pub const WidgetState = packed struct(u8) {
    hovered: bool = false,
    focused: bool = false,
    pressed: bool = false,
    active: bool = false,
    disabled: bool = false,
    _pad: u3 = 0,
};

/// Headless push-button interaction contract with disabled gating and `ActionSurface` descriptor emission.
pub const ButtonContract = struct {
    state: WidgetState = .{},
    activation_count: u32 = 0,

    pub fn init(disabled: bool) ButtonContract {
        return .{ .state = .{ .disabled = disabled } };
    }

    pub fn setDisabled(self: *ButtonContract, disabled: bool) void {
        self.state.disabled = disabled;
        if (disabled) {
            self.state.hovered = false;
            self.state.pressed = false;
            self.state.focused = false;
        }
    }

    pub fn pointerDown(self: *ButtonContract) bool {
        if (self.state.disabled) return false;
        self.state.pressed = true;
        return true;
    }

    /// Completes a pointer press. Returns true and increments `activation_count`
    /// only if the button was pressed, remains enabled, and release occurred inside.
    pub fn pointerUp(self: *ButtonContract, inside: bool) bool {
        const was_pressed = self.state.pressed;
        self.state.pressed = false;
        if (!was_pressed or !inside or self.state.disabled) return false;
        self.activation_count +%= 1;
        return true;
    }

    /// Keyboard / assistive-technology activation (`Enter` / `Space` / UIA Invoke).
    pub fn activate(self: *ButtonContract) bool {
        if (self.state.disabled) return false;
        self.activation_count +%= 1;
        return true;
    }

    /// Builds an `ActionItem` for `ActionSurface`. Callers must supply a non-zero `action_id`.
    pub fn toActionItem(self: *const ButtonContract, action_id: u32, label: []const u8, rect: [4]f32) a11y.ActionItem {
        assert(action_id != 0);
        var item = a11y.ActionItem.initWithCaps(
            action_id,
            label,
            a11y.ActionItem.DEFAULT_UI_BUTTON_CAPS,
            !self.state.disabled,
            rect,
        );
        item.focused = self.state.focused and !self.state.disabled;
        item.checked = self.state.active;
        return item;
    }
};

/// Headless checkbox / toggle-switch / toggle-button interaction contract.
pub const ToggleContract = struct {
    checked: bool = false,
    state: WidgetState = .{},

    pub fn init(initial_checked: bool, disabled: bool) ToggleContract {
        return .{
            .checked = initial_checked,
            .state = .{ .active = initial_checked, .disabled = disabled },
        };
    }

    pub fn setDisabled(self: *ToggleContract, disabled: bool) void {
        self.state.disabled = disabled;
        if (disabled) {
            self.state.hovered = false;
            self.state.pressed = false;
            self.state.focused = false;
        }
    }

    pub fn setChecked(self: *ToggleContract, next_checked: bool) bool {
        if (self.state.disabled) return false;
        const changed = self.checked != next_checked;
        self.checked = next_checked;
        self.state.active = next_checked;
        return changed;
    }

    pub fn toggle(self: *ToggleContract) bool {
        if (self.state.disabled) return false;
        self.checked = !self.checked;
        self.state.active = self.checked;
        return true;
    }

    /// Builds an `ActionItem` for `ActionSurface`. Callers must supply a non-zero `action_id`.
    pub fn toActionItem(self: *const ToggleContract, action_id: u32, label: []const u8, rect: [4]f32) a11y.ActionItem {
        assert(action_id != 0);
        var item = a11y.ActionItem.initWithCaps(
            action_id,
            label,
            a11y.ActionItem.DEFAULT_UI_TOGGLE_CAPS,
            !self.state.disabled,
            rect,
        );
        item.focused = self.state.focused and !self.state.disabled;
        item.checked = self.checked;
        return item;
    }
};

/// Headless roving-focus radio-group contract.
pub const RadioGroupContract = struct {
    count: usize = 0,
    selected_idx: usize = 0,
    focused_idx: ?usize = null,
    hovered_idx: ?usize = null,
    disabled: bool = false,

    pub fn init(count: usize, initial_selected: usize) RadioGroupContract {
        return .{
            .count = count,
            .selected_idx = if (count == 0) 0 else @min(initial_selected, count - 1),
        };
    }

    pub fn setDisabled(self: *RadioGroupContract, disabled: bool) void {
        self.disabled = disabled;
        if (disabled) {
            self.focused_idx = null;
            self.hovered_idx = null;
        }
    }

    pub fn select(self: *RadioGroupContract, idx: usize) bool {
        if (self.disabled or self.count == 0 or idx >= self.count) return false;
        const changed = self.selected_idx != idx;
        self.selected_idx = idx;
        self.focused_idx = idx;
        return changed;
    }

    pub fn moveNext(self: *RadioGroupContract) usize {
        if (self.disabled or self.count == 0) return self.selected_idx;
        const next = stepNextClamped(self.focused_idx orelse self.selected_idx, self.count);
        self.focused_idx = next;
        self.selected_idx = next;
        return next;
    }

    pub fn movePrev(self: *RadioGroupContract) usize {
        if (self.disabled or self.count == 0) return self.selected_idx;
        const prev = stepPrevClamped(self.focused_idx orelse self.selected_idx, self.count);
        self.focused_idx = prev;
        self.selected_idx = prev;
        return prev;
    }

    pub fn moveHome(self: *RadioGroupContract) usize {
        if (self.disabled or self.count == 0) return self.selected_idx;
        self.focused_idx = 0;
        self.selected_idx = 0;
        return 0;
    }

    pub fn moveEnd(self: *RadioGroupContract) usize {
        if (self.disabled or self.count == 0) return self.selected_idx;
        const last = self.count - 1;
        self.focused_idx = last;
        self.selected_idx = last;
        return last;
    }

    /// Emits `ActionSurface` descriptors for each radio option into `out` without painting any instances.
    /// Emits `focused = true` only when `self.focused_idx != null` so unfocused groups do not steal focus.
    pub fn emitActionItems(
        self: *const RadioGroupContract,
        base_action_id: u32,
        labels: []const []const u8,
        rects: []const [4]f32,
        out: []a11y.ActionItem,
    ) usize {
        if (base_action_id == 0) return 0;
        const n = @min(@min(self.count, @min(labels.len, rects.len)), out.len);
        if (n == 0) return 0;
        const sel_idx = @min(self.selected_idx, n - 1);
        const focus_opt: ?usize = if (self.disabled) null else if (self.focused_idx) |fi| @min(fi, n - 1) else null;
        var written: usize = 0;
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const aid = checkedActionId(base_action_id, i) orelse break;
            var item = a11y.ActionItem.initWithCaps(
                aid,
                labels[i],
                a11y.ActionItem.DEFAULT_UI_TOGGLE_CAPS | a11y.ActionItem.CAP_SELECT,
                !self.disabled,
                rects[i],
            );
            item.checked = (i == sel_idx);
            item.focused = (focus_opt != null and focus_opt.? == i);
            out[written] = item;
            written += 1;
        }
        return written;
    }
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
        const next = stepNextClamped(self.focused_idx orelse self.active_idx, self.count);
        self.focused_idx = next;
        if (activate) self.active_idx = next;
        return next;
    }

    pub fn movePrev(self: *TabsContract, activate: bool) usize {
        if (self.count == 0) return 0;
        const prev = stepPrevClamped(self.focused_idx orelse self.active_idx, self.count);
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

    /// Emits `ActionSurface` descriptors for each tab into `out` without painting any instances.
    /// Emits `focused = true` only when `self.focused_idx != null` so unfocused tab bars do not steal focus.
    pub fn emitActionItems(
        self: *const TabsContract,
        base_action_id: u32,
        labels: []const []const u8,
        rects: []const [4]f32,
        out: []a11y.ActionItem,
    ) usize {
        if (base_action_id == 0) return 0;
        const n = @min(@min(self.count, @min(labels.len, rects.len)), out.len);
        if (n == 0) return 0;
        const act_idx = @min(self.active_idx, n - 1);
        const focus_opt: ?usize = if (self.focused_idx) |fi| @min(fi, n - 1) else null;
        var written: usize = 0;
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const aid = checkedActionId(base_action_id, i) orelse break;
            var item = a11y.ActionItem.initWithCaps(
                aid,
                labels[i],
                a11y.ActionItem.DEFAULT_UI_BUTTON_CAPS | a11y.ActionItem.CAP_SELECT,
                true,
                rects[i],
            );
            item.checked = (i == act_idx);
            item.focused = (focus_opt != null and focus_opt.? == i);
            out[written] = item;
            written += 1;
        }
        return written;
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

    /// Builds an `ActionItem` for `ActionSurface`. Callers must supply a non-zero `action_id`.
    pub fn toActionItem(self: *const SliderContract, action_id: u32, label: []const u8, rect: [4]f32) a11y.ActionItem {
        assert(action_id != 0);
        var item = a11y.ActionItem.initWithCaps(
            action_id,
            label,
            a11y.ActionItem.CAP_FOCUS | a11y.ActionItem.CAP_SET_VALUE | a11y.ActionItem.CAP_INVOKE,
            !self.state.disabled,
            rect,
        );
        item.focused = self.state.focused and !self.state.disabled;
        return item;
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

    pub fn setDisabled(self: *DropdownContract, disabled: bool) void {
        self.state.disabled = disabled;
        if (disabled) {
            self.open = false;
            self.hovered_idx = null;
            self.state.hovered = false;
            self.state.pressed = false;
            self.state.focused = false;
        }
    }

    pub fn toggle(self: *DropdownContract) bool {
        if (self.state.disabled or self.option_count == 0) return false;
        self.open = !self.open;
        if (self.open) {
            self.hovered_idx = @min(self.selected_idx, self.option_count - 1);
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
        const next = stepNextClamped(self.hovered_idx orelse self.selected_idx, self.option_count);
        self.hovered_idx = next;
        return next;
    }

    pub fn highlightPrev(self: *DropdownContract) ?usize {
        if (self.state.disabled or self.option_count == 0) return null;
        if (!self.open) self.open = true;
        const prev = stepPrevClamped(self.hovered_idx orelse self.selected_idx, self.option_count);
        self.hovered_idx = prev;
        return prev;
    }

    pub fn commitHighlighted(self: *DropdownContract) bool {
        if (!self.open or self.option_count == 0) return false;
        const idx = @min(self.hovered_idx orelse self.selected_idx, self.option_count - 1);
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

    /// Emits `ActionSurface` descriptors for the trigger button (always, when `trigger_action_id != 0`)
    /// plus each option item when `open == true` and enabled, without painting any instances.
    pub fn emitActionItems(
        self: *const DropdownContract,
        trigger_action_id: u32,
        trigger_label: []const u8,
        trigger_rect: [4]f32,
        option_base_action_id: u32,
        option_labels: []const []const u8,
        option_rects: []const [4]f32,
        out: []a11y.ActionItem,
    ) usize {
        if (out.len == 0 or trigger_action_id == 0) return 0;
        var written: usize = 0;
        const is_expanded = self.open and !self.state.disabled;
        var trigger = a11y.ActionItem.initWithCaps(
            trigger_action_id,
            trigger_label,
            a11y.ActionItem.DEFAULT_UI_BUTTON_CAPS | a11y.ActionItem.CAP_SELECT,
            !self.state.disabled,
            trigger_rect,
        );
        trigger.focused = self.state.focused and !is_expanded and !self.state.disabled;
        trigger.checked = is_expanded;
        out[written] = trigger;
        written += 1;

        if (!is_expanded or option_base_action_id == 0) return written;

        const opt_n = @min(
            @min(self.option_count, @min(option_labels.len, option_rects.len)),
            out.len - written,
        );
        if (opt_n == 0) return written;
        const sel_idx = @min(self.selected_idx, opt_n - 1);
        const hi = @min(self.hovered_idx orelse sel_idx, opt_n - 1);
        var i: usize = 0;
        while (i < opt_n) : (i += 1) {
            const aid = checkedActionId(option_base_action_id, i) orelse break;
            var opt = a11y.ActionItem.initWithCaps(
                aid,
                option_labels[i],
                a11y.ActionItem.DEFAULT_UI_BUTTON_CAPS | a11y.ActionItem.CAP_SELECT,
                true,
                option_rects[i],
            );
            opt.checked = (i == sel_idx);
            opt.focused = (i == hi);
            out[written] = opt;
            written += 1;
        }
        return written;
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
        self.focused_slot = stepNextClamped(self.focused_slot, self.focusable_count);
        return self.focused_slot;
    }

    pub fn focusPrev(self: *ModalContract) usize {
        if (!self.open or self.focusable_count == 0) return 0;
        self.focused_slot = stepPrevClamped(self.focused_slot, self.focusable_count);
        return self.focused_slot;
    }

    /// Emits `ActionSurface` items strictly for the modal's trapped focusable controls
    /// while `open == true` (returns `0` when closed), skipping any `0` action IDs and
    /// enforcing focus-trap isolation.
    pub fn emitTrappedActionItems(
        self: *const ModalContract,
        action_ids: []const u32,
        labels: []const []const u8,
        rects: []const [4]f32,
        out: []a11y.ActionItem,
    ) usize {
        if (!self.open) return 0;
        const limit = @min(self.focusable_count, @min(action_ids.len, @min(labels.len, rects.len)));
        var written: usize = 0;
        var i: usize = 0;
        while (i < limit and written < out.len) : (i += 1) {
            if (action_ids[i] == 0) continue;
            out[written] = a11y.ActionItem.init(action_ids[i], labels[i], true, rects[i]);
            written += 1;
        }
        if (written > 0) {
            const clamped_slot = @min(self.focused_slot, written - 1);
            out[clamped_slot].focused = true;
        }
        return written;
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

test "headless ButtonContract, ToggleContract, RadioGroupContract and ActionSurface projection without any painter" {
    var surface = a11y.ActionSurface.init(1);
    var inbox: a11y.ActionInbox(8) = .{};

    // 1. ButtonContract pointer/keyboard lifecycle + disabled gate.
    var btn = ButtonContract.init(false);
    btn.state.hovered = true;
    try std.testing.expect(btn.pointerDown());
    try std.testing.expect(!btn.pointerUp(false));
    try std.testing.expectEqual(@as(u32, 0), btn.activation_count);
    try std.testing.expect(btn.pointerDown());
    try std.testing.expect(btn.pointerUp(true));
    try std.testing.expectEqual(@as(u32, 1), btn.activation_count);
    btn.setDisabled(true);
    try std.testing.expect(!btn.state.hovered);
    try std.testing.expect(!btn.activate());

    // 2. ToggleContract state & ActionItem toggle capabilities.
    var tog = ToggleContract.init(false, false);
    try std.testing.expect(tog.toggle());
    try std.testing.expect(tog.checked and tog.state.active);
    const tog_item = tog.toActionItem(102, "Auto Save", .{ 10, 50, 120, 28 });
    try std.testing.expect(tog_item.checked);
    try std.testing.expect((tog_item.capabilities_mask & a11y.ActionItem.CAP_TOGGLE) != 0);

    // 3. RadioGroupContract roving focus + ActionSurface publish.
    var radio = RadioGroupContract.init(3, 0);
    try std.testing.expectEqual(@as(usize, 1), radio.moveNext());
    try std.testing.expectEqual(@as(usize, 1), radio.selected_idx);

    const radio_labels = [_][]const u8{ "Fast", "Balanced", "Accurate" };
    const radio_rects = [_][4]f32{
        .{ 10, 90, 90, 24 },
        .{ 110, 90, 90, 24 },
        .{ 210, 90, 90, 24 },
    };
    var items: [8]a11y.ActionItem = @splat(.{});
    items[0] = btn.toActionItem(101, "Submit", .{ 10, 10, 100, 32 });
    items[1] = tog_item;
    const radio_n = radio.emitActionItems(200, &radio_labels, &radio_rects, items[2..]);
    try std.testing.expectEqual(@as(usize, 3), radio_n);

    surface.publish(items[0 .. 2 + radio_n]);
    // Disabled button 101 is rejected by ActionSurface; enabled toggle 102 and radio 201 invoke cleanly.
    try std.testing.expectError(error.ActionDisabled, surface.invokeById(101, .keyboard, &inbox));
    _ = try surface.invokeById(102, .keyboard, &inbox);
    _ = try surface.invokeById(201, .keyboard, &inbox);
    try std.testing.expectEqual(@as(u32, 102), (inbox.popValidated(&surface) orelse return error.TestUnexpectedResult).action_id);
    try std.testing.expectEqual(@as(u32, 201), (inbox.popValidated(&surface) orelse return error.TestUnexpectedResult).action_id);
}

test "headless Tabs, Dropdown, Slider, and Modal emit ActionSurface descriptors with focus-trap isolation" {
    var surface = a11y.ActionSurface.init(1);
    var inbox: a11y.ActionInbox(8) = .{};

    // Unfocused Tabs does NOT steal focus from an explicitly focused Slider later in the slice.
    const unfocused_tabs = TabsContract.init(2, 0);
    var focused_sl = SliderContract.init(0.4, 0.1);
    focused_sl.state.focused = true;
    var buf: [16]a11y.ActionItem = @splat(.{});
    var n: usize = 0;
    n += unfocused_tabs.emitActionItems(
        10,
        &.{ "Overview", "Metrics" },
        &.{ .{ 0, 0, 80, 28 }, .{ 84, 0, 80, 28 } },
        buf[n..],
    );
    buf[n] = focused_sl.toActionItem(20, "Volume", .{ 0, 40, 160, 24 });
    n += 1;
    surface.publish(buf[0..n]);
    try std.testing.expectEqual(@as(u32, 20), surface.focused_action_id);

    // Disabled open Dropdown suppresses expanded state and options.
    var dd = DropdownContract.init(2, 0);
    _ = dd.toggle();
    dd.state.disabled = true;
    const dd_n = dd.emitActionItems(
        30,
        "Theme",
        .{ 0, 80, 140, 28 },
        31,
        &.{ "Dark", "Light" },
        &.{ .{ 0, 112, 140, 24 }, .{ 0, 136, 140, 24 } },
        &buf,
    );
    try std.testing.expectEqual(@as(usize, 1), dd_n);
    try std.testing.expect(!buf[0].checked);
    try std.testing.expect(!buf[0].enabled);

    // Zero base_action_id / u32 wrap-around and zero modal IDs are safely guarded.
    try std.testing.expectEqual(@as(usize, 0), unfocused_tabs.emitActionItems(0, &.{ "A", "B" }, &.{ .{ 0, 0, 10, 10 }, .{ 10, 0, 10, 10 } }, &buf));
    try std.testing.expectEqual(@as(usize, 1), unfocused_tabs.emitActionItems(std.math.maxInt(u32), &.{ "A", "B" }, &.{ .{ 0, 0, 10, 10 }, .{ 10, 0, 10, 10 } }, &buf));

    // OOB public-field mutations stay clamped on moveNext/movePrev.
    var oob_tabs = TabsContract.init(2, 0);
    oob_tabs.focused_idx = std.math.maxInt(usize);
    try std.testing.expectEqual(@as(usize, 0), oob_tabs.moveNext(false));
    oob_tabs.focused_idx = 99;
    try std.testing.expectEqual(@as(usize, 0), oob_tabs.movePrev(false));

    // Modal focus trap: skips 0 IDs and isolates background controls.
    var modal = ModalContract{};
    try std.testing.expectEqual(@as(usize, 0), modal.emitTrappedActionItems(&.{ 500, 501 }, &.{ "Confirm", "Cancel" }, &.{ .{ 20, 20, 80, 32 }, .{ 110, 20, 80, 32 } }, &buf));
    modal.openModal(3);
    _ = modal.focusNext();
    const mn = modal.emitTrappedActionItems(&.{ 0, 500, 501 }, &.{ "Invalid", "Confirm", "Cancel" }, &.{ .{ 0, 0, 10, 10 }, .{ 20, 20, 80, 32 }, .{ 110, 20, 80, 32 } }, &buf);
    try std.testing.expectEqual(@as(usize, 2), mn);
    surface.publish(buf[0..mn]);
    try std.testing.expectEqual(@as(u32, 501), surface.focused_action_id);
    try std.testing.expectError(error.ActionNotFound, surface.invokeById(10, .keyboard, &inbox));
    _ = try surface.invokeFocused(.keyboard, &inbox);
    try std.testing.expectEqual(@as(u32, 501), (inbox.popValidated(&surface) orelse return error.TestUnexpectedResult).action_id);
}
