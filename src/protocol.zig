const std = @import("std");
const assert = std.debug.assert;

pub const WIRE_MAGIC: u32 = 0x45544348; // "ETCH"
pub const WIRE_VERSION: u16 = 1;

/// Declarative behavioral contract verified by `tests/sinebar_contracts.zig`
/// (zero `@import("sinebar")` coupling so offline builds stay zero-fetch).
pub const sinebar_contract = .{
    .pure_freestanding = true,
    .zero_alloc_step = true,
    .deterministic_replay = true,
};

pub const Opcode = enum(u16) {
    noop = 0,
    set_viewport = 1,
    upsert_node = 2,
    remove_node = 3,
    set_spring_target = 4,
    pointer_event = 5,
    commit_frame = 6,
    reset_tree = 7,
    create_surface = 8,
    destroy_surface = 9,
    focus_surface = 10,
    query_tree = 11,
    invoke_node = 12,
    replay_seek = 13,
    attach_external_surface = 14,
    forward_input = 15,
    set_surface_bounds = 16,
    tile_surfaces = 17,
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

pub const ActionKind = enum(u8) {
    click = 0,
    toggle = 1,
    focus = 2,
    set_value = 3,
    scroll = 4,
};

pub const SurfaceKind = enum(u8) {
    native_etch = 0,
    external_texture = 1,
    external_window = 2,

    pub fn name(self: SurfaceKind) []const u8 {
        return switch (self) {
            .native_etch => "native_etch",
            .external_texture => "external_texture",
            .external_window => "external_window",
        };
    }
};

pub const TileMode = enum(u8) {
    horizontal_split = 0,
    vertical_split = 1,
    master_stack = 2,
    grid = 3,
};

pub const InputKind = enum(u8) {
    pointer_move = 0,
    pointer_down = 1,
    pointer_up = 2,
    scroll = 3,
    key_down = 4,
    key_up = 5,
    text = 6,
};

pub const ResponseKind = enum(u16) {
    ack = 0,
    err = 1,
    node_info = 2,
    action_event = 3,
    surface_info = 4,
    input_forwarded = 5,
};

pub const ErrorCode = enum(u32) {
    none = 0,
    invalid_frame = 1,
    surface_not_found = 2,
    surface_table_full = 3,
    node_not_found = 4,
    out_of_range = 5,
    outbox_full = 6,
    kernel_error = 7,
    invalid_enum = 8,
};

/// 16-byte fixed wire header for Etch command frames.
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
    create_surface: extern struct {
        surface_id: u32,
        root_node_id: u32,
        z_layer: i32 = 0,
        flags: u32 = 0,
        bounds: [4]f32 = .{ 0, 0, 320, 200 },
        title_len: u8 = 0,
        title: [31]u8 = @splat(0),
        _pad: [48]u8 = @splat(0),
    },
    destroy_surface: extern struct {
        surface_id: u32,
        _pad: [108]u8 = @splat(0),
    },
    focus_surface: extern struct {
        surface_id: u32,
        _pad: [108]u8 = @splat(0),
    },
    query_tree: extern struct {
        surface_id: u32 = 0,
        cursor_offset: u32 = 0,
        max_results: u32 = 0,
        role_filter: u8 = 0xFF,
        _pad: [99]u8 = @splat(0),
    },
    invoke_node: extern struct {
        node_id: u32,
        action: u8,
        _pad0: [3]u8 = @splat(0),
        value_f32: f32 = 0.0,
        value_i32: i32 = 0,
        text_len: u8 = 0,
        text: [63]u8 = @splat(0),
        _pad1: [32]u8 = @splat(0),
    },
    replay_seek: extern struct {
        target_len: u32,
        _pad: [108]u8 = @splat(0),
    },
    attach_external_surface: extern struct {
        surface_id: u32,
        kind: u8 = @intFromEnum(SurfaceKind.external_texture),
        _pad0: [3]u8 = @splat(0),
        external_handle: u64 = 0,
        external_pid: u32 = 0,
        tex_width: u32 = 0,
        tex_height: u32 = 0,
        flags: u32 = 0,
        _pad1: [80]u8 = @splat(0),
    },
    forward_input: extern struct {
        surface_id: u32 = 0,
        input_kind: u8 = @intFromEnum(InputKind.pointer_move),
        button_or_mods: u8 = 0,
        _pad0: [2]u8 = @splat(0),
        x: f32 = 0.0,
        y: f32 = 0.0,
        delta_x: f32 = 0.0,
        delta_y: f32 = 0.0,
        key_code: u32 = 0,
        text_len: u8 = 0,
        text: [51]u8 = @splat(0),
        _pad1: [32]u8 = @splat(0),
    },
    set_surface_bounds: extern struct {
        surface_id: u32,
        bounds: [4]f32,
        _pad: [92]u8 = @splat(0),
    },
    tile_surfaces: extern struct {
        mode: u8 = @intFromEnum(TileMode.master_stack),
        _pad0: [3]u8 = @splat(0),
        padding: f32 = 12.0,
        gap: f32 = 12.0,
        master_ratio: f32 = 0.58,
        region: [4]f32 = .{ 0, 0, 0, 0 },
        _pad1: [80]u8 = @splat(0),
    },
};

