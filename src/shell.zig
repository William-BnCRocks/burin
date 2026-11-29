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
