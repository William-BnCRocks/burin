//! Bounded, Zero-Allocation Mobile Runtime & Host Contract (iOS UIKit/Metal & Android JNI/GLES3).
//!
//! Provides the core `MobileState` engine backing `include/burin_mobile.h`:
//!   - 10-point multi-touch contact tracking (`TouchPoint`) with primary pointer synthesis
//!   - Pinch-zoom (`PinchGesture`) and two-finger pan (`PanGesture`) validation and state
//!   - Safe-area insets (Dynamic Island, notch, status/home bars, Android display cutouts)
//!     and soft-keyboard bottom inset with usable-viewport computation
//!   - UTF-8 IME composition (`preedit`) and commit buffers with strict UTF-8 validation
//!   - Lifecycle state tracking (foreground, background, low-memory, terminated) pausing ticks
//!     and clearing active touches when backgrounded
//!   - Deterministic 64-bit FNV-1a state hashing for mobile event replay parity

const std = @import("std");
const assert = std.debug.assert;
const text_measure = @import("text_measure.zig");

pub const TextMetrics = text_measure.TextMetrics;
pub const MeasureTextFn = text_measure.MeasureTextFn;
pub const TextMeasurer = text_measure.TextMeasurer;
pub const measureTextDefault = text_measure.measureTextDefault;

pub const max_touch_points: usize = 10;
pub const max_ime_bytes: usize = 512;
pub const max_dimension: u32 = 8192;
pub const min_scale_factor: f32 = 0.5;
pub const max_scale_factor: f32 = 4.0;

pub const TouchPhase = enum(u8) {
    began = 0,
    moved = 1,
    ended = 2,
    cancelled = 3,
};

pub const GesturePhase = enum(u8) {
    began = 0,
    changed = 1,
    ended = 2,
    cancelled = 3,
};

pub const ScreenOrientation = enum(u8) {
    portrait = 0,
    landscape_left = 1,
    landscape_right = 2,
    portrait_upside_down = 3,
};

pub const LifecycleState = enum(u8) {
    foreground = 0,
    background = 1,
    low_memory = 2,
    terminated = 3,
};

pub const TouchPoint = extern struct {
    touch_id: u32 = 0,
    surface_id: u32 = 0,
    phase: u8 = @backingInt(TouchPhase.began),
    is_primary: u8 = 0,
    _pad: u16 = 0,
    logical_x: f32 = 0.0,
    logical_y: f32 = 0.0,
    pressure: f32 = 1.0,
    radius_px: f32 = 12.0,
};

pub const PinchGesture = extern struct {
    surface_id: u32 = 1,
    phase: u8 = @backingInt(GesturePhase.began),
    _pad: [3]u8 = .{ 0, 0, 0 },
    focal_x: f32 = 0.0,
    focal_y: f32 = 0.0,
    scale: f32 = 1.0,
    velocity: f32 = 0.0,
};

pub const PanGesture = extern struct {
    surface_id: u32 = 1,
    phase: u8 = @backingInt(GesturePhase.began),
    finger_count: u8 = 1,
    _pad: u16 = 0,
    translation_x: f32 = 0.0,
    translation_y: f32 = 0.0,
    velocity_x: f32 = 0.0,
    velocity_y: f32 = 0.0,
};

pub const SafeAreaInsets = extern struct {
    top: f32 = 0.0,
    right: f32 = 0.0,
    bottom: f32 = 0.0,
    left: f32 = 0.0,

    pub fn isValid(self: SafeAreaInsets) bool {
        return isFiniteNonNeg(self.top) and
            isFiniteNonNeg(self.right) and
            isFiniteNonNeg(self.bottom) and
            isFiniteNonNeg(self.left);
    }
};

pub const UsableViewport = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
};

comptime {
    assert(@sizeOf(TouchPoint) == 28);
    assert(@sizeOf(PinchGesture) == 24);
    assert(@sizeOf(PanGesture) == 24);
    assert(@sizeOf(SafeAreaInsets) == 16);
}

fn isFinite(v: f32) bool {
    return !std.math.isNan(v) and !std.math.isInf(v);
}

fn isFiniteNonNeg(v: f32) bool {
    return isFinite(v) and v >= 0.0;
}

fn fnvMixBytes(hash: *u64, bytes: []const u8) void {
    for (bytes) |b| {
        hash.* ^= @as(u64, b);
        hash.* *%= 1099511628211;
    }
}

fn fnvMixU32(hash: *u64, val: u32) void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, val, .little);
    fnvMixBytes(hash, &buf);
}

