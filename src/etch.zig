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
        assert(width > 0 and height > 0);
        self.init_w = width;
        self.init_h = height;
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
                        if (self.kernel.arena.nodes[eidx].first_child != layout.INVALID_INDEX) {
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
                        try self.pushError(cmd.header.seq, .kernel_error, 0);
                        return 1;
                    }
                    return err;
                };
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
                        .width = @floatFromInt(self.kernel.viewport_w),
                        .height = @floatFromInt(self.kernel.viewport_h),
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
                                if (rnd.style.focusable) pflags |= dom_patch.DomPatch.FLAG_FOCUSABLE;
                                if (self.focused_node == rnd.id) pflags |= dom_patch.DomPatch.FLAG_FOCUSED;
                                _ = self.dom_patches.push(dom_patch.DomPatch.initText(
                                    .insert_node,
                                    rnd.id,
                                    COMPOSITOR_ROOT_NODE_ID,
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
            b[2] > 0.0 and b[3] > 0.0;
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

    fn compactZLayers(self: *EtchCompositor) void {
        var slots: [MAX_SURFACES]u32 = undefined;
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
        var k: u32 = 0;
        while (k < n) : (k += 1) {
            self.surfaces[slots[k]].z_layer = @intCast(k + 1);
        }
        self.next_z_layer = @intCast(n + 1);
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

    fn findSurfaceIndex(self: *const EtchCompositor, surface_id: u32) ?u32 {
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

    fn pushAck(self: *EtchCompositor, seq: u32) !void {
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
                (@as(u32, if (node.style.checked) 2 else 0)));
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
                ",\"focusable\":{},\"checked\":{},\"focused\":{},\"rect\":[{d:.1},{d:.1},{d:.1},{d:.1}]}}",
                .{
                    node.style.focusable,
                    node.style.checked,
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
                            } else if (node.style.role == .tab) {
                                try writer.print(" role=\"tab\" aria-selected=\"{s}\"", .{if (node.style.checked) "true" else "false"});
                            } else if (node.style.role == .link) {
                                const href = self.hrefs.get(node.id) orelse "#";
                                try writer.writeAll(" href=\"");
                                try writeHtmlEscaped(writer, href);
                                try writer.writeByte('"');
                            }
                            try writer.writeByte('>');
                            try writeHtmlEscaped(writer, node.labelSlice());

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

fn makeCreateSurface(seq: u32, surface_id: u32, root_node_id: u32, title: []const u8) protocol.Command {
    var title_buf: [31]u8 = @splat(0);
    const tlen: u8 = @intCast(@min(title.len, title_buf.len));
    if (tlen > 0) @memcpy(title_buf[0..tlen], title[0..tlen]);
    var cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = seq },
        .payload = .{ .create_surface = .{
            .surface_id = surface_id,
            .root_node_id = root_node_id,
            .bounds = .{ 20, 20, 400, 300 },
            .title_len = tlen,
            .title = title_buf,
        } },
    };
    cmd.finalize();
    return cmd;
}

fn makeUpsertSwitch(seq: u32, node_id: u32, parent_id: u32, label: []const u8) protocol.Command {
    var lbl: [7]u8 = @splat(0);
    const llen: u8 = @intCast(@min(label.len, lbl.len));
    if (llen > 0) @memcpy(lbl[0..llen], label[0..llen]);
    var cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.upsert_node), .seq = seq },
        .payload = .{ .upsert_node = .{
            .node_id = node_id,
            .parent_id = parent_id,
            .width = 64,
            .height = 32,
            .pos_x = 12,
            .pos_y = 12,
            .padding = 0,
            .gap = 0,
            .radius = 8,
            .border_width = 1,
            .shadow_blur = 0,
            .shadow_offset_y = 0,
            .fill_rgba = .{ 0.2, 0.2, 0.25, 1.0 },
            .border_rgba = .{ 0.4, 0.4, 0.5, 1.0 },
            .shadow_rgba = .{ 0, 0, 0, 0 },
            .dir = @backingInt(layout.LayoutDir.stack),
            .align_items = @backingInt(layout.Align.start),
            .position_mode = @backingInt(layout.PositionMode.relative),
            .role = @backingInt(layout.Role.switch_ctrl),
            .flags = protocol.Command.FLAG_FOCUSABLE,
            .label_len = llen,
            .label = lbl,
        } },
    };
    cmd.finalize();
    return cmd;
}

test "etch compositor multi-surface lifecycle, semantic query_tree, and invoke_node" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(1280, 720);

    // 1. Create two surfaces.
    const s1 = makeCreateSurface(1, 10, 100, "inspector");
    try std.testing.expectEqual(@as(u32, 2), try comp.dispatch(&s1));
    _ = comp.popResponse(); // surface_info
    const ack1 = comp.popResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 1), ack1.payload.ack.surface_count);
    try std.testing.expectEqual(@as(u32, 10), ack1.payload.ack.focused_surface);

    const s2 = makeCreateSurface(2, 20, 200, "console");
    try std.testing.expectEqual(@as(u32, 2), try comp.dispatch(&s2));
    _ = comp.popResponse();
    _ = comp.popResponse();

    // 2. Add a switch node under surface 10.
    const sw = makeUpsertSwitch(3, 101, 100, "dark");
    _ = try comp.dispatch(&sw);
    _ = comp.popResponse();

    // 3. Focus surface 20 and verify z-layer promotion.
    var focus_cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.focus_surface), .seq = 4 },
        .payload = .{ .focus_surface = .{ .surface_id = 20 } },
    };
    focus_cmd.finalize();
    try std.testing.expectEqual(@as(u32, 2), try comp.dispatch(&focus_cmd));
    const sinfo = comp.popResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.surface_info), sinfo.header.kind);
    try std.testing.expectEqual(@as(u32, 20), sinfo.payload.surface_info.surface_id);
    const ack_focus = comp.popResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 20), ack_focus.payload.ack.focused_surface);

    // 4. Agent queries semantic tree filtered to surface 10 and role switch_ctrl.
    var q_cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.query_tree), .seq = 5 },
        .payload = .{ .query_tree = .{
            .surface_id = 10,
            .role_filter = @backingInt(layout.Role.switch_ctrl),
        } },
    };
    q_cmd.finalize();
    const q_emitted = try comp.dispatch(&q_cmd);
    try std.testing.expectEqual(@as(u32, 2), q_emitted); // 1 node_info + 1 ack
    const ninfo = comp.popResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.node_info), ninfo.header.kind);
    try std.testing.expectEqual(@as(u32, 101), ninfo.payload.node_info.node_id);
    try std.testing.expectEqual(@as(u32, 10), ninfo.payload.node_info.surface_id);
    try std.testing.expectEqual(@as(u8, 0), ninfo.payload.node_info.flags & NODE_INFO_FLAG_CHECKED);
    _ = comp.popResponse(); // ack

    // 5. Agent invokes semantic toggle on node 101 without pixel hit-testing.
    var inv_cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = 6 },
        .payload = .{ .invoke_node = .{
            .node_id = 101,
            .action = @backingInt(protocol.ActionKind.toggle),
        } },
    };
    inv_cmd.finalize();
    try std.testing.expectEqual(@as(u32, 2), try comp.dispatch(&inv_cmd));
    const aev = comp.popResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.action_event), aev.header.kind);
    try std.testing.expectEqual(@as(u8, 1), aev.payload.action_event.checked);
    _ = comp.popResponse(); // ack

    // 6. Destroy surface 20 and verify focus falls back to surface 10.
    var destroy_cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.destroy_surface), .seq = 7 },
        .payload = .{ .destroy_surface = .{ .surface_id = 20 } },
    };
    destroy_cmd.finalize();
    _ = try comp.dispatch(&destroy_cmd);
    const ack_destroy = comp.popResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 1), ack_destroy.payload.ack.surface_count);
    try std.testing.expectEqual(@as(u32, 10), ack_destroy.payload.ack.focused_surface);
}

