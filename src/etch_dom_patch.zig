const std = @import("std");
const assert = std.debug.assert;

pub const DOM_PATCH_WIRE_MAGIC: u16 = 0xB0D7;
pub const MAX_PATCH_TEXT: usize = 92;
pub const MAX_ROUTE_LEN: usize = 92;
pub const MAX_META_URL_LEN: usize = 2048;
pub const MAX_HREFS: usize = 64;

pub const PatchOp = enum(u8) {
    noop = 0,
    set_text = 1,
    set_checked = 2,
    set_focus = 3,
    set_rect = 4,
    insert_node = 5,
    remove_node = 6,
    set_href = 7,
    push_route = 8,
    replace_route = 9,
    mount_island = 10,
    resync = 11,
    remove_surface = 12,
};

pub fn utf8SafePrefix(src: []const u8, max_len: usize) []const u8 {
    if (src.len <= max_len) return src;
    var n = max_len;
    while (n > 0 and (src[n] & 0xC0) == 0x80) : (n -= 1) {}
    return src[0..n];
}

pub const DomPatch = extern struct {
    magic: u16 = DOM_PATCH_WIRE_MAGIC,
    op: u8 = @backingInt(PatchOp.noop),
    role: u8 = 0,
    node_id: u32 = 0,
    parent_id: u32 = 0,
    surface_id: u32 = 0,
    rect: [4]f32 = .{ 0, 0, 0, 0 },
    /// Flags bit 0 = checked, bit 1 = focusable, bit 2 = focused, bit 5 = toggled.
    flags: u8 = 0,
    text_len: u8 = 0,
    _pad: [2]u8 = .{ 0, 0 },
    text: [MAX_PATCH_TEXT]u8 = @splat(0),

    pub const FLAG_CHECKED: u8 = 1 << 0;
    pub const FLAG_FOCUSABLE: u8 = 1 << 1;
    pub const FLAG_FOCUSED: u8 = 1 << 2;
    pub const FLAG_RESYNC_BEGIN: u8 = 1 << 3;
    pub const FLAG_RESYNC_END: u8 = 1 << 4;
    pub const FLAG_TOGGLED: u8 = 1 << 5;

    pub fn initText(op: PatchOp, node_id: u32, parent_id: u32, surface_id: u32, role: u8, flags: u8, rect: [4]f32, text: []const u8) DomPatch {
        var p: DomPatch = .{
            .op = @backingInt(op),
            .role = role,
            .node_id = node_id,
            .parent_id = parent_id,
            .surface_id = surface_id,
            .rect = rect,
            .flags = flags,
        };
        const safe = utf8SafePrefix(text, p.text.len);
        if (safe.len > 0) @memcpy(p.text[0..safe.len], safe);
        p.text_len = @intCast(safe.len);
        return p;
    }

    pub fn textSlice(self: *const DomPatch) []const u8 {
        const n: usize = @min(@as(usize, self.text_len), self.text.len);
        return self.text[0..n];
    }

    pub fn asBytes(self: *const DomPatch) *const [128]u8 {
        return std.mem.asBytes(self);
    }
};

comptime {
    assert(@sizeOf(DomPatch) == 128);
}

pub fn isSafeUrlWithMax(url: []const u8, max_len: usize) bool {
    if (url.len == 0 or url.len > max_len) return false;
    for (url) |ch| {
        if (ch <= 0x20 or ch >= 0x7F or ch == '<' or ch == '>' or ch == '"' or ch == '\'' or ch == '\\') {
            return false;
        }
    }
    if (url[0] == '/' and !(url.len >= 2 and url[1] == '/')) return true;
    if (url[0] == '#') return true;
    if (std.mem.startsWith(u8, url, "https://") or std.mem.startsWith(u8, url, "http://")) return true;
    return false;
}

/// Validates that a wire-bounded URL/href uses a safe scheme (`/`, `#`, `https://`, `http://`)
/// within the 92-byte `MAX_ROUTE_LEN` wire payload limit.
pub fn isSafeUrl(url: []const u8) bool {
    return isSafeUrlWithMax(url, MAX_ROUTE_LEN);
}

/// Validates caller-owned SSR metadata URLs (`canonical_url`, `og_image`) up to `MAX_META_URL_LEN`.
pub fn isSafeMetaUrl(url: []const u8) bool {
    return isSafeUrlWithMax(url, MAX_META_URL_LEN);
}

