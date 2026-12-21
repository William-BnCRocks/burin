const std = @import("std");
const burin = @import("burin");
const composer = @import("responsive_composer.zig");
const sweep = @import("screen_sweep.zig");
const cases = @import("screen_cases.zig");
const fixed = @import("fixed_toolbar.zig");
const Gallery = @import("screen_gallery.zig");

const Surface = burin.a11y.ActionSurface;

const Profile = struct {
    name: []const u8,
    input: composer.Inputs,
    reference: ?[]const u8 = null,
    focus_send: bool = false,
    toolbar: bool = false,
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
pub const profiles = blk: {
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
        .{ .name = "Short phone", .input = .{ .long_label = true, .viewport = shortPhone(1) } },
        .{ .name = "Short phone at 2x", .reference = @embedFile("screens/compact.png"), .input = .{ .long_label = true, .viewport = shortPhone(2) } },
        .{ .name = "Pinned stack", .reference = @embedFile("screens/stacked.png"), .input = .{ .policy = .stacked_only, .viewport = .{ .width_dp = 397, .height_dp = 320 } } },
        .{ .name = "Pinned row", .reference = @embedFile("screens/inline.png"), .input = .{ .policy = .inline_only, .viewport = .{ .width_dp = 398, .height_dp = 320 } } },
        .{ .name = "Focus on Send", .reference = @embedFile("screens/focus.png"), .focus_send = true, .input = .{ .checked = false, .message = "Hello", .viewport = .{ .width_dp = 460, .height_dp = 224 } } },
        .{ .name = "Fixed toolbar", .reference = @embedFile("screens/toolbar.png"), .toolbar = true, .input = .{ .viewport = .{ .width_dp = 320, .height_dp = 136 } } },
        .{ .name = "German label", .input = .{ .send_label = "Nachricht senden", .viewport = .{ .width_dp = 375, .height_dp = 667, .scale_factor = 2 } } },
        .{ .name = "Tabletop fold", .input = .{ .viewport = .{ .width_dp = 820, .height_dp = 900, .fold_posture = .tabletop, .hinge_rect = .{ 0, 438, 820, 24 } } } },
    };
};

fn shortPhone(font: f32) burin.ViewportMetrics {
    return .{ .width_dp = 320, .height_dp = 568, .safe_area = .{ .top = 24, .bottom = 16 }, .keyboard_inset = 300, .font_scale = font };
}

const Options = struct {
    output: ?[]const u8 = null,
    custom: ?Profile = null,
    profile: ?usize = null,
    index: ?usize = null,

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
            } else if (std.mem.eql(u8, arg, "--case") and opt.index == null) {
                opt.index = try std.fmt.parseInt(usize, value, 10);
            } else if (std.mem.eql(u8, arg, "--profile") and opt.profile == null) {
                opt.profile = try std.fmt.parseInt(usize, value, 10);
                if (opt.profile.? >= profiles.len) return error.InvalidProfile;
            } else if (std.mem.eql(u8, arg, "--layout") and requested == null) {
                requested = std.meta.stringToEnum(composer.Policy, value) orelse return error.InvalidLayout;
            } else return error.InvalidArgument;
        }
        if ((opt.custom != null and (opt.index != null or opt.profile != null)) or
            (opt.index != null and opt.profile != null)) return error.ConflictingSelection;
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
        std.debug.print("usage: zig build test-screens -- [--profile N | --case N | --size WIDTHxHEIGHT [--layout inline_only|stacked_only|compact_only|prefer_inline]] [--out NEW_DIRECTORY]\n", .{});
        return err;
    };
    const started = std.Io.Timestamp.now(io, .awake);
    var page: [32768]u8 = undefined;
    var gallery = Gallery{ .io = io, .alloc = alloc, .path = options.output, .html = std.Io.Writer.fixed(&page) };
    defer gallery.close();
    // Preserve any report and completed images even if a later draw fails.
    // A failed finish (including VisualRegression) must not write twice.
    var finishing = false;
    errdefer if (!finishing) gallery.finish() catch |err| {
        std.debug.print("could not finalize gallery: {s}\n", .{@errorName(err)});
    };
    const studio = try alloc.create(Studio);
    defer alloc.destroy(studio);
    studio.gallery = &gallery;
    var failed: ?usize = null;

    if (options.custom) |custom| {
        var buf: [80]u8 = undefined;
        const vp = custom.input.viewport;
        const command = try std.fmt.bufPrint(&buf, "--size {d}x{d} --layout {s}", .{ vp.width_dp, vp.height_dp, @tagName(custom.input.policy) });
        try studio.inspect(custom, command, false);
    } else if (options.index) |i| {
        const input = try cases.inputFor(i);
        const check = if (i < cases.width_cases) sweep.checkOne(input, alloc) else cases.checkExtra(alloc, i, &failed);
        check catch |err| {
            studio.reportCase(i, err, false);
            return err;
        };
        try studio.inspectCase(input, i);
    } else if (options.profile) |i| {
        try studio.inspectProfile(i);
    } else {
        const boundaries = cases.run(alloc, &failed) catch |err| {
            studio.reportCase(failed, err, true);
            return err;
        };
        std.debug.print("[screens] checks and replay {d} ms\n", .{elapsed(started, io)});
        for (0..profiles.len) |i| try studio.inspectProfile(i);
        for (boundaries, 0..) |pair, i| {
            for ([_]composer.Inputs{ pair.last_stacked, pair.first_inline }) |input| {
                try studio.inspectCase(input, try sweep.indexFor(i, input));
            }
        }
    }
    std.debug.print("[screens] {d} profiles, {d} references, {d} differences, {d} ms total\n", .{
        gallery.count, gallery.references, gallery.failures, elapsed(started, io),
    });
    finishing = true;
    try gallery.finish();
}

