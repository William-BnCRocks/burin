//! Opt-in reliable replacement stream. Negotiate this stream separately from
//! touch and semantic input. A transport message is exactly one Etch v2 packet.
//! The body is a BUR1 offer or a BUA1 report of the currently active version.
const std = @import("std");
const etch = @import("etch_v2.zig");
const replacement = @import("replacement.zig");
pub const Offer = replacement.Offer;
pub const Ack = replacement.Ack;
pub const Version = replacement.Version;
pub const PACKET_BYTES = 64 + replacement.CONTROL_BYTES;
pub const Packet = [PACKET_BYTES]u8;
pub const FramedOffer = struct { seq: u64, offer: Offer };
pub const FramedAck = struct { seq: u64, ack: Ack };

/// On a byte stream, retain the reader across packets. Close the stream after
/// a read error. No buffer is sized from a peer-supplied length. Pass the
/// returned packet to a route decoder to validate its CRC and both identities.
pub fn readPacket(reader: *std.Io.Reader) !Packet {
    var packet: Packet = undefined;
    try reader.readSliceAll(packet[0..64]);
    const header = try etch.MultiplexHeader.decodeHeader(packet[0..64]);
    if (header.track != @backingInt(etch.TrackKind.reliable_input)) return error.WrongTrack;
    if (header.payload_len != replacement.CONTROL_BYTES) return error.InvalidSize;
    try reader.readSliceAll(packet[64..]);
    return packet;
}

/// Bind both identities at stream negotiation. A 64-bit Etch surface lifetime
/// is independent of the application's region lifetime.
pub const Route = struct {
    surface_id: u32,
    surface_incarnation: u64,
    region: u32,
    incarnation: u32,

    fn check(self: Route, region: u32, incarnation: u32) !void {
        if (self.surface_id == 0 or self.surface_incarnation == 0 or self.region == 0 or self.incarnation == 0)
            return error.InvalidRoute;
        if (self.region != region or self.incarnation != incarnation) return error.WrongRegion;
    }

    fn wrap(self: Route, seq: u64, body: [replacement.CONTROL_BYTES]u8) !Packet {
        if (seq == 0) return error.InvalidSequence;
        const header = try etch.MultiplexHeader.init(.reliable_input, self.surface_id, .{
            .surface_incarnation = self.surface_incarnation,
        }, seq, &body);
        return header.toBytes() ++ body;
    }

    fn unwrap(self: Route, bytes: []const u8) !u64 {
        if (bytes.len != PACKET_BYTES) return error.InvalidSize;
        const header = try etch.MultiplexHeader.fromBytes(bytes[0..64], bytes[64..]);
        if (header.track != @backingInt(etch.TrackKind.reliable_input)) return error.WrongTrack;
        if (header.surface_id != self.surface_id or header.frame.surface_incarnation != self.surface_incarnation)
            return error.WrongSurface;
        if (header.frame.presentation_frame_id != 0 or header.frame.hit_test_snapshot_id != 0 or header.frame.action_gen != 0)
            return error.UnexpectedFrame;
        if (header.seq == 0) return error.InvalidSequence;
        return header.seq;
    }

    pub fn encodeOffer(self: Route, seq: u64, offer: Offer) !Packet {
        try self.check(offer.region, offer.incarnation);
        return self.wrap(seq, try offer.encode());
    }

    pub fn decodeOffer(self: Route, bytes: []const u8) !FramedOffer {
        const seq = try self.unwrap(bytes);
        const offer = try Offer.decode(bytes[64..]);
        try self.check(offer.region, offer.incarnation);
        return .{ .seq = seq, .offer = offer };
    }

    pub fn encodeAck(self: Route, seq: u64, ack: Ack) !Packet {
        try self.check(ack.region, ack.incarnation);
        return self.wrap(seq, try ack.encode());
    }

    pub fn decodeAck(self: Route, bytes: []const u8) !FramedAck {
        const seq = try self.unwrap(bytes);
        const ack = try Ack.decode(bytes[64..]);
        try self.check(ack.region, ack.incarnation);
        return .{ .seq = seq, .ack = ack };
    }
};

