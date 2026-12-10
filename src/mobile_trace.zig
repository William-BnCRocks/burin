const std = @import("std");
const assert = std.debug.assert;
const protocol = @import("protocol.zig");
const transport = @import("transport.zig");
const mobile = @import("mobile.zig");
const a11y = @import("a11y.zig");

pub const sinebar_contract = .{
    .pure_freestanding = true,
    .zero_alloc_step = true,
    .deterministic_replay = true,
};

pub const KBD_EVENT_TAG: u32 = 0x4B42_4400; // "KBD\0"
pub const LIFECYCLE_EVENT_TAG: u32 = 0x4C43_5943; // "LCYC"
pub const RESIZE_EVENT_TAG: u32 = 0x4D52_535A; // "MRSZ"
pub const SAFE_AREA_EVENT_TAG: u32 = 0x4D53_4146; // "MSAF"
pub const TOUCH_EVENT_TAG: u32 = 0x4D54_4348; // "MTCH"
pub const PINCH_EVENT_TAG: u32 = 0x4D50_4E43; // "MPNC"
pub const PAN_EVENT_TAG: u32 = 0x4D50_414E; // "MPAN"
pub const IME_PREEDIT_EVENT_TAG: u32 = 0x4D49_4D50; // "MIMP"
pub const IME_COMMIT_EVENT_TAG: u32 = 0x4D49_4D43; // "MIMC"

pub const MAX_TRACE_TEXT_BYTES: usize = 51;

pub const TraceError = error{
    InvalidCommand,
    InvalidAlignment,
    LogFull,
    BufferTooSmall,
    InvalidFixture,
};

pub const RealityFixtureId = enum(u8) {
    iphone_se_keyboard_spring = 0,
    iphone_pro_dynamic_island_rotate = 1,
    ipad_split_view_ime = 2,
    android_gesture_nav_foldable = 3,

    pub fn name(self: RealityFixtureId) []const u8 {
        return switch (self) {
            .iphone_se_keyboard_spring => "iphone_se_keyboard_spring",
            .iphone_pro_dynamic_island_rotate => "iphone_pro_dynamic_island_rotate",
            .ipad_split_view_ime => "ipad_split_view_ime",
            .android_gesture_nav_foldable => "android_gesture_nav_foldable",
        };
    }

    pub fn fromU8(raw: u8) ?RealityFixtureId {
        return std.enums.fromInt(RealityFixtureId, raw);
    }
};

