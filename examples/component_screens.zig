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
/// The selected profile can impose a tighter physical limit at higher scales.
const max_width_dp = cpu.MAX_FB_DIM;
const usage = "usage: zig build test-screens -Dcomponent-app=APP.zig -- [--route PATH] [--profile N [--width DP]] [--out NEW_DIRECTORY] " ++
    "[--capture NEW_FILE.png] [--expect FILE.png] [--expect-semantics SHA256]\n" ++
    std.fmt.comptimePrint("N is 0 to {d}. --width (1 to {d}) replaces only that profile's logical width. " ++
        "--width, --capture, --expect and --expect-semantics require --profile.\n", .{ profiles.len - 1, max_width_dp });

const Options = struct {
    route: ?[]const u8 = null,
    profile: ?usize = null,
    /// Logical width replacing the selected profile's, keeping its other metrics.
    width: ?u16 = null,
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
            } else if (std.mem.eql(u8, arg, "--width") and opt.width == null) {
                const width = std.fmt.parseInt(u16, value, 10) catch return error.InvalidWidth;
                if (width == 0 or width > max_width_dp) return error.InvalidWidth;
                opt.width = width;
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
        if (opt.width != null and opt.profile == null) return error.WidthRequiresProfile;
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
    /// --width when given. width_dp and width_px are always the drawn size.
    width_override: ?u16 = null,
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
    /// Paths relative to the --out directory, or the --capture path.
    png: ?[]const u8 = null,
    expected_png: ?[]const u8 = null,
    diff_png: ?[]const u8 = null,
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

    fn render(self: *Studio, route: []const u8, page: usize, profile: usize, vp: burin.ViewportMetrics, pixels: []u8) !Report {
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
            for (self.surface.slice()) |*a| note("[component-screens] action {d} \"{s}\" at {any}\n", .{ a.action_id, a.labelSlice(), a.rect });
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
    return run(io, alloc, std.Io.Dir.cwd(), opt);
}

// Resolve the parent after creating the output directory, while it is
// still empty. This catches aliases through "." or a linked parent and
// reserves comparison names even when this particular image will match.
fn checkCapture(io: std.Io, alloc: std.mem.Allocator, root: std.Io.Dir, opt: Options) !void {
    const capture = opt.capture orelse return;
    if (root.access(io, capture, .{})) |_| {
        note("[component-screens] capture {s} already exists\n", .{capture});
        return error.PathAlreadyExists;
    } else |err| if (err != error.FileNotFound) return err;
    const output = opt.output orelse return;
    const leaf = std.fs.path.basename(capture);
    var reserved = std.ascii.eqlIgnoreCase(leaf, "report.json");
    var buf: [32]u8 = undefined;
    for ([_][]const u8{ "screen", "expected", "diff" }) |kind| {
        const name = try std.fmt.bufPrint(&buf, "{s}-{d}.png", .{ kind, opt.profile.? });
        if (std.ascii.eqlIgnoreCase(leaf, name)) reserved = true;
    }
    if (!reserved) return;
    const parent = root.realPathFileAlloc(io, std.fs.path.dirname(capture) orelse ".", alloc) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer alloc.free(parent);
    const target = try root.realPathFileAlloc(io, output, alloc);
    defer alloc.free(target);
    if (std.mem.eql(u8, parent, target)) {
        note("[component-screens] capture {s} conflicts with a generated report artifact\n", .{capture});
        return error.PathAlreadyExists;
    }
}

/// Every path is relative to root.
fn run(io: std.Io, alloc: std.mem.Allocator, root: std.Io.Dir, opt: Options) !void {
    const started = std.Io.Timestamp.now(io, .awake);
    const route = opt.route orelse app.pages[0].path;
    const page = ui.pageFor(app, route) orelse {
        note("[component-screens] {s} has no route {s}; routes:", .{ options.source, route });
        for (app.pages[0..@min(app.pages.len, 16)]) |p| note(" {s}", .{p.path});
        if (app.pages.len > 16) note(" and {d} more", .{app.pages.len - 16});
        note("\n", .{});
        return error.UnknownRoute;
    };
    const first = opt.profile orelse 0;
    const last = if (opt.profile) |p| p + 1 else profiles.len;

    // Every buffer is sized once for the largest selected profile.
    var largest: usize = 0;
    var png_bytes: usize = 0;
    for (first..last) |i| {
        const w, const h = try physical(try viewportFor(opt, i));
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

    // Inputs are read and outputs claimed before anything is written, so a
    // capture can never stand in for a missing or aliased reference.
    var png: []u8 = &.{};
    defer alloc.free(png);
    var expected: []u8 = &.{};
    defer alloc.free(expected);
    if (opt.expect) |path| {
        const w, const h = try physical(try viewportFor(opt, first));
        png = root.readFileAlloc(io, path, alloc, .limited(referenceLimit(w, h))) catch |err| {
            note("[component-screens] cannot read reference {s}: {s}\n", .{ path, @errorName(err) });
            if (err == error.StreamTooLong) return error.InvalidReference;
            return err;
        };
        expected = reference.read(alloc, png, w, h) catch |err| {
            note("[component-screens] reference {s} is not a {d}x{d} capture from this tool: {s}\n", .{ path, w, h, @errorName(err) });
            return err;
        };
    }
    {
        if (opt.output) |path| {
            root.createDir(io, path, .default_dir) catch |err| {
                note("[component-screens] --out {s} must be a new directory: {s}\n", .{ path, @errorName(err) });
                return err;
            };
        }
        errdefer if (opt.output) |path| root.deleteDir(io, path) catch {};
        try checkCapture(io, alloc, root, opt);
    }
    var dir: ?std.Io.Dir = null;
    defer if (dir) |d| d.close(io);
    var report_file: ?std.Io.File = null;
    defer if (report_file) |f| f.close(io);
    var log: [4096]u8 = undefined;
    var file_writer: std.Io.File.Writer = undefined;
    if (opt.output) |path| {
        dir = try root.openDir(io, path, .{});
        report_file = try dir.?.createFile(io, "report.json", .{ .exclusive = true });
        file_writer = report_file.?.writer(io, &log);
        try file_writer.interface.writeAll("[\n");
    }

    var failures: usize = 0;
    var references: usize = 0;
    for (first..last) |i| {
        // Keep completed screens on failure. Scope cleanup to this iteration
        // so a later VisualRegression cannot close the array a second time.
        errdefer if (report_file != null) finishReport(&file_writer.interface) catch {};

        const vp = try viewportFor(opt, i);
        var report = try studio.render(route, page, i, vp, pixels);
        report.width_override = opt.width;
        const w = report.width_px;
        const h = report.height_px;
        const fb = cpu.Framebuffer.initScaled(w, h, vp.scale_factor, pixels[0 .. @as(usize, w) * h * 4]);
        var screen_name: [32]u8 = undefined;
        var expected_name: [32]u8 = undefined;
        var diff_name: [32]u8 = undefined;
        const file = try std.fmt.bufPrint(&screen_name, "screen-{d}.png", .{i});
        if (dir) |d| {
            try d.writeFile(io, .{ .sub_path = file, .data = try cpu.encodePng(&fb, encoded), .flags = .{ .exclusive = true } });
            report.png = file;
        }
        if (opt.capture) |path| {
            try root.writeFile(io, .{ .sub_path = path, .data = try cpu.encodePng(&fb, encoded), .flags = .{ .exclusive = true } });
            if (dir == null) report.png = path;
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
                    report.expected_png = try std.fmt.bufPrint(&expected_name, "expected-{d}.png", .{i});
                    try d.writeFile(io, .{ .sub_path = report.expected_png.?, .data = png, .flags = .{ .exclusive = true } });
                    const heatmap = cpu.Framebuffer.initScaled(w, h, vp.scale_factor, diff);
                    const rgb = try alloc.alloc(u8, try cpu.pngRgb24BufferSize(w, h));
                    defer alloc.free(rgb);
                    report.diff_png = try std.fmt.bufPrint(&diff_name, "diff-{d}.png", .{i});
                    try d.writeFile(io, .{ .sub_path = report.diff_png.?, .data = try cpu.encodePngRgb24(&heatmap, rgb), .flags = .{ .exclusive = true } });
                }
            }
        }
        note("[component-screens] {f}\n", .{std.json.fmt(report, .{})});
        if (report_file != null) try file_writer.interface.print("{s}{f}\n", .{ if (i == first) "" else ",", std.json.fmt(report, .{}) });
    }
    if (report_file != null) try finishReport(&file_writer.interface);
    const mode = if (references == 0) "capture only, no references" else if (failures == 0) "verified" else "FAILED";
    note("[component-screens] {s}: {d} screens, {d} references, {d} differences, {d} ms\n", .{
        mode, last - first, references, failures, elapsed(started, io),
    });
    if (failures != 0) return error.VisualRegression;
}

