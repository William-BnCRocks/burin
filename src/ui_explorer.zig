//! Zero-script, bounded, deterministic UI state-space explorer driven by `ActionSurface`
//! capability masks (`CAP_INVOKE`, `CAP_TOGGLE`, `CAP_SET_VALUE`, `CAP_FOCUS`),
//! `MobileState` viewport/safe-area/keyboard/lifecycle perturbations, and `ui_verifier`
//! invariants with signature-locked auto-shrinking to minimal 128-byte `CommandLog` replays.

const std = @import("std");
const assert = std.debug.assert;
const a11y = @import("a11y.zig");
const mobile = @import("mobile.zig");
const mobile_trace = @import("mobile_trace.zig");
const protocol = @import("protocol.zig");
const transport = @import("transport.zig");
const instance = @import("instance.zig");
const ui_verifier = @import("ui_verifier.zig");
const viewport = @import("viewport.zig");

/// Declarative behavioral contract verified by `tests/sinebar_contracts.zig`.
pub const sinebar_contract = .{
    .pure_freestanding = true,
    .zero_alloc_step = true,
    .deterministic_replay = true,
};

pub const MAX_TRACE_STEPS: usize = 256;
pub const MAX_SHRUNK_STEPS: usize = 64;
pub const MAX_PROFILES: usize = 256;

/// Borrow up to MAX_PROFILES valid viewports in caller order, varying only
/// width_dp by 1 dp from first through last (inclusive).
/// `while (try sweep.next()) |case| try app.verify(case.viewport);`
pub const WidthSweep = struct {
    profiles: []const viewport.ViewportMetrics,
    first: u32,
    last: u32,
    width: u32,
    profile_index: usize = 0,

    pub const Case = struct {
        profile_index: usize,
        viewport: viewport.ViewportMetrics,
    };

    pub fn init(first: u32, last: u32, profiles: []const viewport.ViewportMetrics) !WidthSweep {
        if (first == 0 or first > last or last > viewport.max_dimension) return error.InvalidWidthRange;
        if (profiles.len == 0 or profiles.len > MAX_PROFILES) return error.InvalidProfileCount;
        return .{ .profiles = profiles, .first = first, .last = last, .width = first };
    }

    /// On validation error, profile_index and width stay on the failing case.
    pub fn next(self: *WidthSweep) viewport.ViewportMetrics.Error!?Case {
        if (self.profile_index == self.profiles.len) return null;
        var vp = self.profiles[self.profile_index];
        if (self.width == self.first) try vp.validate();
        vp.width_dp = @floatFromInt(self.width);
        try vp.validate();

        const result: Case = .{ .profile_index = self.profile_index, .viewport = vp };
        if (self.width == self.last) {
            self.profile_index += 1;
            self.width = self.first;
        } else {
            self.width += 1;
        }
        return result;
    }
};

pub const KBD_EVENT_TAG: u32 = mobile_trace.KBD_EVENT_TAG;
pub const LIFECYCLE_EVENT_TAG: u32 = mobile_trace.LIFECYCLE_EVENT_TAG;
const PROFILE_EVENT_TAG: u32 = 0x5052_4F46; // "PROF"

pub const DeviceProfile = struct {
    width: u32,
    height: u32,
    scale_factor: f32,
    orientation: u8,
    safe_area: mobile.SafeAreaInsets,
    keyboard_height: f32,
};

pub const DEFAULT_PROFILES = [_]DeviceProfile{
    .{
        .width = 393,
        .height = 852,
        .scale_factor = 3.0,
        .orientation = @backingInt(mobile.ScreenOrientation.portrait),
        .safe_area = .{ .top = 59.0, .right = 0.0, .bottom = 34.0, .left = 0.0 },
        .keyboard_height = 336.0,
    },
    .{
        .width = 852,
        .height = 393,
        .scale_factor = 3.0,
        .orientation = @backingInt(mobile.ScreenOrientation.landscape_left),
        .safe_area = .{ .top = 0.0, .right = 59.0, .bottom = 21.0, .left = 59.0 },
        .keyboard_height = 218.0,
    },
    .{
        .width = 375,
        .height = 667,
        .scale_factor = 2.0,
        .orientation = @backingInt(mobile.ScreenOrientation.portrait),
        .safe_area = .{ .top = 20.0, .right = 0.0, .bottom = 0.0, .left = 0.0 },
        .keyboard_height = 260.0,
    },
    .{
        .width = 412,
        .height = 915,
        .scale_factor = 2.625,
        .orientation = @backingInt(mobile.ScreenOrientation.portrait),
        .safe_area = .{ .top = 36.0, .right = 0.0, .bottom = 24.0, .left = 0.0 },
        .keyboard_height = 310.0,
    },
    .{
        .width = 768,
        .height = 1024,
        .scale_factor = 2.0,
        .orientation = @backingInt(mobile.ScreenOrientation.portrait),
        .safe_area = .{ .top = 24.0, .right = 0.0, .bottom = 20.0, .left = 0.0 },
        .keyboard_height = 320.0,
    },
};

pub const FUZZ_TEXT_CORPUS = [_][]const u8{
    "",
    "hello",
    "Burin UI",
    "1234567890",
    "caf\xC3\xA9 \xE2\x80\x94 100%",
    "a_very_long_identifier_for_wrapping_and_clip_verification",
    "   ",
    "\xF0\x9F\x9A\x80 rocket",
};

comptime {
    for (FUZZ_TEXT_CORPUS) |entry| {
        if (entry.len > 63) @compileError("FUZZ_TEXT_CORPUS entry exceeds 63-byte invoke_node payload");
        if (!std.unicode.utf8ValidateSlice(entry)) @compileError("FUZZ_TEXT_CORPUS entry must be valid UTF-8");
    }
}

pub const ExplorerActionKind = enum(u8) {
    invoke = 0,
    toggle = 1,
    set_text = 2,
    focus_next = 3,
    focus_prev = 4,
    focus_action = 5,
    set_keyboard = 6,
    set_profile = 7,
    set_lifecycle = 8,
    tick = 9,

    pub fn name(self: ExplorerActionKind) []const u8 {
        return switch (self) {
            .invoke => "invoke",
            .toggle => "toggle",
            .set_text => "set_text",
            .focus_next => "focus_next",
            .focus_prev => "focus_prev",
            .focus_action => "focus_action",
            .set_keyboard => "set_keyboard",
            .set_profile => "set_profile",
            .set_lifecycle => "set_lifecycle",
            .tick => "tick",
        };
    }
};