pub const MobileTraceEvent = union(enum) {
    resize: struct {
        width: u32,
        height: u32,
        scale_factor: f32,
        orientation: u8,
    },
    safe_area: struct {
        insets: mobile.SafeAreaInsets,
        orientation: u8,
        scale_factor: f32,
    },
    keyboard: struct {
        bottom_inset_pt: f32,
        visible: bool,
    },
    touch: mobile.TouchPoint,
    pinch: mobile.PinchGesture,
    pan: mobile.PanGesture,
    ime_preedit: struct {
        cursor_byte_offset: u32,
        len: u8,
        bytes: [MAX_TRACE_TEXT_BYTES]u8,

        pub fn slice(self: *const @This()) []const u8 {
            return self.bytes[0..@min(@as(usize, self.len), MAX_TRACE_TEXT_BYTES)];
        }
    },
    ime_commit: struct {
        len: u8,
        bytes: [MAX_TRACE_TEXT_BYTES]u8,

        pub fn slice(self: *const @This()) []const u8 {
            return self.bytes[0..@min(@as(usize, self.len), MAX_TRACE_TEXT_BYTES)];
        }
    },
    lifecycle: u8,
    tick: u64,
    invoke: struct {
        node_id: u32,
        action: protocol.ActionKind,
        value_i32: i32 = 0,
    },

    pub fn toCommand(self: MobileTraceEvent, seq: u32) TraceError!protocol.Command {
        var cmd: protocol.Command = switch (self) {
            .resize => |r| blk: {
                if (r.width == 0 or r.height == 0 or r.width > mobile.max_dimension or r.height > mobile.max_dimension) {
                    return error.InvalidCommand;
                }
                if (!std.math.isFinite(r.scale_factor) or r.scale_factor < mobile.min_scale_factor or r.scale_factor > mobile.max_scale_factor) {
                    return error.InvalidCommand;
                }
                if (r.orientation > @backingInt(mobile.ScreenOrientation.portrait_upside_down)) {
                    return error.InvalidCommand;
                }
                var text: [MAX_TRACE_TEXT_BYTES]u8 = @splat(0);
                std.mem.writeInt(u32, text[0..4], r.width, .little);
                std.mem.writeInt(u32, text[4..8], r.height, .little);
                break :blk .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.forward_input), .seq = seq },
                    .payload = .{ .forward_input = .{
                        .surface_id = 0,
                        .input_kind = @backingInt(protocol.InputKind.pointer_move),
                        .button_or_mods = r.orientation,
                        .x = @floatFromInt(r.width),
                        .y = @floatFromInt(r.height),
                        .delta_x = r.scale_factor,
                        .key_code = RESIZE_EVENT_TAG,
                        .text_len = 8,
                        .text = text,
                    } },
                };
            },
            .safe_area => |s| blk: {
                if (!s.insets.isValid()) return error.InvalidCommand;
                if (!std.math.isFinite(s.scale_factor) or s.scale_factor < mobile.min_scale_factor or s.scale_factor > mobile.max_scale_factor) {
                    return error.InvalidCommand;
                }
                if (s.orientation > @backingInt(mobile.ScreenOrientation.portrait_upside_down)) {
                    return error.InvalidCommand;
                }
                var text: [MAX_TRACE_TEXT_BYTES]u8 = @splat(0);
                std.mem.writeInt(u32, text[0..4], @bitCast(s.scale_factor), .little);
                break :blk .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.forward_input), .seq = seq },
                    .payload = .{ .forward_input = .{
                        .surface_id = 0,
                        .input_kind = @backingInt(protocol.InputKind.pointer_move),
                        .button_or_mods = s.orientation,
                        .x = s.insets.top,
                        .y = s.insets.right,
                        .delta_x = s.insets.bottom,
                        .delta_y = s.insets.left,
                        .key_code = SAFE_AREA_EVENT_TAG,
                        .text_len = 4,
                        .text = text,
                    } },
                };
            },
            .keyboard => |k| blk: {
                if (!std.math.isFinite(k.bottom_inset_pt) or k.bottom_inset_pt < 0.0) {
                    return error.InvalidCommand;
                }
                const inset = if (k.visible) k.bottom_inset_pt else 0.0;
                break :blk .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.forward_input), .seq = seq },
                    .payload = .{ .forward_input = .{
                        .surface_id = 0,
                        .input_kind = @backingInt(protocol.InputKind.text),
                        .button_or_mods = if (k.visible) 1 else 0,
                        .delta_y = inset,
                        .key_code = KBD_EVENT_TAG,
                    } },
                };
            },
            .touch => |t| blk: {
                if (t.phase > @backingInt(mobile.TouchPhase.cancelled)) return error.InvalidCommand;
                if (t.is_primary > 1) return error.InvalidCommand;
                if (!std.math.isFinite(t.logical_x) or !std.math.isFinite(t.logical_y) or
                    !std.math.isFinite(t.pressure) or t.pressure < 0.0 or t.pressure > 1.0 or
                    !std.math.isFinite(t.radius_px) or t.radius_px < 0.0)
                {
                    return error.InvalidCommand;
                }
                var text: [51]u8 = @splat(0);
                std.mem.writeInt(u32, text[0..4], t.surface_id, .little);
                text[4] = t.is_primary;
                break :blk .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.forward_input), .seq = seq },
                    .payload = .{ .forward_input = .{
                        .surface_id = t.touch_id,
                        .input_kind = @backingInt(protocol.InputKind.pointer_down),
                        .button_or_mods = t.phase,
                        .x = t.logical_x,
                        .y = t.logical_y,
                        .delta_x = t.pressure,
                        .delta_y = t.radius_px,
                        .key_code = TOUCH_EVENT_TAG,
                        .text_len = 5,
                        .text = text,
                    } },
                };
            },
            .pinch => |p| blk: {
                if (p.phase > @backingInt(mobile.GesturePhase.cancelled)) return error.InvalidCommand;
                if (!std.math.isFinite(p.focal_x) or !std.math.isFinite(p.focal_y) or
                    !std.math.isFinite(p.scale) or !std.math.isFinite(p.velocity) or p.scale <= 0.0)
                {
                    return error.InvalidCommand;
                }
                break :blk .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.forward_input), .seq = seq },
                    .payload = .{ .forward_input = .{
                        .surface_id = 0,
                        .input_kind = @backingInt(protocol.InputKind.scroll),
                        .button_or_mods = p.phase,
                        .x = p.focal_x,
                        .y = p.focal_y,
                        .delta_x = p.scale,
                        .delta_y = p.velocity,
                        .key_code = PINCH_EVENT_TAG,
                    } },
                };
            },
            .pan => |p| blk: {
                if (p.phase > @backingInt(mobile.GesturePhase.cancelled)) return error.InvalidCommand;
                if (p.finger_count == 0 or p.finger_count > mobile.max_touch_points) return error.InvalidCommand;
                if (!std.math.isFinite(p.translation_x) or !std.math.isFinite(p.translation_y) or
                    !std.math.isFinite(p.velocity_x) or !std.math.isFinite(p.velocity_y))
                {
                    return error.InvalidCommand;
                }
                break :blk .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.forward_input), .seq = seq },
                    .payload = .{ .forward_input = .{
                        .surface_id = p.finger_count,
                        .input_kind = @backingInt(protocol.InputKind.scroll),
                        .button_or_mods = p.phase,
                        .x = p.translation_x,
                        .y = p.translation_y,
                        .delta_x = p.velocity_x,
                        .delta_y = p.velocity_y,
                        .key_code = PAN_EVENT_TAG,
                    } },
                };
            },
            .ime_preedit => |p| blk: {
                if (p.len > MAX_TRACE_TEXT_BYTES) return error.InvalidCommand;
                var text: [MAX_TRACE_TEXT_BYTES]u8 = @splat(0);
                if (p.len > 0) @memcpy(text[0..p.len], p.bytes[0..p.len]);
                break :blk .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.forward_input), .seq = seq },
                    .payload = .{ .forward_input = .{
                        .surface_id = p.cursor_byte_offset,
                        .input_kind = @backingInt(protocol.InputKind.text),
                        .key_code = IME_PREEDIT_EVENT_TAG,
                        .text_len = p.len,
                        .text = text,
                    } },
                };
            },
            .ime_commit => |c| blk: {
                if (c.len > MAX_TRACE_TEXT_BYTES) return error.InvalidCommand;
                var text: [MAX_TRACE_TEXT_BYTES]u8 = @splat(0);
                if (c.len > 0) @memcpy(text[0..c.len], c.bytes[0..c.len]);
                break :blk .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.forward_input), .seq = seq },
                    .payload = .{ .forward_input = .{
                        .surface_id = 0,
                        .input_kind = @backingInt(protocol.InputKind.text),
                        .key_code = IME_COMMIT_EVENT_TAG,
                        .text_len = c.len,
                        .text = text,
                    } },
                };
            },
            .lifecycle => |lc| blk: {
                if (lc > @backingInt(mobile.LifecycleState.terminated)) return error.InvalidCommand;
                break :blk .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.forward_input), .seq = seq },
                    .payload = .{ .forward_input = .{
                        .surface_id = 0,
                        .input_kind = @backingInt(protocol.InputKind.key_down),
                        .button_or_mods = lc,
                        .key_code = LIFECYCLE_EVENT_TAG,
                    } },
                };
            },
            .tick => |dt_ns| .{
                .header = .{ .opcode = @backingInt(protocol.Opcode.commit_frame), .seq = seq },
                .payload = .{ .commit = .{ .dt_ns = dt_ns } },
            },
            .invoke => |inv| .{
                .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = seq },
                .payload = .{ .invoke_node = .{
                    .node_id = inv.node_id,
                    .action = @backingInt(inv.action),
                    .value_i32 = inv.value_i32,
                } },
            },
        };
        cmd.finalize();
        return cmd;
    }

    pub fn fromCommand(cmd: *const protocol.Command) ?MobileTraceEvent {
        const opcode = cmd.verify() catch return null;
        return switch (opcode) {
            .commit_frame => .{ .tick = cmd.payload.commit.dt_ns },
            .invoke_node => blk: {
                const inv = cmd.payload.invoke_node;
                const kind = std.enums.fromInt(protocol.ActionKind, inv.action) orelse return null;
                break :blk .{ .invoke = .{
                    .node_id = inv.node_id,
                    .action = kind,
                    .value_i32 = inv.value_i32,
                } };
            },
            .forward_input => blk: {
                const fi = cmd.payload.forward_input;
                switch (fi.key_code) {
                    RESIZE_EVENT_TAG => {
                        if (fi.text_len < 8) return null;
                        const w = std.mem.readInt(u32, fi.text[0..4], .little);
                        const h = std.mem.readInt(u32, fi.text[4..8], .little);
                        if (w == 0 or h == 0 or w > mobile.max_dimension or h > mobile.max_dimension) return null;
                        if (!std.math.isFinite(fi.delta_x) or fi.delta_x < mobile.min_scale_factor or fi.delta_x > mobile.max_scale_factor) return null;
                        if (fi.button_or_mods > @backingInt(mobile.ScreenOrientation.portrait_upside_down)) return null;
                        break :blk .{ .resize = .{
                            .width = w,
                            .height = h,
                            .scale_factor = fi.delta_x,
                            .orientation = fi.button_or_mods,
                        } };
                    },
                    SAFE_AREA_EVENT_TAG => {
                        if (fi.text_len < 4) return null;
                        const insets: mobile.SafeAreaInsets = .{
                            .top = fi.x,
                            .right = fi.y,
                            .bottom = fi.delta_x,
                            .left = fi.delta_y,
                        };
                        if (!insets.isValid()) return null;
                        const scale_bits = std.mem.readInt(u32, fi.text[0..4], .little);
                        const scale_factor: f32 = @bitCast(scale_bits);
                        if (!std.math.isFinite(scale_factor) or scale_factor < mobile.min_scale_factor or scale_factor > mobile.max_scale_factor) return null;
                        if (fi.button_or_mods > @backingInt(mobile.ScreenOrientation.portrait_upside_down)) return null;
                        break :blk .{ .safe_area = .{
                            .insets = insets,
                            .orientation = fi.button_or_mods,
                            .scale_factor = scale_factor,
                        } };
                    },
                    KBD_EVENT_TAG => {
                        if (!std.math.isFinite(fi.delta_y) or fi.delta_y < 0.0) return null;
                        break :blk .{ .keyboard = .{
                            .bottom_inset_pt = fi.delta_y,
                            .visible = fi.button_or_mods != 0,
                        } };
                    },
                    TOUCH_EVENT_TAG => {
                        if (fi.button_or_mods > @backingInt(mobile.TouchPhase.cancelled)) return null;
                        if (!std.math.isFinite(fi.x) or !std.math.isFinite(fi.y) or
                            !std.math.isFinite(fi.delta_x) or fi.delta_x < 0.0 or fi.delta_x > 1.0 or
                            !std.math.isFinite(fi.delta_y) or fi.delta_y < 0.0) return null;
                        const surface_id: u32 = if (fi.text_len >= 4)
                            std.mem.readInt(u32, fi.text[0..4], .little)
                        else
                            0;
                        const is_primary: u8 = if (fi.text_len >= 5) fi.text[4] else 0;
                        if (is_primary > 1) return null;
                        break :blk .{ .touch = .{
                            .touch_id = fi.surface_id,
                            .surface_id = surface_id,
                            .phase = fi.button_or_mods,
                            .is_primary = is_primary,
                            .logical_x = fi.x,
                            .logical_y = fi.y,
                            .pressure = fi.delta_x,
                            .radius_px = fi.delta_y,
                        } };
                    },
                    PINCH_EVENT_TAG => {
                        if (fi.button_or_mods > @backingInt(mobile.GesturePhase.cancelled)) return null;
                        if (!std.math.isFinite(fi.x) or !std.math.isFinite(fi.y) or
                            !std.math.isFinite(fi.delta_x) or !std.math.isFinite(fi.delta_y) or fi.delta_x <= 0.0) return null;
                        break :blk .{ .pinch = .{
                            .phase = fi.button_or_mods,
                            .focal_x = fi.x,
                            .focal_y = fi.y,
                            .scale = fi.delta_x,
                            .velocity = fi.delta_y,
                        } };
                    },
                    PAN_EVENT_TAG => {
                        if (fi.button_or_mods > @backingInt(mobile.GesturePhase.cancelled)) return null;
                        if (fi.surface_id == 0 or fi.surface_id > mobile.max_touch_points) return null;
                        if (!std.math.isFinite(fi.x) or !std.math.isFinite(fi.y) or
                            !std.math.isFinite(fi.delta_x) or !std.math.isFinite(fi.delta_y)) return null;
                        break :blk .{ .pan = .{
                            .phase = fi.button_or_mods,
                            .finger_count = @intCast(fi.surface_id),
                            .translation_x = fi.x,
                            .translation_y = fi.y,
                            .velocity_x = fi.delta_x,
                            .velocity_y = fi.delta_y,
                        } };
                    },
                    IME_PREEDIT_EVENT_TAG => {
                        if (fi.text_len > MAX_TRACE_TEXT_BYTES) return null;
                        var bytes: [MAX_TRACE_TEXT_BYTES]u8 = @splat(0);
                        if (fi.text_len > 0) @memcpy(bytes[0..fi.text_len], fi.text[0..fi.text_len]);
                        break :blk .{ .ime_preedit = .{
                            .cursor_byte_offset = fi.surface_id,
                            .len = fi.text_len,
                            .bytes = bytes,
                        } };
                    },
                    IME_COMMIT_EVENT_TAG => {
                        if (fi.text_len > MAX_TRACE_TEXT_BYTES) return null;
                        var bytes: [MAX_TRACE_TEXT_BYTES]u8 = @splat(0);
                        if (fi.text_len > 0) @memcpy(bytes[0..fi.text_len], fi.text[0..fi.text_len]);
                        break :blk .{ .ime_commit = .{
                            .len = fi.text_len,
                            .bytes = bytes,
                        } };
                    },
                    LIFECYCLE_EVENT_TAG => {
                        if (fi.button_or_mods > @backingInt(mobile.LifecycleState.terminated)) return null;
                        break :blk .{ .lifecycle = fi.button_or_mods };
                    },
                    else => break :blk null,
                }
            },
            else => null,
        };
    }
};

