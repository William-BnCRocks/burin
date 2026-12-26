//! Checks every node of a recorded frame sequence for visual motion defects, keyed by stable `node_id`.
//! Pure Zig on caller-owned slices: no allocation, no rendering and no clock.

const std = @import("std");

/// One node as drawn on one frame. Coordinates are logical pixels.
pub const MotionNode = struct {
    /// Stable across frames, unique within a frame and never 0, which marks an untracked instance.
    node_id: u32,
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    /// Values outside `[0.0, 1.0]` are clamped, so an overshooting spring is fine.
    opacity: f32 = 1.0,
    visible: bool = true,
};

pub const NodeMotionSeverity = enum(u8) { minor, major };

pub const NodeMotionRule = enum(u8) {
    /// Appears at high opacity without a fade or scale ramp.
    pop_in,
    /// Disappears from high opacity without a fade or scale ramp.
    pop_out,
    /// Teleports or resizes too far in one frame.
    jump,
    /// Reverses at speed, or stalls for a frame and resumes at speed.
    snap,
    /// Changes direction on every step of the four-frame window.
    jiggle,
    /// Opacity leaps instead of completing its fade.
    fade_cut,

    pub fn severity(self: NodeMotionRule) NodeMotionSeverity {
        return switch (self) {
            .pop_in, .pop_out, .jump => .major,
            .snap, .jiggle, .fade_cut => .minor,
        };
    }
};

pub const NodeMotionFinding = struct {
    /// First frame that shows the defect: the later frame of the offending pair.
    frame: u32,
    node_id: u32,
    rule: NodeMotionRule,
    severity: NodeMotionSeverity,
    /// `[x, y, width, height]` on `frame`, or the last visible box when the node is gone.
    box: [4]f32,
    /// Opacity, opacity step, or pixels per frame, depending on `rule`.
    measured: f32,
    /// The limit that `measured` broke.
    limit: f32,
};

/// Per-frame limits. The defaults suit 60 Hz UI motion; raise the pixel steps for fast full-screen slides.
pub const NodeMotionPolicy = struct {
    /// Farthest a node's top-left corner may move in one frame.
    max_position_step_px: f32 = 64.0,
    /// Most a node's width or height may change in one frame.
    max_size_step_px: f32 = 64.0,
    /// Highest opacity at which a node may appear or disappear without a ramp.
    max_pop_opacity: f32 = 0.5,
    /// Largest opacity change allowed in one frame while a node stays visible.
    max_opacity_step: f32 = 0.5,
    /// Once a fade is under way, a step above this that is also over three times the previous one is a cut.
    max_mid_fade_step: f32 = 0.25,
    /// Slowest speed, in pixels per frame, on both sides of a kink that counts as a snap.
    min_snap_speed_px: f32 = 4.0,
    /// Smallest back-and-forth step that counts as jiggle.
    min_jiggle_px: f32 = 0.5,

    fn valid(self: NodeMotionPolicy) bool {
        inline for (@typeInfo(NodeMotionPolicy).@"struct".field_names) |name| {
            const limit = @field(self, name);
            if (!std.math.isFinite(limit) or limit < 0.0) return false;
        }
        return self.min_snap_speed_px > 0.0 and self.min_jiggle_px > 0.0;
    }
};

pub const NodeMotionReport = struct {
    frames_checked: u32,
    /// Node snapshots read across all frames.
    nodes_checked: u64 = 0,
    /// Every defect found, including any that did not fit in the caller's buffer.
    total_findings: u64 = 0,
    counts: std.EnumArray(NodeMotionRule, u64) = .initFill(0),
    buffer: []NodeMotionFinding,

    /// False when a defect was found or when the sequence contained no nodes to check.
    pub fn ok(self: *const NodeMotionReport) bool {
        return self.nodes_checked > 0 and self.total_findings == 0;
    }

    /// Stored findings, ordered by frame.
    pub fn findingSlice(self: *const NodeMotionReport) []const NodeMotionFinding {
        return self.buffer[0..@intCast(@min(self.total_findings, self.buffer.len))];
    }

    pub fn writeSummaryText(self: *const NodeMotionReport, writer: anytype) !void {
        try writer.print("NodeMotionReport(ok={}, frames={d}, nodes={d}, findings={d}, stored={d})", .{
            self.ok(), self.frames_checked, self.nodes_checked, self.total_findings, self.findingSlice().len,
        });
        for (self.findingSlice()) |f| {
            try writer.print("\n  frame={d} node={d} {s} {s} box=[{d:.1},{d:.1},{d:.1},{d:.1}] measured={d:.2} limit={d:.2}", .{
                f.frame,    f.node_id, @tagName(f.rule), @tagName(f.severity), f.box[0], f.box[1], f.box[2], f.box[3],
                f.measured, f.limit,
            });
        }
    }

    fn record(self: *NodeMotionReport, frame: u32, node: MotionNode, defect: Defect) void {
        if (self.total_findings < self.buffer.len) self.buffer[@intCast(self.total_findings)] = .{
            .frame = frame,
            .node_id = node.node_id,
            .rule = defect.rule,
            .severity = defect.rule.severity(),
            .box = .{ node.x, node.y, node.width, node.height },
            .measured = defect.measured,
            .limit = defect.limit,
        };
        self.total_findings += 1;
        self.counts.getPtr(defect.rule).* += 1;
    }
};

