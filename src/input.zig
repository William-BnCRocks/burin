const std = @import("std");
const assert = std.debug.assert;
const layout = @import("layout.zig");

/// Explicit modal-aware keyboard focus state machine (zero recursion).
pub const FocusMachine = struct {
    focused_node: ?u32 = null,
    focus_visible: bool = false,
    modal_scope_root: ?u32 = null,

    pub fn reset(self: *FocusMachine) void {
        self.focused_node = null;
        self.focus_visible = false;
        self.modal_scope_root = null;
    }

    pub fn focus(self: *FocusMachine, node_id: u32, visible: bool) void {
        assert(node_id != 0);
        self.focused_node = node_id;
        self.focus_visible = visible;
    }

    pub fn blur(self: *FocusMachine) void {
        self.focused_node = null;
        self.focus_visible = false;
    }

    /// Moves focus to the next (forward=true) or previous (forward=false) focusable
    /// node in paint order, respecting any active modal scope.
    pub fn cycle(self: *FocusMachine, arena: *const layout.LayoutArena, forward: bool) ?u32 {
        const order = arena.order_buf[0..arena.order_len];
        var focusables: [layout.MAX_NODES]u32 = undefined;
        var count: u32 = 0;

        for (order) |idx| {
            const node = &arena.nodes[idx];
            if (!node.alive or !node.style.focusable) continue;
            if (self.modal_scope_root) |scope_id| {
                if (!isWithinScope(arena, idx, scope_id)) continue;
            }
            focusables[count] = node.id;
            count += 1;
        }

        if (count == 0) {
            self.focused_node = null;
            return null;
        }

        var next_idx: u32 = if (forward) 0 else count - 1;
        if (self.focused_node) |cur_id| {
            var i: u32 = 0;
            while (i < count) : (i += 1) {
                if (focusables[i] == cur_id) {
                    next_idx = if (forward)
                        (i + 1) % count
                    else if (i == 0)
                        count - 1
                    else
                        i - 1;
                    break;
                }
            }
        }

        self.focused_node = focusables[next_idx];
        self.focus_visible = true;
        return self.focused_node;
    }
};

fn isWithinScope(arena: *const layout.LayoutArena, start_idx: u32, scope_id: u32) bool {
    var cur = start_idx;
    var guard: u32 = 0;
    while (cur != layout.INVALID_INDEX and guard < layout.MAX_NODES) : (guard += 1) {
        if (arena.nodes[cur].id == scope_id) return true;
        cur = arena.nodes[cur].parent_idx;
    }
    return false;
}

/// Fenced hover-delay state machine (ignores stale timer wakes via attempt_seq).
pub const HoverDelayMachine = struct {
    pub const State = enum(u8) { idle, pending, active };

    state: State = .idle,
    target_node: ?u32 = null,
    attempt_seq: u32 = 0,
    deadline_ns: u64 = 0,

    pub fn onPointerEnter(self: *HoverDelayMachine, node_id: u32, now_ns: u64, delay_ns: u64) u32 {
        self.attempt_seq +%= 1;
        self.state = .pending;
        self.target_node = node_id;
        self.deadline_ns = now_ns + delay_ns;
        return self.attempt_seq;
    }

    pub fn onPointerLeave(self: *HoverDelayMachine) void {
        self.attempt_seq +%= 1;
        self.state = .idle;
        self.target_node = null;
        self.deadline_ns = 0;
    }

    /// Fires a scheduled timer wake. Stale attempt sequences are ignored.
    pub fn onTimer(self: *HoverDelayMachine, attempt_seq: u32, now_ns: u64) bool {
        if (self.state != .pending) return false;
        if (attempt_seq != self.attempt_seq) return false;
        if (now_ns < self.deadline_ns) return false;
        self.state = .active;
        return true;
    }
};

pub const MAX_TEXT_BYTES: u32 = 4096;
pub const MAX_UNDO_DEPTH: u32 = 16;