test "etch external surface attachment and surface-local input forwarding" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(1440, 900);

    // Create a surface positioned at (100, 50) for an embedded foreign app (e.g. webview/electron).
    var title: [31]u8 = @splat(0);
    @memcpy(title[0..7], "webview");
    var s_cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = 1 },
        .payload = .{ .create_surface = .{
            .surface_id = 30,
            .root_node_id = 300,
            .bounds = .{ 100, 50, 800, 600 },
            .title_len = 7,
            .title = title,
        } },
    };
    s_cmd.finalize();
    _ = try comp.dispatch(&s_cmd);
    comp.outbox.clear();

    // Attach external GPU texture handle + owning PID.
    var attach: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.attach_external_surface), .seq = 2 },
        .payload = .{ .attach_external_surface = .{
            .surface_id = 30,
            .kind = @backingInt(protocol.SurfaceKind.external_texture),
            .external_handle = 0x1050_FACE_CAFE,
            .external_pid = 4242,
            .tex_width = 1600,
            .tex_height = 1200,
        } },
    };
    attach.finalize();
    try std.testing.expectEqual(@as(u32, 2), try comp.dispatch(&attach));
    const sinfo = comp.popResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.surface_info), sinfo.header.kind);
    try std.testing.expectEqual(@as(u64, 0x1050_FACE_CAFE), sinfo.payload.surface_info.external_handle);
    try std.testing.expectEqual(@as(u32, 4242), sinfo.payload.surface_info.external_pid);
    try std.testing.expectEqual(@backingInt(protocol.SurfaceKind.external_texture), sinfo.payload.surface_info.kind);
    _ = comp.popResponse(); // ack

    // Forward global pointer click at (145, 90) -> must translate to surface-local (45, 40).
    var fwd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.forward_input), .seq = 3 },
        .payload = .{ .forward_input = .{
            .surface_id = 30,
            .input_kind = @backingInt(protocol.InputKind.pointer_down),
            .button_or_mods = 1,
            .x = 145.0,
            .y = 90.0,
        } },
    };
    fwd.finalize();
    try std.testing.expectEqual(@as(u32, 2), try comp.dispatch(&fwd));
    const ev = comp.popResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.input_forwarded), ev.header.kind);
    try std.testing.expectEqual(@as(u64, 0x1050_FACE_CAFE), ev.payload.input_forwarded.external_handle);
    try std.testing.expectEqual(@as(f32, 45.0), ev.payload.input_forwarded.local_x);
    try std.testing.expectEqual(@as(f32, 40.0), ev.payload.input_forwarded.local_y);
    _ = comp.popResponse(); // ack
}

test "etch DST: replay_seek produces bit-exact zero-diff stateHash64 across rewind and forward seek" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(800, 600);

    var prng = std.Random.DefaultPrng.init(0xE7C4_0001);
    const rng = prng.random();

    // Create base surface + 4 toggleable switches.
    const s1 = makeCreateSurface(1, 1, 10, "workspace");
    _ = try comp.dispatch(&s1);
    comp.outbox.clear();

    var id: u32 = 11;
    while (id <= 14) : (id += 1) {
        const sw = makeUpsertSwitch(id, id, 10, "ctrl");
        _ = try comp.dispatch(&sw);
        comp.outbox.clear();
    }

    // Run 40 deterministic random semantic operations and snapshot stateHash64 after every step.
    var hashes: [64]u64 = @splat(0);
    var step_idx: u32 = 0;
    while (step_idx < 40) : (step_idx += 1) {
        const op_pick = rng.uintLessThan(u8, 3);
        if (op_pick == 0) {
            var inv: protocol.Command = .{
                .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = 100 + step_idx },
                .payload = .{ .invoke_node = .{
                    .node_id = 11 + rng.uintLessThan(u32, 4),
                    .action = @backingInt(protocol.ActionKind.toggle),
                } },
            };
            inv.finalize();
            _ = try comp.dispatch(&inv);
        } else if (op_pick == 1) {
            var inv: protocol.Command = .{
                .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = 100 + step_idx },
                .payload = .{ .invoke_node = .{
                    .node_id = 11 + rng.uintLessThan(u32, 4),
                    .action = @backingInt(protocol.ActionKind.focus),
                } },
            };
            inv.finalize();
            _ = try comp.dispatch(&inv);
        } else {
            var commit: protocol.Command = .{
                .header = .{ .opcode = @backingInt(protocol.Opcode.commit_frame), .seq = 100 + step_idx },
                .payload = .{ .commit = .{ .dt_ns = 16_666_667 } },
            };
            commit.finalize();
            _ = try comp.dispatch(&commit);
        }
        comp.outbox.clear();
        hashes[step_idx] = comp.stateHash64();
    }

    const total_history = comp.history_len;
    try std.testing.expectEqual(@as(u32, 45), total_history);

    // Seek backward and forward via replay_seek wire commands and assert bit-exact stateHash64.
    const checkpoints = [_]u32{ 5, 17, 32, 45, 10, 45 };
    for (checkpoints, 0..) |target, ci| {
        var seek_cmd: protocol.Command = .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.replay_seek), .seq = 500 + @as(u32, @intCast(ci)) },
            .payload = .{ .replay_seek = .{ .target_len = target } },
        };
        seek_cmd.finalize();
        try std.testing.expectEqual(@as(u32, 1), try comp.dispatch(&seek_cmd));
        const ack = comp.popResponse() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@backingInt(protocol.ResponseKind.ack), ack.header.kind);
        if (target > 5) {
            try std.testing.expectEqual(hashes[target - 6], ack.payload.ack.state_hash);
        }
    }
}

