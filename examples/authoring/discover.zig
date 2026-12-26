//! Offline capability search. Each example is a complete Zig test.
const std = @import("std");

const Capability = struct {
    id: []const u8,
    summary: []const u8,
    source: []const u8,
    guide: []const u8,
    example: []const u8,

    fn matches(self: *const Capability, query: []const u8) bool {
        var words = std.mem.tokenizeAny(u8, query, &std.ascii.whitespace ++ "-_./");
        if (words.peek() == null) return false;
        while (words.next()) |word| {
            for ([_][]const u8{ self.id, self.summary, self.source, self.guide, self.example }) |field| {
                if (std.ascii.findIgnoreCase(field, word) != null) break;
            } else return false;
        }
        return true;
    }
};

const catalog = [_]Capability{
    .{
        .id = "authoring",
        .summary = "Pin an event poster and check C3 layout across keyboard and display profiles",
        .source = "examples/authoring/event.zig",
        .guide = "Save in examples/authoring/discover/. Use sheet to compare families, pin to generate Zig, diagnose and replay for failed geometry, layers for the weather parity check.",
        .example = @embedFile("discover/poster.zig"),
    },
    .{
        .id = "blueprints",
        .summary = "Copy widgets, icons, buttons, toggles, tabs, inputs, sliders, dropdowns and overlays",
        .source = "blueprints/INDEX.md",
        .guide = "Copy files from blueprints/ into your app. The widgets live outside the burin module. " ++
            "Copy icons_studio.zig (emitIcon) alongside buttons_and_pills.zig (autoPill, autoButton, statefulButtonContract), " ++
            "toggles.zig (checkbox, toggleSwitch, radioGroup), dropdown.zig (dropdown listbox) or feedback.zig (progressBar, statusBadge, alertBanner). " ++
            "Other files include slider.zig (slider), tabs.zig (tabBar), text_input.zig (textInput) and overlays.zig (scrollBar, tooltip, modalDialog). " ++
            "Use burin.contracts for behavior and focus. Run zig build test-blueprints to check the original widgets.",
        .example = @embedFile("discover/blueprints.zig"),
    },
    .{
        .id = "action_surface",
        .summary = "Publish accessible buttons and route focus with ActionSurface",
        .source = "src/a11y.zig",
        .guide = "Use stable nonzero action IDs, descriptive labels for screen readers and the same logical rectangles used for drawing. " ++
            "Keyboard, pointer and accessibility invocations share an ActionInbox. Call popValidated against the current surface before handling each event.",
        .example = @embedFile("discover/action_surface.zig"),
    },
    .{
        .id = "grid",
        .summary = "Mix fixed and fractional tracks in a GridSolver layout",
        .source = "src/grid.zig",
        .guide = "Define rows and columns before placing cells. Keep each span within the tracks. " ++
            "Pass origin, size, padding, column gap and row gap to solve. Read [x, y, width, height] by ID.",
        .example = @embedFile("discover/grid.zig"),
    },
    .{
        .id = "theme",
        .summary = "Customize dark, light and parchment themes with ThemeTokens",
        .source = "src/theme.zig",
        .guide = "Use preset for shared design tokens. withAccent and withSurface return copies. " ++
            "Pass a pointer to the customized tokens to DrawBuilder.init. rgba8 takes a packed 0xRRGGBBAA color.",
        .example = @embedFile("discover/theme.zig"),
    },
    .{
        .id = "ui_verifier",
        .summary = "Check WCAG contrast, clipping, text overlap and density",
        .source = "src/ui_verifier.zig",
        .guide = "Pass the actual viewport and background to verifyInstancesWithPolicy. Require visible glyphs and cursor regions to catch blank frames. " ++
            "Use report.diagnosticSlice() for bounds, measured values and colliding instance indices.",
        .example = @embedFile("discover/ui_verifier.zig"),
    },
    .{
        .id = "motion",
        .summary = "Verify spring animation for jumps, oscillation and settling",
        .source = "src/ui_verifier.zig",
        .guide = "Return a MotionFrame backed by scene storage on each renderFrame call. Track a stable node ID for position and a scalar for reversals. " ++
            "SpringTrack.step takes nanoseconds. Use report.captureFrames to select frames for diagnosis. " ++
            "Use verifyNodeMotion to check every node of a recorded sequence for pops, jumps, snaps, jiggle and cut fades.",
        .example = @embedFile("discover/motion.zig"),
    },
    .{
        .id = "cpu",
        .summary = "Render a headless RGBA framebuffer with the CPU rasterizer and encode PNG",
        .source = "src/cpu_raster.zig",
        .guide = "Reserve four bytes per pixel. For text, pass the same GlyphAtlas used by DrawBuilder to rasterizeWithAtlas. " ++
            "Provide a second pixel buffer for backdrop blur. Framebuffer.hash64 compares rendered output.",
        .example = @embedFile("discover/cpu.zig"),
    },
    .{
        .id = "svg",
        .summary = "Export a vector SVG document from draw instances",
        .source = "src/svg_export.zig",
        .guide = "Write to a std.Io.Writer with positive dimensions. writeSvg supports bundled printable ASCII outlines for tagged glyphs. " ++
            "Use writeSvgWithAtlas with the original GlyphAtlas for atlas coverage.",
        .example = @embedFile("discover/svg.zig"),
    },
    .{
        .id = "etch",
        .summary = "Create window surfaces and replay Etch compositor commands",
        .source = "src/etch.zig",
        .guide = "Initialize EtchCompositor in place outside the stack. Finalize each protocol command before dispatch. " ++
            "seekToCommand replays a history prefix and returns its semantic state hash. See examples/etch_compositor_demo.zig for embedded surfaces.",
        .example = @embedFile("discover/etch.zig"),
    },
    .{
        .id = "draw",
        .summary = "Draw cards, text and buttons with DrawBuilder and hit-test IDs",
        .source = "src/kit.zig",
        .guide = "Reset the GlyphAtlas before first use. Reuse it across frames to cache font glyphs. " ++
            "Initialize a builder over caller-owned Instance storage for each frame. Use ui.slice() for rendering and pointer picking.",
        .example = @embedFile("discover/draw.zig"),
    },
    .{
        .id = "timeline",
        .summary = "Sample keyframe animation with easing and a fixed playback step",
        .source = "src/anim_timeline.zig",
        .guide = "Add keyframes in chronological order. The ending keyframe sets the easing for each interval. " ++
            "Advance motion in seconds and sample by track ID.",
        .example = @embedFile("discover/timeline.zig"),
    },
    .{
        .id = "mobile",
        .summary = "Check mobile safe areas and keyboard occlusion for focused inputs",
        .source = "src/mobile.zig",
        .guide = "Set the viewport and insets in logical units. Publish the focused input with DEFAULT_UI_INPUT_CAPS on an ActionSurface. " ++
            "Pass the inbox drop count to verifyActionSurfaceFrame along with the current draw list and MobileState.",
        .example = @embedFile("discover/mobile.zig"),
    },
    .{
        .id = "virtual_list",
        .summary = "Scroll large lists and draw only the visible rows plus overscan",
        .source = "src/virtual_list.zig",
        .guide = "Use UniformVirtualViewport for equal row heights. Iterate first_index..last_index with an exclusive end. " ++
            "For variable heights use VirtualHeightIndexType with a fixed item capacity.",
        .example = @embedFile("discover/virtual_list.zig"),
    },
};

