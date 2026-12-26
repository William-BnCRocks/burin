//! Aggregate `--prestage` browser runs without conflating display and tick rates.
//! Usage: `zig run tests/live_refresh/compare.zig -- <results-dir>`
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const json = std.json;

const max_file_bytes = 64 * 1024 * 1024;
const expected_ticks = [_]i64{ 32, 96, 160, 224 };
const max_module_bytes: i64 = 65536;

fn getObject(val: json.Value) !json.ObjectMap {
    return switch (val) {
        .object => |o| o,
        else => error.InvalidShape,
    };
}

fn getArray(val: json.Value) ![]const json.Value {
    return switch (val) {
        .array => |a| a.items,
        else => error.InvalidShape,
    };
}

fn getString(obj: json.ObjectMap, key: []const u8) ![]const u8 {
    const val = obj.get(key) orelse return error.MissingField;
    return switch (val) {
        .string => |s| s,
        else => error.InvalidShape,
    };
}

fn getBool(obj: json.ObjectMap, key: []const u8) !bool {
    const val = obj.get(key) orelse return error.MissingField;
    return switch (val) {
        .bool => |b| b,
        else => error.InvalidShape,
    };
}

fn getBoolOpt(obj: json.ObjectMap, key: []const u8, default: bool) bool {
    const val = obj.get(key) orelse return default;
    return switch (val) {
        .bool => |b| b,
        else => default,
    };
}

fn getInt(obj: json.ObjectMap, key: []const u8) !i64 {
    const val = obj.get(key) orelse return error.MissingField;
    return switch (val) {
        .integer => |n| n,
        else => error.InvalidShape,
    };
}

fn getNumber(obj: json.ObjectMap, key: []const u8) !f64 {
    const val = obj.get(key) orelse return error.MissingField;
    return switch (val) {
        .float => |f| f,
        .integer => |n| @floatFromInt(n),
        else => error.InvalidShape,
    };
}

fn valueNumber(val: json.Value) !f64 {
    return switch (val) {
        .float => |f| f,
        .integer => |n| @floatFromInt(n),
        else => error.InvalidShape,
    };
}

fn round4(x: f64) f64 {
    return @round(x * 10000.0) / 10000.0;
}

fn round3(x: f64) f64 {
    return @round(x * 1000.0) / 1000.0;
}

fn p95(alloc: Allocator, values: []f64) !f64 {
    if (values.len == 0) return error.EmptySeries;
    const copy = try alloc.dupe(f64, values);
    std.mem.sort(f64, copy, {}, std.sort.asc(f64));
    const idx_f = @ceil(0.95 * @as(f64, @floatFromInt(copy.len)));
    const idx: usize = @intFromFloat(idx_f);
    return round4(copy[idx - 1]);
}

fn valueEqual(a: json.Value, b: json.Value) bool {
    return switch (a) {
        .null => b == .null,
        .bool => |av| b == .bool and av == b.bool,
        .integer => |av| switch (b) {
            .integer => |bv| av == bv,
            .float => |bv| @as(f64, @floatFromInt(av)) == bv,
            else => false,
        },
        .float => |av| switch (b) {
            .float => |bv| av == bv,
            .integer => |bv| av == @as(f64, @floatFromInt(bv)),
            else => false,
        },
        .number_string => |av| b == .number_string and std.mem.eql(u8, av, b.number_string),
        .string => |av| b == .string and std.mem.eql(u8, av, b.string),
        .array => |av| blk: {
            if (b != .array or av.items.len != b.array.items.len) break :blk false;
            for (av.items, b.array.items) |ai, bi| {
                if (!valueEqual(ai, bi)) break :blk false;
            }
            break :blk true;
        },
        .object => |av| blk: {
            if (b != .object or av.count() != b.object.count()) break :blk false;
            var it = av.iterator();
            while (it.next()) |entry| {
                const bv = b.object.get(entry.key_ptr.*) orelse break :blk false;
                if (!valueEqual(entry.value_ptr.*, bv)) break :blk false;
            }
            break :blk true;
        },
    };
}

fn formatValueKey(alloc: Allocator, val: json.Value) ![]const u8 {
    return switch (val) {
        .string => |s| try alloc.dupe(u8, s),
        .integer => |n| try std.fmt.allocPrint(alloc, "{d}", .{n}),
        .float => |f| try std.fmt.allocPrint(alloc, "{d}", .{f}),
        .bool => |b| try alloc.dupe(u8, if (b) "true" else "false"),
        else => error.InvalidShape,
    };
}

