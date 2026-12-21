const std = @import("std");
const t = std.testing;
const Rows = @import("burin").ui.Rows;

// Filters may count calls here only so tests can measure work.
var evaluations: usize = 0;

const Cell = struct {
    value: u8,

    const Filters = struct {
        pub fn even(c: *const Cell) bool {
            evaluations += 1;
            return c.value % 2 == 0;
        }
        pub fn rare(c: *const Cell) bool {
            evaluations += 1;
            return c.value % 16 == 0;
        }
        pub fn none(c: *const Cell) bool {
            evaluations += 1;
            return c.value == 255;
        }
    };
};

fn matches(comptime Store: type, filter: Store.Filter, cell: Cell) bool {
    return switch (filter) {
        .even => cell.value % 2 == 0,
        .rare => cell.value % 16 == 0,
        .none => cell.value == 255,
    };
}

/// The reference: plain arrays, every query a full scan.
fn Naive(comptime capacity: usize) type {
    return struct {
        keys: [capacity]u32 = undefined,
        cells: [capacity]Cell = undefined,
        len: usize = 0,
    };
}

const Op = union(enum) {
    insert: struct { position: usize, key: u32, value: u8 },
    replace: struct { position: usize, value: u8 },
    remove: usize,
    swap: [2]usize,
    move: [2]usize,
    clear,
};

fn randomOp(random: std.Random, len: usize, capacity: usize) Op {
    // Positions run one past the end and keys come from a small pool, so
    // bounds, duplicates and reused keys all occur often.
    const position = random.uintAtMost(usize, len);
    const other = random.uintAtMost(usize, len);
    const key = random.uintAtMost(u32, @intCast(capacity * 2 + 2));
    return switch (random.uintLessThan(u8, 41)) {
        0...13 => .{ .insert = .{ .position = position, .key = key, .value = random.int(u8) } },
        14...21 => .{ .replace = .{ .position = position, .value = random.int(u8) } },
        22...29 => .{ .remove = position },
        30...34 => .{ .swap = .{ position, other } },
        35...39 => .{ .move = .{ position, other } },
        else => .clear,
    };
}

fn applyNaive(naive: anytype, op: Op) !void {
    const capacity = naive.keys.len;
    const n = naive.len;
    switch (op) {
        .insert => |i| {
            if (i.position > n) return error.OutOfBounds;
            if (n == capacity) return error.Full;
            for (naive.keys[0..n]) |k| if (k == i.key) return error.DuplicateKey;
            var j = n;
            while (j > i.position) : (j -= 1) {
                naive.keys[j] = naive.keys[j - 1];
                naive.cells[j] = naive.cells[j - 1];
            }
            naive.keys[i.position] = i.key;
            naive.cells[i.position] = .{ .value = i.value };
            naive.len += 1;
        },
        .replace => |r| {
            if (r.position >= n) return error.OutOfBounds;
            naive.cells[r.position] = .{ .value = r.value };
        },
        .remove => |p| {
            if (p >= n) return error.OutOfBounds;
            for (p..n - 1) |j| {
                naive.keys[j] = naive.keys[j + 1];
                naive.cells[j] = naive.cells[j + 1];
            }
            naive.len -= 1;
        },
        .swap => |s| {
            if (s[0] >= n or s[1] >= n) return error.OutOfBounds;
            std.mem.swap(u32, &naive.keys[s[0]], &naive.keys[s[1]]);
            std.mem.swap(Cell, &naive.cells[s[0]], &naive.cells[s[1]]);
        },
        .move => |m| {
            if (m[0] >= n or m[1] >= n) return error.OutOfBounds;
            const key = naive.keys[m[0]];
            const cell = naive.cells[m[0]];
            try applyNaive(naive, .{ .remove = m[0] });
            try applyNaive(naive, .{ .insert = .{ .position = m[1], .key = key, .value = cell.value } });
        },
        .clear => naive.len = 0,
    }
}

fn apply(store: anytype, op: Op) !void {
    switch (op) {
        .insert => |i| try store.insert(i.position, i.key, .{ .value = i.value }),
        .replace => |r| try store.replace(r.position, .{ .value = r.value }),
        .remove => |p| _ = try store.remove(p),
        .swap => |s| try store.swap(s[0], s[1]),
        .move => |m| try store.move(m[0], m[1]),
        .clear => store.clear(),
    }
}

