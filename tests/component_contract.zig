//! Guards the framework examples' one-source boundary, then proves the audit
//! still notices a set of deliberate violations. Run from the repository root.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const app_files = [_][]const u8{ "examples/navigation.zig", "examples/departures.zig", "examples/templates/workspace.zig", "examples/tasks.zig" };
const entries = [_][]const u8{ "src/component_wasm.zig", "scripts/component_site.zig", "src/component_abi.zig", "scripts/etch_preview_gen.zig" };
const preview = [_][]const u8{
    "scripts/component_preview.zig",
    "scripts/verify_views.mjs",
    "tests/etch_preview_fixture.zig",
    "tests/etch_preview_media.zig",
    "tests/etch_preview_wasm.mjs",
    "examples/templates/workspace.md",
};
const core = "src/components.zig";
const stylesheet = "src/components.css";
const host_files = [_][]const u8{
    "hosts/windows/burin_components.c",   "hosts/linux/burin_components_gtk.c",
    "hosts/macos/BurinComponents.m",      "hosts/ios/BurinComponents.m",
    "hosts/android/BurinComponents.java", "hosts/android/burin_components_jni.c",
    "src/navigation.js",                  stylesheet,
    "src/surface.js",                     "src/surface.css",
};
const renderers = [_][]const u8{ "src/component_html.zig", "src/component_native.zig", "src/component_input.zig" };
const template_ui = [_][]const u8{ ".html", ".css", ".js", ".mjs", ".swift", ".java", ".kt", ".m", ".mm", ".c", ".cpp" };
const host_source = [_][]const u8{ ".zig", ".m", ".mm", ".java", ".kt", ".swift", ".c", ".cpp", ".html", ".js", ".mjs" };

const max_file_bytes = 16 * 1024 * 1024;

/// Path to contents. Mutations and additions go into a copy, never the checkout.
const Files = std.StringArrayHashMapUnmanaged([]const u8);
const Names = std.StringArrayHashMapUnmanaged(void);

/// One step of a pattern. Steps run left to right without backtracking, so a
/// repeated class must not be able to swallow the step after it.
const Part = union(enum) {
    lit: []const u8,
    /// The first listed word that fits. No word may be a prefix of another.
    any: []const []const u8,
    /// Zero or more, then one or more, whitespace bytes.
    ws,
    ws1,
    /// At least this many word bytes.
    word: usize,
    /// A boundary between a word byte and anything else.
    edge,
    /// All of the steps or none of them.
    opt: []const Part,
};

fn isWord(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch >= 0x80;
}

fn isEdge(text: []const u8, at: usize) bool {
    const before = at > 0 and isWord(text[at - 1]);
    const after = at < text.len and isWord(text[at]);
    return before != after;
}

const Case = enum { exact, ignore };

fn startsWith(text: []const u8, word: []const u8, case: Case) bool {
    return switch (case) {
        .exact => std.mem.startsWith(u8, text, word),
        .ignore => std.ascii.startsWithIgnoreCase(text, word),
    };
}

fn skipSpace(text: []const u8, start: usize) usize {
    var at = start;
    while (at < text.len and std.ascii.isWhitespace(text[at])) at += 1;
    return at;
}

/// Returns the end of a match that begins exactly at `start`.
fn matchAt(text: []const u8, start: usize, parts: []const Part, case: Case) ?usize {
    var at = start;
    for (parts) |part| switch (part) {
        .lit => |word| {
            if (!startsWith(text[at..], word, case)) return null;
            at += word.len;
        },
        .any => |words| {
            at += for (words) |word| {
                if (startsWith(text[at..], word, case)) break word.len;
            } else return null;
        },
        .ws => at = skipSpace(text, at),
        .ws1 => {
            const end = skipSpace(text, at);
            if (end == at) return null;
            at = end;
        },
        .word => |min| {
            const from = at;
            while (at < text.len and isWord(text[at])) at += 1;
            if (at - from < min) return null;
        },
        .edge => if (!isEdge(text, at)) return null,
        .opt => |inner| at = matchAt(text, at, inner, case) orelse at,
    };
    return at;
}

