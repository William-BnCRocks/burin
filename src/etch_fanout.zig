const std = @import("std");
const assert = std.debug.assert;
const transport = @import("transport.zig");
const v2 = @import("etch_v2.zig");
const bridge = @import("etch_v2_bridge.zig");
const capacity = transport.MAX_HUB_CLIENTS;
const header_len = @sizeOf(v2.MultiplexHeader);

/// One host-managed channel per live v2 surface. Serialize operations with hub
/// and surface changes. Keep both objects stable and lend the channel exclusive
/// packet storage (typically an arena slice) for its lifetime. Reinitialize and
/// explicitly resubscribe after surface recreation. Never copy a live channel.
/// Use transport.disconnectWithFanouts for hub disconnects. The hub supplies
/// client identities only. The v2 surface determines stream lifetime.
pub const EtchFanout = struct {
    hub: *const transport.EtchHub,
    surface: *const v2.DualTrackSurface,
    surface_id: u32,
    incarnation: u64,
    storage: []u8,
    latest: v2.MultiplexHeader = .{},
    published: u64 = 0,
    members: [capacity]Member = @splat(.{}),

    video: ?Video = null,

    const Video = struct {
        latest: bridge.MediaFramePayloadHeader = .{},
        ready: [capacity]bool = @splat(false),
        needs_idr: bool = true,
    };

    pub const max_packet_bytes = header_len + v2.MAX_MULTIPLEX_PAYLOAD_LEN;
    pub const max_peer_bytes = 64;

    const Member = struct {
        client_id: u32 = 0,
        consumed: u64 = 0,
        value: Value = .{},
    };

    pub const Value = struct {
        len: u8 = 0,
        bytes: [max_peer_bytes]u8 = @splat(0),

        /// Copy a peer value, leaving unused storage zeroed for deterministic hashing.
        pub fn init(bytes: []const u8) error{ValueTooLarge}!Value {
            if (bytes.len > max_peer_bytes) return error.ValueTooLarge;
            var value: Value = .{ .len = @intCast(bytes.len) };
            @memcpy(value.bytes[0..bytes.len], bytes);
            return value;
        }

        pub fn slice(self: *const Value) []const u8 {
            return self.bytes[0..@min(self.len, self.bytes.len)];
        }
    };

    pub const Peer = struct {
        client_id: u32 = 0,
        value: Value = .{},
    };

    /// Caller-owned snapshot in hub slot order. Zero client IDs mark empty slots.
    pub const PeerSnapshot = struct {
        slots: [capacity]Peer = @splat(.{}),

        pub const Diff = struct {
            removed: [capacity]bool = @splat(false),
            updated: [capacity]bool = @splat(false),
        };

        /// Apply removals from previous before updates from this snapshot.
        /// A reused slot may have both bits set. Intermediate writes coalesce.
        pub fn diff(self: *const PeerSnapshot, previous: *const PeerSnapshot) Diff {
            var changes: Diff = .{};
            for (&previous.slots, &self.slots, 0..) |*old, *new, i| {
                const replaced = old.client_id != new.client_id;
                changes.removed[i] = replaced and old.client_id != 0;
                changes.updated[i] = new.client_id != 0 and
                    (replaced or !std.mem.eql(u8, old.value.slice(), new.value.slice()));
            }
            return changes;
        }
    };

    pub const Delivery = struct {
        bytes: []const u8,
        header: v2.MultiplexHeader,
        /// Accepted publications skipped since subscribe or the preceding read.
        coalesced: u64,
    };

    pub fn init(hub: *const transport.EtchHub, surface: *const v2.DualTrackSurface, storage: []u8) !EtchFanout {
        if (storage.len <= header_len + bridge.MEDIA_HEADER_BYTES) return error.BufferTooSmall;
        if (surface.surface_id == 0 or surface.frame.surface_incarnation == 0 or
            surface.presentation_mode != .media_frame) return error.InvalidSurface;
        return .{
            .hub = hub,
            .surface = surface,
            .surface_id = surface.surface_id,
            .incarnation = surface.frame.surface_incarnation,
            .storage = storage[0..@min(storage.len, max_packet_bytes)],
        };
    }

    /// Dedicated inter-frame channel. New and lagging clients wait for an IDR.
    pub fn initH264(hub: *const transport.EtchHub, surface: *const v2.DualTrackSurface, storage: []u8) !EtchFanout {
        var channel = try init(hub, surface, storage);
        channel.video = .{};
        return channel;
    }

    fn checkStream(self: *const EtchFanout) !void {
        if (self.surface.surface_id != self.surface_id or
            self.surface.frame.surface_incarnation != self.incarnation or
            self.surface.presentation_mode != .media_frame) return error.ExpiredStream;
    }

    fn memberIndex(self: *const EtchFanout, client_id: u32) !usize {
        try self.checkStream();
        const i = self.hub.findClientSlot(client_id) orelse return error.ClientNotFound;
        if (self.members[i].client_id != client_id) return error.NotSubscribed;
        return i;
    }

    /// Authorization belongs to the host. Start with the next publication.
    pub fn subscribe(self: *EtchFanout, client_id: u32) !void {
        if (self.video != null) return error.UnsupportedCodec;
        try self.addMember(client_id);
    }

    pub fn subscribeH264(self: *EtchFanout, client_id: u32, codecs: bridge.CodecMask) !void {
        if (self.video == null or !codecs.h264) return error.UnsupportedCodec;
        try self.addMember(client_id);
    }

    fn addMember(self: *EtchFanout, client_id: u32) !void {
        try self.checkStream();
        const i = self.hub.findClientSlot(client_id) orelse return error.ClientNotFound;
        if (self.members[i].client_id == client_id) return error.AlreadySubscribed;
        self.members[i] = .{ .client_id = client_id, .consumed = self.published };
        if (self.video) |*video| video.ready[i] = false;
    }

    /// Call on disconnect before the hub can recycle the numeric client ID.
    /// Safe after disconnect and after a different client has reused the slot.
    pub fn unsubscribe(self: *EtchFanout, client_id: u32) void {
        for (&self.members, 0..) |*member, i| {
            if (member.client_id != client_id) continue;
            member.* = .{};
            if (self.video) |*video| video.ready[i] = false;
        }
    }

    const Packet = struct { header: v2.MultiplexHeader, media: bridge.MediaFramePayloadHeader };

    fn validatePacket(self: *const EtchFanout, packet: []const u8) !Packet {
        if (packet.len < header_len) return error.TruncatedPacket;
        const payload = packet[header_len..];
        const header = try v2.MultiplexHeader.fromBytes(packet[0..header_len], payload);
        if (header.track != @backingInt(v2.TrackKind.media_frame)) return error.InvalidTrack;
        const media = try bridge.MediaFramePayloadHeader.fromBytes(payload);
        const validated = Packet{ .header = header, .media = media };
        if (self.video != null) {
            if (media.codec != .h264) return error.UnsupportedCodec;
            try media.validateH264(payload[bridge.MEDIA_HEADER_BYTES..]);
            return validated;
        }
        switch (media.codec) {
            .rgba8, .jpeg, .webp => {},
            .h264, .dirty_tile_rgba8 => return error.UnsupportedCodec,
        }
        if (media.flags != bridge.MediaFramePayloadHeader.FLAG_KEYFRAME or
            media.dirty_x != 0 or media.dirty_y != 0 or
            ((media.dirty_w != 0 or media.dirty_h != 0) and
                (media.dirty_w != media.width or media.dirty_h != media.height)))
            return error.NotFullFrame;
        return validated;
    }

    /// Copies one image keyframe or, on an opt-in video channel, one access unit.
    /// Sequence and presentation IDs must both increase. Only independently
    /// decodable frames may cross sequence gaps.
    /// The producer is responsible for independently decodable image contents.
    pub fn publish(self: *EtchFanout, packet: []const u8) !void {
        try self.checkStream();
        if (packet.len > self.storage.len) return error.PacketTooLarge;
        if (overlaps(self.storage, packet)) return error.OverlappingBuffers;
        const validated = try self.validatePacket(packet);
        const header = validated.header;
        if (header.surface_id != self.surface_id or header.frame.surface_incarnation != self.incarnation)
            return error.WrongStream;
        if (header.seq <= self.latest.seq or header.frame.presentation_frame_id <= self.latest.frame.presentation_frame_id)
            return error.StaleFrame;

        if (self.video) |*video| {
            if (validated.media.flags == 0 and (video.needs_idr or header.seq - self.latest.seq != 1 or
                !validated.media.sameVideoFormat(video.latest)))
            {
                // Do not accept reordered deltas after detecting a broken prediction chain.
                video.needs_idr = true;
                return error.KeyframeRequired;
            }
            video.latest = validated.media;
            video.needs_idr = false;
        }
        @memcpy(self.storage[0..packet.len], packet);
        self.latest = header;
        // Strictly increasing, nonzero wire sequences bound this local count.
        self.published += 1;
    }

    fn packetLen(self: *const EtchFanout) usize {
        return if (self.published == 0) 0 else header_len + self.latest.payload_len;
    }

    /// Call when a transport drops a delivery or a decoder is reset. The
    /// discarded publication cannot subsequently prime a new decoder.
    pub fn resetDecoder(self: *EtchFanout, client_id: u32) !void {
        const i = try self.memberIndex(client_id);
        const video = if (self.video) |*v| v else return error.UnsupportedCodec;
        video.ready[i] = false;
        self.members[i].consumed = self.published;
    }

    /// A host can request an early IDR instead of buffering a partial GOP.
    pub fn needsKeyframe(self: *const EtchFanout, client_id: u32) !bool {
        const i = try self.memberIndex(client_id);
        const video = if (self.video) |*v| v else return error.UnsupportedCodec;
        if (video.needs_idr) return true;
        const behind = self.published - self.members[i].consumed;
        if (behind != 0 and video.latest.flags != 0) return false;
        return !video.ready[i] or behind > 1;
    }

    fn available(self: *const EtchFanout, i: usize) bool {
        const behind = self.published - self.members[i].consumed;
        if (behind == 0) return false;
        if (self.video) |*video| {
            if (video.latest.flags == 0) return video.ready[i] and behind == 1;
        }
        return true;
    }

    pub fn pendingBytes(self: *const EtchFanout, client_id: u32) !usize {
        const i = try self.memberIndex(client_id);
        return if (self.available(i)) self.packetLen() else 0;
    }

    /// Returns a slice of out owned by the caller. On error no bytes or cursor
    /// change. A retry observes the newest packet, even if the old one expired.
    pub fn readLatest(self: *EtchFanout, client_id: u32, out: []u8) !?Delivery {
        const i = try self.memberIndex(client_id);
        if (!self.available(i)) return null;
        const len = self.packetLen();
        if (out.len < len) return error.BufferTooSmall;
        if (overlaps(self.storage, out[0..len])) return error.OverlappingBuffers;
        @memcpy(out[0..len], self.storage[0..len]);
        const skipped = self.consumeLatest(i);
        return .{ .bytes = out[0..len], .header = self.latest, .coalesced = skipped };
    }

    /// Drain one unmasked RFC 6455 binary frame without a socket or a second
    /// payload copy. Requires the Sluice realtime module. Reserve up to ten
    /// bytes beyond the packet size. A short buffer leaves the cursor intact.
    /// Keep the returned bytes until the transport completes the send. For a
    /// dropped H.264 delivery call resetDecoder before draining again.
    pub fn readLatestWs(self: *EtchFanout, client_id: u32, out: []u8) !?Delivery {
        const i = try self.memberIndex(client_id);
        if (!self.available(i)) return null;
        if (overlaps(self.storage, out)) return error.OverlappingBuffers;
        const packet = self.storage[0..self.packetLen()];
        const frame = try @import("realtime").encodeServerFrame(.binary, true, packet, out);
        const skipped = self.consumeLatest(i);
        return .{ .bytes = frame, .header = self.latest, .coalesced = skipped };
    }

    fn consumeLatest(self: *EtchFanout, i: usize) u64 {
        const member = &self.members[i];
        const skipped = self.published - member.consumed - 1;
        member.consumed = self.published;
        if (self.video) |*video| video.ready[i] = true;
        return skipped;
    }

    /// An empty value withdraws the publisher's state without unsubscribing.
    pub fn publishPeer(self: *EtchFanout, client_id: u32, bytes: []const u8) !void {
        const i = try self.memberIndex(client_id);
        self.members[i].value = try Value.init(bytes);
    }

    /// Read the other live publishers. Membership requires both slot and ID.
    pub fn readPeers(self: *const EtchFanout, client_id: u32) !PeerSnapshot {
        const reader = try self.memberIndex(client_id);
        var snapshot: PeerSnapshot = .{};
        for (&self.members, &self.hub.clients, 0..) |*member, *client, i| {
            if (i == reader or member.value.len == 0 or !client.alive or client.client_id != member.client_id) continue;
            snapshot.slots[i] = .{ .client_id = member.client_id, .value = member.value };
        }
        return snapshot;
    }

    pub fn stateHash64(self: *const EtchFanout) u64 {
        var hash = std.hash.Wyhash.init(0);
        std.hash.autoHash(&hash, self.surface_id);
        std.hash.autoHash(&hash, self.incarnation);
        std.hash.autoHash(&hash, @as(u32, @intCast(self.storage.len)));
        std.hash.autoHash(&hash, self.published);
        for (&self.members) |*member| std.hash.autoHash(&hash, member.*);
        if (self.video) |*video| {
            std.hash.autoHash(&hash, video.ready);
            std.hash.autoHash(&hash, video.needs_idr);
        }
        hash.update(self.storage[0..self.packetLen()]);
        return hash.final();
    }

    pub fn assertInvariants(self: *const EtchFanout) void {
        assert(self.surface_id != 0 and self.incarnation != 0);
        assert(self.storage.len > header_len + bridge.MEDIA_HEADER_BYTES and self.storage.len <= max_packet_bytes);
        assert(self.published <= self.latest.seq and self.published <= self.latest.frame.presentation_frame_id);
        assert(self.packetLen() <= self.storage.len);
        if (self.published == 0) {
            assert(std.meta.eql(self.latest, v2.MultiplexHeader{}));
        } else {
            const validated = self.validatePacket(self.storage[0..self.packetLen()]) catch unreachable;
            const header = validated.header;
            if (self.video) |*video| assert(std.meta.eql(video.latest, validated.media));
            assert(std.meta.eql(header, self.latest));
            assert(header.surface_id == self.surface_id and header.frame.surface_incarnation == self.incarnation);
        }
        for (&self.members) |*member| {
            assert(member.consumed <= self.published);
            assert(member.value.len <= max_peer_bytes);
            assert(std.mem.allEqual(u8, member.value.bytes[member.value.len..], 0));
            if (member.client_id == 0) assert(member.value.len == 0 and member.consumed == 0);
        }
    }
};

