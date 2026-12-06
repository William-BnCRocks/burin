//! Declarative Store Screenshot Studio Verification Demo & Batch Exporter
//!
//! Exercises Burin's unified Effect IR + dual-source Store Screenshot Studio:
//! 1. Full 1290x2796 iPhone 6.9" poster rendered from a live Burin mobile viewport (zero intermediate PNGs)
//! 2. 1024x500 Google Play Feature Graphic (landscape split) from the same live Burin scene
//! 3. 1080x1920 Android Phone poster from an external raw RGBA capture with safe-area crop + bottom bleed
//! 4. Automated `ui_verifier` QA falsification (clipped/low-contrast CTA on 7" tablet fails fast)
//! 5. Deterministic 0-pixel-diff replay hash + 24-bit sRGB PNG (color type 2, zero alpha) verification
//!
//! Optional CLI flag: `--out <dir>` writes the generated 24-bit RGB8 PNG files to `<dir>`.

const std = @import("std");
const burin = @import("burin");

const LIVE_W: u32 = 390;
const LIVE_H: u32 = 844;

fn buildLiveMobileScene(
    atlas: *burin.atlas.GlyphAtlas,
    out_buf: []burin.instance.Instance,
) ![]const burin.instance.Instance {
    const dark = burin.theme.resolve(true);
    var ui = burin.kit.DrawBuilder.init(out_buf, dark, atlas);

    // Top app bar card.
    try ui.card(16, 48, 358, 64, 14, false);
    try ui.textBox(32, 68, 280, 24, "DAILY FOCUS", 18, dark.text_primary, .clip, 0.0);

    // Hero timer ring card.
    try ui.card(16, 128, 358, 220, 18, false);
    try ui.push(.{
        .rect = .{ 195, 226, 62, 10 },
        .radii = .{ -1.57, 4.9, 6.0, 0.0 },
        .fill_rgba = dark.accent,
        .kind = @backingInt(burin.instance.Kind.arc),
    });
    try ui.textBox(145, 214, 100, 24, "12:00", 20, dark.text_primary, .clip, 0.0);

    // 3 session cards below.
    var i: u32 = 0;
    while (i < 3) : (i += 1) {
        const y: f32 = 368.0 + @as(f32, @floatFromInt(i)) * 96.0;
        try ui.card(16, y, 358, 82, 14, i == 0);
        try ui.textBox(32, y + 18, 260, 20, switch (i) {
            0 => "MORNING CALM",
            1 => "DEEP BREATHING",
            else => "EVENING UNWIND",
        }, 15, dark.text_primary, .clip, 0.0);
        try ui.textBox(32, y + 44, 240, 18, "10 MIN GUIDED", 12, dark.text_muted, .clip, 0.0);
    }

    // Primary CTA pill near bottom.
    try ui.push(.{
        .rect = .{ 24, 740, 342, 54 },
        .radii = .{ 27, 27, 27, 27 },
        .fill_rgba = dark.accent,
        .kind = @backingInt(burin.instance.Kind.rect),
    });
    try ui.textBox(110, 757, 170, 22, "BEGIN SESSION", 16, .{ 0.98, 0.99, 1.0, 1.0 }, .clip, 0.0);

    return ui.slice();
}

fn verifyRgb24PngHeader(png: []const u8, expected_w: u32, expected_h: u32) !void {
    if (png.len < 46) return error.InvalidPngHeader;
    if (!std.mem.eql(u8, png[0..8], &.{ 137, 80, 78, 71, 13, 10, 26, 10 })) return error.InvalidPngSig;
    if (!std.mem.eql(u8, png[12..16], "IHDR")) return error.MissingIhdr;
    const w = std.mem.readInt(u32, png[16..20], .big);
    const h = std.mem.readInt(u32, png[20..24], .big);
    if (w != expected_w or h != expected_h) return error.UnexpectedPngDimensions;
    if (png[24] != 8 or png[25] != 2) return error.Expected24BitSrgbPng;
    if (!std.mem.eql(u8, png[37..41], "sRGB") or png[41] != 0) return error.MissingSrgbChunk;
}

