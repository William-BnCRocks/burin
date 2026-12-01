//! Bounded, zero-heap asynchronous event inbox and wake-hook boundary.
//! Bridges background I/O loops (such as Sluice HTTP/SSE feeds or native OS timers)
//! into Burin's deterministic UI kernel without blocking frames or breaking replay.

const std = @import("std");
const assert = std.debug.assert;

pub const MAX_EVENT_PAYLOAD: usize = 256;

pub const EventKind = enum(u8) {
    none = 0,
    network_chunk = 1,
    sse_message = 2,
    stream_eof = 3,
    stream_error = 4,
    timer_tick = 5,
    custom = 6,
};

/// Fixed-size typed async event record suitable for SPSC ring transport and deterministic replay.
pub const AsyncEvent = struct {
    kind: EventKind = .none,
    stream_id: u32 = 0,
    seq: u64 = 0,
    timestamp_ns: u64 = 0,
    status_code: i32 = 0,
    payload_len: u16 = 0,
    payload: [MAX_EVENT_PAYLOAD]u8 = @splat(0),

    pub fn init(kind: EventKind, stream_id: u32, seq: u64, timestamp_ns: u64, data: []const u8) error{PayloadTooLarge}!AsyncEvent {
        if (data.len > MAX_EVENT_PAYLOAD) return error.PayloadTooLarge;
        var ev: AsyncEvent = .{
            .kind = kind,
            .stream_id = stream_id,
            .seq = seq,
            .timestamp_ns = timestamp_ns,
            .payload_len = @intCast(data.len),
        };
        if (data.len > 0) @memcpy(ev.payload[0..data.len], data);
        return ev;
    }

    pub fn payloadSlice(self: *const AsyncEvent) []const u8 {
        const len: usize = @min(@as(usize, self.payload_len), MAX_EVENT_PAYLOAD);
        return self.payload[0..len];
    }
};

/// Platform-agnostic wake callback invoked when an async producer enqueues an event
/// (e.g., `PostMessageW(WM_APP)` on Win32, `CFRunLoopSourceSignal` on macOS/iOS, `eventfd` on Linux).
pub const WakeHook = struct {
    ctx: ?*anyopaque = null,
    wake_fn: ?*const fn (ctx: ?*anyopaque) void = null,

    pub fn signal(self: *const WakeHook) void {
        if (self.wake_fn) |f| f(self.ctx);
    }
};

/// Static-capacity, lock-free single-producer / single-consumer (SPSC) ring buffer
/// with an optional platform wake hook and drop counter for backpressure observability.
pub fn EventInbox(comptime capacity: usize) type {
    comptime {
        assert(capacity >= 2);
        assert((capacity & (capacity - 1)) == 0);
    }

    return struct {
        const Self = @This();
        const MASK: usize = capacity - 1;

        slots: [capacity]AsyncEvent = @splat(.{}),
        head: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        tail: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        dropped: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
        wake_hook: WakeHook = .{},

        pub fn reset(self: *Self) void {
            self.head.store(0, .release);
            self.tail.store(0, .release);
            self.dropped.store(0, .release);
        }

        pub fn setWakeHook(self: *Self, hook: WakeHook) void {
            self.wake_hook = hook;
        }

        pub fn len(self: *const Self) usize {
            var attempts: usize = 0;
            while (attempts < 4) : (attempts += 1) {
                const t1 = self.tail.load(.acquire);
                const h = self.head.load(.acquire);
                const t2 = self.tail.load(.acquire);
                if (t1 == t2) {
                    const diff = h -% t1;
                    return @min(diff, capacity);
                }
            }
            const t = self.tail.load(.acquire);
            const h = self.head.load(.acquire);
            const diff = h -% t;
            return if (diff > capacity) 0 else diff;
        }

        pub fn available(self: *const Self) usize {
            return capacity - self.len();
        }

        pub fn droppedCount(self: *const Self) u64 {
            return self.dropped.load(.acquire);
        }

        /// Enqueues `ev` from a producer thread or I/O callback and triggers `wake_hook` on success.
        /// Never blocks or allocates; increments `dropped` and returns `error.InboxFull` on overflow.
        pub fn push(self: *Self, ev: AsyncEvent) error{InboxFull}!void {
            const h = self.head.load(.monotonic);
            const t = self.tail.load(.acquire);
            if ((h -% t) >= capacity) {
                _ = self.dropped.fetchAdd(1, .monotonic);
                return error.InboxFull;
            }
            self.slots[h & MASK] = ev;
            self.head.store(h +% 1, .release);
            self.wake_hook.signal();
        }

        /// Pops the oldest queued event on the UI/kernel consumer thread.
        pub fn pop(self: *Self) ?AsyncEvent {
            const t = self.tail.load(.monotonic);
            const h = self.head.load(.acquire);
            if (t == h) return null;
            const ev = self.slots[t & MASK];
            self.tail.store(t +% 1, .release);
            return ev;
        }

        /// Drains up to `out.len` events in FIFO order for deterministic frame-start ingestion.
        pub fn drainInto(self: *Self, out: []AsyncEvent) usize {
            var count: usize = 0;
            while (count < out.len) {
                const ev = self.pop() orelse break;
                out[count] = ev;
                count += 1;
            }
            return count;
        }
    };
}