pub const NodeMotionError = error{
    EmptyMotionSequence,
    InvalidMotionPolicy,
    InvalidMotionCut,
    InvalidMotionNode,
    DuplicateMotionNode,
};

/// Opacity at or below this draws nothing a viewer would notice.
const hidden_opacity: f32 = 0.02;
/// Opacity change per frame above which a fade counts as under way.
const min_fade_pace: f32 = 0.01;
/// A scale ramp starts or ends at or below this fraction of its size elsewhere in the window...
const ramp_scale: f32 = 0.6;
/// ...or, for the slow tail of a spring, at a few pixels while still visibly changing size.
const ramp_tail_scale: f32 = 0.9;
const ramp_tail_px: f32 = 8.0;

const Defect = struct { rule: NodeMotionRule, measured: f32, limit: f32 };

/// Follows every `node_id` through `frames`, four frames at a time, and writes defects to `findings`.
///
/// A cut at `k` declares that frame `k` starts a new scene. It excuses the change from `k - 1` to `k`,
/// and no speed or fade is carried across it. Every other pair is still checked. Cuts may be in any order.
///
/// A node missing from a frame counts as hidden, so keep offscreen nodes in the frames while they slide in.
/// Nothing precedes frame 0, so its nodes are not pop-ins. `snap` and `jiggle` need four visible frames.
pub fn verifyNodeMotion(
    frames: []const []const MotionNode,
    cuts: []const u32,
    policy: NodeMotionPolicy,
    findings: []NodeMotionFinding,
) NodeMotionError!NodeMotionReport {
    if (frames.len == 0) return error.EmptyMotionSequence;
    if (!policy.valid()) return error.InvalidMotionPolicy;
    for (cuts) |cut| {
        if (cut == 0 or cut >= frames.len) return error.InvalidMotionCut;
    }
    for (frames) |nodes| try validateNodes(nodes);

    var report: NodeMotionReport = .{ .frames_checked = @intCast(frames.len), .buffer = findings };
    for (frames, 0..) |nodes, index| {
        report.nodes_checked += nodes.len;
        if (index == 0) continue;
        const frame: u32 = @intCast(index);
        const clip: Clip = .{ .frames = frames, .cuts = cuts, .frame = frame };

        for (nodes, 0..) |raw, position| {
            const node = shown(raw) orelse continue;
            const track: Track = .init(clip, node.node_id, position);
            if (track.opacityDefect(clip, position, policy)) |defect| report.record(frame, node, defect);
            for (track.motionDefects(policy)) |found| {
                if (found) |defect| report.record(frame, node, defect);
            }
        }
        for (frames[index - 1], 0..) |raw, position| {
            const last = shown(raw) orelse continue;
            if (clip.find(frame, last.node_id, position) != null) continue;
            const track: Track = .init(clip, last.node_id, position);
            if (track.opacityDefect(clip, position, policy)) |defect| report.record(frame, last, defect);
        }
    }
    return report;
}

fn validateNodes(nodes: []const MotionNode) NodeMotionError!void {
    var ascending = true;
    for (nodes, 0..) |node, i| {
        if (node.node_id == 0) return error.InvalidMotionNode;
        for ([_]f32{ node.x, node.y, node.width, node.height, node.opacity }) |value| {
            if (!std.math.isFinite(value)) return error.InvalidMotionNode;
        }
        if (i > 0 and nodes[i - 1].node_id >= node.node_id) ascending = false;
    }
    if (ascending) return;
    for (nodes, 0..) |node, i| {
        for (nodes[0..i]) |earlier| {
            if (earlier.node_id == node.node_id) return error.DuplicateMotionNode;
        }
    }
}

/// The node with its opacity clamped, or null when it draws nothing.
fn shown(raw: MotionNode) ?MotionNode {
    var node = raw;
    node.opacity = @min(node.opacity, 1.0);
    if (!node.visible or node.width <= 0.0 or node.height <= 0.0 or node.opacity <= hidden_opacity) return null;
    return node;
}

fn opacityOf(node: ?MotionNode) f32 {
    return if (node) |n| n.opacity else 0.0;
}

const Clip = struct {
    frames: []const []const MotionNode,
    cuts: []const u32,
    frame: u32,

    /// Visible node `id` on `frame`. Starts at `hint` because nodes mostly keep their place between frames.
    fn find(self: Clip, frame: usize, id: u32, hint: usize) ?MotionNode {
        const nodes = self.frames[frame];
        for (0..nodes.len) |offset| {
            const node = nodes[(hint + offset) % nodes.len];
            if (node.node_id == id) return shown(node);
        }
        return null;
    }

    /// Whether `frame` exists and continues the frame before it.
    fn continues(self: Clip, frame: usize) bool {
        if (frame == 0 or frame >= self.frames.len) return false;
        for (self.cuts) |cut| {
            if (cut == frame) return false;
        }
        return true;
    }
};

