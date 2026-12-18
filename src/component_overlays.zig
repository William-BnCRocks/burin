//! Internal interaction state. Hosts own hit testing, drawing and styles.
const std = @import("std");
const ui = @import("components.zig");
const popover = @import("popover.zig");
const toast = @import("toast.zig");

/// Resolve each frame with current measurements, viewport and safe area.
pub const place = popover.anchored;

pub const Dismiss = enum { escape, outside_press, close };

pub const Layer = struct {
    id: u32,
    opener: u32,
    escape: bool = true,
    outside_press: bool = true,
};

/// Caller supplies storage in paint order. Only the top layer handles input.
pub const Overlays = struct {
    storage: []Layer,
    len: usize = 0,

    pub fn top(self: *const Overlays) ?Layer {
        return if (self.len == 0) null else self.storage[self.len - 1];
    }

    pub fn open(self: *Overlays, state: *ui.State, layer: Layer, initial_focus: u32) !void {
        if (layer.id == 0) return error.InvalidId;
        for (self.storage[0..self.len]) |active| {
            if (active.id == layer.id) return error.AlreadyOpen;
        }
        if (self.len == self.storage.len) return error.StackFull;
        self.storage[self.len] = layer;
        self.len += 1;
        state.focus = initial_focus;
    }

    /// Supply current focusable IDs for the exposed scope in fallback order.
    /// A blocked or stale dismissal never propagates to a lower layer.
    pub fn dismiss(self: *Overlays, state: *ui.State, id: u32, reason: Dismiss, focusable: []const u32) bool {
        const layer = self.top() orelse return false;
        if (layer.id != id) return false;
        switch (reason) {
            .escape => if (!layer.escape) return false,
            .outside_press => if (!layer.outside_press) return false,
            .close => {},
        }
        self.len -= 1;
        state.focus = 0;
        for (focusable) |candidate| {
            if (candidate == 0) continue;
            if (candidate == layer.opener) {
                state.focus = candidate;
                break;
            }
            if (state.focus == 0) state.focus = candidate;
        }
        return true;
    }
};

const empty_item: toast.ToastItem = .{};
const message_capacity = empty_item.title.len + ": ".len + empty_item.detail.len;

/// One event per successful push, including identical messages. Consume once
/// in a live region. The node borrows this event, independent of stack moves.
pub const Announcement = struct {
    id: u32,
    urgent: bool,
    text: [message_capacity]u8 = undefined,
    len: usize,

    pub fn node(self: *const Announcement) ui.Node {
        const message = self.text[0..self.len];
        return if (self.urgent) .{ .alert = message } else .{ .status = message };
    }
};

pub const Notifications = struct {
    stack: toast.ToastStack = .{},
    remaining_ms: [toast.MAX_TOASTS]u32 = @splat(0),
    sequence: u32 = 0,

    /// Newest first. Callers position and style these items by slot.
    pub fn items(self: *const Notifications) []const toast.ToastItem {
        return self.stack.items[0..self.stack.active_count];
    }

    pub fn push(self: *Notifications, severity: toast.Severity, title: []const u8, detail: []const u8, ttl_ms: u32) !Announcement {
        if (ttl_ms == 0) return error.InvalidDuration;
        const slot = &self.stack.items[0];
        if (title.len > slot.title.len or detail.len > slot.detail.len) return error.MessageTooLong;
        if (title.len == 0) return error.InvalidText;
        for ([_][]const u8{ title, detail }) |part| {
            if (!std.unicode.utf8ValidateSlice(part) or std.mem.findScalar(u8, part, 0) != null) return error.InvalidText;
        }
        const id = std.math.add(u32, self.sequence, 1) catch return error.SequenceExhausted;
        const count = self.stack.active_count;
        try self.stack.push(id, severity, title, detail, seconds(ttl_ms));
        self.sequence = id;
        std.mem.copyBackwards(u32, self.remaining_ms[1..][0..count], self.remaining_ms[0..count]);
        self.remaining_ms[0] = ttl_ms;

        var event: Announcement = .{ .id = id, .urgent = severity == .alert, .len = slot.title_len };
        @memcpy(event.text[0..event.len], slot.titleSlice());
        if (slot.detail_len != 0) {
            @memcpy(event.text[event.len..][0..2], ": ");
            event.len += 2;
            @memcpy(event.text[event.len..][0..slot.detail_len], slot.detailSlice());
            event.len += slot.detail_len;
        }
        return event;
    }

    fn seconds(ms: u32) f32 {
        return @as(f32, @floatFromInt(ms)) / 1000;
    }

    /// Integer time decides expiry even across long pauses. Delegate removal
    /// and slot retargeting to ToastStack without accumulating float deltas.
    pub fn advance(self: *Notifications, elapsed_ms: u32) void {
        var write: usize = 0;
        for (self.stack.items[0..self.stack.active_count], 0..) |*item, i| {
            const left = self.remaining_ms[i] -| elapsed_ms;
            item.age_s = item.ttl_s - seconds(left);
            if (left != 0) {
                if (item.age_s == item.ttl_s) item.age_s = std.math.nextAfter(f32, item.ttl_s, 0);
                self.remaining_ms[write] = left;
                write += 1;
            }
        }
        self.stack.step(0);
    }

    pub fn dismiss(self: *Notifications, id: u32) bool {
        for (self.items(), 0..) |item, i| {
            if (item.id != id) continue;
            self.remaining_ms[i] = 0;
            self.advance(0);
            return true;
        }
        return false;
    }
};

