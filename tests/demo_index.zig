//! Checks the examples catalog's inline Markdown links offline. Run from the repository root.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const index_path = "examples/README.md";
const live = "https://william-bncrocks.github.io/burin/";
const source_prefix = "https://github.com/William-BnCRocks/burin/blob/";
const max_page_bytes = 4 * 1024 * 1024;

const Names = std.StringArrayHashMapUnmanaged(void);

fn lineStart(text: []const u8, at: usize) bool {
    return at == 0 or text[at - 1] == '\n';
}

fn skipSpace(text: []const u8, start: usize) usize {
    var at = start;
    while (at < text.len and std.ascii.isWhitespace(text[at])) at += 1;
    return at;
}

/// Returns the end of a comment, fenced block or code span that begins at
/// `at`. Links inside them are not links. Code spans inside link labels are
/// allowed because the label is matched from its opening bracket.
fn skipLiteral(text: []const u8, at: usize) ?usize {
    const rest = text[at..];
    if (std.mem.startsWith(u8, rest, "<!--")) {
        if (std.mem.indexOfPos(u8, text, at + 4, "-->")) |end| return end + 3;
    }
    if (lineStart(text, at)) for ([_][]const u8{ "```", "~~~" }) |fence| {
        if (!std.mem.startsWith(u8, rest, fence)) continue;
        var from = at + fence.len;
        while (std.mem.indexOfPos(u8, text, from, fence)) |end| : (from = end + 1)
            if (lineStart(text, end)) return end + fence.len;
    };
    if (rest[0] == '`') {
        const end = std.mem.indexOfAnyPos(u8, text, at + 1, "`\n") orelse return null;
        if (text[end] == '`') return end + 1;
    }
    return null;
}

const Link = struct { href: []const u8, end: usize };

fn linkAt(text: []const u8, at: usize) ?Link {
    if (text[at] != '[' or (at > 0 and (text[at - 1] == '!' or text[at - 1] == '\\'))) return null;
    const label_end = std.mem.indexOfAnyPos(u8, text, at + 1, "]\n") orelse return null;
    if (text[label_end] != ']' or label_end == at + 1) return null;
    if (!std.mem.startsWith(u8, text[label_end..], "](")) return null;
    const start = skipSpace(text, label_end + 2);
    if (start == text.len) return null;
    if (text[start] == '<') {
        if (std.mem.indexOfAnyPos(u8, text, start + 1, ">\n")) |end| if (text[end] == '>' and end > start + 1) {
            if (linkEnd(text, end + 1)) |after| return .{ .href = text[start + 1 .. end], .end = after };
        };
    }
    var end = start;
    while (end < text.len and text[end] != ')' and !std.ascii.isWhitespace(text[end])) end += 1;
    if (end == start) return null;
    return .{ .href = text[start..end], .end = linkEnd(text, end) orelse return null };
}

/// Matches an optional quoted title and the closing parenthesis.
fn linkEnd(text: []const u8, at: usize) ?usize {
    var end = skipSpace(text, at);
    if (end > at and end < text.len and (text[end] == '"' or text[end] == '\'')) {
        const close = std.mem.indexOfScalarPos(u8, text, end + 1, text[end]) orelse return null;
        end = skipSpace(text, close + 1);
    }
    return if (end < text.len and text[end] == ')') end + 1 else null;
}

fn collectLinks(alloc: Allocator, text: []const u8) !Names {
    var out: Names = .empty;
    var at: usize = 0;
    while (at < text.len) {
        if (skipLiteral(text, at)) |end| {
            at = end;
        } else if (linkAt(text, at)) |link| {
            try out.put(alloc, link.href, {});
            at = link.end;
        } else at += 1;
    }
    return out;
}

fn readPage(alloc: Allocator, io: Io, root: []const u8, path: []const u8) ![]const u8 {
    const full = try std.fs.path.join(alloc, &.{ root, path });
    const bytes = try Io.Dir.cwd().readFileAlloc(io, full, alloc, .limited(max_page_bytes));
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
    return std.mem.replaceOwned(u8, alloc, bytes, "\r\n", "\n");
}

/// An address host needs both of its brackets.
fn checkHost(text: []const u8) !void {
    const host = text[0 .. std.mem.indexOfAny(u8, text, "/?#") orelse text.len];
    if (std.mem.countScalar(u8, host, '[') != std.mem.countScalar(u8, host, ']')) return error.InvalidHost;
}

