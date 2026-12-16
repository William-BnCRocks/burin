const std = @import("std");
const etch_v2 = @import("etch_v2.zig");
const h264 = @import("etch_h264.zig");
const mobile = @import("mobile.zig");

pub const MEDIA_HEADER_BYTES: usize = 32;
pub const TOUCH_BATCH_HEADER_BYTES: usize = 16;
pub const WIRE_TOUCH_POINT_BYTES: usize = 24;
pub const DEVICE_CAPS_BYTES: usize = 48;
pub const SEMANTIC_ACTION_BYTES: usize = 32;
pub const MAX_MEDIA_FRAME_BYTES: usize = etch_v2.MAX_MULTIPLEX_PAYLOAD_LEN - MEDIA_HEADER_BYTES;

pub const MediaCodec = enum(u8) {
    rgba8 = 0,
    jpeg = 1,
    webp = 2,
    h264 = 3,
    dirty_tile_rgba8 = 4,
};

pub const BridgePlatform = enum(u8) {
    unknown = 0,
    ios = 1,
    android = 2,
    web = 3,
    desktop = 4,
};

pub const BridgeInputKind = enum(u8) {
    touch_batch = 1,
    device_caps = 2,
    semantic_action = 3,
};

pub const CodecMask = packed struct(u8) {
    rgba8: bool = true,
    jpeg: bool = true,
    webp: bool = false,
    h264: bool = false,
    dirty_tile_rgba8: bool = false,
    _reserved: u3 = 0,

    pub fn toU8(self: CodecMask) u8 {
        return @bitCast(self);
    }

    pub fn fromU8(raw: u8) CodecMask {
        var mask: CodecMask = @bitCast(raw);
        mask._reserved = 0;
        return mask;
    }

    pub fn supports(self: CodecMask, codec: MediaCodec) bool {
        return switch (codec) {
            .rgba8 => self.rgba8,
            .jpeg => self.jpeg,
            .webp => self.webp,
            .h264 => self.h264,
            .dirty_tile_rgba8 => self.dirty_tile_rgba8,
        };
    }
};

pub const MediaFramePayloadHeader = struct {
    codec: MediaCodec = .rgba8,
    orientation: u8 = @backingInt(mobile.ScreenOrientation.portrait),
    flags: u8 = FLAG_KEYFRAME,
    reserved: u8 = 0,
    width: u32 = 0,
    height: u32 = 0,
    stride_bytes: u32 = 0,
    dirty_x: u16 = 0,
    dirty_y: u16 = 0,
    dirty_w: u16 = 0,
    dirty_h: u16 = 0,
    dpr_x100: u16 = 100,
    reserved2: u16 = 0,
    timestamp_ms: u32 = 0,

    pub const FLAG_KEYFRAME: u8 = 1 << 0;

    pub fn validate(self: MediaFramePayloadHeader, pixel_len: usize) error{InvalidMediaHeader}!void {
        if (self.width == 0 or self.height == 0 or
            self.width > mobile.max_dimension or self.height > mobile.max_dimension)
        {
            return error.InvalidMediaHeader;
        }
        if (self.dpr_x100 < 50 or self.dpr_x100 > 400) return error.InvalidMediaHeader;
        if (self.orientation > @backingInt(mobile.ScreenOrientation.portrait_upside_down)) {
            return error.InvalidMediaHeader;
        }
        if (self.reserved != 0 or self.reserved2 != 0) return error.InvalidMediaHeader;
        if (pixel_len == 0 or pixel_len > MAX_MEDIA_FRAME_BYTES) return error.InvalidMediaHeader;
        if (@as(u32, self.dirty_x) + @as(u32, self.dirty_w) > self.width) return error.InvalidMediaHeader;
        if (@as(u32, self.dirty_y) + @as(u32, self.dirty_h) > self.height) return error.InvalidMediaHeader;
        if (self.codec == .rgba8) {
            const min_row: u64 = @as(u64, self.width) * 4;
            if (@as(u64, self.stride_bytes) < min_row) return error.InvalidMediaHeader;
            const required: u64 = @as(u64, self.stride_bytes) * @as(u64, self.height);
            if (pixel_len < required) return error.InvalidMediaHeader;
        } else if (self.codec == .dirty_tile_rgba8) {
            if (self.dirty_w == 0 or self.dirty_h == 0) return error.InvalidMediaHeader;
            const min_row: u64 = @as(u64, self.dirty_w) * 4;
            if (@as(u64, self.stride_bytes) < min_row) return error.InvalidMediaHeader;
            const required: u64 = @as(u64, self.stride_bytes) * @as(u64, self.dirty_h);
            if (pixel_len < required) return error.InvalidMediaHeader;
        }
    }

    /// Validate encoded framing in addition to the generic media metadata.
    pub fn validateH264(self: MediaFramePayloadHeader, bytes: []const u8) !void {
        try self.validate(bytes.len);
        if (self.codec != .h264 or self.flags > FLAG_KEYFRAME or self.stride_bytes != 0 or
            self.dirty_x != 0 or self.dirty_y != 0 or self.dirty_w != 0 or self.dirty_h != 0)
            return error.InvalidMediaHeader;
        try h264.validate(bytes, self.flags == FLAG_KEYFRAME);
    }

    pub fn sameVideoFormat(self: MediaFramePayloadHeader, previous: MediaFramePayloadHeader) bool {
        return self.codec == previous.codec and self.width == previous.width and
            self.height == previous.height and self.dpr_x100 == previous.dpr_x100 and
            self.orientation == previous.orientation;
    }

    pub fn toBytes(self: MediaFramePayloadHeader) [MEDIA_HEADER_BYTES]u8 {
        var out: [MEDIA_HEADER_BYTES]u8 = @splat(0);
        out[0] = @backingInt(self.codec);
        out[1] = self.orientation;
        out[2] = self.flags;
        out[3] = self.reserved;
        std.mem.writeInt(u32, out[4..8], self.width, .little);
        std.mem.writeInt(u32, out[8..12], self.height, .little);
        std.mem.writeInt(u32, out[12..16], self.stride_bytes, .little);
        std.mem.writeInt(u16, out[16..18], self.dirty_x, .little);
        std.mem.writeInt(u16, out[18..20], self.dirty_y, .little);
        std.mem.writeInt(u16, out[20..22], self.dirty_w, .little);
        std.mem.writeInt(u16, out[22..24], self.dirty_h, .little);
        std.mem.writeInt(u16, out[24..26], self.dpr_x100, .little);
        std.mem.writeInt(u16, out[26..28], self.reserved2, .little);
        std.mem.writeInt(u32, out[28..32], self.timestamp_ms, .little);
        return out;
    }

    pub fn fromBytes(bytes: []const u8) error{InvalidMediaHeader}!MediaFramePayloadHeader {
        if (bytes.len < MEDIA_HEADER_BYTES) return error.InvalidMediaHeader;
        const codec = std.enums.fromInt(MediaCodec, bytes[0]) orelse return error.InvalidMediaHeader;
        const hdr: MediaFramePayloadHeader = .{
            .codec = codec,
            .orientation = bytes[1],
            .flags = bytes[2],
            .reserved = bytes[3],
            .width = std.mem.readInt(u32, bytes[4..8], .little),
            .height = std.mem.readInt(u32, bytes[8..12], .little),
            .stride_bytes = std.mem.readInt(u32, bytes[12..16], .little),
            .dirty_x = std.mem.readInt(u16, bytes[16..18], .little),
            .dirty_y = std.mem.readInt(u16, bytes[18..20], .little),
            .dirty_w = std.mem.readInt(u16, bytes[20..22], .little),
            .dirty_h = std.mem.readInt(u16, bytes[22..24], .little),
            .dpr_x100 = std.mem.readInt(u16, bytes[24..26], .little),
            .reserved2 = std.mem.readInt(u16, bytes[26..28], .little),
            .timestamp_ms = std.mem.readInt(u32, bytes[28..32], .little),
        };
        try hdr.validate(bytes.len - MEDIA_HEADER_BYTES);
        return hdr;
    }
};

pub const WireDeviceCaps = struct {
    platform: BridgePlatform = .ios,
    orientation: u8 = @backingInt(mobile.ScreenOrientation.portrait),
    codec_mask: CodecMask = .{},
    width_dp: u32 = 390,
    height_dp: u32 = 844,
    dpr_x100: u16 = 300,
    max_touch_points: u8 = mobile.max_touch_points,
    safe_area: mobile.SafeAreaInsets = .{},
    keyboard_inset_bottom: f32 = 0.0,
    surface_caps: etch_v2.ActionCapabilities = .{
        .invoke = true,
        .toggle = true,
        .focus = true,
        .set_value = true,
        .scroll = true,
        .navigate = true,
        .pick = true,
    },

    pub fn validate(self: WireDeviceCaps) error{InvalidDeviceCaps}!void {
        if (self.width_dp == 0 or self.height_dp == 0 or
            self.width_dp > mobile.max_dimension or self.height_dp > mobile.max_dimension)
        {
            return error.InvalidDeviceCaps;
        }
        if (self.dpr_x100 < 50 or self.dpr_x100 > 400) return error.InvalidDeviceCaps;
        if (self.orientation > @backingInt(mobile.ScreenOrientation.portrait_upside_down)) {
            return error.InvalidDeviceCaps;
        }
        if (self.max_touch_points == 0 or self.max_touch_points > mobile.max_touch_points) {
            return error.InvalidDeviceCaps;
        }
        if (!self.safe_area.isValid()) return error.InvalidDeviceCaps;
        if (!std.math.isFinite(self.keyboard_inset_bottom) or self.keyboard_inset_bottom < 0.0) {
            return error.InvalidDeviceCaps;
        }
    }

    pub fn scaleFactor(self: WireDeviceCaps) f32 {
        return @as(f32, @floatFromInt(self.dpr_x100)) / 100.0;
    }

    pub fn toBytes(self: WireDeviceCaps) [DEVICE_CAPS_BYTES]u8 {
        var out: [DEVICE_CAPS_BYTES]u8 = @splat(0);
        out[0] = @backingInt(BridgeInputKind.device_caps);
        out[1] = @backingInt(self.platform);
        out[2] = self.orientation;
        out[3] = self.codec_mask.toU8();
        std.mem.writeInt(u32, out[4..8], self.width_dp, .little);
        std.mem.writeInt(u32, out[8..12], self.height_dp, .little);
        std.mem.writeInt(u16, out[12..14], self.dpr_x100, .little);
        out[14] = self.max_touch_points;
        out[15] = 0;
        writeF32Le(out[16..20], self.safe_area.top);
        writeF32Le(out[20..24], self.safe_area.right);
        writeF32Le(out[24..28], self.safe_area.bottom);
        writeF32Le(out[28..32], self.safe_area.left);
        writeF32Le(out[32..36], self.keyboard_inset_bottom);
        std.mem.writeInt(u16, out[36..38], self.surface_caps.toU16(), .little);
        return out;
    }

    pub fn fromBytes(bytes: []const u8) error{InvalidDeviceCaps}!WireDeviceCaps {
        if (bytes.len != DEVICE_CAPS_BYTES) return error.InvalidDeviceCaps;
        if (bytes[0] != @backingInt(BridgeInputKind.device_caps)) return error.InvalidDeviceCaps;
        const platform = std.enums.fromInt(BridgePlatform, bytes[1]) orelse return error.InvalidDeviceCaps;
        if (bytes[15] != 0) return error.InvalidDeviceCaps;
        for (bytes[38..DEVICE_CAPS_BYTES]) |b| {
            if (b != 0) return error.InvalidDeviceCaps;
        }
        const caps: WireDeviceCaps = .{
            .platform = platform,
            .orientation = bytes[2],
            .codec_mask = CodecMask.fromU8(bytes[3]),
            .width_dp = std.mem.readInt(u32, bytes[4..8], .little),
            .height_dp = std.mem.readInt(u32, bytes[8..12], .little),
            .dpr_x100 = std.mem.readInt(u16, bytes[12..14], .little),
            .max_touch_points = bytes[14],
            .safe_area = .{
                .top = readF32Le(bytes[16..20]),
                .right = readF32Le(bytes[20..24]),
                .bottom = readF32Le(bytes[24..28]),
                .left = readF32Le(bytes[28..32]),
            },
            .keyboard_inset_bottom = readF32Le(bytes[32..36]),
            .surface_caps = etch_v2.ActionCapabilities.fromU16(std.mem.readInt(u16, bytes[36..38], .little)),
        };
        try caps.validate();
        return caps;
    }
};

