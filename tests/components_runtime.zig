//! A live transcript for components_runtime.c. The linked app is only the
//! view shown until the C test mounts the provider.
const ui = @import("burin").ui;

pub const app: ui.App = .{ .name = "Starting", .pages = &.{.{ .path = "/", .title = "Starting", .children = &.{.{ .text = "One moment" }} }} };

var reply: [1024]u8 = undefined;
var reply_len: usize = 0;
var notice = false;
var bubble: ui.Node = undefined;
var transcript: [2]ui.Node = undefined;
var children: [2]ui.Node = undefined;
const pages = [_]ui.Page{.{ .path = "/", .title = "Chat", .children = &children }};

fn view(_: ?*anyopaque) ui.App {
    bubble = .{ .text = reply[0..reply_len] };
    transcript = .{ ui.keyed(11, &.{ .status = "Reconnected" }), ui.keyed(10, &bubble) };
    children = .{
        ui.keyed(1, &.{ .column = &transcript }),
        .{ .form = .{ .action = "/send", .children = &.{
            .{ .textarea = .{ .id = 20, .name = "body", .label = "Message" } },
            .{ .submit = .{ .id = 21, .name = "do", .label = "Send", .value = "send" } },
        } } },
    };
    if (!notice) {
        transcript[0] = transcript[1];
        children[0] = ui.keyed(1, &.{ .column = transcript[0..1] });
    }
    return .{ .name = "Chat", .pages = &pages };
}

export fn test_mount(live: c_int) void {
    ui.runtime.mountProvider(if (live != 0) .{ .view = view } else null);
}
export fn test_stream(byte: u8) void {
    reply[reply_len] = byte;
    reply_len += 1;
    ui.runtime.invalidate();
}
export fn test_notice(show: c_int) void {
    notice = show != 0;
    ui.runtime.invalidate();
}
