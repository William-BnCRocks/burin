//! Headless screens for the typed app selected with -Dcomponent-app.
//! Draws the actual ui.App with ui.draw, verifies its ActionSurface and
//! rasterizes on the CPU. References are compared pixel for pixel; without
//! one a run is reported as capture only, never as a pass against an image.
const std = @import("std");
const burin = @import("burin");
const app = @import("application").app;
const options = @import("screen_app");
const matrix = @import("screen_matrix.zig");
const reference = @import("screen_reference.zig");

const ui = burin.ui;
const cpu = burin.cpu_raster;
const Sha256 = std.crypto.hash.sha2.Sha256;
const profiles = matrix.profiles;

const max_instances = 16384;
const usage = "usage: zig build test-screens -Dcomponent-app=APP.zig -- [--route PATH] [--profile N] [--out NEW_DIRECTORY] " ++
    "[--capture NEW_FILE.png] [--expect FILE.png] [--expect-semantics SHA256]\n";

const Options = struct {
    route: ?[]const u8 = null,
    profile: ?usize = null,
    output: ?[]const u8 = null,
    capture: ?[]const u8 = null,
    expect: ?[]const u8 = null,
    semantics: ?[64]u8 = null,

    fn parse(args: anytype) !Options {
        var opt: Options = .{};
        while (args.next()) |arg| {
            const value = args.next() orelse return error.MissingValue;
            if (value.len == 0 or std.mem.startsWith(u8, value, "--")) return error.MissingValue;
            if (std.mem.eql(u8, arg, "--route") and opt.route == null) {
                opt.route = value;
            } else if (std.mem.eql(u8, arg, "--profile") and opt.profile == null) {
                opt.profile = try std.fmt.parseInt(usize, value, 10);
                if (opt.profile.? >= profiles.len) return error.InvalidProfile;
            } else if (std.mem.eql(u8, arg, "--out") and opt.output == null) {
                opt.output = value;
            } else if (std.mem.eql(u8, arg, "--capture") and opt.capture == null) {
                opt.capture = value;
            } else if (std.mem.eql(u8, arg, "--expect") and opt.expect == null) {
                opt.expect = value;
            } else if (std.mem.eql(u8, arg, "--expect-semantics") and opt.semantics == null) {
                if (value.len != 64) return error.InvalidDigest;
                for (value) |c| if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return error.InvalidDigest;
                opt.semantics = value[0..64].*;
            } else return error.InvalidArgument;
        }
        const single = opt.capture != null or opt.expect != null or opt.semantics != null;
        if (single and opt.profile == null) return error.ReferenceRequiresProfile;
        return opt;
    }
};

/// Structured result, one JSON object per screen.
const Report = struct {
    source: []const u8,
    app: []const u8,
    route: []const u8,
    title: []const u8,
    page: usize,
    profile: usize,
    profile_name: []const u8,
    width_dp: f32,
    height_dp: f32,
    scale: f32,
    font_scale: f32,
    width_px: u32,
    height_px: u32,
    instances: usize,
    actions: usize,
    font_faces: usize,
    semantics_sha256: [64]u8,
    pixels_sha256: [64]u8,
    png: ?[]const u8 = null,
    /// "capture_only" when no reference was supplied, otherwise "match" or "mismatch".
    image: []const u8 = "capture_only",
    reference: ?[]const u8 = null,
    changed_pixels: usize = 0,
    changed_bounds: [4]u32 = @splat(0),
    changed_action: u32 = 0,
    semantics: []const u8 = "capture_only",
};

