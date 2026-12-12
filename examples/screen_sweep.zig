const std = @import("std");
const burin = @import("burin");
const composer = @import("responsive_composer.zig");

const Surface = burin.a11y.ActionSurface;
const Item = burin.a11y.ActionItem;
const Rect = [4]f32;
const Hash = std.hash.Fnv1a_64;

const first = 280;
const last = 900;
const profiles = [_]burin.ViewportMetrics{
    profile(1, 0), profile(1, 300), profile(2, 0), profile(2, 300),
};
const labels = [_]bool{ false, true };
pub const case_count = (last - first + 1) * profiles.len * labels.len;

pub const Boundary = struct {
    last_stacked: composer.Inputs,
    first_inline: composer.Inputs,
};

const State = struct {
    scratch: composer.Scratch,
    live: Surface,
};

fn profile(font_scale: f32, keyboard: f32) burin.ViewportMetrics {
    return .{
        .width_dp = first,
        .height_dp = 760,
        .safe_area = .{ .top = 24, .bottom = 16 },
        .font_scale = font_scale,
        .keyboard_inset = keyboard,
    };
}

fn contains(outer: Rect, r: Rect) bool {
    return r[0] >= outer[0] and r[1] >= outer[1] and
        r[0] + r[2] <= outer[0] + outer[2] and r[1] + r[3] <= outer[1] + outer[3];
}

pub fn checkSend(frame: composer.Result, send: *const Item, label: []const u8) !void {
    if (!std.mem.eql(u8, send.labelSlice(), label)) return error.WrongActionLabel;
    var i: usize = 0;
    for (frame.instances) |*glyph| {
        if (glyph.kind != @backingInt(burin.instance.Kind.glyph)) continue;
        const r = glyph.rect;
        if (!send.containsPoint(r[0] + r[2] / 2, r[1] + r[3] / 2)) continue;
        if (r[2] <= 0 or r[3] <= 0 or !contains(send.rect, r) or (glyph.clipEnabled() and !contains(glyph.clip_rect, r)))
            return error.ClippedSendLabel;
        while (i < label.len and label[i] == ' ') i += 1;
        if (i == label.len or glyph.glyphCodepoint() != label[i]) return error.WrongSendLabel;
        i += 1;
    }
    while (i < label.len and label[i] == ' ') i += 1;
    if (i != label.len) return error.IncompleteSendLabel;
}

fn checkSwitch(frame: composer.Result, toggle: *const Item) !void {
    // The switch paints its target, track and knob in that order.
    var rects: [3]Rect = undefined;
    var n: usize = 0;
    for (frame.instances) |*inst| {
        if (inst.node_id != toggle.action_id or inst.kind != @backingInt(burin.instance.Kind.rect)) continue;
        if (n == rects.len) return error.InvalidSwitchGeometry;
        rects[n] = inst.rect;
        n += 1;
    }
    if (n != rects.len or !std.meta.eql(rects[0], toggle.rect)) return error.InvalidSwitchGeometry;
    const track = rects[1];
    const knob = rects[2];
    if (!contains(toggle.rect, track) or !contains(track, knob) or knob[2] <= 0 or knob[3] <= 0)
        return error.InvalidSwitchGeometry;
    if (knob[0] + knob[2] / 2 <= track[0] + track[2] / 2) return error.WrongSwitchPosition;
}

fn comparePinned(input: composer.Inputs, frame: composer.Result, live: *const Surface, pinned: *State) !void {
    const other = &pinned.live;
    const cold = other.count == 0;
    var trial = input;
    for ([_]composer.Policy{ .inline_only, .stacked_only }, [_]composer.Variant{ .inline_row, .stacked }) |policy, variant| {
        trial.policy = policy;
        const expected = composer.render(trial, &pinned.scratch, other, null) catch |err| {
            if (err == error.NoLayoutSpace) continue;
            return err;
        };
        if (expected.variant != variant) return error.WrongPinnedVariant;
        if (frame.variant != variant) return error.WrongLayoutChoice;
        if (!std.meta.eql(frame.clear_color, expected.clear_color) or
            !std.mem.eql(u8, std.mem.sliceAsBytes(frame.instances), std.mem.sliceAsBytes(expected.instances)))
            return error.PinnedFrameMismatch;
        if (live.surface_id != other.surface_id or live.generation != other.generation or
            live.structure_changed != other.structure_changed or live.focused_action_id != other.focused_action_id or
            live.count != other.count or live.truncated != other.truncated or live.dropped_count != other.dropped_count)
            return error.PinnedSurfaceMismatch;
        for (live.slice(), other.slice()) |actual, item| {
            // Fresh surfaces allocate distinct node IDs. Share them once for all subsequent resizes.
            const expected_item = if (cold) item.withIncarnation(actual.node_incarnation) else item;
            if (!std.meta.eql(actual, expected_item)) return error.PinnedControlMismatch;
        }
        if (cold) other.* = live.*;
        return;
    }
    return error.NoPinnedLayout;
}