/// Local, fixed-capacity allowlist. Set supplies set_id and version and may
/// hold precompiled handles or borrowed slices. Keep those resources immutable
/// and alive while registered. A wire message can never create a registry entry.
pub fn Registry(comptime Set: type, comptime capacity: usize) type {
    if (capacity == 0) @compileError("registry needs at least one slot");
    return struct {
        const Self = @This();
        entries: [capacity]Set = undefined,
        len: usize = 0,

        pub fn approve(self: *Self, set: Set) !void {
            const v = set.version;
            if (set.set_id == 0 or v.core == 0 or v.schema == 0 or v.revision == 0)
                return error.InvalidSet;
            for (self.entries[0..self.len]) |entry| {
                if (entry.set_id == set.set_id) return error.DuplicateSet;
            }
            if (self.len == capacity) return error.RegistryFull;
            self.entries[self.len] = set;
            self.len += 1;
        }

        pub fn resolve(self: *const Self, offer: Offer) ?Set {
            for (self.entries[0..self.len]) |entry| {
                if (entry.set_id == offer.set_id and std.meta.eql(entry.version, offer.version)) return entry;
            }
            return null;
        }
    };
}

pub const Reply = struct {
    status: enum { activated, rejected, replay },
    packet: Packet,
};

pub const Receipt = union(enum) {
    prepared,
    pending,
    reply: Reply,
};

fn descriptor(session: anytype) !Ack {
    return Ack.decode(&try session.acknowledgement());
}

fn target(offer: Offer) !Ack {
    if (offer.expected_generation == std.math.maxInt(u32)) return error.Exhausted;
    return .{
        .region = offer.region,
        .incarnation = offer.incarnation,
        .generation = offer.expected_generation + 1,
        .version = offer.version,
        .set_id = offer.set_id,
    };
}

/// One receiver exclusively owns replacement on its session. Keep it across
/// socket reconnects. The caller still dispatches ordinary input to the live
/// session while a candidate is prepared.
pub const Receiver = struct {
    route: Route,
    live: Ack,
    last: ?FramedOffer = null,
    pending: ?FramedOffer = null,

    pub fn init(route: Route, session: anytype) !Receiver {
        const current = try descriptor(session);
        try route.check(current.region, current.incarnation);
        return .{ .route = route, .live = current };
    }

    fn checkLive(self: *const Receiver, session: anytype) !void {
        if (!std.meta.eql(self.live, try descriptor(session))) return error.SessionChanged;
    }

    /// No acknowledgement exists before the first settled request. A prepared
    /// but uncommitted candidate never appears in a reconnect report.
    pub fn reconnect(self: *const Receiver, session: anytype) !?Packet {
        try self.checkLive(session);
        const last = self.last orelse return null;
        return try self.route.encodeAck(last.seq, self.live);
    }

    fn settle(self: *Receiver, request: FramedOffer, current: Ack, activated: bool) !Reply {
        const expected = if (activated) try target(request.offer) else self.live;
        if (!std.meta.eql(expected, current)) return error.SessionChanged;
        const packet = try self.route.encodeAck(request.seq, current);
        self.live = current;
        self.last = request;
        self.pending = null;
        return .{ .status = if (activated) .activated else .rejected, .packet = packet };
    }

    /// Corruption, misrouting and gaps do not consume a sequence number.
    /// A well-formed but unapproved or stale offer is settled with the live
    /// descriptor so the sender can advance without guessing the outcome.
    pub fn receive(self: *Receiver, session: anytype, registry: anytype, bytes: []const u8) !Receipt {
        const request = try self.route.decodeOffer(bytes);
        try self.checkLive(session);
        const seq = if (self.last) |last| last.seq else 0;
        if (request.seq < seq) return error.StaleSequence;
        if (request.seq == seq) {
            if (!std.meta.eql(request.offer, self.last.?.offer)) return error.SequenceConflict;
            return .{ .reply = .{ .status = .replay, .packet = try self.route.encodeAck(seq, self.live) } };
        }
        // request.seq > seq, so seq + 1 cannot overflow.
        if (request.seq != seq + 1) return error.SequenceGap;
        if (self.pending) |pending| {
            if (!std.meta.eql(request, pending)) return error.SequenceConflict;
            return .pending;
        }
        const offer = request.offer;
        if (offer.expected_generation != self.live.generation or self.live.generation == std.math.maxInt(u32) or
            offer.version.revision <= self.live.version.revision or offer.set_id == self.live.set_id)
            return .{ .reply = try self.settle(request, self.live, false) };
        const approved = registry.resolve(offer) orelse return .{ .reply = try self.settle(request, self.live, false) };
        session.prepare(bytes[64..], approved) catch |err| {
            if (err == error.Busy) return error.Busy;
            return .{ .reply = try self.settle(request, try descriptor(session), false) };
        };
        self.pending = request;
        return .prepared;
    }

    /// Called between frame passes. Busy is retryable and leaves the candidate
    /// intact. All terminal failures report the original, still-live descriptor.
    pub fn frame(self: *Receiver, session: anytype) !Reply {
        const request = self.pending orelse return error.NoCandidate;
        try self.checkLive(session);
        _ = session.activate() catch |err| {
            if (err == error.Busy) return error.Busy;
            session.cancel();
            return self.settle(request, try descriptor(session), false);
        };
        return self.settle(request, try descriptor(session), true);
    }
};

