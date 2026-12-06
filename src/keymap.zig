//! Static-capacity, focus-aware `KeymapStack` and command dispatch tied directly
//! to `a11y.ActionSurface`.
//!
//! Unifies keyboard shortcuts, assistive-technology invocation, and headless
//! exploration behind a single routing table: every resolved shortcut invokes a
//! published `ActionSurface` action ID with disabled-state, capability, and
//! modal-scope enforcement without stealing focus from the active control.
//! Zero heap allocations and zero recursion.

const std = @import("std");
const a11y = @import("a11y.zig");
const layout = @import("layout.zig");
const platform = @import("platform.zig");

pub const MAX_CONTEXT_DEPTH: usize = 16;
pub const MAX_BINDINGS: usize = 128;
pub const MAX_CHORD_LEN: usize = 2;

/// Reserved global fallback context tag searched after all active focus frames
/// unless blocked by a `modal_barrier` frame.
pub const CONTEXT_GLOBAL: ContextTag = 0;

/// Valid modifier bits shared with `platform.MOD_*`.
pub const MOD_MASK: u8 = platform.MOD_SHIFT | platform.MOD_CTRL | platform.MOD_ALT | platform.MOD_SUPER;

pub const ContextTag = u32;

/// Platform-independent logical key identifier for `KeymapStack` chords.
pub const KeyCode = enum(u16) {
    none = 0,
    a = 1,
    b = 2,
    c = 3,
    d = 4,
    e = 5,
    f = 6,
    g = 7,
    h = 8,
    i = 9,
    j = 10,
    k = 11,
    l = 12,
    m = 13,
    n = 14,
    o = 15,
    p = 16,
    q = 17,
    r = 18,
    s = 19,
    t = 20,
    u = 21,
    v = 22,
    w = 23,
    x = 24,
    y = 25,
    z = 26,
    digit_0 = 30,
    digit_1 = 31,
    digit_2 = 32,
    digit_3 = 33,
    digit_4 = 34,
    digit_5 = 35,
    digit_6 = 36,
    digit_7 = 37,
    digit_8 = 38,
    digit_9 = 39,
    escape = 40,
    enter = 41,
    tab = 42,
    space = 43,
    backspace = 44,
    delete = 45,
    arrow_left = 46,
    arrow_right = 47,
    arrow_up = 48,
    arrow_down = 49,
    home = 50,
    end = 51,
    page_up = 52,
    page_down = 53,
    comma = 54,
    period = 55,
    slash = 56,
    f1 = 60,
    f2 = 61,
    f3 = 62,
    f4 = 63,
    f5 = 64,
    f6 = 65,
    f7 = 66,
    f8 = 67,
    f9 = 68,
    f10 = 69,
    f11 = 70,
    f12 = 71,

    pub fn fromShortcutKey(sk: platform.ShortcutKey) KeyCode {
        return switch (sk) {
            .none => .none,
            .a => .a,
            .c => .c,
            .v => .v,
            .x => .x,
            .z => .z,
            .y => .y,
            .w => .w,
            .q => .q,
            .i => .i,
            .comma => .comma,
            .backspace => .backspace,
            .delete_forward => .delete,
            .arrow_left => .arrow_left,
            .arrow_right => .arrow_right,
            .home => .home,
            .end => .end,
        };
    }
};

pub const KeyChord = struct {
    mods: u8 = 0,
    key: KeyCode = .none,

    pub fn init(mods: u8, key: KeyCode) KeyChord {
        return .{
            .mods = mods & MOD_MASK,
            .key = key,
        };
    }

    pub fn normalized(self: KeyChord) KeyChord {
        return .{
            .mods = self.mods & MOD_MASK,
            .key = self.key,
        };
    }

    pub fn isValid(self: KeyChord) bool {
        return self.key != .none;
    }

    pub fn eql(self: KeyChord, other: KeyChord) bool {
        return (self.mods & MOD_MASK) == (other.mods & MOD_MASK) and self.key == other.key;
    }
};

pub const KeySequence = struct {
    chords: [MAX_CHORD_LEN]KeyChord = @splat(.{}),
    len: u8 = 0,

    pub fn single(mods: u8, key: KeyCode) KeySequence {
        var seq: KeySequence = .{ .len = 1 };
        seq.chords[0] = KeyChord.init(mods, key);
        return seq;
    }

    pub fn pair(first: KeyChord, second: KeyChord) KeySequence {
        var seq: KeySequence = .{ .len = 2 };
        seq.chords[0] = first.normalized();
        seq.chords[1] = second.normalized();
        return seq;
    }

    pub fn isValid(self: KeySequence) bool {
        if (self.len == 0 or self.len > MAX_CHORD_LEN) return false;
        var i: usize = 0;
        while (i < self.len) : (i += 1) {
            if (!self.chords[i].isValid()) return false;
        }
        return true;
    }

    pub fn eql(self: KeySequence, other: KeySequence) bool {
        if (self.len != other.len or self.len > MAX_CHORD_LEN) return false;
        var i: usize = 0;
        while (i < self.len) : (i += 1) {
            if (!self.chords[i].eql(other.chords[i])) return false;
        }
        return true;
    }
};

pub const Binding = struct {
    context: ContextTag = CONTEXT_GLOBAL,
    sequence: KeySequence = .{},
    /// Target `ActionSurface` action ID. `0` explicitly shadows/consumes the
    /// chord in this context without invoking any action.
    action_id: u32 = 0,
};

pub const ContextFrame = struct {
    /// Context tag to match bindings against, or `null` for an untagged
    /// modal-barrier frame that blocks fallback without matching any bindings.
    tag: ?ContextTag = null,
    node_id: u32 = 0,
    /// When true, resolution stops at this frame and never falls through to
    /// lower focus frames or `CONTEXT_GLOBAL`.
    modal_barrier: bool = false,

    pub fn eql(self: ContextFrame, other: ContextFrame) bool {
        return self.tag == other.tag and
            self.node_id == other.node_id and
            self.modal_barrier == other.modal_barrier;
    }
};