const UndoSnapshot = struct {
    buf: [MAX_TEXT_BYTES]u8 = @splat(0),
    len: u32 = 0,
    caret: u32 = 0,
};

/// Static-capacity UTF-8 text editor with selection and bounded undo/redo history.
/// Zero heap allocations.
pub const TextEdit = struct {
    buf: [MAX_TEXT_BYTES]u8 = @splat(0),
    len: u32 = 0,
    caret: u32 = 0,
    anchor: u32 = 0,

    undo_stack: [MAX_UNDO_DEPTH]UndoSnapshot = @splat(.{}),
    undo_len: u32 = 0,
    undo_cursor: u32 = 0,

    pub fn init(self: *TextEdit) void {
        self.len = 0;
        self.caret = 0;
        self.anchor = 0;
        self.undo_len = 0;
        self.undo_cursor = 0;
        self.pushSnapshot();
    }

    pub fn slice(self: *const TextEdit) []const u8 {
        assert(self.len <= MAX_TEXT_BYTES);
        return self.buf[0..self.len];
    }

    pub fn hasSelection(self: *const TextEdit) bool {
        return self.caret != self.anchor;
    }

    fn pushSnapshot(self: *TextEdit) void {
        if (self.undo_cursor < MAX_UNDO_DEPTH) {
            var snap = &self.undo_stack[self.undo_cursor];
            @memcpy(snap.buf[0..self.len], self.buf[0..self.len]);
            snap.len = self.len;
            snap.caret = self.caret;
            self.undo_cursor += 1;
            self.undo_len = self.undo_cursor;
        } else {
            var i: u32 = 1;
            while (i < MAX_UNDO_DEPTH) : (i += 1) {
                self.undo_stack[i - 1] = self.undo_stack[i];
            }
            var snap = &self.undo_stack[MAX_UNDO_DEPTH - 1];
            @memcpy(snap.buf[0..self.len], self.buf[0..self.len]);
            snap.len = self.len;
            snap.caret = self.caret;
            self.undo_len = MAX_UNDO_DEPTH;
            self.undo_cursor = MAX_UNDO_DEPTH;
        }
    }

    fn deleteSelectionRaw(self: *TextEdit) void {
        if (self.caret == self.anchor) return;
        const lo = @min(self.caret, self.anchor);
        const hi = @max(self.caret, self.anchor);
        const del_len = hi - lo;
        const tail_len = self.len - hi;
        if (tail_len > 0) {
            std.mem.copyForwards(u8, self.buf[lo..][0..tail_len], self.buf[hi..][0..tail_len]);
        }
        self.len -= del_len;
        self.caret = lo;
        self.anchor = lo;
    }

    pub fn insert(self: *TextEdit, text: []const u8) error{BufferFull}!void {
        self.deleteSelectionRaw();
        if (text.len == 0) return;
        if (self.len + text.len > MAX_TEXT_BYTES) return error.BufferFull;

        const n: u32 = @intCast(text.len);
        const tail_len = self.len - self.caret;
        if (tail_len > 0) {
            std.mem.copyBackwards(u8, self.buf[self.caret + n ..][0..tail_len], self.buf[self.caret..][0..tail_len]);
        }
        @memcpy(self.buf[self.caret..][0..n], text);
        self.len += n;
        self.caret += n;
        self.anchor = self.caret;
        assert(self.caret <= self.len and self.len <= MAX_TEXT_BYTES);
        self.pushSnapshot();
    }

    pub fn backspace(self: *TextEdit) void {
        if (self.hasSelection()) {
            self.deleteSelectionRaw();
            self.pushSnapshot();
            return;
        }
        if (self.caret == 0) return;
        const tail_len = self.len - self.caret;
        if (tail_len > 0) {
            std.mem.copyForwards(u8, self.buf[self.caret - 1 ..][0..tail_len], self.buf[self.caret..][0..tail_len]);
        }
        self.len -= 1;
        self.caret -= 1;
        self.anchor = self.caret;
        self.pushSnapshot();
    }

    pub fn selectAll(self: *TextEdit) void {
        self.anchor = 0;
        self.caret = self.len;
    }

    pub fn undo(self: *TextEdit) bool {
        if (self.undo_cursor <= 1) return false;
        self.undo_cursor -= 1;
        const snap = &self.undo_stack[self.undo_cursor - 1];
        @memcpy(self.buf[0..snap.len], snap.buf[0..snap.len]);
        self.len = snap.len;
        self.caret = snap.caret;
        self.anchor = snap.caret;
        return true;
    }

    pub fn redo(self: *TextEdit) bool {
        if (self.undo_cursor >= self.undo_len) return false;
        const snap = &self.undo_stack[self.undo_cursor];
        self.undo_cursor += 1;
        @memcpy(self.buf[0..snap.len], snap.buf[0..snap.len]);
        self.len = snap.len;
        self.caret = snap.caret;
        self.anchor = snap.caret;
        return true;
    }
};