/// One node across the four frames that end at the current one, which is `seen[3]`.
const Track = struct {
    seen: [4]?MotionNode = @splat(null),
    /// `joined[i]` holds when `seen[i]` and `seen[i + 1]` belong to the same scene.
    joined: [3]bool = @splat(false),

    fn init(clip: Clip, id: u32, hint: usize) Track {
        var track: Track = .{};
        track.seen[3] = clip.find(clip.frame, id, hint);
        for (0..3) |back| {
            if (!clip.continues(clip.frame - back)) break;
            track.joined[2 - back] = true;
            track.seen[2 - back] = clip.find(clip.frame - back - 1, id, hint);
        }
        return track;
    }

    fn opacityDefect(self: *const Track, clip: Clip, hint: usize, policy: NodeMotionPolicy) ?Defect {
        if (!self.joined[2]) return null;
        const before = opacityOf(self.seen[2]);
        const after = opacityOf(self.seen[3]);
        const step = @abs(after - before);

        if (self.seen[2] == null) {
            if (after <= policy.max_pop_opacity or self.scalesIn(clip, hint)) return null;
            return .{ .rule = .pop_in, .measured = after, .limit = policy.max_pop_opacity };
        }
        const vanished = self.seen[3] == null;
        if (vanished and self.scalesOut()) return null;

        // Compared by size alone, so a pulse that turns around at an even pace is not a cut.
        const pace = if (self.joined[1]) @abs(before - opacityOf(self.seen[1])) else 0.0;
        const fading = pace > min_fade_pace and pace <= policy.max_opacity_step;
        if (fading and step > policy.max_mid_fade_step and step > 3.0 * pace) {
            return .{ .rule = .fade_cut, .measured = step, .limit = policy.max_mid_fade_step };
        }
        if (vanished) {
            if (before <= policy.max_pop_opacity) return null;
            return .{ .rule = .pop_out, .measured = before, .limit = policy.max_pop_opacity };
        }
        if (step <= policy.max_opacity_step) return null;
        return .{ .rule = .fade_cut, .measured = step, .limit = policy.max_opacity_step };
    }

    /// Whether the node that just appeared keeps growing from a small size.
    fn scalesIn(self: *const Track, clip: Clip, hint: usize) bool {
        const first = self.seen[3] orelse return false;
        for (clip.frame + 1..clip.frame + 3) |frame| {
            if (!clip.continues(frame)) return false;
            const later = clip.find(frame, first.node_id, hint) orelse return false;
            if (isRamp(first, later)) return true;
        }
        return false;
    }

    /// Whether the node that just disappeared had been shrinking to a small size.
    fn scalesOut(self: *const Track) bool {
        const last = self.seen[2] orelse return false;
        const middle = self.seen[1] orelse return false;
        if (isRamp(last, middle)) return true;
        return isRamp(last, self.seen[0] orelse return false);
    }

    fn isRamp(end: MotionNode, body: MotionNode) bool {
        return isRampAxis(end.width, body.width) or isRampAxis(end.height, body.height);
    }

    fn isRampAxis(end: f32, body: f32) bool {
        return end <= body * ramp_scale or (end <= ramp_tail_px and end <= body * ramp_tail_scale);
    }

    const Step = struct {
        /// Change per frame of x, y, width and height.
        delta: [4]f32,

        fn jump(self: Step, policy: NodeMotionPolicy) ?Defect {
            const distance = std.math.hypot(self.delta[0], self.delta[1]);
            if (distance > policy.max_position_step_px) {
                return .{ .rule = .jump, .measured = distance, .limit = policy.max_position_step_px };
            }
            const resize = @max(@abs(self.delta[2]), @abs(self.delta[3]));
            if (resize > policy.max_size_step_px) {
                return .{ .rule = .jump, .measured = resize, .limit = policy.max_size_step_px };
            }
            return null;
        }
    };

    fn stepAt(self: *const Track, i: usize) ?Step {
        if (!self.joined[i]) return null;
        const a = self.seen[i] orelse return null;
        const b = self.seen[i + 1] orelse return null;
        return .{ .delta = .{ b.x - a.x, b.y - a.y, b.width - a.width, b.height - a.height } };
    }

    /// A jump alone, or the worst jiggle and the worst snap. One axis never counts as both.
    fn motionDefects(self: *const Track, policy: NodeMotionPolicy) [2]?Defect {
        const none: [2]?Defect = @splat(null);
        const last = self.stepAt(2) orelse return none;
        if (last.jump(policy)) |defect| return .{ defect, null };
        const middle = self.stepAt(1) orelse return none;
        const first = self.stepAt(0) orelse return none;
        // A jump is already its own finding. Its speed says nothing about the motion around it.
        if (middle.jump(policy) != null or first.jump(policy) != null) return none;

        var jiggle: f32 = 0.0;
        var snap: f32 = 0.0;
        for (first.delta, middle.delta, last.delta) |a, b, c| {
            if (isJiggle(a, b, c, policy.min_jiggle_px)) {
                jiggle = @max(jiggle, @abs(c));
            } else if (isSnap(a, b, c, policy.min_snap_speed_px)) {
                snap = @max(snap, @abs(c));
            }
        }
        return .{
            if (jiggle > 0.0) .{ .rule = .jiggle, .measured = jiggle, .limit = policy.min_jiggle_px } else null,
            if (snap > 0.0) .{ .rule = .snap, .measured = snap, .limit = policy.min_snap_speed_px } else null,
        };
    }
};