/// The path of a link inside this repository, or null for another site and
/// for an anchor on the same page.
fn localPath(href: []const u8) !?[]const u8 {
    var rest = href;
    if (std.mem.indexOfScalar(u8, rest, ':')) |colon| {
        const scheme = rest[0..colon];
        const valid = scheme.len != 0 and std.ascii.isAlphabetic(scheme[0]) and for (scheme) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "+-.", ch) == null) break false;
        } else true;
        if (valid) {
            rest = rest[colon + 1 ..];
            if (std.mem.startsWith(u8, rest, "//")) try checkHost(rest[2..]);
            return null;
        }
    }
    if (std.mem.startsWith(u8, rest, "//")) {
        try checkHost(rest[2..]);
        return null;
    }
    const end = std.mem.indexOfAny(u8, rest, "?#") orelse rest.len;
    return if (end == 0) null else rest[0..end];
}

fn isDir(io: Io, path: []const u8) bool {
    return (Io.Dir.cwd().statFile(io, path, .{}) catch return false).kind == .directory;
}

fn isFile(io: Io, path: []const u8) bool {
    return (Io.Dir.cwd().statFile(io, path, .{}) catch return false).kind == .file;
}

fn within(root: []const u8, path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, root)) return false;
    return path.len == root.len or root[root.len - 1] == std.fs.path.sep or path[root.len] == std.fs.path.sep;
}

/// Resolves a link from `folder`, which must be a real path inside `root`.
fn localTarget(alloc: Allocator, io: Io, root: []const u8, folder: []const u8, href: []const u8) !?[]const u8 {
    const encoded = try localPath(href) orelse return null;
    const path = std.Uri.percentDecodeInPlace(try alloc.dupe(u8, encoded));
    if (path[0] == '/' or std.mem.indexOfAny(u8, path, "\\\x00") != null) return error.UnsafeLink;
    var target = folder;
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (!isDir(io, target)) return error.BrokenLink;
        const next = try std.fs.path.join(alloc, &.{ target, part });
        target = try Io.Dir.cwd().realPathFileAlloc(io, next, alloc);
        // Checked after every step, so a symlink cannot leave and come back.
        if (!within(root, target)) return error.UnsafeLink;
    }
    if (path[path.len - 1] == '/' and !isDir(io, target)) return error.BrokenLink;
    return target;
}

/// Matches the hosted demo's app.js on gh-pages or at a full commit, with an
/// optional line or line range.
fn isDemoSource(href: []const u8) bool {
    if (!std.mem.startsWith(u8, href, source_prefix)) return false;
    var rest = href[source_prefix.len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return false;
    const revision = rest[0..slash];
    const commit = revision.len == 40 and for (revision) |ch| {
        if (!std.ascii.isDigit(ch) and !(ch >= 'a' and ch <= 'f')) break false;
    } else true;
    if (!commit and !std.mem.eql(u8, revision, "gh-pages")) return false;
    rest = rest[slash..];
    if (!std.mem.startsWith(u8, rest, "/app.js")) return false;
    rest = rest["/app.js".len..];
    if (rest.len == 0) return true;
    rest = afterLine(rest, "#L") orelse return false;
    if (rest.len == 0) return true;
    rest = afterLine(rest, "-L") orelse return false;
    return rest.len == 0;
}

fn afterLine(text: []const u8, prefix: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, text, prefix)) return null;
    var at = prefix.len;
    while (at < text.len and std.ascii.isDigit(text[at])) at += 1;
    return if (at == prefix.len) null else text[at..];
}

/// Paths, relative to examples/, that the catalog must link.
fn requiredPaths(alloc: Allocator, io: Io, examples: []const u8) !Names {
    var out: Names = .empty;
    try out.put(alloc, "authoring/main.zig", {});
    try out.put(alloc, "screen_gallery.html", {});
    var dir = try Io.Dir.cwd().openDir(io, examples, .{ .iterate = true });
    defer dir.close(io);
    var top = dir.iterate();
    while (try top.next(io)) |entry| {
        const name = try alloc.dupe(u8, entry.name);
        try requireFile(alloc, io, examples, &out, name, &.{".zig"});
        for ([_][]const u8{ "README.md", "build.zig" }) |file|
            try requireFile(alloc, io, examples, &out, try std.mem.join(alloc, "/", &.{ name, file }), &.{""});
    }
    var templates = dir.openDir(io, "templates", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return out,
        else => |e| return e,
    };
    defer templates.close(io);
    var items = templates.iterate();
    while (try items.next(io)) |entry|
        try requireFile(alloc, io, examples, &out, try std.mem.join(alloc, "/", &.{ "templates", entry.name }), &.{ ".zig", ".md" });
    return out;
}

