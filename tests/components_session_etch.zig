const std = @import("std");
const t = std.testing;
const burin = @import("burin");
const ui = burin.ui;
const tasks = @import("application");
const HtmlSession = burin.etch.HtmlSession;
const Text = []const u8;

const Mount = struct { revision: u64 = 0, token: u64 = 0 };
const Peer = struct {
    current: Mount = .{},
    mounts: usize = 0,
    writes: usize = 0,
    focus: u32 = 0,
    document: [32768]u8 = undefined,
    len: usize = 0,
    draft: [96]u8 = undefined,
    used: usize = 0,

    fn html(self: *const Peer) Text {
        return self.document[0..self.len];
    }

    fn expectDraft(self: *const Peer, value: Text) !void {
        try t.expectEqualStrings(value, self.draft[0..self.used]);
        try t.expectEqual(20, self.focus);
    }
};

const Host = struct {
    peers: [3]Peer = @splat(.{}),
    reject: ?u32 = null,

    pub fn mount(self: *Host, id: u32, revision: u64, token: u64, html: Text) void {
        const peer = &self.peers[id - 1];
        peer.current = .{ .revision = revision, .token = token };
        peer.mounts += 1;
        peer.focus = 0;
        peer.used = 0;
        peer.len = html.len;
        @memcpy(peer.document[0..html.len], html);
    }

    pub fn field(self: *Host, id: u32, change: anytype) bool {
        if (self.reject == id) return false;
        if (change.checked or !std.mem.eql(u8, change.key, "20")) return false;
        const peer = &self.peers[id - 1];
        peer.writes += 1;
        peer.used = change.value.len;
        @memcpy(peer.draft[0..peer.used], change.value);
        return true;
    }

    pub fn highlight(self: *Host, id: u32, control: u32) void {
        self.peers[id - 1].focus = control;
    }

    pub fn present(_: *Host, _: u32, _: u32) void {
        unreachable;
    }
};

const Producer = struct {
    session: ui.Session(tasks) = .{},
    state: ui.State = .{},
    etch: *HtmlSession,
    host: Host = .{},

    const Publication = struct {
        etch: *HtmlSession,
        visit: HtmlSession.Visit,

        pub fn check(self: *Publication, app: ui.App, state: *const ui.State) !void {
            const path = app.pages[state.page].path;
            try t.expectEqualStrings(self.visit.url, path);
            var bytes: [32768]u8 = undefined;
            var out = std.Io.Writer.fixed(&bytes);
            try ui.web.documentWithOptions(app, state, &out, .{});
            try self.etch.commit(self.visit.token, path, out.buffered(), 0, 0, 0, 0);
        }
    };

    fn deliver(self: *Producer, revision: u64) !void {
        try self.etch.deliver(&self.host, 1);
        const primary = &self.host.peers[0];
        try t.expectEqual(revision + 1, primary.current.revision);
        try t.expectEqualStrings(self.etch.html, primary.html());
        try t.expectEqual(0, primary.focus);
        try t.expectEqual(0, primary.used);
    }

    fn act(self: *Producer, from: Mount, control: u32) !void {
        try self.commitAction(from, control);
        try self.deliver(from.revision);
    }

    fn commitAction(self: *Producer, from: Mount, control: u32) !void {
        const app = self.session.current();
        const route = self.state.route(app, control);
        const target = app.pages[route orelse self.state.page].path;
        const visit = try self.etch.follow(1, from.revision, from.token, target);
        errdefer {
            _ = self.etch.cancel(visit.token);
        }
        var publication: Publication = .{ .etch = self.etch, .visit = visit };
        if (route != null) {
            var next = self.state;
            const effect = try next.activate(app, control);
            try t.expectEqualStrings(target, effect.navigate);
            try publication.check(app, &next);
            self.state = next;
        } else if (!try self.session.dispatchChecked(&self.state, control, &publication)) {
            return error.UnhandledControl;
        }
    }

    fn expectRejectedCommit(self: *Producer, control: u32, draft: Text) !void {
        const peers = self.host.peers;
        const from = peers[0].current;
        const page = self.state.page;
        const focus = self.state.focus;
        const edits = self.etch.edits;
        // Fail the path copy after Etch has copied the candidate HTML.
        const allocator = self.etch.allocator;
        var fail = t.FailingAllocator.init(allocator, .{ .fail_index = 1 });
        self.etch.allocator = fail.allocator();
        defer self.etch.allocator = allocator;
        try t.expectError(error.OutOfMemory, self.act(from, control));
        try t.expect(fail.has_induced_failure);
        try t.expect(self.etch.pending == null);
        try t.expectEqual(from.revision, self.etch.revision);
        try t.expectEqual(edits, self.etch.edits);
        try t.expectEqualStrings(peers[0].html(), self.etch.html);
        try t.expectEqualStrings("/", self.etch.path);
        try t.expectEqual(page, self.state.page);
        try t.expectEqual(focus, self.state.focus);
        try t.expectEqualStrings(draft, self.state.value(20));
        const title = self.session.current().pages[0].children[3].form.children[1].input;
        try t.expectEqual(20, title.id);
        try t.expectEqualStrings("Frame the map", title.value);
        for (&peers, &self.host.peers) |*before, *after| {
            try t.expectEqual(before.current, after.current);
            try t.expectEqual(before.mounts, after.mounts);
            try t.expectEqualStrings(before.html(), after.html());
        }
    }

    fn edit(self: *Producer, id: u32, value: Text) !void {
        const from = self.host.peers[id - 1].current;
        var next = self.state;
        try next.edit(self.session.current(), 20, value);
        try self.etch.edit(id, from.revision, from.token, "20", next.value(20), false);
        self.state = next;
        try self.etch.focus(id, from.revision, from.token, self.state.focus, true);
    }
};

