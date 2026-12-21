//! Retained HTML projection for in-process Etch subscribers. The producer
//! owns the only document, route history, typed edits and animation deadline.
//! Peer packets identify immutable revisions, never field contents.
const std = @import("std");
const transport = @import("transport.zig");
const etch = @import("etch.zig");
const v2 = @import("etch_v2.zig");
const protocol = @import("protocol.zig");
const Text = []const u8;
// Match the preview transfer budget for a document and, separately,
// for all retained field keys and values. Bound tiny entries as well.
const max_bytes = 4 * 1024 * 1024;
const max_fields = 4096;
/// Longest accepted route, current or retained. Matches the bound Etch
/// applies to caller-owned page URLs, so current plus 64 retained routes
/// stay within 65 * 2 KiB = 130 KiB beside the 4 MiB document budget.
pub const max_route = @import("etch_dom_patch.zig").MAX_META_URL_LEN;
const Fanout = transport.EtchFanout;

pub const Field = struct {
    key: Text,
    value: Text,
    checked: bool,
    version: u64,
};
const Viewer = struct {
    client: u32 = 0,
    token: u64 = 0,
    document: u64 = 0,
    edits: u64 = 0,
    slide: ?u32 = null,
    highlight: u32 = 0,
};

// Field positions are stable until clearEdits. Focus shares the edit clock
// but contributes no field to the projection.
const FieldJournal = struct {
    const capacity = 128;
    const focus_only = max_fields;
    slots: [capacity]u16 = undefined,
    latest: u64 = 0,
    retained: usize = 0,
    inspected: if (@import("builtin").is_test) usize else void = if (@import("builtin").is_test) 0 else {},

    fn record(self: *FieldJournal, version: u64, index: usize) void {
        if (self.latest != version - 1) self.retained = 0;
        self.slots[@intCast(version % capacity)] = @intCast(index);
        self.latest = version;
        self.retained = @min(capacity, self.retained + 1);
    }

    fn covers(self: *const FieldJournal, cursor: u64, edits: u64, count: usize) bool {
        if (cursor == 0 or cursor >= edits or edits != self.latest) return false;
        const lag = edits - cursor;
        // Avoid building a bitset for small or dense updates.
        return lag <= self.retained and count >= 128 and lag * 4 <= count;
    }
};