fn requireFile(alloc: Allocator, io: Io, examples: []const u8, out: *Names, path: []const u8, suffixes: []const []const u8) !void {
    for (suffixes) |suffix| if (std.mem.endsWith(u8, path, suffix)) {
        if (isFile(io, try std.fs.path.join(alloc, &.{ examples, path }))) try out.put(alloc, path, {});
        return;
    };
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn check(alloc: Allocator, io: Io, root: []const u8) ![]const []const u8 {
    var errors: std.ArrayList([]const u8) = .empty;
    const index = try std.fs.path.join(alloc, &.{ root, "examples", "README.md" });
    if (!isFile(io, index)) {
        try errors.append(alloc, "missing examples/README.md");
        return errors.items;
    }
    const examples = try std.fs.path.join(alloc, &.{ root, "examples" });
    const required = try requiredPaths(alloc, io, examples);
    var linked: Names = .empty;

    const catalog = try collectLinks(alloc, try readPage(alloc, io, root, index_path));
    std.mem.sort([]const u8, catalog.keys(), {}, lessThan);
    for (catalog.keys()) |href| {
        const target = localTarget(alloc, io, root, examples, href) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => {
                try errors.append(alloc, try std.fmt.allocPrint(alloc, "examples/README.md: broken or unsafe link {s}", .{href}));
                continue;
            },
        };
        if (target) |path| try linked.put(alloc, path, {});
    }
    std.mem.sort([]const u8, required.keys(), {}, lessThan);
    for (required.keys()) |path| {
        const full = try std.fs.path.join(alloc, &.{ examples, path });
        if (std.fs.path.sep != '/') std.mem.replaceScalar(u8, full, '/', std.fs.path.sep);
        if (!linked.contains(full))
            try errors.append(alloc, try std.fmt.allocPrint(alloc, "examples/README.md: missing link to {s}", .{path}));
    }
    const has_live = for (catalog.keys()) |href| {
        if (std.mem.eql(u8, href, live)) break true;
    } else false;
    if (!has_live) try errors.append(alloc, "examples/README.md: missing link to " ++ live);
    const has_source = for (catalog.keys()) |href| {
        if (isDemoSource(href)) break true;
    } else false;
    if (!has_source) try errors.append(alloc, "examples/README.md: missing GitHub app.js link (gh-pages or full commit)");

    const front = try collectLinks(alloc, try readPage(alloc, io, root, "README.md"));
    const has_index = for (front.keys()) |href| {
        const target = localTarget(alloc, io, root, root, href) catch continue orelse continue;
        if (std.mem.eql(u8, target, index)) break true;
    } else false;
    if (!has_index) try errors.append(alloc, "README.md: missing link to examples/README.md");
    return errors.items;
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const root = try Io.Dir.cwd().realPathFileAlloc(init.io, ".", alloc);
    const errors = try check(alloc, init.io, root);
    if (errors.len == 0) return;
    for (errors) |text| std.debug.print("{s}\n", .{text});
    std.process.exit(1);
}

test "links skip literals and keep titles, brackets and code labels" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const page =
        \\[a](one.md) ![img](no.png) \[b](no.md) `[c](no.md)` [`d`](<two words.md> "t")
        \\<!-- [e](no.md) --> [f](three.md 'title') [g](bad.md junk)
        \\```
        \\[h](no.md)
        \\```
        \\[i](four.md#part)
    ;
    const found = try collectLinks(arena.allocator(), page);
    const want = [_][]const u8{ "one.md", "two words.md", "three.md", "four.md#part" };
    try std.testing.expectEqual(want.len, found.count());
    for (want, found.keys()) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
}

test "local targets reject traversal, absolute paths and symlink escapes" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/examples/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/examples/a b.md", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.md", .data = "" });
    const root = try tmp.dir.realPathFileAlloc(io, "repo", alloc);
    const folder = try tmp.dir.realPathFileAlloc(io, "repo/examples", alloc);
    for ([_][]const u8{ "a%20b.md", "sub/", "sub/../a%20b.md#x", "./sub", ".." }) |href|
        try std.testing.expect(try localTarget(alloc, io, root, folder, href) != null);
    for ([_][]const u8{ "https://example.com/x", "//host/x", "#part", "mailto:x" }) |href|
        try std.testing.expect(try localTarget(alloc, io, root, folder, href) == null);
    for ([_][]const u8{ "/etc", "%2Fetc", "sub%5Cx", "../../outside.md", "%2e%2e/%2e%2e/outside.md", "../../repo/examples/sub", "missing.md", "a%20b.md/", "a%20b.md/..", "x%00" }) |href|
        try std.testing.expect(std.meta.isError(localTarget(alloc, io, root, folder, href)));

    tmp.dir.symLink(io, "../../outside.md", "repo/examples/escape.md", .{}) catch return error.SkipZigTest;
    try std.testing.expectError(error.UnsafeLink, localTarget(alloc, io, root, folder, "escape.md"));
}