/// Deterministic bounded event log for recording and replaying async I/O feeds in headless simulation tests.
pub fn EventLog(comptime max_events: usize) type {
    comptime {
        assert(max_events > 0);
    }

    return struct {
        const Self = @This();

        entries: [max_events]AsyncEvent = @splat(.{}),
        delivered: [max_events]bool = @splat(false),
        count: usize = 0,
        cursor: usize = 0,
        truncated: bool = false,

        pub fn reset(self: *Self) void {
            @memset(&self.delivered, false);
            self.count = 0;
            self.cursor = 0;
            self.truncated = false;
        }

        pub fn record(self: *Self, ev: AsyncEvent) void {
            if (self.count < max_events) {
                var idx = self.count;
                while (idx > 0 and self.entries[idx - 1].timestamp_ns > ev.timestamp_ns) : (idx -= 1) {
                    self.entries[idx] = self.entries[idx - 1];
                    self.delivered[idx] = self.delivered[idx - 1];
                }
                self.entries[idx] = ev;
                self.delivered[idx] = false;
                self.count += 1;
            } else {
                self.truncated = true;
            }
        }

        pub fn rewind(self: *Self) void {
            @memset(&self.delivered, false);
            self.cursor = 0;
        }

        /// Replays all recorded events with `timestamp_ns <= up_to_ns` into `inbox`.
        pub fn replayUpTo(self: *Self, inbox: anytype, up_to_ns: u64) usize {
            var pushed: usize = 0;
            var i: usize = 0;
            while (i < self.count) : (i += 1) {
                if (self.delivered[i]) continue;
                const ev = self.entries[i];
                if (ev.timestamp_ns > up_to_ns) break;
                inbox.push(ev) catch break;
                self.delivered[i] = true;
                self.cursor = i + 1;
                pushed += 1;
            }
            return pushed;
        }
    };
}

test "event inbox enforces bounded SPSC capacity, invokes wake hook, and replays deterministically" {
    const WakeCounter = struct {
        count: u32 = 0,
        fn onWake(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.count += 1;
        }
    };

    var wc: WakeCounter = .{};
    var inbox: EventInbox(4) = .{};
    inbox.setWakeHook(.{ .ctx = &wc, .wake_fn = WakeCounter.onWake });

    const e1 = try AsyncEvent.init(.sse_message, 7, 1, 1000, "data: hello");
    const e2 = try AsyncEvent.init(.network_chunk, 7, 2, 2000, "chunk-2");
    const e3 = try AsyncEvent.init(.stream_eof, 7, 3, 3000, "");
    const e4 = try AsyncEvent.init(.timer_tick, 0, 4, 4000, "");
    const e5 = try AsyncEvent.init(.custom, 0, 5, 5000, "overflow");

    try inbox.push(e1);
    try inbox.push(e2);
    try inbox.push(e3);
    try inbox.push(e4);
    try std.testing.expectError(error.InboxFull, inbox.push(e5));
    try std.testing.expectEqual(@as(u64, 1), inbox.droppedCount());
    try std.testing.expectEqual(@as(u32, 4), wc.count);

    var drained: [4]AsyncEvent = undefined;
    const n = inbox.drainInto(&drained);
    try std.testing.expectEqual(@as(usize, 4), n);
    try std.testing.expectEqualStrings("data: hello", drained[0].payloadSlice());
    try std.testing.expectEqual(@as(usize, 0), inbox.len());

    // Deterministic EventLog replay up to timestamp 2500ns replays e1 and e2 only.
    var log: EventLog(8) = .{};
    for (drained[0..n]) |ev| log.record(ev);
    log.rewind();
    const replayed = log.replayUpTo(&inbox, 2500);
    try std.testing.expectEqual(@as(usize, 2), replayed);
    try std.testing.expectEqual(@as(u64, 1), inbox.pop().?.seq);
    try std.testing.expectEqual(@as(u64, 2), inbox.pop().?.seq);
    try std.testing.expect(inbox.pop() == null);
    try std.testing.expectEqual(@as(usize, 4), inbox.available());

    // Out-of-order timestamps recorded into EventLog still replay in chronological order.
    log.reset();
    log.record(e3);
    log.record(e1);
    log.record(e2);
    log.rewind();
    try std.testing.expectEqual(@as(usize, 2), log.replayUpTo(&inbox, 2500));
    try std.testing.expectEqual(@as(u64, 1), inbox.pop().?.seq);
    try std.testing.expectEqual(@as(u64, 2), inbox.pop().?.seq);
}
