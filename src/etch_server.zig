const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Io = std.Io;
const net = Io.net;
const core_io = @import("core_io");
const realtime = @import("realtime");
const protocol = @import("protocol.zig");
const etch_mod = @import("etch.zig");
const transport = @import("transport.zig");

/// Socket-independent v2 producer for Windows, Linux and macOS. Reuses
/// EtchHub client IDs. Subscribe each viewer, publish a MultiplexHeader
/// packet once, and call EtchWsBridge.drainV2Frame per writable connection. The host
/// owns the upgrade, TLS, send completion and disconnectWithFanouts.
pub const EtchV2Host = transport.EtchFanout;

pub const Pump = core_io.TcpPump(transport.MAX_HUB_CLIENTS, 64);
pub const ConnId = core_io.tcp_pump.ConnId;

const ConnMapping = struct {
    active: bool = false,
    conn_id: ConnId = 0,
    client_id: u32 = 0,
};

/// Single-threaded, zero-allocation multi-client Etch v1 server driven by
/// Sluice's `core_io.TcpPump` (zero C deps, zero mutexes, idle timeout eviction)
/// and `transport.EtchHub` (per-client surface ownership & cross-client routing).
///
/// Works identically for both live non-blocking POSIX `poll()` (`stepPoll`)
/// and deterministic zero-socket simulation (`openConn` / `feedBytes` / `drainBytes`).
pub const EtchPumpServer = struct {
    pub const ClientAdmitFn = *const fn (ctx: ?*anyopaque, conn_id: ConnId, client_id: u32, hub: *transport.EtchHub) void;

    pump: Pump,
    hub: transport.EtchHub,
    conns: [transport.MAX_HUB_CLIENTS]ConnMapping = @splat(.{}),
    admitted_live_conns: [transport.MAX_HUB_CLIENTS]ConnId = @splat(0),
    on_client_admit: ?ClientAdmitFn = null,
    on_client_admit_ctx: ?*anyopaque = null,

    pub fn init(compositor: *etch_mod.EtchCompositor, cfg: core_io.tcp_pump.TcpPumpConfig) EtchPumpServer {
        return .{
            .pump = Pump.init(cfg),
            .hub = transport.EtchHub.init(compositor),
        };
    }

    pub fn deinit(self: *EtchPumpServer) void {
        self.pump.deinit();
    }

    /// Registers an optional admission callback invoked immediately after a newly connected
    /// pump connection is bound to its `EtchHub` client ID and before any queued `.data`
    /// frames for that connection are dispatched. Unconfigured clients stay `.owned_only`.
    pub fn setClientAdmitCallback(
        self: *EtchPumpServer,
        ctx: ?*anyopaque,
        cb: ?ClientAdmitFn,
    ) void {
        self.on_client_admit_ctx = ctx;
        self.on_client_admit = cb;
    }

    /// Opens a sans-IO connection slot (`fd = -1`) in the underlying `TcpPump`.
    pub fn openConn(self: *EtchPumpServer, now_ns: i64) !ConnId {
        return self.pump.openConn(now_ns);
    }

    /// Closes a connection slot in the underlying `TcpPump`.
    pub fn closeConn(self: *EtchPumpServer, conn_id: ConnId) void {
        self.pump.closeConn(conn_id);
    }

    /// Feeds inbound sans-IO bytes into `conn_id`.
    pub fn feedBytes(self: *EtchPumpServer, conn_id: ConnId, bytes: []const u8, now_ns: i64) !usize {
        return self.pump.feedBytes(conn_id, bytes, now_ns);
    }

    /// Drains outbound sans-IO bytes queued for `conn_id`.
    pub fn drainBytes(self: *EtchPumpServer, conn_id: ConnId, out_buf: []u8) usize {
        return self.pump.drainBytes(conn_id, out_buf);
    }

    /// Evicts connections idle longer than `idle_timeout_ns`.
    pub fn tick(self: *EtchPumpServer, now_ns: i64) u32 {
        return self.pump.tick(now_ns);
    }

    /// Returns true if `listener` is bound strictly to a host-local IPv4 or IPv6 loopback address.
    pub fn isLoopbackListener(listener: *const core_io.os_driver.TcpListener) bool {
        if (!EtchServer.isLoopbackAddress(listener.server.socket.address)) return false;
        const bound_ip = core_io.os_driver.toIpAddress(listener.bound_addr);
        return EtchServer.isLoopbackAddress(bound_ip);
    }

    fn sockaddrIsLoopback(storage: *const std.posix.sockaddr.storage) bool {
        if (builtin.os.tag == .windows) return false;
        switch (storage.family) {
            std.posix.AF.INET => {
                const sin: *const std.posix.sockaddr.in = @ptrCast(@alignCast(storage));
                const bytes: [4]u8 = @bitCast(sin.addr);
                return EtchServer.isLoopbackAddress(.{ .ip4 = .{ .bytes = bytes, .port = 0 } });
            },
            std.posix.AF.INET6 => {
                const sin6: *const std.posix.sockaddr.in6 = @ptrCast(@alignCast(storage));
                return EtchServer.isLoopbackAddress(.{
                    .ip6 = .{
                        .bytes = sin6.addr,
                        .port = 0,
                        .interface = .{ .index = sin6.scope_id },
                    },
                });
            },
            else => return false,
        }
    }

    /// Verifies that a live OS socket file descriptor is bound and connected strictly on host loopback.
    pub fn isLiveSocketLoopback(fd: std.posix.fd_t) bool {
        if (builtin.os.tag == .windows) return false;
        if (fd < 0) return false;

        var local_storage: std.posix.sockaddr.storage = std.mem.zeroes(std.posix.sockaddr.storage);
        var local_len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.storage);
        if (std.posix.errno(std.posix.system.getsockname(fd, @ptrCast(&local_storage), &local_len)) != .SUCCESS) {
            return false;
        }
        if (!sockaddrIsLoopback(&local_storage)) return false;

        var peer_storage: std.posix.sockaddr.storage = std.mem.zeroes(std.posix.sockaddr.storage);
        var peer_len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.storage);
        std.posix.getpeername(fd, @ptrCast(&peer_storage), &peer_len) catch return false;
        return sockaddrIsLoopback(&peer_storage);
    }

    /// Binds a live `core_io.os_driver.TcpListener` after verifying `addr` is strictly a host-local
    /// loopback address (`127.0.0.1`..`127.255.255.254`). Refuses non-loopback addresses with
    /// `error.NonLoopbackPlaintextRefused`.
    pub fn bindListener(
        io: Io,
        addr: core_io.Address,
        backlog: u31,
    ) !core_io.os_driver.TcpListener {
        const ip = core_io.os_driver.toIpAddress(addr);
        if (!EtchServer.isLoopbackAddress(ip)) return error.NonLoopbackPlaintextRefused;
        return core_io.os_driver.TcpListener.bind(io, addr, backlog);
    }

    /// Binds a live `core_io.os_driver.TcpListener` on IPv4 loopback (`127.0.0.1:port`).
    pub fn bindLoopbackListener(
        io: Io,
        port: u16,
        backlog: u31,
    ) !core_io.os_driver.TcpListener {
        return bindListener(io, .{ .ip_v4 = .{ 127, 0, 0, 1 }, .port = port }, backlog);
    }

    /// Runs one non-blocking POSIX `poll()` tick over `listener` and all active connections,
    /// then processes and flushes all resulting Etch hub events. Refuses non-loopback listeners
    /// with `error.NonLoopbackPlaintextRefused`.
    pub fn stepPoll(
        self: *EtchPumpServer,
        io: Io,
        listener: *core_io.os_driver.TcpListener,
        poll_timeout_ms: i32,
        now_ns: i64,
    ) !u32 {
        if (!isLoopbackListener(listener)) return error.NonLoopbackPlaintextRefused;
        self.pump.stepPoll(io, listener, poll_timeout_ms, now_ns);
        for (&self.pump.slots, 0..) |*slot, idx| {
            if (slot.active and slot.fd >= 0 and isLiveSocketLoopback(slot.fd)) {
                self.admitted_live_conns[idx] = slot.conn_id;
            }
        }
        return self.processEvents();
    }

    fn isPumpConnAllowed(self: *const EtchPumpServer, conn_id: ConnId) bool {
        for (&self.pump.slots, 0..) |*slot, idx| {
            if (slot.active and slot.conn_id == conn_id) {
                if (slot.fd < 0) return true;
                return self.admitted_live_conns[idx] == conn_id and isLiveSocketLoopback(slot.fd);
            }
        }
        return false;
    }

    /// Processes all pending `TcpPump` events (connect, data, close), routes Etch frames
    /// through `EtchHub`, and flushes every client's queued responses back into `TcpPump`.
    /// Rejects and closes any live socket slot (`fd >= 0`) that was not admitted through
    /// `EtchPumpServer.stepPoll` or whose socket address fails `EtchServer.isLoopbackAddress`.
    pub fn processEvents(self: *EtchPumpServer) !u32 {
        var saw_rejected_live_socket = false;
        for (&self.pump.slots, 0..) |*slot, idx| {
            if (!slot.active or slot.fd < 0) {
                self.admitted_live_conns[idx] = 0;
                continue;
            }
            if (self.admitted_live_conns[idx] != slot.conn_id or !isLiveSocketLoopback(slot.fd)) {
                const rejected_conn_id = slot.conn_id;
                self.admitted_live_conns[idx] = 0;
                self.pump.closeConn(rejected_conn_id);
                if (self.unbindConn(rejected_conn_id)) |cid| {
                    self.hub.disconnect(cid);
                }
                saw_rejected_live_socket = true;
            }
        }

        var processed: u32 = 0;
        var out_buf: [4096]u8 = undefined;

        while (self.pump.pollEvent()) |ev| {
            processed += 1;
            switch (ev) {
                .connected => |c| {
                    if (!self.isPumpConnAllowed(c.conn_id)) {
                        self.pump.closeConn(c.conn_id);
                        continue;
                    }
                    const cid = self.hub.connect() catch {
                        self.pump.closeConn(c.conn_id);
                        continue;
                    };
                    self.bindConn(c.conn_id, cid);
                    if (self.on_client_admit) |cb| {
                        cb(self.on_client_admit_ctx, c.conn_id, cid, &self.hub);
                    }
                },
                .data => |d| {
                    if (!self.isPumpConnAllowed(d.conn_id)) {
                        self.pump.closeConn(d.conn_id);
                        continue;
                    }
                    const cid = self.lookupClientId(d.conn_id) orelse continue;
                    _ = self.hub.feedClientBytes(cid, d.slice()) catch {
                        self.pump.closeConn(d.conn_id);
                    };
                    // Flush responses for all surviving clients (even if sender failed mid-chunk).
                    self.flushAllClients(&out_buf);
                },
                // The pump keeps a half-closed peer open; Etch has no use for a client that
                // cannot send, so free its hub slot now instead of at the idle timeout.
                .peer_eof => |p| self.pump.closeConn(p.conn_id),
                .closed => |cl| {
                    if (self.unbindConn(cl.conn_id)) |cid| {
                        self.hub.disconnect(cid);
                    }
                },
            }
        }
        // Retry flushing any backlogged responses (e.g., after an earlier TxBufferFull)
        // even on ticks where no new .data events arrived.
        self.flushAllClients(&out_buf);
        if (saw_rejected_live_socket) return error.NonLoopbackPlaintextRefused;
        return processed;
    }

    /// Flushes queued hub responses into `TcpPump` without dropping frames on `TxBufferFull`.
    pub fn flushAllClients(self: *EtchPumpServer, out_buf: []u8) void {
        for (&self.conns) |*m| {
            if (!m.active) continue;
            while (true) {
                const bytes = self.hub.peekClientBytes(m.client_id, out_buf);
                if (bytes.len == 0) break;
                self.pump.send(m.conn_id, bytes) catch |err| switch (err) {
                    error.TxBufferFull => break,
                    else => {
                        self.pump.closeConn(m.conn_id);
                        break;
                    },
                };
                self.hub.discardClientFrames(m.client_id, @intCast(bytes.len / 128));
            }
        }
    }

    /// Verifies structural pump-server invariants: hub invariants, connection mapping
    /// parity with hub.client_count, and valid client slots for every active connection.
    pub fn assertInvariants(self: *const EtchPumpServer) void {
        self.hub.assertInvariants();
        var active_conns: u32 = 0;
        for (&self.conns) |*m| {
            if (!m.active) continue;
            active_conns += 1;
            assert(self.hub.findClientSlot(m.client_id) != null);
        }
        assert(active_conns == self.hub.client_count);
    }

    fn bindConn(self: *EtchPumpServer, conn_id: ConnId, client_id: u32) void {
        for (&self.conns) |*m| {
            if (!m.active) {
                m.* = .{ .active = true, .conn_id = conn_id, .client_id = client_id };
                return;
            }
        }
        unreachable;
    }

    fn isPumpConnOpen(self: *const EtchPumpServer, conn_id: ConnId) bool {
        for (&self.pump.slots) |*slot| {
            if (slot.active and slot.conn_id == conn_id) return true;
        }
        return false;
    }

    /// Returns the `EtchHub` client ID bound to `conn_id`, or `null` if not connected
    /// (including after `closeConn` before `processEvents` drains the `.closed` event).
    pub fn hubClientId(self: *const EtchPumpServer, conn_id: ConnId) ?u32 {
        if (!self.isPumpConnOpen(conn_id)) return null;
        return self.lookupClientId(conn_id);
    }

    fn lookupClientId(self: *const EtchPumpServer, conn_id: ConnId) ?u32 {
        for (&self.conns) |*m| {
            if (m.active and m.conn_id == conn_id) return m.client_id;
        }
        return null;
    }

    fn unbindConn(self: *EtchPumpServer, conn_id: ConnId) ?u32 {
        for (&self.conns) |*m| {
            if (m.active and m.conn_id == conn_id) {
                const cid = m.client_id;
                m.* = .{};
                return cid;
            }
        }
        return null;
    }
};

