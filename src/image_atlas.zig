const std = @import("std");
const assert = std.debug.assert;

pub const IMG_ATLAS_W: u32 = 512;
pub const IMG_ATLAS_H: u32 = 512;
pub const MAX_IMAGES: u32 = 128;
pub const IMG_PADDING: u32 = 2;

pub const ImageEntry = struct {
    occupied: bool = false,
    content_hash: u64 = 0,
    x: u16 = 0,
    y: u16 = 0,
    w: u16 = 0,
    h: u16 = 0,
};

/// Static-capacity content-addressed RGBA8 shelf texture atlas.
/// Duplicate image uploads deduplicate by 64-bit FNV-1a content hash with zero heap allocations.
pub const ImageAtlas = struct {
    pixels: [IMG_ATLAS_W * IMG_ATLAS_H * 4]u8 = @splat(0),
    entries: [MAX_IMAGES]ImageEntry = @splat(.{}),
    entry_count: u32 = 0,
    shelf_x: u32 = IMG_PADDING,
    shelf_y: u32 = IMG_PADDING,
    shelf_h: u32 = 0,

    pub fn reset(self: *ImageAtlas) void {
        @memset(&self.pixels, 0);
        for (&self.entries) |*e| e.occupied = false;
        self.entry_count = 0;
        self.shelf_x = IMG_PADDING;
        self.shelf_y = IMG_PADDING;
        self.shelf_h = 0;
    }

    pub fn lookupByHash(self: *const ImageAtlas, hash: u64) ?*const ImageEntry {
        var i: u32 = 0;
        while (i < self.entry_count) : (i += 1) {
            if (self.entries[i].occupied and self.entries[i].content_hash == hash) {
                return &self.entries[i];
            }
        }
        return null;
    }

    pub fn uploadRgba(self: *ImageAtlas, width: u16, height: u16, rgba: []const u8) !*const ImageEntry {
        assert(width > 0 and height > 0);
        const expected: usize = @as(usize, width) * @as(usize, height) * 4;
        assert(rgba.len >= expected);

        const hash = hashBytes(rgba[0..expected]);
        if (self.lookupByHash(hash)) |existing| return existing;
        if (self.entry_count >= MAX_IMAGES) return error.ImageAtlasEntriesFull;

        if (self.shelf_x + width + IMG_PADDING > IMG_ATLAS_W) {
            self.shelf_x = IMG_PADDING;
            self.shelf_y += self.shelf_h + IMG_PADDING;
            self.shelf_h = 0;
        }
        if (self.shelf_y + height + IMG_PADDING > IMG_ATLAS_H) {
            return error.ImageAtlasPixelsFull;
        }

        const ax = self.shelf_x;
        const ay = self.shelf_y;
        self.shelf_x += width + IMG_PADDING;
        if (height > self.shelf_h) self.shelf_h = height;

        var row: u32 = 0;
        while (row < height) : (row += 1) {
            const dst_off: usize = (@as(usize, ay + row) * @as(usize, IMG_ATLAS_W) + @as(usize, ax)) * 4;
            const src_off: usize = @as(usize, row) * @as(usize, width) * 4;
            const row_bytes: usize = @as(usize, width) * 4;
            @memcpy(self.pixels[dst_off..][0..row_bytes], rgba[src_off..][0..row_bytes]);
        }

        const idx = self.entry_count;
        self.entries[idx] = .{
            .occupied = true,
            .content_hash = hash,
            .x = @intCast(ax),
            .y = @intCast(ay),
            .w = width,
            .h = height,
        };
        self.entry_count += 1;
        return &self.entries[idx];
    }
};

fn hashBytes(bytes: []const u8) u64 {
    var h: u64 = 14695981039346656037;
    for (bytes) |b| {
        h ^= b;
        h *%= 1099511628211;
    }
    return h;
}

test "image atlas deduplicates identical RGBA uploads by content hash" {
    const gpa = std.testing.allocator;
    const ia = try gpa.create(ImageAtlas);
    defer gpa.destroy(ia);
    ia.reset();

    var img_a: [16 * 16 * 4]u8 = @splat(0xAA);
    var img_b: [16 * 16 * 4]u8 = @splat(0x55);

    const e1 = try ia.uploadRgba(16, 16, &img_a);
    const e2 = try ia.uploadRgba(16, 16, &img_a);
    const e3 = try ia.uploadRgba(16, 16, &img_b);

    try std.testing.expectEqual(e1.x, e2.x);
    try std.testing.expectEqual(@as(u32, 2), ia.entry_count);
    try std.testing.expect(e3.x > e1.x);
}
