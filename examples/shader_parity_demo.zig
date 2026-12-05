//! Runnable shader parity and single-source shader verification demo.
//! 1. Generates native WGSL (`shaders/uber.wgsl`) and Metal (`shaders/uber.metal`)
//!    from `burin.shader_gen` (pass `--sync` to rewrite `shaders/` on disk; otherwise
//!    verifies byte-for-byte equality against checked-in shader files).
//! 2. Parses and executes the actual `shaders/uber.wgsl` source on CPU via
//!    `burin.wgsl_eval.WgslProgram` across a multi-primitive HUD + game scene
//!    (drop shadows, Porter-Duff borders, gradients, specular rim, arcs, segments,
//!    glows, and textured sprites) and asserts pixel-level parity against
//!    `burin.cpu_raster`.
//! 3. Pass `--export-dir <dir>` to write `cpu_oracle.png` and `wgsl_eval.png`.

const std = @import("std");
const burin = @import("burin");

const W: u32 = 160;
const H: u32 = 96;

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    const io = init.io;

    var sync_files = false;
    var export_dir: ?[]const u8 = null;

    var args_it = try init.minimal.args.iterateAllocator(alloc);
    defer args_it.deinit();
    _ = args_it.next();
    while (args_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--sync")) {
            sync_files = true;
        } else if (std.mem.eql(u8, arg, "--export-dir")) {
            const dir = args_it.next() orelse return error.MissingExportDir;
            if (std.mem.eql(u8, dir, "--sync") or std.mem.eql(u8, dir, "--export-dir")) {
                return error.MissingExportDir;
            }
            export_dir = dir;
        }
    }

    const wgsl_buf = try alloc.alloc(u8, 24 * 1024);
    defer alloc.free(wgsl_buf);
    const metal_buf = try alloc.alloc(u8, 24 * 1024);
    defer alloc.free(metal_buf);

    const emitted_wgsl = try burin.shader_gen.emitToBuf(.native_wgsl, wgsl_buf);
    const emitted_metal = try burin.shader_gen.emitToBuf(.native_metal, metal_buf);

    // Verify embedded browser shader constants match the single-source emitter byte-for-byte.
    const browser_buf = try alloc.alloc(u8, 24 * 1024);
    defer alloc.free(browser_buf);
    if (!std.mem.eql(u8, burin.wasm_bridge.WEBGL2_UBER_VERTEX_GLSL, try burin.shader_gen.emitToBuf(.webgl2_vertex, browser_buf))) {
        return error.ShaderOutOfSync;
    }
    if (!std.mem.eql(u8, burin.wasm_bridge.WEBGL2_UBER_FRAGMENT_GLSL, try burin.shader_gen.emitToBuf(.webgl2_fragment, browser_buf))) {
        return error.ShaderOutOfSync;
    }
    if (!std.mem.eql(u8, burin.wasm_bridge.WEBGPU_UBER_WGSL, try burin.shader_gen.emitToBuf(.webgpu_wgsl, browser_buf))) {
        return error.ShaderOutOfSync;
    }

    if (!sync_files) {
        const disk_wgsl = try std.Io.Dir.cwd().readFileAlloc(io, "shaders/uber.wgsl", alloc, .limited(64 * 1024));
        defer alloc.free(disk_wgsl);
        const disk_metal = try std.Io.Dir.cwd().readFileAlloc(io, "shaders/uber.metal", alloc, .limited(64 * 1024));
        defer alloc.free(disk_metal);

        if (!std.mem.eql(u8, disk_wgsl, emitted_wgsl)) {
            std.debug.print("shader-parity: FAIL: shaders/uber.wgsl differs from src/shader_gen.zig (run with --sync)\n", .{});
            return error.ShaderOutOfSync;
        }
        if (!std.mem.eql(u8, disk_metal, emitted_metal)) {
            std.debug.print("shader-parity: FAIL: shaders/uber.metal differs from src/shader_gen.zig (run with --sync)\n", .{});
            return error.ShaderOutOfSync;
        }
    }

    // Build a multi-primitive showcase scene (UI cards + 2D/3D game HUD primitives).
    const ga = try alloc.create(burin.atlas.GlyphAtlas);
    defer alloc.destroy(ga);
    ga.reset();
    const glyph_b = try ga.getOrRasterize('B', 16);

    const ia = try alloc.create(burin.image_atlas.ImageAtlas);
    defer alloc.destroy(ia);
    ia.reset();
    var sprite_px: [8 * 8 * 4]u8 = undefined;
    for (0..8) |sy| {
        for (0..8) |sx| {
            const off = (sy * 8 + sx) * 4;
            sprite_px[off + 0] = @intCast(40 + sx * 28);
            sprite_px[off + 1] = @intCast(80 + sy * 22);
            sprite_px[off + 2] = 235;
            sprite_px[off + 3] = 255;
        }
    }
    const sprite = try ia.uploadRgba(8, 8, &sprite_px);

    const scene = [_]burin.instance.Instance{
        // Card with drop shadow + border.
        .{
            .rect = .{ 10, 10, 62, 34 },
            .radii = .{ 10, 2, 12, 4 },
            .fill_rgba = .{ 0.12, 0.17, 0.28, 1.0 },
            .border_rgba = .{ 0.34, 0.78, 1.0, 0.80 },
            .border_width = 2.0,
            .shadow_rgba = .{ 0.0, 0.0, 0.0, 0.60 },
            .shadow_blur = 8.0,
            .shadow_offset_x = 2.0,
            .shadow_offset_y = 4.0,
            .kind = @backingInt(burin.instance.Kind.rect),
        },
        // Angled gradient HUD bar with specular rim.
        .{
            .rect = .{ 84, 12, 64, 26 },
            .radii = .{ 6, 6, 6, 6 },
            .fill_rgba = .{ 0.94, 0.30, 0.42, 1.0 },
            .border_rgba = .{ 0.24, 0.56, 0.98, 1.0 },
            .shadow_offset_x = 0.52,
            .kind = @backingInt(burin.instance.Kind.rect),
            .flags = burin.instance.Instance.FLAG_GRADIENT | burin.instance.Instance.FLAG_SPECULAR_RIM,
        },
        // Clipped badge rect.
        .{
            .rect = .{ 16, 56, 40, 24 },
            .radii = .{ 5, 5, 5, 5 },
            .fill_rgba = .{ 0.22, 0.80, 0.55, 0.90 },
            .border_rgba = .{ 0.85, 0.98, 0.92, 0.70 },
            .border_width = 1.5,
            .clip_rect = .{ 19.7, 59.7, 28.6, 16.6 },
            .kind = @backingInt(burin.instance.Kind.rect),
            .flags = burin.instance.Instance.FLAG_CLIP_ENABLED,
        },
        // Radial boost/health arc with halo glow.
        .{
            .rect = .{ 76, 70, 14, 3.5 },
            .radii = .{ -1.57, 4.4, 5.0, 0.0 },
            .fill_rgba = .{ 0.22, 0.90, 0.68, 1.0 },
            .shadow_rgba = .{ 0.22, 0.90, 0.68, 0.45 },
            .kind = @backingInt(burin.instance.Kind.arc),
        },
        // Vector beam segment with glow.
        .{
            .rect = .{ 100, 82, 126, 52 },
            .fill_rgba = .{ 0.98, 0.80, 0.26, 1.0 },
            .shadow_rgba = .{ 0.98, 0.48, 0.14, 0.45 },
            .border_width = 2.5,
            .shadow_blur = 4.0,
            .kind = @backingInt(burin.instance.Kind.segment),
        },
        .{
            .rect = .{ 118.0, 16.0, 152.0, 26.0 },
            .radii = .{ 132.0, 58.0, 0.0, 0.0 },
            .fill_rgba = .{ 0.96, 0.45, 0.28, 0.92 },
            .border_rgba = .{ 1.0, 0.92, 0.72, 0.95 },
            .border_width = 1.4,
            .kind = @backingInt(burin.instance.Kind.shard),
        },
        // Particle radial glow (source-over compositing).
        .{
            .rect = .{ 102, 48, 16, 16 },
            .fill_rgba = .{ 0.50, 0.88, 1.0, 0.55 },
            .kind = @backingInt(burin.instance.Kind.glow),
        },
        // Rasterized glyph from GlyphAtlas.
        .{
            .rect = .{ 18, 18, @floatFromInt(glyph_b.width), @floatFromInt(glyph_b.height) },
            .radii = .{
                @floatFromInt(glyph_b.atlas_x),
                @floatFromInt(glyph_b.atlas_y),
                @floatFromInt(glyph_b.atlas_x + glyph_b.width),
                @floatFromInt(glyph_b.atlas_y + glyph_b.height),
            },
            .fill_rgba = .{ 0.95, 0.96, 1.0, 1.0 },
            .kind = @backingInt(burin.instance.Kind.glyph),
        },
        // Textured rounded sprite with border.
        .{
            .rect = .{ 132, 54, 20, 20 },
            .radii = .{
                @floatFromInt(sprite.x),
                @floatFromInt(sprite.y),
                @floatFromInt(sprite.x + sprite.w),
                @floatFromInt(sprite.y + sprite.h),
            },
            .fill_rgba = .{ 1.0, 1.0, 1.0, 1.0 },
            .border_rgba = .{ 1.0, 1.0, 1.0, 0.70 },
            .border_width = 1.5,
            .shadow_offset_x = 4.0,
            .kind = @backingInt(burin.instance.Kind.image),
        },
    };

    const ref_px = try alloc.alloc(u8, W * H * 4);
    defer alloc.free(ref_px);
    const cand_px = try alloc.alloc(u8, W * H * 4);
    defer alloc.free(cand_px);

    const prog = try alloc.create(burin.wgsl_eval.WgslProgram);
    defer alloc.destroy(prog);

    const rep = try burin.parity.verifyWgslSourceParity(
        prog,
        emitted_wgsl,
        W,
        H,
        ref_px,
        cand_px,
        &scene,
        burin.theme.DARK.bg,
        ga,
        ia,
        2,
        0.005,
    );

    std.debug.print(
        "shader-parity: PASS={any} pixels={d} mismatched={d} max_delta={d} mae={d:.4} (wgsl={d} B, metal={d} B)\n",
        .{ rep.passed, rep.total_pixels, rep.mismatched_pixels, rep.max_channel_delta, rep.mean_abs_error, emitted_wgsl.len, emitted_metal.len },
    );

    if (export_dir) |dir_path| {
        var out_dir = try std.Io.Dir.cwd().createDirPathOpen(io, dir_path, .{});
        defer out_dir.close(io);
        const png_buf = try alloc.alloc(u8, burin.cpu_raster.pngBufferSize(W, H));
        defer alloc.free(png_buf);

        const ref_fb = burin.cpu_raster.Framebuffer.init(W, H, ref_px);
        const ref_png = try burin.cpu_raster.encodePng(&ref_fb, png_buf);
        try out_dir.writeFile(io, .{ .sub_path = "cpu_oracle.png", .data = ref_png });

        const cand_fb = burin.cpu_raster.Framebuffer.init(W, H, cand_px);
        const cand_png = try burin.cpu_raster.encodePng(&cand_fb, png_buf);
        try out_dir.writeFile(io, .{ .sub_path = "wgsl_eval.png", .data = cand_png });
        std.debug.print("shader-parity: exported {s}/cpu_oracle.png and {s}/wgsl_eval.png\n", .{ dir_path, dir_path });
    }

    if (!rep.passed) return error.ShaderParityFailed;

    if (sync_files) {
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = "shaders/uber.wgsl", .data = emitted_wgsl });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = "shaders/uber.metal", .data = emitted_metal });
        std.debug.print("shader-parity: synced shaders/uber.wgsl ({d} B) and shaders/uber.metal ({d} B)\n", .{
            emitted_wgsl.len,
            emitted_metal.len,
        });
    }
}