pub const Session = struct {
    // Keep at a stable address. Never move a connected session.
    compositor: etch.EtchCompositor = undefined,
    hub: transport.EtchHub = undefined,
    stream: v2.DualTrackSurface = undefined,
    channel: Fanout = undefined,
    storage: [256]u8 = undefined,
    producer: u32 = 0,
    viewers: [8]Viewer = @splat(.{}),
    allocator: std.mem.Allocator,
    html: Text = "",
    path: Text = "",
    history: std.ArrayList(Text) = .empty,
    fields: std.ArrayList(Field) = .empty,
    journal: FieldJournal = .{},
    // The shared logical highlight. Each browser keeps its own caret.
    focus_control: u32 = 0,
    focus_owner: u32 = 0,
    revision: u64 = 0,
    edits: u64 = 0,
    slide: u32 = 0,
    count: u32 = 0,
    interval: u32 = 0,
    due: f64 = 0,
    reduced: bool = false,
    serial: u64 = 0,
    pending: ?u64 = null,
    going_back: bool = false,
    /// Viewers, bit `id - 1`, whose last delivery failed in the host.
    failed: u8 = 0,

    fn validRoute(path: Text) bool {
        return std.mem.startsWith(u8, path, "/") and @import("etch_dom_patch.zig").isSafeUrlWithMax(path, max_route);
    }

    pub fn connect(self: *Session) !void {
        if (self.producer != 0) {
            for (self.viewers) |viewer| if (viewer.client != 0) transport.disconnectWithFanouts(&self.hub, viewer.client, &.{&self.channel});
            transport.disconnectWithFanouts(&self.hub, self.producer, &.{&self.channel});
        }
        // Fresh fixed storage, an empty hub and one producer need no
        // allocations. Never expose old client IDs during initialization.
        self.viewers = @splat(.{});
        self.failed = 0;
        self.focus_control = 0;
        self.focus_owner = 0;
        self.producer = 0;
        self.compositor.initInPlace(32768, 8192);
        self.hub = transport.EtchHub.init(&self.compositor);
        self.stream.initInPlace(1, .{ .navigate = true, .set_value = true }, .media_frame);
        self.channel = try Fanout.init(&self.hub, &self.stream, &self.storage);
        self.producer = try self.hub.connect();
        try self.channel.subscribe(self.producer);
        try self.announce(self.revision, self.edits, self.slide);
    }

    pub fn attach(self: *Session, id: u32, x: u32, width: u32, height: u32) !void {
        if (id == 0 or id > self.viewers.len or self.viewers[id - 1].client != 0 or width == 0 or height == 0) return error.InvalidViewer;
        if (self.producer == 0) return error.Disconnected;
        if (self.compositor.findSurfaceIndex(id) != null) return error.InvalidViewer;
        if (!self.compositor.outbox.isEmpty()) return error.Busy;
        _ = try self.channel.readPeers(self.producer);
        const next = self.hub.next_client_id;
        const client = try self.hub.connect();
        errdefer {
            self.hub.disconnect(client);
            self.hub.next_client_id = next;
        }
        try self.channel.subscribe(client);
        errdefer self.channel.unsubscribe(client);
        var cmd: protocol.Command = .{ .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = id }, .payload = .{ .create_surface = .{
            .surface_id = id,
            .root_node_id = 100 + id,
            .bounds = .{ @floatFromInt(x), 0, @floatFromInt(width), @floatFromInt(height) },
        } } };
        cmd.finalize();
        _ = try self.compositor.dispatch(&cmd);
        while (self.compositor.popResponse()) |r| if (try r.verify() == .err) return error.InvalidViewer;
        if (self.compositor.findSurfaceIndex(id) == null) return error.InvalidViewer;
        self.viewers[id - 1] = .{ .client = client };
    }

    fn checkInput(self: *const Session, id: u32, revision: u64, token: u64) !void {
        if (id == 0 or id > self.viewers.len or revision == 0 or self.revision != revision) return error.StaleInput;
        const viewer = self.viewers[id - 1];
        if (viewer.client == 0 or viewer.document != revision or viewer.token != token) return error.StaleInput;
        _ = self.channel.readPeers(viewer.client) catch |err| switch (err) {
            error.ClientNotFound, error.NotSubscribed => return error.StaleInput,
            else => return err,
        };
    }

    fn clearEdits(self: *Session) void {
        for (self.fields.items) |field| {
            self.allocator.free(field.key);
            self.allocator.free(field.value);
        }
        self.fields.clearRetainingCapacity();
        self.edits = 0;
        self.journal = .{};
        self.focus_control = 0;
        self.focus_owner = 0;
    }
    pub fn deinit(self: *Session) void {
        self.clearEdits();
        self.fields.deinit(self.allocator);
        self.allocator.free(self.html);
        self.allocator.free(self.path);
        for (self.history.items) |path| self.allocator.free(path);
        self.history.deinit(self.allocator);
    }

    // Never reuse an identity, even after reconnecting or a failed mount.
    fn issue(self: *Session) !u64 {
        self.serial = try std.math.add(u64, self.serial, 1);
        return self.serial;
    }

    /// The URL borrows the target or session storage. Echo the token on
    /// completion, even if a redirect changed the final URL.
    pub const Visit = struct { url: Text, token: u64 };

    pub fn begin(self: *Session, intent: enum { visit, back, refresh }, target: Text) !Visit {
        if (self.pending != null) return error.Busy;
        const url = switch (intent) {
            .visit => target,
            .refresh => self.path,
            .back => if (self.history.items.len == 0) return error.EmptyHistory else self.history.items[self.history.items.len - 1],
        };
        if (!validRoute(url)) return error.InvalidRoute;
        const token = try self.issue();
        self.going_back = intent == .back;
        self.pending = token;
        return .{ .url = url, .token = token };
    }

    /// Start a visit from a viewer's link or form. Only a viewer that shows
    /// the current revision and has received every accepted edit can
    /// navigate; a failed, lagging or retired one cannot.
    pub fn follow(self: *Session, id: u32, revision: u64, token: u64, target: Text) !Visit {
        try self.checkInput(id, revision, token);
        if (self.viewers[id - 1].edits != self.edits) return error.StaleInput;
        return self.begin(.visit, target);
    }

    /// Abandon a visit. The current page is unchanged.
    pub fn cancel(self: *Session, token: u64) bool {
        if (self.pending != token) return false;
        self.pending = null;
        return true;
    }

    pub fn commit(self: *Session, token: u64, path: Text, html: Text, count: u32, first: u32, interval: u32, now: f64) !void {
        if (self.pending != token) return error.StaleVisit;
        if (html.len == 0 or !validRoute(path) or html.len > max_bytes - path.len or count > 32 or first >= @max(1, count) or (count != 0 and interval == 0)) return error.InvalidDocument;
        const due = try deadline(now, @floatFromInt(interval));
        const revision = try std.math.add(u64, self.revision, 1);
        const push = self.path.len > 0 and !self.going_back and !std.mem.eql(u8, self.path, path);
        if (self.going_back and self.history.items.len == 0) return error.EmptyHistory;
        if (self.producer == 0) return error.Disconnected;
        _ = try self.channel.readPeers(self.producer);
        const body = try self.allocator.dupe(u8, html);
        errdefer self.allocator.free(body);
        const route = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(route);
        if (push and self.history.items.len < 64) try self.history.ensureUnusedCapacity(self.allocator, 1);
        // Publish only once every subsequent ownership transfer is infallible.
        try self.announce(revision, 0, first);
        if (self.going_back) self.allocator.free(self.history.pop().?);
        if (push) {
            if (self.history.items.len == 64) self.allocator.free(self.history.orderedRemove(0));
            self.history.appendAssumeCapacity(self.path);
        } else self.allocator.free(self.path);
        self.allocator.free(self.html);
        self.html = body;
        self.path = route;
        self.pending = null;
        self.clearEdits();
        self.revision = revision;
        self.count = count;
        self.slide = first;
        self.interval = interval;
        self.due = due;
    }

    pub fn edit(self: *Session, id: u32, revision: u64, token: u64, key: Text, value: Text, checked: bool) !void {
        try self.checkInput(id, revision, token);
        if (key.len == 0) return error.StaleInput;
        if (key.len > max_bytes or value.len > max_bytes - key.len) return error.FieldLimit;
        var remaining: usize = max_bytes - key.len - value.len;
        var existing: ?usize = null;
        for (self.fields.items, 0..) |field, index| {
            if (std.mem.eql(u8, field.key, key)) {
                if (std.mem.eql(u8, field.value, value) and field.checked == checked) return;
                if (field.version > self.viewers[id - 1].edits) return error.StaleInput;
                existing = index;
            } else {
                const size = field.key.len + field.value.len;
                if (size > remaining) return error.FieldLimit;
                remaining -= size;
            }
        }
        // Replayed toggle events above may echo the current value. Refuse
        // actual changes until the visit commits or is canceled.
        if (self.pending != null) return error.Busy;
        if (existing == null and self.fields.items.len >= max_fields) return error.FieldLimit;
        const version = try std.math.add(u64, self.edits, 1);
        _ = try self.channel.readPeers(self.producer);
        const content = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(content);
        if (existing) |index| {
            const field = &self.fields.items[index];
            try self.announce(self.revision, version, self.slide);
            self.allocator.free(field.value);
            field.value = content;
            field.checked = checked;
            field.version = version;
        } else {
            const saved = try self.allocator.dupe(u8, key);
            errdefer self.allocator.free(saved);
            try self.fields.ensureUnusedCapacity(self.allocator, 1);
            try self.announce(self.revision, version, self.slide);
            self.fields.appendAssumeCapacity(.{ .key = saved, .value = content, .checked = checked, .version = version });
        }
        self.journal.record(version, existing orelse (self.fields.items.len - 1));
        self.edits = version;
    }

    /// Project a logical highlight, versioned with the edits. Blurs from a
    /// former owner or control arrive late and never clear a newer one.
    pub fn focus(self: *Session, id: u32, revision: u64, token: u64, control: u32, active: bool) !void {
        try self.checkInput(id, revision, token);
        if (control == 0) return error.StaleInput;
        const same = self.focus_owner == id and self.focus_control == control;
        if (same == active) return;
        const version = try std.math.add(u64, self.edits, 1);
        _ = try self.channel.readPeers(self.producer);
        try self.announce(self.revision, version, self.slide);
        self.focus_control = if (active) control else 0;
        self.focus_owner = if (active) id else 0;
        self.journal.record(version, FieldJournal.focus_only);
        self.edits = version;
    }

    fn deadline(now: f64, interval: f64) !f64 {
        if (!std.math.isFinite(now)) return error.InvalidTime;
        const due = now + interval;
        if (interval == 0 or due > now) return due;
        const next = std.math.nextAfter(f64, now, std.math.inf(f64));
        if (!std.math.isFinite(next)) return error.InvalidTime;
        return next;
    }

    pub fn select(self: *Session, id: u32, revision: u64, token: u64, index: u32, now: f64) !void {
        try self.checkInput(id, revision, token);
        if (index >= self.count) return error.StaleInput;
        const due = try deadline(now, @floatFromInt(self.interval));
        try self.announce(self.revision, self.edits, index);
        self.slide = index;
        self.due = due;
    }

    /// Restart the slide interval from `now` with the given preference.
    pub fn motion(self: *Session, reduced: bool, now: f64) !void {
        self.due = try deadline(now, @floatFromInt(self.interval));
        self.reduced = reduced;
    }

    pub fn tick(self: *Session, now: f64) !bool {
        if (!std.math.isFinite(now) or !std.math.isFinite(self.due)) return error.InvalidTime;
        if (self.reduced or self.count < 2 or now < self.due) return false;
        const step: f64 = @floatFromInt(self.interval);
        // Reduce both timestamps before subtracting so even extreme jumps
        // preserve phase without overflowing a tick counter.
        const cycle = step * @as(f64, @floatFromInt(self.count));
        const phase = @mod(@rem(now, cycle) - @rem(self.due, cycle), cycle);
        const advance: u32 = @intFromFloat(@floor(phase / step));
        const slide = (self.slide + advance + 1) % self.count;
        const due = try deadline(now, step - @rem(phase, step));
        try self.announce(self.revision, self.edits, slide);
        self.slide = slide;
        self.due = due;
        return true;
    }

    fn announce(self: *Session, revision: u64, edits: u64, slide: u32) !void {
        if (self.producer == 0) return error.Disconnected;
        var packet: [20]u8 = undefined;
        std.mem.writeInt(u64, packet[0..8], revision, .little);
        std.mem.writeInt(u64, packet[8..16], edits, .little);
        std.mem.writeInt(u32, packet[16..20], slide, .little);
        try self.channel.publishPeer(self.producer, &packet);
    }

    /// Discard one viewer's host document after it could not send an edit or
    /// Etch refused it, then remount it with every accepted edit. Other
    /// viewers keep their documents. A failed remount retries on a later delivery.
    pub fn restore(self: *Session, sink: anytype, id: u32) !void {
        if (id == 0 or id > self.viewers.len or self.viewers[id - 1].client == 0) return error.InvalidViewer;
        if (self.revision == 0) return;
        const bit = @as(u8, 1) << @intCast(id - 1);
        self.viewers[id - 1] = .{ .client = self.viewers[id - 1].client };
        self.failed |= bit;
        try self.deliver(sink, id);
        if (self.failed & bit != 0) return error.ProjectionFailed;
    }

    /// Each subscriber has its own delivery cursor. Reconnecting clients get
    /// the full state. Ordinary events emit only the changed properties.
    /// Capture the token from mount(id, revision, token, html) with each
    /// event. A restore replaces this token even at the same revision.
    /// A mount clears the ring; an optional `pub fn highlight(id, control)`
    /// receives the current one, zero for none. It must be public to be seen.
    pub fn flush(self: *Session, sink: anytype) !void {
        return self.deliver(sink, null);
    }
    pub fn deliver(self: *Session, sink: anytype, only: ?u32) !void {
        if (only) |id| {
            if (id == 0 or id > self.viewers.len or self.viewers[id - 1].client == 0) return error.InvalidViewer;
        }
        if (self.revision == 0) return;
        // Validate the entire requested set before advancing any cursor.
        const rev = self.revision;
        const edits = self.edits;
        const slide = self.slide;
        const highlight = self.focus_control;
        const Sink = if (@TypeOf(sink) == type) sink else switch (@typeInfo(@TypeOf(sink))) {
            .pointer => |p| p.child,
            else => @TypeOf(sink),
        };
        for (&self.viewers, 1..) |*v, i| {
            if (v.client == 0 or (only != null and only.? != i)) continue;
            const snapshot = try self.channel.readPeers(v.client);
            const peer = snapshot.slots[self.hub.findClientSlot(self.producer) orelse return error.Disconnected];
            if (peer.client_id != self.producer or peer.value.len != 20) return error.Disconnected;
            const bytes = &peer.value.bytes;
            if (std.mem.readInt(u64, bytes[0..8], .little) != rev or
                std.mem.readInt(u64, bytes[8..16], .little) != edits or
                std.mem.readInt(u32, bytes[16..20], .little) != slide) return error.StalePublication;
        }
        for (&self.viewers, 1..) |*v, i| {
            if (v.client == 0 or (only != null and only.? != i)) continue;
            const id: u32 = @intCast(i);
            const bit = @as(u8, 1) << @intCast(i - 1);
            const delivered = project: {
                if (v.document != rev) {
                    const token = try self.issue();
                    if (!projected(sink.mount(id, rev, token, self.html))) break :project false;
                    v.token = token;
                    v.document = rev;
                    v.edits = 0;
                    v.slide = null;
                    v.highlight = 0;
                }
                if (v.edits != edits) {
                    if (!self.projectFields(sink, id, v.edits, edits)) break :project false;
                    v.edits = edits;
                }
                if (@hasDecl(Sink, "highlight") and v.highlight != highlight) {
                    if (!projected(sink.highlight(id, highlight))) break :project false;
                    v.highlight = highlight;
                }
                if (self.count > 0 and (v.slide == null or v.slide.? != slide)) {
                    if (!projected(sink.present(id, slide))) break :project false;
                    v.slide = slide;
                }
                break :project true;
            };
            // A partial projection leaves the host document unknown. Its next
            // delivery remounts and replays every retained edit; until then
            // its input is stale and other peers continue.
            if (delivered) {
                self.failed &= ~bit;
            } else {
                v.* = .{ .client = v.client };
                self.failed |= bit;
            }
        }
    }

    fn projectFields(self: *Session, sink: anytype, id: u32, cursor: u64, edits: u64) bool {
        const journal = &self.journal;
        if (!journal.covers(cursor, edits, self.fields.items.len)) {
            for (self.fields.items) |field| {
                if (@import("builtin").is_test) journal.inspected += 1;
                if (field.version > cursor and !projected(sink.field(id, field))) return false;
            }
            return true;
        }

        // Collapse repeats and enumerate in insertion order, skipping empty words.
        var words: [max_fields / 64]u64 = @splat(0);
        var occupied: u64 = 0;
        var version = cursor;
        while (version < edits) {
            version += 1;
            const index = journal.slots[@intCast(version % FieldJournal.capacity)];
            if (index == FieldJournal.focus_only) continue;
            words[index / 64] |= @as(u64, 1) << @truncate(index);
            occupied |= @as(u64, 1) << @intCast(index / 64);
        }
        while (occupied != 0) : (occupied &= occupied - 1) {
            const word: usize = @ctz(occupied);
            var bits = words[word];
            while (bits != 0) : (bits &= bits - 1) {
                const index = word * 64 + @ctz(bits);
                if (@import("builtin").is_test) journal.inspected += 1;
                if (!projected(sink.field(id, self.fields.items[index]))) return false;
            }
        }
        return true;
    }

    /// A sink method returns void, or false when the host could not project.
    fn projected(result: anytype) bool {
        return switch (@TypeOf(result)) {
            void => true,
            bool => result,
            else => @compileError("an Etch sink returns void or bool"),
        };
    }
};

