const std = @import("std");
const ui = @import("burin").ui;
const app_module = @import("application");
const app = app_module.app;

pub fn Host(comptime state: *ui.State) type {
    return ProjectedHost(state, false);
}

pub fn ProjectedHost(comptime state: *ui.State, comptime native: bool) type {
    return BoundHost(state, native, staticApp);
}

fn staticApp() ui.App {
    return app;
}

pub fn BoundHost(comptime state: *ui.State, comptime native: bool, comptime view: fn () ui.App) type {
    return struct {
        const initial: ui.CommandState = .{ .native_projection = native };
        pub var current = initial;
        pub fn reset() void {
            current = initial;
        }
        var buffer: [4097]u8 = undefined;
        fn event(kind: u32, arg: u32, data: ?[*]const u8, len: u32) callconv(.c) c_int {
            if (len > 256 or (len > 0 and data == null)) return 0;
            return @intCast(current.event(view(), state, kind, arg, if (data) |p| p[0..len] else ""));
        }
        /// Kind 16 is a pure query on the full control ID: nonzero only for a
        /// palette button in the current page, panel and viewport projection.
        /// Other kinds keep their command meaning.
        pub fn query(application: ui.App, kind: u32, index: u32) u32 {
            if (kind == 16) return @intFromBool(state.isPaletteButton(application, index));
            return current.get(application, kind, index);
        }
        fn get(kind: u32, index: u32) callconv(.c) u32 {
            return query(view(), kind, index);
        }
        fn text(kind: u32, index: u32) callconv(.c) [*:0]const u8 {
            const s = current.text(view(), kind, index);
            if (s.len >= buffer.len) return "";
            @memcpy(buffer[0..s.len], s);
            buffer[s.len] = 0;
            return buffer[0..s.len :0].ptr;
        }
        fn lenText(kind: u32, index: u32) callconv(.c) u32 {
            return @intCast(current.text(view(), kind, index).len);
        }
        fn page(data: ?[*]const u8, len: u32) callconv(.c) void {
            const path = data orelse return;
            state.page = ui.pageFor(view(), path[0..len]) orelse 0;
            state.focus = 0;
            reset();
        }
        fn width(value: f32) callconv(.c) void {
            if (std.math.isFinite(value) and value > 0) current.resize(view(), state, value);
        }
        pub fn expose(comptime web: bool) void {
            if (web and app.commands.len == 0 and !ui.Session(app_module).dynamic) return;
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
