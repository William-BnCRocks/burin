const std = @import("std");
const assert = std.debug.assert;
const protocol = @import("protocol.zig");
const etch_mod = @import("etch.zig");
const layout = @import("layout.zig");

pub const EtchFanout = @import("etch_fanout.zig").EtchFanout;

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

pub const InputForwardScope = enum(u8) {
    /// Default: client may only forward input to surfaces it owns (or surfaces explicitly granted to it).
    owned_only = 0,
    /// Opt-in: privileged / shared-routing client may forward input to any live surface.
    all_surfaces = 1,
};

pub const HubClientSlot = struct {
    alive: bool = false,
    client_id: u32 = 0,
    input_forward_scope: InputForwardScope = .owned_only,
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
    /// Per-surface bitmask of client slot indices explicitly granted opt-in input forwarding.
    surface_input_allow_mask: [etch_mod.MAX_SURFACES]u32 = @splat(0),
    /// Maps compositor.history[idx] -> client_id that recorded that command (0 = pre-hub / unowned).
    history_client_id: [etch_mod.MAX_HISTORY]u32 = @splat(0),

    /// Initializes an `EtchHub` over `compositor`. Tears down any pre-existing unowned surfaces
    /// or non-stage nodes on `compositor` so every live surface in the hub is strictly owned
    /// by a connected client (`owner != 0`).
    pub fn init(compositor: *etch_mod.EtchCompositor) EtchHub {
        if (compositor.surface_count > 0 or compositor.kernel.arena.node_count > 0) {
            compositor.initInPlace(compositor.kernel.viewport_w, compositor.kernel.viewport_h);
        } else {
            compositor.outbox.clear();
        }
        return .{ .compositor = compositor };
    }

    pub fn connect(self: *EtchHub) error{HubFull}!u32 {
        assert(self.client_count <= MAX_HUB_CLIENTS);
        for (&self.clients) |*slot| {
            if (!slot.alive) {
                var cid: u32 = self.next_client_id;
                if (cid == 0) cid = 1;
                var guard: u32 = 0;
                const max_checks: u32 = MAX_HUB_CLIENTS + etch_mod.MAX_HISTORY + 1;
                while ((self.findClientSlot(cid) != null or self.historyContainsClientId(cid)) and guard <= max_checks) : (guard += 1) {
                    cid +%= 1;
                    if (cid == 0) cid = 1;
                }
                self.next_client_id = cid +% 1;
                if (self.next_client_id == 0) self.next_client_id = 1;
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
                    const prev_len = self.compositor.history_len;
                    const prev_cursor = self.compositor.history_cursor;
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
                    self.recordHistoryOwnership(prev_len, prev_cursor, client_id);
                }
                if (!self.compositor.surfaces[i].alive) {
                    self.surface_owner[i] = 0;
                    self.surface_input_allow_mask[i] = 0;
                }
            }
            self.surface_input_allow_mask[i] &= ~(@as(u32, 1) << @intCast(cidx));
        }

        self.clients[cidx] = .{};
        assert(self.client_count > 0);
        self.client_count -= 1;
    }

    /// Sets the input-forwarding authorization scope for `client_id`.
    /// By default connected clients are `.owned_only`; `.all_surfaces` is opt-in for privileged routing.
    pub fn setClientInputForwardScope(
        self: *EtchHub,
        client_id: u32,
        scope: InputForwardScope,
    ) error{ClientNotFound}!void {
        const cidx = self.findClientSlot(client_id) orelse return error.ClientNotFound;
        self.clients[cidx].input_forward_scope = scope;
    }

    /// Returns the input-forwarding authorization scope for `client_id`, or `null` if not connected.
    pub fn clientInputForwardScope(self: *const EtchHub, client_id: u32) ?InputForwardScope {
        const cidx = self.findClientSlot(client_id) orelse return null;
        return self.clients[cidx].input_forward_scope;
    }

    /// Grants opt-in input-forwarding permission for `client_id` to target live `surface_id`.
    /// Separate from surface lifecycle ownership (does not permit destroy/resize/focus).
    pub fn grantSurfaceInputForward(
        self: *EtchHub,
        surface_id: u32,
        client_id: u32,
    ) error{ ClientNotFound, SurfaceNotFound }!void {
        const cidx = self.findClientSlot(client_id) orelse return error.ClientNotFound;
        const sidx = self.findSurfaceSlot(surface_id) orelse return error.SurfaceNotFound;
        self.surface_input_allow_mask[sidx] |= (@as(u32, 1) << @intCast(cidx));
    }

    /// Revokes opt-in input-forwarding permission for `client_id` on `surface_id`.
    pub fn revokeSurfaceInputForward(self: *EtchHub, surface_id: u32, client_id: u32) void {
        const cidx = self.findClientSlot(client_id) orelse return;
        const sidx = self.findSurfaceSlot(surface_id) orelse return;
        self.surface_input_allow_mask[sidx] &= ~(@as(u32, 1) << @intCast(cidx));
    }

    /// Returns true if `client_id` is authorized to forward input to `surface_id`.
    pub fn canClientForwardInputToSurface(self: *const EtchHub, client_id: u32, surface_id: u32) bool {
        const cidx = self.findClientSlot(client_id) orelse return false;
        const sidx = self.findSurfaceSlot(surface_id) orelse return false;
        if (self.surface_owner[sidx] == client_id) return true;
        if (self.clients[cidx].input_forward_scope == .all_surfaces) return true;
        return (self.surface_input_allow_mask[sidx] & (@as(u32, 1) << @intCast(cidx))) != 0;
    }

    fn recordHistoryOwnership(self: *EtchHub, prev_len: u32, prev_cursor: u32, client_id: u32) void {
        const curr_len = self.compositor.history_len;
        const curr_cursor = self.compositor.history_cursor;
        if (curr_cursor > prev_cursor) {
            var idx: u32 = prev_cursor;
            while (idx < curr_len and idx < etch_mod.MAX_HISTORY) : (idx += 1) {
                self.history_client_id[idx] = client_id;
            }
        }
        if (curr_len < prev_len) {
            var idx: u32 = curr_len;
            while (idx < etch_mod.MAX_HISTORY) : (idx += 1) {
                self.history_client_id[idx] = 0;
            }
        }
    }

    fn historyContainsClientId(self: *const EtchHub, client_id: u32) bool {
        const limit = @min(self.compositor.history_len, etch_mod.MAX_HISTORY);
        var i: u32 = 0;
        while (i < limit) : (i += 1) {
            if (self.history_client_id[i] == client_id) return true;
        }
        return false;
    }

    fn historyHasForeignCommands(self: *const EtchHub, client_id: u32) bool {
        const limit = @min(self.compositor.history_len, etch_mod.MAX_HISTORY);
        var i: u32 = 0;
        while (i < limit) : (i += 1) {
            if (self.history_client_id[i] != client_id) return true;
        }
        return false;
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

    fn findSurfaceSlot(self: *const EtchHub, surface_id: u32) ?u32 {
        var i: u32 = 0;
        while (i < etch_mod.MAX_SURFACES) : (i += 1) {
            if (self.compositor.surfaces[i].alive and self.compositor.surfaces[i].surface_id == surface_id) {
                return i;
            }
        }
        return null;
    }

    /// Returns the owning client_id for `surface_id`, or 0 if unowned/not found.
    pub fn ownerOfSurface(self: *const EtchHub, surface_id: u32) u32 {
        const slot = self.findSurfaceSlot(surface_id) orelse return 0;
        return self.surface_owner[slot];
    }

    fn surfaceOwnedByOther(self: *const EtchHub, surface_id: u32, client_id: u32) bool {
        const slot = self.findSurfaceSlot(surface_id) orelse return false;
        return self.surface_owner[slot] != client_id;
    }

    fn nodeSurfaceOwnedByOther(self: *const EtchHub, node_id: u32, client_id: u32) ?u32 {
        if (node_id == 0) return null;
        if (self.compositor.kernel.arena.findIndexById(node_id) == null) return null;
        const sid = self.compositor.findSurfaceForNode(node_id);
        if (sid == 0) return node_id;
        if (self.surfaceOwnedByOther(sid, client_id)) return sid;
        return null;
    }

    fn isOwnedSurfaceRoot(self: *const EtchHub, node_id: u32, client_id: u32) bool {
        if (node_id == 0) return false;
        const idx = self.compositor.kernel.arena.findIndexById(node_id) orelse return false;
        const stage_idx = self.compositor.kernel.arena.findIndexById(etch_mod.COMPOSITOR_ROOT_NODE_ID) orelse return false;
        if (self.compositor.kernel.arena.nodes[idx].parent_idx != stage_idx) return false;
        var i: u32 = 0;
        while (i < etch_mod.MAX_SURFACES) : (i += 1) {
            if (self.compositor.surfaces[i].alive and
                self.compositor.surfaces[i].root_node_id == node_id and
                self.surface_owner[i] == client_id)
            {
                return true;
            }
        }
        return false;
    }

    fn hasForeignLiveSurfaces(self: *const EtchHub, client_id: u32) bool {
        var i: u32 = 0;
        while (i < etch_mod.MAX_SURFACES) : (i += 1) {
            if (self.compositor.surfaces[i].alive and self.surface_owner[i] != client_id) {
                return true;
            }
        }
        return false;
    }

    fn ownedSurfaceCount(self: *const EtchHub, client_id: u32) u32 {
        var count: u32 = 0;
        var i: u32 = 0;
        while (i < etch_mod.MAX_SURFACES) : (i += 1) {
            if (self.compositor.surfaces[i].alive and self.surface_owner[i] == client_id) {
                count += 1;
            }
        }
        return count;
    }

    /// Enforces owner-scoped authorization for surface lifecycle, node mutation, and tree query commands.
    /// Returns the offending `detail_id` if `client_id` is not authorized, or `null` if allowed.
    fn unauthorizedSurfaceDetail(
        self: *const EtchHub,
        client_id: u32,
        opcode: protocol.Opcode,
        cmd: *const protocol.Command,
    ) ?u32 {
        switch (opcode) {
            .create_surface => {
                const sid = cmd.payload.create_surface.surface_id;
                if (self.surfaceOwnedByOther(sid, client_id)) return sid;
                const root_id = cmd.payload.create_surface.root_node_id;
                if (self.nodeSurfaceOwnedByOther(root_id, client_id)) |foreign_id| {
                    return foreign_id;
                }
            },
            .destroy_surface => {
                const sid = cmd.payload.destroy_surface.surface_id;
                if (self.surfaceOwnedByOther(sid, client_id)) return sid;
            },
            .focus_surface => {
                const sid = cmd.payload.focus_surface.surface_id;
                if (self.surfaceOwnedByOther(sid, client_id)) return sid;
            },
            .attach_external_surface => {
                const sid = cmd.payload.attach_external_surface.surface_id;
                if (self.surfaceOwnedByOther(sid, client_id)) return sid;
            },
            .set_surface_bounds => {
                const sid = cmd.payload.set_surface_bounds.surface_id;
                if (self.surfaceOwnedByOther(sid, client_id)) return sid;
            },
            .upsert_node => {
                const u = cmd.payload.upsert_node;
                if (u.node_id == layout.ROOT_PARENT_ID or u.node_id == etch_mod.COMPOSITOR_ROOT_NODE_ID) {
                    return u.node_id;
                }
                if (u.parent_id == layout.ROOT_PARENT_ID) {
                    return u.node_id;
                }
                if (u.parent_id == etch_mod.COMPOSITOR_ROOT_NODE_ID) {
                    if (self.nodeSurfaceOwnedByOther(u.node_id, client_id)) |foreign_id| return foreign_id;
                    if (!self.isOwnedSurfaceRoot(u.node_id, client_id)) return u.node_id;
                    return null;
                }
                if (self.nodeSurfaceOwnedByOther(u.node_id, client_id)) |foreign_id| return foreign_id;
                const parent_sid = self.compositor.findSurfaceForNode(u.parent_id);
                if (parent_sid == 0) {
                    if (self.compositor.kernel.arena.findIndexById(u.parent_id) != null) return u.parent_id;
                    return null;
                }
                if (self.surfaceOwnedByOther(parent_sid, client_id)) return parent_sid;
            },
            .remove_node => {
                if (self.nodeSurfaceOwnedByOther(cmd.payload.remove_node.node_id, client_id)) |foreign_id| {
                    return foreign_id;
                }
            },
            .set_spring_target => {
                if (self.nodeSurfaceOwnedByOther(cmd.payload.spring_target.node_id, client_id)) |foreign_id| {
                    return foreign_id;
                }
            },
            .forward_input => {
                const fi = cmd.payload.forward_input;
                const target_sid = if (fi.surface_id != 0) fi.surface_id else self.compositor.focused_surface;
                if (target_sid == 0) return null;
                if (self.findSurfaceSlot(target_sid) == null) return null;
                if (!self.canClientForwardInputToSurface(client_id, target_sid)) {
                    return fi.surface_id;
                }
            },
            .invoke_node => {
                if (self.nodeSurfaceOwnedByOther(cmd.payload.invoke_node.node_id, client_id)) |foreign_id| {
                    return foreign_id;
                }
            },
            .query_tree => {
                const sid = cmd.payload.query_tree.surface_id;
                if (sid != 0) {
                    if (self.surfaceOwnedByOther(sid, client_id)) return sid;
                } else {
                    var i: u32 = 0;
                    while (i < etch_mod.MAX_SURFACES) : (i += 1) {
                        if (self.compositor.surfaces[i].alive and self.surface_owner[i] != client_id) {
                            return self.compositor.surfaces[i].surface_id;
                        }
                    }
                }
            },
            .tile_surfaces, .reset_tree, .set_viewport, .commit_frame, .pointer_event => {
                var i: u32 = 0;
                var owns_any = false;
                while (i < etch_mod.MAX_SURFACES) : (i += 1) {
                    if (self.compositor.surfaces[i].alive) {
                        if (self.surface_owner[i] != client_id) {
                            return self.compositor.surfaces[i].surface_id;
                        }
                        owns_any = true;
                    }
                }
                if (!owns_any and self.client_count > 1) return self.client_count;
            },
            else => {},
        }
        return null;
    }

    /// Verifies structural hub invariants: compositor invariants, empty compositor outbox,
    /// client_count parity, and zero orphaned or unowned live surfaces.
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
        var live_client_mask: u32 = 0;
        for (&self.clients, 0..) |*c, idx| {
            if (c.alive) live_client_mask |= (@as(u32, 1) << @intCast(idx));
        }

        while (i < etch_mod.MAX_SURFACES) : (i += 1) {
            const owner = self.surface_owner[i];
            if (!self.compositor.surfaces[i].alive) {
                assert(owner == 0);
                assert(self.surface_input_allow_mask[i] == 0);
            } else {
                assert(owner != 0);
                assert(self.findClientSlot(owner) != null);
                assert((self.surface_input_allow_mask[i] & ~live_client_mask) == 0);
            }
        }
    }

    fn dispatchForClient(self: *EtchHub, client_id: u32, cidx: u32, cmd: *const protocol.Command) !void {
        const opcode = try cmd.verify();
        if (opcode == .replay_seek and (self.client_count > 1 or self.historyHasForeignCommands(client_id))) {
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
        // Enforce owner-scoped authorization before reserving multi-frame success capacity.
        if (self.unauthorizedSurfaceDetail(client_id, opcode, cmd)) |detail_id| {
            if (self.clients[cidx].tx.available() < 1) return error.ClientQueueFull;
            var err_resp: protocol.Response = .{
                .header = .{
                    .kind = @backingInt(protocol.ResponseKind.err),
                    .seq = cmd.header.seq,
                },
                .payload = .{ .err = .{
                    .code = @backingInt(protocol.ErrorCode.invalid_frame),
                    .detail_id = detail_id,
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

        self.compositor.outbox.clear();
        const prev_history_len = self.compositor.history_len;
        const prev_history_cursor = self.compositor.history_cursor;
        _ = try self.compositor.dispatch(&effective_cmd);
        self.clients[cidx].frames_in += 1;
        if (opcode != .replay_seek) {
            self.recordHistoryOwnership(prev_history_len, prev_history_cursor, client_id);
        }

        // Check whether the first emitted response is an error before mutating ownership tracking.
        var dispatch_failed = false;
        if (self.compositor.outbox.peekAt(0)) |first_resp| {
            if ((first_resp.verify() catch .err) == .err) {
                dispatch_failed = true;
            }
        }

        // Track surface ownership on create_surface / destroy_surface / reset_tree / replay_seek.
        if (!dispatch_failed) {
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
                        self.surface_input_allow_mask[i] = 0;
                    } else if (opcode == .replay_seek) {
                        self.surface_owner[i] = client_id;
                        self.surface_input_allow_mask[i] = 0;
                    }
                }
            }
        }

        // Route emitted responses: cross-client events go to the owning app client,
        // while ack/err/query/surface_info go to the requesting client.
        const redact_global_ack = self.hasForeignLiveSurfaces(client_id) or self.historyHasForeignCommands(client_id);
        while (self.compositor.popResponse()) |raw_resp| {
            var resp = raw_resp;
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
            } else if (kind == .ack and redact_global_ack) {
                const focused_sid = resp.payload.ack.focused_surface;
                const owns_focus_surf = focused_sid != 0 and self.ownerOfSurface(focused_sid) == client_id;
                const focused_nid = resp.payload.ack.focused_node;
                const focus_node_sid = if (focused_nid != 0) self.compositor.findSurfaceForNode(focused_nid) else 0;
                const owns_focus_node = focus_node_sid != 0 and self.ownerOfSurface(focus_node_sid) == client_id;
                resp.payload.ack.state_hash = 0;
                resp.payload.ack.surface_count = self.ownedSurfaceCount(client_id);
                resp.payload.ack.node_count = 0;
                resp.payload.ack.history_len = 0;
                resp.payload.ack.focused_surface = if (owns_focus_surf) focused_sid else 0;
                resp.payload.ack.focused_node = if (owns_focus_node) focused_nid else 0;
                resp.finalize();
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

/// Pass every active channel for this hub so even a recycled numeric ID
/// cannot inherit a subscription. The hub retains no channel references.
pub fn disconnectWithFanouts(hub: *EtchHub, client_id: u32, channels: []const *EtchFanout) void {
    for (channels) |channel| {
        if (channel.hub == hub) channel.unsubscribe(client_id);
    }
    hub.disconnect(client_id);
}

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

    // Opt-in privileged input routing for the agent client before forwarding to surface 10.
    try hub.setClientInputForwardScope(agent_client, .all_surfaces);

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

test "EtchHub enforces owner-scoped authorization across surface lifecycle and node mutations" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(etch_mod.EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(1280, 720);

    const hub = try gpa.create(EtchHub);
    defer gpa.destroy(hub);
    hub.* = EtchHub.init(comp);

    const owner_client = try hub.connect();
    const other_client = try hub.connect();
    var drain_buf: [2048]u8 = undefined;

    // Owner creates surface 1 with root 10 and child node 11.
    var title: [31]u8 = @splat(0);
    @memcpy(title[0..5], "owner");
    var c_create: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = 1 },
        .payload = .{ .create_surface = .{
            .surface_id = 1,
            .root_node_id = 10,
            .bounds = .{ 10, 20, 400, 300 },
            .title_len = 5,
            .title = title,
        } },
    };
    c_create.finalize();
    const b_create = c_create.toBytes();
    _ = try hub.feedClientBytes(owner_client, &b_create);
    _ = hub.drainClientBytes(owner_client, &drain_buf);
    try std.testing.expectEqual(owner_client, hub.ownerOfSurface(1));

    var c_child: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.upsert_node), .seq = 2 },
        .payload = .{ .upsert_node = .{
            .node_id = 11,
            .parent_id = 10,
            .width = 100,
            .height = 40,
            .pos_x = 8,
            .pos_y = 8,
            .padding = 0,
            .gap = 0,
            .radius = 4,
            .border_width = 1,
            .shadow_blur = 0,
            .shadow_offset_y = 0,
            .fill_rgba = .{ 0.2, 0.3, 0.4, 1.0 },
            .border_rgba = .{ 0.5, 0.5, 0.5, 1.0 },
            .shadow_rgba = .{ 0, 0, 0, 0 },
            .dir = 0,
            .align_items = 0,
            .position_mode = 0,
            .role = 5,
            .flags = 0,
            .label_len = 0,
            .label = @splat(0),
        } },
    };
    c_child.finalize();
    const b_child = c_child.toBytes();
    _ = try hub.feedClientBytes(owner_client, &b_child);
    _ = hub.drainClientBytes(owner_client, &drain_buf);
    try std.testing.expect(comp.kernel.arena.findIndexById(11) != null);

    // Owner lifecycle operations (set_surface_bounds, attach_external_surface, focus_surface) succeed.
    var c_owner_bounds: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.set_surface_bounds), .seq = 3 },
        .payload = .{ .set_surface_bounds = .{
            .surface_id = 1,
            .bounds = .{ 20, 30, 500, 360 },
        } },
    };
    c_owner_bounds.finalize();
    const b_owner_bounds = c_owner_bounds.toBytes();
    _ = try hub.feedClientBytes(owner_client, &b_owner_bounds);
    const owner_bounds_out = hub.drainClientBytes(owner_client, &drain_buf);
    try std.testing.expect(owner_bounds_out.len >= 128);
    const owner_bounds_resp = try protocol.Response.fromBytes(@ptrCast(owner_bounds_out[0..128]));
    try std.testing.expect(owner_bounds_resp.header.kind != @backingInt(protocol.ResponseKind.err));

    // Owner updating its own surface root node (parent_id = COMPOSITOR_ROOT_NODE_ID) succeeds.
    var c_root_update: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.upsert_node), .seq = 4 },
        .payload = .{ .upsert_node = .{
            .node_id = 10,
            .parent_id = etch_mod.COMPOSITOR_ROOT_NODE_ID,
            .width = 500,
            .height = 360,
            .pos_x = 20,
            .pos_y = 30,
            .padding = 4,
            .gap = 4,
            .radius = 6,
            .border_width = 1,
            .shadow_blur = 0,
            .shadow_offset_y = 0,
            .fill_rgba = .{ 0.15, 0.2, 0.25, 1.0 },
            .border_rgba = .{ 0.4, 0.4, 0.4, 1.0 },
            .shadow_rgba = .{ 0, 0, 0, 0 },
            .dir = 0,
            .align_items = 0,
            .position_mode = 0,
            .role = 0,
            .flags = 0,
            .label_len = 0,
            .label = @splat(0),
        } },
    };
    c_root_update.finalize();
    const b_root_update = c_root_update.toBytes();
    _ = try hub.feedClientBytes(owner_client, &b_root_update);
    const root_update_out = hub.drainClientBytes(owner_client, &drain_buf);
    try std.testing.expectEqual(@as(usize, 128), root_update_out.len);
    const root_update_resp = try protocol.Response.fromBytes(@ptrCast(root_update_out[0..128]));
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.ack), root_update_resp.header.kind);

    const hash_before_attacks = comp.stateHash64();

    // Non-owner attempts across all surface lifecycle, node mutation, invoke_node, query_tree,
    // and tile_surfaces commands must be rejected with ResponseKind.err and leave compositor state unchanged.
    const attack_cmds = [_]protocol.Command{
        .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.destroy_surface), .seq = 10 },
            .payload = .{ .destroy_surface = .{ .surface_id = 1 } },
        },
        .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.set_surface_bounds), .seq = 11 },
            .payload = .{ .set_surface_bounds = .{ .surface_id = 1, .bounds = .{ 0, 0, 50, 50 } } },
        },
        .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.attach_external_surface), .seq = 12 },
            .payload = .{ .attach_external_surface = .{
                .surface_id = 1,
                .external_handle = 0xDEADBEEF,
                .tex_width = 64,
                .tex_height = 64,
            } },
        },
        .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.focus_surface), .seq = 13 },
            .payload = .{ .focus_surface = .{ .surface_id = 1 } },
        },
        .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.remove_node), .seq = 14 },
            .payload = .{ .remove_node = .{ .node_id = 11 } },
        },
        .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.upsert_node), .seq = 15 },
            .payload = .{ .upsert_node = .{
                .node_id = 12,
                .parent_id = 10,
                .width = 40,
                .height = 40,
                .pos_x = 0,
                .pos_y = 0,
                .padding = 0,
                .gap = 0,
                .radius = 0,
                .border_width = 0,
                .shadow_blur = 0,
                .shadow_offset_y = 0,
                .fill_rgba = .{ 1, 0, 0, 1 },
                .border_rgba = .{ 0, 0, 0, 0 },
                .shadow_rgba = .{ 0, 0, 0, 0 },
                .dir = 0,
                .align_items = 0,
                .position_mode = 0,
                .role = 5,
                .flags = 0,
                .label_len = 0,
                .label = @splat(0),
            } },
        },
        .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.set_spring_target), .seq = 16 },
            .payload = .{ .spring_target = .{
                .node_id = 11,
                .field = @backingInt(protocol.SpringField.pos_x),
                .target = 250.0,
                .duration_s = 0.2,
                .bounce = 0.0,
            } },
        },
        .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.reset_tree), .seq = 17 },
            .payload = .{ .raw = @splat(0) },
        },
        .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = 18 },
            .payload = .{ .create_surface = .{
                .surface_id = 2,
                .root_node_id = 10,
                .bounds = .{ 0, 0, 200, 200 },
            } },
        },
        .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = 19 },
            .payload = .{ .invoke_node = .{
                .node_id = 11,
                .action = @backingInt(protocol.ActionKind.toggle),
            } },
        },
        .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.query_tree), .seq = 21 },
            .payload = .{ .query_tree = .{ .surface_id = 1 } },
        },
        .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.query_tree), .seq = 22 },
            .payload = .{ .query_tree = .{ .surface_id = 0 } },
        },
        .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.tile_surfaces), .seq = 23 },
            .payload = .{ .tile_surfaces = .{
                .mode = @backingInt(protocol.TileMode.grid),
                .region = .{ 0, 0, 40, 40 },
            } },
        },
        .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.set_viewport), .seq = 24 },
            .payload = .{ .viewport = .{ .width = 640, .height = 480, .scale_factor = 1.0 } },
        },
        .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.commit_frame), .seq = 25 },
            .payload = .{ .commit = .{ .dt_ns = 16_000_000 } },
        },
        .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.pointer_event), .seq = 26 },
            .payload = .{ .pointer = .{
                .kind = @backingInt(protocol.PointerKind.down),
                .button = 0,
                .x = 30.0,
                .y = 40.0,
            } },
        },
    };

    for (attack_cmds) |raw_cmd| {
        var cmd = raw_cmd;
        cmd.finalize();
        const bytes = cmd.toBytes();
        _ = try hub.feedClientBytes(other_client, &bytes);
        const out = hub.drainClientBytes(other_client, &drain_buf);
        try std.testing.expectEqual(@as(usize, 128), out.len);
        const resp = try protocol.Response.fromBytes(@ptrCast(out[0..128]));
        try std.testing.expectEqual(@backingInt(protocol.ResponseKind.err), resp.header.kind);
        try std.testing.expectEqual(@as(u32, 1), resp.payload.err.detail_id);
    }

    try std.testing.expectEqual(hash_before_attacks, comp.stateHash64());
    try std.testing.expectEqual(owner_client, hub.ownerOfSurface(1));
    try std.testing.expect(comp.kernel.arena.findIndexById(11) != null);
    try std.testing.expectEqual(@as(?u32, null), comp.kernel.arena.findIndexById(12));

    // Unowned stage node planting under ROOT_PARENT_ID or COMPOSITOR_ROOT_NODE_ID is rejected,
    // and reparenting an existing foreign node (11) under a requester-owned surface root (20) is rejected.
    var c_plant_stage: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.upsert_node), .seq = 24 },
        .payload = .{ .upsert_node = .{
            .node_id = 500,
            .parent_id = etch_mod.COMPOSITOR_ROOT_NODE_ID,
            .width = 40,
            .height = 40,
            .pos_x = 0,
            .pos_y = 0,
            .padding = 0,
            .gap = 0,
            .radius = 0,
            .border_width = 0,
            .shadow_blur = 0,
            .shadow_offset_y = 0,
            .fill_rgba = .{ 0, 0, 0, 1 },
            .border_rgba = .{ 0, 0, 0, 0 },
            .shadow_rgba = .{ 0, 0, 0, 0 },
            .dir = 0,
            .align_items = 0,
            .position_mode = 0,
            .role = 0,
            .flags = 0,
            .label_len = 0,
            .label = @splat(0),
        } },
    };
    c_plant_stage.finalize();
    const b_plant_stage = c_plant_stage.toBytes();
    _ = try hub.feedClientBytes(other_client, &b_plant_stage);
    const plant_out = hub.drainClientBytes(other_client, &drain_buf);
    try std.testing.expectEqual(@as(usize, 128), plant_out.len);
    const plant_resp = try protocol.Response.fromBytes(@ptrCast(plant_out[0..128]));
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.err), plant_resp.header.kind);
    try std.testing.expectEqual(@as(?u32, null), comp.kernel.arena.findIndexById(500));

    var c_other_surf: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = 25 },
        .payload = .{ .create_surface = .{
            .surface_id = 2,
            .root_node_id = 20,
            .bounds = .{ 0, 0, 200, 200 },
        } },
    };
    c_other_surf.finalize();
    const b_other_surf = c_other_surf.toBytes();
    _ = try hub.feedClientBytes(other_client, &b_other_surf);
    _ = hub.drainClientBytes(other_client, &drain_buf);
    try std.testing.expectEqual(other_client, hub.ownerOfSurface(2));

    var c_steal_leaf: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.upsert_node), .seq = 26 },
        .payload = .{ .upsert_node = .{
            .node_id = 11,
            .parent_id = 20,
            .width = 40,
            .height = 40,
            .pos_x = 0,
            .pos_y = 0,
            .padding = 0,
            .gap = 0,
            .radius = 0,
            .border_width = 0,
            .shadow_blur = 0,
            .shadow_offset_y = 0,
            .fill_rgba = .{ 0, 0, 0, 1 },
            .border_rgba = .{ 0, 0, 0, 0 },
            .shadow_rgba = .{ 0, 0, 0, 0 },
            .dir = 0,
            .align_items = 0,
            .position_mode = 0,
            .role = 5,
            .flags = 0,
            .label_len = 0,
            .label = @splat(0),
        } },
    };
    c_steal_leaf.finalize();
    const b_steal_leaf = c_steal_leaf.toBytes();
    _ = try hub.feedClientBytes(other_client, &b_steal_leaf);
    const steal_out = hub.drainClientBytes(other_client, &drain_buf);
    try std.testing.expectEqual(@as(usize, 128), steal_out.len);
    const steal_resp = try protocol.Response.fromBytes(@ptrCast(steal_out[0..128]));
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.err), steal_resp.header.kind);
    try std.testing.expectEqual(@as(u32, 1), steal_resp.payload.err.detail_id);
    try std.testing.expectEqual(@as(u32, 1), comp.findSurfaceForNode(11));

    hub.disconnect(other_client);

    // Owner can still destroy its own surface cleanly.
    var c_owner_destroy: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.destroy_surface), .seq = 30 },
        .payload = .{ .destroy_surface = .{ .surface_id = 1 } },
    };
    c_owner_destroy.finalize();
    const b_owner_destroy = c_owner_destroy.toBytes();
    _ = try hub.feedClientBytes(owner_client, &b_owner_destroy);
    const destroy_out = hub.drainClientBytes(owner_client, &drain_buf);
    try std.testing.expectEqual(@as(usize, 128), destroy_out.len);
    const destroy_resp = try protocol.Response.fromBytes(@ptrCast(destroy_out[0..128]));
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.ack), destroy_resp.header.kind);
    try std.testing.expectEqual(@as(u32, 0), hub.ownerOfSurface(1));
    try std.testing.expectEqual(@as(u32, 0), comp.surface_count);
    hub.assertInvariants();
}