test "retained HTML: late subscriber, edits, rejected transitions and replay without another request" {
    const t = std.testing;
    const Trace = struct {
        mounts: [8]u32 = @splat(0),
        slides: [8]u32 = @splat(0),
        writes: [8]u32 = @splat(0),
        value: [8]u8 = @splat(0),
        fn mount(self: *@This(), id: u32, rev: u64, _: u64, body: Text) void {
            std.debug.assert(rev == 1 and std.mem.eql(u8, body, "generated once"));
            self.mounts[id - 1] += 1;
        }
        fn field(self: *@This(), id: u32, f: Field) void {
            std.debug.assert(std.mem.eql(u8, f.key, "42"));
            self.writes[id - 1] += 1;
            self.value[id - 1] = f.value[0];
        }
        fn present(self: *@This(), id: u32, index: u32) void {
            self.slides[id - 1] = index;
        }
    };
    const app = try t.allocator.create(Session);
    defer t.allocator.destroy(app);
    app.* = .{ .allocator = t.allocator };
    defer app.deinit();
    try app.connect();
    try app.attach(1, 0, 1440, 900);
    try app.attach(2, 1440, 768, 1024);
    for (0..20) |_| {
        try t.expectError(error.InvalidViewer, app.attach(1, 0, 100, 100));
        try t.expectError(error.InvalidViewer, app.attach(3, 0, 0, 100));
    }
    const first_visit = try app.begin(.visit, "/");
    try t.expectError(error.Busy, app.begin(.visit, "/again"));
    try app.commit(first_visit.token, "/", "generated once", 4, 0, 6000, 0);
    var trace: Trace = .{};
    try app.flush(&trace);
    try app.edit(1, 1, app.viewers[0].token, "42", "a", false);
    try app.deliver(&trace, 1);
    try app.edit(1, 1, app.viewers[0].token, "42", "b", false);
    try app.select(2, 1, app.viewers[1].token, 2, 5000);
    try t.expect(!try app.tick(6000));
    try t.expect(try app.tick(11000));
    try app.attach(3, 2208, 390, 844);
    try app.flush(&trace);
    try t.expectEqualSlices(u8, "bbb", trace.value[0..3]);
    try t.expectEqualSlices(u32, &.{ 2, 1, 1 }, trace.writes[0..3]);
    try t.expectEqualSlices(u32, &.{ 1, 1, 1 }, trace.mounts[0..3]);
    try t.expectEqualSlices(u32, &.{ 3, 3, 3 }, trace.slides[0..3]);
    try app.edit(3, 1, app.viewers[2].token, "42", "c", false);
    try app.flush(&trace);
    try t.expectEqualSlices(u8, "ccc", trace.value[0..3]);
    try app.edit(2, 1, app.viewers[1].token, "42", "d", false);
    try app.flush(&trace);
    try t.expectEqualSlices(u8, "ddd", trace.value[0..3]);
    const second_visit = try app.begin(.visit, "/invalid");
    try t.expectError(error.InvalidDocument, app.commit(second_visit.token, "/invalid", "", 1, 0, 6000, 12000));
    try t.expect(app.cancel(second_visit.token));
    try t.expectEqual(1, app.revision);
    try t.expectEqualStrings("/", app.path);
    try app.connect();
    try app.attach(1, 0, 320, 700);
    try app.flush(&trace);
    try t.expectEqual('d', trace.value[0]);
    try t.expectEqual(2, trace.mounts[0]);
    try t.expectEqual(3, trace.slides[0]);
    const third_visit = try app.begin(.visit, "/new");
    try app.commit(third_visit.token, "/new", "other", 0, 0, 0, 12000);
    try t.expectEqual(0, app.fields.items.len);
    try t.expectError(error.StaleInput, app.edit(1, 1, app.viewers[0].token, "42", "stale", false));
    try t.expectEqualStrings("/", (try app.begin(.back, "")).url);
}

