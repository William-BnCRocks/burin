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

fn isSupportedInvokeAction(action: protocol.ActionKind) bool {
    return switch (action) {
        .click, .toggle, .focus => true,
        .set_value, .scroll => false,
    };
}

fn isValidImePreedit(utf8: []const u8, cursor_byte_offset: u32) bool {
    if (utf8.len > MAX_TRACE_TEXT_BYTES) return false;
    if (cursor_byte_offset > utf8.len) return false;
    if (!std.unicode.utf8ValidateSlice(utf8)) return false;
    if (cursor_byte_offset < utf8.len and (utf8[cursor_byte_offset] & 0xC0) == 0x80) return false;
    return true;
}

fn isValidImeCommit(utf8: []const u8) bool {
    if (utf8.len == 0 or utf8.len > MAX_TRACE_TEXT_BYTES) return false;
    return std.unicode.utf8ValidateSlice(utf8);
}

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
                break :blk .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.forward_input), .seq = seq },
                    .payload = .{ .forward_input = .{
                        .surface_id = 0,
                        .input_kind = @backingInt(protocol.InputKind.text),
                        .button_or_mods = if (k.visible) 1 else 0,
                        .delta_y = k.bottom_inset_pt,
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
                var text: [MAX_TRACE_TEXT_BYTES]u8 = @splat(0);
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
                        .surface_id = p.surface_id,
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
                if (p.finger_count > mobile.max_touch_points) return error.InvalidCommand;
                if (p.finger_count == 0 and
                    p.phase != @backingInt(mobile.GesturePhase.ended) and
                    p.phase != @backingInt(mobile.GesturePhase.cancelled))
                {
                    return error.InvalidCommand;
                }
                if (!std.math.isFinite(p.translation_x) or !std.math.isFinite(p.translation_y) or
                    !std.math.isFinite(p.velocity_x) or !std.math.isFinite(p.velocity_y))
                {
                    return error.InvalidCommand;
                }
                var text: [MAX_TRACE_TEXT_BYTES]u8 = @splat(0);
                text[0] = p.finger_count;
                break :blk .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.forward_input), .seq = seq },
                    .payload = .{ .forward_input = .{
                        .surface_id = p.surface_id,
                        .input_kind = @backingInt(protocol.InputKind.scroll),
                        .button_or_mods = p.phase,
                        .x = p.translation_x,
                        .y = p.translation_y,
                        .delta_x = p.velocity_x,
                        .delta_y = p.velocity_y,
                        .key_code = PAN_EVENT_TAG,
                        .text_len = 1,
                        .text = text,
                    } },
                };
            },
            .ime_preedit => |p| blk: {
                if (p.len > MAX_TRACE_TEXT_BYTES) return error.InvalidCommand;
                if (!isValidImePreedit(p.bytes[0..p.len], p.cursor_byte_offset)) {
                    return error.InvalidCommand;
                }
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
                if (!isValidImeCommit(c.bytes[0..c.len])) {
                    return error.InvalidCommand;
                }
                var text: [MAX_TRACE_TEXT_BYTES]u8 = @splat(0);
                @memcpy(text[0..c.len], c.bytes[0..c.len]);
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
            .invoke => |inv| blk: {
                if (!isSupportedInvokeAction(inv.action)) return error.InvalidCommand;
                break :blk .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = seq },
                    .payload = .{ .invoke_node = .{
                        .node_id = inv.node_id,
                        .action = @backingInt(inv.action),
                        .value_i32 = inv.value_i32,
                    } },
                };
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
                if (!isSupportedInvokeAction(kind)) return null;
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
                        if (fi.text_len < 5) return null;
                        if (fi.button_or_mods > @backingInt(mobile.TouchPhase.cancelled)) return null;
                        if (!std.math.isFinite(fi.x) or !std.math.isFinite(fi.y) or
                            !std.math.isFinite(fi.delta_x) or fi.delta_x < 0.0 or fi.delta_x > 1.0 or
                            !std.math.isFinite(fi.delta_y) or fi.delta_y < 0.0) return null;
                        const surface_id = std.mem.readInt(u32, fi.text[0..4], .little);
                        const is_primary = fi.text[4];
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
                            .surface_id = fi.surface_id,
                            .phase = fi.button_or_mods,
                            .focal_x = fi.x,
                            .focal_y = fi.y,
                            .scale = fi.delta_x,
                            .velocity = fi.delta_y,
                        } };
                    },
                    PAN_EVENT_TAG => {
                        if (fi.text_len < 1) return null;
                        if (fi.button_or_mods > @backingInt(mobile.GesturePhase.cancelled)) return null;
                        const finger_count = fi.text[0];
                        if (finger_count > mobile.max_touch_points) return null;
                        if (finger_count == 0 and fi.button_or_mods != @backingInt(mobile.GesturePhase.ended) and fi.button_or_mods != @backingInt(mobile.GesturePhase.cancelled)) return null;
                        if (!std.math.isFinite(fi.x) or !std.math.isFinite(fi.y) or
                            !std.math.isFinite(fi.delta_x) or !std.math.isFinite(fi.delta_y)) return null;
                        break :blk .{ .pan = .{
                            .surface_id = fi.surface_id,
                            .phase = fi.button_or_mods,
                            .finger_count = finger_count,
                            .translation_x = fi.x,
                            .translation_y = fi.y,
                            .velocity_x = fi.delta_x,
                            .velocity_y = fi.delta_y,
                        } };
                    },
                    IME_PREEDIT_EVENT_TAG => {
                        if (fi.text_len > MAX_TRACE_TEXT_BYTES) return null;
                        if (!isValidImePreedit(fi.text[0..fi.text_len], fi.surface_id)) return null;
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
                        if (!isValidImeCommit(fi.text[0..fi.text_len])) return null;
                        var bytes: [MAX_TRACE_TEXT_BYTES]u8 = @splat(0);
                        @memcpy(bytes[0..fi.text_len], fi.text[0..fi.text_len]);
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
    actions_applied: u32 = 0,
    actions_failed: u32 = 0,
    state_hash: u64 = 0,
};

