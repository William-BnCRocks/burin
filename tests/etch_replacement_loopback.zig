//! Real TCP sockets, production session and shared Wasm fixtures. The test
//! deliberately drops the first successful reply before reconnecting.
const std = @import("std");
const burin = @import("burin");
const wire = burin.etch_replacement;
const native = if (@hasDecl(@import("root"), "use_interpreter")) burin.replacement_native.interpreted() else burin.replacement_native;
const net = std.Io.net;
const t = std.testing;

const Connection = struct {
    server: net.Stream,
    client: net.Stream,

    fn open(io: std.Io, listener: *net.Server) !Connection {
        const client = try listener.socket.address.connect(io, .{ .mode = .stream });
        errdefer client.close(io);
        return .{ .client = client, .server = try listener.accept(io) };
    }

    fn close(self: Connection, io: std.Io) void {
        self.client.close(io);
        self.server.close(io);
    }

    fn send(self: Connection, io: std.Io, packet: wire.Packet, offer: bool) !wire.Packet {
        const source = if (offer) self.client else self.server;
        const sink = if (offer) self.server else self.client;
        var output: [32]u8 = undefined;
        var writer = source.writer(io, &output);
        try writer.interface.writeAll(packet[0..17]);
        try writer.interface.flush();
        try writer.interface.writeAll(packet[17..]);
        try writer.interface.flush();
        // Exactly one packet is in flight. A tiny reader forces partial reads.
        var input: [13]u8 = undefined;
        var reader = sink.reader(io, &input);
        return wire.readPacket(&reader.interface);
    }
};

const Async = wire.WorkerReceiver(native);