pub const ExplorerStep = struct {
    kind: ExplorerActionKind = .tick,
    target_id: u32 = 0,
    param_u8: u8 = 0,
    param_f32: f32 = 0.0,

    pub fn corpusText(self: ExplorerStep) []const u8 {
        if (self.kind != .set_text) return "";
        const idx = @as(usize, self.param_u8) % FUZZ_TEXT_CORPUS.len;
        return FUZZ_TEXT_CORPUS[idx];
    }

    /// Encodes this exploration step into a checksummed 128-byte `protocol.Command` frame.
    pub fn toCommand(self: ExplorerStep, seq: u32, profiles: []const DeviceProfile) protocol.Command {
        var cmd: protocol.Command = switch (self.kind) {
            .invoke => .{
                .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = seq },
                .payload = .{ .invoke_node = .{
                    .node_id = self.target_id,
                    .action = @backingInt(protocol.ActionKind.click),
                } },
            },
            .toggle => .{
                .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = seq },
                .payload = .{ .invoke_node = .{
                    .node_id = self.target_id,
                    .action = @backingInt(protocol.ActionKind.toggle),
                } },
            },
            .set_text => blk: {
                const idx = @as(usize, self.param_u8) % FUZZ_TEXT_CORPUS.len;
                const txt = FUZZ_TEXT_CORPUS[idx];
                var text_buf: [63]u8 = @splat(0);
                const copy_n = @min(txt.len, text_buf.len);
                if (copy_n > 0) @memcpy(text_buf[0..copy_n], txt[0..copy_n]);
                break :blk .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = seq },
                    .payload = .{ .invoke_node = .{
                        .node_id = self.target_id,
                        .action = @backingInt(protocol.ActionKind.set_value),
                        .value_i32 = @intCast(idx),
                        .text_len = @intCast(copy_n),
                        .text = text_buf,
                    } },
                };
            },
            .focus_next => .{
                .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = seq },
                .payload = .{ .invoke_node = .{
                    .node_id = 0,
                    .action = @backingInt(protocol.ActionKind.focus),
                    .value_i32 = 1,
                } },
            },
            .focus_prev => .{
                .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = seq },
                .payload = .{ .invoke_node = .{
                    .node_id = 0,
                    .action = @backingInt(protocol.ActionKind.focus),
                    .value_i32 = -1,
                } },
            },
            .focus_action => .{
                .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = seq },
                .payload = .{ .invoke_node = .{
                    .node_id = self.target_id,
                    .action = @backingInt(protocol.ActionKind.focus),
                    .value_i32 = 0,
                } },
            },
            .set_keyboard => blk: {
                const visible = self.param_u8 != 0;
                const inset: f32 = if (visible and std.math.isFinite(self.param_f32) and self.param_f32 >= 0.0)
                    self.param_f32
                else
                    0.0;
                break :blk .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.forward_input), .seq = seq },
                    .payload = .{ .forward_input = .{
                        .surface_id = 0,
                        .input_kind = @backingInt(protocol.InputKind.text),
                        .button_or_mods = if (visible) 1 else 0,
                        .delta_y = inset,
                        .key_code = KBD_EVENT_TAG,
                    } },
                };
            },
            .set_profile => blk: {
                const active_profiles = if (profiles.len > 0) profiles else &DEFAULT_PROFILES;
                const prof_count = @min(active_profiles.len, MAX_PROFILES);
                const prof_idx: u8 = @intCast(@as(usize, self.param_u8) % prof_count);
                const prof = active_profiles[prof_idx];
                break :blk .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.forward_input), .seq = seq },
                    .payload = .{ .forward_input = .{
                        .surface_id = 0,
                        .input_kind = @backingInt(protocol.InputKind.pointer_move),
                        .button_or_mods = prof_idx,
                        .x = @floatFromInt(prof.width),
                        .y = @floatFromInt(prof.height),
                        .delta_x = prof.scale_factor,
                        .key_code = PROFILE_EVENT_TAG,
                    } },
                };
            },
            .set_lifecycle => .{
                .header = .{ .opcode = @backingInt(protocol.Opcode.forward_input), .seq = seq },
                .payload = .{ .forward_input = .{
                    .surface_id = 0,
                    .input_kind = @backingInt(protocol.InputKind.key_down),
                    .button_or_mods = if (self.param_u8 <= @backingInt(mobile.LifecycleState.low_memory))
                        self.param_u8
                    else
                        @backingInt(mobile.LifecycleState.foreground),
                    .key_code = LIFECYCLE_EVENT_TAG,
                } },
            },
            .tick => blk: {
                const dt_s = if (std.math.isFinite(self.param_f32) and self.param_f32 > 0.0)
                    @min(self.param_f32, 1.0)
                else
                    0.016666667;
                break :blk .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.commit_frame), .seq = seq },
                    .payload = .{ .commit = .{
                        .dt_ns = @intFromFloat(dt_s * 1_000_000_000.0),
                    } },
                };
            },
        };
        cmd.finalize();
        return cmd;
    }

    /// Decodes a 128-byte `protocol.Command` recorded by `toCommand` back into an `ExplorerStep`.
    pub fn fromCommand(cmd: *const protocol.Command, profiles: []const DeviceProfile) ?ExplorerStep {
        if (profiles.len > MAX_PROFILES) return null;
        const op = cmd.verify() catch return null;
        return switch (op) {
            .invoke_node => {
                const p = cmd.payload.invoke_node;
                const action = std.enums.fromInt(protocol.ActionKind, p.action) orelse return null;
                return switch (action) {
                    .click => .{ .kind = .invoke, .target_id = p.node_id },
                    .toggle => .{ .kind = .toggle, .target_id = p.node_id },
                    .set_value => blk: {
                        if (p.value_i32 < 0) return null;
                        const idx: usize = @intCast(p.value_i32);
                        if (idx >= FUZZ_TEXT_CORPUS.len) return null;
                        const expected = FUZZ_TEXT_CORPUS[idx];
                        const text_len: usize = @intCast(p.text_len);
                        if (text_len != expected.len or text_len > p.text.len) return null;
                        if (!std.mem.eql(u8, p.text[0..text_len], expected)) return null;
                        break :blk .{
                            .kind = .set_text,
                            .target_id = p.node_id,
                            .param_u8 = @intCast(idx),
                        };
                    },
                    .focus => if (p.node_id == 0 and p.value_i32 > 0)
                        .{ .kind = .focus_next }
                    else if (p.node_id == 0 and p.value_i32 < 0)
                        .{ .kind = .focus_prev }
                    else
                        .{ .kind = .focus_action, .target_id = p.node_id },
                    .scroll => return null,
                };
            },
            .set_viewport => {
                const vp = cmd.payload.viewport;
                const active_profiles = if (profiles.len > 0) profiles else &DEFAULT_PROFILES;
                for (active_profiles, 0..) |prof, i| {
                    if (i >= MAX_PROFILES) break;
                    if (prof.width == vp.width and prof.height == vp.height and @abs(prof.scale_factor - vp.scale_factor) < 0.01) {
                        return .{ .kind = .set_profile, .param_u8 = @intCast(i) };
                    }
                }
                return null;
            },
            .forward_input => {
                const fi = cmd.payload.forward_input;
                if (fi.key_code == PROFILE_EVENT_TAG) {
                    const active_profiles = if (profiles.len > 0) profiles else &DEFAULT_PROFILES;
                    if (@as(usize, fi.button_or_mods) >= active_profiles.len) return null;
                    return .{
                        .kind = .set_profile,
                        .param_u8 = fi.button_or_mods,
                    };
                }
                if (fi.key_code == KBD_EVENT_TAG) {
                    const visible = fi.button_or_mods != 0;
                    if (visible and (!std.math.isFinite(fi.delta_y) or fi.delta_y < 0.0)) return null;
                    return .{
                        .kind = .set_keyboard,
                        .param_u8 = if (visible) 1 else 0,
                        .param_f32 = if (visible) fi.delta_y else 0.0,
                    };
                }
                if (fi.key_code == LIFECYCLE_EVENT_TAG) {
                    if (fi.button_or_mods > @backingInt(mobile.LifecycleState.low_memory)) return null;
                    return .{
                        .kind = .set_lifecycle,
                        .param_u8 = fi.button_or_mods,
                    };
                }
                return null;
            },
            .commit_frame => .{
                .kind = .tick,
                .param_f32 = @as(f32, @floatFromInt(cmd.payload.commit.dt_ns)) / 1_000_000_000.0,
            },
            else => null,
        };
    }
};

pub const FrameView = struct {
    instances: []const instance.Instance,
    clear_color: [4]f32,
    inbox_dropped_count: u64 = 0,
};

pub const ExploreConfig = struct {
    base_seed: u64 = 0xB041_5094,
    seed_count: u32 = 8,
    steps_per_seed: u32 = 48,
    enable_shrink: bool = true,
    profiles: []const DeviceProfile = &DEFAULT_PROFILES,
    policy: ui_verifier.ActionSurfaceMobilePolicy = .{},
};