fn fnvMixU64(hash: *u64, val: u64) void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, val, .little);
    fnvMixBytes(hash, &buf);
}

fn fnvMixF32(hash: *u64, val: f32) void {
    // Normalize -0.0 to +0.0 for deterministic cross-platform hashing.
    const normalized: f32 = if (val == 0.0) 0.0 else val;
    fnvMixU32(hash, @bitCast(normalized));
}

pub const MobileState = struct {
    surface_id: u32 = 1,
    width: u32 = 390,
    height: u32 = 844,
    scale_factor: f32 = 3.0,
    orientation: u8 = @backingInt(ScreenOrientation.portrait),
    lifecycle_state: u8 = @backingInt(LifecycleState.foreground),
    keyboard_visible: bool = false,
    active_touch_count: u8 = 0,
    keyboard_inset_bottom: f32 = 0.0,
    safe_area: SafeAreaInsets = .{},
    touches: [max_touch_points]TouchPoint = @splat(TouchPoint{}),
    last_pinch: PinchGesture = .{},
    pinch_active: bool = false,
    last_pan: PanGesture = .{},
    pan_active: bool = false,

    ime_preedit: [max_ime_bytes]u8 = @splat(0),
    ime_preedit_len: u32 = 0,
    ime_preedit_cursor: u32 = 0,

    ime_committed: [max_ime_bytes]u8 = @splat(0),
    ime_committed_len: u32 = 0,

    event_count: u64 = 0,

    /// Optional native text measurer (CoreText / StaticLayout); excluded from `stateHash64`
    /// so function-pointer ASLR never perturbs deterministic replay hashes.
    text_measurer: TextMeasurer = .{},

    pub fn init(width: u32, height: u32, scale_factor: f32) ?MobileState {
        if (width == 0 or height == 0 or width > max_dimension or height > max_dimension) {
            return null;
        }
        if (!isFinite(scale_factor) or scale_factor < min_scale_factor or scale_factor > max_scale_factor) {
            return null;
        }
        return .{
            .width = width,
            .height = height,
            .scale_factor = scale_factor,
        };
    }

    pub fn resize(
        self: *MobileState,
        width: u32,
        height: u32,
        scale_factor: f32,
        orientation: u8,
    ) bool {
        if (width == 0 or height == 0 or width > max_dimension or height > max_dimension) {
            return false;
        }
        if (!isFinite(scale_factor) or scale_factor < min_scale_factor or scale_factor > max_scale_factor) {
            return false;
        }
        if (orientation > @backingInt(ScreenOrientation.portrait_upside_down)) {
            return false;
        }
        self.width = width;
        self.height = height;
        self.scale_factor = scale_factor;
        self.orientation = orientation;
        self.event_count += 1;
        return true;
    }

    pub fn setSafeAreaInsets(
        self: *MobileState,
        insets: SafeAreaInsets,
        orientation: u8,
        scale_factor: f32,
    ) bool {
        if (!insets.isValid()) return false;
        if (orientation > @backingInt(ScreenOrientation.portrait_upside_down)) return false;
        if (!isFinite(scale_factor) or scale_factor < min_scale_factor or scale_factor > max_scale_factor) {
            return false;
        }
        self.safe_area = insets;
        self.orientation = orientation;
        self.scale_factor = scale_factor;
        self.event_count += 1;
        return true;
    }

    pub fn setKeyboardInset(self: *MobileState, bottom_pt: f32, visible: bool) bool {
        if (!isFinite(bottom_pt) or bottom_pt < 0.0) {
            return false;
        }
        self.keyboard_inset_bottom = bottom_pt;
        self.keyboard_visible = visible;
        self.event_count += 1;
        return true;
    }

    pub fn injectTouch(self: *MobileState, touch: TouchPoint) bool {
        if (touch.phase > @backingInt(TouchPhase.cancelled)) return false;
        if (!isFinite(touch.logical_x) or !isFinite(touch.logical_y) or
            !isFinite(touch.pressure) or !isFinite(touch.radius_px))
        {
            return false;
        }
        if (touch.pressure < 0.0 or touch.pressure > 1.0 or touch.radius_px < 0.0) {
            return false;
        }

        const target_surface: u32 = if (touch.surface_id == 0) self.surface_id else touch.surface_id;
        var slot_idx: ?usize = null;
        for (self.touches, 0..) |slot, i| {
            if (slot.surface_id == target_surface and slot.touch_id == touch.touch_id) {
                slot_idx = i;
                break;
            }
        }
        if (slot_idx == null and (touch.phase == @backingInt(TouchPhase.began) or
            touch.phase == @backingInt(TouchPhase.moved)))
        {
            for (self.touches, 0..) |slot, i| {
                if (slot.surface_id == 0) {
                    slot_idx = i;
                    break;
                }
            }
        }

        if (slot_idx) |idx| {
            if (touch.phase == @backingInt(TouchPhase.ended) or
                touch.phase == @backingInt(TouchPhase.cancelled))
            {
                self.touches[idx] = .{};
            } else {
                var stored = touch;
                stored.surface_id = target_surface;
                stored._pad = 0;
                self.touches[idx] = stored;
            }
        } else if (touch.phase == @backingInt(TouchPhase.began) or
            touch.phase == @backingInt(TouchPhase.moved))
        {
            return false;
        }

        var active: u8 = 0;
        for (self.touches) |slot| {
            if (slot.surface_id != 0) active += 1;
        }
        self.active_touch_count = active;
        self.event_count += 1;
        return true;
    }

    pub fn injectPinch(self: *MobileState, pinch: PinchGesture) bool {
        if (pinch.phase > @backingInt(GesturePhase.cancelled)) return false;
        if (!isFinite(pinch.focal_x) or !isFinite(pinch.focal_y) or
            !isFinite(pinch.scale) or !isFinite(pinch.velocity))
        {
            return false;
        }
        if (pinch.scale <= 0.0) return false;

        var stored = pinch;
        if (stored.surface_id == 0) stored.surface_id = self.surface_id;
        stored._pad = .{ 0, 0, 0 };
        self.last_pinch = stored;
        self.pinch_active = (pinch.phase == @backingInt(GesturePhase.began) or
            pinch.phase == @backingInt(GesturePhase.changed));
        self.event_count += 1;
        return true;
    }

    pub fn injectPan(self: *MobileState, pan: PanGesture) bool {
        if (pan.phase > @backingInt(GesturePhase.cancelled)) return false;
        if (!isFinite(pan.translation_x) or !isFinite(pan.translation_y) or
            !isFinite(pan.velocity_x) or !isFinite(pan.velocity_y))
        {
            return false;
        }

        var stored = pan;
        if (stored.surface_id == 0) stored.surface_id = self.surface_id;
        stored._pad = 0;
        self.last_pan = stored;
        self.pan_active = (pan.phase == @backingInt(GesturePhase.began) or
            pan.phase == @backingInt(GesturePhase.changed));
        self.event_count += 1;
        return true;
    }

    pub fn setImePreedit(self: *MobileState, utf8: []const u8, cursor_byte_offset: u32) bool {
        if (utf8.len > max_ime_bytes) return false;
        if (cursor_byte_offset > utf8.len) return false;
        if (!std.unicode.utf8ValidateSlice(utf8)) return false;
        if (cursor_byte_offset < utf8.len and (utf8[cursor_byte_offset] & 0xC0) == 0x80) return false;

        @memset(&self.ime_preedit, 0);
        if (utf8.len > 0) {
            @memcpy(self.ime_preedit[0..utf8.len], utf8);
        }
        self.ime_preedit_len = @intCast(utf8.len);
        self.ime_preedit_cursor = cursor_byte_offset;
        self.event_count += 1;
        return true;
    }

    pub fn commitIme(self: *MobileState, utf8: []const u8) bool {
        if (utf8.len == 0 or utf8.len > max_ime_bytes) return false;
        if (!std.unicode.utf8ValidateSlice(utf8)) return false;
        const cur: usize = self.ime_committed_len;
        if (cur + utf8.len > max_ime_bytes) return false;

        @memcpy(self.ime_committed[cur .. cur + utf8.len], utf8);
        self.ime_committed_len = @intCast(cur + utf8.len);
        @memset(&self.ime_preedit, 0);
        self.ime_preedit_len = 0;
        self.ime_preedit_cursor = 0;
        self.event_count += 1;
        return true;
    }

    /// Consumes up to `out_buf.len` bytes (or all bytes if `out_buf == null`) from the committed
    /// IME buffer, shifting any remaining unread bytes to the front so new commits can proceed.
    pub fn consumeCommittedIme(self: *MobileState, out_buf: ?[]u8) u32 {
        const cur: usize = self.ime_committed_len;
        if (cur == 0) return 0;
        if (out_buf) |dst| {
            if (dst.len == 0) return 0;
            var n = @min(cur, dst.len);
            if (n < cur) {
                while (n > 0 and (self.ime_committed[n] & 0xC0) == 0x80) {
                    n -= 1;
                }
                if (n == 0) return 0;
            }
            @memcpy(dst[0..n], self.ime_committed[0..n]);
            const rem = cur - n;
            if (rem > 0) {
                std.mem.copyForwards(u8, self.ime_committed[0..rem], self.ime_committed[n..cur]);
            }
            @memset(self.ime_committed[rem..], 0);
            self.ime_committed_len = @intCast(rem);
            self.event_count += 1;
            return @intCast(n);
        }
        @memset(&self.ime_committed, 0);
        self.ime_committed_len = 0;
        self.event_count += 1;
        return @intCast(cur);
    }

    /// Deletes up to `before_count` trailing Unicode code points (`is_code_points == true`) or
    /// UTF-16 code units (`is_code_points == false`) from `ime_committed` without clearing `ime_preedit`.
    pub fn deleteCommittedTrailing(self: *MobileState, before_count: u32, is_code_points: bool) u32 {
        if (before_count == 0 or self.ime_committed_len == 0) return 0;
        const old_len: usize = self.ime_committed_len;
        var end: usize = old_len;
        var rem: u32 = before_count;
        while (end > 0 and rem > 0) {
            var cp_start = end - 1;
            while (cp_start > 0 and (self.ime_committed[cp_start] & 0xC0) == 0x80) {
                cp_start -= 1;
            }
            const cp_slice = self.ime_committed[cp_start..end];
            const cp = std.unicode.utf8Decode(cp_slice) catch 0xFFFD;
            const units: u32 = if (!is_code_points and cp > 0xFFFF) 2 else 1;
            if (units > rem) break;
            rem -= units;
            end = cp_start;
        }
        const deleted: u32 = @intCast(old_len - end);
        if (deleted > 0) {
            @memset(self.ime_committed[end..old_len], 0);
            self.ime_committed_len = @intCast(end);
            self.event_count += 1;
        }
        return deleted;
    }

    pub fn imePreeditSlice(self: *const MobileState) []const u8 {
        return self.ime_preedit[0..self.ime_preedit_len];
    }

    pub fn imeCommittedSlice(self: *const MobileState) []const u8 {
        return self.ime_committed[0..self.ime_committed_len];
    }

    pub fn setLifecycle(self: *MobileState, state: u8) bool {
        if (state > @backingInt(LifecycleState.terminated)) return false;
        if (state == @backingInt(LifecycleState.low_memory)) {
            if (self.lifecycle_state != @backingInt(LifecycleState.background) and
                self.lifecycle_state != @backingInt(LifecycleState.terminated))
            {
                self.lifecycle_state = state;
            }
        } else {
            self.lifecycle_state = state;
        }
        if (state == @backingInt(LifecycleState.background) or
            state == @backingInt(LifecycleState.low_memory) or
            state == @backingInt(LifecycleState.terminated))
        {
            self.touches = @splat(TouchPoint{});
            self.active_touch_count = 0;
            self.pinch_active = false;
            self.pan_active = false;
        }
        self.event_count += 1;
        return true;
    }

    pub fn shouldTick(self: *const MobileState) bool {
        return self.lifecycle_state != @backingInt(LifecycleState.background) and
            self.lifecycle_state != @backingInt(LifecycleState.terminated);
    }

    pub fn usableViewport(self: *const MobileState) UsableViewport {
        const top = self.safe_area.top;
        const right = self.safe_area.right;
        var bottom = self.safe_area.bottom;
        if (self.keyboard_visible and self.keyboard_inset_bottom > bottom) {
            bottom = self.keyboard_inset_bottom;
        }
        const left = self.safe_area.left;
        const w = @as(f32, @floatFromInt(self.width)) - left - right;
        const h = @as(f32, @floatFromInt(self.height)) - top - bottom;
        return .{
            .x = left,
            .y = top,
            .w = if (w > 0.0) w else 0.0,
            .h = if (h > 0.0) h else 0.0,
        };
    }

    /// Registers or clears an optional zero-allocation native text measurement callback.
    /// Passing `null` restores Burin's deterministic default text metrics.
    pub fn setTextMeasurer(self: *MobileState, callback: ?MeasureTextFn, user_data: ?*anyopaque) void {
        self.text_measurer = .{
            .callback = callback,
            .user_data = if (callback != null) user_data else null,
        };
    }

    /// Measures UTF-8 text in logical points using the registered native callback, or deterministic
    /// fallback metrics when unset or when the native callback reports an error.
    pub fn measureText(
        self: *const MobileState,
        text: []const u8,
        max_width_pt: f32,
        font_size_pt: f32,
        weight: u8,
    ) TextMetrics {
        return self.text_measurer.measure(text, max_width_pt, font_size_pt, weight);
    }

    pub fn stateHash64(self: *const MobileState) u64 {
        var h: u64 = 14695981039346656037;
        fnvMixU32(&h, self.surface_id);
        fnvMixU32(&h, self.width);
        fnvMixU32(&h, self.height);
        fnvMixF32(&h, self.scale_factor);
        fnvMixBytes(&h, &.{
            self.orientation,
            self.lifecycle_state,
            @intFromBool(self.keyboard_visible),
            self.active_touch_count,
            @intFromBool(self.pinch_active),
            @intFromBool(self.pan_active),
        });
        fnvMixF32(&h, self.keyboard_inset_bottom);
        fnvMixF32(&h, self.safe_area.top);
        fnvMixF32(&h, self.safe_area.right);
        fnvMixF32(&h, self.safe_area.bottom);
        fnvMixF32(&h, self.safe_area.left);

        for (self.touches) |pt| {
            fnvMixU32(&h, pt.touch_id);
            fnvMixU32(&h, pt.surface_id);
            fnvMixBytes(&h, &.{ pt.phase, pt.is_primary });
            fnvMixF32(&h, pt.logical_x);
            fnvMixF32(&h, pt.logical_y);
            fnvMixF32(&h, pt.pressure);
            fnvMixF32(&h, pt.radius_px);
        }

        fnvMixU32(&h, self.last_pinch.surface_id);
        fnvMixBytes(&h, &.{self.last_pinch.phase});
        fnvMixF32(&h, self.last_pinch.focal_x);
        fnvMixF32(&h, self.last_pinch.focal_y);
        fnvMixF32(&h, self.last_pinch.scale);
        fnvMixF32(&h, self.last_pinch.velocity);

        fnvMixU32(&h, self.last_pan.surface_id);
        fnvMixBytes(&h, &.{ self.last_pan.phase, self.last_pan.finger_count });
        fnvMixF32(&h, self.last_pan.translation_x);
        fnvMixF32(&h, self.last_pan.translation_y);
        fnvMixF32(&h, self.last_pan.velocity_x);
        fnvMixF32(&h, self.last_pan.velocity_y);

        fnvMixU32(&h, self.ime_preedit_len);
        fnvMixU32(&h, self.ime_preedit_cursor);
        fnvMixBytes(&h, self.imePreeditSlice());
        fnvMixU32(&h, self.ime_committed_len);
        fnvMixBytes(&h, self.imeCommittedSlice());
        fnvMixU64(&h, self.event_count);
        return h;
    }
};