pub const MobileTraceRecorder = struct {
    log: transport.CommandLog = .{},
    next_seq: u32 = 1,

    pub fn initInPlace(self: *MobileTraceRecorder) void {
        self.log.reset();
        self.next_seq = 1;
    }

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
        .tick => true,
        .invoke => false,
    };
}

pub fn initStagedMobileState(ms: *const mobile.MobileState) mobile.MobileState {
    var staged = mobile.MobileState.init(ms.width, ms.height, ms.scale_factor) orelse ms.*;
    staged.surface_id = ms.surface_id;
    staged.text_measurer = ms.text_measurer;
    return staged;
}

pub const ImePolicy = enum { state_only, host_queue, host_callback };

/// Validates a 128-byte-framed log under the same strict queue limit as state-only replay.
pub fn validateWireBytes(ms: *const mobile.MobileState, wire_bytes: []const u8) TraceError!u32 {
    return validateWireBytesWithImePolicy(ms, wire_bytes, .state_only);
}

/// Validate all events on one clean baseline, including stateful checks across IME commits.
pub fn validateWireBytesWithImePolicy(ms: *const mobile.MobileState, wire_bytes: []const u8, ime_policy: ImePolicy) TraceError!u32 {
    var staged = initStagedMobileState(ms);
    _ = try stageWireBytes(&staged, wire_bytes, ime_policy);
    return @intCast(wire_bytes.len / @sizeOf(protocol.Command));
}

fn stageWireBytes(staged: *mobile.MobileState, wire_bytes: []const u8, ime_policy: ImePolicy) TraceError!ReplaySummary {
    const frame_size = @sizeOf(protocol.Command);
    if (wire_bytes.len % frame_size != 0) return error.InvalidAlignment;
    if (wire_bytes.len / frame_size > transport.MAX_RECORDED_COMMANDS) return error.LogFull;

    var summary: ReplaySummary = .{};
    var offset: usize = 0;
    while (offset < wire_bytes.len) : (offset += frame_size) {
        const cmd = std.mem.bytesToValue(protocol.Command, wire_bytes[offset..][0..frame_size]);
        const ev = MobileTraceEvent.fromCommand(&cmd) orelse return error.InvalidCommand;
        if (ev == .invoke) continue;
        if (ev == .ime_commit and ime_policy == .host_queue) {
            // Hosts evict up to one commit's worth of complete UTF-8 code points.
            // If rounding down leaves too little space, they drain the remainder.
            const len = ev.ime_commit.len;
            const free = mobile.max_ime_bytes - staged.ime_committed_len;
            if (len > free) {
                var discard: [MAX_TRACE_TEXT_BYTES]u8 = undefined;
                const drained = staged.consumeCommittedIme(discard[0..len]);
                if (drained < len - free) _ = staged.consumeCommittedIme(null);
            }
        }
        if (!applyEventToMobileState(staged, ev)) return error.InvalidCommand;
        if (ev == .ime_commit and ime_policy == .host_callback) {
            _ = staged.consumeCommittedIme(null);
        }
        summary.commands_applied += 1;
        if (ev == .tick) summary.frames_ticked += 1;
    }
    return summary;
}

