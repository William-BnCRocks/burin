//! The mesh module cannot import Burin, so this test checks that both agree on
//! the 128-byte draw record.

const std = @import("std");
const burin = @import("burin");
const mesh = @import("burin_mesh");

const Instance = burin.instance.Instance;

comptime {
    if (@sizeOf(Instance) != @sizeOf(mesh.Overlay)) @compileError("Burin's draw record no longer fits a v0 mesh packet");
    if (@alignOf(Instance) < @alignOf(mesh.Overlay)) @compileError("Burin's draw records cannot be viewed as overlays");
    if (@hasDecl(burin, "mesh") or @hasDecl(burin, "burin_mesh")) @compileError("core Burin must not expose burin_mesh");
}

test "Burin draw records pass through a packet unchanged" {
    var records: [2]Instance = undefined;
    for (std.mem.asBytes(&records), 0..) |*byte, i| byte.* = @truncate(i *% 37);
    const view = std.mem.zeroes(mesh.View);
    const packet: mesh.Packet = .{ .view = &view, .objects = &.{}, .overlays = @ptrCast(&records) };
    var storage: [packet_bytes]u8 align(4) = undefined;
    const copy: mesh.Packet = try .read(@alignCast(try packet.write(&storage)), 0);
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&records), std.mem.sliceAsBytes(copy.overlays));
}

const packet_bytes = (mesh.Capacity{ .objects = 0, .overlays = 2 }).packetBytes();
