//! Checks the installed authoring CLI's directed trial. Run from the repository
//! root after `zig build author -Dsluice=false -j2`.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const cli = "zig-out/bin/burin-author" ++ builtin.os.tag.exeFileExt(builtin.cpu.arch);

const Case = struct { family: []const u8, layout: []const u8, allowed: []const u8, answer: []const u8, label: []const u8 };

const cases = [_]Case{
    .{ .family = "editorial", .layout = "stacked", .allowed = "reserve,book", .answer = "reserve", .label = "Reserve seats" },
    .{ .family = "instrument", .layout = "compact", .allowed = "book", .answer = "book", .label = "Book seats" },
    .{ .family = "gallery", .layout = "inline_row", .allowed = "hold,reserve", .answer = "hold", .label = "Hold seats" },
};

const Trial = struct {
    alloc: Allocator,
    io: Io,

    fn invoke(self: Trial, args: []const []const u8) !std.process.RunResult {
        const argv = try std.mem.concat(self.alloc, []const u8, &.{ &.{cli}, args });
        return std.process.run(self.alloc, self.io, .{ .argv = argv });
    }

    /// Accepted input prints only to stdout and prints the same bytes twice.
    fn success(self: Trial, args: []const []const u8) ![]const u8 {
        const result = try self.invoke(args);
        errdefer report(args, result);
        try expect(result.term.success() and result.stderr.len == 0 and result.stdout.len != 0);
        try expect(std.mem.eql(u8, result.stdout, (try self.invoke(args)).stdout));
        return result.stdout;
    }

    /// Rejected input prints one diagnostic whose replay fails the same way.
    fn reject(self: Trial, args: []const []const u8, code: []const u8) !Value {
        const result = try self.invoke(args);
        errdefer report(args, result);
        try expect(failed(result));
        const diagnostic = try self.parse(result.stderr);
        try expect(isText(try field(diagnostic, "error"), code));
        const hint = try field(diagnostic, "hint");
        try expect(hint == .string and hint.string.len != 0);
        const replay = try field(diagnostic, "replay");
        try expect(replay == .array and replay.array.items.len == args.len);
        for (replay.array.items, args) |item, arg| try expect(isText(item, arg));
        const again = try self.invoke(args);
        try expect(failed(again) and std.mem.eql(u8, again.stderr, result.stderr));
        return field(diagnostic, "menu");
    }

    fn parse(self: Trial, text: []const u8) !Value {
        return std.json.parseFromSliceLeaky(Value, self.alloc, text, .{});
    }

    fn join(self: Trial, head: []const []const u8, tail: []const []const u8) ![]const []const u8 {
        return std.mem.concat(self.alloc, []const u8, &.{ head, tail });
    }
};

fn expect(ok: bool) !void {
    if (!ok) return error.UnexpectedResult;
}

fn failed(result: std.process.RunResult) bool {
    return result.term == .exited and result.term.exited == 1 and result.stdout.len == 0;
}

fn report(args: []const []const u8, result: std.process.RunResult) void {
    std.debug.print("burin-author", .{});
    for (args) |arg| std.debug.print(" '{s}'", .{arg});
    std.debug.print(" {f}\nstdout:\n{s}\nstderr:\n{s}\n", .{ result.term, result.stdout, result.stderr });
}

fn field(value: Value, name: []const u8) !Value {
    if (value != .object) return error.UnexpectedResult;
    return value.object.get(name) orelse error.UnexpectedResult;
}

fn isText(value: Value, text: []const u8) bool {
    return value == .string and std.mem.eql(u8, value.string, text);
}

fn same(a: Value, b: Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    switch (a) {
        .array => |list| {
            if (list.items.len != b.array.items.len) return false;
            for (list.items, b.array.items) |left, right| if (!same(left, right)) return false;
            return true;
        },
        .object => |map| {
            if (map.count() != b.object.count()) return false;
            for (map.keys(), map.values()) |key, value| if (!same(value, b.object.get(key) orelse return false)) return false;
            return true;
        },
        .string => |text| return std.mem.eql(u8, text, b.string),
        .number_string => |text| return std.mem.eql(u8, text, b.number_string),
        .null => return true,
        inline .bool, .integer, .float => |value, tag| return value == @field(b, @tagName(tag)),
    }
}

fn checkMenu(menu: Value, case: Case) !void {
    try expect(isText(try field(menu, "family"), case.family) and isText(try field(menu, "layout"), case.layout));
    const choices = try field(menu, "choices");
    try expect(choices == .array);
    const ids: []const []const u8 = if (std.mem.eql(u8, case.family, "editorial")) &.{ "reserve", "book" } else &.{case.answer};
    try expect(choices.array.items.len == ids.len);
    var found = false;
    for (choices.array.items, ids) |item, id| {
        try expect(isText(try field(item, "id"), id));
        if (std.mem.eql(u8, id, case.answer))
            found = item.object.count() == 2 and isText(try field(item, "action"), case.label);
    }
    try expect(found);
}