test "etch set_surface_bounds and tile_surfaces arrange native and external surfaces deterministically" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(1200, 800);

    const s1 = makeCreateSurface(1, 1, 10, "editor");
    const s2 = makeCreateSurface(2, 2, 20, "terminal");
    const s3 = makeCreateSurface(3, 3, 30, "browser");
    _ = try comp.dispatch(&s1);
    _ = try comp.dispatch(&s2);
    _ = try comp.dispatch(&s3);
    comp.outbox.clear();

    // Explicit move/resize on surface 2.
    var mv: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.set_surface_bounds), .seq = 4 },
        .payload = .{ .set_surface_bounds = .{
            .surface_id = 2,
            .bounds = .{ 100, 80, 500, 400 },
        } },
    };
    mv.finalize();
    try std.testing.expectEqual(@as(u32, 2), try comp.dispatch(&mv));
    const mv_info = comp.popResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(f32, 100.0), mv_info.payload.surface_info.bounds[0]);
    try std.testing.expectEqual(@as(f32, 500.0), mv_info.payload.surface_info.bounds[2]);
    _ = comp.popResponse(); // ack

    // Tile in master_stack mode (focused surface 1 gets 60% left, 2 & 3 stack on right).
    var tile_ms: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.tile_surfaces), .seq = 5 },
        .payload = .{ .tile_surfaces = .{
            .mode = @backingInt(protocol.TileMode.master_stack),
            .padding = 20.0,
            .gap = 20.0,
            .master_ratio = 0.6,
        } },
    };
    tile_ms.finalize();
    try std.testing.expectEqual(@as(u32, 4), try comp.dispatch(&tile_ms)); // 3 surface_info + 1 ack
    comp.outbox.clear();

    const idx1 = comp.findSurfaceIndex(1).?;
    const idx2 = comp.findSurfaceIndex(2).?;
    const idx3 = comp.findSurfaceIndex(3).?;
    try std.testing.expectEqual(@as(f32, 20.0), comp.surfaces[idx1].bounds[0]);
    try std.testing.expectEqual(@as(f32, 760.0), comp.surfaces[idx1].bounds[3]);
    try std.testing.expect(comp.surfaces[idx2].bounds[0] > comp.surfaces[idx1].bounds[0] + comp.surfaces[idx1].bounds[2]);
    try std.testing.expect(comp.surfaces[idx3].bounds[1] > comp.surfaces[idx2].bounds[1] + comp.surfaces[idx2].bounds[3]);
    const hash_ms = comp.stateHash64();

    // Tile in grid mode and verify replay_seek back to master_stack matches bit-for-bit.
    var tile_grid: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.tile_surfaces), .seq = 6 },
        .payload = .{ .tile_surfaces = .{
            .mode = @backingInt(protocol.TileMode.grid),
            .padding = 16.0,
            .gap = 16.0,
        } },
    };
    tile_grid.finalize();
    _ = try comp.dispatch(&tile_grid);
    comp.outbox.clear();
    try std.testing.expect(comp.stateHash64() != hash_ms);

    const rewound = try comp.seekToCommand(5);
    try std.testing.expectEqual(hash_ms, rewound);
}

test "etch hardening: outbox pre-check, root ownership, focus sync, query_tree hash purity, history branch, and JSON escaping" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(800, 600);

    // 1. Create surface 10 with title containing quotes and backslash.
    const s1 = makeCreateSurface(1, 10, 100, "a\"b\\c");
    _ = try comp.dispatch(&s1);
    comp.outbox.clear();

    // 2. Reject surface 20 reusing root 100.
    const bad_s2 = makeCreateSurface(2, 20, 100, "dup");
    try std.testing.expectEqual(@as(u32, 1), try comp.dispatch(&bad_s2));
    const err_resp = comp.popResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.err), err_resp.header.kind);

    // 3. Create valid surface 20 with root 200 and verify focus_surface updates focused_node to 200.
    const s2 = makeCreateSurface(3, 20, 200, "two");
    _ = try comp.dispatch(&s2);
    comp.outbox.clear();

    var focus20: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.focus_surface), .seq = 4 },
        .payload = .{ .focus_surface = .{ .surface_id = 20 } },
    };
    focus20.finalize();
    _ = try comp.dispatch(&focus20);
    comp.outbox.clear();
    try std.testing.expectEqual(@as(u32, 20), comp.focused_surface);
    try std.testing.expectEqual(@as(u32, 200), comp.focused_node);

    // 4. Read-only query_tree must not change stateHash64.
    const h_before_q = comp.stateHash64();
    var q: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.query_tree), .seq = 5 },
        .payload = .{ .query_tree = .{} },
    };
    q.finalize();
    _ = try comp.dispatch(&q);
    comp.outbox.clear();
    try std.testing.expectEqual(h_before_q, comp.stateHash64());

    // 5. Rewind-then-mutate truncates old history tail cleanly.
    const sw = makeUpsertSwitch(6, 101, 100, "sw");
    _ = try comp.dispatch(&sw);
    comp.outbox.clear();
    const h_base_len = comp.history_len;

    var tog: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = 7 },
        .payload = .{ .invoke_node = .{ .node_id = 101, .action = @backingInt(protocol.ActionKind.toggle) } },
    };
    tog.finalize();
    _ = try comp.dispatch(&tog);
    comp.outbox.clear();
    _ = try comp.seekToCommand(h_base_len);
    _ = try comp.dispatch(&tog);
    comp.outbox.clear();
    const live_hash = comp.stateHash64();
    try std.testing.expectEqual(h_base_len + 1, comp.history_len);
    try std.testing.expectEqual(live_hash, try comp.seekToCommand(comp.history_len));

    // 6. Outbox pre-check rejects invoke_node without mutating when only 1 slot is free.
    while (comp.outbox.available() > 1) {
        try comp.pushAck(999);
    }
    const before_full_hash = comp.stateHash64();
    try std.testing.expectError(error.RingFull, comp.dispatch(&tog));
    try std.testing.expectEqual(before_full_hash, comp.stateHash64());
    comp.outbox.clear();

    // 7. JSON snapshot escapes quotes and backslashes cleanly.
    const TestWriter = struct {
        buf: []u8,
        pos: usize = 0,
        pub fn writeAll(self: *@This(), bytes: []const u8) !void {
            @memcpy(self.buf[self.pos .. self.pos + bytes.len], bytes);
            self.pos += bytes.len;
        }
        pub fn writeByte(self: *@This(), b: u8) !void {
            self.buf[self.pos] = b;
            self.pos += 1;
        }
        pub fn print(self: *@This(), comptime fmt: []const u8, args: anytype) !void {
            const w = try std.fmt.bufPrint(self.buf[self.pos..], fmt, args);
            self.pos += w.len;
        }
    };
    var jbuf: [2048]u8 = undefined;
    var tw: TestWriter = .{ .buf = &jbuf };
    try comp.writeSemanticJson(&tw);
    try std.testing.expect(std.mem.indexOf(u8, jbuf[0..tw.pos], "\"a\\\"b\\\\c\"") != null);
}