/// Zero-allocation sans-IO RFC 6455 WebSocket binary frame codec/bridge for Etch v1 frames,
/// powered by Sluice's `realtime` package. Operates on caller-supplied byte buffers without
/// owning network sockets; callers exposing WebSocket traffic beyond host loopback must terminate
/// TLS 1.3 (`X25519MLKEM768`) in front of the underlying transport.
pub const EtchWsBridge = struct {
    /// Drain one unmasked binary frame without a socket or a second payload
    /// copy. Reserve up to ten extra bytes and retain out until send finishes.
    /// Call resetDecoder if the transport drops an H.264 delivery.
    pub fn drainV2Frame(host: *EtchV2Host, client_id: u32, out: []u8) !?EtchV2Host.Delivery {
        return host.readLatestEncoded(client_id, out, encodeBinary);
    }

    fn encodeBinary(packet: []const u8, out: []u8) ![]const u8 {
        return realtime.encodeServerFrame(.binary, true, packet, out);
    }

    /// Decodes a single client-to-server masked RFC 6455 binary WebSocket frame
    /// containing one or more 128-byte Etch commands, feeds them into `hub`, and
    /// encodes any emitted responses for `client_id` into a server WebSocket binary frame.
    pub fn handleClientWsFrame(
        hub: *transport.EtchHub,
        client_id: u32,
        ws_frame_mut: []u8,
        out_ws_buf: []u8,
    ) ![]const u8 {
        const hdr = try realtime.parseFrameHeader(ws_frame_mut, true);
        if (hdr.opcode != .binary) return error.ExpectedBinaryFrame;
        const total_len: usize = @as(usize, hdr.header_len) + @as(usize, @intCast(hdr.payload_len));
        if (ws_frame_mut.len < total_len) return error.Incomplete;

        const payload = ws_frame_mut[hdr.header_len..total_len];
        realtime.applyMask(payload, hdr.mask_key);
        _ = try hub.feedClientBytes(client_id, payload);

        return drainClientWsFrame(hub, client_id, out_ws_buf);
    }

    /// Encodes queued Etch responses for `client_id` into a single server WebSocket binary frame
    /// sized to fit `out_ws_buf`. Preserves queued responses if `out_ws_buf` is too small.
    /// Call repeatedly until it returns an empty slice when a command emits many frames.
    pub fn drainClientWsFrame(
        hub: *transport.EtchHub,
        client_id: u32,
        out_ws_buf: []u8,
    ) ![]const u8 {
        // Reserve 4 bytes for the RFC 6455 extended 16-bit server header (payload >= 128 bytes).
        if (out_ws_buf.len < 132) {
            var probe: [128]u8 = undefined;
            if (hub.peekClientBytes(client_id, &probe).len == 0) return out_ws_buf[0..0];
            return error.BufferTooSmall;
        }
        var resp_raw: [8192]u8 = undefined;
        const max_payload = @min(resp_raw.len, ((out_ws_buf.len - 4) / 128) * 128);
        const resp_slice = hub.peekClientBytes(client_id, resp_raw[0..max_payload]);
        if (resp_slice.len == 0) return out_ws_buf[0..0];
        const encoded = try realtime.encodeServerFrame(.binary, true, resp_slice, out_ws_buf);
        hub.discardClientFrames(client_id, @intCast(resp_slice.len / 128));
        return encoded;
    }
};

