const std = @import("std");
const protocol = @import("protocol.zig");
const layout = @import("layout.zig");
const apps_etch = @import("apps_etch.zig");
const dom_patch = @import("etch_dom_patch.zig");

pub const WasmJsonWriter = struct {
    buf: []u8,
    pos: usize = 0,

    pub fn writeAll(self: *WasmJsonWriter, bytes: []const u8) error{NoSpaceLeft}!void {
        if (self.pos + bytes.len > self.buf.len) return error.NoSpaceLeft;
        @memcpy(self.buf[self.pos .. self.pos + bytes.len], bytes);
        self.pos += bytes.len;
    }

    pub fn writeByte(self: *WasmJsonWriter, b: u8) error{NoSpaceLeft}!void {
        if (self.pos >= self.buf.len) return error.NoSpaceLeft;
        self.buf[self.pos] = b;
        self.pos += 1;
    }

    pub fn print(self: *WasmJsonWriter, comptime fmt: []const u8, args: anytype) error{NoSpaceLeft}!void {
        const written = std.fmt.bufPrint(self.buf[self.pos..], fmt, args) catch return error.NoSpaceLeft;
        self.pos += written.len;
    }
};

pub const WasmChunkedWriter = struct {
    buf: []u8,
    skip: usize = 0,
    seen: usize = 0,
    pos: usize = 0,

    pub fn writeAll(self: *WasmChunkedWriter, bytes: []const u8) error{NoSpaceLeft}!void {
        const start = self.seen;
        const end = start + bytes.len;
        self.seen = end;
        if (end <= self.skip) return;
        const src_off = if (self.skip > start) self.skip - start else 0;
        const avail = self.buf.len - self.pos;
        if (avail == 0) return;
        const copy_len = @min(avail, bytes.len - src_off);
        @memcpy(self.buf[self.pos .. self.pos + copy_len], bytes[src_off .. src_off + copy_len]);
        self.pos += copy_len;
    }

    pub fn writeByte(self: *WasmChunkedWriter, b: u8) error{NoSpaceLeft}!void {
        return self.writeAll(&.{b});
    }

    pub fn print(self: *WasmChunkedWriter, comptime fmt: []const u8, args: anytype) error{NoSpaceLeft}!void {
        var tmp: [512]u8 = undefined;
        const written = std.fmt.bufPrint(&tmp, fmt, args) catch return error.NoSpaceLeft;
        return self.writeAll(written);
    }
};

const DomResyncCursor = struct {
    active: bool = false,
    emitted_begin: bool = false,
    order_pos: u32 = 0,
    href_pos: u32 = 0,
    emitted_focus: bool = false,
    pending_routes: [32]dom_patch.DomPatch = undefined,
    pending_route_len: u8 = 0,
    pending_route_pos: u8 = 0,
};

