const std = @import("std");
const assert = std.debug.assert;
const protocol = @import("protocol.zig");
const etch_mod = @import("etch.zig");

pub const MAX_RECORDED_COMMANDS: u32 = 2048;
pub const MAX_HUB_CLIENTS: u32 = 16;
pub const CLIENT_TX_CAPACITY: u32 = 256;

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

    /// Decodes and verifies the header and FNV-1a checksum of every 128-byte command frame in `bytes`.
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

/// Zero-allocation streaming 128-byte frame accumulator for arbitrary byte transports
/// (TCP, TLS, WebSockets, QUIC, Unix domain sockets, or named pipes).
pub fn FrameStreamAccumulator(comptime FrameT: type) type {
    comptime {
        assert(@sizeOf(FrameT) == 128);
    }
    return struct {
        const Self = @This();

        buf: [128]u8 = @splat(0),
        len: u8 = 0,

        pub fn reset(self: *Self) void {
            self.len = 0;
        }

        /// Feeds arbitrary-length incoming bytes and invokes `onFrame(ctx, &frame)`
        /// for each complete, checksum-verified 128-byte frame. Returns frames decoded.
        pub fn feed(
            self: *Self,
            bytes: []const u8,
            ctx: anytype,
            comptime onFrame: fn (@TypeOf(ctx), *const FrameT) anyerror!void,
        ) !u32 {
            var offset: usize = 0;
            var decoded: u32 = 0;
            while (offset < bytes.len) {
                const need: usize = 128 - @as(usize, self.len);
                const take: usize = @min(need, bytes.len - offset);
                @memcpy(self.buf[self.len .. self.len + take], bytes[offset .. offset + take]);
                self.len += @intCast(take);
                offset += take;

                if (self.len == 128) {
                    const frame = try FrameT.fromBytes(&self.buf);
                    self.len = 0;
                    try onFrame(ctx, &frame);
                    decoded += 1;
                }
            }
            return decoded;
        }
    };
}

/// Transport-agnostic single-client Etch v1 session adapter.
/// Feeds chunked remote or IPC command bytes into an `EtchCompositor` and drains
/// serialized 128-byte `Response` frames back onto the wire.
pub const EtchSession = struct {
    compositor: *etch_mod.EtchCompositor,
    rx: FrameStreamAccumulator(protocol.Command) = .{},
    frames_in: u64 = 0,
    frames_out: u64 = 0,

    pub fn init(compositor: *etch_mod.EtchCompositor) EtchSession {
        return .{ .compositor = compositor };
    }

    /// Feeds an arbitrary byte chunk from any stream transport.
    /// Returns the number of complete Etch commands dispatched.
    pub fn feedBytes(self: *EtchSession, chunk: []const u8) !u32 {
        return self.rx.feed(chunk, self, onCommandFrame);
    }

    fn onCommandFrame(self: *EtchSession, cmd: *const protocol.Command) anyerror!void {
        _ = try self.compositor.dispatch(cmd);
        self.frames_in += 1;
    }

    /// Drains as many queued 128-byte `Response` frames as fit into `out_buf`.
    /// Returns the slice of `out_buf` written (always a multiple of 128 bytes).
    pub fn drainResponseBytes(self: *EtchSession, out_buf: []u8) []const u8 {
        var pos: usize = 0;
        while (pos + 128 <= out_buf.len) {
            const resp = self.compositor.popResponse() orelse break;
            const bytes = resp.toBytes();
            @memcpy(out_buf[pos .. pos + 128], &bytes);
            pos += 128;
            self.frames_out += 1;
        }
        return out_buf[0..pos];
    }
};

pub const HubClientSlot = struct {
    alive: bool = false,
    client_id: u32 = 0,
    rx: FrameStreamAccumulator(protocol.Command) = .{},
    tx: protocol.ResponseRing(CLIENT_TX_CAPACITY) = .{},
    frames_in: u64 = 0,
    frames_out: u64 = 0,
};

