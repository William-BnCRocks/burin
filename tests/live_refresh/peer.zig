//! Tools for the live replacement trials. Run from the repository root.
//!
//!   offers              write out/offer-1.bin to offer-4.bin
//!   pins                write out/modules.zig with revision one and digests
//!   serve DIR PORT [--remote]   loopback peer, any number of sessions
//!   check LIB           both workloads and all eight acknowledgements
//!   recovery ci LIB     fault-injected delivery with its own peer
//!   recovery serve PORT         the same peer for another runner
//!   recovery run PORT LIB       the receiver for that peer
//!
//! The browser and scene harnesses still use peer.py, which has the same framing.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const packet_bytes = 96;
const max_module_bytes = 65536;
const Packet = [packet_bytes]u8;

fn writeCrc(record: []u8) void {
    @memset(record[16..20], 0);
    std.mem.writeInt(u32, record[16..20], std.hash.Crc32.hash(record), .little);
}

/// Extends an offer with its Wasm. The length and CRC cover both.
fn remoteRecord(alloc: Allocator, offer: Packet, wasm: []const u8) ![]u8 {
    if (wasm.len == 0 or wasm.len > max_module_bytes) return error.InvalidModule;
    const record = try std.mem.concat(alloc, u8, &.{ &offer, wasm });
    std.mem.writeInt(u32, record[12..16], @intCast(record.len - 64), .little);
    writeCrc(record);
    return record;
}

fn ackFor(offer: Packet, seq: u32) Packet {
    var ack = offer;
    ack[64..68].* = "BUA1".*;
    std.mem.writeInt(u32, ack[76..80], seq + 1, .little);
    writeCrc(&ack);
    return ack;
}

const Fixture = struct {
    offers: [4]Packet,
    /// What the peer sends for each offer: the offer alone, or its remote record.
    records: [4][]const u8,
    /// The first offer around the second module. The CRC is valid, the pin is not.
    wrong_module: []const u8 = "",
    timeout_s: i64,

    fn load(alloc: Allocator, io: Io, dir_path: []const u8, remote: bool) !*const Fixture {
        const dir = try Io.Dir.cwd().openDir(io, dir_path, .{});
        defer dir.close(io);
        const self = try alloc.create(Fixture);
        self.* = .{ .offers = undefined, .records = undefined, .timeout_s = if (remote) 120 else 30 };
        for (&self.offers, &self.records, 1..) |*offer, *record, n| {
            const bytes = try dir.readFileAlloc(io, try std.fmt.allocPrint(alloc, "offer-{d}.bin", .{n}), alloc, .limited(packet_bytes + 1));
            if (bytes.len != packet_bytes) return error.InvalidOffer;
            offer.* = bytes[0..packet_bytes].*;
            record.* = offer;
            if (!remote) continue;
            const wasm = try readModule(alloc, io, dir, n + 1);
            record.* = try remoteRecord(alloc, offer.*, wasm);
            if (n == 2) self.wrong_module = try remoteRecord(alloc, self.offers[0], wasm);
        }
        return self;
    }
};

fn readModule(alloc: Allocator, io: Io, dir: Io.Dir, revision: usize) ![]const u8 {
    return dir.readFileAlloc(io, try std.fmt.allocPrint(alloc, "live-{d}.wasm", .{revision}), alloc, .limited(1024 * 1024));
}

