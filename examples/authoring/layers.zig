//! Bounded app-owned surfaces. No renderer, timer or allocator is required.
const std = @import("std");
const weather = @import("layers/weather.zig");

pub const Dirty = packed struct(u4) {
    data: bool = false,
    viewport: bool = false,
    clock: bool = false,
    input: bool = false,

    fn intersects(a: Dirty, b: Dirty) bool {
        return @as(u4, @bitCast(a)) & @as(u4, @bitCast(b)) != 0;
    }
};

pub const Layer = struct {
    capacity: usize,
    depends: Dirty,
};

/// Id declares back-to-front paint order. Each layer owns a fixed number of
/// Items (e.g. draw commands or bytes). Empty dependencies paint just once.
pub fn Layers(comptime Id: type, comptime Item: type, comptime specs: std.enums.EnumFieldStruct(Id, Layer, null)) type {
    return struct {
        const Self = @This();
        pub const order = std.enums.values(Id);
        pub const Counts = std.enums.EnumFieldStruct(Id, u64, 0);
        const capacity = blk: {
            var total: usize = 0;
            for (order) |id| total += @field(specs, @tagName(id)).capacity;
            break :blk total;
        };

        storage: [capacity]Item = undefined,
        lengths: [order.len]usize = undefined,
        pending: [order.len]bool = @splat(true),
        /// Successful layer paints, including work done before a later failure.
        rebuilds: Counts = .{},

        pub fn invalidate(self: *Self, dirty: Dirty) void {
            inline for (order, 0..) |id, i| {
                if (@field(specs, @tagName(id)).depends.intersects(dirty)) self.pending[i] = true;
            }
        }

        /// Pass every change since the last call. paint(context, id, buffer)
        /// fills a prefix and returns its length. On failure the whole dirty
        /// set stays pending, even when the next call supplies no new changes.
        pub fn update(self: *Self, dirty: Dirty, context: anytype, comptime paint: anytype) !void {
            self.invalidate(dirty);
            var start: usize = 0;
            inline for (order, 0..) |id, i| {
                const end = start + @field(specs, @tagName(id)).capacity;
                if (self.pending[i]) {
                    const buffer = self.storage[start..end];
                    const len = try paint(context, id, buffer);
                    if (len > buffer.len) return error.LayerOverflow;
                    self.lengths[i] = len;
                    @field(self.rebuilds, @tagName(id)) +|= 1;
                }
                start = end;
            }
            self.pending = @splat(false);
        }

        /// Borrowed until the next update. No partial or stale frames.
        pub fn surfaces(self: *const Self) error{DirtyLayers}![order.len][]const Item {
            var result: [order.len][]const Item = undefined;
            var start: usize = 0;
            inline for (order, 0..) |id, i| {
                if (self.pending[i]) return error.DirtyLayers;
                result[i] = self.storage[start..][0..self.lengths[i]];
                start += @field(specs, @tagName(id)).capacity;
            }
            return result;
        }
    };
}

const Chart = Layers(weather.Id, u8, .{
    .map = .{ .capacity = 32768, .depends = .{ .viewport = true } },
    .satellite = .{ .capacity = 512, .depends = .{ .viewport = true, .clock = true } },
    .radar = .{ .capacity = 8192, .depends = .{ .viewport = true, .data = true } },
    .wind = .{ .capacity = 512, .depends = .{ .viewport = true, .clock = true, .data = true } },
    .sweep = .{ .capacity = 512, .depends = .{ .viewport = true, .clock = true } },
    .overlay = .{ .capacity = 8192, .depends = .{ .viewport = true, .input = true } },
});

pub fn demo(w: *std.Io.Writer) !void {
    var chart: Chart = .{};
    try chart.update(.{}, weather.Scene{}, weather.paint);
    try w.writeAll(weather.open);
    for (try chart.surfaces()) |surface| try w.writeAll(surface);
    try w.writeAll("</svg>");
}

const frame_count = 120;
const Work = struct {
    frames: usize = 0,
    full: Chart.Counts = .{},
    isolated: Chart.Counts = .{},
    matched_bytes: u64 = 0,
};

fn measure() !Work {
    var chart: Chart = .{};
    var scene: weather.Scene = .{};
    var work: Work = .{};
    var scratch: [32768]u8 = undefined;
    for (0..frame_count) |frame| {
        const dirty: Dirty = .{
            .clock = frame % 30 != 0,
            .data = frame == 30 or frame == 95,
            .viewport = frame == 60,
            .input = frame == 12 or frame == 95,
        };
        if (dirty.clock) scene.tick += 1;
        if (dirty.data) scene.intensity += 1;
        if (dirty.viewport) scene.pan = 20;
        if (dirty.input) scene.osaka = !scene.osaka;
        try chart.update(dirty, scene, weather.paint);
        const surfaces = try chart.surfaces();
        // The reference bypasses invalidation and the cache entirely.
        inline for (Chart.order, surfaces) |id, surface| {
            const len = try weather.paint(scene, id, &scratch);
            @field(work.full, @tagName(id)) += 1;
            if (!std.mem.eql(u8, scratch[0..len], surface)) return error.CompositionMismatch;
            work.matched_bytes += len;
        }
        work.frames += 1;
    }
    work.isolated = chart.rebuilds;
    return work;
}