fn collectEventField(alloc: Allocator, rows: []const json.ObjectMap, key: []const u8) ![]f64 {
    var out: std.ArrayList(f64) = .empty;
    for (rows) |row| {
        const events = try getArray(row.get("events") orelse return error.MissingField);
        for (events) |ev| {
            const obj = try getObject(ev);
            try out.append(alloc, try getNumber(obj, key));
        }
    }
    return out.items;
}

fn collectRowField(alloc: Allocator, rows: []const json.ObjectMap, key: []const u8) ![]f64 {
    var out: std.ArrayList(f64) = .empty;
    for (rows) |row| {
        try out.append(alloc, try getNumber(row, key));
    }
    return out.items;
}

fn writeSummary(alloc: Allocator, rows: []const json.ObjectMap, out: *Io.Writer) !void {
    const remote = getBoolOpt(rows[0], "remote", false);
    var swaps: usize = 0;
    var late: i64 = 0;
    var late_swaps: usize = 0;
    var raf_sum: f64 = 0;
    var raf_count: usize = 0;
    var module_bytes: i64 = 0;

    for (rows) |row| {
        const events = try getArray(row.get("events") orelse return error.MissingField);
        const raw = try getObject(row.get("raw") orelse return error.MissingField);
        const raf = try getArray(raw.get("rAF") orelse return error.MissingField);
        const late_arr = try getArray(raw.get("late") orelse return error.MissingField);
        const rate = try getNumber(row, "rate");
        const budget = 1000.0 / rate;
        late += try getInt(row, "overBudget");
        swaps += events.len;
        for (raf) |t| {
            raf_sum += try valueNumber(t);
            raf_count += 1;
        }
        for (events) |ev| {
            const obj = try getObject(ev);
            const tick: usize = @intCast(try getInt(obj, "tick"));
            if (try valueNumber(late_arr[tick]) > budget) late_swaps += 1;
            if (remote) module_bytes += try getInt(obj, "byteLength");
        }
    }

    const raf_hz = round3(1000.0 * @as(f64, @floatFromInt(raf_count)) / raf_sum);
    try out.writeAll("{\n");
    if (remote) {
        try out.print("    \"primeP95ms\": {d},\n", .{try p95(alloc, try collectRowField(alloc, rows, "primeMs"))});
        try out.print("    \"startupP95ms\": {d},\n", .{try p95(alloc, try collectRowField(alloc, rows, "startupMs"))});
        try out.print("    \"receiptDrainP95ms\": {d},\n", .{try p95(alloc, try collectRowField(alloc, rows, "receiptDrainMs"))});
        try out.print("    \"verifyP95ms\": {d},\n", .{try p95(alloc, try collectEventField(alloc, rows, "verifyMs"))});
        try out.print("    \"compileP95ms\": {d},\n", .{try p95(alloc, try collectEventField(alloc, rows, "compileMs"))});
        try out.print("    \"arrivalP95ms\": {d},\n", .{try p95(alloc, try collectEventField(alloc, rows, "arrivalMs"))});
        try out.print("    \"moduleBytes\": {d},\n", .{module_bytes});
    }
    try out.print("    \"ticks\": {d},\n", .{256 * rows.len});
    try out.print("    \"swaps\": {d},\n", .{swaps});
    try out.print("    \"late\": {d},\n", .{late});
    try out.print("    \"lateSwaps\": {d},\n", .{late_swaps});
    try out.print("    \"rafHz\": {d},\n", .{raf_hz});
    try out.print("    \"boundaryP95ms\": {d},\n", .{try p95(alloc, try collectEventField(alloc, rows, "exchangeMs"))});
    try out.print("    \"activateP95ms\": {d},\n", .{try p95(alloc, try collectEventField(alloc, rows, "activationMs"))});
    try out.print("    \"prepareP95ms\": {d},\n", .{try p95(alloc, try collectEventField(alloc, rows, "prepareMs"))});
    try out.print("    \"waitP95ms\": {d}\n", .{try p95(alloc, try collectEventField(alloc, rows, "waitMs"))});
    try out.writeAll("  }");
}