/// Zero-heap Etch DOM patch, SSR HTML5, semantic JSON, and paginated resync bridge
/// owned in static BSS by the WASM C-ABI facade.
pub const EtchDomBridge = struct {
    etch: apps_etch.EtchStudioState = undefined,
    json_buf: [4096]u8 = @splat(0),
    html_buf: [16384]u8 = @splat(0),
    dom_patch_buf: [128 * 64]u8 = @splat(0),
    dom_resync: DomResyncCursor = .{},
    initialized: bool = false,

    pub fn init(self: *EtchDomBridge) void {
        const was_resyncing = self.initialized and self.dom_resync.active;
        self.etch.init();
        self.dom_resync = .{};
        self.initialized = true;
        if (was_resyncing) {
            self.beginResync();
        }
    }

    pub fn jsonBufPtr(self: *const EtchDomBridge) [*]const u8 {
        return &self.json_buf;
    }

    pub fn htmlBufPtr(self: *const EtchDomBridge) [*]const u8 {
        return &self.html_buf;
    }

    pub fn domPatchBufPtr(self: *const EtchDomBridge) [*]const u8 {
        return &self.dom_patch_buf;
    }

    pub fn dispatchBytes(self: *EtchDomBridge, cmd_bytes: *const [128]u8) i32 {
        const count = self.etch.comp.dispatchBytes(cmd_bytes) catch return -2;
        return @intCast(count);
    }

    pub fn popResponse(self: *EtchDomBridge, resp_out: *[128]u8) i32 {
        const resp = self.etch.comp.popResponse() orelse return 0;
        resp_out.* = resp.toBytes();
        return 1;
    }

    pub fn stateHash64(self: *const EtchDomBridge) u64 {
        return self.etch.comp.stateHash64();
    }

    pub fn semanticJson(self: *EtchDomBridge) u32 {
        var w: WasmJsonWriter = .{ .buf = &self.json_buf };
        self.etch.comp.writeSemanticJson(&w) catch return 0;
        return @intCast(w.pos);
    }

    pub fn initWebDemo(self: *EtchDomBridge) i32 {
        const was_resyncing = self.initialized and self.dom_resync.active;
        self.etch.comp.initInPlace(960, 540);
        self.dom_resync = .{};
        self.initialized = true;

        var t1: [31]u8 = @splat(0);
        @memcpy(t1[0..3], "web");
        var seq: u32 = 1;
        var cmd: protocol.Command = .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = seq },
            .payload = .{ .create_surface = .{
                .surface_id = 1,
                .root_node_id = 10,
                .bounds = .{ 0, 0, 960, 540 },
                .title_len = 3,
                .title = t1,
            } },
        };
        cmd.finalize();
        _ = self.etch.comp.dispatch(&cmd) catch return -1;
        seq += 1;

        const specs = [_]struct { id: u32, role: layout.Role, text: []const u8, checked: bool }{
            .{ .id = 11, .role = .heading, .text = "burin", .checked = false },
            .{ .id = 12, .role = .link, .text = "docs", .checked = false },
            .{ .id = 13, .role = .link, .text = "canvas", .checked = false },
            .{ .id = 14, .role = .switch_ctrl, .text = "determ", .checked = true },
            .{ .id = 15, .role = .switch_ctrl, .text = "hdr", .checked = false },
            .{ .id = 16, .role = .canvas_island, .text = "webgl2", .checked = false },
            .{ .id = 18, .role = .text, .text = "filter", .checked = false },
            .{ .id = 17, .role = .input, .text = "filter", .checked = false },
        };
        for (specs) |sp| {
            var lbl: [7]u8 = @splat(0);
            const llen: u8 = @intCast(@min(sp.text.len, lbl.len));
            @memcpy(lbl[0..llen], sp.text[0..llen]);
            const flags: u32 = protocol.Command.FLAG_FOCUSABLE | (if (sp.checked) protocol.Command.FLAG_CHECKED else 0);
            var u: protocol.Command = .{
                .header = .{ .opcode = @backingInt(protocol.Opcode.upsert_node), .seq = seq },
                .payload = .{ .upsert_node = .{
                    .node_id = sp.id,
                    .parent_id = 10,
                    .width = 280,
                    .height = 44,
                    .pos_x = 0,
                    .pos_y = 0,
                    .padding = 8,
                    .gap = 6,
                    .radius = 8,
                    .border_width = 1,
                    .shadow_blur = 0,
                    .shadow_offset_y = 0,
                    .fill_rgba = .{ 0.12, 0.15, 0.22, 1.0 },
                    .border_rgba = .{ 0.28, 0.36, 0.50, 1.0 },
                    .shadow_rgba = .{ 0, 0, 0, 0 },
                    .dir = 0,
                    .align_items = 1,
                    .position_mode = 0,
                    .role = @backingInt(sp.role),
                    .flags = flags,
                    .label_len = llen,
                    .label = lbl,
                } },
            };
            u.finalize();
            _ = self.etch.comp.dispatch(&u) catch return -2;
            seq += 1;
        }

        self.etch.seq = seq;
        while (self.etch.comp.popResponse() != null) {}
        self.etch.comp.setNodeHref(12, "/overview") catch return -3;
        self.etch.comp.setNodeHref(13, "/canvas") catch return -3;
        self.etch.comp.navigate("/overview", false) catch return -4;
        if (was_resyncing) {
            self.beginResync();
        }
        return 0;
    }

    pub fn ssrHtml(self: *EtchDomBridge) u32 {
        var w: WasmJsonWriter = .{ .buf = &self.html_buf };
        self.etch.comp.writeSemanticHtmlWithOptions(&w, .{
            .title = "Burin Web Demo",
            .description = "Zero-VDOM Zig WASM SSR HTML5 with 128-byte binary DOM patches and WebGL2 canvas islands.",
            .canonical_url = "https://burin.dev/demo",
            .hydration_script_src = "./burin_dom.mjs",
        }) catch return 0xFFFF_FFFF;
        return @intCast(w.pos);
    }

    pub fn ssrHtmlChunk(self: *EtchDomBridge, offset: u32) u32 {
        var w: WasmChunkedWriter = .{ .buf = &self.html_buf, .skip = offset };
        self.etch.comp.writeSemanticHtmlWithOptions(&w, .{
            .title = "Burin Web Demo",
            .description = "Zero-VDOM Zig WASM SSR HTML5 with 128-byte binary DOM patches and WebGL2 canvas islands.",
            .canonical_url = "https://burin.dev/demo",
            .hydration_script_src = "./burin_dom.mjs",
        }) catch return 0;
        return @intCast(w.pos);
    }

    fn findSurfaceIdForNode(comp: *const @TypeOf(@as(apps_etch.EtchStudioState, undefined).comp), node_id: u32) u32 {
        if (node_id == 0) return 0;
        var cur = comp.kernel.arena.findIndexById(node_id) orelse return 0;
        var guard: u32 = 0;
        while (cur != layout.INVALID_INDEX and guard < layout.MAX_NODES) : (guard += 1) {
            const n = &comp.kernel.arena.nodes[cur];
            if (!n.alive) break;
            for (&comp.surfaces) |*s| {
                if (s.alive and s.root_node_id == n.id) return s.surface_id;
            }
            cur = n.parent_idx;
        }
        return comp.focused_surface;
    }

    pub fn beginResync(self: *EtchDomBridge) void {
        if (self.etch.comp.kernel.layout_dirty) {
            self.etch.comp.kernel.arena.computeLayout(
                @floatFromInt(self.etch.comp.kernel.viewport_w),
                @floatFromInt(self.etch.comp.kernel.viewport_h),
            );
            self.etch.comp.kernel.layout_dirty = false;
        }
        var preserved_routes: [32]dom_patch.DomPatch = undefined;
        var preserved_len: u8 = 0;
        while (self.dom_resync.pending_route_pos < self.dom_resync.pending_route_len) : (self.dom_resync.pending_route_pos += 1) {
            if (preserved_len < preserved_routes.len) {
                preserved_routes[preserved_len] = self.dom_resync.pending_routes[self.dom_resync.pending_route_pos];
                preserved_len += 1;
            }
        }
        while (self.etch.comp.dom_patches.pop()) |p| {
            if (p.op == @backingInt(dom_patch.PatchOp.push_route) or p.op == @backingInt(dom_patch.PatchOp.replace_route)) {
                if (preserved_len < preserved_routes.len) {
                    preserved_routes[preserved_len] = p;
                    preserved_len += 1;
                }
            }
        }
        self.etch.comp.dom_patches.clear();
        self.dom_resync = .{
            .active = true,
            .emitted_begin = false,
            .order_pos = 0,
            .href_pos = 0,
            .emitted_focus = false,
            .pending_routes = preserved_routes,
            .pending_route_len = preserved_len,
            .pending_route_pos = 0,
        };
    }

    fn drainDomPatchesPaginated(self: *EtchDomBridge, out_bytes: []u8) usize {
        var written: usize = 0;
        if (self.etch.comp.dom_patches.overflowed) {
            self.beginResync();
        } else if (self.dom_resync.active and self.etch.comp.dom_patches.count > 0) {
            // A mutation arrived between resync pages; restart the snapshot while preserving queued route operations.
            self.beginResync();
        } else if (!self.dom_resync.active) {
            return self.etch.comp.dom_patches.drainBytes(out_bytes);
        }

        if (self.dom_resync.order_pos > self.etch.comp.kernel.arena.order_len) {
            self.dom_resync.order_pos = self.etch.comp.kernel.arena.order_len;
        }
        const comp_root_id: u32 = 0xFFFF_FFFE;
        while (self.dom_resync.active and written + 128 <= out_bytes.len) {
            if (self.dom_resync.pending_route_pos < self.dom_resync.pending_route_len) {
                const rp = self.dom_resync.pending_routes[self.dom_resync.pending_route_pos];
                self.dom_resync.pending_route_pos += 1;
                @memcpy(out_bytes[written .. written + 128], rp.asBytes());
                written += 128;
                continue;
            }
            if (!self.dom_resync.emitted_begin) {
                const p = dom_patch.DomPatch.initText(
                    .resync,
                    0,
                    0,
                    self.etch.comp.focused_surface,
                    0,
                    dom_patch.DomPatch.FLAG_RESYNC_BEGIN,
                    .{ 0, 0, 0, 0 },
                    self.etch.comp.route.pathSlice(),
                );
                @memcpy(out_bytes[written .. written + 128], p.asBytes());
                written += 128;
                self.dom_resync.emitted_begin = true;
                continue;
            }

            var emitted_node = false;
            while (self.dom_resync.order_pos < self.etch.comp.kernel.arena.order_len) {
                const idx = self.etch.comp.kernel.arena.order_buf[self.dom_resync.order_pos];
                self.dom_resync.order_pos += 1;
                const nd = &self.etch.comp.kernel.arena.nodes[idx];
                if (!nd.alive or nd.id == comp_root_id) continue;
                const parent_id: u32 = if (nd.parent_idx == layout.INVALID_INDEX) 0 else blk: {
                    const pid = self.etch.comp.kernel.arena.nodes[nd.parent_idx].id;
                    break :blk if (pid == comp_root_id) 0 else pid;
                };
                const sid = findSurfaceIdForNode(&self.etch.comp, nd.id);
                var pflags: u8 = 0;
                if (nd.style.checked) pflags |= dom_patch.DomPatch.FLAG_CHECKED;
                if (nd.style.toggled) pflags |= dom_patch.DomPatch.FLAG_TOGGLED;
                if (nd.style.focusable) pflags |= dom_patch.DomPatch.FLAG_FOCUSABLE;
                if (self.etch.comp.focused_node == nd.id) pflags |= dom_patch.DomPatch.FLAG_FOCUSED;
                const p = dom_patch.DomPatch.initText(
                    .insert_node,
                    nd.id,
                    parent_id,
                    sid,
                    @backingInt(nd.style.role),
                    pflags,
                    nd.presentedRect(),
                    nd.labelSlice(),
                );
                @memcpy(out_bytes[written .. written + 128], p.asBytes());
                written += 128;
                emitted_node = true;
                break;
            }
            if (emitted_node) continue;

            var emitted_href = false;
            while (self.dom_resync.href_pos < self.etch.comp.hrefs.entries.len) {
                const h_idx = self.dom_resync.href_pos;
                self.dom_resync.href_pos += 1;
                const entry = &self.etch.comp.hrefs.entries[h_idx];
                if (!entry.occupied) continue;
                const sid = findSurfaceIdForNode(&self.etch.comp, entry.node_id);
                const p = dom_patch.DomPatch.initText(
                    .set_href,
                    entry.node_id,
                    0,
                    sid,
                    @backingInt(layout.Role.link),
                    0,
                    .{ 0, 0, 0, 0 },
                    entry.slice(),
                );
                @memcpy(out_bytes[written .. written + 128], p.asBytes());
                written += 128;
                emitted_href = true;
                break;
            }
            if (emitted_href) continue;

            if (!self.dom_resync.emitted_focus) {
                self.dom_resync.emitted_focus = true;
                var p: dom_patch.DomPatch = undefined;
                if (self.etch.comp.focused_node != 0) {
                    if (self.etch.comp.kernel.arena.findIndexById(self.etch.comp.focused_node)) |fidx| {
                        const fnd = &self.etch.comp.kernel.arena.nodes[fidx];
                        const sid = findSurfaceIdForNode(&self.etch.comp, fnd.id);
                        var pflags: u8 = dom_patch.DomPatch.FLAG_FOCUSED;
                        if (fnd.style.checked) pflags |= dom_patch.DomPatch.FLAG_CHECKED;
                        if (fnd.style.toggled) pflags |= dom_patch.DomPatch.FLAG_TOGGLED;
                        if (fnd.style.focusable) pflags |= dom_patch.DomPatch.FLAG_FOCUSABLE;
                        p = dom_patch.DomPatch.initText(
                            .set_focus,
                            fnd.id,
                            0,
                            sid,
                            @backingInt(fnd.style.role),
                            pflags,
                            fnd.presentedRect(),
                            "",
                        );
                    } else {
                        p = dom_patch.DomPatch.initText(.set_focus, 0, 0, self.etch.comp.focused_surface, 0, 0, .{ 0, 0, 0, 0 }, "");
                    }
                } else {
                    p = dom_patch.DomPatch.initText(.set_focus, 0, 0, self.etch.comp.focused_surface, 0, 0, .{ 0, 0, 0, 0 }, "");
                }
                @memcpy(out_bytes[written .. written + 128], p.asBytes());
                written += 128;
                continue;
            }

            const end_p = dom_patch.DomPatch.initText(
                .resync,
                0,
                0,
                self.etch.comp.focused_surface,
                0,
                dom_patch.DomPatch.FLAG_RESYNC_END,
                .{ 0, 0, 0, 0 },
                self.etch.comp.route.pathSlice(),
            );
            @memcpy(out_bytes[written .. written + 128], end_p.asBytes());
            written += 128;
            self.dom_resync = .{};
            break;
        }
        return written;
    }

    pub fn drainDomPatches(self: *EtchDomBridge) u32 {
        return @intCast(self.drainDomPatchesPaginated(&self.dom_patch_buf));
    }

    pub fn resyncDom(self: *EtchDomBridge) u32 {
        self.beginResync();
        return @intCast(self.drainDomPatchesPaginated(&self.dom_patch_buf));
    }

    pub fn navigate(self: *EtchDomBridge, slice: []const u8) i32 {
        if (slice.len == 0 or slice.len > 92) return -2;
        self.etch.comp.navigate(slice, false) catch return -2;
        return 0;
    }

    pub fn setNodeHref(self: *EtchDomBridge, node_id: u32, slice: []const u8) i32 {
        if (slice.len == 0 or slice.len > 92) return -2;
        self.etch.comp.setNodeHref(node_id, slice) catch |err| switch (err) {
            error.InvalidUrl => return -2,
            error.TableFull => return -3,
            error.InvalidNode => return -4,
        };
        return 0;
    }

    pub fn invokeNode(self: *EtchDomBridge, node_id: u32) i32 {
        const action_kind: protocol.ActionKind = blk: {
            if (self.etch.comp.kernel.arena.findIndexById(node_id)) |idx| {
                if (self.etch.comp.kernel.arena.nodes[idx].style.role == .switch_ctrl) {
                    break :blk .toggle;
                }
            }
            break :blk .click;
        };
        var cmd: protocol.Command = .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = self.etch.seq },
            .payload = .{ .invoke_node = .{ .node_id = node_id, .action = @backingInt(action_kind) } },
        };
        self.etch.seq +%= 1;
        cmd.finalize();
        const emitted = self.etch.comp.dispatch(&cmd) catch return -2;
        var saw_err = false;
        var i: u32 = 0;
        while (i < emitted) : (i += 1) {
            if (self.etch.comp.outbox.popBack()) |resp| {
                if (resp.header.kind == @backingInt(protocol.ResponseKind.err)) saw_err = true;
            }
        }
        return if (saw_err) -4 else 0;
    }

    pub fn focusNode(self: *EtchDomBridge, node_id: u32) i32 {
        if (node_id == 0) {
            self.etch.comp.clearNodeFocus();
            return 0;
        }
        var cmd: protocol.Command = .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = self.etch.seq },
            .payload = .{ .invoke_node = .{ .node_id = node_id, .action = @backingInt(protocol.ActionKind.focus) } },
        };
        self.etch.seq +%= 1;
        cmd.finalize();
        const emitted = self.etch.comp.dispatch(&cmd) catch return -2;
        var saw_err = false;
        var i: u32 = 0;
        while (i < emitted) : (i += 1) {
            if (self.etch.comp.outbox.popBack()) |resp| {
                if (resp.header.kind == @backingInt(protocol.ResponseKind.err)) saw_err = true;
            }
        }
        return if (saw_err) -4 else 0;
    }

    pub fn setValue(self: *EtchDomBridge, node_id: u32, slice: []const u8) i32 {
        if (slice.len > 63) return -2;
        var txt: [63]u8 = @splat(0);
        if (slice.len > 0) @memcpy(txt[0..slice.len], slice);
        var cmd: protocol.Command = .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = self.etch.seq },
            .payload = .{ .invoke_node = .{
                .node_id = node_id,
                .action = @backingInt(protocol.ActionKind.set_value),
                .text_len = @intCast(slice.len),
                .text = txt,
            } },
        };
        self.etch.seq +%= 1;
        cmd.finalize();
        const emitted = self.etch.comp.dispatch(&cmd) catch return -2;
        var saw_err = false;
        var i: u32 = 0;
        while (i < emitted) : (i += 1) {
            if (self.etch.comp.outbox.popBack()) |resp| {
                if (resp.header.kind == @backingInt(protocol.ResponseKind.err)) saw_err = true;
            }
        }
        return if (saw_err) -4 else 0;
    }
};