test "mobile ABI struct layouts match include/burin_mobile.h" {
    try std.testing.expectEqual(@as(usize, 28), @sizeOf(TouchPoint));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(PinchGesture));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(PanGesture));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(SafeAreaInsets));
}

test "mobile state enforces 10-point touch capacity, gesture validation, and lifecycle clearing" {
    var st = MobileState.init(393, 852, 3.0) orelse return error.TestUnexpectedResult;

    // Fill all 10 touch slots.
    var i: u32 = 0;
    while (i < max_touch_points) : (i += 1) {
        try std.testing.expect(st.injectTouch(.{
            .touch_id = i + 1,
            .surface_id = 1,
            .phase = @backingInt(TouchPhase.began),
            .is_primary = if (i == 0) 1 else 0,
            .logical_x = 40.0 + @as(f32, @floatFromInt(i)) * 10.0,
            .logical_y = 120.0,
            .pressure = 0.75,
            .radius_px = 14.0,
        }));
    }
    try std.testing.expectEqual(@as(u8, 10), st.active_touch_count);

    // 11th simultaneous finger is rejected cleanly without overflow.
    try std.testing.expect(!st.injectTouch(.{
        .touch_id = 99,
        .surface_id = 1,
        .phase = @backingInt(TouchPhase.began),
        .logical_x = 10.0,
        .logical_y = 10.0,
        .pressure = 0.5,
        .radius_px = 10.0,
    }));

    // Invalid floats and non-positive pinch scale are rejected.
    try std.testing.expect(!st.injectPinch(.{
        .surface_id = 1,
        .phase = @backingInt(GesturePhase.changed),
        .focal_x = 100.0,
        .focal_y = 200.0,
        .scale = 0.0,
        .velocity = 0.0,
    }));
    try std.testing.expect(!st.injectPinch(.{
        .surface_id = 1,
        .phase = @backingInt(GesturePhase.changed),
        .focal_x = std.math.nan(f32),
        .focal_y = 200.0,
        .scale = 1.5,
        .velocity = 0.1,
    }));
    try std.testing.expect(!st.injectPan(.{
        .surface_id = 1,
        .phase = @backingInt(GesturePhase.changed),
        .finger_count = 2,
        .translation_x = std.math.inf(f32),
        .translation_y = 0.0,
        .velocity_x = 0.0,
        .velocity_y = 0.0,
    }));

    // Backgrounding clears active touches and pauses ticks.
    try std.testing.expect(st.shouldTick());
    try std.testing.expect(st.setLifecycle(@backingInt(LifecycleState.background)));
    try std.testing.expectEqual(@as(u8, 0), st.active_touch_count);
    try std.testing.expect(!st.shouldTick());
}

