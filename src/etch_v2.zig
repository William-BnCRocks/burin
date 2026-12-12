const std = @import("std");
const assert = std.debug.assert;
const protocol = @import("protocol.zig");
const a11y = @import("a11y.zig");
const layout = @import("layout.zig");

pub const MULTIPLEX_MAGIC: u32 = 0x32565445; // "ETV2" in little-endian wire order
pub const MULTIPLEX_VERSION: u16 = 2;
pub const MAX_SURFACE_NODES: usize = 32;
pub const MAX_RETAINED_SNAPSHOTS: usize = 8;
pub const MAX_LATCHED_GESTURES: usize = 16;
pub const RELIABLE_INPUT_CAP: usize = 64;
pub const MAX_NODE_LABEL: usize = 64;
pub const MAX_MULTIPLEX_PAYLOAD_LEN: usize = 16 * 1024 * 1024; // 16 MiB bounded frame payload cap

pub const MAX_EXPLICIT_SURFACE_INCARNATION: u64 = std.math.maxInt(u64) - (1 << 32);

var global_surface_incarnation_lock: std.atomic.Value(u32) = .init(0);
var global_surface_incarnation: u64 = 1;

pub fn nextSurfaceIncarnation() u64 {
    while (global_surface_incarnation_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
    defer global_surface_incarnation_lock.store(0, .release);
    const cur = global_surface_incarnation;
    if (cur >= std.math.maxInt(u64)) @panic("surface incarnation exhausted");
    const safe_cur: u64 = if (cur == 0) 1 else cur;
    global_surface_incarnation = safe_cur + 1;
    return safe_cur;
}

fn claimExplicitSurfaceIncarnation(inc: u64) error{InvalidIncarnation}!void {
    if (inc == 0 or inc > MAX_EXPLICIT_SURFACE_INCARNATION) return error.InvalidIncarnation;
    while (global_surface_incarnation_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
    defer global_surface_incarnation_lock.store(0, .release);
    const cur = global_surface_incarnation;
    const safe_cur: u64 = if (cur == 0) 1 else cur;
    if (inc < safe_cur) return error.InvalidIncarnation;
    global_surface_incarnation = inc + 1;
}

fn advanceGlobalIncarnationPast(inc: u64) void {
    if (inc >= std.math.maxInt(u64)) @panic("surface incarnation exhausted");
    const desired: u64 = inc + 1;
    while (global_surface_incarnation_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
    defer global_surface_incarnation_lock.store(0, .release);
    if (global_surface_incarnation < desired) {
        global_surface_incarnation = desired;
    }
}

/// Explicit per-surface and per-node action capability bitmask.
/// Distinguishes 2D UI / accessibility actions from 3D scene / interactive editing actions
/// so viewers and agents never confuse a pickable 3D prop with an invokable UI button.
pub const ActionCapabilities = packed struct(u16) {
    // UI & accessibility actions
    invoke: bool = false,
    toggle: bool = false,
    focus: bool = false,
    set_value: bool = false,
    scroll: bool = false,
    navigate: bool = false,

    // 3D scene & interactive editing actions
    pick: bool = false,
    select: bool = false,
    inspect: bool = false,
    transform: bool = false,

    _reserved: u6 = 0,

    pub fn uiButton() ActionCapabilities {
        return .{ .invoke = true, .focus = true };
    }

    pub fn uiToggle() ActionCapabilities {
        return .{ .invoke = true, .toggle = true, .focus = true };
    }

    pub fn uiLink() ActionCapabilities {
        return .{ .invoke = true, .navigate = true, .focus = true };
    }

    pub fn uiInput() ActionCapabilities {
        return .{ .focus = true, .set_value = true };
    }

    pub fn sceneProp() ActionCapabilities {
        return .{ .pick = true, .select = true, .inspect = true, .transform = true };
    }

    pub fn toU16(self: ActionCapabilities) u16 {
        return @bitCast(self);
    }

    pub fn fromU16(raw: u16) ActionCapabilities {
        var caps: ActionCapabilities = @bitCast(raw);
        caps._reserved = 0;
        return caps;
    }

    pub fn supports(self: ActionCapabilities, kind: SemanticActionKind) bool {
        return switch (kind) {
            .invoke => self.invoke,
            .toggle => self.toggle,
            .focus => self.focus,
            .set_value => self.set_value,
            .scroll => self.scroll,
            .navigate => self.navigate,
            .pick => self.pick,
            .select => self.select,
            .inspect => self.inspect,
            .transform => self.transform,
        };
    }

    pub fn merge(a: ActionCapabilities, b: ActionCapabilities) ActionCapabilities {
        return fromU16(a.toU16() | b.toU16());
    }
};

pub const SemanticActionKind = enum(u8) {
    invoke = 0,
    toggle = 1,
    focus = 2,
    set_value = 3,
    scroll = 4,
    navigate = 5,
    pick = 6,
    select = 7,
    inspect = 8,
    transform = 9,
};

pub const TrackKind = enum(u8) {
    native_patch = 0,
    etch_gpu = 1,
    media_frame = 2,
    semantic_snapshot = 3,
    reliable_input = 4,
};

pub const PresentationMode = enum(u8) {
    native_patch = 0,
    etch_gpu = 1,
    media_frame = 2,
};

/// 4-part frame identity tuple stamped on every presented frame and semantic snapshot.
pub const FrameIdentity = extern struct {
    surface_incarnation: u64 = 0,
    presentation_frame_id: u64 = 0,
    hit_test_snapshot_id: u64 = 0,
    action_gen: u64 = 0,
};

/// Fixed 64-byte multiplexed wire envelope carrying independently versioned Presentation,
/// Semantic, and Reliable Input tracks over an in-process ring or network transport.
pub const MultiplexHeader = extern struct {
    magic: u32 = MULTIPLEX_MAGIC,
    version: u16 = MULTIPLEX_VERSION,
    track: u8 = @backingInt(TrackKind.reliable_input),
    flags: u8 = 0,
    surface_id: u32 = 0,
    payload_len: u32 = 0,
    payload_crc32: u32 = 0,
    reserved: u32 = 0,
    frame: FrameIdentity = .{},
    seq: u64 = 0,

    pub const FLAG_DROPPABLE: u8 = 1 << 0;
    pub const FLAG_RELIABLE: u8 = 1 << 1;
    pub const KNOWN_FLAGS_MASK: u8 = FLAG_DROPPABLE | FLAG_RELIABLE;

    pub fn expectedFlagsForTrack(track: TrackKind) u8 {
        return if (track == .media_frame) FLAG_DROPPABLE else FLAG_RELIABLE;
    }

    /// Computes CRC-32 over all 64 header bytes (with the `payload_crc32` field at bytes 16..20
    /// zeroed) followed by `payload`, protecting both header/frame-identity metadata and payload bytes.
    pub fn computeCrc32(header_bytes: *const [64]u8, payload: []const u8) u32 {
        var masked: [64]u8 = header_bytes.*;
        @memset(masked[16..20], 0);
        var hasher = std.hash.Crc32.init();
        hasher.update(&masked);
        hasher.update(payload);
        return hasher.final();
    }

    pub fn init(
        track: TrackKind,
        surface_id: u32,
        frame: FrameIdentity,
        seq: u64,
        payload: []const u8,
    ) error{PayloadTooLarge}!MultiplexHeader {
        if (payload.len > MAX_MULTIPLEX_PAYLOAD_LEN) return error.PayloadTooLarge;
        var hdr: MultiplexHeader = .{
            .track = @backingInt(track),
            .flags = expectedFlagsForTrack(track),
            .surface_id = surface_id,
            .payload_len = @intCast(payload.len),
            .payload_crc32 = 0,
            .reserved = 0,
            .frame = frame,
            .seq = seq,
        };
        const raw = hdr.toBytes();
        hdr.payload_crc32 = computeCrc32(&raw, payload);
        return hdr;
    }

    pub fn toBytes(self: MultiplexHeader) [64]u8 {
        var out: [64]u8 = @splat(0);
        std.mem.writeInt(u32, out[0..4], self.magic, .little);
        std.mem.writeInt(u16, out[4..6], self.version, .little);
        out[6] = self.track;
        out[7] = self.flags;
        std.mem.writeInt(u32, out[8..12], self.surface_id, .little);
        std.mem.writeInt(u32, out[12..16], self.payload_len, .little);
        std.mem.writeInt(u32, out[16..20], self.payload_crc32, .little);
        std.mem.writeInt(u32, out[20..24], self.reserved, .little);
        std.mem.writeInt(u64, out[24..32], self.frame.surface_incarnation, .little);
        std.mem.writeInt(u64, out[32..40], self.frame.presentation_frame_id, .little);
        std.mem.writeInt(u64, out[40..48], self.frame.hit_test_snapshot_id, .little);
        std.mem.writeInt(u64, out[48..56], self.frame.action_gen, .little);
        std.mem.writeInt(u64, out[56..64], self.seq, .little);
        return out;
    }

    /// Validates the 64-byte header prefix before allocating or reading `payload_len` payload bytes.
    /// Rejects invalid magic/version/track, unknown or track-contradicting flags, nonzero `reserved`,
    /// and `payload_len > MAX_MULTIPLEX_PAYLOAD_LEN`.
    pub fn decodeHeader(bytes: *const [64]u8) error{
        InvalidMagic,
        UnsupportedVersion,
        InvalidTrack,
        InvalidFlags,
        NonZeroReserved,
        PayloadTooLarge,
    }!MultiplexHeader {
        const magic = std.mem.readInt(u32, bytes[0..4], .little);
        if (magic != MULTIPLEX_MAGIC) return error.InvalidMagic;
        const version = std.mem.readInt(u16, bytes[4..6], .little);
        if (version != MULTIPLEX_VERSION) return error.UnsupportedVersion;
        const track_kind = std.enums.fromInt(TrackKind, bytes[6]) orelse return error.InvalidTrack;
        const flags = bytes[7];
        if ((flags & ~KNOWN_FLAGS_MASK) != 0 or flags != expectedFlagsForTrack(track_kind)) {
            return error.InvalidFlags;
        }
        const reserved = std.mem.readInt(u32, bytes[20..24], .little);
        if (reserved != 0) return error.NonZeroReserved;
        const payload_len = std.mem.readInt(u32, bytes[12..16], .little);
        if (payload_len > MAX_MULTIPLEX_PAYLOAD_LEN) return error.PayloadTooLarge;

        return .{
            .magic = magic,
            .version = version,
            .track = bytes[6],
            .flags = flags,
            .surface_id = std.mem.readInt(u32, bytes[8..12], .little),
            .payload_len = payload_len,
            .payload_crc32 = std.mem.readInt(u32, bytes[16..20], .little),
            .reserved = reserved,
            .frame = .{
                .surface_incarnation = std.mem.readInt(u64, bytes[24..32], .little),
                .presentation_frame_id = std.mem.readInt(u64, bytes[32..40], .little),
                .hit_test_snapshot_id = std.mem.readInt(u64, bytes[40..48], .little),
                .action_gen = std.mem.readInt(u64, bytes[48..56], .little),
            },
            .seq = std.mem.readInt(u64, bytes[56..64], .little),
        };
    }

    pub fn fromBytes(bytes: *const [64]u8, payload: []const u8) error{
        InvalidMagic,
        UnsupportedVersion,
        InvalidTrack,
        InvalidFlags,
        NonZeroReserved,
        PayloadTooLarge,
        PayloadLengthMismatch,
        ChecksumMismatch,
    }!MultiplexHeader {
        const hdr = try decodeHeader(bytes);
        if (payload.len != hdr.payload_len) return error.PayloadLengthMismatch;
        if (computeCrc32(bytes, payload) != hdr.payload_crc32) return error.ChecksumMismatch;
        return hdr;
    }
};

/// Semantic node wrapper unifying `etch_v2` capability-typed nodes with `src/a11y.zig`'s `ActionItem`.
pub const SemanticNode = struct {
    node_id: u32 = 0,
    node_incarnation: u64 = 0,
    capabilities: ActionCapabilities = .{},
    enabled: bool = true,
    focused: bool = false,
    checked: bool = false,
    hit_edges: layout.HitEdges = .inclusive,
    rect: [4]f32 = .{ 0, 0, 0, 0 },
    label_len: u8 = 0,
    label: [MAX_NODE_LABEL]u8 = @splat(0),

    pub fn init(
        node_id: u32,
        label_text: []const u8,
        capabilities: ActionCapabilities,
        enabled: bool,
        rect: [4]f32,
    ) SemanticNode {
        const item = a11y.ActionItem.initWithCaps(node_id, label_text, capabilities.toU16(), enabled, rect);
        return fromActionItem(item);
    }

    pub fn withIncarnation(self: SemanticNode, node_incarnation: u64) SemanticNode {
        var out = self;
        out.node_incarnation = node_incarnation;
        return out;
    }

    pub fn toActionItem(self: SemanticNode) a11y.ActionItem {
        var item = a11y.ActionItem.initWithCaps(
            self.node_id,
            self.label[0..@min(@as(usize, self.label_len), MAX_NODE_LABEL)],
            self.capabilities.toU16(),
            self.enabled,
            self.rect,
        );
        item.node_incarnation = self.node_incarnation;
        item.focused = self.focused;
        item.checked = self.checked;
        item.hit_edges = self.hit_edges;
        return item;
    }

    pub fn fromActionItem(item: a11y.ActionItem) SemanticNode {
        return .{
            .node_id = item.action_id,
            .node_incarnation = item.node_incarnation,
            .capabilities = ActionCapabilities.fromU16(item.capabilities_mask),
            .enabled = item.enabled,
            .focused = item.focused,
            .checked = item.checked,
            .hit_edges = item.hit_edges,
            .rect = item.rect,
            .label_len = item.label_len,
            .label = item.label,
        };
    }

    pub fn containsPoint(self: *const SemanticNode, x: f32, y: f32) bool {
        return self.hit_edges.contains(self.rect, x, y);
    }
};

/// Retained hit-test snapshot backed directly by `a11y.ActionItem` entries from `a11y.ActionSurface`,
/// tracking the range of `presentation_frame_id`s referencing this snapshot and per-node incarnations.
pub const HitTestSnapshot = struct {
    valid: bool = false,
    frame: FrameIdentity = .{},
    last_presentation_frame_id: u64 = 0,
    item_count: usize = 0,
    items: [MAX_SURFACE_NODES]a11y.ActionItem = @splat(.{}),
    node_incarnations: [MAX_SURFACE_NODES]u64 = @splat(0),

    pub fn hitTestTopmostIndex(self: *const HitTestSnapshot, x: f32, y: f32) ?usize {
        var i: usize = self.item_count;
        while (i > 0) {
            i -= 1;
            if (self.items[i].containsPoint(x, y)) {
                return i;
            }
        }
        return null;
    }

    pub fn hitTestTopmost(self: *const HitTestSnapshot, x: f32, y: f32) ?*const a11y.ActionItem {
        const idx = self.hitTestTopmostIndex(x, y) orelse return null;
        return &self.items[idx];
    }

    pub fn matchesLiveSurface(self: *const HitTestSnapshot, surface: *const a11y.ActionSurface) bool {
        const live_count: usize = @intCast(surface.count);
        if (!self.valid or surface.truncated or live_count > MAX_SURFACE_NODES or self.item_count != live_count) return false;
        for (0..live_count) |i| {
            const a = &self.items[i];
            const b = &surface.items[i];
            if (a.action_id != b.action_id or
                a.node_incarnation != b.node_incarnation or
                a.enabled != b.enabled or
                a.capabilities_mask != b.capabilities_mask or
                a.hit_edges != b.hit_edges or
                a.rect[0] != b.rect[0] or
                a.rect[1] != b.rect[1] or
                a.rect[2] != b.rect[2] or
                a.rect[3] != b.rect[3])
            {
                return false;
            }
        }
        return true;
    }
};

pub const ActionStatus = enum(u8) {
    accepted = 0,
    expired_frame = 1,
    stale_generation = 2,
    stale_incarnation = 3,
    unsupported_action = 4,
    target_disabled = 5,
    target_not_found = 6,
};

pub const ActionOutcome = struct {
    status: ActionStatus = .target_not_found,
    resolved_node_id: u32 = 0,
    latest_frame: FrameIdentity = .{},
};

pub const GestureLatchStatus = enum(u8) {
    accepted = 0,
    stale_incarnation = 1,
    expired_frame = 2,
    not_latched = 3,
    already_latched = 4,
    capacity_full = 5,
    target_not_found = 6,
    target_stale = 7,
};

pub const LatchedGesture = struct {
    active: bool = false,
    gesture_id: u64 = 0,
    surface_incarnation: u64 = 0,
    origin_frame_id: u64 = 0,
    target_node_id: u32 = 0,
    target_node_incarnation: u64 = 0,
};

pub const GestureOutcome = struct {
    status: GestureLatchStatus = .not_latched,
    gesture_id: u64 = 0,
    target_node_id: u32 = 0,
    latest_frame: FrameIdentity = .{},
};

pub const MediaFrameSlot = struct {
    valid: bool = false,
    frame: FrameIdentity = .{},
    width: u32 = 0,
    height: u32 = 0,
    payload_hash: u64 = 0,
};

/// Dual-Track Etch v2 surface coordinator built directly on `src/a11y.zig`'s `ActionSurface`.
/// Decouples ordered reliable input from droppable latest-wins media frames, retains bounded
/// hit-test snapshots by `presentation_frame_id`, and enforces explicit capability and
/// stale-generation / expired-frame checks with zero silent coordinate fallback.
pub const DualTrackSurface = struct {
    surface_id: u32 = 1,
    surface_capabilities: ActionCapabilities = .{},
    presentation_mode: PresentationMode = .media_frame,
    frame: FrameIdentity = .{},

    /// Authoritative live semantic surface shared with Windows UIA, keyboard nav, and `src/c_api.zig`.
    action_surface: a11y.ActionSurface = a11y.ActionSurface.init(1),

    snapshots: [MAX_RETAINED_SNAPSHOTS]HitTestSnapshot = @splat(.{}),
    snapshot_write_cursor: usize = 0,
    last_retained_snapshot_slot: usize = 0,
    has_retained_snapshot: bool = false,
    next_hit_test_snapshot_id: u64 = 1,

    // Latest-wins droppable media channel
    pending_media: MediaFrameSlot = .{},
    dropped_media_frames: u64 = 0,

    // Ordered reliable input channel (never drops key_up or reorders inputs)
    input_ring: [RELIABLE_INPUT_CAP]protocol.Command = @splat(.{}),
    input_head: usize = 0,
    input_tail: usize = 0,
    next_wire_seq: u64 = 1,

    latched_gestures: [MAX_LATCHED_GESTURES]LatchedGesture = @splat(.{}),
    latched_gesture_count: usize = 0,

    /// Initializes a `DualTrackSurface` with a fresh, globally monotonic `surface_incarnation`
    /// allocated outside the struct's lifetime so destroying and re-creating a surface for the
    /// same `surface_id` never restarts `surface_incarnation` at `1`.
    pub fn init(surface_id: u32, surface_capabilities: ActionCapabilities, mode: PresentationMode) DualTrackSurface {
        var out: DualTrackSurface = undefined;
        out.initInPlace(surface_id, surface_capabilities, mode);
        return out;
    }

    /// Initializes a caller-allocated (possibly undefined) `DualTrackSurface` in place
    /// without materializing the full struct on the stack.
    pub fn initInPlace(self: *DualTrackSurface, surface_id: u32, surface_capabilities: ActionCapabilities, mode: PresentationMode) void {
        const sid = if (surface_id != 0) surface_id else 1;
        const inc = nextSurfaceIncarnation();
        self.surface_id = sid;
        self.surface_capabilities = surface_capabilities;
        self.presentation_mode = mode;
        self.frame = .{
            .surface_incarnation = inc,
            .presentation_frame_id = 0,
            .hit_test_snapshot_id = 0,
            .action_gen = 0,
        };
        self.action_surface.initInPlace(sid);
        for (&self.snapshots) |*sn| sn.* = .{};
        self.snapshot_write_cursor = 0;
        self.last_retained_snapshot_slot = 0;
        self.has_retained_snapshot = false;
        self.next_hit_test_snapshot_id = 1;
        self.pending_media = .{};
        self.dropped_media_frames = 0;
        for (&self.input_ring) |*cmd| cmd.* = .{};
        self.input_head = 0;
        self.input_tail = 0;
        self.next_wire_seq = 1;
        self.clearLatchedGestures();
    }

    /// Initializes a `DualTrackSurface` with an explicit caller-supplied `surface_incarnation`
    /// (`1 <= surface_incarnation <= MAX_EXPLICIT_SURFACE_INCARNATION`, or `0` to allocate from
    /// the global monotonic counter). Atomically claims explicit incarnations in the same
    /// monotonic domain as automatic ones, rejecting already-issued or out-of-range values
    /// with `error.InvalidIncarnation`.
    pub fn initWithIncarnation(
        surface_id: u32,
        surface_capabilities: ActionCapabilities,
        mode: PresentationMode,
        surface_incarnation: u64,
    ) error{InvalidIncarnation}!DualTrackSurface {
        var out: DualTrackSurface = undefined;
        try out.initWithIncarnationInPlace(surface_id, surface_capabilities, mode, surface_incarnation);
        return out;
    }

    pub fn initWithIncarnationInPlace(
        self: *DualTrackSurface,
        surface_id: u32,
        surface_capabilities: ActionCapabilities,
        mode: PresentationMode,
        surface_incarnation: u64,
    ) error{InvalidIncarnation}!void {
        if (surface_incarnation > MAX_EXPLICIT_SURFACE_INCARNATION) return error.InvalidIncarnation;
        const sid = if (surface_id != 0) surface_id else 1;
        const inc: u64 = if (surface_incarnation != 0) blk: {
            try claimExplicitSurfaceIncarnation(surface_incarnation);
            break :blk surface_incarnation;
        } else nextSurfaceIncarnation();
        self.surface_id = sid;
        self.surface_capabilities = surface_capabilities;
        self.presentation_mode = mode;
        self.frame = .{
            .surface_incarnation = inc,
            .presentation_frame_id = 0,
            .hit_test_snapshot_id = 0,
            .action_gen = 0,
        };
        self.action_surface.initInPlace(sid);
        for (&self.snapshots) |*sn| sn.* = .{};
        self.snapshot_write_cursor = 0;
        self.last_retained_snapshot_slot = 0;
        self.has_retained_snapshot = false;
        self.next_hit_test_snapshot_id = 1;
        self.pending_media = .{};
        self.dropped_media_frames = 0;
        for (&self.input_ring) |*cmd| cmd.* = .{};
        self.input_head = 0;
        self.input_tail = 0;
        self.next_wire_seq = 1;
        self.clearLatchedGestures();
    }

    /// Simulates destroying and recreating a surface reusing the same `surface_id`.
    /// Bumps `surface_incarnation` monotonically (syncing with the process-wide incarnation allocator)
    /// and clears retained snapshots and unread media frames so stale frames from the previous
    /// incarnation can never match, while preserving any unread commands in the ordered reliable
    /// input ring so queued `key_up` releases are never silently dropped.
    pub fn recreate(self: *DualTrackSurface) void {
        if (self.frame.surface_incarnation >= std.math.maxInt(u64)) @panic("surface incarnation exhausted");
        const allocated = nextSurfaceIncarnation();
        const min_next: u64 = self.frame.surface_incarnation + 1;
        const next_inc: u64 = @max(min_next, allocated);
        advanceGlobalIncarnationPast(next_inc);
        assert(next_inc > self.frame.surface_incarnation);
        self.frame.surface_incarnation = next_inc;
        self.frame.presentation_frame_id = 0;
        self.frame.hit_test_snapshot_id = 0;
        self.next_hit_test_snapshot_id = 1;
        self.action_surface.reset();
        self.frame.action_gen = self.action_surface.generation;
        for (&self.snapshots) |*s| s.valid = false;
        self.snapshot_write_cursor = 0;
        self.last_retained_snapshot_slot = 0;
        self.has_retained_snapshot = false;
        self.pending_media.valid = false;
        self.clearLatchedGestures();
    }

    fn currentFrame(self: *const DualTrackSurface) FrameIdentity {
        var f = self.frame;
        f.action_gen = self.action_surface.generation;
        return f;
    }

    pub fn findLiveItem(self: *const DualTrackSurface, node_id: u32) ?*const a11y.ActionItem {
        return self.action_surface.findById(node_id);
    }

    /// Publishes live `a11y.ActionItem` descriptors directly into the underlying `ActionSurface`
    /// (which tracks per-node incarnations and bumps `generation` on structural/node-replacement changes)
    /// and synchronizes `frame.action_gen`.
    pub fn publishActionItems(self: *DualTrackSurface, items: []const a11y.ActionItem) void {
        self.action_surface.publish(items);
        self.frame.action_gen = self.action_surface.generation;
    }

    /// Populates the underlying `ActionSurface` from an `A11ySnapshot` (preserving role-specific
    /// toggle/navigate/focus capabilities) and synchronizes `frame.action_gen`.
    pub fn captureFromSnapshot(self: *DualTrackSurface, snap: *const a11y.A11ySnapshot) void {
        self.action_surface.captureFromSnapshot(snap);
        self.frame.action_gen = self.action_surface.generation;
    }

    /// Populates the underlying `ActionSurface` from a `LayoutArena` (preserving role-specific
    /// toggle/navigate/focus capabilities) and synchronizes `frame.action_gen`.
    pub fn captureFromArena(self: *DualTrackSurface, arena: *const layout.LayoutArena) void {
        self.action_surface.captureFromArena(arena);
        self.frame.action_gen = self.action_surface.generation;
    }

    /// Publishes capability-typed `SemanticNode` descriptors into the underlying `ActionSurface`.
    /// Advances `action_gen` only when the ordered `(node_id, enabled, capabilities)` set changes;
    /// scrolling or panning geometry updates keep `action_gen` stable and preserve focus.
    pub fn publishSemantic(self: *DualTrackSurface, new_nodes: []const SemanticNode) void {
        var items: [MAX_SURFACE_NODES]a11y.ActionItem = @splat(.{});
        var count: usize = 0;
        var dropped: u32 = 0;
        nodes: for (new_nodes, 0..) |*raw, i| {
            if (raw.node_id == 0) continue;
            for (items[0..count]) |*existing| {
                if (existing.action_id == raw.node_id) continue :nodes;
            }
            if (count == items.len) {
                // Match ActionSurface.publish's distinct-ID drop count.
                for (new_nodes[MAX_SURFACE_NODES..i]) |*prior| {
                    if (prior.node_id == raw.node_id) continue :nodes;
                }
                dropped +|= 1;
                continue;
            }
            items[count] = raw.toActionItem();
            count += 1;
        }
        self.publishActionItems(items[0..count]);
        if (dropped != 0) {
            self.action_surface.truncated = true;
            self.action_surface.dropped_count +|= dropped;
        }
    }

    /// Presents a new visual frame. Overwrites any unread media frame (counting it as dropped)
    /// and optionally retains a hit-test snapshot of `action_surface` bound to the new `presentation_frame_id`.
    /// When `retain_hit_test_snapshot` is `false`, extends the active retained snapshot for this
    /// surface incarnation to cover the new `presentation_frame_id` only if that snapshot is still
    /// valid in the ring and its ordered hit-test state (`matchesLiveSurface`: action IDs, node
    /// incarnations, rects, and edge rules) still matches `self.action_surface`; otherwise (when no snapshot
    /// has been retained yet, or after scrolling/layout/node changes), sets `hit_test_snapshot_id = 0`
    /// so spatial clicks referencing the non-retained `presentation_frame_id` return `.expired_frame`.
    pub fn presentFrame(
        self: *DualTrackSurface,
        width: u32,
        height: u32,
        payload_hash: u64,
        retain_hit_test_snapshot: bool,
    ) FrameIdentity {
        self.frame.action_gen = self.action_surface.generation;
        self.frame.presentation_frame_id += 1;
        const live_count: usize = @intCast(self.action_surface.count);
        if (retain_hit_test_snapshot and !self.action_surface.truncated and live_count <= MAX_SURFACE_NODES) {
            self.frame.hit_test_snapshot_id = self.next_hit_test_snapshot_id;
            self.next_hit_test_snapshot_id +|= 1;
            const slot = self.snapshot_write_cursor;
            const snap = &self.snapshots[slot];
            snap.valid = true;
            snap.frame = self.frame;
            snap.last_presentation_frame_id = self.frame.presentation_frame_id;
            snap.item_count = live_count;
            for (0..live_count) |i| {
                snap.items[i] = self.action_surface.items[i];
                snap.node_incarnations[i] = self.action_surface.items[i].node_incarnation;
            }
            self.last_retained_snapshot_slot = slot;
            self.has_retained_snapshot = true;
            self.snapshot_write_cursor = (slot + 1) % MAX_RETAINED_SNAPSHOTS;
        } else if (retain_hit_test_snapshot) {
            // A missing topmost control could expose an occluded target.
            self.frame.hit_test_snapshot_id = 0;
        } else if (self.has_retained_snapshot) {
            const snap = &self.snapshots[self.last_retained_snapshot_slot];
            if (snap.valid and
                snap.frame.surface_incarnation == self.frame.surface_incarnation and
                snap.frame.hit_test_snapshot_id == self.frame.hit_test_snapshot_id and
                snap.matchesLiveSurface(&self.action_surface))
            {
                snap.last_presentation_frame_id = self.frame.presentation_frame_id;
            } else {
                self.frame.hit_test_snapshot_id = 0;
            }
        } else {
            self.frame.hit_test_snapshot_id = 0;
        }
        if (self.pending_media.valid) {
            self.dropped_media_frames += 1;
        }
        self.pending_media = .{
            .valid = true,
            .frame = self.frame,
            .width = width,
            .height = height,
            .payload_hash = payload_hash,
        };
        return self.frame;
    }

    /// Consumes the latest unread media frame (latest-wins).
    pub fn consumeLatestMediaFrame(self: *DualTrackSurface) ?MediaFrameSlot {
        if (!self.pending_media.valid) return null;
        const out = self.pending_media;
        self.pending_media.valid = false;
        return out;
    }

    /// Enqueues a reliable input command on the ordered channel. Never silently drops.
    pub fn enqueueReliableInput(self: *DualTrackSurface, cmd: protocol.Command) error{InputQueueFull}!void {
        if ((self.input_head -% self.input_tail) >= RELIABLE_INPUT_CAP) {
            return error.InputQueueFull;
        }
        self.input_ring[self.input_head % RELIABLE_INPUT_CAP] = cmd;
        self.input_head +%= 1;
    }

    pub fn popReliableInput(self: *DualTrackSurface) ?protocol.Command {
        if (self.input_tail == self.input_head) return null;
        const cmd = self.input_ring[self.input_tail % RELIABLE_INPUT_CAP];
        self.input_tail +%= 1;
        return cmd;
    }

    pub fn findRetainedSnapshot(self: *const DualTrackSurface, presentation_frame_id: u64) ?*const HitTestSnapshot {
        if (presentation_frame_id == 0) return null;
        for (&self.snapshots) |*s| {
            if (s.valid and
                s.frame.surface_incarnation == self.frame.surface_incarnation and
                presentation_frame_id >= s.frame.presentation_frame_id and
                presentation_frame_id <= s.last_presentation_frame_id)
            {
                return s;
            }
        }
        return null;
    }

    pub fn clearLatchedGestures(self: *DualTrackSurface) void {
        for (&self.latched_gestures) |*g| g.* = .{};
        self.latched_gesture_count = 0;
    }

    pub fn findLatchedGesture(self: *const DualTrackSurface, gesture_id: u64) ?*const LatchedGesture {
        for (&self.latched_gestures) |*g| {
            if (g.active and
                g.surface_incarnation == self.frame.surface_incarnation and
                g.gesture_id == gesture_id)
            {
                return g;
            }
        }
        return null;
    }

    pub fn beginGesture(
        self: *DualTrackSurface,
        expected_incarnation: u64,
        expected_frame_id: u64,
        gesture_id: u64,
        target_node_id: u32,
    ) GestureOutcome {
        const latest = self.currentFrame();
        if (expected_incarnation != latest.surface_incarnation) {
            return .{ .status = .stale_incarnation, .gesture_id = gesture_id, .latest_frame = latest };
        }
        var origin_snap: ?*const HitTestSnapshot = null;
        if (latest.presentation_frame_id == 0) {
            if (expected_frame_id != 0) {
                return .{ .status = .expired_frame, .gesture_id = gesture_id, .latest_frame = latest };
            }
        } else {
            if (expected_frame_id == 0) {
                return .{ .status = .expired_frame, .gesture_id = gesture_id, .latest_frame = latest };
            }
            origin_snap = self.findRetainedSnapshot(expected_frame_id) orelse {
                return .{ .status = .expired_frame, .gesture_id = gesture_id, .latest_frame = latest };
            };
        }
        var free_slot: ?*LatchedGesture = null;
        for (&self.latched_gestures) |*g| {
            if (g.active and g.surface_incarnation == latest.surface_incarnation and g.gesture_id == gesture_id) {
                return .{
                    .status = .already_latched,
                    .gesture_id = gesture_id,
                    .target_node_id = g.target_node_id,
                    .latest_frame = latest,
                };
            }
            if (!g.active and free_slot == null) {
                free_slot = g;
            }
        }
        const target_inc: u64 = if (target_node_id != 0) blk: {
            const live = self.findLiveItem(target_node_id) orelse {
                return .{
                    .status = .target_not_found,
                    .gesture_id = gesture_id,
                    .target_node_id = target_node_id,
                    .latest_frame = latest,
                };
            };
            if (origin_snap) |snap| {
                var snap_inc: ?u64 = null;
                for (0..snap.item_count) |i| {
                    if (snap.items[i].action_id == target_node_id) {
                        snap_inc = snap.node_incarnations[i];
                        break;
                    }
                }
                const expected_node_inc = snap_inc orelse {
                    return .{
                        .status = .target_not_found,
                        .gesture_id = gesture_id,
                        .target_node_id = target_node_id,
                        .latest_frame = latest,
                    };
                };
                if (expected_node_inc != live.node_incarnation) {
                    return .{
                        .status = .target_stale,
                        .gesture_id = gesture_id,
                        .target_node_id = target_node_id,
                        .latest_frame = latest,
                    };
                }
            }
            break :blk live.node_incarnation;
        } else 0;
        const slot = free_slot orelse {
            return .{ .status = .capacity_full, .gesture_id = gesture_id, .latest_frame = latest };
        };
        slot.* = .{
            .active = true,
            .gesture_id = gesture_id,
            .surface_incarnation = latest.surface_incarnation,
            .origin_frame_id = expected_frame_id,
            .target_node_id = target_node_id,
            .target_node_incarnation = target_inc,
        };
        self.latched_gesture_count += 1;
        return .{
            .status = .accepted,
            .gesture_id = gesture_id,
            .target_node_id = target_node_id,
            .latest_frame = latest,
        };
    }

    pub fn continueGesture(
        self: *const DualTrackSurface,
        expected_incarnation: u64,
        gesture_id: u64,
    ) GestureOutcome {
        const latest = self.currentFrame();
        if (expected_incarnation != latest.surface_incarnation) {
            return .{ .status = .stale_incarnation, .gesture_id = gesture_id, .latest_frame = latest };
        }
        const g = self.findLatchedGesture(gesture_id) orelse {
            return .{ .status = .not_latched, .gesture_id = gesture_id, .latest_frame = latest };
        };
        if (g.target_node_id != 0) {
            const live = self.findLiveItem(g.target_node_id) orelse {
                return .{
                    .status = .target_stale,
                    .gesture_id = gesture_id,
                    .target_node_id = g.target_node_id,
                    .latest_frame = latest,
                };
            };
            if (live.node_incarnation != g.target_node_incarnation) {
                return .{
                    .status = .target_stale,
                    .gesture_id = gesture_id,
                    .target_node_id = g.target_node_id,
                    .latest_frame = latest,
                };
            }
        }
        return .{
            .status = .accepted,
            .gesture_id = gesture_id,
            .target_node_id = g.target_node_id,
            .latest_frame = latest,
        };
    }

    pub fn endGesture(
        self: *DualTrackSurface,
        expected_incarnation: u64,
        gesture_id: u64,
    ) GestureOutcome {
        const latest = self.currentFrame();
        if (expected_incarnation != latest.surface_incarnation) {
            return .{ .status = .stale_incarnation, .gesture_id = gesture_id, .latest_frame = latest };
        }
        for (&self.latched_gestures) |*g| {
            if (g.active and g.surface_incarnation == latest.surface_incarnation and g.gesture_id == gesture_id) {
                const target_id = g.target_node_id;
                g.* = .{};
                assert(self.latched_gesture_count > 0);
                self.latched_gesture_count -|= 1;
                return .{
                    .status = .accepted,
                    .gesture_id = gesture_id,
                    .target_node_id = target_id,
                    .latest_frame = latest,
                };
            }
        }
        return .{ .status = .not_latched, .gesture_id = gesture_id, .latest_frame = latest };
    }

    pub fn assertGestureInvariants(self: *const DualTrackSurface) void {
        assert(self.latched_gesture_count <= MAX_LATCHED_GESTURES);
        var active_count: usize = 0;
        for (&self.latched_gestures) |*g| {
            if (g.active) {
                assert(g.surface_incarnation == self.frame.surface_incarnation);
                active_count += 1;
            }
        }
        assert(active_count == self.latched_gesture_count);
    }

    /// Resolves an ID-addressed action (`invokeById`, `pickById`, `setValueById`, etc.).
    /// Strictly validates `surface_incarnation`, `action_gen` (unless `allow_revalidate` is true
    /// and the target node still has the same identity/incarnation and capability/enabled state
    /// that was already live at `expected_action_gen`), and capability bitmasks.
    pub fn resolveActionById(
        self: *const DualTrackSurface,
        expected_incarnation: u64,
        expected_action_gen: u64,
        node_id: u32,
        kind: SemanticActionKind,
        allow_revalidate: bool,
    ) ActionOutcome {
        return self.resolveActionByIdWithIncarnation(
            expected_incarnation,
            expected_action_gen,
            node_id,
            0,
            kind,
            allow_revalidate,
        );
    }

    pub fn resolveActionByIdWithIncarnation(
        self: *const DualTrackSurface,
        expected_incarnation: u64,
        expected_action_gen: u64,
        node_id: u32,
        expected_node_incarnation: u64,
        kind: SemanticActionKind,
        allow_revalidate: bool,
    ) ActionOutcome {
        const latest = self.currentFrame();
        if (expected_incarnation != latest.surface_incarnation) {
            return .{ .status = .stale_incarnation, .latest_frame = latest };
        }
        if (!self.surface_capabilities.supports(kind)) {
            return .{ .status = .unsupported_action, .latest_frame = latest };
        }
        if (expected_action_gen != latest.action_gen) {
            if (!allow_revalidate or expected_action_gen == 0 or expected_action_gen > latest.action_gen) {
                return .{ .status = .stale_generation, .latest_frame = latest };
            }
        }
        const live = self.findLiveItem(node_id) orelse {
            return .{ .status = .target_not_found, .latest_frame = latest };
        };
        if (expected_node_incarnation != 0 and live.node_incarnation != expected_node_incarnation) {
            return .{ .status = .stale_generation, .resolved_node_id = node_id, .latest_frame = latest };
        }
        if (expected_action_gen != latest.action_gen and live.origin_generation > expected_action_gen) {
            return .{ .status = .stale_generation, .resolved_node_id = node_id, .latest_frame = latest };
        }
        if (!live.enabled) {
            return .{ .status = .target_disabled, .resolved_node_id = node_id, .latest_frame = latest };
        }
        const live_caps = ActionCapabilities.fromU16(live.capabilities_mask);
        if (!live_caps.supports(kind)) {
            return .{ .status = .unsupported_action, .resolved_node_id = node_id, .latest_frame = latest };
        }
        return .{ .status = .accepted, .resolved_node_id = node_id, .latest_frame = latest };
    }

    /// Resolves a spatial click/pick `(x, y)` referencing the `presentation_frame_id` the viewer
    /// last displayed. Resolves against the retained hit-test snapshot for that frame (never
    /// silently clicking a newer frame's occupant), then revalidates the resolved `action_id`
    /// and its per-node incarnation against live `action_surface` state so a replacement node
    /// that reused the same ID (even via direct `action_surface.publish`) is rejected as `stale_generation`.
    /// Returns `expired_frame` if the retained snapshot has aged out.
    pub fn resolveSpatialAction(
        self: *const DualTrackSurface,
        expected_incarnation: u64,
        expected_frame_id: u64,
        x: f32,
        y: f32,
        kind: SemanticActionKind,
    ) ActionOutcome {
        const latest = self.currentFrame();
        if (expected_incarnation != latest.surface_incarnation) {
            return .{ .status = .stale_incarnation, .latest_frame = latest };
        }
        if (!self.surface_capabilities.supports(kind)) {
            return .{ .status = .unsupported_action, .latest_frame = latest };
        }
        const snap = self.findRetainedSnapshot(expected_frame_id) orelse {
            return .{ .status = .expired_frame, .latest_frame = latest };
        };
        const hit_idx = snap.hitTestTopmostIndex(x, y) orelse {
            return .{ .status = .target_not_found, .latest_frame = latest };
        };
        const hit = &snap.items[hit_idx];
        if (!hit.enabled) {
            return .{ .status = .target_disabled, .resolved_node_id = hit.action_id, .latest_frame = latest };
        }
        const hit_caps = ActionCapabilities.fromU16(hit.capabilities_mask);
        if (!hit_caps.supports(kind)) {
            return .{ .status = .unsupported_action, .resolved_node_id = hit.action_id, .latest_frame = latest };
        }
        const hit_node_inc = snap.node_incarnations[hit_idx];
        const live = self.findLiveItem(hit.action_id) orelse {
            return .{ .status = .target_not_found, .latest_frame = latest };
        };
        if (live.node_incarnation != hit_node_inc) {
            return .{ .status = .stale_generation, .resolved_node_id = hit.action_id, .latest_frame = latest };
        }
        if (!live.enabled) {
            return .{ .status = .target_disabled, .resolved_node_id = live.action_id, .latest_frame = latest };
        }
        const live_caps = ActionCapabilities.fromU16(live.capabilities_mask);
        if (!live_caps.supports(kind)) {
            return .{ .status = .unsupported_action, .resolved_node_id = live.action_id, .latest_frame = latest };
        }
        return .{ .status = .accepted, .resolved_node_id = live.action_id, .latest_frame = latest };
    }
};

comptime {
    assert(@sizeOf(ActionCapabilities) == 2);
    assert(@sizeOf(FrameIdentity) == 32);
    assert(@sizeOf(MultiplexHeader) == 64);
    assert(ActionCapabilities.uiButton().toU16() == a11y.ActionItem.DEFAULT_UI_BUTTON_CAPS);
    assert(ActionCapabilities.uiToggle().toU16() == a11y.ActionItem.DEFAULT_UI_TOGGLE_CAPS);
    assert(ActionCapabilities.uiLink().toU16() == a11y.ActionItem.DEFAULT_UI_LINK_CAPS);
    assert(ActionCapabilities.uiInput().toU16() == a11y.ActionItem.DEFAULT_UI_INPUT_CAPS);
    _ = &DualTrackSurface.init;
    _ = &DualTrackSurface.initWithIncarnation;
    _ = &DualTrackSurface.recreate;
}

test "MultiplexHeader 64-byte wire round-trip, header/frame-identity CRC32 tamper detection, and strict header validation" {
    const payload = "etch-dual-track-v2-payload";
    const fid: FrameIdentity = .{
        .surface_incarnation = 3,
        .presentation_frame_id = 42,
        .hit_test_snapshot_id = 17,
        .action_gen = 9,
    };
    const hdr = try MultiplexHeader.init(.semantic_snapshot, 5, fid, 99, payload);
    const wire = hdr.toBytes();
    try std.testing.expectEqualSlices(u8, "ETV2", wire[0..4]);
    const decoded = try MultiplexHeader.fromBytes(&wire, payload);
    try std.testing.expectEqual(hdr.surface_id, decoded.surface_id);
    try std.testing.expectEqual(hdr.frame.surface_incarnation, decoded.frame.surface_incarnation);
    try std.testing.expectEqual(hdr.frame.presentation_frame_id, decoded.frame.presentation_frame_id);
    try std.testing.expectEqual(hdr.frame.hit_test_snapshot_id, decoded.frame.hit_test_snapshot_id);
    try std.testing.expectEqual(hdr.frame.action_gen, decoded.frame.action_gen);
    try std.testing.expectEqual(MultiplexHeader.FLAG_RELIABLE, decoded.flags);

    // Payload tamper detection.
    try std.testing.expectError(error.ChecksumMismatch, MultiplexHeader.fromBytes(&wire, "etch-dual-track-v2-tamperd"));

    // Header / FrameIdentity tamper detection: flipping a bit in presentation_frame_id must fail CRC32.
    var tampered_frame = wire;
    tampered_frame[32] ^= 0x02;
    try std.testing.expectError(error.ChecksumMismatch, MultiplexHeader.fromBytes(&tampered_frame, payload));

    // Reject unknown flags and track-contradicting flags (e.g. FLAG_DROPPABLE on reliable_input).
    var bad_flags = wire;
    bad_flags[7] = MultiplexHeader.FLAG_DROPPABLE;
    try std.testing.expectError(error.InvalidFlags, MultiplexHeader.decodeHeader(&bad_flags));
    bad_flags[7] = MultiplexHeader.FLAG_RELIABLE | 0x80;
    try std.testing.expectError(error.InvalidFlags, MultiplexHeader.decodeHeader(&bad_flags));

    // Reject nonzero reserved field.
    var bad_reserved = wire;
    bad_reserved[20] = 1;
    try std.testing.expectError(error.NonZeroReserved, MultiplexHeader.decodeHeader(&bad_reserved));

    // Reject payload lengths above MAX_MULTIPLEX_PAYLOAD_LEN.
    var huge_len = wire;
    std.mem.writeInt(u32, huge_len[12..16], @as(u32, @intCast(MAX_MULTIPLEX_PAYLOAD_LEN + 1)), .little);
    try std.testing.expectError(error.PayloadTooLarge, MultiplexHeader.decodeHeader(&huge_len));
}

test "Portable 2-button scrolling acceptance test (retained frame, expired_frame, disabled btn_a, and unified ActionSurface focus)" {
    var surf = DualTrackSurface.init(1, ActionCapabilities.uiButton(), .media_frame);

    // 1. Mount two enabled buttons (btn_a=101, btn_b=102) in a scrolling surface.
    const frame_a_nodes = [_]SemanticNode{
        SemanticNode.init(101, "Button A", ActionCapabilities.uiButton(), true, .{ 10, 20, 120, 32 }),
        SemanticNode.init(102, "Button B", ActionCapabilities.uiButton(), true, .{ 10, 64, 120, 32 }),
    };
    surf.publishSemantic(&frame_a_nodes);
    const frame_a = surf.presentFrame(640, 360, 0xAAAA, true);
    _ = surf.consumeLatestMediaFrame();

    // Verify underlying ActionSurface holds the published items and focus can navigate to 102.
    try std.testing.expectEqual(@as(u32, 2), surf.action_surface.count);
    try std.testing.expectEqual(@as(u32, 102), surf.action_surface.navigate(.next));

    // 2. Scroll so btn_b moves directly under btn_a's old coordinates (10, 20, 120, 32) in frame B.
    const frame_b_nodes = [_]SemanticNode{
        SemanticNode.init(101, "Button A", ActionCapabilities.uiButton(), true, .{ 10, -24, 120, 32 }),
        SemanticNode.init(102, "Button B", ActionCapabilities.uiButton(), true, .{ 10, 20, 120, 32 }),
    };
    surf.publishSemantic(&frame_b_nodes);
    // Geometry shift alone must NOT bump action_gen, and ActionSurface focus on 102 is preserved.
    try std.testing.expectEqual(frame_a.action_gen, surf.frame.action_gen);
    try std.testing.expectEqual(@as(u32, 102), surf.action_surface.focused_action_id);

    // 3. Present frame B, then drop it by presenting frame C before viewer reads.
    _ = surf.presentFrame(640, 360, 0xBBBB, true);
    _ = surf.presentFrame(640, 360, 0xCCCC, true);
    try std.testing.expectEqual(@as(u64, 1), surf.dropped_media_frames);

    // 4. Viewer (still looking at frame A) clicks (50, 36) referencing frame A.
    //    Must fire btn_a (101) — btn_b (102, now sitting at 50,36) MUST receive 0 invocations!
    const res_retained = surf.resolveSpatialAction(
        frame_a.surface_incarnation,
        frame_a.presentation_frame_id,
        50.0,
        36.0,
        .invoke,
    );
    try std.testing.expectEqual(ActionStatus.accepted, res_retained.status);
    try std.testing.expectEqual(@as(u32, 101), res_retained.resolved_node_id);

    // 5. Disable btn_a and repeat click referencing frame A: must reject as target_disabled (0 invocations).
    const frame_c_disabled = [_]SemanticNode{
        SemanticNode.init(101, "Button A", ActionCapabilities.uiButton(), false, .{ 10, -24, 120, 32 }),
        SemanticNode.init(102, "Button B", ActionCapabilities.uiButton(), true, .{ 10, 20, 120, 32 }),
    };
    surf.publishSemantic(&frame_c_disabled);
    const res_disabled = surf.resolveSpatialAction(
        frame_a.surface_incarnation,
        frame_a.presentation_frame_id,
        50.0,
        36.0,
        .invoke,
    );
    try std.testing.expectEqual(ActionStatus.target_disabled, res_disabled.status);
    try std.testing.expectEqual(@as(u32, 101), res_disabled.resolved_node_id);

    // 6. Push enough frames to age frame A out of the retained ring: must return expired_frame (never btn_b!).
    for (0..MAX_RETAINED_SNAPSHOTS + 1) |i| {
        _ = surf.presentFrame(640, 360, 0xD000 + @as(u64, @intCast(i)), true);
    }
    const res_expired = surf.resolveSpatialAction(
        frame_a.surface_incarnation,
        frame_a.presentation_frame_id,
        50.0,
        36.0,
        .invoke,
    );
    try std.testing.expectEqual(ActionStatus.expired_frame, res_expired.status);
    try std.testing.expectEqual(@as(u32, 0), res_expired.resolved_node_id);
}

test "3D scene prop capability enforcement, focus skips non-focusable props, and decoupled reliable input vs droppable media" {
    const caps = ActionCapabilities.merge(ActionCapabilities.uiButton(), ActionCapabilities.sceneProp());
    var surf = DualTrackSurface.init(2, caps, .media_frame);

    const nodes = [_]SemanticNode{
        SemanticNode.init(301, "H09_WB_Dining_Rug", ActionCapabilities.sceneProp(), true, .{ 100, 100, 140, 90 }),
        SemanticNode.init(302, "Save & play", ActionCapabilities.uiButton(), true, .{ 500, 12, 110, 32 }),
    };
    surf.publishSemantic(&nodes);
    const f1 = surf.presentFrame(1280, 720, 0x1111, true);

    // Publishing sceneProp (301, lacks CAP_FOCUS) before uiButton (302) must auto-focus 302 so invokeFocused activates 302.
    try std.testing.expectEqual(@as(u32, 302), surf.action_surface.focused_action_id);
    try std.testing.expectEqual(@as(u32, 302), surf.action_surface.focusedItem().?.action_id);
    var inbox: a11y.ActionInbox(16) = .{};
    const focused_inv = try surf.action_surface.invokeFocused(.keyboard, &inbox);
    try std.testing.expectEqual(@as(u32, 302), focused_inv.action_id);
    _ = inbox.popValidated(&surf.action_surface);

    // 3D prop accepts pick/transform, rejects UI invoke with unsupported_action.
    const pick_ok = surf.resolveSpatialAction(f1.surface_incarnation, f1.presentation_frame_id, 150, 140, .pick);
    try std.testing.expectEqual(ActionStatus.accepted, pick_ok.status);
    try std.testing.expectEqual(@as(u32, 301), pick_ok.resolved_node_id);

    const invoke_prop = surf.resolveActionById(f1.surface_incarnation, f1.action_gen, 301, .invoke, false);
    try std.testing.expectEqual(ActionStatus.unsupported_action, invoke_prop.status);

    // Changing capability mask on an existing item advances action_surface.generation & frame.action_gen.
    const nodes_upgraded = [_]SemanticNode{
        SemanticNode.init(301, "H09_WB_Dining_Rug", caps, true, .{ 100, 100, 140, 90 }),
        SemanticNode.init(302, "Save & play", ActionCapabilities.uiButton(), true, .{ 500, 12, 110, 32 }),
    };
    surf.publishSemantic(&nodes_upgraded);
    try std.testing.expect(surf.frame.action_gen > f1.action_gen);

    // Capability mutation invalidates f1's snapshot until a fresh retained frame is presented.
    const invalidated_non_retained = surf.presentFrame(1280, 720, 0x1FFE, false);
    try std.testing.expectEqual(@as(u64, 0), invalidated_non_retained.hit_test_snapshot_id);
    const f2 = surf.presentFrame(1280, 720, 0x1FFF, true);
    try std.testing.expect(f2.hit_test_snapshot_id > f1.hit_test_snapshot_id);

    // Reliable input (key_down + key_up) survives multiple dropped media frames in strict order.
    var key_down: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.forward_input), .seq = 1 },
        .payload = .{ .forward_input = .{ .surface_id = 2, .input_kind = @backingInt(protocol.InputKind.key_down), .key_code = 'W' } },
    };
    key_down.finalize();
    var key_up: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.forward_input), .seq = 2 },
        .payload = .{ .forward_input = .{ .surface_id = 2, .input_kind = @backingInt(protocol.InputKind.key_up), .key_code = 'W' } },
    };
    key_up.finalize();
    try surf.enqueueReliableInput(key_down);
    try surf.enqueueReliableInput(key_up);
    var non_retained_frame: FrameIdentity = .{};
    for (0..5) |i| {
        non_retained_frame = surf.presentFrame(1280, 720, 0x2000 + @as(u64, @intCast(i)), false);
    }
    try std.testing.expect(surf.dropped_media_frames >= 5);

    // Non-retained frames resolve spatial clicks through their active hit_test_snapshot_id while it remains in the ring.
    try std.testing.expectEqual(f2.hit_test_snapshot_id, non_retained_frame.hit_test_snapshot_id);
    const click_non_retained = surf.resolveSpatialAction(
        non_retained_frame.surface_incarnation,
        non_retained_frame.presentation_frame_id,
        550,
        24,
        .invoke,
    );
    try std.testing.expectEqual(ActionStatus.accepted, click_non_retained.status);
    try std.testing.expectEqual(@as(u32, 302), click_non_retained.resolved_node_id);

    const c1 = surf.popReliableInput() orelse return error.TestUnexpectedResult;
    const c2 = surf.popReliableInput() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, @backingInt(protocol.InputKind.key_down)), c1.payload.forward_input.input_kind);
    try std.testing.expectEqual(@as(u8, @backingInt(protocol.InputKind.key_up)), c2.payload.forward_input.input_kind);
    try std.testing.expect(surf.popReliableInput() == null);

    // Direct ActionSurface.invokeById on a 3D scene prop without CAP_INVOKE must also reject.
    const nodes_prop_only = [_]SemanticNode{
        SemanticNode.init(301, "H09_WB_Dining_Rug", ActionCapabilities.sceneProp(), true, .{ 100, 100, 140, 90 }),
        SemanticNode.init(302, "Save & play", ActionCapabilities.uiButton(), true, .{ 500, 12, 110, 32 }),
    };
    surf.publishSemantic(&nodes_prop_only);
    try std.testing.expectError(error.ActionDisabled, surf.action_surface.invokeById(301, .uia_invoke, &inbox));
    try std.testing.expectError(error.ActionDisabled, surf.action_surface.invokeAtPoint(150.0, 140.0, &inbox));

    // Deduplication before capacity limit in publishSemantic: MAX_SURFACE_NODES copies of 301 followed by 302 retains both.
    var dup_nodes: [MAX_SURFACE_NODES + 1]SemanticNode = undefined;
    for (0..MAX_SURFACE_NODES) |i| {
        dup_nodes[i] = nodes_prop_only[0];
    }
    dup_nodes[MAX_SURFACE_NODES] = nodes_prop_only[1];
    surf.publishSemantic(&dup_nodes);
    try std.testing.expectEqual(@as(u32, 2), surf.action_surface.count);
    try std.testing.expect(surf.findLiveItem(302) != null);

    // Surface recreation bumps surface_incarnation and rejects stale actions while preserving queued reliable input.
    try surf.enqueueReliableInput(key_up);
    surf.recreate();
    const stale_inc = surf.resolveActionById(f1.surface_incarnation, f1.action_gen, 302, .invoke, true);
    try std.testing.expectEqual(ActionStatus.stale_incarnation, stale_inc.status);
    const preserved_release = surf.popReliableInput() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, @backingInt(protocol.InputKind.key_up)), preserved_release.payload.forward_input.input_kind);
}