fn opposed(a: f32, b: f32) bool {
    return (a < 0.0 and b > 0.0) or (a > 0.0 and b < 0.0);
}

fn isJiggle(a: f32, b: f32, c: f32, min_step: f32) bool {
    return opposed(a, b) and opposed(b, c) and @min(@abs(a), @abs(b), @abs(c)) >= min_step;
}

fn isSnap(a: f32, b: f32, c: f32, min_speed: f32) bool {
    if (@abs(c) < min_speed) return false;
    if (opposed(b, c)) {
        // A spring slows down before it turns and speeds up again afterwards. A snap skips one of the two.
        return @abs(b) >= min_speed and (@abs(b) >= 0.5 * @abs(a) or @abs(c) > @abs(a));
    }
    const stalled = @abs(b) <= 0.2 * @min(@abs(a), @abs(c));
    return stalled and @abs(a) >= min_speed and !opposed(a, c);
}

fn TestClip(comptime frame_count: usize, comptime node_capacity: usize) type {
    return struct {
        nodes: [frame_count][node_capacity]MotionNode = undefined,
        lens: [frame_count]usize = @splat(0),
        slices: [frame_count][]const MotionNode = undefined,
        found: [32]NodeMotionFinding = undefined,

        fn add(self: *@This(), frame: usize, node: MotionNode) void {
            self.nodes[frame][self.lens[frame]] = node;
            self.lens[frame] += 1;
        }

        fn verify(self: *@This(), cuts: []const u32) !NodeMotionReport {
            for (&self.slices, &self.nodes, self.lens) |*slice, *nodes, len| slice.* = nodes[0..len];
            return verifyNodeMotion(&self.slices, cuts, .{}, &self.found);
        }
    };
}

const Expected = struct { frame: u32, node_id: u32, rule: NodeMotionRule };

fn expectFindings(expected: []const Expected, report: *const NodeMotionReport) !void {
    errdefer for (report.findingSlice()) |f| std.debug.print("found {any}\n", .{f});
    try std.testing.expectEqual(expected.len, report.total_findings);
    for (expected, report.findingSlice()) |want, got| {
        try std.testing.expectEqual(want, Expected{ .frame = got.frame, .node_id = got.node_id, .rule = got.rule });
        try std.testing.expectEqual(want.rule.severity(), got.severity);
        try std.testing.expect(got.measured >= got.limit);
    }
    try std.testing.expectEqual(expected.len == 0, report.ok());
}

/// Runs node 7 through one value per frame. A null opacity leaves the node out of that frame.
fn expectOpacity(comptime opacities: []const ?f32, cuts: []const u32, expected: []const Expected) !void {
    var clip: TestClip(opacities.len, 1) = .{};
    for (opacities, 0..) |opacity, i| {
        clip.add(i, .{ .node_id = 7, .x = 10, .y = 20, .width = 80, .height = 40, .opacity = opacity orelse continue });
    }
    const report = try clip.verify(cuts);
    try expectFindings(expected, &report);
}

/// Runs node 7 along x, then along y, width and height, which must all behave the same.
fn expectPath(comptime path: []const f32, cuts: []const u32, expected: []const Expected) !void {
    inline for (.{ "x", "y", "width", "height" }) |axis| {
        var clip: TestClip(path.len, 1) = .{};
        for (path, 0..) |value, i| {
            var node: MotionNode = .{ .node_id = 7, .x = 10, .y = 20, .width = 80, .height = 40 };
            @field(node, axis) = 100 + value;
            clip.add(i, node);
        }
        const report = try clip.verify(cuts);
        try expectFindings(expected, &report);
    }
}

fn easeOut(t: f32) f32 {
    const rest = 1.0 - std.math.clamp(t, 0.0, 1.0);
    return 1.0 - rest * rest * rest;
}

test "node motion: smooth fade-in, ease-out move and fade-out have no findings" {
    const frame_count = 48;
    var clip: TestClip(frame_count, 1) = .{};
    for (0..frame_count) |i| {
        const t: f32 = @floatFromInt(i);
        clip.add(i, .{
            .node_id = 7,
            .x = 20 + 300 * easeOut((t - 10) / 18),
            .y = 40,
            .width = 120,
            .height = 60,
            .opacity = @min(t / 8, (frame_count - 2 - t) / 8),
        });
    }
    const report = try clip.verify(&.{});
    try expectFindings(&.{}, &report);
    try std.testing.expectEqual(frame_count, report.frames_checked);
    try std.testing.expectEqual(frame_count, report.nodes_checked);
}