// Only this test waits. Real hosts call frame once between render passes.
fn waitReply(receiver: *Async) !wire.Reply {
    for (0..10_000_000) |_| {
        if (try receiver.frame()) |reply| return reply;
        try std.Thread.yield();
    }
    return error.WorkerTimeout;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len != 7) return error.ExpectedLibraryAndFiveFixtures;
    var vm = try native.Engine.open(args[1]);
    defer vm.close();
    var modules: [5][]const u8 = undefined;
    for (&modules, args[2..]) |*out, path|
        out.* = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024));

    const route: wire.Route = .{ .surface_id = 7, .surface_incarnation = 0x10000000b, .region = 9, .incarnation = 42 };
    const initial: native.Set = .{
        .version = .{ .core = 1, .schema = 1, .revision = 1 },
        .set_id = 1,
        .core_module = modules[0],
        .modules = &.{.{ .name = "panel", .bytes = modules[0] }},
    };
    var session = try native.Session.init(&vm, .{ .region = route.region, .incarnation = route.incarnation, .allow_cold = true }, initial);
    defer session.deinit();
    var receiver = try Async.init(route, &session);
    defer receiver.deinit();
    try t.expect(try receiver.frame() == null);
    var sender = try wire.Sender.init(route, try wire.Ack.decode(&try session.acknowledgement()));
    const hot: wire.Version = .{ .core = 1, .schema = 2, .revision = 2 };
    const cold: wire.Version = .{ .core = 2, .schema = 2, .revision = 3 };
    var registry: wire.Registry(native.Set, 4) = .{};
    try registry.approve(.{ .version = hot, .set_id = 2, .modules = &.{.{ .name = "panel", .bytes = modules[1] }} });
    try registry.approve(.{ .version = hot, .set_id = 3, .modules = &.{.{ .name = "panel", .bytes = modules[2] }} });
    try registry.approve(.{ .version = cold, .set_id = 4, .core_module = modules[3], .modules = &.{.{ .name = "panel", .bytes = modules[3] }} });
    try registry.approve(.{ .version = hot, .set_id = 5, .modules = &.{.{ .name = "panel", .bytes = modules[4] }} });

    // Shutdown while compilation is outstanding must join and discard it.
    // A new receiver on the same session must still accept the first offer.
    {
        var transient = try Async.init(route, &session);
        defer transient.deinit();
        var probe = sender;
        const request = try probe.offer(hot, 2);
        try t.expect(try transient.receive(&registry, &request) == .pending);
        try t.expect(try transient.reconnect() == null);
    }
    try t.expectEqual(1, session.generation());
    try t.expectError(error.NoCandidate, session.activate());

    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    {
        const first = try Connection.open(io, &listener);
        defer first.close(io);
        // Unknown set, malformed ABI and a valid module that refuses migration.
        for ([_]u32{ 99, 5, 3 }) |id| {
            const offer = try first.send(io, try sender.offer(hot, id), true);
            const receipt = try receiver.receive(&registry, &offer);
            const refused = if (receipt == .pending) try waitReply(&receiver) else receipt.reply;
            try t.expect(refused.status == .rejected);
            const result = try first.send(io, refused.packet, false);
            try t.expectEqual(wire.Sender.Outcome.rejected, try sender.accept(&result));
        }
        const offer = try first.send(io, try sender.offer(hot, 2), true);
        try t.expect(try receiver.receive(&registry, &offer) == .pending);
        _ = try session.call(1, "panel", "add", &.{7});
        const effect = try session.beginEffect(1);
        try t.expect(try receiver.receive(&registry, &offer) == .pending);
        try t.expect(try receiver.frame() == null);
        try t.expectEqual(1, session.generation());
        try session.finishEffect(effect);
        try t.expect((try waitReply(&receiver)).status == .activated);
        // Disconnect before sending the reply.
    }
    const second = try Connection.open(io, &listener);
    defer second.close(io);
    const retry = try second.send(io, try sender.retry(), true);
    const replay = (try receiver.receive(&registry, &retry)).reply;
    try t.expect(replay.status == .replay);
    const resumed = try second.send(io, (try receiver.reconnect()).?, false);
    try t.expectEqualDeep(replay.packet, resumed);
    try t.expectEqual(wire.Sender.Outcome.activated, try sender.accept(&resumed));
    try t.expectEqual(17, try session.call(2, "panel", "add", &.{0}));
    const request = try second.send(io, try sender.offer(cold, 4), true);
    try t.expect(try receiver.receive(&registry, &request) == .pending);
    const ack = try second.send(io, (try waitReply(&receiver)).packet, false);
    try t.expectEqual(wire.Sender.Outcome.activated, try sender.accept(&ack));
    try t.expectEqual(117, try session.call(3, "panel", "add", &.{0}));
    try t.expectEqual(100, try session.call(3, "$core", "add", &.{0}));
    try t.expectEqual(5, sender.seq);
    try t.expectEqual(3, sender.live.generation);
    // After the applied cold set, lose a refusal and retry on a new stream.
    // The replay carries the committed descriptor, never the initial one.
    const original = dropped: {
        const third = try Connection.open(io, &listener);
        defer third.close(io);
        const unknown = try third.send(io, try sender.offer(.{ .core = 2, .schema = 2, .revision = 4 }, 99), true);
        const lost = (try receiver.receive(&registry, &unknown)).reply;
        try t.expect(lost.status == .rejected);
        break :dropped lost.packet;
    };
    const fourth = try Connection.open(io, &listener);
    defer fourth.close(io);
    const again = try fourth.send(io, try sender.retry(), true);
    const refusal = (try receiver.receive(&registry, &again)).reply;
    try t.expect(refusal.status == .replay);
    try t.expectEqualDeep(original, refusal.packet);
    try t.expectEqualDeep(refusal.packet, (try receiver.reconnect()).?);
    const settled = try fourth.send(io, refusal.packet, false);
    try t.expectEqual(wire.Sender.Outcome.rejected, try sender.accept(&settled));
    try t.expectEqual(6, sender.seq);
    try t.expectEqual(3, sender.live.generation);
    try t.expectEqual(3, session.generation());
    try t.expectEqual(117, try session.call(3, "panel", "add", &.{0}));
    std.debug.print("Etch TCP replacement passed. Three rejections, hot commit, dropped ack, reconnect, cold commit, replayed refusal.\n", .{});
}
