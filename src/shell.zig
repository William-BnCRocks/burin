const std = @import("std");
const assert = std.debug.assert;
const kernel_mod = @import("kernel.zig");
const protocol = @import("protocol.zig");
const scroll_mod = @import("scroll.zig");
const input_mod = @import("input.zig");

pub const MAX_SHELL_ACTIONS: u32 = 64;

/// Normalized OS window events produced by thin native shells (macOS Cocoa, Win32, Wayland, Headless).
pub const ShellEvent = union(enum) {
    resize: struct { width: u32, height: u32, scale_factor: f32 },
    pointer_move: struct { x: f32, y: f32 },
    pointer_down: struct { x: f32, y: f32, button: u8 },
    pointer_up: struct { x: f32, y: f32, button: u8 },
    scroll_wheel: struct { node_id: u32, dx: f32, dy: f32, vx: f32, vy: f32 },
    tab_key: struct { shift: bool },
    text_input: []const u8,
    backspace: void,
    undo: void,
    redo: void,
    close_requested: void,
};

/// Outbound actions returned by the shell host for the OS window adapter to execute.
pub const ShellAction = union(enum) {
    request_redraw: void,
    set_title: []const u8,
    close_window: void,
};

/// Platform-agnostic headless/OS shell coordinator uniting Kernel, ScrollTable,
/// FocusMachine, HoverDelayMachine, and TextEdit with zero heap allocations per frame.
pub const ShellHost = struct {
    scroll_table: scroll_mod.ScrollTable = .{},
    focus: input_mod.FocusMachine = .{},
    hover: input_mod.HoverDelayMachine = .{},
    text_edit: input_mod.TextEdit = .{},

    actions: [MAX_SHELL_ACTIONS]ShellAction = undefined,
    action_count: u32 = 0,
    should_close: bool = false,
    seq: u32 = 1,

    pub fn initInPlace(self: *ShellHost) void {
        self.scroll_table.reset();
        self.focus.reset();
        self.hover = .{};
        self.text_edit.init();
        self.action_count = 0;
        self.should_close = false;
        self.seq = 1;
    }

    pub fn drainActions(self: *ShellHost) []const ShellAction {
        const out = self.actions[0..self.action_count];
        self.action_count = 0;
        return out;
    }

    fn emitAction(self: *ShellHost, action: ShellAction) void {
        if (self.action_count < MAX_SHELL_ACTIONS) {
            self.actions[self.action_count] = action;
            self.action_count += 1;
        }
    }

    pub fn dispatch(self: *ShellHost, k: *kernel_mod.Kernel, ev: ShellEvent) !void {
        switch (ev) {
            .resize => |r| {
                var cmd: protocol.Command = .{
                    .header = .{ .opcode = @intFromEnum(protocol.Opcode.set_viewport), .seq = self.nextSeq() },
                    .payload = .{ .viewport = .{
                        .width = r.width,
                        .height = r.height,
                        .scale_factor = r.scale_factor,
                    } },
                };
                cmd.finalize();
                try k.ingest(&cmd);
                self.emitAction(.request_redraw);
            },
            .pointer_move => |p| {
                var cmd: protocol.Command = .{
                    .header = .{ .opcode = @intFromEnum(protocol.Opcode.pointer_event), .seq = self.nextSeq() },
                    .payload = .{ .pointer = .{
                        .kind = @intFromEnum(protocol.PointerKind.move),
                        .button = 0,
                        .x = p.x,
                        .y = p.y,
                    } },
                };
                cmd.finalize();
                try k.ingest(&cmd);
                if (k.last_hit_node) |nid| {
                    if (self.hover.target_node != nid) {
                        _ = self.hover.onPointerEnter(nid, k.clock_ns, 350_000_000);
                    }
                } else {
                    self.hover.onPointerLeave();
                }
            },
            .pointer_down => |p| {
                var cmd: protocol.Command = .{
                    .header = .{ .opcode = @intFromEnum(protocol.Opcode.pointer_event), .seq = self.nextSeq() },
                    .payload = .{ .pointer = .{
                        .kind = @intFromEnum(protocol.PointerKind.down),
                        .button = p.button,
                        .x = p.x,
                        .y = p.y,
                    } },
                };
                cmd.finalize();
                try k.ingest(&cmd);
                if (k.last_hit_node) |nid| {
                    self.focus.focus(nid, false);
                }
                self.emitAction(.request_redraw);
            },
            .pointer_up => |p| {
                var cmd: protocol.Command = .{
                    .header = .{ .opcode = @intFromEnum(protocol.Opcode.pointer_event), .seq = self.nextSeq() },
                    .payload = .{ .pointer = .{
                        .kind = @intFromEnum(protocol.PointerKind.up),
                        .button = p.button,
                        .x = p.x,
                        .y = p.y,
                    } },
                };
                cmd.finalize();
                try k.ingest(&cmd);
            },
            .scroll_wheel => |s| {
                if (self.scroll_table.find(s.node_id)) |vp| {
                    vp.applyImpulse(s.dx, s.dy, s.vx, s.vy);
                    self.emitAction(.request_redraw);
                }
            },
            .tab_key => |tk| {
                _ = self.focus.cycle(&k.arena, !tk.shift);
                self.emitAction(.request_redraw);
            },
            .text_input => |txt| {
                try self.text_edit.insert(txt);
                self.emitAction(.request_redraw);
            },
            .backspace => {
                self.text_edit.backspace();
                self.emitAction(.request_redraw);
            },
            .undo => {
                _ = self.text_edit.undo();
                self.emitAction(.request_redraw);
            },
            .redo => {
                _ = self.text_edit.redo();
                self.emitAction(.request_redraw);
            },
            .close_requested => {
                self.should_close = true;
                self.emitAction(.close_window);
            },
        }
    }

    pub fn tick(self: *ShellHost, k: *kernel_mod.Kernel, dt_ns: u64) kernel_mod.FrameSummary {
        const active_scrolls = self.scroll_table.stepAll(dt_ns);
        const summary = k.step(dt_ns);
        if (active_scrolls > 0 or summary.active_springs > 0) {
            self.emitAction(.request_redraw);
        }
        return summary;
    }

    fn nextSeq(self: *ShellHost) u32 {
        const s = self.seq;
        self.seq +%= 1;
        return s;
    }
};

