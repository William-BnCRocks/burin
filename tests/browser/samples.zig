//! Pictures and fonts for the browser tests, made when they run, and a reader for screenshots.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const flate = std.compress.flate;

pub const Rgb = [3]u8;

pub const Image = struct {
    width: usize,
    height: usize,
    pixels: []Rgb,

    pub fn solid(arena: Allocator, width: usize, height: usize, color: Rgb) !Image {
        const pixels = try arena.alloc(Rgb, width * height);
        @memset(pixels, color);
        return .{ .width = width, .height = height, .pixels = pixels };
    }

    pub fn at(self: Image, x: usize, y: usize) Rgb {
        return self.pixels[y * self.width + x];
    }

    pub fn fill(self: Image, x: usize, y: usize, width: usize, height: usize, color: Rgb) void {
        for (y..y + height) |row| @memset(self.pixels[row * self.width + x ..][0..width], color);
    }
};

/// A lossless WebP. Every channel gets a prefix code in which each byte takes
/// eight bits, so the colors come out exactly and the file is not compressed.
pub fn webp(arena: Allocator, image: Image) ![]const u8 {
    var bits: Bits = .{ .gpa = arena };
    try bits.put(0x2f, 8);
    try bits.put(@intCast(image.width - 1), 14);
    try bits.put(@intCast(image.height - 1), 14);
    // No alpha, version 0, no transform, no color cache and one group of codes.
    try bits.put(0, 1 + 3 + 1 + 1 + 1);
    for ([_]usize{ 256 + 24, 256, 256 }) |count| {
        // The lengths of the code use a code of their own: 0 for "unused" and 1 for "eight bits".
        try bits.put(0, 1);
        const order = [_]u8{ 17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8 };
        try bits.put(order.len - 4, 4);
        for (order) |length| try bits.put(@intFromBool(length == 0 or length == 8), 3);
        try bits.put(0, 1);
        for (0..count) |symbol| try bits.put(@intFromBool(symbol < 256), 1);
    }
    // Alpha and distance have a single symbol each, which takes no bits.
    try bits.put(1 | 1 << 2 | 255 << 3, 11);
    try bits.put(1, 4);
    for (image.pixels) |pixel| for ([_]usize{ 1, 0, 2 }) |channel| try bits.put(@bitReverse(pixel[channel]), 8);
    const data = try bits.finish();

    const padded = std.mem.alignForward(usize, data.len, 2);
    const file = try arena.alloc(u8, 20 + padded);
    file[file.len - 1] = 0;
    @memcpy(file[0..4], "RIFF");
    std.mem.writeInt(u32, file[4..8], @intCast(12 + padded), .little);
    @memcpy(file[8..16], "WEBPVP8L");
    std.mem.writeInt(u32, file[16..20], @intCast(data.len), .little);
    @memcpy(file[20..][0..data.len], data);
    return file;
}

/// The lowest bit first.
const Bits = struct {
    gpa: Allocator,
    bytes: std.ArrayList(u8) = .empty,
    pending: u32 = 0,
    count: u5 = 0,

    fn put(self: *Bits, value: u16, count: u5) !void {
        self.pending |= @as(u32, value) << self.count;
        self.count += count;
        while (self.count >= 8) : (self.count -= 8) {
            try self.bytes.append(self.gpa, @truncate(self.pending));
            self.pending >>= 8;
        }
    }

    fn finish(self: *Bits) ![]const u8 {
        if (self.count > 0) try self.bytes.append(self.gpa, @truncate(self.pending));
        return self.bytes.items;
    }
};

const png_signature = "\x89PNG\r\n\x1a\n";

/// A PNG of one color.
pub fn png(arena: Allocator, width: u32, height: u32, color: Rgb) ![]const u8 {
    // One color in the palette, so every pixel is a zero bit and every row starts with filter 0.
    const rows = try arena.alloc(u8, (1 + (width + 7) / 8) * height);
    @memset(rows, 0);
    var data: Io.Writer.Allocating = .init(arena);
    try data.writer.writeAll("\x78\x01");
    var rest: []const u8 = rows;
    while (true) {
        const block = rest[0..@min(rest.len, 0xffff)];
        rest = rest[block.len..];
        try data.writer.writeByte(@intFromBool(rest.len == 0));
        try data.writer.writeInt(u16, @intCast(block.len), .little);
        try data.writer.writeInt(u16, ~@as(u16, @intCast(block.len)), .little);
        try data.writer.writeAll(block);
        if (rest.len == 0) break;
    }
    try data.writer.writeInt(u32, std.hash.Adler32.hash(rows), .big);

    var header: [13]u8 = @splat(0);
    std.mem.writeInt(u32, header[0..4], width, .big);
    std.mem.writeInt(u32, header[4..8], height, .big);
    header[8] = 1;
    header[9] = 3;
    var out: Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll(png_signature);
    for ([_]struct { *const [4]u8, []const u8 }{ .{ "IHDR", &header }, .{ "PLTE", &color }, .{ "IDAT", data.written() }, .{ "IEND", "" } }) |chunk| {
        const kind, const body = chunk;
        try out.writer.writeInt(u32, @intCast(body.len), .big);
        try out.writer.writeAll(kind);
        try out.writer.writeAll(body);
        var crc: std.hash.Crc32 = .init();
        crc.update(kind);
        crc.update(body);
        try out.writer.writeInt(u32, crc.final(), .big);
    }
    return out.written();
}