/// Fixed 128-byte binary command frame for the Etch app-to-compositor boundary.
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
        self.header.checksum = computeFrameChecksum(std.mem.asBytes(self));
    }

    pub fn verify(self: *const Command) !Opcode {
        if (self.header.magic != WIRE_MAGIC) return error.InvalidMagic;
        if (self.header.version != WIRE_VERSION) return error.UnsupportedVersion;
        const expected = computeFrameChecksum(std.mem.asBytes(self));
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

/// 16-byte fixed wire header for Etch response frames.
pub const ResponseHeader = extern struct {
    magic: u32 = WIRE_MAGIC,
    version: u16 = WIRE_VERSION,
    kind: u16 = @intFromEnum(ResponseKind.ack),
    seq: u32 = 0,
    checksum: u32 = 0,
};

/// 112-byte fixed response payload (total Response size = 128 bytes).
pub const ResponsePayload = extern union {
    raw: [112]u8,
    ack: extern struct {
        state_hash: u64 = 0,
        frame_index: u64 = 0,
        surface_count: u32 = 0,
        node_count: u32 = 0,
        history_len: u32 = 0,
        focused_surface: u32 = 0,
        focused_node: u32 = 0,
        _pad: [76]u8 = @splat(0),
    },
    err: extern struct {
        code: u32 = 0,
        detail_id: u32 = 0,
        _pad: [104]u8 = @splat(0),
    },
    node_info: extern struct {
        node_id: u32 = 0,
        parent_id: u32 = 0,
        surface_id: u32 = 0,
        role: u8 = 0,
        flags: u8 = 0,
        label_len: u8 = 0,
        _pad0: u8 = 0,
        rect: [4]f32 = .{ 0, 0, 0, 0 },
        label: [32]u8 = @splat(0),
        _pad1: [48]u8 = @splat(0),
    },
    action_event: extern struct {
        node_id: u32 = 0,
        surface_id: u32 = 0,
        action: u8 = 0,
        checked: u8 = 0,
        _pad0: [2]u8 = @splat(0),
        value_f32: f32 = 0.0,
        value_i32: i32 = 0,
        text_len: u8 = 0,
        text: [63]u8 = @splat(0),
        _pad1: [28]u8 = @splat(0),
    },
    surface_info: extern struct {
        surface_id: u32 = 0,
        root_node_id: u32 = 0,
        z_layer: i32 = 0,
        flags: u32 = 0,
        bounds: [4]f32 = .{ 0, 0, 0, 0 },
        title_len: u8 = 0,
        title: [31]u8 = @splat(0),
        external_handle: u64 = 0,
        external_pid: u32 = 0,
        tex_width: u32 = 0,
        tex_height: u32 = 0,
        kind: u8 = 0,
        _pad: [27]u8 = @splat(0),
    },
    input_forwarded: extern struct {
        external_handle: u64 = 0,
        surface_id: u32 = 0,
        key_code: u32 = 0,
        local_x: f32 = 0.0,
        local_y: f32 = 0.0,
        delta_x: f32 = 0.0,
        delta_y: f32 = 0.0,
        input_kind: u8 = 0,
        button_or_mods: u8 = 0,
        text_len: u8 = 0,
        _pad0: u8 = 0,
        text: [52]u8 = @splat(0),
        _pad1: [24]u8 = @splat(0),
    },
};

/// Fixed 128-byte binary response frame for the Etch compositor-to-client boundary.
pub const Response = extern struct {
    header: ResponseHeader = .{},
    payload: ResponsePayload = .{ .raw = @splat(0) },

    pub fn finalize(self: *Response) void {
        self.header.magic = WIRE_MAGIC;
        self.header.version = WIRE_VERSION;
        self.header.checksum = 0;
        self.header.checksum = computeFrameChecksum(std.mem.asBytes(self));
    }

    pub fn verify(self: *const Response) !ResponseKind {
        if (self.header.magic != WIRE_MAGIC) return error.InvalidMagic;
        if (self.header.version != WIRE_VERSION) return error.UnsupportedVersion;
        const expected = computeFrameChecksum(std.mem.asBytes(self));
        if (self.header.checksum != expected) return error.ChecksumMismatch;
        return std.enums.fromInt(ResponseKind, self.header.kind) orelse error.InvalidResponseKind;
    }

    pub fn toBytes(self: *const Response) [128]u8 {
        return std.mem.asBytes(self).*;
    }

    pub fn fromBytes(bytes: *const [128]u8) !Response {
        const resp: Response = std.mem.bytesToValue(Response, bytes);
        _ = try resp.verify();
        return resp;
    }
};

fn computeFrameChecksum(bytes: *const [128]u8) u32 {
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

        pub fn clear(self: *Self) void {
            self.head = 0;
            self.tail = 0;
            self.count = 0;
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

/// Static-capacity bounded FIFO ring buffer for Etch wire responses.
/// Capacity must be a power of two.
pub fn ResponseRing(comptime capacity: u32) type {
    comptime {
        assert(capacity > 0);
        assert((capacity & (capacity - 1)) == 0);
    }
    const mask: u32 = capacity - 1;
    return struct {
        const Self = @This();

        items: [capacity]Response = undefined,
        head: u32 = 0,
        tail: u32 = 0,
        count: u32 = 0,

        pub fn len(self: *const Self) u32 {
            assert(self.count <= capacity);
            return self.count;
        }

        pub fn available(self: *const Self) u32 {
            assert(self.count <= capacity);
            return capacity - self.count;
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.count == 0;
        }

        pub fn isFull(self: *const Self) bool {
            return self.count == capacity;
        }

        pub fn clear(self: *Self) void {
            self.head = 0;
            self.tail = 0;
            self.count = 0;
        }

        pub fn push(self: *Self, resp: Response) error{RingFull}!void {
            assert(self.count <= capacity);
            if (self.count == capacity) return error.RingFull;
            self.items[self.tail] = resp;
            self.tail = (self.tail + 1) & mask;
            self.count += 1;
            assert(self.count <= capacity);
        }

        pub fn pop(self: *Self) ?Response {
            assert(self.count <= capacity);
            if (self.count == 0) return null;
            const resp = self.items[self.head];
            self.head = (self.head + 1) & mask;
            self.count -= 1;
            return resp;
        }

        pub fn popBack(self: *Self) ?Response {
            assert(self.count <= capacity);
            if (self.count == 0) return null;
            self.tail = (self.tail + capacity - 1) & mask;
            self.count -= 1;
            return self.items[self.tail];
        }

        pub fn peekAt(self: *const Self, offset: u32) ?Response {
            assert(self.count <= capacity);
            if (offset >= self.count) return null;
            return self.items[(self.head + offset) & mask];
        }

        pub fn discard(self: *Self, n: u32) void {
            assert(self.count <= capacity);
            const drop = @min(n, self.count);
            self.head = (self.head + drop) & mask;
            self.count -= drop;
        }
    };
}

comptime {
    assert(@sizeOf(CommandHeader) == 16);
    assert(@sizeOf(Payload) == 112);
    assert(@sizeOf(Command) == 128);
    assert(@sizeOf(ResponseHeader) == 16);
    assert(@sizeOf(ResponsePayload) == 112);
    assert(@sizeOf(Response) == 128);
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
    try std.testing.expectEqual(@as(u32, 0x45544348), decoded.header.magic);
    try std.testing.expectEqual(@as(u32, 42), decoded.header.seq);
    try std.testing.expectEqual(@as(u32, 1280), decoded.payload.viewport.width);

    // Corrupt a payload byte and verify checksum catches it.
    bytes[20] ^= 0xFF;
    try std.testing.expectError(error.ChecksumMismatch, Command.fromBytes(&bytes));
}

test "response wire encode decode and checksum verification" {
    var resp: Response = .{
        .header = .{
            .kind = @intFromEnum(ResponseKind.ack),
            .seq = 9,
        },
        .payload = .{
            .ack = .{
                .state_hash = 0xDEADBEEFCAFEBABE,
                .frame_index = 12,
                .surface_count = 2,
                .node_count = 7,
                .history_len = 5,
                .focused_surface = 1,
                .focused_node = 10,
            },
        },
    };
    resp.finalize();

    var bytes = resp.toBytes();
    const decoded = try Response.fromBytes(&bytes);
    try std.testing.expectEqual(@as(u32, 0x45544348), decoded.header.magic);
    try std.testing.expectEqual(@as(u32, 9), decoded.header.seq);
    try std.testing.expectEqual(@as(u64, 0xDEADBEEFCAFEBABE), decoded.payload.ack.state_hash);
    try std.testing.expectEqual(@as(u32, 7), decoded.payload.ack.node_count);

    bytes[32] ^= 0x55;
    try std.testing.expectError(error.ChecksumMismatch, Response.fromBytes(&bytes));
}

test "command and response rings enforce static capacity" {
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

    var rring: ResponseRing(4) = .{};
    i = 0;
    while (i < 4) : (i += 1) {
        var resp: Response = .{ .header = .{ .seq = i + 10 } };
        resp.finalize();
        try rring.push(resp);
    }
    try std.testing.expect(rring.isFull());
    try std.testing.expectError(error.RingFull, rring.push(.{}));
    try std.testing.expectEqual(@as(u32, 10), rring.pop().?.header.seq);
}