/// Creates a private directory below TMPDIR, or the system default.
fn makeTemp(alloc: Allocator, io: Io, env: *const std.process.Environ.Map) ![]const u8 {
    const base = for ([_][]const u8{ "TMPDIR", "TEMP", "TMP" }) |name| {
        if (env.get(name)) |value| if (value.len != 0) break value;
    } else "/tmp";
    var random: [8]u8 = undefined;
    io.random(&random);
    const path = try std.fmt.allocPrint(alloc, "{s}/burin-trial-{x}", .{ base, &random });
    const Permissions = Io.File.Permissions;
    try Io.Dir.cwd().createDir(io, path, if (@hasDecl(Permissions, "fromMode")) .fromMode(0o700) else .default_dir);
    return path;
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const io = init.io;
    const trial: Trial = .{ .alloc = alloc, .io = io };
    const cwd = Io.Dir.cwd();

    const tmp_path = try makeTemp(alloc, io, init.environ_map);
    defer cwd.deleteTree(io, tmp_path) catch |err| std.debug.print("{s}: {t}\n", .{ tmp_path, err });
    var tmp = try cwd.openDir(io, tmp_path, .{});
    defer tmp.close(io);
    var here = try cwd.openDir(io, "examples/authoring", .{});
    defer here.close(io);
    for ([_][]const u8{ "event.zig", "repair.zig", "family.zig" }) |name|
        try here.copyFile(name, tmp, name, io, .{});
    try tmp.createDirPath(io, "family");
    var family = try here.openDir(io, "family", .{ .iterate = true });
    defer family.close(io);
    var walker = try family.walk(alloc);
    defer walker.deinit();
    while (try walker.next(io)) |entry| if (entry.kind == .file)
        try family.copyFile(entry.path, tmp, try std.fs.path.join(alloc, &.{ "family", entry.path }), io, .{ .make_path = true });

    var checks: Io.Writer.Allocating = .init(alloc);
    try checks.writer.writeAll("const std = @import(\"std\");\nconst ui = @import(\"event.zig\");\n");
    for (cases) |case| {
        const args: []const []const u8 = &.{ "direct", case.family, case.layout, case.allowed };
        const menu = try trial.parse(try trial.success(args));
        try checkMenu(menu, case);
        const wrong = if (std.mem.eql(u8, case.family, "gallery")) "book" else "hold";
        try expect(same(try trial.reject(try trial.join(args, &.{wrong}), "DisallowedAction"), menu));
        try expect(same(try trial.reject(try trial.join(args, &.{"book\"\n.gallery"}), "UnknownAction"), menu));
        _ = try trial.reject(try trial.join(args, &.{ case.answer, "stacked" }), "InvalidArguments");
        const module = try std.fmt.allocPrint(alloc, "{s}.zig", .{case.family});
        try tmp.writeFile(io, .{ .sub_path = module, .data = try trial.success(try trial.join(args, &.{case.answer})) });
        try checks.writer.print(
            \\test "{0s}" {{
            \\    const e = @import("{0s}.zig").poster;
            \\    try std.testing.expect(e.family == .{0s} and e.policy == .{1s});
            \\    try std.testing.expectEqualStrings("{2s}", e.action);
            \\    try ui.verify(e);
            \\}}
            \\
        , .{ case.family, case.layout, case.label });
        const line = try std.fmt.allocPrint(alloc, "{s} {s} {s} accepted, {s} rejected and replayed\n", .{ case.family, case.layout, case.answer, wrong });
        try Io.File.stdout().writeStreamingAll(io, line);
    }

    _ = try trial.reject(&.{ "direct", "other", "stacked", "all" }, "UnknownFamily");
    _ = try trial.reject(&.{ "direct", "gallery", "prefer_inline", "all" }, "UnknownLayout");
    for ([_][]const u8{ "", "book,", "all,hold", "bogus" }) |value|
        _ = try trial.reject(&.{ "direct", "editorial", "compact", value }, "InvalidAllowList");
    _ = try trial.reject(&.{ "direct", "gallery", "compact", "book,book" }, "DuplicateAction");
    const row: []const []const u8 = &.{ "direct", "instrument", "inline_row" };
    const empty = try field(try trial.reject(try trial.join(row, &.{"reserve"}), "NoFit"), "choices");
    try expect(empty == .array and empty.array.items.len == 0);
    const full = try trial.parse(try trial.success(try trial.join(row, &.{"all"})));
    try expect(same(try trial.reject(try trial.join(row, &.{ "all", "reserve" }), "NoFit"), full));

    try tmp.writeFile(io, .{ .sub_path = "trial.zig", .data = checks.written() });
    try tmp.writeFile(io, .{ .sub_path = "options.zig", .data = "pub const enable_sluice = false;\n" });
    const root = try cwd.realPathFileAlloc(io, "src/root.zig", alloc);
    var compile = try std.process.spawn(io, .{
        .argv = &.{
            "zig",                               "test",                "-j2",
            "--dep",                             "burin",               "-Mroot=trial.zig",
            "--dep",                             "burin_build_options", try std.mem.concat(alloc, u8, &.{ "-Mburin=", root }),
            "-Mburin_build_options=options.zig",
        },
        .cwd = .{ .dir = tmp },
    });
    if (!(try compile.wait(io)).success()) return error.CapturedModulesFailed;
}