/// Lightweight stdlib plain-TCP loopback server for local testing and intra-host IPC.
///
/// Security & Post-Quantum Policy:
/// Plain-TCP Etch listeners (`EtchServer` and live `EtchPumpServer.stepPoll`) MUST stay
/// on host loopback (`127.0.0.0/8` or `::1`) or sit behind an external TLS 1.3 frontend
/// terminating hybrid post-quantum key exchange (`X25519MLKEM768`, IANA `0x11EC`).
/// `listenTcp`, `acceptOne`, and `serveStream` refuse any non-loopback socket with
/// `error.NonLoopbackPlaintextRefused`.
pub const EtchServer = struct {
    server: net.Server,
    compositor: *etch_mod.EtchCompositor,

    pub const PlaintextBindError = error{NonLoopbackPlaintextRefused};

    /// Returns true if `addr` is strictly a host-local loopback address:
    /// - IPv4 `127.0.0.1`..`127.255.255.254` (excluding network `.0.0.0` and broadcast `.255.255.255`)
    /// - IPv6 `::1` (with default `.none` interface scope)
    /// - IPv4-mapped IPv6 `::ffff:127.0.0.1`..`::ffff:127.255.255.254` (with default `.none` interface scope)
    pub fn isLoopbackAddress(addr: net.IpAddress) bool {
        switch (addr) {
            .ip4 => |ip4| {
                if (ip4.bytes[0] != 127) return false;
                if (std.mem.eql(u8, &ip4.bytes, &.{ 127, 0, 0, 0 })) return false;
                if (std.mem.eql(u8, &ip4.bytes, &.{ 127, 255, 255, 255 })) return false;
                return true;
            },
            .ip6 => |ip6| {
                if (!ip6.interface.isNone()) return false;
                if (net.Ip4Address.fromIp6(ip6)) |mapped_v4| {
                    return isLoopbackAddress(.{ .ip4 = mapped_v4 });
                }
                return std.mem.eql(u8, &ip6.bytes, &net.Ip6Address.loopback(0).bytes);
            },
        }
    }

    pub fn listenTcp(
        io: Io,
        compositor: *etch_mod.EtchCompositor,
        addr: net.IpAddress,
    ) !EtchServer {
        if (!isLoopbackAddress(addr)) return error.NonLoopbackPlaintextRefused;
        const srv = try addr.listen(io, .{ .reuse_address = true });
        return .{
            .server = srv,
            .compositor = compositor,
        };
    }

    pub fn listenLoopback(
        io: Io,
        compositor: *etch_mod.EtchCompositor,
        port: u16,
    ) !EtchServer {
        const addr: net.IpAddress = .{ .ip4 = net.Ip4Address.loopback(port) };
        return listenTcp(io, compositor, addr);
    }

    pub fn boundPort(self: *const EtchServer) u16 {
        return self.server.socket.address.getPort();
    }

    pub fn deinit(self: *EtchServer, io: Io) void {
        self.server.deinit(io);
    }

    pub fn acceptOne(self: *EtchServer, io: Io) !u64 {
        if (!isLoopbackAddress(self.server.socket.address)) return error.NonLoopbackPlaintextRefused;
        const stream = try self.server.accept(io);
        defer stream.close(io);
        return self.serveStream(io, stream);
    }

    pub fn serveStream(self: *EtchServer, io: Io, stream: net.Stream) !u64 {
        if (!isLoopbackAddress(stream.socket.address)) return error.NonLoopbackPlaintextRefused;
        var tx_buf: [4096]u8 = undefined;
        var out_wire: [4096]u8 = undefined;

        var reader = stream.reader(io, &.{});
        var writer = stream.writer(io, &tx_buf);
        var session = transport.EtchSession.init(self.compositor);

        var frame_buf: [128]u8 = undefined;
        while (true) {
            reader.interface.readSliceAll(&frame_buf) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };

            _ = try session.feedBytes(&frame_buf);

            while (true) {
                const resp_bytes = session.drainResponseBytes(&out_wire);
                if (resp_bytes.len == 0) break;
                try writer.interface.writeAll(resp_bytes);
            }
            try writer.interface.flush();
        }
        return session.frames_in;
    }
};