test "etch adversarial chaos oracle: hostile inputs, fault injection, invariants, JSON validity, and replay parity" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(1280, 720);

    const JsonBufWriter = struct {
        buf: []u8,
        pos: usize = 0,
        pub fn writeAll(self: *@This(), bytes: []const u8) !void {
            if (self.pos + bytes.len > self.buf.len) return error.NoSpaceLeft;
            @memcpy(self.buf[self.pos .. self.pos + bytes.len], bytes);
            self.pos += bytes.len;
        }
        pub fn writeByte(self: *@This(), b: u8) !void {
            if (self.pos >= self.buf.len) return error.NoSpaceLeft;
            self.buf[self.pos] = b;
            self.pos += 1;
        }
        pub fn print(self: *@This(), comptime fmt: []const u8, args: anytype) !void {
            const w = std.fmt.bufPrint(self.buf[self.pos..], fmt, args) catch return error.NoSpaceLeft;
            self.pos += w.len;
        }
    };

    var json_buf: [65536]u8 = undefined;
    const validateJson = struct {
        fn check(c: *const EtchCompositor, buf: []u8) !void {
            var w: JsonBufWriter = .{ .buf = buf };
            try c.writeSemanticJson(&w);
            var scanner = std.json.Scanner.initCompleteInput(std.testing.allocator, buf[0..w.pos]);
            defer scanner.deinit();
            while (true) {
                const tok = try scanner.next();
                if (tok == .end_of_document) break;
            }
        }
    }.check;

    // Explicit fault-injection 1: RootAlreadyExists leaves surface table & stateHash64 unchanged.
    {
        const root_conflict = makeUpsertSwitch(1, 55, layout.ROOT_PARENT_ID, "orphan");
        _ = try comp.dispatch(&root_conflict);
        comp.outbox.clear();
        const before_hash = comp.stateHash64();
        const s_fail = makeCreateSurface(2, 10, 100, "blocked");
        _ = try comp.dispatch(&s_fail);
        const resp = comp.popResponse() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@backingInt(protocol.ResponseKind.err), resp.header.kind);
        try std.testing.expectEqual(@as(u32, 0), comp.surface_count);
        try std.testing.expectEqual(before_hash, comp.stateHash64());
        comp.assertInvariants();
        try validateJson(comp, &json_buf);
    }

    // Reset and run 400 seeded hostile/mixed commands across all Etch opcodes.
    comp.initInPlace(1280, 720);
    var prng = std.Random.DefaultPrng.init(0x3737_CAFE_BEEF);
    const rng = prng.random();

    const hostile_floats = [_]f32{
        0.0,
        -10.0,
        120.0,
        640.0,
        2e38,
        -2e38,
        std.math.nan(f32),
        std.math.inf(f32),
        -std.math.inf(f32),
    };

    var step: u32 = 0;
    while (step < 400) : (step += 1) {
        const op_pick = rng.uintLessThan(u8, 10);
        const seq = step + 10;
        const before_hash = comp.stateHash64();
        const before_cursor = comp.history_cursor;
        var cmd: protocol.Command = undefined;

        switch (op_pick) {
            0 => {
                // create_surface (mix of valid, hostile bounds, spoofed FOCUSED flag, extreme z_layer, duplicate roots)
                var title: [31]u8 = @splat(0);
                @memcpy(title[0..5], "s\"\\a\n");
                const sid: u32 = rng.uintLessThan(u32, 6);
                const rid: u32 = if (sid == 0) 0 else 100 + (rng.uintLessThan(u32, 6) * 10);
                const use_hostile = rng.uintLessThan(u8, 4) == 0;
                const bounds: [4]f32 = if (use_hostile) .{
                    hostile_floats[rng.uintLessThan(usize, hostile_floats.len)],
                    hostile_floats[rng.uintLessThan(usize, hostile_floats.len)],
                    hostile_floats[rng.uintLessThan(usize, hostile_floats.len)],
                    hostile_floats[rng.uintLessThan(usize, hostile_floats.len)],
                } else .{ 16, 16, 400, 300 };
                cmd = .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = seq },
                    .payload = .{ .create_surface = .{
                        .surface_id = sid,
                        .root_node_id = rid,
                        .z_layer = if (rng.uintLessThan(u8, 8) == 0) std.math.maxInt(i32) else 0,
                        .flags = if (rng.uintLessThan(u8, 2) == 0) SURFACE_FLAG_FOCUSED else 0,
                        .bounds = bounds,
                        .title_len = 5,
                        .title = title,
                    } },
                };
            },
            1 => {
                // upsert_node (including hostile COMPOSITOR_ROOT_NODE_ID hijack attempts) or remove_node
                const sid = 1 + rng.uintLessThan(u32, 5);
                const root_id = 100 + sid * 10;
                if (rng.uintLessThan(u8, 4) == 0) {
                    const rem_id = switch (rng.uintLessThan(u8, 3)) {
                        0 => COMPOSITOR_ROOT_NODE_ID,
                        1 => root_id,
                        else => root_id + 1 + rng.uintLessThan(u32, 4),
                    };
                    cmd = .{
                        .header = .{ .opcode = @backingInt(protocol.Opcode.remove_node), .seq = seq },
                        .payload = .{ .remove_node = .{ .node_id = rem_id } },
                    };
                } else {
                    const nid = if (rng.uintLessThan(u8, 8) == 0)
                        COMPOSITOR_ROOT_NODE_ID
                    else
                        root_id + 1 + rng.uintLessThan(u32, 4);
                    cmd = makeUpsertSwitch(seq, nid, root_id, "btn");
                }
            },
            2 => {
                // invoke_node (click/toggle/focus across surfaces)
                const sid = 1 + rng.uintLessThan(u32, 5);
                const nid = 100 + sid * 10 + 1 + rng.uintLessThan(u32, 4);
                cmd = .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = seq },
                    .payload = .{ .invoke_node = .{
                        .node_id = nid,
                        .action = rng.uintLessThan(u8, 6),
                    } },
                };
            },
            3 => {
                // tile_surfaces with valid and extreme 2e38 / NaN regions & padding
                const use_hostile = rng.uintLessThan(u8, 3) == 0;
                cmd = .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.tile_surfaces), .seq = seq },
                    .payload = .{ .tile_surfaces = .{
                        .mode = rng.uintLessThan(u8, 5),
                        .padding = if (use_hostile) hostile_floats[rng.uintLessThan(usize, hostile_floats.len)] else 12.0,
                        .gap = if (use_hostile) hostile_floats[rng.uintLessThan(usize, hostile_floats.len)] else 12.0,
                        .master_ratio = if (use_hostile) hostile_floats[rng.uintLessThan(usize, hostile_floats.len)] else 0.6,
                        .region = if (use_hostile) .{
                            hostile_floats[rng.uintLessThan(usize, hostile_floats.len)],
                            hostile_floats[rng.uintLessThan(usize, hostile_floats.len)],
                            hostile_floats[rng.uintLessThan(usize, hostile_floats.len)],
                            hostile_floats[rng.uintLessThan(usize, hostile_floats.len)],
                        } else .{ 0, 0, 0, 0 },
                    } },
                };
            },
            4 => {
                // attach_external_surface attempting to spoof SURFACE_FLAG_FOCUSED
                cmd = .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.attach_external_surface), .seq = seq },
                    .payload = .{ .attach_external_surface = .{
                        .surface_id = 1 + rng.uintLessThan(u32, 5),
                        .kind = rng.uintLessThan(u8, 4),
                        .external_handle = 0xDEAD_0000 + step,
                        .flags = SURFACE_FLAG_FOCUSED,
                    } },
                };
            },
            5 => {
                cmd = .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.focus_surface), .seq = seq },
                    .payload = .{ .focus_surface = .{ .surface_id = 1 + rng.uintLessThan(u32, 5) } },
                };
            },
            6 => {
                cmd = .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.destroy_surface), .seq = seq },
                    .payload = .{ .destroy_surface = .{ .surface_id = 1 + rng.uintLessThan(u32, 5) } },
                };
            },
            7 => {
                // Read-only query_tree must NEVER change stateHash64
                cmd = .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.query_tree), .seq = seq },
                    .payload = .{ .query_tree = .{ .max_results = rng.uintLessThan(u32, 8) } },
                };
            },
            8 => {
                // set_surface_bounds (mix of valid and hostile)
                const use_hostile = rng.uintLessThan(u8, 3) == 0;
                cmd = .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.set_surface_bounds), .seq = seq },
                    .payload = .{ .set_surface_bounds = .{
                        .surface_id = 1 + rng.uintLessThan(u32, 5),
                        .bounds = if (use_hostile) .{
                            hostile_floats[rng.uintLessThan(usize, hostile_floats.len)],
                            10,
                            hostile_floats[rng.uintLessThan(usize, hostile_floats.len)],
                            200,
                        } else .{ 24, 24, 500, 320 },
                    } },
                };
            },
            else => {
                // replay_seek to random in-range or out-of-range point
                const target = if (comp.history_len > 0 and rng.uintLessThan(u8, 3) != 0)
                    rng.uintLessThan(u32, comp.history_len + 1)
                else
                    comp.history_len + 5;
                cmd = .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.replay_seek), .seq = seq },
                    .payload = .{ .replay_seek = .{ .target_len = target } },
                };
            },
        }
        cmd.finalize();

        const res = comp.dispatch(&cmd);
        if (res) |_| {
            var saw_err = false;
            while (comp.popResponse()) |resp| {
                if (resp.header.kind == @backingInt(protocol.ResponseKind.err)) {
                    saw_err = true;
                }
            }
            if (saw_err) {
                // Atomicity invariant: error-response dispatch must leave state and history unchanged.
                try std.testing.expectEqual(before_hash, comp.stateHash64());
                try std.testing.expectEqual(before_cursor, comp.history_cursor);
            } else if (op_pick == 7) {
                try std.testing.expectEqual(before_hash, comp.stateHash64());
            }
        } else |_| {
            // Atomicity invariant: failed dispatch must leave stateHash64 bit-for-bit identical.
            try std.testing.expectEqual(before_hash, comp.stateHash64());
            try std.testing.expectEqual(before_cursor, comp.history_cursor);
        }

        // Universal invariants after EVERY step.
        comp.assertInvariants();
        if (step % 25 == 0) {
            try validateJson(comp, &json_buf);
            if (!comp.history_truncated) {
                const live = comp.stateHash64();
                const replayed = try comp.seekToCommand(comp.history_cursor);
                try std.testing.expectEqual(live, replayed);
            }
        }
    }
    try validateJson(comp, &json_buf);
}