pub const ExploreResult = struct {
    passed: bool = true,
    seeds_run: u32 = 0,
    steps_executed: u32 = 0,
    states_explored: u32 = 0,
    failing_seed: u64 = 0,
    original_fail_steps: u32 = 0,
    shrunk_steps_buf: [MAX_SHRUNK_STEPS]ExplorerStep = @splat(.{}),
    shrunk_len: u32 = 0,
    shrunk_truncated: bool = false,
    log_write_failed: bool = false,
    failure_report: ui_verifier.ActionSurfaceVerifyReport = .{},
    state_hash: u64 = 0,

    pub fn shrunkSlice(self: *const ExploreResult) []const ExplorerStep {
        const n: usize = @min(@as(usize, self.shrunk_len), MAX_SHRUNK_STEPS);
        return self.shrunk_steps_buf[0..n];
    }

    pub fn writeCommandLog(
        self: *const ExploreResult,
        log: *transport.CommandLog,
        profiles: []const DeviceProfile,
    ) error{ LogFull, TraceTruncated }!void {
        if (self.shrunk_truncated) return error.TraceTruncated;
        log.reset();
        const steps = self.shrunkSlice();
        for (steps, 0..) |step, i| {
            const cmd = step.toCommand(@intCast(i + 1), profiles);
            try log.record(cmd);
        }
    }
};

fn splitMix64(state: *u64) u64 {
    state.* +%= 0x9E3779B97F4A7C15;
    var z = state.*;
    z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
    z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
    return z ^ (z >> 31);
}

fn randMod(state: *u64, bound: usize) usize {
    if (bound <= 1) return 0;
    return @intCast(splitMix64(state) % @as(u64, @intCast(bound)));
}

fn fnvMixU64(hash: *u64, val: u64) void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, val, .little);
    for (buf) |b| {
        hash.* ^= @as(u64, b);
        hash.* *%= 1099511628211;
    }
}

fn applyStepToApp(
    comptime App: type,
    app: *App,
    step: ExplorerStep,
    profiles: []const DeviceProfile,
) void {
    const ms = app.mobileState();
    const surface = app.actionSurface();
    const active_profiles = if (profiles.len > 0) profiles else &DEFAULT_PROFILES;

    switch (step.kind) {
        .set_profile => {
            const prof = active_profiles[@as(usize, step.param_u8) % active_profiles.len];
            _ = ms.resize(prof.width, prof.height, prof.scale_factor, prof.orientation);
            _ = ms.setSafeAreaInsets(prof.safe_area, prof.orientation, prof.scale_factor);
            if (ms.keyboard_visible) {
                _ = ms.setKeyboardInset(prof.keyboard_height, true);
            }
        },
        .set_keyboard => {
            const visible = step.param_u8 != 0;
            const inset: f32 = if (visible and std.math.isFinite(step.param_f32) and step.param_f32 >= 0.0)
                step.param_f32
            else
                0.0;
            _ = ms.setKeyboardInset(inset, visible);
        },
        .set_lifecycle => {
            const lc = step.param_u8;
            if (lc <= @backingInt(mobile.LifecycleState.low_memory)) {
                _ = ms.setLifecycle(lc);
            }
        },
        .focus_next => {
            _ = surface.navigate(.next);
        },
        .focus_prev => {
            _ = surface.navigate(.prev);
        },
        .focus_action => {
            surface.focusById(step.target_id) catch {};
        },
        .invoke, .toggle, .set_text, .tick => {},
    }

    app.applyStep(step);
}

fn checkCurrentFrame(
    comptime App: type,
    app: *App,
    policy: ui_verifier.ActionSurfaceMobilePolicy,
) ui_verifier.ActionSurfaceVerifyReport {
    const frame: FrameView = app.renderFrame();
    return ui_verifier.verifyActionSurfaceFrame(
        frame.instances,
        app.actionSurface(),
        app.mobileState(),
        frame.clear_color,
        frame.inbox_dropped_count,
        policy,
    );
}

fn pickNextStep(
    rng: *u64,
    surface: *const a11y.ActionSurface,
    ms: *const mobile.MobileState,
    profiles: []const DeviceProfile,
    current_profile_idx: usize,
) ExplorerStep {
    var invokable: [a11y.MAX_SURFACE_ACTIONS]u32 = undefined;
    var invokable_n: usize = 0;
    var toggleable: [a11y.MAX_SURFACE_ACTIONS]u32 = undefined;
    var toggleable_n: usize = 0;
    var settable: [a11y.MAX_SURFACE_ACTIONS]u32 = undefined;
    var settable_focusable: [a11y.MAX_SURFACE_ACTIONS]bool = undefined;
    var settable_n: usize = 0;
    var focusable: [a11y.MAX_SURFACE_ACTIONS]u32 = undefined;
    var focusable_n: usize = 0;

    for (surface.slice()) |item| {
        if (!item.enabled) continue;
        if ((item.capabilities_mask & a11y.ActionItem.CAP_INVOKE) != 0 and invokable_n < invokable.len) {
            invokable[invokable_n] = item.action_id;
            invokable_n += 1;
        }
        if ((item.capabilities_mask & a11y.ActionItem.CAP_TOGGLE) != 0 and toggleable_n < toggleable.len) {
            toggleable[toggleable_n] = item.action_id;
            toggleable_n += 1;
        }
        if ((item.capabilities_mask & a11y.ActionItem.CAP_SET_VALUE) != 0 and settable_n < settable.len) {
            settable[settable_n] = item.action_id;
            settable_focusable[settable_n] = (item.capabilities_mask & a11y.ActionItem.CAP_FOCUS) != 0;
            settable_n += 1;
        }
        if ((item.capabilities_mask & a11y.ActionItem.CAP_FOCUS) != 0 and focusable_n < focusable.len) {
            focusable[focusable_n] = item.action_id;
            focusable_n += 1;
        }
    }

    const active_profiles = if (profiles.len > 0) profiles else &DEFAULT_PROFILES;
    const prof_count = @min(active_profiles.len, MAX_PROFILES);

    // If backgrounded, bias strongly toward returning to foreground so exploration stays productive.
    if (ms.lifecycle_state != @backingInt(mobile.LifecycleState.foreground) and randMod(rng, 4) != 0) {
        return .{
            .kind = .set_lifecycle,
            .param_u8 = @backingInt(mobile.LifecycleState.foreground),
        };
    }

    const roll = randMod(rng, 100);
    if (roll < 20 and invokable_n > 0) {
        return .{
            .kind = .invoke,
            .target_id = invokable[randMod(rng, invokable_n)],
        };
    }
    if (roll < 35 and toggleable_n > 0) {
        return .{
            .kind = .toggle,
            .target_id = toggleable[randMod(rng, toggleable_n)],
        };
    }
    if (roll < 52 and settable_n > 0) {
        const pick_idx = randMod(rng, settable_n);
        const id = settable[pick_idx];
        if (settable_focusable[pick_idx] and surface.focused_action_id != id and randMod(rng, 2) == 0) {
            return .{ .kind = .focus_action, .target_id = id };
        }
        return .{
            .kind = .set_text,
            .target_id = id,
            .param_u8 = @intCast(randMod(rng, FUZZ_TEXT_CORPUS.len)),
        };
    }
    if (roll < 64 and focusable_n > 0) {
        const sub = randMod(rng, 3);
        if (sub == 0) return .{ .kind = .focus_next };
        if (sub == 1) return .{ .kind = .focus_prev };
        return .{ .kind = .focus_action, .target_id = focusable[randMod(rng, focusable_n)] };
    }
    if (roll < 78) {
        const show_kb = !ms.keyboard_visible;
        const kb_h: f32 = if (current_profile_idx < prof_count)
            active_profiles[current_profile_idx].keyboard_height
        else
            336.0;
        return .{
            .kind = .set_keyboard,
            .param_u8 = if (show_kb) 1 else 0,
            .param_f32 = if (show_kb) kb_h else 0.0,
        };
    }
    if (roll < 89) {
        return .{
            .kind = .set_profile,
            .param_u8 = @intCast(randMod(rng, prof_count)),
        };
    }
    if (roll < 95) {
        const states = [_]u8{
            @backingInt(mobile.LifecycleState.foreground),
            @backingInt(mobile.LifecycleState.background),
            @backingInt(mobile.LifecycleState.low_memory),
        };
        return .{
            .kind = .set_lifecycle,
            .param_u8 = states[randMod(rng, states.len)],
        };
    }
    return .{ .kind = .tick, .param_f32 = 0.016666667 };
}