const TestSink = struct {
    fn mount(_: u32, _: u64, _: u64, _: Text) void {}
    fn field(_: u32, _: Field) void {}
    fn present(_: u32, _: u32) void {}
};

fn testSession() !*Session {
    const app = try std.testing.allocator.create(Session);
    app.* = .{ .allocator = std.testing.allocator };
    return app;
}

test "retained HTML: typed attachment and publication failures leave retryable state" {
    const t = std.testing;
    const app = try testSession();
    defer t.allocator.destroy(app);
    defer app.deinit();
    try t.expectError(error.Disconnected, app.attach(1, 0, 10, 10));
    try app.connect();
    const next = app.hub.next_client_id;
    try t.expectError(error.InvalidViewer, app.attach(1, 0, std.math.maxInt(u32), 10));
    try t.expectEqual(next, app.hub.next_client_id);
    try t.expectEqual(1, app.hub.client_count);
    try t.expectEqual(0, app.compositor.surface_count);
    while (app.hub.client_count < transport.MAX_HUB_CLIENTS) _ = try app.hub.connect();
    try t.expectError(error.HubFull, app.attach(1, 0, 10, 10));
    try t.expectEqual(0, app.compositor.surface_count);
    try app.connect();
    try app.attach(1, 0, 10, 10);
    try app.attach(2, 10, 10, 10);
    try t.expectError(error.InvalidRoute, app.begin(.visit, "//other"));
    const first_visit = try app.begin(.visit, "/a");
    try t.expectError(error.InvalidDocument, app.commit(first_visit.token, "//other", "a", 0, 0, 0, 0));
    try app.commit(first_visit.token, "/a", "a", 0, 0, 0, 0);
    const second_visit = try app.begin(.visit, "/b");
    try app.commit(second_visit.token, "/b", "b", 3, 1, 10, 0);
    try app.flush(TestSink);
    try app.edit(1, 2, app.viewers[0].token, "k", "saved", true);
    try app.edit(1, 2, app.viewers[0].token, "k", "saved", true);
    try t.expectEqual(1, app.edits);
    try t.expectError(error.StaleInput, app.edit(2, 2, app.viewers[1].token, "k", "old", false));
    try app.deliver(TestSink, 1);
    app.channel.unsubscribe(app.viewers[1].client);
    try t.expectError(error.StaleInput, app.select(2, 2, app.viewers[1].token, 0, 1));
    try t.expectError(error.StaleInput, app.edit(2, 2, app.viewers[1].token, "other", "x", false));
    app.channel.incarnation +%= 1;
    try t.expectError(error.ExpiredStream, app.select(1, 2, app.viewers[0].token, 2, 0));
    try t.expectError(error.ExpiredStream, app.edit(1, 2, app.viewers[0].token, "k", "lost", false));
    try t.expectError(error.ExpiredStream, app.attach(3, 20, 10, 10));
    try t.expectEqual(2, app.compositor.surface_count);
    app.channel.incarnation -%= 1;
    try app.select(1, 2, app.viewers[0].token, 2, 0);
    try t.expectError(error.NotSubscribed, app.flush(TestSink));
    try t.expectEqual(1, app.viewers[0].slide.?);
    try app.deliver(TestSink, 1);
    try t.expectEqual(2, app.viewers[0].slide.?);
    try app.announce(2, 1, 0);
    try t.expectError(error.StalePublication, app.deliver(TestSink, 1));
    app.channel.unsubscribe(app.producer);
    try t.expectError(error.NotSubscribed, app.edit(1, 2, app.viewers[0].token, "k", "lost", false));
    try t.expectError(error.NotSubscribed, app.edit(1, 2, app.viewers[0].token, "new", "lost", false));
    try t.expectError(error.NotSubscribed, app.select(1, 2, app.viewers[0].token, 0, 20));
    try t.expectError(error.NotSubscribed, app.tick(11));
    const back = try app.begin(.back, "");
    try t.expectError(error.NotSubscribed, app.commit(back.token, back.url, "a", 0, 0, 0, 0));
    try t.expect(app.pending != null and app.going_back);
    try t.expectEqualStrings("/a", app.history.items[0]);
    try t.expectEqualStrings("/b", app.path);
    try t.expectEqualStrings("b", app.html);
    try t.expectEqual(2, app.revision);
    try t.expectEqual(2, app.slide);
    try t.expectEqual(10, app.due);
    try t.expectEqual(1, app.edits);
    try t.expectEqualStrings("saved", app.fields.items[0].value);
    try app.connect();
    try app.attach(1, 0, 10, 10);
    try t.expectError(error.StaleInput, app.edit(1, 2, app.viewers[0].token, "k", "lost", false));
    try app.flush(TestSink);
    try app.commit(back.token, back.url, "a", 0, 0, 0, 0);
    try t.expectEqual(0, app.history.items.len);
    try t.expectEqualStrings("/a", app.path);
}