test "EtchDomBridge emits SSR HTML5, paginated resync, and routes cleanly" {
    const gpa = std.testing.allocator;
    const bridge = try gpa.create(EtchDomBridge);
    defer gpa.destroy(bridge);
    bridge.* = .{};
    bridge.init();

    try std.testing.expectEqual(@as(i32, 0), bridge.initWebDemo());
    const hlen = bridge.ssrHtml();
    try std.testing.expect(hlen > 0 and hlen != 0xFFFF_FFFF);
    try std.testing.expectEqual(hlen, bridge.ssrHtmlChunk(0));

    try std.testing.expectEqual(@as(i32, 0), bridge.navigate("/telemetry"));
    const rbytes = bridge.resyncDom();
    try std.testing.expect(rbytes >= 128 and rbytes % 128 == 0);
}

test "wasm_etch_dom: link role churn reuses the last href slot across replay" {
    const bridge = try std.testing.allocator.create(EtchDomBridge);
    defer std.testing.allocator.destroy(bridge);
    bridge.initialized = false;
    try std.testing.expectEqual(0, bridge.initWebDemo());
    const comp = &bridge.etch.comp;

    const upsert = struct {
        fn send(b: *EtchDomBridge, id: u32, role: layout.Role) !void {
            var cmd: protocol.Command = .{
                .header = .{ .opcode = @backingInt(protocol.Opcode.upsert_node), .seq = b.etch.seq },
            };
            b.etch.seq += 1;
            const node = &cmd.payload.upsert_node;
            node.node_id = id;
            node.parent_id = 10;
            node.width = 40;
            node.height = 20;
            node.role = @backingInt(role);
            cmd.finalize();
            try std.testing.expectEqual(1, try b.etch.comp.dispatch(&cmd));
            const response = b.etch.comp.popResponse().?;
            try std.testing.expectEqual(@backingInt(protocol.ResponseKind.ack), response.header.kind);
        }
    }.send;

    // The demo already binds links 12 and 13.
    for (0..dom_patch.MAX_HREFS - 2) |i| {
        const id: u32 = @intCast(100 + i);
        try upsert(bridge, id, .link);
        try comp.setNodeHref(id, "/occupied");
    }
    try upsert(bridge, 20, .link);
    const full_len = comp.history_len;
    const full_hash = comp.stateHash64();

    var bound: u32 = 12;
    var unbound: u32 = 20;
    var hashes: [2]u64 = undefined;
    for (0..16) |i| {
        const before = comp.history_len;
        try std.testing.expectEqual(-3, bridge.setNodeHref(unbound, "/full"));
        try std.testing.expectEqual(before, comp.history_len);
        try upsert(bridge, bound, .switch_ctrl);
        try std.testing.expect(comp.hrefs.get(bound) == null);
        try upsert(bridge, bound, .link);
        try std.testing.expect(comp.hrefs.get(bound) == null);
        try std.testing.expectEqual(0, bridge.setNodeHref(unbound, "/fresh"));
        try std.testing.expectEqual(before + 3, comp.history_len);
        std.mem.swap(u32, &bound, &unbound);
        if (i < 2) {
            hashes[i] = comp.stateHash64();
        } else {
            try std.testing.expectEqual(hashes[i % 2], comp.stateHash64());
        }
    }
    try std.testing.expectEqual(full_hash, try comp.seekToCommand(full_len));
    try std.testing.expectEqualStrings("/overview", comp.hrefs.get(12).?);
    try std.testing.expectEqual(hashes[1], try comp.seekToCommand(comp.history_len));
    try std.testing.expectEqualStrings("/fresh", comp.hrefs.get(bound).?);
    try std.testing.expect(comp.hrefs.get(unbound) == null);
}