fn overlaps(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    const x = @intFromPtr(a.ptr);
    const y = @intFromPtr(b.ptr);
    return if (x <= y) y - x < a.len else x - y < b.len;
}

const TestHost = struct {
    comp: @import("etch.zig").EtchCompositor,
    hub: transport.EtchHub,
    surface: v2.DualTrackSurface,
    storage: [128]u8,

    fn create() !*TestHost {
        const host = try std.testing.allocator.create(TestHost);
        host.comp.initInPlace(800, 600);
        host.hub = transport.EtchHub.init(&host.comp);
        host.surface = .{ .surface_id = 7, .frame = .{ .surface_incarnation = 9 } };
        host.storage = @splat(0xaa);
        return host;
    }
};

const TestPacket = struct {
    surface: u32 = 7,
    incarnation: u64 = 9,
    seq: u64 = 2,
    frame_id: u64 = 2,
    track: v2.TrackKind = .media_frame,
    media: bridge.MediaFramePayloadHeader = .{ .width = 1, .height = 1, .stride_bytes = 4 },

    fn encode(self: TestPacket) ![100]u8 {
        var packet: [100]u8 = undefined;
        @memcpy(packet[64..96], &self.media.toBytes());
        std.mem.writeInt(u32, packet[96..100], @truncate(self.frame_id), .little);
        const mux = try v2.MultiplexHeader.init(self.track, self.surface, .{
            .surface_incarnation = self.incarnation,
            .presentation_frame_id = self.frame_id,
        }, self.seq, packet[64..]);
        @memcpy(packet[0..64], &mux.toBytes());
        return packet;
    }
};