fn evalCandidate(
    comptime App: type,
    app: *App,
    steps: []const ExplorerStep,
    profiles: []const DeviceProfile,
    policy: ui_verifier.ActionSurfaceMobilePolicy,
    target_kind: ui_verifier.ActionSurfaceViolationKind,
) ?ui_verifier.ActionSurfaceVerifyReport {
    app.reset();
    const init_rep = checkCurrentFrame(App, app, policy);
    if (!init_rep.ok()) {
        return if (init_rep.first_violation == target_kind) init_rep else null;
    }
    for (steps) |step| {
        applyStepToApp(App, app, step, profiles);
        const rep = checkCurrentFrame(App, app, policy);
        if (!rep.ok()) {
            return if (rep.first_violation == target_kind) rep else null;
        }
    }
    return null;
}

/// Signature-locked delta-debugging shrinker: iteratively removes chunks and individual steps
/// while preserving the exact `ActionSurfaceViolationKind` with zero heap allocations.
fn shrinkTrace(
    comptime App: type,
    app: *App,
    best: *[MAX_TRACE_STEPS]ExplorerStep,
    best_len_in: usize,
    profiles: []const DeviceProfile,
    policy: ui_verifier.ActionSurfaceMobilePolicy,
    target_kind: ui_verifier.ActionSurfaceViolationKind,
    out_report: *ui_verifier.ActionSurfaceVerifyReport,
) usize {
    var best_len = best_len_in;
    var cand: [MAX_TRACE_STEPS]ExplorerStep = undefined;

    // 0. Check if empty trace already fails with the same signature (frame 0 bug).
    if (evalCandidate(App, app, best[0..0], profiles, policy, target_kind)) |rep| {
        out_report.* = rep;
        return 0;
    }

    // 1. Chunk deletion (delta-debugging): drop chunks of decreasing granularity.
    var chunk: usize = best_len / 2;
    while (chunk >= 1 and best_len > 1) {
        var removed_any = false;
        var start: usize = 0;
        while (start < best_len and chunk <= best_len) {
            const end = @min(start + chunk, best_len);
            const cand_len = best_len - (end - start);
            if (start > 0) @memcpy(cand[0..start], best[0..start]);
            if (end < best_len) @memcpy(cand[start..cand_len], best[end..best_len]);

            if (evalCandidate(App, app, cand[0..cand_len], profiles, policy, target_kind)) |rep| {
                @memcpy(best[0..cand_len], cand[0..cand_len]);
                best_len = cand_len;
                out_report.* = rep;
                removed_any = true;
                if (best_len == 0) return 0;
                continue;
            }
            start += chunk;
        }
        if (!removed_any) {
            chunk /= 2;
        } else if (chunk > best_len / 2) {
            chunk = best_len / 2;
        }
    }
    return best_len;
}

/// Runs the zero-script seeded `ActionSurface` + `MobileState` state-space explorer.
/// Enforces universal frame invariants on every step and auto-shrinks any failure to a minimal
/// deterministic reproducer (optionally written directly to `out_log` as 128-byte wire frames).
pub fn explore(
    comptime App: type,
    app: *App,
    cfg: ExploreConfig,
    out_log: ?*transport.CommandLog,
) ExploreResult {
    var res: ExploreResult = .{};
    if (cfg.seed_count == 0 or cfg.profiles.len == 0 or cfg.profiles.len > MAX_PROFILES) {
        res.passed = false;
        return res;
    }
    const steps_limit: usize = @min(@as(usize, cfg.steps_per_seed), MAX_TRACE_STEPS);
    const active_profiles = cfg.profiles;

    var trace: [MAX_TRACE_STEPS]ExplorerStep = @splat(.{});
    var acc_hash: u64 = 14695981039346656037;

    var seed_idx: u32 = 0;
    while (seed_idx < cfg.seed_count) : (seed_idx += 1) {
        const seed = cfg.base_seed +% @as(u64, seed_idx) *% 0x9E3779B97F4A7C15;
        var rng: u64 = seed;
        res.seeds_run += 1;

        app.reset();
        var current_profile_idx: usize = 0;
        const init_ms = app.mobileState();
        for (active_profiles, 0..) |prof, pi| {
            if (prof.width == init_ms.width and prof.height == init_ms.height and @abs(prof.scale_factor - init_ms.scale_factor) < 0.01) {
                current_profile_idx = pi;
                break;
            }
        }
        const init_rep = checkCurrentFrame(App, app, cfg.policy);
        res.states_explored += 1;
        fnvMixU64(&acc_hash, app.mobileState().stateHash64());

        if (!init_rep.ok()) {
            res.passed = false;
            res.failing_seed = seed;
            res.original_fail_steps = 0;
            res.shrunk_len = 0;
            res.failure_report = init_rep;
            res.state_hash = acc_hash;
            if (out_log) |log| log.reset();
            return res;
        }

        var step_i: usize = 0;
        while (step_i < steps_limit) : (step_i += 1) {
            const step = pickNextStep(&rng, app.actionSurface(), app.mobileState(), active_profiles, current_profile_idx);
            trace[step_i] = step;
            applyStepToApp(App, app, step, active_profiles);
            if (step.kind == .set_profile) {
                current_profile_idx = @as(usize, step.param_u8) % active_profiles.len;
            }
            res.steps_executed += 1;

            const rep = checkCurrentFrame(App, app, cfg.policy);
            res.states_explored += 1;
            fnvMixU64(&acc_hash, app.mobileState().stateHash64());

            if (!rep.ok()) {
                res.passed = false;
                res.failing_seed = seed;
                res.original_fail_steps = @intCast(step_i + 1);
                var final_rep = rep;
                const final_len = if (cfg.enable_shrink)
                    shrinkTrace(
                        App,
                        app,
                        &trace,
                        step_i + 1,
                        active_profiles,
                        cfg.policy,
                        rep.first_violation,
                        &final_rep,
                    )
                else
                    step_i + 1;

                const copy_n = @min(final_len, MAX_SHRUNK_STEPS);
                if (copy_n > 0) @memcpy(res.shrunk_steps_buf[0..copy_n], trace[0..copy_n]);
                res.shrunk_len = @intCast(copy_n);
                res.shrunk_truncated = final_len > MAX_SHRUNK_STEPS;
                res.failure_report = final_rep;
                res.state_hash = acc_hash;
                if (out_log) |log| {
                    log.reset();
                    for (trace[0..final_len], 0..) |st, idx| {
                        log.record(st.toCommand(@intCast(idx + 1), active_profiles)) catch {
                            res.log_write_failed = true;
                            break;
                        };
                    }
                }
                return res;
            }
        }
    }

    res.state_hash = acc_hash;
    return res;
}

/// Replays a 128-byte `transport.CommandLog` reproducer from `app.reset()` and returns the
/// first failing `ActionSurfaceVerifyReport` (or the final clean report if all frames pass).
pub fn replayCommandLog(
    comptime App: type,
    app: *App,
    log: *const transport.CommandLog,
    profiles: []const DeviceProfile,
    policy: ui_verifier.ActionSurfaceMobilePolicy,
) error{InvalidCommand}!ui_verifier.ActionSurfaceVerifyReport {
    if (profiles.len > MAX_PROFILES) return error.InvalidCommand;
    const active_profiles = if (profiles.len > 0) profiles else &DEFAULT_PROFILES;
    app.reset();
    var last_rep = checkCurrentFrame(App, app, policy);
    if (!last_rep.ok()) return last_rep;

    for (log.slice()) |*cmd| {
        const step = ExplorerStep.fromCommand(cmd, active_profiles) orelse return error.InvalidCommand;
        applyStepToApp(App, app, step, active_profiles);
        last_rep = checkCurrentFrame(App, app, policy);
        if (!last_rep.ok()) return last_rep;
    }
    return last_rep;
}

