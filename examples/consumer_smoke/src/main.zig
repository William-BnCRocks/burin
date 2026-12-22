const std = @import("std");
const burin = @import("burin");
const mesh = @import("burin_mesh");

const HOSTILE_STACK_BYTES: usize = 1024 * 1024;
const EXPECTED_REJECTED_COUNT: u32 = 8;

pub const SmokeResult = struct {
    draw_count: usize,
    hit_node_id: u32,
    clamped_label_len: usize,
    rejected_invalid_inputs: u32,
};

fn expectUpsertErr(
    arena: *burin.layout.LayoutArena,
    node_id: u32,
    parent_id: u32,
    style: burin.layout.NodeStyle,
    label: []const u8,
    expected_err: anyerror,
) !void {
    if (arena.upsertNode(node_id, parent_id, style, label)) |_| {
        return error.ExpectedHostileInputFailure;
    } else |err| {
        if (err != expected_err) return error.UnexpectedErrorKind;
    }
}

fn runHostileConsumerSuite(alloc: std.mem.Allocator) !SmokeResult {
    const kernel = try alloc.create(burin.kernel.Kernel);
    defer alloc.destroy(kernel);
    kernel.initInPlace(320, 240);

    var rejected: u32 = 0;

    // 1. Hostile node IDs and hierarchy errors must return exact expected errors, never panic.
    try expectUpsertErr(&kernel.arena, 0, burin.layout.ROOT_PARENT_ID, .{}, "zero-id", error.InvalidNodeId);
    rejected += 1;

    try expectUpsertErr(&kernel.arena, 42, 42, .{}, "self-parent", error.CycleDetected);
    rejected += 1;

    try expectUpsertErr(&kernel.arena, 42, 9999, .{}, "missing-parent", error.ParentNotFound);
    rejected += 1;

    // 2. Hostile styles (NaN, Inf, negative sizes) must return error.InvalidStyle.
    const nan_f32 = std.math.nan(f32);
    const inf_f32 = std.math.inf(f32);
    const hostile_styles = [_]burin.layout.NodeStyle{
        .{ .width = nan_f32, .height = 40 },
        .{ .width = inf_f32, .height = 40 },
        .{ .width = -10, .height = 40 },
        .{ .width = 100, .height = -1 },
    };
    for (hostile_styles) |bad_style| {
        try expectUpsertErr(&kernel.arena, 1, burin.layout.ROOT_PARENT_ID, bad_style, "bad", error.InvalidStyle);
        rejected += 1;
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

    // Duplicate root must return error.RootAlreadyExists.
    try expectUpsertErr(
        &kernel.arena,
        2,
        burin.layout.ROOT_PARENT_ID,
        .{ .width = 10, .height = 10 },
        "dup-root",
        error.RootAlreadyExists,
    );
    rejected += 1;

    var hostile_label: [512]u8 = @splat(0xFF);
    hostile_label[0] = 'O';
    hostile_label[1] = 'K';
    const child_idx = try kernel.arena.upsertNode(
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

    const stored_label = kernel.arena.nodes[child_idx].labelSlice();
    if (stored_label.len < 2 or stored_label.len > 64) return error.UnexpectedLabelClampLength;
    if (!std.mem.eql(u8, stored_label[0..2], "OK")) return error.CorruptedLabelPrefix;

    // 4. Layout + frame step + hostile hit-test coordinates (negative, out-of-bounds, extreme finite).
    kernel.arena.computeLayout(320, 240);
    _ = kernel.step(16_666_667);
    const draws = kernel.drawList();
    if (draws.len < 2) return error.MissingChildDrawInstance;

    if (kernel.arena.hitTest(-500.0, -500.0) != null) return error.UnexpectedNegativeHit;
    if (kernel.arena.hitTest(99999.0, 99999.0) != null) return error.UnexpectedOobHit;
    if (kernel.arena.hitTest(1e9, -1e9) != null) return error.UnexpectedExtremeHit;

    const hit = kernel.arena.hitTest(20.0, 20.0) orelse return error.ChildHitTestFailed;
    if (hit != 2) return error.WrongHitTestNode;

    return .{
        .draw_count = draws.len,
        .hit_node_id = hit,
        .clamped_label_len = stored_label.len,
        .rejected_invalid_inputs = rejected,
    };
}

fn runWorkerOnBoundedStack(comptime Worker: type, worker: *Worker, stack_size: usize) !void {
    const builtin = @import("builtin");
    if (builtin.single_threaded) return error.SkipZigTest;
    if (builtin.os.tag == .windows) {
        const Win32 = struct {
            const HANDLE = *anyopaque;
            const DWORD = u32;
            const BOOL = i32;
            const STACK_SIZE_PARAM_IS_A_RESERVATION: DWORD = 0x00010000;
            const INFINITE: DWORD = 0xFFFFFFFF;
            const WAIT_OBJECT_0: DWORD = 0;

            extern "kernel32" fn CreateThread(
                lpThreadAttributes: ?*anyopaque,
                dwStackSize: usize,
                lpStartAddress: *const fn (?*anyopaque) callconv(.winapi) DWORD,
                lpParameter: ?*anyopaque,
                dwCreationFlags: DWORD,
                lpThreadId: ?*DWORD,
            ) callconv(.winapi) ?HANDLE;

            extern "kernel32" fn WaitForSingleObject(
                hHandle: HANDLE,
                dwMilliseconds: DWORD,
            ) callconv(.winapi) DWORD;

            extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) BOOL;

            fn entry(raw: ?*anyopaque) callconv(.winapi) DWORD {
                const ctx: *Worker = @ptrCast(@alignCast(raw.?));
                ctx.run();
                return 0;
            }
        };

        const handle = Win32.CreateThread(
            null,
            stack_size,
            Win32.entry,
            @ptrCast(worker),
            Win32.STACK_SIZE_PARAM_IS_A_RESERVATION,
            null,
        ) orelse return error.Win32CreateThreadFailed;
        defer _ = Win32.CloseHandle(handle);

        if (Win32.WaitForSingleObject(handle, Win32.INFINITE) != Win32.WAIT_OBJECT_0) {
            return error.Win32WaitFailed;
        }
    } else {
        const thread = try std.Thread.spawn(.{ .stack_size = stack_size }, Worker.run, .{worker});
        thread.join();
    }
}

fn runOnBoundedStack(alloc: std.mem.Allocator) !SmokeResult {
    const Context = struct {
        alloc: std.mem.Allocator,
        result: ?SmokeResult = null,
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            self.result = runHostileConsumerSuite(self.alloc) catch |e| {
                self.err = e;
                return;
            };
        }
    };

    var ctx: Context = .{ .alloc = alloc };
    try runWorkerOnBoundedStack(Context, &ctx, HOSTILE_STACK_BYTES);

    if (ctx.err) |e| return e;
    return ctx.result orelse error.MissingSmokeResult;
}