fn allocationTrace(allocator: std.mem.Allocator, app: *Session) !void {
    app.* = .{ .allocator = allocator };
    defer app.deinit();
    try app.connect();
    try app.attach(1, 0, 10, 10);
    const first_visit = try app.begin(.visit, "/a");
    try app.commit(first_visit.token, "/a", "first", 0, 0, 0, 0);
    try app.flush(TestSink);
    try app.edit(1, 1, app.viewers[0].token, "key", "value", false);
    try app.flush(TestSink);
    app.edit(1, 1, app.viewers[0].token, "key", "changed", true) catch |err| {
        try std.testing.expectEqualStrings("value", app.fields.items[0].value);
        try std.testing.expectEqual(1, app.edits);
        return err;
    };
    const second_visit = try app.begin(.visit, "/b");
    app.commit(second_visit.token, "/b", "second", 0, 0, 0, 0) catch |err| {
        try std.testing.expectEqualStrings("/a", app.path);
        try std.testing.expectEqualStrings("changed", app.fields.items[0].value);
        try std.testing.expectEqual(0, app.history.items.len);
        return err;
    };
    const path = try app.begin(.back, "");
    app.commit(path.token, path.url, "back", 0, 0, 0, 0) catch |err| {
        try std.testing.expectEqualStrings("/a", app.history.items[0]);
        try std.testing.expectEqualStrings("/b", app.path);
        return err;
    };
}

test "retained HTML: every allocation failure during edits and history transfers" {
    const app = try testSession();
    defer std.testing.allocator.destroy(app);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationTrace, .{app});
}

test "retained HTML: seeded clock replay against integer deadlines and extreme jumps" {
    const t = std.testing;
    const app = try testSession();
    defer t.allocator.destroy(app);
    defer app.deinit();
    try app.connect();
    try app.attach(1, 0, 10, 10);
    var trace: [256]u32 = undefined;
    for (0..2) |pass| {
        const first_visit = try app.begin(.visit, "/slides");
        try t.expectError(error.InvalidTime, app.commit(first_visit.token, "/slides", "slides", 7, 4, 13, std.math.nan(f64)));
        try app.commit(first_visit.token, "/slides", "slides", 7, 4, 13, 0);
        try app.flush(TestSink);
        var random = std.Random.SplitMix64.init(0x6172_0401);
        var now: u64 = 0;
        var due: u64 = 13;
        var slide: u32 = 4;
        var fail = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
        app.allocator = fail.allocator();
        defer app.allocator = t.allocator;
        for (&trace) |*index| {
            now += random.next() % 10000;
            const time: f64 = @floatFromInt(now);
            if (random.next() % 5 == 0) {
                slide = @intCast(random.next() % 7);
                due = now + 13;
                try app.select(1, app.revision, app.viewers[0].token, slide, time);
            }
            try t.expectEqual(now >= due, try app.tick(time));
            if (now >= due) {
                const steps = 1 + (now - due) / 13;
                slide = @intCast((slide + steps) % 7);
                due += steps * 13;
            }
            try app.flush(TestSink);
            try t.expectEqual(slide, app.viewers[0].slide.?);
            try t.expectEqual(@as(f64, @floatFromInt(due)), app.due);
            if (pass == 0) index.* = app.slide else try t.expectEqual(index.*, app.slide);
        }
        try t.expect(!fail.has_induced_failure);
    }
    const before = app.due;
    for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64), std.math.floatMax(f64) }) |bad| {
        try t.expectError(error.InvalidTime, app.select(1, app.revision, app.viewers[0].token, 0, bad));
        try t.expectError(error.InvalidTime, app.tick(bad));
        try t.expectEqual(before, app.due);
    }
    try app.select(1, app.revision, app.viewers[0].token, 0, 0);
    app.reduced = true;
    try t.expect(!try app.tick(0x1p100));
    app.reduced = false;
    try t.expect(try app.tick(0x1p100));
    try t.expectEqual((@as(u128, 1) << 100) / 13 % 7, app.slide);
    try t.expect(app.due > 0x1p100);
    try t.expect(!try app.tick(0x1p100));
}

test "retained HTML: bounded history, field storage and version counters" {
    const t = std.testing;
    const app = try testSession();
    defer t.allocator.destroy(app);
    defer app.deinit();
    try app.connect();
    try app.attach(1, 0, 10, 10);
    for (0..67) |i| {
        var buf: [12]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "/{d}", .{i});
        const first_visit = try app.begin(.visit, path);
        try app.commit(first_visit.token, path, "page", 0, 0, 0, 0);
    }
    try t.expectEqual(64, app.history.items.len);
    try t.expectEqualStrings("/2", app.history.items[0]);
    try app.flush(TestSink);
    const value = try t.allocator.alloc(u8, max_bytes - 1);
    defer t.allocator.free(value);
    @memset(value, 'x');
    try app.edit(1, app.revision, app.viewers[0].token, "k", value, false);
    try t.expectError(error.FieldLimit, app.edit(1, app.revision, app.viewers[0].token, "a", "", false));
    try app.flush(TestSink);
    try app.edit(1, app.revision, app.viewers[0].token, "k", "small", true);
    try app.edit(1, app.revision, app.viewers[0].token, "a", "", false);
    app.edits = std.math.maxInt(u64);
    try t.expectError(error.Overflow, app.edit(1, app.revision, app.viewers[0].token, "b", "", false));
    try t.expectEqual(2, app.fields.items.len);
    app.revision = std.math.maxInt(u64);
    const path = try app.begin(.back, "");
    try t.expectError(error.Overflow, app.commit(path.token, path.url, "other", 0, 0, 0, 0));
    try t.expectEqual(64, app.history.items.len);
    try t.expectEqualStrings("/66", app.path);
}

test "retained HTML: route bound rejects begin and commit before any change" {
    const t = std.testing;
    const Late = struct {
        var html: Text = "";
        fn mount(_: u32, _: u64, _: u64, text: Text) void {
            html = text;
        }
        fn field(_: u32, _: Field) void {}
        fn present(_: u32, _: u32) void {}
    };
    const app = try testSession();
    defer t.allocator.destroy(app);
    defer app.deinit();
    try app.connect();
    try app.attach(1, 0, 10, 10);
    var long: [max_route + 1]u8 = @splat('r');
    long[0] = '/';
    const exact = long[0..max_route];
    const first_visit = try app.begin(.visit, exact);
    try app.commit(first_visit.token, exact, "a", 0, 0, 0, 0);
    try t.expectError(error.InvalidRoute, app.begin(.visit, &long));
    try t.expect(app.pending == null);
    const second_visit = try app.begin(.visit, "/b");
    try app.commit(second_visit.token, "/b", "b", 0, 0, 0, 0);
    const back = try app.begin(.back, "");
    try t.expectEqualStrings(exact, back.url);
    for ([_]Text{ &long, "/b c", "//b", "" }) |bad| try t.expectError(error.InvalidDocument, app.commit(back.token, bad, "x", 0, 0, 0, 0));
    try t.expect(app.pending != null and app.going_back);
    try t.expectEqual(1, app.history.items.len);
    try t.expectEqualStrings(exact, app.history.items[0]);
    try t.expectEqualStrings("/b", app.path);
    try t.expectEqual(2, app.revision);
    try app.attach(2, 10, 10, 10);
    try app.flush(Late);
    try t.expectEqualStrings("b", Late.html);
    try app.commit(back.token, exact, "a", 0, 0, 0, 0);
    try t.expectEqual(0, app.history.items.len);
    try t.expectEqualStrings(exact, app.path);
}