pub const WireTouchBatch = struct {
    count: u8 = 0,
    flags: u16 = 0,
    timestamp_ms: u32 = 0,
    viewport_w: u32 = 0,
    viewport_h: u32 = 0,
    points: [mobile.max_touch_points]mobile.TouchPoint = @splat(.{}),

    pub const FLAG_RESOLVE_SPATIAL: u16 = 1 << 0;

    pub fn slice(self: *const WireTouchBatch) []const mobile.TouchPoint {
        return self.points[0..@min(@as(usize, self.count), self.points.len)];
    }

    pub fn primaryPointIndex(self: *const WireTouchBatch) usize {
        for (self.slice(), 0..) |pt, idx| {
            if (pt.is_primary != 0) return idx;
        }
        return 0;
    }

    pub fn primaryPoint(self: *const WireTouchBatch) mobile.TouchPoint {
        return self.points[self.primaryPointIndex()];
    }

    pub fn encodedLen(self: WireTouchBatch) usize {
        return TOUCH_BATCH_HEADER_BYTES + @as(usize, self.count) * WIRE_TOUCH_POINT_BYTES;
    }

    pub fn validate(self: *const WireTouchBatch) error{InvalidTouchBatch}!void {
        if (self.count == 0 or self.count > mobile.max_touch_points) return error.InvalidTouchBatch;
        if (self.viewport_w == 0 or self.viewport_h == 0 or
            self.viewport_w > mobile.max_dimension or self.viewport_h > mobile.max_dimension)
        {
            return error.InvalidTouchBatch;
        }
        for (self.points[0..self.count], 0..) |pt, i| {
            if (pt.phase > @backingInt(mobile.TouchPhase.cancelled)) return error.InvalidTouchBatch;
            if (!std.math.isFinite(pt.logical_x) or !std.math.isFinite(pt.logical_y) or
                !std.math.isFinite(pt.pressure) or !std.math.isFinite(pt.radius_px))
            {
                return error.InvalidTouchBatch;
            }
            if (pt.pressure < 0.0 or pt.pressure > 1.0 or pt.radius_px < 0.0) return error.InvalidTouchBatch;
            for (self.points[0..i]) |prev| {
                if (prev.touch_id == pt.touch_id) return error.InvalidTouchBatch;
            }
        }
    }

    pub fn encode(self: *const WireTouchBatch, out: []u8) error{ InvalidTouchBatch, BufferTooSmall }![]u8 {
        try self.validate();
        const needed = self.encodedLen();
        if (out.len < needed) return error.BufferTooSmall;
        out[0] = @backingInt(BridgeInputKind.touch_batch);
        out[1] = self.count;
        std.mem.writeInt(u16, out[2..4], self.flags, .little);
        std.mem.writeInt(u32, out[4..8], self.timestamp_ms, .little);
        std.mem.writeInt(u32, out[8..12], self.viewport_w, .little);
        std.mem.writeInt(u32, out[12..16], self.viewport_h, .little);
        for (self.points[0..self.count], 0..) |pt, i| {
            const base = TOUCH_BATCH_HEADER_BYTES + i * WIRE_TOUCH_POINT_BYTES;
            std.mem.writeInt(u32, out[base..][0..4], pt.touch_id, .little);
            out[base + 4] = pt.phase;
            out[base + 5] = pt.is_primary;
            out[base + 6] = 0;
            out[base + 7] = 0;
            writeF32Le(out[base + 8 ..][0..4], pt.logical_x);
            writeF32Le(out[base + 12 ..][0..4], pt.logical_y);
            writeF32Le(out[base + 16 ..][0..4], pt.pressure);
            writeF32Le(out[base + 20 ..][0..4], pt.radius_px);
        }
        return out[0..needed];
    }

    pub fn decode(bytes: []const u8, surface_id: u32) error{InvalidTouchBatch}!WireTouchBatch {
        if (bytes.len < TOUCH_BATCH_HEADER_BYTES) return error.InvalidTouchBatch;
        if (bytes[0] != @backingInt(BridgeInputKind.touch_batch)) return error.InvalidTouchBatch;
        const count = bytes[1];
        if (count == 0 or count > mobile.max_touch_points) return error.InvalidTouchBatch;
        const expected = TOUCH_BATCH_HEADER_BYTES + @as(usize, count) * WIRE_TOUCH_POINT_BYTES;
        if (bytes.len != expected) return error.InvalidTouchBatch;
        var batch: WireTouchBatch = .{
            .count = count,
            .flags = std.mem.readInt(u16, bytes[2..4], .little),
            .timestamp_ms = std.mem.readInt(u32, bytes[4..8], .little),
            .viewport_w = std.mem.readInt(u32, bytes[8..12], .little),
            .viewport_h = std.mem.readInt(u32, bytes[12..16], .little),
        };
        for (0..count) |i| {
            const base = TOUCH_BATCH_HEADER_BYTES + i * WIRE_TOUCH_POINT_BYTES;
            if (bytes[base + 6] != 0 or bytes[base + 7] != 0) return error.InvalidTouchBatch;
            batch.points[i] = .{
                .touch_id = std.mem.readInt(u32, bytes[base..][0..4], .little),
                .surface_id = surface_id,
                .phase = bytes[base + 4],
                .is_primary = bytes[base + 5],
                .logical_x = readF32Le(bytes[base + 8 ..][0..4]),
                .logical_y = readF32Le(bytes[base + 12 ..][0..4]),
                .pressure = readF32Le(bytes[base + 16 ..][0..4]),
                .radius_px = readF32Le(bytes[base + 20 ..][0..4]),
            };
        }
        try batch.validate();
        return batch;
    }
};

pub const WireSemanticAction = struct {
    action_kind: etch_v2.SemanticActionKind = .invoke,
    node_id: u32 = 0,
    x: f32 = 0.0,
    y: f32 = 0.0,
    value_f32: f32 = 0.0,
    flags: u32 = 0,

    pub const FLAG_SPATIAL: u32 = 1 << 0;
    pub const FLAG_ALLOW_REVALIDATE: u32 = 1 << 1;

    pub fn validate(self: WireSemanticAction) error{InvalidSemanticAction}!void {
        if (!std.math.isFinite(self.x) or !std.math.isFinite(self.y) or !std.math.isFinite(self.value_f32)) {
            return error.InvalidSemanticAction;
        }
    }

    pub fn toBytes(self: WireSemanticAction) [SEMANTIC_ACTION_BYTES]u8 {
        var out: [SEMANTIC_ACTION_BYTES]u8 = @splat(0);
        out[0] = @backingInt(BridgeInputKind.semantic_action);
        out[1] = @backingInt(self.action_kind);
        std.mem.writeInt(u32, out[4..8], self.node_id, .little);
        writeF32Le(out[8..12], self.x);
        writeF32Le(out[12..16], self.y);
        writeF32Le(out[16..20], self.value_f32);
        std.mem.writeInt(u32, out[20..24], self.flags, .little);
        return out;
    }

    pub fn fromBytes(bytes: []const u8) error{InvalidSemanticAction}!WireSemanticAction {
        if (bytes.len != SEMANTIC_ACTION_BYTES) return error.InvalidSemanticAction;
        if (bytes[0] != @backingInt(BridgeInputKind.semantic_action)) return error.InvalidSemanticAction;
        if (bytes[2] != 0 or bytes[3] != 0) return error.InvalidSemanticAction;
        for (bytes[24..SEMANTIC_ACTION_BYTES]) |b| {
            if (b != 0) return error.InvalidSemanticAction;
        }
        const action_kind = std.enums.fromInt(etch_v2.SemanticActionKind, bytes[1]) orelse return error.InvalidSemanticAction;
        const action: WireSemanticAction = .{
            .action_kind = action_kind,
            .node_id = std.mem.readInt(u32, bytes[4..8], .little),
            .x = readF32Le(bytes[8..12]),
            .y = readF32Le(bytes[12..16]),
            .value_f32 = readF32Le(bytes[16..20]),
            .flags = std.mem.readInt(u32, bytes[20..24], .little),
        };
        try action.validate();
        return action;
    }
};

pub const IngestOutcomeKind = enum(u8) {
    media_frame_accepted,
    media_frame_dropped_stale,
    device_caps_applied,
    touch_forwarded,
    touch_rejected_expired_frame,
    touch_rejected_stale_incarnation,
    touch_rejected_action,
    semantic_action_resolved,
    rejected_out_of_order_seq,
    rejected_wrong_surface,
    rejected_unsupported_track,
};

pub const IngestOutcome = struct {
    kind: IngestOutcomeKind,
    header: etch_v2.MultiplexHeader,
    latest_frame: etch_v2.FrameIdentity,
    action_outcome: ?etch_v2.ActionOutcome = null,
    semantic_action: ?WireSemanticAction = null,
    media_header: ?MediaFramePayloadHeader = null,
    forwarded_touches: u8 = 0,
};

pub const BridgeStats = struct {
    media_frames_published: u64 = 0,
    media_frames_accepted: u64 = 0,
    media_frames_dropped_stale: u64 = 0,
    reliable_inputs_accepted: u64 = 0,
    reliable_inputs_rejected_seq: u64 = 0,
    expired_frame_rejections: u64 = 0,
    stale_incarnation_rejections: u64 = 0,
    stale_generation_rejections: u64 = 0,
    unsupported_action_rejections: u64 = 0,
    latched_gesture_continuations: u64 = 0,
};

