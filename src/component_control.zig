const ui = @import("components.zig");
const Node = ui.Node;
const Form = ui.Form;
const State = ui.State;

// `hidden` follows declared disclosure state. With a State, `gated` marks a
// control inside an identified disclosure and `closed` one that it hides.
pub const Control = struct { node: Node, form: ?Form = null, hidden: bool = false, gated: bool = false, closed: bool = false };
pub fn find(nodes: []const Node, id: u32, form: ?Form, width: ?f32, state: ?*const State) ?Control {
    for (nodes) |raw| {
        const n = raw.viewportContent(width) orelse continue;
        switch (n) {
            .styled => unreachable,
            .card, .column, .row, .list, .list_row => |children| if (find(children, id, form, width, state)) |hit| return hit,
            .fragment => |f| if (find(f.children, id, form, width, state)) |hit| return hit,
            .disclosure => |d| {
                if (d.id != 0 and d.id == id) return .{ .node = n, .form = form };
                if (find(d.children, id, form, width, state)) |hit| {
                    var child = hit;
                    child.hidden = child.hidden or !d.open;
                    if (d.id != 0) if (state) |s| {
                        child.gated = true;
                        child.closed = child.closed or !s.isOpen(d);
                    };
                    return child;
                }
            },
            .form => |f| if (find(f.children, id, f, width, state)) |hit| return hit,
            inline .link, .embed => |l| if (l.id == id) return .{ .node = n },
            .textarea => |f| if (f.id == id) return .{ .node = n, .form = form },
            .input => |f| if (f.id == id) return .{ .node = n, .form = form },
            .select => |f| if (f.id == id) return .{ .node = n, .form = form },
            .checkbox => |f| if (f.id == id) return .{ .node = n, .form = form },
            inline .submit, .palette_button => |b| if (b.id == id) return .{ .node = n, .form = form },
            else => {},
        }
    }
    return null;
}

pub fn target(app: ui.App, page: usize, id: u32, width: ?f32) ?Control {
    if (id == 0 or page >= app.pages.len) return null;
    for (app.navigation) |l| if (l.id == id) return .{ .node = .{ .link = l } };
    const hit = find(app.pages[page].children, id, null, width, null) orelse find(app.panel, id, null, width, null) orelse return null;
    return switch (hit.node) {
        .link, .checkbox, .select, .submit, .disclosure => hit,
        else => null,
    };
}

pub fn enabled(node: Node) bool {
    return node != .select or node.select.options.len != 0;
}