test "mobile state safe-area + keyboard viewport math and UTF-8 IME validation" {
    var st = MobileState.init(393, 852, 3.0) orelse return error.TestUnexpectedResult;

    try std.testing.expect(st.setSafeAreaInsets(
        .{ .top = 59.0, .right = 0.0, .bottom = 34.0, .left = 0.0 },
        @backingInt(ScreenOrientation.portrait),
        3.0,
    ));
    const vp_portrait = st.usableViewport();
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), vp_portrait.x, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 59.0), vp_portrait.y, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 393.0), vp_portrait.w, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 759.0), vp_portrait.h, 0.001);

    // Open soft keyboard (336pt > 34pt home indicator).
    try std.testing.expect(st.setKeyboardInset(336.0, true));
    const vp_kbd = st.usableViewport();
    try std.testing.expectApproxEqAbs(@as(f32, 457.0), vp_kbd.h, 0.001);

    // Valid UTF-8 IME preedit + commit; reject invalid UTF-8.
    const invalid_utf8 = [_]u8{ 0xFF, 0xFE };
    try std.testing.expect(!st.setImePreedit(&invalid_utf8, 0));
    try std.testing.expect(st.setImePreedit("にほん", 9));
    try std.testing.expectEqualStrings("にほん", st.imePreeditSlice());
    try std.testing.expect(st.commitIme("日本"));
    try std.testing.expectEqual(@as(u32, 0), st.ime_preedit_len);
    try std.testing.expectEqualStrings("日本", st.imeCommittedSlice());
}

