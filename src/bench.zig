const std = @import("std");
const Io = std.Io;
const burin = @import("burin");

const SimNode = struct {
    x: f32,
    y: f32,
    vx: f32,
    vy: f32,
};

const Vec8 = @Vector(8, f32);

fn benchNodesScalarAndSimd(
    allocator: std.mem.Allocator,
    io: Io,
    out: anytype,
    pixels: []u8,
    count: usize,
) !void {
    const W: f32 = 960.0;
    const H: f32 = 540.0;
    const cx: f32 = W * 0.5;
    const cy: f32 = H * 0.5;
    const dt: f32 = 1.0 / 30.0;
    const g_str: f32 = 62000.0;
    const soft2: f32 = 2800.0;
    const o1x: f32 = 140.0;
    const o1y: f32 = -70.0;
    const o2x: f32 = -130.0;
    const o2y: f32 = 85.0;

    // 1. Structure-of-Arrays (SoA) allocation for real SIMD + cache-line efficiency.
    // 4 * f32 = 16 bytes per real node.
    const xs = try allocator.alloc(f32, count);
    defer allocator.free(xs);
    const ys = try allocator.alloc(f32, count);
    defer allocator.free(ys);
    const vxs = try allocator.alloc(f32, count);
    defer allocator.free(vxs);
    const vys = try allocator.alloc(f32, count);
    defer allocator.free(vys);

    var i: usize = 0;
    while (i < count) : (i += 1) {
        const fi = @as(f32, @floatFromInt(i % 4096)) - 2048.0;
        const fj = @as(f32, @floatFromInt((i / 4096) % 2048)) - 1024.0;
        xs[i] = fi * 0.22;
        ys[i] = fj * 0.22;
        vxs[i] = 12.0;
        vys[i] = -9.0;
    }

    const reps: usize = if (count <= 100_000) 10 else if (count <= 1_000_000) 4 else 2;

    // --- Real Scalar Physics Integration ---
    const t_sc0 = Io.Timestamp.now(io, .awake);
    var rep: usize = 0;
    while (rep < reps) : (rep += 1) {
        var k: usize = 0;
        while (k < count) : (k += 1) {
            const d1x = o1x - xs[k];
            const d1y = o1y - ys[k];
            const f1 = g_str / (d1x * d1x + d1y * d1y + soft2);
            const d2x = o2x - xs[k];
            const d2y = o2y - ys[k];
            const f2 = g_str / (d2x * d2x + d2y * d2y + soft2);
            const ax = (d1x - d1y * 0.45) * f1 + (d2x + d2y * 0.45) * f2;
            const ay = (d1y + d1x * 0.45) * f1 + (d2y - d2x * 0.45) * f2;
            vxs[k] = (vxs[k] + ax * dt) * 0.985;
            vys[k] = (vys[k] + ay * dt) * 0.985;
            xs[k] += vxs[k] * dt;
            ys[k] += vys[k] * dt;
        }
    }
    const t_sc1 = Io.Timestamp.now(io, .awake);
    const scalar_sim_us: u64 = @intCast(@divTrunc(@max(1, t_sc0.durationTo(t_sc1).nanoseconds), @as(i96, @intCast(reps)) * 1000));

    // --- Real @Vector(8, f32) SIMD Physics Integration ---
    const v_o1x: Vec8 = @splat(o1x);
    const v_o1y: Vec8 = @splat(o1y);
    const v_o2x: Vec8 = @splat(o2x);
    const v_o2y: Vec8 = @splat(o2y);
    const v_g: Vec8 = @splat(g_str);
    const v_s2: Vec8 = @splat(soft2);
    const v_sw: Vec8 = @splat(0.45);
    const v_dt: Vec8 = @splat(dt);
    const v_damp: Vec8 = @splat(0.985);

    const t_v0 = Io.Timestamp.now(io, .awake);
    rep = 0;
    while (rep < reps) : (rep += 1) {
        var k: usize = 0;
        while (k + 8 <= count) : (k += 8) {
            const x: Vec8 = xs[k..][0..8].*;
            const y: Vec8 = ys[k..][0..8].*;
            var vx: Vec8 = vxs[k..][0..8].*;
            var vy: Vec8 = vys[k..][0..8].*;

            const d1x = v_o1x - x;
            const d1y = v_o1y - y;
            const f1 = v_g / (d1x * d1x + d1y * d1y + v_s2);
            const d2x = v_o2x - x;
            const d2y = v_o2y - y;
            const f2 = v_g / (d2x * d2x + d2y * d2y + v_s2);

            const ax = (d1x - d1y * v_sw) * f1 + (d2x + d2y * v_sw) * f2;
            const ay = (d1y + d1x * v_sw) * f1 + (d2y - d2x * v_sw) * f2;

            vx = (vx + ax * v_dt) * v_damp;
            vy = (vy + ay * v_dt) * v_damp;
            xs[k..][0..8].* = x + vx * v_dt;
            ys[k..][0..8].* = y + vy * v_dt;
            vxs[k..][0..8].* = vx;
            vys[k..][0..8].* = vy;
        }
    }
    const t_v1 = Io.Timestamp.now(io, .awake);
    const simd_sim_us: u64 = @intCast(@divTrunc(@max(1, t_v0.durationTo(t_v1).nanoseconds), @as(i96, @intCast(reps)) * 1000));

    // --- Real Pixel Splat Draw Pass (ALL `count` nodes plotted, 0 culling/LOD) ---
    @memset(pixels, 0);
    const t_d0 = Io.Timestamp.now(io, .awake);
    var drawn: usize = 0;
    var k: usize = 0;
    while (k < count) : (k += 1) {
        const sx = cx + xs[k];
        const sy = cy + ys[k];
        if (sx >= 0.0 and sx < W and sy >= 0.0 and sy < H) {
            const ix: u32 = @intFromFloat(sx);
            const iy: u32 = @intFromFloat(sy);
            const off: usize = (@as(usize, iy) * 960 + @as(usize, ix)) * 4;
            pixels[off + 0] +|= 4;
            pixels[off + 1] +|= 10;
            pixels[off + 2] +|= 16;
            drawn += 1;
        }
    }
    const t_d1 = Io.Timestamp.now(io, .awake);
    const draw_us: u64 = @intCast(@divTrunc(@max(1, t_d0.durationTo(t_d1).nanoseconds), 1000));

    const total_us = simd_sim_us + draw_us;
    const total_ms: f64 = @as(f64, @floatFromInt(total_us)) / 1000.0;
    const fps: f64 = if (total_ms > 0.001) 1000.0 / total_ms else 9999.0;
    const mnodes_s: f64 = (@as(f64, @floatFromInt(count)) / (@as(f64, @floatFromInt(total_us)) / 1e6)) / 1e6;
    const mem_mb: f64 = @as(f64, @floatFromInt(count * 16)) / (1024.0 * 1024.0);

    try out.print(
        "  {d:>10} nodes ({d:>5.1} MB) | scalar_sim={d:>6.2}ms | simd8_sim={d:>6.2}ms | draw={d:>6.2}ms | total={d:>6.2}ms ({d:>6.1} fps, {d:>5.1}M/s, plotted={d})\n",
        .{
            count,
            mem_mb,
            @as(f64, @floatFromInt(scalar_sim_us)) / 1000.0,
            @as(f64, @floatFromInt(simd_sim_us)) / 1000.0,
            @as(f64, @floatFromInt(draw_us)) / 1000.0,
            total_ms,
            fps,
            mnodes_s,
            drawn,
        },
    );
}

