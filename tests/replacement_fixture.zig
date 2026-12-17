// Compatible behavior changes, a refusing migration and a new core ABI.
const std = @import("std");
const variant = @import("settings").variant;
var state: u32 = 0;

export fn state_ptr() u32 {
    return @intCast(@intFromPtr(&state));
}

export fn add(n: u32) u32 {
    state +%= n;
    return state;
}

// A malformed core whose fractional ABI identifier would truncate to 1.
const InvalidCore = struct {
    fn core() callconv(.c) f64 {
        return 1.5;
    }
    fn empty() callconv(.c) u32 {
        return 0;
    }
    fn valid() callconv(.c) u32 {
        return 1;
    }
};

comptime {
    if (variant == 4) {
        @export(&InvalidCore.core, .{ .name = "burin_core" });
        @export(&InvalidCore.empty, .{ .name = "burin_save" });
        @export(&InvalidCore.empty, .{ .name = "burin_buffer" });
        @export(&InvalidCore.empty, .{ .name = "burin_capacity" });
        @export(&InvalidCore.valid, .{ .name = "burin_validate" });
    } else @import("replacement").exportBehavior(.{
        .core = if (variant == 3) 2 else 1,
        .schema = if (variant == 0) 1 else 2,
        .revision = if (variant == 3) 3 else if (variant == 0) 1 else 2,
    }, 4, @This());
}

pub fn save(out: []u8) !usize {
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