test "etch compositor rejects overlapping subtrees, reconciles focus on root swap, applies adopted bounds, and preserves explicit z_layer order on compaction" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(1280, 720);

    // 1. Overlapping surface subtrees rejected (child of surface 10 cannot be adopted by surface 20).
    const s10 = makeCreateSurface(1, 10, 100, "s10");
    _ = try comp.dispatch(&s10);
    const child101 = makeUpsertSwitch(2, 101, 100, "child");
    _ = try comp.dispatch(&child101);
    comp.outbox.clear();

    const s20_overlap = makeCreateSurface(3, 20, 101, "overlap");
    _ = try comp.dispatch(&s20_overlap);
    const resp_ov = comp.popResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.err), resp_ov.header.kind);
    try std.testing.expectEqual(@as(u32, 1), comp.surface_count);

    // 2. Updating focused surface's root reconciles focused_node even without FOCUSED bit.
    try std.testing.expectEqual(@as(u32, 10), comp.focused_surface);
    const focus_101: protocol.Command = blk: {
        var c: protocol.Command = .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = 4 },
            .payload = .{ .invoke_node = .{ .node_id = 101, .action = @backingInt(protocol.ActionKind.focus) } },
        };
        c.finalize();
        break :blk c;
    };
    _ = try comp.dispatch(&focus_101);
    try std.testing.expectEqual(@as(u32, 101), comp.focused_node);
    comp.outbox.clear();

    const s10_swap = makeCreateSurface(5, 10, 200, "s10-new");
    _ = try comp.dispatch(&s10_swap);
    try std.testing.expectEqual(@as(u32, 10), comp.focused_surface);
    try std.testing.expectEqual(@as(u32, 200), comp.focused_node);
    comp.outbox.clear();

    // 3. Adopting a pre-existing root applies requested surface bounds on first create.
    const pre_node = makeUpsertSwitch(6, 300, COMPOSITOR_ROOT_NODE_ID, "pre");
    _ = try comp.dispatch(&pre_node);
    var s30 = makeCreateSurface(7, 30, 300, "adopted");
    s30.payload.create_surface.bounds = .{ 77, 88, 333, 222 };
    s30.finalize();
    _ = try comp.dispatch(&s30);
    const idx300 = comp.kernel.arena.findIndexById(300) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(f32, 77), comp.kernel.arena.nodes[idx300].style.pos_x);
    try std.testing.expectEqual(@as(f32, 88), comp.kernel.arena.nodes[idx300].style.pos_y);
    try std.testing.expectEqual(@as(f32, 333), comp.kernel.arena.nodes[idx300].style.width);
    try std.testing.expectEqual(@as(f32, 222), comp.kernel.arena.nodes[idx300].style.height);
    try std.testing.expectEqual(layout.PositionMode.absolute, comp.kernel.arena.nodes[idx300].style.position);
    try std.testing.expectEqual(@as(f32, 77), comp.kernel.arena.nodes[idx300].target_rect[0]);
    try std.testing.expectEqual(@as(f32, 88), comp.kernel.arena.nodes[idx300].target_rect[1]);
    comp.outbox.clear();

    // 3b. Cross-surface reparenting of a live surface root via upsert_node is rejected;
    // reparenting focused_node into another surface reconciles focus;
    // removing an ancestor of a live surface root is rejected.
    const child201 = makeUpsertSwitch(8, 201, 200, "c201");
    _ = try comp.dispatch(&child201);
    comp.outbox.clear();

    // Reject reparenting surface 30's root (300) under surface 10's child (201).
    const bad_reparent = makeUpsertSwitch(9, 300, 201, "hijack");
    _ = try comp.dispatch(&bad_reparent);
    const rep_err = comp.popResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.err), rep_err.header.kind);
    comp.outbox.clear();

    // Focus child 201 on surface 10, then reparent 201 under surface 30 (root 300): focused_node must reconcile to 200.
    var foc201: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = 13 },
        .payload = .{ .invoke_node = .{ .node_id = 201, .action = @backingInt(protocol.ActionKind.focus) } },
    };
    foc201.finalize();
    _ = try comp.dispatch(&foc201);
    try std.testing.expectEqual(@as(u32, 10), comp.focused_surface);
    try std.testing.expectEqual(@as(u32, 201), comp.focused_node);
    comp.outbox.clear();

    const move201 = makeUpsertSwitch(14, 201, 300, "moved");
    _ = try comp.dispatch(&move201);
    try std.testing.expectEqual(@as(u32, 10), comp.focused_surface);
    try std.testing.expectEqual(@as(u32, 200), comp.focused_node);
    comp.outbox.clear();

    // Reparent surface 30's root (300) under an unowned wrapper node (399), then attempt to remove ancestor 399 -> must reject.
    const wrap399 = makeUpsertSwitch(15, 399, COMPOSITOR_ROOT_NODE_ID, "wrap");
    _ = try comp.dispatch(&wrap399);
    const nest300 = makeUpsertSwitch(16, 300, 399, "nested");
    _ = try comp.dispatch(&nest300);
    comp.outbox.clear();

    var rem399: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.remove_node), .seq = 17 },
        .payload = .{ .remove_node = .{ .node_id = 399 } },
    };
    rem399.finalize();
    _ = try comp.dispatch(&rem399);
    const rem_err = comp.popResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.err), rem_err.header.kind);
    comp.outbox.clear();

    // 4. Explicit z_layer compaction preserves requested relative order.
    comp.initInPlace(1280, 720);
    var z_low = makeCreateSurface(10, 1, 10, "low");
    z_low.payload.create_surface.z_layer = 1000;
    z_low.finalize();
    _ = try comp.dispatch(&z_low);

    var z_high = makeCreateSurface(11, 2, 20, "high");
    z_high.payload.create_surface.z_layer = std.math.maxInt(i32) - 2;
    z_high.finalize();
    _ = try comp.dispatch(&z_high);

    var z_below = makeCreateSurface(12, 3, 30, "below");
    z_below.payload.create_surface.z_layer = 500;
    z_below.finalize();
    _ = try comp.dispatch(&z_below);

    const idx1 = comp.findSurfaceIndex(1).?;
    const idx2 = comp.findSurfaceIndex(2).?;
    const idx3 = comp.findSurfaceIndex(3).?;
    try std.testing.expect(comp.surfaces[idx3].z_layer < comp.surfaces[idx1].z_layer);
    try std.testing.expect(comp.surfaces[idx1].z_layer < comp.surfaces[idx2].z_layer);
    comp.assertInvariants();
}