pub fn replayRealityFixture(
    comptime App: type,
    app: *App,
    fixture_id: mobile_trace.RealityFixtureId,
    policy: ui_verifier.ActionSurfaceMobilePolicy,
) mobile_trace.TraceError!ui_verifier.ActionSurfaceVerifyReport {
    app.reset();
    const initial_rep = checkCurrentFrame(App, app, policy);
    if (!initial_rep.ok()) return initial_rep;

    const ReplaySink = struct {
        app: *App,
        policy: ui_verifier.ActionSurfaceMobilePolicy,
        last_rep: ui_verifier.ActionSurfaceVerifyReport,
        failed: bool = false,

        pub fn emit(self: *@This(), ev: mobile_trace.MobileTraceEvent) mobile_trace.TraceError!void {
            if (self.failed) return;
            switch (ev) {
                .invoke => |inv| {
                    const surf: *a11y.ActionSurface = self.app.actionSurface();
                    if (surf.findById(inv.node_id)) |item| {
                        if (item.enabled) {
                            const step_kind: ExplorerActionKind = switch (inv.action) {
                                .toggle => .toggle,
                                .focus => .focus_action,
                                else => .invoke,
                            };
                            self.app.applyStep(.{
                                .kind = step_kind,
                                .target_id = inv.node_id,
                            });
                        }
                    }
                },
                else => {
                    if (!mobile_trace.applyEventToMobileState(self.app.mobileState(), ev)) {
                        return error.InvalidCommand;
                    }
                    self.app.applyStep(.{ .kind = .tick });
                    const needs_text_focus = switch (ev) {
                        .keyboard => |k| k.visible,
                        .ime_preedit, .ime_commit => true,
                        else => false,
                    };
                    if (needs_text_focus) {
                        const surf: *a11y.ActionSurface = self.app.actionSurface();
                        const text_focus_caps = a11y.ActionItem.CAP_SET_VALUE | a11y.ActionItem.CAP_FOCUS;
                        const has_text_focus = if (surf.findById(surf.focused_action_id)) |cur|
                            cur.enabled and (cur.capabilities_mask & text_focus_caps) == text_focus_caps
                        else
                            false;
                        if (!has_text_focus) {
                            for (surf.slice()) |*item| {
                                if (item.enabled and (item.capabilities_mask & text_focus_caps) == text_focus_caps) {
                                    if (surf.focusById(item.action_id)) {
                                        break;
                                    } else |_| {}
                                }
                            }
                        }
                    }
                },
            }
            self.last_rep = checkCurrentFrame(App, self.app, self.policy);
            if (!self.last_rep.ok()) self.failed = true;
        }
    };

    var sink: ReplaySink = .{
        .app = app,
        .policy = policy,
        .last_rep = initial_rep,
    };
    _ = try mobile_trace.emitRealityFixture(fixture_id, &sink);
    return sink.last_rep;
}

// ============================================================================
// Unit Tests
// ============================================================================

const atlas_mod = @import("atlas.zig");
const kit = @import("kit.zig");
const theme = @import("theme.zig");

const TestMobileApp = struct {
    atlas: *atlas_mod.GlyphAtlas,
    ms: mobile.MobileState = .{},
    surface: a11y.ActionSurface = undefined,
    inbox: a11y.ActionInbox(16) = .{},
    instances: [512]instance.Instance = @splat(.{}),
    toggle_on: bool = false,
    submit_count: u32 = 0,
    text_buf: [64]u8 = @splat(0),
    text_len: usize = 0,

    // Fault-injection knobs for deterministic falsification tests
    inject_keyboard_occlusion: bool = false,
    inject_safe_area_bug: bool = false,
    inject_inbox_drop_on_invoke: bool = false,
    inject_text_overlap_on_toggle: bool = false,

    fn init(atlas_ptr: *atlas_mod.GlyphAtlas) TestMobileApp {
        var self: TestMobileApp = .{ .atlas = atlas_ptr };
        self.reset();
        return self;
    }

    pub fn reset(self: *TestMobileApp) void {
        const p = DEFAULT_PROFILES[0];
        self.ms = mobile.MobileState.init(p.width, p.height, p.scale_factor).?;
        _ = self.ms.setSafeAreaInsets(p.safe_area, p.orientation, p.scale_factor);
        self.surface.initInPlace(1);
        self.inbox.reset();
        self.toggle_on = false;
        self.submit_count = 0;
        const init_txt = "Draft";
        @memcpy(self.text_buf[0..init_txt.len], init_txt);
        self.text_len = init_txt.len;
        self.publishActions();
    }

    pub fn mobileState(self: *TestMobileApp) *mobile.MobileState {
        return &self.ms;
    }

    pub fn actionSurface(self: *TestMobileApp) *a11y.ActionSurface {
        return &self.surface;
    }

    fn computeRects(self: *const TestMobileApp) struct {
        input: [4]f32,
        toggle: [4]f32,
        submit: [4]f32,
    } {
        const vp = self.ms.usableViewport();
        const pad: f32 = 16.0;
        const card_x = vp.x + pad;
        const card_w = @max(120.0, vp.w - pad * 2.0);
        const header_h: f32 = 44.0;
        const row_h: f32 = 40.0;

        const top_y = if (self.inject_safe_area_bug) @as(f32, 4.0) else vp.y + pad;
        const toggle_y = top_y + header_h + 10.0;

        // When inject_keyboard_occlusion is active, pin input near bottom of full viewport
        // ignoring keyboard_inset_bottom so opening the soft keyboard occludes it.
        const input_y = if (self.inject_keyboard_occlusion)
            @as(f32, @floatFromInt(self.ms.height)) - self.ms.safe_area.bottom - row_h - 16.0
        else
            @min(toggle_y + row_h + 10.0, vp.y + vp.h - row_h - 6.0);

        const submit_y = @min(input_y + row_h + 10.0, vp.y + vp.h - row_h - 6.0);

        return .{
            .toggle = .{ card_x, toggle_y, card_w, row_h },
            .input = .{ card_x, input_y, card_w, row_h },
            .submit = .{ card_x, submit_y, card_w, row_h },
        };
    }

    fn publishActions(self: *TestMobileApp) void {
        const rects = self.computeRects();
        var items: [3]a11y.ActionItem = undefined;
        var n: usize = 0;
        items[n] = a11y.ActionItem.initWithCaps(101, "Alerts", a11y.ActionItem.DEFAULT_UI_TOGGLE_CAPS, true, rects.toggle);
        items[n].checked = self.toggle_on;
        n += 1;
        if (rects.input[1] >= rects.toggle[1] + rects.toggle[3] + 4.0) {
            items[n] = a11y.ActionItem.initWithCaps(102, "Message", a11y.ActionItem.DEFAULT_UI_INPUT_CAPS, true, rects.input);
            n += 1;
        }
        if (rects.submit[1] >= rects.input[1] + rects.input[3] + 4.0) {
            items[n] = a11y.ActionItem.initWithCaps(103, "Submit", a11y.ActionItem.DEFAULT_UI_BUTTON_CAPS, true, rects.submit);
            n += 1;
        }
        self.surface.publish(items[0..n]);
    }

    pub fn applyStep(self: *TestMobileApp, step: ExplorerStep) void {
        switch (step.kind) {
            .invoke => {
                if (self.inject_inbox_drop_on_invoke) {
                    // Fill the 16-slot inbox and push once more to trigger a real drop.
                    var k: usize = 0;
                    while (k < 17) : (k += 1) {
                        _ = self.surface.invokeById(step.target_id, .uia_invoke, &self.inbox) catch {};
                    }
                } else {
                    if (self.surface.invokeById(step.target_id, .uia_invoke, &self.inbox)) |_| {
                        while (self.inbox.popValidated(&self.surface)) |inv| {
                            if (inv.action_id == 103) self.submit_count += 1;
                            if (inv.action_id == 101) self.toggle_on = !self.toggle_on;
                        }
                    } else |_| {}
                }
            },
            .toggle => {
                if (step.target_id == 101) {
                    self.toggle_on = !self.toggle_on;
                }
            },
            .set_text => {
                if (step.target_id == 102) {
                    const txt = step.corpusText();
                    const n = @min(txt.len, self.text_buf.len);
                    if (n > 0) @memcpy(self.text_buf[0..n], txt[0..n]);
                    self.text_len = n;
                    self.surface.focusById(102) catch {};
                }
            },
            else => {},
        }
        self.publishActions();
    }

    pub fn renderFrame(self: *TestMobileApp) FrameView {
        const dark = theme.DARK;
        const vw: f32 = @floatFromInt(self.ms.width);
        const vh: f32 = @floatFromInt(self.ms.height);
        const vp = self.ms.usableViewport();
        const rects = self.computeRects();

        var ui = kit.DrawBuilder.init(&self.instances, &dark, self.atlas);
        ui.rect(0, 0, vw, vh, dark.bg, .{ 0, 0, 0, 0 }, 0, 0) catch {};

        // Header
        const pad: f32 = 16.0;
        const hx = vp.x + pad;
        const hy = vp.y + pad;
        const hw = @max(120.0, vp.w - pad * 2.0);
        ui.rectId(hx, hy, hw, 44.0, dark.surface, dark.border, 1.0, 10.0, 100) catch {};
        ui.textBox(hx + 12.0, hy + 14.0, hw - 24.0, 20.0, "Burin Mobile Explorer", 14, dark.text_primary, .clip, 0.0) catch {};

        // Toggle row
        ui.rectId(rects.toggle[0], rects.toggle[1], rects.toggle[2], rects.toggle[3], dark.surface_elevated, dark.border, 1.0, 8.0, 101) catch {};
        const toggle_lbl = if (self.toggle_on) "Alerts: ON" else "Alerts: OFF";
        ui.textBox(rects.toggle[0] + 12.0, rects.toggle[1] + 11.0, rects.toggle[2] - 24.0, 20.0, toggle_lbl, 14, dark.text_primary, .clip, 0.0) catch {};

        if (self.inject_text_overlap_on_toggle and self.toggle_on) {
            ui.textBox(rects.toggle[0] + 12.0, rects.toggle[1] + 11.0, rects.toggle[2] - 24.0, 20.0, "COLLIDING LABEL", 14, dark.text_primary, .clip, 0.0) catch {};
        }

        // Input row (only draw if non-overlapping with toggle in compact landscape)
        if (rects.input[1] >= rects.toggle[1] + rects.toggle[3] + 4.0) {
            ui.rectId(rects.input[0], rects.input[1], rects.input[2], rects.input[3], dark.surface, dark.accent, 1.0, 8.0, 102) catch {};
            const txt = if (self.text_len > 0) self.text_buf[0..self.text_len] else "Type...";
            ui.textBox(rects.input[0] + 12.0, rects.input[1] + 11.0, rects.input[2] - 24.0, 20.0, txt, 13, dark.text_primary, .clip, 0.0) catch {};
        }

        // Submit row (only draw if room below input)
        if (rects.submit[1] >= rects.input[1] + rects.input[3] + 4.0) {
            ui.rectId(rects.submit[0], rects.submit[1], rects.submit[2], rects.submit[3], dark.accent, .{ 0, 0, 0, 0 }, 0.0, 8.0, 103) catch {};
            ui.textBox(rects.submit[0] + 12.0, rects.submit[1] + 11.0, rects.submit[2] - 24.0, 20.0, "Submit", 14, dark.bg, .clip, 0.0) catch {};
        }

        return .{
            .instances = ui.slice(),
            .clear_color = dark.bg,
            .inbox_dropped_count = self.inbox.droppedCount(),
        };
    }
};

