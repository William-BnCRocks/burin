//! Checks `shaders/mesh` against `src/mesh/shader.zig`, or rewrites it with `--sync`.

const std = @import("std");
const shader = @import("burin_mesh").shader;

const directory = "shaders/mesh";

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const io = init.io;
    var args = try init.minimal.args.iterateAllocator(alloc);
    _ = args.next();
    var sync = false;
    while (args.next()) |arg| {
        if (!std.mem.eql(u8, arg, "--sync")) return error.UnknownArgument;
        sync = true;
    }

    const cwd = std.Io.Dir.cwd();
    if (sync) try cwd.createDirPath(io, directory);
    var dir = try cwd.openDir(io, directory, .{ .iterate = true });
    defer dir.close(io);

    var stale: usize = 0;
    for (shader.files) |file| {
        if (sync) {
            try dir.writeFile(io, .{ .sub_path = file.name, .data = file.source });
            continue;
        }
        const saved = dir.readFileAlloc(io, file.name, alloc, .limited(64 * 1024)) catch |err| switch (err) {
            error.FileNotFound => "",
            else => return err,
        };
        if (std.mem.eql(u8, saved, file.source)) continue;
        std.debug.print("{s}/{s} differs from src/mesh/shader.zig\n", .{ directory, file.name });
        stale += 1;
    }
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        for (shader.files) |file| {
            if (std.mem.eql(u8, file.name, entry.name)) break;
        } else {
            std.debug.print("{s}/{s} is not a generated shader\n", .{ directory, entry.name });
            stale += 1;
        }
    }
    if (stale > 0) {
        std.debug.print("Run `zig build mesh-shaders -- --sync` to update {s}.\n", .{directory});
        std.process.exit(1);
    }
    std.debug.print("mesh-shaders: {d} files match\n", .{shader.files.len});
}