/// Native plain-TCP loopback client for sending verified 128-byte Etch v1 commands and reading responses.
/// Refuses non-loopback plain-TCP destinations with `error.NonLoopbackPlaintextRefused`; remote
/// connections must tunnel over `sluice` TLS 1.3 (`X25519MLKEM768`).
pub const EtchClient = struct {
    stream: net.Stream,
    io: Io,
    tx_buf: [2048]u8 = undefined,

    pub fn connectTcp(io: Io, addr: net.IpAddress) !EtchClient {
        if (!EtchServer.isLoopbackAddress(addr)) return error.NonLoopbackPlaintextRefused;
        const stream = try addr.connect(io, .{ .mode = .stream });
        return .{
            .stream = stream,
            .io = io,
        };
    }

    pub fn connectLoopback(io: Io, port: u16) !EtchClient {
        const addr: net.IpAddress = .{ .ip4 = net.Ip4Address.loopback(port) };
        return connectTcp(io, addr);
    }

    pub fn close(self: *EtchClient) void {
        self.stream.close(self.io);
    }

    pub fn sendCommand(self: *EtchClient, cmd: *const protocol.Command) !void {
        var writer = self.stream.writer(self.io, &self.tx_buf);
        const bytes = cmd.toBytes();
        try writer.interface.writeAll(&bytes);
        try writer.interface.flush();
    }

    pub fn readResponse(self: *EtchClient) !protocol.Response {
        var reader = self.stream.reader(self.io, &.{});
        var frame_buf: [128]u8 = undefined;
        try reader.interface.readSliceAll(&frame_buf);
        return protocol.Response.fromBytes(&frame_buf);
    }

    pub fn call(
        self: *EtchClient,
        cmd: *const protocol.Command,
        out_resps: []protocol.Response,
    ) !u32 {
        try self.sendCommand(cmd);
        var count: u32 = 0;
        var truncated = false;
        while (true) {
            const resp = try self.readResponse();
            const kind = try resp.verify();
            if (count < out_resps.len) {
                out_resps[count] = resp;
                count += 1;
            } else {
                truncated = true;
            }
            if (kind == .ack or kind == .err) break;
        }
        if (truncated) return error.BufferTooSmall;
        return count;
    }
};

