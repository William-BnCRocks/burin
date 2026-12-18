pub const HtmlSession = @import("etch_html.zig").Session;
const std = @import("std");
const assert = std.debug.assert;
const protocol = @import("protocol.zig");
const layout = @import("layout.zig");
const kernel_mod = @import("kernel.zig");
const dom_patch = @import("etch_dom_patch.zig");

pub const MAX_SURFACES: u32 = 32;
pub const MAX_HISTORY: u32 = 1024;
pub const OUTBOX_CAPACITY: u32 = 256;
pub const COMPOSITOR_ROOT_NODE_ID: u32 = 0xFFFF_FFFE;

pub const SURFACE_FLAG_VISIBLE: u32 = 1 << 0;
pub const SURFACE_FLAG_FOCUSED: u32 = 1 << 1;

pub const NODE_INFO_FLAG_FOCUSABLE: u8 = 1 << 0;
pub const NODE_INFO_FLAG_CHECKED: u8 = 1 << 1;
pub const NODE_INFO_FLAG_FOCUSED: u8 = 1 << 2;

pub const Surface = struct {
    alive: bool = false,
    surface_id: u32 = 0,
    root_node_id: u32 = 0,
    z_layer: i32 = 0,
    flags: u32 = 0,
    bounds: [4]f32 = .{ 0, 0, 0, 0 },
    title: [31]u8 = @splat(0),
    title_len: u8 = 0,
    kind: protocol.SurfaceKind = .native_etch,
    external_handle: u64 = 0,
    external_pid: u32 = 0,
    tex_width: u32 = 0,
    tex_height: u32 = 0,

    pub fn titleSlice(self: *const Surface) []const u8 {
        const len: usize = @min(@as(usize, self.title_len), self.title.len);
        return self.title[0..len];
    }
};

