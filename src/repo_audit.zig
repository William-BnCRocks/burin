const std = @import("std");
const Io = std.Io;

const MAX_SCAN_DEPTH: usize = 4;
const MAX_SCAN_ENTRIES: usize = 512;
const MAX_FILE_BYTES: usize = 4 * 1024 * 1024;

pub const LineCounts = struct {
    non_test: usize = 0,
    test_lines: usize = 0,
};

pub const FileEntry = struct {
    path: []const u8,
    target: ?[]const u8,
    counts: LineCounts,
};

pub const BoundaryViolation = struct {
    path: []const u8,
    line: usize,
    rule: []const u8,
};

pub fn mapPathToTarget(rel_path: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, rel_path, "src/")) {
        const name = rel_path["src/".len..];
        if (std.mem.eql(u8, name, "kernel.zig") or
            std.mem.eql(u8, name, "protocol.zig") or
            std.mem.eql(u8, name, "spring.zig") or
            std.mem.eql(u8, name, "sim.zig") or
            std.mem.eql(u8, name, "event_inbox.zig") or
            std.mem.eql(u8, name, "transport.zig"))
        {
            return "zig build test-kernel";
        }
        if (std.mem.eql(u8, name, "layout.zig") or
            std.mem.eql(u8, name, "grid.zig") or
            std.mem.eql(u8, name, "dock.zig") or
            std.mem.eql(u8, name, "hit_test.zig") or
            std.mem.eql(u8, name, "spatial_grid.zig") or
            std.mem.eql(u8, name, "scroll.zig") or
            std.mem.eql(u8, name, "drag_drop.zig") or
            std.mem.eql(u8, name, "a11y.zig") or
            std.mem.eql(u8, name, "mobile.zig"))
        {
            return "zig build test-layout";
        }
        if (std.mem.eql(u8, name, "etch.zig") or
            std.mem.eql(u8, name, "etch_dom_patch.zig") or
            std.mem.eql(u8, name, "etch_v2.zig") or
            std.mem.eql(u8, name, "etch_server.zig") or
            std.mem.eql(u8, name, "etch_tests.zig"))
        {
            return "zig build test-etch";
        }
        if (std.mem.eql(u8, name, "cpu_raster.zig") or
            std.mem.eql(u8, name, "instance.zig") or
            std.mem.eql(u8, name, "damage.zig") or
            std.mem.eql(u8, name, "gpu.zig") or
            std.mem.eql(u8, name, "parity.zig") or
            std.mem.eql(u8, name, "image_atlas.zig") or
            std.mem.eql(u8, name, "svg_export.zig") or
            std.mem.eql(u8, name, "ui_verifier.zig") or
            std.mem.eql(u8, name, "shader_gen.zig") or
            std.mem.eql(u8, name, "wgsl_eval.zig"))
        {
            return "zig build test-raster";
        }
        if (std.mem.eql(u8, name, "atlas.zig") or
            std.mem.eql(u8, name, "ttf.zig") or
            std.mem.eql(u8, name, "vector_font.zig") or
            std.mem.eql(u8, name, "font_data.zig") or
            std.mem.eql(u8, name, "font_curves_a.zig") or
            std.mem.eql(u8, name, "font_curves_b.zig") or
            std.mem.eql(u8, name, "text_layout.zig") or
            std.mem.eql(u8, name, "input.zig") or
            std.mem.eql(u8, name, "virtual_list.zig") or
            std.mem.eql(u8, name, "syntax.zig") or
            std.mem.eql(u8, name, "diff_view.zig") or
            std.mem.eql(u8, name, "fuzzy.zig"))
        {
            return "zig build test-text";
        }
        if (std.mem.eql(u8, name, "kit.zig") or
            std.mem.eql(u8, name, "theme.zig") or
            std.mem.eql(u8, name, "chart.zig") or
            std.mem.eql(u8, name, "data_grid.zig") or
            std.mem.eql(u8, name, "flamegraph.zig") or
            std.mem.eql(u8, name, "minimap.zig") or
            std.mem.eql(u8, name, "node_graph.zig") or
            std.mem.eql(u8, name, "particles.zig") or
            std.mem.eql(u8, name, "popover.zig") or
            std.mem.eql(u8, name, "toast.zig") or
            std.mem.eql(u8, name, "anim_timeline.zig") or
            std.mem.eql(u8, name, "contracts.zig") or
            std.mem.eql(u8, name, "games3d.zig") or
            std.mem.eql(u8, name, "profiler.zig") or
            std.mem.eql(u8, name, "apps_classic.zig") or
            std.mem.eql(u8, name, "apps_etch.zig") or
            std.mem.eql(u8, name, "apps_studio.zig"))
        {
            return "zig build test-kit";
        }
        if (std.mem.eql(u8, name, "c_api.zig") or
            std.mem.eql(u8, name, "shell.zig") or
            std.mem.eql(u8, name, "platform.zig"))
        {
            return "zig build test-c-api";
        }
        if (std.mem.eql(u8, name, "wasm_api.zig") or
            std.mem.eql(u8, name, "wasm_bridge.zig"))
        {
            return "zig build test-wasm";
        }
        if (std.mem.eql(u8, name, "root.zig") or
            std.mem.eql(u8, name, "main.zig") or
            std.mem.eql(u8, name, "bench.zig"))
        {
            return "zig build test";
        }
        if (std.mem.eql(u8, name, "repo_audit.zig")) {
            return "zig build audit-boundaries";
        }
        return null;
    }
    if (std.mem.startsWith(u8, rel_path, "hosts/web/")) return "zig build test-web";
    if (std.mem.startsWith(u8, rel_path, "hosts/windows/")) return "zig build audit (win32-c11)";
    if (std.mem.startsWith(u8, rel_path, "hosts/ios/")) return "zig build lib -Dtarget=aarch64-ios-simulator";
    if (std.mem.startsWith(u8, rel_path, "hosts/macos/")) return "zig build lib (macos)";
    if (std.mem.startsWith(u8, rel_path, "hosts/linux/")) return "zig build lib (linux)";
    if (std.mem.startsWith(u8, rel_path, "hosts/android/")) return "zig build lib -Dtarget=aarch64-linux-android";
    if (std.mem.startsWith(u8, rel_path, "shaders/")) return "zig build shader-parity";
    if (std.mem.startsWith(u8, rel_path, "blueprints/")) return "zig build test-blueprints";
    return null;
}

