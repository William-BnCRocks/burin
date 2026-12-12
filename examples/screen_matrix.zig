const std = @import("std");
const burin = @import("burin");
const composer = @import("responsive_composer.zig");
const sweep = @import("screen_sweep.zig");
const cpu = burin.cpu_raster;

const Profile = struct {
    name: []const u8,
    input: composer.Inputs,
};

const phone: burin.ViewportMetrics = .{
    .width_dp = 393,
    .height_dp = 852,
    .scale_factor = 3,
    .safe_area = .{ .top = 59, .bottom = 34 },
};
const tablet: burin.ViewportMetrics = .{
    .width_dp = 1180,
    .height_dp = 820,
    .scale_factor = 2,
    .safe_area = .{ .top = 24, .bottom = 20 },
};
const profiles = blk: {
    var keyboard = phone;
    keyboard.keyboard_inset = 336;
    break :blk [_]Profile{
        .{ .name = "Phone", .input = .{ .viewport = phone } },
        .{ .name = "Keyboard", .input = .{ .viewport = keyboard } },
        .{ .name = "Large type", .input = .{ .long_label = true, .viewport = .{
            .width_dp = 320,
            .height_dp = 760,
            .scale_factor = 2,
            .font_scale = 2,
            .safe_area = .{ .top = 24, .bottom = 16 },
        } } },
        .{ .name = "Landscape", .input = .{ .viewport = .{
            .width_dp = 852,
            .height_dp = 393,
            .scale_factor = 3,
            .safe_area = .{ .left = 59, .right = 59, .bottom = 21 },
        } } },
        .{ .name = "Book fold", .input = .{ .viewport = .{
            .width_dp = 717,
            .height_dp = 841,
            .scale_factor = 2.6,
            .safe_area = .{ .top = 28, .bottom = 24 },
            .fold_posture = .book,
            .hinge_rect = .{ 346, 0, 24, 841 },
        } } },
        .{ .name = "Split window", .input = .{ .viewport = tablet, .split = true } },
        .{ .name = "Tablet", .input = .{ .viewport = tablet } },
        .{ .name = "Desktop", .input = .{ .viewport = .{ .width_dp = 1440, .height_dp = 900 } } },
        .{ .name = "Ultrawide", .input = .{ .viewport = .{ .width_dp = 2560, .height_dp = 1080 } } },
        .{ .name = "4K", .input = .{ .viewport = .{ .width_dp = 1920, .height_dp = 1080, .scale_factor = 2 } } },
    };
};