pub const ReplaySummary = struct {
    commands_applied: u32 = 0,
    frames_ticked: u32 = 0,
    state_hash: u64 = 0,
};

pub const MobileTraceRecorder = struct {
    log: transport.CommandLog = .{},
    next_seq: u32 = 1,

    pub fn reset(self: *MobileTraceRecorder) void {
        self.log.reset();
        self.next_seq = 1;
    }

    pub fn assertInvariants(self: *const MobileTraceRecorder) void {
        assert(self.log.count <= transport.MAX_RECORDED_COMMANDS);
        assert(self.next_seq >= 1);
    }

    pub fn record(self: *MobileTraceRecorder, ev: MobileTraceEvent) TraceError!void {
        const cmd = try ev.toCommand(self.next_seq);
        self.log.record(cmd) catch return error.LogFull;
        self.next_seq +%= 1;
        if (self.next_seq == 0) self.next_seq = 1;
    }

    pub fn recordResize(self: *MobileTraceRecorder, width: u32, height: u32, scale_factor: f32, orientation: u8) TraceError!void {
        return self.record(.{ .resize = .{
            .width = width,
            .height = height,
            .scale_factor = scale_factor,
            .orientation = orientation,
        } });
    }

    pub fn recordSafeArea(self: *MobileTraceRecorder, insets: mobile.SafeAreaInsets, orientation: u8, scale_factor: f32) TraceError!void {
        return self.record(.{ .safe_area = .{
            .insets = insets,
            .orientation = orientation,
            .scale_factor = scale_factor,
        } });
    }

    pub fn recordKeyboard(self: *MobileTraceRecorder, bottom_inset_pt: f32, visible: bool) TraceError!void {
        return self.record(.{ .keyboard = .{
            .bottom_inset_pt = bottom_inset_pt,
            .visible = visible,
        } });
    }

    pub fn recordTouch(self: *MobileTraceRecorder, touch: mobile.TouchPoint) TraceError!void {
        return self.record(.{ .touch = touch });
    }

    pub fn recordPinch(self: *MobileTraceRecorder, pinch: mobile.PinchGesture) TraceError!void {
        return self.record(.{ .pinch = pinch });
    }

    pub fn recordPan(self: *MobileTraceRecorder, pan: mobile.PanGesture) TraceError!void {
        return self.record(.{ .pan = pan });
    }

    pub fn recordLifecycle(self: *MobileTraceRecorder, state: u8) TraceError!void {
        return self.record(.{ .lifecycle = state });
    }

    pub fn recordTick(self: *MobileTraceRecorder, dt_ns: u64) TraceError!void {
        return self.record(.{ .tick = dt_ns });
    }

    pub fn encodeBytes(self: *const MobileTraceRecorder, out_buf: []u8) TraceError![]const u8 {
        return self.log.encodeStream(out_buf) catch return error.BufferTooSmall;
    }
};