pub const MobileReviewBridge = struct {
    surface: etch_v2.DualTrackSurface,
    mobile_state: mobile.MobileState,
    host_caps: etch_v2.ActionCapabilities = .{},
    latest_caps: WireDeviceCaps = .{},
    tx_media_seq: u64 = 0,
    tx_reliable_seq: u64 = 0,
    rx_media_incarnation: u64 = 0,
    rx_media_seq: u64 = 0,
    rx_reliable_seq: u64 = 0,
    stats: BridgeStats = .{},
    // Local opt-in is immutable across incoming device-capability updates.
    h264_enabled: bool = false,
    tx_video: ?MediaFramePayloadHeader = null,
    rx_video: ?MediaFramePayloadHeader = null,
    rx_presentation: u64 = 0,

    pub fn init(surface_id: u32, caps: WireDeviceCaps) error{InvalidDeviceCaps}!MobileReviewBridge {
        var bridge: MobileReviewBridge = undefined;
        try bridge.initInPlace(surface_id, caps);
        return bridge;
    }

    pub fn initInPlace(self: *MobileReviewBridge, surface_id: u32, caps: WireDeviceCaps) error{InvalidDeviceCaps}!void {
        try caps.validate();
        var mstate = mobile.MobileState.init(caps.width_dp, caps.height_dp, caps.scaleFactor()) orelse
            return error.InvalidDeviceCaps;
        self.surface.initInPlace(surface_id, caps.surface_caps, .media_frame);
        mstate.surface_id = self.surface.surface_id;
        self.mobile_state = mstate;
        self.host_caps = caps.surface_caps;
        self.latest_caps = caps;
        self.tx_media_seq = 0;
        self.tx_reliable_seq = 0;
        self.rx_media_incarnation = 0;
        self.rx_media_seq = 0;
        self.rx_reliable_seq = 0;
        self.stats = .{};
        self.h264_enabled = caps.codec_mask.h264;
        self.rx_presentation = 0;
        self.resetH264();
        _ = self.mobile_state.setSafeAreaInsets(caps.safe_area, caps.orientation, caps.scaleFactor());
        _ = self.mobile_state.setKeyboardInset(caps.keyboard_inset_bottom, caps.keyboard_inset_bottom > 0.0);
        self.assertInvariants();
    }

    /// Preserve replay watermarks but require fresh decoder configuration.
    pub fn resetH264(self: *MobileReviewBridge) void {
        self.tx_video = null;
        self.rx_video = null;
    }

    pub fn recreate(self: *MobileReviewBridge) void {
        self.resetH264();
        self.surface.recreate();
        self.mobile_state.touches = @splat(.{});
        self.mobile_state.active_touch_count = 0;
        self.mobile_state.pinch_active = false;
        self.mobile_state.pan_active = false;
        self.mobile_state.last_pinch = .{};
        self.mobile_state.last_pan = .{};
        self.assertInvariants();
    }

    pub fn currentFrame(self: *const MobileReviewBridge) etch_v2.FrameIdentity {
        var f = self.surface.frame;
        f.action_gen = self.surface.action_surface.generation;
        return f;
    }

    pub fn publishSemantic(self: *MobileReviewBridge, nodes: []const etch_v2.SemanticNode) void {
        self.surface.publishSemantic(nodes);
        self.assertInvariants();
    }

    pub fn encodeMediaFramePacket(
        self: *MobileReviewBridge,
        media_hdr: MediaFramePayloadHeader,
        frame_bytes: []const u8,
        retain_hit_test_snapshot: bool,
        out: []u8,
    ) error{ InvalidMediaHeader, BufferTooSmall, PayloadTooLarge, OverlappingBuffers, UnsupportedCodec, InvalidAccessUnit, KeyframeRequired }![]u8 {
        if (media_hdr.codec == .h264) {
            if (!self.h264_enabled or !self.latest_caps.codec_mask.h264) return error.UnsupportedCodec;
            try media_hdr.validateH264(frame_bytes);
            if (media_hdr.flags == 0 and (self.tx_video == null or !media_hdr.sameVideoFormat(self.tx_video.?)))
                return error.KeyframeRequired;
        } else try media_hdr.validate(frame_bytes.len);
        const payload_len = MEDIA_HEADER_BYTES + frame_bytes.len;
        const total_len = 64 + payload_len;
        if (out.len < total_len) return error.BufferTooSmall;
        if (slicesOverlap(frame_bytes, out[0..total_len])) return error.OverlappingBuffers;

        const payload_hash = std.hash.Wyhash.hash(0, frame_bytes);
        const frame_id = self.surface.presentFrame(
            media_hdr.width,
            media_hdr.height,
            payload_hash,
            retain_hit_test_snapshot,
        );

        const hdr_bytes = media_hdr.toBytes();
        @memcpy(out[64 .. 64 + MEDIA_HEADER_BYTES], &hdr_bytes);
        @memcpy(out[64 + MEDIA_HEADER_BYTES .. total_len], frame_bytes);

        const next_seq = self.tx_media_seq + 1;
        const mux = try etch_v2.MultiplexHeader.init(
            .media_frame,
            self.surface.surface_id,
            frame_id,
            next_seq,
            out[64..total_len],
        );
        const mux_bytes = mux.toBytes();
        @memcpy(out[0..64], &mux_bytes);

        self.tx_media_seq = next_seq;
        self.tx_video = if (media_hdr.codec == .h264) media_hdr else null;
        self.stats.media_frames_published += 1;
        self.assertInvariants();
        return out[0..total_len];
    }

    pub fn encodeDeviceCapsPacket(
        self: *MobileReviewBridge,
        caps: WireDeviceCaps,
        out: []u8,
    ) error{ InvalidDeviceCaps, BufferTooSmall, PayloadTooLarge }![]u8 {
        try caps.validate();
        const total_len = 64 + DEVICE_CAPS_BYTES;
        if (out.len < total_len) return error.BufferTooSmall;
        const payload = caps.toBytes();
        @memcpy(out[64..total_len], &payload);
        const next_seq = self.tx_reliable_seq + 1;
        const mux = try etch_v2.MultiplexHeader.init(
            .reliable_input,
            self.surface.surface_id,
            self.currentFrame(),
            next_seq,
            out[64..total_len],
        );
        const mux_bytes = mux.toBytes();
        @memcpy(out[0..64], &mux_bytes);
        self.tx_reliable_seq = next_seq;
        self.assertInvariants();
        return out[0..total_len];
    }

    pub fn encodeTouchBatchPacket(
        self: *MobileReviewBridge,
        frame_ref: etch_v2.FrameIdentity,
        batch: *const WireTouchBatch,
        out: []u8,
    ) error{ InvalidTouchBatch, BufferTooSmall, PayloadTooLarge }![]u8 {
        const payload_len = batch.encodedLen();
        const total_len = 64 + payload_len;
        if (out.len < total_len) return error.BufferTooSmall;
        const payload = try batch.encode(out[64..total_len]);
        const next_seq = self.tx_reliable_seq + 1;
        const mux = try etch_v2.MultiplexHeader.init(
            .reliable_input,
            self.surface.surface_id,
            frame_ref,
            next_seq,
            payload,
        );
        const mux_bytes = mux.toBytes();
        @memcpy(out[0..64], &mux_bytes);
        self.tx_reliable_seq = next_seq;
        self.assertInvariants();
        return out[0..total_len];
    }

    pub fn encodeSemanticActionPacket(
        self: *MobileReviewBridge,
        frame_ref: etch_v2.FrameIdentity,
        action: WireSemanticAction,
        out: []u8,
    ) error{ InvalidSemanticAction, BufferTooSmall, PayloadTooLarge }![]u8 {
        try action.validate();
        const total_len = 64 + SEMANTIC_ACTION_BYTES;
        if (out.len < total_len) return error.BufferTooSmall;
        const payload = action.toBytes();
        @memcpy(out[64..total_len], &payload);
        const next_seq = self.tx_reliable_seq + 1;
        const mux = try etch_v2.MultiplexHeader.init(
            .reliable_input,
            self.surface.surface_id,
            frame_ref,
            next_seq,
            out[64..total_len],
        );
        const mux_bytes = mux.toBytes();
        @memcpy(out[0..64], &mux_bytes);
        self.tx_reliable_seq = next_seq;
        self.assertInvariants();
        return out[0..total_len];
    }

    pub fn ingestPacket(self: *MobileReviewBridge, raw_packet: []const u8) !IngestOutcome {
        if (raw_packet.len < 64) return error.TruncatedPacket;
        const payload = raw_packet[64..];
        const hdr = try etch_v2.MultiplexHeader.fromBytes(raw_packet[0..64], payload);
        const latest = self.currentFrame();

        if (hdr.surface_id != self.surface.surface_id) {
            return .{
                .kind = .rejected_wrong_surface,
                .header = hdr,
                .latest_frame = latest,
            };
        }

        const track = std.enums.fromInt(etch_v2.TrackKind, hdr.track) orelse return error.InvalidTrack;
        switch (track) {
            .media_frame => {
                const media_hdr = try MediaFramePayloadHeader.fromBytes(payload);
                if (hdr.seq == 0 or
                    hdr.frame.surface_incarnation < self.rx_media_incarnation or
                    (hdr.frame.surface_incarnation == self.rx_media_incarnation and hdr.seq <= self.rx_media_seq))
                {
                    self.stats.media_frames_dropped_stale += 1;
                    self.assertInvariants();
                    return .{
                        .kind = .media_frame_dropped_stale,
                        .header = hdr,
                        .latest_frame = latest,
                        .media_header = media_hdr,
                    };
                }
                if (media_hdr.codec == .h264) {
                    if (!self.h264_enabled) return error.UnsupportedCodec;
                    try media_hdr.validateH264(payload[MEDIA_HEADER_BYTES..]);
                    const same_stream = hdr.frame.surface_incarnation == self.rx_media_incarnation;
                    if (hdr.frame.surface_incarnation == 0 or hdr.frame.presentation_frame_id == 0 or
                        (same_stream and hdr.frame.presentation_frame_id <= self.rx_presentation))
                        return error.StaleFrame;
                    if (media_hdr.flags == 0 and (!same_stream or self.rx_video == null or
                        hdr.seq - self.rx_media_seq != 1 or !media_hdr.sameVideoFormat(self.rx_video.?)))
                    {
                        self.rx_video = null;
                        return error.KeyframeRequired;
                    }
                }
                self.rx_video = if (media_hdr.codec == .h264) media_hdr else null;
                self.rx_presentation = hdr.frame.presentation_frame_id;
                self.rx_media_incarnation = hdr.frame.surface_incarnation;
                self.rx_media_seq = hdr.seq;
                self.stats.media_frames_accepted += 1;
                self.assertInvariants();
                return .{
                    .kind = .media_frame_accepted,
                    .header = hdr,
                    .latest_frame = latest,
                    .media_header = media_hdr,
                };
            },
            .reliable_input => {
                if (hdr.seq <= self.rx_reliable_seq) {
                    self.stats.reliable_inputs_rejected_seq += 1;
                    self.assertInvariants();
                    return .{
                        .kind = .rejected_out_of_order_seq,
                        .header = hdr,
                        .latest_frame = latest,
                    };
                }
                if (payload.len == 0) return error.InvalidReliablePayload;
                const kind = std.enums.fromInt(BridgeInputKind, payload[0]) orelse return error.InvalidReliablePayload;
                switch (kind) {
                    .device_caps => {
                        const caps = try WireDeviceCaps.fromBytes(payload);
                        self.rx_reliable_seq = hdr.seq;
                        if (!caps.codec_mask.h264) self.tx_video = null;
                        self.latest_caps = caps;
                        self.surface.surface_capabilities = etch_v2.ActionCapabilities.fromU16(
                            self.host_caps.toU16() & caps.surface_caps.toU16(),
                        );
                        _ = self.mobile_state.resize(caps.width_dp, caps.height_dp, caps.scaleFactor(), caps.orientation);
                        _ = self.mobile_state.setSafeAreaInsets(caps.safe_area, caps.orientation, caps.scaleFactor());
                        _ = self.mobile_state.setKeyboardInset(caps.keyboard_inset_bottom, caps.keyboard_inset_bottom > 0.0);
                        self.stats.reliable_inputs_accepted += 1;
                        self.assertInvariants();
                        return .{
                            .kind = .device_caps_applied,
                            .header = hdr,
                            .latest_frame = self.currentFrame(),
                        };
                    },
                    .touch_batch => {
                        var batch = try WireTouchBatch.decode(payload, self.surface.surface_id);
                        self.rx_reliable_seq = hdr.seq;
                        if (hdr.frame.surface_incarnation != latest.surface_incarnation) {
                            self.stats.stale_incarnation_rejections += 1;
                            self.assertInvariants();
                            return .{
                                .kind = .touch_rejected_stale_incarnation,
                                .header = hdr,
                                .latest_frame = latest,
                            };
                        }
                        const spatial = (batch.flags & WireTouchBatch.FLAG_RESOLVE_SPATIAL) != 0;
                        // Filtering must never promote a sibling to the action target.
                        const primary = batch.primaryPoint();
                        const is_latched_cont = self.prepareTouchBatch(&batch, spatial);
                        const frame_retained = if (latest.presentation_frame_id == 0)
                            hdr.frame.presentation_frame_id == 0
                        else
                            hdr.frame.presentation_frame_id != 0 and
                                self.surface.findRetainedSnapshot(hdr.frame.presentation_frame_id) != null;
                        if (!is_latched_cont and !frame_retained) {
                            const released = self.finishRejectedTouches(&batch);
                            self.stats.expired_frame_rejections += 1;
                            self.assertInvariants();
                            return .{
                                .kind = .touch_rejected_expired_frame,
                                .header = hdr,
                                .latest_frame = latest,
                                .forwarded_touches = released,
                            };
                        }
                        var resolved: ?etch_v2.ActionOutcome = if (spatial)
                            .{ .status = .target_not_found, .latest_frame = latest }
                        else
                            null;
                        if (batch.count == 0) {
                            self.assertInvariants();
                            return .{
                                .kind = .touch_rejected_action,
                                .header = hdr,
                                .latest_frame = latest,
                                .action_outcome = resolved,
                            };
                        }
                        for (batch.slice()) |pt| {
                            if (pt.phase != @backingInt(mobile.TouchPhase.began) and
                                self.surface.findLatchedGesture(pt.touch_id) != null)
                            {
                                const cont = self.surface.continueGesture(hdr.frame.surface_incarnation, pt.touch_id);
                                if (cont.status != .accepted) {
                                    const cancelled = self.cancelLatchedBatch(&batch);
                                    const fail_outcome: etch_v2.ActionOutcome = .{
                                        .status = .stale_generation,
                                        .resolved_node_id = cont.target_node_id,
                                        .latest_frame = cont.latest_frame,
                                    };
                                    self.recordActionOutcome(fail_outcome);
                                    self.assertInvariants();
                                    return .{
                                        .kind = .touch_rejected_action,
                                        .header = hdr,
                                        .latest_frame = cont.latest_frame,
                                        .action_outcome = fail_outcome,
                                        .forwarded_touches = cancelled,
                                    };
                                }
                                if (spatial and pt.touch_id == primary.touch_id and cont.target_node_id != 0) {
                                    resolved = .{
                                        .status = .accepted,
                                        .resolved_node_id = cont.target_node_id,
                                        .latest_frame = cont.latest_frame,
                                    };
                                }
                            }
                        }
                        if (spatial and primary.phase == @backingInt(mobile.TouchPhase.began)) {
                            const outcome = self.surface.resolveSpatialAction(
                                hdr.frame.surface_incarnation,
                                hdr.frame.presentation_frame_id,
                                primary.logical_x,
                                primary.logical_y,
                                .invoke,
                            );
                            self.recordActionOutcome(outcome);
                            resolved = outcome;
                            switch (outcome.status) {
                                .expired_frame => {
                                    const released = self.finishRejectedTouches(&batch);
                                    self.assertInvariants();
                                    return .{
                                        .kind = .touch_rejected_expired_frame,
                                        .header = hdr,
                                        .latest_frame = outcome.latest_frame,
                                        .action_outcome = outcome,
                                        .forwarded_touches = released,
                                    };
                                },
                                .stale_incarnation => {
                                    self.assertInvariants();
                                    return .{
                                        .kind = .touch_rejected_stale_incarnation,
                                        .header = hdr,
                                        .latest_frame = outcome.latest_frame,
                                        .action_outcome = outcome,
                                    };
                                },
                                .stale_generation, .target_disabled, .unsupported_action => {
                                    const released = self.finishRejectedTouches(&batch);
                                    self.assertInvariants();
                                    return .{
                                        .kind = .touch_rejected_action,
                                        .header = hdr,
                                        .latest_frame = outcome.latest_frame,
                                        .action_outcome = outcome,
                                        .forwarded_touches = released,
                                    };
                                },
                                .accepted, .target_not_found => {},
                            }
                        }
                        const resolved_node_id: u32 = if (resolved) |r|
                            (if (r.status == .accepted) r.resolved_node_id else 0)
                        else
                            0;
                        var forwarded: u8 = 0;
                        for (batch.slice()) |pt| {
                            if (self.mobile_state.injectTouch(pt)) {
                                if (pt.phase == @backingInt(mobile.TouchPhase.began)) {
                                    if (self.surface.findLatchedGesture(pt.touch_id) != null) {
                                        _ = self.surface.endGesture(hdr.frame.surface_incarnation, pt.touch_id);
                                    }
                                    const latch_out = self.surface.beginGesture(
                                        hdr.frame.surface_incarnation,
                                        hdr.frame.presentation_frame_id,
                                        pt.touch_id,
                                        if (pt.touch_id == primary.touch_id) resolved_node_id else 0,
                                    );
                                    if (latch_out.status != .accepted) {
                                        var cancel_pt = pt;
                                        cancel_pt.phase = @backingInt(mobile.TouchPhase.cancelled);
                                        _ = self.mobile_state.injectTouch(cancel_pt);
                                        continue;
                                    }
                                } else if (pt.phase == @backingInt(mobile.TouchPhase.ended) or
                                    pt.phase == @backingInt(mobile.TouchPhase.cancelled))
                                {
                                    _ = self.surface.endGesture(hdr.frame.surface_incarnation, pt.touch_id);
                                }
                                forwarded += 1;
                            } else if (pt.phase == @backingInt(mobile.TouchPhase.ended) or
                                pt.phase == @backingInt(mobile.TouchPhase.cancelled))
                            {
                                _ = self.surface.endGesture(hdr.frame.surface_incarnation, pt.touch_id);
                            }
                        }
                        if (is_latched_cont) {
                            self.stats.latched_gesture_continuations += 1;
                        }
                        self.stats.reliable_inputs_accepted += 1;
                        self.assertInvariants();
                        return .{
                            .kind = .touch_forwarded,
                            .header = hdr,
                            .latest_frame = self.currentFrame(),
                            .action_outcome = resolved,
                            .forwarded_touches = forwarded,
                        };
                    },
                    .semantic_action => {
                        const act = try WireSemanticAction.fromBytes(payload);
                        self.rx_reliable_seq = hdr.seq;
                        const outcome = if ((act.flags & WireSemanticAction.FLAG_SPATIAL) != 0)
                            self.surface.resolveSpatialAction(
                                hdr.frame.surface_incarnation,
                                hdr.frame.presentation_frame_id,
                                act.x,
                                act.y,
                                act.action_kind,
                            )
                        else
                            self.surface.resolveActionById(
                                hdr.frame.surface_incarnation,
                                hdr.frame.action_gen,
                                act.node_id,
                                act.action_kind,
                                (act.flags & WireSemanticAction.FLAG_ALLOW_REVALIDATE) != 0,
                            );
                        self.recordActionOutcome(outcome);
                        self.stats.reliable_inputs_accepted += 1;
                        self.assertInvariants();
                        return .{
                            .kind = .semantic_action_resolved,
                            .header = hdr,
                            .latest_frame = outcome.latest_frame,
                            .action_outcome = outcome,
                            .semantic_action = act,
                        };
                    },
                }
            },
            else => return .{
                .kind = .rejected_unsupported_track,
                .header = hdr,
                .latest_frame = latest,
            },
        }
    }

    /// Keep raw move-only tracking separate from spatial gestures. Only a batch
    /// composed entirely of latched continuations may outlive its frame.
    fn prepareTouchBatch(self: *const MobileReviewBridge, batch: *WireTouchBatch, spatial: bool) bool {
        var continuation = true;
        var kept: u8 = 0;
        for (batch.slice(), 0..) |pt, i| {
            if (pt.phase == @backingInt(mobile.TouchPhase.began)) {
                continuation = false;
            } else if (self.surface.findLatchedGesture(pt.touch_id) == null) {
                if (spatial) {
                    if (pt.phase == @backingInt(mobile.TouchPhase.moved)) continue;
                    // A terminal phase may still need to release a raw tracking slot.
                    for (self.mobile_state.touches) |slot| {
                        if (slot.surface_id == pt.surface_id and slot.touch_id == pt.touch_id) break;
                    } else continue;
                }
                continuation = false;
            }
            if (kept != i) batch.points[kept] = pt;
            kept += 1;
        }
        batch.count = kept;
        return continuation and kept != 0;
    }

    fn finishRejectedTouches(self: *MobileReviewBridge, batch: *const WireTouchBatch) u8 {
        var released: u8 = 0;
        for (batch.slice()) |pt| {
            if (pt.phase == @backingInt(mobile.TouchPhase.began)) {
                // A rejected restart must not leave the previous contact's latch alive.
                if (self.surface.findLatchedGesture(pt.touch_id) == null) continue;
                var cancel = pt;
                cancel.phase = @backingInt(mobile.TouchPhase.cancelled);
                _ = self.mobile_state.injectTouch(cancel);
            } else if (pt.phase == @backingInt(mobile.TouchPhase.ended) or
                pt.phase == @backingInt(mobile.TouchPhase.cancelled))
            {
                if (self.mobile_state.injectTouch(pt)) released += 1;
            } else continue;
            _ = self.surface.endGesture(self.surface.frame.surface_incarnation, pt.touch_id);
        }
        return released;
    }

    fn cancelLatchedBatch(self: *MobileReviewBridge, batch: *const WireTouchBatch) u8 {
        var cancelled: u8 = 0;
        for (batch.slice()) |pt| {
            var cancel_pt = pt;
            if (cancel_pt.phase != @backingInt(mobile.TouchPhase.ended) and
                cancel_pt.phase != @backingInt(mobile.TouchPhase.cancelled))
            {
                cancel_pt.phase = @backingInt(mobile.TouchPhase.cancelled);
            }
            if (self.mobile_state.injectTouch(cancel_pt)) {
                cancelled += 1;
            }
            _ = self.surface.endGesture(self.surface.frame.surface_incarnation, pt.touch_id);
        }
        return cancelled;
    }

    fn recordActionOutcome(self: *MobileReviewBridge, outcome: etch_v2.ActionOutcome) void {
        switch (outcome.status) {
            .expired_frame => self.stats.expired_frame_rejections += 1,
            .stale_incarnation => self.stats.stale_incarnation_rejections += 1,
            .stale_generation => self.stats.stale_generation_rejections += 1,
            .unsupported_action => self.stats.unsupported_action_rejections += 1,
            else => {},
        }
    }

    pub fn assertInvariants(self: *const MobileReviewBridge) void {
        std.debug.assert(self.surface.surface_id != 0);
        std.debug.assert(self.mobile_state.surface_id == self.surface.surface_id);
        std.debug.assert(self.surface.frame.surface_incarnation > 0);
        std.debug.assert(self.mobile_state.width > 0 and self.mobile_state.width <= mobile.max_dimension);
        std.debug.assert(self.mobile_state.height > 0 and self.mobile_state.height <= mobile.max_dimension);
        std.debug.assert(std.math.isFinite(self.mobile_state.scale_factor));
        std.debug.assert(self.mobile_state.safe_area.isValid());
        if (self.stats.media_frames_accepted > 0) {
            std.debug.assert(self.rx_media_seq > 0);
        }
        self.surface.assertGestureInvariants();
    }
};

