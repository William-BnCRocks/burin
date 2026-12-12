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
        try self.checkStream();
        const i = self.hub.findClientSlot(client_id) orelse return error.ClientNotFound;
        if (self.members[i].client_id == client_id) return error.AlreadySubscribed;
        self.members[i] = .{ .client_id = client_id, .consumed = self.published };
    }

    /// Call on disconnect before the hub can recycle the numeric client ID.
    /// Safe after disconnect and after a different client has reused the slot.
    pub fn unsubscribe(self: *EtchFanout, client_id: u32) void {
        for (&self.members) |*member| {
            if (member.client_id == client_id) member.* = .{};
        }
    }

    fn validatePacket(packet: []const u8) !v2.MultiplexHeader {
        if (packet.len < header_len) return error.TruncatedPacket;
        const payload = packet[header_len..];
        const header = try v2.MultiplexHeader.fromBytes(packet[0..header_len], payload);
        if (header.track != @backingInt(v2.TrackKind.media_frame)) return error.InvalidTrack;
        const media = try bridge.MediaFramePayloadHeader.fromBytes(payload);
        switch (media.codec) {
            .rgba8, .jpeg, .webp => {},
            .h264, .dirty_tile_rgba8 => return error.UnsupportedCodec,
        }
        if (media.flags != bridge.MediaFramePayloadHeader.FLAG_KEYFRAME or
            media.dirty_x != 0 or media.dirty_y != 0 or
            ((media.dirty_w != 0 or media.dirty_h != 0) and
                (media.dirty_w != media.width or media.dirty_h != media.height)))
            return error.NotFullFrame;
        return header;
    }

    /// Copies one complete RGBA8, JPEG or WebP keyframe from the bridge.
    /// Sequence and presentation IDs must both increase, with gaps allowed.
    /// The producer is responsible for independently decodable image contents.
    pub fn publish(self: *EtchFanout, packet: []const u8) !void {
        try self.checkStream();
        if (packet.len > self.storage.len) return error.PacketTooLarge;
        if (overlaps(self.storage, packet)) return error.OverlappingBuffers;
        const header = try validatePacket(packet);
        if (header.surface_id != self.surface_id or header.frame.surface_incarnation != self.incarnation)
            return error.WrongStream;
        if (header.seq <= self.latest.seq or header.frame.presentation_frame_id <= self.latest.frame.presentation_frame_id)
            return error.StaleFrame;

        @memcpy(self.storage[0..packet.len], packet);
        self.latest = header;
        // Strictly increasing, nonzero wire sequences bound this local count.
        self.published += 1;
    }

    fn packetLen(self: *const EtchFanout) usize {
        return if (self.published == 0) 0 else header_len + self.latest.payload_len;
    }

    pub fn pendingBytes(self: *const EtchFanout, client_id: u32) !usize {
        const i = try self.memberIndex(client_id);
        return if (self.members[i].consumed == self.published) 0 else self.packetLen();
    }

    /// Returns a slice of out owned by the caller. On error no bytes or cursor
    /// change. A retry observes the newest packet, even if the old one expired.
    pub fn readLatest(self: *EtchFanout, client_id: u32, out: []u8) !?Delivery {
        const member = &self.members[try self.memberIndex(client_id)];
        if (member.consumed == self.published) return null;
        const len = self.packetLen();
        if (out.len < len) return error.BufferTooSmall;
        if (overlaps(self.storage, out[0..len])) return error.OverlappingBuffers;
        const skipped = self.published - member.consumed - 1;
        @memcpy(out[0..len], self.storage[0..len]);
        member.consumed = self.published;
        return .{ .bytes = out[0..len], .header = self.latest, .coalesced = skipped };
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
            const header = validatePacket(self.storage[0..self.packetLen()]) catch unreachable;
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