fn has(text: []const u8, parts: []const Part, case: Case) bool {
    for (0..text.len) |start| if (matchAt(text, start, parts, case) != null) return true;
    return false;
}

fn count(text: []const u8, parts: []const Part) usize {
    var total: usize = 0;
    var at: usize = 0;
    while (at < text.len) {
        if (matchAt(text, at, parts, .exact)) |end| {
            total += 1;
            at = end;
        } else at += 1;
    }
    return total;
}

/// Collects the quoted text after each `parts` that has at least `min`
/// characters. `parts` must end with the opening quote.
fn collectQuoted(alloc: Allocator, text: []const u8, parts: []const Part, min: usize, out: *Names) !void {
    var at: usize = 0;
    while (at < text.len) {
        const open = matchAt(text, at, parts, .exact) orelse {
            at += 1;
            continue;
        };
        const close = std.mem.indexOfScalarPos(u8, text, open, '"') orelse return;
        const value = text[open..close];
        if (try std.unicode.utf8CountCodepoints(value) >= min) {
            try out.put(alloc, value, {});
            at = close + 1;
        } else at += 1;
    }
}

fn contains(text: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, text, needle) != null;
}

/// Finds `label` as a whole string literal or as an element's whole text.
fn quotes(text: []const u8, label: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, label)) |at| : (from = at + 1) {
        const end = at + label.len;
        if (at == 0 or end == text.len) continue;
        const closing: u8 = switch (text[at - 1]) {
            '"' => '"',
            '\'' => '\'',
            '>' => '<',
            else => continue,
        };
        if (text[end] == closing) return true;
    }
    return false;
}

fn listed(list: []const []const u8, item: []const u8) bool {
    for (list) |value| if (std.mem.eql(u8, value, item)) return true;
    return false;
}

fn hasSuffix(path: []const u8, suffixes: []const []const u8) bool {
    const suffix = std.fs.path.extension(path);
    for (suffixes) |value| if (std.ascii.eqlIgnoreCase(value, suffix)) return true;
    return false;
}

fn squeeze(alloc: Allocator, text: []const u8) ![]const u8 {
    const out = try alloc.alloc(u8, text.len);
    var len: usize = 0;
    for (text) |ch| if (!std.ascii.isWhitespace(ch)) {
        out[len] = ch;
        len += 1;
    };
    return out[0..len];
}

/// Removes top-level Zig test bodies. Declarations after a test stay, so code
/// hidden below the tests is still audited.
fn withoutTests(alloc: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (at < text.len) {
        const line_end = std.mem.indexOfScalarPos(u8, text, at, '\n') orelse text.len;
        const next = @min(line_end + 1, text.len);
        if (isTestHeader(text[at..line_end])) {
            if (endOfBody(text, next)) |end| {
                at = end;
                continue;
            }
        }
        try out.appendSlice(alloc, text[at..next]);
        at = next;
    }
    return out.items;
}

fn isTestHeader(line: []const u8) bool {
    const prefix = "test \"";
    const suffix = "\" {";
    if (!std.mem.startsWith(u8, line, prefix) or !std.mem.endsWith(u8, line, suffix)) return false;
    if (line.len <= prefix.len + suffix.len) return false;
    return std.mem.indexOfScalar(u8, line[prefix.len .. line.len - suffix.len], '"') == null;
}

fn endOfBody(text: []const u8, start: usize) ?usize {
    var at = start;
    while (at < text.len) {
        const line_end = std.mem.indexOfScalarPos(u8, text, at, '\n') orelse text.len;
        const line = text[at..line_end];
        const next = @min(line_end + 1, text.len);
        if (line.len != 0 and line[0] == '}' and std.mem.trim(u8, line[1..], &std.ascii.whitespace).len == 0) return next;
        at = next;
    }
    return null;
}

