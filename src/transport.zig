//! Deterministic transport & multi-client hub for the 128-byte Etch protocol.
//!
//! Covers two orthogonal transport paths without OS socket calls in the core logic:
//!   1. `FrameAccumulator`: Stateful byte-stream reassembler that accepts arbitrary
//!      TCP / pipe / WebSocket byte chunks (from 1 byte up to multi-frame bursts)
//!      and emits aligned 128-byte `protocol.Command` frames once full frames arrive.
//!   2. `EtchHub`: Multi-client multiplexer over a single `EtchCompositor`. Each
//!      connected client has an isolated `FrameAccumulator` RX state and a bounded
//!      128-byte `Response` TX ring. Tracks per-surface ownership (`surface_owner`),
//!      routes cross-client `input_forwarded` and `action_invoked` events directly to
//!      the owning client's TX queue, and automatically destroys a client's surfaces
//!      on disconnect (crash isolation).

const std = @import("std");
const assert = std.debug.assert;
const protocol = @import("protocol.zig");
const layout = @import("layout.zig");
const etch_mod = @import("etch.zig");

pub const FRAME_BYTES: usize = 128;
pub const MAX_HUB_CLIENTS: u32 = 16;
pub const CLIENT_OUTBOX_CAPACITY: u32 = 64;

/// Stateful byte-stream accumulator that reassembles arbitrary byte chunks into
/// verified 128-byte `protocol.Command` frames.
pub const FrameAccumulator = struct {
    buf: [FRAME_BYTES]u8 = @splat(0),
    filled: u32 = 0,
    frames_decoded: u64 = 0,

    pub fn reset(self: *FrameAccumulator) void {
        self.filled = 0;
    }

    /// Appends up to `FRAME_BYTES - filled` bytes from `input`, returning the number
    /// of bytes consumed and writing a completed 128-byte frame to `out_frame` when ready.
    pub fn pushChunk(
        self: *FrameAccumulator,
        input: []const u8,
        out_frame: *?[FRAME_BYTES]u8,
    ) usize {
        assert(self.filled < FRAME_BYTES);
        out_frame.* = null;
        if (input.len == 0) return 0;

        const needed: usize = FRAME_BYTES - @as(usize, self.filled);
        const take: usize = @min(input.len, needed);
        const start: usize = @as(usize, self.filled);
        @memcpy(self.buf[start .. start + take], input[0..take]);
        self.filled += @intCast(take);

        if (self.filled == FRAME_BYTES) {
            out_frame.* = self.buf;
            self.filled = 0;
            self.frames_decoded += 1;
        }
        return take;
    }

    /// Feeds an entire byte slice into `compositor`, dispatching each completed 128-byte
    /// command frame in order and preserving any trailing partial frame in `self.buf`.
    /// Returns the number of full 128-byte frames dispatched.
    pub fn feedCompositor(
        self: *FrameAccumulator,
        compositor: *etch_mod.EtchCompositor,
        chunk: []const u8,
    ) !u32 {
        return self.feed(chunk, compositor, struct {
            fn onCommand(comp: *etch_mod.EtchCompositor, cmd: *const protocol.Command) anyerror!void {
                _ = try comp.dispatch(cmd);
            }
        }.onCommand);
    }

    /// Generic chunk feeder that decodes 128-byte `protocol.Command` frames and invokes `callback`.
    /// If `callback` returns an error (such as `error.ClientQueueFull`), `self.buf` and
    /// `self.filled` are rolled back so the unconsumed frame is not silently lost.
    pub fn feed(
        self: *FrameAccumulator,
        chunk: []const u8,
        ctx: anytype,
        comptime callback: fn (@TypeOf(ctx), *const protocol.Command) anyerror!void,
    ) !u32 {
        var pos: usize = 0;
        var count: u32 = 0;
        while (pos < chunk.len) {
            var maybe_frame: ?[FRAME_BYTES]u8 = null;
            const consumed = self.pushChunk(chunk[pos..], &maybe_frame);
            pos += consumed;
            if (maybe_frame) |*raw| {
                const cmd = protocol.Command.fromBytes(raw) catch |err| {
                    return err;
                };
                callback(ctx, &cmd) catch |err| {
                    self.buf = raw.*;
                    self.filled = @intCast(FRAME_BYTES);
                    self.frames_decoded -= 1;
                    return err;
                };
                count += 1;
            }
        }
        return count;
    }
};