const t = std.testing;

test "only the top layer dismisses and focus returns within the exposed scope" {
    var storage: [2]Layer = undefined;
    var layers: Overlays = .{ .storage = &storage };
    var state: ui.State = .{ .focus = 7 };
    try layers.open(&state, .{ .id = 1, .opener = state.focus }, 8);
    try layers.open(&state, .{ .id = 2, .opener = state.focus, .outside_press = false }, 9);
    try t.expectError(error.StackFull, layers.open(&state, .{ .id = 3, .opener = 9 }, 10));
    try t.expect(!layers.dismiss(&state, 1, .escape, &.{}));
    try t.expect(!layers.dismiss(&state, 2, .outside_press, &.{}));
    try t.expectEqual(9, state.focus);
    try t.expect(layers.dismiss(&state, 2, .escape, &.{ 6, 8 }));
    try t.expectEqual(8, state.focus);
    try t.expectEqual(1, layers.top().?.id);
    try t.expect(layers.dismiss(&state, 1, .outside_press, &.{ 0, 5, 4 }));
    try t.expectEqual(5, state.focus);
    try layers.open(&state, .{ .id = 1, .opener = 5, .escape = false }, 8);
    try t.expect(!layers.dismiss(&state, 1, .escape, &.{}));
    try t.expect(layers.dismiss(&state, 1, .close, &.{}));
    try t.expectEqual(0, state.focus);
    try t.expect(layers.top() == null);
}

test "resolve again after viewport and safe area change" {
    const anchor = [4]f32{ 80, 70, 10, 10 };
    var bounds: popover.AnchorBounds = .{ .viewport_w = 200, .viewport_h = 200, .margin = 0 };
    const first = place(anchor, 40, 20, bounds, .bottom_start, .flip_and_clamp, 3);
    try t.expectEqual([4]f32{ 80, 83, 40, 20 }, first.rect);
    bounds.viewport_h = 90;
    bounds.viewport_w = 110;
    bounds.safe_area[1] = 5;
    const next = place(anchor, 40, 20, bounds, .bottom_start, .flip_and_clamp, 3);
    try t.expectEqual([4]f32{ 65, 47, 40, 20 }, next.rect);
    try t.expect(next.flipped_y and next.clamped_x and next.fits_safe_bounds);
}

test "repeated notifications announce independently and expire at exact deadlines" {
    var notices: Notifications = .{};
    const a = try notices.push(.success, "Saved", "Draft", 100);
    notices.advance(1);
    const b = try notices.push(.success, "Saved", "Draft", 100);
    const c = try notices.push(.alert, "Offline", "", 50);
    try t.expect(a.id != b.id);
    try t.expectEqual(c.id, notices.items()[0].id);
    try t.expectEqualStrings("Offline", c.node().alert);
    try t.expect(notices.dismiss(c.id));
    try t.expect(!notices.dismiss(c.id));
    for (0..98) |_| notices.advance(1);
    try t.expectEqual(2, notices.items().len);
    notices.advance(1);
    try t.expectEqual(1, notices.items().len);
    try t.expectEqual(b.id, notices.items()[0].id);
    notices.advance(1);
    try t.expectEqual(0, notices.items().len);
    try t.expectEqualStrings("Saved: Draft", a.node().status);
    try t.expectEqualStrings(a.node().status, b.node().status);
}

test "failed pushes preserve the stack and large durations retain the last millisecond" {
    var notices: Notifications = .{};
    try t.expectError(error.InvalidDuration, notices.push(.info, "Note", "", 0));
    try t.expectError(error.MessageTooLong, notices.push(.info, "1234567890123456789012345678901234567", "", 1));
    const max = std.math.maxInt(u32);
    for (0..toast.MAX_TOASTS) |_| _ = try notices.push(.info, "Note", "", max);
    try t.expectError(error.ToastsFull, notices.push(.alert, "Full", "", 1));
    notices.advance(max - 1);
    try t.expectEqual(toast.MAX_TOASTS, notices.items().len);
    notices.advance(1);
    try t.expectEqual(0, notices.items().len);
}