test "sluice TcpPump + EtchHub multi-client routing, cross-client input, and idle eviction" {
    if (comptime builtin.os.tag == .windows) return;
    const gpa = std.testing.allocator;
    const comp = try gpa.create(etch_mod.EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(1280, 720);

    const srv = try gpa.create(EtchPumpServer);
    defer gpa.destroy(srv);
    srv.* = EtchPumpServer.init(comp, .{ .idle_timeout_ns = 1_000_000_000 });
    defer srv.deinit();

    // Open two zero-socket deterministic connections via Sluice TcpPump: app + agent.
    const app_conn = try srv.pump.openConn(100);
    const agent_conn = try srv.pump.openConn(100);
    _ = try srv.processEvents();
    try std.testing.expectEqual(@as(u32, 2), srv.hub.client_count);

    // App client creates surface 10 at (40, 60).
    var title: [31]u8 = @splat(0);
    @memcpy(title[0..3], "app");
    var c_surf: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = 1 },
        .payload = .{ .create_surface = .{
            .surface_id = 10,
            .root_node_id = 100,
            .bounds = .{ 40, 60, 600, 400 },
            .title_len = 3,
            .title = title,
        } },
    };
    c_surf.finalize();
    const b_surf = c_surf.toBytes();
    _ = try srv.pump.feedBytes(app_conn, &b_surf, 200);
    _ = try srv.processEvents();

    var drain: [1024]u8 = undefined;
    const app_init_n = srv.pump.drainBytes(app_conn, &drain);
    try std.testing.expectEqual(@as(usize, 256), app_init_n); // surface_info + ack

    // Opt-in privileged input routing for the agent connection before cross-client forward_input.
    const agent_hub_id = srv.hubClientId(agent_conn).?;
    try srv.hub.setClientInputForwardScope(agent_hub_id, .all_surfaces);

    // Agent client sends forward_input to app's surface 10 at global (90, 100) -> local (50, 40).
    var c_fwd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.forward_input), .seq = 2 },
        .payload = .{ .forward_input = .{
            .surface_id = 10,
            .input_kind = @backingInt(protocol.InputKind.pointer_down),
            .x = 90.0,
            .y = 100.0,
        } },
    };
    c_fwd.finalize();
    const b_fwd = c_fwd.toBytes();
    _ = try srv.pump.feedBytes(agent_conn, &b_fwd, 300);
    _ = try srv.processEvents();

    // App connection receives translated input_forwarded directly from Sluice TcpPump TX buffer.
    const app_ev_n = srv.pump.drainBytes(app_conn, &drain);
    try std.testing.expectEqual(@as(usize, 128), app_ev_n);
    const ev = try protocol.Response.fromBytes(@ptrCast(drain[0..128]));
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.input_forwarded), ev.header.kind);
    try std.testing.expectEqual(@as(f32, 50.0), ev.payload.input_forwarded.local_x);
    try std.testing.expectEqual(@as(f32, 40.0), ev.payload.input_forwarded.local_y);

    // hubClientId must return null immediately after closeConn, even before processEvents runs.
    srv.closeConn(agent_conn);
    try std.testing.expectEqual(@as(?u32, null), srv.hubClientId(agent_conn));
    _ = try srv.processEvents();
    try std.testing.expectEqual(@as(u32, 1), srv.hub.client_count);

    // Batched connect + first forward_input in a single processEvents call succeeds when
    // setClientAdmitCallback grants .all_surfaces to the newly bound connection.
    const AdmitCtx = struct {
        target_conn: ConnId,
        fn onAdmit(raw_ctx: ?*anyopaque, conn_id: ConnId, client_id: u32, hub: *transport.EtchHub) void {
            const ctx: *@This() = @ptrCast(@alignCast(raw_ctx.?));
            if (conn_id == ctx.target_conn) {
                hub.setClientInputForwardScope(client_id, .all_surfaces) catch {};
            }
        }
    };
    const batched_agent = try srv.openConn(400);
    var admit_ctx: AdmitCtx = .{ .target_conn = batched_agent };
    srv.setClientAdmitCallback(&admit_ctx, AdmitCtx.onAdmit);
    _ = try srv.feedBytes(batched_agent, &b_fwd, 401);
    _ = try srv.processEvents();

    const app_ev2_n = srv.drainBytes(app_conn, &drain);
    try std.testing.expectEqual(@as(usize, 128), app_ev2_n);
    const ev2 = try protocol.Response.fromBytes(@ptrCast(drain[0..128]));
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.input_forwarded), ev2.header.kind);

    // Advance virtual clock past idle_timeout_ns -> Sluice evicts idle app connection & tears down surface!
    _ = srv.pump.tick(2_000_000_000);
    _ = try srv.processEvents();
    try std.testing.expectEqual(@as(u32, 0), comp.surface_count);
    try std.testing.expectEqual(@as(u32, 0), srv.hub.client_count);
}

test "sluice realtime RFC 6455 WebSocket binary bridge wraps Etch 128B frames" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(etch_mod.EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(800, 600);

    const hub = try gpa.create(transport.EtchHub);
    defer gpa.destroy(hub);
    hub.* = transport.EtchHub.init(comp);
    const cid = try hub.connect();

    // Build a masked client-to-server RFC 6455 binary frame carrying a 128-byte create_surface command.
    var cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = 7 },
        .payload = .{ .create_surface = .{
            .surface_id = 3,
            .root_node_id = 30,
            .bounds = .{ 0, 0, 400, 300 },
        } },
    };
    cmd.finalize();
    const raw_cmd = cmd.toBytes();

    const mask_key = [4]u8{ 0x12, 0x34, 0x56, 0x78 };
    var ws_in: [8 + 128]u8 = undefined;
    ws_in[0] = 0x82; // FIN + binary opcode
    ws_in[1] = 0x80 | 126; // MASK + 16-bit extended length (128)
    std.mem.writeInt(u16, ws_in[2..4], 128, .big);
    @memcpy(ws_in[4..8], &mask_key);
    @memcpy(ws_in[8..136], &raw_cmd);
    realtime.applyMask(ws_in[8..136], mask_key);

    var ws_out_buf: [1024]u8 = undefined;
    const ws_out = try EtchWsBridge.handleClientWsFrame(hub, cid, &ws_in, &ws_out_buf);

    // Parse the returned unmasked server WebSocket binary frame and verify Etch responses inside.
    const resp_hdr = try realtime.parseFrameHeader(ws_out, false);
    try std.testing.expectEqual(realtime.WsOpcode.binary, resp_hdr.opcode);
    try std.testing.expectEqual(@as(u64, 256), resp_hdr.payload_len); // surface_info + ack
    const payload = ws_out[@as(usize, resp_hdr.header_len) .. @as(usize, resp_hdr.header_len) + 256];
    const r0 = try protocol.Response.fromBytes(@ptrCast(payload[0..128]));
    const r1 = try protocol.Response.fromBytes(@ptrCast(payload[128..256]));
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.surface_info), r0.header.kind);
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.ack), r1.header.kind);
    try std.testing.expectEqual(@as(u32, 7), r1.header.seq);
}