fn writeOptionalPng(io: std.Io, out_dir_opt: ?[]const u8, filename: []const u8, png: []const u8) !void {
    const dir_path = out_dir_opt orelse return;
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, dir_path);
    var dir = try cwd.openDir(io, dir_path, .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = filename, .data = png });
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();

    var out_dir_opt: ?[]const u8 = null;
    var args_it = try std.process.Args.Iterator.initAllocator(init.minimal.args, alloc);
    defer args_it.deinit();
    _ = args_it.next();
    while (args_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--out")) {
            out_dir_opt = args_it.next() orelse return error.MissingOutDirArgument;
        }
    }

    const atlas = try alloc.create(burin.atlas.GlyphAtlas);
    atlas.initInPlace();

    var live_inst_buf: [512]burin.instance.Instance = @splat(.{});
    const live_insts = try buildLiveMobileScene(atlas, &live_inst_buf);

    // Allocate reusable buffers sized for the largest target profile (1290x2796 iPhone 6.9").
    const max_w = burin.store_studio.DeviceProfile.iphone_6_9.width;
    const max_h = burin.store_studio.DeviceProfile.iphone_6_9.height;
    const max_px_bytes: usize = @as(usize, max_w) * @as(usize, max_h) * 4;
    const out_px = try alloc.alloc(u8, max_px_bytes);
    const bg_px = try alloc.alloc(u8, max_px_bytes);
    const ch_px = try alloc.alloc(u8, max_px_bytes);
    const vp_px = try alloc.alloc(u8, @as(usize, LIVE_W) * @as(usize, LIVE_H) * 4);
    const png_buf = try alloc.alloc(u8, try burin.cpu_raster.pngRgb24BufferSize(max_w, max_h));
    var chrome_insts: [1024]burin.instance.Instance = @splat(.{});

    var scratch: burin.store_studio.PosterScratch = .{
        .backdrop_pixels = bg_px,
        .chrome_pixels = ch_px,
        .viewport_pixels = vp_px,
        .chrome_instances = &chrome_insts,
    };

    // 1. Full 1290x2796 iPhone 6.9" poster from live Burin mobile viewport (zero intermediate PNGs).
    const iphone_prof = burin.store_studio.DeviceProfile.iphone_6_9;
    const iphone_recipe = try burin.effect_ir.EffectRecipe.posterBackdrop(
        .{ 0, 0, @floatFromInt(iphone_prof.width), @floatFromInt(iphone_prof.height) },
        .{ 0.04, 0.06, 0.13, 1.0 },
        .{ 0.12, 0.10, 0.24, 1.0 },
        .{ 0.96, 0.98, 1.0 },
        0.015,
    );
    const iphone_spec: burin.store_studio.PosterSpec = .{
        .profile = iphone_prof,
        .headline = "CALM BY DESIGN",
        .subheadline = "ZERO-LATENCY NATIVE FOCUS",
        .cta_label = "START FREE",
        .background = iphone_recipe,
        .qa_bg_color = .{ 0.04, 0.06, 0.13, 1.0 },
        .bottom_bleed = true,
    };
    const live_source: burin.store_studio.ViewportSource = .{ .live_burin = .{
        .instances = live_insts,
        .width = LIVE_W,
        .height = LIVE_H,
        .clear_color = .{ 0.04, 0.05, 0.09, 1.0 },
        .glyph_atlas = atlas,
    } };

    var iphone_fb = burin.cpu_raster.Framebuffer.init(iphone_prof.width, iphone_prof.height, out_px[0 .. @as(usize, iphone_prof.width) * @as(usize, iphone_prof.height) * 4]);
    const iphone_res = try burin.store_studio.renderPosterRgb24(&iphone_spec, live_source, atlas, &iphone_fb, &scratch, png_buf);
    try verifyRgb24PngHeader(iphone_res.png, iphone_prof.width, iphone_prof.height);
    try writeOptionalPng(init.io, out_dir_opt, "iphone-6.9-hero.png", iphone_res.png);

    // 2. 1024x500 Google Play Feature Graphic (landscape split) + deterministic replay check.
    const fg_prof = burin.store_studio.DeviceProfile.play_feature_graphic;
    const fg_recipe = try burin.effect_ir.EffectRecipe.posterBackdrop(
        .{ 0, 0, @floatFromInt(fg_prof.width), @floatFromInt(fg_prof.height) },
        .{ 0.05, 0.08, 0.16, 1.0 },
        .{ 0.10, 0.15, 0.28, 1.0 },
        null,
        0.01,
    );
    const fg_spec: burin.store_studio.PosterSpec = .{
        .profile = fg_prof,
        .headline = "BURIN STUDIO",
        .subheadline = "DETERMINISTIC STORE ASSETS",
        .cta_label = "TRY NOW",
        .background = fg_recipe,
        .qa_bg_color = .{ 0.05, 0.08, 0.16, 1.0 },
    };
    var fg_fb = burin.cpu_raster.Framebuffer.init(fg_prof.width, fg_prof.height, out_px[0 .. @as(usize, fg_prof.width) * @as(usize, fg_prof.height) * 4]);
    const fg_res1 = try burin.store_studio.renderPosterRgb24(&fg_spec, live_source, atlas, &fg_fb, &scratch, png_buf);
    const fg_res2 = try burin.store_studio.renderPosterRgb24(&fg_spec, live_source, atlas, &fg_fb, &scratch, png_buf);
    if (fg_res1.qa.framebuffer_hash != fg_res2.qa.framebuffer_hash) return error.NonDeterministicReplay;
    try verifyRgb24PngHeader(fg_res1.png, fg_prof.width, fg_prof.height);
    try writeOptionalPng(init.io, out_dir_opt, "play-feature-graphic.png", fg_res1.png);

    // 3. 1080x1920 Android Phone poster from external raw RGBA capture with safe-area crop + bottom bleed.
    const raw_w: u32 = 180;
    const raw_h: u32 = 320;
    const raw_px = try alloc.alloc(u8, @as(usize, raw_w) * @as(usize, raw_h) * 4);
    var ry: u32 = 0;
    while (ry < raw_h) : (ry += 1) {
        var rx: u32 = 0;
        while (rx < raw_w) : (rx += 1) {
            const off = (@as(usize, ry) * @as(usize, raw_w) + @as(usize, rx)) * 4;
            if (ry < 24 or ry >= raw_h - 18) {
                raw_px[off..][0..4].* = .{ 255, 0, 0, 255 }; // OS status/nav bars to be cropped out
            } else {
                raw_px[off..][0..4].* = .{ 28, 44, 72, 255 };
            }
        }
    }
    const and_prof = burin.store_studio.DeviceProfile.android_phone;
    const and_recipe = try burin.effect_ir.EffectRecipe.posterBackdrop(
        .{ 0, 0, @floatFromInt(and_prof.width), @floatFromInt(and_prof.height) },
        .{ 0.05, 0.07, 0.14, 1.0 },
        .{ 0.09, 0.14, 0.24, 1.0 },
        null,
        0.01,
    );
    const and_spec: burin.store_studio.PosterSpec = .{
        .profile = and_prof,
        .headline = "RAW CAPTURE READY",
        .subheadline = "SAFE-AREA CROPPED",
        .background = and_recipe,
        .qa_bg_color = .{ 0.05, 0.07, 0.14, 1.0 },
        .bottom_bleed = true,
    };
    var and_fb = burin.cpu_raster.Framebuffer.init(and_prof.width, and_prof.height, out_px[0 .. @as(usize, and_prof.width) * @as(usize, and_prof.height) * 4]);
    const and_res = try burin.store_studio.renderPosterRgb24(&and_spec, .{ .raw_rgba = .{
        .pixels = raw_px,
        .width = raw_w,
        .height = raw_h,
        .crop_top_px = 24,
        .crop_bottom_px = 18,
    } }, atlas, &and_fb, &scratch, png_buf);
    try verifyRgb24PngHeader(and_res.png, and_prof.width, and_prof.height);
    try writeOptionalPng(init.io, out_dir_opt, "android-phone-raw.png", and_res.png);

    // 4. Falsification: low-contrast CTA on 7" tablet profile MUST fail automated QA immediately.
    const tab7_prof = burin.store_studio.DeviceProfile.android_tablet_7;
    const tab7_recipe = try burin.effect_ir.EffectRecipe.posterBackdrop(
        .{ 0, 0, @floatFromInt(tab7_prof.width), @floatFromInt(tab7_prof.height) },
        .{ 0.05, 0.07, 0.14, 1.0 },
        .{ 0.10, 0.12, 0.22, 1.0 },
        null,
        0.0,
    );
    var tab7_spec: burin.store_studio.PosterSpec = .{
        .profile = tab7_prof,
        .headline = "TABLET CHECK",
        .cta_label = "LOW CONTRAST",
        .cta_fill_color = .{ 0.85, 0.88, 0.92, 1.0 },
        .cta_text_color = .{ 0.90, 0.92, 0.95, 1.0 }, // deliberate contrast violation!
        .background = tab7_recipe,
        .qa_bg_color = .{ 0.05, 0.07, 0.14, 1.0 },
        .fail_on_qa = false,
    };
    var tab7_fb = burin.cpu_raster.Framebuffer.init(tab7_prof.width, tab7_prof.height, out_px[0 .. @as(usize, tab7_prof.width) * @as(usize, tab7_prof.height) * 4]);
    const bad_qa = try burin.store_studio.renderPoster(&tab7_spec, live_source, atlas, &tab7_fb, &scratch);
    if (bad_qa.ok() or bad_qa.chrome_report.contrast_violations == 0) {
        return error.ExpectedContrastViolation;
    }
    tab7_spec.fail_on_qa = true;
    if (burin.store_studio.renderPoster(&tab7_spec, live_source, atlas, &tab7_fb, &scratch)) |_| {
        return error.ExpectedQaFalsificationFailure;
    } else |err| {
        if (err != error.PosterQaFailed) return err;
    }
    // Control check: fixing ONLY CTA colors makes the exact same tablet layout pass QA.
    tab7_spec.cta_fill_color = .{ 0.10, 0.36, 0.82, 1.0 };
    tab7_spec.cta_text_color = .{ 0.98, 0.99, 1.0, 1.0 };
    const good_tab7_qa = try burin.store_studio.renderPoster(&tab7_spec, live_source, atlas, &tab7_fb, &scratch);
    if (!good_tab7_qa.ok()) return error.ExpectedTabletControlPass;

    const combined_hash = iphone_res.qa.framebuffer_hash ^
        std.math.rotl(u64, fg_res1.qa.framebuffer_hash, 13) ^
        std.math.rotl(u64, and_res.qa.framebuffer_hash, 29);

    var stdout_buf: [512]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .init(.stdout(), init.io, &stdout_buf);
    const out = &stdout_writer.interface;
    try out.print(
        "[store-studio-demo] PASS iphone=1290x2796({d}B) feature=1024x500({d}B) android=1080x1920({d}B) qa_falsified=1 replay_hash=0x{x:0>16}\n",
        .{ iphone_res.png.len, fg_res1.png.len, and_res.png.len, combined_hash },
    );
    try out.flush();
}
