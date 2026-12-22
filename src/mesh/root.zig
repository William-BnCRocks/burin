//! Optional 3D mesh packets for Burin, version 0. This module imports only
//! `std`, and the core `burin` module never imports it.

pub const packet = @import("packet.zig");
pub const draw = @import("draw.zig");
pub const raster = @import("raster.zig");
pub const shader = @import("shader.zig");
pub const host = @import("host.zig");

pub const version = 0;

pub const Vec3 = packet.Vec3;
pub const Vertex = packet.Vertex;
pub const View = packet.View;
pub const Object = packet.Object;
pub const Overlay = packet.Overlay;
pub const Capacity = packet.Capacity;
pub const Objects = packet.Objects;
pub const Packet = packet.Packet;
pub const Frame = draw.Frame;
pub const Batches = draw.Batches;

test {
    _ = packet;
    _ = draw;
    _ = raster;
    _ = shader;
    _ = host;
}