fn slicesOverlap(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    const a_start = @intFromPtr(a.ptr);
    const a_end = a_start + a.len;
    const b_start = @intFromPtr(b.ptr);
    const b_end = b_start + b.len;
    return a_start < b_end and b_start < a_end;
}

fn writeF32Le(dst: *[4]u8, value: f32) void {
    std.mem.writeInt(u32, dst, @bitCast(value), .little);
}

fn readF32Le(src: *const [4]u8) f32 {
    return @bitCast(std.mem.readInt(u32, src, .little));
}

test "etch_v2_bridge: media frame round-trip and latest-wins droppable sequencing" {
    var producer = try MobileReviewBridge.init(7, .{
        .platform = .ios,
        .width_dp = 390,
        .height_dp = 844,
        .dpr_x100 = 300,
        .safe_area = .{ .top = 59.0, .bottom = 34.0 },
    });
    var consumer = try MobileReviewBridge.init(7, .{ .platform = .web });

    const pixels: [16]u8 = .{ 0x11, 0x22, 0x33, 0xFF, 0x11, 0x22, 0x33, 0xFF, 0x11, 0x22, 0x33, 0xFF, 0x11, 0x22, 0x33, 0xFF };
    var pkt1_buf: [256]u8 = undefined;
    const pkt1 = try producer.encodeMediaFramePacket(.{
        .codec = .rgba8,
        .width = 2,
        .height = 2,
        .stride_bytes = 8,
        .dpr_x100 = 300,
        .timestamp_ms = 100,
    }, &pixels, true, &pkt1_buf);

    var pkt2_buf: [256]u8 = undefined;
    const pkt2 = try producer.encodeMediaFramePacket(.{
        .codec = .rgba8,
        .width = 2,
        .height = 2,
        .stride_bytes = 8,
        .dpr_x100 = 300,
        .timestamp_ms = 116,
    }, &pixels, true, &pkt2_buf);

    const out2 = try consumer.ingestPacket(pkt2);
    try std.testing.expectEqual(IngestOutcomeKind.media_frame_accepted, out2.kind);
    try std.testing.expectEqual(@as(u64, 2), out2.header.seq);
    try std.testing.expectEqual(@as(u32, 116), out2.media_header.?.timestamp_ms);

    const out1 = try consumer.ingestPacket(pkt1);
    try std.testing.expectEqual(IngestOutcomeKind.media_frame_dropped_stale, out1.kind);
    try std.testing.expectEqual(@as(u64, 1), consumer.stats.media_frames_dropped_stale);
    try std.testing.expectEqual(@as(u64, 1), consumer.stats.media_frames_accepted);
}