test "ui_explorer passes clean multi-seed exploration and is deterministic" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    const app = try gpa.create(TestMobileApp);
    defer gpa.destroy(app);
    app.* = TestMobileApp.init(ga);

    const cfg: ExploreConfig = .{
        .base_seed = 0xB041_1001,
        .seed_count = 6,
        .steps_per_seed = 40,
    };

    const r1 = explore(TestMobileApp, app, cfg, null);
    const r2 = explore(TestMobileApp, app, cfg, null);

    try std.testing.expect(r1.passed);
    try std.testing.expect(r2.passed);
    try std.testing.expectEqual(@as(u32, 6), r1.seeds_run);
    try std.testing.expectEqual(@as(u32, 240), r1.steps_executed);
    try std.testing.expectEqual(r1.state_hash, r2.state_hash);
}

test "ui_explorer catches and auto-shrinks keyboard occlusion to a 128-byte CommandLog reproducer" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    const app = try gpa.create(TestMobileApp);
    defer gpa.destroy(app);
    app.* = TestMobileApp.init(ga);
    app.inject_keyboard_occlusion = true;

    const log = try gpa.create(transport.CommandLog);
    defer gpa.destroy(log);
    const log_decoded = try gpa.create(transport.CommandLog);
    defer gpa.destroy(log_decoded);

    const res = explore(TestMobileApp, app, .{
        .base_seed = 0xB041_2002,
        .seed_count = 8,
        .steps_per_seed = 64,
        .enable_shrink = true,
    }, log);

    try std.testing.expect(!res.passed);
    try std.testing.expectEqual(ui_verifier.ActionSurfaceViolationKind.keyboard_occlusion, res.failure_report.first_violation);
    try std.testing.expectEqual(@as(u32, 102), res.failure_report.offending_action_id);
    // Shrinker should reduce the failing sequence to a tiny minimal reproducer (focus input + open keyboard = 2 steps).
    try std.testing.expect(res.shrunk_len >= 1 and res.shrunk_len <= 3);
    try std.testing.expectEqual(res.shrunk_len, log.count);

    // Round-trip through 128-byte binary wire format and replay to reproduce the exact violation.
    var wire_buf: [MAX_SHRUNK_STEPS * 128]u8 = undefined;
    const encoded = try log.encodeStream(&wire_buf);
    try std.testing.expectEqual(@as(usize, res.shrunk_len) * 128, encoded.len);
    const decoded_n = try log_decoded.decodeStream(encoded);
    try std.testing.expectEqual(res.shrunk_len, decoded_n);

    const replay_rep = try replayCommandLog(TestMobileApp, app, log_decoded, &DEFAULT_PROFILES, .{});
    try std.testing.expect(!replay_rep.ok());
    try std.testing.expectEqual(ui_verifier.ActionSurfaceViolationKind.keyboard_occlusion, replay_rep.first_violation);
    try std.testing.expectEqual(@as(u32, 102), replay_rep.offending_action_id);
}

test "ui_explorer catches safe-area, ActionInbox drop, and ui_verifier overlap bugs" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    const app = try gpa.create(TestMobileApp);
    defer gpa.destroy(app);

    // 1. Safe-area violation on frame 0
    app.* = TestMobileApp.init(ga);
    app.inject_safe_area_bug = true;
    const sa_res = explore(TestMobileApp, app, .{ .seed_count = 2, .steps_per_seed = 16 }, null);
    try std.testing.expect(!sa_res.passed);
    try std.testing.expectEqual(ui_verifier.ActionSurfaceViolationKind.safe_area_clearance, sa_res.failure_report.first_violation);

    // 2. ActionInbox drop
    app.* = TestMobileApp.init(ga);
    app.inject_inbox_drop_on_invoke = true;
    const drop_res = explore(TestMobileApp, app, .{ .seed_count = 4, .steps_per_seed = 32 }, null);
    try std.testing.expect(!drop_res.passed);
    try std.testing.expectEqual(ui_verifier.ActionSurfaceViolationKind.action_inbox_drop, drop_res.failure_report.first_violation);
    try std.testing.expect(drop_res.shrunk_len <= 2);

    // 3. UI text-text overlap triggered by toggling switch
    app.* = TestMobileApp.init(ga);
    app.inject_text_overlap_on_toggle = true;
    const ov_res = explore(TestMobileApp, app, .{ .seed_count = 4, .steps_per_seed = 32 }, null);
    try std.testing.expect(!ov_res.passed);
    try std.testing.expectEqual(ui_verifier.ActionSurfaceViolationKind.ui_verifier, ov_res.failure_report.first_violation);
    try std.testing.expect(ov_res.failure_report.ui_report.text_text_overlaps > 0);
    try std.testing.expect(ov_res.shrunk_len <= 2);
}