/// Zero-allocation sans-IO multi-client router for Etch v1.
/// Designed to plug directly into any external poll/TLS/WebSocket/QUIC pump:
/// each client has an isolated rx/tx buffer, owns the surfaces it creates (torn down
/// cleanly on disconnect for crash isolation), and receives cross-client `action_event`
/// and `input_forwarded` frames targeted at its surfaces.
pub const EtchHub = struct {
    compositor: *etch_mod.EtchCompositor,
    clients: [MAX_HUB_CLIENTS]HubClientSlot = @splat(.{}),
    client_count: u32 = 0,
    next_client_id: u32 = 1,
    /// Maps compositor.surfaces[slot] -> owning client_id (0 = unowned).
    surface_owner: [etch_mod.MAX_SURFACES]u32 = @splat(0),

    pub fn init(compositor: *etch_mod.EtchCompositor) EtchHub {
        return .{ .compositor = compositor };
    }

    pub fn connect(self: *EtchHub) error{HubFull}!u32 {
        assert(self.client_count <= MAX_HUB_CLIENTS);
        for (&self.clients) |*slot| {
            if (!slot.alive) {
                const cid = self.next_client_id;
                self.next_client_id += 1;
                slot.* = .{
                    .alive = true,
                    .client_id = cid,
                };
                self.client_count += 1;
                return cid;
            }
        }
        return error.HubFull;
    }

    /// Disconnects `client_id` and tears down all surfaces owned by that client.
    pub fn disconnect(self: *EtchHub, client_id: u32) void {
        const cidx = self.findClientSlot(client_id) orelse return;

        // Tear down every live surface owned by this client for crash isolation.
        var i: u32 = 0;
        while (i < etch_mod.MAX_SURFACES) : (i += 1) {
            if (self.surface_owner[i] == client_id) {
                if (self.compositor.surfaces[i].alive) {
                    const sid = self.compositor.surfaces[i].surface_id;
                    var destroy_cmd: protocol.Command = .{
                        .header = .{
                            .opcode = @backingInt(protocol.Opcode.destroy_surface),
                            .seq = 0,
                        },
                        .payload = .{ .destroy_surface = .{ .surface_id = sid } },
                    };
                    destroy_cmd.finalize();
                    _ = self.compositor.dispatch(&destroy_cmd) catch {};
                    self.compositor.outbox.clear();
                }
                self.surface_owner[i] = 0;
            }
        }

        self.clients[cidx] = .{};
        assert(self.client_count > 0);
        self.client_count -= 1;
    }

    /// Feeds arbitrary transport bytes for `client_id` and routes all emitted responses.
    pub fn feedClientBytes(self: *EtchHub, client_id: u32, chunk: []const u8) !u32 {
        const cidx = self.findClientSlot(client_id) orelse return error.ClientNotFound;
        const FeedCtx = struct {
            hub: *EtchHub,
            client_id: u32,
            cidx: u32,
            fn onCmd(ctx: @This(), cmd: *const protocol.Command) anyerror!void {
                try ctx.hub.dispatchForClient(ctx.client_id, ctx.cidx, cmd);
            }
        };
        const ctx: FeedCtx = .{ .hub = self, .client_id = client_id, .cidx = cidx };
        return self.clients[cidx].rx.feed(chunk, ctx, FeedCtx.onCmd);
    }

    /// Drains queued 128-byte response frames for `client_id` into `out_buf`.
    pub fn drainClientBytes(self: *EtchHub, client_id: u32, out_buf: []u8) []const u8 {
        const peeked = self.peekClientBytes(client_id, out_buf);
        self.discardClientFrames(client_id, @intCast(peeked.len / 128));
        return peeked;
    }

    /// Non-destructively copies up to `out_buf.len / 128` queued 128-byte response frames.
    pub fn peekClientBytes(self: *const EtchHub, client_id: u32, out_buf: []u8) []const u8 {
        const cidx = self.findClientSlot(client_id) orelse return out_buf[0..0];
        var pos: usize = 0;
        var offset: u32 = 0;
        while (pos + 128 <= out_buf.len) : (offset += 1) {
            const resp = self.clients[cidx].tx.peekAt(offset) orelse break;
            const bytes = resp.toBytes();
            @memcpy(out_buf[pos .. pos + 128], &bytes);
            pos += 128;
        }
        return out_buf[0..pos];
    }

    /// Discards `count` previously peeked response frames after successful transport send.
    pub fn discardClientFrames(self: *EtchHub, client_id: u32, count: u32) void {
        if (count == 0) return;
        const cidx = self.findClientSlot(client_id) orelse return;
        const dropped = @min(count, self.clients[cidx].tx.len());
        self.clients[cidx].tx.discard(dropped);
        self.clients[cidx].frames_out += dropped;
    }

    /// Returns the owning client_id for `surface_id`, or 0 if unowned/not found.
    pub fn ownerOfSurface(self: *const EtchHub, surface_id: u32) u32 {
        var i: u32 = 0;
        while (i < etch_mod.MAX_SURFACES) : (i += 1) {
            if (self.compositor.surfaces[i].alive and self.compositor.surfaces[i].surface_id == surface_id) {
                return self.surface_owner[i];
            }
        }
        return 0;
    }

    /// Verifies structural hub invariants: compositor invariants, empty compositor outbox,
    /// client_count parity, and zero orphaned surface ownership references.
    pub fn assertInvariants(self: *const EtchHub) void {
        self.compositor.assertInvariants();
        assert(self.compositor.outbox.len() == 0);

        var alive_clients: u32 = 0;
        for (&self.clients) |*c| {
            if (!c.alive) continue;
            alive_clients += 1;
            assert(c.client_id != 0);
        }
        assert(alive_clients == self.client_count);

        var i: u32 = 0;
        while (i < etch_mod.MAX_SURFACES) : (i += 1) {
            const owner = self.surface_owner[i];
            if (!self.compositor.surfaces[i].alive) {
                assert(owner == 0);
            } else if (owner != 0) {
                assert(self.findClientSlot(owner) != null);
            }
        }
    }

    fn dispatchForClient(self: *EtchHub, client_id: u32, cidx: u32, cmd: *const protocol.Command) !void {
        const opcode = try cmd.verify();
        if (opcode == .replay_seek and self.client_count > 1) {
            if (self.clients[cidx].tx.available() < 1) return error.ClientQueueFull;
            var err_resp: protocol.Response = .{
                .header = .{
                    .kind = @backingInt(protocol.ResponseKind.err),
                    .seq = cmd.header.seq,
                },
                .payload = .{ .err = .{
                    .code = @backingInt(protocol.ErrorCode.out_of_range),
                    .detail_id = self.client_count,
                } },
            };
            err_resp.finalize();
            try self.clients[cidx].tx.push(err_resp);
            self.clients[cidx].frames_in += 1;
            return;
        }
        // Ensure requesting client TX ring has room before mutating compositor state.
        const min_tx_slots: u32 = switch (opcode) {
            .create_surface, .focus_surface, .attach_external_surface, .forward_input, .invoke_node, .set_surface_bounds, .query_tree => 2,
            .tile_surfaces => self.compositor.surface_count + 1,
            else => 1,
        };
        if (self.clients[cidx].tx.available() < min_tx_slots) return error.ClientQueueFull;

        // Reject create_surface if another live client already owns that surface_id.
        if (opcode == .create_surface) {
            const sid = cmd.payload.create_surface.surface_id;
            const owner = self.ownerOfSurface(sid);
            if (owner != 0 and owner != client_id) {
                var err_resp: protocol.Response = .{
                    .header = .{
                        .kind = @backingInt(protocol.ResponseKind.err),
                        .seq = cmd.header.seq,
                    },
                    .payload = .{ .err = .{
                        .code = @backingInt(protocol.ErrorCode.invalid_frame),
                        .detail_id = sid,
                    } },
                };
                err_resp.finalize();
                try self.clients[cidx].tx.push(err_resp);
                self.clients[cidx].frames_in += 1;
                return;
            }
        }

        // Pre-check cross-client target owner's TX ring before mutating compositor state.
        if (opcode == .forward_input) {
            const fi = cmd.payload.forward_input;
            const target_sid = if (fi.surface_id != 0) fi.surface_id else self.compositor.focused_surface;
            const owner = self.ownerOfSurface(target_sid);
            if (owner != 0 and owner != client_id) {
                if (self.findClientSlot(owner)) |oidx| {
                    if (self.clients[oidx].tx.available() < 1) return error.ClientQueueFull;
                }
            }
        } else if (opcode == .invoke_node) {
            const surf_id = self.compositor.findSurfaceForNode(cmd.payload.invoke_node.node_id);
            const owner = self.ownerOfSurface(surf_id);
            if (owner != 0 and owner != client_id) {
                if (self.findClientSlot(owner)) |oidx| {
                    if (self.clients[oidx].tx.available() < 1) return error.ClientQueueFull;
                }
            }
        }

        // Cap query_tree max_results against remaining client TX capacity (reserving 1 slot for ack).
        var effective_cmd = cmd.*;
        if (opcode == .query_tree) {
            const cap = self.clients[cidx].tx.available() - 1;
            if (effective_cmd.payload.query_tree.max_results == 0 or effective_cmd.payload.query_tree.max_results > cap) {
                effective_cmd.payload.query_tree.max_results = cap;
                effective_cmd.finalize();
            }
        }

        _ = try self.compositor.dispatch(&effective_cmd);
        self.clients[cidx].frames_in += 1;

        // Track surface ownership on create_surface / destroy_surface / replay_seek.
        if (opcode == .create_surface) {
            const sid = cmd.payload.create_surface.surface_id;
            var i: u32 = 0;
            while (i < etch_mod.MAX_SURFACES) : (i += 1) {
                if (self.compositor.surfaces[i].alive and self.compositor.surfaces[i].surface_id == sid) {
                    if (self.surface_owner[i] == 0) {
                        self.surface_owner[i] = client_id;
                    }
                    break;
                }
            }
        } else if (opcode == .destroy_surface or opcode == .reset_tree or opcode == .replay_seek) {
            var i: u32 = 0;
            while (i < etch_mod.MAX_SURFACES) : (i += 1) {
                if (!self.compositor.surfaces[i].alive) {
                    self.surface_owner[i] = 0;
                } else if (opcode == .replay_seek) {
                    self.surface_owner[i] = client_id;
                }
            }
        }

        // Route emitted responses: cross-client events go to the owning app client,
        // while ack/err/query/surface_info go to the requesting client.
        while (self.compositor.popResponse()) |resp| {
            const kind = resp.verify() catch continue;
            var target_cidx = cidx;

            if (kind == .action_event) {
                const owner = self.ownerOfSurface(resp.payload.action_event.surface_id);
                if (owner != 0) {
                    if (self.findClientSlot(owner)) |oidx| target_cidx = oidx;
                }
            } else if (kind == .input_forwarded) {
                const owner = self.ownerOfSurface(resp.payload.input_forwarded.surface_id);
                if (owner != 0) {
                    if (self.findClientSlot(owner)) |oidx| target_cidx = oidx;
                }
            }

            self.clients[target_cidx].tx.push(resp) catch {};
        }
    }

    pub fn findClientSlot(self: *const EtchHub, client_id: u32) ?u32 {
        if (client_id == 0) return null;
        var i: u32 = 0;
        while (i < MAX_HUB_CLIENTS) : (i += 1) {
            if (self.clients[i].alive and self.clients[i].client_id == client_id) return i;
        }
        return null;
    }
};

