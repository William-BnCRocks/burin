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
const case_count = (last - first + 1) * profiles.len * labels.len;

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

fn checkSend(frame: composer.Result, send: *const Item, long_label: bool) !void {
    const label: []const u8 = if (long_label) "Send now" else "Send";
    if (!std.mem.eql(u8, send.labelSlice(), label)) return error.WrongActionLabel;
    var i: usize = 0;
    for (frame.instances) |*glyph| {
        if (glyph.kind != @backingInt(burin.instance.Kind.glyph)) continue;
        const r = glyph.rect;
        if (!send.containsPoint(r[0] + r[2] / 2, r[1] + r[3] / 2)) continue;
        if (r[2] <= 0 or r[3] <= 0 or !contains(send.rect, r) or (glyph.clipEnabled() and !contains(glyph.clip_rect, r)))
            return error.ClippedSendLabel;
        if (i < label.len and label[i] == ' ') i += 1;
        if (i == label.len or glyph.glyphCodepoint() != label[i]) return error.WrongSendLabel;
        i += 1;
    }
    if (i != label.len) return error.IncompleteSendLabel;
}

fn checkCase(input: composer.Inputs, scratch: *composer.Scratch, live: *Surface) !struct { variant: composer.Variant, hash: u64 } {
    const frame = try composer.render(input, scratch, live, null);
    if (live.count != 3 or live.truncated or live.dropped_count != 0) return error.WrongActionCount;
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
        if (item.action_id == 201 and !item.checked) return error.WrongToggleState;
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
        if (item.action_id == 203) try checkSend(frame, item, input.long_label);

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

fn checkPolicies(scratch: *composer.Scratch, live: *Surface) !void {
    var wide: composer.Inputs = .{ .viewport = profile(1, 0), .policy = .stacked_only };
    wide.viewport.width_dp = 900;
    const frame = checkCase(wide, scratch, live) catch |err| return failure(wide, err);
    if (frame.variant != .stacked) return failure(wide, error.ExpectedStacked);

    var narrow: composer.Inputs = .{ .viewport = profile(2, 0), .policy = .inline_only, .long_label = true };
    narrow.viewport.width_dp = 320;
    const tiny: composer.Inputs = .{ .viewport = .{ .width_dp = 280, .height_dp = 40 } };
    for ([_]composer.Inputs{ narrow, tiny }) |input| {
        expectNoSpace(input, scratch, live) catch |err| return failure(input, err);
    }
}

pub fn run(allocator: std.mem.Allocator) !void {
    const storage = try allocator.create(struct {
        scratch: [2]composer.Scratch,
        live: Surface,
        hashes: [case_count]u64,
    });
    defer allocator.destroy(storage);

    var digest = Hash.init();
    var inline_count: usize = 0;
    for (&storage.scratch, 0..) |*scratch, pass| {
        storage.live.initInPlace(1);
        var sweep = try burin.ui_explorer.WidthSweep.init(first, last, &profiles);
        var index: usize = 0;
        while (try sweep.next()) |case| {
            const vp = case.viewport;
            for (labels) |long_label| {
                const input: composer.Inputs = .{ .viewport = vp, .long_label = long_label };
                const frame = checkCase(input, scratch, &storage.live) catch |err| return failure(input, err);
                if (vp.width_dp == 320 and vp.font_scale == 2 and long_label and frame.variant != .stacked)
                    return failure(input, error.ExpectedFallback);
                if (vp.width_dp == 900 and vp.font_scale == 1 and !long_label and frame.variant != .inline_row)
                    return failure(input, error.ExpectedInline);
                if (index >= case_count) return failure(input, error.TooManyCases);
                if (pass == 0) {
                    storage.hashes[index] = frame.hash;
                    digest.update(std.mem.asBytes(&frame.hash));
                    if (frame.variant == .inline_row) inline_count += 1;
                } else if (frame.hash != storage.hashes[index]) return failure(input, error.ColdReplayMismatch);
                index += 1;
            }
        }
        if (index != case_count) return error.IncompleteSweep;
    }
    try checkPolicies(&storage.scratch[0], &storage.live);
    std.debug.print("screen sweep cases={d} runs=2 inline={d} fallback={d} digest={x}\n", .{
        case_count, inline_count, case_count - inline_count, digest.final(),
    });
}