const Session = struct {
    io: Io,
    stream: Io.net.Stream,
    timeout: Io.Timeout,

    fn init(io: Io, stream: Io.net.Stream, timeout_s: i64) !Session {
        // Small replies must not wait for more data. The Windows socket API is
        // not reachable from here, so that host keeps the default.
        if (builtin.os.tag != .windows) try std.posix.setsockopt(stream.socket.handle, std.posix.IPPROTO.TCP, std.posix.TCP.NODELAY, &std.mem.toBytes(@as(c_int, 1)));
        return .{ .io = io, .stream = stream, .timeout = .{ .duration = .{ .raw = .fromSeconds(timeout_s), .clock = .awake } } };
    }

    /// Every read has its own timeout, so a stalled receiver cannot hold the peer.
    fn readExact(self: Session, buffer: []u8) !void {
        var at: usize = 0;
        while (at < buffer.len) {
            var data = [_][]u8{buffer[at..]};
            const result = try self.io.operateTimeout(.{ .net_read = .{
                .socket_handle = self.stream.socket.handle,
                .data = &data,
            } }, self.timeout);
            const len = (try result.net_read).data_len;
            if (len == 0) return error.ShortRecord;
            at += len;
        }
    }

    fn expectRequest(self: Session, seq: u8) !void {
        var request: [1]u8 = undefined;
        try self.readExact(&request);
        if (request[0] != seq) return error.WrongSequence;
    }

    fn send(self: Session, bytes: []const u8) !void {
        var writer = self.stream.writer(self.io, &.{});
        try writer.interface.writeAll(bytes);
        try writer.interface.flush();
    }

    fn reply(self: Session, fixture: *const Fixture, index: usize) !void {
        try self.send(fixture.records[index]);
        var ack: Packet = undefined;
        try self.readExact(&ack);
        const expected = ackFor(fixture.offers[index], @intCast(index + 1));
        if (!std.mem.eql(u8, &ack, &expected)) return error.IncorrectLiveGeneration;
    }

    fn trial(self: Session, fixture: *const Fixture) !void {
        for (0..4) |index| {
            try self.expectRequest(@intCast(index + 1));
            try self.reply(fixture, index);
        }
        try self.verified();
    }

    /// Other tools count these lines in the peer log.
    fn verified(self: Session) !void {
        try Io.File.stdout().writeStreamingAll(self.io, "verified four acks\n");
    }

    /// Three damaged deliveries, then a late but correct one.
    fn faults(self: Session, fixture: *const Fixture, attempt: usize) !bool {
        try self.expectRequest(1);
        const record = fixture.records[0];
        switch (attempt % 4) {
            0 => try self.send(record[0..100]),
            1 => {
                try self.send(record[0 .. record.len - 1]);
                try self.send(&.{record[record.len - 1] ^ 1});
            },
            2 => try self.send(fixture.wrong_module),
            else => {
                try self.io.sleep(.fromMilliseconds(350), .awake);
                try self.reply(fixture, 0);
                for (1..4) |index| {
                    try self.expectRequest(@intCast(index + 1));
                    try self.reply(fixture, index);
                }
                try self.verified();
                return true;
            },
        }
        return false;
    }
};

/// Serves one session at a time, like the receivers it is paired with.
const Server = struct {
    io: Io,
    listener: Io.net.Server,
    fixture: *const Fixture,
    inject_faults: bool,
    attempt: usize = 0,
    completed: usize = 0,
    stopping: std.atomic.Value(bool) = .init(false),

    fn init(io: Io, fixture: *const Fixture, port: u16, inject_faults: bool) !Server {
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
        return .{
            .io = io,
            .listener = try address.listen(io, .{ .reuse_address = port != 0 }),
            .fixture = fixture,
            .inject_faults = inject_faults,
        };
    }

    fn loop(self: *Server) anyerror!void {
        while (true) {
            const stream = try self.listener.accept(self.io);
            defer stream.close(self.io);
            if (self.stopping.load(.acquire)) return;
            self.session(stream) catch |err| std.debug.print("session failed: {t}\n", .{err});
        }
    }

    fn session(self: *Server, stream: Io.net.Stream) !void {
        const timeout_s = if (self.inject_faults) 15 else self.fixture.timeout_s;
        const peer: Session = try .init(self.io, stream, timeout_s);
        if (self.inject_faults) {
            const attempt = self.attempt;
            self.attempt += 1;
            if (!try peer.faults(self.fixture, attempt)) return;
            self.completed += 1;
            // The receiver waits for this byte, which says all four replies were right.
            try peer.send("V");
        } else {
            try peer.trial(self.fixture);
            self.completed += 1;
        }
    }

    /// Lets the current session finish, so its last reply is still checked.
    fn stop(self: *Server, task: *Io.Future(anyerror!void)) !void {
        self.stopping.store(true, .release);
        const wake = self.listener.socket.address.connect(self.io, .{ .mode = .stream }) catch return task.cancel(self.io);
        defer wake.close(self.io);
        try task.await(self.io);
    }
};