/// Stop-and-wait sender. One outstanding request bounds reconnect state and
/// permits an unambiguous negative response using only the live descriptor.
pub const Sender = struct {
    route: Route,
    live: Ack,
    seq: u64 = 0,
    pending: ?Offer = null,

    pub fn init(route: Route, current: Ack) !Sender {
        try route.check(current.region, current.incarnation);
        _ = try current.encode();
        return .{ .route = route, .live = current };
    }

    pub fn offer(self: *Sender, version: Version, set_id: u32) !Packet {
        if (self.pending != null) return error.Busy;
        if (self.seq == std.math.maxInt(u64) or self.live.generation == std.math.maxInt(u32)) return error.Exhausted;
        if (version.revision <= self.live.version.revision or set_id == self.live.set_id) return error.StaleRevision;
        const next: Offer = .{
            .region = self.live.region,
            .incarnation = self.live.incarnation,
            .expected_generation = self.live.generation,
            .version = version,
            .set_id = set_id,
        };
        const bytes = try self.route.encodeOffer(self.seq + 1, next);
        self.pending = next;
        return bytes;
    }

    pub fn retry(self: *const Sender) !Packet {
        const request = self.pending orelse return error.NoCandidate;
        return self.route.encodeOffer(self.seq + 1, request);
    }

    pub const Outcome = enum { activated, rejected, duplicate };

    pub fn accept(self: *Sender, bytes: []const u8) !Outcome {
        const report = try self.route.decodeAck(bytes);
        if (report.seq == self.seq and std.meta.eql(report.ack, self.live)) return .duplicate;
        const request = self.pending orelse return error.UnexpectedAck;
        if (report.seq != self.seq + 1) return error.UnexpectedAck;
        const activated = std.meta.eql(report.ack, try target(request));
        if (!activated and !std.meta.eql(report.ack, self.live)) return error.UnexpectedAck;
        self.seq = report.seq;
        self.live = report.ack;
        self.pending = null;
        return if (activated) .activated else .rejected;
    }
};