pub fn applyEventToMobileState(ms: *mobile.MobileState, ev: MobileTraceEvent) bool {
    return switch (ev) {
        .resize => |r| ms.resize(r.width, r.height, r.scale_factor, r.orientation),
        .safe_area => |s| ms.setSafeAreaInsets(s.insets, s.orientation, s.scale_factor),
        .keyboard => |k| ms.setKeyboardInset(k.bottom_inset_pt, k.visible),
        .touch => |t| ms.injectTouch(t),
        .pinch => |p| ms.injectPinch(p),
        .pan => |p| ms.injectPan(p),
        .ime_preedit => |p| ms.setImePreedit(p.slice(), p.cursor_byte_offset),
        .ime_commit => |c| ms.commitIme(c.slice()),
        .lifecycle => |lc| ms.setLifecycle(lc),
        .tick, .invoke => true,
    };
}

fn initStagedMobileState(ms: *const mobile.MobileState) mobile.MobileState {
    var staged = mobile.MobileState.init(ms.width, ms.height, ms.scale_factor) orelse ms.*;
    staged.surface_id = ms.surface_id;
    staged.text_measurer = ms.text_measurer;
    return staged;
}

/// Replays a 128-byte `transport.CommandLog` atomically into `MobileState` from a clean
/// deterministic baseline (preserving `surface_id` and `text_measurer`) and returns `stateHash64()`.
pub fn replayIntoMobileState(ms: *mobile.MobileState, log: *const transport.CommandLog) TraceError!ReplaySummary {
    var staged = initStagedMobileState(ms);
    var summary: ReplaySummary = .{};
    for (log.slice()) |*cmd| {
        const ev = MobileTraceEvent.fromCommand(cmd) orelse return error.InvalidCommand;
        if (!applyEventToMobileState(&staged, ev)) return error.InvalidCommand;
        summary.commands_applied += 1;
        if (ev == .tick) summary.frames_ticked += 1;
    }
    ms.* = staged;
    summary.state_hash = ms.stateHash64();
    return summary;
}