test "focus machine cycles forward/backward and traps modal scope" {
    const gpa = std.testing.allocator;
    const arena = try gpa.create(layout.LayoutArena);
    defer gpa.destroy(arena);
    arena.* = .{};

    _ = try arena.upsertNode(1, 0, .{}, "root");
    _ = try arena.upsertNode(2, 1, .{ .focusable = true }, "btn1");
    _ = try arena.upsertNode(3, 1, .{}, "modal");
    _ = try arena.upsertNode(4, 3, .{ .focusable = true }, "m_btn1");
    _ = try arena.upsertNode(5, 3, .{ .focusable = true }, "m_btn2");
    arena.computeLayout(400, 300);

    var fm: FocusMachine = .{};
    try std.testing.expectEqual(@as(?u32, 2), fm.cycle(arena, true));
    try std.testing.expectEqual(@as(?u32, 4), fm.cycle(arena, true));
    try std.testing.expectEqual(@as(?u32, 5), fm.cycle(arena, true));
    try std.testing.expectEqual(@as(?u32, 2), fm.cycle(arena, true));

    fm.modal_scope_root = 3;
    try std.testing.expectEqual(@as(?u32, 4), fm.cycle(arena, true));
    try std.testing.expectEqual(@as(?u32, 5), fm.cycle(arena, true));
    try std.testing.expectEqual(@as(?u32, 4), fm.cycle(arena, true));
}

test "hover delay machine fences stale timer wakes" {
    var hm: HoverDelayMachine = .{};
    const seq1 = hm.onPointerEnter(7, 100, 500);
    hm.onPointerLeave();
    const seq2 = hm.onPointerEnter(8, 200, 500);
    try std.testing.expect(!hm.onTimer(seq1, 1000));
    try std.testing.expectEqual(HoverDelayMachine.State.pending, hm.state);
    try std.testing.expect(hm.onTimer(seq2, 700));
    try std.testing.expectEqual(HoverDelayMachine.State.active, hm.state);
}

test "text edit supports insert, selection replace, backspace, undo, and redo" {
    const gpa = std.testing.allocator;
    const ed = try gpa.create(TextEdit);
    defer gpa.destroy(ed);
    ed.init();

    try ed.insert("burin");
    try std.testing.expectEqualStrings("burin", ed.slice());
    try ed.insert(" zig");
    try std.testing.expectEqualStrings("burin zig", ed.slice());
    ed.backspace();
    try std.testing.expectEqualStrings("burin zi", ed.slice());

    try std.testing.expect(ed.undo());
    try std.testing.expectEqualStrings("burin zig", ed.slice());
    try std.testing.expect(ed.redo());
    try std.testing.expectEqualStrings("burin zi", ed.slice());

    ed.selectAll();
    try ed.insert("fast");
    try std.testing.expectEqualStrings("fast", ed.slice());
}
