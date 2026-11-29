const std = @import("std");
const kernel_mod = @import("kernel.zig");
const protocol = @import("protocol.zig");
const instance = @import("instance.zig");
const cpu_raster = @import("cpu_raster.zig");
const theme = @import("theme.zig");

/// Stable C-ABI handle for embedding Burin inside thin native OS shells
/// (macOS Metal/Cocoa, Win32, Wayland, or external language hosts).
pub const BurinHandle = opaque {};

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
    if (width == 0 or height == 0) return 0;
    const k: *kernel_mod.Kernel = @ptrCast(@alignCast(h));
    const byte_len: usize = @as(usize, width) * @as(usize, height) * 4;
    var fb = cpu_raster.Framebuffer.init(width, height, out_rgba[0..byte_len]);
    cpu_raster.rasterize(&fb, k.drawList(), theme.DARK.bg);
    return fb.hash64();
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