test "node motion: common easings stay clean at every duration, distance and direction" {
    const Ease = enum { linear, out, in, in_out };
    for ([_]usize{ 12, 18, 30, 60 }) |duration| {
        for ([_]f32{ -200, -37, -3, 3, 37, 200 }) |distance| {
            for (std.enums.values(Ease)) |ease| {
                var clip: TestClip(70, 1) = .{};
                for (0..70) |i| {
                    const t = std.math.clamp((@as(f32, @floatFromInt(i)) - 4) / @as(f32, @floatFromInt(duration)), 0.0, 1.0);
                    const p = switch (ease) {
                        .linear => t,
                        .out => easeOut(t),
                        .in => 1.0 - easeOut(1.0 - t),
                        .in_out => t * t * (3 - 2 * t),
                    };
                    clip.add(i, .{ .node_id = 7, .x = distance * p, .y = 0, .width = 300 + distance * p, .height = 40, .opacity = 1 - p });
                }
                const report = try clip.verify(&.{});
                try expectFindings(&.{}, &report);
            }
        }
    }
}

test "node motion: a spring that overshoots and settles has no findings" {
    const spring = @import("spring.zig");
    for ([_]spring.SpringConfig{ .SNAPPY, .SMOOTH, .{ .duration_s = 0.4, .bounce = 0.5 } }) |config| {
        var track: spring.SpringTrack = .initSettled(0, config);
        track.retarget(160, config);
        var clip: TestClip(120, 1) = .{};
        for (0..120) |i| {
            if (i > 0) _ = track.step(16_666_667);
            clip.add(i, .{ .node_id = 7, .x = track.value, .y = 0, .width = 40, .height = 40 });
        }
        const report = try clip.verify(&.{});
        try expectFindings(&.{}, &report);
    }
}

test "node motion: planted pop_in is caught whether the node was absent, hidden or transparent" {
    const pop = [_]Expected{.{ .frame = 2, .node_id = 7, .rule = .pop_in }};
    try expectOpacity(&.{ null, null, 1, 1, 1 }, &.{}, &pop);
    try expectOpacity(&.{ 0, 0, 1, 1, 1 }, &.{}, &pop);
    try expectOpacity(&.{ null, null, 0.8, 0.9, 1 }, &.{}, &pop);
    // The last frame leaves no room for a ramp to show.
    try expectOpacity(&.{ null, null, 1 }, &.{}, &pop);
    try expectOpacity(&.{ null, null, 0.3, 0.6, 0.9, 1 }, &.{}, &.{});

    var clip: TestClip(4, 1) = .{};
    for (0..4) |i| clip.add(i, .{ .node_id = 7, .x = 0, .y = 0, .width = 40, .height = 40, .visible = i >= 2 });
    const report = try clip.verify(&.{});
    try expectFindings(&pop, &report);
}

test "node motion: planted pop_out reports the last visible box" {
    const pop = [_]Expected{.{ .frame = 3, .node_id = 7, .rule = .pop_out }};
    try expectOpacity(&.{ 1, 1, 1, 0, 0 }, &.{}, &pop);
    try expectOpacity(&.{ 1, 0.7, 0.4, 0.1, null }, &.{}, &.{});
    // A one-frame flash is a pop on both sides, not a fade.
    try expectOpacity(&.{ null, null, 1, null, null }, &.{}, &.{
        .{ .frame = 2, .node_id = 7, .rule = .pop_in },
        .{ .frame = 3, .node_id = 7, .rule = .pop_out },
    });

    var clip: TestClip(5, 1) = .{};
    for (0..3) |i| clip.add(i, .{ .node_id = 7, .x = @floatFromInt(i), .y = 5, .width = 80, .height = 40 });
    const report = try clip.verify(&.{});
    try expectFindings(&pop, &report);
    try std.testing.expectEqual([4]f32{ 2, 5, 80, 40 }, report.findingSlice()[0].box);
}

test "node motion: a scale ramp replaces a fade, but a small size change does not" {
    const Case = struct { sizes: [8]f32, expected: []const Expected };
    for ([_]Case{
        .{ .sizes = .{ 0, 4, 12, 24, 36, 40, 40, 40 }, .expected = &.{} },
        .{ .sizes = .{ 40, 40, 36, 28, 18, 8, 0, 0 }, .expected = &.{} },
        .{ .sizes = .{ 40, 7, 6, 5, 4.2, 3.6, 0, 0 }, .expected = &.{} },
        .{ .sizes = .{ 0, 36, 38, 40, 40, 40, 40, 40 }, .expected = &.{.{ .frame = 1, .node_id = 7, .rule = .pop_in }} },
        .{ .sizes = .{ 40, 40, 40, 40, 38, 36, 0, 0 }, .expected = &.{.{ .frame = 6, .node_id = 7, .rule = .pop_out }} },
    }) |case| {
        var clip: TestClip(8, 1) = .{};
        for (case.sizes, 0..) |size, i| clip.add(i, .{ .node_id = 7, .x = 0, .y = 0, .width = 200, .height = size });
        const report = try clip.verify(&.{});
        try expectFindings(case.expected, &report);
    }
}