test "Reused node ID rejection on retained snapshots, monotonic DualTrackSurface.init incarnation, and role capability capture" {
    const all_caps = ActionCapabilities.merge(
        ActionCapabilities.merge(ActionCapabilities.uiToggle(), ActionCapabilities.uiLink()),
        ActionCapabilities.sceneProp(),
    );
    var surf1 = DualTrackSurface.init(9, all_caps, .media_frame);

    // 1. Publish node 27 ("Confirm Order"), retain snapshot f1, then remove node 27 and reuse ID 27 for "Delete Account".
    const step1 = [_]SemanticNode{
        SemanticNode.init(27, "Confirm Order", ActionCapabilities.uiButton(), true, .{ 20, 20, 140, 36 }),
        SemanticNode.init(28, "Keep Alive", ActionCapabilities.uiButton(), true, .{ 20, 70, 140, 36 }),
    };
    surf1.publishSemantic(&step1);
    const f1 = surf1.presentFrame(800, 600, 0x9001, true);

    const step2_removed = [_]SemanticNode{
        SemanticNode.init(28, "Keep Alive", ActionCapabilities.uiButton(), true, .{ 20, 70, 140, 36 }),
    };
    surf1.publishSemantic(&step2_removed);

    const step3_reused = [_]SemanticNode{
        SemanticNode.init(27, "Confirm Order", ActionCapabilities.uiButton(), true, .{ 20, 20, 140, 36 }),
        SemanticNode.init(28, "Keep Alive", ActionCapabilities.uiButton(), true, .{ 20, 70, 140, 36 }),
    };
    surf1.publishSemantic(&step3_reused);
    _ = surf1.presentFrame(800, 600, 0x9002, true);

    // Clicking node 27 on old frame f1 after ID 27 was removed and reused must reject as stale_generation!
    const reused_click = surf1.resolveSpatialAction(f1.surface_incarnation, f1.presentation_frame_id, 50, 30, .invoke);
    try std.testing.expectEqual(ActionStatus.stale_generation, reused_click.status);
    try std.testing.expectEqual(@as(u32, 27), reused_click.resolved_node_id);

    // Node 28 (which remained live continuously) still accepts spatial click on f1.
    const kept_click = surf1.resolveSpatialAction(f1.surface_incarnation, f1.presentation_frame_id, 50, 80, .invoke);
    try std.testing.expectEqual(ActionStatus.accepted, kept_click.status);
    try std.testing.expectEqual(@as(u32, 28), kept_click.resolved_node_id);

    // 2. Destroying surf1 and constructing a replacement surf2 for the same surface_id (9) via init
    // allocates a strictly newer surface_incarnation and rejects delayed actions from surf1.
    const surf2 = DualTrackSurface.init(9, all_caps, .media_frame);
    try std.testing.expect(surf2.frame.surface_incarnation > f1.surface_incarnation);
    const delayed_from_surf1 = surf2.resolveSpatialAction(f1.surface_incarnation, f1.presentation_frame_id, 50, 80, .invoke);
    try std.testing.expectEqual(ActionStatus.stale_incarnation, delayed_from_surf1.status);

    // 3. Role capability capture from LayoutArena and A11ySnapshot preserves .toggle on .switch_ctrl and .navigate on .link.
    var arena: layout.LayoutArena = .{};
    arena.reset();
    _ = try arena.upsertNode(1, 0, .{
        .pos_x = 0,
        .pos_y = 0,
        .width = 400,
        .height = 300,
        .role = .container,
    }, "root");
    _ = try arena.upsertNode(41, 1, .{
        .pos_x = 10,
        .pos_y = 10,
        .width = 80,
        .height = 28,
        .role = .switch_ctrl,
        .focusable = true,
        .checked = true,
    }, "Mute");
    _ = try arena.upsertNode(42, 1, .{
        .pos_x = 10,
        .pos_y = 50,
        .width = 100,
        .height = 28,
        .role = .link,
        .focusable = true,
    }, "Docs");
    _ = try arena.upsertNode(43, 1, .{
        .pos_x = 10,
        .pos_y = 90,
        .width = 160,
        .height = 28,
        .role = .input,
        .focusable = true,
    }, "Search query");
    arena.computeLayout(400, 300);

    const all_caps_with_input = ActionCapabilities.merge(all_caps, ActionCapabilities.uiInput());
    var surf3 = DualTrackSurface.init(10, all_caps_with_input, .native_patch);
    surf3.captureFromArena(&arena);
    const f_cap = surf3.presentFrame(400, 300, 0x9003, true);

    const toggle_out = surf3.resolveActionById(f_cap.surface_incarnation, f_cap.action_gen, 41, .toggle, false);
    try std.testing.expectEqual(ActionStatus.accepted, toggle_out.status);
    const nav_out = surf3.resolveActionById(f_cap.surface_incarnation, f_cap.action_gen, 42, .navigate, false);
    try std.testing.expectEqual(ActionStatus.accepted, nav_out.status);
    const input_arena_out = surf3.resolveActionById(f_cap.surface_incarnation, f_cap.action_gen, 43, .set_value, false);
    try std.testing.expectEqual(ActionStatus.accepted, input_arena_out.status);

    var a11y_snap: a11y.A11ySnapshot = .{};
    a11y_snap.capture(&arena);
    surf3.captureFromSnapshot(&a11y_snap);
    const f_snap_cap = surf3.presentFrame(400, 300, 0x9004, true);
    const input_snap_out = surf3.resolveActionById(f_snap_cap.surface_incarnation, f_snap_cap.action_gen, 43, .set_value, false);
    try std.testing.expectEqual(ActionStatus.accepted, input_snap_out.status);

    // 3b. Non-focusable .input nodes are skipped by captureFromArena/captureFromSnapshot so 32
    // non-focusable inputs cannot displace subsequent focusable buttons.
    var arena_crowded: layout.LayoutArena = .{};
    arena_crowded.reset();
    _ = try arena_crowded.upsertNode(1, 0, .{ .width = 400, .height = 300, .role = .container }, "root");
    var nf_i: u32 = 0;
    while (nf_i < 32) : (nf_i += 1) {
        _ = try arena_crowded.upsertNode(200 + nf_i, 1, .{
            .width = 40,
            .height = 16,
            .role = .input,
            .focusable = false,
        }, "ro");
    }
    _ = try arena_crowded.upsertNode(500, 1, .{
        .width = 80,
        .height = 28,
        .role = .button,
        .focusable = true,
    }, "Submit");
    arena_crowded.computeLayout(400, 300);
    surf3.captureFromArena(&arena_crowded);
    try std.testing.expect(surf3.findLiveItem(500) != null);
    a11y_snap.capture(&arena_crowded);
    surf3.captureFromSnapshot(&a11y_snap);
    try std.testing.expect(surf3.findLiveItem(500) != null);

    // 4. Label-only progress repaints on an existing action_id preserve node_incarnation and
    // generation, whereas explicit node replacement via withIncarnation(allocateNodeIncarnation())
    // (on ActionItem or SemanticNode) bumps action_gen and invalidates retained spatial snapshots.
    const gen_before_repaint = surf1.action_surface.generation;
    const inc28_before_repaint = surf1.findLiveItem(28).?.node_incarnation;
    const repaint_only_nodes = [_]SemanticNode{
        SemanticNode.init(27, "Confirm Order (2)", ActionCapabilities.uiButton(), true, .{ 20, 20, 140, 36 }),
        SemanticNode.init(28, "Keep Alive (2)", ActionCapabilities.uiButton(), true, .{ 20, 70, 140, 36 }),
    };
    surf1.publishSemantic(&repaint_only_nodes);
    try std.testing.expectEqual(gen_before_repaint, surf1.action_surface.generation);
    try std.testing.expectEqual(inc28_before_repaint, surf1.findLiveItem(28).?.node_incarnation);

    const replaced_nodes = [_]SemanticNode{
        SemanticNode.init(27, "Delete Account", ActionCapabilities.uiButton(), true, .{ 20, 20, 140, 36 })
            .withIncarnation(surf1.action_surface.allocateNodeIncarnation()),
        SemanticNode.init(28, "Keep Alive (2)", ActionCapabilities.uiButton(), true, .{ 20, 70, 140, 36 }),
    };
    const gen_before_replace = surf1.action_surface.generation;
    surf1.publishSemantic(&replaced_nodes);
    try std.testing.expect(surf1.action_surface.generation > gen_before_replace);
    const strict_id_after_replace = surf1.resolveActionById(
        surf1.frame.surface_incarnation,
        gen_before_replace,
        27,
        .invoke,
        false,
    );
    try std.testing.expectEqual(ActionStatus.stale_generation, strict_id_after_replace.status);

    // Same-label replacement via ActionItem.withIncarnation(allocateNodeIncarnation()) also invalidates retained spatial frame.
    const same_label_replacement = [_]a11y.ActionItem{
        a11y.ActionItem.init(27, "Delete Account", true, .{ 20, 20, 140, 36 }),
        a11y.ActionItem.init(28, "Keep Alive (2)", true, .{ 20, 70, 140, 36 })
            .withIncarnation(surf1.action_surface.allocateNodeIncarnation()),
    };
    surf1.action_surface.publish(&same_label_replacement);
    const spatial_after_same_label_replace = surf1.resolveSpatialAction(
        f1.surface_incarnation,
        f1.presentation_frame_id,
        50,
        80,
        .invoke,
    );
    try std.testing.expectEqual(ActionStatus.stale_generation, spatial_after_same_label_replace.status);

    // 5. Moving a target's geometry and calling presentFrame(..., false) sets hit_test_snapshot_id = 0
    // without rewinding next_hit_test_snapshot_id for subsequent retained frames.
    const moved_items = [_]a11y.ActionItem{
        a11y.ActionItem.init(27, "Delete Account", true, .{ 200, 200, 140, 36 }),
        a11y.ActionItem.init(28, "Keep Alive", true, .{ 20, 70, 140, 36 }),
    };
    surf1.publishActionItems(&moved_items);
    const f_moved_no_retain = surf1.presentFrame(800, 600, 0x9005, false);
    try std.testing.expectEqual(@as(u64, 0), f_moved_no_retain.hit_test_snapshot_id);
    const click_moved_no_retain = surf1.resolveSpatialAction(
        f_moved_no_retain.surface_incarnation,
        f_moved_no_retain.presentation_frame_id,
        50,
        30,
        .invoke,
    );
    try std.testing.expectEqual(ActionStatus.expired_frame, click_moved_no_retain.status);
    const f_retained_after_zero = surf1.presentFrame(800, 600, 0x9006, true);
    try std.testing.expectEqual(@as(u64, 3), f_retained_after_zero.hit_test_snapshot_id);

    // 6. initWithIncarnation rejects values near maxInt(u64) and rejects already-issued explicit incarnations.
    try std.testing.expectError(
        error.InvalidIncarnation,
        DualTrackSurface.initWithIncarnation(11, all_caps, .media_frame, std.math.maxInt(u64)),
    );
    try std.testing.expectError(
        error.InvalidIncarnation,
        DualTrackSurface.initWithIncarnation(11, all_caps, .media_frame, std.math.maxInt(u64) - 1),
    );
    try std.testing.expectError(
        error.InvalidIncarnation,
        DualTrackSurface.initWithIncarnation(11, all_caps, .media_frame, f1.surface_incarnation),
    );
}