fn expectSame(store: anytype, naive: anytype) !void {
    const Store = @TypeOf(store.*);
    const n = naive.len;
    try t.expectEqual(n, store.len);
    for (0..n) |p| {
        try t.expectEqual(naive.keys[p], store.key(p));
        try t.expectEqual(naive.cells[p], store.row(p).*);
        try t.expectEqual(p, store.find(naive.keys[p]).?);
    }
    const before = evaluations;
    for ([_]?Store.Filter{ null, .even, .rare, .none }) |filter| {
        var total: usize = 0;
        var it = store.iterate(filter, 0);
        for (0..n) |p| {
            if (filter != null and !matches(Store, filter.?, naive.cells[p])) continue;
            try t.expectEqual(p, it.next().?.position);
            total += 1;
        }
        try t.expectEqual(null, it.next());
        try t.expectEqual(total, store.count(filter));
        // Every start and end, including past the end.
        for (0..n + 2) |s| {
            var want_next: ?usize = null;
            for (s..@max(s, n)) |p| {
                if (filter == null or matches(Store, filter.?, naive.cells[p])) {
                    want_next = p;
                    break;
                }
            }
            try t.expectEqual(want_next, store.next(filter, s));
            var want_previous: ?usize = null;
            for (0..@min(s, n)) |p| {
                if (filter == null or matches(Store, filter.?, naive.cells[p])) want_previous = p;
            }
            try t.expectEqual(want_previous, store.previous(filter, s));
        }
    }
    try t.expectEqual(before, evaluations);
}

fn expectUnchanged(store: anytype, snapshot: anytype) !void {
    try t.expectEqual(snapshot.len, store.len);
    try t.expectEqualSlices(u32, snapshot.keys[0..snapshot.len], store.keys[0..store.len]);
    try t.expectEqualSlices(@TypeOf(store.slots[0]), snapshot.slots[0..snapshot.len], store.slots[0..store.len]);
    try t.expectEqual(snapshot.members, store.members);
    for (0..store.len) |p| try t.expectEqual(snapshot.row(p).*, store.row(p).*);
}

fn exercise(comptime capacity: usize, seed: u64, comptime steps: usize) !void {
    const Store = Rows(Cell, capacity, Cell.Filters);
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var store: Store = .{};
    var naive: Naive(capacity) = .{};
    var log: [steps]Op = undefined;
    var copy: Store = undefined;
    var copy_naive: Naive(capacity) = undefined;

    for (&log, 0..) |*op, step| {
        // Fill towards capacity first so the full and word-edge cases occur.
        op.* = if (step < capacity + 4 and step % 4 != 3)
            .{ .insert = .{ .position = random.uintAtMost(usize, naive.len), .key = @intCast(step), .value = random.int(u8) } }
        else
            randomOp(random, naive.len, capacity);
        const snapshot = store;
        const evaluated = evaluations;
        const want = applyNaive(&naive, op.*);
        const got = apply(&store, op.*);
        if (want) |_| try got else |err| {
            try t.expectError(err, got);
            try expectUnchanged(&store, &snapshot);
            try t.expectEqual(evaluated, evaluations);
        }
        // Only the changed row is classified, once per filter.
        const classified: usize = if (want) |_| switch (op.*) {
            .insert, .replace => 3,
            else => 0,
        } else |_| 0;
        try t.expectEqual(evaluated + classified, evaluations);
        try expectSame(&store, &naive);
        if (step == steps / 2) {
            copy = store;
            copy_naive = naive;
        }
    }

    // A by-value copy keeps working on its own.
    try expectSame(&copy, &copy_naive);
    for (log[0..8]) |op| {
        const want = applyNaive(&copy_naive, op);
        if (want) |_| try apply(&copy, op) else |err| try t.expectError(err, apply(&copy, op));
        try expectSame(&copy, &copy_naive);
    }
    try expectSame(&store, &naive);

    // Cold replay of the same log, and a rebuild from the final rows, both
    // land on the same observable state and the same membership.
    var replay: Store = .{};
    for (log) |op| apply(&replay, op) catch {};
    try expectSame(&replay, &naive);
    try t.expectEqual(store.members, replay.members);
    var rebuilt: Store = .{};
    for (0..naive.len) |p| try rebuilt.append(naive.keys[p], naive.cells[p]);
    try expectSame(&rebuilt, &naive);
    try t.expectEqual(store.members, rebuilt.members);
}