test "node motion: planted jump is caught once for position and size" {
    const jump = [_]Expected{.{ .frame = 3, .node_id = 7, .rule = .jump }};
    try expectPath(&.{ 0, 0, 0, 200, 200, 200 }, &.{}, &jump);
    // The speed of the jump itself never reads as a reversal of the motion around it.
    try expectPath(&.{ 0, 10, 20, 220, 230, 240, 250 }, &.{}, &jump);
    try expectPath(&.{ 0, 10, 20, -75, -65, -55, -45 }, &.{}, &jump);
    try expectPath(&.{ 0, 0, 0, 64, 64, 64 }, &.{}, &.{});

    var clip: TestClip(4, 1) = .{};
    for (0..4) |i| {
        const moved: f32 = if (i < 2) 0 else 50;
        clip.add(i, .{ .node_id = 7, .x = moved, .y = moved, .width = 40, .height = 40 });
    }
    const diagonal = try clip.verify(&.{});
    try expectFindings(&.{.{ .frame = 2, .node_id = 7, .rule = .jump }}, &diagonal);
}

test "node motion: a hidden node may move freely" {
    var clip: TestClip(6, 1) = .{};
    for (0..6) |i| {
        const at: f32 = if (i % 2 == 0) 0 else 900;
        clip.add(i, .{ .node_id = 7, .x = at, .y = 0, .width = 40, .height = 40, .opacity = 0 });
    }
    const report = try clip.verify(&.{});
    try expectFindings(&.{}, &report);
}

test "node motion: planted snap is caught for a reversal and for a stall" {
    const snap = [_]Expected{.{ .frame = 4, .node_id = 7, .rule = .snap }};
    try expectPath(&.{ 0, 10, 20, 30, 20, 10, 0 }, &.{}, &snap);
    try expectPath(&.{ 0, 10, 20, 20, 30, 40, 50 }, &.{}, &snap);
    // Slowing down before the turn, starting from rest and stopping at the end are all ordinary motion.
    try expectPath(&.{ 0, 20, 32, 37, 32, 20, 0 }, &.{}, &.{});
    try expectPath(&.{ 0, 0, 0, 20, 36, 48, 56, 60, 60 }, &.{}, &.{});
    try expectPath(&.{ 0, 10, 20, 30, 30, 30 }, &.{}, &.{});
}

test "node motion: planted jiggle is caught on every frame that completes the oscillation" {
    try expectPath(&.{ 0, 0, 2, 0, 2, 2, 2 }, &.{}, &.{.{ .frame = 4, .node_id = 7, .rule = .jiggle }});
    try expectPath(&.{ 0, 1, 0, 1, 0, 0, 0 }, &.{}, &.{
        .{ .frame = 3, .node_id = 7, .rule = .jiggle },
        .{ .frame = 4, .node_id = 7, .rule = .jiggle },
    });
    try expectPath(&.{ 0, 0.25, 0, 0.25, 0 }, &.{}, &.{});
}

test "node motion: planted fade_cut is caught in both directions" {
    const cut = [_]Expected{.{ .frame = 3, .node_id = 7, .rule = .fade_cut }};
    try expectOpacity(&.{ 0, 0.1, 0.2, 1, 1 }, &.{}, &cut);
    try expectOpacity(&.{ 1, 0.9, 0.8, 0.1, 0 }, &.{}, &cut);
    // The node vanishes while its fade-out is still well short of the end.
    try expectOpacity(&.{ 1, 0.9, 0.8, null, null }, &.{}, &cut);
    try expectOpacity(&.{ 0.6, 0.5, 0.4, null, null }, &.{}, &cut);
    // Leaving one faint frame behind does not disguise a pop.
    try expectOpacity(&.{ 1, 1, 1, 0.05, 0 }, &.{}, &cut);
}

test "node motion: an opacity reversal is measured against the size of the previous step" {
    try expectOpacity(&.{ 0.4, 0.8, 0.4 }, &.{}, &.{});
    try expectOpacity(&.{ 0.8, 0.4, 0.8, 0.4, 0.8 }, &.{}, &.{});
    // Over three times the previous step is a cut whichever way the fade was going.
    try expectOpacity(&.{ 0.5, 0.6, 0.2 }, &.{}, &.{.{ .frame = 2, .node_id = 7, .rule = .fade_cut }});
    try expectOpacity(&.{ 0.5, 0.4, 0.8 }, &.{}, &.{.{ .frame = 2, .node_id = 7, .rule = .fade_cut }});
    // Vanishing right after a brisk fade-in is still a pop.
    try expectOpacity(&.{ 0.4, 0.8, null }, &.{}, &.{.{ .frame = 2, .node_id = 7, .rule = .pop_out }});
}