test "DualTrackSurface rejects snapshot-disabled clicks, retired explicit incarnations, and delayed clicks after recreate" {
    var surf = DualTrackSurface.init(11, ActionCapabilities.uiButton(), .media_frame);
    const btn_disabled = a11y.ActionItem.init(101, "Submit", false, .{ 10, 10, 80, 32 }).withIncarnation(5);
    surf.action_surface.publish(&.{btn_disabled});
    const f1 = surf.presentFrame(800, 600, 1, true);

    // Re-enable the same node in live surface; a delayed spatial click against f1 must still be rejected as target_disabled.
    const btn_enabled = a11y.ActionItem.init(101, "Submit", true, .{ 10, 10, 80, 32 }).withIncarnation(5);
    surf.action_surface.publish(&.{btn_enabled});
    const disabled_click = surf.resolveSpatialAction(f1.surface_incarnation, f1.presentation_frame_id, 20, 20, .invoke);
    try std.testing.expectEqual(ActionStatus.target_disabled, disabled_click.status);

    // Replace node 101 with incarnation 8, then attempt to replay retired explicit incarnation 5.
    const btn_v2 = a11y.ActionItem.init(101, "Submit", true, .{ 10, 10, 80, 32 }).withIncarnation(8);
    surf.action_surface.publish(&.{btn_v2});
    const btn_replay = a11y.ActionItem.init(101, "Submit", true, .{ 10, 10, 80, 32 }).withIncarnation(5);
    surf.action_surface.publish(&.{btn_replay});
    const live_after_replay = surf.findLiveItem(101) orelse return error.TestUnexpectedResult;
    try std.testing.expect(live_after_replay.node_incarnation > 8);

    // Delayed spatial click after surface recreate() must be rejected as stale_incarnation.
    const f_before_recreate = surf.presentFrame(800, 600, 1, true);
    surf.recreate();
    surf.action_surface.publish(&.{btn_enabled});
    _ = surf.presentFrame(800, 600, 1, true);
    const after_recreate = surf.resolveSpatialAction(
        f_before_recreate.surface_incarnation,
        f_before_recreate.presentation_frame_id,
        20,
        20,
        .invoke,
    );
    try std.testing.expectEqual(ActionStatus.stale_incarnation, after_recreate.status);

    // Revalidated by-ID actions (allow_revalidate = true) accept unchanged nodes across generation
    // bumps caused by sibling changes, but reject replacement nodes reusing the same numeric ID.
    var surf_reval = DualTrackSurface.init(12, ActionCapabilities.uiButton(), .media_frame);
    surf_reval.publishSemantic(&.{
        SemanticNode.init(9, "Original Action", ActionCapabilities.uiButton(), true, .{ 10, 10, 80, 32 }),
        SemanticNode.init(10, "Sibling", ActionCapabilities.uiButton(), true, .{ 10, 50, 80, 32 }),
    });
    const gen1 = surf_reval.currentFrame().action_gen;
    const inc_reval = surf_reval.currentFrame().surface_incarnation;

    // Sibling 10 disabled -> generation bumps to gen2, but node 9 identity is unchanged -> allow_revalidate succeeds.
    surf_reval.publishSemantic(&.{
        SemanticNode.init(9, "Original Action", ActionCapabilities.uiButton(), true, .{ 10, 10, 80, 32 }),
        SemanticNode.init(10, "Sibling", ActionCapabilities.uiButton(), false, .{ 10, 50, 80, 32 }),
    });
    const gen2 = surf_reval.currentFrame().action_gen;
    try std.testing.expect(gen2 > gen1);
    const reval_ok = surf_reval.resolveActionById(inc_reval, gen1, 9, .invoke, true);
    try std.testing.expectEqual(ActionStatus.accepted, reval_ok.status);

    // Remove node 9 and re-publish a replacement node with ID 9 -> allow_revalidate from gen1 or gen2 must reject!
    surf_reval.publishSemantic(&.{
        SemanticNode.init(10, "Sibling", ActionCapabilities.uiButton(), false, .{ 10, 50, 80, 32 }),
    });
    surf_reval.publishSemantic(&.{
        SemanticNode.init(9, "Replacement Action", ActionCapabilities.uiButton(), true, .{ 10, 10, 80, 32 }),
        SemanticNode.init(10, "Sibling", ActionCapabilities.uiButton(), false, .{ 10, 50, 80, 32 }),
    });
    const reval_replaced = surf_reval.resolveActionById(inc_reval, gen1, 9, .invoke, true);
    try std.testing.expectEqual(ActionStatus.stale_generation, reval_replaced.status);

    // Pre-allocating a replacement incarnation before an intervening publish preserves the allocated
    // incarnation and does not churn generation across subsequent repaints.
    const pre_alloc_inc = surf_reval.action_surface.allocateNodeIncarnation();
    surf_reval.publishSemantic(&.{
        SemanticNode.init(9, "Replacement Action", ActionCapabilities.uiButton(), true, .{ 12, 12, 80, 32 }),
        SemanticNode.init(10, "Sibling", ActionCapabilities.uiButton(), false, .{ 10, 50, 80, 32 }),
    });
    const replacement_pre_alloc = SemanticNode.init(9, "Pre-Allocated Replacement", ActionCapabilities.uiButton(), true, .{ 12, 12, 80, 32 })
        .withIncarnation(pre_alloc_inc);
    surf_reval.publishSemantic(&.{replacement_pre_alloc});
    const gen_after_pre_alloc = surf_reval.action_surface.generation;
    try std.testing.expectEqual(pre_alloc_inc, surf_reval.findLiveItem(9).?.node_incarnation);
    surf_reval.publishSemantic(&.{replacement_pre_alloc});
    try std.testing.expectEqual(gen_after_pre_alloc, surf_reval.action_surface.generation);
}