test "EtchHub disconnect cleans up only disconnecting client surfaces, blocks foreign replay_seek resurrection, and skips live IDs on next_client_id wraparound" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(etch_mod.EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(1280, 720);

    const hub = try gpa.create(EtchHub);
    defer gpa.destroy(hub);
    hub.* = EtchHub.init(comp);

    const client_a = try hub.connect();
    const client_b = try hub.connect();
    var drain_buf: [1024]u8 = undefined;

    const specs = [_]struct { cid: u32, sid: u32, root: u32, seq: u32 }{
        .{ .cid = client_a, .sid = 1, .root = 100, .seq = 1 },
        .{ .cid = client_a, .sid = 2, .root = 200, .seq = 2 },
        .{ .cid = client_b, .sid = 3, .root = 300, .seq = 1 },
    };
    for (specs) |s| {
        var cmd: protocol.Command = .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = s.seq },
            .payload = .{ .create_surface = .{
                .surface_id = s.sid,
                .root_node_id = s.root,
                .bounds = .{ 0, 0, 320, 240 },
            } },
        };
        cmd.finalize();
        const bytes = cmd.toBytes();
        _ = try hub.feedClientBytes(s.cid, &bytes);
        _ = hub.drainClientBytes(s.cid, &drain_buf);
    }
    try std.testing.expectEqual(@as(u32, 3), comp.surface_count);

    // Disconnecting client_a tears down surfaces 1 and 2 while leaving client_b's surface 3 intact.
    hub.disconnect(client_a);
    hub.assertInvariants();
    try std.testing.expectEqual(@as(u32, 1), comp.surface_count);
    try std.testing.expectEqual(@as(u32, 0), hub.ownerOfSurface(1));
    try std.testing.expectEqual(@as(u32, 0), hub.ownerOfSurface(2));
    try std.testing.expectEqual(client_b, hub.ownerOfSurface(3));
    try std.testing.expect(comp.kernel.arena.findIndexById(300) != null);

    // Even when client_b is the sole remaining client (client_count == 1), replay_seek cannot
    // resurrect client_a's disconnected surfaces because history contains foreign commands.
    var c_seek: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.replay_seek), .seq = 9 },
        .payload = .{ .replay_seek = .{ .target_len = 2 } },
    };
    c_seek.finalize();
    const b_seek = c_seek.toBytes();
    _ = try hub.feedClientBytes(client_b, &b_seek);
    const out_seek = hub.drainClientBytes(client_b, &drain_buf);
    try std.testing.expectEqual(@as(usize, 128), out_seek.len);
    const resp_seek = try protocol.Response.fromBytes(@ptrCast(out_seek[0..128]));
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.err), resp_seek.header.kind);
    try std.testing.expectEqual(@as(u32, 1), comp.surface_count);
    try std.testing.expectEqual(@as(u32, 0), hub.ownerOfSurface(1));

    // Seed next_client_id at maxInt(u32), connect two clients, and verify wraparound skips both
    // disconnected client_a (ID 1, still referenced in history_client_id) and live client_b (ID 2).
    hub.next_client_id = std.math.maxInt(u32);
    const client_max = try hub.connect();
    try std.testing.expectEqual(std.math.maxInt(u32), client_max);
    const client_skip = try hub.connect();
    try std.testing.expect(client_skip != client_a);
    try std.testing.expect(client_skip != client_b);
    try std.testing.expectEqual(@as(u32, 3), client_skip);
    hub.assertInvariants();
}