const Studio = struct {
    atlas: burin.atlas.GlyphAtlas,
    surface: burin.a11y.ActionSurface,
    planned: burin.a11y.ActionSurface,
    instances: [max_instances]burin.instance.Instance,

    fn render(self: *Studio, route: []const u8, page: usize, profile: usize, pixels: []u8) !Report {
        const vp = profiles[profile].input.viewport;
        const w, const h = try physical(vp);
        const pixel_count = @as(usize, w) * h;
        self.atlas.reset();
        try self.atlas.setScaleFactor(vp.scale_factor);
        var state: ui.State = .{ .page = page };
        // Like a host: the first frame publishes the component width that
        // responsive visibility uses, and the next frame must agree with it.
        self.planned.initInPlace(1);
        var builder = burin.kit.DrawBuilder.init(&self.instances, &burin.theme.LIGHT, &self.atlas);
        try ui.draw.draw(app, &state, vp, &builder, &self.planned);
        if (self.planned.component_width) |width| state.setViewportWidth(app, width);
        self.planned.initInPlace(1);
        builder = burin.kit.DrawBuilder.init(&self.instances, &burin.theme.LIGHT, &self.atlas);
        try ui.draw.draw(app, &state, vp, &builder, &self.planned);
        self.surface.initInPlace(1);
        builder = burin.kit.DrawBuilder.init(&self.instances, &burin.theme.LIGHT, &self.atlas);
        try ui.draw.draw(app, &state, vp, &builder, &self.surface);
        const digest_semantics = semantics(page, self.surface.slice());
        if (!std.mem.eql(u8, &digest_semantics, &semantics(page, self.planned.slice()))) return error.ActionMismatch;
        const color = rgba(ui.resolve(app, .app, .{}).background);
        const instances = builder.slice();
        checkStructure(vp, instances, &self.surface) catch |err| {
            for (self.surface.slice()) |*a| std.debug.print("[component-screens] action {d} \"{s}\" at {any}\n", .{ a.action_id, a.labelSlice(), a.rect });
            return err;
        };
        var fb = cpu.Framebuffer.initScaled(w, h, vp.scale_factor, pixels[0 .. pixel_count * 4]);
        cpu.rasterizeWithAtlas(&fb, instances, color, &self.atlas, null);
        var digest: [32]u8 = undefined;
        Sha256.hash(fb.pixels[0 .. pixel_count * 4], &digest, .{});
        return .{
            .source = options.source,
            .app = app.name,
            .route = route,
            .title = app.pages[page].title,
            .page = page,
            .profile = profile,
            .profile_name = profiles[profile].name,
            .width_dp = vp.width_dp,
            .height_dp = vp.height_dp,
            .scale = vp.scale_factor,
            .font_scale = vp.font_scale,
            .width_px = w,
            .height_px = h,
            .instances = instances.len,
            .actions = self.surface.count,
            .font_faces = app.font_faces.len,
            .semantics_sha256 = digest_semantics,
            .pixels_sha256 = hex(digest),
        };
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const alloc = init.gpa;
    var args = try init.minimal.args.iterateAllocator(alloc);
    defer args.deinit();
    _ = args.next();
    const opt = Options.parse(&args) catch |err| {
        std.debug.print(usage, .{});
        return err;
    };
    const started = std.Io.Timestamp.now(io, .awake);
    const route = opt.route orelse app.pages[0].path;
    const page = ui.pageFor(app, route) orelse {
        std.debug.print("[component-screens] {s} has no route {s}; routes:", .{ options.source, route });
        for (app.pages) |p| std.debug.print(" {s}", .{p.path});
        std.debug.print("\n", .{});
        return error.UnknownRoute;
    };
    const first = opt.profile orelse 0;
    const last = if (opt.profile) |p| p + 1 else profiles.len;

    // Every buffer is sized once for the largest selected profile.
    var largest: usize = 0;
    var png_bytes: usize = 0;
    for (profiles[first..last]) |p| {
        const w, const h = try physical(p.input.viewport);
        largest = @max(largest, @as(usize, w) * h);
        png_bytes = @max(png_bytes, cpu.pngBufferSize(w, h));
    }
    const pixels = try alloc.alloc(u8, largest * 4);
    defer alloc.free(pixels);
    const encoded = try alloc.alloc(u8, png_bytes);
    defer alloc.free(encoded);
    const studio = try alloc.create(Studio);
    defer alloc.destroy(studio);
    studio.atlas.initInPlace();

    var dir: ?std.Io.Dir = null;
    defer if (dir) |d| d.close(io);
    if (opt.output) |path| {
        try std.Io.Dir.cwd().createDir(io, path, .default_dir);
        dir = try std.Io.Dir.cwd().openDir(io, path, .{});
    }
    var log: [32768]u8 = undefined;
    var json = std.Io.Writer.fixed(&log);
    try json.writeAll("[\n");

    var failures: usize = 0;
    var references: usize = 0;
    for (first..last) |i| {
        const vp = profiles[i].input.viewport;
        var report = try studio.render(route, page, i, pixels);
        const w = report.width_px;
        const h = report.height_px;
        const fb = cpu.Framebuffer.initScaled(w, h, vp.scale_factor, pixels[0 .. @as(usize, w) * h * 4]);
        var name: [32]u8 = undefined;
        const file = try std.fmt.bufPrint(&name, "screen-{d}.png", .{i});
        if (dir) |d| {
            try d.writeFile(io, .{ .sub_path = file, .data = try cpu.encodePng(&fb, encoded), .flags = .{ .exclusive = true } });
            report.png = file;
        }
        if (opt.capture) |path| {
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = try cpu.encodePng(&fb, encoded), .flags = .{ .exclusive = true } });
            report.png = path;
        }
        if (opt.semantics) |want| {
            references += 1;
            const same = std.mem.eql(u8, &want, &report.semantics_sha256);
            report.semantics = if (same) "match" else "mismatch";
            if (!same) failures += 1;
        }
        if (opt.expect) |path| {
            references += 1;
            report.reference = path;
            const png = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(64 << 20));
            defer alloc.free(png);
            const expected = reference.read(alloc, png, w, h) catch |err| {
                std.debug.print("[component-screens] reference {s} is not a {d}x{d} capture from this tool: {s}\n", .{ path, w, h, @errorName(err) });
                return err;
            };
            defer alloc.free(expected);
            const diff = try alloc.alloc(u8, expected.len);
            defer alloc.free(diff);
            const result = try burin.screen_test.compare(&fb, expected, &studio.surface, diff);
            report.image = if (result.changed == 0) "match" else "mismatch";
            report.changed_pixels = result.changed;
            report.changed_bounds = result.bounds;
            report.changed_action = result.action_id;
            if (result.changed != 0) {
                failures += 1;
                if (dir) |d| {
                    try d.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&name, "expected-{d}.png", .{i}), .data = png, .flags = .{ .exclusive = true } });
                    const heatmap = cpu.Framebuffer.initScaled(w, h, vp.scale_factor, diff);
                    const rgb = try alloc.alloc(u8, try cpu.pngRgb24BufferSize(w, h));
                    defer alloc.free(rgb);
                    try d.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&name, "diff-{d}.png", .{i}), .data = try cpu.encodePngRgb24(&heatmap, rgb), .flags = .{ .exclusive = true } });
                }
            }
        }
        std.debug.print("[component-screens] {f}\n", .{std.json.fmt(report, .{})});
        try json.print("{s}{f}\n", .{ if (i == first) "" else ",", std.json.fmt(report, .{}) });
    }
    try json.writeAll("]\n");
    if (dir) |d| try d.writeFile(io, .{ .sub_path = "report.json", .data = json.buffered(), .flags = .{ .exclusive = true } });
    const mode = if (references == 0) "capture only, no references" else if (failures == 0) "verified" else "FAILED";
    std.debug.print("[component-screens] {s}: {d} screens, {d} references, {d} differences, {d} ms\n", .{
        mode, last - first, references, failures, elapsed(started, io),
    });
    if (failures != 0) return error.VisualRegression;
}