test "etch tcp loopback server and client stream surfaces, external input, and replay_seek" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const comp = try gpa.create(etch_mod.EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(1280, 720);

    var srv = try EtchServer.listenLoopback(io, comp, 0);
    defer srv.deinit(io);
    const port = srv.boundPort();
    try std.testing.expect(port != 0);

    const ServerCtx = struct {
        srv: *EtchServer,
        io: Io,
        dispatched: u64 = 0,
        fn run(ctx: *@This()) void {
            ctx.dispatched = ctx.srv.acceptOne(ctx.io) catch 0;
        }
    };
    var sctx: ServerCtx = .{ .srv = &srv, .io = io };
    const thread = try std.Thread.spawn(.{}, ServerCtx.run, .{&sctx});

    var client = try EtchClient.connectLoopback(io, port);
    var resps: [16]protocol.Response = undefined;

    var title: [31]u8 = @splat(0);
    @memcpy(title[0..6], "remote");
    var c1: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = 1 },
        .payload = .{ .create_surface = .{
            .surface_id = 5,
            .root_node_id = 50,
            .bounds = .{ 40, 60, 800, 500 },
            .title_len = 6,
            .title = title,
        } },
    };
    c1.finalize();
    const n1 = try client.call(&c1, &resps);
    try std.testing.expectEqual(@as(u32, 2), n1);
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.surface_info), resps[0].header.kind);
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.ack), resps[1].header.kind);

    var c2: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.attach_external_surface), .seq = 2 },
        .payload = .{ .attach_external_surface = .{
            .surface_id = 5,
            .kind = @backingInt(protocol.SurfaceKind.external_texture),
            .external_handle = 0xCAFE_1234,
            .external_pid = 9001,
            .tex_width = 800,
            .tex_height = 500,
        } },
    };
    c2.finalize();
    const n2 = try client.call(&c2, &resps);
    try std.testing.expectEqual(@as(u32, 2), n2);
    try std.testing.expectEqual(@as(u64, 0xCAFE_1234), resps[0].payload.surface_info.external_handle);
    const hash_after_attach = resps[1].payload.ack.state_hash;

    var c3: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.forward_input), .seq = 3 },
        .payload = .{ .forward_input = .{
            .surface_id = 5,
            .input_kind = @backingInt(protocol.InputKind.pointer_down),
            .x = 140.0,
            .y = 110.0,
        } },
    };
    c3.finalize();
    const n3 = try client.call(&c3, &resps);
    try std.testing.expectEqual(@as(u32, 2), n3);
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.input_forwarded), resps[0].header.kind);
    try std.testing.expectEqual(@as(f32, 100.0), resps[0].payload.input_forwarded.local_x);
    try std.testing.expectEqual(@as(f32, 50.0), resps[0].payload.input_forwarded.local_y);

    var c4: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.replay_seek), .seq = 4 },
        .payload = .{ .replay_seek = .{ .target_len = 2 } },
    };
    c4.finalize();
    const n4 = try client.call(&c4, &resps);
    try std.testing.expectEqual(@as(u32, 1), n4);
    try std.testing.expectEqual(hash_after_attach, resps[0].payload.ack.state_hash);

    client.close();
    thread.join();
    try std.testing.expectEqual(@as(u64, 4), sctx.dispatched);
}

test "etch pump server + hub + ws bridge adversarial chaos oracle: backpressure, multi-client routing, and crash isolation" {
    if (comptime builtin.os.tag == .windows) return;
    const gpa = std.testing.allocator;
    const comp = try gpa.create(etch_mod.EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(1280, 720);

    const srv = try gpa.create(EtchPumpServer);
    defer gpa.destroy(srv);
    srv.* = EtchPumpServer.init(comp, .{ .idle_timeout_ns = 5_000_000_000 });
    defer srv.deinit();

    // 1. Backpressure stall & recovery check: flood responses on a connection without draining
    // TcpPump TX buffer until TxBufferFull triggers, then drain in stages and verify zero dropped frames.
    const stall_conn = try srv.pump.openConn(100);
    _ = try srv.processEvents();
    srv.assertInvariants();

    var total_expected_bytes: usize = 0;
    var i: u32 = 1;
    while (i <= 48) : (i += 1) {
        var cmd: protocol.Command = .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = i },
            .payload = .{ .create_surface = .{
                .surface_id = 1,
                .root_node_id = 10,
                .bounds = .{ 10, 10, 500, 360 },
            } },
        };
        cmd.finalize();
        const raw = cmd.toBytes();
        _ = try srv.pump.feedBytes(stall_conn, &raw, 100 + i);
        _ = try srv.processEvents();
        srv.assertInvariants();
        total_expected_bytes += 256; // surface_info + ack
    }

    var drained_total: usize = 0;
    var drain_chunk: [512]u8 = undefined;
    var guard: u32 = 0;
    while (drained_total < total_expected_bytes and guard < 128) : (guard += 1) {
        const n = srv.pump.drainBytes(stall_conn, &drain_chunk);
        try std.testing.expectEqual(@as(usize, 0), n % 128);
        var off: usize = 0;
        while (off < n) : (off += 128) {
            const resp = try protocol.Response.fromBytes(@ptrCast(drain_chunk[off .. off + 128]));
            _ = try resp.verify();
        }
        drained_total += n;
        _ = try srv.processEvents();
        srv.assertInvariants();
    }
    try std.testing.expectEqual(total_expected_bytes, drained_total);

    // 2. Multi-client seeded chaos simulation across 300 steps:
    // random connects, disconnects, fragmented byte streams, cross-client forward_input/invoke_node,
    // rejected multi-client replay_seek, and idle eviction.
    var prng = std.Random.DefaultPrng.init(0x3737_5E4F_C0DE);
    const rng = prng.random();

    var sim_conns: [6]?ConnId = .{ stall_conn, null, null, null, null, null };
    var now_ns: i64 = 1_000;
    var drain_all_buf: [4096]u8 = undefined;

    var step: u32 = 0;
    while (step < 300) : (step += 1) {
        now_ns += 50_000;
        const slot = rng.uintLessThan(usize, sim_conns.len);
        const action = rng.uintLessThan(u8, 8);

        if (sim_conns[slot] == null) {
            if (srv.hub.client_count < transport.MAX_HUB_CLIENTS) {
                sim_conns[slot] = srv.pump.openConn(now_ns) catch null;
                _ = try srv.processEvents();
            }
        } else if (action == 0 and step % 7 == 0) {
            // Disconnect client and verify owned surfaces are torn down (crash isolation).
            const cid = sim_conns[slot].?;
            srv.pump.closeConn(cid);
            sim_conns[slot] = null;
            _ = try srv.processEvents();
        } else {
            const cid = sim_conns[slot].?;
            const surf_id: u32 = @intCast(slot + 1);
            const root_id: u32 = 100 + surf_id * 10;
            const seq: u32 = step + 100;
            var cmd: protocol.Command = switch (action) {
                1 => .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = seq },
                    .payload = .{ .create_surface = .{
                        .surface_id = surf_id,
                        .root_node_id = root_id,
                        .bounds = .{ 20, 20, 480, 320 },
                    } },
                },
                2 => .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.upsert_node), .seq = seq },
                    .payload = .{ .upsert_node = .{
                        .node_id = root_id + 1,
                        .parent_id = root_id,
                        .width = 80,
                        .height = 32,
                        .pos_x = 12,
                        .pos_y = 12,
                        .padding = 0,
                        .gap = 0,
                        .radius = 6,
                        .border_width = 1,
                        .shadow_blur = 0,
                        .shadow_offset_y = 0,
                        .fill_rgba = .{ 0.2, 0.2, 0.25, 1.0 },
                        .border_rgba = .{ 0.4, 0.4, 0.5, 1.0 },
                        .shadow_rgba = .{ 0, 0, 0, 0 },
                        .dir = 0,
                        .align_items = 0,
                        .position_mode = 0,
                        .role = 5,
                        .flags = protocol.Command.FLAG_FOCUSABLE,
                        .label_len = 0,
                        .label = @splat(0),
                    } },
                },
                3 => .{
                    // Cross-client forward_input to random surface
                    .header = .{ .opcode = @backingInt(protocol.Opcode.forward_input), .seq = seq },
                    .payload = .{ .forward_input = .{
                        .surface_id = 1 + rng.uintLessThan(u32, 6),
                        .input_kind = @backingInt(protocol.InputKind.pointer_down),
                        .x = 50.0,
                        .y = 50.0,
                    } },
                },
                4 => .{
                    // Cross-client invoke_node
                    .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = seq },
                    .payload = .{ .invoke_node = .{
                        .node_id = 100 + (1 + rng.uintLessThan(u32, 6)) * 10 + 1,
                        .action = @backingInt(protocol.ActionKind.toggle),
                    } },
                },
                5 => .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.query_tree), .seq = seq },
                    .payload = .{ .query_tree = .{ .max_results = 4 } },
                },
                6 => .{
                    // Multi-client replay_seek (rejected with err when client_count > 1)
                    .header = .{ .opcode = @backingInt(protocol.Opcode.replay_seek), .seq = seq },
                    .payload = .{ .replay_seek = .{ .target_len = 0 } },
                },
                else => .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.tile_surfaces), .seq = seq },
                    .payload = .{ .tile_surfaces = .{
                        .mode = rng.uintLessThan(u8, 4),
                        .padding = 8.0,
                        .gap = 8.0,
                        .master_ratio = 0.55,
                    } },
                },
            };
            cmd.finalize();
            const raw = cmd.toBytes();

            // Feed in fragmented chunks (e.g., 37 bytes + 91 bytes) to stress stream reassembly.
            const split = 1 + rng.uintLessThan(usize, 127);
            _ = srv.pump.feedBytes(cid, raw[0..split], now_ns) catch {};
            _ = try srv.processEvents();
            srv.assertInvariants();

            _ = srv.pump.feedBytes(cid, raw[split..128], now_ns + 1) catch {};
            _ = try srv.processEvents();
        }

        // Periodically drain responses across active connections and verify every 128-byte frame.
        if (step % 3 == 0) {
            for (&sim_conns) |*maybe_c| {
                const c = maybe_c.* orelse continue;
                const n = srv.pump.drainBytes(c, &drain_all_buf);
                try std.testing.expectEqual(@as(usize, 0), n % 128);
                var off: usize = 0;
                while (off < n) : (off += 128) {
                    const resp = try protocol.Response.fromBytes(@ptrCast(drain_all_buf[off .. off + 128]));
                    _ = try resp.verify();
                }
            }
            _ = try srv.processEvents();
        }

        srv.assertInvariants();
    }
}