test "EtchFanout rejects invalid publications atomically and resumes at a new incarnation" {
    const host = try TestHost.create();
    defer std.testing.allocator.destroy(host);
    const client = try host.hub.connect();
    try std.testing.expectError(error.BufferTooSmall, EtchFanout.init(&host.hub, &host.surface, host.storage[0..96]));
    var channel = try EtchFanout.init(&host.hub, &host.surface, &host.storage);
    try channel.subscribe(client);
    const first = try (TestPacket{ .seq = 1, .frame_id = 1 }).encode();
    try channel.publish(&first);
    try channel.publishPeer(client, "pending");
    const before = channel.stateHash64();
    const original = host.storage;

    const Case = struct { TestPacket, anyerror };
    for ([_]Case{
        .{ .{ .track = .reliable_input }, error.InvalidTrack },
        .{ .{ .surface = 6 }, error.WrongStream },
        .{ .{ .incarnation = 8 }, error.WrongStream },
        .{ .{ .incarnation = 10 }, error.WrongStream },
        .{ .{ .seq = 0 }, error.StaleFrame },
        .{ .{ .seq = 1 }, error.StaleFrame },
        .{ .{ .frame_id = 1 }, error.StaleFrame },
        .{ .{ .frame_id = 0 }, error.StaleFrame },
        .{ .{ .media = .{ .width = 2, .height = 1, .stride_bytes = 4 } }, error.InvalidMediaHeader },
        .{ .{ .media = .{ .codec = .jpeg, .width = 1, .height = 1, .flags = 0 } }, error.NotFullFrame },
        .{ .{ .media = .{ .codec = .webp, .width = 2, .height = 1, .dirty_w = 1, .dirty_h = 1 } }, error.NotFullFrame },
        .{ .{ .media = .{ .codec = .h264, .width = 1, .height = 1 } }, error.UnsupportedCodec },
        .{ .{ .media = .{ .codec = .dirty_tile_rgba8, .width = 1, .height = 1, .dirty_w = 1, .dirty_h = 1, .stride_bytes = 4 } }, error.UnsupportedCodec },
    }) |case| {
        try std.testing.expectError(case[1], channel.publish(&try case[0].encode()));
        try std.testing.expectEqual(before, channel.stateHash64());
    }
    var bad = try (TestPacket{}).encode();
    bad[99] ^= 1;
    try std.testing.expectError(error.TruncatedPacket, channel.publish(bad[0..63]));
    try std.testing.expectError(error.PayloadLengthMismatch, channel.publish(bad[0..99]));
    try std.testing.expectError(error.ChecksumMismatch, channel.publish(&bad));
    try std.testing.expectError(error.PacketTooLarge, channel.publish(&@as([129]u8, @splat(0))));
    try std.testing.expectError(error.OverlappingBuffers, channel.publish(host.storage[1..101]));
    try std.testing.expectError(error.OverlappingBuffers, channel.readLatest(client, host.storage[1..]));
    try std.testing.expectError(error.ValueTooLarge, channel.publishPeer(client, &@as([65]u8, @splat(1))));
    try std.testing.expectError(error.AlreadySubscribed, channel.subscribe(client));
    try std.testing.expectEqual(before, channel.stateHash64());
    try std.testing.expectEqualSlices(u8, &original, &host.storage);
    var out: [128]u8 = @splat(0xcc);
    const delivery = (try channel.readLatest(client, &out)).?;
    try std.testing.expectEqualSlices(u8, &first, delivery.bytes);
    try std.testing.expect(std.mem.allEqual(u8, out[100..], 0xcc));

    var shorter: [97]u8 = undefined;
    const jpeg = bridge.MediaFramePayloadHeader{ .codec = .jpeg, .width = 1, .height = 1 };
    @memcpy(shorter[64..96], &jpeg.toBytes());
    shorter[96] = 0xff;
    const mux = try v2.MultiplexHeader.init(.media_frame, 7, .{ .surface_incarnation = 9, .presentation_frame_id = 3 }, 5, shorter[64..]);
    @memcpy(shorter[0..64], &mux.toBytes());
    try channel.publish(&shorter);
    var retry: [100]u8 = @splat(0xcc);
    try std.testing.expectError(error.BufferTooSmall, channel.readLatest(client, retry[0..96]));
    const retried = (try channel.readLatest(client, &retry)).?;
    try std.testing.expectEqualSlices(u8, &shorter, retried.bytes);
    try std.testing.expectEqual(0, retried.coalesced);
    try std.testing.expect(std.mem.allEqual(u8, retry[97..], 0xcc));

    const end = try (TestPacket{ .seq = std.math.maxInt(u64), .frame_id = std.math.maxInt(u64) }).encode();
    try channel.publish(&end);
    try std.testing.expectEqualSlices(u8, &first, delivery.bytes);
    try std.testing.expectError(error.StaleFrame, channel.publish(&first));
    host.surface.recreate();
    const expired = channel.stateHash64();
    try std.testing.expectError(error.ExpiredStream, channel.subscribe(try host.hub.connect()));
    try std.testing.expectEqual(expired, channel.stateHash64());
    try std.testing.expectError(error.ExpiredStream, channel.readLatest(client, &out));
    try std.testing.expectError(error.ExpiredStream, channel.readPeers(client));
    try std.testing.expectError(error.ExpiredStream, channel.publish(&end));
    channel = try EtchFanout.init(&host.hub, &host.surface, &host.storage);
    try std.testing.expectError(error.NotSubscribed, channel.readLatest(client, &out));
    try channel.subscribe(client);
    try std.testing.expect(try channel.readLatest(client, &out) == null);
    try std.testing.expectError(error.WrongStream, channel.publish(&end));
    const fresh = try (TestPacket{ .incarnation = host.surface.frame.surface_incarnation, .seq = 1, .frame_id = 1 }).encode();
    try channel.publish(&fresh);
    try std.testing.expectEqualSlices(u8, &fresh, (try channel.readLatest(client, &out)).?.bytes);
    channel.assertInvariants();
}

