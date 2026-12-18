//! Browser ABI. All app state and targeted delivery live in Etch.
const std = @import("std");
const html = @import("etch_html.zig");
const Text = []const u8;
// Keep the empty compositor and its buffers out of the Wasm data segment.
// Reconnecting must preserve the retained document and its edits.
var state: html.Session = undefined;
var initialized = false;
fn session() *html.Session {
    if (!initialized) {
        state = .{ .allocator = std.heap.wasm_allocator };
        initialized = true;
    }
    return &state;
}

var scratch: [4 * 1024 * 1024]u8 = undefined;
extern "host" fn mount(id: u32, revision: u64, ptr: [*]const u8, len: usize) void;
extern "host" fn field(id: u32, key: [*]const u8, klen: usize, ptr: [*]const u8, len: usize, checked: bool) void;
extern "host" fn highlight(id: u32, control: u32) void;
extern "host" fn present(id: u32, index: u32) void;
extern "host" fn summary(revision: u64, index: u32, count: u32, path: [*]const u8, len: usize) void;
extern "host" fn request(path: [*]const u8, len: usize, body: [*]const u8, size: usize, post: bool) void;
const sink = struct {
    const host = @This();
    pub fn mount(id: u32, rev: u64, text: Text) void {
        api.mount(id, rev, text.ptr, text.len);
    }
    pub fn field(id: u32, f: html.Field) void {
        api.field(id, f.key.ptr, f.key.len, f.value.ptr, f.value.len, f.checked);
    }
    pub fn highlight(id: u32, control: u32) void {
        api.highlight(id, control);
    }
    pub fn present(id: u32, index: u32) void {
        api.present(id, index);
    }
};
const api = @This();

export fn buffer() [*]u8 {
    return &scratch;
}
export fn capacity() usize {
    return scratch.len;
}
export fn connect() bool {
    session().connect() catch return false;
    return true;
}
export fn attach(id: u32, x: u32, w: u32, h: u32) bool {
    session().attach(id, x, w, h) catch return false;
    return true;
}
export fn flush() bool {
    const app = session();
    app.flush(sink) catch return false;
    if (app.revision != 0) summary(app.revision, app.slide, app.count, app.path.ptr, app.path.len);
    return true;
}
export fn visit(intent: u32, plen: usize, size: usize, post: bool) bool {
    if (plen > scratch.len or size > scratch.len - plen or intent > 2) return false;
    const url = session().begin(switch (intent) {
        0 => .visit,
        1 => .back,
        else => .refresh,
    }, scratch[0..plen]) catch return false;
    request(url.ptr, url.len, scratch[plen..].ptr, size, post);
    return true;
}
export fn cancel() void {
    session().loading = false;
}
export fn commit(plen: usize, len: usize, count: u32, first: u32, interval: u32, now: f64) bool {
    if (plen > scratch.len or len > scratch.len - plen) return false;
    session().commit(scratch[0..plen], scratch[plen..][0..len], count, first, interval, now) catch return false;
    return flush();
}
export fn focus(id: u32, rev: u64, control: u32, active: bool) bool {
    const app = session();
    app.focus(id, rev, control, active) catch return false;
    app.flush(sink) catch return false;
    return true;
}
export fn input(id: u32, rev: u64, klen: usize, len: usize, checked: bool) bool {
    if (klen > scratch.len or len > scratch.len - klen) return false;
    const app = session();
    app.edit(id, rev, scratch[0..klen], scratch[klen..][0..len], checked) catch return false;
    app.flush(sink) catch return false;
    return true;
}
export fn select(id: u32, rev: u64, index: u32, now: f64) bool {
    session().select(id, rev, index, now) catch return false;
    return flush();
}
export fn motion(reduced: bool, now: f64) void {
    const app = session();
    app.reduced = reduced;
    app.due = now + @as(f64, @floatFromInt(app.interval));
}
export fn tick(now: f64) bool {
    if (session().tick(now) catch return false) return flush();
    return true;
}