test "seeded operations match a naive scan at word boundaries" {
    inline for (.{ 1, 2, 63, 64, 65, 130 }) |capacity| {
        for (0..4) |seed| try exercise(capacity, seed * 7919 + capacity, 400);
    }
}

test "lengths 0, 1, 63, 64 and 65 keep membership across words" {
    const Store = Rows(Cell, 130, Cell.Filters);
    for ([_]usize{ 0, 1, 63, 64, 65 }) |len| {
        var store: Store = .{};
        var naive: Naive(130) = .{};
        for (0..len) |i| {
            // Rare rows sit at both sides of each word edge.
            const value: u8 = if (i == 0 or i == 62 or i == 63 or i == 64) 16 else 1;
            try store.append(@intCast(i + 100), .{ .value = value });
            try applyNaive(&naive, .{ .insert = .{ .position = i, .key = @intCast(i + 100), .value = value } });
        }
        try expectSame(&store, &naive);
        for ([_]Op{
            .{ .insert = .{ .position = @min(len, 63), .key = 1, .value = 32 } },
            .{ .insert = .{ .position = @min(len, 64), .key = 2, .value = 3 } },
            .{ .move = .{ 0, len + 1 } },
            .{ .move = .{ len + 1, 0 } },
            .{ .swap = .{ 0, len + 1 } },
            .{ .remove = @min(len, 63) },
            .{ .remove = 0 },
            .{ .replace = .{ .position = len, .value = 0 } },
        }) |op| {
            const want = applyNaive(&naive, op);
            if (want) |_| try apply(&store, op) else |err| try t.expectError(err, apply(&store, op));
            try expectSame(&store, &naive);
        }
    }
}

test "bulk initialization preserves shuffled rows and filter positions" {
    const Store = Rows(Cell, 65, Cell.Filters);
    var entries: [65]Store.Entry = undefined;
    var naive: Naive(65) = .{ .len = entries.len };
    for (&entries, 0..) |*entry, i| {
        const key: u32 = if (i == 64) std.math.maxInt(u32) else @intCast(i * 17 % 64);
        entry.* = .{ .key = key, .row = .{ .value = @intCast(i) } };
        naive.keys[i] = key;
        naive.cells[i] = entry.row;
    }
    const before = evaluations;
    const store = try Store.init(&entries);
    try t.expectEqual(before + 3 * entries.len, evaluations);
    try expectSame(&store, &naive);
}

test "bulk initialization checks duplicates only within capacity before filtering" {
    const Store = Rows(Cell, 3, Cell.Filters);
    const a: Store.Entry = .{ .key = 0, .row = .{ .value = 1 } };
    const b: Store.Entry = .{ .key = std.math.maxInt(u32), .row = .{ .value = 2 } };
    const c: Store.Entry = .{ .key = 1, .row = .{ .value = 3 } };
    const before = evaluations;
    try t.expectError(error.DuplicateKey, Store.init(&.{ a, b, a }));
    try t.expectError(error.DuplicateKey, Store.init(&.{ a, b, a, c }));
    try t.expectError(error.Full, Store.init(&.{ a, b, c, a }));
    try t.expectEqual(before, evaluations);
}

test "rejected calls change nothing and keys may be reused after removal" {
    const Store = Rows(Cell, 2, Cell.Filters);
    var store: Store = try .init(&.{ .{ .key = 7, .row = .{ .value = 16 } }, .{ .key = 9, .row = .{ .value = 1 } } });
    const full = store;
    try t.expectError(error.Full, store.append(3, .{ .value = 0 }));
    try t.expectError(error.OutOfBounds, store.insert(3, 3, .{ .value = 0 }));
    try t.expectError(error.OutOfBounds, store.replace(2, .{ .value = 0 }));
    try t.expectError(error.OutOfBounds, store.remove(2));
    try t.expectError(error.OutOfBounds, store.swap(0, 2));
    try t.expectError(error.OutOfBounds, store.move(2, 0));
    try expectUnchanged(&store, &full);

    const removed = try store.remove(0);
    try t.expectEqual(Store.Entry{ .key = 7, .row = .{ .value = 16 } }, removed);
    const one = store;
    try t.expectError(error.DuplicateKey, store.insert(0, 9, .{ .value = 0 }));
    try expectUnchanged(&store, &one);
    try t.expectEqual(null, store.next(.rare, 0));

    // The reused key starts with fresh membership at its new position.
    try store.append(7, .{ .value = 3 });
    try t.expectEqual(1, store.find(7).?);
    try t.expectEqual(0, store.count(.rare));
    try t.expectError(error.Full, Store.init(&.{ .{ .key = 1, .row = .{ .value = 0 } }, .{ .key = 2, .row = .{ .value = 0 } }, .{ .key = 3, .row = .{ .value = 0 } } }));
    try t.expectError(error.DuplicateKey, Store.init(&.{ .{ .key = 1, .row = .{ .value = 0 } }, .{ .key = 1, .row = .{ .value = 0 } } }));
}