fn benchCpuRaster(
    allocator: std.mem.Allocator,
    io: Io,
    out: anytype,
    pixels: []u8,
    scratch: []u8,
    ga: *burin.atlas.GlyphAtlas,
    inst_count: usize,
    with_glass: bool,
) !void {
    const insts = try allocator.alloc(burin.instance.Instance, inst_count);
    defer allocator.free(insts);

    var i: usize = 0;
    while (i < inst_count) : (i += 1) {
        const col_i: f32 = @floatFromInt(i % 24);
        const row_i: f32 = @floatFromInt((i / 24) % 14);
        const is_glass = with_glass and (i >= inst_count - 4);
        insts[i] = .{
            .rect = if (is_glass)
                .{ 40.0 + @as(f32, @floatFromInt(i % 2)) * 450.0, 40.0 + @as(f32, @floatFromInt((i / 2) % 2)) * 240.0, 420.0, 210.0 }
            else
                .{ 16.0 + col_i * 38.0, 16.0 + row_i * 36.0, 32.0, 28.0 },
            .radii = .{ 6, 6, 6, 6 },
            .fill_rgba = if (is_glass) .{ 0.08, 0.12, 0.22, 0.60 } else .{ 0.14, 0.45, 0.85, 0.85 },
            .border_rgba = .{ 0.4, 0.8, 1.0, 0.6 },
            .border_width = 1.0,
            .shadow_blur = if (is_glass) 12.0 else 0.0,
            .kind = @intFromEnum(if (is_glass) burin.instance.Kind.backdrop_blur else burin.instance.Kind.rect),
            .z_order = @intCast(i),
        };
    }

    var fb = burin.cpu_raster.Framebuffer.init(960, 540, pixels);
    const reps: usize = if (inst_count <= 1000) 5 else 2;
    const t0 = Io.Timestamp.now(io, .awake);
    var r: usize = 0;
    while (r < reps) : (r += 1) {
        burin.cpu_raster.rasterizeWithAtlas(&fb, insts, burin.theme.DARK.bg, ga, scratch);
    }
    const t1 = Io.Timestamp.now(io, .awake);
    const us: u64 = @intCast(@divTrunc(@max(1, t0.durationTo(t1).nanoseconds), @as(i96, @intCast(reps)) * 1000));
    const ms: f64 = @as(f64, @floatFromInt(us)) / 1000.0;
    const fps: f64 = if (ms > 0.001) 1000.0 / ms else 9999.0;

    try out.print(
        "  sdf_960x540 ({d:>5} insts{s}): {d:>6.2} ms/frame ({d:>6.1} fps, hash=0x{x:0>16})\n",
        .{
            inst_count,
            if (with_glass) " + 4x glass" else "           ",
            ms,
            fps,
            fb.hash64(),
        },
    );
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var stdout_buf: [8192]u8 = undefined;
    var stdout_fw: Io.File.Writer = .init(.stdout(), io, &stdout_buf);
    const out = &stdout_fw.interface;

    try out.print("=== BURIN HONEST STRESS & LIMIT BENCHMARKS (ReleaseFast, 0 per-frame heap allocs) ===\n\n", .{});

    // -------------------------------------------------------------------------
    // SECTION 1: CORE UI KERNEL SUBSYSTEMS
    // -------------------------------------------------------------------------
    try out.print("[1] Core UI Kernel Subsystems:\n", .{});

    const layout_arena = try gpa.create(burin.layout.LayoutArena);
    defer gpa.destroy(layout_arena);

    for ([_]u32{ 128, 512, 1024 }) |n_nodes| {
        layout_arena.* = .{};
        _ = try layout_arena.upsertNode(1, 0, .{ .dir = .column, .fill_w = true, .fill_h = true, .gap = 4 }, "root");
        var i: u32 = 2;
        while (i <= n_nodes) : (i += 1) {
            _ = try layout_arena.upsertNode(i, 1, .{ .width = 180, .height = 24 }, "row");
        }
        const iters: u32 = 200;
        const t0 = Io.Timestamp.now(io, .awake);
        var it: u32 = 0;
        while (it < iters) : (it += 1) layout_arena.computeLayout(1280, 720);
        const t1 = Io.Timestamp.now(io, .awake);
        const ns_per = @divTrunc(t0.durationTo(t1).nanoseconds, iters);
        try out.print("  layout_{d:>4}_nodes:          {d:>7} ns/pass ({d:>5.2} us)\n", .{
            n_nodes,
            ns_per,
            @as(f64, @floatFromInt(ns_per)) / 1000.0,
        });
    }

    // Analytic springs: 512, 4,096, 65,536 active springs
    for ([_]usize{ 512, 4096, 65536 }) |n_spr| {
        const tracks = try gpa.alloc(burin.spring.SpringTrack, n_spr);
        defer gpa.free(tracks);
        for (tracks, 0..) |*tr, idx| {
            tr.* = burin.spring.SpringTrack.initSettled(0.0, .SNAPPY);
            tr.retarget(@floatFromInt(100 + (idx % 500)), .SNAPPY);
        }
        const frames: usize = if (n_spr <= 4096) 200 else 20;
        const t0 = Io.Timestamp.now(io, .awake);
        var f: usize = 0;
        var sum: f32 = 0.0;
        while (f < frames) : (f += 1) {
            for (tracks) |*tr| {
                _ = tr.step(8_333_333);
                sum += tr.value;
            }
        }
        const t1 = Io.Timestamp.now(io, .awake);
        const ns_per = @divTrunc(t0.durationTo(t1).nanoseconds, @as(i96, @intCast(frames)));
        try out.print("  springs_{d:>5}_active:       {d:>7} ns/frame ({d:>5.2} us, chk={d:.0})\n", .{
            n_spr,
            ns_per,
            @as(f64, @floatFromInt(ns_per)) / 1000.0,
            @mod(@abs(sum), 1000.0),
        });
    }

    // 65,536-row Fenwick virtual list
    const vhi = try gpa.create(burin.virtual_list.VirtualHeightIndex);
    defer gpa.destroy(vhi);
    vhi.initUniform(65536, 32.0);
    var acc: u64 = 0;
    {
        const t0 = Io.Timestamp.now(io, .awake);
        var q: u32 = 0;
        while (q < 50_000) : (q += 1) {
            const r = vhi.visibleRange(@floatFromInt((q * 97) % 1_900_000), 720.0, 4);
            acc +%= r.first_index;
        }
        const t1 = Io.Timestamp.now(io, .awake);
        try out.print("  virtual_list_65k_fenwick:   {d:>7} ns/query (50k queries)\n", .{@divTrunc(t0.durationTo(t1).nanoseconds, 50_000)});
    }

    // 128-byte wire command encode + checksum + decode
    {
        var cmd: burin.protocol.Command = .{
            .header = .{ .opcode = @intFromEnum(burin.protocol.Opcode.set_viewport), .seq = 1 },
            .payload = .{ .viewport = .{ .width = 1280, .height = 720, .scale_factor = 2.0 } },
        };
        const t0 = Io.Timestamp.now(io, .awake);
        var w: u32 = 0;
        while (w < 100_000) : (w += 1) {
            cmd.header.seq = w;
            cmd.finalize();
            const bytes = cmd.toBytes();
            const decoded = try burin.protocol.Command.fromBytes(&bytes);
            acc +%= decoded.header.seq;
        }
        const t1 = Io.Timestamp.now(io, .awake);
        try out.print("  wire_128b_roundtrip:        {d:>7} ns/cmd (100k cmds, chk={d})\n", .{ @divTrunc(t0.durationTo(t1).nanoseconds, 100_000), acc & 0xFFFF });
    }

    // DamageTracker diff on 1,024 instances
    {
        const prev = try gpa.alloc(burin.instance.Instance, 1024);
        defer gpa.free(prev);
        const curr = try gpa.alloc(burin.instance.Instance, 1024);
        defer gpa.free(curr);
        @memset(prev, .{});
        @memset(curr, .{});
        curr[512].rect = .{ 100, 100, 50, 50 };
        var dt_trk: burin.damage.DamageTracker = .{};
        const t0 = Io.Timestamp.now(io, .awake);
        var it: u32 = 0;
        while (it < 1000) : (it += 1) {
            dt_trk.diffInstances(prev, curr, 1280, 720);
        }
        const t1 = Io.Timestamp.now(io, .awake);
        try out.print("  damage_diff_1024_insts:     {d:>7} ns/frame ({d} dirty rects)\n", .{ @divTrunc(t0.durationTo(t1).nanoseconds, 1000), dt_trk.count });
    }

    // SpatialGrid 2-pass prefix binning + O(1) tile hit-test on 1,024 instances
    {
        const insts = try gpa.alloc(burin.instance.Instance, 1024);
        defer gpa.free(insts);
        for (insts, 0..) |*inst, i| {
            const fx: f32 = @floatFromInt((i * 37) % 900);
            const fy: f32 = @floatFromInt((i * 53) % 480);
            inst.* = .{ .node_id = @intCast(i + 1), .rect = .{ fx, fy, 44, 28 }, .fill_rgba = .{ 0.2, 0.7, 0.9, 1.0 } };
        }
        const sg = try gpa.create(burin.spatial_grid.SpatialGrid);
        defer gpa.destroy(sg);
        sg.* = burin.spatial_grid.SpatialGrid.init(960, 540);
        const t0 = Io.Timestamp.now(io, .awake);
        var hit_acc: usize = 0;
        var it: u32 = 0;
        while (it < 1000) : (it += 1) {
            try sg.build(insts);
            if (sg.hitTestTopmost(insts, 480.0, 270.0)) |h| hit_acc +%= h;
        }
        const t1 = Io.Timestamp.now(io, .awake);
        try out.print("  spatial_grid_1024_bin_hit:  {d:>7} ns/frame ({d} tile entries, chk={d})\n\n", .{ @divTrunc(t0.durationTo(t1).nanoseconds, 1000), sg.entry_count, hit_acc & 0xFFFF });
    }

    // -------------------------------------------------------------------------
    // SECTION 2: REAL CPU SDF RASTERIZER LIMITS (960x540)
    // -------------------------------------------------------------------------
    try out.print("[2] CPU SDF Reference Rasterizer Scaling (960x540 RGBA8):\n", .{});
    const pixels = try gpa.alloc(u8, 960 * 540 * 4);
    defer gpa.free(pixels);
    const scratch = try gpa.alloc(u8, 960 * 540 * 4);
    defer gpa.free(scratch);
    const ga = try gpa.create(burin.atlas.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    try benchCpuRaster(gpa, io, out, pixels, scratch, ga, 100, false);
    try benchCpuRaster(gpa, io, out, pixels, scratch, ga, 100, true);
    try benchCpuRaster(gpa, io, out, pixels, scratch, ga, 1000, false);
    try benchCpuRaster(gpa, io, out, pixels, scratch, ga, 5000, false);
    try benchCpuRaster(gpa, io, out, pixels, scratch, ga, 10000, false);

    // Partial-damage tiled SDF benchmark: 1,000 instances where 2 widgets move per frame
    {
        const prev = try gpa.alloc(burin.instance.Instance, 1000);
        defer gpa.free(prev);
        const curr = try gpa.alloc(burin.instance.Instance, 1000);
        defer gpa.free(curr);
        var i: usize = 0;
        while (i < 1000) : (i += 1) {
            const col_i: f32 = @floatFromInt(i % 24);
            const row_i: f32 = @floatFromInt((i / 24) % 14);
            const inst: burin.instance.Instance = .{
                .rect = .{ 16.0 + col_i * 38.0, 16.0 + row_i * 36.0, 32.0, 28.0 },
                .radii = .{ 6, 6, 6, 6 },
                .fill_rgba = .{ 0.14, 0.45, 0.85, 0.85 },
                .border_rgba = .{ 0.4, 0.8, 1.0, 0.6 },
                .border_width = 1.0,
                .z_order = @intCast(i),
            };
            prev[i] = inst;
            curr[i] = inst;
        }
        curr[120].rect[0] += 8.0;
        curr[740].rect[1] += 6.0;

        var fb = burin.cpu_raster.Framebuffer.init(960, 540, pixels);
        const sg = try gpa.create(burin.spatial_grid.SpatialGrid);
        defer gpa.destroy(sg);
        sg.* = burin.spatial_grid.SpatialGrid.init(960, 540);
        var dt: burin.damage.DamageTracker = .{};
        dt.markFull(960, 540);
        _ = burin.cpu_raster.rasterizeTiledDamageWithAtlas(&fb, prev, burin.theme.DARK.bg, ga, scratch, sg, &dt);

        const reps: usize = 50;
        var tiles_drawn: u32 = 0;
        const t0 = Io.Timestamp.now(io, .awake);
        var r: usize = 0;
        while (r < reps) : (r += 1) {
            dt.diffInstances(prev, curr, 960, 540);
            tiles_drawn = burin.cpu_raster.rasterizeTiledDamageWithAtlas(&fb, curr, burin.theme.DARK.bg, ga, scratch, sg, &dt);
        }
        const t1 = Io.Timestamp.now(io, .awake);
        const us: u64 = @intCast(@divTrunc(@max(1, t0.durationTo(t1).nanoseconds), @as(i96, @intCast(reps)) * 1000));
        const ms: f64 = @as(f64, @floatFromInt(us)) / 1000.0;
        const fps: f64 = if (ms > 0.001) 1000.0 / ms else 9999.0;
        try out.print(
            "  sdf_960x540 ( 1000 insts, {d:>2}/510 dirty tiles): {d:>6.2} ms/frame ({d:>6.1} fps, hash=0x{x:0>16})\n",
            .{ tiles_drawn, ms, fps, fb.hash64() },
        );
    }
    try out.print("\n", .{});

    // -------------------------------------------------------------------------
    // SECTION 3: REAL N-BODY MASS-NODE SCALING (10K -> 10 MILLION REAL NODES!)
    // -------------------------------------------------------------------------
    try out.print("[3] Real Mass-Node Physics + Pixel Splat Scaling (Single Core, Scalar vs @Vector(8, f32) SIMD, NO LOD):\n", .{});
    try benchNodesScalarAndSimd(gpa, io, out, pixels, 10_000);
    try benchNodesScalarAndSimd(gpa, io, out, pixels, 100_000);
    try benchNodesScalarAndSimd(gpa, io, out, pixels, 1_000_000);
    try benchNodesScalarAndSimd(gpa, io, out, pixels, 5_000_000);
    try benchNodesScalarAndSimd(gpa, io, out, pixels, 10_000_000);

    try out.flush();
}