test "mobile state deterministic event replay produces bit-exact hash parity" {
    const replay = struct {
        fn run() !u64 {
            var st = MobileState.init(393, 852, 3.0) orelse return error.TestUnexpectedResult;
            if (!st.setSafeAreaInsets(.{ .top = 59, .right = 0, .bottom = 34, .left = 0 }, 0, 3.0)) return error.TestUnexpectedResult;
            if (!st.injectTouch(.{ .touch_id = 1, .surface_id = 1, .phase = 0, .is_primary = 1, .logical_x = 120.5, .logical_y = 420.25, .pressure = 0.8, .radius_px = 16.0 })) return error.TestUnexpectedResult;
            if (!st.injectPinch(.{ .surface_id = 1, .phase = 1, .focal_x = 196.5, .focal_y = 426.0, .scale = 1.45, .velocity = 0.35 })) return error.TestUnexpectedResult;
            if (!st.injectPan(.{ .surface_id = 1, .phase = 1, .finger_count = 2, .translation_x = -12.0, .translation_y = 24.5, .velocity_x = -80.0, .velocity_y = 110.0 })) return error.TestUnexpectedResult;
            if (!st.setKeyboardInset(312.0, true)) return error.TestUnexpectedResult;
            if (!st.setImePreedit("bur", 3)) return error.TestUnexpectedResult;
            if (!st.commitIme("burin")) return error.TestUnexpectedResult;
            if (!st.setLifecycle(@backingInt(LifecycleState.low_memory))) return error.TestUnexpectedResult;
            return st.stateHash64();
        }
    };

    const h1 = try replay.run();
    const h2 = try replay.run();
    try std.testing.expect(h1 != 0);
    try std.testing.expectEqual(h1, h2);
}

