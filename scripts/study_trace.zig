//! Measure compositor cadence in a single-window Chrome startup trace.
//! Usage: zig run scripts/study_trace.zig -- path/to/trace.json
const std = @import("std");
const Event = struct {
    name: []const u8,
    ph: []const u8,
    ts: f64,
    pid: i64,
    tid: i64,
};

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const args = try init.minimal.args.toSlice(alloc);
    if (args.len != 2) return error.ExpectedOneTrace;
    const data = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], alloc, .limited(128 * 1024 * 1024));
    const trace = try std.json.parseFromSlice(struct { traceEvents: []const Event }, alloc, data, .{ .ignore_unknown_fields = true });
    var swaps: std.ArrayList(f64) = .empty;
    var first: ?Event = null;
    for (trace.value.traceEvents) |event| {
        if (!std.mem.eql(u8, event.name, "Display::DrawAndSwap") or !std.mem.eql(u8, event.ph, "X")) continue;
        if (first) |source| {
            if (event.pid != source.pid or event.tid != source.tid) return error.MixedCompositors;
        } else first = event;
        try swaps.append(alloc, event.ts);
    }
    const result = try cadence(swaps.items);
    std.debug.print("{s}: {d} intervals, {d:.2}s, {d:.2} swaps/s, p95 {d:.2} ms\n", .{
        args[1], result.n, result.seconds, @as(f64, @floatFromInt(result.n)) / result.seconds, result.p95_ms,
    });
}

const Sample = struct { n: usize, seconds: f64, p95_ms: f64 };

fn cadence(times: []f64) !Sample {
    if (times.len < 2) return error.TooFewSwaps;
    std.mem.sort(f64, times, {}, std.sort.asc(f64));
    var start: usize = 0;
    while (start < times.len and times[start] - times[0] < 1_000_000) start += 1;
    const active = times[start..];
    if (active.len < 2) return error.TooFewSwaps;
    const seconds = (active[active.len - 1] - active[0]) / 1e6;
    if (seconds < 2) return error.TooShort;
    const intervals = active[0 .. active.len - 1];
    for (intervals, active[1..]) |*prev, next| prev.* = (next - prev.*) / 1000;
    std.mem.sort(f64, intervals, {}, std.sort.asc(f64));
    return .{ .n = intervals.len, .seconds = seconds, .p95_ms = intervals[(intervals.len * 95 - 1) / 100] };
}

test "exclude startup and retain long frames" {
    var times = [_]f64{ 0, 999999, 1e6, 4e6, 1.5e6, 2e6 };
    const result = try cadence(&times);
    try std.testing.expectEqual(3, result.n);
    try std.testing.expectEqual(3, result.seconds);
    try std.testing.expectEqual(2000, result.p95_ms);
    try std.testing.expectError(error.TooFewSwaps, cadence(times[0..1]));
}