test "etch compositor projects deterministic SEO semantic HTML5 with escaping and stateHash64" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(1280, 720);

    const s1 = makeCreateSurface(1, 10, 100, "Docs & <API>");
    _ = try comp.dispatch(&s1);
    const sw = makeUpsertSwitch(2, 101, 100, "dark");
    _ = try comp.dispatch(&sw);
    comp.outbox.clear();

    var out_buf: [4096]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&out_buf);
    try comp.writeSemanticHtml(&fbs, "Burin <SSR>");
    const html = fbs.buffered();

    try std.testing.expect(std.mem.startsWith(u8, html, "<!DOCTYPE html>"));
    try std.testing.expect(std.mem.indexOf(u8, html, "<title>Burin &lt;SSR&gt;</title>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "aria-label=\"Docs &amp; &lt;API&gt;\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "role=\"switch\" aria-checked=\"false\">dark</button>") != null);
    try std.testing.expect(std.mem.endsWith(u8, html, "</body></html>"));
}

test "etch writeSemanticHtml escapes </script> in JSON-LD doc_title" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(640, 480);

    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try comp.writeSemanticHtml(&w, "Title </script><script>alert(1)</script>");
    const html = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, html, "<script>alert(1)</script>") == null);
    try std.testing.expect(std.mem.indexOf(u8, html, "\\u003c/script\\u003e\\u003cscript\\u003ealert(1)\\u003c/script\\u003e") != null);
}

test "etch web SSR SEO metadata, crawlable links, embedded canvas_island, 128-byte binary DomPatch ring, and RouteState" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(1280, 720);

    const s1 = makeCreateSurface(1, 10, 100, "Workspace");
    _ = try comp.dispatch(&s1);

    var h_cmd = makeUpsertSwitch(2, 101, 100, "Title");
    h_cmd.payload.upsert_node.role = @backingInt(layout.Role.heading);
    h_cmd.finalize();
    _ = try comp.dispatch(&h_cmd);

    var i_cmd = makeUpsertSwitch(3, 102, 100, "query");
    i_cmd.payload.upsert_node.role = @backingInt(layout.Role.input);
    i_cmd.finalize();
    _ = try comp.dispatch(&i_cmd);

    var c_cmd = makeUpsertSwitch(4, 103, 100, "gpu");
    c_cmd.payload.upsert_node.role = @backingInt(layout.Role.canvas_island);
    c_cmd.payload.upsert_node.width = 640;
    c_cmd.payload.upsert_node.height = 360;
    c_cmd.finalize();
    _ = try comp.dispatch(&c_cmd);

    const hash_root = comp.stateHash64();
    try comp.navigate("/studio/scene", false);
    try std.testing.expect(comp.stateHash64() != hash_root);

    var l_cmd = makeUpsertSwitch(5, 104, 100, "Docs");
    l_cmd.payload.upsert_node.role = @backingInt(layout.Role.link);
    l_cmd.finalize();
    _ = try comp.dispatch(&l_cmd);
    try comp.setNodeHref(104, "/docs/quickstart");
    try std.testing.expectError(error.InvalidUrl, comp.setNodeHref(104, "javascript:alert(1)"));
    try std.testing.expectError(error.InvalidNode, comp.setNodeHref(999, "/docs/missing"));
    try std.testing.expectError(error.InvalidNode, comp.setNodeHref(101, "/docs/not-a-link"));

    try std.testing.expect(comp.dom_patches.len() >= 7);
    var wire: [1024]u8 = @splat(0);
    const drained = comp.dom_patches.drainBytes(&wire);
    try std.testing.expect(drained >= 7 * 128);

    var html_buf: [8192]u8 = undefined;
    var w = std.Io.Writer.fixed(&html_buf);
    try comp.writeSemanticHtmlWithOptions(&w, .{
        .title = "Burin Web Studio",
        .description = "Zero-VDOM Zig UI engine",
        .canonical_url = "https://example.com/studio/scene/with/a/long/canonical/path/that/exceeds/ninety/two/bytes/for/seo/verification",
        .og_image = "https://example.com/assets/og-cards/burin-web-studio-high-res-preview-banner-1200x630-version-2026.png",
        .dark_mode = true,
        .include_base_css = true,
        .hydration_script_src = "/hosts/web/burin_dom.mjs",
    });
    const html = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, html, "<meta name=\"description\" content=\"Zero-VDOM Zig UI engine\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<link rel=\"canonical\" href=\"https://example.com/studio/scene/with/a/long/canonical/path/that/exceeds/ninety/two/bytes/for/seo/verification\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "data-etch-route=\"/studio/scene\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "--burin-bg:#111317") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<h2 data-node-id=\"101\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<input type=\"text\" data-node-id=\"102\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<a data-node-id=\"104\" data-role=\"link\"") != null);

    var tl_cmd = makeUpsertSwitch(6, 105, 100, "Tabs");
    tl_cmd.payload.upsert_node.role = @backingInt(layout.Role.tablist);
    tl_cmd.finalize();
    _ = try comp.dispatch(&tl_cmd);

    var tab_cmd = makeUpsertSwitch(7, 106, 105, "Tab A");
    tab_cmd.payload.upsert_node.role = @backingInt(layout.Role.tab);
    tab_cmd.payload.upsert_node.flags |= protocol.Command.FLAG_CHECKED;
    tab_cmd.finalize();
    _ = try comp.dispatch(&tab_cmd);

    var btn_cmd = makeUpsertSwitch(8, 107, 100, "Pin");
    btn_cmd.payload.upsert_node.role = @backingInt(layout.Role.button);
    btn_cmd.payload.upsert_node.flags |= protocol.Command.FLAG_CHECKED;
    btn_cmd.finalize();
    _ = try comp.dispatch(&btn_cmd);

    var cmd_btn = makeUpsertSwitch(9, 108, 100, "Run");
    cmd_btn.payload.upsert_node.role = @backingInt(layout.Role.button);
    cmd_btn.finalize();
    _ = try comp.dispatch(&cmd_btn);

    var w2 = std.Io.Writer.fixed(&html_buf);
    try comp.writeSemanticHtml(&w2, "Burin Web Studio");
    const html2 = w2.buffered();
    try std.testing.expect(std.mem.indexOf(u8, html2, "data-role=\"tablist\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html2, "role=\"tablist\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html2, "role=\"tab\" aria-selected=\"true\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html2, "data-role=\"button\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html2, "aria-pressed=\"true\">Pin</button>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html2, ">Run</button>") != null);

    // Toggling button 107 to unchecked preserves aria-pressed="false" while command button 108 omits aria-pressed.
    var unpin_cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = 10 },
        .payload = .{ .invoke_node = .{
            .node_id = 107,
            .action = @backingInt(protocol.ActionKind.toggle),
        } },
    };
    unpin_cmd.finalize();
    _ = try comp.dispatch(&unpin_cmd);
    var w3 = std.Io.Writer.fixed(&html_buf);
    try comp.writeSemanticHtml(&w3, "Burin Web Studio");
    const html3 = w3.buffered();
    try std.testing.expect(std.mem.indexOf(u8, html3, "aria-pressed=\"false\">Pin</button>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html3, "aria-pressed=\"false\">Run</button>") == null);
    try std.testing.expect(std.mem.indexOf(u8, html, "href=\"/docs/quickstart\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<canvas data-node-id=\"103\" data-burin-island-id=\"103\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<script type=\"module\" src=\"/hosts/web/burin_dom.mjs\"></script>") != null);
}

