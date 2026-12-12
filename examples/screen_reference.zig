const std = @import("std");
const burin = @import("burin");
const cpu = burin.cpu_raster;

/// Only for trusted, embedded encodePng fixtures (one IDAT, filter zero, RGBA8).
/// Normal application callers compare their own RGBA buffers directly.
pub fn read(alloc: std.mem.Allocator, png: []const u8, width: u32, height: u32) ![]u8 {
    if (png.len < 57 or !std.mem.eql(u8, png[0..16], "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR") or
        std.mem.readInt(u32, png[16..20], .big) != width or std.mem.readInt(u32, png[20..24], .big) != height or
        !std.mem.eql(u8, png[24..29], "\x08\x06\x00\x00\x00") or
        !std.mem.eql(u8, png[37..41], "IDAT") or std.mem.readInt(u32, png[33..37], .big) != png.len - 57 or
        !std.mem.eql(u8, png[png.len - 12 ..], "\x00\x00\x00\x00IEND\xae\x42\x60\x82"))
        return error.InvalidReference;
    if (std.hash.Crc32.hash(png[12..29]) != std.mem.readInt(u32, png[29..33], .big) or
        std.hash.Crc32.hash(png[37 .. png.len - 16]) != std.mem.readInt(u32, png[png.len - 16 ..][0..4], .big))
        return error.InvalidReference;
    var source = std.Io.Reader.fixed(png[41 .. png.len - 16]);
    const window = try alloc.alloc(u8, std.compress.flate.max_window_len);
    defer alloc.free(window);
    var stream = std.compress.flate.Decompress.init(&source, .zlib, window);
    const stride: usize = @as(usize, width) * 4;
    const pixels = try alloc.alloc(u8, stride * height);
    errdefer alloc.free(pixels);
    for (0..height) |y| {
        if (try stream.reader.takeByte() != 0) return error.InvalidReference;
        try stream.reader.readSliceAll(pixels[y * stride ..][0..stride]);
    }
    if (stream.reader.takeByte()) |_| return error.InvalidReference else |err| if (err != error.EndOfStream) return err;
    return pixels;
}

test "screen references round trip and reject mismatched or damaged files" {
    const alloc = std.testing.allocator;
    var pixels = [_]u8{ 18, 2, 3, 255, 4, 6, 19, 255 };
    const fb = cpu.Framebuffer.init(1, 2, &pixels);
    var bytes: [128]u8 = undefined;
    const png = try cpu.encodePng(&fb, &bytes);
    const decoded = try read(alloc, png, 1, 2);
    defer alloc.free(decoded);
    try std.testing.expectEqualSlices(u8, &pixels, decoded);
    try std.testing.expectError(error.InvalidReference, read(alloc, png, 2, 1));
    bytes[47] ^= 1;
    try std.testing.expectError(error.InvalidReference, read(alloc, png, 1, 2));
}