/// The part of a file before its first named test. Synthetic test trees are
/// deliberately independent of the apps.
fn beforeTests(text: []const u8) []const u8 {
    var at: usize = 0;
    while (at < text.len) {
        if (matchAt(text, at, &.{ .{ .lit = "test" }, .ws1, .{ .lit = "\"" } }, .exact) != null) return text[0..at];
        at = (std.mem.indexOfScalarPos(u8, text, at, '\n') orelse return text) + 1;
    }
    return text;
}

/// Zig packages contain only the files and directory trees in `.paths`.
fn shippedPaths(alloc: Allocator, manifest: []const u8) !Names {
    var out: Names = .empty;
    const head = [_]Part{ .{ .lit = ".paths" }, .ws, .{ .lit = "=" }, .ws, .{ .lit = ".{" } };
    const open, const close = for (0..manifest.len) |start| {
        const open = matchAt(manifest, start, &head, .exact) orelse continue;
        break .{ open, std.mem.indexOfScalarPos(u8, manifest, open, '}') orelse continue };
    } else return out;
    const section = manifest[open..close];
    var line_start: usize = 0;
    while (true) {
        const quote = skipSpace(section, line_start);
        if (quote < section.len and section[quote] == '"') {
            if (std.mem.indexOfScalarPos(u8, section, quote + 1, '"')) |end| {
                const comma = skipSpace(section, end + 1);
                if (end > quote + 1 and comma < section.len and section[comma] == ',')
                    try out.put(alloc, section[quote + 1 .. end], {});
            }
        }
        line_start = (std.mem.indexOfScalarPos(u8, section, line_start, '\n') orelse return out) + 1;
    }
}

fn isShipped(shipped: Names, path: []const u8) bool {
    for (shipped.keys()) |root| {
        if (std.mem.eql(u8, path, root)) return true;
        if (path.len > root.len and path[root.len] == '/' and std.mem.startsWith(u8, path, root)) return true;
    }
    return false;
}

const Errors = struct {
    alloc: Allocator,
    list: std.ArrayList([]const u8) = .empty,

    fn add(self: *Errors, comptime text: []const u8, args: anytype) !void {
        try self.list.append(self.alloc, try std.fmt.allocPrint(self.alloc, text, args));
    }
};