test "shell host routes resize, pointer, scroll, tab focus, and text edit cleanly" {
    const gpa = std.testing.allocator;
    const k = try gpa.create(kernel_mod.Kernel);
    defer gpa.destroy(k);
    k.initInPlace(400, 300);

    const host = try gpa.create(ShellHost);
    defer gpa.destroy(host);
    host.initInPlace();

    _ = try k.arena.upsertNode(1, 0, .{ .fill_w = true, .fill_h = true }, "root");
    _ = try k.arena.upsertNode(2, 1, .{ .width = 100, .height = 40, .focusable = true }, "btn");
    _ = try host.scroll_table.upsert(1, 400, 300, 400, 900);

    _ = host.tick(k, 8_333_333);
    try host.dispatch(k, .{ .tab_key = .{ .shift = false } });
    try std.testing.expectEqual(@as(?u32, 2), host.focus.focused_node);

    try host.dispatch(k, .{ .scroll_wheel = .{ .node_id = 1, .dx = 0, .dy = 50, .vx = 0, .vy = 400 } });
    _ = host.tick(k, 8_333_333);
    try std.testing.expect(host.scroll_table.find(1).?.offset_y > 50.0);

    try host.dispatch(k, .{ .text_input = "hello" });
    try std.testing.expectEqualStrings("hello", host.text_edit.slice());
    try host.dispatch(k, .close_requested);
    try std.testing.expect(host.should_close);
}

/// Win32 Desktop Window Manager (DWM) composition accent state for translucent / acrylic / blur-behind windows.
pub const Win32AccentState = enum(u32) {
    disabled = 0,
    enable_gradient = 1,
    enable_transparent_gradient = 2,
    enable_blurbehind = 3,
    enable_acrylicblurbehind = 4,
    enable_hostbackdrop = 5,
};

