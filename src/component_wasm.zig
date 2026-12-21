const std = @import("std");
const burin = @import("burin");
const ui = burin.ui;
const application = @import("application");
const app = application.app;
const Session = ui.Session(application);
const capacity = if (@hasDecl(application, "views_capacity")) application.views_capacity else 65536;

var session: Session = .{};
var state: ui.State = .{};
const Commands = @import("component_command_exports.zig").BoundHost(&state, false, currentApp);

pub fn currentApp() ui.App {
    return session.current();
}

fn render(route: []const u8, out: *std.Io.Writer) ![]const u8 {
    if (!Session.dynamic) return ui.web.view(app, route, out);
    const current = currentApp();
    if (!syncing) return ui.web.viewWithState(current, route, out, &state);
    errdefer syncing = false;
    const page = ui.pageFor(current, route) orelse return error.NativeRoute;
    ui.web.clearPasswords(current, &staged);
    @memset(&input, 0);
    staged.page = page;
    staged.focus = 0;
    return ui.web.viewWithState(current, route, out, &staged);
}

comptime {
    if (capacity == 0) @compileError("views_capacity must be positive");
    burin.html.exportViews(render, capacity);
    Commands.expose(true);
    if (Session.dynamic) {
        @export(&owner, .{ .name = "burin_ui_session_owner" });
        @export(&focused, .{ .name = "burin_ui_session_focus" });
        @export(&buffer, .{ .name = "burin_ui_session_buffer" });
        @export(&begin, .{ .name = "burin_ui_session_begin" });
        @export(&edit, .{ .name = "burin_ui_session_edit" });
        @export(&delegate, .{ .name = "burin_ui_session_delegate" });
        @export(&submit, .{ .name = "burin_ui_session_submit" });
    }
}

var input: [ui.max_value_bytes]u8 = undefined;
var staged: ui.State = undefined;
var syncing = false;
var width: f32 = 0;
var source_path: []const u8 = undefined;

fn owner(id: u32, previous: u32) callconv(.c) u64 {
    const I = application.Interaction;
    if (!@hasDecl(I, "identity") or id == 0) return 0;
    const frame = &session.frames[session.active ^ @as(u1, @intFromBool(previous != 0))];
    return I.identity(&frame.model, id);
}

fn focused() callconv(.c) u32 {
    return state.focus;
}

fn buffer() callconv(.c) usize {
    return @intFromPtr(&input);
}

fn begin(len: usize, viewport: f32) callconv(.c) u32 {
    syncing = false;
    if (len > input.len or !std.math.isFinite(viewport) or viewport <= 0) return 0;
    const current = session.current();
    const page = ui.pageFor(current, input[0..len]) orelse return 0;
    staged = state;
    source_path = current.pages[page].path;
    staged.page = page;
    // Include drafts in responsive groups, then check activation at the real width.
    staged.viewport_width = null;
    width = viewport;
    syncing = true;
    return input.len;
}

fn edit(id: u32, len: usize, disclosure: u32) callconv(.c) u32 {
    if (!syncing) return 0;
    syncing = false;
    if (len > input.len) return 0;
    staged.restoreControl(session.current(), id, if (disclosure != 0)
        .{ .disclosure = len != 0 }
    else
        .{ .field = input[0..len] }) catch return 0;
    syncing = true;
    return 1;
}

// The packet contains three little-endian byte lengths followed by UTF-8
// title, workspace and stylesheet. Zero delegates, -1 rejects without a POST.
var packet: [12 + 512 + 3 * capacity]u8 = undefined;
fn project(current: ui.App, candidate: *const ui.State) !void {
    if (candidate.page >= current.pages.len or
        ui.pageFor(current, source_path) != candidate.page) return error.NativeRoute;
    const title = current.pages[candidate.page].title;
    if (title.len > 512) return error.TitleTooLong;
    var out = std.Io.Writer.fixed(packet[12..]);
    try out.writeAll(title);
    try ui.web.workspace(current, candidate, &out, .{ .navigation = true, .session = true });
    const end = out.buffered().len;
    try ui.web.stylesheet(current, &out);
    std.mem.writeInt(u32, packet[0..4], @intCast(title.len), .little);
    std.mem.writeInt(u32, packet[4..8], @intCast(end - title.len), .little);
    std.mem.writeInt(u32, packet[8..12], @intCast(out.buffered().len - end), .little);
}

