const std = @import("std");
const assert = std.debug.assert;
const protocol = @import("protocol.zig");
const a11y = @import("a11y.zig");

pub const MULTIPLEX_MAGIC: u32 = 0x45545632; // "ETV2"
pub const MULTIPLEX_VERSION: u16 = 2;
pub const MAX_SURFACE_NODES: usize = a11y.MAX_SURFACE_ACTIONS;
pub const MAX_RETAINED_SNAPSHOTS: usize = 8;
pub const RELIABLE_INPUT_CAP: usize = 64;
pub const MAX_NODE_LABEL: usize = 64;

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

    pub fn init(
        track: TrackKind,
        surface_id: u32,
        frame: FrameIdentity,
        seq: u64,
        payload: []const u8,
    ) MultiplexHeader {
        const is_media = (track == .media_frame);
        return .{
            .track = @backingInt(track),
            .flags = if (is_media) FLAG_DROPPABLE else FLAG_RELIABLE,
            .surface_id = surface_id,
            .payload_len = @intCast(payload.len),
            .payload_crc32 = std.hash.Crc32.hash(payload),
            .frame = frame,
            .seq = seq,
        };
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

    pub fn fromBytes(bytes: *const [64]u8, payload: []const u8) error{
        InvalidMagic,
        UnsupportedVersion,
        InvalidTrack,
        PayloadLengthMismatch,
        ChecksumMismatch,
    }!MultiplexHeader {
        const magic = std.mem.readInt(u32, bytes[0..4], .little);
        if (magic != MULTIPLEX_MAGIC) return error.InvalidMagic;
        const version = std.mem.readInt(u16, bytes[4..6], .little);
        if (version != MULTIPLEX_VERSION) return error.UnsupportedVersion;
        _ = std.enums.fromInt(TrackKind, bytes[6]) orelse return error.InvalidTrack;
        const payload_len = std.mem.readInt(u32, bytes[12..16], .little);
        if (payload.len != payload_len) return error.PayloadLengthMismatch;
        const expected_crc = std.mem.readInt(u32, bytes[16..20], .little);
        if (std.hash.Crc32.hash(payload) != expected_crc) return error.ChecksumMismatch;

        return .{
            .magic = magic,
            .version = version,
            .track = bytes[6],
            .flags = bytes[7],
            .surface_id = std.mem.readInt(u32, bytes[8..12], .little),
            .payload_len = payload_len,
            .payload_crc32 = expected_crc,
            .reserved = std.mem.readInt(u32, bytes[20..24], .little),
            .frame = .{
                .surface_incarnation = std.mem.readInt(u64, bytes[24..32], .little),
                .presentation_frame_id = std.mem.readInt(u64, bytes[32..40], .little),
                .hit_test_snapshot_id = std.mem.readInt(u64, bytes[40..48], .little),
                .action_gen = std.mem.readInt(u64, bytes[48..56], .little),
            },
            .seq = std.mem.readInt(u64, bytes[56..64], .little),
        };
    }
};

/// Semantic node wrapper unifying `etch_v2` capability-typed nodes with `src/a11y.zig`'s `ActionItem`.
pub const SemanticNode = struct {
    node_id: u32 = 0,
    capabilities: ActionCapabilities = .{},
    enabled: bool = true,
    focused: bool = false,
    checked: bool = false,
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

    pub fn toActionItem(self: SemanticNode) a11y.ActionItem {
        var item = a11y.ActionItem.initWithCaps(
            self.node_id,
            self.label[0..@min(@as(usize, self.label_len), MAX_NODE_LABEL)],
            self.capabilities.toU16(),
            self.enabled,
            self.rect,
        );
        item.focused = self.focused;
        item.checked = self.checked;
        return item;
    }

    pub fn fromActionItem(item: a11y.ActionItem) SemanticNode {
        return .{
            .node_id = item.action_id,
            .capabilities = ActionCapabilities.fromU16(item.capabilities_mask),
            .enabled = item.enabled,
            .focused = item.focused,
            .checked = item.checked,
            .rect = item.rect,
            .label_len = item.label_len,
            .label = item.label,
        };
    }

    pub fn containsPoint(self: *const SemanticNode, x: f32, y: f32) bool {
        if (self.rect[2] <= 0.0 or self.rect[3] <= 0.0) return false;
        return x >= self.rect[0] and x <= (self.rect[0] + self.rect[2]) and
            y >= self.rect[1] and y <= (self.rect[1] + self.rect[3]);
    }
};