fn finishReport(writer: *std.Io.Writer) !void {
    try writer.writeAll("]\n");
    try writer.flush();
}

/// The selected preset, with only its logical width replaced by --width.
fn viewportFor(opt: Options, i: usize) !burin.ViewportMetrics {
    var vp = profiles[i].input.viewport;
    if (opt.width) |w| vp.width_dp = @floatFromInt(w);
    vp.validate() catch |err| {
        note("[component-screens] profile {d} ({s}) at {d} dp wide is not a valid viewport: {s}\n", .{ i, profiles[i].name, vp.width_dp, @errorName(err) });
        return err;
    };
    _ = physical(vp) catch |err| {
        note("[component-screens] profile {d} ({s}) at {d} dp x{d} exceeds {d} physical pixels\n", .{ i, profiles[i].name, vp.width_dp, vp.scale_factor, cpu.MAX_FB_DIM });
        return err;
    };
    return vp;
}

/// Unit tests check results instead of reading the log.
fn note(comptime fmt: []const u8, args: anytype) void {
    if (!@import("builtin").is_test) std.debug.print(fmt, args);
}

// readFileAlloc's limit is exclusive. Size it for the encoder used by --capture.
fn referenceLimit(w: u32, h: u32) usize {
    return cpu.pngBufferSize(w, h) + 1;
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

test "--width overrides one profile and rejects bad values" {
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
        .{ &.{ "--profile", "12", "--width", "600" }, null },
        .{ &.{ "--width", "600" }, error.WidthRequiresProfile },
        .{ &.{ "--profile", "12", "--width", "600", "--width", "601" }, error.InvalidArgument },
        .{ &.{ "--profile", "12", "--width", "0" }, error.InvalidWidth },
        .{ &.{ "--profile", "12", "--width", "5120" }, null },
        .{ &.{ "--profile", "12", "--width", "8193" }, error.InvalidWidth },
        .{ &.{ "--profile", "12", "--width", "-1" }, error.InvalidWidth },
        .{ &.{ "--profile", "12", "--width", "70000" }, error.InvalidWidth },
    };
    for (cases) |c| {
        var args: Args = .{ .list = c[0] };
        if (c[1]) |want| try std.testing.expectError(want, Options.parse(&args)) else _ = try Options.parse(&args);
    }
}