/// Replays a 128-byte `transport.CommandLog` atomically into `MobileState` from a clean
/// deterministic baseline (preserving `surface_id` and `text_measurer`) and returns `stateHash64()`.
/// An empty log (`count == 0`) is a no-op that preserves `ms` unchanged.
/// `.invoke` commands are validated but not applied or counted in `commands_applied` for state-only replay.
pub fn replayIntoMobileState(ms: *mobile.MobileState, log: *const transport.CommandLog) TraceError!ReplaySummary {
    if (log.count == 0) {
        return .{ .state_hash = ms.stateHash64() };
    }
    var staged = initStagedMobileState(ms);
    var summary: ReplaySummary = .{};
    for (log.slice()) |*cmd| {
        const ev = MobileTraceEvent.fromCommand(cmd) orelse return error.InvalidCommand;
        if (ev == .invoke) continue;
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
/// An empty buffer (`wire_bytes.len == 0`) is a no-op that preserves `ms` unchanged.
pub fn replayBytesIntoMobileState(ms: *mobile.MobileState, wire_bytes: []const u8) TraceError!ReplaySummary {
    if (wire_bytes.len == 0) return .{ .state_hash = ms.stateHash64() };
    var staged = initStagedMobileState(ms);
    var summary = try stageWireBytes(&staged, wire_bytes, .state_only);
    ms.* = staged;
    summary.state_hash = ms.stateHash64();
    return summary;
}

/// Replays a `CommandLog` atomically into `MobileState` and dispatches `.invoke` commands
/// into `ActionSurface` + `ActionInbox` after pre-validating all commands in the log.
/// An empty log (`count == 0`) is a no-op that preserves `ms` and `surface` unchanged.
/// Action dispatch outcomes are reported in `summary.actions_applied` and `summary.actions_failed`.
pub fn replayWithActionSurface(
    ms: *mobile.MobileState,
    surface: *a11y.ActionSurface,
    inbox: anytype,
    log: *const transport.CommandLog,
) TraceError!ReplaySummary {
    if (log.count == 0) {
        return .{ .state_hash = ms.stateHash64() };
    }
    var staged = initStagedMobileState(ms);
    var summary: ReplaySummary = .{};
    for (log.slice()) |*cmd| {
        const ev = MobileTraceEvent.fromCommand(cmd) orelse return error.InvalidCommand;
        if (ev != .invoke) {
            if (!applyEventToMobileState(&staged, ev)) return error.InvalidCommand;
            summary.commands_applied += 1;
            if (ev == .tick) summary.frames_ticked += 1;
        }
    }
    ms.* = staged;
    for (log.slice()) |*cmd| {
        const ev = MobileTraceEvent.fromCommand(cmd) orelse unreachable;
        if (ev == .invoke) {
            const inv = ev.invoke;
            const ok: bool = switch (inv.action) {
                .click, .toggle => blk: {
                    _ = surface.invokeById(inv.node_id, .uia_invoke, inbox) catch break :blk false;
                    break :blk true;
                },
                .focus => blk: {
                    if (inv.node_id != 0) {
                        surface.focusById(inv.node_id) catch break :blk false;
                        break :blk true;
                    }
                    break :blk (if (inv.value_i32 >= 0) surface.navigate(.next) else surface.navigate(.prev)) != 0;
                },
                .set_value, .scroll => unreachable,
            };
            if (ok) {
                summary.actions_applied += 1;
                summary.commands_applied += 1;
            } else {
                summary.actions_failed += 1;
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

            // Concurrent 2-finger multitouch + overlapping pinch and pan gestures.
            try push(sink, &count, .{ .touch = .{ .touch_id = 1, .surface_id = 1, .phase = @backingInt(mobile.TouchPhase.began), .is_primary = 1, .logical_x = 380.0, .logical_y = 196.0, .pressure = 0.6, .radius_px = 14.0 } });
            try push(sink, &count, .{ .touch = .{ .touch_id = 2, .surface_id = 1, .phase = @backingInt(mobile.TouchPhase.began), .is_primary = 0, .logical_x = 472.0, .logical_y = 196.0, .pressure = 0.5, .radius_px = 14.0 } });
            try push(sink, &count, .{ .pinch = .{ .surface_id = 1, .phase = @backingInt(mobile.GesturePhase.began), .focal_x = 426.0, .focal_y = 196.0, .scale = 1.0, .velocity = 0.0 } });
            try push(sink, &count, .{ .pan = .{ .surface_id = 1, .phase = @backingInt(mobile.GesturePhase.began), .finger_count = 2, .translation_x = 0.0, .translation_y = 0.0, .velocity_x = 0.0, .velocity_y = 0.0 } });
            try push(sink, &count, .{ .pinch = .{ .surface_id = 1, .phase = @backingInt(mobile.GesturePhase.changed), .focal_x = 426.0, .focal_y = 196.0, .scale = 1.35, .velocity = 0.8 } });
            try push(sink, &count, .{ .pan = .{ .surface_id = 1, .phase = @backingInt(mobile.GesturePhase.changed), .finger_count = 2, .translation_x = -24.0, .translation_y = 6.0, .velocity_x = -120.0, .velocity_y = 20.0 } });
            try push(sink, &count, .{ .tick = frame_dt_ns });
            try push(sink, &count, .{ .pinch = .{ .surface_id = 1, .phase = @backingInt(mobile.GesturePhase.ended), .focal_x = 426.0, .focal_y = 196.0, .scale = 1.35, .velocity = 0.0 } });
            try push(sink, &count, .{ .pan = .{ .surface_id = 1, .phase = @backingInt(mobile.GesturePhase.ended), .finger_count = 2, .translation_x = -48.0, .translation_y = 12.0, .velocity_x = -240.0, .velocity_y = 40.0 } });
            try push(sink, &count, .{ .touch = .{ .touch_id = 2, .surface_id = 1, .phase = @backingInt(mobile.TouchPhase.ended), .is_primary = 0, .logical_x = 490.0, .logical_y = 196.0, .pressure = 0.0, .radius_px = 14.0 } });
            try push(sink, &count, .{ .touch = .{ .touch_id = 1, .surface_id = 1, .phase = @backingInt(mobile.TouchPhase.ended), .is_primary = 1, .logical_x = 362.0, .logical_y = 196.0, .pressure = 0.0, .radius_px = 14.0 } });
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
            try push(sink, &count, .{ .lifecycle = @backingInt(mobile.LifecycleState.low_memory) });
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
    const rec = try std.testing.allocator.create(MobileTraceRecorder);
    defer std.testing.allocator.destroy(rec);
    rec.initInPlace();

    try rec.recordResize(393, 852, 3.0, @backingInt(mobile.ScreenOrientation.portrait));
    try rec.recordSafeArea(.{ .top = 59, .right = 0, .bottom = 34, .left = 0 }, @backingInt(mobile.ScreenOrientation.portrait), 3.0);
    try rec.recordKeyboard(336.0, true);
    try rec.recordTouch(.{ .touch_id = 7, .phase = @backingInt(mobile.TouchPhase.began), .logical_x = 120.5, .logical_y = 410.25, .pressure = 0.75 });
    try rec.recordTouch(.{ .touch_id = 7, .phase = @backingInt(mobile.TouchPhase.ended), .logical_x = 120.5, .logical_y = 410.25, .pressure = 0.0 });
    try rec.recordPinch(.{ .surface_id = 7, .phase = @backingInt(mobile.GesturePhase.changed), .focal_x = 196.0, .focal_y = 426.0, .scale = 1.5, .velocity = 0.25 });
    try rec.recordPan(.{ .surface_id = 9, .phase = @backingInt(mobile.GesturePhase.changed), .finger_count = 2, .translation_x = -24.0, .translation_y = 18.0, .velocity_x = -100.0, .velocity_y = 60.0 });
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
    try std.testing.expectEqual(@as(u32, 7), ms_b.last_pinch.surface_id);
    try std.testing.expectEqual(@as(u32, 9), ms_b.last_pan.surface_id);
    try std.testing.expectEqual(@as(u8, 2), ms_b.last_pan.finger_count);
}

test "mobile_trace: pinch/pan surface_id, hidden keyboard inset, 0-finger cancel, and IME validation" {
    // Pinch & pan preserve both surface_id == 0 and non-default surface_id, and 0-finger pan cancel.
    const pinch_zero = MobileTraceEvent{ .pinch = .{ .surface_id = 0, .phase = @backingInt(mobile.GesturePhase.began), .focal_x = 10.0, .focal_y = 20.0, .scale = 1.0, .velocity = 0.0 } };
    const pinch_cmd = try pinch_zero.toCommand(1);
    const pinch_dec = MobileTraceEvent.fromCommand(&pinch_cmd).?;
    try std.testing.expectEqual(@as(u32, 0), pinch_dec.pinch.surface_id);

    const pan_cancel = MobileTraceEvent{ .pan = .{ .surface_id = 42, .phase = @backingInt(mobile.GesturePhase.cancelled), .finger_count = 0, .translation_x = 0.0, .translation_y = 0.0, .velocity_x = 0.0, .velocity_y = 0.0 } };
    const pan_cmd = try pan_cancel.toCommand(2);
    const pan_dec = MobileTraceEvent.fromCommand(&pan_cmd).?;
    try std.testing.expectEqual(@as(u32, 42), pan_dec.pan.surface_id);
    try std.testing.expectEqual(@as(u8, 0), pan_dec.pan.finger_count);

    const pan_ended = MobileTraceEvent{ .pan = .{ .surface_id = 42, .phase = @backingInt(mobile.GesturePhase.ended), .finger_count = 0, .translation_x = 0.0, .translation_y = 0.0, .velocity_x = 0.0, .velocity_y = 0.0 } };
    const pan_end_cmd = try pan_ended.toCommand(2);
    const pan_end_dec = MobileTraceEvent.fromCommand(&pan_end_cmd).?;
    try std.testing.expectEqual(@as(u32, 42), pan_end_dec.pan.surface_id);
    try std.testing.expectEqual(@as(u8, 0), pan_end_dec.pan.finger_count);
    try std.testing.expectEqual(@backingInt(mobile.GesturePhase.ended), pan_end_dec.pan.phase);

    // 0-finger active pan is still rejected.
    const bad_pan = MobileTraceEvent{ .pan = .{ .surface_id = 1, .phase = @backingInt(mobile.GesturePhase.changed), .finger_count = 0, .translation_x = 1.0, .translation_y = 1.0, .velocity_x = 0.0, .velocity_y = 0.0 } };
    try std.testing.expectError(error.InvalidCommand, bad_pan.toCommand(3));

    // Hidden keyboard preserves bottom_inset_pt unchanged.
    const kbd_hidden = MobileTraceEvent{ .keyboard = .{ .bottom_inset_pt = 216.0, .visible = false } };
    const kbd_cmd = try kbd_hidden.toCommand(4);
    const kbd_dec = MobileTraceEvent.fromCommand(&kbd_cmd).?;
    try std.testing.expect(!kbd_dec.keyboard.visible);
    try std.testing.expectEqual(@as(f32, 216.0), kbd_dec.keyboard.bottom_inset_pt);

    // Empty preedit is valid; invalid UTF-8, mid-codepoint cursor, and empty commit are rejected.
    const empty_preedit = MobileTraceEvent{ .ime_preedit = .{ .cursor_byte_offset = 0, .len = 0, .bytes = @splat(0) } };
    const ep_cmd = try empty_preedit.toCommand(5);
    try std.testing.expectEqual(@as(u8, 0), MobileTraceEvent.fromCommand(&ep_cmd).?.ime_preedit.len);

    var bad_utf8: [MAX_TRACE_TEXT_BYTES]u8 = @splat(0);
    bad_utf8[0] = 0xFF;
    try std.testing.expectError(error.InvalidCommand, (MobileTraceEvent{ .ime_preedit = .{ .cursor_byte_offset = 0, .len = 1, .bytes = bad_utf8 } }).toCommand(6));
    try std.testing.expectError(error.InvalidCommand, (MobileTraceEvent{ .ime_commit = .{ .len = 0, .bytes = @splat(0) } }).toCommand(7));
    try std.testing.expectError(error.InvalidCommand, (MobileTraceEvent{ .ime_commit = .{ .len = 1, .bytes = bad_utf8 } }).toCommand(8));

    var multibyte: [MAX_TRACE_TEXT_BYTES]u8 = @splat(0);
    const euro = "€"; // 3 UTF-8 bytes
    @memcpy(multibyte[0..euro.len], euro);
    try std.testing.expectError(error.InvalidCommand, (MobileTraceEvent{ .ime_preedit = .{ .cursor_byte_offset = 1, .len = 3, .bytes = multibyte } }).toCommand(9));
    try std.testing.expectError(error.InvalidCommand, (MobileTraceEvent{ .ime_preedit = .{ .cursor_byte_offset = 4, .len = 3, .bytes = multibyte } }).toCommand(10));
    const ok_preedit = try (MobileTraceEvent{ .ime_preedit = .{ .cursor_byte_offset = 3, .len = 3, .bytes = multibyte } }).toCommand(11);
    try std.testing.expectEqual(@as(u32, 3), MobileTraceEvent.fromCommand(&ok_preedit).?.ime_preedit.cursor_byte_offset);

    // Truncated touch metadata (< 5 bytes) is rejected on decode.
    var bad_touch_cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.forward_input), .seq = 12 },
        .payload = .{ .forward_input = .{
            .surface_id = 1,
            .input_kind = @backingInt(protocol.InputKind.pointer_down),
            .button_or_mods = 0,
            .x = 10.0,
            .y = 20.0,
            .delta_x = 0.5,
            .delta_y = 10.0,
            .key_code = TOUCH_EVENT_TAG,
            .text_len = 4,
            .text = @splat(0),
        } },
    };
    bad_touch_cmd.finalize();
    try std.testing.expectEqual(@as(?MobileTraceEvent, null), MobileTraceEvent.fromCommand(&bad_touch_cmd));
}

test "mobile_trace: raw queue overflow is atomic and host preflight respects UTF-8 boundaries" {
    var chunk = MobileTraceEvent{ .ime_commit = .{ .len = MAX_TRACE_TEXT_BYTES, .bytes = @splat('x') } };
    @memcpy(chunk.ime_commit.bytes[0..3], "日");
    const pair = MobileTraceEvent{ .ime_commit = .{ .len = 2, .bytes = @splat('a') } };
    const tail = MobileTraceEvent{ .ime_commit = .{ .len = 1, .bytes = @splat('b') } };
    var frames: [12][128]u8 = undefined;
    for (frames[0..10], 1..) |*frame, seq| frame.* = (try chunk.toCommand(@intCast(seq))).toBytes();
    frames[10] = (try pair.toCommand(11)).toBytes();
    frames[11] = (try tail.toCommand(12)).toBytes();
    const wire = std.mem.asBytes(&frames);

    var ms = mobile.MobileState.init(390, 844, 3.0).?;
    const full = wire[0 .. 11 * 128];
    try std.testing.expectEqual(11, try validateWireBytes(&ms, full));
    _ = try replayBytesIntoMobileState(&ms, full);
    try std.testing.expectEqual(mobile.max_ime_bytes, ms.ime_committed_len);
    try std.testing.expect(ms.setImePreedit("x", 1));
    const before = ms.stateHash64();
    try std.testing.expectError(error.InvalidCommand, validateWireBytes(&ms, wire));
    try std.testing.expectError(error.InvalidCommand, replayBytesIntoMobileState(&ms, wire));
    try std.testing.expectEqual(before, ms.stateHash64());

    // The first code point cannot fit the one-byte eviction budget, so the host drains all.
    var staged = initStagedMobileState(&ms);
    _ = try stageWireBytes(&staged, wire, .host_queue);
    try std.testing.expectEqualStrings("b", staged.imeCommittedSlice());
    try std.testing.expectEqual(frames.len + 1, staged.event_count);
    staged = initStagedMobileState(&ms);
    _ = try stageWireBytes(&staged, wire, .host_callback);
    try std.testing.expectEqual(0, staged.ime_committed_len);
    try std.testing.expectEqual(2 * frames.len, staged.event_count);

    // With one byte free, a three-byte commit evicts the complete leading character.
    frames[10] = (try tail.toCommand(11)).toBytes();
    chunk.ime_commit.len = 3;
    frames[11] = (try chunk.toCommand(12)).toBytes();
    staged = initStagedMobileState(&ms);
    _ = try stageWireBytes(&staged, wire, .host_queue);
    try std.testing.expectEqual(511, staged.ime_committed_len);
    try std.testing.expectEqualStrings("xxx", staged.imeCommittedSlice()[0..3]);
    try std.testing.expectEqualStrings("b日", staged.imeCommittedSlice()[507..]);
}

test "mobile_trace: 0-frame replay preserves existing state and rejects oversized buffers" {
    var ms = mobile.MobileState.init(375, 667, 2.0).?;
    try std.testing.expect(ms.setKeyboardInset(216.0, true));
    const before_hash = ms.stateHash64();

    const empty_log = try std.testing.allocator.create(transport.CommandLog);
    defer std.testing.allocator.destroy(empty_log);
    empty_log.reset();

    const s_log = try replayIntoMobileState(&ms, empty_log);
    try std.testing.expectEqual(@as(u32, 0), s_log.commands_applied);
    try std.testing.expectEqual(before_hash, s_log.state_hash);
    try std.testing.expect(ms.keyboard_visible);

    const s_wire = try replayBytesIntoMobileState(&ms, &.{});
    try std.testing.expectEqual(@as(u32, 0), s_wire.commands_applied);
    try std.testing.expectEqual(before_hash, s_wire.state_hash);
    try std.testing.expectEqual(@as(f32, 216.0), ms.keyboard_inset_bottom);

    var surface: a11y.ActionSurface = undefined;
    surface.initInPlace(1);
    var inbox: a11y.ActionInbox(4) = .{};
    const s_a11y = try replayWithActionSurface(&ms, &surface, &inbox, empty_log);
    try std.testing.expectEqual(@as(u32, 0), s_a11y.commands_applied);
    try std.testing.expectEqual(before_hash, s_a11y.state_hash);

    // Wire buffer exceeding MAX_RECORDED_COMMANDS returns LogFull without mutating ms.
    const oversized_len = (transport.MAX_RECORDED_COMMANDS + 1) * @sizeOf(protocol.Command);
    const oversized = try std.testing.allocator.alloc(u8, oversized_len);
    defer std.testing.allocator.free(oversized);
    @memset(oversized, 0);
    try std.testing.expectError(error.LogFull, replayBytesIntoMobileState(&ms, oversized));
    try std.testing.expectEqual(before_hash, ms.stateHash64());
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

test "mobile_trace: all four OS reality fixtures replay deterministically with intermediate invariants" {
    const fixtures = [_]RealityFixtureId{
        .iphone_se_keyboard_spring,
        .iphone_pro_dynamic_island_rotate,
        .ipad_split_view_ime,
        .android_gesture_nav_foldable,
    };

    const log = try std.testing.allocator.create(transport.CommandLog);
    defer std.testing.allocator.destroy(log);

    var wire_buf: [128 * 128]u8 = undefined;
    for (fixtures) |fid| {
        const count = try buildRealityFixture(fid, log);
        try std.testing.expect(count >= 10);

        const wire = try encodeRealityFixtureBytes(fid, &wire_buf);
        try std.testing.expectEqual(@as(usize, count) * 128, wire.len);

        var ms_log = mobile.MobileState.init(390, 844, 3.0).?;
        var ms_wire = mobile.MobileState.init(390, 844, 3.0).?;
        const s1 = try replayIntoMobileState(&ms_log, log);
        const s2 = try replayBytesIntoMobileState(&ms_wire, wire);
        try std.testing.expectEqual(s1.commands_applied, s2.commands_applied);
        try std.testing.expectEqual(s1.frames_ticked, s2.frames_ticked);
        try std.testing.expectEqual(s1.state_hash, s2.state_hash);
        try std.testing.expect(s1.state_hash != 0);
    }

    // Verify intermediate overlapping 2-touch + pinch + pan state in iphone_pro_dynamic_island_rotate.
    const OverlapSink = struct {
        ms: mobile.MobileState,
        saw_overlap: bool = false,
        pub fn emit(self: *@This(), ev: MobileTraceEvent) TraceError!void {
            if (!applyEventToMobileState(&self.ms, ev)) return error.InvalidCommand;
            if (self.ms.active_touch_count == 2 and self.ms.pinch_active and self.ms.pan_active) {
                self.saw_overlap = true;
            }
        }
    };
    var overlap_sink: OverlapSink = .{ .ms = mobile.MobileState.init(393, 852, 3.0).? };
    _ = try emitRealityFixture(.iphone_pro_dynamic_island_rotate, &overlap_sink);
    try std.testing.expect(overlap_sink.saw_overlap);
    try std.testing.expectEqual(@as(u8, 0), overlap_sink.ms.active_touch_count);
    try std.testing.expect(!overlap_sink.ms.pinch_active);
    try std.testing.expect(!overlap_sink.ms.pan_active);

    // Verify background + low_memory preserves background state before foreground recovery.
    const RecoverySink = struct {
        ms: mobile.MobileState,
        saw_low_mem_while_bg: bool = false,
        pub fn emit(self: *@This(), ev: MobileTraceEvent) TraceError!void {
            if (!applyEventToMobileState(&self.ms, ev)) return error.InvalidCommand;
            if (ev == .lifecycle and ev.lifecycle == @backingInt(mobile.LifecycleState.low_memory)) {
                if (self.ms.lifecycle_state == @backingInt(mobile.LifecycleState.background) and !self.ms.shouldTick()) {
                    self.saw_low_mem_while_bg = true;
                }
            }
        }
    };
    var rec_sink: RecoverySink = .{ .ms = mobile.MobileState.init(412, 915, 2.625).? };
    _ = try emitRealityFixture(.android_gesture_nav_foldable, &rec_sink);
    try std.testing.expect(rec_sink.saw_low_mem_while_bg);
    try std.testing.expectEqual(@as(u8, @backingInt(mobile.LifecycleState.foreground)), rec_sink.ms.lifecycle_state);
    try std.testing.expect(rec_sink.ms.shouldTick());
}

test "mobile_trace: replayWithActionSurface, invoke accounting, unsupported actions, and touch pressure bounds" {
    const rec = try std.testing.allocator.create(MobileTraceRecorder);
    defer std.testing.allocator.destroy(rec);
    rec.initInPlace();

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
    try rec.record(.{ .invoke = .{ .node_id = 999, .action = .click } }); // Missing target -> actions_failed
    try rec.record(.{ .invoke = .{ .node_id = 0, .action = .focus, .value_i32 = 1 } });

    // Unsupported invoke actions and out-of-range touch pressure are rejected at encode time.
    try std.testing.expectError(error.InvalidCommand, rec.record(.{ .invoke = .{ .node_id = 101, .action = .set_value } }));
    try std.testing.expectError(error.InvalidCommand, rec.record(.{ .invoke = .{ .node_id = 101, .action = .scroll } }));
    try std.testing.expectError(error.InvalidCommand, rec.recordTouch(.{
        .touch_id = 4,
        .phase = @backingInt(mobile.TouchPhase.began),
        .logical_x = 10.0,
        .logical_y = 20.0,
        .pressure = 1.5,
    }));

    // State-only replay skips .invoke without counting them in commands_applied.
    var ms_only = mobile.MobileState.init(393, 852, 3.0).?;
    const sum_only = try replayIntoMobileState(&ms_only, &rec.log);
    try std.testing.expectEqual(@as(u32, 3), sum_only.commands_applied);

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
    try std.testing.expectEqual(@as(u32, 3), summary.actions_applied);
    try std.testing.expectEqual(@as(u32, 1), summary.actions_failed);
    try std.testing.expectEqual(@as(u8, @backingInt(mobile.ScreenOrientation.portrait_upside_down)), ms.orientation);
    try std.testing.expectEqual(@as(u32, 102), surface.focused_action_id);
    const ev = inbox.popValidated(&surface) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 101), ev.action_id);
}