/// Retained hit-test snapshot backed directly by `a11y.ActionItem` entries from `a11y.ActionSurface`.
pub const HitTestSnapshot = struct {
    valid: bool = false,
    frame: FrameIdentity = .{},
    item_count: usize = 0,
    items: [MAX_SURFACE_NODES]a11y.ActionItem = @splat(.{}),

    pub fn hitTestTopmost(self: *const HitTestSnapshot, x: f32, y: f32) ?*const a11y.ActionItem {
        var i: usize = self.item_count;
        while (i > 0) {
            i -= 1;
            if (self.items[i].containsPoint(x, y)) {
                return &self.items[i];
            }
        }
        return null;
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

    // Latest-wins droppable media channel
    pending_media: MediaFrameSlot = .{},
    dropped_media_frames: u64 = 0,

    // Ordered reliable input channel (never drops key_up or reorders inputs)
    input_ring: [RELIABLE_INPUT_CAP]protocol.Command = @splat(.{}),
    input_head: usize = 0,
    input_tail: usize = 0,
    next_wire_seq: u64 = 1,

    pub fn init(surface_id: u32, surface_capabilities: ActionCapabilities, mode: PresentationMode) DualTrackSurface {
        const sid = if (surface_id != 0) surface_id else 1;
        return .{
            .surface_id = sid,
            .surface_capabilities = surface_capabilities,
            .presentation_mode = mode,
            .action_surface = a11y.ActionSurface.init(sid),
            .frame = .{
                .surface_incarnation = 1,
                .presentation_frame_id = 0,
                .hit_test_snapshot_id = 0,
                .action_gen = 0,
            },
        };
    }

    /// Simulates destroying and recreating a surface reusing the same `surface_id`.
    /// Bumps `surface_incarnation` and clears retained snapshots and unread media frames so stale
    /// frames from the previous incarnation can never match, while preserving any unread commands
    /// in the ordered reliable input ring so queued `key_up` releases are never silently dropped.
    pub fn recreate(self: *DualTrackSurface) void {
        self.frame.surface_incarnation += 1;
        self.frame.presentation_frame_id = 0;
        self.frame.hit_test_snapshot_id = 0;
        self.action_surface.reset();
        self.frame.action_gen = self.action_surface.generation;
        for (&self.snapshots) |*s| s.valid = false;
        self.snapshot_write_cursor = 0;
        self.pending_media.valid = false;
    }

    pub fn findLiveItem(self: *const DualTrackSurface, node_id: u32) ?*const a11y.ActionItem {
        return self.action_surface.findById(node_id);
    }

    /// Publishes live `a11y.ActionItem` descriptors directly into the underlying `ActionSurface`
    /// and synchronizes `frame.action_gen` with `action_surface.generation`.
    pub fn publishActionItems(self: *DualTrackSurface, items: []const a11y.ActionItem) void {
        self.action_surface.publish(items);
        self.frame.action_gen = self.action_surface.generation;
    }

    /// Publishes capability-typed `SemanticNode` descriptors into the underlying `ActionSurface`.
    /// Advances `action_gen` only when the ordered `(node_id, enabled, capabilities)` set changes;
    /// scrolling or panning geometry updates keep `action_gen` stable and preserve focus.
    pub fn publishSemantic(self: *DualTrackSurface, new_nodes: []const SemanticNode) void {
        var items: [MAX_SURFACE_NODES]a11y.ActionItem = @splat(.{});
        var count: usize = 0;
        for (new_nodes) |raw| {
            if (raw.node_id == 0) continue;
            var dup = false;
            for (items[0..count]) |existing| {
                if (existing.action_id == raw.node_id) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;
            if (count >= MAX_SURFACE_NODES) break;
            items[count] = raw.toActionItem();
            count += 1;
        }
        self.publishActionItems(items[0..count]);
    }

    /// Presents a new visual frame. Overwrites any unread media frame (counting it as dropped)
    /// and optionally retains a hit-test snapshot of `action_surface` bound to the new `presentation_frame_id`.
    pub fn presentFrame(
        self: *DualTrackSurface,
        width: u32,
        height: u32,
        payload_hash: u64,
        retain_hit_test_snapshot: bool,
    ) FrameIdentity {
        self.frame.action_gen = self.action_surface.generation;
        self.frame.presentation_frame_id += 1;
        if (retain_hit_test_snapshot) {
            self.frame.hit_test_snapshot_id += 1;
            const snap = &self.snapshots[self.snapshot_write_cursor];
            snap.valid = true;
            snap.frame = self.frame;
            const live_count: usize = @intCast(self.action_surface.count);
            snap.item_count = live_count;
            for (0..live_count) |i| {
                snap.items[i] = self.action_surface.items[i];
            }
            self.snapshot_write_cursor = (self.snapshot_write_cursor + 1) % MAX_RETAINED_SNAPSHOTS;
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
        for (&self.snapshots) |*s| {
            if (s.valid and
                s.frame.surface_incarnation == self.frame.surface_incarnation and
                s.frame.presentation_frame_id == presentation_frame_id)
            {
                return s;
            }
        }
        return null;
    }

    /// Resolves an ID-addressed action (`invokeById`, `pickById`, `setValueById`, etc.).
    /// Strictly validates `surface_incarnation`, `action_gen` (unless `allow_revalidate` is true
    /// and the node still exists, is enabled, and supports `kind`), and capability bitmasks.
    pub fn resolveActionById(
        self: *const DualTrackSurface,
        expected_incarnation: u64,
        expected_action_gen: u64,
        node_id: u32,
        kind: SemanticActionKind,
        allow_revalidate: bool,
    ) ActionOutcome {
        if (expected_incarnation != self.frame.surface_incarnation) {
            return .{ .status = .stale_incarnation, .latest_frame = self.frame };
        }
        if (!self.surface_capabilities.supports(kind)) {
            return .{ .status = .unsupported_action, .latest_frame = self.frame };
        }
        if (expected_action_gen != self.frame.action_gen and !allow_revalidate) {
            return .{ .status = .stale_generation, .latest_frame = self.frame };
        }
        const live = self.findLiveItem(node_id) orelse {
            return .{ .status = .target_not_found, .latest_frame = self.frame };
        };
        if (!live.enabled) {
            return .{ .status = .target_disabled, .resolved_node_id = node_id, .latest_frame = self.frame };
        }
        const live_caps = ActionCapabilities.fromU16(live.capabilities_mask);
        if (!live_caps.supports(kind)) {
            return .{ .status = .unsupported_action, .resolved_node_id = node_id, .latest_frame = self.frame };
        }
        return .{ .status = .accepted, .resolved_node_id = node_id, .latest_frame = self.frame };
    }

    /// Resolves a spatial click/pick `(x, y)` referencing the `presentation_frame_id` the viewer
    /// last displayed. Resolves against the retained hit-test snapshot for that frame (never
    /// silently clicking a newer frame's occupant), then revalidates the resolved `action_id`
    /// against live `action_surface` state. Returns `expired_frame` if the retained snapshot has aged out.
    pub fn resolveSpatialAction(
        self: *const DualTrackSurface,
        expected_incarnation: u64,
        expected_frame_id: u64,
        x: f32,
        y: f32,
        kind: SemanticActionKind,
    ) ActionOutcome {
        if (expected_incarnation != self.frame.surface_incarnation) {
            return .{ .status = .stale_incarnation, .latest_frame = self.frame };
        }
        if (!self.surface_capabilities.supports(kind)) {
            return .{ .status = .unsupported_action, .latest_frame = self.frame };
        }
        const snap = self.findRetainedSnapshot(expected_frame_id) orelse {
            return .{ .status = .expired_frame, .latest_frame = self.frame };
        };
        const hit = snap.hitTestTopmost(x, y) orelse {
            return .{ .status = .target_not_found, .latest_frame = self.frame };
        };
        const live = self.findLiveItem(hit.action_id) orelse {
            return .{ .status = .target_not_found, .latest_frame = self.frame };
        };
        if (!live.enabled) {
            return .{ .status = .target_disabled, .resolved_node_id = live.action_id, .latest_frame = self.frame };
        }
        const live_caps = ActionCapabilities.fromU16(live.capabilities_mask);
        if (!live_caps.supports(kind)) {
            return .{ .status = .unsupported_action, .resolved_node_id = live.action_id, .latest_frame = self.frame };
        }
        return .{ .status = .accepted, .resolved_node_id = live.action_id, .latest_frame = self.frame };
    }
};

comptime {
    assert(@sizeOf(ActionCapabilities) == 2);
    assert(@sizeOf(FrameIdentity) == 32);
    assert(@sizeOf(MultiplexHeader) == 64);
    assert(ActionCapabilities.uiButton().toU16() == a11y.ActionItem.DEFAULT_UI_BUTTON_CAPS);
}

test "MultiplexHeader 64-byte wire round-trip and CRC32 tamper detection" {
    const payload = "etch-dual-track-v2-payload";
    const fid: FrameIdentity = .{
        .surface_incarnation = 3,
        .presentation_frame_id = 42,
        .hit_test_snapshot_id = 17,
        .action_gen = 9,
    };
    const hdr = MultiplexHeader.init(.semantic_snapshot, 5, fid, 99, payload);
    const wire = hdr.toBytes();
    const decoded = try MultiplexHeader.fromBytes(&wire, payload);
    try std.testing.expectEqual(hdr.surface_id, decoded.surface_id);
    try std.testing.expectEqual(hdr.frame.surface_incarnation, decoded.frame.surface_incarnation);
    try std.testing.expectEqual(hdr.frame.presentation_frame_id, decoded.frame.presentation_frame_id);
    try std.testing.expectEqual(hdr.frame.hit_test_snapshot_id, decoded.frame.hit_test_snapshot_id);
    try std.testing.expectEqual(hdr.frame.action_gen, decoded.frame.action_gen);
    try std.testing.expectEqual(MultiplexHeader.FLAG_RELIABLE, decoded.flags);

    try std.testing.expectError(error.ChecksumMismatch, MultiplexHeader.fromBytes(&wire, "etch-dual-track-v2-tamperd"));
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

test "3D scene prop capability enforcement and decoupled reliable input vs droppable media" {
    const caps = ActionCapabilities.merge(ActionCapabilities.uiButton(), ActionCapabilities.sceneProp());
    var surf = DualTrackSurface.init(2, caps, .media_frame);

    const nodes = [_]SemanticNode{
        SemanticNode.init(301, "H09_WB_Dining_Rug", ActionCapabilities.sceneProp(), true, .{ 100, 100, 140, 90 }),
        SemanticNode.init(302, "Save & play", ActionCapabilities.uiButton(), true, .{ 500, 12, 110, 32 }),
    };
    surf.publishSemantic(&nodes);
    const f1 = surf.presentFrame(1280, 720, 0x1111, true);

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
    for (0..5) |i| {
        _ = surf.presentFrame(1280, 720, 0x2000 + @as(u64, @intCast(i)), false);
    }
    try std.testing.expect(surf.dropped_media_frames >= 5);

    const c1 = surf.popReliableInput() orelse return error.TestUnexpectedResult;
    const c2 = surf.popReliableInput() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, @backingInt(protocol.InputKind.key_down)), c1.payload.forward_input.input_kind);
    try std.testing.expectEqual(@as(u8, @backingInt(protocol.InputKind.key_up)), c2.payload.forward_input.input_kind);
    try std.testing.expect(surf.popReliableInput() == null);

    // Direct ActionSurface.invokeById on a 3D scene prop without CAP_INVOKE must also reject.
    var inbox: a11y.ActionInbox(16) = .{};
    const nodes_prop_only = [_]SemanticNode{
        SemanticNode.init(301, "H09_WB_Dining_Rug", ActionCapabilities.sceneProp(), true, .{ 100, 100, 140, 90 }),
        SemanticNode.init(302, "Save & play", ActionCapabilities.uiButton(), true, .{ 500, 12, 110, 32 }),
    };
    surf.publishSemantic(&nodes_prop_only);
    try std.testing.expectError(error.ActionDisabled, surf.action_surface.invokeById(301, .uia_invoke, &inbox));
    try std.testing.expectError(error.ActionDisabled, surf.action_surface.invokeAtPoint(150.0, 140.0, &inbox));

    // Deduplication before capacity limit in publishSemantic: 32 copies of 301 followed by 302 retains both.
    var dup_nodes: [33]SemanticNode = undefined;
    for (0..32) |i| {
        dup_nodes[i] = nodes_prop_only[0];
    }
    dup_nodes[32] = nodes_prop_only[1];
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