/// Maps a `LayoutArena` node ID to a `KeymapStack` context tag for
/// focus-ancestor synchronization (`syncFromLayout`).
pub const NodeContextEntry = struct {
    node_id: u32,
    context: ContextTag,
};

pub const ResolveResult = union(enum) {
    unhandled,
    pending_prefix: KeyChord,
    sequence_cancelled,
    consumed_noop: ContextTag,
    matched: struct {
        action_id: u32,
        context: ContextTag,
    },
};

pub const DispatchResult = union(enum) {
    unhandled,
    pending_prefix: KeyChord,
    sequence_cancelled,
    consumed_noop: ContextTag,
    invoked: a11y.ActionInvocation,
    action_disabled: u32,
    action_not_found: u32,
    inbox_full: u32,
};

/// Static-capacity, focus-scoped keybinding table and multi-chord dispatcher
/// bound to `a11y.ActionSurface`.
pub const KeymapStack = struct {
    bindings: [MAX_BINDINGS]Binding = @splat(.{}),
    binding_count: u16 = 0,
    contexts: [MAX_CONTEXT_DEPTH]ContextFrame = @splat(.{}),
    context_len: u8 = 0,
    pending_chord: ?KeyChord = null,

    pub fn init() KeymapStack {
        return .{};
    }

    pub fn reset(self: *KeymapStack) void {
        self.binding_count = 0;
        self.context_len = 0;
        self.pending_chord = null;
    }

    pub fn clearBindings(self: *KeymapStack) void {
        self.binding_count = 0;
        self.pending_chord = null;
    }

    pub fn clearContexts(self: *KeymapStack) void {
        if (self.context_len != 0) {
            self.context_len = 0;
            self.pending_chord = null;
        }
    }

    pub fn cancelPending(self: *KeymapStack) void {
        self.pending_chord = null;
    }

    pub fn bindingsSlice(self: *const KeymapStack) []const Binding {
        const n = @min(@as(usize, self.binding_count), MAX_BINDINGS);
        return self.bindings[0..n];
    }

    pub fn contextsSlice(self: *const KeymapStack) []const ContextFrame {
        const n = @min(@as(usize, self.context_len), MAX_CONTEXT_DEPTH);
        return self.contexts[0..n];
    }

    /// Registers or updates a keybinding for `(context, sequence) -> action_id`.
    /// Passing `action_id == 0` installs an explicit shadow/consume binding that
    /// blocks lower scopes without invoking an action.
    /// Rejects prefix collisions within the same context (`error.PrefixConflict`)
    /// so a 1-chord binding and a 2-chord binding sharing the same first chord
    /// cannot silently shadow each other into unreachable dead code.
    pub fn bind(
        self: *KeymapStack,
        context: ContextTag,
        sequence: KeySequence,
        action_id: u32,
    ) error{ InvalidSequence, PrefixConflict, KeymapFull }!void {
        if (!sequence.isValid()) return error.InvalidSequence;

        var normalized = sequence;
        var ci: usize = 0;
        while (ci < normalized.len) : (ci += 1) {
            normalized.chords[ci] = normalized.chords[ci].normalized();
        }

        const count = @min(@as(usize, self.binding_count), MAX_BINDINGS);
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const existing = &self.bindings[i];
            if (existing.context != context) continue;
            if (existing.sequence.eql(normalized)) {
                existing.action_id = action_id;
                return;
            }
            if (existing.sequence.len != normalized.len and
                existing.sequence.chords[0].eql(normalized.chords[0]))
            {
                return error.PrefixConflict;
            }
        }

        if (count >= MAX_BINDINGS) return error.KeymapFull;
        self.bindings[count] = .{
            .context = context,
            .sequence = normalized,
            .action_id = action_id,
        };
        self.binding_count = @intCast(count + 1);
    }

    pub fn bindSingle(
        self: *KeymapStack,
        context: ContextTag,
        mods: u8,
        key: KeyCode,
        action_id: u32,
    ) error{ InvalidSequence, PrefixConflict, KeymapFull }!void {
        return self.bind(context, KeySequence.single(mods, key), action_id);
    }

    pub fn bindPair(
        self: *KeymapStack,
        context: ContextTag,
        first: KeyChord,
        second: KeyChord,
        action_id: u32,
    ) error{ InvalidSequence, PrefixConflict, KeymapFull }!void {
        return self.bind(context, KeySequence.pair(first, second), action_id);
    }

    /// Explicitly swallows `sequence` inside `context`, preventing fallback to
    /// outer scopes or `CONTEXT_GLOBAL`.
    pub fn bindConsume(
        self: *KeymapStack,
        context: ContextTag,
        sequence: KeySequence,
    ) error{ InvalidSequence, PrefixConflict, KeymapFull }!void {
        return self.bind(context, sequence, 0);
    }

    pub fn unbind(self: *KeymapStack, context: ContextTag, sequence: KeySequence) bool {
        if (!sequence.isValid()) return false;
        const count = @min(@as(usize, self.binding_count), MAX_BINDINGS);
        var i: usize = 0;
        while (i < count) : (i += 1) {
            if (self.bindings[i].context == context and self.bindings[i].sequence.eql(sequence)) {
                var j = i;
                while (j + 1 < count) : (j += 1) {
                    self.bindings[j] = self.bindings[j + 1];
                }
                self.binding_count = @intCast(count - 1);
                self.bindings[count - 1] = .{};
                self.pending_chord = null;
                return true;
            }
        }
        return false;
    }

    pub fn pushContext(
        self: *KeymapStack,
        tag: ContextTag,
        node_id: u32,
    ) error{ InvalidContext, ContextStackFull }!void {
        if (tag == CONTEXT_GLOBAL) return error.InvalidContext;
        return self.pushFrame(.{ .tag = tag, .node_id = node_id, .modal_barrier = false });
    }

    pub fn pushModalContext(
        self: *KeymapStack,
        tag: ContextTag,
        node_id: u32,
    ) error{ InvalidContext, ContextStackFull }!void {
        if (tag == CONTEXT_GLOBAL) return error.InvalidContext;
        const frame: ContextFrame = .{ .tag = tag, .node_id = node_id, .modal_barrier = true };
        const len = @min(@as(usize, self.context_len), MAX_CONTEXT_DEPTH);
        if (len >= MAX_CONTEXT_DEPTH) {
            self.installFailClosedModal(frame);
            return error.ContextStackFull;
        }
        self.contexts[len] = frame;
        self.context_len = @intCast(len + 1);
        self.pending_chord = null;
    }

    /// Pushes an untagged modal barrier frame that halts fallback to lower
    /// contexts and `CONTEXT_GLOBAL` without binding a context tag of its own.
    pub fn pushModalBarrier(
        self: *KeymapStack,
        node_id: u32,
    ) error{ContextStackFull}!void {
        const frame: ContextFrame = .{ .tag = null, .node_id = node_id, .modal_barrier = true };
        const len = @min(@as(usize, self.context_len), MAX_CONTEXT_DEPTH);
        if (len >= MAX_CONTEXT_DEPTH) {
            self.installFailClosedModal(frame);
            return error.ContextStackFull;
        }
        self.contexts[len] = frame;
        self.context_len = @intCast(len + 1);
        self.pending_chord = null;
    }

    fn installFailClosedModal(self: *KeymapStack, modal_frame: ContextFrame) void {
        self.contexts[0] = modal_frame;
        var i: usize = 1;
        while (i < MAX_CONTEXT_DEPTH) : (i += 1) {
            self.contexts[i] = .{};
        }
        self.context_len = 1;
        self.pending_chord = null;
    }

    fn commitContextFrames(
        self: *KeymapStack,
        next_frames: *const [MAX_CONTEXT_DEPTH]ContextFrame,
        next_len: usize,
        force_clear_pending: bool,
    ) void {
        const clamped_next = @min(next_len, MAX_CONTEXT_DEPTH);
        const cur_len = @min(@as(usize, self.context_len), MAX_CONTEXT_DEPTH);
        var changed = (clamped_next != cur_len);
        if (!changed) {
            var i: usize = 0;
            while (i < clamped_next) : (i += 1) {
                if (!self.contexts[i].eql(next_frames[i])) {
                    changed = true;
                    break;
                }
            }
        }
        if (changed) {
            var i: usize = 0;
            while (i < clamped_next) : (i += 1) {
                self.contexts[i] = next_frames[i];
            }
            while (i < MAX_CONTEXT_DEPTH) : (i += 1) {
                self.contexts[i] = .{};
            }
            self.context_len = @intCast(clamped_next);
            self.pending_chord = null;
        } else if (force_clear_pending) {
            self.pending_chord = null;
        }
    }

    fn pushFrame(
        self: *KeymapStack,
        frame: ContextFrame,
    ) error{ InvalidContext, ContextStackFull }!void {
        const len = @min(@as(usize, self.context_len), MAX_CONTEXT_DEPTH);
        if (len >= MAX_CONTEXT_DEPTH) return error.ContextStackFull;
        self.contexts[len] = frame;
        self.context_len = @intCast(len + 1);
        self.pending_chord = null;
    }

    pub fn popContext(self: *KeymapStack) ?ContextFrame {
        const len = @min(@as(usize, self.context_len), MAX_CONTEXT_DEPTH);
        if (len == 0) return null;
        self.context_len = @intCast(len - 1);
        const popped = self.contexts[len - 1];
        self.contexts[len - 1] = .{};
        self.pending_chord = null;
        return popped;
    }

    /// Rebuilds the active context stack from the root-to-leaf ancestor chain
    /// of `focused_node_id` inside `arena`.
    /// - When `modal_scope_root` is set, any stale focus outside the modal's
    ///   subtree and all ancestors above `modal_scope_root` are excluded, and a
    ///   `modal_barrier = true` frame is ALWAYS erected at `modal_scope_root`
    ///   (even if `modal_scope_root` has no entry in `tag_map`).
    /// - Preserves `pending_chord` when the resulting context stack is unchanged
    ///   across repaints.
    pub fn syncFromLayout(
        self: *KeymapStack,
        arena: *const layout.LayoutArena,
        focused_node_id: ?u32,
        modal_scope_root: ?u32,
        tag_map: []const NodeContextEntry,
    ) error{ContextStackFull}!void {
        var next_frames: [MAX_CONTEXT_DEPTH]ContextFrame = @splat(.{});
        var next_len: usize = 0;

        var chain_nodes: [layout.MAX_NODES]u32 = @splat(0);
        var chain_len: usize = 0;

        var overflowed = false;
        if (focused_node_id) |focus_id| {
            if (findAliveNodeIndex(arena, focus_id)) |start_idx| {
                var cur = start_idx;
                var guard: u32 = 0;
                while (cur != layout.INVALID_INDEX and cur < layout.MAX_NODES and guard < layout.MAX_NODES) : (guard += 1) {
                    const node = &arena.nodes[cur];
                    if (!node.alive) break;
                    if (chain_len >= chain_nodes.len) {
                        overflowed = true;
                        break;
                    }
                    chain_nodes[chain_len] = node.id;
                    chain_len += 1;
                    cur = node.parent_idx;
                }
            }
        }

        if (modal_scope_root) |modal_id| {
            // Find whether focused_node_id is inside modal_scope_root's subtree.
            // chain_nodes[0] is leaf (focused_node_id), chain_nodes[chain_len - 1] is root.
            var modal_pos: ?usize = null;
            var i: usize = 0;
            while (i < chain_len) : (i += 1) {
                if (chain_nodes[i] == modal_id) {
                    modal_pos = i;
                    break;
                }
            }

            // Always erect the modal barrier frame first (even if modal_id is untagged
            // or focused_node_id is stale/outside the modal).
            const modal_tag = lookupNonGlobalContext(tag_map, modal_id);
            next_frames[next_len] = .{
                .tag = modal_tag,
                .node_id = modal_id,
                .modal_barrier = true,
            };
            next_len += 1;

            // Append tagged descendants strictly below modal_scope_root (modal -> leaf).
            if (modal_pos) |mpos| {
                var k: usize = mpos;
                while (k > 0) {
                    k -= 1;
                    const nid = chain_nodes[k];
                    if (lookupNonGlobalContext(tag_map, nid)) |ctx_tag| {
                        if (next_len >= MAX_CONTEXT_DEPTH) {
                            overflowed = true;
                            break;
                        }
                        next_frames[next_len] = .{
                            .tag = ctx_tag,
                            .node_id = nid,
                            .modal_barrier = false,
                        };
                        next_len += 1;
                    }
                }
            }
        } else {
            // Non-modal: walk root -> leaf so the innermost focused context lands on top.
            var k: usize = chain_len;
            while (k > 0) {
                k -= 1;
                const nid = chain_nodes[k];
                if (lookupNonGlobalContext(tag_map, nid)) |ctx_tag| {
                    if (next_len >= MAX_CONTEXT_DEPTH) {
                        overflowed = true;
                        break;
                    }
                    next_frames[next_len] = .{
                        .tag = ctx_tag,
                        .node_id = nid,
                        .modal_barrier = false,
                    };
                    next_len += 1;
                }
            }
        }

        // Always commit the constructed context stack (including any modal barrier)
        // and clear pending_chord on overflow so stale pre-modal shortcuts never fire.
        self.commitContextFrames(&next_frames, next_len, overflowed);
        if (overflowed) return error.ContextStackFull;
    }

    /// Pure read-only lookup for `raw_chord` against the current context stack
    /// and any active `pending_chord`, without mutating `KeymapStack` or `ActionSurface`.
    pub fn resolve(self: *const KeymapStack, raw_chord: KeyChord) ResolveResult {
        const chord = raw_chord.normalized();
        if (!chord.isValid()) return .unhandled;

        if (self.pending_chord) |first| {
            return self.resolveSecondChord(first, chord);
        }
        return self.resolveFirstChord(chord);
    }

    /// Resolves `raw_chord` through the active context stack and, when matched
    /// to an action ID, invokes it through `surface.invokeById(..., .keyboard, inbox)`
    /// while preserving `surface.focused_action_id` so keyboard shortcuts never
    /// steal focus away from the active control/editor.
    pub fn dispatch(
        self: *KeymapStack,
        raw_chord: KeyChord,
        surface: *a11y.ActionSurface,
        inbox: anytype,
    ) DispatchResult {
        const chord = raw_chord.normalized();
        if (!chord.isValid()) return .unhandled;

        const res = self.resolve(chord);
        switch (res) {
            .unhandled => return .unhandled,
            .pending_prefix => |prefix| {
                self.pending_chord = prefix;
                return .{ .pending_prefix = prefix };
            },
            .sequence_cancelled => {
                self.pending_chord = null;
                return .sequence_cancelled;
            },
            .consumed_noop => |ctx| {
                self.pending_chord = null;
                return .{ .consumed_noop = ctx };
            },
            .matched => |m| {
                self.pending_chord = null;
                const prev_focus = surface.focused_action_id;
                const inv = surface.invokeById(m.action_id, .keyboard, inbox) catch |err| switch (err) {
                    error.ActionDisabled => return .{ .action_disabled = m.action_id },
                    error.ActionNotFound => return .{ .action_not_found = m.action_id },
                    error.InboxFull => return .{ .inbox_full = m.action_id },
                };
                if (surface.focused_action_id != prev_focus) {
                    if (prev_focus == 0) {
                        surface.clearFocus();
                    } else {
                        surface.focusById(prev_focus) catch {};
                    }
                }
                return .{ .invoked = inv };
            },
        }
    }

    fn resolveFirstChord(self: *const KeymapStack, chord: KeyChord) ResolveResult {
        var idx = @min(@as(usize, self.context_len), MAX_CONTEXT_DEPTH);
        while (idx > 0) {
            idx -= 1;
            const frame = self.contexts[idx];
            if (frame.tag) |ctx| {
                if (self.resolveFirstInContext(ctx, chord)) |hit| {
                    return hit;
                }
            }
            if (frame.modal_barrier) return .unhandled;
        }
        if (self.resolveFirstInContext(CONTEXT_GLOBAL, chord)) |hit| {
            return hit;
        }
        return .unhandled;
    }

    fn resolveSecondChord(self: *const KeymapStack, first: KeyChord, second: KeyChord) ResolveResult {
        var idx = @min(@as(usize, self.context_len), MAX_CONTEXT_DEPTH);
        while (idx > 0) {
            idx -= 1;
            const frame = self.contexts[idx];
            if (frame.tag) |ctx| {
                if (self.resolveSecondInContext(ctx, first, second)) |hit| {
                    return hit;
                }
                // Respect 1-chord consume bindings in intermediate scopes so a
                // prefix started in an inner scope cannot punch through a
                // shadow/consume barrier to fire a 2-chord binding below it.
                if (self.hasSingleConsumeInContext(ctx, first)) {
                    return .sequence_cancelled;
                }
            }
            if (frame.modal_barrier) return .sequence_cancelled;
        }
        if (self.resolveSecondInContext(CONTEXT_GLOBAL, first, second)) |hit| {
            return hit;
        }
        return .sequence_cancelled;
    }

    fn resolveFirstInContext(self: *const KeymapStack, ctx: ContextTag, chord: KeyChord) ?ResolveResult {
        const count = @min(@as(usize, self.binding_count), MAX_BINDINGS);
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const b = &self.bindings[i];
            if (b.context != ctx) continue;
            if (b.sequence.len == 2 and b.sequence.chords[0].eql(chord)) {
                return .{ .pending_prefix = chord };
            }
            if (b.sequence.len == 1 and b.sequence.chords[0].eql(chord)) {
                if (b.action_id == 0) return .{ .consumed_noop = ctx };
                return .{ .matched = .{ .action_id = b.action_id, .context = ctx } };
            }
        }
        return null;
    }

    fn resolveSecondInContext(
        self: *const KeymapStack,
        ctx: ContextTag,
        first: KeyChord,
        second: KeyChord,
    ) ?ResolveResult {
        const count = @min(@as(usize, self.binding_count), MAX_BINDINGS);
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const b = &self.bindings[i];
            if (b.context != ctx or b.sequence.len != 2) continue;
            if (b.sequence.chords[0].eql(first) and b.sequence.chords[1].eql(second)) {
                if (b.action_id == 0) return .{ .consumed_noop = ctx };
                return .{ .matched = .{ .action_id = b.action_id, .context = ctx } };
            }
        }
        return null;
    }

    fn hasSingleConsumeInContext(self: *const KeymapStack, ctx: ContextTag, first: KeyChord) bool {
        const count = @min(@as(usize, self.binding_count), MAX_BINDINGS);
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const b = &self.bindings[i];
            if (b.context == ctx and b.sequence.len == 1 and b.action_id == 0 and b.sequence.chords[0].eql(first)) {
                return true;
            }
        }
        return false;
    }
};

