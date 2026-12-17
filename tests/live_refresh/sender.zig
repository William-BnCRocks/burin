//! Optional native peer for the remote benchmark. Serve exactly two test
//! sessions on a forwarded loopback socket. No paths come from the receiver.
const std = @import("std");
const wire = @import("etch_replacement");

pub fn serve(init: std.process.Init, dir: []const u8, port: u16) !void {
    const io = init.io;
    var folder = try std.Io.Dir.cwd().openDir(io, dir, .{});
    defer folder.close(io);
    var modules: [4][]const u8 = undefined;
    for (&modules, 2..) |*module, revision| {
        var buf: [32]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "live-{d}.wasm", .{revision});
        module.* = try folder.readFileAlloc(io, path, init.arena.allocator(), .limited(65536));
        if (module.len == 0) return error.EmptyModule;
    }

    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    for (0..2) |scene| {
        const stream = try listener.accept(io);
        defer stream.close(io);
        var input: [128]u8 = undefined;
        var output: [4096]u8 = undefined;
        var reader = stream.reader(io, &input);
        var writer = stream.writer(io, &output);
        const route: wire.Route = .{ .surface_id = 7, .surface_incarnation = 11, .region = 9, .incarnation = 42 };
        var sender = try wire.Sender.init(route, .{
            .region = 9,
            .incarnation = 42,
            .generation = 1,
            .set_id = 1,
            .version = .{ .core = 1, .schema = 1, .revision = 1 },
        });
        for (modules, 2..) |code, rev| {
            if (try reader.interface.takeByte() != rev - 1) return error.WrongRequest;
            const id: u32 = @intCast(rev);
            var record = try sender.offer(.{ .core = 1, .schema = 1, .revision = id }, id);
            // Benchmark-specific extension. Cover the complete extended
            // payload with the same Etch v2 CRC as the Python peer.
            std.mem.writeInt(u32, record[12..16], @intCast(32 + code.len), .little);
            @memset(record[16..20], 0);
            var crc = std.hash.Crc32.init();
            crc.update(&record);
            crc.update(code);
            std.mem.writeInt(u32, record[16..20], crc.final(), .little);
            try writer.interface.writeAll(&record);
            try writer.interface.writeAll(code);
            try writer.interface.flush();
            const ack = try wire.readPacket(&reader.interface);
            if (try sender.accept(&ack) != .activated) return error.NotActivated;
        }
        std.debug.print("scene {d} verified generation {d}\n", .{ scene, sender.live.generation });
    }
}