test "retained HTML: logical highlight follows its owner without moving edits or selection" {
    const t = std.testing;
    const Trace = struct {
        rings: [8]u32 = @splat(0),
        calls: [8]u32 = @splat(0),
        writes: [8]u32 = @splat(0),
        slides: [8]u32 = @splat(0),
        // Mounting replaces the document, and with it any ring.
        fn mount(self: *@This(), id: u32, _: u64, _: u64, _: Text) void {
            self.rings[id - 1] = 0;
        }
        fn field(self: *@This(), id: u32, _: Field) void {
            self.writes[id - 1] += 1;
        }
        fn present(self: *@This(), id: u32, index: u32) void {
            self.slides[id - 1] = index;
        }
        pub fn highlight(self: *@This(), id: u32, control: u32) void {
            self.rings[id - 1] = control;
            self.calls[id - 1] += 1;
        }
    };
    const Old = struct {
        writes: u32 = 0,
        fn mount(_: *@This(), _: u32, _: u64, _: u64, _: Text) void {}
        fn field(self: *@This(), _: u32, _: Field) void {
            self.writes += 1;
        }
        fn present(_: *@This(), _: u32, _: u32) void {}
    };
    const app = try testSession();
    defer t.allocator.destroy(app);
    defer app.deinit();
    try app.connect();
    try app.attach(1, 0, 10, 10);
    try app.attach(2, 10, 10, 10);
    const first_visit = try app.begin(.visit, "/form");
    try app.commit(first_visit.token, "/form", "form", 3, 0, 10, 0);
    var trace: Trace = .{};
    var old: Old = .{};
    try app.flush(&trace);
    try t.expectError(error.StaleInput, app.focus(1, 1, app.viewers[0].token, 0, true));
    try t.expectError(error.StaleInput, app.focus(1, 2, app.viewers[0].token, 5, true));
    try t.expectError(error.StaleInput, app.focus(3, 1, app.viewers[2].token, 5, true));
    try t.expectError(error.StaleInput, app.focus(0, 1, 0, 5, true));
    try t.expectEqual(0, app.edits);
    try app.edit(1, 1, app.viewers[0].token, "k", "v", false);
    try app.select(2, 1, app.viewers[1].token, 2, 0);
    var fail = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    app.allocator = fail.allocator();
    try app.focus(1, 1, app.viewers[0].token, 5, true);
    try app.focus(1, 1, app.viewers[0].token, 5, true);
    try t.expectEqual(2, app.edits);
    try t.expectEqual(2, app.slide);
    // Sinks without a highlight still receive every edit.
    try app.deliver(&old, 1);
    try app.deliver(TestSink, 1);
    try t.expectEqual(1, old.writes);
    try app.flush(&trace);
    app.allocator = t.allocator;
    try t.expect(!fail.has_induced_failure);
    try t.expectEqualSlices(u32, &.{ 5, 5 }, trace.rings[0..2]);
    try t.expectEqualSlices(u32, &.{ 0, 1 }, trace.writes[0..2]);
    // A late subscriber gets the field, selection and ring once.
    try app.attach(3, 20, 10, 10);
    try app.flush(&trace);
    try t.expectEqualSlices(u32, &.{ 5, 5, 5 }, trace.rings[0..3]);
    try t.expectEqualSlices(u32, &.{ 1, 1, 1 }, trace.calls[0..3]);
    try t.expectEqualSlices(u32, &.{ 0, 1, 1 }, trace.writes[0..3]);
    try t.expectEqualSlices(u32, &.{ 2, 2 }, trace.slides[1..3]);
    try t.expectEqual(2, app.viewers[0].slide.?);
    // Owner switch. Late blurs from the old owner or old control are no-ops.
    try app.focus(3, 1, app.viewers[2].token, 7, true);
    const edits = app.edits;
    try app.focus(1, 1, app.viewers[0].token, 5, false);
    try app.focus(1, 1, app.viewers[0].token, 7, false);
    try app.focus(3, 1, app.viewers[2].token, 5, false);
    try t.expectEqual(edits, app.edits);
    // Lagging viewers coalesce to the latest ring.
    try app.focus(3, 1, app.viewers[2].token, 8, true);
    try app.focus(3, 1, app.viewers[2].token, 9, true);
    try app.flush(&trace);
    try t.expectEqualSlices(u32, &.{ 9, 9, 9 }, trace.rings[0..3]);
    try t.expectEqualSlices(u32, &.{ 2, 2, 2 }, trace.calls[0..3]);
    try app.focus(1, 1, app.viewers[0].token, 9, true);
    try app.flush(&trace);
    try t.expectEqualSlices(u32, &.{ 2, 2, 2 }, trace.calls[0..3]);
    try app.focus(3, 1, app.viewers[2].token, 9, false);
    try app.focus(1, 1, app.viewers[0].token, 9, false);
    try app.flush(&trace);
    try t.expectEqualSlices(u32, &.{ 0, 0, 0 }, trace.rings[0..3]);
    try t.expectEqualSlices(u32, &.{ 0, 1, 1 }, trace.writes[0..3]);
    // Rejected publications leave the highlight and counters untouched.
    try app.focus(2, 1, app.viewers[1].token, 4, true);
    try app.flush(&trace);
    const before = app.edits;
    app.edits = std.math.maxInt(u64);
    try t.expectError(error.Overflow, app.focus(1, 1, app.viewers[0].token, 6, true));
    try t.expectError(error.Overflow, app.focus(2, 1, app.viewers[1].token, 4, false));
    app.edits = before;
    app.channel.unsubscribe(app.producer);
    try t.expectError(error.NotSubscribed, app.focus(1, 1, app.viewers[0].token, 6, true));
    try t.expectError(error.NotSubscribed, app.focus(2, 1, app.viewers[1].token, 4, false));
    try t.expectEqual(before, app.edits);
    try t.expectEqual(4, app.focus_control);
    try t.expectEqual(2, app.focus_owner);
    // Retired viewers take the ring with them; edits are retained.
    try app.connect();
    try t.expectEqual(0, app.focus_control);
    try t.expectEqual(0, app.focus_owner);
    try t.expectEqual(1, app.fields.items.len);
    try app.attach(1, 0, 10, 10);
    try app.flush(&trace);
    try t.expectEqual(0, trace.rings[0]);
    try t.expectEqual(4, trace.calls[0]);
    try t.expectEqual(1, trace.writes[0]);
    try t.expectError(error.StaleInput, app.focus(2, 1, app.viewers[1].token, 4, false));
    // A new document starts without a ring.
    try app.focus(1, 1, app.viewers[0].token, 6, true);
    try app.flush(&trace);
    try t.expectEqual(6, trace.rings[0]);
    const second_visit = try app.begin(.visit, "/next");
    try app.commit(second_visit.token, "/next", "next", 0, 0, 0, 0);
    try t.expectEqual(0, app.focus_control);
    try app.flush(&trace);
    try t.expectEqual(0, trace.rings[0]);
    try t.expectEqual(5, trace.calls[0]);
    try t.expectError(error.StaleInput, app.focus(1, 1, app.viewers[0].token, 6, false));
}