test "ui_explorer rejects corrupt CommandLog frames and preserves duplicate-dimension profile indices" {
    const dup_profiles = [_]DeviceProfile{
        .{
            .width = 393,
            .height = 852,
            .scale_factor = 3.0,
            .orientation = @backingInt(mobile.ScreenOrientation.portrait),
            .safe_area = .{ .top = 59.0, .right = 0.0, .bottom = 34.0, .left = 0.0 },
            .keyboard_height = 336.0,
        },
        .{
            .width = 393,
            .height = 852,
            .scale_factor = 3.0,
            .orientation = @backingInt(mobile.ScreenOrientation.portrait),
            .safe_area = .{ .top = 20.0, .right = 0.0, .bottom = 0.0, .left = 0.0 },
            .keyboard_height = 280.0,
        },
    };
    const step_in: ExplorerStep = .{ .kind = .set_profile, .param_u8 = 1 };
    const cmd = step_in.toCommand(1, &dup_profiles);
    const step_out = ExplorerStep.fromCommand(&cmd, &dup_profiles).?;
    try std.testing.expectEqual(ExplorerActionKind.set_profile, step_out.kind);
    try std.testing.expectEqual(@as(u8, 1), step_out.param_u8);

    // Corrupt checksum / unrecognized command must fail replayCommandLog with error.InvalidCommand.
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    const app = try gpa.create(TestMobileApp);
    defer gpa.destroy(app);
    app.* = TestMobileApp.init(ga);

    const bad_log = try gpa.create(transport.CommandLog);
    defer gpa.destroy(bad_log);
    bad_log.reset();
    var bad_cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.query_tree), .seq = 1 },
        .payload = .{ .raw = @splat(0) },
    };
    bad_cmd.finalize();
    try bad_log.record(bad_cmd);
    try std.testing.expectError(
        error.InvalidCommand,
        replayCommandLog(TestMobileApp, app, bad_log, &dup_profiles, .{}),
    );
}

test "ui_explorer enforces config bounds, command validation, round-trip normalization, and truncation error" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    const app = try gpa.create(TestMobileApp);
    defer gpa.destroy(app);
    app.* = TestMobileApp.init(ga);

    // 1. seed_count == 0 must fail closed (not vacuous pass).
    const zero_seed = explore(TestMobileApp, app, .{ .seed_count = 0 }, null);
    try std.testing.expect(!zero_seed.passed);
    try std.testing.expectEqual(@as(u32, 0), zero_seed.seeds_run);

    // 2. Empty profiles and >MAX_PROFILES must fail closed without trapping/wrapping.
    const empty_prof = explore(TestMobileApp, app, .{ .seed_count = 1, .profiles = &.{} }, null);
    try std.testing.expect(!empty_prof.passed);

    var too_many: [MAX_PROFILES + 1]DeviceProfile = @splat(DEFAULT_PROFILES[0]);
    const over_prof = explore(TestMobileApp, app, .{ .seed_count = 1, .profiles = &too_many }, null);
    try std.testing.expect(!over_prof.passed);
    try std.testing.expectEqual(@as(u32, 0), over_prof.seeds_run);

    const log = try gpa.create(transport.CommandLog);
    defer gpa.destroy(log);
    log.reset();
    try std.testing.expectError(
        error.InvalidCommand,
        replayCommandLog(TestMobileApp, app, log, &too_many, .{}),
    );

    // 3. writeCommandLog must return error.TraceTruncated without wiping the log when shrunk_truncated is true.
    const sentinel_cmd = (ExplorerStep{ .kind = .tick, .param_f32 = 0.016 }).toCommand(1, &DEFAULT_PROFILES);
    try log.record(sentinel_cmd);
    var trunc_res: ExploreResult = .{
        .passed = false,
        .shrunk_len = MAX_SHRUNK_STEPS,
        .shrunk_truncated = true,
    };
    try std.testing.expectError(error.TraceTruncated, trunc_res.writeCommandLog(log, &DEFAULT_PROFILES));
    try std.testing.expectEqual(@as(u32, 1), log.count);

    // 4. fromCommand rejects .scroll and mismatched .set_value text/index.
    var scroll_cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = 1 },
        .payload = .{ .invoke_node = .{
            .node_id = 101,
            .action = @backingInt(protocol.ActionKind.scroll),
        } },
    };
    scroll_cmd.finalize();
    try std.testing.expect(ExplorerStep.fromCommand(&scroll_cmd, &DEFAULT_PROFILES) == null);

    var bad_set_val: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = 2 },
        .payload = .{ .invoke_node = .{
            .node_id = 102,
            .action = @backingInt(protocol.ActionKind.set_value),
            .value_i32 = 1,
            .text_len = 5,
            .text = blk: {
                var b: [63]u8 = @splat(0);
                @memcpy(b[0..5], "WRONG");
                break :blk b;
            },
        } },
    };
    bad_set_val.finalize();
    try std.testing.expect(ExplorerStep.fromCommand(&bad_set_val, &DEFAULT_PROFILES) == null);

    // 5. toCommand normalizes invalid keyboard inset, lifecycle state, and out-of-range set_text index so fromCommand always round-trips.
    const bad_kbd = (ExplorerStep{ .kind = .set_keyboard, .param_u8 = 1, .param_f32 = -50.0 }).toCommand(3, &DEFAULT_PROFILES);
    const dec_kbd = ExplorerStep.fromCommand(&bad_kbd, &DEFAULT_PROFILES).?;
    try std.testing.expectEqual(ExplorerActionKind.set_keyboard, dec_kbd.kind);
    try std.testing.expectEqual(@as(f32, 0.0), dec_kbd.param_f32);

    const bad_lc = (ExplorerStep{ .kind = .set_lifecycle, .param_u8 = 99 }).toCommand(4, &DEFAULT_PROFILES);
    const dec_lc = ExplorerStep.fromCommand(&bad_lc, &DEFAULT_PROFILES).?;
    try std.testing.expectEqual(ExplorerActionKind.set_lifecycle, dec_lc.kind);
    try std.testing.expectEqual(@backingInt(mobile.LifecycleState.foreground), dec_lc.param_u8);

    const wrap_txt = (ExplorerStep{ .kind = .set_text, .target_id = 102, .param_u8 = 25 }).toCommand(5, &DEFAULT_PROFILES);
    const dec_txt = ExplorerStep.fromCommand(&wrap_txt, &DEFAULT_PROFILES).?;
    try std.testing.expectEqual(ExplorerActionKind.set_text, dec_txt.kind);
    try std.testing.expectEqual(@as(u8, @intCast(25 % FUZZ_TEXT_CORPUS.len)), dec_txt.param_u8);

    // 6. pickNextStep never emits focus_action for CAP_SET_VALUE target lacking CAP_FOCUS, and uses current_profile_idx for keyboard height.
    var non_focus_surface = a11y.ActionSurface.init(1);
    const non_focus_items = [_]a11y.ActionItem{
        a11y.ActionItem.initWithCaps(200, "Slider", a11y.ActionItem.CAP_SET_VALUE, true, .{ 16, 100, 200, 40 }),
    };
    non_focus_surface.publish(&non_focus_items);
    const dup_profiles = [_]DeviceProfile{
        .{
            .width = 393,
            .height = 852,
            .scale_factor = 3.0,
            .orientation = @backingInt(mobile.ScreenOrientation.portrait),
            .safe_area = .{ .top = 59.0, .right = 0.0, .bottom = 34.0, .left = 0.0 },
            .keyboard_height = 336.0,
        },
        .{
            .width = 393,
            .height = 852,
            .scale_factor = 3.0,
            .orientation = @backingInt(mobile.ScreenOrientation.portrait),
            .safe_area = .{ .top = 20.0, .right = 0.0, .bottom = 0.0, .left = 0.0 },
            .keyboard_height = 240.0,
        },
    };
    const ms_closed = mobile.MobileState.init(393, 852, 3.0).?;
    var rng: u64 = 0x1234_5678;
    var saw_kbd = false;
    var iter: usize = 0;
    while (iter < 200) : (iter += 1) {
        const st = pickNextStep(&rng, &non_focus_surface, &ms_closed, &dup_profiles, 1);
        try std.testing.expect(st.kind != .focus_action);
        if (st.kind == .set_keyboard and st.param_u8 != 0) {
            try std.testing.expectEqual(@as(f32, 240.0), st.param_f32);
            saw_kbd = true;
        }
    }
    try std.testing.expect(saw_kbd);
}