test "command log encodes and decodes binary wire streams with integrity checks" {
    const gpa = std.testing.allocator;
    const log = try gpa.create(CommandLog);
    defer gpa.destroy(log);
    log.reset();

    var c1: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.set_viewport), .seq = 1 },
        .payload = .{ .viewport = .{ .width = 800, .height = 600, .scale_factor = 1.0 } },
    };
    c1.finalize();
    try log.record(c1);

    var c2: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.commit_frame), .seq = 2 },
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

test "etch session streams fragmented remote byte chunks and drains verified responses" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(etch_mod.EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(1280, 720);

    var session = EtchSession.init(comp);

    var title: [31]u8 = @splat(0);
    @memcpy(title[0..6], "remote");
    var c1: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = 1 },
        .payload = .{ .create_surface = .{
            .surface_id = 7,
            .root_node_id = 70,
            .bounds = .{ 10, 10, 640, 480 },
            .title_len = 6,
            .title = title,
        } },
    };
    c1.finalize();

    var c2: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.query_tree), .seq = 2 },
        .payload = .{ .query_tree = .{ .surface_id = 7 } },
    };
    c2.finalize();

    var wire: [256]u8 = undefined;
    const b1 = c1.toBytes();
    const b2 = c2.toBytes();
    @memcpy(wire[0..128], &b1);
    @memcpy(wire[128..256], &b2);

    var offset: usize = 0;
    var total_cmds: u32 = 0;
    while (offset < wire.len) {
        const end = @min(offset + 17, wire.len);
        total_cmds += try session.feedBytes(wire[offset..end]);
        offset = end;
    }
    try std.testing.expectEqual(@as(u32, 2), total_cmds);
    try std.testing.expectEqual(@as(u64, 2), session.frames_in);

    var out_wire: [1024]u8 = undefined;
    const resp_bytes = session.drainResponseBytes(&out_wire);
    try std.testing.expectEqual(@as(usize, 512), resp_bytes.len);

    const Collector = struct {
        count: u32 = 0,
        last_hash: u64 = 0,
        fn onResp(self: *@This(), r: *const protocol.Response) anyerror!void {
            self.count += 1;
            if (r.header.kind == @backingInt(protocol.ResponseKind.ack)) {
                self.last_hash = r.payload.ack.state_hash;
            }
        }
    };
    var col: Collector = .{};
    var client_rx: FrameStreamAccumulator(protocol.Response) = .{};
    var roff: usize = 0;
    while (roff < resp_bytes.len) {
        const rend = @min(roff + 29, resp_bytes.len);
        _ = try client_rx.feed(resp_bytes[roff..rend], &col, Collector.onResp);
        roff = rend;
    }
    try std.testing.expectEqual(@as(u32, 4), col.count);
    try std.testing.expectEqual(comp.stateHash64(), col.last_hash);
}

