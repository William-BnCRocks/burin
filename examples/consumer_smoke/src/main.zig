const std = @import("std");
const burin = @import("burin");

const HOSTILE_STACK_BYTES: usize = 1024 * 1024;

pub const SmokeResult = struct {
    draw_count: usize,
    hit_ok: bool,
    rejected_invalid_inputs: u32,
};

fn runHostileConsumerSuite(alloc: std.mem.Allocator) !SmokeResult {
    const kernel = try alloc.create(burin.kernel.Kernel);
    defer alloc.destroy(kernel);
    kernel.initInPlace(320, 240);

    var rejected: u32 = 0;

    // 1. Hostile node IDs and hierarchy errors must return errors cleanly, never panic.
    if (kernel.arena.upsertNode(0, burin.layout.ROOT_PARENT_ID, .{}, "zero-id")) |_| {
        return error.ExpectedInvalidNodeId;
    } else |_| {
        rejected += 1;
    }

    if (kernel.arena.upsertNode(42, 42, .{}, "self-parent")) |_| {
        return error.ExpectedCycleDetected;
    } else |_| {
        rejected += 1;
    }

    if (kernel.arena.upsertNode(42, 9999, .{}, "missing-parent")) |_| {
        return error.ExpectedParentNotFound;
    } else |_| {
        rejected += 1;
    }

    // 2. Hostile styles (NaN, Inf, negative sizes) must be rejected cleanly.
    const nan_f32 = std.math.nan(f32);
    const inf_f32 = std.math.inf(f32);
    const hostile_styles = [_]burin.layout.NodeStyle{
        .{ .width = nan_f32, .height = 40 },
        .{ .width = inf_f32, .height = 40 },
        .{ .width = -10, .height = 40 },
        .{ .width = 100, .height = -1 },
    };
    for (hostile_styles) |bad_style| {
        if (kernel.arena.upsertNode(1, burin.layout.ROOT_PARENT_ID, bad_style, "bad")) |_| {
            return error.ExpectedInvalidStyle;
        } else |_| {
            rejected += 1;
        }
    }

    // 3. Valid root + child with hostile overlong / non-UTF8 label bytes must clamp safely.
    _ = try kernel.arena.upsertNode(
        1,
        burin.layout.ROOT_PARENT_ID,
        .{
            .width = 320,
            .height = 240,
            .fill = .{ 0.1, 0.1, 0.12, 1.0 },
        },
        "root",
    );

    // Duplicate root must be rejected cleanly.
    if (kernel.arena.upsertNode(2, burin.layout.ROOT_PARENT_ID, .{ .width = 10, .height = 10 }, "dup-root")) |_| {
        return error.ExpectedRootAlreadyExists;
    } else |_| {
        rejected += 1;
    }

    var hostile_label: [512]u8 = @splat(0xFF);
    hostile_label[0] = 'O';
    hostile_label[1] = 'K';
    _ = try kernel.arena.upsertNode(
        2,
        1,
        .{
            .role = .button,
            .focusable = true,
            .width = 120,
            .height = 40,
            .fill = .{ 0.2, 0.5, 0.9, 1.0 },
        },
        &hostile_label,
    );

    // 4. Layout + frame step + hostile hit-test coordinates (negative, out-of-bounds, extreme finite).
    kernel.arena.computeLayout(320, 240);
    _ = kernel.step(16_666_667);
    const draws = kernel.drawList();
    if (draws.len == 0) return error.EmptyDrawList;

    if (kernel.arena.hitTest(-500.0, -500.0) != null) return error.UnexpectedNegativeHit;
    if (kernel.arena.hitTest(99999.0, 99999.0) != null) return error.UnexpectedOobHit;
    if (kernel.arena.hitTest(1e9, -1e9) != null) return error.UnexpectedExtremeHit;

    const hit = kernel.arena.hitTest(20.0, 20.0);
    return .{
        .draw_count = draws.len,
        .hit_ok = hit != null,
        .rejected_invalid_inputs = rejected,
    };
}

fn runOnBoundedStack(alloc: std.mem.Allocator) !SmokeResult {
    const Context = struct {
        alloc: std.mem.Allocator,
        result: ?SmokeResult = null,
        err: ?anyerror = null,

        fn worker(self: *@This()) void {
            self.result = runHostileConsumerSuite(self.alloc) catch |e| {
                self.err = e;
                return;
            };
        }
    };

    var ctx: Context = .{ .alloc = alloc };
    const thread = try std.Thread.spawn(.{ .stack_size = HOSTILE_STACK_BYTES }, Context.worker, .{&ctx});
    thread.join();

    if (ctx.err) |e| return e;
    return ctx.result orelse error.MissingSmokeResult;
}

pub fn main(init: std.process.Init) !void {
    const res = try runOnBoundedStack(init.gpa);
    var stdout_buf: [1024]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .init(.stdout(), init.io, &stdout_buf);
    const out = &stdout_writer.interface;
    try out.print(
        "[consumer-smoke] PASS stack=1MB draws={d} hit_ok={} rejected={d}\n",
        .{ res.draw_count, res.hit_ok, res.rejected_invalid_inputs },
    );
    try out.flush();
}

test "hostile consumer smoke passes on 1MB stack thread" {
    const res = try runOnBoundedStack(std.testing.allocator);
    try std.testing.expect(res.draw_count > 0);
    try std.testing.expect(res.hit_ok);
    try std.testing.expectEqual(@as(u32, 8), res.rejected_invalid_inputs);
}