fn serve(alloc: Allocator, io: Io, dir: []const u8, port: u16, remote: bool) !void {
    const fixture = try Fixture.load(alloc, io, dir, remote);
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var sessions: Io.Group = .init;
    defer sessions.cancel(io);
    while (true) {
        const stream = try listener.accept(io);
        sessions.concurrent(io, serveOne, .{ io, stream, fixture }) catch |err| {
            stream.close(io);
            return err;
        };
    }
}

fn serveOne(io: Io, stream: Io.net.Stream, fixture: *const Fixture) void {
    defer stream.close(io);
    const session = Session.init(io, stream, fixture.timeout_s) catch |err| return sessionFailed(err);
    session.trial(fixture) catch |err| return sessionFailed(err);
}

fn sessionFailed(err: anyerror) void {
    std.debug.print("session failed: {t}\n", .{err});
}

const Finished = union(enum) {
    exited: std.process.Child.WaitError!std.process.Child.Term,
    late: Io.Cancelable!void,
};

/// Runs a command with inherited output. Kills it after `limit_s` seconds.
fn runCommand(io: Io, argv: []const []const u8, limit_s: ?i64) !void {
    // The native receivers and the kill below are POSIX only.
    if (builtin.os.tag == .windows) return error.OperationUnsupported;
    var child = try std.process.spawn(io, .{ .argv = argv });
    defer child.kill(io);
    const limit = limit_s orelse return checkTerm(argv, try child.wait(io));
    const pid = child.id.?;
    var buffer: [2]Finished = undefined;
    var race: Io.Select(Finished) = .init(io, &buffer);
    defer race.cancelDiscard();
    try race.concurrent(.exited, std.process.Child.wait, .{ &child, io });
    race.concurrent(.late, Io.sleep, .{ io, .fromSeconds(limit_s.?), .awake }) catch |err| {
        try std.posix.kill(pid, .KILL);
        return err;
    };
    switch (try race.await()) {
        .exited => |term| try checkTerm(argv, try term),
        .late => {
            // The waiting task owns the child and still collects its status.
            std.posix.kill(pid, .KILL) catch |err| if (err != error.ProcessNotFound) return err;
            _ = try race.await();
            std.debug.print("{s}: still running after {d} s\n", .{ argv[0], limit });
            return error.CommandTimedOut;
        },
    }
}

fn checkTerm(argv: []const []const u8, term: std.process.Child.Term) !void {
    if (term.success()) return;
    std.debug.print("{s} {f}\n", .{ argv[0], term });
    return error.CommandFailed;
}

const Receiver = struct { alloc: Allocator, io: Io, port: u16, lib: []const u8 };

/// Runs `receiver` against a peer on a free port, then checks the session count.
fn withPeer(alloc: Allocator, io: Io, fixture: *const Fixture, inject_faults: bool, expected: usize, lib: []const u8, receiver: *const fn (Receiver) anyerror!void) !void {
    var server: Server = try .init(io, fixture, 0, inject_faults);
    defer server.listener.deinit(io);
    var task = try io.concurrent(Server.loop, .{&server});
    const result = receiver(.{ .alloc = alloc, .io = io, .port = server.listener.socket.address.getPort(), .lib = lib });
    const stopped = server.stop(&task);
    try result;
    try stopped;
    if (server.completed != expected) {
        std.debug.print("verified {d} sessions, expected {d}\n", .{ server.completed, expected });
        return error.MissingAcknowledgements;
    }
}

fn check(alloc: Allocator, io: Io, lib: []const u8) !void {
    const fixture = try Fixture.load(alloc, io, "out", false);
    try runCommand(io, &.{
        "cc",                "-O2",
        "-Iout",             "tests/live_refresh/smoke.c",
        "out/live_socket.c", "out/x86_64-linux-gnu.a",
        "-lm",               "-ldl",
        "-lpthread",         "-o",
        "out/check-live",
    }, null);
    try withPeer(alloc, io, fixture, false, 2, lib, checkReceiver);
}

fn checkReceiver(r: Receiver) !void {
    try runCommand(r.io, &.{ "out/check-live", r.lib, try std.fmt.allocPrint(r.alloc, "{d}", .{r.port}) }, 90);
}