fn isZigTestStart(trimmed: []const u8) bool {
    if (!std.mem.startsWith(u8, trimmed, "test")) return false;
    if (trimmed.len == 4) return true;
    const next = trimmed[4];
    return next == ' ' or next == '\t' or next == '{' or next == '"';
}

fn updateBraceDepthForLine(line: []const u8, depth: *usize) bool {
    var i: usize = 0;
    var in_string = false;
    var in_char = false;
    var saw_open = false;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (!in_string and !in_char and c == '/' and i + 1 < line.len and line[i + 1] == '/') {
            break;
        }
        if (in_string) {
            if (c == '\\' and i + 1 < line.len) {
                i += 1;
            } else if (c == '"') {
                in_string = false;
            }
            continue;
        }
        if (in_char) {
            if (c == '\\' and i + 1 < line.len) {
                i += 1;
            } else if (c == '\'') {
                in_char = false;
            }
            continue;
        }
        if (c == '"') {
            in_string = true;
        } else if (c == '\'') {
            in_char = true;
        } else if (c == '{') {
            depth.* += 1;
            saw_open = true;
        } else if (c == '}') {
            if (depth.* > 0) depth.* -= 1;
        }
    }
    return saw_open;
}

pub fn countLines(rel_path: []const u8, source: []const u8) LineCounts {
    const is_zig = std.mem.endsWith(u8, rel_path, ".zig");
    var counts: LineCounts = .{};
    var depth: usize = 0;
    var in_test_block = false;
    var waiting_test_brace = false;

    var it = std.mem.splitScalar(u8, source, '\n');
    while (it.next()) |raw_line| {
        if (source.len == 0) break;
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (!is_zig) {
            counts.non_test += 1;
            continue;
        }
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (!in_test_block and depth == 0 and isZigTestStart(trimmed)) {
            in_test_block = true;
            waiting_test_brace = true;
        }

        if (in_test_block) {
            counts.test_lines += 1;
        } else {
            counts.non_test += 1;
        }

        const saw_open = updateBraceDepthForLine(line, &depth);
        if (in_test_block) {
            if (waiting_test_brace and saw_open) {
                waiting_test_brace = false;
            }
            if (!waiting_test_brace and depth == 0) {
                in_test_block = false;
            }
        }
    }

    if (source.len > 0 and source[source.len - 1] == '\n') {
        if (counts.non_test > 0 and !in_test_block) {
            counts.non_test -= 1;
        } else if (counts.test_lines > 0 and in_test_block) {
            counts.test_lines -= 1;
        }
    }
    return counts;
}

