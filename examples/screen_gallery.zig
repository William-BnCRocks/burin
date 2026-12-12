const std = @import("std");
const burin = @import("burin");
const reference = @import("screen_reference.zig");
const cpu = burin.cpu_raster;
const Gallery = @This();

io: std.Io,
alloc: std.mem.Allocator,
path: ?[]const u8,
dir: ?std.Io.Dir = null,
html: std.Io.Writer,
count: usize = 0,
references: usize = 0,
failures: usize = 0,

pub fn close(self: *Gallery) void {
    if (self.dir) |dir| dir.close(self.io);
}

pub fn finish(self: *Gallery) !void {
    if (self.dir != null) {
        try self.html.writeAll("</main></html>");
        try self.write("index.html", self.html.buffered());
    }
    if (self.failures != 0) return error.VisualRegression;
}

fn write(self: *Gallery, file: []const u8, bytes: []const u8) !void {
    if (self.dir == null) {
        const path = self.path.?;
        try std.Io.Dir.cwd().createDir(self.io, path, .default_dir);
        self.dir = try std.Io.Dir.cwd().openDir(self.io, path, .{});
        try self.html.writeAll(@embedFile("screen_gallery.html"));
    }
    try self.dir.?.writeFile(self.io, .{ .sub_path = file, .data = bytes, .flags = .{ .exclusive = true } });
}

pub fn report(self: *Gallery, index: ?usize, cause: anyerror, full_sweep: bool) !void {
    var buf: [512]u8 = undefined;
    var message = std.Io.Writer.fixed(&buf);
    try message.print("{s}\n", .{@errorName(cause)});
    if (full_sweep) {
        const sweep = "Replay sweep: zig build test-screens";
        std.debug.print(sweep ++ "\n", .{});
        try message.writeAll(sweep ++ " -- --out NEW_DIR\n");
    }
    if (index) |i| {
        const frame = "Inspect single frame: zig build test-screens -- --case {d}";
        std.debug.print(frame ++ "\n", .{i});
        try message.print(frame ++ " --out NEW_DIR\n", .{i});
    }
    if (self.path == null) return;
    try self.write("failure.txt", message.buffered());
    try self.html.print("<article class=failed><pre style=white-space:pre-wrap>{s}</pre></article>", .{message.buffered()});
}

fn image(self: *Gallery, file: []const u8, fb: *const cpu.Framebuffer, rgba: bool) !void {
    const size = if (rgba) cpu.pngBufferSize(fb.width, fb.height) else try cpu.pngRgb24BufferSize(fb.width, fb.height);
    const buf = try self.alloc.alloc(u8, size);
    defer self.alloc.free(buf);
    try self.write(file, if (rgba) try cpu.encodePng(fb, buf) else try cpu.encodePngRgb24(fb, buf));
}

pub const View = struct {
    name: []const u8,
    replay: []const u8,
    layout: []const u8,
    viewport: burin.ViewportMetrics,
    baseline: ?[]const u8 = null,
    boundary: bool = false,
};

pub fn inspect(self: *Gallery, view: View, instances: []const burin.instance.Instance, color: [4]f32, live: *const burin.a11y.ActionSurface, atlas: *const burin.atlas.GlyphAtlas) !void {
    const vp = view.viewport;
    try burin.screen_test.verify(vp, instances, color, live);
    const w: u32 = @intFromFloat(@round(vp.width_dp * vp.scale_factor));
    const h: u32 = @intFromFloat(@round(vp.height_dp * vp.scale_factor));
    if (w == 0 or h == 0 or w > cpu.MAX_FB_DIM or h > cpu.MAX_FB_DIM) return error.InvalidViewport;
    const index = self.count;
    self.count += 1;
    std.debug.print("[screens] {s} {d}x{d} {s} {s}\n", .{ view.name, w, h, view.layout, view.replay });
    if (self.path == null and view.baseline == null) return;
    const pixels = try self.alloc.alloc(u8, @as(usize, w) * h * 4);
    defer self.alloc.free(pixels);
    var fb = cpu.Framebuffer.initScaled(w, h, vp.scale_factor, pixels);
    cpu.rasterizeWithAtlas(&fb, instances, color, atlas, null);
    var buf: [32]u8 = undefined;
    const file = try std.fmt.bufPrint(&buf, "screen-{d}.png", .{index});
    if (self.path != null) try self.image(file, &fb, view.baseline != null);
    var change: ?burin.screen_test.Difference = null;
    if (view.baseline) |png| {
        self.references += 1;
        const expected = try reference.read(self.alloc, png, w, h);
        defer self.alloc.free(expected);
        const result = try burin.screen_test.compare(&fb, expected, live, null);
        if (result.changed > 0) {
            self.failures += 1;
            change = result;
            std.debug.print("visual regression: {s}, {d} pixels, xywh={any}, action={d}. Replay: zig build test-screens -- {s} --out NEW_DIR\n", .{
                view.name, result.changed, result.bounds, result.action_id, view.replay,
            });
            if (self.path != null) {
                const diff = try self.alloc.alloc(u8, pixels.len);
                defer self.alloc.free(diff);
                _ = try burin.screen_test.compare(&fb, expected, live, diff);
                var path: [40]u8 = undefined;
                try self.write(try std.fmt.bufPrint(&path, "expected-{d}.png", .{index}), png);
                const heatmap = cpu.Framebuffer.initScaled(w, h, vp.scale_factor, diff);
                try self.image(try std.fmt.bufPrint(&path, "diff-{d}.png", .{index}), &heatmap, false);
            }
        }
    }
    if (self.path == null) return;
    const group: []const u8 = if (view.baseline != null) "Reference" else if (view.boundary) "Boundary" else "Display";
    try self.html.print(
        \\<article class="{s}"><a href="{s}"><div><img loading="lazy" src="{s}" alt="{s}"></div></a>
        \\<h2>{s} <span>{s}</span></h2><p>{d} × {d} dp · {d} × {d} px</p>
        \\<p>{d}× type · {d} dp keyboard · {s}</p><code>{s}</code>
    , .{ if (change != null) "failed" else "ok", file, file, view.name, view.name, view.layout, vp.width_dp, vp.height_dp, w, h, vp.font_scale, vp.keyboard_inset, group, view.replay });
    if (change) |d| try self.html.print(
        \\<p><b>{d} changed pixels · action {d}</b></p><nav><a href="expected-{d}.png">Expected</a> · <a href="{s}">Actual</a> · <a href="diff-{d}.png">Difference</a></nav>
        \\<a href="diff-{d}.png"><img src="diff-{d}.png" alt="Highlighted changes"></a>
    , .{ d.changed, d.action_id, index, file, index, index, index });
    try self.html.writeAll("</article>");
}

test {
    _ = reference;
}