fn audit(alloc: Allocator, files: Files) ![]const []const u8 {
    var errors: Errors = .{ .alloc = alloc };
    // Examine the actual component entry points, not the legacy GPU theme API.
    const model = files.get(core).?;
    if (has(model, &.{ .edge, .{ .any = &.{ "Theme", "Palette", "Tokens", "ColorScheme" } }, .{ .word = 0 }, .ws, .{ .lit = "=" }, .ws, .{ .lit = "enum" }, .edge }, .ignore))
        try errors.add("closed framework palette", .{});
    if (!has(model, &.{ .edge, .{ .lit = "tokens" }, .ws, .{ .lit = ":" }, .ws, .{ .lit = "?Tokens" }, .ws, .{ .lit = "=" }, .ws, .{ .lit = "null" }, .edge }, .exact))
        try errors.add("tokens must be optional", .{});
    // The app name stays opt-in text. Legacy navigation and panel stay opt-in.
    const flat = try squeeze(alloc, model);
    if (!contains(flat, "show_name:bool=false,"))
        try errors.add("implicit shell default", .{});
    if (!contains(flat, "navigation:[]constLink=&.{},") or !contains(flat, "panel:[]constNode=&.{},"))
        try errors.add("legacy opt-in removed", .{});
    // Additional Zig examples, helper modules, assets and docs are welcome.
    // A second UI in host source within a template is a platform-specific fork.
    for (files.keys()) |path| if (std.mem.startsWith(u8, path, "examples/templates/") and hasSuffix(path, &template_ui))
        try errors.add("platform-specific template {s}", .{path});

    // Keep the documented commands usable after fetching a release.
    const shipped = try shippedPaths(alloc, files.get("build.zig.zon").?);
    for (app_files ++ entries ++ preview) |path| if (!isShipped(shipped, path))
        try errors.add("missing package input {s}", .{path});

    const build = try squeeze(alloc, files.get("build.zig").?);
    for (entries) |path| {
        const call = try std.fmt.allocPrint(alloc, "componentModule(b,app_source,\"{s}\",", .{path});
        if (std.mem.count(u8, build, call) != 1)
            try errors.add("different app source for {s}", .{path});
        const code = try squeeze(alloc, try withoutTests(alloc, files.get(path).?));
        const shared_app = contains(code, "constapp=@import(\"application\").app;") or
            contains(code, "constapplication=@import(\"application\");constapp=application.app;");
        if (!shared_app or contains(code, ".pages=&."))
            try errors.add("local UI tree in {s}", .{path});
    }
    if (!contains(build, "constapp=b.createModule(.{.root_source_file=source,") or
        !contains(build, "m.addImport(\"application\",app);"))
        try errors.add("application bypasses shared source", .{});

    var labels: Names = .empty;
    // Only distinctive app names and routes are reserved outside the component
    // adapters, not common words like "Send".
    var identities: Names = .empty;
    for (app_files) |path| {
        const source = files.get(path).?;
        // The reference apps must remain pure shared Zig. Platform code
        // belongs to framework adapters. This is not a restriction on user apps.
        var imports: Names = .empty;
        try collectQuoted(alloc, source, &.{ .{ .lit = "@import" }, .ws, .{ .lit = "(" }, .ws, .{ .lit = "\"" } }, 1, &imports);
        const foreign = for (imports.keys()) |name| {
            if (!listed(&.{ "burin", "std" }, name)) break true;
        } else false;
        if (foreign or contains(source, "@embedFile") or
            has(source, &.{ .edge, .{ .lit = "builtin" }, .edge }, .exact) or
            has(source, &.{ .edge, .{ .lit = "target.os" }, .edge }, .exact) or
            has(source, &.{ .{ .lit = "<" }, .{ .any = &.{ "div", "main", "form", "script", "style", "button" } }, .edge }, .exact))
            try errors.add("platform-specific UI in {s}", .{path});
        if (count(source, &.{ .edge, .{ .lit = "pub" }, .ws1, .{ .lit = "const" }, .ws1, .{ .lit = "app" }, .ws, .{ .lit = ":" }, .ws, .{ .lit = "ui.App" }, .edge }) != 1)
            try errors.add("missing shared app in {s}", .{path});
        try collectQuoted(alloc, source, &.{ .{ .lit = "." }, .{ .any = &.{ "name", "title", "label", "path", "action" } }, .ws, .{ .lit = "=" }, .ws, .{ .lit = "\"" } }, 4, &labels);
        try collectQuoted(alloc, source, &.{ .{ .lit = "." }, .{ .any = &.{ "name", "path" } }, .ws, .{ .lit = "=" }, .ws, .{ .lit = "\"" } }, 6, &identities);
    }
    // Include new adapters too.
    for (files.keys(), files.values()) |path, source| {
        if (!std.mem.startsWith(u8, path, "hosts/") or listed(&host_files, path)) continue;
        for (identities.keys()) |value| if (contains(source, value)) {
            try errors.add("app-specific platform file {s}", .{path});
            break;
        };
    }
    for (host_files ++ entries ++ renderers) |path| {
        const source = files.get(path).?;
        const code = if (std.mem.endsWith(u8, path, ".zig")) beforeTests(source) else source;
        for (labels.keys()) |label| if (quotes(code, label))
            try errors.add("app literal copied into {s}: {s}", .{ path, label });
        if (has(code, &.{ .edge, .{ .lit = "data-theme" }, .ws, .{ .lit = "=" } }, .exact) or contains(code, "@tagName(app.theme)"))
            try errors.add("palette identity leaked into {s}", .{path});
    }
    // Renderers draw app nodes. They add no header, launcher or brand of their
    // own. Typed palette buttons and app-authored nodes remain ordinary content.
    for (renderers ++ [_][]const u8{stylesheet}) |path| {
        const code = beforeTests(files.get(path).?);
        if (has(code, &.{ .{ .lit = "<header" }, .edge }, .exact) or
            has(code, &.{ .{ .lit = ".burin" }, .ws, .{ .opt = &.{ .{ .lit = ">" }, .ws } }, .{ .lit = "header" }, .edge }, .exact))
            try errors.add("implicit header in {s}", .{path});
        var lines = std.mem.splitScalar(u8, code, '\n');
        while (lines.next()) |line| {
            const names_app = has(line, &.{ .edge, .{ .lit = "app.name" }, .edge }, .exact) and !contains(line, "show_name");
            const adds_launcher = has(line, &.{ .edge, .{ .lit = "app." }, .{ .any = &.{ "commands", "command_label" } }, .edge }, .exact) and contains(line, "\"<");
            if (names_app or adds_launcher) try errors.add("implicit shell control in {s}", .{path});
        }
        const opening = "pub const DocumentOptions = struct {";
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, code, at, opening)) |start| {
            const body = start + opening.len;
            const end = std.mem.indexOfPos(u8, code, body, "\n};") orelse break;
            if (has(code[body..end], &.{ .edge, .{ .any = &.{ "header", "brand", "logo" } }, .{ .opt = &.{ .{ .lit = "_" }, .{ .word = 1 } } }, .ws, .{ .lit = ":" } }, .exact))
                try errors.add("private renderer option in {s}", .{path});
            at = end + "\n};".len;
        }
    }
    return errors.list.items;
}

