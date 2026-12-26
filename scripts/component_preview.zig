//! Packs a portable site into a ZIP file. The same files give the same bytes.
//! Arguments: the site, the entry point of the app, and the ZIP file.

const std = @import("std");
const Io = std.Io;
const flate = std.compress.flate;
const zip = std.zip;

const File = struct {
    name: []const u8,
    data: []const u8,

    fn lessThan(_: void, a: File, b: File) bool {
        return std.mem.lessThan(u8, a.name, b.name);
    }
};

/// 1 January 1980, the first day that the format can say.
const first_day: u16 = 1 << 5 | 1;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) return error.InvalidArguments;
    const cwd = Io.Dir.cwd();
    var files: std.ArrayList(File) = .empty;
    var site = try cwd.openDir(init.io, args[1], .{ .iterate = true });
    defer site.close(init.io);
    var walker = try site.walk(arena);
    while (try walker.next(init.io)) |entry| if (entry.kind == .file) {
        const name = try arena.dupe(u8, entry.path);
        std.mem.replaceScalar(u8, name, '\\', '/');
        try files.append(arena, .{ .name = name, .data = try site.readFileAlloc(init.io, entry.path, arena, .unlimited) });
    };
    try files.append(arena, .{
        .name = try std.mem.concat(arena, u8, &.{ "source/", std.fs.path.basename(args[2]) }),
        .data = try cwd.readFileAlloc(init.io, args[2], arena, .unlimited),
    });
    std.mem.sort(File, files.items, {}, File.lessThan);
    var first: ?[]const u8 = null;
    for (files.items) |file| {
        if (!std.mem.endsWith(u8, file.name, ".html")) continue;
        if (first == null or std.mem.eql(u8, file.name, "index.html")) first = file.name;
    }
    try files.append(arena, .{ .name = "README.txt", .data = try std.fmt.allocPrint(arena,
        \\Extract the full archive. Open {0s} for static HTML and CSS.
        \\To use live client Wasm, serve this directory with a static HTTP server
        \\that sends .wasm files as application/wasm, and visit /{0s} there.
        \\This is a preview. Form actions may require an application server.
        \\source/ contains the entry point only. Imported files are not included.
        \\
    , .{first orelse return error.NoPages}) });
    std.mem.sort(File, files.items, {}, File.lessThan);
    try cwd.writeFile(init.io, .{ .sub_path = args[3], .data = try pack(arena, files.items) });
}

fn pack(arena: std.mem.Allocator, files: []const File) ![]const u8 {
    var out: Io.Writer.Allocating = try .initCapacity(arena, 1 << 16);
    var directory: Io.Writer.Allocating = .init(arena);
    const window = try arena.alloc(u8, flate.max_window_len);
    for (files) |file| {
        var data: Io.Writer.Allocating = try .initCapacity(arena, 4096);
        var deflate: flate.Compress = try .init(&data.writer, window, .raw, .default);
        try deflate.writer.writeAll(file.data);
        try deflate.finish();
        const is_ascii = for (file.name) |byte| {
            if (!std.ascii.isAscii(byte)) break false;
        } else true;
        // Bit 11 says that the name is UTF-8.
        const flags: u16 = if (is_ascii) 0 else 1 << 11;
        const crc = std.hash.Crc32.hash(file.data);
        const offset: u32 = @intCast(out.written().len);
        try out.writer.writeStruct(zip.LocalFileHeader{
            .signature = zip.local_file_header_sig,
            .version_needed_to_extract = 20,
            .flags = @bitCast(flags),
            .compression_method = .deflate,
            .last_modification_time = 0,
            .last_modification_date = first_day,
            .crc32 = crc,
            .compressed_size = @intCast(data.written().len),
            .uncompressed_size = @intCast(file.data.len),
            .filename_len = @intCast(file.name.len),
            .extra_len = 0,
        }, .little);
        try out.writer.writeAll(file.name);
        try out.writer.writeAll(data.written());
        try directory.writer.writeStruct(zip.CentralDirectoryFileHeader{
            .signature = zip.central_file_header_sig,
            // Made on Unix, so that the permissions below count.
            .version_made_by = 3 << 8 | 20,
            .version_needed_to_extract = 20,
            .flags = @bitCast(flags),
            .compression_method = .deflate,
            .last_modification_time = 0,
            .last_modification_date = first_day,
            .crc32 = crc,
            .compressed_size = @intCast(data.written().len),
            .uncompressed_size = @intCast(file.data.len),
            .filename_len = @intCast(file.name.len),
            .extra_len = 0,
            .comment_len = 0,
            .disk_number = 0,
            .internal_file_attributes = 0,
            .external_file_attributes = 0o100644 << 16,
            .local_file_header_offset = offset,
        }, .little);
        try directory.writer.writeAll(file.name);
    }
    const start: u32 = @intCast(out.written().len);
    try out.writer.writeAll(directory.written());
    try out.writer.writeStruct(zip.EndRecord{
        .signature = zip.end_record_sig,
        .disk_number = 0,
        .central_directory_disk_number = 0,
        .record_count_disk = @intCast(files.len),
        .record_count_total = @intCast(files.len),
        .central_directory_size = @intCast(directory.written().len),
        .central_directory_offset = start,
        .comment_len = 0,
    }, .little);
    return out.written();
}