/// Zero-allocation deterministic semantic compositor and agent-control engine for Etch v1.
/// Wraps the Burin Kernel with bounded surfaces (native Etch or external texture/window
/// surfaces for embedded apps like Electron/WebViews), focus/z-order, semantic tree queries,
/// direct semantic node invocation, input forwarding, and deterministic time-travel replay.
pub const EtchCompositor = struct {
    pub const HistoryEntry = union(enum) {
        command: protocol.Command,
        navigate: struct {
            len: u8 = 0,
            replace: bool = false,
            path: [dom_patch.MAX_ROUTE_LEN]u8 = @splat(0),
        },
        set_href: struct {
            node_id: u32 = 0,
            len: u8 = 0,
            href: [dom_patch.MAX_ROUTE_LEN]u8 = @splat(0),
        },
        clear_focus,
    };

    kernel: kernel_mod.Kernel = .{},
    surfaces: [MAX_SURFACES]Surface = @splat(.{}),
    surface_count: u32 = 0,
    next_z_layer: i32 = 1,
    focused_surface: u32 = 0,
    focused_node: u32 = 0,

    init_w: u32 = 800,
    init_h: u32 = 600,

    history: [MAX_HISTORY]HistoryEntry = undefined,
    history_len: u32 = 0,
    history_cursor: u32 = 0,
    history_truncated: bool = false,
    outbox: protocol.ResponseRing(OUTBOX_CAPACITY) = .{},
    dom_patches: dom_patch.DomPatchRing(256) = .{},
    route: dom_patch.RouteState = dom_patch.RouteState.initRoot(),
    hrefs: dom_patch.NodeHrefTable = .{},

    pub fn initInPlace(self: *EtchCompositor, width: u32, height: u32) void {
        const max_dim: u32 = @intFromFloat(layout.MAX_DIMENSION);
        assert(width > 0 and height > 0 and width <= max_dim and height <= max_dim);
        self.init_w = @min(width, max_dim);
        self.init_h = @min(height, max_dim);
        self.history_len = 0;
        self.history_cursor = 0;
        self.history_truncated = false;
        self.outbox.clear();
        self.dom_patches.clear();
        self.resetSessionState();
        assert(self.surface_count == 0);
    }

    pub fn resetSessionState(self: *EtchCompositor) void {
        self.kernel.initInPlace(self.init_w, self.init_h);
        for (&self.surfaces) |*s| {
            s.* = .{};
        }
        self.surface_count = 0;
        self.next_z_layer = 1;
        self.focused_surface = 0;
        self.focused_node = 0;
        self.route = dom_patch.RouteState.initRoot();
        self.hrefs.clear();
    }

    pub fn navigate(self: *EtchCompositor, path: []const u8, replace: bool) error{InvalidRoute}!void {
        const changed = try self.route.setPath(path);
        if (changed) {
            const stored = self.route.pathSlice();
            var nav_entry: HistoryEntry = .{ .navigate = .{ .len = @intCast(stored.len), .replace = replace } };
            @memcpy(nav_entry.navigate.path[0..stored.len], stored);
            self.recordHistoryEntry(&nav_entry);
            const op: dom_patch.PatchOp = if (replace) .replace_route else .push_route;
            _ = self.dom_patches.push(dom_patch.DomPatch.initText(op, 0, 0, self.focused_surface, 0, 0, .{ 0, 0, 0, 0 }, stored));
        }
    }

    pub fn setNodeHref(self: *EtchCompositor, node_id: u32, href: []const u8) error{ InvalidUrl, TableFull, InvalidNode }!void {
        const idx = self.kernel.arena.findIndexById(node_id) orelse return error.InvalidNode;
        if (self.kernel.arena.nodes[idx].style.role != .link) return error.InvalidNode;
        try self.hrefs.set(node_id, href);
        const stored = self.hrefs.get(node_id) orelse href;
        var href_entry: HistoryEntry = .{ .set_href = .{ .node_id = node_id, .len = @intCast(stored.len) } };
        @memcpy(href_entry.set_href.href[0..stored.len], stored);
        self.recordHistoryEntry(&href_entry);
        const sid = self.findSurfaceForNode(node_id);
        _ = self.dom_patches.push(dom_patch.DomPatch.initText(.set_href, node_id, 0, sid, @backingInt(layout.Role.link), 0, .{ 0, 0, 0, 0 }, stored));
    }

    pub fn clearNodeFocus(self: *EtchCompositor) void {
        if (self.focused_node != 0) {
            self.focused_node = 0;
            const entry: HistoryEntry = .clear_focus;
            self.recordHistoryEntry(&entry);
        }
        _ = self.dom_patches.push(dom_patch.DomPatch.initText(.set_focus, 0, 0, self.focused_surface, 0, 0, .{ 0, 0, 0, 0 }, ""));
    }

    pub fn popResponse(self: *EtchCompositor) ?protocol.Response {
        return self.outbox.pop();
    }

    /// Dispatches a raw 128-byte Etch wire frame and returns the number of emitted responses.
    pub fn dispatchBytes(self: *EtchCompositor, frame: *const [128]u8) !u32 {
        const cmd = try protocol.Command.fromBytes(frame);
        return self.dispatch(&cmd);
    }

    /// Dispatches a verified Etch Command, records mutating commands in bounded history,
    /// and pushes response frames into the static outbox.
    pub fn dispatch(self: *EtchCompositor, cmd: *const protocol.Command) !u32 {
        return self.dispatchInternal(cmd, true, true);
    }

    /// Deterministically resets session state and replays history[0..target_len].
    /// Returns the resulting 64-bit semantic state hash.
    pub fn seekToCommand(self: *EtchCompositor, target_len: u32) anyerror!u64 {
        if (self.history_truncated) return error.HistoryTruncated;
        if (target_len > self.history_len) return error.OutOfRange;
        self.resetSessionState();
        var i: u32 = 0;
        while (i < target_len) : (i += 1) {
            switch (self.history[i]) {
                .command => |*c| _ = try self.dispatchInternal(c, false, false),
                .navigate => |*n| _ = try self.route.setPath(n.path[0..n.len]),
                .set_href => |*sh| try self.hrefs.set(sh.node_id, sh.href[0..sh.len]),
                .clear_focus => self.focused_node = 0,
            }
        }
        self.history_cursor = target_len;
        self.dom_patches.clear();
        self.dom_patches.markResync();
        return self.stateHash64();
    }

    fn snapshotPresentedRects(
        self: *const EtchCompositor,
        was_alive: *[layout.MAX_NODES]bool,
        prev_rects: *[layout.MAX_NODES][4]f32,
    ) void {
        var i: u32 = 0;
        while (i < layout.MAX_NODES) : (i += 1) {
            const n = &self.kernel.arena.nodes[i];
            if (n.alive and n.id != COMPOSITOR_ROOT_NODE_ID) {
                was_alive[i] = true;
                prev_rects[i] = n.presentedRect();
            } else {
                was_alive[i] = false;
                prev_rects[i] = .{ 0, 0, 0, 0 };
            }
        }
    }

    fn rectsEqual(a: [4]f32, b: [4]f32) bool {
        return a[0] == b[0] and a[1] == b[1] and a[2] == b[2] and a[3] == b[3];
    }

    fn emitChangedRectPatches(
        self: *EtchCompositor,
        was_alive: *const [layout.MAX_NODES]bool,
        prev_rects: *const [layout.MAX_NODES][4]f32,
        skip_node_id: u32,
    ) void {
        const order = self.kernel.arena.order_buf[0..self.kernel.arena.order_len];
        for (order) |idx| {
            if (!was_alive[idx]) continue;
            const nd = &self.kernel.arena.nodes[idx];
            if (!nd.alive or nd.id == COMPOSITOR_ROOT_NODE_ID or nd.id == skip_node_id) continue;
            const cur_rect = nd.presentedRect();
            if (!rectsEqual(prev_rects[idx], cur_rect)) {
                const sid = self.findSurfaceForNode(nd.id);
                var pflags: u8 = 0;
                if (nd.style.checked) pflags |= dom_patch.DomPatch.FLAG_CHECKED;
                if (nd.style.focusable) pflags |= dom_patch.DomPatch.FLAG_FOCUSABLE;
                if (self.focused_node == nd.id) pflags |= dom_patch.DomPatch.FLAG_FOCUSED;
                _ = self.dom_patches.push(dom_patch.DomPatch.initText(
                    .set_rect,
                    nd.id,
                    0,
                    sid,
                    @backingInt(nd.style.role),
                    pflags,
                    cur_rect,
                    "",
                ));
            }
        }
    }

    fn emitFocusPatchIfChanged(self: *EtchCompositor, prev_focused_node: u32) void {
        if (self.focused_node == prev_focused_node) return;
        if (self.focused_node != 0) {
            if (self.kernel.arena.findIndexById(self.focused_node)) |fidx| {
                const fnd = &self.kernel.arena.nodes[fidx];
                const sid = self.findSurfaceForNode(fnd.id);
                var pflags: u8 = dom_patch.DomPatch.FLAG_FOCUSED;
                if (fnd.style.checked) pflags |= dom_patch.DomPatch.FLAG_CHECKED;
                if (fnd.style.focusable) pflags |= dom_patch.DomPatch.FLAG_FOCUSABLE;
                _ = self.dom_patches.push(dom_patch.DomPatch.initText(
                    .set_focus,
                    fnd.id,
                    0,
                    sid,
                    @backingInt(fnd.style.role),
                    pflags,
                    fnd.presentedRect(),
                    "",
                ));
                return;
            }
        }
        _ = self.dom_patches.push(dom_patch.DomPatch.initText(
            .set_focus,
            0,
            0,
            self.focused_surface,
            0,
            0,
            .{ 0, 0, 0, 0 },
            "",
        ));
    }

    fn dispatchInternal(
        self: *EtchCompositor,
        cmd: *const protocol.Command,
        record_history: bool,
        emit_responses: bool,
    ) !u32 {
        const opcode = try cmd.verify();
        if (emit_responses) {
            const min_slots: u32 = switch (opcode) {
                .create_surface,
                .focus_surface,
                .attach_external_surface,
                .forward_input,
                .invoke_node,
                .set_surface_bounds,
                => 2,
                else => 1,
            };
            if (self.outbox.available() < min_slots) return error.RingFull;
        }
        var emitted: u32 = 0;

        switch (opcode) {
            .noop,
            .set_viewport,
            .upsert_node,
            .remove_node,
            .set_spring_target,
            .pointer_event,
            .commit_frame,
            .reset_tree,
            => {
                var href_to_remove: ?u32 = null;
                if (opcode == .upsert_node) {
                    const un = cmd.payload.upsert_node;
                    const stage_exists = self.kernel.arena.findIndexById(COMPOSITOR_ROOT_NODE_ID) != null;
                    const steals_root = un.parent_id == layout.ROOT_PARENT_ID and (stage_exists or self.isLiveSurfaceRoot(un.node_id));
                    if (un.node_id == COMPOSITOR_ROOT_NODE_ID or steals_root or self.upsertCreatesSurfaceOverlap(un.node_id, un.parent_id)) {
                        if (emit_responses) {
                            try self.pushError(cmd.header.seq, .invalid_frame, un.node_id);
                            return 1;
                        }
                        return error.ReservedNodeId;
                    }
                    // Leaf/void roles (.input and .canvas_island) cannot have child nodes.
                    if (un.parent_id != layout.ROOT_PARENT_ID) {
                        if (self.kernel.arena.findIndexById(un.parent_id)) |pidx| {
                            const prole = self.kernel.arena.nodes[pidx].style.role;
                            if (prole == .input or prole == .canvas_island) {
                                if (emit_responses) {
                                    try self.pushError(cmd.header.seq, .invalid_frame, un.node_id);
                                    return 1;
                                }
                                return error.InvalidParentRole;
                            }
                        }
                    }
                    if (self.kernel.arena.findIndexById(un.node_id)) |eidx| {
                        const existing = &self.kernel.arena.nodes[eidx];
                        if (existing.style.role == .link and un.role != @backingInt(layout.Role.link)) {
                            href_to_remove = un.node_id;
                        }
                        if (existing.first_child != layout.INVALID_INDEX) {
                            if (un.role == @backingInt(layout.Role.input) or un.role == @backingInt(layout.Role.canvas_island)) {
                                if (emit_responses) {
                                    try self.pushError(cmd.header.seq, .invalid_frame, un.node_id);
                                    return 1;
                                }
                                return error.InvalidParentRole;
                            }
                        }
                    }
                }
                if (opcode == .remove_node) {
                    const target_id = cmd.payload.remove_node.node_id;
                    if (target_id == COMPOSITOR_ROOT_NODE_ID or self.subtreeContainsLiveSurfaceRoot(target_id)) {
                        if (emit_responses) {
                            try self.pushError(cmd.header.seq, .invalid_frame, target_id);
                            return 1;
                        }
                        return error.ProtectedRootNode;
                    }
                }
                const prev_focus = self.focused_node;
                var was_alive: [layout.MAX_NODES]bool = undefined;
                var prev_rects: [layout.MAX_NODES][4]f32 = undefined;
                if (emit_responses and opcode != .reset_tree) {
                    self.snapshotPresentedRects(&was_alive, &prev_rects);
                }
                self.kernel.ingest(cmd) catch |err| {
                    if (emit_responses) {
                        const err_code: protocol.ErrorCode = switch (err) {
                            error.InvalidSpringTarget, error.InvalidStyle, error.InvalidViewport, error.InvalidScale => .out_of_range,
                            error.NodeNotFound => .node_not_found,
                            error.InvalidEnum => .invalid_enum,
                            else => .kernel_error,
                        };
                        try self.pushError(cmd.header.seq, err_code, 0);
                        return 1;
                    }
                    return err;
                };
                if (href_to_remove) |id| self.hrefs.remove(id);
                if (opcode == .upsert_node and self.focused_node != 0) {
                    if (self.focused_surface != 0) {
                        const new_owner = self.findSurfaceForNode(self.focused_node);
                        if (new_owner != self.focused_surface) {
                            if (self.findSurfaceIndex(self.focused_surface)) |fslot| {
                                self.focused_node = self.surfaces[fslot].root_node_id;
                            } else {
                                self.focused_node = 0;
                            }
                        }
                    }
                }
                if (opcode == .remove_node) {
                    self.pruneOrphanHrefs();
                    if (self.focused_node != 0 and self.kernel.arena.findIndexById(self.focused_node) == null) {
                        self.focused_node = 0;
                    }
                }
                if (opcode == .reset_tree) {
                    for (&self.surfaces) |*s| s.* = .{};
                    self.surface_count = 0;
                    self.focused_surface = 0;
                    self.focused_node = 0;
                    self.hrefs.clear();
                    if (emit_responses) self.dom_patches.markResync();
                }
                self.syncLayoutIfDirty();
                if (emit_responses) {
                    if (opcode == .upsert_node) {
                        const un = cmd.payload.upsert_node;
                        if (self.kernel.arena.findIndexById(un.node_id)) |nidx| {
                            const nd = &self.kernel.arena.nodes[nidx];
                            const sid = self.findSurfaceForNode(nd.id);
                            var pflags: u8 = 0;
                            if (nd.style.checked) pflags |= dom_patch.DomPatch.FLAG_CHECKED;
                            if (nd.style.toggled) pflags |= dom_patch.DomPatch.FLAG_TOGGLED;
                            if (nd.style.focusable) pflags |= dom_patch.DomPatch.FLAG_FOCUSABLE;
                            if (self.focused_node == nd.id) pflags |= dom_patch.DomPatch.FLAG_FOCUSED;
                            _ = self.dom_patches.push(dom_patch.DomPatch.initText(
                                .insert_node,
                                nd.id,
                                un.parent_id,
                                sid,
                                @backingInt(nd.style.role),
                                pflags,
                                nd.presentedRect(),
                                nd.labelSlice(),
                            ));
                            if (nd.style.role == .canvas_island) {
                                _ = self.dom_patches.push(dom_patch.DomPatch.initText(
                                    .mount_island,
                                    nd.id,
                                    un.parent_id,
                                    sid,
                                    @backingInt(nd.style.role),
                                    pflags,
                                    nd.presentedRect(),
                                    "",
                                ));
                            }
                        }
                        self.emitChangedRectPatches(&was_alive, &prev_rects, un.node_id);
                        self.emitFocusPatchIfChanged(prev_focus);
                    } else if (opcode == .remove_node) {
                        self.pruneOrphanHrefs();
                        _ = self.dom_patches.push(dom_patch.DomPatch.initText(
                            .remove_node,
                            cmd.payload.remove_node.node_id,
                            0,
                            0,
                            0,
                            0,
                            .{ 0, 0, 0, 0 },
                            "",
                        ));
                        self.emitChangedRectPatches(&was_alive, &prev_rects, 0);
                        self.emitFocusPatchIfChanged(prev_focus);
                    } else if (opcode != .reset_tree) {
                        self.emitChangedRectPatches(&was_alive, &prev_rects, 0);
                        self.emitFocusPatchIfChanged(prev_focus);
                    }
                }
                if (record_history) self.recordCommand(cmd);
                if (emit_responses) {
                    try self.pushAck(cmd.header.seq);
                    emitted += 1;
                }
            },
            .create_surface => {
                const c = cmd.payload.create_surface;
                if (c.surface_id == 0 or c.z_layer >= std.math.maxInt(i32) - 1) {
                    if (emit_responses) {
                        try self.pushError(cmd.header.seq, .invalid_frame, c.surface_id);
                        return 1;
                    }
                    return error.InvalidSurfaceId;
                }
                if (!boundsAreValid(c.bounds)) {
                    if (emit_responses) {
                        try self.pushError(cmd.header.seq, .invalid_frame, c.surface_id);
                        return 1;
                    }
                    return error.InvalidBounds;
                }
                if (c.root_node_id == COMPOSITOR_ROOT_NODE_ID or self.isRootOwnedByOtherSurface(c.root_node_id, c.surface_id)) {
                    if (emit_responses) {
                        try self.pushError(cmd.header.seq, .invalid_frame, c.root_node_id);
                        return 1;
                    }
                    return error.RootNodeInUse;
                }
                const slot = self.findSurfaceIndex(c.surface_id) orelse self.findFreeSurfaceSlot() orelse {
                    if (emit_responses) {
                        try self.pushError(cmd.header.seq, .surface_table_full, c.surface_id);
                        return 1;
                    }
                    return error.SurfaceTableFull;
                };

                var title_buf: [31]u8 = @splat(0);
                const tlen: u8 = @intCast(@min(@as(usize, c.title_len), title_buf.len));
                if (tlen > 0) @memcpy(title_buf[0..tlen], c.title[0..tlen]);

                const prev_focus = self.focused_node;
                var was_alive: [layout.MAX_NODES]bool = undefined;
                var prev_rects: [layout.MAX_NODES][4]f32 = undefined;
                if (emit_responses) {
                    self.snapshotPresentedRects(&was_alive, &prev_rects);
                }

                // Ensure the compositor stage root and surface root exist BEFORE mutating surface table
                // so any ArenaFull / RootAlreadyExists failure leaves compositor state unchanged.
                var created_stage = false;
                if (self.kernel.arena.findIndexById(COMPOSITOR_ROOT_NODE_ID) == null) {
                    const stage_style: layout.NodeStyle = .{
                        .width = 0.0,
                        .height = 0.0,
                        .dir = .stack,
                        .fill_w = true,
                        .fill_h = true,
                        .role = .container,
                    };
                    _ = self.kernel.arena.upsertNode(
                        COMPOSITOR_ROOT_NODE_ID,
                        layout.ROOT_PARENT_ID,
                        stage_style,
                        "stage",
                    ) catch |err| {
                        if (emit_responses) {
                            try self.pushError(cmd.header.seq, .kernel_error, COMPOSITOR_ROOT_NODE_ID);
                            return 1;
                        }
                        return err;
                    };
                    created_stage = true;
                }

                const is_new = !self.surfaces[slot].alive;
                const prev_root_id: u32 = if (is_new) 0 else self.surfaces[slot].root_node_id;
                var emitted_promoted_insert = false;
                if (!is_new and prev_root_id != 0 and prev_root_id != c.root_node_id) {
                    // If the new root already exists inside the old root's subtree, reparent it to the stage root
                    // and emit its insert_node move patch BEFORE retiring and removing the old root so DOM children survive.
                    if (c.root_node_id != 0) {
                        if (self.kernel.arena.findIndexById(c.root_node_id)) |new_idx| {
                            const new_node = &self.kernel.arena.nodes[new_idx];
                            var lbl_copy: [64]u8 = @splat(0);
                            const l_len = new_node.label_len;
                            @memcpy(lbl_copy[0..l_len], new_node.label[0..l_len]);
                            var promoted_style = new_node.style;
                            promoted_style.pos_x = c.bounds[0];
                            promoted_style.pos_y = c.bounds[1];
                            promoted_style.width = @max(1.0, c.bounds[2]);
                            promoted_style.height = @max(1.0, c.bounds[3]);
                            promoted_style.position = .absolute;
                            _ = self.kernel.arena.upsertNode(
                                c.root_node_id,
                                COMPOSITOR_ROOT_NODE_ID,
                                promoted_style,
                                lbl_copy[0..l_len],
                            ) catch {};
                            if (emit_responses) {
                                const rnd = &self.kernel.arena.nodes[new_idx];
                                var pflags: u8 = 0;
                                if (rnd.style.checked) pflags |= dom_patch.DomPatch.FLAG_CHECKED;
                                if (rnd.style.toggled) pflags |= dom_patch.DomPatch.FLAG_TOGGLED;
                                if (rnd.style.focusable) pflags |= dom_patch.DomPatch.FLAG_FOCUSABLE;
                                if (self.focused_node == rnd.id) pflags |= dom_patch.DomPatch.FLAG_FOCUSED;
                                _ = self.dom_patches.push(dom_patch.DomPatch.initText(
                                    .insert_node,
                                    rnd.id,
                                    0,
                                    c.surface_id,
                                    @backingInt(rnd.style.role),
                                    pflags,
                                    .{ c.bounds[0], c.bounds[1], @max(1.0, c.bounds[2]), @max(1.0, c.bounds[3]) },
                                    rnd.labelSlice(),
                                ));
                                emitted_promoted_insert = true;
                            }
                        }
                    }
                    _ = self.kernel.arena.removeSubtree(prev_root_id);
                    self.pruneOrphanHrefs();
                    if (emit_responses) {
                        _ = self.dom_patches.push(dom_patch.DomPatch.initText(.remove_node, prev_root_id, 0, c.surface_id, 0, 0, .{ 0, 0, 0, 0 }, ""));
                    }
                    self.kernel.layout_dirty = true;
                }

                if (c.root_node_id != 0 and self.kernel.arena.findIndexById(c.root_node_id) == null) {
                    const style: layout.NodeStyle = .{
                        .pos_x = c.bounds[0],
                        .pos_y = c.bounds[1],
                        .width = @max(1.0, c.bounds[2]),
                        .height = @max(1.0, c.bounds[3]),
                        .position = .absolute,
                        .role = .panel,
                    };
                    _ = self.kernel.arena.upsertNode(
                        c.root_node_id,
                        COMPOSITOR_ROOT_NODE_ID,
                        style,
                        title_buf[0..tlen],
                    ) catch |err| {
                        if (created_stage) {
                            _ = self.kernel.arena.removeSubtree(COMPOSITOR_ROOT_NODE_ID);
                        }
                        if (emit_responses) {
                            try self.pushError(cmd.header.seq, .kernel_error, c.root_node_id);
                            return 1;
                        }
                        return err;
                    };
                    self.kernel.layout_dirty = true;
                }

                if (!is_new and prev_root_id != 0 and prev_root_id != c.root_node_id) {
                    if (self.focused_node != 0 and self.kernel.arena.findIndexById(self.focused_node) == null) {
                        if (self.focused_surface == c.surface_id or self.focused_surface == 0 or (c.flags & SURFACE_FLAG_FOCUSED) != 0) {
                            self.focused_node = c.root_node_id;
                        } else if (self.findSurfaceIndex(self.focused_surface)) |fidx| {
                            self.focused_node = self.surfaces[fidx].root_node_id;
                        } else {
                            self.focused_node = 0;
                        }
                    }
                }
                var z_val: i32 = c.z_layer;
                if (z_val == 0) {
                    if (self.next_z_layer >= std.math.maxInt(i32) - 1) self.compactZLayers();
                    z_val = self.next_z_layer;
                    self.next_z_layer += 1;
                }

                const prev_kind = if (is_new) protocol.SurfaceKind.native_etch else self.surfaces[slot].kind;
                const prev_handle = if (is_new) @as(u64, 0) else self.surfaces[slot].external_handle;
                const prev_pid = if (is_new) @as(u32, 0) else self.surfaces[slot].external_pid;
                const prev_tw = if (is_new) @as(u32, 0) else self.surfaces[slot].tex_width;
                const prev_th = if (is_new) @as(u32, 0) else self.surfaces[slot].tex_height;
                const prev_focused: u32 = if (is_new) 0 else (self.surfaces[slot].flags & SURFACE_FLAG_FOCUSED);
                const client_flags: u32 = c.flags & ~SURFACE_FLAG_FOCUSED;

                self.surfaces[slot] = .{
                    .alive = true,
                    .surface_id = c.surface_id,
                    .root_node_id = c.root_node_id,
                    .z_layer = z_val,
                    .flags = client_flags | SURFACE_FLAG_VISIBLE | prev_focused,
                    .bounds = c.bounds,
                    .title = title_buf,
                    .title_len = tlen,
                    .kind = prev_kind,
                    .external_handle = prev_handle,
                    .external_pid = prev_pid,
                    .tex_width = prev_tw,
                    .tex_height = prev_th,
                };
                if (is_new) self.surface_count += 1;
                if (c.z_layer != 0) {
                    if (self.next_z_layer >= std.math.maxInt(i32) - 1) {
                        self.compactZLayers();
                    } else if (z_val >= self.next_z_layer) {
                        self.next_z_layer = z_val + 1;
                    }
                }
                self.applySurfaceBounds(slot, c.bounds);

                if (self.focused_surface == 0 or (c.flags & SURFACE_FLAG_FOCUSED) != 0) {
                    self.setFocusedSurfaceInternal(c.surface_id);
                } else if (self.focused_surface == c.surface_id) {
                    if (self.focused_node == 0 or self.findSurfaceForNode(self.focused_node) != c.surface_id) {
                        self.focused_node = c.root_node_id;
                    }
                }
                self.syncLayoutIfDirty();

                if (record_history) self.recordCommand(cmd);
                if (emit_responses) {
                    if (c.root_node_id != 0 and !emitted_promoted_insert) {
                        if (self.kernel.arena.findIndexById(c.root_node_id)) |ridx| {
                            const rnd = &self.kernel.arena.nodes[ridx];
                            var pflags: u8 = 0;
                            if (rnd.style.checked) pflags |= dom_patch.DomPatch.FLAG_CHECKED;
                            if (rnd.style.toggled) pflags |= dom_patch.DomPatch.FLAG_TOGGLED;
                            if (rnd.style.focusable) pflags |= dom_patch.DomPatch.FLAG_FOCUSABLE;
                            if (self.focused_node == rnd.id) pflags |= dom_patch.DomPatch.FLAG_FOCUSED;
                            _ = self.dom_patches.push(dom_patch.DomPatch.initText(
                                .insert_node,
                                rnd.id,
                                COMPOSITOR_ROOT_NODE_ID,
                                c.surface_id,
                                @backingInt(rnd.style.role),
                                pflags,
                                rnd.presentedRect(),
                                rnd.labelSlice(),
                            ));
                        }
                    }
                    self.emitChangedRectPatches(&was_alive, &prev_rects, c.root_node_id);
                    self.emitFocusPatchIfChanged(prev_focus);
                    try self.pushSurfaceInfo(cmd.header.seq, &self.surfaces[slot]);
                    try self.pushAck(cmd.header.seq);
                    emitted += 2;
                }
            },
            .destroy_surface => {
                const d = cmd.payload.destroy_surface;
                const slot = self.findSurfaceIndex(d.surface_id) orelse {
                    if (emit_responses) {
                        try self.pushError(cmd.header.seq, .surface_not_found, d.surface_id);
                        return 1;
                    }
                    return error.SurfaceNotFound;
                };

                const prev_focus = self.focused_node;
                var was_alive: [layout.MAX_NODES]bool = undefined;
                var prev_rects: [layout.MAX_NODES][4]f32 = undefined;
                if (emit_responses) {
                    self.snapshotPresentedRects(&was_alive, &prev_rects);
                }

                const root_id = self.surfaces[slot].root_node_id;
                if (root_id != 0) {
                    _ = self.kernel.arena.removeSubtree(root_id);
                    self.pruneOrphanHrefs();
                    if (emit_responses) {
                        _ = self.dom_patches.push(dom_patch.DomPatch.initText(.remove_node, root_id, 0, d.surface_id, 0, 0, .{ 0, 0, 0, 0 }, ""));
                    }
                    self.kernel.layout_dirty = true;
                }
                if (emit_responses) {
                    _ = self.dom_patches.push(dom_patch.DomPatch.initText(.remove_surface, root_id, 0, d.surface_id, 0, 0, .{ 0, 0, 0, 0 }, ""));
                }
                self.surfaces[slot] = .{};
                assert(self.surface_count > 0);
                self.surface_count -= 1;

                if (self.focused_surface == d.surface_id) {
                    self.promoteTopSurfaceFocus();
                }
                self.syncLayoutIfDirty();
                if (emit_responses) {
                    self.emitChangedRectPatches(&was_alive, &prev_rects, 0);
                    self.emitFocusPatchIfChanged(prev_focus);
                }

                if (record_history) self.recordCommand(cmd);
                if (emit_responses) {
                    try self.pushAck(cmd.header.seq);
                    emitted += 1;
                }
            },
            .focus_surface => {
                const f = cmd.payload.focus_surface;
                const slot = self.findSurfaceIndex(f.surface_id) orelse {
                    if (emit_responses) {
                        try self.pushError(cmd.header.seq, .surface_not_found, f.surface_id);
                        return 1;
                    }
                    return error.SurfaceNotFound;
                };

                const prev_focus = self.focused_node;
                if (self.next_z_layer >= std.math.maxInt(i32) - 1) self.compactZLayers();
                self.surfaces[slot].z_layer = self.next_z_layer;
                self.next_z_layer += 1;
                self.setFocusedSurfaceInternal(f.surface_id);
                self.syncSurfaceOrder();
                if (emit_responses) {
                    self.emitFocusPatchIfChanged(prev_focus);
                }

                if (record_history) self.recordCommand(cmd);
                if (emit_responses) {
                    try self.pushSurfaceInfo(cmd.header.seq, &self.surfaces[slot]);
                    try self.pushAck(cmd.header.seq);
                    emitted += 2;
                }
            },
            .attach_external_surface => {
                const a = cmd.payload.attach_external_surface;
                const kind = std.enums.fromInt(protocol.SurfaceKind, a.kind) orelse {
                    if (emit_responses) {
                        try self.pushError(cmd.header.seq, .invalid_enum, a.surface_id);
                        return 1;
                    }
                    return error.InvalidEnum;
                };
                const slot = self.findSurfaceIndex(a.surface_id) orelse {
                    if (emit_responses) {
                        try self.pushError(cmd.header.seq, .surface_not_found, a.surface_id);
                        return 1;
                    }
                    return error.SurfaceNotFound;
                };

                self.surfaces[slot].kind = kind;
                self.surfaces[slot].external_handle = a.external_handle;
                self.surfaces[slot].external_pid = a.external_pid;
                self.surfaces[slot].tex_width = a.tex_width;
                self.surfaces[slot].tex_height = a.tex_height;
                self.surfaces[slot].flags |= (a.flags & ~SURFACE_FLAG_FOCUSED);
                self.kernel.layout_dirty = true;
                self.syncLayoutIfDirty();

                if (record_history) self.recordCommand(cmd);
                if (emit_responses) {
                    try self.pushSurfaceInfo(cmd.header.seq, &self.surfaces[slot]);
                    try self.pushAck(cmd.header.seq);
                    emitted += 2;
                }
            },
            .forward_input => {
                const fi = cmd.payload.forward_input;
                _ = std.enums.fromInt(protocol.InputKind, fi.input_kind) orelse {
                    if (emit_responses) {
                        try self.pushError(cmd.header.seq, .invalid_enum, fi.surface_id);
                        return 1;
                    }
                    return error.InvalidEnum;
                };
                const target_id = if (fi.surface_id != 0) fi.surface_id else self.focused_surface;
                const slot = self.findSurfaceIndex(target_id) orelse {
                    if (emit_responses) {
                        try self.pushError(cmd.header.seq, .surface_not_found, target_id);
                        return 1;
                    }
                    return error.SurfaceNotFound;
                };

                const s = &self.surfaces[slot];
                const local_x = fi.x - s.bounds[0];
                const local_y = fi.y - s.bounds[1];

                if (record_history) self.recordCommand(cmd);
                if (emit_responses) {
                    var txt: [52]u8 = @splat(0);
                    const tlen: u8 = @intCast(@min(@as(usize, fi.text_len), fi.text.len));
                    if (tlen > 0) @memcpy(txt[0..tlen], fi.text[0..tlen]);

                    var resp: protocol.Response = .{
                        .header = .{
                            .kind = @backingInt(protocol.ResponseKind.input_forwarded),
                            .seq = cmd.header.seq,
                        },
                        .payload = .{ .input_forwarded = .{
                            .external_handle = s.external_handle,
                            .surface_id = s.surface_id,
                            .key_code = fi.key_code,
                            .local_x = local_x,
                            .local_y = local_y,
                            .delta_x = fi.delta_x,
                            .delta_y = fi.delta_y,
                            .input_kind = fi.input_kind,
                            .button_or_mods = fi.button_or_mods,
                            .text_len = tlen,
                            .text = txt,
                        } },
                    };
                    resp.finalize();
                    try self.outbox.push(resp);
                    try self.pushAck(cmd.header.seq);
                    emitted += 2;
                }
            },
            .query_tree => {
                const q = cmd.payload.query_tree;

                if (emit_responses) {
                    const avail = self.outbox.available();
                    if (avail == 0) return error.RingFull;
                    const max_emit: u32 = if (q.max_results == 0)
                        (if (avail > 1) avail - 1 else 0)
                    else
                        @min(q.max_results, if (avail > 1) avail - 1 else 0);

                    var matched: u32 = 0;
                    var sent: u32 = 0;
                    var i: u32 = 0;
                    while (i < layout.MAX_NODES) : (i += 1) {
                        const node = &self.kernel.arena.nodes[i];
                        if (!node.alive or node.id == COMPOSITOR_ROOT_NODE_ID) continue;

                        const surf_id = self.findSurfaceForNode(node.id);
                        if (q.surface_id != 0 and surf_id != q.surface_id) continue;
                        if (q.role_filter != 0xFF and @backingInt(node.style.role) != q.role_filter) continue;

                        if (matched < q.cursor_offset) {
                            matched += 1;
                            continue;
                        }
                        if (sent >= max_emit) break;

                        var flags: u8 = 0;
                        if (node.style.focusable) flags |= NODE_INFO_FLAG_FOCUSABLE;
                        if (node.style.checked) flags |= NODE_INFO_FLAG_CHECKED;
                        if (self.focused_node == node.id) flags |= NODE_INFO_FLAG_FOCUSED;

                        const parent_id: u32 = if (node.parent_idx == layout.INVALID_INDEX)
                            layout.ROOT_PARENT_ID
                        else
                            self.kernel.arena.nodes[node.parent_idx].id;

                        var lbl: [32]u8 = @splat(0);
                        const sl = dom_patch.utf8SafePrefix(node.labelSlice(), lbl.len);
                        const sl_len: u8 = @intCast(sl.len);
                        if (sl_len > 0) @memcpy(lbl[0..sl_len], sl);

                        var resp: protocol.Response = .{
                            .header = .{
                                .kind = @backingInt(protocol.ResponseKind.node_info),
                                .seq = cmd.header.seq,
                            },
                            .payload = .{ .node_info = .{
                                .node_id = node.id,
                                .parent_id = parent_id,
                                .surface_id = surf_id,
                                .role = @backingInt(node.style.role),
                                .flags = flags,
                                .label_len = sl_len,
                                .rect = node.presentedRect(),
                                .label = lbl,
                            } },
                        };
                        resp.finalize();
                        try self.outbox.push(resp);
                        emitted += 1;
                        sent += 1;
                        matched += 1;
                    }

                    try self.pushAck(cmd.header.seq);
                    emitted += 1;
                }
            },
            .invoke_node => {
                const inv = cmd.payload.invoke_node;
                const action = std.enums.fromInt(protocol.ActionKind, inv.action) orelse {
                    if (emit_responses) {
                        try self.pushError(cmd.header.seq, .invalid_enum, inv.node_id);
                        return 1;
                    }
                    return error.InvalidEnum;
                };
                const idx = self.kernel.arena.findIndexById(inv.node_id) orelse {
                    if (emit_responses) {
                        try self.pushError(cmd.header.seq, .node_not_found, inv.node_id);
                        return 1;
                    }
                    return error.NodeNotFound;
                };

                const node = &self.kernel.arena.nodes[idx];
                if (action == .set_value and node.style.role != .input) {
                    if (emit_responses) {
                        try self.pushError(cmd.header.seq, .invalid_frame, inv.node_id);
                        return 1;
                    }
                    return error.InvalidNodeRole;
                }
                const surf_id = self.findSurfaceForNode(node.id);
                var was_alive: [layout.MAX_NODES]bool = undefined;
                var prev_rects: [layout.MAX_NODES][4]f32 = undefined;
                if (emit_responses) {
                    self.snapshotPresentedRects(&was_alive, &prev_rects);
                }

                switch (action) {
                    .click => {
                        if (node.style.focusable) {
                            self.focused_node = node.id;
                            if (surf_id != 0) self.setFocusedSurfaceInternal(surf_id);
                        }
                    },
                    .toggle => {
                        node.style.checked = !node.style.checked;
                        node.style.toggled = true;
                        self.kernel.layout_dirty = true;
                    },
                    .focus => {
                        self.focused_node = node.id;
                        if (surf_id != 0) self.setFocusedSurfaceInternal(surf_id);
                    },
                    .set_value => {
                        const vlen: usize = @min(@as(usize, inv.text_len), inv.text.len);
                        node.setLabel(inv.text[0..vlen]);
                        self.kernel.layout_dirty = true;
                    },
                    .scroll => {
                        self.kernel.layout_dirty = true;
                    },
                }

                self.syncLayoutIfDirty();
                if (emit_responses) {
                    var pflags: u8 = 0;
                    if (node.style.checked) pflags |= dom_patch.DomPatch.FLAG_CHECKED;
                    if (node.style.focusable) pflags |= dom_patch.DomPatch.FLAG_FOCUSABLE;
                    if (self.focused_node == node.id) pflags |= dom_patch.DomPatch.FLAG_FOCUSED;
                    switch (action) {
                        .toggle => {
                            _ = self.dom_patches.push(dom_patch.DomPatch.initText(.set_checked, node.id, 0, surf_id, @backingInt(node.style.role), pflags, node.presentedRect(), ""));
                        },
                        .focus, .click => {
                            if (self.focused_node == node.id) {
                                _ = self.dom_patches.push(dom_patch.DomPatch.initText(.set_focus, node.id, 0, surf_id, @backingInt(node.style.role), pflags, node.presentedRect(), ""));
                            }
                        },
                        .set_value => {
                            _ = self.dom_patches.push(dom_patch.DomPatch.initText(.set_text, node.id, 0, surf_id, @backingInt(node.style.role), pflags, node.presentedRect(), node.labelSlice()));
                        },
                        .scroll => {},
                    }
                    self.emitChangedRectPatches(&was_alive, &prev_rects, 0);
                }
                if (record_history) self.recordCommand(cmd);
                if (emit_responses) {
                    var txt: [63]u8 = @splat(0);
                    const src_txt = if (action == .set_value)
                        node.labelSlice()
                    else
                        inv.text[0..@min(@as(usize, inv.text_len), inv.text.len)];
                    const safe_txt = dom_patch.utf8SafePrefix(src_txt, txt.len);
                    const tlen: u8 = @intCast(safe_txt.len);
                    if (tlen > 0) @memcpy(txt[0..tlen], safe_txt);

                    var ev: protocol.Response = .{
                        .header = .{
                            .kind = @backingInt(protocol.ResponseKind.action_event),
                            .seq = cmd.header.seq,
                        },
                        .payload = .{ .action_event = .{
                            .node_id = node.id,
                            .surface_id = surf_id,
                            .action = inv.action,
                            .checked = if (node.style.checked) 1 else 0,
                            .value_f32 = inv.value_f32,
                            .value_i32 = inv.value_i32,
                            .text_len = tlen,
                            .text = txt,
                        } },
                    };
                    ev.finalize();
                    try self.outbox.push(ev);
                    try self.pushAck(cmd.header.seq);
                    emitted += 2;
                }
            },
            .set_surface_bounds => {
                const sb = cmd.payload.set_surface_bounds;
                const slot = self.findSurfaceIndex(sb.surface_id) orelse {
                    if (emit_responses) {
                        try self.pushError(cmd.header.seq, .surface_not_found, sb.surface_id);
                        return 1;
                    }
                    return error.SurfaceNotFound;
                };
                if (!boundsAreValid(sb.bounds)) {
                    if (emit_responses) {
                        try self.pushError(cmd.header.seq, .invalid_frame, sb.surface_id);
                        return 1;
                    }
                    return error.InvalidBounds;
                }
                var was_alive: [layout.MAX_NODES]bool = undefined;
                var prev_rects: [layout.MAX_NODES][4]f32 = undefined;
                if (emit_responses) {
                    self.snapshotPresentedRects(&was_alive, &prev_rects);
                }
                self.applySurfaceBounds(slot, sb.bounds);
                self.syncLayoutIfDirty();
                if (emit_responses) {
                    self.emitChangedRectPatches(&was_alive, &prev_rects, 0);
                }
                if (record_history) self.recordCommand(cmd);
                if (emit_responses) {
                    try self.pushSurfaceInfo(cmd.header.seq, &self.surfaces[slot]);
                    try self.pushAck(cmd.header.seq);
                    emitted += 2;
                }
            },
            .tile_surfaces => {
                const ts = cmd.payload.tile_surfaces;
                const mode = std.enums.fromInt(protocol.TileMode, ts.mode) orelse {
                    if (emit_responses) {
                        try self.pushError(cmd.header.seq, .invalid_enum, ts.mode);
                        return 1;
                    }
                    return error.InvalidEnum;
                };
                const use_viewport = (ts.region[0] == 0.0 and ts.region[1] == 0.0 and ts.region[2] == 0.0 and ts.region[3] == 0.0);
                if ((!use_viewport and !boundsAreValid(ts.region)) or
                    !std.math.isFinite(ts.padding) or !std.math.isFinite(ts.gap) or !std.math.isFinite(ts.master_ratio))
                {
                    if (emit_responses) {
                        try self.pushError(cmd.header.seq, .invalid_frame, ts.mode);
                        return 1;
                    }
                    return error.InvalidBounds;
                }
                const rx: f32 = if (use_viewport) 0.0 else ts.region[0];
                const ry: f32 = if (use_viewport) 0.0 else ts.region[1];
                const rw: f32 = if (use_viewport) @floatFromInt(self.kernel.viewport_w) else ts.region[2];
                const rh: f32 = if (use_viewport) @floatFromInt(self.kernel.viewport_h) else ts.region[3];
                const pad: f32 = @max(0.0, ts.padding);
                const gap: f32 = @max(0.0, ts.gap);
                const ratio: f32 = std.math.clamp(ts.master_ratio, 0.2, 0.8);

                // Collect visible surface slots in deterministic order (focused surface first for master_stack).
                var slots: [MAX_SURFACES]u32 = undefined;
                var n: u32 = 0;
                if (mode == .master_stack and self.focused_surface != 0) {
                    if (self.findSurfaceIndex(self.focused_surface)) |fslot| {
                        if ((self.surfaces[fslot].flags & SURFACE_FLAG_VISIBLE) != 0) {
                            slots[n] = fslot;
                            n += 1;
                        }
                    }
                }
                var si: u32 = 0;
                while (si < MAX_SURFACES) : (si += 1) {
                    if (!self.surfaces[si].alive or (self.surfaces[si].flags & SURFACE_FLAG_VISIBLE) == 0) continue;
                    if (mode == .master_stack and n > 0 and slots[0] == si) continue;
                    slots[n] = si;
                    n += 1;
                }

                const ix = rx + pad;
                const iy = ry + pad;
                const iw = @max(1.0, rw - pad * 2.0);
                const ih = @max(1.0, rh - pad * 2.0);

                var target_bounds: [MAX_SURFACES][4]f32 = undefined;
                if (n == 1) {
                    target_bounds[0] = .{ ix, iy, iw, ih };
                } else if (n > 1) {
                    switch (mode) {
                        .horizontal_split => {
                            const total_gap = gap * @as(f32, @floatFromInt(n - 1));
                            const cell_w = @max(1.0, (iw - total_gap) / @as(f32, @floatFromInt(n)));
                            var k: u32 = 0;
                            while (k < n) : (k += 1) {
                                const cx = ix + @as(f32, @floatFromInt(k)) * (cell_w + gap);
                                target_bounds[k] = .{ cx, iy, cell_w, ih };
                            }
                        },
                        .vertical_split => {
                            const total_gap = gap * @as(f32, @floatFromInt(n - 1));
                            const cell_h = @max(1.0, (ih - total_gap) / @as(f32, @floatFromInt(n)));
                            var k: u32 = 0;
                            while (k < n) : (k += 1) {
                                const cy = iy + @as(f32, @floatFromInt(k)) * (cell_h + gap);
                                target_bounds[k] = .{ ix, cy, iw, cell_h };
                            }
                        },
                        .master_stack => {
                            const master_w = @max(1.0, (iw - gap) * ratio);
                            const stack_w = @max(1.0, iw - gap - master_w);
                            const stack_n = n - 1;
                            const stack_gap = gap * @as(f32, @floatFromInt(stack_n - 1));
                            const cell_h = @max(1.0, (ih - stack_gap) / @as(f32, @floatFromInt(stack_n)));
                            target_bounds[0] = .{ ix, iy, master_w, ih };
                            var k: u32 = 1;
                            while (k < n) : (k += 1) {
                                const cy = iy + @as(f32, @floatFromInt(k - 1)) * (cell_h + gap);
                                target_bounds[k] = .{ ix + master_w + gap, cy, stack_w, cell_h };
                            }
                        },
                        .grid => {
                            var cols: u32 = 1;
                            while (cols * cols < n) : (cols += 1) {}
                            const rows: u32 = (n + cols - 1) / cols;
                            const cell_w = @max(1.0, (iw - gap * @as(f32, @floatFromInt(cols - 1))) / @as(f32, @floatFromInt(cols)));
                            const cell_h = @max(1.0, (ih - gap * @as(f32, @floatFromInt(rows - 1))) / @as(f32, @floatFromInt(rows)));
                            var k: u32 = 0;
                            while (k < n) : (k += 1) {
                                const c_idx = k % cols;
                                const r_idx = k / cols;
                                const cx = ix + @as(f32, @floatFromInt(c_idx)) * (cell_w + gap);
                                const cy = iy + @as(f32, @floatFromInt(r_idx)) * (cell_h + gap);
                                target_bounds[k] = .{ cx, cy, cell_w, cell_h };
                            }
                        },
                    }
                }

                // Validate all computed bounds before mutating any surface (prevents f32 overflow to inf).
                var vk: u32 = 0;
                while (vk < n) : (vk += 1) {
                    if (!boundsAreValid(target_bounds[vk])) {
                        if (emit_responses) {
                            try self.pushError(cmd.header.seq, .invalid_frame, ts.mode);
                            return 1;
                        }
                        return error.InvalidBounds;
                    }
                }
                var was_alive: [layout.MAX_NODES]bool = undefined;
                var prev_rects: [layout.MAX_NODES][4]f32 = undefined;
                if (emit_responses) {
                    self.snapshotPresentedRects(&was_alive, &prev_rects);
                }
                var ak: u32 = 0;
                while (ak < n) : (ak += 1) {
                    self.applySurfaceBounds(slots[ak], target_bounds[ak]);
                }

                self.syncLayoutIfDirty();
                if (emit_responses) {
                    self.emitChangedRectPatches(&was_alive, &prev_rects, 0);
                }
                if (record_history) self.recordCommand(cmd);
                if (emit_responses) {
                    var k: u32 = 0;
                    while (k < n) : (k += 1) {
                        if (self.outbox.available() > 1) {
                            try self.pushSurfaceInfo(cmd.header.seq, &self.surfaces[slots[k]]);
                            emitted += 1;
                        }
                    }
                    try self.pushAck(cmd.header.seq);
                    emitted += 1;
                }
            },
            .replay_seek => {
                const target = cmd.payload.replay_seek.target_len;
                if (self.history_truncated or target > self.history_len) {
                    if (emit_responses) {
                        try self.pushError(cmd.header.seq, .out_of_range, target);
                        return 1;
                    }
                    return if (self.history_truncated) error.HistoryTruncated else error.OutOfRange;
                }
                _ = try self.seekToCommand(target);
                if (emit_responses) {
                    try self.pushAck(cmd.header.seq);
                    emitted += 1;
                }
            },
        }

        return emitted;
    }

    fn boundsAreValid(b: [4]f32) bool {
        return std.math.isFinite(b[0]) and std.math.isFinite(b[1]) and
            std.math.isFinite(b[2]) and std.math.isFinite(b[3]) and
            @abs(b[0]) <= layout.MAX_COORD and @abs(b[1]) <= layout.MAX_COORD and
            b[2] > 0.0 and b[2] <= layout.MAX_DIMENSION and
            b[3] > 0.0 and b[3] <= layout.MAX_DIMENSION;
    }

    fn syncLayoutIfDirty(self: *EtchCompositor) void {
        if (self.kernel.layout_dirty) {
            self.kernel.arena.computeLayout(
                @floatFromInt(self.kernel.viewport_w),
                @floatFromInt(self.kernel.viewport_h),
            );
            const order = self.kernel.arena.order_buf[0..self.kernel.arena.order_len];
            for (order) |idx| {
                const node = &self.kernel.arena.nodes[idx];
                if ((node.client_geom_mask & (1 << 0)) == 0) node.anim_x.snap(node.target_rect[0]);
                if ((node.client_geom_mask & (1 << 1)) == 0) node.anim_y.snap(node.target_rect[1]);
                if ((node.client_geom_mask & (1 << 2)) == 0) node.anim_w.snap(node.target_rect[2]);
                if ((node.client_geom_mask & (1 << 3)) == 0) node.anim_h.snap(node.target_rect[3]);
            }
            self.syncSurfaceOrder();
            self.kernel.layout_dirty = false;
        }
    }

    fn isNodeDescendantOf(self: *const EtchCompositor, node_id: u32, ancestor_id: u32) bool {
        if (node_id == 0 or ancestor_id == 0) return false;
        var cur = self.kernel.arena.findIndexById(node_id) orelse return false;
        var guard: u32 = 0;
        while (cur != layout.INVALID_INDEX and guard < layout.MAX_NODES) : (guard += 1) {
            const n = &self.kernel.arena.nodes[cur];
            if (!n.alive) break;
            if (n.id == ancestor_id) return true;
            cur = n.parent_idx;
        }
        return false;
    }

    fn isLiveSurfaceRoot(self: *const EtchCompositor, node_id: u32) bool {
        if (node_id == 0) return false;
        for (&self.surfaces) |*s| {
            if (s.alive and s.root_node_id == node_id) return true;
        }
        return false;
    }

    fn subtreeContainsLiveSurfaceRoot(self: *const EtchCompositor, node_id: u32) bool {
        if (node_id == 0) return false;
        for (&self.surfaces) |*s| {
            if (!s.alive or s.root_node_id == 0) continue;
            if (s.root_node_id == node_id or self.isNodeDescendantOf(s.root_node_id, node_id)) {
                return true;
            }
        }
        return false;
    }

    fn upsertCreatesSurfaceOverlap(self: *const EtchCompositor, node_id: u32, parent_id: u32) bool {
        if (node_id == 0 or parent_id == 0) return false;
        var owned_sid: u32 = 0;
        for (&self.surfaces) |*s| {
            if (!s.alive or s.root_node_id == 0) continue;
            if (s.root_node_id == node_id or self.isNodeDescendantOf(s.root_node_id, node_id)) {
                owned_sid = s.surface_id;
                break;
            }
        }
        if (owned_sid == 0) return false;
        for (&self.surfaces) |*s| {
            if (!s.alive or s.surface_id == owned_sid or s.root_node_id == 0) continue;
            if (s.root_node_id == parent_id or self.isNodeDescendantOf(parent_id, s.root_node_id)) {
                return true;
            }
        }
        return false;
    }

    fn isRootOwnedByOtherSurface(self: *const EtchCompositor, root_node_id: u32, surface_id: u32) bool {
        if (root_node_id == 0) return false;
        for (&self.surfaces) |*s| {
            if (!s.alive or s.surface_id == surface_id or s.root_node_id == 0) continue;
            if (s.root_node_id == root_node_id or
                self.isNodeDescendantOf(root_node_id, s.root_node_id) or
                self.isNodeDescendantOf(s.root_node_id, root_node_id))
            {
                return true;
            }
        }
        return false;
    }

    fn surfaceSlotsByLayer(self: *const EtchCompositor, slots: *[MAX_SURFACES]u32) []const u32 {
        var n: u32 = 0;
        var i: u32 = 0;
        while (i < MAX_SURFACES) : (i += 1) {
            if (self.surfaces[i].alive) {
                slots[n] = i;
                n += 1;
            }
        }
        // Insertion sort by ascending z_layer (bounded by MAX_SURFACES = 32).
        var a: u32 = 1;
        while (a < n) : (a += 1) {
            const key = slots[a];
            const key_z = self.surfaces[key].z_layer;
            var b: u32 = a;
            while (b > 0 and self.surfaces[slots[b - 1]].z_layer > key_z) : (b -= 1) {
                slots[b] = slots[b - 1];
            }
            slots[b] = key;
        }
        assert(n == self.surface_count);
        return slots[0..n];
    }

    fn syncSurfaceOrder(self: *EtchCompositor) void {
        if (self.surface_count < 2) return;
        var slots: [MAX_SURFACES]u32 = undefined;
        var roots: [MAX_SURFACES]u32 = undefined;
        var count: usize = 0;
        for (self.surfaceSlotsByLayer(&slots)) |slot| {
            const id = self.surfaces[slot].root_node_id;
            if (id == 0) continue;
            roots[count] = id;
            count += 1;
        }
        self.kernel.arena.orderSubtrees(roots[0..count]);
    }

    fn compactZLayers(self: *EtchCompositor) void {
        var slots: [MAX_SURFACES]u32 = undefined;
        const ordered = self.surfaceSlotsByLayer(&slots);
        for (ordered, 1..) |slot, layer| {
            self.surfaces[slot].z_layer = @intCast(layer);
        }
        self.next_z_layer = @intCast(ordered.len + 1);
    }

    fn recordCommand(self: *EtchCompositor, cmd: *const protocol.Command) void {
        const entry: HistoryEntry = .{ .command = cmd.* };
        self.recordHistoryEntry(&entry);
    }

    fn recordHistoryEntry(self: *EtchCompositor, entry: *const HistoryEntry) void {
        if (self.history_cursor < self.history_len) {
            self.history_len = self.history_cursor;
            self.history_truncated = false;
        }
        if (self.history_len < MAX_HISTORY) {
            self.history[self.history_len] = entry.*;
            self.history_len += 1;
            self.history_cursor = self.history_len;
        } else {
            self.history_truncated = true;
        }
    }

    fn pruneOrphanHrefs(self: *EtchCompositor) void {
        for (&self.hrefs.entries) |*e| {
            if (e.occupied and self.kernel.arena.findIndexById(e.node_id) == null) {
                e.* = .{};
            }
        }
    }

    pub fn findSurfaceIndex(self: *const EtchCompositor, surface_id: u32) ?u32 {
        var i: u32 = 0;
        while (i < MAX_SURFACES) : (i += 1) {
            if (self.surfaces[i].alive and self.surfaces[i].surface_id == surface_id) {
                return i;
            }
        }
        return null;
    }

    fn findFreeSurfaceSlot(self: *const EtchCompositor) ?u32 {
        var i: u32 = 0;
        while (i < MAX_SURFACES) : (i += 1) {
            if (!self.surfaces[i].alive) return i;
        }
        return null;
    }

    fn applySurfaceBounds(self: *EtchCompositor, slot: u32, bounds: [4]f32) void {
        assert(slot < MAX_SURFACES);
        self.surfaces[slot].bounds = bounds;
        const root_id = self.surfaces[slot].root_node_id;
        if (root_id != 0) {
            if (self.kernel.arena.findIndexById(root_id)) |idx| {
                var st = self.kernel.arena.nodes[idx].style;
                st.pos_x = bounds[0];
                st.pos_y = bounds[1];
                st.width = @max(1.0, bounds[2]);
                st.height = @max(1.0, bounds[3]);
                st.position = .absolute;
                var lbl_buf: [64]u8 = undefined;
                const lslice = self.kernel.arena.nodes[idx].labelSlice();
                const llen = lslice.len;
                @memcpy(lbl_buf[0..llen], lslice);
                if (self.kernel.arena.findIndexById(COMPOSITOR_ROOT_NODE_ID) != null and
                    self.kernel.arena.nodes[idx].parent_idx == layout.INVALID_INDEX)
                {
                    _ = self.kernel.arena.upsertNode(root_id, COMPOSITOR_ROOT_NODE_ID, st, lbl_buf[0..llen]) catch {
                        self.kernel.arena.nodes[idx].style = st;
                    };
                } else {
                    self.kernel.arena.nodes[idx].style = st;
                    self.kernel.arena.nodes[idx].client_geom_mask = 0;
                }
            }
        }
        self.kernel.layout_dirty = true;
    }

    fn setFocusedSurfaceInternal(self: *EtchCompositor, surface_id: u32) void {
        var found_root: u32 = 0;
        for (&self.surfaces) |*s| {
            if (!s.alive) continue;
            if (s.surface_id == surface_id) {
                s.flags |= SURFACE_FLAG_FOCUSED;
                found_root = s.root_node_id;
            } else {
                s.flags &= ~SURFACE_FLAG_FOCUSED;
            }
        }
        self.focused_surface = surface_id;
        if (self.focused_node == 0 or self.findSurfaceForNode(self.focused_node) != surface_id) {
            self.focused_node = found_root;
        }
    }

    fn promoteTopSurfaceFocus(self: *EtchCompositor) void {
        var best_id: u32 = 0;
        var best_z: i32 = std.math.minInt(i32);
        for (&self.surfaces) |*s| {
            if (!s.alive) continue;
            if (s.z_layer >= best_z) {
                best_z = s.z_layer;
                best_id = s.surface_id;
            }
        }
        self.focused_node = 0;
        if (best_id != 0) {
            self.setFocusedSurfaceInternal(best_id);
        } else {
            self.focused_surface = 0;
        }
    }

    /// Resolves which surface owns `node_id` by iteratively walking parent links (bounded by MAX_DEPTH).
    pub fn findSurfaceForNode(self: *const EtchCompositor, node_id: u32) u32 {
        var idx = self.kernel.arena.findIndexById(node_id) orelse return 0;
        var depth: u32 = 0;
        while (depth < layout.MAX_DEPTH) : (depth += 1) {
            const node = &self.kernel.arena.nodes[idx];
            if (!node.alive) return 0;
            for (&self.surfaces) |*s| {
                if (s.alive and s.root_node_id != 0 and s.root_node_id == node.id) {
                    return s.surface_id;
                }
            }
            if (node.parent_idx == layout.INVALID_INDEX) return 0;
            idx = node.parent_idx;
        }
        return 0;
    }

    pub fn pushAck(self: *EtchCompositor, seq: u32) !void {
        var resp: protocol.Response = .{
            .header = .{
                .kind = @backingInt(protocol.ResponseKind.ack),
                .seq = seq,
            },
            .payload = .{ .ack = .{
                .state_hash = self.stateHash64(),
                .frame_index = self.kernel.frame_index,
                .surface_count = self.surface_count,
                .node_count = self.kernel.arena.node_count,
                .history_len = self.history_len,
                .focused_surface = self.focused_surface,
                .focused_node = self.focused_node,
            } },
        };
        resp.finalize();
        try self.outbox.push(resp);
    }

    fn pushError(self: *EtchCompositor, seq: u32, code: protocol.ErrorCode, detail_id: u32) !void {
        var resp: protocol.Response = .{
            .header = .{
                .kind = @backingInt(protocol.ResponseKind.err),
                .seq = seq,
            },
            .payload = .{ .err = .{
                .code = @backingInt(code),
                .detail_id = detail_id,
            } },
        };
        resp.finalize();
        try self.outbox.push(resp);
    }

    fn pushSurfaceInfo(self: *EtchCompositor, seq: u32, s: *const Surface) !void {
        var resp: protocol.Response = .{
            .header = .{
                .kind = @backingInt(protocol.ResponseKind.surface_info),
                .seq = seq,
            },
            .payload = .{ .surface_info = .{
                .surface_id = s.surface_id,
                .root_node_id = s.root_node_id,
                .z_layer = s.z_layer,
                .flags = s.flags,
                .bounds = s.bounds,
                .title_len = s.title_len,
                .title = s.title,
                .external_handle = s.external_handle,
                .external_pid = s.external_pid,
                .tex_width = s.tex_width,
                .tex_height = s.tex_height,
                .kind = @backingInt(s.kind),
            } },
        };
        resp.finalize();
        try self.outbox.push(resp);
    }

    /// Computes a deterministic 64-bit FNV-1a hash over all semantic compositor and layout state.
    pub fn stateHash64(self: *const EtchCompositor) u64 {
        var h: u64 = 14695981039346656037;
        hashU32(&h, self.kernel.viewport_w);
        hashU32(&h, self.kernel.viewport_h);
        hashU64(&h, self.kernel.frame_index);
        hashU64(&h, self.kernel.clock_ns);
        hashU32(&h, self.surface_count);
        hashU32(&h, self.focused_surface);
        hashU32(&h, self.focused_node);
        hashBytes(&h, self.route.pathSlice());
        var href_count: u32 = 0;
        var href_xor: u64 = 0;
        var href_sum: u64 = 0;
        for (&self.hrefs.entries) |*he| {
            if (!he.occupied) continue;
            var eh: u64 = 14695981039346656037;
            hashU32(&eh, he.node_id);
            hashBytes(&eh, he.slice());
            href_xor ^= eh;
            href_sum +%= eh;
            href_count += 1;
        }
        hashU32(&h, href_count);
        hashU64(&h, href_xor);
        hashU64(&h, href_sum);

        for (&self.surfaces) |*s| {
            if (!s.alive) continue;
            hashU32(&h, s.surface_id);
            hashU32(&h, s.root_node_id);
            hashU32(&h, @bitCast(s.z_layer));
            hashU32(&h, s.flags);
            hashU32(&h, @backingInt(s.kind));
            hashU64(&h, s.external_handle);
            hashU32(&h, s.external_pid);
            hashU32(&h, s.tex_width);
            hashU32(&h, s.tex_height);
            for (s.bounds) |b| hashU32(&h, @bitCast(b));
            hashBytes(&h, s.titleSlice());
        }

        var i: u32 = 0;
        while (i < layout.MAX_NODES) : (i += 1) {
            const node = &self.kernel.arena.nodes[i];
            if (!node.alive) continue;
            hashU32(&h, node.id);
            hashU32(&h, node.parent_idx);
            const first_child_id: u32 = if (node.first_child == layout.INVALID_INDEX) 0 else self.kernel.arena.nodes[node.first_child].id;
            const next_sibling_id: u32 = if (node.next_sibling == layout.INVALID_INDEX) 0 else self.kernel.arena.nodes[node.next_sibling].id;
            hashU32(&h, first_child_id);
            hashU32(&h, next_sibling_id);
            hashU32(&h, @backingInt(node.style.role));
            hashU32(&h, @as(u32, if (node.style.focusable) 1 else 0) |
                (@as(u32, if (node.style.checked) 2 else 0)) |
                (@as(u32, if (node.style.role == .button and node.style.toggled) 4 else 0)));
            for (node.presentedRect()) |v| hashU32(&h, @bitCast(v));
            hashBytes(&h, node.labelSlice());
        }

        return h;
    }

    /// Writes the full semantic compositor snapshot (surfaces, focus, state hash, and nodes) as JSON.
    pub fn writeSemanticJson(self: *const EtchCompositor, writer: anytype) !void {
        try writer.print(
            "{{\"protocol\":\"etch\",\"version\":{d},\"frame\":{d},\"state_hash\":\"{x:0>16}\",\"focused_surface\":{d},\"focused_node\":{d},\"surfaces\":[",
            .{
                protocol.WIRE_VERSION,
                self.kernel.frame_index,
                self.stateHash64(),
                self.focused_surface,
                self.focused_node,
            },
        );
        var surf_written: u32 = 0;
        for (&self.surfaces) |*s| {
            if (!s.alive) continue;
            if (surf_written > 0) try writer.writeByte(',');
            try writer.print(
                "{{\"id\":{d},\"root\":{d},\"z\":{d},\"kind\":\"{s}\",\"external_handle\":{d},\"external_pid\":{d},\"focused\":{},\"title\":",
                .{
                    s.surface_id,
                    s.root_node_id,
                    s.z_layer,
                    s.kind.name(),
                    s.external_handle,
                    s.external_pid,
                    (s.flags & SURFACE_FLAG_FOCUSED) != 0,
                },
            );
            try writeJsonEscaped(writer, s.titleSlice());
            try writer.print(
                ",\"bounds\":[{d:.1},{d:.1},{d:.1},{d:.1}]}}",
                .{ s.bounds[0], s.bounds[1], s.bounds[2], s.bounds[3] },
            );
            surf_written += 1;
        }
        try writer.writeAll("],\"nodes\":[");
        var node_written: u32 = 0;
        var i: u32 = 0;
        while (i < layout.MAX_NODES) : (i += 1) {
            const node = &self.kernel.arena.nodes[i];
            if (!node.alive or node.id == COMPOSITOR_ROOT_NODE_ID) continue;
            if (node_written > 0) try writer.writeByte(',');
            const r = node.presentedRect();
            const surf_id = self.findSurfaceForNode(node.id);
            try writer.print(
                "{{\"id\":{d},\"surface\":{d},\"role\":\"{s}\",\"label\":",
                .{ node.id, surf_id, node.style.role.name() },
            );
            try writeJsonEscaped(writer, node.labelSlice());
            try writer.print(
                ",\"focusable\":{},\"checked\":{},\"toggled\":{},\"focused\":{},\"rect\":[{d:.1},{d:.1},{d:.1},{d:.1}]}}",
                .{
                    node.style.focusable,
                    node.style.checked,
                    node.style.role == .button and node.style.toggled,
                    self.focused_node == node.id,
                    r[0],
                    r[1],
                    r[2],
                    r[3],
                },
            );
            node_written += 1;
        }
        try writer.writeAll("]}");
    }

    /// Writes a self-contained, zero-JS semantic HTML5 document projected directly from the
    /// live Etch surface/node tree (for build-time or edge WASI SSR + SEO without headless browsers).
    /// Embeds JSON-LD state metadata and semantic ARIA roles matching `stateHash64()`.
    pub fn writeSemanticHtml(self: *const EtchCompositor, writer: anytype, doc_title: []const u8) !void {
        return self.writeSemanticHtmlWithOptions(writer, .{
            .title = doc_title,
            .include_base_css = false,
        });
    }

    pub fn writeSemanticHtmlWithOptions(self: *const EtchCompositor, writer: anytype, meta: dom_patch.SsrPageMeta) !void {
        const hash = self.stateHash64();
        try writer.writeAll("<!DOCTYPE html><html lang=\"");
        try writeHtmlEscaped(writer, meta.lang);
        try writer.writeAll("\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><meta name=\"generator\" content=\"burin-etch-ssr\"><title>");
        try writeHtmlEscaped(writer, meta.title);
        try writer.writeAll("</title>");
        if (meta.description.len > 0) {
            try writer.writeAll("<meta name=\"description\" content=\"");
            try writeHtmlEscaped(writer, meta.description);
            try writer.writeAll("\"><meta property=\"og:description\" content=\"");
            try writeHtmlEscaped(writer, meta.description);
            try writer.writeAll("\">");
        }
        if (meta.canonical_url.len > 0 and dom_patch.isSafeMetaUrl(meta.canonical_url)) {
            try writer.writeAll("<link rel=\"canonical\" href=\"");
            try writeHtmlEscaped(writer, meta.canonical_url);
            try writer.writeAll("\"><meta property=\"og:url\" content=\"");
            try writeHtmlEscaped(writer, meta.canonical_url);
            try writer.writeAll("\">");
        }
        if (meta.og_image.len > 0 and dom_patch.isSafeMetaUrl(meta.og_image)) {
            try writer.writeAll("<meta property=\"og:image\" content=\"");
            try writeHtmlEscaped(writer, meta.og_image);
            try writer.writeAll("\">");
        }
        try writer.writeAll("<meta property=\"og:title\" content=\"");
        try writeHtmlEscaped(writer, meta.title);
        try writer.writeAll("\"><script type=\"application/ld+json\">{\"@context\":\"https://schema.org\",\"@type\":\"WebApplication\",\"name\":");
        try writeJsonScriptSafe(writer, meta.title);
        if (meta.description.len > 0) {
            try writer.writeAll(",\"description\":");
            try writeJsonScriptSafe(writer, meta.description);
        }
        try writer.print(
            ",\"softwareVersion\":\"{d}\",\"identifier\":\"{x:0>16}\"}}</script>",
            .{ protocol.WIRE_VERSION, hash },
        );
        if (meta.include_base_css) {
            const vars = if (meta.dark_mode)
                ":root{--burin-bg:#111317;--burin-surface:#1a1e25;--burin-elevated:#232934;--burin-border:#313949;--burin-text:#f3f5f8;--burin-muted:#94a0b4;--burin-accent:#4f8cff}"
            else
                ":root{--burin-bg:#f5f7fa;--burin-surface:#ffffff;--burin-elevated:#edf1f7;--burin-border:#d3dce8;--burin-text:#141923;--burin-muted:#5a667a;--burin-accent:#2563eb}";
            try writer.writeAll("<style>");
            try writer.writeAll(vars);
            try writer.writeAll("body{margin:0;background:var(--burin-bg);color:var(--burin-text);font-family:system-ui,-apple-system,sans-serif}main{padding:16px;display:flex;flex-direction:column;gap:12px}section{background:var(--burin-surface);border:1px solid var(--burin-border);border-radius:10px;padding:12px}button{background:var(--burin-elevated);color:var(--burin-text);border:1px solid var(--burin-border);border-radius:6px;padding:6px 12px;cursor:pointer}canvas[data-burin-island-id]{display:block;border-radius:8px}</style>");
        }
        try writer.print(
            "</head><body><main data-etch-state-hash=\"{x:0>16}\" data-etch-frame=\"{d}\" data-etch-route=\"",
            .{ hash, self.kernel.frame_index },
        );
        try writeHtmlEscaped(writer, self.route.pathSlice());
        try writer.print(
            "\" data-focused-surface=\"{d}\" data-focused-node=\"{d}\">",
            .{ self.focused_surface, self.focused_node },
        );

        for (&self.surfaces) |*s| {
            if (!s.alive) continue;
            try writer.print(
                "<section data-surface-id=\"{d}\" data-z=\"{d}\" aria-label=\"",
                .{ s.surface_id, s.z_layer },
            );
            try writeHtmlEscaped(writer, s.titleSlice());
            try writer.writeAll("\">");

            // Iterative depth-first traversal from s.root_node_id (zero recursion)
            // so SSR DOM nesting matches BurinDomHost's parent-child tree.
            if (self.kernel.arena.findIndexById(s.root_node_id)) |root_idx| {
                const Frame = struct { idx: u32, closing: bool };
                var stack: [layout.MAX_NODES * 2]Frame = undefined;
                var sp: usize = 0;
                stack[sp] = .{ .idx = root_idx, .closing = false };
                sp += 1;

                var guard: u32 = 0;
                while (sp > 0 and guard < layout.MAX_NODES * 2) : (guard += 1) {
                    sp -= 1;
                    const frame = stack[sp];
                    const node = &self.kernel.arena.nodes[frame.idx];
                    if (!node.alive or node.id == COMPOSITOR_ROOT_NODE_ID) continue;

                    const tag = switch (node.style.role) {
                        .button, .switch_ctrl, .tab => "button",
                        .text => "p",
                        .badge => "span",
                        .panel, .container, .tablist => "div",
                        .heading => "h2",
                        .nav => "nav",
                        .link => "a",
                        .input => "input",
                        .canvas_island => "canvas",
                    };

                    if (frame.closing) {
                        try writer.print("</{s}>", .{tag});
                        continue;
                    }

                    const r = node.presentedRect();
                    switch (node.style.role) {
                        .input => {
                            try writer.print(
                                "<input type=\"text\" data-node-id=\"{d}\" data-role=\"input\" data-rect=\"{d:.1},{d:.1},{d:.1},{d:.1}\" value=\"",
                                .{ node.id, r[0], r[1], r[2], r[3] },
                            );
                            try writeHtmlEscaped(writer, node.labelSlice());
                            try writer.writeAll("\">");
                        },
                        .canvas_island => {
                            try writer.print(
                                "<canvas data-node-id=\"{d}\" data-burin-island-id=\"{d}\" data-role=\"canvas_island\" data-rect=\"{d:.1},{d:.1},{d:.1},{d:.1}\" width=\"{d:.0}\" height=\"{d:.0}\"></canvas>",
                                .{ node.id, node.id, r[0], r[1], r[2], r[3], @max(1.0, r[2]), @max(1.0, r[3]) },
                            );
                        },
                        else => {
                            try writer.print(
                                "<{s} data-node-id=\"{d}\" data-role=\"{s}\" data-rect=\"{d:.1},{d:.1},{d:.1},{d:.1}\"",
                                .{ tag, node.id, node.style.role.name(), r[0], r[1], r[2], r[3] },
                            );
                            if (node.style.role == .button) {
                                if (node.style.checked) {
                                    try writer.writeAll(" aria-pressed=\"true\"");
                                } else if (node.style.toggled) {
                                    try writer.writeAll(" aria-pressed=\"false\"");
                                }
                            } else if (node.style.role == .switch_ctrl) {
                                try writer.print(" role=\"switch\" aria-checked=\"{s}\"", .{if (node.style.checked) "true" else "false"});
                            } else if (node.style.role == .tablist) {
                                try writer.writeAll(" role=\"tablist\"");
                                const lbl = node.labelSlice();
                                if (lbl.len > 0) {
                                    try writer.writeAll(" aria-label=\"");
                                    try writeHtmlEscaped(writer, lbl);
                                    try writer.writeByte('"');
                                }
                            } else if (node.style.role == .tab) {
                                try writer.print(" role=\"tab\" aria-selected=\"{s}\"", .{if (node.style.checked) "true" else "false"});
                                if (!node.style.focusable) try writer.writeAll(" tabindex=\"-1\"");
                            } else if (node.style.role == .link) {
                                const href = self.hrefs.get(node.id) orelse "#";
                                try writer.writeAll(" href=\"");
                                try writeHtmlEscaped(writer, href);
                                try writer.writeByte('"');
                            }
                            try writer.writeByte('>');
                            if (node.style.role != .tablist) {
                                try writeHtmlEscaped(writer, node.labelSlice());
                            }

                            if (sp < stack.len) {
                                stack[sp] = .{ .idx = frame.idx, .closing = true };
                                sp += 1;
                            }

                            // Collect children in forward order, then push in reverse so first_child emits first.
                            var children: [layout.MAX_NODES]u32 = undefined;
                            var child_count: usize = 0;
                            var c = node.first_child;
                            var c_guard: u32 = 0;
                            while (c != layout.INVALID_INDEX and c_guard < layout.MAX_NODES) : (c_guard += 1) {
                                if (child_count < children.len) {
                                    children[child_count] = c;
                                    child_count += 1;
                                }
                                c = self.kernel.arena.nodes[c].next_sibling;
                            }
                            var ci = child_count;
                            while (ci > 0) {
                                ci -= 1;
                                if (sp < stack.len) {
                                    stack[sp] = .{ .idx = children[ci], .closing = false };
                                    sp += 1;
                                }
                            }
                        },
                    }
                }
            }
            try writer.writeAll("</section>");
        }
        try writer.print(
            "</main><script type=\"application/x-etch-meta\" data-history-len=\"{d}\" data-state-hash=\"{x:0>16}\"></script>",
            .{ self.history_len, hash },
        );
        if (meta.hydration_script_src.len > 0 and dom_patch.isSafeScriptUrl(meta.hydration_script_src)) {
            try writer.writeAll("<script type=\"module\" src=\"");
            try writeHtmlEscaped(writer, meta.hydration_script_src);
            try writer.writeAll("\"></script>");
        }
        try writer.writeAll("</body></html>");
    }

    /// Verifies structural compositor invariants: surface_count parity, finite positive bounds,
    /// single compositor-owned SURFACE_FLAG_FOCUSED bit, and focused_node belonging to focused_surface.
    pub fn assertInvariants(self: *const EtchCompositor) void {
        var alive_count: u32 = 0;
        var focused_flag_count: u32 = 0;
        var focused_found = false;
        for (&self.surfaces) |*s| {
            if (!s.alive) continue;
            alive_count += 1;
            assert(s.surface_id != 0);
            assert(boundsAreValid(s.bounds));
            if ((s.flags & SURFACE_FLAG_FOCUSED) != 0) {
                focused_flag_count += 1;
                assert(s.surface_id == self.focused_surface);
            }
            if (s.surface_id == self.focused_surface) {
                focused_found = true;
                assert((s.flags & SURFACE_FLAG_FOCUSED) != 0);
            }
        }
        assert(alive_count == self.surface_count);
        assert(focused_flag_count <= 1);
        if (self.focused_surface != 0) {
            assert(focused_found);
            if (self.focused_node != 0) {
                const owner = self.findSurfaceForNode(self.focused_node);
                assert(owner == 0 or owner == self.focused_surface);
            }
        }
    }
};