const Screen = struct { width_dp: f32, width_px: u32, height_px: u32, width_override: ?u16, actions: usize, semantics_sha256: []const u8 };

fn screenAt(tmp: std.Io.Dir, out: []const u8, width: u16) !std.json.Parsed([]const Screen) {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    try run(io, gpa, tmp, .{ .profile = 12, .width = width, .output = out });
    var path: [64]u8 = undefined;
    const json = try tmp.readFileAlloc(io, try std.fmt.bufPrint(&path, "{s}/report.json", .{out}), gpa, .unlimited);
    defer gpa.free(json);
    return std.json.parseFromSlice([]const Screen, gpa, json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}

test "visibility controls change at the app's 600 dp breakpoint" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Profile 12 is 397x320 at scale 1 without insets; the sidebar needs 600.
    const below = try screenAt(tmp.dir, "w599", 599);
    defer below.deinit();
    const at = try screenAt(tmp.dir, "w600", 600);
    defer at.deinit();
    const above = try screenAt(tmp.dir, "w601", 601);
    defer above.deinit();
    for ([_][]const Screen{ below.value, at.value, above.value }, [_]u16{ 599, 600, 601 }) |r, w| {
        try std.testing.expectEqual(1, r.len);
        try std.testing.expectEqual(@as(f32, @floatFromInt(w)), r[0].width_dp);
        try std.testing.expectEqual(w, r[0].width_px);
        try std.testing.expectEqual(320, r[0].height_px);
        try std.testing.expectEqual(w, r[0].width_override.?);
    }
    // Commands, Draft and Save, then Sidebar and Compact from 600.
    try std.testing.expectEqual(3, below.value[0].actions);
    try std.testing.expectEqual(5, at.value[0].actions);
    try std.testing.expectEqual(5, above.value[0].actions);
    try std.testing.expect(!std.mem.eql(u8, below.value[0].semantics_sha256, at.value[0].semantics_sha256));
    const io = std.testing.io;
    for ([_][]const u8{ "w599/screen-12.png", "w600/screen-12.png", "w601/screen-12.png" }) |png| try tmp.dir.access(io, png, .{});
}

