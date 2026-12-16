// Compatible behavior changes, a refusing migration and a new core ABI.
const std = @import("std");
const variant = @import("settings").variant;
var state: u32 = 0;
var saves: u32 = 0;

export fn add(n: u32) u32 {
    state +%= n;
    return state;
}
export fn saved() u32 {
    return saves;
}

comptime {
    @import("replacement").exportBehavior(.{
        .core = if (variant == 3) 2 else 1,
        .schema = if (variant == 0) 1 else 2,
        .revision = if (variant == 3) 3 else if (variant == 0) 1 else 2,
    }, 4, @This());
}

pub fn save(out: []u8) !usize {
    saves +%= 1;
    std.mem.writeInt(u32, out[0..4], state, .little);
    return 4;
}

pub fn restore(schema: u32, bytes: []const u8) !void {
    if (variant == 2 or schema != 1 or bytes.len != 4) return error.Unsupported;
    state = std.mem.readInt(u32, bytes[0..4], .little) +% 10;
}

pub fn cold(core: u32, schema: u32, bytes: []const u8) !void {
    if (variant != 3 or core != 1 or schema != 2 or bytes.len != 4) return error.Unsupported;
    state = std.mem.readInt(u32, bytes[0..4], .little) +% 100;
}

pub fn validate() bool {
    return state != 666;
}
