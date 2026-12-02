const std = @import("std");
const assert = std.debug.assert;
const layout = @import("layout.zig");
const text_layout = @import("text_layout.zig");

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
pub const MAX_IME_COMP_BYTES: u32 = 256;
pub const MAX_UNDO_DEPTH: u32 = 16;

const UndoSnapshot = struct {
    buf: [MAX_TEXT_BYTES]u8 = @splat(0),
    len: u32 = 0,
    caret: u32 = 0,
};

pub const CaretGeometry = struct {
    x: f32 = 0.0,
    y: f32 = 0.0,
    height: f32 = 20.0,
    line_index: u32 = 0,
};

fn isWordByte(b: u8) bool {
    return (b >= 'a' and b <= 'z') or
        (b >= 'A' and b <= 'Z') or
        (b >= '0' and b <= '9') or
        b == '_' or
        b >= 0x80;
}

/// Static-capacity UTF-8 text editor with single- and multi-line soft-wrap editing,
/// 2D caret navigation (preserving preferred visual X column across wrapped/hard lines),
/// selection ranges (Shift+Arrow, Home/End, Ctrl+A, double-click word, mouse drag),
/// IME composition preedit + caret geometry, clipboard copy/cut/paste helpers,
/// and bounded undo/redo history. Zero heap allocations.
pub const TextEdit = struct {
    buf: [MAX_TEXT_BYTES]u8 = @splat(0),
    len: u32 = 0,
    caret: u32 = 0,
    anchor: u32 = 0,
    preferred_x: ?f32 = null,
    caret_line: ?u32 = null,

    ime_comp_buf: [MAX_IME_COMP_BYTES]u8 = @splat(0),
    ime_comp_len: u32 = 0,

    undo_stack: [MAX_UNDO_DEPTH]UndoSnapshot = @splat(.{}),
    undo_len: u32 = 0,
    undo_cursor: u32 = 0,

    pub fn init(self: *TextEdit) void {
        self.len = 0;
        self.caret = 0;
        self.anchor = 0;
        self.preferred_x = null;
        self.caret_line = null;
        self.ime_comp_len = 0;
        self.undo_len = 0;
        self.undo_cursor = 0;
        self.pushSnapshot();
    }

    pub fn slice(self: *const TextEdit) []const u8 {
        assert(self.len <= MAX_TEXT_BYTES);
        return self.buf[0..self.len];
    }

    pub fn compositionSlice(self: *const TextEdit) []const u8 {
        assert(self.ime_comp_len <= MAX_IME_COMP_BYTES);
        return self.ime_comp_buf[0..self.ime_comp_len];
    }

    pub fn hasSelection(self: *const TextEdit) bool {
        return self.caret != self.anchor;
    }

    pub fn selectionBounds(self: *const TextEdit) struct { lo: u32, hi: u32 } {
        return .{
            .lo = @min(self.caret, self.anchor),
            .hi = @max(self.caret, self.anchor),
        };
    }

    /// Returns the active selection slice, or the entire buffer slice when no selection is active.
    pub fn copySlice(self: *const TextEdit) []const u8 {
        if (self.caret != self.anchor) {
            const b = self.selectionBounds();
            return self.buf[b.lo..b.hi];
        }
        return self.slice();
    }

    /// Updates the active IME composition preedit string (`WM_IME_COMPOSITION` / `GCS_COMPSTR`).
    pub fn setComposition(self: *TextEdit, preedit: []const u8) error{BufferFull}!void {
        if (preedit.len > MAX_IME_COMP_BYTES) return error.BufferFull;
        const n: u32 = @intCast(preedit.len);
        if (n > 0) {
            @memcpy(self.ime_comp_buf[0..n], preedit);
        }
        self.ime_comp_len = n;
    }

    pub fn clearComposition(self: *TextEdit) void {
        self.ime_comp_len = 0;
    }

    /// Commits a finalized IME composition string (`WM_IME_COMPOSITION` / `GCS_RESULTSTR`)
    /// into the text buffer (replacing any active selection) and clears the preedit state.
    pub fn commitComposition(self: *TextEdit, result: []const u8) error{BufferFull}!void {
        defer self.ime_comp_len = 0;
        try self.insert(result);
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
        const b = self.selectionBounds();
        const del_len = b.hi - b.lo;
        const tail_len = self.len - b.hi;
        if (tail_len > 0) {
            std.mem.copyForwards(u8, self.buf[b.lo..][0..tail_len], self.buf[b.hi..][0..tail_len]);
        }
        self.len -= del_len;
        self.caret = b.lo;
        self.anchor = b.lo;
    }

    pub fn insert(self: *TextEdit, text: []const u8) error{BufferFull}!void {
        const had_selection = self.caret != self.anchor;
        const sel_len: usize = if (had_selection) blk: {
            const b = self.selectionBounds();
            break :blk b.hi - b.lo;
        } else 0;
        if (text.len > 0 and (@as(usize, self.len) - sel_len) + text.len > MAX_TEXT_BYTES) {
            return error.BufferFull;
        }
        self.deleteSelectionRaw();
        self.preferred_x = null;
        self.caret_line = null;
        if (text.len == 0) {
            if (had_selection) self.pushSnapshot();
            return;
        }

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

    /// Handles `Enter` vs `Shift+Enter` for chat composers and multi-line editors.
    /// Returns `true` when the caller should submit the message (plain `Enter` with `submit_on_enter = true`),
    /// or inserts `\n` and returns `false` when `shift_down` is true or `submit_on_enter` is false.
    pub fn handleEnter(self: *TextEdit, shift_down: bool, submit_on_enter: bool) error{BufferFull}!bool {
        if (submit_on_enter and !shift_down) {
            return true;
        }
        try self.insert("\n");
        return false;
    }

    /// Deletes the active selection (or the entire buffer if no selection is active)
    /// and records an undo snapshot.
    pub fn cutSelectionOrAll(self: *TextEdit) void {
        if (!self.hasSelection()) {
            if (self.len == 0) return;
            self.selectAll();
        }
        self.deleteSelectionRaw();
        self.preferred_x = null;
        self.caret_line = null;
        self.pushSnapshot();
    }

    /// Deletes only the active selection (no-op if no selection) and records an undo snapshot.
    pub fn deleteSelection(self: *TextEdit) void {
        if (!self.hasSelection()) return;
        self.preferred_x = null;
        self.deleteSelectionRaw();
        self.pushSnapshot();
    }

    /// Deletes the active selection or the next full UTF-8 codepoint after the caret.
    pub fn deleteForward(self: *TextEdit) void {
        self.preferred_x = null;
        if (self.hasSelection()) {
            self.deleteSelectionRaw();
            self.pushSnapshot();
            return;
        }
        if (self.caret >= self.len) return;
        const next_cp: u32 = self.nextCodepointBoundary(self.caret);
        const del_len = next_cp - self.caret;
        const tail_len = self.len - next_cp;
        if (tail_len > 0) {
            std.mem.copyForwards(u8, self.buf[self.caret..][0..tail_len], self.buf[next_cp..][0..tail_len]);
        }
        self.len -= del_len;
        self.anchor = self.caret;
        self.pushSnapshot();
    }

    /// Deletes the active selection or the previous full UTF-8 codepoint before the caret.
    pub fn backspace(self: *TextEdit) void {
        self.preferred_x = null;
        self.caret_line = null;
        if (self.hasSelection()) {
            self.deleteSelectionRaw();
            self.pushSnapshot();
            return;
        }
        if (self.caret == 0) return;
        const prev = self.prevCodepointBoundary(self.caret);
        const del_len = self.caret - prev;
        const tail_len = self.len - self.caret;
        if (tail_len > 0) {
            std.mem.copyForwards(u8, self.buf[prev..][0..tail_len], self.buf[self.caret..][0..tail_len]);
        }
        self.len -= del_len;
        self.caret = prev;
        self.anchor = self.caret;
        self.pushSnapshot();
    }

    fn prevCodepointBoundary(self: *const TextEdit, pos: u32) u32 {
        if (pos == 0) return 0;
        var prev: u32 = pos - 1;
        var steps: u32 = 0;
        while (prev > 0 and steps < 3 and (self.buf[prev] & 0xC0) == 0x80) : (steps += 1) {
            prev -= 1;
        }
        return prev;
    }

    fn nextCodepointBoundary(self: *const TextEdit, pos: u32) u32 {
        if (pos >= self.len) return self.len;
        var next: u32 = pos + 1;
        var steps: u32 = 0;
        while (next < self.len and steps < 3 and (self.buf[next] & 0xC0) == 0x80) : (steps += 1) {
            next += 1;
        }
        return next;
    }

    /// Moves the caret one UTF-8 codepoint to the left (collapsing selection unless `extend_selection` is true).
    pub fn moveLeft(self: *TextEdit, extend_selection: bool) void {
        self.preferred_x = null;
        self.caret_line = null;
        if (!extend_selection and self.hasSelection()) {
            const b = self.selectionBounds();
            self.caret = b.lo;
            self.anchor = b.lo;
            return;
        }
        self.caret = self.prevCodepointBoundary(self.caret);
        if (!extend_selection) self.anchor = self.caret;
    }

    /// Moves the caret one UTF-8 codepoint to the right (collapsing selection unless `extend_selection` is true).
    pub fn moveRight(self: *TextEdit, extend_selection: bool) void {
        self.preferred_x = null;
        self.caret_line = null;
        if (!extend_selection and self.hasSelection()) {
            const b = self.selectionBounds();
            self.caret = b.hi;
            self.anchor = b.hi;
            return;
        }
        self.caret = self.nextCodepointBoundary(self.caret);
        if (!extend_selection) self.anchor = self.caret;
    }

    /// Moves the caret to the start of the current visual line in `block` (`Home`).
    pub fn moveLineHome(self: *TextEdit, block: *const text_layout.TextBlock, extend_selection: bool) void {
        self.preferred_x = null;
        if (block.line_count == 0) {
            self.caret = 0;
            self.caret_line = null;
        } else {
            const vp = block.visualPosForByteWithAffinity(self.slice(), self.caret, self.caret_line);
            self.caret = block.lines[vp.line_index].start_byte;
            self.caret_line = vp.line_index;
        }
        if (!extend_selection) self.anchor = self.caret;
    }

    /// Moves the caret to the end of the current visual line in `block` (`End`).
    pub fn moveLineEnd(self: *TextEdit, block: *const text_layout.TextBlock, extend_selection: bool) void {
        self.preferred_x = null;
        if (block.line_count == 0) {
            self.caret = self.len;
            self.caret_line = null;
        } else {
            const vp = block.visualPosForByteWithAffinity(self.slice(), self.caret, self.caret_line);
            self.caret = block.lines[vp.line_index].end_byte;
            self.caret_line = vp.line_index;
        }
        if (!extend_selection) self.anchor = self.caret;
    }

    /// Moves the caret to the start of the document (`Ctrl+Home`).
    pub fn moveDocHome(self: *TextEdit, extend_selection: bool) void {
        self.preferred_x = null;
        self.caret_line = null;
        self.caret = 0;
        if (!extend_selection) self.anchor = 0;
    }

    /// Moves the caret to the end of the document (`Ctrl+End`).
    pub fn moveDocEnd(self: *TextEdit, extend_selection: bool) void {
        self.preferred_x = null;
        self.caret_line = null;
        self.caret = self.len;
        if (!extend_selection) self.anchor = self.len;
    }

    pub fn lineStartByte(self: *const TextEdit, pos: u32) u32 {
        var i: u32 = @min(pos, self.len);
        while (i > 0 and self.buf[i - 1] != '\n') : (i -= 1) {}
        return i;
    }

    pub fn lineEndByte(self: *const TextEdit, pos: u32) u32 {
        var i: u32 = @min(pos, self.len);
        while (i < self.len and self.buf[i] != '\n') : (i += 1) {}
        return i;
    }

    /// Moves the caret to the start of the current hard line (`Cmd+Left` on macOS, `Home` on Windows/Linux).
    pub fn moveHardLineStart(self: *TextEdit, extend_selection: bool) void {
        self.preferred_x = null;
        self.caret_line = null;
        const base = if (!extend_selection and self.hasSelection()) self.selectionBounds().lo else self.caret;
        self.caret = self.lineStartByte(base);
        if (!extend_selection) self.anchor = self.caret;
    }

    /// Moves the caret to the end of the current hard line (`Cmd+Right` on macOS, `End` on Windows/Linux).
    pub fn moveHardLineEnd(self: *TextEdit, extend_selection: bool) void {
        self.preferred_x = null;
        self.caret_line = null;
        const base = if (!extend_selection and self.hasSelection()) self.selectionBounds().hi else self.caret;
        self.caret = self.lineEndByte(base);
        if (!extend_selection) self.anchor = self.caret;
    }

    /// Deletes from the caret backward to the start of the current hard line (`Cmd+Backspace` on macOS),
    /// or deletes the active selection if one exists.
    pub fn deleteLineBackward(self: *TextEdit) void {
        self.preferred_x = null;
        self.caret_line = null;
        if (self.hasSelection()) {
            self.deleteSelection();
            return;
        }
        const start = self.lineStartByte(self.caret);
        if (start < self.caret) {
            self.anchor = start;
            self.deleteSelection();
        }
    }

    pub fn prevWordBoundary(self: *const TextEdit, pos: u32) u32 {
        var i: u32 = @min(pos, self.len);
        while (i > 0) {
            const p = self.prevCodepointBoundary(i);
            if (isWordByte(self.buf[p])) break;
            i = p;
        }
        while (i > 0) {
            const p = self.prevCodepointBoundary(i);
            if (!isWordByte(self.buf[p])) break;
            i = p;
        }
        return i;
    }

    pub fn nextWordBoundary(self: *const TextEdit, pos: u32) u32 {
        var i: u32 = @min(pos, self.len);
        while (i < self.len and !isWordByte(self.buf[i])) {
            i = self.nextCodepointBoundary(i);
        }
        while (i < self.len and isWordByte(self.buf[i])) {
            i = self.nextCodepointBoundary(i);
        }
        return i;
    }

    /// Moves the caret one word to the left (`Opt+Left` on macOS, `Ctrl+Left` on Windows/Linux).
    pub fn moveWordLeft(self: *TextEdit, extend_selection: bool) void {
        self.preferred_x = null;
        self.caret_line = null;
        if (!extend_selection and self.hasSelection()) {
            const b = self.selectionBounds();
            self.caret = b.lo;
            self.anchor = b.lo;
            return;
        }
        self.caret = self.prevWordBoundary(self.caret);
        if (!extend_selection) self.anchor = self.caret;
    }

    /// Moves the caret one word to the right (`Opt+Right` on macOS, `Ctrl+Right` on Windows/Linux).
    pub fn moveWordRight(self: *TextEdit, extend_selection: bool) void {
        self.preferred_x = null;
        self.caret_line = null;
        if (!extend_selection and self.hasSelection()) {
            const b = self.selectionBounds();
            self.caret = b.hi;
            self.anchor = b.hi;
            return;
        }
        self.caret = self.nextWordBoundary(self.caret);
        if (!extend_selection) self.anchor = self.caret;
    }

    /// Deletes the word before the caret (`Opt+Backspace` on macOS, `Ctrl+Backspace` on Windows/Linux),
    /// or deletes the active selection if one exists.
    pub fn deleteWordBackward(self: *TextEdit) void {
        self.preferred_x = null;
        self.caret_line = null;
        if (self.hasSelection()) {
            self.deleteSelection();
            return;
        }
        const target = self.prevWordBoundary(self.caret);
        if (target < self.caret) {
            self.anchor = target;
            self.deleteSelection();
        }
    }

    /// Deletes the word after the caret (`Opt+Delete` on macOS, `Ctrl+Delete` on Windows/Linux),
    /// or deletes the active selection if one exists.
    pub fn deleteWordForward(self: *TextEdit) void {
        self.preferred_x = null;
        self.caret_line = null;
        if (self.hasSelection()) {
            self.deleteSelection();
            return;
        }
        const target = self.nextWordBoundary(self.caret);
        if (target > self.caret) {
            self.anchor = target;
            self.deleteSelection();
        }
    }

    /// Moves the caret vertically across soft-wrapped and hard lines (`delta_lines = -1` for Up, `+1` for Down),
    /// preserving the preferred visual X column across consecutive vertical moves.
    pub fn moveVertical(
        self: *TextEdit,
        block: *const text_layout.TextBlock,
        delta_lines: i32,
        extend_selection: bool,
    ) void {
        if (block.line_count == 0 or delta_lines == 0) return;
        const vp = block.visualPosForByteWithAffinity(self.slice(), self.caret, self.caret_line);
        const target_x = self.preferred_x orelse vp.x;
        self.preferred_x = target_x;

        const cur_i: i64 = @intCast(vp.line_index);
        const next_i = cur_i + @as(i64, delta_lines);
        if (next_i < 0) {
            self.caret = 0;
            self.caret_line = 0;
        } else if (next_i >= @as(i64, block.line_count)) {
            self.caret = self.len;
            self.caret_line = block.line_count - 1;
        } else {
            const target_line: u32 = @intCast(next_i);
            self.caret = block.byteOffsetFromXOnLine(self.slice(), target_line, target_x) orelse block.lines[target_line].end_byte;
            self.caret_line = target_line;
        }
        if (!extend_selection) self.anchor = self.caret;
    }

    /// Selects the contiguous word token containing `byte_offset` (double-click word selection).
    pub fn selectWordAtByte(self: *TextEdit, byte_offset: u32) void {
        self.preferred_x = null;
        self.caret_line = null;
        if (self.len == 0) return;
        const clamped = @min(byte_offset, self.len - 1);
        if (!isWordByte(self.buf[clamped])) {
            self.anchor = clamped;
            self.caret = self.nextCodepointBoundary(clamped);
            return;
        }
        var lo: u32 = clamped;
        while (lo > 0 and isWordByte(self.buf[lo - 1])) {
            lo -= 1;
        }
        var hi: u32 = clamped + 1;
        while (hi < self.len and isWordByte(self.buf[hi])) {
            hi += 1;
        }
        self.anchor = lo;
        self.caret = hi;
    }

    /// Positions the caret at `(local_x, local_y)` on pointer down (extending selection if Shift is held).
    pub fn onPointerDown(
        self: *TextEdit,
        block: *const text_layout.TextBlock,
        local_x: f32,
        local_y: f32,
        extend_selection: bool,
    ) void {
        self.preferred_x = null;
        if (block.line_count == 0) {
            self.caret = 0;
            self.caret_line = null;
        } else {
            const line_i_f = @floor(@max(0.0, local_y) / @max(1.0, block.line_height));
            const line_idx: u32 = @min(block.line_count - 1, @as(u32, @intFromFloat(line_i_f)));
            self.caret = block.byteOffsetFromXOnLine(self.slice(), line_idx, local_x) orelse block.lines[line_idx].start_byte;
            self.caret_line = line_idx;
        }
        if (!extend_selection) self.anchor = self.caret;
    }

    /// Updates the selection end (`caret`) during mouse-drag selection while keeping `anchor` fixed.
    pub fn onPointerDrag(
        self: *TextEdit,
        block: *const text_layout.TextBlock,
        local_x: f32,
        local_y: f32,
    ) void {
        self.preferred_x = null;
        if (block.line_count == 0) {
            self.caret = 0;
            self.caret_line = null;
        } else {
            const line_i_f = @floor(@max(0.0, local_y) / @max(1.0, block.line_height));
            const line_idx: u32 = @min(block.line_count - 1, @as(u32, @intFromFloat(line_i_f)));
            self.caret = block.byteOffsetFromXOnLine(self.slice(), line_idx, local_x) orelse block.lines[line_idx].start_byte;
            self.caret_line = line_idx;
        }
    }

    /// Computes the current visual `(x, y, height, line_index)` caret geometry for rendering and `burin_win32_set_ime_caret`.
    pub fn caretGeometry(self: *const TextEdit, block: *const text_layout.TextBlock) CaretGeometry {
        const vp = block.visualPosForByteWithAffinity(self.slice(), self.caret, self.caret_line);
        return .{
            .x = vp.x,
            .y = vp.y,
            .height = block.line_height,
            .line_index = vp.line_index,
        };
    }

    /// Populates `out_rects` with per-line highlight rectangles `[x, y, width, height]`
    /// in TextBlock-local coordinates for the active selection range. Returns the number of rects written.
    pub fn selectionRects(
        self: *const TextEdit,
        block: *const text_layout.TextBlock,
        out_rects: [][4]f32,
    ) u32 {
        if (!self.hasSelection() or block.line_count == 0 or out_rects.len == 0) return 0;
        const b = self.selectionBounds();
        const text = self.slice();
        var count: u32 = 0;

        var li: u32 = 0;
        while (li < block.line_count and count < out_rects.len) : (li += 1) {
            const line = block.lines[li];
            if (b.hi <= line.start_byte or b.lo > line.end_byte) continue;
            const seg_lo: usize = @min(text.len, @as(usize, @max(b.lo, line.start_byte)));
            const seg_hi: usize = @min(text.len, @as(usize, @min(b.hi, line.end_byte)));
            const line_start: usize = @min(text.len, @as(usize, line.start_byte));

            const x0 = if (seg_lo > line_start) block.measureRangeWidth(text, line_start, seg_lo) else 0.0;
            const x1 = if (seg_hi > line_start) block.measureRangeWidth(text, line_start, seg_hi) else x0;
            var w = @max(0.0, x1 - x0);
            if (w < 4.0 and b.hi > line.end_byte) w = 4.0; // newline selection indicator
            if (w <= 0.0) continue;

            out_rects[count] = .{ x0, line.y_offset, w, block.line_height };
            count += 1;
        }
        return count;
    }

    pub fn selectAll(self: *TextEdit) void {
        self.preferred_x = null;
        self.caret_line = null;
        self.anchor = 0;
        self.caret = self.len;
    }

    pub fn undo(self: *TextEdit) bool {
        if (self.undo_cursor <= 1) return false;
        self.preferred_x = null;
        self.caret_line = null;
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
        self.preferred_x = null;
        self.caret_line = null;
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

test "text edit supports insert, selection replace, UTF-8 codepoint backspace, IME composition, cut, undo, and redo" {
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

    // IME preedit + commit + multi-byte UTF-8 backspace
    try ed.setComposition("にほん");
    try std.testing.expectEqualStrings("にほん", ed.compositionSlice());
    try ed.commitComposition("日本");
    try std.testing.expectEqual(@as(usize, 0), ed.compositionSlice().len);
    try std.testing.expectEqualStrings("burin zi日本", ed.slice());
    ed.backspace();
    try std.testing.expectEqualStrings("burin zi日", ed.slice());

    ed.selectAll();
    try ed.insert("fast");
    try std.testing.expectEqualStrings("fast", ed.slice());
    ed.cutSelectionOrAll();
    try std.testing.expectEqualStrings("", ed.slice());
}

test "text edit supports multi-line soft-wrap, Up/Down preferred column preservation, word/drag selection, and IME caret geometry" {
    const gpa = std.testing.allocator;
    const ed = try gpa.create(TextEdit);
    defer gpa.destroy(ed);
    ed.init();

    try ed.insert("First line with several words");
    // Shift+Enter inserts newline instead of submitting
    const submitted = try ed.handleEnter(true, true);
    try std.testing.expect(!submitted);
    try ed.insert("hi");
    _ = try ed.handleEnter(true, true);
    try ed.insert("Third line with several words");

    // Plain Enter in chat mode triggers submit without inserting a newline
    try std.testing.expect(try ed.handleEnter(false, true));

    var block: text_layout.TextBlock = .{};
    block.layoutText(ed.slice(), 14, 1.4, 300.0);
    try std.testing.expectEqual(@as(u32, 3), block.line_count);

    // Move caret to column 15 on line 2 ("Third line with..."), then Up to short line 1 ("hi"),
    // then Up again to line 0 ("First line with...") — preferred_x must restore column ~15 on line 0!
    ed.moveLineHome(&block, false);
    var k: u32 = 0;
    while (k < 15) : (k += 1) ed.moveRight(false);
    const col_on_line2 = ed.caret - block.lines[2].start_byte;
    try std.testing.expectEqual(@as(u32, 15), col_on_line2);

    ed.moveVertical(&block, -1, false);
    try std.testing.expectEqual(block.lines[1].end_byte, ed.caret); // clamped to end of "hi"

    ed.moveVertical(&block, -1, false);
    const restored_col = ed.caret - block.lines[0].start_byte;
    try std.testing.expect(restored_col >= 15 and restored_col <= 16);

    // Double-click word selection on "several" in line 0
    ed.selectWordAtByte(18);
    try std.testing.expectEqualStrings("several", ed.copySlice());

    // Selection highlight rects and IME commit replacing active selection
    var sel_rects: [8][4]f32 = undefined;
    const rect_n = ed.selectionRects(&block, &sel_rects);
    try std.testing.expectEqual(@as(u32, 1), rect_n);
    try std.testing.expect(sel_rects[0][2] > 20.0);

    try ed.commitComposition("many");
    block.layoutText(ed.slice(), 14, 1.4, 300.0);
    const cg = ed.caretGeometry(&block);
    try std.testing.expectEqual(@as(u32, 0), cg.line_index);
    try std.testing.expect(cg.x > 50.0);
}

test "text edit deleteForward handles UTF-8 codepoints and end-of-buffer cleanly" {
    const gpa = std.testing.allocator;
    const ed = try gpa.create(TextEdit);
    defer gpa.destroy(ed);
    ed.init();

    try ed.insert("ab日本語");
    ed.moveDocHome(false);
    ed.deleteForward();
    try std.testing.expectEqualStrings("b日本語", ed.slice());
    ed.moveRight(false);
    ed.deleteForward();
    try std.testing.expectEqualStrings("b本語", ed.slice());
    ed.moveDocEnd(false);
    ed.deleteForward();
    try std.testing.expectEqualStrings("b本語", ed.slice());
    try std.testing.expect(ed.undo());
    try std.testing.expectEqualStrings("b日本語", ed.slice());

    // Malformed UTF-8 lead byte must only delete 1 byte on deleteForward, matching moveRight.
    ed.init();
    try ed.insert("\xE6ab");
    ed.moveDocHome(false);
    ed.deleteForward();
    try std.testing.expectEqualStrings("ab", ed.slice());
}

test "text edit insert empty over selection pushes undo snapshot and commitComposition clears preedit on BufferFull" {
    const gpa = std.testing.allocator;
    const ed = try gpa.create(TextEdit);
    defer gpa.destroy(ed);
    ed.init();

    try ed.insert("hello world");
    ed.selectAll();
    try ed.insert("");
    try std.testing.expectEqualStrings("", ed.slice());
    try std.testing.expect(ed.undo());
    try std.testing.expectEqualStrings("hello world", ed.slice());

    var filler: [MAX_TEXT_BYTES - 11]u8 = @splat('x');
    try ed.insert(&filler);
    try ed.setComposition("preedit");
    try std.testing.expectError(error.BufferFull, ed.commitComposition("overflow"));
    try std.testing.expectEqualStrings("", ed.compositionSlice());
}