fn recoveryReceiver(r: Receiver) !void {
    try runCommand(r.io, &.{
        "cc",                   "-O2",                    "-std=c11",
        "-DLIVE_TEST_ACK_GATE", "-Wall",                  "-Wextra",
        "-Werror",              "-Iout",                  "tests/live_refresh/recovery.c",
        "out/live_socket.c",    "out/x86_64-linux-gnu.a", "-lm",
        "-ldl",                 "-pthread",               "-o",
        "out/recovery",
    }, null);
    const port = try std.fmt.allocPrint(r.alloc, "{d}", .{r.port});
    for ([_][]const u8{ "2560", "3840" }) |width| {
        for ([_][]const u8{ "0", "1" }) |scene| {
            for ([_][]const u8{ "120", "144" }) |rate|
                try runCommand(r.io, &.{ "out/recovery", r.lib, port, rate, scene, width }, 45);
        }
    }
}

/// Decodes the golden offers. They are embedded, so the text file is the only copy.
fn writeOffers(alloc: Allocator, io: Io) !void {
    var lines = std.mem.tokenizeAny(u8, @embedFile("offers.hex"), "\r\n");
    var n: usize = 0;
    while (lines.next()) |line| {
        n += 1;
        var packet: Packet = undefined;
        if ((try std.fmt.hexToBytes(&packet, line)).len != packet.len) return error.InvalidOffer;
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(alloc, "out/offer-{d}.bin", .{n}), .data = &packet });
    }
    if (n != 4) return error.InvalidOffer;
}

/// A receiver built from this module holds only digests of the later revisions.
fn writePins(alloc: Allocator, io: Io) !void {
    const dir = try Io.Dir.cwd().openDir(io, "out", .{});
    defer dir.close(io);
    var out: Io.Writer.Allocating = .init(alloc);
    try out.writer.writeAll("pub const bytes = [_][]const u8{@embedFile(\"live-1.wasm\")};\npub const pins = [_][32]u8{\n");
    for (2..6) |revision| {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(try readModule(alloc, io, dir, revision), &digest, .{});
        try out.writer.writeAll(".{");
        for (digest, 0..) |byte, i| try out.writer.print("{s}{d}", .{ if (i == 0) "" else ",", byte });
        try out.writer.writeAll("},\n");
    }
    try out.writer.writeAll("};\n");
    try dir.writeFile(io, .{ .sub_path = "modules.zig", .data = out.written() });
}

fn usage() noreturn {
    std.process.fatal("usage: peer offers | pins | serve DIR PORT [--remote] | check LIB | recovery ci LIB | recovery serve PORT | recovery run PORT LIB", .{});
}

fn parsePort(text: []const u8) !u16 {
    return std.fmt.parseInt(u16, text, 10);
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const io = init.io;
    const args = (try init.minimal.args.toSlice(alloc))[1..];
    if (args.len == 0) usage();
    const command = std.meta.stringToEnum(enum { offers, pins, serve, check, recovery }, args[0]) orelse usage();
    switch (command) {
        .offers => if (args.len == 1) return writeOffers(alloc, io),
        .pins => if (args.len == 1) return writePins(alloc, io),
        .serve => {
            const remote = args.len == 4 and std.mem.eql(u8, args[3], "--remote");
            if (args.len == 3 or remote) return serve(alloc, io, args[1], try parsePort(args[2]), remote);
        },
        .check => if (args.len == 2) return check(alloc, io, args[1]),
        .recovery => if (args.len >= 3) {
            if (args.len == 4 and std.mem.eql(u8, args[1], "run"))
                return recoveryReceiver(.{ .alloc = alloc, .io = io, .port = try parsePort(args[2]), .lib = args[3] });
            if (args.len == 3 and std.mem.eql(u8, args[1], "ci"))
                return withPeer(alloc, io, try Fixture.load(alloc, io, "out", true), true, 8, args[2], recoveryReceiver);
            if (args.len == 3 and std.mem.eql(u8, args[1], "serve")) {
                var server: Server = try .init(io, try Fixture.load(alloc, io, "out", true), try parsePort(args[2]), true);
                defer server.listener.deinit(io);
                return server.loop();
            }
        },
    }
    usage();
}