pub fn main(init: std.process.Init) !void {
    const res = try runOnBoundedStack(init.gpa);
    if (res.draw_count < 2 or res.hit_node_id != 2 or res.rejected_invalid_inputs != EXPECTED_REJECTED_COUNT) {
        return error.SmokeInvariantFailed;
    }
    var stdout_buf: [1024]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .init(.stdout(), init.io, &stdout_buf);
    const out = &stdout_writer.interface;
    try out.print(
        "[consumer-smoke] PASS stack=1MB draws={d} hit_node={d} label_len={d} rejected={d}\n",
        .{ res.draw_count, res.hit_node_id, res.clamped_label_len, res.rejected_invalid_inputs },
    );
    try out.flush();
}

test "hostile consumer smoke passes on 1MB stack thread" {
    const res = try runOnBoundedStack(std.testing.allocator);
    try std.testing.expect(res.draw_count >= 2);
    try std.testing.expectEqual(@as(u32, 2), res.hit_node_id);
    try std.testing.expect(res.clamped_label_len >= 2 and res.clamped_label_len <= 64);
    try std.testing.expectEqual(EXPECTED_REJECTED_COUNT, res.rejected_invalid_inputs);
}

test "full UI context initInPlace passes on 512KB stack thread" {
    const Worker = struct {
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            self.runInner() catch |e| {
                self.err = e;
            };
        }

        fn runInner(_: *@This()) !void {
            const alloc = std.testing.allocator;
            const arena = try alloc.create(burin.layout.LayoutArena);
            defer alloc.destroy(arena);
            arena.initInPlace();

            const atlas = try alloc.create(burin.atlas.GlyphAtlas);
            defer alloc.destroy(atlas);
            atlas.initInPlace();

            const snap = try alloc.create(burin.a11y.A11ySnapshot);
            defer alloc.destroy(snap);
            snap.initInPlace();

            _ = try arena.upsertNode(
                1,
                burin.layout.ROOT_PARENT_ID,
                .{ .role = .button, .focusable = true, .width = 160, .height = 48 },
                "Launch",
            );
            arena.computeLayout(320, 240);

            const glyph = try atlas.getOrRasterize('L', 16);
            if (!glyph.occupied) return error.GlyphNotOccupied;

            snap.capture(arena);
            if (snap.count != 1) return error.UnexpectedA11yCount;
            const node = snap.findById(1) orelse return error.MissingA11yNode;
            if (!std.mem.eql(u8, node.labelSlice(), "Launch")) return error.UnexpectedA11yLabel;
        }
    };

    var worker: Worker = .{};
    try runWorkerOnBoundedStack(Worker, &worker, 512 * 1024);
    if (worker.err) |e| return e;
}

