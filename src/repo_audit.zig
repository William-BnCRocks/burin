const std = @import("std");
const Io = std.Io;

const MAX_SCAN_DEPTH: usize = 4;
const MAX_SCAN_ENTRIES: usize = 512;
const MAX_FILE_BYTES: usize = 4 * 1024 * 1024;
const MAX_ALIASES: usize = 32;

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
        if (std.mem.eql(u8, name, "effect_ir.zig")) {
            return "zig build test-effect-ir";
        }
        if (std.mem.eql(u8, name, "atlas.zig") or
            std.mem.eql(u8, name, "ttf.zig") or
            std.mem.eql(u8, name, "vector_font.zig") or
            std.mem.eql(u8, name, "font_data.zig") or
            std.mem.eql(u8, name, "font_curves_a.zig") or
            std.mem.eql(u8, name, "font_curves_b.zig") or
            std.mem.eql(u8, name, "text_layout.zig") or
            std.mem.eql(u8, name, "input.zig") or
            std.mem.eql(u8, name, "keymap.zig") or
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
            std.mem.eql(u8, name, "shatter.zig") or
            std.mem.eql(u8, name, "popover.zig") or
            std.mem.eql(u8, name, "toast.zig") or
            std.mem.eql(u8, name, "anim_timeline.zig") or
            std.mem.eql(u8, name, "contracts.zig") or
            std.mem.eql(u8, name, "games3d.zig") or
            std.mem.eql(u8, name, "profiler.zig"))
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
            std.mem.eql(u8, name, "wasm_bridge.zig") or
            std.mem.eql(u8, name, "apps_classic.zig") or
            std.mem.eql(u8, name, "apps_etch.zig") or
            std.mem.eql(u8, name, "apps_studio.zig"))
        {
            return "zig build test-wasm";
        }
        if (std.mem.eql(u8, name, "bench.zig")) {
            return "zig build bench";
        }
        if (std.mem.eql(u8, name, "root.zig") or
            std.mem.eql(u8, name, "main.zig"))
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
    if (std.mem.eql(u8, rel_path, "hosts/ios/burin_ios_fb_test.c")) return "zig build audit (ios-fb-test)";
    if (std.mem.startsWith(u8, rel_path, "hosts/ios/")) return "ci: ios-simulator-objc";
    if (std.mem.startsWith(u8, rel_path, "hosts/macos/")) return "ci: macos-objc";
    if (std.mem.startsWith(u8, rel_path, "hosts/linux/")) return "zig build audit (linux-wayland-c11)";
    if (std.mem.startsWith(u8, rel_path, "hosts/android/")) return "ci: android-jni-kotlin";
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
        if (!in_string and !in_char and c == '\\' and i + 1 < line.len and line[i + 1] == '\\') {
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

fn lineNumberAt(source: []const u8, offset: usize) usize {
    var line: usize = 1;
    const limit = @min(offset, source.len);
    for (source[0..limit]) |b| {
        if (b == '\n') line += 1;
    }
    return line;
}

fn stripQuotes(lit: []const u8) []const u8 {
    if (lit.len >= 2 and lit[0] == '"' and lit[lit.len - 1] == '"') {
        return lit[1 .. lit.len - 1];
    }
    return lit;
}

fn isAlias(aliases: []const []const u8, name: []const u8) bool {
    for (aliases) |a| {
        if (std.mem.eql(u8, a, name)) return true;
    }
    return false;
}

fn addAlias(buf: *[MAX_ALIASES][]const u8, count: *usize, name: []const u8) bool {
    if (isAlias(buf[0..count.*], name) or count.* >= MAX_ALIASES) return false;
    buf[count.*] = name;
    count.* += 1;
    return true;
}

fn matchImportMod(source_z: [:0]const u8, items: []const std.zig.Token, idx: usize) ?[]const u8 {
    if (idx + 3 >= items.len) return null;
    if (items[idx].tag != .builtin) return null;
    if (!std.mem.eql(u8, source_z[items[idx].loc.start..items[idx].loc.end], "@import")) return null;
    if (items[idx + 1].tag != .l_paren or items[idx + 2].tag != .string_literal or items[idx + 3].tag != .r_paren) return null;
    return stripQuotes(source_z[items[idx + 2].loc.start..items[idx + 2].loc.end]);
}

fn isRestrictedStdAccess(source_z: [:0]const u8, items: []const std.zig.Token, dot_idx: usize) bool {
    if (dot_idx + 1 >= items.len) return false;
    if (items[dot_idx].tag != .period or items[dot_idx + 1].tag != .identifier) return false;
    const m1 = source_z[items[dot_idx + 1].loc.start..items[dot_idx + 1].loc.end];
    if (std.mem.eql(u8, m1, "posix") or
        std.mem.eql(u8, m1, "process") or
        std.mem.eql(u8, m1, "c"))
    {
        return true;
    }
    if (dot_idx + 3 < items.len and items[dot_idx + 2].tag == .period and items[dot_idx + 3].tag == .identifier) {
        const m2 = source_z[items[dot_idx + 3].loc.start..items[dot_idx + 3].loc.end];
        if (std.mem.eql(u8, m1, "os") and (std.mem.eql(u8, m2, "linux") or std.mem.eql(u8, m2, "windows"))) {
            return true;
        }
        if (std.mem.eql(u8, m1, "Io") and std.mem.eql(u8, m2, "net")) {
            return true;
        }
    }
    return false;
}

fn findConstRhs(items: []const std.zig.Token, const_idx: usize) ?struct { alias_idx: usize, rhs_idx: usize } {
    if (const_idx + 3 >= items.len) return null;
    if (items[const_idx].tag != .keyword_const or items[const_idx + 1].tag != .identifier) return null;
    var j: usize = const_idx + 2;
    const limit = @min(items.len, const_idx + 34);
    while (j < limit) : (j += 1) {
        switch (items[j].tag) {
            .equal => {
                if (j + 1 < items.len) {
                    return .{ .alias_idx = const_idx + 1, .rhs_idx = j + 1 };
                }
                return null;
            },
            .semicolon, .l_brace, .r_brace => return null,
            else => {},
        }
    }
    return null;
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

    const source_z = try alloc.allocSentinel(u8, source.len, 0);
    @memcpy(source_z, source);
    defer alloc.free(source_z);

    var tokens: std.ArrayList(std.zig.Token) = .empty;
    defer tokens.deinit(alloc);

    var tokenizer = std.zig.Tokenizer.init(source_z);
    while (true) {
        const tok = tokenizer.next();
        if (tok.tag == .eof) break;
        try tokens.append(alloc, tok);
    }

    const items = tokens.items;

    // Pass 1a: Flag blocked transport imports and direct `@import("std").<restricted>` member accesses.
    for (items, 0..) |tok, i| {
        if (matchImportMod(source_z, items, i)) |mod_name| {
            if (!allow_sluice and (std.mem.eql(u8, mod_name, "core_io") or std.mem.eql(u8, mod_name, "realtime"))) {
                try violations.append(alloc, .{
                    .path = rel_path,
                    .line = lineNumberAt(source, tok.loc.start),
                    .rule = "transport dependency import must stay sealed in src/etch_server.zig",
                });
            }
            if (in_src and !allow_os and std.mem.eql(u8, mod_name, "std")) {
                if (isRestrictedStdAccess(source_z, items, i + 4)) {
                    try violations.append(alloc, .{
                        .path = rel_path,
                        .line = lineNumberAt(source, tok.loc.start),
                        .rule = "raw OS/process/network API must stay sealed in boundary files",
                    });
                }
            }
        }
    }

    if (!in_src or allow_os) {
        return;
    }

    // Pass 1b: Collect container/local aliases of `@import("std")`, `std.os`, and `std.Io` across the
    // full token stream (including type-annotated bindings, re-exports, and uses before declaration).
    var std_aliases: [MAX_ALIASES][]const u8 = undefined;
    var std_alias_count: usize = 1;
    std_aliases[0] = "std";

    var os_aliases: [MAX_ALIASES][]const u8 = undefined;
    var os_alias_count: usize = 0;

    var io_aliases: [MAX_ALIASES][]const u8 = undefined;
    var io_alias_count: usize = 0;

    var round: usize = 0;
    while (round < 4) : (round += 1) {
        var changed = false;
        for (items, 0..) |_, i| {
            const binding = findConstRhs(items, i) orelse continue;
            const alias = source_z[items[binding.alias_idx].loc.start..items[binding.alias_idx].loc.end];
            const rhs = binding.rhs_idx;

            if (matchImportMod(source_z, items, rhs)) |mod_name| {
                if (std.mem.eql(u8, mod_name, "std")) {
                    const after = rhs + 4;
                    if (after < items.len and items[after].tag == .period) {
                        if (after + 1 < items.len and items[after + 1].tag == .identifier) {
                            const sub = source_z[items[after + 1].loc.start..items[after + 1].loc.end];
                            const has_more = after + 2 < items.len and items[after + 2].tag == .period;
                            if (!has_more and std.mem.eql(u8, sub, "os")) {
                                if (addAlias(&os_aliases, &os_alias_count, alias)) changed = true;
                            } else if (!has_more and std.mem.eql(u8, sub, "Io")) {
                                if (addAlias(&io_aliases, &io_alias_count, alias)) changed = true;
                            }
                        }
                    } else {
                        if (addAlias(&std_aliases, &std_alias_count, alias)) changed = true;
                    }
                }
            } else if (items[rhs].tag == .identifier) {
                const rhs_name = source_z[items[rhs].loc.start..items[rhs].loc.end];
                const has_dot = rhs + 1 < items.len and items[rhs + 1].tag == .period;
                if (!has_dot) {
                    if (isAlias(std_aliases[0..std_alias_count], rhs_name)) {
                        if (addAlias(&std_aliases, &std_alias_count, alias)) changed = true;
                    } else if (isAlias(os_aliases[0..os_alias_count], rhs_name)) {
                        if (addAlias(&os_aliases, &os_alias_count, alias)) changed = true;
                    } else if (isAlias(io_aliases[0..io_alias_count], rhs_name)) {
                        if (addAlias(&io_aliases, &io_alias_count, alias)) changed = true;
                    }
                } else if (rhs + 2 < items.len and items[rhs + 2].tag == .identifier) {
                    const sub = source_z[items[rhs + 2].loc.start..items[rhs + 2].loc.end];
                    const has_more = rhs + 3 < items.len and items[rhs + 3].tag == .period;
                    if (!has_more and isAlias(std_aliases[0..std_alias_count], rhs_name)) {
                        if (std.mem.eql(u8, sub, "os")) {
                            if (addAlias(&os_aliases, &os_alias_count, alias)) changed = true;
                        } else if (std.mem.eql(u8, sub, "Io")) {
                            if (addAlias(&io_aliases, &io_alias_count, alias)) changed = true;
                        }
                    }
                }
            }
        }
        if (!changed) break;
    }

    // Pass 2: Check all uses of `std`, `std.os`, and `std.Io` aliases across the file.
    for (items, 0..) |tok, i| {
        if (tok.tag != .identifier) continue;
        if (i > 0 and items[i - 1].tag == .period) continue;
        const slice = source_z[tok.loc.start..tok.loc.end];

        var is_os_violation = false;
        if (isAlias(std_aliases[0..std_alias_count], slice)) {
            is_os_violation = isRestrictedStdAccess(source_z, items, i + 1);
        } else if (isAlias(os_aliases[0..os_alias_count], slice)) {
            if (i + 2 < items.len and items[i + 1].tag == .period and items[i + 2].tag == .identifier) {
                const m = source_z[items[i + 2].loc.start..items[i + 2].loc.end];
                if (std.mem.eql(u8, m, "linux") or std.mem.eql(u8, m, "windows")) {
                    is_os_violation = true;
                }
            }
        } else if (isAlias(io_aliases[0..io_alias_count], slice)) {
            if (i + 2 < items.len and items[i + 1].tag == .period and items[i + 2].tag == .identifier) {
                const m = source_z[items[i + 2].loc.start..items[i + 2].loc.end];
                if (std.mem.eql(u8, m, "net")) {
                    is_os_violation = true;
                }
            }
        }

        if (is_os_violation) {
            try violations.append(alloc, .{
                .path = rel_path,
                .line = lineNumberAt(source, tok.loc.start),
                .rule = "raw OS/process/network API must stay sealed in boundary files",
            });
        }
    }
}

const ScanDir = struct {
    rel_path: []const u8,
    root_idx: usize,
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

    const root_counts = try alloc.alloc(usize, roots.len);
    defer alloc.free(root_counts);
    @memset(root_counts, 0);

    for (roots, 0..) |root, idx| {
        try queue.append(alloc, .{ .rel_path = root, .root_idx = idx, .depth = 0 });
    }

    var cursor: usize = 0;
    var scan_truncated = false;
    while (cursor < queue.items.len) : (cursor += 1) {
        if (out_entries.items.len >= MAX_SCAN_ENTRIES) {
            scan_truncated = true;
            break;
        }
        const cur = queue.items[cursor];
        var dir = Io.Dir.cwd().openDir(io, cur.rel_path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => {
                try violations.append(alloc, .{
                    .path = cur.rel_path,
                    .line = 1,
                    .rule = "required audit root directory is missing or not a real directory",
                });
                continue;
            },
            else => return err,
        };
        defer dir.close(io);

        var iter = dir.iterate();
        while (try iter.next(io)) |entry| {
            if (out_entries.items.len >= MAX_SCAN_ENTRIES) {
                scan_truncated = true;
                break;
            }
            const child_path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ cur.rel_path, entry.name });
            switch (entry.kind) {
                .directory => {
                    if (cur.depth + 1 < MAX_SCAN_DEPTH) {
                        try queue.append(alloc, .{
                            .rel_path = child_path,
                            .root_idx = cur.root_idx,
                            .depth = cur.depth + 1,
                        });
                    } else {
                        try violations.append(alloc, .{
                            .path = child_path,
                            .line = 1,
                            .rule = "scan incomplete: directory depth exceeded MAX_SCAN_DEPTH",
                        });
                    }
                },
                .file => {
                    const bytes = try dir.readFileAlloc(io, entry.name, alloc, .limited(MAX_FILE_BYTES));
                    defer alloc.free(bytes);
                    const target = mapPathToTarget(child_path);
                    const counts = countLines(child_path, bytes);
                    try out_entries.append(alloc, .{
                        .path = child_path,
                        .target = target,
                        .counts = counts,
                    });
                    root_counts[cur.root_idx] += 1;
                    if (target == null) {
                        try violations.append(alloc, .{
                            .path = child_path,
                            .line = 1,
                            .rule = "unmapped file: register this file in src/repo_audit.zig mapPathToTarget",
                        });
                    }
                    try checkSourceBoundaries(alloc, child_path, bytes, violations);
                },
                else => {
                    try violations.append(alloc, .{
                        .path = child_path,
                        .line = 1,
                        .rule = "unsupported entry kind (symlink or special file) in audited tree",
                    });
                },
            }
        }
    }

    for (roots, 0..) |root, idx| {
        if (root_counts[idx] == 0) {
            try violations.append(alloc, .{
                .path = root,
                .line = 1,
                .rule = "required audit root directory yielded zero files",
            });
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

test "mapPathToTarget covers Zig, hosts, shaders, and blueprints accurately" {
    try std.testing.expectEqualStrings("zig build test-etch", mapPathToTarget("src/etch.zig").?);
    try std.testing.expectEqualStrings("zig build test-effect-ir", mapPathToTarget("src/effect_ir.zig").?);
    try std.testing.expectEqualStrings("zig build test-text", mapPathToTarget("src/keymap.zig").?);
    try std.testing.expectEqualStrings("zig build test-wasm", mapPathToTarget("src/apps_classic.zig").?);
    try std.testing.expectEqualStrings("zig build bench", mapPathToTarget("src/bench.zig").?);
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

test "checkSourceBoundaries handles multiline strings, aliases, and spaced member access via Zig Tokenizer" {
    const alloc = std.testing.allocator;
    var violations: std.ArrayList(BoundaryViolation) = .empty;
    defer violations.deinit(alloc);

    const safe_multiline =
        \\pub const doc =
        \\    \\unmatched " quote inside multiline string
        \\    \\std.os.linux and @import("core_io") are inert here
        \\;
        \\
    ;
    try checkSourceBoundaries(alloc, "src/kernel.zig", safe_multiline, &violations);
    try std.testing.expectEqual(@as(usize, 0), violations.items.len);

    const tricky_bad =
        \\const s = @import("std");
        \\const io_mod = @import(
        \\    "core_io"
        \\);
        \\pub fn leak() void { _ = s . posix.AF.INET; }
        \\
    ;
    try checkSourceBoundaries(alloc, "src/layout.zig", tricky_bad, &violations);
    try std.testing.expectEqual(@as(usize, 2), violations.items.len);
}

test "checkSourceBoundaries catches direct std access, submodule aliases, typed aliases, and forward refs" {
    const alloc = std.testing.allocator;
    var violations: std.ArrayList(BoundaryViolation) = .empty;
    defer violations.deinit(alloc);

    const tricky =
        \\pub fn beforeDecl() void { _ = late_std.posix.AF.INET; }
        \\const direct = @import("std").posix;
        \\const typed_std: type = @import("std");
        \\pub fn typedLeak() void { _ = typed_std.process; }
        \\const os_mod = @import("std").os;
        \\pub fn osLeak() void { _ = os_mod.linux; }
        \\const io_mod = late_std.Io;
        \\pub fn ioLeak() void { _ = io_mod.net; }
        \\const late_std = @import("std");
        \\
    ;
    try checkSourceBoundaries(alloc, "src/layout.zig", tricky, &violations);
    try std.testing.expectEqual(@as(usize, 5), violations.items.len);
}

test "mapPathToTarget maps ios fb test, linux wayland, and macos host shims accurately" {
    try std.testing.expectEqualStrings("zig build audit (ios-fb-test)", mapPathToTarget("hosts/ios/burin_ios_fb_test.c").?);
    try std.testing.expectEqualStrings("ci: ios-simulator-objc", mapPathToTarget("hosts/ios/burin_ios.m").?);
    try std.testing.expectEqualStrings("ci: macos-objc", mapPathToTarget("hosts/macos/burin_macos.m").?);
    try std.testing.expectEqualStrings("zig build audit (linux-wayland-c11)", mapPathToTarget("hosts/linux/burin_wayland.c").?);
}