fn findAliveNodeIndex(arena: *const layout.LayoutArena, node_id: u32) ?u32 {
    if (node_id == 0) return null;
    const order_len = @min(@as(usize, arena.order_len), layout.MAX_NODES);
    for (arena.order_buf[0..order_len]) |idx| {
        if (idx < layout.MAX_NODES and arena.nodes[idx].alive and arena.nodes[idx].id == node_id) {
            return idx;
        }
    }
    var i: u32 = 0;
    while (i < layout.MAX_NODES) : (i += 1) {
        if (arena.nodes[i].alive and arena.nodes[i].id == node_id) return i;
    }
    return null;
}

fn lookupNonGlobalContext(tag_map: []const NodeContextEntry, node_id: u32) ?ContextTag {
    for (tag_map) |entry| {
        if (entry.node_id == node_id and entry.context != CONTEXT_GLOBAL) {
            return entry.context;
        }
    }
    return null;
}

// ============================================================================
// Tests
// ============================================================================

test "KeymapStack dispatches ActionSurface actions without stealing focus and enforces disabled/missing checks" {
    var surface = a11y.ActionSurface.init(1);
    var inbox: a11y.ActionInbox(8) = .{};

    const items = [_]a11y.ActionItem{
        a11y.ActionItem.init(100, "Editor", true, .{ 10, 60, 200, 32 }),
        a11y.ActionItem.init(101, "Save", true, .{ 10, 10, 80, 32 }),
        a11y.ActionItem.init(102, "Publish", false, .{ 100, 10, 80, 32 }),
    };
    surface.publish(&items);
    try surface.focusById(100);

    var km = KeymapStack.init();
    try km.bindSingle(CONTEXT_GLOBAL, platform.MOD_CTRL, .s, 101);
    try km.bindSingle(CONTEXT_GLOBAL, platform.MOD_CTRL, .p, 102);
    try km.bindSingle(CONTEXT_GLOBAL, platform.MOD_CTRL, .d, 999);

    // Enabled action invokes through ActionSurface with .keyboard source and preserves focus on 100.
    switch (km.dispatch(KeyChord.init(platform.MOD_CTRL, .s), &surface, &inbox)) {
        .invoked => |inv| {
            try std.testing.expectEqual(@as(u32, 101), inv.action_id);
            try std.testing.expectEqual(a11y.ActionInvokeSource.keyboard, inv.source);
        },
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(u32, 100), surface.focused_action_id);
    const popped = inbox.popValidated(&surface) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 101), popped.action_id);

    // Disabled action is rejected without enqueuing anything into inbox.
    switch (km.dispatch(KeyChord.init(platform.MOD_CTRL, .p), &surface, &inbox)) {
        .action_disabled => |aid| try std.testing.expectEqual(@as(u32, 102), aid),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expect(inbox.popValidated(&surface) == null);

    // Unpublished action returns action_not_found.
    switch (km.dispatch(KeyChord.init(platform.MOD_CTRL, .d), &surface, &inbox)) {
        .action_not_found => |aid| try std.testing.expectEqual(@as(u32, 999), aid),
        else => return error.TestUnexpectedResult,
    }

    // Unbound chord returns unhandled.
    try std.testing.expectEqual(DispatchResult.unhandled, km.dispatch(KeyChord.init(platform.MOD_ALT, .x), &surface, &inbox));
}