test "mobile state consumes committed IME capacity and deletes trailing committed text without clearing preedit" {
    var st = MobileState.init(393, 852, 3.0) orelse return error.TestUnexpectedResult;
    const chunk: [512]u8 = @splat('a');
    try std.testing.expect(st.commitIme(&chunk));
    try std.testing.expect(!st.commitIme("b"));

    const drained = st.consumeCommittedIme(null);
    try std.testing.expectEqual(@as(u32, 512), drained);
    try std.testing.expectEqual(@as(u32, 0), st.ime_committed_len);
    try std.testing.expect(st.commitIme("ab"));

    try std.testing.expect(st.setImePreedit("cat", 3));
    try std.testing.expectEqual(@as(u32, 1), st.deleteCommittedTrailing(1, true));
    try std.testing.expectEqualStrings("a", st.imeCommittedSlice());
    try std.testing.expectEqualStrings("cat", st.imePreeditSlice());

    // UTF-16 budget check: 1 UTF-16 unit cannot remove a 2-unit surrogate pair emoji, while 2 units can.
    _ = st.consumeCommittedIme(null);
    try std.testing.expect(st.commitIme("a😀"));
    try std.testing.expectEqual(@as(u32, 0), st.deleteCommittedTrailing(1, false));
    try std.testing.expectEqualStrings("a😀", st.imeCommittedSlice());
    try std.testing.expectEqual(@as(u32, 4), st.deleteCommittedTrailing(2, false));
    try std.testing.expectEqualStrings("a", st.imeCommittedSlice());
}