const Options = struct {
    output: ?[]const u8 = null,
    custom: ?Profile = null,

    fn parse(args: anytype) !Options {
        var opt: Options = .{};
        var requested: ?composer.Policy = null;
        while (args.next()) |arg| {
            const value = args.next() orelse return error.MissingValue;
            if (std.mem.eql(u8, arg, "--out") and opt.output == null) {
                if (value.len == 0 or std.mem.startsWith(u8, value, "--")) return error.InvalidPath;
                opt.output = value;
            } else if (std.mem.eql(u8, arg, "--size") and opt.custom == null) {
                var parts = std.mem.splitScalar(u8, value, 'x');
                const w = try std.fmt.parseInt(u16, parts.first(), 10);
                const h = try std.fmt.parseInt(u16, parts.next() orelse return error.InvalidSize, 10);
                if (parts.next() != null) return error.InvalidSize;
                opt.custom = .{ .name = "Custom", .input = .{ .viewport = try burin.ViewportMetrics.desktop(@floatFromInt(w), @floatFromInt(h), 1) } };
            } else if (std.mem.eql(u8, arg, "--layout") and requested == null) {
                requested = std.meta.stringToEnum(composer.Policy, value) orelse return error.InvalidLayout;
            } else return error.InvalidArgument;
        }
        if (requested) |policy| {
            if (opt.custom) |*custom| custom.input.policy = policy else return error.LayoutRequiresSize;
        }
        return opt;
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const alloc = init.gpa;
    var args = try init.minimal.args.iterateAllocator(alloc);
    defer args.deinit();
    _ = args.next();
    const options = Options.parse(&args) catch |err| {
        std.debug.print("usage: zig build test-screens -- [--size WIDTHxHEIGHT [--layout inline_only|stacked_only|prefer_inline]] [--out NEW_DIRECTORY]\n", .{});
        return err;
    };
    var start = std.Io.Timestamp.now(io, .awake);
    if (options.custom == null) {
        try sweep.run(alloc);
        std.debug.print("[screens] sweep and replay {d} ms\n", .{@divTrunc(start.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds, std.time.ns_per_ms)});
        start = std.Io.Timestamp.now(io, .awake);
    }
    const count: usize = if (options.custom != null) 1 else profiles.len;
    if (options.custom) |custom|
        try inspect(io, alloc, &.{custom}, options.output)
    else
        try inspect(io, alloc, &profiles, options.output);
    std.debug.print("[screens] {d} profiles, {d} PNGs, {d} ms\n", .{
        count, if (options.output != null) count else 0, @divTrunc(start.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds, std.time.ns_per_ms),
    });
}

fn inspect(io: std.Io, alloc: std.mem.Allocator, items: []const Profile, path: ?[]const u8) !void {
    const atlas = try alloc.create(burin.atlas.GlyphAtlas);
    defer alloc.destroy(atlas);
    const scratch = try alloc.create(composer.Scratch);
    defer alloc.destroy(scratch);
    const live = try alloc.create(burin.a11y.ActionSurface);
    defer alloc.destroy(live);
    var directory: ?std.Io.Dir = null;
    defer if (directory) |dir| dir.close(io);
    var page: [8192]u8 = undefined;
    var html = std.Io.Writer.fixed(&page);

    for (items, 0..) |item, i| {
        const vp = item.input.viewport;
        const w: u32 = @intFromFloat(@round(vp.width_dp * vp.scale_factor));
        const h: u32 = @intFromFloat(@round(vp.height_dp * vp.scale_factor));
        errdefer std.debug.print("[screens] failed {s} at {d}x{d} pixels\n", .{ item.name, w, h });
        live.initInPlace(1);
        const planned = try composer.render(item.input, scratch, live, null);
        var rects: [3][4]f32 = undefined;
        if (live.count != rects.len) return error.MissingAction;
        for (live.slice(), &rects, 0..) |action, *r, n| {
            if (action.action_id != 201 + n) return error.ActionMismatch;
            r.* = action.rect;
        }

        live.initInPlace(1);
        atlas.reset();
        try atlas.setScaleFactor(vp.scale_factor);
        const drawn = try composer.render(item.input, scratch, live, atlas);
        if (drawn.variant != planned.variant or live.count != rects.len) return error.LayoutMismatch;
        for (live.slice(), rects, 0..) |action, rect, n| {
            if (action.action_id != 201 + n or !std.meta.eql(action.rect, rect)) return error.ActionMismatch;
        }
        const layout = if (drawn.variant == .stacked) "Stacked" else "Inline";
        std.debug.print("[screens] {s} {d}x{d} {s}\n", .{ item.name, w, h, layout });
        const out = path orelse continue;
        if (directory == null) {
            try std.Io.Dir.cwd().createDir(io, out, .default_dir);
            directory = try std.Io.Dir.cwd().openDir(io, out, .{});
            try html.writeAll(@embedFile("screen_gallery.html"));
        }
        const dir = directory.?;
        const png_size = try cpu.pngRgb24BufferSize(w, h);
        const pixels = try alloc.alloc(u8, @as(usize, w) * h * 4);
        defer alloc.free(pixels);
        const png = try alloc.alloc(u8, png_size);
        defer alloc.free(png);
        var fb = cpu.Framebuffer.initScaled(w, h, vp.scale_factor, pixels);
        cpu.rasterizeWithAtlas(&fb, drawn.instances, drawn.clear_color, atlas, null);
        var buf: [32]u8 = undefined;
        const file = try std.fmt.bufPrint(&buf, "screen-{d}.png", .{i});
        try dir.writeFile(io, .{ .sub_path = file, .data = try cpu.encodePngRgb24(&fb, png), .flags = .{ .exclusive = true } });
        try html.print(
            \\<a href="{s}"><figure><div><img src="{s}" alt="{s} composer"></div>
            \\<figcaption><strong>{s}</strong> {s}<small>{d} × {d} dp · {d} × {d} px</small></figcaption></figure></a>
        , .{ file, file, item.name, item.name, layout, vp.width_dp, vp.height_dp, w, h });
    }
    if (directory) |dir| {
        try html.writeAll("</main>");
        try dir.writeFile(io, .{ .sub_path = "index.html", .data = html.buffered(), .flags = .{ .exclusive = true } });
    }
}

test {
    _ = composer;
    _ = sweep;
}