test "EtchFanout disconnect visits every local channel and preserves matching IDs on other hubs" {
    const a = try TestHost.create();
    defer std.testing.allocator.destroy(a);
    const b = try TestHost.create();
    defer std.testing.allocator.destroy(b);
    const extra = try TestHost.create();
    defer std.testing.allocator.destroy(extra);
    extra.surface.surface_id = 8;
    var first = try EtchFanout.init(&a.hub, &a.surface, &a.storage);
    var second = try EtchFanout.init(&a.hub, &extra.surface, &extra.storage);
    var remote = try EtchFanout.init(&b.hub, &b.surface, &b.storage);
    const id = try a.hub.connect();
    try std.testing.expectEqual(id, try b.hub.connect());
    const observer = try b.hub.connect();
    try remote.subscribe(observer);
    const channels = [_]*EtchFanout{ &first, &remote, &second };
    for (channels) |channel| {
        try channel.subscribe(id);
        try channel.publishPeer(id, "active");
        const packet = try (TestPacket{ .surface = channel.surface_id }).encode();
        try channel.publish(&packet);
    }
    const before = remote.stateHash64();
    transport.disconnectWithFanouts(&a.hub, id, &channels);
    a.hub.next_client_id = id;
    try std.testing.expectEqual(id, try a.hub.connect());
    var out: [100]u8 = undefined;
    try std.testing.expectError(error.NotSubscribed, first.readLatest(id, &out));
    try std.testing.expectError(error.NotSubscribed, second.readLatest(id, &out));
    try std.testing.expectEqual(before, remote.stateHash64());
    try std.testing.expectEqualStrings("active", (try remote.readPeers(observer)).slots[0].value.slice());
    try std.testing.expect(try remote.readLatest(id, &out) != null);
}