fn physical(vp: burin.ViewportMetrics) !struct { u32, u32 } {
    const w: u32 = @intFromFloat(@round(vp.width_dp * vp.scale_factor));
    const h: u32 = @intFromFloat(@round(vp.height_dp * vp.scale_factor));
    if (w == 0 or h == 0 or w > cpu.MAX_FB_DIM or h > cpu.MAX_FB_DIM) return error.InvalidViewport;
    return .{ w, h };
}

fn elapsed(start: std.Io.Timestamp, io: std.Io) i96 {
    return @divTrunc(start.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds, std.time.ns_per_ms);
}

fn hex(digest: [32]u8) [64]u8 {
    return std.fmt.bytesToHex(digest, .lower);
}

fn rgba(color: u32) [4]f32 {
    var out: [4]f32 = undefined;
    for (&out, 0..) |*c, i| c.* = @as(f32, @floatFromInt((color >> @intCast(24 - 8 * i)) & 255)) / 255;
    return out;
}

/// Published actions must be unique, labelled, inside a usable pane and the
/// topmost hit at their center. screen_test.verify additionally expects one
/// instance per control that exactly fills its action rect, which ui.draw
/// links, fields and scrolled controls do not produce.
fn checkStructure(vp: burin.ViewportMetrics, instances: []const burin.instance.Instance, actions: *const burin.a11y.ActionSurface) !void {
    const panes: [2][4]f32 = try vp.foldPanes() orelse @splat(vp.clampedRect());
    if (actions.truncated or actions.dropped_count != 0) return error.InvalidActionSurface;
    if (actions.focused_action_id != 0 and actions.focusedItem() == null) return error.InvalidFocus;
    for (instances) |*inst| {
        if (!inst.isValid() or cpu.tryScaleInstanceForFb(inst, vp.scale_factor) == null) return error.InvalidInstance;
    }
    for (actions.slice(), 0..) |*item, i| {
        if (actions.findById(item.action_id) != item or item.label_len == 0 or
            !std.unicode.utf8ValidateSlice(item.labelSlice())) return error.InvalidAction;
        const r = item.rect;
        if (!(@min(r[2], r[3]) * vp.scale_factor >= 1) or (!inside(panes[0], r) and !inside(panes[1], r))) return error.UnsafeTarget;
        if (!item.enabled) continue;
        const p = item.centerLogical();
        if (item.capabilities_mask == 0 or !actions.isTopmostAtPoint(i, p[0], p[1])) return error.UnreachableControl;
        const hit = burin.hit_test.hitTestInstances(instances, p[0], p[1]) orelse return error.MissingHit;
        if (hit.node_id != item.action_id) return error.WrongHit;
    }
}