test "DualTrackSurface handles near-limit explicit incarnations, pre-allocated reservations across sibling publishes, and out-of-order arena role promotions" {
    const saved_watermark = layout.currentArenaNodeIncarnationWatermark();
    defer layout.resetArenaNodeIncarnationForTest(saved_watermark);

    // 1. Pre-allocated incarnation survives an intervening publish that adds a new sibling node.
    var surf_pre = DualTrackSurface.init(21, ActionCapabilities.uiButton(), .media_frame);
    surf_pre.publishSemantic(&.{
        SemanticNode.init(1, "Existing", ActionCapabilities.uiButton(), true, .{ 10, 10, 80, 32 }),
    });
    const reserved_inc = surf_pre.action_surface.allocateNodeIncarnation();
    // Intervening publish adds sibling node 2 (allocating an incarnation > reserved_inc).
    surf_pre.publishSemantic(&.{
        SemanticNode.init(1, "Existing", ActionCapabilities.uiButton(), true, .{ 10, 10, 80, 32 }),
        SemanticNode.init(2, "NewSibling", ActionCapabilities.uiButton(), true, .{ 10, 50, 80, 32 }),
    });
    const sib_inc = surf_pre.findLiveItem(2).?.node_incarnation;
    try std.testing.expect(sib_inc > reserved_inc);

    // Now publish the replacement for node 1 using reserved_inc and retain a frame.
    const replaced_item = SemanticNode.init(1, "ReplacedWithReserved", ActionCapabilities.uiButton(), true, .{ 10, 10, 80, 32 })
        .withIncarnation(reserved_inc);
    surf_pre.publishSemantic(&.{
        replaced_item,
        SemanticNode.init(2, "NewSibling", ActionCapabilities.uiButton(), true, .{ 10, 50, 80, 32 }),
    });
    try std.testing.expectEqual(reserved_inc, surf_pre.findLiveItem(1).?.node_incarnation);
    const gen_after_replace = surf_pre.action_surface.generation;
    const f_pre = surf_pre.presentFrame(800, 600, 0x1001, true);

    // Geometry-only repaint of the replacement item keeps reserved_inc and does not churn generation.
    const repainted_item = SemanticNode.init(1, "ReplacedWithReserved", ActionCapabilities.uiButton(), true, .{ 14, 14, 80, 32 })
        .withIncarnation(reserved_inc);
    surf_pre.publishSemantic(&.{
        repainted_item,
        SemanticNode.init(2, "NewSibling", ActionCapabilities.uiButton(), true, .{ 10, 50, 80, 32 }),
    });
    try std.testing.expectEqual(reserved_inc, surf_pre.findLiveItem(1).?.node_incarnation);
    try std.testing.expectEqual(gen_after_replace, surf_pre.action_surface.generation);
    const pre_click = surf_pre.resolveSpatialAction(f_pre.surface_incarnation, f_pre.presentation_frame_id, 20, 20, .invoke);
    try std.testing.expectEqual(ActionStatus.accepted, pre_click.status);

    // 2. Out-of-order arena role promotion (Panel A created before Button B, B captured first, then A promoted to button)
    // across both captureFromArena and captureFromSnapshot without identity churn.
    var arena: layout.LayoutArena = .{};
    arena.reset();
    _ = try arena.upsertNode(1, 0, .{ .width = 400, .height = 300, .role = .container }, "root");
    _ = try arena.upsertNode(10, 1, .{ .pos_x = 0, .pos_y = 0, .width = 80, .height = 32, .role = .panel, .focusable = true }, "Action A");
    _ = try arena.upsertNode(11, 1, .{ .pos_x = 0, .pos_y = 40, .width = 80, .height = 32, .role = .button, .focusable = true }, "Action B");
    arena.computeLayout(800, 600);

    var surf_arena = DualTrackSurface.init(22, ActionCapabilities.uiButton(), .media_frame);
    var surf_snap = DualTrackSurface.init(23, ActionCapabilities.uiButton(), .media_frame);
    var snap: a11y.A11ySnapshot = .{};

    // Frame 1: capture only Button B.
    surf_arena.captureFromArena(&arena);
    snap.capture(&arena);
    surf_snap.captureFromSnapshot(&snap);
    try std.testing.expect(surf_arena.findLiveItem(10) == null);
    try std.testing.expect(surf_snap.findLiveItem(10) == null);

    // Frame 2: promote Panel A to .button and capture both A and B.
    _ = try arena.upsertNode(10, 1, .{ .pos_x = 0, .pos_y = 0, .width = 80, .height = 32, .role = .button, .focusable = true }, "Action A");
    arena.computeLayout(800, 600);
    surf_arena.captureFromArena(&arena);
    snap.capture(&arena);
    surf_snap.captureFromSnapshot(&snap);
    const f_arena = surf_arena.presentFrame(800, 600, 0x2001, true);
    const f_snap = surf_snap.presentFrame(800, 600, 0x2001, true);
    const gen_arena_promoted = surf_arena.action_surface.generation;
    const gen_snap_promoted = surf_snap.action_surface.generation;
    const inc_a_arena = surf_arena.findLiveItem(10).?.node_incarnation;
    const inc_a_snap = surf_snap.findLiveItem(10).?.node_incarnation;

    // Frame 3: geometry-only repaint of A and B preserves incarnation and generation and accepts retained clicks.
    _ = try arena.upsertNode(10, 1, .{ .pos_x = 0, .pos_y = 0, .width = 96, .height = 36, .role = .button, .focusable = true }, "Action A");
    arena.computeLayout(800, 600);
    surf_arena.captureFromArena(&arena);
    snap.capture(&arena);
    surf_snap.captureFromSnapshot(&snap);
    try std.testing.expectEqual(inc_a_arena, surf_arena.findLiveItem(10).?.node_incarnation);
    try std.testing.expectEqual(inc_a_snap, surf_snap.findLiveItem(10).?.node_incarnation);
    try std.testing.expectEqual(gen_arena_promoted, surf_arena.action_surface.generation);
    try std.testing.expectEqual(gen_snap_promoted, surf_snap.action_surface.generation);
    const hit_a_arena = surf_arena.resolveSpatialAction(f_arena.surface_incarnation, f_arena.presentation_frame_id, 10, 10, .invoke);
    const hit_a_snap = surf_snap.resolveSpatialAction(f_snap.surface_incarnation, f_snap.presentation_frame_id, 10, 10, .invoke);
    try std.testing.expectEqual(ActionStatus.accepted, hit_a_arena.status);
    try std.testing.expectEqual(ActionStatus.accepted, hit_a_snap.status);

    // Same-ID replacement of node 10 via removeSubtree + upsertNode invalidates retained spatial clicks on both paths.
    _ = arena.removeSubtree(10);
    _ = try arena.upsertNode(10, 1, .{ .pos_x = 0, .pos_y = 0, .width = 80, .height = 32, .role = .button, .focusable = true }, "Action A");
    arena.computeLayout(800, 600);
    surf_arena.captureFromArena(&arena);
    snap.capture(&arena);
    surf_snap.captureFromSnapshot(&snap);
    const stale_a_arena = surf_arena.resolveSpatialAction(f_arena.surface_incarnation, f_arena.presentation_frame_id, 10, 10, .invoke);
    const stale_a_snap = surf_snap.resolveSpatialAction(f_snap.surface_incarnation, f_snap.presentation_frame_id, 10, 10, .invoke);
    try std.testing.expectEqual(ActionStatus.stale_generation, stale_a_arena.status);
    try std.testing.expectEqual(ActionStatus.stale_generation, stale_a_snap.status);

    // 3. Near-limit explicit node incarnation (MAX_EXPLICIT_NODE_INCARNATION - 1 and MAX_EXPLICIT_NODE_INCARNATION)
    // leaves the upper 2^32 reserve range allocatable for both ActionSurface.allocateNodeIncarnation and LayoutArena.upsertNode.
    var surf_limit = DualTrackSurface.init(24, ActionCapabilities.uiButton(), .media_frame);
    const near_limit = a11y.MAX_EXPLICIT_NODE_INCARNATION - 1;
    const item_near = a11y.ActionItem.init(77, "NearLimit", true, .{ 10, 10, 80, 32 }).withIncarnation(near_limit);
    surf_limit.action_surface.publish(&.{item_near});
    try std.testing.expectEqual(near_limit, surf_limit.findLiveItem(77).?.node_incarnation);

    const alloc_after_near = surf_limit.action_surface.allocateNodeIncarnation();
    try std.testing.expect(alloc_after_near >= a11y.MAX_EXPLICIT_NODE_INCARNATION);
    const item_after_near = a11y.ActionItem.init(77, "AfterNearLimit", true, .{ 10, 10, 80, 32 }).withIncarnation(alloc_after_near);
    surf_limit.action_surface.publish(&.{item_after_near});
    try std.testing.expectEqual(alloc_after_near, surf_limit.findLiveItem(77).?.node_incarnation);
    const gen_after_near = surf_limit.action_surface.generation;
    surf_limit.action_surface.publish(&.{item_after_near});
    try std.testing.expectEqual(gen_after_near, surf_limit.action_surface.generation);

    const node_78_idx = try arena.upsertNode(78, 1, .{ .width = 40, .height = 20, .role = .button, .focusable = true }, "UpperReserve");
    try std.testing.expect(arena.nodes[node_78_idx].incarnation > alloc_after_near);
}