/// Decodes and replays a raw 128-byte-aligned `CommandLog` wire buffer atomically into `MobileState`
/// with zero heap allocation; on any checksum or payload error, `ms` is left untouched.
pub fn replayBytesIntoMobileState(ms: *mobile.MobileState, wire_bytes: []const u8) TraceError!ReplaySummary {
    if (wire_bytes.len % @sizeOf(protocol.Command) != 0) return error.InvalidAlignment;
    var staged = initStagedMobileState(ms);
    var summary: ReplaySummary = .{};
    var offset: usize = 0;
    while (offset < wire_bytes.len) : (offset += @sizeOf(protocol.Command)) {
        const frame: *const [128]u8 = @ptrCast(wire_bytes[offset..][0..128]);
        const cmd = protocol.Command.fromBytes(frame) catch return error.InvalidCommand;
        const ev = MobileTraceEvent.fromCommand(&cmd) orelse return error.InvalidCommand;
        if (!applyEventToMobileState(&staged, ev)) return error.InvalidCommand;
        summary.commands_applied += 1;
        if (ev == .tick) summary.frames_ticked += 1;
    }
    ms.* = staged;
    summary.state_hash = ms.stateHash64();
    return summary;
}

/// Replays a `CommandLog` atomically into `MobileState` and dispatches `.invoke` commands
/// into `ActionSurface` + `ActionInbox` after pre-validating all commands in the log.
pub fn replayWithActionSurface(
    ms: *mobile.MobileState,
    surface: *a11y.ActionSurface,
    inbox: anytype,
    log: *const transport.CommandLog,
) TraceError!ReplaySummary {
    var staged = initStagedMobileState(ms);
    var summary: ReplaySummary = .{};
    for (log.slice()) |*cmd| {
        const ev = MobileTraceEvent.fromCommand(cmd) orelse return error.InvalidCommand;
        if (ev != .invoke) {
            if (!applyEventToMobileState(&staged, ev)) return error.InvalidCommand;
        }
        summary.commands_applied += 1;
        if (ev == .tick) summary.frames_ticked += 1;
    }
    ms.* = staged;
    for (log.slice()) |*cmd| {
        const ev = MobileTraceEvent.fromCommand(cmd) orelse unreachable;
        if (ev == .invoke) {
            const inv = ev.invoke;
            switch (inv.action) {
                .click, .toggle => {
                    _ = surface.invokeById(inv.node_id, .uia_invoke, inbox) catch {};
                },
                .focus => {
                    if (inv.node_id != 0) {
                        surface.focusById(inv.node_id) catch {};
                    } else if (inv.value_i32 >= 0) {
                        _ = surface.navigate(.next);
                    } else {
                        _ = surface.navigate(.prev);
                    }
                },
                .set_value, .scroll => {},
            }
        }
    }
    summary.state_hash = ms.stateHash64();
    return summary;
}