test "a valid wide reference can exceed 64 MiB" {
    const w, const h = try physical(try viewportFor(.{ .profile = 9, .width = 4096 }, 9));
    const size = cpu.pngBufferSize(w, h);
    try std.testing.expect(size > 64 << 20);
    try std.testing.expectEqual(size + 1, referenceLimit(w, h));
}

test "--width sizes references and rejects oversized frames before output" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    try run(io, gpa, tmp.dir, .{ .profile = 12, .width = 600, .capture = "w600.png" });
    try run(io, gpa, tmp.dir, .{ .profile = 12, .width = 600, .expect = "w600.png", .output = "same" });
    // The unmodified preset is 397 wide, so the 600 dp capture cannot match it.
    try std.testing.expectError(error.InvalidReference, run(io, gpa, tmp.dir, .{ .profile = 12, .expect = "w600.png", .output = "preset" }));
    try expectMissing(tmp.dir, "preset");
    // Profile 0 renders at scale 3, so 3000 dp would exceed the framebuffer limit.
    try std.testing.expectError(error.InvalidViewport, run(io, gpa, tmp.dir, .{ .profile = 0, .width = 3000, .output = "huge" }));
    try expectMissing(tmp.dir, "huge");
    // Insets stay with the preset: landscape keeps 59 dp on each side.
    try std.testing.expectError(error.InvalidInsets, run(io, gpa, tmp.dir, .{ .profile = 3, .width = 100, .output = "inset" }));
    try expectMissing(tmp.dir, "inset");
}

fn expectMissing(dir: std.Io.Dir, path: []const u8) !void {
    try std.testing.expectError(error.FileNotFound, dir.access(std.testing.io, path, .{}));
}

test "a missing reference fails before any output is written" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.FileNotFound, run(io, gpa, tmp.dir, .{ .profile = 12, .capture = "fresh.png", .expect = "fresh.png" }));
    try expectMissing(tmp.dir, "fresh.png");
    try std.testing.expectError(error.FileNotFound, run(io, gpa, tmp.dir, .{ .profile = 12, .output = "new", .expect = "new/screen-12.png" }));
    try expectMissing(tmp.dir, "new");
    // An existing reference is never overwritten by a capture of itself.
    try run(io, gpa, tmp.dir, .{ .profile = 12, .capture = "ref.png" });
    const before = try tmp.dir.readFileAlloc(io, "ref.png", gpa, .unlimited);
    defer gpa.free(before);
    try std.testing.expectError(error.PathAlreadyExists, run(io, gpa, tmp.dir, .{ .profile = 12, .output = "out", .capture = "ref.png", .expect = "ref.png" }));
    try expectMissing(tmp.dir, "out");
    const after = try tmp.dir.readFileAlloc(io, "ref.png", gpa, .unlimited);
    defer gpa.free(after);
    try std.testing.expectEqualSlices(u8, before, after);
}