test "DualTrackSurface.initInPlace and publishSemantic fit safely on a bounded 64 KiB thread stack" {
    const builtin = @import("builtin");
    if (builtin.single_threaded or builtin.os.tag == .windows) return error.SkipZigTest;

    const Worker = struct {
        ok: bool = false,
        err: ?anyerror = null,
        fn run(self: *@This()) void {
            self.runInner() catch |e| {
                self.err = e;
            };
        }
        fn runInner(self: *@This()) !void {
            const surf = try std.testing.allocator.create(DualTrackSurface);
            defer std.testing.allocator.destroy(surf);
            surf.initInPlace(11, ActionCapabilities.uiButton(), .media_frame);
            const nodes = [_]SemanticNode{
                SemanticNode.init(1, "Apply", ActionCapabilities.uiButton(), true, .{ 10, 10, 100, 32 }),
            };
            surf.publishSemantic(&nodes);
            _ = surf.presentFrame(320, 240, 0x1234, true);
            self.ok = (surf.action_surface.count == 1);
        }
    };
    var worker: Worker = .{};
    const t = try std.Thread.spawn(.{ .stack_size = 64 * 1024 }, Worker.run, .{&worker});
    t.join();
    if (worker.err) |e| return e;
    try std.testing.expect(worker.ok);
}