/// Streams a harvested OS reality fixture directly into a caller-supplied sink
/// (`fn emit(*Sink, MobileTraceEvent) TraceError!void`) with zero stack-allocated `CommandLog`.
pub fn emitRealityFixture(id: RealityFixtureId, sink: anytype) TraceError!u32 {
    const frame_dt_ns: u64 = 16_666_667;
    var count: u32 = 0;

    const push = struct {
        fn send(s: @TypeOf(sink), c: *u32, ev: MobileTraceEvent) TraceError!void {
            try s.emit(ev);
            c.* += 1;
        }
    }.send;

    switch (id) {
        .iphone_se_keyboard_spring => {
            try push(sink, &count, .{ .resize = .{ .width = 375, .height = 667, .scale_factor = 2.0, .orientation = @backingInt(mobile.ScreenOrientation.portrait) } });
            try push(sink, &count, .{ .safe_area = .{ .insets = .{ .top = 20, .right = 0, .bottom = 0, .left = 0 }, .orientation = @backingInt(mobile.ScreenOrientation.portrait), .scale_factor = 2.0 } });
            try push(sink, &count, .{ .tick = frame_dt_ns });

            try push(sink, &count, .{ .touch = .{ .touch_id = 1, .surface_id = 1, .phase = @backingInt(mobile.TouchPhase.began), .is_primary = 1, .logical_x = 180.0, .logical_y = 420.0, .pressure = 0.5, .radius_px = 12.0 } });
            try push(sink, &count, .{ .tick = frame_dt_ns });
            try push(sink, &count, .{ .touch = .{ .touch_id = 1, .surface_id = 1, .phase = @backingInt(mobile.TouchPhase.ended), .is_primary = 1, .logical_x = 180.0, .logical_y = 420.0, .pressure = 0.0, .radius_px = 12.0 } });

            const kbd_curve = [_]f32{ 38.0, 96.0, 148.0, 184.0, 205.0, 214.0, 216.0 };
            for (kbd_curve) |inset| {
                try push(sink, &count, .{ .keyboard = .{ .bottom_inset_pt = inset, .visible = true } });
                try push(sink, &count, .{ .tick = frame_dt_ns });
            }

            const dismiss_curve = [_]f32{ 162.0, 94.0, 32.0, 0.0 };
            for (dismiss_curve) |inset| {
                try push(sink, &count, .{ .keyboard = .{ .bottom_inset_pt = inset, .visible = inset > 0.0 } });
                try push(sink, &count, .{ .tick = frame_dt_ns });
            }
        },
        .iphone_pro_dynamic_island_rotate => {
            try push(sink, &count, .{ .resize = .{ .width = 393, .height = 852, .scale_factor = 3.0, .orientation = @backingInt(mobile.ScreenOrientation.portrait) } });
            try push(sink, &count, .{ .safe_area = .{ .insets = .{ .top = 59, .right = 0, .bottom = 34, .left = 0 }, .orientation = @backingInt(mobile.ScreenOrientation.portrait), .scale_factor = 3.0 } });
            try push(sink, &count, .{ .tick = frame_dt_ns });

            const kbd_curve = [_]f32{ 64.0, 152.0, 232.0, 290.0, 322.0, 336.0 };
            for (kbd_curve) |inset| {
                try push(sink, &count, .{ .keyboard = .{ .bottom_inset_pt = inset, .visible = true } });
                try push(sink, &count, .{ .tick = frame_dt_ns });
            }

            try push(sink, &count, .{ .keyboard = .{ .bottom_inset_pt = 0.0, .visible = false } });
            try push(sink, &count, .{ .resize = .{ .width = 852, .height = 393, .scale_factor = 3.0, .orientation = @backingInt(mobile.ScreenOrientation.landscape_left) } });
            try push(sink, &count, .{ .safe_area = .{ .insets = .{ .top = 0, .right = 59, .bottom = 21, .left = 59 }, .orientation = @backingInt(mobile.ScreenOrientation.landscape_left), .scale_factor = 3.0 } });
            try push(sink, &count, .{ .tick = frame_dt_ns });

            try push(sink, &count, .{ .pinch = .{ .phase = @backingInt(mobile.GesturePhase.began), .focal_x = 426.0, .focal_y = 196.0, .scale = 1.0, .velocity = 0.0 } });
            try push(sink, &count, .{ .pinch = .{ .phase = @backingInt(mobile.GesturePhase.changed), .focal_x = 426.0, .focal_y = 196.0, .scale = 1.35, .velocity = 0.8 } });
            try push(sink, &count, .{ .pinch = .{ .phase = @backingInt(mobile.GesturePhase.ended), .focal_x = 426.0, .focal_y = 196.0, .scale = 1.35, .velocity = 0.0 } });
            try push(sink, &count, .{ .pan = .{ .phase = @backingInt(mobile.GesturePhase.began), .finger_count = 1, .translation_x = 0.0, .translation_y = 0.0, .velocity_x = 0.0, .velocity_y = 0.0 } });
            try push(sink, &count, .{ .pan = .{ .phase = @backingInt(mobile.GesturePhase.ended), .finger_count = 1, .translation_x = -48.0, .translation_y = 12.0, .velocity_x = -240.0, .velocity_y = 40.0 } });
            try push(sink, &count, .{ .tick = frame_dt_ns });
        },
        .ipad_split_view_ime => {
            try push(sink, &count, .{ .resize = .{ .width = 507, .height = 1024, .scale_factor = 2.0, .orientation = @backingInt(mobile.ScreenOrientation.portrait) } });
            try push(sink, &count, .{ .safe_area = .{ .insets = .{ .top = 24, .right = 0, .bottom = 20, .left = 0 }, .orientation = @backingInt(mobile.ScreenOrientation.portrait), .scale_factor = 2.0 } });
            try push(sink, &count, .{ .tick = frame_dt_ns });

            const ime_curve = [_]f32{ 88.0, 198.0, 274.0, 313.0 };
            for (ime_curve) |inset| {
                try push(sink, &count, .{ .keyboard = .{ .bottom_inset_pt = inset, .visible = true } });
                try push(sink, &count, .{ .tick = frame_dt_ns });
            }

            try push(sink, &count, .{ .resize = .{ .width = 320, .height = 1024, .scale_factor = 2.0, .orientation = @backingInt(mobile.ScreenOrientation.portrait) } });
            try push(sink, &count, .{ .safe_area = .{ .insets = .{ .top = 24, .right = 0, .bottom = 20, .left = 0 }, .orientation = @backingInt(mobile.ScreenOrientation.portrait), .scale_factor = 2.0 } });
            try push(sink, &count, .{ .tick = frame_dt_ns });
            try push(sink, &count, .{ .keyboard = .{ .bottom_inset_pt = 0.0, .visible = false } });
            try push(sink, &count, .{ .tick = frame_dt_ns });
        },
        .android_gesture_nav_foldable => {
            try push(sink, &count, .{ .resize = .{ .width = 412, .height = 915, .scale_factor = 2.625, .orientation = @backingInt(mobile.ScreenOrientation.portrait) } });
            try push(sink, &count, .{ .safe_area = .{ .insets = .{ .top = 36, .right = 0, .bottom = 24, .left = 0 }, .orientation = @backingInt(mobile.ScreenOrientation.portrait), .scale_factor = 2.625 } });
            try push(sink, &count, .{ .tick = frame_dt_ns });

            const ime_curve = [_]f32{ 54.0, 136.0, 218.0, 276.0, 312.0 };
            for (ime_curve) |inset| {
                try push(sink, &count, .{ .keyboard = .{ .bottom_inset_pt = inset, .visible = true } });
                try push(sink, &count, .{ .tick = frame_dt_ns });
            }

            try push(sink, &count, .{ .resize = .{ .width = 717, .height = 841, .scale_factor = 2.625, .orientation = @backingInt(mobile.ScreenOrientation.portrait) } });
            try push(sink, &count, .{ .safe_area = .{ .insets = .{ .top = 28, .right = 0, .bottom = 24, .left = 0 }, .orientation = @backingInt(mobile.ScreenOrientation.portrait), .scale_factor = 2.625 } });
            try push(sink, &count, .{ .keyboard = .{ .bottom_inset_pt = 0.0, .visible = false } });
            try push(sink, &count, .{ .tick = frame_dt_ns });

            try push(sink, &count, .{ .lifecycle = @backingInt(mobile.LifecycleState.background) });
            try push(sink, &count, .{ .tick = frame_dt_ns });
            try push(sink, &count, .{ .lifecycle = @backingInt(mobile.LifecycleState.foreground) });
            try push(sink, &count, .{ .tick = frame_dt_ns });
        },
    }

    return count;
}

