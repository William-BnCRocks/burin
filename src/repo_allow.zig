const std = @import("std");

pub const list_path = "non_zig_allow.zon";

pub const Entry = struct {
    path: []const u8,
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

const inert_extensions = [_][]const u8{ ".zig", ".zon", ".md", ".svg", ".png", ".ttf", ".geojson", ".hex" };
const inert_names = [_][]const u8{ "LICENSE", ".gitattributes", ".gitignore" };

/// Zig, documentation and data need no allowance. Unknown extensions do.
pub fn isInert(path: []const u8) bool {
    const name = std.fs.path.basenamePosix(path);
    for (inert_names) |inert| if (std.mem.eql(u8, name, inert)) return true;
    if (std.mem.endsWith(u8, name, ".LICENSE")) return true;
    for (inert_extensions) |ext| if (std.mem.endsWith(u8, name, ext)) return true;
    return false;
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
        if (isInert(entry.path))
            try findings.append(alloc, .{ .path = entry.path, .rule = rule_needless })
        else if (!present.contains(entry.path))
            try findings.append(alloc, .{ .path = entry.path, .rule = rule_stale });
    }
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
        &.{ .{ .path = "hosts/a.c", .reason = "OS shim" }, .{ .path = "hosts/b.mjs", .reason = "Browser API" } },
        &.{ "hosts/a.c", "hosts/b.mjs", "src/a.zig", "demo/a.svg", "LICENSE", "tests/fixtures/Font.LICENSE" },
        &.{},
    );
}

test "every way the list can drift is reported" {
    try expectRules(&.{}, &.{"tests/new.py"}, &.{.{ .path = "tests/new.py", .rule = rule_unlisted }});
    try expectRules(&.{}, &.{"tools/unknown.xyz"}, &.{.{ .path = "tools/unknown.xyz", .rule = rule_unlisted }});
    try expectRules(&.{}, &.{"Makefile"}, &.{.{ .path = "Makefile", .rule = rule_unlisted }});
    try expectRules(&.{.{ .path = "gone.c", .reason = "OS shim" }}, &.{}, &.{.{ .path = "gone.c", .rule = rule_stale }});
    try expectRules(&.{.{ .path = "a.c", .reason = " \t" }}, &.{"a.c"}, &.{.{ .path = "a.c", .rule = rule_reason }});
    try expectRules(&.{.{ .path = "a.zig", .reason = "none" }}, &.{"a.zig"}, &.{.{ .path = "a.zig", .rule = rule_needless }});
    try expectRules(
        &.{ .{ .path = "b.c", .reason = "x" }, .{ .path = "a.c", .reason = "x" }, .{ .path = "a.c", .reason = "x" } },
        &.{ "a.c", "b.c" },
        &.{ .{ .path = "a.c", .rule = rule_order }, .{ .path = "a.c", .rule = rule_order } },
    );
}