const t = std.testing;
const test_route: Route = .{ .surface_id = 7, .surface_incarnation = 0x10000000b, .region = 9, .incarnation = 42 };
const initial: Ack = .{ .region = 9, .incarnation = 42, .generation = 1, .version = .{ .core = 1, .schema = 1, .revision = 1 }, .set_id = 1 };
const TestSet = struct { version: Version, set_id: u32 };
const upgrade: TestSet = .{ .version = .{ .core = 1, .schema = 2, .revision = 2 }, .set_id = 2 };
const TestHost = struct {
    live: Ack = initial,
    staged: ?Offer = null,
    prepares: usize = 0,
    activations: usize = 0,
    busy: bool = false,
    fail: bool = false,

    fn acknowledgement(self: *const TestHost) ![32]u8 {
        return self.live.encode();
    }

    fn prepare(self: *TestHost, bytes: []const u8, set: TestSet) !void {
        if (self.staged != null) return error.Busy;
        const offer = try Offer.decode(bytes);
        if (offer.set_id != set.set_id or !std.meta.eql(offer.version, set.version)) return error.WrongSet;
        self.staged = offer;
        self.prepares += 1;
    }

    fn activate(self: *TestHost) !void {
        if (self.busy) return error.Busy;
        if (self.fail) return error.MigrationFailed;
        self.live = try target(self.staged.?);
        self.activations += 1;
        self.cancel();
    }

    fn cancel(self: *TestHost) void {
        self.staged = null;
    }
};

test "full Etch envelope, CRC, direction, frame and independent lifetimes" {
    var sender = try Sender.init(test_route, initial);
    const bytes = try sender.offer(upgrade.version, upgrade.set_id);
    try t.expectEqual(96, bytes.len);
    try t.expectEqualSlices(u8, "ETV2\x02\x00\x04\x02", bytes[0..8]);
    try t.expectEqualSlices(u8, "BUR1", bytes[64..68]);
    const parsed = try test_route.decodeOffer(&bytes);
    try t.expectEqualDeep(sender.pending.?, parsed.offer);
    for (0..bytes.len) |i| {
        try t.expectError(error.InvalidSize, test_route.decodeOffer(bytes[0..i]));
        var changed = bytes;
        changed[i] ^= 1;
        if (test_route.decodeOffer(&changed)) |_| return error.AcceptedCorruption else |_| {}
    }
    try t.expectError(error.InvalidSize, test_route.decodeOffer(&(bytes ++ .{0})));
    try t.expectError(error.InvalidMagic, test_route.decodeAck(&bytes));
    var other = test_route;
    other.surface_incarnation = 11;
    try t.expectError(error.WrongSurface, other.decodeOffer(&bytes));
    other = test_route;
    other.incarnation += 1;
    try t.expectError(error.WrongRegion, other.decodeOffer(&bytes));
    const body = bytes[64..].*;
    const wrong = try etch.MultiplexHeader.init(.media_frame, 7, .{ .surface_incarnation = test_route.surface_incarnation }, 1, &body);
    try t.expectError(error.WrongTrack, test_route.decodeOffer(&(wrong.toBytes() ++ body)));
    const framed = try etch.MultiplexHeader.init(.reliable_input, 7, .{ .surface_incarnation = test_route.surface_incarnation, .action_gen = 5 }, 1, &body);
    try t.expectError(error.UnexpectedFrame, test_route.decodeOffer(&(framed.toBytes() ++ body)));
    try t.expectError(error.InvalidSequence, test_route.encodeOffer(0, parsed.offer));
}