test "EtchFanout.Value accepts exactly the lengths that fit peer storage" {
    const bytes: [256]u8 = @splat(0xfe);
    for (0..EtchFanout.max_peer_bytes + 1) |len| {
        const value = try EtchFanout.Value.init(bytes[0..len]);
        try std.testing.expectEqualSlices(u8, bytes[0..len], value.slice());
        try std.testing.expect(std.mem.allEqual(u8, value.bytes[len..], 0));
    }
    try std.testing.expectError(error.ValueTooLarge, EtchFanout.Value.init(bytes[0 .. EtchFanout.max_peer_bytes + 1]));
    try std.testing.expectError(error.ValueTooLarge, EtchFanout.Value.init(&bytes));
}

test "EtchFanout.Value.slice bounds oversized lengths from direct initialization" {
    for ([_]u8{ EtchFanout.max_peer_bytes + 1, std.math.maxInt(u8) }) |len| {
        const value = EtchFanout.Value{ .len = len, .bytes = @splat(0xfe) };
        try std.testing.expectEqualSlices(u8, &value.bytes, value.slice());
    }
}

test "EtchFanout peer snapshots retain only the latest live value per publisher" {
    const host = try TestHost.create();
    defer std.testing.allocator.destroy(host);
    var channel = try EtchFanout.init(&host.hub, &host.surface, &host.storage);
    var clients: [capacity]u32 = undefined;
    var bytes: [EtchFanout.max_peer_bytes]u8 = @splat(0xfe);
    for (&clients) |*id| {
        id.* = try host.hub.connect();
        try channel.subscribe(id.*);
        try channel.publishPeer(id.*, &bytes);
    }
    @memset(&bytes, 0);
    const first = try channel.readPeers(clients[0]);
    try std.testing.expectEqual(0, first.slots[0].client_id);
    for (first.slots[1..], clients[1..]) |peer, id| {
        try std.testing.expectEqual(id, peer.client_id);
        try std.testing.expectEqual(bytes.len, peer.value.len);
        try std.testing.expect(std.mem.allEqual(u8, peer.value.slice(), 0xfe));
    }
    try channel.publishPeer(clients[1], "intermediate");
    try channel.publishPeer(clients[1], "z");
    try channel.publishPeer(clients[2], "");
    channel.unsubscribe(clients[3]);
    try std.testing.expectError(error.NotSubscribed, channel.publishPeer(clients[3], "x"));
    try channel.subscribe(clients[3]);
    const next = try channel.readPeers(clients[0]);
    var expected: EtchFanout.PeerSnapshot.Diff = .{};
    expected.updated[1] = true;
    expected.removed[2] = true;
    expected.removed[3] = true;
    try std.testing.expectEqualDeep(expected, next.diff(&first));
    try std.testing.expectEqualStrings("z", next.slots[1].value.slice());
    try std.testing.expect(std.mem.allEqual(u8, next.slots[1].value.bytes[1..], 0));
    try channel.publishPeer(clients[1], "z");
    try std.testing.expectEqualDeep(EtchFanout.PeerSnapshot.Diff{}, (try channel.readPeers(clients[0])).diff(&next));
    channel.assertInvariants();
}