fn elapsed(start: std.Io.Timestamp, io: std.Io) i96 {
    return @divTrunc(start.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds, std.time.ns_per_ms);
}

const Studio = struct {
    gallery: *Gallery,
    atlas: burin.atlas.GlyphAtlas,
    scratch: composer.Scratch,
    surface: Surface,

    fn reportCase(self: *Studio, index: ?usize, cause: anyerror, full_sweep: bool) void {
        self.gallery.report(index, cause, full_sweep) catch |err| {
            std.debug.print("could not write case report: {s}\n", .{@errorName(err)});
            return;
        };
        if (self.gallery.path == null) return;
        const i = index orelse return;
        const input = cases.inputFor(i) catch return;
        // Some invalid layouts cannot paint. Preserve the original error and replay command.
        self.inspectCase(input, i) catch return;
    }

    fn inspectProfile(self: *Studio, i: usize) !void {
        var buf: [32]u8 = undefined;
        try self.inspect(profiles[i], try std.fmt.bufPrint(&buf, "--profile {d}", .{i}), false);
    }

    fn inspectCase(self: *Studio, input: composer.Inputs, index: usize) !void {
        var buf: [32]u8 = undefined;
        const name = input.send_label orelse if (input.long_label) "Send now" else "Send";
        try self.inspect(.{ .name = name, .input = input }, try std.fmt.bufPrint(&buf, "--case {d}", .{index}), index < cases.width_cases);
    }

    fn inspect(self: *Studio, profile: Profile, replay: []const u8, boundary: bool) !void {
        errdefer std.debug.print("[screens] failed {s}, replay {s}\n", .{ profile.name, replay });
        const vp = profile.input.viewport;
        const live = &self.surface;
        live.initInPlace(1);
        self.atlas.reset();
        try self.atlas.setScaleFactor(vp.scale_factor);
        var view = Gallery.View{
            .name = profile.name,
            .replay = replay,
            .layout = "Fixed",
            .viewport = vp,
            .baseline = profile.reference,
            .boundary = boundary,
        };
        if (profile.toolbar) {
            var ui = burin.kit.DrawBuilder.init(&self.scratch.instances, &burin.theme.DARK, &self.atlas);
            try fixed.draw(&ui, live);
            return self.gallery.inspect(view, ui.slice(), fixed.background, live, &self.atlas);
        }
        if (profile.focus_send) {
            _ = try cases.render(profile.input, &self.scratch, live, null);
            try live.focusById(203);
        }
        const planned = try cases.render(profile.input, &self.scratch, live, null);
        if (live.count != 3) return error.MissingAction;
        var expected: [3]burin.a11y.ActionItem = undefined;
        @memcpy(&expected, live.slice());
        const drawn = try cases.render(profile.input, &self.scratch, live, &self.atlas);
        if (drawn.variant != planned.variant or live.count != 3) return error.LayoutMismatch;
        for (live.slice(), expected, self.scratch.actions.slice(), 0..) |action, prior, staged, n| {
            if (action.action_id != 201 + n or !std.meta.eql(action, prior) or action.focused != staged.focused or
                action.checked != staged.checked) return error.ActionMismatch;
        }
        view.layout = switch (drawn.variant) {
            .inline_row => "Inline",
            .stacked => "Stacked",
            .compact => "Compact",
        };
        try self.gallery.inspect(view, drawn.instances, drawn.clear_color, live, &self.atlas);
    }
};

test {
    _ = composer;
    _ = sweep;
    _ = cases;
    _ = fixed;
    _ = Gallery;
}