test "KeymapStack shadowed modal scope blocks background and global shortcuts" {
    const CTX_WORKSPACE: ContextTag = 10;
    const CTX_EDITOR: ContextTag = 20;
    const CTX_MODAL: ContextTag = 30;

    var surface = a11y.ActionSurface.init(1);
    var inbox: a11y.ActionInbox(8) = .{};
    surface.publish(&.{
        a11y.ActionItem.init(1, "Global Quit", true, .{ 0, 0, 50, 20 }),
        a11y.ActionItem.init(2, "Workspace Save", true, .{ 0, 20, 50, 20 }),
        a11y.ActionItem.init(3, "Editor Save", true, .{ 0, 40, 50, 20 }),
        a11y.ActionItem.init(4, "Close Modal", true, .{ 0, 60, 50, 20 }),
    });

    var km = KeymapStack.init();
    try km.bindSingle(CONTEXT_GLOBAL, platform.MOD_CTRL, .q, 1);
    try km.bindSingle(CTX_WORKSPACE, platform.MOD_CTRL, .s, 2);
    try km.bindSingle(CTX_EDITOR, platform.MOD_CTRL, .s, 3);
    try km.bindSingle(CTX_MODAL, 0, .escape, 4);

    try km.pushContext(CTX_WORKSPACE, 10);
    try km.pushContext(CTX_EDITOR, 20);

    // Innermost editor context shadows workspace Save.
    switch (km.dispatch(KeyChord.init(platform.MOD_CTRL, .s), &surface, &inbox)) {
        .invoked => |inv| try std.testing.expectEqual(@as(u32, 3), inv.action_id),
        else => return error.TestUnexpectedResult,
    }
    // Global Quit still resolves when no modal barrier is active.
    switch (km.dispatch(KeyChord.init(platform.MOD_CTRL, .q), &surface, &inbox)) {
        .invoked => |inv| try std.testing.expectEqual(@as(u32, 1), inv.action_id),
        else => return error.TestUnexpectedResult,
    }

    // Push modal barrier: background Save and global Quit are now blocked!
    try km.pushModalContext(CTX_MODAL, 30);
    try std.testing.expectEqual(DispatchResult.unhandled, km.dispatch(KeyChord.init(platform.MOD_CTRL, .s), &surface, &inbox));
    try std.testing.expectEqual(DispatchResult.unhandled, km.dispatch(KeyChord.init(platform.MOD_CTRL, .q), &surface, &inbox));
    // Modal's own Escape binding fires cleanly.
    switch (km.dispatch(KeyChord.init(0, .escape), &surface, &inbox)) {
        .invoked => |inv| try std.testing.expectEqual(@as(u32, 4), inv.action_id),
        else => return error.TestUnexpectedResult,
    }

    // Popping modal restores editor + global bindings.
    _ = km.popContext();
    switch (km.dispatch(KeyChord.init(platform.MOD_CTRL, .s), &surface, &inbox)) {
        .invoked => |inv| try std.testing.expectEqual(@as(u32, 3), inv.action_id),
        else => return error.TestUnexpectedResult,
    }
}