test "DualTrackSurface.presentFrame does not retain truncated hit-test snapshot when action count exceeds MAX_SURFACE_NODES" {
    const alloc = std.testing.allocator;
    const surf = try alloc.create(DualTrackSurface);
    defer alloc.destroy(surf);
    surf.initInPlace(1, .{ .invoke = true, .focus = true }, .media_frame);

    var items: [MAX_SURFACE_NODES + 1]a11y.ActionItem = @splat(.{});
    for (0..items.len) |i| {
        // Place all items overlapping at (0, 0, 100, 40) so dropping the topmost item would mis-hit an occluded item.
        items[i] = a11y.ActionItem.init(@intCast(100 + i), "Over", true, .{ 0, 0, 100, 40 });
    }
    surf.publishActionItems(items[0..MAX_SURFACE_NODES]);
    const full = surf.presentFrame(320, 240, 0, true);
    try std.testing.expect(full.hit_test_snapshot_id != 0);
    const hit = surf.resolveSpatialAction(full.surface_incarnation, full.presentation_frame_id, 50, 20, .invoke);
    try std.testing.expectEqual(ActionStatus.accepted, hit.status);
    try std.testing.expectEqual(@as(u32, 100 + MAX_SURFACE_NODES - 1), hit.resolved_node_id);

    surf.publishActionItems(&items);
    try std.testing.expectEqual(@as(u32, MAX_SURFACE_NODES + 1), surf.action_surface.count);
    for ([_]bool{ false, true }) |retain| {
        const f = surf.presentFrame(320, 240, 0xCAFE, retain);
        try std.testing.expectEqual(@as(u64, 0), f.hit_test_snapshot_id);
        try std.testing.expect(surf.findRetainedSnapshot(f.presentation_frame_id) == null);
        const res = surf.resolveSpatialAction(f.surface_incarnation, f.presentation_frame_id, 50, 20, .invoke);
        try std.testing.expectEqual(ActionStatus.expired_frame, res.status);
    }
}

