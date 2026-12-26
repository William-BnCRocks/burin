const std = @import("std");

pub const list_path = "non_zig_allow.zon";

/// Why a browser or script file may stay. New behavior and tests belong in Zig.
pub const Category = enum {
    /// Runtime code that a browser can only load as JavaScript, CSS or HTML.
    platform_shim,
    /// Harnesses, drivers and reports that a Zig port will replace.
    legacy_remove,
    /// An example page used as test data.
    example_fixture,
};

pub const Entry = struct {
    path: []const u8,
    /// Required for the extensions in `governed_extensions`, rejected elsewhere.
    category: ?Category = null,
    reason: []const u8,
};

pub const List = struct {
    entries: []const Entry,
};

pub const Finding = struct {
    path: []const u8,
    rule: []const u8,
};

pub const rule_unlisted = "non-Zig file is not in non_zig_allow.zon: port it to Zig or list the integration that needs it";
pub const rule_stale = "non_zig_allow.zon lists a file that does not exist";
pub const rule_needless = "non_zig_allow.zon lists a file that needs no allowance";
pub const rule_reason = "non_zig_allow.zon entry needs a reason";
pub const rule_order = "non_zig_allow.zon entries must be unique and sorted by path";
pub const rule_category = "non_zig_allow.zon entry for a browser or script file needs a category";
pub const rule_ungoverned = "non_zig_allow.zon category is only for browser and script files";
pub const rule_ratchet = "too many legacy_remove entries: port one to Zig instead, and never raise max_legacy_remove";

/// How many files may still wait for a Zig port. Lower it with every port.
pub const max_legacy_remove = 27;

const inert_extensions = [_][]const u8{ ".zig", ".zon", ".md", ".svg", ".png", ".ttf", ".geojson", ".hex" };
const inert_names = [_][]const u8{ "LICENSE", ".gitattributes", ".gitignore" };
const governed_extensions = [_][]const u8{ ".py", ".pyi", ".js", ".mjs", ".cjs", ".jsx", ".ts", ".mts", ".cts", ".tsx", ".html", ".htm", ".css" };

/// Zig, documentation and data need no allowance. Unknown extensions do.
pub fn isInert(path: []const u8) bool {
    const name = std.fs.path.basenamePosix(path);
    for (inert_names) |inert| if (std.mem.eql(u8, name, inert)) return true;
    if (std.mem.endsWith(u8, name, ".LICENSE")) return true;
    for (inert_extensions) |ext| if (std.mem.endsWith(u8, name, ext)) return true;
    return false;
}

/// Browser and script files, which must say why they are not Zig.
pub fn isGoverned(path: []const u8) bool {
    for (governed_extensions) |ext| if (std.ascii.endsWithIgnoreCase(path, ext)) return true;
    return false;
}

/// Prints how many governed files the list allows, by category.
pub fn writeSummary(entries: []const Entry, out: *std.Io.Writer) std.Io.Writer.Error!void {
    var counts: std.EnumArray(Category, usize) = .initFill(0);
    var total: usize = 0;
    for (entries) |entry| if (entry.category) |category| {
        counts.getPtr(category).* += 1;
        total += 1;
    };
    try out.print("non_zig: {d} allowlisted (", .{total});
    for (std.enums.values(Category), 0..) |category, i| {
        if (i > 0) try out.writeAll(", ");
        try out.print("{d} {t}", .{ counts.get(category), category });
    }
    try out.writeAll(")\n");
}

/// Compares the reviewed list with every audited file. Both directions fail,
/// so the list can neither miss a file nor outlive one.
pub fn check(
    alloc: std.mem.Allocator,
    entries: []const Entry,
    files: []const []const u8,
    findings: *std.ArrayList(Finding),
) std.mem.Allocator.Error!void {
    var present: std.StringHashMapUnmanaged(void) = .empty;
    defer present.deinit(alloc);
    for (files) |path| try present.put(alloc, path, {});

    var listed: std.StringHashMapUnmanaged(void) = .empty;
    defer listed.deinit(alloc);
    for (entries, 0..) |entry, i| {
        try listed.put(alloc, entry.path, {});
        if (i > 0 and std.mem.order(u8, entries[i - 1].path, entry.path) != .lt)
            try findings.append(alloc, .{ .path = entry.path, .rule = rule_order });
        if (std.mem.trim(u8, entry.reason, " \t\r\n").len == 0)
            try findings.append(alloc, .{ .path = entry.path, .rule = rule_reason });
        if (isGoverned(entry.path) != (entry.category != null))
            try findings.append(alloc, .{ .path = entry.path, .rule = if (entry.category == null) rule_category else rule_ungoverned });
        if (isInert(entry.path))
            try findings.append(alloc, .{ .path = entry.path, .rule = rule_needless })
        else if (!present.contains(entry.path))
            try findings.append(alloc, .{ .path = entry.path, .rule = rule_stale });
    }
    var legacy_count: usize = 0;
    for (entries) |entry| legacy_count += @intFromBool(entry.category == .legacy_remove);
    if (legacy_count > max_legacy_remove)
        try findings.append(alloc, .{ .path = list_path, .rule = rule_ratchet });
    for (files) |path| {
        if (!isInert(path) and !listed.contains(path))
            try findings.append(alloc, .{ .path = path, .rule = rule_unlisted });
    }
}