test "ui_explorer evalCandidate rejects candidates that hit a different violation before target_kind" {
    const DualFailApp = struct {
        ms: mobile.MobileState = .{},
        surface: a11y.ActionSurface = undefined,
        step_count: u32 = 0,

        pub fn reset(self: *@This()) void {
            self.ms = mobile.MobileState.init(393, 852, 3.0).?;
            _ = self.ms.setSafeAreaInsets(.{ .top = 59.0, .right = 0.0, .bottom = 34.0, .left = 0.0 }, 0, 3.0);
            self.surface.initInPlace(1);
            self.step_count = 0;
            const ok_items = [_]a11y.ActionItem{
                a11y.ActionItem.initWithCaps(10, "Btn", a11y.ActionItem.DEFAULT_UI_BUTTON_CAPS, true, .{ 16, 120, 120, 44 }),
            };
            self.surface.publish(&ok_items);
        }

        pub fn mobileState(self: *@This()) *mobile.MobileState {
            return &self.ms;
        }

        pub fn actionSurface(self: *@This()) *a11y.ActionSurface {
            return &self.surface;
        }

        pub fn applyStep(self: *@This(), _: ExplorerStep) void {
            self.step_count += 1;
            if (self.step_count == 1) {
                // Step 1 triggers safe_area_clearance.
                const bad_sa = [_]a11y.ActionItem{
                    a11y.ActionItem.initWithCaps(10, "Btn", a11y.ActionItem.DEFAULT_UI_BUTTON_CAPS, true, .{ 16, 4, 120, 44 }),
                };
                self.surface.publish(&bad_sa);
            } else if (self.step_count >= 2) {
                // Step 2 fixes safe area and triggers action_inbox_drop.
                const ok_items = [_]a11y.ActionItem{
                    a11y.ActionItem.initWithCaps(10, "Btn", a11y.ActionItem.DEFAULT_UI_BUTTON_CAPS, true, .{ 16, 120, 120, 44 }),
                };
                self.surface.publish(&ok_items);
            }
        }

        pub fn renderFrame(self: *@This()) FrameView {
            return .{
                .instances = &.{},
                .clear_color = .{ 0.05, 0.05, 0.07, 1.0 },
                .inbox_dropped_count = if (self.step_count >= 2) 1 else 0,
            };
        }
    };

    var app: DualFailApp = .{};
    app.reset();
    const steps = [_]ExplorerStep{
        .{ .kind = .tick },
        .{ .kind = .tick },
    };
    // Because step 1 fails with safe_area_clearance before step 2 reaches action_inbox_drop,
    // evalCandidate targeting action_inbox_drop MUST return null.
    try std.testing.expect(evalCandidate(DualFailApp, &app, &steps, &DEFAULT_PROFILES, .{}, .action_inbox_drop) == null);
}

test "ui_explorer: all four harvested OS reality fixtures pass zero-violation invariant sweeps" {
    var atlas = try std.testing.allocator.create(atlas_mod.GlyphAtlas);
    defer std.testing.allocator.destroy(atlas);
    atlas.initInPlace();
    var app = TestMobileApp.init(atlas);

    const fixtures = [_]mobile_trace.RealityFixtureId{
        .iphone_se_keyboard_spring,
        .iphone_pro_dynamic_island_rotate,
        .ipad_split_view_ime,
        .android_gesture_nav_foldable,
    };
    for (fixtures) |fid| {
        const rep = try replayRealityFixture(TestMobileApp, &app, fid, .{});
        try std.testing.expect(rep.ok());
    }
}

test "ui_explorer: harvested iPhone SE keyboard spring fixture catches injected keyboard occlusion" {
    var atlas = try std.testing.allocator.create(atlas_mod.GlyphAtlas);
    defer std.testing.allocator.destroy(atlas);
    atlas.initInPlace();
    var app = TestMobileApp.init(atlas);
    app.inject_keyboard_occlusion = true;

    const rep = try replayRealityFixture(TestMobileApp, &app, .iphone_se_keyboard_spring, .{});
    try std.testing.expect(!rep.ok());
    try std.testing.expect(rep.keyboard_occlusion_violations > 0);
}

test "WidthSweep reproduces the first hinge collision in a fixed toolbar" {
    const Toolbar = struct {
        fn verify(vp: viewport.ViewportMetrics) !void {
            const button = a11y.ActionItem.init(1, "Save", true, .{ (vp.width_dp - 44) / 2, 24, 44, 44 });
            const overlap = kit.intersectRects(button.rect, vp.hinge_rect);
            if (overlap[2] > 0 and overlap[3] > 0) return error.ButtonOnHinge;
        }
    };
    const flat = try viewport.ViewportMetrics.desktop(360, 640, 2);
    var book = flat;
    book.fold_posture = .book;
    book.hinge_rect = .{ 184, 0, 12, 640 };
    book.keyboard_inset = 200;
    book.font_scale = 1.5;
    book.safe_area.top = 20.5;
    const profiles = [_]viewport.ViewportMetrics{ flat, book };

    for (0..2) |_| {
        var sweep = try WidthSweep.init(320, 328, &profiles);
        var checked: usize = 0;
        while (try sweep.next()) |case| {
            try std.testing.expectEqual(checked / 9, case.profile_index);
            var expected = profiles[case.profile_index];
            expected.width_dp = @floatFromInt(320 + checked % 9);
            try std.testing.expectEqualDeep(expected, case.viewport);
            Toolbar.verify(case.viewport) catch |err| {
                try std.testing.expectEqual(error.ButtonOnHinge, err);
                try std.testing.expectEqual(1, case.profile_index);
                try std.testing.expectEqual(325, case.viewport.width_dp);
                break;
            };
            checked += 1;
        } else return error.MissedCollision;
        try std.testing.expectEqual(14, checked);
    }
}

test "WidthSweep includes both limits and rejects invalid ranges and profiles" {
    const vp = try viewport.ViewportMetrics.desktop(320, 640, 1);
    const profiles: [MAX_PROFILES + 1]viewport.ViewportMetrics = @splat(vp);
    try std.testing.expectError(error.InvalidProfileCount, WidthSweep.init(1, 1, &.{}));
    try std.testing.expectError(error.InvalidProfileCount, WidthSweep.init(1, 1, &profiles));
    try std.testing.expectError(error.InvalidWidthRange, WidthSweep.init(0, 1, &.{vp}));
    try std.testing.expectError(error.InvalidWidthRange, WidthSweep.init(2, 1, &.{vp}));
    try std.testing.expectError(error.InvalidWidthRange, WidthSweep.init(1, viewport.max_dimension + 1, &.{vp}));

    const max = viewport.max_dimension;
    var single = try WidthSweep.init(max, max, profiles[0..MAX_PROFILES]);
    for (0..MAX_PROFILES) |i| {
        const case = (try single.next()).?;
        try std.testing.expectEqual(i, case.profile_index);
        try std.testing.expectEqual(max, case.viewport.width_dp);
    }
    try std.testing.expect(try single.next() == null);

    var bad = vp;
    bad.font_scale = std.math.nan(f32);
    var invalid = try WidthSweep.init(1, 1, &.{ vp, bad });
    try std.testing.expectEqual(1, (try invalid.next()).?.viewport.width_dp);
    try std.testing.expectError(error.InvalidScale, invalid.next());
    try std.testing.expectEqual(1, invalid.profile_index);

    bad = vp;
    bad.width_dp = std.math.nan(f32);
    var original = try WidthSweep.init(320, 320, &.{bad});
    try std.testing.expectError(error.InvalidViewport, original.next());

    var inset = vp;
    inset.safe_area.left = 100;
    var narrow = try WidthSweep.init(100, 320, &.{inset});
    try std.testing.expectError(error.InvalidInsets, narrow.next());
    try std.testing.expectEqual(100, narrow.width);
    try std.testing.expectError(error.InvalidInsets, narrow.next());
}
