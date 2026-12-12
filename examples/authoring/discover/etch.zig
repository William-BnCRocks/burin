const std = @import("std");
const burin = @import("burin");

test "create a surface and replay the command" {
    const comp = try std.testing.allocator.create(burin.etch.EtchCompositor);
    defer std.testing.allocator.destroy(comp);
    comp.initInPlace(640, 480);
    var cmd: burin.protocol.Command = .{
        .header = .{ .opcode = @backingInt(burin.protocol.Opcode.create_surface), .seq = 1 },
        .payload = .{ .create_surface = .{
            .surface_id = 10,
            .root_node_id = 100,
            .bounds = .{ 16, 16, 320, 200 },
        } },
    };
    cmd.finalize();
    _ = try comp.dispatch(&cmd);
    const hash = comp.stateHash64();
    _ = try comp.seekToCommand(0);
    try std.testing.expect(comp.findSurfaceIndex(10) == null);
    try std.testing.expectEqual(hash, try comp.seekToCommand(1));
}