fn isSluiceBoundaryFile(rel_path: []const u8) bool {
    return std.mem.eql(u8, rel_path, "src/etch_server.zig") or
        std.mem.eql(u8, rel_path, "src/repo_audit.zig");
}

fn isOsBoundaryFile(rel_path: []const u8) bool {
    return std.mem.eql(u8, rel_path, "src/etch_server.zig") or
        std.mem.eql(u8, rel_path, "src/main.zig") or
        std.mem.eql(u8, rel_path, "src/bench.zig") or
        std.mem.eql(u8, rel_path, "src/repo_audit.zig");
}

fn containsOutsideStringsAndComments(line: []const u8, needle: []const u8) bool {
    var i: usize = 0;
    var in_string = false;
    var in_char = false;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (!in_string and !in_char and c == '/' and i + 1 < line.len and line[i + 1] == '/') {
            return false;
        }
        if (in_string) {
            if (c == '\\' and i + 1 < line.len) {
                i += 1;
            } else if (c == '"') {
                in_string = false;
            }
            continue;
        }
        if (in_char) {
            if (c == '\\' and i + 1 < line.len) {
                i += 1;
            } else if (c == '\'') {
                in_char = false;
            }
            continue;
        }
        if (c == '"') {
            in_string = true;
        } else if (c == '\'') {
            in_char = true;
        } else if (std.mem.startsWith(u8, line[i..], needle)) {
            return true;
        }
    }
    return false;
}

fn skipWsAndComments(source: []const u8, pos: *usize) void {
    while (pos.* < source.len) {
        const c = source[pos.*];
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
            pos.* += 1;
        } else if (c == '/' and pos.* + 1 < source.len and source[pos.* + 1] == '/') {
            pos.* += 2;
            while (pos.* < source.len and source[pos.*] != '\n') : (pos.* += 1) {}
        } else {
            break;
        }
    }
}