/// Reads text with LF line endings, so a CRLF checkout is judged the same way.
fn readText(alloc: Allocator, io: Io, path: []const u8) ![]const u8 {
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(max_file_bytes)) catch |err| {
        std.debug.print("{s}: {t}\n", .{ path, err });
        return err;
    };
    if (!std.unicode.utf8ValidateSlice(bytes)) {
        std.debug.print("{s}: not UTF-8\n", .{path});
        return error.InvalidUtf8;
    }
    return std.mem.replaceOwned(u8, alloc, bytes, "\r\n", "\n");
}

/// Adds every regular file below `root`. Template contents stay empty because
/// only their names matter; the audited ones are already loaded.
fn addTree(alloc: Allocator, io: Io, files: *Files, root: []const u8, suffixes: ?[]const []const u8) !void {
    var dir = try Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(alloc);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        switch (entry.kind) {
            .file => {},
            .sym_link => if ((dir.statFile(io, entry.path, .{}) catch continue).kind != .file) continue,
            else => continue,
        }
        const path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ root, entry.path });
        std.mem.replaceScalar(u8, path, '\\', '/');
        const wanted = suffixes orelse {
            const slot = try files.getOrPut(alloc, path);
            if (!slot.found_existing) slot.value_ptr.* = "";
            continue;
        };
        if (hasSuffix(path, wanted)) try files.put(alloc, path, try readText(alloc, io, path));
    }
}

const Mutation = struct { path: []const u8, text: []const u8, reason: []const u8 };

const Mutator = struct {
    alloc: Allocator,
    files: Files,
    list: std.ArrayList(Mutation) = .empty,

    fn write(self: *Mutator, path: []const u8, text: []const u8, reason: []const u8) !void {
        try self.list.append(self.alloc, .{ .path = path, .text = text, .reason = reason });
    }

    fn append(self: *Mutator, path: []const u8, extra: []const u8, reason: []const u8) !void {
        try self.write(path, try std.mem.concat(self.alloc, u8, &.{ self.files.get(path).?, extra }), reason);
    }

    /// Text that is no longer there leaves the file unchanged, which then
    /// fails as a missed mutation.
    fn replace(self: *Mutator, path: []const u8, old: []const u8, new: []const u8, reason: []const u8) !void {
        try self.write(path, try std.mem.replaceOwned(u8, self.alloc, self.files.get(path).?, old, new), reason);
    }
};