/// Validates script/asset URLs for SSR hydration tags up to `MAX_META_URL_LEN`,
/// additionally allowing relative `./<path>` module references without `..` traversal segments.
pub fn isSafeScriptUrl(url: []const u8) bool {
    if (isSafeMetaUrl(url)) return true;
    if (!std.mem.startsWith(u8, url, "./") or url.len <= 2 or url.len > MAX_META_URL_LEN) return false;
    for (url) |ch| {
        if (ch <= 0x20 or ch >= 0x7F or ch == '<' or ch == '>' or ch == '"' or ch == '\'' or ch == '\\') {
            return false;
        }
    }
    if (std.mem.indexOf(u8, url, "..") != null) return false;
    if (std.mem.indexOf(u8, url, "//") != null) return false;
    return true;
}

pub const NodeHrefTable = struct {
    pub const Entry = struct {
        occupied: bool = false,
        node_id: u32 = 0,
        len: u8 = 0,
        buf: [MAX_ROUTE_LEN]u8 = @splat(0),

        pub fn slice(self: *const Entry) []const u8 {
            const n: usize = @min(@as(usize, self.len), self.buf.len);
            return self.buf[0..n];
        }
    };

    entries: [MAX_HREFS]Entry = @splat(.{}),

    pub fn clear(self: *NodeHrefTable) void {
        for (&self.entries) |*e| e.* = .{};
    }

    pub fn get(self: *const NodeHrefTable, node_id: u32) ?[]const u8 {
        if (node_id == 0) return null;
        for (&self.entries) |*e| {
            if (e.occupied and e.node_id == node_id) return e.slice();
        }
        return null;
    }

    pub fn set(self: *NodeHrefTable, node_id: u32, href: []const u8) error{ InvalidUrl, TableFull }!void {
        if (node_id == 0 or !isSafeUrl(href)) return error.InvalidUrl;
        var tmp: [MAX_ROUTE_LEN]u8 = @splat(0);
        @memcpy(tmp[0..href.len], href);
        const hlen: u8 = @intCast(href.len);

        var free_slot: ?usize = null;
        for (&self.entries, 0..) |*e, idx| {
            if (e.occupied and e.node_id == node_id) {
                e.buf = tmp;
                e.len = hlen;
                return;
            }
            if (!e.occupied and free_slot == null) free_slot = idx;
        }
        const slot = free_slot orelse return error.TableFull;
        self.entries[slot] = .{
            .occupied = true,
            .node_id = node_id,
            .len = hlen,
            .buf = tmp,
        };
    }

    pub fn remove(self: *NodeHrefTable, node_id: u32) void {
        for (&self.entries) |*e| {
            if (e.occupied and e.node_id == node_id) e.* = .{};
        }
    }
};

pub fn DomPatchRing(comptime capacity: usize) type {
    comptime {
        assert(capacity >= 8 and capacity <= 4096);
    }
    return struct {
        const Self = @This();

        items: [capacity]DomPatch = @splat(.{}),
        head: usize = 0,
        tail: usize = 0,
        count: usize = 0,
        dropped: u64 = 0,
        overflowed: bool = false,

        pub fn clear(self: *Self) void {
            self.head = 0;
            self.tail = 0;
            self.count = 0;
            self.dropped = 0;
            self.overflowed = false;
        }

        fn compactForResync(self: *Self, reserve_for_incoming_route: usize) void {
            const max_kept: usize = capacity - 1 - reserve_for_incoming_route;
            var kept: [capacity]DomPatch = undefined;
            var kept_count: usize = 0;
            while (self.count > 0) {
                const p = self.items[self.head];
                self.head = (self.head + 1) % capacity;
                self.count -= 1;
                if (p.op == @backingInt(PatchOp.push_route) or p.op == @backingInt(PatchOp.replace_route)) {
                    if (kept_count < max_kept) {
                        kept[kept_count] = p;
                        kept_count += 1;
                    } else if (max_kept > 0) {
                        var shift: usize = 1;
                        while (shift < kept_count) : (shift += 1) {
                            kept[shift - 1] = kept[shift];
                        }
                        kept[kept_count - 1] = p;
                    }
                }
            }
            self.head = 0;
            self.tail = 0;
            self.count = 0;
            var i: usize = 0;
            while (i < kept_count) : (i += 1) {
                self.items[self.tail] = kept[i];
                self.tail = (self.tail + 1) % capacity;
                self.count += 1;
            }
            const resync_patch = DomPatch.initText(.resync, 0, 0, 0, 0, 0, .{ 0, 0, 0, 0 }, "");
            self.items[self.tail] = resync_patch;
            self.tail = (self.tail + 1) % capacity;
            self.count += 1;
            self.overflowed = true;
        }

        pub fn markResync(self: *Self) void {
            self.compactForResync(0);
        }

        pub fn len(self: *const Self) usize {
            return self.count;
        }

        pub fn push(self: *Self, patch: DomPatch) bool {
            if (self.count >= capacity) {
                const is_route = (patch.op == @backingInt(PatchOp.push_route) or patch.op == @backingInt(PatchOp.replace_route));
                self.dropped += 1;
                self.compactForResync(if (is_route) 1 else 0);
                if (is_route) {
                    assert(self.count < capacity);
                    self.items[self.tail] = patch;
                    self.tail = (self.tail + 1) % capacity;
                    self.count += 1;
                }
                return false;
            }
            self.items[self.tail] = patch;
            self.tail = (self.tail + 1) % capacity;
            self.count += 1;
            return true;
        }

        pub fn pop(self: *Self) ?DomPatch {
            if (self.count == 0) return null;
            const out = self.items[self.head];
            self.head = (self.head + 1) % capacity;
            self.count -= 1;
            if (self.count == 0) self.overflowed = false;
            return out;
        }

        pub fn drainBytes(self: *Self, out_bytes: []u8) usize {
            const max_frames = out_bytes.len / @sizeOf(DomPatch);
            if (max_frames == 0) return 0;
            var written: usize = 0;
            while (written < max_frames) {
                const p = self.pop() orelse break;
                const off = written * @sizeOf(DomPatch);
                @memcpy(out_bytes[off .. off + @sizeOf(DomPatch)], p.asBytes());
                written += 1;
            }
            if (self.count == 0) self.overflowed = false;
            return written * @sizeOf(DomPatch);
        }
    };
}