test "a store without filters is a plain ordered keyed list" {
    const Plain = Rows(u8, 3, struct {});
    var store = comptime Plain.init(&.{ .{ .key = std.math.maxInt(u32), .row = 'a' }, .{ .key = 0, .row = 'b' } }) catch unreachable;
    try store.move(0, 1);
    var it = store.iterate(null, 0);
    try t.expectEqual('b', it.next().?.row.*);
    try t.expectEqual(std.math.maxInt(u32), it.next().?.key);
    try t.expectEqual(null, it.next());
    try t.expectEqual(2, store.count(null));
    try t.expectEqual(1, store.previous(null, 9).?);
}

// A task viewer as an app would write it: one model, an update by key and a
// keyed view of the first visible rows. Search text is not a declared filter,
// so it scans within the indexed filter.
const Task = struct {
    done: bool = false,
    flagged: bool = false,
    title: [16]u8 = @splat(' '),

    const Filters = struct {
        pub fn open(task: *const Task) bool {
            evaluations += 1;
            return !task.done;
        }
        pub fn done(task: *const Task) bool {
            evaluations += 1;
            return task.done;
        }
        pub fn flagged(task: *const Task) bool {
            evaluations += 1;
            return task.flagged;
        }
    };

    fn of(i: usize) Task {
        var task: Task = .{ .flagged = i % 1000 == 999 };
        _ = std.fmt.bufPrint(&task.title, "task {d}", .{i}) catch unreachable;
        return task;
    }
};

const rows_shown = 10;
const tasks_capacity = 10_000;
const Tasks = Rows(Task, tasks_capacity, Task.Filters);

const Model = struct {
    tasks: Tasks = .{},
    filter: ?Tasks.Filter = null,
    query: []const u8 = "",
    next_key: u32 = 1,
    removed: ?Tasks.Entry = null,

    fn visible(model: *const Model, task: *const Task) bool {
        return std.mem.find(u8, &task.title, model.query) != null;
    }
};

const Action = union(enum) { toggle: u32, flag: u32, remove: u32, restore, up: u32, add, filter: ?Tasks.Filter, query: []const u8 };

fn update(model: *Model, action: Action) !void {
    switch (action) {
        .toggle, .flag => |key| {
            const p = model.tasks.find(key) orelse return error.UnknownTask;
            var task = model.tasks.row(p).*;
            if (action == .toggle) task.done = !task.done else task.flagged = !task.flagged;
            try model.tasks.replace(p, task);
        },
        .remove => |key| model.removed = try model.tasks.remove(model.tasks.find(key) orelse return error.UnknownTask),
        .restore => {
            const entry = model.removed orelse return error.NothingRemoved;
            try model.tasks.append(entry.key, entry.row);
            model.removed = null;
        },
        .up => |key| {
            const p = model.tasks.find(key) orelse return error.UnknownTask;
            if (model.tasks.previous(model.filter, p)) |above| try model.tasks.swap(p, above);
        },
        .add => {
            try model.tasks.append(model.next_key, Task.of(model.next_key));
            model.next_key += 1;
        },
        .filter => |filter| model.filter = filter,
        .query => |query| model.query = query,
    }
}

const Shown = struct { key: u32 = 0, done: bool = false };

fn view(model: *const Model, out: *[rows_shown]Shown) usize {
    var shown: usize = 0;
    var it = model.tasks.iterate(model.filter, 0);
    while (shown < rows_shown) {
        const item = it.next() orelse break;
        if (!model.visible(item.row)) continue;
        out[shown] = .{ .key = item.key, .done = item.row.done };
        shown += 1;
    }
    return shown;
}

/// Same model, classified by scanning every row as a plain array would.
fn naiveView(model: *const Model, out: *[rows_shown]Shown) usize {
    var shown: usize = 0;
    for (0..model.tasks.len) |p| {
        if (shown == rows_shown) break;
        const task = model.tasks.row(p);
        if (model.filter) |filter| {
            const member = switch (filter) {
                .open => Task.Filters.open(task),
                .done => Task.Filters.done(task),
                .flagged => Task.Filters.flagged(task),
            };
            if (!member) continue;
        }
        if (!model.visible(task)) continue;
        out[shown] = .{ .key = model.tasks.key(p), .done = task.done };
        shown += 1;
    }
    return shown;
}