test "etch_v2_bridge: device_caps updates MobileState and rejects out-of-order reliable seq" {
    var sender = try MobileReviewBridge.init(3, .{ .platform = .android });
    var receiver = try MobileReviewBridge.init(3, .{ .platform = .android });

    var pkt_buf: [256]u8 = undefined;
    const pkt = try sender.encodeDeviceCapsPacket(.{
        .platform = .android,
        .orientation = @backingInt(mobile.ScreenOrientation.landscape_left),
        .width_dp = 844,
        .height_dp = 390,
        .dpr_x100 = 250,
        .safe_area = .{ .top = 0.0, .right = 24.0, .bottom = 24.0, .left = 44.0 },
        .keyboard_inset_bottom = 210.0,
    }, &pkt_buf);

    const applied = try receiver.ingestPacket(pkt);
    try std.testing.expectEqual(IngestOutcomeKind.device_caps_applied, applied.kind);
    try std.testing.expectEqual(@as(u32, 844), receiver.mobile_state.width);
    try std.testing.expectEqual(@as(u32, 390), receiver.mobile_state.height);
    try std.testing.expectApproxEqAbs(@as(f32, 2.5), receiver.mobile_state.scale_factor, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 210.0), receiver.mobile_state.keyboard_inset_bottom, 0.001);

    const dup = try receiver.ingestPacket(pkt);
    try std.testing.expectEqual(IngestOutcomeKind.rejected_out_of_order_seq, dup.kind);
    try std.testing.expectEqual(@as(u64, 1), receiver.stats.reliable_inputs_rejected_seq);
}

test "etch_v2_bridge: spatial input expires when semantic publication exceeds snapshot capacity" {
    const host = try std.testing.allocator.create(MobileReviewBridge);
    defer std.testing.allocator.destroy(host);
    try host.initInPlace(31, .{});

    var nodes: [etch_v2.MAX_SURFACE_NODES + 1]etch_v2.SemanticNode = undefined;
    for (&nodes, 0..) |*node, i| {
        node.* = .init(@intCast(100 + i), "Over", .uiButton(), true, .{ 0, 0, 100, 40 });
    }
    const media: MediaFramePayloadHeader = .{ .width = 1, .height = 1, .stride_bytes = 4 };
    const action: WireSemanticAction = .{ .action_kind = .invoke, .x = 50, .y = 20, .flags = WireSemanticAction.FLAG_SPATIAL };
    var buf: [128]u8 = undefined;
    host.publishSemantic(nodes[0..etch_v2.MAX_SURFACE_NODES]);
    _ = try host.encodeMediaFramePacket(media, "rgba", true, &buf);
    const full = host.currentFrame();
    const hit = try host.ingestPacket(try host.encodeSemanticActionPacket(full, action, &buf));
    try std.testing.expectEqual(etch_v2.ActionStatus.accepted, hit.action_outcome.?.status);
    try std.testing.expectEqual(@as(u32, 100 + etch_v2.MAX_SURFACE_NODES - 1), hit.action_outcome.?.resolved_node_id);

    host.publishSemantic(&nodes);
    for ([_]bool{ false, true }) |retain| {
        const packet = try host.encodeMediaFramePacket(media, "rgba", retain, &buf);
        const frame = (try etch_v2.MultiplexHeader.fromBytes(packet[0..64], packet[64..])).frame;
        try std.testing.expectEqual(@as(u64, 0), frame.hit_test_snapshot_id);
        const miss = try host.ingestPacket(try host.encodeSemanticActionPacket(frame, action, &buf));
        try std.testing.expectEqual(etch_v2.ActionStatus.expired_frame, miss.action_outcome.?.status);
    }
}