fn inside(outer: [4]f32, inner: [4]f32) bool {
    return inner[0] >= outer[0] and inner[1] >= outer[1] and
        inner[0] + inner[2] <= outer[0] + outer[2] and inner[1] + inner[3] <= outer[1] + outer[3];
}

/// Route, title and every published action, independent of pixels.
fn semantics(page: usize, actions: []const burin.a11y.ActionItem) [64]u8 {
    var h = Sha256.init(.{});
    h.update(app.pages[page].path);
    h.update(&.{0});
    h.update(app.pages[page].title);
    h.update(&.{0});
    for (actions) |*a| {
        var fixed: [4 + 2 + 3 + 16]u8 = undefined;
        std.mem.writeInt(u32, fixed[0..4], a.action_id, .little);
        std.mem.writeInt(u16, fixed[4..6], a.capabilities_mask, .little);
        fixed[6] = @intFromBool(a.enabled);
        fixed[7] = @intFromBool(a.focused);
        fixed[8] = @intFromBool(a.checked);
        for (a.rect, 0..) |v, i| std.mem.writeInt(u32, fixed[9 + 4 * i ..][0..4], @bitCast(v), .little);
        h.update(&fixed);
        h.update(a.labelSlice());
        h.update(&.{0});
    }
    return hex(h.finalResult());
}

test "options reject ambiguous or malformed selections" {
    const Args = struct {
        list: []const []const u8,
        i: usize = 0,
        fn next(self: *@This()) ?[]const u8 {
            if (self.i == self.list.len) return null;
            defer self.i += 1;
            return self.list[self.i];
        }
    };
    const cases = [_]struct { []const []const u8, ?anyerror }{
        .{ &.{ "--profile", "0", "--expect", "a.png" }, null },
        .{ &.{ "--expect", "a.png" }, error.ReferenceRequiresProfile },
        .{ &.{ "--profile", "99" }, error.InvalidProfile },
        .{ &.{ "--route", "--profile" }, error.MissingValue },
        .{ &.{ "--profile", "0", "--expect-semantics", "abc" }, error.InvalidDigest },
        .{ &.{ "--route", "/", "--route", "/" }, error.InvalidArgument },
        .{ &.{"--out"}, error.MissingValue },
    };
    for (cases) |c| {
        var args: Args = .{ .list = c[0] };
        if (c[1]) |want| try std.testing.expectError(want, Options.parse(&args)) else _ = try Options.parse(&args);
    }
}

test "structure rejects actions that do not own their center hit" {
    const ga = try std.testing.allocator.create(burin.atlas.GlyphAtlas);
    defer std.testing.allocator.destroy(ga);
    ga.initInPlace();
    var buf: [4]burin.instance.Instance = undefined;
    var b = burin.kit.DrawBuilder.init(&buf, &burin.theme.LIGHT, ga);
    try b.rectId(10, 10, 100, 44, .{ 0, 0, 0, 1 }, .{ 0, 0, 0, 0 }, 0, 0, 7);
    const vp = try burin.ViewportMetrics.desktop(200, 100, 1);
    var surface = burin.a11y.ActionSurface.init(1);
    surface.publish(&.{burin.a11y.ActionItem.init(7, "Open", true, .{ 10, 10, 100, 44 })});
    try checkStructure(vp, b.slice(), &surface);
    surface.publish(&.{burin.a11y.ActionItem.init(8, "Open", true, .{ 10, 10, 100, 44 })});
    try std.testing.expectError(error.WrongHit, checkStructure(vp, b.slice(), &surface));
    surface.publish(&.{burin.a11y.ActionItem.init(7, "Open", true, .{ 150, 10, 100, 44 })});
    try std.testing.expectError(error.UnsafeTarget, checkStructure(vp, b.slice(), &surface));
}

test {
    _ = reference;
}