test "etch plain-tcp server and client enforce loopback-only bind and connect policy" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const comp = try gpa.create(etch_mod.EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(800, 600);

    // Valid loopback addresses: 127.0.0.1, 127.0.1.1, ::1, and ::ffff:127.0.0.1.
    try std.testing.expect(EtchServer.isLoopbackAddress(.{ .ip4 = net.Ip4Address.loopback(0) }));
    try std.testing.expect(EtchServer.isLoopbackAddress(.{ .ip4 = .{ .bytes = .{ 127, 0, 1, 1 }, .port = 9000 } }));
    try std.testing.expect(EtchServer.isLoopbackAddress(.{ .ip6 = net.Ip6Address.loopback(0) }));
    try std.testing.expect(EtchServer.isLoopbackAddress(.{ .ip6 = net.Ip6Address.fromIp4(net.Ip4Address.loopback(9000)) }));

    // Rejected non-loopback or non-host addresses: 0.0.0.0, ::, 127.0.0.0, 127.255.255.255, LAN/WAN, ::ffff:0.0.0.0, scoped ::1.
    const bad_addrs = [_]net.IpAddress{
        .{ .ip4 = net.Ip4Address.unspecified(9000) },
        .{ .ip6 = net.Ip6Address.unspecified(9000) },
        .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 0 }, .port = 9000 } },
        .{ .ip4 = .{ .bytes = .{ 127, 255, 255, 255 }, .port = 9000 } },
        .{ .ip4 = .{ .bytes = .{ 192, 168, 1, 10 }, .port = 9000 } },
        .{ .ip4 = .{ .bytes = .{ 10, 0, 0, 1 }, .port = 9000 } },
        .{ .ip6 = net.Ip6Address.fromIp4(.{ .bytes = .{ 192, 168, 1, 10 }, .port = 9000 }) },
        .{ .ip6 = .{
            .bytes = net.Ip6Address.loopback(0).bytes,
            .port = 9000,
            .interface = .{ .index = 1 },
        } },
    };

    for (bad_addrs) |addr| {
        try std.testing.expect(!EtchServer.isLoopbackAddress(addr));
        try std.testing.expectError(error.NonLoopbackPlaintextRefused, EtchServer.listenTcp(io, comp, addr));
        try std.testing.expectError(error.NonLoopbackPlaintextRefused, EtchClient.connectTcp(io, addr));
    }

    // Verify EtchServer.acceptOne and serveStream also reject caller-constructed non-loopback sockets.
    var fake_srv: EtchServer = undefined;
    fake_srv.compositor = comp;
    fake_srv.server.socket.address = .{ .ip4 = net.Ip4Address.unspecified(9000) };
    fake_srv.server.options = if (builtin.os.tag == .windows)
        .{ .mode = .stream, .protocol = null }
    else if (@TypeOf(@as(net.Server, undefined).options) == void) {} else .{};
    try std.testing.expectError(error.NonLoopbackPlaintextRefused, fake_srv.acceptOne(io));

    var fake_stream: net.Stream = undefined;
    fake_stream.socket.address = .{ .ip4 = .{ .bytes = .{ 192, 168, 1, 20 }, .port = 9000 } };
    try std.testing.expectError(error.NonLoopbackPlaintextRefused, fake_srv.serveStream(io, fake_stream));

    // Verify EtchPumpServer.bindListener and stepPoll reject non-loopback listeners.
    try std.testing.expectError(
        error.NonLoopbackPlaintextRefused,
        EtchPumpServer.bindListener(io, .{ .ip_v4 = .{ 0, 0, 0, 0 }, .port = 9000 }, 8),
    );
    try std.testing.expectError(
        error.NonLoopbackPlaintextRefused,
        EtchPumpServer.bindListener(io, .{ .ip_v4 = .{ 192, 168, 1, 10 }, .port = 9000 }, 8),
    );

    if (comptime builtin.os.tag != .windows) {
        const pump_srv = try gpa.create(EtchPumpServer);
        defer gpa.destroy(pump_srv);
        pump_srv.* = EtchPumpServer.init(comp, .{ .idle_timeout_ns = 1_000_000_000 });
        defer pump_srv.deinit();

        var forged_listener = core_io.os_driver.TcpListener.fromInheritedFd(
            -1,
            .{ .ip_v4 = .{ 0, 0, 0, 0 }, .port = 9000 },
        );
        try std.testing.expect(!EtchPumpServer.isLoopbackListener(&forged_listener));
        try std.testing.expectError(
            error.NonLoopbackPlaintextRefused,
            pump_srv.stepPoll(io, &forged_listener, 0, 1_000),
        );

        // Verify bypassing EtchPumpServer.stepPoll via direct pump_srv.pump.stepPoll is rejected
        // and closed by processEvents().
        var wildcard_listener = try core_io.os_driver.TcpListener.bind(
            io,
            .{ .ip_v4 = .{ 0, 0, 0, 0 }, .port = 0 },
            8,
        );
        defer wildcard_listener.close(io);
        var raw_client = try core_io.os_driver.TcpStream.connect(
            io,
            .{ .ip_v4 = .{ 127, 0, 0, 1 }, .port = wildcard_listener.bound_addr.port },
        );
        defer raw_client.close(io);
        pump_srv.pump.stepPoll(io, &wildcard_listener, 20, 1_500);
        try std.testing.expectError(error.NonLoopbackPlaintextRefused, pump_srv.processEvents());
        try std.testing.expectEqual(@as(u32, 0), pump_srv.pump.activeCount());
        try std.testing.expectEqual(@as(u32, 0), pump_srv.hub.client_count);

        var lo_listener = try EtchPumpServer.bindLoopbackListener(io, 0, 8);
        defer lo_listener.close(io);
        try std.testing.expect(EtchPumpServer.isLoopbackListener(&lo_listener));
        _ = try pump_srv.stepPoll(io, &lo_listener, 0, 2_000);

        // A peer that hangs up frees its hub slot long before the 1 s idle timeout.
        var peer = try core_io.os_driver.TcpStream.connect(io, lo_listener.bound_addr);
        var peer_open = true;
        defer if (peer_open) peer.close(io);
        for (0..50) |_| {
            if (pump_srv.hub.client_count == 1) break;
            _ = try pump_srv.stepPoll(io, &lo_listener, 20, 3_000);
        }
        try std.testing.expectEqual(@as(u32, 1), pump_srv.hub.client_count);
        peer.close(io);
        peer_open = false;
        for (0..50) |_| {
            if (pump_srv.hub.client_count == 0) break;
            _ = try pump_srv.stepPoll(io, &lo_listener, 20, 4_000);
        }
        try std.testing.expectEqual(@as(u32, 0), pump_srv.hub.client_count);
        try std.testing.expectEqual(@as(u32, 0), pump_srv.pump.activeCount());
        pump_srv.assertInvariants();
    }
}