test "wasm_etch_dom: reinit mid-resync restarts snapshot and emits RESYNC_END" {
    const allocator = std.testing.allocator;
    const bridge = try allocator.create(EtchDomBridge);
    defer allocator.destroy(bridge);
    bridge.* = .{};
    try std.testing.expectEqual(@as(i32, 0), bridge.initWebDemo());

    // Add 70 children under root node 10 so paginated resync spans >1 64-record page.
    var id: u32 = 100;
    while (id < 170) : (id += 1) {
        var u: protocol.Command = .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.upsert_node), .seq = bridge.etch.seq },
            .payload = .{ .upsert_node = .{
                .node_id = id,
                .parent_id = 10,
                .width = 40,
                .height = 20,
                .pos_x = 0,
                .pos_y = 0,
                .padding = 0,
                .gap = 0,
                .radius = 0,
                .border_width = 0,
                .shadow_blur = 0,
                .shadow_offset_y = 0,
                .fill_rgba = .{ 0.2, 0.2, 0.2, 1.0 },
                .border_rgba = .{ 0, 0, 0, 0 },
                .shadow_rgba = .{ 0, 0, 0, 0 },
                .dir = 0,
                .align_items = 0,
                .position_mode = 0,
                .role = @backingInt(layout.Role.text),
                .flags = 0,
                .label_len = 1,
                .label = .{ 'n', 0, 0, 0, 0, 0, 0 },
            } },
        };
        u.finalize();
        _ = try bridge.etch.comp.dispatch(&u);
        bridge.etch.seq += 1;
    }

    // Drain page 1 of resync: should emit 64 records and remain active (no RESYNC_END yet).
    const first_page = bridge.resyncDom();
    try std.testing.expectEqual(@as(u32, 64 * 128), first_page);
    try std.testing.expect(bridge.dom_resync.active);

    // Reinitialize mid-resync and verify subsequent drains emit a fresh BEGIN..END pair.
    bridge.init();
    try std.testing.expect(bridge.dom_resync.active);

    var saw_begin = false;
    var saw_end = false;
    var pages: u32 = 0;
    while (pages < 8) : (pages += 1) {
        const n = bridge.drainDomPatches();
        if (n == 0) break;
        var off: usize = 0;
        while (off + 128 <= n) : (off += 128) {
            const p = std.mem.bytesToValue(dom_patch.DomPatch, bridge.dom_patch_buf[off .. off + 128]);
            if (p.op == @backingInt(dom_patch.PatchOp.resync)) {
                if ((p.flags & dom_patch.DomPatch.FLAG_RESYNC_BEGIN) != 0) saw_begin = true;
                if ((p.flags & dom_patch.DomPatch.FLAG_RESYNC_END) != 0) saw_end = true;
            }
        }
        if (saw_end) break;
    }
    try std.testing.expect(saw_begin);
    try std.testing.expect(saw_end);
    try std.testing.expect(!bridge.dom_resync.active);
}