test "etch hub routes cross-client events to surface owners and cleans up on disconnect" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(etch_mod.EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(1280, 720);

    const hub = try gpa.create(EtchHub);
    defer gpa.destroy(hub);
    hub.* = EtchHub.init(comp);

    const app_client = try hub.connect();
    const agent_client = try hub.connect();
    try std.testing.expectEqual(@as(u32, 2), hub.client_count);

    // App client creates surface 10 and attaches external texture handle.
    var title: [31]u8 = @splat(0);
    @memcpy(title[0..3], "app");
    var c_surf: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = 1 },
        .payload = .{ .create_surface = .{
            .surface_id = 10,
            .root_node_id = 100,
            .bounds = .{ 50, 25, 600, 400 },
            .title_len = 3,
            .title = title,
        } },
    };
    c_surf.finalize();
    const b_surf = c_surf.toBytes();
    _ = try hub.feedClientBytes(app_client, &b_surf);
    try std.testing.expectEqual(app_client, hub.ownerOfSurface(10));

    var drain_buf: [1024]u8 = undefined;
    _ = hub.drainClientBytes(app_client, &drain_buf);

    // Agent client forwards a pointer click to surface 10.
    var c_fwd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.forward_input), .seq = 2 },
        .payload = .{ .forward_input = .{
            .surface_id = 10,
            .input_kind = @backingInt(protocol.InputKind.pointer_down),
            .x = 75.0,
            .y = 45.0,
        } },
    };
    c_fwd.finalize();
    const b_fwd = c_fwd.toBytes();
    _ = try hub.feedClientBytes(agent_client, &b_fwd);

    // App client must receive the translated input_forwarded frame (local 25, 20).
    const app_bytes = hub.drainClientBytes(app_client, &drain_buf);
    try std.testing.expectEqual(@as(usize, 128), app_bytes.len);
    const app_ev = try protocol.Response.fromBytes(@ptrCast(app_bytes[0..128]));
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.input_forwarded), app_ev.header.kind);
    try std.testing.expectEqual(@as(f32, 25.0), app_ev.payload.input_forwarded.local_x);
    try std.testing.expectEqual(@as(f32, 20.0), app_ev.payload.input_forwarded.local_y);

    // Agent client receives its ack frame.
    const agent_bytes = hub.drainClientBytes(agent_client, &drain_buf);
    try std.testing.expectEqual(@as(usize, 128), agent_bytes.len);
    const agent_ack = try protocol.Response.fromBytes(@ptrCast(agent_bytes[0..128]));
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.ack), agent_ack.header.kind);

    // App client disconnects -> surface 10 is automatically torn down (crash isolation).
    hub.disconnect(app_client);
    hub.assertInvariants();
    try std.testing.expectEqual(@as(u32, 1), hub.client_count);
    try std.testing.expectEqual(@as(u32, 0), comp.surface_count);
}