test "publishSemantic only retains or extends complete frames at the distinct node limit" {
    const surf = try std.testing.allocator.create(DualTrackSurface);
    defer std.testing.allocator.destroy(surf);
    surf.initInPlace(1, ActionCapabilities.uiButton(), .media_frame);

    var nodes: [MAX_SURFACE_NODES + 5]SemanticNode = undefined;
    for (nodes[0..MAX_SURFACE_NODES], 0..) |*node, i| {
        node.* = SemanticNode.init(@intCast(100 + i), "Over", .uiButton(), true, .{ 0, 0, 100, 40 });
    }
    nodes[MAX_SURFACE_NODES] = .{};
    nodes[MAX_SURFACE_NODES + 1] = nodes[0];
    nodes[MAX_SURFACE_NODES + 2] = .init(200, "Over", .uiButton(), true, .{ 0, 0, 100, 40 });
    nodes[MAX_SURFACE_NODES + 3] = nodes[MAX_SURFACE_NODES + 2];
    nodes[MAX_SURFACE_NODES + 4] = .init(201, "Top", .uiButton(), true, .{ 0, 0, 100, 40 });

    surf.publishSemantic(nodes[0..MAX_SURFACE_NODES]);
    const full = surf.presentFrame(320, 240, 1, true);
    try std.testing.expect(full.hit_test_snapshot_id != 0);
    surf.publishSemantic(nodes[0 .. MAX_SURFACE_NODES + 2]);
    const extended = surf.presentFrame(320, 240, 2, false);
    try std.testing.expectEqual(full.hit_test_snapshot_id, extended.hit_test_snapshot_id);

    // The published prefix still matches the retained frame.
    surf.publishSemantic(&nodes);
    try std.testing.expect(surf.action_surface.truncated);
    try std.testing.expectEqual(@as(u32, 2), surf.action_surface.dropped_count);
    for ([_]bool{ false, true }) |retain| {
        const overflow = surf.presentFrame(320, 240, 3, retain);
        try std.testing.expectEqual(@as(u64, 0), overflow.hit_test_snapshot_id);
        try std.testing.expect(surf.findRetainedSnapshot(overflow.presentation_frame_id) == null);
        const miss = surf.resolveSpatialAction(overflow.surface_incarnation, overflow.presentation_frame_id, 50, 20, .invoke);
        try std.testing.expectEqual(ActionStatus.expired_frame, miss.status);
    }

    const previous = surf.resolveSpatialAction(extended.surface_incarnation, extended.presentation_frame_id, 50, 20, .invoke);
    try std.testing.expectEqual(ActionStatus.accepted, previous.status);
    try std.testing.expectEqual(@as(u32, 100 + MAX_SURFACE_NODES - 1), previous.resolved_node_id);
    surf.publishSemantic(nodes[0..MAX_SURFACE_NODES]);
    try std.testing.expect(!surf.action_surface.truncated);
    try std.testing.expectEqual(@as(u32, 0), surf.action_surface.dropped_count);
    const gap = surf.presentFrame(320, 240, 4, false);
    try std.testing.expectEqual(@as(u64, 0), gap.hit_test_snapshot_id);
    const recovered = surf.presentFrame(320, 240, 5, true);
    try std.testing.expect(recovered.hit_test_snapshot_id > full.hit_test_snapshot_id);
}