pub const RouteState = struct {
    buf: [MAX_ROUTE_LEN]u8 = @splat(0),
    len: u8 = 0,
    generation: u32 = 0,

    pub fn initRoot() RouteState {
        var r: RouteState = .{};
        r.buf[0] = '/';
        r.len = 1;
        return r;
    }

    pub fn pathSlice(self: *const RouteState) []const u8 {
        const n: usize = @min(@as(usize, self.len), self.buf.len);
        return if (n == 0) "/" else self.buf[0..n];
    }

    pub fn setPath(self: *RouteState, path: []const u8) error{InvalidRoute}!bool {
        if (path.len == 0 or path.len > MAX_ROUTE_LEN or path[0] != '/') return error.InvalidRoute;
        if (path.len >= 2 and path[1] == '/') return error.InvalidRoute;
        for (path) |ch| {
            if (ch <= 0x20 or ch >= 0x7F or ch == '<' or ch == '>' or ch == '"' or ch == '\'' or ch == '\\') {
                return error.InvalidRoute;
            }
        }
        var tmp: [MAX_ROUTE_LEN]u8 = @splat(0);
        @memcpy(tmp[0..path.len], path);
        const plen: u8 = @intCast(path.len);
        const changed = !std.mem.eql(u8, self.pathSlice(), tmp[0..plen]);
        if (!changed) return false;
        self.buf = tmp;
        self.len = plen;
        self.generation +%= 1;
        return true;
    }
};

pub const SsrPageMeta = struct {
    title: []const u8 = "Burin",
    description: []const u8 = "",
    canonical_url: []const u8 = "",
    og_image: []const u8 = "",
    lang: []const u8 = "en",
    dark_mode: bool = true,
    include_base_css: bool = true,
    hydration_script_src: []const u8 = "",
};