test "server components use ordinary HTML forms without a client runtime" {
    const ui = burin.ui;
    const settings: ui.App = .{
        .name = "Preferences",
        .tokens = .{ .accent = 0x23664aff },
        .styles = &.{.{ .role = .status, .style = .{ .padding = 13 } }},
        .pages = &.{.{ .path = "/", .title = "Profile", .children = &.{
            .{ .status = "Ready" },
            .{ .alert = "Review before saving" },
            .{ .form = .{ .action = "/save", .children = &.{
                .{ .input = .{ .id = 1, .name = "name", .label = "Name", .value = "A & B" } },
                .{ .input = .{ .id = 2, .name = "mail", .kind = .email, .label = "Email", .required = true } },
                .{ .input = .{ .id = 3, .name = "q", .kind = .search, .label = "Search" } },
                .{ .select = .{ .id = 4, .name = "unit", .label = "Unit", .options = &.{
                    .{ .value = "km", .label = "Kilometres" },
                    .{ .value = "mi", .label = "Miles", .selected = true },
                } } },
                .{ .checkbox = .{ .id = 5, .name = "updates", .label = "Send updates", .checked = true } },
                .{ .disclosure = .{ .summary = "Review", .children = &.{
                    .{ .submit = .{ .id = 6, .name = "action", .value = "save", .label = "Save" } },
                } } },
            } } },
        } }},
    };
    const state: ui.State = .{};
    var page: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer page.deinit();
    try ui.web.documentWithOptions(settings, &state, &page.writer, .{ .navigation = false });
    for ([_][]const u8{ "type=\"email\"", "type=\"search\"", "type=\"text\"", "type=\"checkbox\"", "<select", "<details", "<summary", "role=\"alert\"", "role=\"status\"", "A &amp; B", "method=\"post\"" }) |fragment|
        try std.testing.expect(std.mem.find(u8, page.written(), fragment) != null);
    try std.testing.expect(std.mem.find(u8, page.written(), "<script") == null);
    try std.testing.expect(std.mem.find(u8, page.written(), ".wasm") == null);
}

test "the packaged mesh module has shaders and the core overlay size" {
    try std.testing.expectEqual(@sizeOf(mesh.Overlay), @sizeOf(burin.instance.Instance));
    var objects: mesh.Objects(1) = .{};
    try std.testing.expectEqual(0, objects.slice().len);
    const table: mesh.host.Table = .init(.glsl_es_300, &.{});
    for (table.shaders) |source| try std.testing.expect(source.len > 0);
}
