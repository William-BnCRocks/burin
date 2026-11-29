const std = @import("std");
const assert = std.debug.assert;
const protocol = @import("protocol.zig");

pub const MAX_RECORDED_COMMANDS: u32 = 2048;

/// Bounded static command recorder and binary stream decoder for deterministic
/// session capture, replay, and remote/out-of-process rendering.
pub const CommandLog = struct {
    commands: [MAX_RECORDED_COMMANDS]protocol.Command = @splat(.{}),
    count: u32 = 0,

    pub fn reset(self: *CommandLog) void {
        self.count = 0;
    }

    pub fn record(self: *CommandLog, cmd: protocol.Command) error{LogFull}!void {
        assert(self.count <= MAX_RECORDED_COMMANDS);
        if (self.count >= MAX_RECORDED_COMMANDS) return error.LogFull;
        self.commands[self.count] = cmd;
        self.count += 1;
    }

    pub fn slice(self: *const CommandLog) []const protocol.Command {
        return self.commands[0..self.count];
    }

    /// Serializes all recorded 128-byte commands verbatim into `out_bytes`.
    pub fn encodeStream(self: *const CommandLog, out_bytes: []u8) error{BufferTooSmall}![]const u8 {
        const needed: usize = @as(usize, self.count) * 128;
        if (out_bytes.len < needed) return error.BufferTooSmall;
        var i: u32 = 0;
        while (i < self.count) : (i += 1) {
            const frame = self.commands[i].toBytes();
            @memcpy(out_bytes[@as(usize, i) * 128 ..][0..128], &frame);
        }
        return out_bytes[0..needed];
    }

    /// Decodes and cryptographically verifies every 128-byte command frame in `bytes`.
    pub fn decodeStream(self: *CommandLog, bytes: []const u8) !u32 {
        if (bytes.len % 128 != 0) return error.UnalignedStream;
        const n: usize = bytes.len / 128;
        if (n > MAX_RECORDED_COMMANDS) return error.LogFull;

        self.reset();
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const frame_ptr: *const [128]u8 = @ptrCast(bytes[i * 128 ..][0..128]);
            const cmd = try protocol.Command.fromBytes(frame_ptr);
            try self.record(cmd);
        }
        return self.count;
    }
};

test "command log encodes and decodes binary wire streams with integrity checks" {
    const gpa = std.testing.allocator;
    const log = try gpa.create(CommandLog);
    defer gpa.destroy(log);
    log.reset();

    var c1: protocol.Command = .{
        .header = .{ .opcode = @intFromEnum(protocol.Opcode.set_viewport), .seq = 1 },
        .payload = .{ .viewport = .{ .width = 800, .height = 600, .scale_factor = 1.0 } },
    };
    c1.finalize();
    try log.record(c1);

    var c2: protocol.Command = .{
        .header = .{ .opcode = @intFromEnum(protocol.Opcode.commit_frame), .seq = 2 },
        .payload = .{ .commit = .{ .dt_ns = 8_333_333 } },
    };
    c2.finalize();
    try log.record(c2);

    var wire_buf: [512]u8 = undefined;
    const encoded = try log.encodeStream(&wire_buf);
    try std.testing.expectEqual(@as(usize, 256), encoded.len);

    const log2 = try gpa.create(CommandLog);
    defer gpa.destroy(log2);
    const decoded_count = try log2.decodeStream(encoded);
    try std.testing.expectEqual(@as(u32, 2), decoded_count);
    try std.testing.expectEqual(@as(u32, 800), log2.commands[0].payload.viewport.width);
    try std.testing.expectEqual(@as(u64, 8_333_333), log2.commands[1].payload.commit.dt_ns);
}