test "DualTrackSurface gesture latching survives frame expiry and action_gen churn and clears on recreate" {
    try std.testing.expect(@sizeOf(DualTrackSurface) <= 64 * 1024);

    const alloc = std.testing.allocator;
    const surf = try alloc.create(DualTrackSurface);
    defer alloc.destroy(surf);
    surf.initInPlace(7, ActionCapabilities.sceneProp(), .media_frame);

    try std.testing.expectEqual(
        GestureLatchStatus.expired_frame,
        surf.beginGesture(surf.frame.surface_incarnation, 1, 77, 0).status,
    );

    const prop = SemanticNode.init(42, "Gizmo", ActionCapabilities.sceneProp(), true, .{ 10, 10, 80, 80 });
    surf.publishSemantic(&.{prop});
    const f_origin = surf.presentFrame(1280, 720, 0x1001, true);

    const begin_ok = surf.beginGesture(f_origin.surface_incarnation, f_origin.presentation_frame_id, 0, 42);
    try std.testing.expectEqual(GestureLatchStatus.accepted, begin_ok.status);
    try std.testing.expectEqual(@as(usize, 1), surf.latched_gesture_count);
    surf.assertGestureInvariants();

    const dup = surf.beginGesture(f_origin.surface_incarnation, f_origin.presentation_frame_id, 0, 42);
    try std.testing.expectEqual(GestureLatchStatus.already_latched, dup.status);

    for (0..MAX_RETAINED_SNAPSHOTS + 20) |i| {
        const moved = SemanticNode.init(
            42,
            "Gizmo",
            ActionCapabilities.sceneProp(),
            true,
            .{ 10.0 + @as(f32, @floatFromInt(i)), 10.0, 80, 80 },
        );
        const extra = SemanticNode.init(
            @intCast(100 + (i % 2)),
            "HUD",
            ActionCapabilities.sceneProp(),
            true,
            .{ 0, 0, 10, 10 },
        );
        surf.publishSemantic(&.{ moved, extra });
        _ = surf.presentFrame(1280, 720, 0x2000 + i, true);
    }

    try std.testing.expect(surf.findRetainedSnapshot(f_origin.presentation_frame_id) == null);
    try std.testing.expect(surf.frame.action_gen > f_origin.action_gen);

    const expired_new = surf.beginGesture(f_origin.surface_incarnation, f_origin.presentation_frame_id, 99, 42);
    try std.testing.expectEqual(GestureLatchStatus.expired_frame, expired_new.status);

    const cont_ok = surf.continueGesture(f_origin.surface_incarnation, 0);
    try std.testing.expectEqual(GestureLatchStatus.accepted, cont_ok.status);
    try std.testing.expectEqual(@as(u32, 42), cont_ok.target_node_id);

    const end_ok = surf.endGesture(f_origin.surface_incarnation, 0);
    try std.testing.expectEqual(GestureLatchStatus.accepted, end_ok.status);
    try std.testing.expectEqual(@as(usize, 0), surf.latched_gesture_count);
    surf.assertGestureInvariants();

    try std.testing.expectEqual(
        GestureLatchStatus.not_latched,
        surf.continueGesture(f_origin.surface_incarnation, 0).status,
    );

    const f_latest = surf.presentFrame(1280, 720, 0x9999, true);
    for (0..MAX_LATCHED_GESTURES) |gid| {
        const res = surf.beginGesture(f_latest.surface_incarnation, f_latest.presentation_frame_id, gid + 1, 0);
        try std.testing.expectEqual(GestureLatchStatus.accepted, res.status);
    }
    try std.testing.expectEqual(
        GestureLatchStatus.capacity_full,
        surf.beginGesture(f_latest.surface_incarnation, f_latest.presentation_frame_id, 999, 0).status,
    );

    surf.recreate();
    try std.testing.expectEqual(@as(usize, 0), surf.latched_gesture_count);
    surf.assertGestureInvariants();
    try std.testing.expectEqual(
        GestureLatchStatus.stale_incarnation,
        surf.continueGesture(f_latest.surface_incarnation, 1).status,
    );
    try std.testing.expectEqual(
        GestureLatchStatus.not_latched,
        surf.continueGesture(surf.frame.surface_incarnation, 1).status,
    );
}

test "DualTrackSurface gesture latching rejects missing targets and reused node incarnations" {
    const alloc = std.testing.allocator;
    const surf = try alloc.create(DualTrackSurface);
    defer alloc.destroy(surf);
    surf.initInPlace(11, ActionCapabilities.uiButton(), .media_frame);

    const btn_a = SemanticNode.init(42, "Save", ActionCapabilities.uiButton(), true, .{ 10, 10, 80, 40 });
    surf.publishSemantic(&.{btn_a});
    const f1 = surf.presentFrame(640, 480, 0xA001, true);

    try std.testing.expectEqual(
        GestureLatchStatus.target_not_found,
        surf.beginGesture(f1.surface_incarnation, f1.presentation_frame_id, 5, 999).status,
    );
    try std.testing.expectEqual(@as(usize, 0), surf.latched_gesture_count);

    try std.testing.expectEqual(
        GestureLatchStatus.accepted,
        surf.beginGesture(f1.surface_incarnation, f1.presentation_frame_id, 5, 42).status,
    );
    try std.testing.expectEqual(
        GestureLatchStatus.accepted,
        surf.continueGesture(f1.surface_incarnation, 5).status,
    );

    surf.publishSemantic(&.{});
    try std.testing.expectEqual(
        GestureLatchStatus.target_stale,
        surf.continueGesture(f1.surface_incarnation, 5).status,
    );

    const btn_reused = SemanticNode.init(42, "Delete", ActionCapabilities.uiButton(), true, .{ 10, 10, 80, 40 });
    surf.publishSemantic(&.{btn_reused});
    try std.testing.expectEqual(
        GestureLatchStatus.target_stale,
        surf.continueGesture(f1.surface_incarnation, 5).status,
    );

    try std.testing.expectEqual(
        GestureLatchStatus.target_stale,
        surf.beginGesture(f1.surface_incarnation, f1.presentation_frame_id, 6, 42).status,
    );
    try std.testing.expectEqual(
        GestureLatchStatus.accepted,
        surf.endGesture(f1.surface_incarnation, 5).status,
    );
    surf.assertGestureInvariants();
}