fn checkTransportImports(
    alloc: std.mem.Allocator,
    rel_path: []const u8,
    source: []const u8,
    violations: *std.ArrayList(BoundaryViolation),
) !void {
    const blocked_modules = [_][]const u8{ "core_io", "realtime" };
    var i: usize = 0;
    var line_no: usize = 1;
    var in_string = false;
    var in_char = false;
    while (i < source.len) {
        const c = source[i];
        if (c == '\n') {
            line_no += 1;
            i += 1;
            continue;
        }
        if (!in_string and !in_char and c == '/' and i + 1 < source.len and source[i + 1] == '/') {
            while (i < source.len and source[i] != '\n') : (i += 1) {}
            continue;
        }
        if (in_string) {
            if (c == '\\' and i + 1 < source.len) {
                if (source[i + 1] == '\n') line_no += 1;
                i += 2;
                continue;
            }
            if (c == '"') in_string = false;
            i += 1;
            continue;
        }
        if (in_char) {
            if (c == '\\' and i + 1 < source.len) {
                if (source[i + 1] == '\n') line_no += 1;
                i += 2;
                continue;
            }
            if (c == '\'') in_char = false;
            i += 1;
            continue;
        }
        if (c == '"') {
            in_string = true;
            i += 1;
            continue;
        }
        if (c == '\'') {
            in_char = true;
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, source[i..], "@import")) {
            var p = i + "@import".len;
            skipWsAndComments(source, &p);
            if (p < source.len and source[p] == '(') {
                p += 1;
                skipWsAndComments(source, &p);
                if (p < source.len and source[p] == '"') {
                    p += 1;
                    const name_start = p;
                    while (p < source.len and source[p] != '"' and source[p] != '\n') : (p += 1) {
                        if (source[p] == '\\' and p + 1 < source.len) p += 1;
                    }
                    if (p < source.len and source[p] == '"') {
                        const mod_name = source[name_start..p];
                        for (blocked_modules) |blocked| {
                            if (std.mem.eql(u8, mod_name, blocked)) {
                                try violations.append(alloc, .{
                                    .path = rel_path,
                                    .line = line_no,
                                    .rule = "transport dependency import must stay sealed in src/etch_server.zig",
                                });
                            }
                        }
                    }
                }
            }
        }
        i += 1;
    }
}

pub fn checkSourceBoundaries(
    alloc: std.mem.Allocator,
    rel_path: []const u8,
    source: []const u8,
    violations: *std.ArrayList(BoundaryViolation),
) !void {
    if (!std.mem.endsWith(u8, rel_path, ".zig")) {
        return;
    }
    const allow_sluice = isSluiceBoundaryFile(rel_path);
    const in_src = std.mem.startsWith(u8, rel_path, "src/");
    const allow_os = isOsBoundaryFile(rel_path);

    if (!allow_sluice) {
        try checkTransportImports(alloc, rel_path, source, violations);
    }

    if (!in_src or allow_os) return;

    const os_tokens = [_][]const u8{
        "std.posix",
        "std.process",
        "std.os.linux",
        "std.os.windows",
        "std.Io.net",
        "std.c.",
    };

    var line_no: usize = 0;
    var it = std.mem.splitScalar(u8, source, '\n');
    while (it.next()) |raw_line| {
        line_no += 1;
        for (os_tokens) |tok| {
            if (containsOutsideStringsAndComments(raw_line, tok)) {
                try violations.append(alloc, .{
                    .path = rel_path,
                    .line = line_no,
                    .rule = "raw OS/process/network API must stay sealed in boundary files",
                });
            }
        }
    }
}

const ScanDir = struct {
    rel_path: []const u8,
    depth: usize,
};