test "mobile state enforces UTF-8 preedit cursor boundary, safe partial consume, and low_memory lifecycle preservation" {
    var st = MobileState.init(393, 852, 3.0) orelse return error.TestUnexpectedResult;

    // Finding 9: Reject mid-codepoint cursor offset inside multi-byte UTF-8.
    try std.testing.expect(!st.setImePreedit("にほん", 1));
    try std.testing.expect(!st.setImePreedit("にほん", 2));
    try std.testing.expect(st.setImePreedit("にほん", 3));
    try std.testing.expectEqual(@as(u32, 3), st.ime_preedit_cursor);
    try std.testing.expect(st.setImePreedit("にほん", 9));

    // Finding 10: Partial consume backs up to UTF-8 code-point boundary.
    try std.testing.expect(st.commitIme("日本"));
    var tiny: [2]u8 = undefined;
    try std.testing.expectEqual(@as(u32, 0), st.consumeCommittedIme(&tiny));
    try std.testing.expectEqualStrings("日本", st.imeCommittedSlice());

    var partial: [4]u8 = undefined;
    const n1 = st.consumeCommittedIme(&partial);
    try std.testing.expectEqual(@as(u32, 3), n1);
    try std.testing.expectEqualStrings("日", partial[0..n1]);
    try std.testing.expectEqualStrings("本", st.imeCommittedSlice());
    const n2 = st.consumeCommittedIme(&partial);
    try std.testing.expectEqual(@as(u32, 3), n2);
    try std.testing.expectEqualStrings("本", partial[0..n2]);
    try std.testing.expectEqual(@as(u32, 0), st.ime_committed_len);

    // Distinct surfaces with the same touch_id do not overwrite each other.
    try std.testing.expect(st.injectTouch(.{ .touch_id = 7, .surface_id = 1, .phase = 0, .logical_x = 10, .logical_y = 20 }));
    try std.testing.expect(st.injectTouch(.{ .touch_id = 7, .surface_id = 2, .phase = 0, .logical_x = 30, .logical_y = 40 }));
    try std.testing.expectEqual(@as(u8, 2), st.active_touch_count);
    try std.testing.expect(st.injectTouch(.{ .touch_id = 7, .surface_id = 1, .phase = 2, .logical_x = 10, .logical_y = 20 }));
    try std.testing.expectEqual(@as(u8, 1), st.active_touch_count);

    // Finding 11: low_memory preserves background and terminated states so shouldTick stays false.
    try std.testing.expect(st.setLifecycle(@backingInt(LifecycleState.background)));
    try std.testing.expect(!st.shouldTick());
    try std.testing.expect(st.setLifecycle(@backingInt(LifecycleState.low_memory)));
    try std.testing.expectEqual(@backingInt(LifecycleState.background), st.lifecycle_state);
    try std.testing.expect(!st.shouldTick());

    try std.testing.expect(st.setLifecycle(@backingInt(LifecycleState.terminated)));
    try std.testing.expect(st.setLifecycle(@backingInt(LifecycleState.low_memory)));
    try std.testing.expectEqual(@backingInt(LifecycleState.terminated), st.lifecycle_state);
    try std.testing.expect(!st.shouldTick());
}