test "retained HTML: a failed projection keeps its peer retryable without blocking later peers" {
    const t = std.testing;
    const Flaky = struct {
        broken: u32 = 1,
        mounts: [3]u32 = @splat(0),
        writes: [3]u32 = @splat(0),
        slides: [3]u32 = @splat(9),
        fn mount(self: *@This(), id: u32, _: u64, _: u64, _: Text) void {
            self.mounts[id - 1] += 1;
        }
        // A host can lose a control target. Later peers must still receive it.
        fn field(self: *@This(), id: u32, _: Field) bool {
            if (id == self.broken) return false;
            self.writes[id - 1] += 1;
            return true;
        }
        fn present(self: *@This(), id: u32, index: u32) bool {
            self.slides[id - 1] = index;
            return true;
        }
    };
    const app = try testSession();
    defer std.testing.allocator.destroy(app);
    defer app.deinit();
    try app.connect();
    for (1..4) |id| try app.attach(@intCast(id), 0, 100, 100);
    const first_visit = try app.begin(.visit, "/");
    try app.commit(first_visit.token, "/", "doc", 2, 0, 1000, 0);
    var sink: Flaky = .{};
    try app.flush(&sink);
    try t.expectEqual(0, app.failed);
    try app.edit(2, 1, app.viewers[1].token, "k", "v", false);
    try app.flush(&sink);
    // Committed input reached the healthy peers; the failed one is visible.
    try t.expectEqual(1, app.edits);
    try t.expectEqual(0b001, app.failed);
    try t.expectEqualSlices(u32, &.{ 0, 1, 1 }, &sink.writes);
    try t.expectError(error.StaleInput, app.edit(1, 1, app.viewers[0].token, "k", "w", false));
    // Without a new publication, a failing peer is not retried.
    try t.expect(!try app.tick(500));
    try t.expect(try app.tick(1000));
    try app.flush(&sink);
    try t.expectEqual(0b001, app.failed);
    try t.expectEqualSlices(u32, &.{ 2, 1, 1 }, &sink.mounts);
    try t.expectEqualSlices(u32, &.{ 0, 1, 1 }, &sink.slides);
    // The next delivery remounts the recovered peer with every retained edit.
    sink.broken = 0;
    try app.select(3, 1, app.viewers[2].token, 0, 1500);
    try app.flush(&sink);
    try t.expectEqual(0, app.failed);
    try t.expectEqualSlices(u32, &.{ 3, 1, 1 }, &sink.mounts);
    try t.expectEqualSlices(u32, &.{ 1, 1, 1 }, &sink.writes);
    try t.expectEqualSlices(u32, &.{ 0, 0, 0 }, &sink.slides);
    try app.edit(1, 1, app.viewers[0].token, "k", "w", false);
}

test "retained HTML: only current viewers navigate, and a refused edit remounts just its viewer" {
    const t = std.testing;
    const Flaky = struct {
        broken: u32 = 0,
        mounts: [3]u32 = @splat(0),
        values: [3]Text = @splat(""),
        fn mount(self: *@This(), id: u32, _: u64, _: u64, _: Text) bool {
            if (id == self.broken) return false;
            self.mounts[id - 1] += 1;
            self.values[id - 1] = "";
            return true;
        }
        fn field(self: *@This(), id: u32, f: Field) bool {
            if (id == self.broken) return false;
            self.values[id - 1] = f.value;
            return true;
        }
        fn present(_: *@This(), _: u32, _: u32) void {}
    };
    const app = try testSession();
    defer std.testing.allocator.destroy(app);
    defer app.deinit();
    try app.connect();
    for (1..4) |id| try app.attach(@intCast(id), 0, 100, 100);
    const first_visit = try app.begin(.visit, "/");
    try app.commit(first_visit.token, "/", "doc", 0, 0, 0, 0);
    var sink: Flaky = .{ .broken = 2 };
    try app.flush(&sink);
    try t.expectEqual(0b010, app.failed);
    try app.edit(1, 1, app.viewers[0].token, "k", "kept", false);
    try app.flush(&sink);
    // A failed or unknown viewer cannot start a request; a current one can.
    try t.expectError(error.StaleInput, app.follow(2, 1, app.viewers[1].token, "/stale"));
    try t.expectError(error.StaleInput, app.follow(3, 2, app.viewers[2].token, "/stale"));
    try t.expectError(error.StaleInput, app.follow(4, 1, app.viewers[3].token, "/stale"));
    // A viewer that has not yet received an accepted edit or ring cannot navigate.
    try app.edit(1, 1, app.viewers[0].token, "k", "later", false);
    try app.focus(1, 1, app.viewers[0].token, 7, true);
    try app.deliver(&sink, 1);
    try t.expectError(error.StaleInput, app.follow(3, 1, app.viewers[2].token, "/stale"));
    // Late blurs publish nothing, so they never make a delivered viewer lag.
    try app.flush(&sink);
    try app.focus(3, 1, app.viewers[2].token, 7, false);
    try app.focus(1, 1, app.viewers[0].token, 9, false);
    try t.expect(app.pending == null);
    const next_visit = try app.follow(3, 1, app.viewers[2].token, "/next");
    try t.expectEqualStrings("/next", next_visit.url);
    try t.expectError(error.Busy, app.follow(1, 1, app.viewers[0].token, "/other"));
    try t.expect(app.cancel(next_visit.token));
    // A still failing remount stays visible and keeps its input stale.
    try t.expectError(error.ProjectionFailed, app.restore(&sink, 2));
    try t.expectEqual(0b010, app.failed);
    try t.expectError(error.StaleInput, app.edit(2, 1, app.viewers[1].token, "k", "lost", false));
    // Recovery replays only the affected viewer from the accepted edits.
    sink.broken = 0;
    sink.values[0] = "unsent";
    try app.restore(&sink, 2);
    try t.expectEqual(0, app.failed);
    try t.expectEqualSlices(u32, &.{ 1, 1, 1 }, &sink.mounts);
    try t.expectEqualStrings("later", sink.values[1]);
    try app.restore(&sink, 1);
    try t.expectEqualSlices(u32, &.{ 2, 1, 1 }, &sink.mounts);
    try t.expectEqualStrings("later", sink.values[0]);
    try t.expectEqual(3, app.edits);
    try t.expectError(error.InvalidViewer, app.restore(&sink, 4));
    try app.edit(2, 1, app.viewers[1].token, "k", "next", false);
}

test "retained HTML: cancel and reduced motion stay in the session" {
    const t = std.testing;
    const app = try testSession();
    defer std.testing.allocator.destroy(app);
    defer app.deinit();
    const first_visit = try app.begin(.visit, "/");
    try t.expect(app.cancel(first_visit.token));
    try t.expect(app.pending == null);
    try t.expectError(error.InvalidTime, app.motion(true, std.math.nan(f64)));
    try t.expect(!app.reduced);
    try app.motion(true, 10);
    try t.expect(app.reduced);
    try t.expectEqual(10, app.due);
}