test "node motion: jiggle on one axis does not hide a snap on another" {
    const xs = [_]f32{ 0, 1, 0, 1 };
    const ys = [_]f32{ 0, 10, 20, 10 };
    var clip: TestClip(4, 1) = .{};
    for (xs, ys, 0..) |x, y, i| clip.add(i, .{ .node_id = 7, .x = x, .y = y, .width = 40, .height = 40 });
    const report = try clip.verify(&.{});
    try expectFindings(&.{
        .{ .frame = 3, .node_id = 7, .rule = .jiggle },
        .{ .frame = 3, .node_id = 7, .rule = .snap },
    }, &report);
    try std.testing.expectEqual(1, report.findingSlice()[0].measured);
    try std.testing.expectEqual(10, report.findingSlice()[1].measured);

    const none = try verifyNodeMotion(&clip.slices, &.{}, .{}, &.{});
    try std.testing.expectEqual(2, none.total_findings);
    try std.testing.expectEqual(1, none.counts.get(.jiggle));
    try std.testing.expectEqual(1, none.counts.get(.snap));

    // On a single axis, a fast oscillation is jiggle alone.
    try expectPath(&.{ 0, 10, 0, 10, 10 }, &.{}, &.{.{ .frame = 3, .node_id = 7, .rule = .jiggle }});
}

test "node motion: finding counters keep counting past 32 bits" {
    const max = std.math.maxInt(u32);
    var one: [1]NodeMotionFinding = undefined;
    var report: NodeMotionReport = .{ .frames_checked = 2, .nodes_checked = 2, .total_findings = max, .counts = .initFill(max), .buffer = &one };
    const node: MotionNode = .{ .node_id = 7, .x = 0, .y = 0, .width = 9, .height = 9 };
    report.record(1, node, .{ .rule = .jump, .measured = 100, .limit = 64 });
    try std.testing.expectEqual(@as(u64, max) + 1, report.total_findings);
    try std.testing.expectEqual(@as(u64, max) + 1, report.counts.get(.jump));
    try std.testing.expectEqual(max, report.counts.get(.snap));
    try std.testing.expectEqual(1, report.findingSlice().len);
    try std.testing.expect(!report.ok());
}

test "node motion: a declared cut excuses only its own pair" {
    // Frame 2 is a new scene. The identical defect from frame 3 to frame 4 is still a defect.
    try expectPath(&.{ 0, 0, 300, 300, 600, 600 }, &.{2}, &.{.{ .frame = 4, .node_id = 7, .rule = .jump }});
    try expectOpacity(&.{ null, null, 1, null, 1, 1 }, &.{ 2, 3 }, &.{.{ .frame = 4, .node_id = 7, .rule = .pop_in }});
    try expectOpacity(&.{ 1, 1, null, 1, null, null }, &.{ 2, 3 }, &.{.{ .frame = 4, .node_id = 7, .rule = .pop_out }});
    // Undeclared, or declared one frame off, the first defect is caught.
    try expectPath(&.{ 0, 0, 300, 300, 300 }, &.{}, &.{.{ .frame = 2, .node_id = 7, .rule = .jump }});
    try expectPath(&.{ 0, 0, 300, 300, 300 }, &.{1}, &.{.{ .frame = 2, .node_id = 7, .rule = .jump }});
    try expectPath(&.{ 0, 0, 300, 300, 300 }, &.{3}, &.{.{ .frame = 2, .node_id = 7, .rule = .jump }});

    // Separate nodes hit all three rules at the cut and again two frames later.
    var clip: TestClip(6, 6) = .{};
    for (0..6) |i| {
        const box: MotionNode = .{ .node_id = 1, .x = 0, .y = 0, .width = 40, .height = 40 };
        inline for (.{ 2, 4 }, .{ 10, 20 }) |at, base| {
            var node = box;
            node.node_id = base + 1;
            if (i >= at) clip.add(i, node);
            node.node_id = base + 2;
            if (i < at) clip.add(i, node);
            node.node_id = base + 3;
            if (i >= at) node.x = 500;
            clip.add(i, node);
        }
    }
    const report = try clip.verify(&.{2});
    try expectFindings(&.{
        .{ .frame = 4, .node_id = 21, .rule = .pop_in },
        .{ .frame = 4, .node_id = 23, .rule = .jump },
        .{ .frame = 4, .node_id = 22, .rule = .pop_out },
    }, &report);
}

test "node motion: speed, fades and ramps are not carried across a cut" {
    try expectPath(&.{ 0, 10, 20, 30, 20, 10, 0 }, &.{4}, &.{});
    try expectPath(&.{ 0, 10, 20, 30, 20, 10, 20, 30 }, &.{4}, &.{});
    try expectPath(&.{ 0, 10, 20, 30, 20, 10, 0, 10, 20 }, &.{4}, &.{.{ .frame = 7, .node_id = 7, .rule = .snap }});
    try expectPath(&.{ 0, 1, 0, 1, 1, 1 }, &.{2}, &.{});
    try expectOpacity(&.{ 1, 0.9, 0.8, 0.4, 0.4 }, &.{2}, &.{});
    try expectOpacity(&.{ 1, 0.9, 0.8, null, null }, &.{3}, &.{});

    // Growth after the next cut belongs to another scene, so it does not explain this pop.
    var clip: TestClip(4, 1) = .{};
    for ([_]f32{ 10, 40, 40 }, 1..) |size, i| clip.add(i, .{ .node_id = 7, .x = 0, .y = 0, .width = size, .height = size });
    const report = try clip.verify(&.{2});
    try expectFindings(&.{.{ .frame = 1, .node_id = 7, .rule = .pop_in }}, &report);
}