test "busy activation, lost reply and exact retry never repeat migration" {
    var registry: Registry(TestSet, 1) = .{};
    try registry.approve(upgrade);
    try t.expectError(error.DuplicateSet, registry.approve(upgrade));
    try t.expectError(error.RegistryFull, registry.approve(.{ .version = upgrade.version, .set_id = 3 }));
    var host: TestHost = .{};
    var receiver = try Receiver.init(test_route, &host);
    var sender = try Sender.init(test_route, initial);
    const first = try sender.offer(upgrade.version, 2);
    try t.expectError(error.Busy, sender.offer(upgrade.version, 2));
    try t.expect(try receiver.receive(&host, &registry, &first) == .prepared);
    try t.expect(try receiver.receive(&host, &registry, &try sender.retry()) == .pending);
    try t.expectEqual(1, host.prepares);
    host.busy = true;
    try t.expectError(error.Busy, receiver.frame(&host));
    try t.expect(try receiver.reconnect(&host) == null);
    host.busy = false;
    const lost = try receiver.frame(&host);
    try t.expect(lost.status == .activated);
    const replay = (try receiver.receive(&host, &registry, &try sender.retry())).reply;
    try t.expect(replay.status == .replay);
    try t.expectEqualDeep(lost.packet, replay.packet);
    try t.expectEqual(1, host.activations);
    try t.expectEqual(Sender.Outcome.activated, try sender.accept(&(try receiver.reconnect(&host)).?));
    try t.expectEqual(Sender.Outcome.duplicate, try sender.accept(&lost.packet));
    try t.expectError(error.NoCandidate, receiver.frame(&host));
    try t.expectEqualDeep(host.live, sender.live);
}

test "unapproved, stale and failed offers settle without publishing" {
    var registry: Registry(TestSet, 1) = .{};
    var host: TestHost = .{};
    var receiver = try Receiver.init(test_route, &host);
    var sender = try Sender.init(test_route, initial);
    const first = try sender.offer(upgrade.version, 2);
    const gap = try test_route.encodeOffer(2, sender.pending.?);
    try t.expectError(error.SequenceGap, receiver.receive(&host, &registry, &gap));
    const rejected = (try receiver.receive(&host, &registry, &first)).reply;
    try t.expect(rejected.status == .rejected);
    var conflict = sender.pending.?;
    conflict.set_id += 1;
    try t.expectError(error.SequenceConflict, receiver.receive(&host, &registry, &try test_route.encodeOffer(1, conflict)));
    try t.expectEqual(Sender.Outcome.rejected, try sender.accept(&rejected.packet));
    try registry.approve(upgrade);
    var wrong = upgrade.version;
    wrong.schema += 1;
    const mismatch = try sender.offer(wrong, 2);
    const denied = (try receiver.receive(&host, &registry, &mismatch)).reply;
    try t.expectEqual(Sender.Outcome.rejected, try sender.accept(&denied.packet));
    try t.expectEqual(0, host.prepares);
    try t.expectError(error.StaleSequence, receiver.receive(&host, &registry, &first));
    const retry = try sender.offer(upgrade.version, 2);
    try t.expect(try receiver.receive(&host, &registry, &retry) == .prepared);
    try t.expectEqual(Sender.Outcome.duplicate, try sender.accept(&(try receiver.reconnect(&host)).?));
    try t.expectEqualDeep(retry, try sender.retry());
    host.fail = true;
    const refused = try receiver.frame(&host);
    try t.expectEqual(Sender.Outcome.rejected, try sender.accept(&refused.packet));
    try t.expectEqualDeep(initial, sender.live);
    try t.expect(host.staged == null);
    var stale = (try test_route.decodeOffer(&first)).offer;
    stale.expected_generation = 2;
    const old = (try receiver.receive(&host, &registry, &try test_route.encodeOffer(4, stale))).reply;
    try t.expect(old.status == .rejected);
    try t.expectEqual(1, host.prepares);
    host.live.generation += 1;
    try t.expectError(error.SessionChanged, receiver.reconnect(&host));
}

test "sender accepts only its exact target or unchanged descriptor and never wraps" {
    var sender = try Sender.init(test_route, initial);
    const first = try sender.offer(upgrade.version, 2);
    var bad = try target(sender.pending.?);
    bad.set_id = 3;
    try t.expectError(error.UnexpectedAck, sender.accept(&try test_route.encodeAck(1, bad)));
    try t.expectError(error.UnexpectedAck, sender.accept(&try test_route.encodeAck(2, initial)));
    try t.expectEqualDeep(first, try sender.retry());
    _ = try sender.accept(&try test_route.encodeAck(1, initial));
    sender.seq = std.math.maxInt(u64);
    try t.expectError(error.Exhausted, sender.offer(upgrade.version, 2));
    sender.seq = 0;
    sender.live.generation = std.math.maxInt(u32);
    try t.expectError(error.Exhausted, sender.offer(upgrade.version, 2));
}