/// Bounded per-client response ring buffer.
pub const ClientOutbox = struct {
    items: [CLIENT_OUTBOX_CAPACITY]protocol.Response = undefined,
    head: u32 = 0,
    tail: u32 = 0,
    count: u32 = 0,

    pub fn clear(self: *ClientOutbox) void {
        self.head = 0;
        self.tail = 0;
        self.count = 0;
    }

    pub fn len(self: *const ClientOutbox) u32 {
        return self.count;
    }

    pub fn available(self: *const ClientOutbox) u32 {
        return CLIENT_OUTBOX_CAPACITY - self.count;
    }

    pub fn push(self: *ClientOutbox, resp: protocol.Response) error{ClientQueueFull}!void {
        if (self.count >= CLIENT_OUTBOX_CAPACITY) return error.ClientQueueFull;
        self.items[self.tail] = resp;
        self.tail = (self.tail + 1) % CLIENT_OUTBOX_CAPACITY;
        self.count += 1;
    }

    pub fn pop(self: *ClientOutbox) ?protocol.Response {
        if (self.count == 0) return null;
        const item = self.items[self.head];
        self.head = (self.head + 1) % CLIENT_OUTBOX_CAPACITY;
        self.count -= 1;
        return item;
    }

    pub fn peekAt(self: *const ClientOutbox, offset: u32) ?protocol.Response {
        if (offset >= self.count) return null;
        const idx = (self.head + offset) % CLIENT_OUTBOX_CAPACITY;
        return self.items[idx];
    }

    pub fn discard(self: *ClientOutbox, n: u32) void {
        const drop = @min(n, self.count);
        self.head = (self.head + drop) % CLIENT_OUTBOX_CAPACITY;
        self.count -= drop;
    }
};

pub const HubClient = struct {
    alive: bool = false,
    client_id: u32 = 0,
    rx: FrameAccumulator = .{},
    tx: ClientOutbox = .{},
    frames_in: u64 = 0,
    frames_out: u64 = 0,
};

/// Multi-client Etch session hub. Multiplexes up to `MAX_HUB_CLIENTS` concurrent
/// processes/agents over a single `EtchCompositor` with per-surface ownership,
/// cross-client input/action event routing, and automatic surface teardown on client disconnect.
pub const EtchHub = struct {
    compositor: *etch_mod.EtchCompositor,
    clients: [MAX_HUB_CLIENTS]HubClient = @splat(.{}),
    client_count: u32 = 0,
    next_client_id: u32 = 1,
    /// Maps compositor.surfaces[slot] -> owning client_id (0 = unowned).
    surface_owner: [etch_mod.MAX_SURFACES]u32 = @splat(0),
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
                }
            }
        }

        self.clients[cidx] = .{};
        assert(self.client_count > 0);
        self.client_count -= 1;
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
        while (i < etch_mod.MAX_SURFACES) : (i += 1) {
            const owner = self.surface_owner[i];
            if (!self.compositor.surfaces[i].alive) {
                assert(owner == 0);
            } else {
                assert(owner != 0);
                assert(self.findClientSlot(owner) != null);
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
        // Ensure requesting client TX ring has room before mutating compositor state.
        const min_tx_slots: u32 = switch (opcode) {
            .create_surface, .focus_surface, .attach_external_surface, .forward_input, .invoke_node, .set_surface_bounds, .query_tree => 2,
            .tile_surfaces => self.compositor.surface_count + 1,
            else => 1,
        };
        if (self.clients[cidx].tx.available() < min_tx_slots) return error.ClientQueueFull;

        // Enforce owner-scoped authorization for surface lifecycle, node mutation, and tree query operations.
        if (self.unauthorizedSurfaceDetail(client_id, opcode, cmd)) |detail_id| {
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
                    } else if (opcode == .replay_seek) {
                        self.surface_owner[i] = client_id;
                    }
                }
            }
        }

        // Route emitted responses: cross-client events go to the owning app client,
        // while ack/err/query/surface_info go to the requesting client.
        while (self.compositor.popResponse()) |resp| {
            const kind = resp.verify() catch continue;
            if (kind == .input_forwarded) {
                const target_sid = resp.payload.input_forwarded.surface_id;
                const owner = self.ownerOfSurface(target_sid);
                if (owner != 0 and owner != client_id) {
                    if (self.findClientSlot(owner)) |oidx| {
                        self.clients[oidx].tx.push(resp) catch {};
                        continue;
                    }
                }
            }
            self.clients[cidx].tx.push(resp) catch {};
        }
    }

    pub fn findClientSlot(self: *const EtchHub, client_id: u32) ?u32 {
        if (client_id == 0) return null;
        var i: u32 = 0;
        while (i < MAX_HUB_CLIENTS) : (i += 1) {
            if (self.clients[i].alive and self.clients[i].client_id == client_id) {
                return i;
            }
        }
        return null;
    }
};

