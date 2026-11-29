const std = @import("std");
const assert = std.debug.assert;

pub const WIRE_MAGIC: u32 = 0x4255524E; // "BURN"
pub const WIRE_VERSION: u16 = 1;

pub const Opcode = enum(u16) {
    noop = 0,
    set_viewport = 1,
    upsert_node = 2,
    remove_node = 3,
    set_spring_target = 4,
    pointer_event = 5,
    commit_frame = 6,
    reset_tree = 7,
};

pub const SpringField = enum(u8) {
    pos_x = 0,
    pos_y = 1,
    width = 2,
    height = 3,
    fill_r = 4,
    fill_g = 5,
    fill_b = 6,
    fill_a = 7,
};

pub const PointerKind = enum(u8) {
    move = 0,
    down = 1,
    up = 2,
};

/// 16-byte fixed wire header.
pub const CommandHeader = extern struct {
    magic: u32 = WIRE_MAGIC,
    version: u16 = WIRE_VERSION,
    opcode: u16 = @intFromEnum(Opcode.noop),
    seq: u32 = 0,
    checksum: u32 = 0,
};

/// 112-byte fixed wire payload (total Command size = 128 bytes).
pub const Payload = extern union {
    raw: [112]u8,
    viewport: extern struct {
        width: u32,
        height: u32,
        scale_factor: f32,
        _pad: [100]u8 = @splat(0),
    },
    upsert_node: extern struct {
        node_id: u32,
        parent_id: u32,
        width: f32,
        height: f32,
        pos_x: f32,
        pos_y: f32,
        padding: f32,
        gap: f32,
        radius: f32,
        border_width: f32,
        shadow_blur: f32,
        shadow_offset_y: f32,
        fill_rgba: [4]f32,
        border_rgba: [4]f32,
        shadow_rgba: [4]f32,
        dir: u8,
        align_items: u8,
        position_mode: u8,
        role: u8,
        flags: u32,
        label_len: u8,
        label: [7]u8,
    },
    remove_node: extern struct {
        node_id: u32,
        _pad: [108]u8 = @splat(0),
    },
    spring_target: extern struct {
        node_id: u32,
        field: u8,
        _pad0: [3]u8 = @splat(0),
        target: f32,
        duration_s: f32,
        bounce: f32,
        _pad1: [92]u8 = @splat(0),
    },
    pointer: extern struct {
        kind: u8,
        button: u8,
        _pad0: [2]u8 = @splat(0),
        x: f32,
        y: f32,
        _pad1: [100]u8 = @splat(0),
    },
    commit: extern struct {
        dt_ns: u64,
        _pad: [104]u8 = @splat(0),
    },
};

/// Fixed 128-byte binary command frame for the app-to-engine boundary.
pub const Command = extern struct {
    header: CommandHeader = .{},
    payload: Payload = .{ .raw = @splat(0) },

    pub const FLAG_FILL_W: u32 = 1 << 0;
    pub const FLAG_FILL_H: u32 = 1 << 1;
    pub const FLAG_JUSTIFY_CENTER: u32 = 1 << 2;
    pub const FLAG_CLIP_CHILDREN: u32 = 1 << 3;
    pub const FLAG_FOCUSABLE: u32 = 1 << 4;
    pub const FLAG_CHECKED: u32 = 1 << 5;

    pub fn finalize(self: *Command) void {
        self.header.magic = WIRE_MAGIC;
        self.header.version = WIRE_VERSION;
        self.header.checksum = 0;
        self.header.checksum = computeChecksum(self);
    }

    pub fn verify(self: *const Command) !Opcode {
        if (self.header.magic != WIRE_MAGIC) return error.InvalidMagic;
        if (self.header.version != WIRE_VERSION) return error.UnsupportedVersion;
        const expected = computeChecksum(self);
        if (self.header.checksum != expected) return error.ChecksumMismatch;
        return std.enums.fromInt(Opcode, self.header.opcode) orelse error.InvalidOpcode;
    }

    pub fn toBytes(self: *const Command) [128]u8 {
        return std.mem.asBytes(self).*;
    }

    pub fn fromBytes(bytes: *const [128]u8) !Command {
        const cmd: Command = std.mem.bytesToValue(Command, bytes);
        _ = try cmd.verify();
        return cmd;
    }
};

fn computeChecksum(cmd: *const Command) u32 {
    const bytes = std.mem.asBytes(cmd);
    var hash: u32 = 2166136261;
    // Hash header fields before checksum (bytes 0..12) and full payload (bytes 16..128).
    for (bytes[0..12]) |b| {
        hash ^= b;
        hash *%= 16777619;
    }
    for (bytes[16..128]) |b| {
        hash ^= b;
        hash *%= 16777619;
    }
    return hash;
}

/// Static-capacity bounded FIFO ring buffer for wire commands.
/// Capacity must be a power of two.
pub fn CommandRing(comptime capacity: u32) type {
    comptime {
        assert(capacity > 0);
        assert((capacity & (capacity - 1)) == 0);
    }
    const mask: u32 = capacity - 1;
    return struct {
        const Self = @This();

        items: [capacity]Command = undefined,
        head: u32 = 0,
        tail: u32 = 0,
        count: u32 = 0,

        pub fn len(self: *const Self) u32 {
            assert(self.count <= capacity);
            return self.count;
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.count == 0;
        }

        pub fn isFull(self: *const Self) bool {
            return self.count == capacity;
        }

        pub fn push(self: *Self, cmd: Command) error{RingFull}!void {
            assert(self.count <= capacity);
            if (self.count == capacity) return error.RingFull;
            self.items[self.tail] = cmd;
            self.tail = (self.tail + 1) & mask;
            self.count += 1;
            assert(self.count <= capacity);
        }

        pub fn pop(self: *Self) ?Command {
            assert(self.count <= capacity);
            if (self.count == 0) return null;
            const cmd = self.items[self.head];
            self.head = (self.head + 1) & mask;
            self.count -= 1;
            return cmd;
        }
    };
}

comptime {
    assert(@sizeOf(CommandHeader) == 16);
    assert(@sizeOf(Payload) == 112);
    assert(@sizeOf(Command) == 128);
}

test "command wire encode decode and checksum verification" {
    var cmd: Command = .{
        .header = .{
            .opcode = @intFromEnum(Opcode.set_viewport),
            .seq = 42,
        },
        .payload = .{
            .viewport = .{
                .width = 1280,
                .height = 720,
                .scale_factor = 2.0,
            },
        },
    };
    cmd.finalize();

    var bytes = cmd.toBytes();
    const decoded = try Command.fromBytes(&bytes);
    try std.testing.expectEqual(@as(u32, 42), decoded.header.seq);
    try std.testing.expectEqual(@as(u32, 1280), decoded.payload.viewport.width);

    // Corrupt a payload byte and verify checksum catches it.
    bytes[20] ^= 0xFF;
    try std.testing.expectError(error.ChecksumMismatch, Command.fromBytes(&bytes));
}

test "command ring enforces static capacity" {
    var ring: CommandRing(4) = .{};
    try std.testing.expect(ring.isEmpty());

    var i: u32 = 0;
    while (i < 4) : (i += 1) {
        var cmd: Command = .{ .header = .{ .seq = i } };
        cmd.finalize();
        try ring.push(cmd);
    }
    try std.testing.expect(ring.isFull());
    try std.testing.expectError(error.RingFull, ring.push(.{}));

    i = 0;
    while (i < 4) : (i += 1) {
        const popped = ring.pop() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(i, popped.header.seq);
    }
    try std.testing.expect(ring.isEmpty());
}
