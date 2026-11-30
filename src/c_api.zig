const std = @import("std");
const kernel_mod = @import("kernel.zig");
const etch_mod = @import("etch.zig");
const protocol = @import("protocol.zig");
const instance = @import("instance.zig");
const cpu_raster = @import("cpu_raster.zig");
const theme = @import("theme.zig");

/// Stable C-ABI handle for embedding Burin inside thin native OS shells
/// (macOS Metal/Cocoa, Win32, Wayland, or external language hosts).
pub const BurinHandle = opaque {};

/// Stable C-ABI handle for an Etch v1 semantic compositor session.
pub const EtchHandle = opaque {};

pub export fn burin_kernel_create(width: u32, height: u32) ?*BurinHandle {
    if (width == 0 or height == 0) return null;
    const k = std.heap.page_allocator.create(kernel_mod.Kernel) catch return null;
    k.initInPlace(width, height);
    return @ptrCast(k);
}

pub export fn burin_kernel_destroy(handle: ?*BurinHandle) void {
    const h = handle orelse return;
    const k: *kernel_mod.Kernel = @ptrCast(@alignCast(h));
    std.heap.page_allocator.destroy(k);
}

/// Ingests a single 128-byte binary command frame. Returns 0 on success, non-zero on error.
pub export fn burin_kernel_ingest(handle: ?*BurinHandle, cmd_bytes: [*]const u8) i32 {
    const h = handle orelse return -1;
    const k: *kernel_mod.Kernel = @ptrCast(@alignCast(h));
    const frame: *const [128]u8 = @ptrCast(cmd_bytes);
    const cmd = protocol.Command.fromBytes(frame) catch return -2;
    k.ingest(&cmd) catch return -3;
    return 0;
}

/// Advances the kernel clock by dt_ns nanoseconds and returns the emitted instance count.
pub export fn burin_kernel_step(handle: ?*BurinHandle, dt_ns: u64) u32 {
    const h = handle orelse return 0;
    const k: *kernel_mod.Kernel = @ptrCast(@alignCast(h));
    const summary = k.step(dt_ns);
    return summary.instance_count;
}

/// Returns a read-only pointer to the contiguous 128-byte Instance draw buffer.
pub export fn burin_kernel_draw_list_ptr(handle: ?*BurinHandle) ?[*]const instance.Instance {
    const h = handle orelse return null;
    const k: *kernel_mod.Kernel = @ptrCast(@alignCast(h));
    return &k.instances;
}

/// Rasterizes the current draw list into a caller-owned RGBA8 pixel buffer and returns its 64-bit hash.
pub export fn burin_kernel_rasterize_rgba(
    handle: ?*BurinHandle,
    out_rgba: [*]u8,
    width: u32,
    height: u32,
) u64 {
    const h = handle orelse return 0;
    if (width == 0 or height == 0 or width > cpu_raster.MAX_FB_DIM or height > cpu_raster.MAX_FB_DIM) return 0;
    const k: *kernel_mod.Kernel = @ptrCast(@alignCast(h));
    const byte_len: usize = @as(usize, width) * @as(usize, height) * 4;
    var fb = cpu_raster.Framebuffer.init(width, height, out_rgba[0..byte_len]);
    cpu_raster.rasterize(&fb, k.drawList(), theme.DARK.bg);
    return fb.hash64();
}

/// Rasterizes the current draw list into a caller-owned premultiplied BGRA8 pixel buffer
/// (`B, G, R, A` in memory, ready for Win32 DIBs / layered transparent windows) and returns its 64-bit hash.
pub export fn burin_kernel_rasterize_bgra_premul(
    handle: ?*BurinHandle,
    out_bgra: [*]u8,
    width: u32,
    height: u32,
    clear_a: f32,
) u64 {
    const h = handle orelse return 0;
    if (width == 0 or height == 0 or width > cpu_raster.MAX_FB_DIM or height > cpu_raster.MAX_FB_DIM) return 0;
    const k: *kernel_mod.Kernel = @ptrCast(@alignCast(h));
    const byte_len: usize = @as(usize, width) * @as(usize, height) * 4;
    var fb = cpu_raster.Framebuffer.init(width, height, out_bgra[0..byte_len]);
    const alpha = if (std.math.isFinite(clear_a)) std.math.clamp(clear_a, 0.0, 1.0) else 1.0;
    const clear: theme.Color = .{ theme.DARK.bg[0], theme.DARK.bg[1], theme.DARK.bg[2], alpha };
    cpu_raster.rasterize(&fb, k.drawList(), clear);
    fb.toBgraPremulInPlace();
    return fb.hash64();
}

pub export fn burin_etch_create(width: u32, height: u32) ?*EtchHandle {
    if (width == 0 or height == 0) return null;
    const c = std.heap.page_allocator.create(etch_mod.EtchCompositor) catch return null;
    c.initInPlace(width, height);
    return @ptrCast(c);
}

pub export fn burin_etch_destroy(handle: ?*EtchHandle) void {
    const h = handle orelse return;
    const c: *etch_mod.EtchCompositor = @ptrCast(@alignCast(h));
    std.heap.page_allocator.destroy(c);
}

/// Dispatches a 128-byte Etch wire command frame.
/// Returns >= 0 (number of emitted response frames, including `err` frames for
/// semantically rejected commands), -1 on null handle, -2 on decode/verify failure,
/// or -3 on outbox full.
pub export fn burin_etch_dispatch(handle: ?*EtchHandle, cmd_bytes: [*]const u8) i32 {
    const h = handle orelse return -1;
    const c: *etch_mod.EtchCompositor = @ptrCast(@alignCast(h));
    const frame: *const [128]u8 = @ptrCast(cmd_bytes);
    const count = c.dispatchBytes(frame) catch |err| switch (err) {
        error.RingFull => return -3,
        else => return -2,
    };
    return @intCast(count);
}