fn writeCompare(alloc: Allocator, rows: []const json.ObjectMap, out: *Io.Writer) !void {
    var blocking: std.ArrayList(json.ObjectMap) = .empty;
    var prestage: std.ArrayList(json.ObjectMap) = .empty;
    for (rows) |row| {
        if (try getBool(row, "prestage")) {
            try prestage.append(alloc, row);
        } else {
            try blocking.append(alloc, row);
        }
    }
    try out.writeAll("{\n  \"blocking\": ");
    try writeSummary(alloc, blocking.items, out);
    try out.writeAll(",\n  \"prestage\": ");
    try writeSummary(alloc, prestage.items, out);
    try out.writeAll("\n}");
}

/// `live.mjs` counts the GPU timer samples that it had to drop. One is enough to refuse a run.
fn requireNoInvalidSamples(row: json.ObjectMap) !void {
    const val = row.get("invalid") orelse return error.MissingField;
    const none = switch (val) {
        .integer => |n| n == 0,
        .bool => |b| !b,
        else => return error.InvalidShape,
    };
    if (!none) return error.IncompleteGpuTiming;
}

fn validatePair(pair: [2]json.ObjectMap, pins: ?[]const json.Value) !void {
    const p0 = pair[0].get("proof") orelse return error.MissingField;
    const p1 = pair[1].get("proof") orelse return error.MissingField;
    const r0 = pair[0].get("records") orelse return error.MissingField;
    const r1 = pair[1].get("records") orelse return error.MissingField;
    if (!valueEqual(p0, p1) or !valueEqual(r0, r1)) return error.ProjectionMismatch;

    for (pair, 0..) |row, i| {
        const rate = try getNumber(row, "rate");
        const live = try getBool(row, "live");
        const prestage = try getBool(row, "prestage");
        if (rate == 0 or !live or prestage != (i == 1)) return error.ExpectedPairedLiveRuns;

        const events = try getArray(row.get("events") orelse return error.MissingField);
        const raw = try getObject(row.get("raw") orelse return error.MissingField);
        const late = try getArray(raw.get("late") orelse return error.MissingField);
        if (events.len != expected_ticks.len or late.len != 256) return error.BadUpdateSchedule;
        for (events, expected_ticks) |ev, tick| {
            const obj = try getObject(ev);
            if (try getInt(obj, "tick") != tick) return error.BadUpdateSchedule;
        }

        const remote = getBoolOpt(row, "remote", false);
        if ((pins != null) != remote) return error.MixedDeliveryModes;
        if (pins) |pin_list| {
            if (events.len != pin_list.len) return error.UnexpectedDeliveredModules;
            for (events, pin_list) |ev, pin| {
                const obj = try getObject(ev);
                const digest = obj.get("digest") orelse return error.UnexpectedDeliveredModules;
                const byte_len = try getInt(obj, "byteLength");
                if (!valueEqual(digest, pin) or byte_len <= 0 or byte_len > max_module_bytes) {
                    return error.UnexpectedDeliveredModules;
                }
            }
        }

        const mode = try getString(row, "mode");
        if (!std.mem.eql(u8, mode, "semantic")) {
            try requireNoInvalidSamples(row);
            const gpu = try getArray(raw.get("gpu") orelse return error.MissingField);
            if (gpu.len != 256) return error.IncompleteGpuTiming;
        }
    }
}

fn loadJson(alloc: Allocator, io: Io, path: []const u8) !json.Value {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(max_file_bytes));
    return try json.parseFromSliceLeaky(json.Value, alloc, bytes, .{});
}