fn checkCase(input: composer.Inputs, state: *State, pinned: ?*State) !struct { variant: composer.Variant, hash: u64 } {
    const live = &state.live;
    const frame = try composer.render(input, &state.scratch, live, null);
    if (live.count != 3 or live.truncated or live.dropped_count != 0) return error.WrongActionCount;
    if (pinned) |trial| try comparePinned(input, frame, live, trial);
    const vp = input.viewport;
    if (input.policy == .prefer_inline) {
        if (vp.width_dp == 320 and vp.font_scale == 2 and input.long_label and frame.variant != .stacked)
            return error.ExpectedFallback;
        if (vp.width_dp == 900 and vp.font_scale == 1 and !input.long_label and frame.variant != .inline_row)
            return error.ExpectedInline;
    }
    // Replay could reproduce a consistently wrong state. This fixture has
    // Notify me switched on and starts with focus in the message field.
    if (live.focused_action_id != 202) return error.WrongFocus;
    const usable = try input.viewport.usableRect();
    var hash = Hash.init();
    hash.update(&.{@backingInt(frame.variant)});
    for (live.slice(), 0..) |*item, i| {
        const required: u16 = switch (item.action_id) {
            201 => Item.CAP_TOGGLE,
            202 => Item.CAP_SET_VALUE,
            203 => Item.CAP_INVOKE,
            else => return error.UnexpectedAction,
        };
        if (item.focused != (item.action_id == 202)) return error.WrongFocus;
        if (item.action_id == 201) {
            if (!item.checked) return error.WrongToggleState;
            try checkSwitch(frame, item);
        }
        if (!item.canFocus() or item.capabilities_mask & required == 0) return error.DisabledControl;
        if (item.label_len == 0 or item.label_len > item.label.len) return error.InvalidActionLabel;
        const r = item.rect;
        if (r[2] < 44 or r[3] < 44 or !contains(usable, r)) return error.InvalidTarget;
        for (live.slice()[0..i]) |*other| {
            if (item.action_id == other.action_id) return error.DuplicateControl;
            const overlap = burin.kit.intersectRects(r, other.rect);
            if (overlap[2] > 0 and overlap[3] > 0) return error.OverlappingControls;
        }
        const center = item.centerLogical();
        const hit = burin.hit_test.hitTestInstances(frame.instances, center[0], center[1]) orelse return error.DeadControl;
        if (hit.node_id != item.action_id) return error.DeadControl;
        const target = &frame.instances[hit.instance_index];
        if (!std.meta.eql(r, hit.rect) or (target.clipEnabled() and !contains(target.clip_rect, r)))
            return error.TargetMismatch;
        if (item.action_id == 203) try checkSend(frame, item, if (input.long_label) "Send now" else "Send");

        hash.update(std.mem.asBytes(&item.action_id));
        hash.update(std.mem.asBytes(&item.capabilities_mask));
        hash.update(std.mem.asBytes(&item.rect));
        hash.update(&.{ @intFromBool(item.enabled), @intFromBool(item.focused), @intFromBool(item.checked), item.label_len });
        hash.update(item.labelSlice());
    }
    hash.update(std.mem.asBytes(&frame.clear_color));
    for (frame.instances) |*inst| {
        inline for (@typeInfo(burin.instance.Instance).@"struct".field_names) |field| {
            hash.update(std.mem.asBytes(&@field(inst, field)));
        }
    }
    return .{ .variant = frame.variant, .hash = hash.final() };
}

fn failure(input: composer.Inputs, err: anyerror) anyerror {
    const vp = input.viewport;
    std.debug.print("screen sweep width={d} height={d} keyboard={d} font_scale={d} scale={d} long_label={d} policy={s} error={s}\n", .{
        vp.width_dp,                    vp.height_dp,           vp.keyboard_inset, vp.font_scale, vp.scale_factor,
        @intFromBool(input.long_label), @tagName(input.policy), @errorName(err),
    });
    return err;
}