// ============================================================================
// Tests
// ============================================================================

test "FrameAccumulator reassembles 1-byte and odd-sized chunks into 128-byte Etch frames" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(etch_mod.EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(800, 600);

    var acc: FrameAccumulator = .{};

    // Build two valid 128-byte commands: create_surface(1) + upsert_node(100).
    var title: [31]u8 = @splat(0);
    @memcpy(title[0..4], "term");
    var cmd1: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = 1 },
        .payload = .{ .create_surface = .{
            .surface_id = 1,
            .root_node_id = 10,
            .bounds = .{ 0, 0, 400, 300 },
            .title_len = 4,
            .title = title,
        } },
    };
    cmd1.finalize();

    var cmd2: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.upsert_node), .seq = 2 },
        .payload = .{ .upsert_node = .{
            .node_id = 100,
            .parent_id = 10,
            .width = 120,
            .height = 36,
            .pos_x = 0,
            .pos_y = 0,
            .padding = 0,
            .gap = 0,
            .radius = 4,
            .border_width = 1,
            .shadow_blur = 0,
            .shadow_offset_y = 0,
            .fill_rgba = .{ 0.2, 0.4, 0.8, 1.0 },
            .border_rgba = .{ 0.5, 0.5, 0.5, 1.0 },
            .shadow_rgba = .{ 0, 0, 0, 0 },
            .dir = 0,
            .align_items = 0,
            .position_mode = 0,
            .role = 1,
            .flags = 0,
            .label_len = 2,
            .label = .{ 'O', 'K', 0, 0, 0, 0, 0 },
        } },
    };
    cmd2.finalize();

    var stream: [256]u8 = undefined;
    const b1 = cmd1.toBytes();
    const b2 = cmd2.toBytes();
    @memcpy(stream[0..128], &b1);
    @memcpy(stream[128..256], &b2);

    // Drip in 7-byte slices to stress partial boundary reassembly.
    var pos: usize = 0;
    var dispatched: u32 = 0;
    while (pos < stream.len) {
        const end = @min(pos + 7, stream.len);
        dispatched += try acc.feedCompositor(comp, stream[pos..end]);
        pos = end;
    }

    try std.testing.expectEqual(@as(u32, 2), dispatched);
    try std.testing.expectEqual(@as(u32, 0), acc.filled);
    try std.testing.expectEqual(@as(u32, 1), comp.surface_count);
    try std.testing.expect(comp.kernel.arena.findIndexById(100) != null);
}

test "EtchHub multiplexes two clients, routes cross-client input_forwarded to owner, and isolates disconnect" {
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