test "retained HTML: retired mounts and canceled visits stay stale across replay and retry" {
    const t = std.testing;
    const app = try testSession();
    defer t.allocator.destroy(app);
    defer app.deinit();
    try app.connect();
    try app.attach(1, 0, 10, 10);
    const first = try app.begin(.visit, "/");
    try app.commit(first.token, first.url, "page", 2, 0, 100, 0);
    var sink = struct {
        token: u64 = 0,
        fn mount(self: *@This(), _: u32, _: u64, token: u64, _: Text) void {
            self.token = token;
        }
        fn field(_: *@This(), _: u32, _: Field) void {}
        fn present(_: *@This(), _: u32, _: u32) void {}
    }{};
    try app.flush(&sink);
    const old = sink.token;
    try app.edit(1, 1, old, "k", "saved", false);
    try app.restore(&sink, 1);
    try t.expectError(error.StaleInput, app.follow(1, 1, old, "/next"));
    try t.expectError(error.StaleInput, app.edit(1, 1, old, "k", "late", false));
    try t.expectError(error.StaleInput, app.focus(1, 1, old, 5, true));
    try t.expectError(error.StaleInput, app.select(1, 1, old, 1, 0));
    const canceled = try app.follow(1, 1, sink.token, "/next");
    try t.expectError(error.Busy, app.edit(1, 1, sink.token, "k", "lost", false));
    try t.expect(app.cancel(canceled.token));
    try t.expectEqualStrings("saved", app.fields.items[0].value);
    try app.edit(1, 1, sink.token, "k", "retry", false);
    try app.flush(&sink);
    const retry = try app.follow(1, 1, sink.token, "/next");
    try t.expect(!app.cancel(canceled.token));
    try t.expectError(error.StaleVisit, app.commit(canceled.token, canceled.url, "late", 0, 0, 0, 0));
    try t.expectError(error.Busy, app.edit(1, 1, sink.token, "other", "lost", false));
    try app.focus(1, 1, sink.token, 5, true);
    try app.select(1, 1, sink.token, 1, 0);
    try t.expectEqualStrings("retry", app.fields.items[0].value);
    try app.commit(retry.token, "/redirect", "new", 0, 0, 0, 0);
    try t.expectEqualStrings("/redirect", app.path);
    try t.expectEqual(1, app.history.items.len);
}

test "retained HTML: a highlight changed during projection arrives on the next flush" {
    const t = std.testing;
    const app = try testSession();
    defer t.allocator.destroy(app);
    defer app.deinit();
    try app.connect();
    try app.attach(1, 0, 10, 10);
    const visit = try app.begin(.visit, "/");
    try app.commit(visit.token, "/", "page", 0, 0, 0, 0);
    try app.flush(TestSink);
    var sink = struct {
        session: *Session,
        applied: u32 = 0,
        fn mount(_: *@This(), _: u32, _: u64, _: u64, _: Text) void {}
        fn field(_: *@This(), _: u32, _: Field) void {}
        fn present(_: *@This(), _: u32, _: u32) void {}
        pub fn highlight(self: *@This(), id: u32, control: u32) void {
            self.applied = control;
            if (control == 5) self.session.focus(id, 1, self.session.viewers[0].token, 7, true) catch unreachable;
        }
    }{ .session = app };
    try app.focus(1, 1, app.viewers[0].token, 5, true);
    try app.flush(&sink);
    try t.expectEqual(5, sink.applied);
    try app.flush(&sink);
    try t.expectEqual(7, sink.applied);
}

test "retained HTML: seeded sparse delivery, checkpoint boundary and independent retries" {
    const t = std.testing;
    const n = 512;
    const Reader = struct {
        cursor: u64 = 0,
        mounts: usize = 0,
        writes: usize = 0,
        fail_at: ?usize = null,
        seen: [n]u64 = undefined,

        fn mount(self: *@This(), _: u32, _: u64, _: u64, _: Text) void {
            self.mounts += 1;
        }
        fn field(self: *@This(), _: u32, f: Field) bool {
            self.seen[self.writes] = f.version;
            self.writes += 1;
            return self.fail_at != self.writes;
        }
        fn present(_: *@This(), _: u32, _: u32) void {}

        fn check(self: *@This(), app: *Session, id: u32, versions: []const u64, clock: u64) !usize {
            self.writes = 0;
            app.journal.inspected = 0;
            try app.deliver(self, id);
            var expected: usize = 0;
            for (versions) |version| {
                if (version <= self.cursor) continue;
                try t.expect(expected < self.writes);
                try t.expectEqual(version, self.seen[expected]);
                expected += 1;
                if (self.fail_at == expected) break;
            }
            try t.expectEqual(expected, self.writes);
            self.cursor = if (self.fail_at != null) 0 else clock;
            try t.expectEqual(self.cursor, app.viewers[id - 1].edits);
            return app.journal.inspected;
        }
    };
    const app = try testSession();
    defer t.allocator.destroy(app);
    defer app.deinit();
    try app.connect();
    for (1..4) |id| try app.attach(@intCast(id), 0, 10, 10);
    const visit = try app.begin(.visit, "/");
    try app.commit(visit.token, "/", "page", 0, 0, 0, 0);
    try app.flush(TestSink);
    const token = app.viewers[0].token;
    var versions: [n]u64 = undefined;
    var clock: u64 = 0;
    var fast = Reader{};
    var scan = Reader{};
    for (&versions, 0..) |*version, i| {
        clock += 1;
        try app.edit(1, 1, token, std.mem.asBytes(&i), "", false);
        version.* = clock;
        if (i == 15) try t.expectEqual(16, try fast.check(app, 2, versions[0..16], clock));
        if (i == 16) try t.expectEqual(17, try fast.check(app, 2, versions[0..17], clock));
    }
    try app.deliver(TestSink, 1);
    _ = try fast.check(app, 2, &versions, clock);
    _ = try scan.check(app, 3, &versions, clock);

    var seed: u32 = 823;
    for ([_]usize{ 128, 129, 1, 7, 63, 128, 2, 9 }) |lag| {
        for (0..lag) |i| {
            seed = seed *% 1664525 +% 1013904223;
            const index: usize = if (i == 0) n - 1 else (seed >> 16) % 8 * 64;
            clock += 1;
            try app.edit(1, 1, token, std.mem.asBytes(&index), std.mem.asBytes(&clock), false);
            versions[index] = clock;
            try app.deliver(TestSink, 1);
        }
        const inspected = try fast.check(app, 2, &versions, clock);
        try t.expectEqual(if (lag > 128) @as(usize, n) else fast.writes, inspected);
        if (lag == 128) try t.expectEqual(9, inspected);
        try t.expectEqual(0, try fast.check(app, 2, &versions, clock));

        // Force a gap for the reference viewer on exactly the same edits.
        const retained = app.journal.retained;
        app.journal.retained = 0;
        try t.expectEqual(n, try scan.check(app, 3, &versions, clock));
        app.journal.retained = retained;
    }
    try app.focus(1, 1, token, 42, true);
    clock += 1;
    try t.expectEqual(0, try fast.check(app, 2, &versions, clock));
    try app.attach(4, 0, 10, 10);
    var late = Reader{};
    try t.expectEqual(n, try late.check(app, 4, &versions, clock));
    for ([_]usize{ 400, 8 }) |index| {
        clock += 1;
        try app.edit(1, 1, token, std.mem.asBytes(&index), "new", true);
        versions[index] = clock;
    }
    fast.fail_at = 2;
    try t.expectEqual(2, try fast.check(app, 2, &versions, clock));
    try t.expectEqual(2, try late.check(app, 4, &versions, clock));
    fast.fail_at = null;
    try t.expectEqual(n, try fast.check(app, 2, &versions, clock));
    try t.expectEqual(1, fast.mounts);
    try t.expectEqual(1, late.mounts);

    try app.connect();
    try app.attach(1, 0, 10, 10);
    try app.attach(2, 0, 10, 10);
    fast.cursor = 0;
    try t.expectEqual(n, try fast.check(app, 2, &versions, clock));
    try t.expectEqual(2, fast.mounts);
    const next = try app.begin(.visit, "/next");
    try app.commit(next.token, "/next", "next", 0, 0, 0, 0);
    try t.expectEqual(0, app.journal.retained);
    try app.deliver(TestSink, 1);
    try app.edit(1, 2, app.viewers[0].token, "fresh", "first", false);
    fast.cursor = 0;
    try t.expectEqual(1, try fast.check(app, 2, &.{1}, 1));
    try t.expectEqual(3, fast.mounts);
}