test "stream parsing preserves packet boundaries and rejects invalid lengths before the body" {
    var sender = try Sender.init(test_route, initial);
    const offer = try sender.offer(upgrade.version, upgrade.set_id);
    const ack = try test_route.encodeAck(1, initial);
    var stream = std.Io.Reader.fixed(&(offer ++ ack));
    try t.expectEqualDeep(offer, try readPacket(&stream));
    try t.expectEqualDeep(ack, try readPacket(&stream));
    try t.expectError(error.EndOfStream, readPacket(&stream));
    var short = std.Io.Reader.fixed(offer[0..95]);
    try t.expectError(error.EndOfStream, readPacket(&short));
    var header = offer[0..64].*;
    header[12] = 33;
    var bad = std.Io.Reader.fixed(&header);
    try t.expectError(error.InvalidSize, readPacket(&bad));
}

/// One outstanding offer per route. Pin this value, its session and the
/// approved registry storage until deinit. Only the worker touches the ticket
/// between spawn and join. All public methods run on the session owner.
pub fn WorkerReceiver(comptime Native: type) type {
    return struct {
        const Self = @This();
        channel: Receiver,
        session: *Native.Session,
        thread: ?std.Thread = null,
        ready: std.atomic.Value(bool) = .init(false),
        job: Native.Session.Preparation = undefined,
        offer: [replacement.CONTROL_BYTES]u8 = undefined,
        approved: Native.Set = undefined,

        pub fn init(route: Route, session: *Native.Session) !Self {
            return .{ .channel = try Receiver.init(route, session), .session = session };
        }

        pub fn deinit(self: *Self) void {
            if (self.thread) |thread| {
                thread.join();
                self.job.deinit();
            }
            if (self.channel.pending != null) self.session.cancel();
            self.* = undefined;
        }

        fn acknowledgement(self: *const Self) ![replacement.CONTROL_BYTES]u8 {
            return self.session.acknowledgement();
        }

        fn run(self: *Self) void {
            defer self.ready.store(true, .release);
            // A failed job has no candidate. The owner reports the live ACK.
            self.job.run(&self.offer, self.approved) catch return;
        }

        fn prepare(self: *Self, bytes: []const u8, approved: Native.Set) !void {
            if (!Native.Session.supports_worker) return self.session.prepare(bytes, approved);
            self.job = try self.session.beginPreparation();
            errdefer {
                self.job.deinit();
                self.session.cancel();
            }
            self.offer = bytes[0..replacement.CONTROL_BYTES].*;
            self.approved = approved;
            self.ready.store(false, .monotonic);
            self.thread = try std.Thread.spawn(.{}, run, .{self});
        }

        /// Returns pending while compilation or activation is outstanding.
        pub fn receive(self: *Self, registry: anytype, bytes: []const u8) !Receipt {
            const result = try self.channel.receive(self, registry, bytes);
            return if (result == .prepared) .pending else result;
        }

        pub fn reconnect(self: *const Self) !?Packet {
            return self.channel.reconnect(self.session);
        }

        /// Poll once between frames. A null result leaves the live UI usable.
        pub fn frame(self: *Self) !?Reply {
            const request = self.channel.pending orelse return null;
            if (self.thread) |thread| {
                if (!self.ready.load(.acquire)) return null;
                thread.join();
                self.thread = null;
                defer self.job.deinit();
                self.session.acceptPrepared(&self.job) catch {
                    return try self.channel.settle(request, try descriptor(self.session), false);
                };
            }
            return self.channel.frame(self.session) catch |err| switch (err) {
                error.Busy => null,
                else => return err,
            };
        }
    };
}