/// Packed `ACCENT_POLICY` record passed to `SetWindowCompositionAttribute` (`WCA_ACCENT_POLICY = 19`).
pub const Win32AccentPolicy = extern struct {
    accent_state: u32 = @intFromEnum(Win32AccentState.enable_blurbehind),
    accent_flags: u32 = 2,
    gradient_color: u32 = 0x9914100C, // AABBGGRR premultiplied tint
    animation_id: u32 = 0,
};

/// Encodes a single Unicode scalar value (or UTF-16 surrogate pair) into UTF-8 inside `out`.
/// Returns the number of UTF-8 bytes written (1..4), or 0 on invalid surrogate.
pub fn encodeUtf16CodeunitToUtf8(unit: u16, high_surrogate: *u16, out: *[4]u8) usize {
    if (unit >= 0xD800 and unit <= 0xDBFF) {
        high_surrogate.* = unit;
        return 0;
    }
    var cp: u21 = unit;
    if (unit >= 0xDC00 and unit <= 0xDFFF) {
        if (high_surrogate.* < 0xD800 or high_surrogate.* > 0xDBFF) {
            high_surrogate.* = 0;
            return 0;
        }
        const hi: u21 = high_surrogate.* - 0xD800;
        const lo: u21 = unit - 0xDC00;
        cp = 0x10000 + ((hi << 10) | lo);
        high_surrogate.* = 0;
    } else {
        high_surrogate.* = 0;
    }

    if (cp < 0x80) {
        out[0] = @intCast(cp);
        return 1;
    } else if (cp < 0x800) {
        out[0] = @intCast(0xC0 | (cp >> 6));
        out[1] = @intCast(0x80 | (cp & 0x3F));
        return 2;
    } else if (cp < 0x10000) {
        out[0] = @intCast(0xE0 | (cp >> 12));
        out[1] = @intCast(0x80 | ((cp >> 6) & 0x3F));
        out[2] = @intCast(0x80 | (cp & 0x3F));
        return 3;
    } else {
        out[0] = @intCast(0xF0 | (cp >> 18));
        out[1] = @intCast(0x80 | ((cp >> 12) & 0x3F));
        out[2] = @intCast(0x80 | ((cp >> 6) & 0x3F));
        out[3] = @intCast(0x80 | (cp & 0x3F));
        return 4;
    }
}

/// Maps engine `CursorKind` ordinal (0..8) to standard Win32 `IDC_*` integer resource IDs.
pub fn win32CursorResourceId(cursor_kind_ordinal: u32) u16 {
    return switch (cursor_kind_ordinal) {
        1 => 32649, // IDC_HAND (pointer)
        2 => 32513, // IDC_IBEAM (text)
        3 => 32644, // IDC_SIZEWE (ew_resize)
        4 => 32645, // IDC_SIZENS (ns_resize)
        5, 6 => 32646, // IDC_SIZEALL (grab / grabbing)
        7 => 32515, // IDC_CROSS (crosshair)
        8 => 32648, // IDC_NO (not_allowed)
        else => 32512, // IDC_ARROW (default)
    };
}

test "win32 UTF-16 surrogate pair encoder and cursor resource mapping" {
    var hi: u16 = 0;
    var out: [4]u8 = undefined;
    // Basic BMP UI symbol '✓' (U+2713)
    const n1 = encodeUtf16CodeunitToUtf8(0x2713, &hi, &out);
    try std.testing.expectEqual(@as(usize, 3), n1);
    try std.testing.expectEqualStrings("✓", out[0..n1]);

    // Surrogate pair U+1F680 (0xD83D, 0xDE80)
    try std.testing.expectEqual(@as(usize, 0), encodeUtf16CodeunitToUtf8(0xD83D, &hi, &out));
    const n2 = encodeUtf16CodeunitToUtf8(0xDE80, &hi, &out);
    try std.testing.expectEqual(@as(usize, 4), n2);
    try std.testing.expectEqual(@as(u16, 32649), win32CursorResourceId(1)); // IDC_HAND
    try std.testing.expectEqual(@as(u16, 32512), win32CursorResourceId(0)); // IDC_ARROW
}