test "EtchV2Host native push routes complete WebSocket packets without a TCP pump" {
    const Bridge = @import("etch_v2_bridge.zig").MobileReviewBridge;
    const v2 = @import("etch_v2.zig");
    const a = std.testing.allocator;
    const compositor = try a.create(etch_mod.EtchCompositor);
    defer a.destroy(compositor);
    compositor.initInPlace(320, 240);
    const hub = try a.create(transport.EtchHub);
    defer a.destroy(hub);
    hub.* = transport.EtchHub.init(compositor);
    const fast = try hub.connect();
    const slow = try hub.connect();
    const source = try a.create(Bridge);
    defer a.destroy(source);
    try source.initInPlace(10, .{});
    const pixels = try a.alloc(u8, 128 * 128 * 4);
    defer a.free(pixels);
    @memset(pixels, 0x7a);
    const raw = try a.alloc(u8, pixels.len + 96);
    defer a.free(raw);
    const storage = try a.alloc(u8, raw.len);
    defer a.free(storage);
    const out = try a.alloc(u8, raw.len + 10);
    defer a.free(out);
    var host = try EtchV2Host.init(hub, &source.surface, storage);
    try host.subscribe(fast);
    try std.testing.expectError(error.NotSubscribed, EtchWsBridge.drainV2Frame(&host, slow, out));
    try host.subscribe(slow);
    for ([_]u16{ 1, 16, 128 }) |side| {
        const stride: u32 = @as(u32, side) * 4;
        const packet = try source.encodeMediaFramePacket(.{
            .width = side,
            .height = side,
            .stride_bytes = stride,
        }, pixels[0 .. stride * side], false, raw);
        try host.publish(packet);
        try std.testing.expectError(error.OverlappingBuffers, EtchWsBridge.drainV2Frame(&host, fast, storage));
        try std.testing.expectError(error.BufferTooSmall, EtchWsBridge.drainV2Frame(&host, fast, out[0..packet.len]));
        const delivery = (try EtchWsBridge.drainV2Frame(&host, fast, out)).?;
        const hdr = try realtime.parseFrameHeader(delivery.bytes, false);
        try std.testing.expect(hdr.fin and hdr.opcode == .binary and !hdr.masked);
        try std.testing.expectEqual(packet.len, hdr.payload_len);
        const payload = delivery.bytes[hdr.header_len..];
        try std.testing.expectEqualSlices(u8, packet, payload);
        const mux = try v2.MultiplexHeader.fromBytes(payload[0..64], payload[64..]);
        try std.testing.expectEqual(delivery.header.seq, mux.seq);
        try std.testing.expect(try EtchWsBridge.drainV2Frame(&host, fast, out) == null);
    }
    const last = (try EtchWsBridge.drainV2Frame(&host, slow, out)).?;
    try std.testing.expectEqual(2, last.coalesced);
    transport.disconnectWithFanouts(hub, slow, &.{&host});
    try std.testing.expectError(error.ClientNotFound, EtchWsBridge.drainV2Frame(&host, slow, out));
}