pub export fn burin_mobile_set_text_measurer(
    handle: ?*anyopaque,
    callback: ?MeasureTextFn,
    user_data: ?*anyopaque,
) i32 {
    const h = handle orelse return -1;
    const m: *MobileState = @ptrCast(@alignCast(h));
    m.setTextMeasurer(callback, user_data);
    return 0;
}

pub export fn burin_mobile_measure_text(
    handle: ?*const anyopaque,
    text_ptr: ?[*]const u8,
    text_len: u32,
    max_width_pt: f32,
    font_size_pt: f32,
    weight: u8,
    out_width_pt: ?*f32,
    out_height_pt: ?*f32,
) i32 {
    const h = handle orelse return -1;
    if (text_len > 0 and text_ptr == null) return -1;
    if (!std.math.isFinite(font_size_pt) or font_size_pt <= 0.0) return -2;
    if (!std.math.isFinite(max_width_pt) or max_width_pt < 0.0) return -2;
    if (weight > 3) return -2;
    const m: *const MobileState = @ptrCast(@alignCast(h));
    const slice: []const u8 = if (text_len > 0) text_ptr.?[0..text_len] else "";
    const metrics = m.measureText(slice, max_width_pt, font_size_pt, weight);
    if (out_width_pt) |pw| pw.* = metrics.width_pt;
    if (out_height_pt) |ph| ph.* = metrics.height_pt;
    return 0;
}

comptime {
    _ = &burin_mobile_set_text_measurer;
    _ = &burin_mobile_measure_text;
}

test "mobile state supports optional native MeasureTextFn and C-ABI exports without perturbing stateHash64" {
    var st = MobileState.init(393, 852, 3.0) orelse return error.TestUnexpectedResult;
    const hash_before = st.stateHash64();

    const sample = "Multi-line wrapped card body for Tier 1 native mobile layout parity";
    const def_metrics = st.measureText(sample, 160.0, 15.0, 0);
    try std.testing.expect(def_metrics.width_pt > 0.0 and def_metrics.width_pt <= 160.0);
    try std.testing.expect(def_metrics.height_pt > 30.0);

    var ctx_calls: u32 = 0;
    const customCb = struct {
        fn measure(
            user_data: ?*anyopaque,
            text_ptr: [*]const u8,
            text_len: u32,
            max_width_pt: f32,
            font_size_pt: f32,
            weight: u8,
            out_w: *f32,
            out_h: *f32,
        ) callconv(.c) i32 {
            _ = text_ptr;
            _ = weight;
            const calls: *u32 = @ptrCast(@alignCast(user_data.?));
            calls.* += 1;
            out_w.* = if (max_width_pt > 0.0) max_width_pt - 4.0 else @as(f32, @floatFromInt(text_len)) * font_size_pt * 0.7;
            out_h.* = 92.0;
            return 0;
        }
    }.measure;

    try std.testing.expectEqual(@as(i32, -1), burin_mobile_set_text_measurer(null, customCb, &ctx_calls));
    try std.testing.expectEqual(@as(i32, 0), burin_mobile_set_text_measurer(@ptrCast(&st), customCb, &ctx_calls));
    try std.testing.expectEqual(hash_before, st.stateHash64());

    var cw: f32 = 0.0;
    var ch: f32 = 0.0;
    try std.testing.expectEqual(@as(i32, -1), burin_mobile_measure_text(null, sample.ptr, sample.len, 160.0, 15.0, 0, &cw, &ch));
    try std.testing.expectEqual(@as(i32, -2), burin_mobile_measure_text(@ptrCast(&st), sample.ptr, sample.len, 160.0, 0.0, 0, &cw, &ch));
    try std.testing.expectEqual(@as(i32, -2), burin_mobile_measure_text(@ptrCast(&st), sample.ptr, sample.len, 160.0, 15.0, 4, &cw, &ch));
    try std.testing.expectEqual(@as(i32, 0), burin_mobile_measure_text(@ptrCast(&st), sample.ptr, sample.len, 160.0, 15.0, 2, &cw, &ch));
    try std.testing.expectEqual(@as(u32, 1), ctx_calls);
    try std.testing.expectApproxEqAbs(@as(f32, 156.0), cw, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 92.0), ch, 0.01);

    try std.testing.expectEqual(@as(i32, 0), burin_mobile_set_text_measurer(@ptrCast(&st), null, null));
    const restored = st.measureText(sample, 160.0, 15.0, 0);
    try std.testing.expectEqual(@as(u32, 1), ctx_calls);
    try std.testing.expectApproxEqAbs(def_metrics.height_pt, restored.height_pt, 0.01);
}