/// Reads what Chromium writes: eight bits for each channel, and no interlacing.
pub fn readPng(arena: Allocator, bytes: []const u8) !Image {
    if (!std.mem.startsWith(u8, bytes, png_signature)) return error.InvalidPng;
    var rest = bytes[png_signature.len..];
    var width: usize = 0;
    var height: usize = 0;
    var channels: usize = 0;
    var data: std.ArrayList(u8) = .empty;
    while (rest.len >= 12) {
        const len = std.mem.readInt(u32, rest[0..4], .big);
        if (rest.len < 12 + len) return error.InvalidPng;
        const kind = rest[4..8];
        const body = rest[8..][0..len];
        rest = rest[12 + len ..];
        if (std.mem.eql(u8, kind, "IDAT")) try data.appendSlice(arena, body);
        if (std.mem.eql(u8, kind, "IHDR")) {
            if (len != 13 or body[8] != 8 or body[12] != 0) return error.UnsupportedPng;
            width = std.mem.readInt(u32, body[0..4], .big);
            height = std.mem.readInt(u32, body[4..8], .big);
            channels = switch (body[9]) {
                2 => 3,
                6 => 4,
                else => return error.UnsupportedPng,
            };
        }
    }
    if (channels == 0) return error.InvalidPng;
    const stride = width * channels;
    const rows = try arena.alloc(u8, (1 + stride) * height);
    var input: Io.Reader = .fixed(data.items);
    var inflate: flate.Decompress = .init(&input, .zlib, try arena.alloc(u8, flate.max_window_len));
    try inflate.reader.readSliceAll(rows);

    const pixels = try arena.alloc(Rgb, width * height);
    var above = try arena.alloc(u8, stride);
    @memset(above, 0);
    for (0..height) |y| {
        const line = rows[y * (1 + stride) ..][0 .. 1 + stride];
        const row = line[1..];
        for (row, 0..) |*byte, x| {
            const left: i16 = if (x < channels) 0 else row[x - channels];
            const up: i16 = above[x];
            const corner: i16 = if (x < channels) 0 else above[x - channels];
            const guess: i16 = switch (line[0]) {
                0 => 0,
                1 => left,
                2 => up,
                3 => @divFloor(left + up, 2),
                4 => paeth(left, up, corner),
                else => return error.InvalidPng,
            };
            byte.* +%= @intCast(guess);
        }
        for (0..width) |x| pixels[y * width + x] = row[x * channels ..][0..3].*;
        above = row;
    }
    return .{ .width = width, .height = height, .pixels = pixels };
}

fn paeth(left: i16, up: i16, corner: i16) i16 {
    const near_left = @abs(up - corner);
    const near_up = @abs(left - corner);
    const near_corner = @abs(left + up - 2 * corner);
    if (near_left <= near_up and near_left <= near_corner) return left;
    return if (near_up <= near_corner) up else corner;
}

/// The first of these DejaVu fonts that the system or the user has, in any directory for fonts.
pub fn dejavu(init: std.process.Init, names: []const []const u8) ![]u8 {
    const arena = init.arena.allocator();
    const home = init.environ_map.get("HOME") orelse "";
    const roots = [_][]const u8{ "/usr/share/fonts", "/usr/local/share/fonts", try std.mem.concat(arena, u8, &.{ home, "/.local/share/fonts" }) };
    for (names) |name| for (roots) |root| {
        var dir = Io.Dir.cwd().openDir(init.io, root, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.AccessDenied => continue,
            else => return err,
        };
        defer dir.close(init.io);
        var walker = try dir.walk(arena);
        defer walker.deinit();
        while (try walker.next(init.io)) |entry| if (entry.kind != .directory and std.mem.eql(u8, entry.basename, name)) {
            return dir.readFileAlloc(init.io, entry.path, arena, .limited(16 << 20));
        };
    };
    std.debug.print("found no DejaVu font named {s}\n", .{names[0]});
    return error.FileNotFound;
}

