//! Generate or verify exact Etch packets without a Wasm engine.
const std = @import("std");
const wire = @import("etch_replacement");

fn number(comptime T: type, text: []const u8) !T {
    const n = try std.fmt.parseInt(T, text, 10);
    if (n == 0) return error.ZeroField;
    return n;
}

fn sequence(io: std.Io, dir: []const u8, count: u32) !void {
    if (count > 65535) return error.TooManyPackets;
    const route: wire.Route = .{ .surface_id = 7, .surface_incarnation = 11, .region = 9, .incarnation = 42 };
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, dir);
    var folder = try cwd.openDir(io, dir, .{});
    defer folder.close(io);
    for (1..count + 1) |i| {
        const n: u32 = @intCast(i);
        const packet = try route.encodeOffer(n, .{
            .region = route.region,
            .incarnation = route.incarnation,
            .expected_generation = n,
            .version = .{ .core = 1, .schema = 1, .revision = n + 1 },
            .set_id = n + 1,
        });
        var buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "offer-{d}.bin", .{n});
        try folder.writeFile(io, .{ .sub_path = name, .data = &packet });
    }
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const args = try init.minimal.args.toSlice(alloc);
    if (args.len == 4 and std.mem.eql(u8, args[1], "deliver"))
        return @import("live_refresh/sender.zig").serve(init, args[2], try number(u16, args[3]));
    if (args.len == 4 and std.mem.eql(u8, args[1], "sequence"))
        return sequence(init.io, args[2], try number(u32, args[3]));
    if (args.len != 13) {
        std.debug.print("peer deliver DIR PORT\npeer sequence DIR COUNT\npeer offer|ack|check FILE surface surfaceInc seq region incarnation generation core schema revision setId\n", .{});
        return error.InvalidArguments;
    }
    const route: wire.Route = .{
        .surface_id = try number(u32, args[3]),
        .surface_incarnation = try number(u64, args[4]),
        .region = try number(u32, args[6]),
        .incarnation = try number(u32, args[7]),
    };
    const seq = try number(u64, args[5]);
    const gen = try number(u32, args[8]);
    const version: wire.Version = .{ .core = try number(u32, args[9]), .schema = try number(u32, args[10]), .revision = try number(u32, args[11]) };
    const set_id = try number(u32, args[12]);
    const ack: wire.Ack = .{ .region = route.region, .incarnation = route.incarnation, .generation = gen, .version = version, .set_id = set_id };
    const cwd = std.Io.Dir.cwd();
    if (std.mem.eql(u8, args[1], "check")) {
        const bytes = try cwd.readFileAlloc(init.io, args[2], alloc, .limited(wire.PACKET_BYTES + 1));
        const received = try route.decodeAck(bytes);
        if (received.seq != seq or !std.meta.eql(received.ack, ack)) return error.AckMismatch;
        return;
    }
    const packet = if (std.mem.eql(u8, args[1], "offer"))
        try route.encodeOffer(seq, .{ .region = route.region, .incarnation = route.incarnation, .expected_generation = gen, .version = version, .set_id = set_id })
    else if (std.mem.eql(u8, args[1], "ack"))
        try route.encodeAck(seq, ack)
    else
        return error.InvalidCommand;
    try cwd.writeFile(init.io, .{ .sub_path = args[2], .data = &packet });
}