fn expectRules(entries: []const Entry, files: []const []const u8, expected: []const Finding) !void {
    const alloc = std.testing.allocator;
    var findings: std.ArrayList(Finding) = .empty;
    defer findings.deinit(alloc);
    try check(alloc, entries, files, &findings);
    try std.testing.expectEqual(expected.len, findings.items.len);
    for (expected, findings.items) |want, got| {
        try std.testing.expectEqualStrings(want.path, got.path);
        try std.testing.expectEqualStrings(want.rule, got.rule);
    }
}

test "listed non-Zig files and unlisted inert files pass" {
    try expectRules(
        &.{ .{ .path = "hosts/a.c", .reason = "OS shim" }, .{ .path = "hosts/b.mjs", .category = .platform_shim, .reason = "Browser API" } },
        &.{ "hosts/a.c", "hosts/b.mjs", "src/a.zig", "demo/a.svg", "LICENSE", "tests/fixtures/Font.LICENSE" },
        &.{},
    );
}

test "every way the list can drift is reported" {
    try expectRules(&.{}, &.{"tests/new.py"}, &.{.{ .path = "tests/new.py", .rule = rule_unlisted }});
    try expectRules(&.{}, &.{"src/new.mjs"}, &.{.{ .path = "src/new.mjs", .rule = rule_unlisted }});
    try expectRules(&.{}, &.{"tools/unknown.xyz"}, &.{.{ .path = "tools/unknown.xyz", .rule = rule_unlisted }});
    try expectRules(&.{}, &.{"Makefile"}, &.{.{ .path = "Makefile", .rule = rule_unlisted }});
    try expectRules(&.{.{ .path = "gone.c", .reason = "OS shim" }}, &.{}, &.{.{ .path = "gone.c", .rule = rule_stale }});
    try expectRules(
        &.{.{ .path = "gone.py", .category = .legacy_remove, .reason = "Driver" }},
        &.{},
        &.{.{ .path = "gone.py", .rule = rule_stale }},
    );
    try expectRules(&.{.{ .path = "a.CSS", .reason = "Styles" }}, &.{"a.CSS"}, &.{.{ .path = "a.CSS", .rule = rule_category }});
    try expectRules(
        &.{.{ .path = "a.c", .category = .legacy_remove, .reason = "OS shim" }},
        &.{"a.c"},
        &.{.{ .path = "a.c", .rule = rule_ungoverned }},
    );
    try expectRules(&.{.{ .path = "a.c", .reason = " \t" }}, &.{"a.c"}, &.{.{ .path = "a.c", .rule = rule_reason }});
    try expectRules(&.{.{ .path = "a.zig", .reason = "none" }}, &.{"a.zig"}, &.{.{ .path = "a.zig", .rule = rule_needless }});
    try expectRules(
        &.{ .{ .path = "b.c", .reason = "x" }, .{ .path = "a.c", .reason = "x" }, .{ .path = "a.c", .reason = "x" } },
        &.{ "a.c", "b.c" },
        &.{ .{ .path = "a.c", .rule = rule_order }, .{ .path = "a.c", .rule = rule_order } },
    );
}

test "the summary counts governed files by category" {
    var buffer: [128]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try writeSummary(&.{
        .{ .path = "a.c", .reason = "OS shim" },
        .{ .path = "a.js", .category = .platform_shim, .reason = "Browser API" },
        .{ .path = "a.py", .category = .legacy_remove, .reason = "Driver" },
        .{ .path = "b.py", .category = .legacy_remove, .reason = "Driver" },
    }, &out);
    try std.testing.expectEqualStrings("non_zig: 3 allowlisted (1 platform_shim, 2 legacy_remove, 0 example_fixture)\n", out.buffered());
}

test "one legacy_remove entry above the ratchet fails" {
    var names: [max_legacy_remove + 1][16]u8 = undefined;
    var entries: [names.len]Entry = undefined;
    var files: [names.len][]const u8 = undefined;
    for (&names, &entries, &files, 0..) |*name, *entry, *file, i| {
        file.* = try std.mem.print(name, "tests/{d:0>4}.py", .{i});
        entry.* = .{ .path = file.*, .category = .legacy_remove, .reason = "Driver" };
    }
    try expectRules(entries[0..max_legacy_remove], files[0..max_legacy_remove], &.{});
    try expectRules(&entries, &files, &.{.{ .path = list_path, .rule = rule_ratchet }});
    // Only that category counts.
    entries[0].category = .platform_shim;
    try expectRules(&entries, &files, &.{});
}