test "etch_v2_bridge: rejected spatial contacts stay inert until a fresh begin" {
    const host = try std.testing.allocator.create(MobileReviewBridge);
    defer std.testing.allocator.destroy(host);
    try host.initInPlace(31, .{});
    host.publishSemantic(&.{
        .init(20, "Disabled", .uiButton(), false, .{ 120, 10, 80, 80 }),
        .init(30, "Enabled", .uiButton(), true, .{ 230, 10, 80, 80 }),
    });
    const frame = host.surface.presentFrame(390, 844, 0, true);
    const replay = try std.testing.allocator.create(MobileReviewBridge);
    defer std.testing.allocator.destroy(replay);
    replay.* = host.*;

    var buf: [128]u8 = undefined;
    var batch: WireTouchBatch = .{ .count = 1, .flags = WireTouchBatch.FLAG_RESOLVE_SPATIAL, .viewport_w = 390, .viewport_h = 844 };
    batch.points[0] = .{ .touch_id = 7, .logical_x = 150, .logical_y = 40 };
    const initial = host.mobile_state.stateHash64();
    for ([_]mobile.TouchPhase{ .began, .moved, .ended, .cancelled }) |phase| {
        batch.points[0].phase = @backingInt(phase);
        const packet = try host.encodeTouchBatchPacket(frame, &batch, &buf);
        const result = try host.ingestPacket(packet);
        try std.testing.expectEqualDeep(result, try replay.ingestPacket(packet));
        try std.testing.expectEqual(IngestOutcomeKind.touch_rejected_action, result.kind);
        try std.testing.expectEqual(@as(u8, 0), result.forwarded_touches);
        const action = result.action_outcome.?;
        if (phase == .began) {
            try std.testing.expectEqual(etch_v2.ActionStatus.target_disabled, action.status);
            try std.testing.expectEqual(@as(u32, 20), action.resolved_node_id);
        } else {
            try std.testing.expectEqual(etch_v2.ActionStatus.target_not_found, action.status);
            try std.testing.expectEqual(@as(u32, 0), action.resolved_node_id);
        }
        try std.testing.expectEqual(initial, host.mobile_state.stateHash64());
        try std.testing.expectEqual(initial, replay.mobile_state.stateHash64());
        try std.testing.expectEqual(@as(usize, 0), host.surface.latched_gesture_count);
        batch.points[0].logical_x = 260;
    }

    for ([_]mobile.TouchPhase{ .began, .ended }) |phase| {
        batch.points[0].phase = @backingInt(phase);
        const packet = try host.encodeTouchBatchPacket(frame, &batch, &buf);
        const result = try host.ingestPacket(packet);
        try std.testing.expectEqualDeep(result, try replay.ingestPacket(packet));
        try std.testing.expectEqual(IngestOutcomeKind.touch_forwarded, result.kind);
        try std.testing.expectEqual(etch_v2.ActionStatus.accepted, result.action_outcome.?.status);
        try std.testing.expectEqual(@as(u32, 30), result.action_outcome.?.resolved_node_id);
        try std.testing.expectEqual(host.mobile_state.stateHash64(), replay.mobile_state.stateHash64());
    }
    try std.testing.expectEqual(@as(u8, 0), host.mobile_state.active_touch_count);
    try std.testing.expectEqual(@as(usize, 0), host.surface.latched_gesture_count);

    // A raw move may track a contact without granting it an action target.
    batch.flags = 0;
    batch.points[0].phase = @backingInt(mobile.TouchPhase.moved);
    const raw = try host.ingestPacket(try host.encodeTouchBatchPacket(frame, &batch, &buf));
    try std.testing.expect(raw.action_outcome == null);
    try std.testing.expectEqual(@as(u8, 1), host.mobile_state.active_touch_count);
    batch.flags = WireTouchBatch.FLAG_RESOLVE_SPATIAL;
    batch.points[0].phase = @backingInt(mobile.TouchPhase.cancelled);
    const cancel = try host.ingestPacket(try host.encodeTouchBatchPacket(frame, &batch, &buf));
    try std.testing.expectEqual(etch_v2.ActionStatus.target_not_found, cancel.action_outcome.?.status);
    try std.testing.expectEqual(@as(u8, 0), host.mobile_state.active_touch_count);
}

test "etch_v2_bridge: portable 2-button scroll acceptance test prevents stale tap misrouting" {
    var host = try MobileReviewBridge.init(11, .{
        .platform = .ios,
        .width_dp = 390,
        .height_dp = 844,
        .dpr_x100 = 300,
    });

    const btn_a_y0 = etch_v2.SemanticNode.init(101, "Approve", etch_v2.ActionCapabilities.uiButton(), true, .{ 20, 100, 160, 44 });
    const btn_b_y0 = etch_v2.SemanticNode.init(102, "Delete", etch_v2.ActionCapabilities.uiButton(), true, .{ 20, 180, 160, 44 });
    host.publishSemantic(&.{ btn_a_y0, btn_b_y0 });

    const pixels: [16]u8 = .{ 0xAA, 0xBB, 0xCC, 0xFF, 0xAA, 0xBB, 0xCC, 0xFF, 0xAA, 0xBB, 0xCC, 0xFF, 0xAA, 0xBB, 0xCC, 0xFF };
    var media_buf: [256]u8 = undefined;
    _ = try host.encodeMediaFramePacket(.{
        .codec = .rgba8,
        .width = 2,
        .height = 2,
        .stride_bytes = 8,
        .dpr_x100 = 300,
        .timestamp_ms = 10,
    }, &pixels, true, &media_buf);
    const frame_a = host.currentFrame();

    const btn_a_scrolled = etch_v2.SemanticNode.init(101, "Approve", etch_v2.ActionCapabilities.uiButton(), true, .{ 20, 20, 160, 44 });
    const btn_b_scrolled = etch_v2.SemanticNode.init(102, "Delete", etch_v2.ActionCapabilities.uiButton(), true, .{ 20, 100, 160, 44 });
    host.publishSemantic(&.{ btn_a_scrolled, btn_b_scrolled });
    _ = try host.encodeMediaFramePacket(.{
        .codec = .rgba8,
        .width = 2,
        .height = 2,
        .stride_bytes = 8,
        .dpr_x100 = 300,
        .timestamp_ms = 26,
    }, &pixels, true, &media_buf);

    var batch: WireTouchBatch = .{
        .count = 1,
        .flags = WireTouchBatch.FLAG_RESOLVE_SPATIAL,
        .timestamp_ms = 30,
        .viewport_w = 390,
        .viewport_h = 844,
    };
    batch.points[0] = .{
        .touch_id = 1,
        .surface_id = 11,
        .phase = @backingInt(mobile.TouchPhase.began),
        .is_primary = 1,
        .logical_x = 50.0,
        .logical_y = 120.0,
    };
    var touch_buf: [256]u8 = undefined;
    const touch_pkt = try host.encodeTouchBatchPacket(frame_a, &batch, &touch_buf);
    const res = try host.ingestPacket(touch_pkt);
    try std.testing.expectEqual(IngestOutcomeKind.touch_forwarded, res.kind);
    try std.testing.expectEqual(etch_v2.ActionStatus.accepted, res.action_outcome.?.status);
    try std.testing.expectEqual(@as(u32, 101), res.action_outcome.?.resolved_node_id);

    var zero_frame_ref = frame_a;
    zero_frame_ref.presentation_frame_id = 0;
    const zero_pkt = try host.encodeTouchBatchPacket(zero_frame_ref, &batch, &touch_buf);
    const zero_res = try host.ingestPacket(zero_pkt);
    try std.testing.expectEqual(IngestOutcomeKind.touch_rejected_expired_frame, zero_res.kind);

    for (0..etch_v2.MAX_RETAINED_SNAPSHOTS + 1) |step| {
        _ = try host.encodeMediaFramePacket(.{
            .codec = .rgba8,
            .width = 2,
            .height = 2,
            .stride_bytes = 8,
            .dpr_x100 = 300,
            .timestamp_ms = @intCast(40 + step * 16),
        }, &pixels, true, &media_buf);
    }
    const expired_pkt = try host.encodeTouchBatchPacket(frame_a, &batch, &touch_buf);
    const expired_res = try host.ingestPacket(expired_pkt);
    try std.testing.expectEqual(IngestOutcomeKind.touch_rejected_expired_frame, expired_res.kind);
    try std.testing.expectEqual(@as(u64, 2), host.stats.expired_frame_rejections);

    var btn_a_disabled = btn_a_scrolled;
    btn_a_disabled.enabled = false;
    host.publishSemantic(&.{ btn_a_disabled, btn_b_scrolled });
    _ = try host.encodeMediaFramePacket(.{
        .codec = .rgba8,
        .width = 2,
        .height = 2,
        .stride_bytes = 8,
        .dpr_x100 = 300,
        .timestamp_ms = 240,
    }, &pixels, true, &media_buf);
    const latest = host.currentFrame();

    // Start on B, then reuse the same contact ID for a rejected press on A.
    const restart = try host.ingestPacket(try host.encodeTouchBatchPacket(latest, &batch, &touch_buf));
    try std.testing.expectEqual(@as(u32, 102), restart.action_outcome.?.resolved_node_id);
    var disabled_batch = batch;
    disabled_batch.points[0].logical_x = 50.0;
    disabled_batch.points[0].logical_y = 30.0;
    const disabled_touch_pkt = try host.encodeTouchBatchPacket(latest, &disabled_batch, &touch_buf);
    const disabled_touch_res = try host.ingestPacket(disabled_touch_pkt);
    try std.testing.expectEqual(IngestOutcomeKind.touch_rejected_action, disabled_touch_res.kind);
    try std.testing.expectEqual(@as(u8, 0), disabled_touch_res.forwarded_touches);
    try std.testing.expectEqual(etch_v2.ActionStatus.target_disabled, disabled_touch_res.action_outcome.?.status);
    var release = batch;
    release.points[0].phase = @backingInt(mobile.TouchPhase.ended);
    const rejected = try host.ingestPacket(try host.encodeTouchBatchPacket(latest, &release, &touch_buf));
    try std.testing.expectEqual(IngestOutcomeKind.touch_rejected_action, rejected.kind);
    try std.testing.expectEqual(@as(u8, 0), rejected.forwarded_touches);
    try std.testing.expectEqual(@as(u8, 0), host.mobile_state.active_touch_count);
    try std.testing.expectEqual(@as(usize, 0), host.surface.latched_gesture_count);

    var act_buf: [128]u8 = undefined;
    const act_pkt = try host.encodeSemanticActionPacket(latest, .{
        .action_kind = .invoke,
        .node_id = 101,
    }, &act_buf);
    const act_res = try host.ingestPacket(act_pkt);
    try std.testing.expectEqual(IngestOutcomeKind.semantic_action_resolved, act_res.kind);
    try std.testing.expectEqual(etch_v2.ActionStatus.target_disabled, act_res.action_outcome.?.status);
}

test "etch_v2_bridge: corrupted CRC or truncated packet is rejected" {
    var bridge = try MobileReviewBridge.init(5, .{ .platform = .ios });
    const pixels: [16]u8 = .{ 1, 2, 3, 4, 1, 2, 3, 4, 1, 2, 3, 4, 1, 2, 3, 4 };
    var buf: [256]u8 = undefined;
    const pkt = try bridge.encodeMediaFramePacket(.{
        .codec = .rgba8,
        .width = 2,
        .height = 2,
        .stride_bytes = 8,
    }, &pixels, false, &buf);

    try std.testing.expectError(error.TruncatedPacket, bridge.ingestPacket(pkt[0..32]));
    pkt[pkt.len - 1] ^= 0xFF;
    try std.testing.expectError(error.ChecksumMismatch, bridge.ingestPacket(pkt));
}