fn collectFiles(
    alloc: std.mem.Allocator,
    io: Io,
    roots: []const []const u8,
    out_entries: *std.ArrayList(FileEntry),
    violations: *std.ArrayList(BoundaryViolation),
) !void {
    var queue: std.ArrayList(ScanDir) = .empty;
    defer queue.deinit(alloc);

    for (roots) |root| {
        try queue.append(alloc, .{ .rel_path = root, .depth = 0 });
    }

    var cursor: usize = 0;
    var scan_truncated = false;
    while (cursor < queue.items.len) : (cursor += 1) {
        if (out_entries.items.len >= MAX_SCAN_ENTRIES) {
            scan_truncated = true;
            break;
        }
        const cur = queue.items[cursor];
        var dir = Io.Dir.cwd().openDir(io, cur.rel_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer dir.close(io);

        var iter = dir.iterate();
        while (try iter.next(io)) |entry| {
            if (entry.name.len == 0 or entry.name[0] == '.') continue;
            if (out_entries.items.len >= MAX_SCAN_ENTRIES) {
                scan_truncated = true;
                break;
            }
            const child_path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ cur.rel_path, entry.name });
            switch (entry.kind) {
                .directory => {
                    if (cur.depth + 1 < MAX_SCAN_DEPTH) {
                        try queue.append(alloc, .{ .rel_path = child_path, .depth = cur.depth + 1 });
                    } else {
                        try violations.append(alloc, .{
                            .path = child_path,
                            .line = 1,
                            .rule = "scan incomplete: directory depth exceeded MAX_SCAN_DEPTH",
                        });
                    }
                },
                .file => {
                    const bytes = try Io.Dir.cwd().readFileAlloc(io, child_path, alloc, .limited(MAX_FILE_BYTES));
                    defer alloc.free(bytes);
                    const target = mapPathToTarget(child_path);
                    const counts = countLines(child_path, bytes);
                    try out_entries.append(alloc, .{
                        .path = child_path,
                        .target = target,
                        .counts = counts,
                    });
                    if (target == null) {
                        try violations.append(alloc, .{
                            .path = child_path,
                            .line = 1,
                            .rule = "unmapped file: register this file in src/repo_audit.zig mapPathToTarget",
                        });
                    }
                    try checkSourceBoundaries(alloc, child_path, bytes, violations);
                },
                else => {},
            }
        }
    }

    if (scan_truncated) {
        try violations.append(alloc, .{
            .path = "src/repo_audit.zig",
            .line = 1,
            .rule = "scan incomplete: file count exceeded MAX_SCAN_ENTRIES",
        });
    }

    std.mem.sort(FileEntry, out_entries.items, {}, struct {
        fn lessThan(_: void, a: FileEntry, b: FileEntry) bool {
            return std.mem.order(u8, a.path, b.path) == .lt;
        }
    }.lessThan);
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const io = init.io;

    var mode_map = true;
    var mode_boundaries = false;

    var args_it = try init.minimal.args.iterateAllocator(alloc);
    _ = args_it.next();
    while (args_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--mode=map")) {
            mode_map = true;
            mode_boundaries = false;
        } else if (std.mem.eql(u8, arg, "--mode=boundaries")) {
            mode_map = false;
            mode_boundaries = true;
        }
    }

    var entries: std.ArrayList(FileEntry) = .empty;
    var violations: std.ArrayList(BoundaryViolation) = .empty;
    const roots = [_][]const u8{ "src", "hosts", "shaders", "blueprints" };
    try collectFiles(alloc, io, &roots, &entries, &violations);

    var stdout_buf: [8192]u8 = undefined;
    var stdout_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buf);
    const out = &stdout_writer.interface;

    if (mode_map) {
        try out.print("FILE                                         | NON-TEST | TEST | TARGET\n", .{});
        try out.print("---------------------------------------------+----------+------+-------------------------------------------\n", .{});
        var total_non_test: usize = 0;
        var total_test: usize = 0;
        for (entries.items) |e| {
            total_non_test += e.counts.non_test;
            total_test += e.counts.test_lines;
            try out.print("{s:<44} | {d:>8} | {d:>4} | {s}\n", .{
                e.path,
                e.counts.non_test,
                e.counts.test_lines,
                e.target orelse "UNMAPPED",
            });
        }
        try out.print("---------------------------------------------+----------+------+-------------------------------------------\n", .{});
        try out.print("TOTAL ({d} files, informational only)         | {d:>8} | {d:>4} |\n", .{
            entries.items.len,
            total_non_test,
            total_test,
        });
        try out.flush();
    }

    if (mode_boundaries) {
        if (violations.items.len > 0) {
            var stderr_buf: [4096]u8 = undefined;
            var stderr_writer: Io.File.Writer = .init(.stderr(), io, &stderr_buf);
            const err_out = &stderr_writer.interface;
            for (violations.items) |v| {
                try err_out.print("BOUNDARY VIOLATION {s}:{d}: {s}\n", .{ v.path, v.line, v.rule });
            }
            try err_out.flush();
            std.process.exit(1);
        }
        try out.print("audit-boundaries: PASS ({d} files checked, 0 violations)\n", .{entries.items.len});
        try out.flush();
    }
}