/// Renders both ways, checks they agree and returns the scan's evaluations.
fn render(model: *const Model) !usize {
    var indexed: [rows_shown]Shown = @splat(.{});
    var scanned: [rows_shown]Shown = @splat(.{});
    const before = evaluations;
    const n = view(model, &indexed);
    try t.expectEqual(before, evaluations);
    try t.expectEqual(n, naiveView(model, &scanned));
    try t.expectEqualSlices(Shown, scanned[0..n], indexed[0..n]);
    return evaluations - before;
}

test "10k tasks answer rare, common and empty filters without rescanning" {
    const model = try t.allocator.create(Model);
    defer t.allocator.destroy(model);
    model.* = .{};
    const cold = evaluations;
    for (0..tasks_capacity) |_| try update(model, .add);
    // Building classifies each row once per filter, as one full scan per filter would.
    try t.expectEqual(3 * tasks_capacity, evaluations - cold);
    try t.expectError(error.Full, update(model, .add));

    // First query on a rare filter: the scan reaches the last match, the index evaluates nothing.
    try update(model, .{ .filter = .flagged });
    try t.expectEqual(tasks_capacity - 1, try render(model));
    try t.expectEqual(10, model.tasks.count(.flagged));
    // A common filter is cheap either way.
    try update(model, .{ .filter = .open });
    try t.expectEqual(rows_shown, try render(model));
    // No match: the scan reads every row.
    try update(model, .{ .filter = .done });
    try t.expectEqual(tasks_capacity, try render(model));
    try t.expectEqual(null, model.tasks.next(.done, 0));
    // A dynamic query scans only within the indexed filter.
    try update(model, .{ .filter = .flagged });
    try update(model, .{ .query = "task 59" });
    try t.expectEqual(tasks_capacity, try render(model));
    try update(model, .{ .query = "" });

    // Repeated viewers over three filters, one toggle at a time.
    var prng = std.Random.DefaultPrng.init(648);
    const random = prng.random();
    var indexed_work: usize = 0;
    var scanned_work: usize = 0;
    const filters = [_]?Tasks.Filter{ .flagged, .done, null };
    for (0..300) |step| {
        const key = random.uintAtMost(u32, tasks_capacity - 1) + 1;
        const before = evaluations;
        try update(model, if (step % 5 == 0) .{ .flag = key } else .{ .toggle = key });
        indexed_work += evaluations - before;
        for (filters) |filter| {
            try update(model, .{ .filter = filter });
            scanned_work += try render(model);
        }
    }
    try t.expectEqual(300 * 3, indexed_work);
    try t.expectEqual(1_358_553, scanned_work);
}

test "tasks keep identity through reorder, remove, restore and session copies" {
    const model = try t.allocator.create(Model);
    defer t.allocator.destroy(model);
    model.* = .{};
    for (0..200) |_| try update(model, .add);
    try update(model, .{ .toggle = 2 });
    try update(model, .{ .toggle = 4 });
    try update(model, .{ .filter = .done });
    try update(model, .{ .up = 4 });
    _ = try render(model);
    try t.expectEqual(1, model.tasks.find(4).?);
    try t.expectEqual(3, model.tasks.find(2).?);

    // A session updates a copy and publishes it only on success.
    const next = try t.allocator.create(Model);
    defer t.allocator.destroy(next);
    next.* = model.*;
    try update(next, .{ .remove = 4 });
    try t.expectError(error.UnknownTask, update(next, .{ .toggle = 4 }));
    try t.expectEqual(1, next.tasks.count(.done));
    try t.expectEqual(2, model.tasks.count(.done));
    try update(next, .restore);
    try t.expectEqual(199, next.tasks.find(4).?);
    try update(next, .{ .filter = .done });
    var shown: [rows_shown]Shown = undefined;
    try t.expectEqual(2, view(next, &shown));
    try t.expectEqualSlices(Shown, &.{ .{ .key = 2, .done = true }, .{ .key = 4, .done = true } }, shown[0..2]);
    try t.expectError(error.NothingRemoved, update(next, .restore));
    _ = try render(next);
    _ = try render(model);
}