test "three Etch viewers share one task session across retries, edits and navigation" {
    const etch = try t.allocator.create(HtmlSession);
    defer t.allocator.destroy(etch);
    etch.* = .{ .allocator = t.allocator };
    defer etch.deinit();
    try etch.connect();
    var producer: Producer = .{ .etch = etch };
    const host = &producer.host;
    const first = &host.peers[0];
    const retry = &host.peers[1];
    const lagging = &host.peers[2];
    try etch.attach(1, 0, 640, 800);
    var initial: Producer.Publication = .{ .etch = etch, .visit = try etch.begin(.visit, tasks.app.pages[0].path) };
    try initial.check(producer.session.current(), &producer.state);
    try producer.deliver(0);
    try producer.edit(1, "Plan");
    try etch.attach(2, 640, 640, 800);
    try etch.attach(3, 1280, 640, 800);
    try etch.flush(host);
    for (&host.peers) |*peer| {
        try t.expectEqual(1, peer.mounts);
        try t.expectEqualStrings(first.html(), peer.html());
        try peer.expectDraft("Plan");
    }

    const retired = retry.current;
    host.reject = 2;
    try producer.edit(1, "Plan A");
    try etch.flush(host);
    try t.expectEqual(2, etch.failed);
    try first.expectDraft("Plan A");
    try lagging.expectDraft("Plan A");
    try retry.expectDraft("Plan");
    host.reject = null;
    try etch.deliver(host, 2);
    try t.expectEqual(0, etch.failed);
    try retry.expectDraft("Plan A");
    try t.expectEqual(2, retry.mounts);
    try t.expectError(error.StaleInput, etch.edit(2, retired.revision, retired.token, "20", "old", false));

    // Keep one viewer on a nonzero cursor beyond the retained edit window.
    const before = etch.edits;
    for (0..130) |i| {
        var buf: [32]u8 = undefined;
        try producer.edit(1, try std.fmt.bufPrint(&buf, "Plan {d}", .{i}));
        try etch.deliver(host, 1);
    }
    try t.expectEqual(before + 130, etch.edits);
    try t.expectError(error.StaleInput, producer.edit(3, "obsolete"));
    try t.expectEqualStrings("Plan 129", producer.state.value(20));
    try t.expectEqual(before + 130, etch.edits);
    try lagging.expectDraft("Plan A");
    try etch.deliver(host, 3);
    try lagging.expectDraft("Plan 129");
    try t.expectEqual(3, lagging.writes);
    try t.expectEqual(1, lagging.mounts);
    try retry.expectDraft("Plan A");

    const draft = "data-burin-id=\"20\" name=\"task_title\" value=\"Plan 129\"";
    const prints = "data-burin-id=\"10\" name=\"task_title\" value=\"Pick up the prints\"";
    const key = "name=\"key\" value=\"2\"";
    try producer.act(first.current, 23);
    const moved = std.mem.find(u8, first.html(), draft) orelse return error.MissingDraft;
    const other = std.mem.find(u8, first.html(), prints) orelse return error.MissingTask;
    const second_key = std.mem.find(u8, first.html(), key) orelse return error.MissingKey;
    const first_key = std.mem.find(u8, first.html(), "name=\"key\" value=\"1\"") orelse return error.MissingKey;
    try t.expect(second_key < moved and moved < first_key and first_key < other);
    const toggle = first.current;
    try producer.act(toggle, 22);
    try t.expectError(error.StaleInput, producer.act(toggle, 22));
    try t.expectEqual(toggle.revision + 1, etch.revision);
    try producer.act(first.current, 4);
    try t.expect(std.mem.find(u8, first.html(), key) == null);
    try t.expect(std.mem.find(u8, first.html(), "data-burin-id=\"20\"") == null);
    try t.expect(std.mem.find(u8, first.html(), prints) != null);
    try producer.act(first.current, 3);
    try t.expect(std.mem.find(u8, first.html(), draft) != null);

    try producer.expectRejectedCommit(7, "Plan 129");
    try producer.act(first.current, 7);
    try t.expectEqualStrings("/help.html", etch.path);
    try t.expect(std.mem.find(u8, first.html(), "Task help") != null);
    try t.expect(std.mem.find(u8, first.html(), draft) == null);
    try producer.act(first.current, 8);
    try t.expectEqualStrings("/", etch.path);
    try t.expect(std.mem.find(u8, first.html(), key) != null);
    try t.expect(std.mem.find(u8, first.html(), draft) != null);
    try producer.edit(1, " Plan 129 ");
    try etch.deliver(host, 1);
    try first.expectDraft(" Plan 129 ");
    try producer.expectRejectedCommit(21, " Plan 129 ");
    try first.expectDraft(" Plan 129 ");
    try producer.act(first.current, 21);
    try t.expect(producer.state.edited(20) == null);
    try t.expectEqualStrings("Plan 129", producer.state.currentValue(producer.session.current(), 20));

    try t.expectEqual(1, lagging.current.revision);
    try etch.flush(host);
    try etch.flush(host);
    try t.expectEqual(3, retry.mounts);
    try t.expectEqual(2, lagging.mounts);
    for (&host.peers) |*peer| {
        try t.expectEqual(etch.revision, peer.current.revision);
        try t.expectEqualStrings(first.html(), peer.html());
        try t.expect(std.mem.find(u8, peer.html(), draft) != null);
        try t.expectEqual(0, peer.used);
        try t.expectEqual(0, peer.focus);
    }
}