/// Mutations exercise the real inputs without writing the checkout.
fn mutations(alloc: Allocator, files: Files) ![]const Mutation {
    var m: Mutator = .{ .alloc = alloc, .files = files };
    try m.replace("build.zig.zon", "\"scripts/etch_preview_gen.zig\"", "\"missing\"", "missing package input scripts/etch_preview_gen.zig");
    try m.replace("build.zig.zon", "\"tests/etch_preview_media.zig\"", "\"missing\"", "missing package input tests/etch_preview_media.zig");
    try m.replace(entries[3], "@import(\"application\")", "@import(\"other\")", "local UI");
    try m.append(entries[3], "\nconst fork = ui.App{ .pages = &.{} };", "local UI");
    try m.append(core, "\npub const Theme = enum { light, dark };", "closed framework");
    try m.replace(core, "?Tokens = null", "Tokens = .{}", "tokens must");
    try m.replace("build.zig", "app_source, \"src/component_abi.zig\"", "native_only, \"src/component_abi.zig\"", "different app");
    try m.append(app_files[0], "\nconst view = @import(\"ios.zig\");", "platform-specific");
    try m.write("hosts/ios/Fork.swift", "Text(\"Postmark\")", "app-specific platform file");
    try m.append(host_files[4], "\nbutton.setText(\"Inbox\");", "app literal");
    try m.append(entries[2], "\nconst second = ui.App{ .pages = &.{} };", "local UI");
    try m.append(entries[0], "\nconst fork = ui.App{ .pages = &.{} };", "local UI");
    try m.replace(core, "show_name: bool = false", "show_name: bool = true", "implicit shell default");
    try m.replace(core, "panel: []const Node = &.{},", "", "legacy opt-in");
    try m.append(app_files[2], "\nconst web = @embedFile(\"workspace.html\");", "platform-specific UI");
    try m.write("examples/templates/workspace_ios.swift", "Text(\"Today\")", "platform-specific template");
    try m.replace(renderers[0], "writeAll(\"<nav>\")", "writeAll(\"<header><nav>\")", "implicit header");
    try m.append(stylesheet, ".burin header b{font-weight:700}", "implicit header");
    try m.replace(renderers[0], "\" data-burin-command-ui\");", "\" data-burin-command-ui\");\n    if (app.commands.len != 0) try out.writeAll(\"<button data-burin-commands=\\\"launcher\\\">\");", "implicit shell");
    try m.replace(renderers[1], "if (self.app.show_name) y +=", "y +=", "implicit shell");
    try m.replace(renderers[0], "fragments: bool = false,", "fragments: bool = false,\n    brand: Text = \"\",", "private renderer");
    return m.list.items;
}

fn rejects(errors: []const []const u8, reason: []const u8) bool {
    for (errors) |text| if (std.mem.startsWith(u8, text, reason)) return true;
    return false;
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const io = init.io;
    var files: Files = .empty;
    for (app_files ++ entries ++ preview ++ host_files ++ renderers ++ [_][]const u8{ core, "build.zig", "build.zig.zon" }) |path|
        try files.put(alloc, path, try readText(alloc, io, path));
    try addTree(alloc, io, &files, "hosts", &host_source);
    try addTree(alloc, io, &files, "examples/templates", null);

    const errors = try audit(alloc, files);
    if (errors.len != 0) {
        for (errors) |text| std.debug.print("{s}\n", .{text});
        std.process.exit(1);
    }

    var extended = try files.clone(alloc);
    try extended.put(alloc, "examples/templates/new_layout.zig", "");
    try extended.put(alloc, "examples/templates/assets/mark.svg", "");
    if ((try audit(alloc, extended)).len != 0)
        std.process.fatal("editable templates must accept new Zig layouts and assets", .{});

    const list = try mutations(alloc, files);
    for (list) |mutation| {
        // Each audit copies most inputs, so release that memory before the next one.
        var scratch: std.heap.ArenaAllocator = .init(init.gpa);
        defer scratch.deinit();
        var mutant = try files.clone(scratch.allocator());
        try mutant.put(scratch.allocator(), mutation.path, mutation.text);
        if (!rejects(try audit(scratch.allocator(), mutant), mutation.reason))
            std.process.fatal("missed mutation: {s} ({s})", .{ mutation.path, mutation.reason });
    }
    var buffer: [128]u8 = undefined;
    const line = try std.fmt.bufPrint(&buffer, "Component architecture passed, {d} mutations rejected\n", .{list.len});
    try Io.File.stdout().writeStreamingAll(io, line);
}