fn runFanoutModel(seed: u64, trace: []u64) !void {
    const host = try TestHost.create();
    defer std.testing.allocator.destroy(host);
    var channel = try transport.EtchFanout.init(&host.hub, &host.surface, &host.storage);
    var random = std.Random.SplitMix64.init(seed);
    const Reader = struct {
        id: u32,
        joined: bool = false,
        unread: usize = 0,
        value: ?u8 = null,
    };
    var readers: [4]Reader = undefined;
    for (&readers) |*reader| reader.* = .{ .id = try host.hub.connect() };
    var latest: [100]u8 = undefined;
    var out: [100]u8 = undefined;
    var sequence: u64 = 0;
    var frame: u64 = 0;

    for (trace) |*digest| {
        const reader = &readers[random.next() % readers.len];
        const before = channel.stateHash64();
        switch (random.next() % 13) {
            12 => {
                // Replay supplies stream identities instead of using the process-wide allocator.
                host.surface.frame = .{ .surface_incarnation = channel.incarnation + 1 };
                try std.testing.expectError(error.ExpiredStream, channel.subscribe(reader.id));
                try std.testing.expectEqual(before, channel.stateHash64());
                channel = try EtchFanout.init(&host.hub, &host.surface, &host.storage);
                for (&readers) |*other| other.* = .{ .id = other.id };
                sequence = 0;
                frame = 0;
            },
            0 => {
                transport.disconnectWithFanouts(&host.hub, reader.id, &.{&channel});
                reader.* = .{ .id = try host.hub.connect() };
            },
            1 => {
                channel.unsubscribe(reader.id);
                reader.* = .{ .id = reader.id };
            },
            2, 3 => {
                if (reader.joined) {
                    try std.testing.expectError(error.AlreadySubscribed, channel.subscribe(reader.id));
                    try std.testing.expectEqual(before, channel.stateHash64());
                } else {
                    try channel.subscribe(reader.id);
                    reader.joined = true;
                }
            },
            4, 5, 6 => {
                sequence += 1 + random.next() % 13;
                frame += 1 + random.next() % 7;
                latest = try (TestPacket{ .incarnation = channel.incarnation, .seq = sequence, .frame_id = frame }).encode();
                try channel.publish(&latest);
                for (&readers) |*other| {
                    if (other.joined) other.unread += 1;
                }
            },
            7 => {
                var corrupt = try (TestPacket{ .incarnation = channel.incarnation, .seq = sequence + 1, .frame_id = frame + 1 }).encode();
                corrupt[64 + random.next() % 36] ^= 1;
                try std.testing.expectError(error.ChecksumMismatch, channel.publish(&corrupt));
                try std.testing.expectEqual(before, channel.stateHash64());
            },
            8, 9 => {
                const value: u8 = @truncate(random.next());
                const bytes = if (value % 4 == 0) "" else &[_]u8{value};
                if (reader.joined) {
                    try channel.publishPeer(reader.id, bytes);
                    reader.value = if (bytes.len == 0) null else value;
                } else {
                    try std.testing.expectError(error.NotSubscribed, channel.publishPeer(reader.id, bytes));
                    try std.testing.expectEqual(before, channel.stateHash64());
                }
            },
            else => {
                @memset(&out, 0x55);
                const len: usize = if (random.next() % 4 == 0) 99 else 100;
                const can_read = reader.joined and reader.unread != 0 and len >= latest.len;
                const result = channel.readLatest(reader.id, out[0..len]);
                if (!reader.joined) {
                    try std.testing.expectError(error.NotSubscribed, result);
                } else if (reader.unread == 0) {
                    try std.testing.expect(try result == null);
                } else if (len < latest.len) {
                    try std.testing.expectError(error.BufferTooSmall, result);
                } else {
                    const delivery = (try result).?;
                    try std.testing.expectEqualSlices(u8, &latest, delivery.bytes);
                    try std.testing.expectEqual(reader.unread - 1, delivery.coalesced);
                    reader.unread = 0;
                }
                if (!can_read) {
                    try std.testing.expect(std.mem.allEqual(u8, &out, 0x55));
                    try std.testing.expectEqual(before, channel.stateHash64());
                }
            },
        }
        for (&readers) |*observer| {
            if (!observer.joined) {
                try std.testing.expectError(error.NotSubscribed, channel.readPeers(observer.id));
                continue;
            }
            const expected_bytes: usize = if (observer.unread > 0) latest.len else 0;
            try std.testing.expectEqual(expected_bytes, try channel.pendingBytes(observer.id));
            const snapshot = try channel.readPeers(observer.id);
            for (&readers, 0..) |*publisher, i| {
                const peer = &snapshot.slots[i];
                if (publisher == observer or publisher.value == null) {
                    try std.testing.expectEqual(0, peer.client_id);
                } else {
                    try std.testing.expectEqual(publisher.id, peer.client_id);
                    try std.testing.expectEqualSlices(u8, &.{publisher.value.?}, peer.value.slice());
                }
            }
        }
        channel.assertInvariants();
        host.hub.assertInvariants();
        digest.* = channel.stateHash64();
    }
}