fn totalRebuilds(counts: Chart.Counts) u64 {
    var total: u64 = 0;
    inline for (Chart.order) |id| total += @field(counts, @tagName(id));
    return total;
}

pub fn report(w: *std.Io.Writer) !void {
    const work = try measure();
    try std.json.Stringify.value(.{
        .frames = work.frames,
        .full_rebuilds = totalRebuilds(work.full),
        .isolated_rebuilds = totalRebuilds(work.isolated),
        .full_by_layer = work.full,
        .isolated_by_layer = work.isolated,
        .parity = work.frames == frame_count,
        .matched_bytes = work.matched_bytes,
    }, .{}, w);
    try w.writeByte('\n');
}

const testing = std.testing;

test "declaration order, exact capacity, no-op and clock isolation" {
    const Id = enum(u8) { base = 8, dot = 1, empty = 3 };
    const Stack = Layers(Id, u16, .{
        .base = .{ .capacity = 2, .depends = .{ .data = true } },
        .dot = .{ .capacity = 1, .depends = .{ .clock = true } },
        .empty = .{ .capacity = 0, .depends = .{} },
    });
    const paint = struct {
        fn draw(tick: u16, id: Id, out: []u16) !usize {
            switch (id) {
                .base => @memcpy(out, &[_]u16{ 30, 40 }),
                .dot => out[0] = tick,
                .empty => {},
            }
            return out.len;
        }
    }.draw;
    var layers: Stack = .{};
    try testing.expectError(error.DirtyLayers, layers.surfaces());
    try layers.update(.{}, 0, paint);
    try layers.update(.{}, 0, paint);
    for (1..51) |tick| try layers.update(.{ .clock = true }, @as(u16, @intCast(tick)), paint);
    const surfaces = try layers.surfaces();
    try testing.expectEqualSlices(u16, &.{ 30, 40 }, surfaces[0]);
    try testing.expectEqualSlices(u16, &.{50}, surfaces[1]);
    try testing.expectEqual(0, surfaces[2].len);
    try testing.expectEqual(Stack.Counts{ .base = 1, .dot = 51, .empty = 1 }, layers.rebuilds);
}

test "failed paint and overflow keep all affected layers pending through retry" {
    const Id = enum { a, b, c };
    const Stack = Layers(Id, u8, .{
        .a = .{ .capacity = 1, .depends = .{ .data = true } },
        .b = .{ .capacity = 1, .depends = .{ .data = true } },
        .c = .{ .capacity = 1, .depends = .{ .input = true } },
    });
    const paint = struct {
        fn draw(value: u8, id: Id, out: []u8) !usize {
            out[0] = value;
            if (id == .b and value == 2) return error.BadData;
            if (id == .b and value == 3) return 2;
            return 1;
        }
    }.draw;
    var layers: Stack = .{};
    try layers.update(.{}, 1, paint);
    layers.invalidate(.{ .data = true });
    try testing.expectError(error.DirtyLayers, layers.surfaces());
    try testing.expectError(error.BadData, layers.update(.{ .input = true }, 2, paint));
    try testing.expectError(error.DirtyLayers, layers.surfaces());
    try testing.expectError(error.LayerOverflow, layers.update(.{}, 3, paint));
    try testing.expectError(error.DirtyLayers, layers.surfaces());
    try layers.update(.{}, 4, paint);
    for (try layers.surfaces()) |surface| try testing.expectEqualSlices(u8, &.{4}, surface);
    try testing.expectEqual(Stack.Counts{ .a = 4, .b = 2, .c = 2 }, layers.rebuilds);
}

test "demo has six ordered surfaces and propagates capacity errors" {
    var buf: [Chart.capacity + 512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try demo(&w);
    const svg = w.buffered();
    try testing.expect(std.mem.startsWith(u8, svg, "<svg "));
    try testing.expect(std.mem.endsWith(u8, svg, "</svg>"));
    var rest: []const u8 = svg;
    inline for (Chart.order) |id| {
        const token = "data-layer=\"" ++ @tagName(id) ++ "\"";
        rest = rest[(std.mem.indexOf(u8, rest, token) orelse return error.MissingLayer) + token.len ..];
    }
    var tiny = std.Io.Writer.fixed(buf[0..8]);
    try testing.expectError(error.WriteFailed, demo(&tiny));
    try testing.expectError(error.LayerOverflow, weather.paint(.{}, .radar, buf[0..8]));
}

test "each frame matches a fresh paint through data, viewport, input and clock changes" {
    const work = try measure();
    try testing.expectEqual(frame_count, work.frames);
    try testing.expect(work.matched_bytes > 0);
    inline for (Chart.order) |id| try testing.expectEqual(frame_count, @field(work.full, @tagName(id)));
    try testing.expectEqual(Chart.Counts{
        .map = 2,
        .satellite = 118,
        .radar = 4,
        .wind = 119,
        .sweep = 118,
        .overlay = 4,
    }, work.isolated);

    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try report(&w);
    try testing.expect(try std.json.validate(testing.allocator, w.buffered()));
    try testing.expectEqual(1, std.mem.count(u8, w.buffered(), "\n"));
    try testing.expect(std.mem.endsWith(u8, w.buffered(), "\n"));
}