test "etch_v2_bridge: slice clamping, overlapping buffers, restart incarnation, terminal touch release, caps narrowing, and semantic payload" {
    var oversized: WireTouchBatch = .{ .count = 250 };
    try std.testing.expectEqual(mobile.max_touch_points, oversized.slice().len);
    _ = oversized.primaryPoint();

    var producer = try MobileReviewBridge.init(19, .{ .platform = .ios });
    var shared_buf: [256]u8 = @splat(0x42);
    try std.testing.expectError(
        error.OverlappingBuffers,
        producer.encodeMediaFramePacket(.{
            .codec = .rgba8,
            .width = 2,
            .height = 2,
            .stride_bytes = 8,
        }, shared_buf[80..96], true, &shared_buf),
    );
    try std.testing.expectEqual(@as(u64, 0), producer.stats.media_frames_published);
    try std.testing.expectEqual(@as(u64, 0), producer.tx_media_seq);

    var consumer = try MobileReviewBridge.init(19, .{ .platform = .web });
    const pixels: [16]u8 = .{ 0x10, 0x20, 0x30, 0xFF, 0x40, 0x50, 0x60, 0xFF, 0x70, 0x80, 0x90, 0xFF, 0xA0, 0xB0, 0xC0, 0xFF };
    var pkt_buf: [256]u8 = undefined;
    _ = try producer.encodeMediaFramePacket(.{ .codec = .rgba8, .width = 2, .height = 2, .stride_bytes = 8 }, &pixels, true, &pkt_buf);
    const p2 = try producer.encodeMediaFramePacket(.{ .codec = .rgba8, .width = 2, .height = 2, .stride_bytes = 8 }, &pixels, true, &pkt_buf);
    const inc1 = try consumer.ingestPacket(p2);
    try std.testing.expectEqual(IngestOutcomeKind.media_frame_accepted, inc1.kind);

    var restarted = try MobileReviewBridge.init(19, .{ .platform = .ios });
    restarted.surface.frame.surface_incarnation = producer.currentFrame().surface_incarnation + 1;
    const p_restart = try restarted.encodeMediaFramePacket(.{ .codec = .rgba8, .width = 2, .height = 2, .stride_bytes = 8 }, &pixels, true, &pkt_buf);
    const inc2 = try consumer.ingestPacket(p_restart);
    try std.testing.expectEqual(IngestOutcomeKind.media_frame_accepted, inc2.kind);
    try std.testing.expectEqual(@as(u64, 2), consumer.stats.media_frames_accepted);
    try std.testing.expectEqual(@as(u64, 1), consumer.rx_media_seq);

    const p_old_inc = try producer.encodeMediaFramePacket(.{ .codec = .rgba8, .width = 2, .height = 2, .stride_bytes = 8 }, &pixels, true, &pkt_buf);
    const inc_stale = try consumer.ingestPacket(p_old_inc);
    try std.testing.expectEqual(IngestOutcomeKind.media_frame_dropped_stale, inc_stale.kind);

    var host = try MobileReviewBridge.init(23, .{
        .platform = .ios,
        .surface_caps = .{ .invoke = true, .toggle = true, .focus = false },
    });
    const btn = etch_v2.SemanticNode.init(77, "Run", etch_v2.ActionCapabilities.uiButton(), true, .{ 10, 10, 100, 40 });
    host.publishSemantic(&.{btn});
    _ = try host.encodeMediaFramePacket(.{ .codec = .rgba8, .width = 2, .height = 2, .stride_bytes = 8 }, &pixels, true, &pkt_buf);
    const f_live = host.currentFrame();

    var began: WireTouchBatch = .{ .count = 1, .viewport_w = 390, .viewport_h = 844 };
    began.points[0] = .{ .touch_id = 4, .surface_id = 23, .phase = @backingInt(mobile.TouchPhase.began), .is_primary = 1, .logical_x = 30, .logical_y = 20 };
    var tbuf: [256]u8 = undefined;
    const began_pkt = try host.encodeTouchBatchPacket(f_live, &began, &tbuf);
    _ = try host.ingestPacket(began_pkt);
    try std.testing.expectEqual(@as(u8, 1), host.mobile_state.active_touch_count);

    for (0..etch_v2.MAX_RETAINED_SNAPSHOTS + 1) |_| {
        _ = try host.encodeMediaFramePacket(.{ .codec = .rgba8, .width = 2, .height = 2, .stride_bytes = 8 }, &pixels, true, &pkt_buf);
    }
    var mixed_expired: WireTouchBatch = .{ .count = 2, .viewport_w = 390, .viewport_h = 844 };
    mixed_expired.points[0] = began.points[0];
    mixed_expired.points[0].phase = @backingInt(mobile.TouchPhase.ended);
    mixed_expired.points[1] = .{ .touch_id = 9, .surface_id = 23, .phase = @backingInt(mobile.TouchPhase.began), .is_primary = 0, .logical_x = 40, .logical_y = 25 };
    const ended_pkt = try host.encodeTouchBatchPacket(f_live, &mixed_expired, &tbuf);
    const ended_res = try host.ingestPacket(ended_pkt);
    try std.testing.expectEqual(IngestOutcomeKind.touch_rejected_expired_frame, ended_res.kind);
    try std.testing.expectEqual(@as(u8, 1), ended_res.forwarded_touches);
    try std.testing.expectEqual(@as(u8, 0), host.mobile_state.active_touch_count);
    try std.testing.expectEqual(@as(usize, 0), host.surface.latched_gesture_count);

    const narrow_caps_pkt = try host.encodeDeviceCapsPacket(.{
        .platform = .ios,
        .surface_caps = .{ .invoke = true, .toggle = false, .focus = true },
    }, &tbuf);
    _ = try host.ingestPacket(narrow_caps_pkt);
    try std.testing.expect(host.surface.surface_capabilities.invoke);
    try std.testing.expect(!host.surface.surface_capabilities.toggle);
    try std.testing.expect(!host.surface.surface_capabilities.focus);

    const act_pkt = try host.encodeSemanticActionPacket(host.currentFrame(), .{
        .action_kind = .invoke,
        .node_id = 77,
        .x = 12.5,
        .y = 34.5,
        .value_f32 = 0.75,
        .flags = WireSemanticAction.FLAG_ALLOW_REVALIDATE,
    }, &tbuf);
    const act_res = try host.ingestPacket(act_pkt);
    try std.testing.expectEqual(IngestOutcomeKind.semantic_action_resolved, act_res.kind);
    try std.testing.expectEqual(etch_v2.SemanticActionKind.invoke, act_res.semantic_action.?.action_kind);
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), act_res.semantic_action.?.value_f32, 0.0001);
}

test "etch_v2_bridge: deterministic cross-language golden wire vector" {
    const media_hdr: MediaFramePayloadHeader = .{
        .codec = .rgba8,
        .orientation = 0,
        .flags = MediaFramePayloadHeader.FLAG_KEYFRAME,
        .width = 2,
        .height = 2,
        .stride_bytes = 8,
        .dpr_x100 = 300,
        .timestamp_ms = 1234,
    };
    const pixels: [16]u8 = .{ 0x11, 0x22, 0x33, 0xFF, 0x44, 0x55, 0x66, 0xFF, 0x77, 0x88, 0x99, 0xFF, 0xAA, 0xBB, 0xCC, 0xFF };
    var payload: [MEDIA_HEADER_BYTES + 16]u8 = undefined;
    const hdr_bytes = media_hdr.toBytes();
    @memcpy(payload[0..MEDIA_HEADER_BYTES], &hdr_bytes);
    @memcpy(payload[MEDIA_HEADER_BYTES..], &pixels);

    const mux = try etch_v2.MultiplexHeader.init(
        .media_frame,
        7,
        .{
            .surface_incarnation = 42,
            .presentation_frame_id = 9,
            .hit_test_snapshot_id = 3,
            .action_gen = 5,
        },
        1,
        &payload,
    );
    const mux_bytes = mux.toBytes();
    try std.testing.expectEqual(@as(u32, 0xaebddc78), mux.payload_crc32);
    try std.testing.expectEqual(@as(u32, 48), mux.payload_len);
    _ = mux_bytes;
}

test "etch_v2_bridge: latched continuous drag survives frame window eviction and action_gen churn but rejects stale incarnation" {
    const alloc = std.testing.allocator;
    const host = try alloc.create(MobileReviewBridge);
    defer alloc.destroy(host);
    try host.initInPlace(29, .{
        .platform = .ios,
        .surface_caps = etch_v2.ActionCapabilities.sceneProp(),
    });

    const pixels: [16]u8 = .{ 0x10, 0x20, 0x30, 0xFF, 0x40, 0x50, 0x60, 0xFF, 0x70, 0x80, 0x90, 0xFF, 0xA0, 0xB0, 0xC0, 0xFF };
    var pkt_buf: [256]u8 = undefined;
    var tbuf: [256]u8 = undefined;

    const gizmo = etch_v2.SemanticNode.init(55, "Gizmo", etch_v2.ActionCapabilities.sceneProp(), true, .{ 10, 10, 100, 100 });
    host.publishSemantic(&.{gizmo});
    _ = try host.encodeMediaFramePacket(.{ .codec = .rgba8, .width = 2, .height = 2, .stride_bytes = 8 }, &pixels, true, &pkt_buf);
    const f_origin = host.currentFrame();

    var began: WireTouchBatch = .{ .count = 1, .viewport_w = 390, .viewport_h = 844 };
    began.points[0] = .{ .touch_id = 0, .surface_id = 29, .phase = @backingInt(mobile.TouchPhase.began), .is_primary = 1, .logical_x = 30, .logical_y = 20 };
    const began_pkt = try host.encodeTouchBatchPacket(f_origin, &began, &tbuf);
    const began_res = try host.ingestPacket(began_pkt);
    try std.testing.expectEqual(IngestOutcomeKind.touch_forwarded, began_res.kind);
    try std.testing.expectEqual(@as(usize, 1), host.surface.latched_gesture_count);

    for (0..etch_v2.MAX_RETAINED_SNAPSHOTS + 10) |step| {
        const extra = etch_v2.SemanticNode.init(
            @intCast(200 + (step % 2)),
            "HUD",
            etch_v2.ActionCapabilities.sceneProp(),
            true,
            .{ 0, 0, 10, 10 },
        );
        host.publishSemantic(&.{ gizmo, extra });
        _ = try host.encodeMediaFramePacket(.{
            .codec = .rgba8,
            .width = 2,
            .height = 2,
            .stride_bytes = 8,
            .timestamp_ms = @intCast(16 * (step + 1)),
        }, &pixels, true, &pkt_buf);
    }
    try std.testing.expect(host.surface.findRetainedSnapshot(f_origin.presentation_frame_id) == null);
    try std.testing.expect(host.currentFrame().action_gen > f_origin.action_gen);

    var moved = began;
    moved.flags = WireTouchBatch.FLAG_RESOLVE_SPATIAL;
    moved.points[0].phase = @backingInt(mobile.TouchPhase.moved);
    moved.points[0].logical_x = 85;
    moved.points[0].logical_y = 65;
    const moved_pkt = try host.encodeTouchBatchPacket(f_origin, &moved, &tbuf);
    const moved_res = try host.ingestPacket(moved_pkt);
    try std.testing.expectEqual(IngestOutcomeKind.touch_forwarded, moved_res.kind);
    try std.testing.expectEqual(@as(u8, 1), moved_res.forwarded_touches);
    try std.testing.expectEqual(@as(u64, 1), host.stats.latched_gesture_continuations);

    var ended = moved;
    ended.points[0].phase = @backingInt(mobile.TouchPhase.ended);
    const ended_pkt = try host.encodeTouchBatchPacket(f_origin, &ended, &tbuf);
    const ended_res = try host.ingestPacket(ended_pkt);
    try std.testing.expectEqual(IngestOutcomeKind.touch_forwarded, ended_res.kind);
    try std.testing.expectEqual(@as(u8, 0), host.mobile_state.active_touch_count);
    try std.testing.expectEqual(@as(usize, 0), host.surface.latched_gesture_count);
    try std.testing.expectEqual(@as(u64, 2), host.stats.latched_gesture_continuations);

    const f_before_recreate = host.currentFrame();
    const began2_pkt = try host.encodeTouchBatchPacket(f_before_recreate, &began, &tbuf);
    const began2_res = try host.ingestPacket(began2_pkt);
    try std.testing.expectEqual(IngestOutcomeKind.touch_forwarded, began2_res.kind);
    try std.testing.expectEqual(@as(usize, 1), host.surface.latched_gesture_count);

    host.recreate();
    try std.testing.expectEqual(@as(u8, 0), host.mobile_state.active_touch_count);
    try std.testing.expectEqual(@as(usize, 0), host.surface.latched_gesture_count);
    const stale_move_pkt = try host.encodeTouchBatchPacket(f_before_recreate, &moved, &tbuf);
    const stale_move_res = try host.ingestPacket(stale_move_pkt);
    try std.testing.expectEqual(IngestOutcomeKind.touch_rejected_stale_incarnation, stale_move_res.kind);
}