fn writeJsonScriptSafe(writer: anytype, s: []const u8) !void {
    try writer.writeByte('"');
    for (s) |ch| {
        switch (ch) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            '<' => try writer.writeAll("\\u003c"),
            '>' => try writer.writeAll("\\u003e"),
            '&' => try writer.writeAll("\\u0026"),
            else => {
                if (ch < 0x20) {
                    try writer.print("\\u{x:0>4}", .{ch});
                } else {
                    try writer.writeByte(ch);
                }
            },
        }
    }
    try writer.writeByte('"');
}

fn writeHtmlEscaped(writer: anytype, text: []const u8) !void {
    for (text) |ch| {
        switch (ch) {
            '&' => try writer.writeAll("&amp;"),
            '<' => try writer.writeAll("&lt;"),
            '>' => try writer.writeAll("&gt;"),
            '"' => try writer.writeAll("&quot;"),
            '\'' => try writer.writeAll("&#39;"),
            else => try writer.writeByte(ch),
        }
    }
}

fn writeJsonEscaped(writer: anytype, text: []const u8) !void {
    try writer.writeByte('"');
    var i: usize = 0;
    while (i < text.len) {
        const ch = text[i];
        switch (ch) {
            '"' => {
                try writer.writeAll("\\\"");
                i += 1;
            },
            '\\' => {
                try writer.writeAll("\\\\");
                i += 1;
            },
            '\n' => {
                try writer.writeAll("\\n");
                i += 1;
            },
            '\r' => {
                try writer.writeAll("\\r");
                i += 1;
            },
            '\t' => {
                try writer.writeAll("\\t");
                i += 1;
            },
            else => {
                if (ch < 0x20) {
                    try writer.print("\\u{x:0>4}", .{ch});
                    i += 1;
                } else if (ch < 0x80) {
                    try writer.writeByte(ch);
                    i += 1;
                } else {
                    const seq_len = std.unicode.utf8ByteSequenceLength(ch) catch 0;
                    if (seq_len >= 2 and i + seq_len <= text.len and (std.unicode.utf8Decode(text[i .. i + seq_len]) catch null) != null) {
                        try writer.writeAll(text[i .. i + seq_len]);
                        i += seq_len;
                    } else {
                        try writer.writeAll("\\ufffd");
                        i += 1;
                    }
                }
            },
        }
    }
    try writer.writeByte('"');
}

fn hashBytes(h: *u64, bytes: []const u8) void {
    for (bytes) |b| {
        h.* ^= b;
        h.* *%= 1099511628211;
    }
}

fn hashU32(h: *u64, v: u32) void {
    hashBytes(h, std.mem.asBytes(&v));
}

fn hashU64(h: *u64, v: u64) void {
    hashBytes(h, std.mem.asBytes(&v));
}

test {
    _ = @import("etch_tests.zig");
}