test "countLines splits Zig non-test and test blocks accurately" {
    const sample =
        \\const std = @import("std");
        \\pub fn add(a: u32, b: u32) u32 {
        \\    return a + b;
        \\}
        \\test "adds numbers" {
        \\    const brace_in_str = "}";
        \\    _ = brace_in_str;
        \\    try std.testing.expectEqual(@as(u32, 3), add(1, 2));
        \\}
        \\
    ;
    const counts = countLines("src/example.zig", sample);
    try std.testing.expectEqual(@as(usize, 4), counts.non_test);
    try std.testing.expectEqual(@as(usize, 5), counts.test_lines);
}

test "checkSourceBoundaries flags forbidden OS and transport imports outside boundary files" {
    var violations: std.ArrayList(BoundaryViolation) = .empty;
    defer violations.deinit(std.testing.allocator);

    const bad =
        \\const core_io = @import("core_io");
        \\// std.posix in comment is ignored
        \\pub fn leak() void { _ = std.posix.AF.INET; }
        \\
    ;
    try checkSourceBoundaries(std.testing.allocator, "src/layout.zig", bad, &violations);
    try std.testing.expectEqual(@as(usize, 2), violations.items.len);

    var ok_violations: std.ArrayList(BoundaryViolation) = .empty;
    defer ok_violations.deinit(std.testing.allocator);
    try checkSourceBoundaries(std.testing.allocator, "src/etch_server.zig", bad, &ok_violations);
    try std.testing.expectEqual(@as(usize, 0), ok_violations.items.len);
}

test "mapPathToTarget covers Zig, hosts, shaders, and blueprints" {
    try std.testing.expectEqualStrings("zig build test-etch", mapPathToTarget("src/etch.zig").?);
    try std.testing.expectEqualStrings("zig build test-web", mapPathToTarget("hosts/web/burin_dom.mjs").?);
    try std.testing.expectEqualStrings("zig build shader-parity", mapPathToTarget("shaders/uber.wgsl").?);
    try std.testing.expectEqualStrings("zig build test-blueprints", mapPathToTarget("blueprints/all_tests.zig").?);
    try std.testing.expect(mapPathToTarget("src/unregistered_new_file.zig") == null);
}

test "countLines handles single-line empty test blocks" {
    const sample =
        \\pub fn a() void {}
        \\test "empty" {}
        \\pub fn b() void {}
        \\
    ;
    const counts = countLines("src/example.zig", sample);
    try std.testing.expectEqual(@as(usize, 2), counts.non_test);
    try std.testing.expectEqual(@as(usize, 1), counts.test_lines);
}

test "checkSourceBoundaries detects multiline transport imports, outside-src Zig files, and ignores string literals" {
    const alloc = std.testing.allocator;
    var violations: std.ArrayList(BoundaryViolation) = .empty;
    defer violations.deinit(alloc);

    const multiline_import =
        \\const io_mod = @import(
        \\    "core_io"
        \\);
        \\
    ;
    try checkSourceBoundaries(alloc, "blueprints/demo.zig", multiline_import, &violations);
    try std.testing.expectEqual(@as(usize, 1), violations.items.len);

    violations.clearRetainingCapacity();
    const string_only =
        \\pub const msg = "do not call std.posix directly";
        \\
    ;
    try checkSourceBoundaries(alloc, "src/kernel.zig", string_only, &violations);
    try std.testing.expectEqual(@as(usize, 0), violations.items.len);
}
