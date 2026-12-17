//! Shared behavior module for the live refresh workload.
const std = @import("std");
const revision = @import("settings").revision;
var count: u32 = 0;

comptime {
    if (@hasDecl(@import("settings"), "scene")) _ = @import("settings").scene;
    @import("replacement").exportBehavior(.{ .core = 1, .schema = 1, .revision = revision }, 4, @This());
}

export fn select(tick: u32) u32 {
    count +%= 1;
    return (tick / 30 +% (revision - 1)) % 4;
}
export fn calls() u32 {
    return count;
}
pub fn save(out: []u8) !usize {
    std.mem.writeInt(u32, out[0..4], count, .little);
    return 4;
}
pub fn restore(schema: u32, bytes: []const u8) !void {
    if (schema != 1 or bytes.len != 4) return error.InvalidState;
    count = std.mem.readInt(u32, bytes[0..4], .little);
}
pub fn validate() bool {
    return true;
}