/// Builds a compact, deterministic OS reality trace fixture directly into `out_log`
/// with zero temporary `CommandLog` stack copies.
pub fn buildRealityFixture(id: RealityFixtureId, out_log: *transport.CommandLog) TraceError!u32 {
    out_log.reset();
    const LogSink = struct {
        log: *transport.CommandLog,
        seq: u32 = 1,
        pub fn emit(self: *@This(), ev: MobileTraceEvent) TraceError!void {
            const cmd = try ev.toCommand(self.seq);
            self.log.record(cmd) catch return error.LogFull;
            self.seq +%= 1;
            if (self.seq == 0) self.seq = 1;
        }
    };
    var sink: LogSink = .{ .log = out_log };
    return emitRealityFixture(id, &sink);
}

/// Encodes a harvested OS reality fixture directly into a 128-byte-aligned wire buffer
/// without materializing a 256 KiB `CommandLog` on the stack.
pub fn encodeRealityFixtureBytes(id: RealityFixtureId, out_buf: []u8) TraceError![]const u8 {
    const WireSink = struct {
        buf: []u8,
        offset: usize = 0,
        seq: u32 = 1,
        pub fn emit(self: *@This(), ev: MobileTraceEvent) TraceError!void {
            if (self.offset + @sizeOf(protocol.Command) > self.buf.len) return error.BufferTooSmall;
            const cmd = try ev.toCommand(self.seq);
            const wire = cmd.toBytes();
            @memcpy(self.buf[self.offset..][0..@sizeOf(protocol.Command)], &wire);
            self.offset += @sizeOf(protocol.Command);
            self.seq +%= 1;
            if (self.seq == 0) self.seq = 1;
        }
    };
    var sink: WireSink = .{ .buf = out_buf };
    _ = try emitRealityFixture(id, &sink);
    return out_buf[0..sink.offset];
}

// ============================================================================
// Unit Tests
// ============================================================================

test "mobile_trace: lossless 128-byte CommandLog round-trip for all event kinds" {
    var rec: MobileTraceRecorder = .{};
    try rec.recordResize(393, 852, 3.0, @backingInt(mobile.ScreenOrientation.portrait));
    try rec.recordSafeArea(.{ .top = 59, .right = 0, .bottom = 34, .left = 0 }, @backingInt(mobile.ScreenOrientation.portrait), 3.0);
    try rec.recordKeyboard(336.0, true);
    try rec.recordTouch(.{ .touch_id = 7, .phase = @backingInt(mobile.TouchPhase.began), .logical_x = 120.5, .logical_y = 410.25, .pressure = 0.75 });
    try rec.recordTouch(.{ .touch_id = 7, .phase = @backingInt(mobile.TouchPhase.ended), .logical_x = 120.5, .logical_y = 410.25, .pressure = 0.0 });
    try rec.recordPinch(.{ .phase = @backingInt(mobile.GesturePhase.changed), .focal_x = 196.0, .focal_y = 426.0, .scale = 1.5, .velocity = 0.25 });
    try rec.recordPan(.{ .phase = @backingInt(mobile.GesturePhase.changed), .finger_count = 2, .translation_x = -24.0, .translation_y = 18.0, .velocity_x = -100.0, .velocity_y = 60.0 });
    try rec.recordLifecycle(@backingInt(mobile.LifecycleState.terminated));
    try rec.recordLifecycle(@backingInt(mobile.LifecycleState.foreground));
    try rec.recordTick(16_666_667);
    rec.assertInvariants();

    var wire_buf: [16 * 128]u8 = undefined;
    const wire = try rec.encodeBytes(&wire_buf);
    try std.testing.expectEqual(@as(usize, 10 * 128), wire.len);

    var ms_a = mobile.MobileState.init(393, 852, 3.0).?;
    var ms_b = mobile.MobileState.init(393, 852, 3.0).?;
    const sum_a = try replayIntoMobileState(&ms_a, &rec.log);
    const sum_b = try replayBytesIntoMobileState(&ms_b, wire);

    try std.testing.expectEqual(@as(u32, 10), sum_a.commands_applied);
    try std.testing.expectEqual(@as(u32, 1), sum_a.frames_ticked);
    try std.testing.expectEqual(sum_a.commands_applied, sum_b.commands_applied);
    try std.testing.expectEqual(sum_a.frames_ticked, sum_b.frames_ticked);
    try std.testing.expectEqual(sum_a.state_hash, sum_b.state_hash);
    try std.testing.expectEqual(@as(f32, 336.0), ms_b.keyboard_inset_bottom);
    try std.testing.expect(ms_b.keyboard_visible);
}

