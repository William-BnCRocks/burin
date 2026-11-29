const std = @import("std");
const assert = std.debug.assert;

pub const PERF_HISTORY: u32 = 128;

pub const FrameSample = struct {
    frame_index: u64 = 0,
    layout_ns: u32 = 0,
    spring_ns: u32 = 0,
    paint_ns: u32 = 0,
    node_count: u32 = 0,
    instance_count: u32 = 0,
    active_springs: u32 = 0,
    damage_pct: f32 = 0.0,
};

pub const Percentiles = struct {
    p50_ns: u32,
    p95_ns: u32,
    p99_ns: u32,
    max_ns: u32,
};

/// Bounded ring-buffer performance profiler computing exact frame counts and percentiles
/// with zero heap allocations.
pub const PerfRing = struct {
    samples: [PERF_HISTORY]FrameSample = @splat(.{}),
    head: u32 = 0,
    count: u32 = 0,

    pub fn reset(self: *PerfRing) void {
        self.head = 0;
        self.count = 0;
    }

    pub fn record(self: *PerfRing, sample: FrameSample) void {
        self.samples[self.head] = sample;
        self.head = (self.head + 1) % PERF_HISTORY;
        if (self.count < PERF_HISTORY) self.count += 1;
    }

    /// Computes p50, p95, p99, and max total frame time (layout + spring + paint) in ns.
    pub fn totalTimePercentiles(self: *const PerfRing) Percentiles {
        if (self.count == 0) return .{ .p50_ns = 0, .p95_ns = 0, .p99_ns = 0, .max_ns = 0 };

        var sorted: [PERF_HISTORY]u32 = undefined;
        var i: u32 = 0;
        while (i < self.count) : (i += 1) {
            const s = self.samples[i];
            sorted[i] = s.layout_ns +| s.spring_ns +| s.paint_ns;
        }
        // Insertion sort on <= 128 u32s: zero recursion, zero allocation, deterministic.
        var a: u32 = 1;
        while (a < self.count) : (a += 1) {
            const key = sorted[a];
            var b: u32 = a;
            while (b > 0 and sorted[b - 1] > key) : (b -= 1) {
                sorted[b] = sorted[b - 1];
            }
            sorted[b] = key;
        }

        const n = self.count;
        return .{
            .p50_ns = sorted[(n * 50) / 100],
            .p95_ns = sorted[@min(n - 1, (n * 95) / 100)],
            .p99_ns = sorted[@min(n - 1, (n * 99) / 100)],
            .max_ns = sorted[n - 1],
        };
    }
};

test "perf ring computes exact percentiles with zero allocations" {
    var pr: PerfRing = .{};
    var i: u32 = 1;
    while (i <= 100) : (i += 1) {
        pr.record(.{
            .frame_index = i,
            .layout_ns = i * 100,
            .spring_ns = 50,
            .paint_ns = 50,
        });
    }
    const pct = pr.totalTimePercentiles();
    try std.testing.expectEqual(@as(u32, 5200), pct.p50_ns);
    try std.testing.expectEqual(@as(u32, 9700), pct.p95_ns);
    try std.testing.expectEqual(@as(u32, 10100), pct.max_ns);
}