const names = blk: {
    var result: [catalog.len][]const u8 = undefined;
    for (catalog, 0..) |entry, i| result[i] = entry.id;
    break :blk result;
};

pub fn ids() []const []const u8 {
    return &names;
}

const Match = struct { id: []const u8, summary: []const u8 };

/// Match all terms, ignoring ASCII case. Show the exact ID first, then catalog order.
/// A single * lists the full catalog.
pub fn find(w: *std.Io.Writer, query: []const u8) !void {
    const q = std.mem.trim(u8, query, &std.ascii.whitespace);
    if (q.len == 0) return error.EmptyQuery;

    var matches: [catalog.len]Match = undefined;
    var count: usize = 0;
    for (&catalog) |entry| {
        if (std.mem.eql(u8, q, "*") or entry.matches(q)) {
            matches[count] = .{ .id = entry.id, .summary = entry.summary };
            if (std.ascii.eqlIgnoreCase(q, entry.id)) std.mem.rotate(Match, matches[0 .. count + 1], count);
            count += 1;
        }
    }
    try std.json.Stringify.value(.{ .matches = matches[0..count] }, .{}, w);
    try w.writeByte('\n');
}

pub fn inspect(w: *std.Io.Writer, id: []const u8) !void {
    for (&catalog) |entry| {
        if (std.mem.eql(u8, id, entry.id)) {
            try std.json.Stringify.value(entry, .{}, w);
            return w.writeByte('\n');
        }
    }
    return error.UnknownCapability;
}