fn expectNoSpace(input: composer.Inputs, scratch: *composer.Scratch, live: *Surface) !void {
    const before = live.*;
    if (composer.render(input, scratch, live, null)) |_| {
        return error.UnexpectedLayout;
    } else |err| {
        if (err != error.NoLayoutSpace) return err;
    }
    if (!std.meta.eql(before, live.*)) return error.FailedRenderChangedActions;
}

fn checkPolicies(state: *State) !void {
    var wide: composer.Inputs = .{ .viewport = profile(1, 0), .policy = .stacked_only };
    wide.viewport.width_dp = 900;
    const frame = checkCase(wide, state, null) catch |err| return failure(wide, err);
    if (frame.variant != .stacked) return failure(wide, error.ExpectedStacked);

    var narrow: composer.Inputs = .{ .viewport = profile(2, 0), .policy = .inline_only, .long_label = true };
    narrow.viewport.width_dp = 320;
    const tiny: composer.Inputs = .{ .viewport = .{ .width_dp = 280, .height_dp = 40 } };
    for ([_]composer.Inputs{ narrow, tiny }) |input| {
        expectNoSpace(input, &state.scratch, &state.live) catch |err| return failure(input, err);
    }
}

/// Reproduce a prefer_inline sweep case on fresh surfaces.
pub fn checkOne(input: composer.Inputs, allocator: std.mem.Allocator) !void {
    const states = try allocator.create([2]State);
    defer allocator.destroy(states);
    for (states) |*state| state.live.initInPlace(1);
    _ = checkCase(input, &states[0], &states[1]) catch |err| return failure(input, err);
}

const Transition = struct {
    last_stacked: ?composer.Inputs = null,
    first_inline: ?composer.Inputs = null,

    fn observe(self: *Transition, input: composer.Inputs, variant: composer.Variant) !void {
        if (variant == .stacked) {
            if (self.first_inline != null) return error.RepeatedLayoutChange;
            if (input.viewport.width_dp == last) return error.MissingInlineLayout;
            self.last_stacked = input;
        } else if (variant == .inline_row) {
            if (self.first_inline != null) return;
            const prev = self.last_stacked orelse return error.MissingStackedLayout;
            if (prev.viewport.width_dp + 1 != input.viewport.width_dp) return error.NonAdjacentLayouts;
            self.first_inline = input;
        } else return error.UnexpectedLayout;
    }
};

/// Returns one transition per profile and label, short label first.
pub fn run(allocator: std.mem.Allocator, failed: *?usize) ![8]Boundary {
    const storage = try allocator.create(struct {
        states: [2]State,
        pinned: State,
        hashes: [case_count]u64,
    });
    defer allocator.destroy(storage);

    var transitions: [profiles.len * labels.len]Transition = @splat(.{});
    storage.pinned.live.initInPlace(1);
    var digest = Hash.init();
    var inline_count: usize = 0;
    for (&storage.states, 0..) |*state, pass| {
        state.live.initInPlace(1);
        const pinned = if (pass == 0) &storage.pinned else null;
        var sweep = try burin.ui_explorer.WidthSweep.init(first, last, &profiles);
        var index: usize = 0;
        while (try sweep.next()) |case| {
            for (labels, 0..) |long_label, label_index| {
                errdefer {
                    failed.* = index;
                    std.debug.print("screen sweep --case {d}\n", .{index});
                }
                const input: composer.Inputs = .{ .viewport = case.viewport, .long_label = long_label };
                const frame = checkCase(input, state, pinned) catch |err| return failure(input, err);
                if (index >= case_count) return failure(input, error.TooManyCases);
                if (pass == 0) {
                    const transition = &transitions[case.profile_index * labels.len + label_index];
                    transition.observe(input, frame.variant) catch |err| {
                        // A single replay cannot show a change between widths.
                        if (case.viewport.width_dp > first)
                            std.debug.print("transition replay --case {d} then --case {d}\n", .{ index - labels.len, index });
                        return failure(input, err);
                    };
                    storage.hashes[index] = frame.hash;
                    digest.update(std.mem.asBytes(&frame.hash));
                    if (frame.variant == .inline_row) inline_count += 1;
                } else if (frame.hash != storage.hashes[index]) return failure(input, error.ColdReplayMismatch);
                index += 1;
            }
        }
        if (index != case_count) return error.IncompleteSweep;
    }
    try checkPolicies(&storage.states[0]);
    var boundaries: [8]Boundary = undefined;
    for (&boundaries, transitions, 0..) |*boundary, transition, pair| {
        boundary.* = .{
            .last_stacked = transition.last_stacked orelse return error.MissingStackedLayout,
            .first_inline = transition.first_inline orelse return error.MissingInlineLayout,
        };
        std.debug.print("screen transition stacked {d}dp (--case {d}) to inline {d}dp (--case {d})\n", .{
            boundary.last_stacked.viewport.width_dp, try indexFor(pair, boundary.last_stacked),
            boundary.first_inline.viewport.width_dp, try indexFor(pair, boundary.first_inline),
        });
    }
    std.debug.print("screen sweep cases={d} runs=2 inline={d} fallback={d} digest={x}\n", .{
        case_count, inline_count, case_count - inline_count, digest.final(),
    });
    return boundaries;
}