test "mobile_trace: rejects corrupted checksums and unaligned wire buffers" {
    var wire_buf: [64 * 128]u8 = undefined;
    const wire = try encodeRealityFixtureBytes(.iphone_se_keyboard_spring, &wire_buf);
    try std.testing.expect(wire.len >= 128);

    // Unaligned slice rejected
    var ms = mobile.MobileState.init(375, 667, 2.0).?;
    try std.testing.expectError(error.InvalidAlignment, replayBytesIntoMobileState(&ms, wire[0 .. wire.len - 1]));

    // Corrupted byte fails checksum verification
    var bad_buf: [64 * 128]u8 = undefined;
    @memcpy(bad_buf[0..wire.len], wire);
    bad_buf[20] ^= 0xFF;
    try std.testing.expectError(error.InvalidCommand, replayBytesIntoMobileState(&ms, bad_buf[0..wire.len]));
}

test "mobile_trace: all four OS reality fixtures replay deterministically with identical hashes" {
    const fixtures = [_]RealityFixtureId{
        .iphone_se_keyboard_spring,
        .iphone_pro_dynamic_island_rotate,
        .ipad_split_view_ime,
        .android_gesture_nav_foldable,
    };

    var wire_buf: [128 * 128]u8 = undefined;
    for (fixtures) |fid| {
        var log: transport.CommandLog = .{};
        const count = try buildRealityFixture(fid, &log);
        try std.testing.expect(count >= 10);

        const wire = try encodeRealityFixtureBytes(fid, &wire_buf);
        try std.testing.expectEqual(@as(usize, count) * 128, wire.len);

        var ms_log = mobile.MobileState.init(390, 844, 3.0).?;
        var ms_wire = mobile.MobileState.init(390, 844, 3.0).?;
        const s1 = try replayIntoMobileState(&ms_log, &log);
        const s2 = try replayBytesIntoMobileState(&ms_wire, wire);
        try std.testing.expectEqual(s1.commands_applied, s2.commands_applied);
        try std.testing.expectEqual(s1.frames_ticked, s2.frames_ticked);
        try std.testing.expectEqual(s1.state_hash, s2.state_hash);
        try std.testing.expect(s1.state_hash != 0);
    }
}

test "mobile_trace: replayWithActionSurface, portrait_upside_down, and touch pressure bounds" {
    var rec: MobileTraceRecorder = .{};
    try rec.recordResize(393, 852, 3.0, @backingInt(mobile.ScreenOrientation.portrait_upside_down));
    try rec.recordSafeArea(.{ .top = 34, .right = 0, .bottom = 59, .left = 0 }, @backingInt(mobile.ScreenOrientation.portrait_upside_down), 3.0);
    try rec.recordTouch(.{
        .touch_id = 3,
        .surface_id = 2,
        .phase = @backingInt(mobile.TouchPhase.began),
        .is_primary = 1,
        .logical_x = 100.0,
        .logical_y = 200.0,
        .pressure = 0.85,
        .radius_px = 16.0,
    });
    try rec.record(.{ .invoke = .{ .node_id = 101, .action = .focus } });
    try rec.record(.{ .invoke = .{ .node_id = 101, .action = .click } });
    try rec.record(.{ .invoke = .{ .node_id = 0, .action = .focus, .value_i32 = 1 } });

    // Out-of-range touch pressure is rejected at encode time.
    try std.testing.expectError(error.InvalidCommand, rec.recordTouch(.{
        .touch_id = 4,
        .phase = @backingInt(mobile.TouchPhase.began),
        .logical_x = 10.0,
        .logical_y = 20.0,
        .pressure = 1.5,
    }));

    var ms = mobile.MobileState.init(393, 852, 3.0).?;
    var surface: a11y.ActionSurface = undefined;
    surface.initInPlace(1);
    const items = [_]a11y.ActionItem{
        a11y.ActionItem.initWithCaps(101, "Save", a11y.ActionItem.DEFAULT_UI_BUTTON_CAPS, true, .{ 16, 100, 120, 44 }),
        a11y.ActionItem.initWithCaps(102, "Cancel", a11y.ActionItem.DEFAULT_UI_BUTTON_CAPS, true, .{ 16, 160, 120, 44 }),
    };
    surface.publish(&items);
    var inbox: a11y.ActionInbox(8) = .{};

    const summary = try replayWithActionSurface(&ms, &surface, &inbox, &rec.log);
    try std.testing.expectEqual(@as(u32, 6), summary.commands_applied);
    try std.testing.expectEqual(@as(u8, @backingInt(mobile.ScreenOrientation.portrait_upside_down)), ms.orientation);
    try std.testing.expectEqual(@as(u32, 102), surface.focused_action_id);
    const ev = inbox.popValidated(&surface) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 101), ev.action_id);
}