test "a separate capture cannot occupy a report artifact" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "out", "out/diff-12.png", "out/./screen-12.png", "./out/expected-12.png", "out/report.json" }) |path| {
        try std.testing.expectError(error.PathAlreadyExists, run(io, gpa, tmp.dir, .{ .profile = 12, .output = "out", .capture = path }));
        try expectMissing(tmp.dir, "out");
    }
    // A matching basename in another directory is a distinct destination.
    try run(io, gpa, tmp.dir, .{ .profile = 12, .output = "out", .capture = "diff-12.png" });
    try tmp.dir.access(io, "diff-12.png", .{});
    try tmp.dir.access(io, "out/report.json", .{});
    try expectMissing(tmp.dir, "out/diff-12.png");
}

test "capture failure preserves the error and leaves a valid empty report" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.FileNotFound, run(io, gpa, tmp.dir, .{
        .profile = 12,
        .output = "out",
        .capture = "absent/capture.png",
    }));
    const json = try tmp.dir.readFileAlloc(io, "out/report.json", gpa, .unlimited);
    defer gpa.free(json);
    const parsed = try std.json.parseFromSlice([]const Screen, gpa, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(0, parsed.value.len);
}

test "a mismatch report names the files it wrote" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    try run(io, gpa, tmp.dir, .{ .profile = 12, .capture = "ref.png" });
    // Re-encode the capture with one changed pixel.
    const png = try tmp.dir.readFileAlloc(io, "ref.png", gpa, .unlimited);
    defer gpa.free(png);
    const pixels = try reference.read(gpa, png, 397, 320);
    defer gpa.free(pixels);
    pixels[0] ^= 0xff;
    const fb = cpu.Framebuffer.init(397, 320, pixels);
    const out = try gpa.alloc(u8, cpu.pngBufferSize(397, 320));
    defer gpa.free(out);
    try tmp.dir.writeFile(io, .{ .sub_path = "changed.png", .data = try cpu.encodePng(&fb, out) });
    try std.testing.expectError(error.PathAlreadyExists, run(io, gpa, tmp.dir, .{ .profile = 12, .output = "o", .capture = "o/diff-12.png", .expect = "changed.png" }));
    try expectMissing(tmp.dir, "o");
    try std.testing.expectError(error.VisualRegression, run(io, gpa, tmp.dir, .{ .profile = 12, .output = "o", .capture = "copy.png", .expect = "changed.png" }));
    try tmp.dir.access(io, "copy.png", .{});
    const json = try tmp.dir.readFileAlloc(io, "o/report.json", gpa, .unlimited);
    defer gpa.free(json);
    const Entry = struct { png: ?[]const u8, expected_png: ?[]const u8, diff_png: ?[]const u8, image: []const u8, changed_pixels: usize };
    const parsed = try std.json.parseFromSlice([]const Entry, gpa, json, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqual(1, parsed.value.len);
    const entry = parsed.value[0];
    try std.testing.expectEqualStrings("mismatch", entry.image);
    try std.testing.expectEqual(1, entry.changed_pixels);
    try std.testing.expectEqualStrings("screen-12.png", entry.png.?);
    try std.testing.expectEqualStrings("expected-12.png", entry.expected_png.?);
    try std.testing.expectEqualStrings("diff-12.png", entry.diff_png.?);
    const o = try tmp.dir.openDir(io, "o", .{});
    defer o.close(io);
    for ([_][]const u8{ entry.png.?, entry.expected_png.?, entry.diff_png.? }) |name| try o.access(io, name, .{});
}

test {
    _ = reference;
}