const width_count = last - first + 1;

pub fn inputFor(index: usize) !composer.Inputs {
    if (index >= case_count) return error.InvalidCase;
    var vp = profiles[index / (width_count * labels.len)];
    vp.width_dp = @floatFromInt(first + index / labels.len % width_count);
    return .{ .viewport = vp, .long_label = labels[index % labels.len] };
}

pub fn indexFor(pair: usize, input: composer.Inputs) !usize {
    const width = input.viewport.width_dp;
    if (pair >= profiles.len * labels.len or !(width >= first and width <= last) or @floor(width) != width)
        return error.InvalidReplay;
    const w: usize = @intFromFloat(width);
    const index = (pair / labels.len * width_count + w - first) * labels.len + pair % labels.len;
    if (!std.meta.eql(input, try inputFor(index))) return error.InvalidReplay;
    return index;
}

test "one-case replay round trips all profiles in sweep order" {
    var it = try burin.ui_explorer.WidthSweep.init(first, last, &profiles);
    var index: usize = 0;
    while (try it.next()) |case| {
        for (labels, 0..) |long, i| {
            const input = composer.Inputs{ .viewport = case.viewport, .long_label = long };
            try std.testing.expectEqual(index, try indexFor(case.profile_index * labels.len + i, input));
            index += 1;
        }
    }
    try std.testing.expectEqual(case_count, index);
    try checkOne(try inputFor(0), std.testing.allocator);
    try checkOne(try inputFor(case_count - 1), std.testing.allocator);
}

test "a layout change must occur exactly once between adjacent widths" {
    var transition: Transition = .{};
    var input: composer.Inputs = .{ .viewport = profiles[0] };
    try std.testing.expectError(error.MissingStackedLayout, transition.observe(input, .inline_row));
    try transition.observe(input, .stacked);
    input.viewport.width_dp += 2;
    try std.testing.expectError(error.NonAdjacentLayouts, transition.observe(input, .inline_row));
    input.viewport.width_dp -= 1;
    try transition.observe(input, .inline_row);
    input.viewport.width_dp += 1;
    try std.testing.expectError(error.RepeatedLayoutChange, transition.observe(input, .stacked));

    transition = .{};
    input.viewport.width_dp = last;
    try std.testing.expectError(error.MissingInlineLayout, transition.observe(input, .stacked));
}

test "replay validates pair and width before arithmetic" {
    var input = try inputFor(0);
    for ([_]usize{ profiles.len * labels.len, std.math.maxInt(usize) }) |pair|
        try std.testing.expectError(error.InvalidReplay, indexFor(pair, input));
    for ([_]f32{ -1, first - 1, first + 0.5, last + 1, std.math.inf(f32), std.math.nan(f32) }) |w| {
        input.viewport.width_dp = w;
        try std.testing.expectError(error.InvalidReplay, indexFor(0, input));
    }
}

test "Send ink skips leading, repeated and trailing spaces without losing letters" {
    var scratch: composer.Scratch = undefined;
    var live = Surface.init(1);
    const text = "  Send  now  ";
    const frame = try composer.render(.{ .viewport = profile(1, 0), .send_label = text }, &scratch, &live, null);
    const send = live.findById(203).?;
    try checkSend(frame, send, text);
    var short = frame;
    short.instances = frame.instances[0 .. frame.instances.len - 1];
    try std.testing.expectError(error.IncompleteSendLabel, checkSend(short, send, text));
}