test "EtchHub authorizes forward_input by client scope and per-surface opt-in grants" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(etch_mod.EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(1280, 720);

    const hub = try gpa.create(EtchHub);
    defer gpa.destroy(hub);
    hub.* = EtchHub.init(comp);

    const owner_client = try hub.connect();
    const peer_client = try hub.connect();
    try std.testing.expectEqual(InputForwardScope.owned_only, hub.clientInputForwardScope(owner_client).?);
    try std.testing.expectEqual(InputForwardScope.owned_only, hub.clientInputForwardScope(peer_client).?);

    // Owner creates two surfaces: 10 (focused) and 11.
    var c_s10: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = 1 },
        .payload = .{ .create_surface = .{
            .surface_id = 10,
            .root_node_id = 100,
            .bounds = .{ 40, 20, 400, 300 },
        } },
    };
    c_s10.finalize();
    const b_s10 = c_s10.toBytes();
    _ = try hub.feedClientBytes(owner_client, &b_s10);

    var c_s11: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = 2 },
        .payload = .{ .create_surface = .{
            .surface_id = 11,
            .root_node_id = 110,
            .bounds = .{ 500, 20, 400, 300 },
        } },
    };
    c_s11.finalize();
    const b_s11 = c_s11.toBytes();
    _ = try hub.feedClientBytes(owner_client, &b_s11);

    var drain_buf: [1024]u8 = undefined;
    _ = hub.drainClientBytes(owner_client, &drain_buf);

    // 1. Same-owner forward_input works by default (explicit and focused surface_id == 0).
    var own_fwd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.forward_input), .seq = 3 },
        .payload = .{ .forward_input = .{
            .surface_id = 10,
            .input_kind = @backingInt(protocol.InputKind.pointer_down),
            .x = 60.0,
            .y = 50.0,
        } },
    };
    own_fwd.finalize();
    const b_own_fwd = own_fwd.toBytes();
    _ = try hub.feedClientBytes(owner_client, &b_own_fwd);
    const own_resp = hub.drainClientBytes(owner_client, &drain_buf);
    try std.testing.expectEqual(@as(usize, 256), own_resp.len); // input_forwarded + ack

    // 2. Unauthorized cross-client forward_input (explicit surface_id AND surface_id == 0 focused) is rejected.
    var unauth_explicit: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.forward_input), .seq = 4 },
        .payload = .{ .forward_input = .{
            .surface_id = 10,
            .input_kind = @backingInt(protocol.InputKind.pointer_down),
            .x = 60.0,
            .y = 50.0,
        } },
    };
    unauth_explicit.finalize();
    const b_unauth_exp = unauth_explicit.toBytes();
    _ = try hub.feedClientBytes(peer_client, &b_unauth_exp);
    try std.testing.expectEqual(@as(usize, 0), hub.drainClientBytes(owner_client, &drain_buf).len);
    const peer_err1 = hub.drainClientBytes(peer_client, &drain_buf);
    try std.testing.expectEqual(@as(usize, 128), peer_err1.len);
    const r_err1 = try protocol.Response.fromBytes(@ptrCast(peer_err1[0..128]));
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.err), r_err1.header.kind);
    try std.testing.expectEqual(@backingInt(protocol.ErrorCode.invalid_frame), r_err1.payload.err.code);
    try std.testing.expectEqual(@as(u32, 10), r_err1.payload.err.detail_id);

    var unauth_focused: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.forward_input), .seq = 5 },
        .payload = .{ .forward_input = .{
            .surface_id = 0,
            .input_kind = @backingInt(protocol.InputKind.key_down),
            .key_code = 'A',
        } },
    };
    unauth_focused.finalize();
    const b_unauth_foc = unauth_focused.toBytes();
    _ = try hub.feedClientBytes(peer_client, &b_unauth_foc);
    try std.testing.expectEqual(@as(usize, 0), hub.drainClientBytes(owner_client, &drain_buf).len);
    const peer_err2 = hub.drainClientBytes(peer_client, &drain_buf);
    try std.testing.expectEqual(@as(usize, 128), peer_err2.len);
    const r_err2 = try protocol.Response.fromBytes(@ptrCast(peer_err2[0..128]));
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.err), r_err2.header.kind);
    try std.testing.expectEqual(@as(u32, 0), r_err2.payload.err.detail_id);

    // 3. Per-surface opt-in grant allows forwarding ONLY to surface 10, not surface 11,
    //    and does NOT grant lifecycle control (destroy_surface still rejected).
    try hub.grantSurfaceInputForward(10, peer_client);
    _ = try hub.feedClientBytes(peer_client, &b_unauth_exp);
    const granted_owner_ev = hub.drainClientBytes(owner_client, &drain_buf);
    try std.testing.expectEqual(@as(usize, 128), granted_owner_ev.len);
    const ev10 = try protocol.Response.fromBytes(@ptrCast(granted_owner_ev[0..128]));
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.input_forwarded), ev10.header.kind);
    try std.testing.expectEqual(@as(u32, 10), ev10.payload.input_forwarded.surface_id);
    _ = hub.drainClientBytes(peer_client, &drain_buf);

    var unauth_s11: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.forward_input), .seq = 6 },
        .payload = .{ .forward_input = .{
            .surface_id = 11,
            .input_kind = @backingInt(protocol.InputKind.pointer_down),
            .x = 510.0,
            .y = 30.0,
        } },
    };
    unauth_s11.finalize();
    const b_unauth_s11 = unauth_s11.toBytes();
    _ = try hub.feedClientBytes(peer_client, &b_unauth_s11);
    try std.testing.expectEqual(@as(usize, 0), hub.drainClientBytes(owner_client, &drain_buf).len);
    const peer_err3 = hub.drainClientBytes(peer_client, &drain_buf);
    const r_err3 = try protocol.Response.fromBytes(@ptrCast(peer_err3[0..128]));
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.err), r_err3.header.kind);
    try std.testing.expectEqual(@as(u32, 11), r_err3.payload.err.detail_id);

    var destroy_s10: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.destroy_surface), .seq = 7 },
        .payload = .{ .destroy_surface = .{ .surface_id = 10 } },
    };
    destroy_s10.finalize();
    const b_destroy_s10 = destroy_s10.toBytes();
    _ = try hub.feedClientBytes(peer_client, &b_destroy_s10);
    const destroy_err = hub.drainClientBytes(peer_client, &drain_buf);
    const r_derr = try protocol.Response.fromBytes(@ptrCast(destroy_err[0..128]));
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.err), r_derr.header.kind);
    try std.testing.expectEqual(owner_client, hub.ownerOfSurface(10));

    // 4. Disconnecting peer clears its grant bit so a new client reusing the slot does not inherit it.
    hub.disconnect(peer_client);
    hub.assertInvariants();
    const fresh_peer = try hub.connect();
    try std.testing.expect(!hub.canClientForwardInputToSurface(fresh_peer, 10));
    hub.assertInvariants();

    // 5. Unowned live surface (created directly on compositor after hub.init) still denies ungranted clients.
    var direct_surf: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = 50 },
        .payload = .{ .create_surface = .{
            .surface_id = 99,
            .root_node_id = 990,
            .bounds = .{ 0, 0, 200, 200 },
        } },
    };
    direct_surf.finalize();
    _ = try comp.dispatch(&direct_surf);
    comp.outbox.clear();
    try std.testing.expectEqual(@as(u32, 0), hub.ownerOfSurface(99));

    var unauth_unowned: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.forward_input), .seq = 51 },
        .payload = .{ .forward_input = .{
            .surface_id = 99,
            .input_kind = @backingInt(protocol.InputKind.pointer_down),
            .x = 10.0,
            .y = 10.0,
        } },
    };
    unauth_unowned.finalize();
    const b_unauth_unowned = unauth_unowned.toBytes();
    _ = try hub.feedClientBytes(fresh_peer, &b_unauth_unowned);
    const unowned_err = hub.drainClientBytes(fresh_peer, &drain_buf);
    try std.testing.expectEqual(@as(usize, 128), unowned_err.len);
    const r_uerr = try protocol.Response.fromBytes(@ptrCast(unowned_err[0..128]));
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.err), r_uerr.header.kind);
    try std.testing.expectEqual(@as(u32, 99), r_uerr.payload.err.detail_id);
}

