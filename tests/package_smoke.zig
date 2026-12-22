//! Fetches this repository as a package, then builds a copy of the consumer
//! example against the fetched files. Path dependencies skip the manifest's
//! `paths` list, so only this check notices a missing or unwanted file.
//!
//! Usage: package-smoke <zig> <work directory> <consumer directory>, run from the repository.

const std = @import("std");
const Io = std.Io;

/// Never packed: caches, build output and Git data.
const skipped = [_][]const u8{ ".git", ".zig-cache", "zig-out", "zig-pkg", "out", "__pycache__" };
/// Files the package must not carry.
const unwanted = [_][]const u8{ "demo", "tests/mesh_fixture.zig", ".github", "non_zig_allow.zon" };
/// Files a mesh application needs.
const wanted = [_][]const u8{
    "build.zig",                          "src/root.zig",                         "src/mesh/root.zig",
    "hosts/web/burin_mesh.mjs",           "shaders/mesh/mesh.hlsl",               "tests/mesh_parity.mjs",
    "shaders/mesh/sky_fragment.330.glsl", "shaders/mesh/sky_fragment.es300.glsl", "LICENSE",
};

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const io = init.io;
    var args = try init.minimal.args.iterateAllocator(alloc);
    _ = args.next();
    const zig = args.next() orelse return error.MissingZig;
    const work_path = args.next() orelse return error.MissingWorkDirectory;
    const consumer_path = args.next() orelse return error.MissingConsumer;

    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, work_path);
    var work = try cwd.openDir(io, work_path, .{});
    defer work.close(io);
    try work.deleteTree(io, "consumer");

    var repo = try cwd.openDir(io, ".", .{ .iterate = true });
    defer repo.close(io);
    try pack(alloc, io, repo, work, "burin.tar");

    var source = try repo.openDir(io, consumer_path, .{ .iterate = true });
    defer source.close(io);
    try copyTree(alloc, io, source, work, "consumer");
    var consumer = try work.openDir(io, "consumer", .{});
    defer consumer.close(io);

    var environ = try init.environ_map.clone(alloc);
    // A blocked proxy makes any undeclared download fail.
    for ([_][]const u8{ "http_proxy", "https_proxy", "all_proxy", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY" }) |name| try environ.put(name, "http://127.0.0.1:9");
    try environ.put("ZIG_LOCAL_PKG_DIR", "zig-pkg");
    const fetched = try std.process.run(alloc, io, .{ .argv = &.{ zig, "fetch", "../burin.tar" }, .cwd = .{ .dir = consumer }, .environ_map = &environ });
    if (fetched.term != .exited or fetched.term.exited != 0) {
        std.debug.print("zig fetch failed\n{s}", .{fetched.stderr});
        return error.CommandFailed;
    }
    const hash = std.mem.trim(u8, fetched.stdout, " \r\n");

    // The fetched copy satisfies the hash, so nothing contacts this address.
    const manifest = try consumer.readFileAlloc(io, "build.zig.zon", alloc, .limited(64 * 1024));
    const path_line = ".path = \"../..\"";
    if (std.mem.count(u8, manifest, path_line) != 1) return error.UnexpectedConsumerManifest;
    const pinned = try std.mem.replaceOwned(u8, alloc, manifest, path_line, try std.fmt.allocPrint(alloc, ".url = \"https://burin.invalid/burin.tar\", .hash = \"{s}\"", .{hash}));
    try consumer.writeFile(io, .{ .sub_path = "build.zig.zon", .data = pinned });

    try run(io, &.{ zig, "build", "audit", "run", "--summary", "none" }, .{ .dir = consumer }, &environ);

    var package = try consumer.openDir(io, try std.fs.path.join(alloc, &.{ "zig-pkg", hash }), .{ .iterate = true });
    defer package.close(io);
    for (unwanted) |path| if (package.access(io, path, .{})) |_| {
        std.debug.print("the package contains {s}\n", .{path});
        return error.UnwantedFile;
    } else |err| if (err != error.FileNotFound) return err;
    for (wanted) |path| package.access(io, path, .{}) catch |err| {
        std.debug.print("the package lacks {s}\n", .{path});
        return err;
    };

    var files: usize = 0;
    var bytes: u64 = 0;
    var walker = try package.walk(alloc);
    while (try walker.next(io)) |entry| if (entry.kind == .file) {
        files += 1;
        bytes += (try package.statFile(io, entry.path, .{})).size;
    };
    std.debug.print("test-package: {s} has {d} files and {d} KiB\n", .{ hash, files, bytes / 1024 });
}

fn isSkipped(path: []const u8) bool {
    for (skipped) |name| if (std.mem.eql(u8, std.fs.path.basename(path), name)) return true;
    return false;
}

fn nextFile(walker: *Io.Dir.SelectiveWalker, io: Io) !?Io.Dir.Walker.Entry {
    while (try walker.next(io)) |entry| switch (entry.kind) {
        .directory => if (!isSkipped(entry.path)) try walker.enter(io, entry),
        .file => return entry,
        else => return error.UnsupportedEntry,
    };
    return null;
}

fn pack(alloc: std.mem.Allocator, io: Io, repo: Io.Dir, out_dir: Io.Dir, name: []const u8) !void {
    var file = try out_dir.createFile(io, name, .{});
    defer file.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var writer = file.writer(io, &buffer);
    var tar: std.tar.Writer = .{ .underlying_writer = &writer.interface };
    var walker = try repo.walkSelectively(alloc);
    defer walker.deinit();
    while (try nextFile(&walker, io)) |entry| {
        const path = try alloc.dupe(u8, entry.path);
        std.mem.replaceScalar(u8, path, '\\', '/');
        const data = try entry.dir.readFileAlloc(io, entry.basename, alloc, .limited(16 * 1024 * 1024));
        defer alloc.free(data);
        try tar.writeFileBytes(path, data, .{ .mode = 0o644 });
    }
    try tar.finishPedantically();
    try writer.interface.flush();
}

fn copyTree(alloc: std.mem.Allocator, io: Io, source: Io.Dir, dest: Io.Dir, prefix: []const u8) !void {
    var walker = try source.walkSelectively(alloc);
    defer walker.deinit();
    while (try nextFile(&walker, io)) |entry| {
        const path = try std.fs.path.join(alloc, &.{ prefix, entry.path });
        try dest.createDirPath(io, std.fs.path.dirname(path).?);
        try entry.dir.copyFile(entry.basename, dest, path, io, .{});
    }
}

fn run(io: Io, argv: []const []const u8, cwd: std.process.Child.Cwd, environ: *const std.process.Environ.Map) !void {
    var child = try std.process.spawn(io, .{ .argv = argv, .cwd = cwd, .environ_map = environ });
    const term = try child.wait(io);
    if (term == .exited and term.exited == 0) return;
    std.debug.print("{s} {s} failed\n", .{ argv[0], argv[1] });
    return error.CommandFailed;
}