test "EtchHub rejects duplicate create_surface from a different client without deleting owner subtree" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(etch_mod.EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(800, 600);

    const hub = try gpa.create(EtchHub);
    defer gpa.destroy(hub);
    hub.* = EtchHub.init(comp);

    const client_a = try hub.connect();
    const client_b = try hub.connect();

    var title: [31]u8 = @splat(0);
    @memcpy(title[0..3], "app");
    var c_surf_a: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = 1 },
        .payload = .{ .create_surface = .{
            .surface_id = 1,
            .root_node_id = 10,
            .bounds = .{ 0, 0, 400, 300 },
            .title_len = 3,
            .title = title,
        } },
    };
    c_surf_a.finalize();
    const bytes_a = c_surf_a.toBytes();
    _ = try hub.feedClientBytes(client_a, &bytes_a);

    var drain_buf: [1024]u8 = undefined;
    _ = hub.drainClientBytes(client_a, &drain_buf);
    try std.testing.expectEqual(client_a, hub.ownerOfSurface(1));
    try std.testing.expect(comp.kernel.arena.findIndexById(10) != null);

    // Client B attempts to hijack surface 1 with root 20 -> must receive ResponseKind.err and leave root 10 intact.
    var c_surf_b: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = 2 },
        .payload = .{ .create_surface = .{
            .surface_id = 1,
            .root_node_id = 20,
            .bounds = .{ 0, 0, 400, 300 },
            .title_len = 3,
            .title = title,
        } },
    };
    c_surf_b.finalize();
    const bytes_b = c_surf_b.toBytes();
    _ = try hub.feedClientBytes(client_b, &bytes_b);

    const b_out = hub.drainClientBytes(client_b, &drain_buf);
    try std.testing.expectEqual(@as(usize, 128), b_out.len);
    const b_resp = try protocol.Response.fromBytes(@ptrCast(b_out[0..128]));
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.err), b_resp.header.kind);
    try std.testing.expectEqual(client_a, hub.ownerOfSurface(1));
    try std.testing.expect(comp.kernel.arena.findIndexById(10) != null);
    try std.testing.expectEqual(@as(?u32, null), comp.kernel.arena.findIndexById(20));
}