test "EtchFanout matches independent per-reader backlogs and peer state on cold replay" {
    var first: [2048]u64 = undefined;
    var replay: [first.len]u64 = undefined;
    try runFanoutModel(0x3f8aec01, &first);
    try runFanoutModel(0x3f8aec01, &replay);
    try std.testing.expectEqualSlices(u64, &first, &replay);
}

const TestVideo = struct {
    const caps: bridge.WireDeviceCaps = .{ .codec_mask = .{ .h264 = true } };
    const media: bridge.MediaFramePayloadHeader = .{ .codec = .h264, .width = 1920, .height = 1080 };
    const delta: bridge.MediaFramePayloadHeader = .{ .codec = .h264, .width = 1920, .height = 1080, .flags = 0 };
    // Minimal framing fixtures. Decoding slice syntax is the endpoint's job.
    const idr = "\x00\x00\x00\x01\x67\x64\x00\x2a\x00\x00\x01\x68\x80\x00\x00\x01\x65\x80";
    const predicted = "\x00\x00\x01\x41\x80";

    fn endpoint() !*bridge.MobileReviewBridge {
        const value = try std.testing.allocator.create(bridge.MobileReviewBridge);
        errdefer std.testing.allocator.destroy(value);
        try value.initInPlace(7, caps);
        return value;
    }
};

test "H264: a slow client, late join, reset and source gap wait for configured IDR independently" {
    const t = std.testing;
    const host = try TestHost.create();
    defer t.allocator.destroy(host);
    const tx = try TestVideo.endpoint();
    defer t.allocator.destroy(tx);
    var channel = try EtchFanout.initH264(&host.hub, &tx.surface, &host.storage);
    const fast = try host.hub.connect();
    const slow = try host.hub.connect();
    const late = try host.hub.connect();
    const caps = TestVideo.caps.codec_mask;
    try t.expectError(error.UnsupportedCodec, channel.subscribe(fast));
    try t.expectError(error.UnsupportedCodec, channel.subscribeH264(fast, .{}));
    try channel.subscribeH264(fast, caps);
    try channel.subscribeH264(slow, caps);
    try t.expect(try channel.needsKeyframe(fast));
    var buf: [128]u8 = undefined;
    var out: [128]u8 = undefined;
    const key = try tx.encodeMediaFramePacket(TestVideo.media, TestVideo.idr, false, &buf);
    var legacy = try EtchFanout.init(&host.hub, &tx.surface, &host.storage);
    try t.expectError(error.UnsupportedCodec, legacy.subscribeH264(fast, caps));
    try t.expectError(error.UnsupportedCodec, legacy.publish(key));
    try channel.publish(key);
    try t.expectError(error.BufferTooSmall, channel.readLatest(fast, out[0..96]));
    try t.expectEqualSlices(u8, key, (try channel.readLatest(fast, &out)).?.bytes);
    try channel.subscribeH264(late, caps);
    for (0..3) |_| {
        const packet = try tx.encodeMediaFramePacket(TestVideo.delta, TestVideo.predicted, false, &buf);
        try channel.publish(packet);
        try t.expectEqualSlices(u8, packet, (try channel.readLatest(fast, &out)).?.bytes);
        try t.expect(!try channel.needsKeyframe(fast));
        for ([_]u32{ slow, late }) |client| {
            try t.expect(try channel.needsKeyframe(client));
            try t.expectEqual(0, try channel.pendingBytes(client));
            try t.expect(try channel.readLatest(client, &out) == null);
        }
        channel.assertInvariants();
    }
    try channel.publish(try tx.encodeMediaFramePacket(TestVideo.media, TestVideo.idr, false, &buf));
    try t.expectEqual(4, (try channel.readLatest(slow, &out)).?.coalesced);
    try t.expectEqual(3, (try channel.readLatest(late, &out)).?.coalesced);
    _ = (try channel.readLatest(fast, &out)).?;
    // The slow decoder is primed but misses a reference. It must not see
    // a later delta, even though it previously consumed a configured key.
    for (0..2) |_| {
        try channel.publish(try tx.encodeMediaFramePacket(TestVideo.delta, TestVideo.predicted, false, &buf));
        _ = (try channel.readLatest(fast, &out)).?;
    }
    try t.expect(try channel.needsKeyframe(slow));
    try t.expectEqual(0, try channel.pendingBytes(slow));
    try t.expect(try channel.readLatest(slow, &out) == null);
    try channel.publish(try tx.encodeMediaFramePacket(TestVideo.media, TestVideo.idr, false, &buf));
    try t.expectEqual(2, (try channel.readLatest(slow, &out)).?.coalesced);
    _ = (try channel.readLatest(fast, &out)).?;
    _ = (try channel.readLatest(late, &out)).?;
    try channel.resetDecoder(slow);
    channel.unsubscribe(late);
    try channel.subscribeH264(late, caps);
    try channel.publish(try tx.encodeMediaFramePacket(TestVideo.delta, TestVideo.predicted, false, &buf));
    try t.expect(try channel.readLatest(slow, &out) == null);
    try t.expect(try channel.readLatest(late, &out) == null);
    _ = (try channel.readLatest(fast, &out)).?;
    var delayed: [128]u8 = undefined;
    const missing = try tx.encodeMediaFramePacket(TestVideo.delta, TestVideo.predicted, false, &delayed);
    const gap = try tx.encodeMediaFramePacket(TestVideo.delta, TestVideo.predicted, false, &buf);
    try t.expectError(error.KeyframeRequired, channel.publish(gap));
    try t.expectError(error.KeyframeRequired, channel.publish(missing));
    try t.expect(try channel.needsKeyframe(fast));
    try channel.publish(try tx.encodeMediaFramePacket(TestVideo.media, TestVideo.idr, false, &buf));
    for ([_]u32{ slow, fast, late }) |client| {
        try t.expect(!try channel.needsKeyframe(client));
        _ = (try channel.readLatest(client, &out)).?;
    }
    tx.recreate();
    try t.expectError(error.ExpiredStream, channel.pendingBytes(fast));
}