test "node motion: each defect names its own node among moving, reordered siblings" {
    inline for (comptime std.enums.values(NodeMotionRule)) |rule| {
        const frame_count = 12;
        const bad_id = 40;
        var clip: TestClip(frame_count, 6) = .{};
        for (0..frame_count) |i| {
            const t: f32 = @floatFromInt(i);
            for (0..6) |slot| {
                const index = if (i % 2 == 0) slot else 5 - slot;
                const id: u32 = @intCast(10 * (index + 1));
                var node: MotionNode = .{
                    .node_id = id,
                    .x = 100 * easeOut(t / 10),
                    .y = @floatFromInt(id),
                    .width = 50,
                    .height = 8,
                    .opacity = if (index == 0) @min(1, t / 8) else 1,
                };
                if (id == bad_id) switch (rule) {
                    .pop_in => node.visible = i >= 6,
                    .pop_out => if (i >= 6) continue,
                    .jump => node.x += if (i >= 6) 300 else 0,
                    .snap => node.x = if (i <= 5) 10 * t else 100 - 10 * t,
                    .jiggle => node.x = if (i == 4 or i == 6) 2 else 0,
                    .fade_cut => node.opacity = if (i >= 6) 1 else 0.1 * t,
                };
                clip.add(i, node);
            }
        }
        const report = try clip.verify(&.{});
        const again = [_]Expected{ .{ .frame = 6, .node_id = bad_id, .rule = rule }, .{ .frame = 7, .node_id = bad_id, .rule = rule } };
        try expectFindings(if (rule == .jiggle) &again else again[0..1], &report);
        try std.testing.expectEqual(report.total_findings, report.counts.get(rule));
    }
}

test "node motion: a full buffer still counts every finding" {
    const off = [_]MotionNode{};
    const on = [_]MotionNode{
        .{ .node_id = 2, .x = 0, .y = 0, .width = 9, .height = 9 },
        .{ .node_id = 1, .x = 0, .y = 0, .width = 9, .height = 9 },
    };
    const frames = [_][]const MotionNode{ &off, &on, &off };
    var one: [1]NodeMotionFinding = undefined;
    const report = try verifyNodeMotion(&frames, &.{}, .{}, &one);
    try std.testing.expect(!report.ok());
    try std.testing.expectEqual(4, report.total_findings);
    try std.testing.expectEqual(2, report.counts.get(.pop_in));
    try std.testing.expectEqual(2, report.counts.get(.pop_out));
    try std.testing.expectEqual(1, report.findingSlice().len);

    var text: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&text);
    try report.writeSummaryText(&w);
    try std.testing.expectEqualStrings(
        \\NodeMotionReport(ok=false, frames=3, nodes=2, findings=4, stored=1)
        \\  frame=1 node=2 pop_in major box=[0.0,0.0,9.0,9.0] measured=1.00 limit=0.50
    , w.buffered());

    const none = try verifyNodeMotion(&frames, &.{}, .{}, &.{});
    try std.testing.expect(!none.ok());
    try std.testing.expectEqual(4, none.total_findings);
}

test "node motion: bad input is an error and an empty scene is not a pass" {
    const good: MotionNode = .{ .node_id = 1, .x = 0, .y = 0, .width = 9, .height = 9 };
    var untracked = good;
    untracked.node_id = 0;
    var broken = good;
    broken.y = std.math.nan(f32);
    var out: [4]NodeMotionFinding = undefined;

    try std.testing.expectError(error.EmptyMotionSequence, verifyNodeMotion(&.{}, &.{}, .{}, &out));
    try std.testing.expectError(error.InvalidMotionNode, verifyNodeMotion(&.{&.{untracked}}, &.{}, .{}, &out));
    try std.testing.expectError(error.InvalidMotionNode, verifyNodeMotion(&.{&.{broken}}, &.{}, .{}, &out));
    try std.testing.expectError(error.DuplicateMotionNode, verifyNodeMotion(&.{&.{ good, good }}, &.{}, .{}, &out));
    for ([_]u32{ 0, 2, 9 }) |cut| {
        try std.testing.expectError(error.InvalidMotionCut, verifyNodeMotion(&.{ &.{good}, &.{good} }, &.{cut}, .{}, &out));
    }
    for ([_]NodeMotionPolicy{
        .{ .max_position_step_px = std.math.inf(f32) },
        .{ .max_pop_opacity = -1 },
        .{ .min_jiggle_px = 0 },
        .{ .min_snap_speed_px = 0 },
    }) |policy| {
        try std.testing.expectError(error.InvalidMotionPolicy, verifyNodeMotion(&.{&.{good}}, &.{}, policy, &out));
    }

    const empty = try verifyNodeMotion(&.{ &.{}, &.{} }, &.{}, .{}, &out);
    try std.testing.expect(!empty.ok());
    try std.testing.expectEqual(0, empty.total_findings);
}