/// Pops the next 128-byte Etch wire response frame into out_bytes.
/// Returns 1 if a frame was popped, 0 if outbox is empty, -1 on null handle.
pub export fn burin_etch_pop_response(handle: ?*EtchHandle, out_bytes: [*]u8) i32 {
    const h = handle orelse return -1;
    const c: *etch_mod.EtchCompositor = @ptrCast(@alignCast(h));
    const resp = c.popResponse() orelse return 0;
    const bytes = resp.toBytes();
    @memcpy(out_bytes[0..128], &bytes);
    return 1;
}

/// Returns the deterministic 64-bit semantic state hash of the Etch compositor.
pub export fn burin_etch_state_hash(handle: ?*EtchHandle) u64 {
    const h = handle orelse return 0;
    const c: *etch_mod.EtchCompositor = @ptrCast(@alignCast(h));
    return c.stateHash64();
}

const FixedBufWriter = struct {
    buf: []u8,
    pos: usize = 0,

    pub fn writeAll(self: *FixedBufWriter, bytes: []const u8) error{NoSpaceLeft}!void {
        if (self.pos + bytes.len > self.buf.len) return error.NoSpaceLeft;
        @memcpy(self.buf[self.pos .. self.pos + bytes.len], bytes);
        self.pos += bytes.len;
    }

    pub fn writeByte(self: *FixedBufWriter, b: u8) error{NoSpaceLeft}!void {
        if (self.pos >= self.buf.len) return error.NoSpaceLeft;
        self.buf[self.pos] = b;
        self.pos += 1;
    }

    pub fn print(self: *FixedBufWriter, comptime fmt: []const u8, args: anytype) error{NoSpaceLeft}!void {
        const written = std.fmt.bufPrint(self.buf[self.pos..], fmt, args) catch return error.NoSpaceLeft;
        self.pos += written.len;
    }
};

/// Writes the Etch semantic JSON snapshot into out_buf[0..out_cap] and returns bytes written (0 on error).
pub export fn burin_etch_semantic_json(handle: ?*EtchHandle, out_buf: [*]u8, out_cap: u32) u32 {
    const h = handle orelse return 0;
    if (out_cap == 0) return 0;
    const c: *etch_mod.EtchCompositor = @ptrCast(@alignCast(h));
    var w: FixedBufWriter = .{ .buf = out_buf[0..out_cap] };
    c.writeSemanticJson(&w) catch return 0;
    return @intCast(w.pos);
}

test "c abi lifecycle ingests wire frame, steps, and rasterizes cleanly" {
    const h = burin_kernel_create(128, 96) orelse return error.TestUnexpectedResult;
    defer burin_kernel_destroy(h);

    var cmd: protocol.Command = .{
        .header = .{ .opcode = @intFromEnum(protocol.Opcode.set_viewport), .seq = 1 },
        .payload = .{ .viewport = .{ .width = 128, .height = 96, .scale_factor = 1.0 } },
    };
    cmd.finalize();
    const bytes = cmd.toBytes();
    try std.testing.expectEqual(@as(i32, 0), burin_kernel_ingest(h, &bytes));
    _ = burin_kernel_step(h, 8_333_333);

    var pixels: [128 * 96 * 4]u8 = undefined;
    const hash = burin_kernel_rasterize_rgba(h, &pixels, 128, 96);
    try std.testing.expect(hash != 0);
}

test "c abi etch lifecycle dispatches frames, pops responses, and exports semantic json" {
    const h = burin_etch_create(640, 480) orelse return error.TestUnexpectedResult;
    defer burin_etch_destroy(h);

    var title: [31]u8 = @splat(0);
    @memcpy(title[0..4], "main");
    var cmd: protocol.Command = .{
        .header = .{ .opcode = @intFromEnum(protocol.Opcode.create_surface), .seq = 1 },
        .payload = .{ .create_surface = .{
            .surface_id = 1,
            .root_node_id = 10,
            .bounds = .{ 0, 0, 640, 480 },
            .title_len = 4,
            .title = title,
        } },
    };
    cmd.finalize();
    const bytes = cmd.toBytes();
    try std.testing.expectEqual(@as(i32, 2), burin_etch_dispatch(h, &bytes));

    var resp_buf: [128]u8 = undefined;
    try std.testing.expectEqual(@as(i32, 1), burin_etch_pop_response(h, &resp_buf));
    const sinfo = try protocol.Response.fromBytes(&resp_buf);
    try std.testing.expectEqual(@intFromEnum(protocol.ResponseKind.surface_info), sinfo.header.kind);

    try std.testing.expectEqual(@as(i32, 1), burin_etch_pop_response(h, &resp_buf));
    const ack = try protocol.Response.fromBytes(&resp_buf);
    try std.testing.expectEqual(@intFromEnum(protocol.ResponseKind.ack), ack.header.kind);
    try std.testing.expectEqual(burin_etch_state_hash(h), ack.payload.ack.state_hash);
    try std.testing.expectEqual(@as(i32, 0), burin_etch_pop_response(h, &resp_buf));

    var json_buf: [1024]u8 = undefined;
    const n = burin_etch_semantic_json(h, &json_buf, json_buf.len);
    try std.testing.expect(n > 0);
    try std.testing.expect(std.mem.indexOf(u8, json_buf[0..n], "\"protocol\":\"etch\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_buf[0..n], "\"title\":\"main\"") != null);
}