test "EtchFanout shares bridge packets without queuing media or delaying reliable hub input" {
    const Bridge = @import("etch_v2_bridge.zig").MobileReviewBridge;
    const gpa = std.testing.allocator;
    const comp = try gpa.create(etch_mod.EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(1280, 720);
    const hub = try gpa.create(EtchHub);
    defer gpa.destroy(hub);
    hub.* = EtchHub.init(comp);
    const owner = try hub.connect();
    const fast = try hub.connect();
    const slow = try hub.connect();

    var create: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = 1 },
        .payload = .{ .create_surface = .{
            .surface_id = 10,
            .root_node_id = 100,
            .bounds = .{ 0, 0, 400, 300 },
        } },
    };
    create.finalize();
    _ = try hub.feedClientBytes(owner, &create.toBytes());
    var responses: [256]u8 = undefined;
    _ = hub.drainClientBytes(owner, &responses);
    try hub.grantSurfaceInputForward(10, fast);

    const source = try gpa.create(Bridge);
    defer gpa.destroy(source);
    try source.initInPlace(10, .{});
    const viewer = try gpa.create(Bridge);
    defer gpa.destroy(viewer);
    try viewer.initInPlace(10, .{ .platform = .web });
    const storage = try gpa.alloc(u8, 100);
    defer gpa.free(storage);
    var channel = try EtchFanout.init(hub, &source.surface, storage);
    try channel.subscribe(fast);
    try channel.subscribe(slow);
    try std.testing.expect(!hub.canClientForwardInputToSurface(slow, 10));
    try std.testing.expectError(error.NotSubscribed, channel.readPeers(owner));

    const frames = 2048;
    var encoded: [100]u8 = undefined;
    var out: [100]u8 = undefined;
    var stalled: [100]u8 = @splat(0xa5);
    for (1..frames + 1) |n| {
        var pixels: [4]u8 = undefined;
        std.mem.writeInt(u32, &pixels, @intCast(n), .little);
        const packet = try source.encodeMediaFramePacket(.{
            .width = 1,
            .height = 1,
            .stride_bytes = 4,
        }, &pixels, n % 8 == 0, &encoded);
        try channel.publish(packet);
        const expected = encoded;
        @memset(packet, 0);
        try std.testing.expectError(error.BufferTooSmall, channel.readLatest(slow, stalled[0..99]));
        const delivery = (try channel.readLatest(fast, &out)).?;
        try std.testing.expectEqualSlices(u8, &expected, delivery.bytes);
        try std.testing.expectEqualDeep(source.currentFrame(), delivery.header.frame);
        try std.testing.expectEqual(n, delivery.header.seq);
        try std.testing.expectEqual(0, delivery.coalesced);
        try std.testing.expectEqual(.media_frame_accepted, (try viewer.ingestPacket(delivery.bytes)).kind);
        try std.testing.expect(try channel.readLatest(fast, &out) == null);

        if (n % 64 == 0) {
            const kind: protocol.InputKind = if (n % 128 == 0) .key_up else .key_down;
            var input: protocol.Command = .{
                .header = .{ .opcode = @backingInt(protocol.Opcode.forward_input), .seq = @intCast(n / 64 + 1) },
                .payload = .{ .forward_input = .{
                    .surface_id = 10,
                    .input_kind = @backingInt(kind),
                    .key_code = 'W',
                } },
            };
            input.finalize();
            _ = try hub.feedClientBytes(fast, &input.toBytes());
            try std.testing.expectEqual(128, hub.drainClientBytes(owner, &responses).len);
            const event = try protocol.Response.fromBytes(responses[0..128]);
            try std.testing.expectEqual(@backingInt(protocol.ResponseKind.input_forwarded), event.header.kind);
            try std.testing.expectEqual(input.header.seq, event.header.seq);
            try std.testing.expectEqual(@backingInt(kind), event.payload.input_forwarded.input_kind);
            try std.testing.expectEqual(128, hub.drainClientBytes(fast, &responses).len);
            const ack = try protocol.Response.fromBytes(responses[0..128]);
            try std.testing.expectEqual(@backingInt(protocol.ResponseKind.ack), ack.header.kind);
            try std.testing.expectEqual(input.header.seq, ack.header.seq);
        }
        for (&hub.clients) |*client| try std.testing.expect(client.tx.isEmpty());
        channel.assertInvariants();
    }
    try std.testing.expectEqual(frames, source.stats.media_frames_published);
    try std.testing.expectEqual(frames, viewer.stats.media_frames_accepted);
    try std.testing.expect(std.mem.allEqual(u8, &stalled, 0xa5));
    try std.testing.expectEqual(100, try channel.pendingBytes(slow));
    const last = (try channel.readLatest(slow, &stalled)).?;
    try std.testing.expectEqual(frames - 1, last.coalesced);
    try std.testing.expectEqualSlices(u8, &out, last.bytes);

    const slot = hub.findClientSlot(slow).?;
    try channel.publishPeer(slow, "old");
    const before = try channel.readPeers(fast);
    try std.testing.expectEqualStrings("old", before.slots[slot].value.slice());
    hub.disconnect(slow);
    const replacement = try hub.connect();
    try std.testing.expectEqual(slot, hub.findClientSlot(replacement).?);
    try std.testing.expectError(error.ClientNotFound, channel.readPeers(slow));
    try std.testing.expectError(error.NotSubscribed, channel.readLatest(replacement, &out));
    try std.testing.expect((try channel.readPeers(fast)).diff(&before).removed[slot]);
    try channel.subscribe(replacement);
    try std.testing.expect(try channel.readLatest(replacement, &out) == null);
    try channel.publishPeer(replacement, "x");
    const after = try channel.readPeers(fast);
    const changes = after.diff(&before);
    try std.testing.expect(changes.removed[slot] and changes.updated[slot]);
    try std.testing.expect(std.mem.allEqual(u8, after.slots[slot].value.bytes[1..], 0));

    disconnectWithFanouts(hub, replacement, &.{&channel});
    hub.next_client_id = replacement;
    try std.testing.expectEqual(replacement, try hub.connect());
    try std.testing.expectError(error.NotSubscribed, channel.readPeers(replacement));
    try std.testing.expectEqual(0, (try channel.readPeers(fast)).slots[slot].client_id);
    try channel.subscribe(replacement);
    try std.testing.expect(try channel.readLatest(replacement, &out) == null);
    channel.assertInvariants();
    hub.assertInvariants();
}