fn submit(id: u32, focus: u32) callconv(.c) i32 {
    return finish(id, focus, false);
}

fn delegate(id: u32, focus: u32) callconv(.c) i32 {
    return finish(id, focus, true);
}

fn dispatch(target: anytype, drafts: *ui.State, id: u32, comptime partial: bool) !bool {
    // Even an unrelated omitted field can change update's routing decision.
    if (!partial and try target.dispatchChecked(drafts, id, project)) return true;
    // A miss also returns false. Only a visible submit can delegate.
    const action = try drafts.activate(target.current(), id);
    if (action != .submit) return error.UnknownControl;
    if (partial and !action.submit.button.delegate) return error.IncompleteDrafts;
    return false;
}

fn finish(id: u32, focus: u32, comptime partial: bool) i32 {
    if (!syncing) return -1;
    syncing = false;
    staged.focus = focus;
    staged.setViewportWidth(session.current(), width);
    if (id == 0) {
        if (partial) return -1;
        state = staged;
        return 0;
    }
    if (!(dispatch(&session, &staged, id, partial) catch return -1)) return 0;
    state = staged;
    Commands.reset();
    return @bitCast(@intFromPtr(&packet));
}

test "partial drafts permit only an explicit delegation from a valid submit" {
    const forms: ui.App = .{ .name = "Notes", .pages = &.{
        .{ .path = "/", .title = "Notes", .children = &.{
            .{ .form = .{ .action = "/", .children = &.{
                .{ .input = .{ .id = 1, .name = "title", .label = "Title", .required = true } },
                .{ .submit = .{ .id = 2, .name = "action", .value = "save", .label = "Save" } },
                .{ .submit = .{ .id = 3, .name = "action", .value = "send", .label = "Send", .delegate = true } },
                .{ .submit = .{ .id = 4, .name = "action", .value = "choose", .label = "Choose" } },
            } } },
            .{ .form = .{ .action = "/", .children = &.{
                .{ .checkbox = .{ .id = 5, .name = "local", .label = "Save locally" } },
            } } },
        } },
    } };
    const Fixture = struct {
        pub const app = forms;
        pub const Interaction = struct {
            pub const Model = struct {};
            pub const View = struct {};
            var calls: usize = 0;
            pub fn update(_: *Model, id: u32, edits: *const ui.State, _: ui.App) !?u32 {
                calls += 1;
                if (id == 4 and edits.value(5).len == 0) return null;
                return 0;
            }
            pub fn view(_: *const Model, _: *View) !ui.App {
                return forms;
            }
        };
    };
    var target: ui.Session(Fixture) = .{};
    var drafts: ui.State = .{};
    const t = std.testing;
    Fixture.Interaction.calls = 0;
    try t.expectError(error.Required, target.dispatch(&drafts, 3));
    try t.expectError(error.Required, dispatch(&target, &drafts, 3, true));
    try drafts.edit(forms, 1, "Draft");
    try t.expectError(error.UnknownControl, dispatch(&target, &drafts, 99, true));
    try t.expectError(error.UnknownControl, dispatch(&target, &drafts, 1, true));
    try t.expectError(error.IncompleteDrafts, dispatch(&target, &drafts, 2, true));
    try t.expectError(error.IncompleteDrafts, dispatch(&target, &drafts, 4, true));
    try t.expect(!try dispatch(&target, &drafts, 3, true));
    try t.expect(!try target.dispatch(&drafts, 3));
    try t.expectEqual(0, Fixture.Interaction.calls);
    try t.expectEqual(0, target.active);
    try t.expectEqualStrings("Draft", drafts.value(1));

    try t.expect(!try target.dispatch(&drafts, 4));
    _ = try drafts.activate(forms, 5);
    try t.expect(try target.dispatch(&drafts, 4));
    try t.expectEqual(2, Fixture.Interaction.calls);
    try t.expectEqual(1, target.active);
}