test "etch_v2_bridge: latched continuation keeps original target over disabled/other nodes, cancels on target removal, rejects duplicate IDs, and clears pinch/pan on recreate" {
    const alloc = std.testing.allocator;
    const host = try alloc.create(MobileReviewBridge);
    defer alloc.destroy(host);
    try host.initInPlace(31, .{
        .platform = .ios,
        .surface_caps = etch_v2.ActionCapabilities.uiButton(),
    });

    const pixels: [16]u8 = .{ 0x10, 0x20, 0x30, 0xFF, 0x40, 0x50, 0x60, 0xFF, 0x70, 0x80, 0x90, 0xFF, 0xA0, 0xB0, 0xC0, 0xFF };
    var pkt_buf: [256]u8 = undefined;
    var tbuf: [256]u8 = undefined;

    const btn_a = etch_v2.SemanticNode.init(10, "A", etch_v2.ActionCapabilities.uiButton(), true, .{ 10, 10, 80, 80 });
    const btn_b_disabled = etch_v2.SemanticNode.init(20, "B", etch_v2.ActionCapabilities.uiButton(), false, .{ 120, 10, 80, 80 });
    const btn_c = etch_v2.SemanticNode.init(30, "C", etch_v2.ActionCapabilities.uiButton(), true, .{ 230, 10, 80, 80 });
    host.publishSemantic(&.{ btn_a, btn_b_disabled, btn_c });
    _ = try host.encodeMediaFramePacket(.{ .codec = .rgba8, .width = 2, .height = 2, .stride_bytes = 8 }, &pixels, true, &pkt_buf);
    const f_origin = host.currentFrame();

    var began: WireTouchBatch = .{
        .count = 1,
        .flags = WireTouchBatch.FLAG_RESOLVE_SPATIAL,
        .viewport_w = 390,
        .viewport_h = 844,
    };
    began.points[0] = .{ .touch_id = 7, .surface_id = 31, .phase = @backingInt(mobile.TouchPhase.began), .is_primary = 1, .logical_x = 40, .logical_y = 40 };
    const began_res = try host.ingestPacket(try host.encodeTouchBatchPacket(f_origin, &began, &tbuf));
    try std.testing.expectEqual(IngestOutcomeKind.touch_forwarded, began_res.kind);
    try std.testing.expectEqual(@as(u32, 10), began_res.action_outcome.?.resolved_node_id);

    var move_over_b = began;
    move_over_b.points[0].phase = @backingInt(mobile.TouchPhase.moved);
    move_over_b.points[0].logical_x = 150;
    move_over_b.points[0].logical_y = 40;
    const res_b = try host.ingestPacket(try host.encodeTouchBatchPacket(f_origin, &move_over_b, &tbuf));
    try std.testing.expectEqual(IngestOutcomeKind.touch_forwarded, res_b.kind);
    try std.testing.expectEqual(etch_v2.ActionStatus.accepted, res_b.action_outcome.?.status);
    try std.testing.expectEqual(@as(u32, 10), res_b.action_outcome.?.resolved_node_id);

    var move_over_c = move_over_b;
    move_over_c.points[0].logical_x = 260;
    const res_c = try host.ingestPacket(try host.encodeTouchBatchPacket(f_origin, &move_over_c, &tbuf));
    try std.testing.expectEqual(IngestOutcomeKind.touch_forwarded, res_c.kind);
    try std.testing.expectEqual(etch_v2.ActionStatus.accepted, res_c.action_outcome.?.status);
    try std.testing.expectEqual(@as(u32, 10), res_c.action_outcome.?.resolved_node_id);

    var mixed_batch: WireTouchBatch = .{
        .count = 2,
        .flags = WireTouchBatch.FLAG_RESOLVE_SPATIAL,
        .viewport_w = 390,
        .viewport_h = 844,
    };
    mixed_batch.points[0] = .{ .touch_id = 7, .surface_id = 31, .phase = @backingInt(mobile.TouchPhase.moved), .is_primary = 1, .logical_x = 150, .logical_y = 40 };
    mixed_batch.points[1] = .{ .touch_id = 8, .surface_id = 31, .phase = @backingInt(mobile.TouchPhase.began), .is_primary = 0, .logical_x = 260, .logical_y = 40 };
    const res_mixed = try host.ingestPacket(try host.encodeTouchBatchPacket(f_origin, &mixed_batch, &tbuf));
    try std.testing.expectEqual(IngestOutcomeKind.touch_forwarded, res_mixed.kind);
    try std.testing.expectEqual(etch_v2.ActionStatus.accepted, res_mixed.action_outcome.?.status);
    try std.testing.expectEqual(@as(u32, 10), res_mixed.action_outcome.?.resolved_node_id);
    var end_second: WireTouchBatch = .{ .count = 1, .viewport_w = 390, .viewport_h = 844 };
    end_second.points[0] = .{ .touch_id = 8, .surface_id = 31, .phase = @backingInt(mobile.TouchPhase.ended), .is_primary = 0, .logical_x = 260, .logical_y = 40 };
    _ = try host.ingestPacket(try host.encodeTouchBatchPacket(f_origin, &end_second, &tbuf));

    // A late move from the released contact must not inherit or displace the active drag.
    var late = mixed_batch;
    late.points[0] = end_second.points[0];
    late.points[0].phase = @backingInt(mobile.TouchPhase.moved);
    late.points[1] = mixed_batch.points[0];
    late.points[1].is_primary = 0;
    const orphan = try host.ingestPacket(try host.encodeTouchBatchPacket(f_origin, &late, &tbuf));
    try std.testing.expectEqual(@as(u8, 1), orphan.forwarded_touches);
    try std.testing.expectEqual(etch_v2.ActionStatus.target_not_found, orphan.action_outcome.?.status);
    try std.testing.expectEqual(@as(u8, 1), host.mobile_state.active_touch_count);
    late.points[1].is_primary = 1;
    const drag = try host.ingestPacket(try host.encodeTouchBatchPacket(f_origin, &late, &tbuf));
    try std.testing.expectEqual(@as(u8, 1), drag.forwarded_touches);
    try std.testing.expectEqual(@as(u32, 10), drag.action_outcome.?.resolved_node_id);

    var dup_batch: WireTouchBatch = .{ .count = 2, .viewport_w = 390, .viewport_h = 844 };
    dup_batch.points[0] = .{ .touch_id = 7, .surface_id = 31, .phase = @backingInt(mobile.TouchPhase.ended), .is_primary = 1, .logical_x = 40, .logical_y = 40 };
    dup_batch.points[1] = .{ .touch_id = 7, .surface_id = 31, .phase = @backingInt(mobile.TouchPhase.moved), .is_primary = 0, .logical_x = 50, .logical_y = 50 };
    try std.testing.expectError(error.InvalidTouchBatch, dup_batch.validate());

    for (0..etch_v2.MAX_RETAINED_SNAPSHOTS + 4) |step| {
        const dyn = etch_v2.SemanticNode.init(@intCast(100 + (step % 2)), "HUD", etch_v2.ActionCapabilities.uiButton(), true, .{ 0, 0, 5, 5 });
        host.publishSemantic(&.{ btn_a, btn_b_disabled, btn_c, dyn });
        _ = try host.encodeMediaFramePacket(.{ .codec = .rgba8, .width = 2, .height = 2, .stride_bytes = 8, .timestamp_ms = @intCast(16 * (step + 1)) }, &pixels, true, &pkt_buf);
    }
    try std.testing.expect(host.surface.findRetainedSnapshot(f_origin.presentation_frame_id) == null);
    const res_expired = try host.ingestPacket(try host.encodeTouchBatchPacket(f_origin, &move_over_c, &tbuf));
    try std.testing.expectEqual(IngestOutcomeKind.touch_forwarded, res_expired.kind);
    try std.testing.expectEqual(etch_v2.ActionStatus.accepted, res_expired.action_outcome.?.status);
    try std.testing.expectEqual(@as(u32, 10), res_expired.action_outcome.?.resolved_node_id);

    host.publishSemantic(&.{ btn_b_disabled, btn_c });
    const res_removed = try host.ingestPacket(try host.encodeTouchBatchPacket(f_origin, &move_over_c, &tbuf));
    try std.testing.expectEqual(IngestOutcomeKind.touch_rejected_action, res_removed.kind);
    try std.testing.expectEqual(etch_v2.ActionStatus.stale_generation, res_removed.action_outcome.?.status);
    try std.testing.expectEqual(@as(u8, 0), host.mobile_state.active_touch_count);
    try std.testing.expectEqual(@as(usize, 0), host.surface.latched_gesture_count);

    try std.testing.expect(host.mobile_state.injectPinch(.{
        .surface_id = 31,
        .phase = @backingInt(mobile.GesturePhase.began),
        .focal_x = 100,
        .focal_y = 100,
        .scale = 1.5,
        .velocity = 0.2,
    }));
    try std.testing.expect(host.mobile_state.injectPan(.{
        .surface_id = 31,
        .phase = @backingInt(mobile.GesturePhase.began),
        .translation_x = 12,
        .translation_y = -8,
        .velocity_x = 1.0,
        .velocity_y = -1.0,
    }));
    try std.testing.expect(host.mobile_state.pinch_active);
    try std.testing.expect(host.mobile_state.pan_active);

    host.recreate();
    try std.testing.expect(!host.mobile_state.pinch_active);
    try std.testing.expect(!host.mobile_state.pan_active);
    try std.testing.expectEqual(@as(f32, 1.0), host.mobile_state.last_pinch.scale);
    try std.testing.expectEqual(@as(f32, 0.0), host.mobile_state.last_pan.translation_x);
}