fn compareDir(alloc: Allocator, io: Io, root: []const u8, out: *Io.Writer) !void {
    const manifest_path = try std.fs.path.join(alloc, &.{ root, "manifest.json" });
    const manifest = try getObject(try loadJson(alloc, io, manifest_path));
    const pins: ?[]const json.Value = if (manifest.get("pins")) |p| switch (p) {
        .null => null,
        .array => |a| if (a.items.len > 0) a.items else null,
        else => return error.InvalidShape,
    } else null;

    if (pins != null) {
        const hashes = try getObject(manifest.get("hashes") orelse return error.MissingField);
        var buf: [32]u8 = undefined;
        for (2..6) |n| {
            const key = try std.fmt.bufPrint(&buf, "/live-{d}.wasm", .{n});
            if (hashes.contains(key)) return error.ClientContainsReplacementAssets;
        }
    }

    var dir = try Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, "-prestage.json")) {
            try names.append(alloc, try alloc.dupe(u8, entry.name));
        }
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.less);
    if (names.items.len == 0) return error.NoPairedPrestageTrials;

    var rows: std.ArrayList(json.ObjectMap) = .empty;
    for (names.items) |name| {
        const staged_path = try std.fs.path.join(alloc, &.{ root, name });
        const live_name = try std.mem.replaceOwned(u8, alloc, name, "prestage", "live");
        const live_path = try std.fs.path.join(alloc, &.{ root, live_name });
        const live_row = try getObject(try loadJson(alloc, io, live_path));
        const staged_row = try getObject(try loadJson(alloc, io, staged_path));
        const pair = [2]json.ObjectMap{ live_row, staged_row };
        try validatePair(pair, pins);
        try rows.append(alloc, pair[0]);
        try rows.append(alloc, pair[1]);
    }

    try out.writeAll("{\n  \"all\": ");
    try writeCompare(alloc, rows.items, out);
    inline for ([_][]const u8{ "width", "rate", "mode", "scene" }) |field| {
        var keys: std.ArrayList([]const u8) = .empty;
        for (rows.items) |row| {
            const k = try formatValueKey(alloc, row.get(field) orelse return error.MissingField);
            var found = false;
            for (keys.items) |existing| {
                if (std.mem.eql(u8, existing, k)) {
                    found = true;
                    break;
                }
            }
            if (!found) try keys.append(alloc, k);
        }
        std.mem.sort([]const u8, keys.items, {}, struct {
            fn less(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.less);
        for (keys.items) |key| {
            var group: std.ArrayList(json.ObjectMap) = .empty;
            for (rows.items) |row| {
                const k = try formatValueKey(alloc, row.get(field) orelse return error.MissingField);
                if (std.mem.eql(u8, k, key)) try group.append(alloc, row);
            }
            try out.print(",\n  \"{s}:{s}\": ", .{ field, key });
            try writeCompare(alloc, group.items, out);
        }
    }
    try out.writeAll("\n}\n");
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, alloc);
    defer args.deinit();
    _ = args.next();
    const root = args.next() orelse return error.MissingResultsDir;
    var buf: [65536]u8 = undefined;
    var stdout_file = Io.File.stdout().writer(init.io, &buf);
    try compareDir(alloc, init.io, root, &stdout_file.interface);
    try stdout_file.interface.flush();
}

/// Validates a well-formed GPU pair whose prestage row ends with `extra`.
fn validateTestPair(extra: []const u8, gpu_len: usize) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var pair: [2]json.ObjectMap = undefined;
    for (&pair, 0..) |*row, i| {
        var text: Io.Writer.Allocating = .init(alloc);
        const w = &text.writer;
        try w.print("{{\"proof\":1,\"records\":2,\"rate\":60,\"live\":true,\"prestage\":{},\"mode\":\"gpu\",\"events\":[", .{i == 1});
        for (expected_ticks, 0..) |tick, n| try w.print("{s}{{\"tick\":{d}}}", .{ if (n == 0) "" else ",", tick });
        try w.writeAll("],\"raw\":{\"late\":[");
        for (0..256) |n| try w.writeAll(if (n == 0) "0" else ",0");
        try w.writeAll("],\"gpu\":[");
        for (0..gpu_len) |n| try w.writeAll(if (n == 0) "1" else ",1");
        try w.print("]}}{s}}}", .{if (i == 1) extra else ",\"invalid\":0"});
        row.* = try getObject(try json.parseFromSliceLeaky(json.Value, alloc, text.written(), .{}));
    }
    return validatePair(pair, null);
}

test "a GPU run needs a complete set of valid timer samples" {
    const expectError = std.testing.expectError;
    try validateTestPair(",\"invalid\":0", 256);
    try validateTestPair(",\"invalid\":false", 256);
    try expectError(error.IncompleteGpuTiming, validateTestPair(",\"invalid\":1", 256));
    try expectError(error.IncompleteGpuTiming, validateTestPair(",\"invalid\":true", 256));
    try expectError(error.IncompleteGpuTiming, validateTestPair(",\"invalid\":0", 255));
    try expectError(error.MissingField, validateTestPair("", 256));
    try expectError(error.InvalidShape, validateTestPair(",\"invalid\":null", 256));
}