test "dom patch ring preserves 128-byte wire layout, FIFO order, drainBytes, safe URL checks, and NodeHrefTable" {
    var ring: DomPatchRing(16) = .{};
    const p1 = DomPatch.initText(.insert_node, 101, 100, 10, 1, DomPatch.FLAG_FOCUSABLE, .{ 12, 24, 140, 36 }, "Deploy Production Build");
    const p2 = DomPatch.initText(.set_checked, 101, 100, 10, 2, DomPatch.FLAG_CHECKED, .{ 0, 0, 0, 0 }, "");
    try std.testing.expect(ring.push(p1));
    try std.testing.expect(ring.push(p2));
    try std.testing.expectEqual(@as(usize, 2), ring.len());

    var wire: [384]u8 = @splat(0);
    const nbytes = ring.drainBytes(&wire);
    try std.testing.expectEqual(@as(usize, 256), nbytes);
    try std.testing.expectEqual(@as(usize, 0), ring.len());

    const decoded = std.mem.bytesToValue(DomPatch, wire[0..@sizeOf(DomPatch)]);
    try std.testing.expectEqual(DOM_PATCH_WIRE_MAGIC, decoded.magic);
    try std.testing.expectEqual(@as(u32, 101), decoded.node_id);
    try std.testing.expectEqualStrings("Deploy Production Build", decoded.textSlice());

    try std.testing.expect(isSafeUrl("/docs/getting-started"));
    try std.testing.expect(isSafeUrl("https://example.com/app"));
    try std.testing.expect(!isSafeUrl("javascript:alert(1)"));
    try std.testing.expect(!isSafeUrl("//evil.example/x"));
    try std.testing.expect(!isSafeUrl("data:text/html,<script>"));
    try std.testing.expect(isSafeMetaUrl("https://example.com/very/long/canonical/path/that/exceeds/ninety/two/bytes/for/ssr/seo/metadata/projection/index.html"));

    var hrefs: NodeHrefTable = .{};
    try hrefs.set(42, "/docs/api");
    try std.testing.expectEqualStrings("/docs/api", hrefs.get(42).?);
    // Self-borrowed slice and prefix must not alias or zero-corrupt.
    try hrefs.set(42, hrefs.get(42).?);
    try std.testing.expectEqualStrings("/docs/api", hrefs.get(42).?);
    try hrefs.set(42, hrefs.get(42).?[0..5]);
    try std.testing.expectEqualStrings("/docs", hrefs.get(42).?);
    try std.testing.expectError(error.InvalidUrl, hrefs.set(43, "javascript:void(0)"));
    hrefs.remove(42);
    try std.testing.expect(hrefs.get(42) == null);

    try std.testing.expect(isSafeScriptUrl("./burin_dom.mjs"));
    try std.testing.expect(!isSafeScriptUrl("../secret.mjs"));

    var route = RouteState.initRoot();
    try std.testing.expect(try route.setPath("/projects/burin/overview"));
    try std.testing.expectEqualStrings("/projects/burin/overview", route.pathSlice());
    // Self-borrowed slice and prefix must not alias or zero-corrupt.
    try std.testing.expect(!(try route.setPath(route.pathSlice())));
    try std.testing.expectEqualStrings("/projects/burin/overview", route.pathSlice());
    try std.testing.expect(try route.setPath(route.pathSlice()[0..9]));
    try std.testing.expectEqualStrings("/projects", route.pathSlice());
    try std.testing.expectError(error.InvalidRoute, route.setPath("//protocol-relative"));

    var small_ring: DomPatchRing(8) = .{};
    var idx: u32 = 0;
    while (idx < 9) : (idx += 1) {
        _ = small_ring.push(DomPatch.initText(.set_text, idx + 1, 0, 0, 3, 0, .{ 0, 0, 0, 0 }, "x"));
    }
    try std.testing.expect(small_ring.overflowed);
    var resync_wire: [256]u8 = @splat(0);
    const rbytes = small_ring.drainBytes(&resync_wire);
    try std.testing.expectEqual(@as(usize, 128), rbytes);
    const rpatch = std.mem.bytesToValue(DomPatch, resync_wire[0..128]);
    try std.testing.expectEqual(@backingInt(PatchOp.resync), rpatch.op);
    try std.testing.expect(!small_ring.overflowed);

    // Overflowing a ring full of route patches must preserve the newest incoming route patch.
    var route_ring: DomPatchRing(8) = .{};
    var r_idx: u32 = 0;
    while (r_idx < 9) : (r_idx += 1) {
        var rbuf: [16]u8 = undefined;
        const rpath = try std.fmt.bufPrint(&rbuf, "/r/{d}", .{r_idx});
        _ = route_ring.push(DomPatch.initText(.push_route, 0, 0, 0, 0, 0, .{ 0, 0, 0, 0 }, rpath));
    }
    var route_wire: [1024]u8 = @splat(0);
    const rr_bytes = route_ring.drainBytes(&route_wire);
    try std.testing.expectEqual(@as(usize, 8 * 128), rr_bytes);
    const last_patch = std.mem.bytesToValue(DomPatch, route_wire[7 * 128 .. 8 * 128]);
    try std.testing.expectEqual(@backingInt(PatchOp.push_route), last_patch.op);
    try std.testing.expectEqualStrings("/r/8", last_patch.textSlice());
}