/// A TrueType font as WOFF2, with glyphs that advance `widening` times as far.
pub fn woff2(arena: Allocator, ttf: []u8, widening: u16) ![]const u8 {
    const Table = struct { tag: [4]u8, data: []u8 };
    const count = std.mem.readInt(u16, ttf[4..6], .big);
    var tables: std.ArrayList(Table) = .empty;
    for (0..count) |index| {
        const record = ttf[12 + 16 * index ..][0..16];
        const offset = std.mem.readInt(u32, record[8..12], .big);
        const table: Table = .{ .tag = record[0..4].*, .data = ttf[offset..][0..std.mem.readInt(u32, record[12..16], .big)] };
        // The places of the glyphs have to come right after the glyphs.
        const place = if (!std.mem.eql(u8, &table.tag, "loca")) tables.items.len else for (tables.items, 1..) |own, after| {
            if (std.mem.eql(u8, &own.tag, "glyf")) break after;
        } else return error.UnsupportedFont;
        try tables.insert(arena, place, table);
    }
    if (widening != 1) {
        const hhea = for (tables.items) |own| {
            if (std.mem.eql(u8, &own.tag, "hhea")) break own.data;
        } else return error.UnsupportedFont;
        const hmtx = for (tables.items) |own| {
            if (std.mem.eql(u8, &own.tag, "hmtx")) break own.data;
        } else return error.UnsupportedFont;
        for (0..std.mem.readInt(u16, hhea[34..36], .big)) |index| widen(hmtx[4 * index ..][0..2], widening);
        widen(hhea[10..12], widening);
    }

    var directory: Io.Writer.Allocating = .init(arena);
    var data: std.ArrayList(u8) = .empty;
    var sfnt_size: usize = 12 + 16 * tables.items.len;
    for (tables.items) |table| {
        const is_outline = std.mem.eql(u8, &table.tag, "glyf") or std.mem.eql(u8, &table.tag, "loca");
        // The tag follows. For outlines version 3 means that they are as in TrueType.
        try directory.writer.writeByte(if (is_outline) 0xff else 0x3f);
        try directory.writer.writeAll(&table.tag);
        var shift: u5 = 28;
        while (shift > 0 and table.data.len >> shift == 0) shift -= 7;
        while (true) : (shift -= 7) {
            const digit: u8 = @as(u7, @truncate(table.data.len >> shift));
            try directory.writer.writeByte(digit | @as(u8, if (shift > 0) 0x80 else 0));
            if (shift == 0) break;
        }
        try data.appendSlice(arena, table.data);
        sfnt_size += std.mem.alignForward(usize, table.data.len, 4);
    }
    const compressed = try storedBrotli(arena, data.items);

    var out: Io.Writer.Allocating = .init(arena);
    const size = std.mem.alignForward(usize, 48 + directory.written().len + compressed.len, 4);
    try out.writer.writeAll("wOF2");
    try out.writer.writeAll(ttf[0..4]);
    try out.writer.writeInt(u32, @intCast(size), .big);
    try out.writer.writeInt(u16, count, .big);
    try out.writer.writeInt(u16, 0, .big);
    try out.writer.writeInt(u32, @intCast(sfnt_size), .big);
    try out.writer.writeInt(u32, @intCast(compressed.len), .big);
    // A version, and neither metadata nor private data.
    try out.writer.writeInt(u32, 1 << 16, .big);
    try out.writer.splatByteAll(0, 20);
    try out.writer.writeAll(directory.written());
    try out.writer.writeAll(compressed);
    try out.writer.splatByteAll(0, size - out.written().len);
    return out.written();
}

fn widen(advance: *[2]u8, by: u16) void {
    std.mem.writeInt(u16, advance, std.mem.readInt(u16, advance, .big) *| by, .big);
}

/// Brotli that only copies.
fn storedBrotli(arena: Allocator, data: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = data;
    // The stream starts with one more bit, which asks for a window of 64 KiB.
    var lead: u5 = 1;
    while (rest.len > 0) : (lead = 0) {
        const block = rest[0..@min(rest.len, 1 << 16)];
        rest = rest[block.len..];
        // Not the last block, a length in four digits, and the mark for plain bytes.
        const header = (@as(u24, @intCast(block.len - 1)) << 3 | 1 << 19) << lead;
        try out.appendSlice(arena, &.{ @truncate(header), @truncate(header >> 8), @truncate(header >> 16) });
        try out.appendSlice(arena, block);
    }
    try out.append(arena, 0b11);
    return out.items;
}