fn expectLine(json: []const u8) !void {
    try std.testing.expect(std.mem.endsWith(u8, json, "\n"));
    try std.testing.expectEqual(1, std.mem.countScalar(u8, json, '\n'));
}

test "the whole catalog fits one line and every unique ID yields its exact example" {
    var list: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&list);
    try find(&w, "*");
    try expectLine(w.buffered());
    const parsed = try std.json.parseFromSlice(struct { matches: []const Match }, std.testing.allocator, w.buffered(), .{});
    defer parsed.deinit();
    try std.testing.expectEqual(ids().len, parsed.value.matches.len);

    for (ids(), parsed.value.matches, catalog, 0..) |id, match, entry, i| {
        for (ids()[0..i]) |previous| try std.testing.expect(!std.mem.eql(u8, id, previous));
        try std.testing.expectEqualStrings(id, match.id);
        try std.testing.expectEqualStrings(entry.summary, match.summary);
        var detail: [2400]u8 = undefined;
        var out = std.Io.Writer.fixed(&detail);
        try inspect(&out, id);
        try expectLine(out.buffered());
        const result = try std.json.parseFromSlice(Capability, std.testing.allocator, out.buffered(), .{});
        defer result.deinit();
        try std.testing.expectEqualDeep(entry, result.value);
    }
}

test "search combines terms case insensitively in stable order" {
    var a: [2048]u8 = undefined;
    var b: [2048]u8 = undefined;
    var first = std.Io.Writer.fixed(&a);
    var second = std.Io.Writer.fixed(&b);
    try find(&first, "  Accessible\tBUTTON ");
    try find(&second, "button accessible");
    try std.testing.expectEqualStrings(first.buffered(), second.buffered());
    try std.testing.expect(std.mem.find(u8, first.buffered(), "\"action_surface\"") != null);
    try std.testing.expect(std.mem.find(u8, first.buffered(), "\"blueprints\"") == null);
}

test "exact IDs come first and natural terms reach the corresponding APIs" {
    for ([_][2][]const u8{
        .{ "UI_VERIFIER", "ui_verifier" },
        .{ "theme", "theme" },
        .{ "grid layout", "grid" },
        .{ "screen reader", "action_surface" },
        .{ "blueprint slider", "blueprints" },
        .{ "cpu rasterizer", "cpu" },
        .{ "safe-area keyboard", "mobile" },
    }) |case| {
        var buf: [2048]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        try find(&w, case[0]);
        const result = try std.json.parseFromSlice(struct { matches: []const Match }, std.testing.allocator, w.buffered(), .{});
        defer result.deinit();
        try std.testing.expect(result.value.matches.len > 0);
        try std.testing.expectEqualStrings(case[1], result.value.matches[0].id);
    }
}

test "bad arguments write nothing and unmatched bytes never enter JSON" {
    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try std.testing.expectError(error.EmptyQuery, find(&w, ""));
    try std.testing.expectError(error.EmptyQuery, find(&w, " \t\r\n"));
    try std.testing.expectError(error.UnknownCapability, inspect(&w, ""));
    try std.testing.expectError(error.UnknownCapability, inspect(&w, "grid\x00"));
    try std.testing.expectEqual(0, w.buffered().len);
    const long: [4096]u8 = @splat('x');
    for ([_][]const u8{ "xyzzy", "-_./", "\"\n\xff", &long }) |q| {
        w = .fixed(&buf);
        try find(&w, q);
        try std.testing.expectEqualStrings("{\"matches\":[]}\n", w.buffered());
    }
}

test "writer errors propagate" {
    var w = std.Io.Writer.fixed(&.{});
    try std.testing.expectError(error.WriteFailed, find(&w, "*"));
    try std.testing.expectError(error.WriteFailed, inspect(&w, "grid"));
}

test "catalog snippets compile with the current Burin API" {
    _ = @import("discover/action_surface.zig");
    _ = @import("discover/cpu.zig");
    _ = @import("discover/draw.zig");
    _ = @import("discover/etch.zig");
    _ = @import("discover/grid.zig");
    _ = @import("discover/mobile.zig");
    _ = @import("discover/motion.zig");
    _ = @import("discover/poster.zig");
    _ = @import("discover/svg.zig");
    _ = @import("discover/theme.zig");
    _ = @import("discover/timeline.zig");
    _ = @import("discover/ui_verifier.zig");
    _ = @import("discover/virtual_list.zig");
}