test "etch web hardening: replay preserves route/href, subtree removal prunes hrefs, 47-byte set_value persists, leaf roles reject children, and sibling order hashes" {
    var comp: EtchCompositor = undefined;
    comp.initInPlace(800, 600);

    var create_surf: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = 1 },
        .payload = .{ .create_surface = .{
            .surface_id = 1,
            .root_node_id = 100,
            .z_layer = 1,
            .flags = SURFACE_FLAG_VISIBLE | SURFACE_FLAG_FOCUSED,
            .bounds = .{ 0, 0, 800, 600 },
        } },
    };
    create_surf.finalize();
    _ = try comp.dispatch(&create_surf);

    var box_cmd = makeUpsertSwitch(2, 101, 100, "Box");
    box_cmd.payload.upsert_node.role = @backingInt(layout.Role.panel);
    box_cmd.finalize();
    _ = try comp.dispatch(&box_cmd);

    var link_cmd = makeUpsertSwitch(3, 102, 101, "ChildLink");
    link_cmd.payload.upsert_node.role = @backingInt(layout.Role.link);
    link_cmd.finalize();
    _ = try comp.dispatch(&link_cmd);
    try comp.setNodeHref(102, "/docs/child");

    var inp_cmd = makeUpsertSwitch(4, 103, 100, "init");
    inp_cmd.payload.upsert_node.role = @backingInt(layout.Role.input);
    inp_cmd.finalize();
    _ = try comp.dispatch(&inp_cmd);

    // Reject children under .input node 103.
    comp.outbox.clear();
    const bad_child = makeUpsertSwitch(5, 199, 103, "bad");
    _ = try comp.dispatch(&bad_child);
    const bad_resp = comp.popResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.err), bad_resp.header.kind);
    try std.testing.expect(comp.kernel.arena.findIndexById(199) == null);
    comp.outbox.clear();

    try comp.navigate("/telemetry", false);

    // Update input value with a 47-byte string (> 32 bytes) via .set_value and verify full persistence.
    const long_val = "https://example.com/telemetry/live-stream-47byt";
    try std.testing.expectEqual(@as(usize, 47), long_val.len);
    var val_txt: [63]u8 = @splat(0);
    @memcpy(val_txt[0..long_val.len], long_val);
    var set_val_cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = 6 },
        .payload = .{ .invoke_node = .{
            .node_id = 103,
            .action = @backingInt(protocol.ActionKind.set_value),
            .text_len = @intCast(long_val.len),
            .text = val_txt,
        } },
    };
    set_val_cmd.finalize();
    _ = try comp.dispatch(&set_val_cmd);
    const aev = comp.popResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(long_val, aev.payload.action_event.text[0..aev.payload.action_event.text_len]);
    comp.outbox.clear();

    const live_hash = comp.stateHash64();
    const replayed_hash = try comp.seekToCommand(comp.history_len);
    try std.testing.expectEqual(live_hash, replayed_hash);
    try std.testing.expectEqualStrings("/telemetry", comp.route.pathSlice());
    try std.testing.expectEqualStrings("/docs/child", comp.hrefs.get(102).?);

    var html_buf: [8192]u8 = undefined;
    var w = std.Io.Writer.fixed(&html_buf);
    try comp.writeSemanticHtmlWithOptions(&w, .{
        .title = "Test",
        .hydration_script_src = "./burin_dom.mjs",
    });
    const html = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, html, long_val) != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<script type=\"module\" src=\"./burin_dom.mjs\"></script>") != null);

    // Subtree removal of parent 101 must prune descendant 102's href.
    var rm_cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.remove_node), .seq = 7 },
        .payload = .{ .remove_node = .{ .node_id = 101 } },
    };
    rm_cmd.finalize();
    _ = try comp.dispatch(&rm_cmd);
    try std.testing.expect(comp.hrefs.get(102) == null);

    // reset_tree preserves queued route transitions across markResync.
    comp.dom_patches.clear();
    try comp.navigate("/docs", false);
    try comp.navigate("/reference", true);
    var rst_cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.reset_tree), .seq = 8 },
        .payload = .{ .raw = @splat(0) },
    };
    rst_cmd.finalize();
    _ = try comp.dispatch(&rst_cmd);
    var rwire: [512]u8 = @splat(0);
    const rdrained = comp.dom_patches.drainBytes(&rwire);
    try std.testing.expectEqual(@as(usize, 384), rdrained);
    const p0 = std.mem.bytesToValue(dom_patch.DomPatch, rwire[0..128]);
    const p1 = std.mem.bytesToValue(dom_patch.DomPatch, rwire[128..256]);
    const p2 = std.mem.bytesToValue(dom_patch.DomPatch, rwire[256..384]);
    try std.testing.expectEqual(@backingInt(dom_patch.PatchOp.push_route), p0.op);
    try std.testing.expectEqualStrings("/docs", p0.textSlice());
    try std.testing.expectEqual(@backingInt(dom_patch.PatchOp.replace_route), p1.op);
    try std.testing.expectEqualStrings("/reference", p1.textSlice());
    try std.testing.expectEqual(@backingInt(dom_patch.PatchOp.resync), p2.op);

    // Slot-order independence for stateHash64 hrefs + sibling-order sensitivity.
    var link_201 = makeUpsertSwitch(10, 201, 100, "A");
    link_201.payload.upsert_node.role = @backingInt(layout.Role.link);
    link_201.finalize();
    var link_202 = makeUpsertSwitch(11, 202, 100, "B");
    link_202.payload.upsert_node.role = @backingInt(layout.Role.link);
    link_202.finalize();

    var comp_a: EtchCompositor = undefined;
    comp_a.initInPlace(800, 600);
    _ = try comp_a.dispatch(&create_surf);
    _ = try comp_a.dispatch(&link_201);
    _ = try comp_a.dispatch(&link_202);
    try comp_a.setNodeHref(201, "/a");
    try comp_a.setNodeHref(202, "/b");

    var comp_b: EtchCompositor = undefined;
    comp_b.initInPlace(800, 600);
    _ = try comp_b.dispatch(&create_surf);
    _ = try comp_b.dispatch(&link_201);
    _ = try comp_b.dispatch(&link_202);
    try comp_b.setNodeHref(202, "/b");
    try comp_b.setNodeHref(201, "/a");
    try std.testing.expectEqual(comp_a.stateHash64(), comp_b.stateHash64());

    // Client geometry spring (set_spring_target on pos_x) survives subsequent layout sync and emits set_rect on commit_frame.
    var spring_cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.set_spring_target), .seq = 20 },
        .payload = .{ .spring_target = .{
            .node_id = 201,
            .field = @backingInt(protocol.SpringField.pos_x),
            .target = 240.0,
            .duration_s = 0.15,
            .bounce = 0.0,
        } },
    };
    spring_cmd.finalize();
    _ = try comp_a.dispatch(&spring_cmd);
    // Trigger a layout sync via toggle on sibling or adding a node; node 201's spring target must remain 240.0.
    var link_203 = makeUpsertSwitch(21, 203, 100, "C");
    _ = try comp_a.dispatch(&link_203);
    const idx_201 = comp_a.kernel.arena.findIndexById(201).?;
    try std.testing.expectEqual(@as(f32, 240.0), comp_a.kernel.arena.nodes[idx_201].anim_x.target);
    comp_a.dom_patches.clear();
    var step_cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.commit_frame), .seq = 22 },
        .payload = .{ .commit = .{ .dt_ns = 50_000_000 } },
    };
    step_cmd.finalize();
    _ = try comp_a.dispatch(&step_cmd);
    try std.testing.expect(comp_a.dom_patches.len() >= 1);
}

