const std = @import("std");
const ui = @import("burin").ui;
const linked = @import("application").app;

pub fn Host(comptime state: *ui.State) type {
    return ProjectedHost(state, false);
}

pub fn ProjectedHost(comptime state: *ui.State, comptime native: bool) type {
    return struct {
        const initial: ui.CommandState = .{ .native_projection = native };
        pub var current = initial;
        pub fn reset() void {
            current = initial;
        }
        /// Native hosts follow a mounted live view. The web page is static.
        fn source() *const ui.App {
            return if (native) ui.runtime.current(&linked, state) else &linked;
        }
        var buffer: [4097]u8 = undefined;
        fn event(kind: u32, arg: u32, data: ?[*]const u8, len: u32) callconv(.c) c_int {
            if (len > 256 or (len > 0 and data == null)) return 0;
            return @intCast(current.event(source().*, state, kind, arg, if (data) |p| p[0..len] else ""));
        }
        /// Kind 16 is a pure query on the full control ID: nonzero only for a
        /// palette button in the current page, panel and viewport projection.
        /// Other kinds keep their command meaning.
        pub fn query(application: ui.App, kind: u32, index: u32) u32 {
            if (kind == 16) return @intFromBool(state.isPaletteButton(application, index));
            return current.get(application, kind, index);
        }
        fn get(kind: u32, index: u32) callconv(.c) u32 {
            return query(source().*, kind, index);
        }
        fn text(kind: u32, index: u32) callconv(.c) [*:0]const u8 {
            const s = current.text(source().*, kind, index);
            if (s.len >= buffer.len) return "";
            @memcpy(buffer[0..s.len], s);
            buffer[s.len] = 0;
            return buffer[0..s.len :0].ptr;
        }
        fn lenText(kind: u32, index: u32) callconv(.c) u32 {
            return @intCast(current.text(source().*, kind, index).len);
        }
        fn page(data: ?[*]const u8, len: u32) callconv(.c) void {
            const path = data orelse return;
            state.page = ui.pageFor(source().*, path[0..len]) orelse 0;
            state.focus = 0;
            reset();
        }
        fn width(value: f32) callconv(.c) void {
            if (std.math.isFinite(value) and value > 0) current.resize(source().*, state, value);
        }
        pub fn expose(comptime web: bool) void {
            if (web and linked.commands.len == 0) return;
            @export(&event, .{ .name = "burin_ui_command_event" });
            @export(&get, .{ .name = "burin_ui_command_get" });
            @export(&text, .{ .name = "burin_ui_command_text" });
            if (web) {
                @export(&lenText, .{ .name = "burin_ui_command_len" });
                @export(&width, .{ .name = "burin_ui_command_width" });
                @export(&page, .{ .name = "burin_ui_command_page" });
            }
        }
    };
}