test "KeymapStack multi-chord dispatch, cancellation, unbind reset, and consume barrier" {
    const CTX_MID: ContextTag = 50;
    const CTX_EDITOR: ContextTag = 100;
    const CTX_PALETTE: ContextTag = 200;

    var surface = a11y.ActionSurface.init(1);
    var inbox: a11y.ActionInbox(8) = .{};
    surface.publish(&.{
        a11y.ActionItem.init(11, "Save All", true, .{ 0, 0, 50, 20 }),
        a11y.ActionItem.init(12, "Close All", true, .{ 0, 20, 50, 20 }),
    });

    var km = KeymapStack.init();
    const k_chord = KeyChord.init(platform.MOD_CTRL, .k);
    const s_chord = KeyChord.init(platform.MOD_CTRL, .s);
    const w_chord = KeyChord.init(platform.MOD_CTRL, .w);
    try km.bindPair(CONTEXT_GLOBAL, k_chord, w_chord, 12);
    try km.bindConsume(CTX_MID, KeySequence.single(platform.MOD_CTRL, .k));
    try km.bindPair(CTX_EDITOR, k_chord, s_chord, 11);

    // Same-context prefix conflict is explicitly rejected.
    try std.testing.expectError(error.PrefixConflict, km.bindSingle(CTX_EDITOR, platform.MOD_CTRL, .k, 99));

    try km.pushContext(CTX_MID, 1);
    try km.pushContext(CTX_EDITOR, 2);

    // 1. Valid 2-chord dispatch in inner scope: Ctrl+K -> Ctrl+S invokes action 11.
    switch (km.dispatch(k_chord, &surface, &inbox)) {
        .pending_prefix => |p| try std.testing.expect(p.eql(k_chord)),
        else => return error.TestUnexpectedResult,
    }
    switch (km.dispatch(s_chord, &surface, &inbox)) {
        .invoked => |inv| try std.testing.expectEqual(@as(u32, 11), inv.action_id),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expect(km.pending_chord == null);

    // 2. Cross-scope consume barrier in CTX_MID blocks Ctrl+K -> Ctrl+W from leaking to CONTEXT_GLOBAL.
    switch (km.dispatch(k_chord, &surface, &inbox)) {
        .pending_prefix => {},
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(DispatchResult.sequence_cancelled, km.dispatch(w_chord, &surface, &inbox));
    try std.testing.expect(km.pending_chord == null);

    // 3. Unbinding while pending_chord is armed clears pending_chord cleanly.
    switch (km.dispatch(k_chord, &surface, &inbox)) {
        .pending_prefix => {},
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expect(km.unbind(CTX_EDITOR, KeySequence.pair(k_chord, s_chord)));
    try std.testing.expect(km.pending_chord == null);

    // 4. Pushing a new context cancels any stale pending prefix.
    try km.bindPair(CTX_EDITOR, k_chord, s_chord, 11);
    switch (km.dispatch(k_chord, &surface, &inbox)) {
        .pending_prefix => {},
        else => return error.TestUnexpectedResult,
    }
    try km.pushContext(CTX_PALETTE, 3);
    try std.testing.expect(km.pending_chord == null);
    try std.testing.expectEqual(DispatchResult.unhandled, km.dispatch(s_chord, &surface, &inbox));
}

test "KeymapStack syncFromLayout isolates untagged modals and stale background focus" {
    const CTX_ROOT: ContextTag = 1;
    const CTX_PANEL: ContextTag = 2;
    const CTX_DIALOG_INNER: ContextTag = 4;

    const arena = try std.testing.allocator.create(layout.LayoutArena);
    defer std.testing.allocator.destroy(arena);
    arena.initInPlace();

    _ = try arena.upsertNode(10, 0, .{ .width = 800, .height = 600 }, "Root");
    _ = try arena.upsertNode(20, 10, .{ .width = 400, .height = 600 }, "Panel");
    _ = try arena.upsertNode(21, 20, .{ .width = 120, .height = 32, .focusable = true, .role = .button }, "PanelBtn");
    // Node 30 is an UNTAGGED modal container wrapping tagged child 31.
    _ = try arena.upsertNode(30, 10, .{ .width = 300, .height = 200 }, "UntaggedModal");
    _ = try arena.upsertNode(31, 30, .{ .width = 100, .height = 32, .focusable = true, .role = .button }, "DialogBtn");
    arena.computeLayout(800, 600);

    const tag_map = [_]NodeContextEntry{
        .{ .node_id = 10, .context = CTX_ROOT },
        .{ .node_id = 20, .context = CTX_PANEL },
        .{ .node_id = 31, .context = CTX_DIALOG_INNER },
    };

    var km = KeymapStack.init();
    try km.bindSingle(CONTEXT_GLOBAL, platform.MOD_CTRL, .q, 99);
    try km.bindSingle(CTX_ROOT, platform.MOD_CTRL, .s, 100);
    try km.bindSingle(CTX_PANEL, platform.MOD_CTRL, .s, 200);
    try km.bindSingle(CTX_DIALOG_INNER, 0, .escape, 300);

    // 1. Focused inside PanelBtn -> ancestor chain is [CTX_ROOT, CTX_PANEL].
    try km.syncFromLayout(arena, 21, null, &tag_map);
    try std.testing.expectEqual(@as(u8, 2), km.context_len);
    switch (km.resolve(KeyChord.init(platform.MOD_CTRL, .s))) {
        .matched => |m| {
            try std.testing.expectEqual(@as(u32, 200), m.action_id);
            try std.testing.expectEqual(CTX_PANEL, m.context);
        },
        else => return error.TestUnexpectedResult,
    }

    // 2. Untagged modal 30 open with STALE focus still on PanelBtn (21):
    //    Background contexts (CTX_ROOT, CTX_PANEL) and CONTEXT_GLOBAL must ALL be blocked!
    try km.syncFromLayout(arena, 21, 30, &tag_map);
    try std.testing.expectEqual(@as(u8, 1), km.context_len);
    try std.testing.expect(km.contextsSlice()[0].modal_barrier);
    try std.testing.expectEqual(ResolveResult.unhandled, km.resolve(KeyChord.init(platform.MOD_CTRL, .s)));
    try std.testing.expectEqual(ResolveResult.unhandled, km.resolve(KeyChord.init(platform.MOD_CTRL, .q)));

    // 3. Focus moves inside untagged modal 30 onto DialogBtn (31):
    //    DialogBtn's Escape fires, while CTX_ROOT and CONTEXT_GLOBAL stay blocked by modal 30.
    try km.syncFromLayout(arena, 31, 30, &tag_map);
    try std.testing.expectEqual(@as(u8, 2), km.context_len);
    try std.testing.expectEqual(ResolveResult.unhandled, km.resolve(KeyChord.init(platform.MOD_CTRL, .s)));
    try std.testing.expectEqual(ResolveResult.unhandled, km.resolve(KeyChord.init(platform.MOD_CTRL, .q)));
    switch (km.resolve(KeyChord.init(0, .escape))) {
        .matched => |m| try std.testing.expectEqual(@as(u32, 300), m.action_id),
        else => return error.TestUnexpectedResult,
    }
}

test "KeymapStack explicit consume binding, inbox_full, and ReleaseFast bounds safety" {
    const CTX_LOCKED: ContextTag = 50;

    var surface = a11y.ActionSurface.init(1);
    var inbox: a11y.ActionInbox(2) = .{};
    surface.publish(&.{
        a11y.ActionItem.init(1, "Global Save", true, .{ 0, 0, 50, 20 }),
        a11y.ActionItem.init(2, "Other", true, .{ 0, 20, 50, 20 }),
    });

    var km = KeymapStack.init();
    try km.bindSingle(CONTEXT_GLOBAL, platform.MOD_CTRL, .s, 1);
    try km.bindSingle(CONTEXT_GLOBAL, platform.MOD_CTRL, .o, 2);
    try km.bindConsume(CTX_LOCKED, KeySequence.single(platform.MOD_CTRL, .s));

    try km.pushContext(CTX_LOCKED, 50);
    switch (km.dispatch(KeyChord.init(platform.MOD_CTRL, .s), &surface, &inbox)) {
        .consumed_noop => |ctx| try std.testing.expectEqual(CTX_LOCKED, ctx),
        else => return error.TestUnexpectedResult,
    }

    // InboxFull propagates cleanly once inbox capacity (2) is saturated.
    var saw_full = false;
    var pushes: usize = 0;
    while (pushes < 4) : (pushes += 1) {
        switch (km.dispatch(KeyChord.init(platform.MOD_CTRL, .o), &surface, &inbox)) {
            .invoked => {},
            .inbox_full => |aid| {
                try std.testing.expectEqual(@as(u32, 2), aid);
                saw_full = true;
                break;
            },
            else => return error.TestUnexpectedResult,
        }
    }
    try std.testing.expect(saw_full);

    // Unvalidated KeySequence with len > MAX_CHORD_LEN does not OOB in eql.
    const bad_seq: KeySequence = .{ .len = 255 };
    try std.testing.expect(!bad_seq.eql(bad_seq));

    // Invalid context / sequence guards.
    try std.testing.expectError(error.InvalidContext, km.pushContext(CONTEXT_GLOBAL, 1));
    try std.testing.expectError(error.InvalidSequence, km.bindSingle(CONTEXT_GLOBAL, 0, .none, 1));
}

test "KeymapStack modal overflow fails closed and clears pending prefix" {
    const CTX_MODAL: ContextTag = 900;
    var surface = a11y.ActionSurface.init(1);
    var inbox: a11y.ActionInbox(8) = .{};
    surface.publish(&.{
        a11y.ActionItem.init(1, "Global Close All", true, .{ 0, 0, 50, 20 }),
        a11y.ActionItem.init(2, "Modal Escape", true, .{ 0, 20, 50, 20 }),
    });

    const k_chord = KeyChord.init(platform.MOD_CTRL, .k);
    const w_chord = KeyChord.init(platform.MOD_CTRL, .w);

    var km = KeymapStack.init();
    try km.bindPair(CONTEXT_GLOBAL, k_chord, w_chord, 1);
    try km.bindSingle(CTX_MODAL, 0, .escape, 2);

    // 1. syncFromLayout with a modal having 16 tagged descendants overflows MAX_CONTEXT_DEPTH
    //    but MUST still clear pending_chord and install the modal barrier fail-closed.
    const arena = try std.testing.allocator.create(layout.LayoutArena);
    defer std.testing.allocator.destroy(arena);
    arena.initInPlace();

    var tag_map: [MAX_CONTEXT_DEPTH + 1]NodeContextEntry = undefined;
    _ = try arena.upsertNode(100, 0, .{ .width = 400, .height = 400 }, "Modal");
    tag_map[0] = .{ .node_id = 100, .context = CTX_MODAL };
    var parent_id: u32 = 100;
    var depth: usize = 0;
    while (depth < MAX_CONTEXT_DEPTH) : (depth += 1) {
        const nid: u32 = @intCast(101 + depth);
        _ = try arena.upsertNode(nid, parent_id, .{ .width = 100, .height = 20 }, "Child");
        tag_map[depth + 1] = .{ .node_id = nid, .context = @intCast(200 + depth) };
        parent_id = nid;
    }
    arena.computeLayout(400, 400);

    // Arm global Ctrl+K prefix before opening the overflowing modal.
    switch (km.dispatch(k_chord, &surface, &inbox)) {
        .pending_prefix => {},
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectError(error.ContextStackFull, km.syncFromLayout(arena, parent_id, 100, &tag_map));
    try std.testing.expect(km.pending_chord == null);
    try std.testing.expect(km.contextsSlice()[0].modal_barrier);
    // Global Ctrl+W must NOT fire through the modal barrier.
    try std.testing.expectEqual(DispatchResult.unhandled, km.dispatch(w_chord, &surface, &inbox));
    // Modal Escape still works.
    switch (km.dispatch(KeyChord.init(0, .escape), &surface, &inbox)) {
        .invoked => |inv| try std.testing.expectEqual(@as(u32, 2), inv.action_id),
        else => return error.TestUnexpectedResult,
    }

    // 2. pushModalContext / pushModalBarrier on a full stack also fail closed.
    km.clearContexts();
    var c: usize = 0;
    while (c < MAX_CONTEXT_DEPTH) : (c += 1) {
        try km.pushContext(@intCast(300 + c), @intCast(300 + c));
    }
    switch (km.dispatch(k_chord, &surface, &inbox)) {
        .pending_prefix => {},
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectError(error.ContextStackFull, km.pushModalBarrier(999));
    try std.testing.expect(km.pending_chord == null);
    try std.testing.expectEqual(@as(u8, 1), km.context_len);
    try std.testing.expect(km.contextsSlice()[0].modal_barrier);
    try std.testing.expectEqual(DispatchResult.unhandled, km.dispatch(w_chord, &surface, &inbox));
}

test "KeymapStack syncFromLayout finds focused node in sparse layout slots before computeLayout" {
    const CTX_PANEL: ContextTag = 77;
    const arena = try std.testing.allocator.create(layout.LayoutArena);
    defer std.testing.allocator.destroy(arena);
    arena.initInPlace();

    // Populate slots 0, 1, 2, then remove slot 1 without calling computeLayout.
    _ = try arena.upsertNode(10, 0, .{ .width = 800, .height = 600 }, "Root");
    _ = try arena.upsertNode(20, 10, .{ .width = 200, .height = 200 }, "Removed");
    _ = try arena.upsertNode(30, 10, .{ .width = 200, .height = 200, .focusable = true, .role = .button }, "SparseTarget");
    try std.testing.expect(arena.removeSubtree(20));
    // Deliberately skip arena.computeLayout(800, 600); node_count is 2 while node 30 sits at slot index 2.

    const tag_map = [_]NodeContextEntry{
        .{ .node_id = 30, .context = CTX_PANEL },
    };

    var km = KeymapStack.init();
    try km.bindSingle(CONTEXT_GLOBAL, platform.MOD_CTRL, .w, 1);
    try km.bindConsume(CTX_PANEL, KeySequence.single(platform.MOD_CTRL, .w));

    try km.syncFromLayout(arena, 30, null, &tag_map);
    try std.testing.expectEqual(@as(u8, 1), km.context_len);
    switch (km.resolve(KeyChord.init(platform.MOD_CTRL, .w))) {
        .consumed_noop => |ctx| try std.testing.expectEqual(CTX_PANEL, ctx),
        else => return error.TestUnexpectedResult,
    }
}