test "surface root replacement retires previous root subtree and leaves zero orphans on destroy_surface" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(400, 300);

    var c1 = makeCreateSurface(1, 1, 10, "first");
    c1.payload.create_surface.bounds = .{ 0, 0, 100, 100 };
    c1.finalize();
    _ = try comp.dispatch(&c1);
    try std.testing.expect(comp.kernel.arena.findIndexById(10) != null);

    var c2 = makeCreateSurface(2, 1, 20, "second");
    c2.payload.create_surface.bounds = .{ 0, 0, 100, 100 };
    c2.finalize();
    _ = try comp.dispatch(&c2);
    // Old root 10 must be retired immediately when surface 1 switches its root to 20.
    try std.testing.expectEqual(@as(?u32, null), comp.kernel.arena.findIndexById(10));
    try std.testing.expect(comp.kernel.arena.findIndexById(20) != null);
    try std.testing.expectEqual(@as(?u32, 20), comp.kernel.arena.hitTest(2.0, 2.0));

    var c3: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.destroy_surface), .seq = 3 },
        .payload = .{ .destroy_surface = .{ .surface_id = 1 } },
    };
    c3.finalize();
    _ = try comp.dispatch(&c3);

    try std.testing.expectEqual(@as(u32, 0), comp.surface_count);
    try std.testing.expectEqual(@as(?u32, null), comp.kernel.arena.findIndexById(10));
    try std.testing.expectEqual(@as(?u32, null), comp.kernel.arena.findIndexById(20));
    try std.testing.expect(comp.kernel.arena.hitTest(2.0, 2.0) != @as(?u32, 100));
    try std.testing.expect(comp.kernel.arena.hitTest(2.0, 2.0) != @as(?u32, 200));
}

test "surface root replacement handles descendant promotion, full-arena slot reuse, focus preservation, and invalid UTF-8 JSON" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(400, 300);

    // 1. Descendant promotion emits insert_node for the promoted root BEFORE remove_node for the retired root.
    var s1 = makeCreateSurface(1, 1, 10, "s1");
    _ = try comp.dispatch(&s1);
    var n11 = makeUpsertSwitch(2, 11, 10, "child");
    _ = try comp.dispatch(&n11);
    var n12 = makeUpsertSwitch(3, 12, 11, "grand");
    _ = try comp.dispatch(&n12);
    comp.dom_patches.clear();

    var s1_promote = makeCreateSurface(4, 1, 11, "s1");
    _ = try comp.dispatch(&s1_promote);
    try std.testing.expectEqual(@as(?u32, null), comp.kernel.arena.findIndexById(10));
    try std.testing.expect(comp.kernel.arena.findIndexById(11) != null);
    try std.testing.expect(comp.kernel.arena.findIndexById(12) != null);

    var pbuf: [8 * @sizeOf(dom_patch.DomPatch)]u8 = @splat(0);
    const plen = comp.dom_patches.drainBytes(&pbuf);
    const pcount = plen / @sizeOf(dom_patch.DomPatch);
    try std.testing.expect(pcount >= 2);
    const p0 = std.mem.bytesToValue(dom_patch.DomPatch, pbuf[0..@sizeOf(dom_patch.DomPatch)]);
    const p1 = std.mem.bytesToValue(dom_patch.DomPatch, pbuf[@sizeOf(dom_patch.DomPatch) .. 2 * @sizeOf(dom_patch.DomPatch)]);
    try std.testing.expectEqual(@backingInt(dom_patch.PatchOp.insert_node), p0.op);
    try std.testing.expectEqual(@as(u32, 11), p0.node_id);
    try std.testing.expectEqual(@backingInt(dom_patch.PatchOp.remove_node), p1.op);
    try std.testing.expectEqual(@as(u32, 10), p1.node_id);

    // 2. Replacing an unfocused surface does not steal focused_node from the focused surface.
    var s2 = makeCreateSurface(5, 2, 200, "s2");
    s2.payload.create_surface.flags = SURFACE_FLAG_FOCUSED;
    s2.finalize();
    _ = try comp.dispatch(&s2);
    try std.testing.expectEqual(@as(u32, 2), comp.focused_surface);
    comp.focused_node = 12;
    var s1_replace = makeCreateSurface(6, 1, 30, "s1");
    _ = try comp.dispatch(&s1_replace);
    try std.testing.expectEqual(@as(u32, 2), comp.focused_surface);
    try std.testing.expectEqual(@as(u32, 200), comp.focused_node);

    // 3. writeSemanticJson replaces malformed UTF-8 sequences with U+FFFD.
    var bad_surface = makeCreateSurface(7, 1, 30, "ok");
    bad_surface.payload.create_surface.title = @splat(0);
    bad_surface.payload.create_surface.title[0] = 'A';
    bad_surface.payload.create_surface.title[1] = 0xFF;
    bad_surface.payload.create_surface.title[2] = 0xE2;
    bad_surface.payload.create_surface.title[3] = 0x82;
    bad_surface.payload.create_surface.title[4] = 'B';
    bad_surface.payload.create_surface.title_len = 5;
    bad_surface.finalize();
    _ = try comp.dispatch(&bad_surface);

    var jbuf: [4096]u8 = undefined;
    var jw = std.Io.Writer.fixed(&jbuf);
    try comp.writeSemanticJson(&jw);
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, jw.buffered(), .{});
    defer parsed.deinit();
    try std.testing.expect(std.mem.indexOf(u8, jw.buffered(), "\\ufffd") != null);

    // 4. Full arena root replacement retires the old subtree first so freed slots are reused.
    comp.initInPlace(400, 300);
    var s_full = makeCreateSurface(10, 1, 10, "full");
    _ = try comp.dispatch(&s_full);
    var next_id: u32 = 11;
    while (comp.kernel.arena.node_count < layout.MAX_NODES) : (next_id += 1) {
        var child = makeUpsertSwitch(next_id, next_id, 10, "fill");
        _ = try comp.dispatch(&child);
        while (comp.popResponse()) |_| {}
    }
    try std.testing.expectEqual(@as(u32, layout.MAX_NODES), comp.kernel.arena.node_count);

    var s_freed = makeCreateSurface(2000, 1, 9000, "freed");
    _ = try comp.dispatch(&s_freed);
    while (comp.popResponse()) |resp| {
        try std.testing.expect((try resp.verify()) != .err);
    }
    try std.testing.expect(comp.kernel.arena.findIndexById(9000) != null);
    try std.testing.expectEqual(@as(u32, 2), comp.kernel.arena.node_count);
}