test "H264: local opt-in, payload, format, decoder reset, receive gap and recreation" {
    const t = std.testing;
    const tx = try TestVideo.endpoint();
    defer t.allocator.destroy(tx);
    const rx = try TestVideo.endpoint();
    defer t.allocator.destroy(rx);
    var buf: [128]u8 = undefined;
    try tx.initInPlace(7, .{});
    _ = try tx.ingestPacket(try rx.encodeDeviceCapsPacket(TestVideo.caps, &buf));
    try t.expectError(error.UnsupportedCodec, tx.encodeMediaFramePacket(TestVideo.media, TestVideo.idr, false, &buf));
    try t.expectError(error.UnsupportedCodec, tx.ingestPacket(try rx.encodeMediaFramePacket(TestVideo.media, TestVideo.idr, false, &buf)));
    try tx.initInPlace(7, TestVideo.caps);
    try t.expectError(error.KeyframeRequired, tx.encodeMediaFramePacket(TestVideo.delta, TestVideo.predicted, false, &buf));
    try t.expectError(error.InvalidAccessUnit, tx.encodeMediaFramePacket(TestVideo.media, TestVideo.predicted, false, &buf));
    var bad = TestVideo.media;
    bad.stride_bytes = 1;
    try t.expectError(error.InvalidMediaHeader, tx.encodeMediaFramePacket(bad, TestVideo.idr, false, &buf));
    bad.stride_bytes = 0;
    bad.flags = 2;
    try t.expectError(error.InvalidMediaHeader, tx.encodeMediaFramePacket(bad, TestVideo.idr, false, &buf));
    try t.expectEqual(0, tx.tx_media_seq);
    const key = try tx.encodeMediaFramePacket(TestVideo.media, TestVideo.idr, false, &buf);
    try t.expectEqual(.media_frame_accepted, (try rx.ingestPacket(key)).kind);
    try t.expectEqual(.media_frame_dropped_stale, (try rx.ingestPacket(key)).kind);
    var resized = TestVideo.delta;
    resized.width = 1280;
    try t.expectError(error.KeyframeRequired, tx.encodeMediaFramePacket(resized, TestVideo.predicted, false, &buf));
    _ = try tx.encodeMediaFramePacket(TestVideo.delta, TestVideo.predicted, false, &buf);
    try t.expectError(error.KeyframeRequired, rx.ingestPacket(try tx.encodeMediaFramePacket(TestVideo.delta, TestVideo.predicted, false, &buf)));
    try t.expectEqual(1, rx.rx_media_seq);
    resized.flags = 1;
    _ = try rx.ingestPacket(try tx.encodeMediaFramePacket(resized, TestVideo.idr, false, &buf));
    resized.flags = 0;
    _ = try rx.ingestPacket(try tx.encodeMediaFramePacket(resized, TestVideo.predicted, false, &buf));
    rx.resetH264();
    try t.expectError(error.KeyframeRequired, rx.ingestPacket(try tx.encodeMediaFramePacket(resized, TestVideo.predicted, false, &buf)));
    tx.recreate();
    try t.expectError(error.KeyframeRequired, tx.encodeMediaFramePacket(resized, TestVideo.predicted, false, &buf));
    try t.expectEqual(.media_frame_accepted, (try rx.ingestPacket(try tx.encodeMediaFramePacket(TestVideo.media, TestVideo.idr, false, &buf))).kind);
}

test "H264: fanout and receiver validate the wire independently of the encoder" {
    const t = std.testing;
    const host = try TestHost.create();
    defer t.allocator.destroy(host);
    const rx = try TestVideo.endpoint();
    defer t.allocator.destroy(rx);
    var channel = try EtchFanout.initH264(&host.hub, &host.surface, &host.storage);
    const client = try host.hub.connect();
    try channel.subscribeH264(client, TestVideo.caps.codec_mask);
    const before = channel.stateHash64();
    var raw: [128]u8 = undefined;
    @memcpy(raw[64..96], &TestVideo.media.toBytes());
    // Well-formed multiplex envelope, but no decoder configuration or IDR.
    const end = 96 + TestVideo.predicted.len;
    @memcpy(raw[96..end], TestVideo.predicted);
    const mux = try v2.MultiplexHeader.init(.media_frame, 7, .{
        .surface_incarnation = 9,
        .presentation_frame_id = 1,
    }, 1, raw[64..end]);
    @memcpy(raw[0..64], &mux.toBytes());
    try t.expectError(error.InvalidAccessUnit, channel.publish(raw[0..end]));
    try t.expectError(error.InvalidAccessUnit, rx.ingestPacket(raw[0..end]));
    try t.expectEqual(before, channel.stateHash64());
    try t.expectEqual(0, rx.rx_media_seq);
    const image = try (TestPacket{}).encode();
    try t.expectError(error.UnsupportedCodec, channel.publish(&image));
    try t.expectEqual(before, channel.stateHash64());
}
