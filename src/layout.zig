const std = @import("std");
const assert = std.debug.assert;
const spring = @import("spring.zig");
const instance = @import("instance.zig");
const theme = @import("theme.zig");
const text_measure = @import("text_measure.zig");

pub const TextMetrics = text_measure.TextMetrics;
pub const MeasureTextFn = text_measure.MeasureTextFn;
pub const TextMeasurer = text_measure.TextMeasurer;
pub const measureTextDefault = text_measure.measureTextDefault;

pub const MAX_NODES: u32 = 1024;
pub const MAX_DEPTH: u32 = MAX_NODES;
pub const INVALID_INDEX: u32 = std.math.maxInt(u32);
pub const ROOT_PARENT_ID: u32 = 0;
/// Maximum supported logical coordinate magnitude at ingress.
pub const MAX_COORD: f32 = 1_000_000.0;
/// Maximum supported logical width/height dimension at ingress.
pub const MAX_DIMENSION: f32 = 1_000_000.0;
/// Maximum supported style metric (padding, gap, radius, border, shadow) at ingress.
pub const MAX_STYLE_METRIC: f32 = 16_384.0;
/// Exact-integer f32 ceiling (2^24) for cumulative layout arithmetic.
pub const MAX_LAYOUT_COORD: f32 = 16_777_216.0;

pub const LayoutDir = enum(u8) {
    column = 0,
    row = 1,
    stack = 2,
};

pub const Align = enum(u8) {
    start = 0,
    center = 1,
    end = 2,
    stretch = 3,
};

pub const PositionMode = enum(u8) {
    relative = 0,
    absolute = 1,
};

pub const Role = enum(u8) {
    container = 0,
    button = 1,
    switch_ctrl = 2,
    text = 3,
    badge = 4,
    panel = 5,
    heading = 6,
    nav = 7,
    link = 8,
    input = 9,
    canvas_island = 10,
    tablist = 11,
    tab = 12,

    pub fn name(self: Role) []const u8 {
        return switch (self) {
            .container => "container",
            .button => "button",
            .switch_ctrl => "switch",
            .text => "text",
            .badge => "badge",
            .panel => "panel",
            .heading => "heading",
            .nav => "nav",
            .link => "link",
            .input => "input",
            .canvas_island => "canvas_island",
            .tablist => "tablist",
            .tab => "tab",
        };
    }
};

pub const NodeStyle = struct {
    width: f32 = 0.0,
    height: f32 = 0.0,
    pos_x: f32 = 0.0,
    pos_y: f32 = 0.0,
    padding: f32 = 0.0,
    gap: f32 = 0.0,
    radius: f32 = 0.0,
    border_width: f32 = 0.0,
    shadow_blur: f32 = 0.0,
    shadow_offset_y: f32 = 0.0,
    fill: theme.Color = .{ 0, 0, 0, 0 },
    border: theme.Color = .{ 0, 0, 0, 0 },
    shadow: theme.Color = .{ 0, 0, 0, 0 },
    dir: LayoutDir = .column,
    align_items: Align = .start,
    position: PositionMode = .relative,
    role: Role = .container,
    fill_w: bool = false,
    fill_h: bool = false,
    justify_center: bool = false,
    clip_children: bool = false,
    focusable: bool = false,
    checked: bool = false,
    toggled: bool = false,
    font_size: f32 = 0.0,
    font_weight: u8 = 0,
    wrap_text: bool = false,

    pub fn isValid(self: *const NodeStyle) bool {
        if (!std.math.isFinite(self.width) or self.width < 0.0 or self.width > MAX_DIMENSION) return false;
        if (!std.math.isFinite(self.height) or self.height < 0.0 or self.height > MAX_DIMENSION) return false;
        if (!std.math.isFinite(self.pos_x) or @abs(self.pos_x) > MAX_COORD) return false;
        if (!std.math.isFinite(self.pos_y) or @abs(self.pos_y) > MAX_COORD) return false;
        if (!std.math.isFinite(self.padding) or self.padding < 0.0 or self.padding > MAX_STYLE_METRIC) return false;
        if (!std.math.isFinite(self.gap) or self.gap < 0.0 or self.gap > MAX_STYLE_METRIC) return false;
        if (!std.math.isFinite(self.radius) or self.radius < 0.0 or self.radius > MAX_STYLE_METRIC) return false;
        if (!std.math.isFinite(self.border_width) or self.border_width < 0.0 or self.border_width > MAX_STYLE_METRIC) return false;
        if (!std.math.isFinite(self.shadow_blur) or self.shadow_blur < 0.0 or self.shadow_blur > MAX_STYLE_METRIC) return false;
        if (!std.math.isFinite(self.shadow_offset_y) or @abs(self.shadow_offset_y) > MAX_STYLE_METRIC) return false;
        for (self.fill) |v| if (!std.math.isFinite(v) or v < 0.0 or v > 1.0) return false;
        for (self.border) |v| if (!std.math.isFinite(v) or v < 0.0 or v > 1.0) return false;
        for (self.shadow) |v| if (!std.math.isFinite(v) or v < 0.0 or v > 1.0) return false;
        if (!std.math.isFinite(self.font_size) or self.font_size < 0.0 or self.font_size > MAX_STYLE_METRIC) return false;
        if (self.font_weight > 3) return false;
        return true;
    }

    pub fn assertValid(self: *const NodeStyle) void {
        assert(self.isValid());
        theme.assertValidColor(self.fill);
        theme.assertValidColor(self.border);
        theme.assertValidColor(self.shadow);
    }
};

pub const Node = struct {
    alive: bool = false,
    id: u32 = 0,
    incarnation: u64 = 0,
    parent_idx: u32 = INVALID_INDEX,
    first_child: u32 = INVALID_INDEX,
    last_child: u32 = INVALID_INDEX,
    next_sibling: u32 = INVALID_INDEX,

    style: NodeStyle = .{},
    /// Target layout rectangle computed by the iterative solver: [x, y, w, h].
    target_rect: [4]f32 = .{ 0, 0, 0, 0 },
    /// Clip rectangle inherited from clipping ancestors: [x, y, w, h].
    clip_rect: [4]f32 = .{ 0, 0, 0, 0 },
    has_clip: bool = false,

    /// Analytic spring tracks for animated properties.
    anim_x: spring.SpringTrack = .{},
    anim_y: spring.SpringTrack = .{},
    anim_w: spring.SpringTrack = .{},
    anim_h: spring.SpringTrack = .{},
    anim_r: spring.SpringTrack = .{},
    anim_g: spring.SpringTrack = .{},
    anim_b: spring.SpringTrack = .{},
    anim_a: spring.SpringTrack = .{},
    has_laid_out: bool = false,
    /// Bitmask of geometry tracks (bit 0=x, 1=y, 2=w, 3=h) controlled by client set_spring_target.
    client_geom_mask: u8 = 0,

    label: [64]u8 = @splat(0),
    label_len: u8 = 0,

    pub fn labelSlice(self: *const Node) []const u8 {
        assert(self.label_len <= self.label.len);
        return self.label[0..self.label_len];
    }

    pub fn setLabel(self: *Node, text: []const u8) void {
        var n: usize = @min(text.len, self.label.len);
        if (text.len > self.label.len) {
            while (n > 0 and (text[n] & 0xC0) == 0x80) : (n -= 1) {}
        }
        @memcpy(self.label[0..n], text[0..n]);
        self.label_len = @intCast(n);
    }

    pub fn presentedRect(self: *const Node) [4]f32 {
        return .{
            self.anim_x.value,
            self.anim_y.value,
            @max(0.0, self.anim_w.value),
            @max(0.0, self.anim_h.value),
        };
    }

    pub fn presentedFill(self: *const Node) theme.Color {
        return .{
            std.math.clamp(self.anim_r.value, 0.0, 1.0),
            std.math.clamp(self.anim_g.value, 0.0, 1.0),
            std.math.clamp(self.anim_b.value, 0.0, 1.0),
            std.math.clamp(self.anim_a.value, 0.0, 1.0),
        };
    }
};

/// Flat, static-capacity retained node arena and iterative (zero-recursion) layout solver.
var global_arena_node_incarnation_lock: std.atomic.Value(u32) = .init(0);
var global_arena_node_incarnation: u64 = 1;

pub fn nextArenaNodeIncarnation() u64 {
    while (global_arena_node_incarnation_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
    defer global_arena_node_incarnation_lock.store(0, .release);
    const inc = global_arena_node_incarnation;
    if (inc == 0 or inc >= std.math.maxInt(u64)) @panic("arena node incarnation exhausted");
    global_arena_node_incarnation = inc + 1;
    return inc;
}

pub fn currentArenaNodeIncarnationWatermark() u64 {
    while (global_arena_node_incarnation_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
    defer global_arena_node_incarnation_lock.store(0, .release);
    return global_arena_node_incarnation;
}

pub fn resetArenaNodeIncarnationForTest(val: u64) void {
    if (!@import("builtin").is_test) @compileError("resetArenaNodeIncarnationForTest is test-only");
    while (global_arena_node_incarnation_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
    defer global_arena_node_incarnation_lock.store(0, .release);
    global_arena_node_incarnation = if (val == 0) 1 else val;
}

pub fn advanceArenaNodeIncarnationPast(inc: u64) void {
    if (inc == 0 or inc >= std.math.maxInt(u64)) return;
    const desired = inc + 1;
    while (global_arena_node_incarnation_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
    defer global_arena_node_incarnation_lock.store(0, .release);
    if (global_arena_node_incarnation < desired) {
        global_arena_node_incarnation = desired;
    }
}

pub const LayoutArena = struct {
    nodes: [MAX_NODES]Node = @splat(.{}),
    node_count: u32 = 0,
    root_idx: u32 = INVALID_INDEX,

    /// Reusable scratch buffers for zero-recursion traversal.
    order_buf: [MAX_NODES]u32 = @splat(INVALID_INDEX),
    order_len: u32 = 0,
    visual_buf: [MAX_NODES]u32 = @splat(INVALID_INDEX),
    has_visual_order: bool = false,
    order_stale: bool = false,
    stack_buf: [MAX_NODES]u32 = @splat(INVALID_INDEX),
    // The traversal guard also computes the depth one past the deepest node.
    depth_buf: [MAX_NODES]std.math.IntFittingRange(0, MAX_DEPTH) = @splat(0),
    avail_w_buf: [MAX_NODES]f32 = @splat(0.0),
    text_measurer: TextMeasurer = .{},

    /// Initializes a caller-allocated (possibly undefined) LayoutArena in place
    /// without materializing the full node arena on the stack.
    pub fn initInPlace(self: *LayoutArena) void {
        for (&self.nodes) |*n| n.* = .{};
        self.node_count = 0;
        self.root_idx = INVALID_INDEX;
        @memset(&self.order_buf, INVALID_INDEX);
        self.order_len = 0;
        self.order_stale = false;
        self.has_visual_order = false;
        @memset(&self.stack_buf, INVALID_INDEX);
        @memset(&self.depth_buf, 0);
        @memset(&self.avail_w_buf, 0.0);
        self.text_measurer = .{};
    }

    /// Registers or clears the optional native text measurement callback (CoreText / StaticLayout).
    /// Passing `null` restores Burin's deterministic default text metrics.
    pub fn setTextMeasurer(self: *LayoutArena, callback: ?MeasureTextFn, user_data: ?*anyopaque) void {
        self.text_measurer = .{
            .callback = callback,
            .user_data = if (callback != null) user_data else null,
        };
    }

    /// Measures text using the registered native callback, or deterministic default metrics when unset.
    pub fn measureText(
        self: *const LayoutArena,
        text: []const u8,
        max_width_pt: f32,
        font_size_pt: f32,
        weight: u8,
    ) TextMetrics {
        return self.text_measurer.measure(text, max_width_pt, font_size_pt, weight);
    }

    pub fn reset(self: *LayoutArena) void {
        var i: u32 = 0;
        while (i < MAX_NODES) : (i += 1) {
            self.nodes[i].alive = false;
            self.nodes[i].id = 0;
            self.nodes[i].incarnation = 0;
            self.nodes[i].parent_idx = INVALID_INDEX;
            self.nodes[i].first_child = INVALID_INDEX;
            self.nodes[i].last_child = INVALID_INDEX;
            self.nodes[i].next_sibling = INVALID_INDEX;
            self.nodes[i].has_laid_out = false;
            self.nodes[i].client_geom_mask = 0;
        }
        self.node_count = 0;
        self.root_idx = INVALID_INDEX;
        self.order_len = 0;
        self.order_stale = false;
        self.has_visual_order = false;
        @memset(&self.avail_w_buf, 0.0);
        self.text_measurer = .{};
    }

    pub fn findIndexById(self: *const LayoutArena, node_id: u32) ?u32 {
        if (node_id == 0) return null;
        var i: u32 = 0;
        while (i < MAX_NODES) : (i += 1) {
            if (self.nodes[i].alive and self.nodes[i].id == node_id) {
                return i;
            }
        }
        return null;
    }

    fn allocSlot(self: *LayoutArena) error{ArenaFull}!u32 {
        assert(self.node_count <= MAX_NODES);
        if (self.node_count >= MAX_NODES) return error.ArenaFull;
        var i: u32 = 0;
        while (i < MAX_NODES) : (i += 1) {
            if (!self.nodes[i].alive) {
                self.node_count += 1;
                return i;
            }
        }
        return error.ArenaFull;
    }

    fn unlinkFromParent(self: *LayoutArena, idx: u32) void {
        self.order_stale = true;
        self.has_visual_order = false;
        assert(idx < MAX_NODES);
        const p_idx = self.nodes[idx].parent_idx;
        if (p_idx == INVALID_INDEX) {
            if (self.root_idx == idx) self.root_idx = INVALID_INDEX;
            return;
        }
        assert(p_idx < MAX_NODES);
        var prev: u32 = INVALID_INDEX;
        var cur: u32 = self.nodes[p_idx].first_child;
        var guard: u32 = 0;
        while (cur != INVALID_INDEX and guard < MAX_NODES) : (guard += 1) {
            if (cur == idx) {
                const next = self.nodes[cur].next_sibling;
                if (prev == INVALID_INDEX) {
                    self.nodes[p_idx].first_child = next;
                } else {
                    self.nodes[prev].next_sibling = next;
                }
                if (self.nodes[p_idx].last_child == cur) {
                    self.nodes[p_idx].last_child = prev;
                }
                self.nodes[cur].next_sibling = INVALID_INDEX;
                self.nodes[cur].parent_idx = INVALID_INDEX;
                return;
            }
            prev = cur;
            cur = self.nodes[cur].next_sibling;
        }
    }

    fn linkToParent(self: *LayoutArena, idx: u32, parent_idx: u32) void {
        self.order_stale = true;
        self.has_visual_order = false;
        assert(idx < MAX_NODES);
        assert(idx != parent_idx);
        self.nodes[idx].parent_idx = parent_idx;
        self.nodes[idx].next_sibling = INVALID_INDEX;
        if (parent_idx == INVALID_INDEX) {
            self.root_idx = idx;
            return;
        }
        assert(parent_idx < MAX_NODES);
        if (self.nodes[parent_idx].last_child == INVALID_INDEX) {
            self.nodes[parent_idx].first_child = idx;
            self.nodes[parent_idx].last_child = idx;
        } else {
            const last = self.nodes[parent_idx].last_child;
            self.nodes[last].next_sibling = idx;
            self.nodes[parent_idx].last_child = idx;
        }
    }

    /// Inserts or updates a node by stable id.
    pub fn upsertNode(
        self: *LayoutArena,
        node_id: u32,
        parent_id: u32,
        style: NodeStyle,
        label: []const u8,
    ) !u32 {
        if (node_id == 0) return error.InvalidNodeId;
        if (node_id == parent_id) return error.CycleDetected;
        if (!style.isValid()) return error.InvalidStyle;
        style.assertValid();

        const parent_idx: u32 = if (parent_id == ROOT_PARENT_ID)
            INVALID_INDEX
        else
            self.findIndexById(parent_id) orelse return error.ParentNotFound;

        if (self.findIndexById(node_id)) |existing_idx| {
            const node = &self.nodes[existing_idx];
            if (node.parent_idx != parent_idx) {
                if (parent_idx == INVALID_INDEX and self.root_idx != INVALID_INDEX and self.root_idx != existing_idx) {
                    return error.RootAlreadyExists;
                }
                if (parent_idx != INVALID_INDEX and self.isDescendant(parent_idx, existing_idx)) {
                    return error.CycleDetected;
                }
                self.unlinkFromParent(existing_idx);
                self.linkToParent(existing_idx, parent_idx);
            }
            const preserve_toggle = (node.style.role == .button and style.role == .button and (node.style.toggled or node.style.checked));
            node.style = style;
            if (style.checked or preserve_toggle) {
                node.style.toggled = true;
            }
            node.client_geom_mask = 0;
            node.setLabel(label);
            // Smoothly retarget fill color if node already laid out.
            if (node.has_laid_out) {
                node.anim_r.retarget(style.fill[0], .SNAPPY);
                node.anim_g.retarget(style.fill[1], .SNAPPY);
                node.anim_b.retarget(style.fill[2], .SNAPPY);
                node.anim_a.retarget(style.fill[3], .SNAPPY);
            } else {
                node.anim_r.snap(style.fill[0]);
                node.anim_g.snap(style.fill[1]);
                node.anim_b.snap(style.fill[2]);
                node.anim_a.snap(style.fill[3]);
            }
            return existing_idx;
        }

        // Prevent attaching a second root if one already exists.
        if (parent_idx == INVALID_INDEX and self.root_idx != INVALID_INDEX) {
            return error.RootAlreadyExists;
        }

        const idx = try self.allocSlot();
        const inc = nextArenaNodeIncarnation();
        var n: Node = .{
            .alive = true,
            .id = node_id,
            .incarnation = inc,
            .style = style,
        };
        if (n.style.checked) {
            n.style.toggled = true;
        }
        n.setLabel(label);
        n.anim_r.snap(style.fill[0]);
        n.anim_g.snap(style.fill[1]);
        n.anim_b.snap(style.fill[2]);
        n.anim_a.snap(style.fill[3]);
        self.nodes[idx] = n;
        self.linkToParent(idx, parent_idx);
        return idx;
    }

    /// Checks whether `candidate` is inside `ancestor`'s subtree iteratively (zero recursion).
    fn isDescendant(self: *const LayoutArena, candidate: u32, ancestor: u32) bool {
        var cur = candidate;
        var guard: u32 = 0;
        while (cur != INVALID_INDEX and guard < MAX_NODES) : (guard += 1) {
            if (cur == ancestor) return true;
            cur = self.nodes[cur].parent_idx;
        }
        return false;
    }

    /// Removes a node and its entire subtree iteratively (zero recursion).
    pub fn removeSubtree(self: *LayoutArena, node_id: u32) bool {
        const start_idx = self.findIndexById(node_id) orelse return false;
        self.unlinkFromParent(start_idx);

        var sp: u32 = 0;
        self.stack_buf[sp] = start_idx;
        sp += 1;

        var guard: u32 = 0;
        while (sp > 0 and guard < MAX_NODES) : (guard += 1) {
            sp -= 1;
            const cur = self.stack_buf[sp];
            assert(cur < MAX_NODES);

            var child = self.nodes[cur].first_child;
            var child_guard: u32 = 0;
            while (child != INVALID_INDEX and child_guard < MAX_NODES) : (child_guard += 1) {
                const next = self.nodes[child].next_sibling;
                if (sp < MAX_NODES) {
                    self.stack_buf[sp] = child;
                    sp += 1;
                }
                child = next;
            }

            if (self.nodes[cur].alive) {
                self.nodes[cur].alive = false;
                self.nodes[cur].id = 0;
                self.nodes[cur].incarnation = 0;
                self.nodes[cur].parent_idx = INVALID_INDEX;
                self.nodes[cur].first_child = INVALID_INDEX;
                self.nodes[cur].last_child = INVALID_INDEX;
                self.nodes[cur].next_sibling = INVALID_INDEX;
                self.nodes[cur].has_laid_out = false;
                self.nodes[cur].client_geom_mask = 0;
                assert(self.node_count > 0);
                self.node_count -= 1;
            }
        }
        assert(self.findIndexById(node_id) == null);
        assert(self.node_count <= MAX_NODES);
        return true;
    }

    /// Rebuilds logical preorder and restores the default paint order.
    pub fn buildPaintOrder(self: *LayoutArena) []const u32 {
        self.order_len = 0;
        self.order_stale = false;
        self.has_visual_order = false;
        if (self.root_idx == INVALID_INDEX) return self.order_buf[0..0];

        var sp: u32 = 0;
        self.stack_buf[sp] = self.root_idx;
        self.depth_buf[sp] = 0;
        sp += 1;

        // Temporary reversal buffer per parent so children pop in original sibling order.
        var rev_buf: [MAX_NODES]u32 = undefined;

        var guard: u32 = 0;
        while (sp > 0 and guard < MAX_NODES) : (guard += 1) {
            sp -= 1;
            const idx = self.stack_buf[sp];
            const depth = self.depth_buf[sp];
            assert(idx < MAX_NODES);
            assert(self.nodes[idx].alive);

            self.order_buf[self.order_len] = idx;
            self.order_len += 1;

            if (depth + 1 >= MAX_DEPTH) continue;

            var rev_len: u32 = 0;
            var child = self.nodes[idx].first_child;
            var child_guard: u32 = 0;
            while (child != INVALID_INDEX and child_guard < MAX_NODES) : (child_guard += 1) {
                rev_buf[rev_len] = child;
                rev_len += 1;
                child = self.nodes[child].next_sibling;
            }

            var k: u32 = rev_len;
            while (k > 0) {
                k -= 1;
                if (sp < MAX_NODES) {
                    self.stack_buf[sp] = rev_buf[k];
                    self.depth_buf[sp] = depth + 1;
                    sp += 1;
                }
            }
        }
        assert(self.order_len <= self.node_count);
        return self.order_buf[0..self.order_len];
    }

    /// Back to front, with each subtree in logical preorder by default.
    pub fn visualOrder(self: *const LayoutArena) []const u32 {
        if (self.order_len > MAX_NODES) return &.{};
        if (self.has_visual_order) return self.visual_buf[0..self.order_len];
        return self.order_buf[0..self.order_len];
    }

    // In reverse preorder each child span is already known. Check that the
    // spans exactly follow the live sibling links before using them for moves.
    fn measureSubtrees(self: *LayoutArena, logical: []const u32) bool {
        if (logical[0] != self.root_idx or self.root_idx >= MAX_NODES) return false;
        if (self.nodes[self.root_idx].parent_idx != INVALID_INDEX) return false;
        const sizes = &self.stack_buf;
        @memset(sizes, 0);
        var i = logical.len;
        while (i > 0) {
            i -= 1;
            const idx = logical[i];
            if (idx >= MAX_NODES or sizes[idx] != 0) return false;
            const node = &self.nodes[idx];
            if (!node.alive or node.id == 0) return false;
            var end = i + 1;
            var child = node.first_child;
            var last: u32 = INVALID_INDEX;
            while (child != INVALID_INDEX) {
                if (end >= logical.len or logical[end] != child) return false;
                if (self.nodes[child].parent_idx != idx) return false;
                end += sizes[child];
                last = child;
                child = self.nodes[child].next_sibling;
            }
            if (last != node.last_child) return false;
            sizes[idx] = @intCast(end - i);
        }
        return sizes[self.root_idx] == logical.len;
    }

    /// Paints disjoint subtrees in the supplied back-to-front order until the next layout.
    /// Unowned ancestors stay before their descendants, even across different parents.
    /// Invalid root lists and stale layouts restore the default logical order.
    pub fn orderSubtrees(self: *LayoutArena, root_ids: []const u32) void {
        self.has_visual_order = false;
        if (self.order_stale or self.order_len != self.node_count or self.order_len > MAX_NODES) return;
        if (root_ids.len < 2 or root_ids.len > self.order_len) return;

        const logical = self.order_buf[0..self.order_len];
        if (!self.measureSubtrees(logical)) return;
        const sizes = &self.stack_buf;

        // In logical order, duplicate or nested roots start inside a prior span.
        var matched: usize = 0;
        var end: usize = 0;
        for (logical, 0..) |idx, start| {
            for (root_ids) |id| {
                if (self.nodes[idx].id != id) continue;
                if (start < end) return;
                end = start + sizes[idx];
                matched += 1;
            }
        }
        if (matched != root_ids.len) return;

        // Move only out-of-order spans behind the last lower layer.
        const order = self.visual_buf[0..logical.len];
        @memcpy(order, logical);
        end = 0;
        var moved = false;
        for (root_ids) |id| {
            for (order, 0..) |idx, start| {
                if (self.nodes[idx].id != id) continue;
                const len = sizes[idx];
                if (start + len > order.len) return;
                if (start < end) {
                    if (start + len > end) return;
                    std.mem.rotate(u32, order[start..end], len);
                    moved = true;
                } else {
                    end = start + len;
                }
                break;
            } else return;
        }
        self.has_visual_order = moved;
    }

    /// Two-pass iterative layout:
    /// 1. Bottom-up intrinsic size pass (reverse tree order).
    /// 2. Top-down placement + clip propagation pass (forward tree order).
    pub fn computeLayout(self: *LayoutArena, viewport_w: f32, viewport_h: f32) void {
        assert(std.math.isFinite(viewport_w) and viewport_w >= 0.0);
        assert(std.math.isFinite(viewport_h) and viewport_h >= 0.0);

        const order = self.buildPaintOrder();
        if (order.len == 0) return;

        const clamped_vw = clampLayoutDim(viewport_w);
        const clamped_vh = clampLayoutDim(viewport_h);

        // Pre-pass: Top-down available width propagation so wrapped text nodes know their
        // container constraint before bottom-up intrinsic height computation.
        {
            const root_st = self.nodes[self.root_idx].style;
            self.avail_w_buf[self.root_idx] = if (root_st.fill_w or root_st.width == 0.0)
                clamped_vw
            else
                clampLayoutDim(root_st.width);
            for (order) |idx| {
                const node = &self.nodes[idx];
                const inner_w = clampLayoutDim(self.avail_w_buf[idx] - mulLayoutDim(node.style.padding, 2.0));
                var child = node.first_child;
                var guard: u32 = 0;
                while (child != INVALID_INDEX and guard < MAX_NODES) : (guard += 1) {
                    const c = &self.nodes[child];
                    const overridden_by_parent = c.style.position == .relative and
                        (c.style.fill_w or (node.style.dir == .column and node.style.align_items == .stretch));
                    self.avail_w_buf[child] = if (overridden_by_parent)
                        inner_w
                    else if (c.style.width > 0.0)
                        clampLayoutDim(c.style.width)
                    else
                        inner_w;
                    child = c.next_sibling;
                }
            }
        }

        // Pass 1: Bottom-up intrinsic sizing with bounded finite arithmetic.
        var i: usize = order.len;
        while (i > 0) {
            i -= 1;
            const idx = order[i];
            const node = &self.nodes[idx];
            const st = node.style;

            var content_w: f32 = 0.0;
            var content_h: f32 = 0.0;
            var rel_count: u32 = 0;

            var child = node.first_child;
            var guard: u32 = 0;
            while (child != INVALID_INDEX and guard < MAX_NODES) : (guard += 1) {
                const c = &self.nodes[child];
                if (c.style.position == .relative) {
                    const cw = c.target_rect[2];
                    const ch = c.target_rect[3];
                    switch (st.dir) {
                        .column => {
                            content_w = @max(content_w, cw);
                            content_h = addLayoutDim(content_h, ch);
                        },
                        .row => {
                            content_w = addLayoutDim(content_w, cw);
                            content_h = @max(content_h, ch);
                        },
                        .stack => {
                            content_w = @max(content_w, cw);
                            content_h = @max(content_h, ch);
                        },
                    }
                    rel_count += 1;
                }
                child = c.next_sibling;
            }

            if (rel_count > 1) {
                const total_gap = mulLayoutDim(st.gap, @floatFromInt(rel_count - 1));
                switch (st.dir) {
                    .column => content_h = addLayoutDim(content_h, total_gap),
                    .row => content_w = addLayoutDim(content_w, total_gap),
                    .stack => {},
                }
            }

            const pad2 = mulLayoutDim(st.padding, 2.0);
            if (node.first_child == INVALID_INDEX and st.font_size > 0.0 and node.label_len > 0) {
                const wrap_w: f32 = if (st.wrap_text) @max(@as(f32, 1.0), clampLayoutDim(self.avail_w_buf[idx] - pad2)) else 0.0;
                const tm = self.measureText(node.labelSlice(), wrap_w, st.font_size, st.font_weight);
                content_w = @max(content_w, clampLayoutDim(tm.width_pt));
                content_h = @max(content_h, clampLayoutDim(tm.height_pt));
            }
            const resolved_w: f32 = if (idx == self.root_idx and (st.fill_w or st.width == 0.0))
                clamped_vw
            else if (st.width > 0.0)
                clampLayoutDim(st.width)
            else
                addLayoutDim(content_w, pad2);

            const resolved_h: f32 = if (idx == self.root_idx and (st.fill_h or st.height == 0.0))
                clamped_vh
            else if (st.height > 0.0)
                clampLayoutDim(st.height)
            else
                addLayoutDim(content_h, pad2);

            node.target_rect[2] = clampLayoutDim(resolved_w);
            node.target_rect[3] = clampLayoutDim(resolved_h);
        }

        // Pass 2: Top-down placement and clip inheritance.
        const root = &self.nodes[self.root_idx];
        root.target_rect[0] = clampLayoutCoord(root.style.pos_x);
        root.target_rect[1] = clampLayoutCoord(root.style.pos_y);
        root.has_clip = false;
        root.clip_rect = .{ 0, 0, clamped_vw, clamped_vh };

        for (order) |idx| {
            const node = &self.nodes[idx];
            const st = node.style;
            const inner_x = addLayoutCoord(node.target_rect[0], st.padding);
            const inner_y = addLayoutCoord(node.target_rect[1], st.padding);
            const pad2 = mulLayoutDim(st.padding, 2.0);
            const inner_w = clampLayoutDim(node.target_rect[2] - pad2);
            const inner_h = clampLayoutDim(node.target_rect[3] - pad2);

            // Compute child clip rect.
            var child_has_clip = node.has_clip;
            var child_clip = node.clip_rect;
            if (st.clip_children) {
                if (child_has_clip) {
                    child_clip = intersectRect(child_clip, node.target_rect);
                } else {
                    child_clip = node.target_rect;
                    child_has_clip = true;
                }
            }

            // Compute total main-axis span for justify_center.
            var total_main: f32 = 0.0;
            var rel_count: u32 = 0;
            var c_scan = node.first_child;
            var guard_scan: u32 = 0;
            while (c_scan != INVALID_INDEX and guard_scan < MAX_NODES) : (guard_scan += 1) {
                const c = &self.nodes[c_scan];
                if (c.style.position == .relative) {
                    if (c.style.fill_w) c.target_rect[2] = inner_w;
                    if (c.style.fill_h) c.target_rect[3] = inner_h;
                    total_main = addLayoutDim(total_main, switch (st.dir) {
                        .column => c.target_rect[3],
                        .row => c.target_rect[2],
                        .stack => 0.0,
                    });
                    rel_count += 1;
                }
                c_scan = c.next_sibling;
            }
            if (rel_count > 1 and st.dir != .stack) {
                total_main = addLayoutDim(total_main, mulLayoutDim(st.gap, @floatFromInt(rel_count - 1)));
            }

            var cursor: f32 = 0.0;
            if (st.justify_center) {
                cursor = switch (st.dir) {
                    .column => clampLayoutDim((inner_h - total_main) * 0.5),
                    .row => clampLayoutDim((inner_w - total_main) * 0.5),
                    .stack => 0.0,
                };
            }

            var child = node.first_child;
            var guard: u32 = 0;
            while (child != INVALID_INDEX and guard < MAX_NODES) : (guard += 1) {
                const c = &self.nodes[child];
                c.has_clip = child_has_clip;
                c.clip_rect = child_clip;

                if (c.style.position == .absolute) {
                    c.target_rect[0] = addLayoutCoord(node.target_rect[0], c.style.pos_x);
                    c.target_rect[1] = addLayoutCoord(node.target_rect[1], c.style.pos_y);
                } else {
                    switch (st.dir) {
                        .column => {
                            if (st.align_items == .stretch) c.target_rect[2] = inner_w;
                            const cross_x: f32 = switch (st.align_items) {
                                .start, .stretch => inner_x,
                                .center => addLayoutCoord(inner_x, (inner_w - c.target_rect[2]) * 0.5),
                                .end => addLayoutCoord(inner_x, inner_w - c.target_rect[2]),
                            };
                            c.target_rect[0] = cross_x;
                            c.target_rect[1] = addLayoutCoord(inner_y, cursor);
                            cursor = addLayoutDim(cursor, addLayoutDim(c.target_rect[3], st.gap));
                        },
                        .row => {
                            if (st.align_items == .stretch) c.target_rect[3] = inner_h;
                            const cross_y: f32 = switch (st.align_items) {
                                .start, .stretch => inner_y,
                                .center => addLayoutCoord(inner_y, (inner_h - c.target_rect[3]) * 0.5),
                                .end => addLayoutCoord(inner_y, inner_h - c.target_rect[3]),
                            };
                            c.target_rect[0] = addLayoutCoord(inner_x, cursor);
                            c.target_rect[1] = cross_y;
                            cursor = addLayoutDim(cursor, addLayoutDim(c.target_rect[2], st.gap));
                        },
                        .stack => {
                            c.target_rect[0] = inner_x;
                            c.target_rect[1] = inner_y;
                        },
                    }
                }
                child = c.next_sibling;
            }
        }

        // Sync spring targets with newly computed target rects.
        for (order) |idx| {
            const node = &self.nodes[idx];
            if (!node.has_laid_out) {
                if ((node.client_geom_mask & (1 << 0)) == 0) node.anim_x.snap(node.target_rect[0]);
                if ((node.client_geom_mask & (1 << 1)) == 0) node.anim_y.snap(node.target_rect[1]);
                if ((node.client_geom_mask & (1 << 2)) == 0) node.anim_w.snap(node.target_rect[2]);
                if ((node.client_geom_mask & (1 << 3)) == 0) node.anim_h.snap(node.target_rect[3]);
                node.has_laid_out = true;
            } else {
                if ((node.client_geom_mask & (1 << 0)) == 0) node.anim_x.retarget(node.target_rect[0], .SNAPPY);
                if ((node.client_geom_mask & (1 << 1)) == 0) node.anim_y.retarget(node.target_rect[1], .SNAPPY);
                if ((node.client_geom_mask & (1 << 2)) == 0) node.anim_w.retarget(node.target_rect[2], .SNAPPY);
                if ((node.client_geom_mask & (1 << 3)) == 0) node.anim_h.retarget(node.target_rect[3], .SNAPPY);
            }
        }
    }

    /// The viewport limits presented ancestor clips even while a resize is animating.
    pub fn presentedClipRect(self: *const LayoutArena, idx: u32) ?[4]f32 {
        assert(idx < MAX_NODES);
        const node = &self.nodes[idx];
        if (!node.has_clip) {
            // With no clipping ancestor, clip_rect still holds the layout viewport.
            const viewport = node.clip_rect;
            const r = node.presentedRect();
            if (r[0] >= 0 and r[1] >= 0 and r[0] + r[2] <= viewport[2] and r[1] + r[3] <= viewport[3]) return null;
            return viewport;
        }
        var clip = self.nodes[self.root_idx].clip_rect;
        var cur = node.parent_idx;
        var guard: u32 = 0;
        while (cur != INVALID_INDEX and guard < MAX_NODES) : (guard += 1) {
            const p = &self.nodes[cur];
            if (p.style.clip_children) clip = intersectRect(clip, p.presentedRect());
            cur = p.parent_idx;
        }
        return clip;
    }

    /// Visible pointer bounds. Empty intersections retain the node's semantic identity.
    pub fn presentedHitRect(self: *const LayoutArena, idx: u32) [4]f32 {
        assert(idx < MAX_NODES and self.nodes[idx].alive);
        const rect = self.nodes[idx].presentedRect();
        const clip = self.presentedClipRect(idx) orelse return rect;
        return intersectRect(rect, clip);
    }

    /// Hit-tests a point in reverse paint order (topmost node first).
    pub fn hitTest(self: *const LayoutArena, px: f32, py: f32) ?u32 {
        assert(std.math.isFinite(px) and std.math.isFinite(py));
        const order = self.visualOrder();
        var i = order.len;
        while (i > 0) {
            i -= 1;
            const idx = order[i];
            const node = &self.nodes[idx];
            if (node.alive and containsPoint(self.presentedHitRect(idx), px, py)) return node.id;
        }
        return null;
    }
};

/// Kernel draws carry the layout hit rule independently of the paint scissor.
pub const FLAG_LAYOUT_HIT: u32 = 1 << 4;
comptime {
    const I = instance.Instance;
    assert(FLAG_LAYOUT_HIT & (I.FLAG_CLIP_ENABLED | I.FLAG_GRADIENT | I.FLAG_SPECULAR_RIM | I.FLAG_ADDITIVE | I.FLAG_BLEND_MULTIPLY | I.FLAG_GLYPH_CP_MASK) == 0);
}

pub const HitEdges = enum {
    inclusive,
    half_open,

    pub fn contains(edges: HitEdges, rect: [4]f32, x: f32, y: f32) bool {
        const right = rect[0] + rect[2];
        const bottom = rect[1] + rect[3];
        if (!std.math.isFinite(right) or !std.math.isFinite(bottom)) return false;
        if (right <= rect[0] or bottom <= rect[1] or x < rect[0] or y < rect[1]) return false;
        return switch (edges) {
            .inclusive => x <= right and y <= bottom,
            .half_open => x < right and y < bottom,
        };
    }
};

/// Layout controls and scissors exclude the right and bottom edges.
pub fn containsPoint(rect: [4]f32, x: f32, y: f32) bool {
    return HitEdges.half_open.contains(rect, x, y);
}

pub fn instanceContainsPoint(inst: *const instance.Instance, x: f32, y: f32) bool {
    const edges: HitEdges = if (inst.flags & FLAG_LAYOUT_HIT != 0) .half_open else .inclusive;
    if (!edges.contains(inst.rect, x, y)) return false;
    if (!inst.clipEnabled()) return true;
    if (!containsPoint(inst.clip_rect, x, y)) return false;
    if (edges == .half_open) return containsPoint(intersectRect(inst.rect, inst.clip_rect), x, y);
    // A primitive touching only the near edge of a scissor has no visible area.
    return inst.rect[0] + inst.rect[2] > inst.clip_rect[0] and inst.rect[1] + inst.rect[3] > inst.clip_rect[1];
}

fn clampLayoutCoord(v: f32) f32 {
    if (!std.math.isFinite(v)) return 0.0;
    return std.math.clamp(v, -MAX_LAYOUT_COORD, MAX_LAYOUT_COORD);
}

fn clampLayoutDim(v: f32) f32 {
    if (!std.math.isFinite(v)) return 0.0;
    return std.math.clamp(v, 0.0, MAX_LAYOUT_COORD);
}

fn addLayoutCoord(a: f32, b: f32) f32 {
    const sum: f64 = @as(f64, a) + @as(f64, b);
    if (!std.math.isFinite(sum)) return 0.0;
    return @floatCast(std.math.clamp(sum, -@as(f64, MAX_LAYOUT_COORD), @as(f64, MAX_LAYOUT_COORD)));
}

fn addLayoutDim(a: f32, b: f32) f32 {
    const sum: f64 = @as(f64, a) + @as(f64, b);
    if (!std.math.isFinite(sum)) return 0.0;
    return @floatCast(std.math.clamp(sum, 0.0, @as(f64, MAX_LAYOUT_COORD)));
}

fn mulLayoutDim(a: f32, b: f32) f32 {
    const prod: f64 = @as(f64, a) * @as(f64, b);
    if (!std.math.isFinite(prod)) return 0.0;
    return @floatCast(std.math.clamp(prod, 0.0, @as(f64, MAX_LAYOUT_COORD)));
}

fn clippedExtent(start: f32, end: f64) f32 {
    const span = end - start;
    if (!std.math.isFinite(span) or span <= 0) return 0;
    const extent: f32 = @floatCast(@min(span, MAX_LAYOUT_COORD));
    // Rounding the span and then adding the origin can cross the original far edge.
    if (start + extent > @as(f32, @floatCast(end))) return std.math.nextAfter(f32, extent, 0);
    return extent;
}

pub fn intersectRect(a: [4]f32, b: [4]f32) [4]f32 {
    const x0 = @max(a[0], b[0]);
    const y0 = @max(a[1], b[1]);
    const x1: f64 = @min(@as(f64, a[0]) + @as(f64, a[2]), @as(f64, b[0]) + @as(f64, b[2]));
    const y1: f64 = @min(@as(f64, a[1]) + @as(f64, a[3]), @as(f64, b[1]) + @as(f64, b[3]));
    return .{ x0, y0, clippedExtent(x0, x1), clippedExtent(y0, y1) };
}

test "iterative column and absolute layout positions children accurately" {
    const gpa = std.testing.allocator;
    const arena = try gpa.create(LayoutArena);
    defer gpa.destroy(arena);
    arena.* = .{};

    _ = try arena.upsertNode(1, 0, .{
        .dir = .column,
        .align_items = .center,
        .justify_center = true,
        .gap = 10,
        .fill_w = true,
        .fill_h = true,
    }, "root");

    _ = try arena.upsertNode(2, 1, .{
        .width = 100,
        .height = 40,
        .role = .switch_ctrl,
        .focusable = true,
    }, "switch");

    _ = try arena.upsertNode(3, 2, .{
        .width = 20,
        .height = 20,
        .position = .absolute,
        .pos_x = 4,
        .pos_y = 10,
    }, "knob");

    arena.computeLayout(400, 200);

    const sw_idx = arena.findIndexById(2).?;
    const knob_idx = arena.findIndexById(3).?;
    try std.testing.expectEqual(@as(f32, 150.0), arena.nodes[sw_idx].target_rect[0]);
    try std.testing.expectEqual(@as(f32, 80.0), arena.nodes[sw_idx].target_rect[1]);
    try std.testing.expectEqual(@as(f32, 154.0), arena.nodes[knob_idx].target_rect[0]);
    try std.testing.expectEqual(@as(f32, 90.0), arena.nodes[knob_idx].target_rect[1]);

    // Hit test inside the knob returns node 3 (topmost).
    try std.testing.expectEqual(@as(?u32, 3), arena.hitTest(160.0, 95.0));
    // Hit test inside switch outside knob returns node 2.
    try std.testing.expectEqual(@as(?u32, 2), arena.hitTest(220.0, 95.0));
}

test "layout preserves the full nested preorder through arena capacity" {
    const arena = try std.testing.allocator.create(LayoutArena);
    defer std.testing.allocator.destroy(arena);
    arena.reset();

    var parent: u32 = ROOT_PARENT_ID;
    for ([_]u32{ 255, 256, 257, MAX_NODES }) |count| {
        while (parent < count) : (parent += 1) {
            _ = try arena.upsertNode(parent + 1, parent, .{
                .position = .absolute,
                .width = 32,
                .height = 32,
                .pos_x = 1,
            }, "");
        }
        arena.computeLayout(32, 32);
        const order = arena.visualOrder();
        try std.testing.expectEqual(count, order.len);
        for (order, 1..) |idx, id| {
            try std.testing.expectEqual(id, arena.nodes[idx].id);
        }
        const leaf = arena.nodes[order[order.len - 1]];
        try std.testing.expectEqual(@as(f32, @floatFromInt(count)), leaf.target_rect[0]);
    }
}

test "visual order moves whole subtrees without changing logical layout or sibling order" {
    const arena = try std.testing.allocator.create(LayoutArena);
    defer std.testing.allocator.destroy(arena);
    arena.initInPlace();
    const root = try arena.upsertNode(1, 0, .{ .dir = .row, .width = 120, .height = 40 }, "");
    const a = try arena.upsertNode(2, 1, .{ .width = 20, .height = 40 }, "");
    const child = try arena.upsertNode(3, 2, .{ .width = 80, .height = 40 }, "");
    const b = try arena.upsertNode(4, 1, .{ .width = 20, .height = 40 }, "");
    const wrapper = try arena.upsertNode(5, 1, .{ .width = 20, .height = 40 }, "");
    const c = try arena.upsertNode(6, 5, .{ .width = 20, .height = 40 }, "");
    arena.computeLayout(120, 40);
    const logical = [_]u32{ root, a, child, b, wrapper, c };
    try std.testing.expectEqualSlices(u32, &logical, arena.visualOrder());
    try std.testing.expectEqual(@as(?u32, 6), arena.hitTest(45, 10));

    arena.orderSubtrees(&.{ 6, 4, 2 });
    try std.testing.expectEqualSlices(u32, &.{ root, wrapper, c, b, a, child }, arena.visualOrder());
    try std.testing.expectEqualSlices(u32, &logical, arena.order_buf[0..arena.order_len]);
    try std.testing.expectEqual(@as(?u32, 3), arena.hitTest(45, 10));
    try std.testing.expectEqual(b, arena.nodes[a].next_sibling);
    try std.testing.expectEqual(@as(f32, 20), arena.nodes[b].target_rect[0]);

    arena.orderSubtrees(&.{ 2, 4, 6 });
    try std.testing.expectEqualSlices(u32, &logical, arena.visualOrder());
    arena.orderSubtrees(&.{ 4, 2 });
    arena.computeLayout(120, 40);
    try std.testing.expectEqualSlices(u32, &logical, arena.visualOrder());
}

test "visual order rejects an entire invalid root list and restores logical hits" {
    const arena = try std.testing.allocator.create(LayoutArena);
    defer std.testing.allocator.destroy(arena);
    arena.initInPlace();
    const style: NodeStyle = .{ .dir = .stack, .width = 40, .height = 40 };
    const root = try arena.upsertNode(1, 0, style, "");
    const a = try arena.upsertNode(2, 1, style, "");
    const child = try arena.upsertNode(3, 2, style, "");
    const b = try arena.upsertNode(4, 1, style, "");
    arena.computeLayout(40, 40);
    const logical = [_]u32{ root, a, child, b };
    const oversized: [MAX_NODES + 1]u32 = @splat(4);
    const invalid = [_][]const u32{
        &.{ 4, 2, 99 },
        &.{ 4, 2, 0 },
        &.{ 4, 2, 4 },
        &.{ 4, 2, 3 },
        &.{ 4, 3, 2 },
        &.{ 4, 2, 1 },
        &oversized,
    };
    for (invalid) |ids| {
        arena.orderSubtrees(&.{ 4, 2 });
        try std.testing.expectEqual(@as(?u32, 3), arena.hitTest(10, 10));
        arena.orderSubtrees(ids);
        try std.testing.expect(!arena.has_visual_order);
        try std.testing.expectEqualSlices(u32, &logical, arena.visualOrder());
        try std.testing.expectEqual(@as(?u32, 4), arena.hitTest(10, 10));
    }
}

test "visual order rejects stale layout even when slots and preorder are unchanged" {
    const arena = try std.testing.allocator.create(LayoutArena);
    defer std.testing.allocator.destroy(arena);
    arena.initInPlace();
    const root = try arena.upsertNode(1, 0, .{}, "");
    const a = try arena.upsertNode(2, 1, .{}, "");
    const b = try arena.upsertNode(3, 1, .{}, "");
    const c = try arena.upsertNode(4, 1, .{}, "");
    const logical = [_]u32{ root, a, b, c };
    arena.computeLayout(40, 40);
    arena.orderSubtrees(&.{ 3, 2 });
    try std.testing.expect(arena.has_visual_order);

    _ = try arena.upsertNode(4, 3, .{}, "");
    arena.orderSubtrees(&.{ 3, 2 });
    try std.testing.expectEqualSlices(u32, &logical, arena.visualOrder());
    arena.computeLayout(40, 40);
    arena.orderSubtrees(&.{ 3, 2 });
    try std.testing.expectEqualSlices(u32, &.{ root, b, c, a }, arena.visualOrder());

    try std.testing.expect(arena.removeSubtree(4));
    arena.orderSubtrees(&.{ 3, 2 });
    try std.testing.expect(!arena.has_visual_order);
    try std.testing.expectEqual(c, try arena.upsertNode(5, 3, .{}, ""));
    arena.orderSubtrees(&.{ 3, 2 });
    try std.testing.expectEqualSlices(u32, &logical, arena.visualOrder());
    try std.testing.expect(arena.removeSubtree(1));
    arena.orderSubtrees(&.{ 3, 2 });
    try std.testing.expect(!arena.has_visual_order);
}

test "visual order checks cached indices and subtree spans before rotating" {
    const arena = try std.testing.allocator.create(LayoutArena);
    defer std.testing.allocator.destroy(arena);
    arena.initInPlace();
    const root = try arena.upsertNode(1, 0, .{}, "");
    const a = try arena.upsertNode(2, 1, .{}, "");
    const child = try arena.upsertNode(3, 2, .{}, "");
    const b = try arena.upsertNode(4, 1, .{}, "");
    arena.computeLayout(40, 40);
    for ([_]u32{ INVALID_INDEX, a, MAX_NODES - 1 }) |bad| {
        arena.order_buf[2] = bad;
        arena.orderSubtrees(&.{ 4, 2 });
        try std.testing.expect(!arena.has_visual_order);
    }
    arena.order_buf[2] = b;
    arena.order_buf[3] = child;
    arena.orderSubtrees(&.{ 4, 2 });
    try std.testing.expect(!arena.has_visual_order);

    _ = arena.buildPaintOrder();
    arena.nodes[child].parent_idx = INVALID_INDEX;
    arena.orderSubtrees(&.{ 4, 2 });
    try std.testing.expectEqualSlices(u32, &.{ root, a, child, b }, arena.visualOrder());
    arena.order_len = MAX_NODES + 1;
    arena.orderSubtrees(&.{ 4, 2 });
    try std.testing.expectEqual(0, arena.visualOrder().len);
}

test "fractional intersections never round past the clip edge" {
    const visible = intersectRect(.{ 8.4, 8.4, 60, 60 }, .{ 0, 0, 40.7, 40.7 });
    try std.testing.expect(containsPoint(visible, 40.69, 40.69));
    try std.testing.expect(!containsPoint(visible, 40.7, 10));
    try std.testing.expect(!containsPoint(visible, 10, 40.7));
}

test "presented hit rectangles intersect nested moving clips and exclude far edges" {
    const arena = try std.testing.allocator.create(LayoutArena);
    defer std.testing.allocator.destroy(arena);
    arena.initInPlace();
    _ = try arena.upsertNode(1, 0, .{ .width = 40, .height = 80, .clip_children = true }, "");
    const inner = try arena.upsertNode(2, 1, .{ .width = 60, .height = 30, .clip_children = true }, "");
    const button = try arena.upsertNode(3, 2, .{ .width = 60, .height = 50, .position = .absolute, .pos_x = 30 }, "");
    arena.computeLayout(100, 80);
    arena.nodes[inner].anim_y.snap(10);
    try std.testing.expectEqual([4]f32{ 30, 10, 10, 30 }, arena.presentedHitRect(button));
    try std.testing.expectEqual(@as(?u32, 3), arena.hitTest(30, 10));
    try std.testing.expectEqual(@as(?u32, null), arena.hitTest(40, 10));
    try std.testing.expectEqual(@as(?u32, 1), arena.hitTest(30, 40));
    arena.nodes[inner].anim_x.snap(40);
    try std.testing.expectEqual(@as(f32, 0), arena.presentedHitRect(button)[2]);
    try std.testing.expectEqual(@as(?u32, 1), arena.hitTest(35, 10));
}

test "layout bounds reject out-of-range styles without corrupting state and keep cumulative arithmetic finite" {
    const gpa = std.testing.allocator;
    const arena = try gpa.create(LayoutArena);
    defer gpa.destroy(arena);
    arena.reset();

    // Valid root and child at supported boundary limits.
    _ = try arena.upsertNode(1, ROOT_PARENT_ID, .{ .width = 800, .height = 600, .dir = .column, .gap = 8 }, "root");
    _ = try arena.upsertNode(2, 1, .{ .width = MAX_DIMENSION, .height = MAX_DIMENSION }, "max-child");

    // Out-of-range styles must return error.InvalidStyle and preserve existing arena state.
    const bad_styles = [_]NodeStyle{
        .{ .width = MAX_DIMENSION + 1.0, .height = 10 },
        .{ .width = 10, .height = std.math.inf(f32) },
        .{ .pos_x = MAX_COORD + 1.0, .width = 10, .height = 10 },
        .{ .pos_y = -MAX_COORD - 1.0, .width = 10, .height = 10 },
        .{ .padding = MAX_STYLE_METRIC + 1.0, .width = 10, .height = 10 },
        .{ .gap = MAX_STYLE_METRIC + 1.0, .width = 10, .height = 10 },
        .{ .radius = MAX_STYLE_METRIC + 1.0, .width = 10, .height = 10 },
        .{ .border_width = MAX_STYLE_METRIC + 1.0, .width = 10, .height = 10 },
        .{ .shadow_blur = MAX_STYLE_METRIC + 1.0, .width = 10, .height = 10 },
        .{ .shadow_offset_y = -MAX_STYLE_METRIC - 1.0, .width = 10, .height = 10 },
    };
    for (bad_styles) |bs| {
        try std.testing.expectError(error.InvalidStyle, arena.upsertNode(2, 1, bs, "bad"));
        try std.testing.expectError(error.InvalidStyle, arena.upsertNode(99, 1, bs, "bad-new"));
    }
    try std.testing.expectEqual(@as(u32, 2), arena.node_count);
    try std.testing.expectEqual(@as(?u32, null), arena.findIndexById(99));

    // Add many max-dimension siblings so cumulative sum exceeds MAX_LAYOUT_COORD; layout stays finite and clamped.
    var id: u32 = 3;
    while (id <= 25) : (id += 1) {
        _ = try arena.upsertNode(id, 1, .{ .width = MAX_DIMENSION, .height = MAX_DIMENSION }, "big");
    }
    arena.computeLayout(800, 600);
    for (arena.order_buf[0..arena.order_len]) |idx| {
        const r = arena.nodes[idx].target_rect;
        for (r) |v| try std.testing.expect(std.math.isFinite(v));
        try std.testing.expect(r[2] <= MAX_LAYOUT_COORD and r[3] <= MAX_LAYOUT_COORD);
    }
}

test "LayoutArena.initInPlace works on a bounded 512KB stack thread" {
    const StackRunner = struct {
        fn runWorkerOnBoundedStack(comptime Worker: type, worker: *Worker, stack_size: usize) !void {
            const builtin = @import("builtin");
            if (builtin.single_threaded) return error.SkipZigTest;
            if (builtin.os.tag == .windows) {
                const Win32 = struct {
                    const HANDLE = *anyopaque;
                    const DWORD = u32;
                    const BOOL = i32;
                    const STACK_SIZE_PARAM_IS_A_RESERVATION: DWORD = 0x00010000;
                    const INFINITE: DWORD = 0xFFFFFFFF;
                    const WAIT_OBJECT_0: DWORD = 0;

                    extern "kernel32" fn CreateThread(
                        lpThreadAttributes: ?*anyopaque,
                        dwStackSize: usize,
                        lpStartAddress: *const fn (?*anyopaque) callconv(.winapi) DWORD,
                        lpParameter: ?*anyopaque,
                        dwCreationFlags: DWORD,
                        lpThreadId: ?*DWORD,
                    ) callconv(.winapi) ?HANDLE;

                    extern "kernel32" fn WaitForSingleObject(
                        hHandle: HANDLE,
                        dwMilliseconds: DWORD,
                    ) callconv(.winapi) DWORD;

                    extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) BOOL;

                    fn entry(raw: ?*anyopaque) callconv(.winapi) DWORD {
                        const ctx: *Worker = @ptrCast(@alignCast(raw.?));
                        ctx.run();
                        return 0;
                    }
                };

                const handle = Win32.CreateThread(
                    null,
                    stack_size,
                    Win32.entry,
                    @ptrCast(worker),
                    Win32.STACK_SIZE_PARAM_IS_A_RESERVATION,
                    null,
                ) orelse return error.Win32CreateThreadFailed;
                defer _ = Win32.CloseHandle(handle);

                if (Win32.WaitForSingleObject(handle, Win32.INFINITE) != Win32.WAIT_OBJECT_0) {
                    return error.Win32WaitFailed;
                }
            } else {
                const thread = try std.Thread.spawn(.{ .stack_size = stack_size }, Worker.run, .{worker});
                thread.join();
            }
        }
    };
    const stack_budget: usize = 512 * 1024;
    try std.testing.expect(@sizeOf(LayoutArena) > stack_budget);

    const Worker = struct {
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            self.runInner() catch |e| {
                self.err = e;
            };
        }

        fn runInner(_: *@This()) !void {
            const alloc = std.testing.allocator;
            const arena = try alloc.create(LayoutArena);
            defer alloc.destroy(arena);
            arena.initInPlace();
            try std.testing.expectEqual(@as(u32, 0), arena.node_count);
            try std.testing.expectEqual(INVALID_INDEX, arena.root_idx);
            const idx = try arena.upsertNode(1, ROOT_PARENT_ID, .{ .width = 320, .height = 240 }, "root");
            try std.testing.expectEqual(idx, arena.root_idx);
            arena.computeLayout(320, 240);
            try std.testing.expectEqual(@as(u32, 1), arena.order_len);
        }
    };

    var worker: Worker = .{};
    try StackRunner.runWorkerOnBoundedStack(Worker, &worker, stack_budget);
    if (worker.err) |e| return e;
}

test "LayoutArena uses native MeasureTextFn for wrapped Tier 1 card height and falls back safely on error" {
    const alloc = std.testing.allocator;
    const arena = try alloc.create(LayoutArena);
    defer alloc.destroy(arena);
    arena.initInPlace();

    const MockState = struct {
        calls: u32 = 0,
        fail: bool = false,
        return_nan: bool = false,
    };
    const mockMeasure = struct {
        fn cb(
            user_data: ?*anyopaque,
            text_ptr: [*]const u8,
            text_len: u32,
            max_width_pt: f32,
            font_size_pt: f32,
            weight: u8,
            out_width_pt: *f32,
            out_height_pt: *f32,
        ) callconv(.c) i32 {
            _ = text_ptr;
            const st: *MockState = @ptrCast(@alignCast(user_data.?));
            st.calls += 1;
            if (st.fail) return -1;
            if (st.return_nan) {
                out_width_pt.* = std.math.nan(f32);
                out_height_pt.* = 40.0;
                return 0;
            }
            const char_w = font_size_pt * (if (weight >= 2) @as(f32, 0.85) else @as(f32, 0.75));
            const raw_w = @as(f32, @floatFromInt(text_len)) * char_w;
            const lines: f32 = if (max_width_pt > 0.0) @max(1.0, @ceil(raw_w / max_width_pt)) else 1.0;
            out_width_pt.* = if (max_width_pt > 0.0) @min(raw_w, max_width_pt) else raw_w;
            out_height_pt.* = @ceil(lines * font_size_pt * 1.45);
            return 0;
        }
    }.cb;

    _ = try arena.upsertNode(1, ROOT_PARENT_ID, .{ .dir = .column, .padding = 16.0, .gap = 8.0, .fill_w = true, .fill_h = true }, "root");
    const card_idx = try arena.upsertNode(2, 1, .{ .dir = .column, .padding = 12.0, .gap = 6.0, .fill_w = true }, "card");
    const body_idx = try arena.upsertNode(3, 2, .{
        .role = .text,
        .fill_w = true,
        .font_size = 15.0,
        .font_weight = 2,
        .wrap_text = true,
    }, "Multi-line Tier 1 card copy that wraps differently in SF Pro");

    arena.computeLayout(320.0, 800.0);
    const default_body_h = arena.nodes[body_idx].target_rect[3];
    const default_card_h = arena.nodes[card_idx].target_rect[3];
    try std.testing.expect(default_body_h > 20.0);
    try std.testing.expectApproxEqAbs(default_body_h + 24.0, default_card_h, 0.01);

    var mock: MockState = .{};
    arena.setTextMeasurer(mockMeasure, &mock);
    arena.computeLayout(320.0, 800.0);
    const native_compact_h = arena.nodes[body_idx].target_rect[3];
    const native_card_h = arena.nodes[card_idx].target_rect[3];
    try std.testing.expect(mock.calls == 1);
    try std.testing.expect(native_compact_h > default_body_h);
    try std.testing.expectApproxEqAbs(native_compact_h + 24.0, native_card_h, 0.01);

    arena.computeLayout(768.0, 1024.0);
    const native_tablet_h = arena.nodes[body_idx].target_rect[3];
    try std.testing.expect(native_tablet_h < native_compact_h);

    mock.fail = true;
    arena.computeLayout(320.0, 800.0);
    try std.testing.expectApproxEqAbs(default_body_h, arena.nodes[body_idx].target_rect[3], 0.01);

    mock.fail = false;
    mock.return_nan = true;
    arena.computeLayout(320.0, 800.0);
    try std.testing.expectApproxEqAbs(default_body_h, arena.nodes[body_idx].target_rect[3], 0.01);

    const calls_before_clear = mock.calls;
    arena.setTextMeasurer(null, null);
    arena.computeLayout(320.0, 800.0);
    try std.testing.expectEqual(calls_before_clear, mock.calls);
    try std.testing.expectApproxEqAbs(default_body_h, arena.nodes[body_idx].target_rect[3], 0.01);
}

test "LayoutArena matches placement width precedence for wrapped text and initializes text_measurer on reset" {
    const alloc = std.testing.allocator;
    const arena = try alloc.create(LayoutArena);
    defer alloc.destroy(arena);
    // Simulate freshly allocated undefined storage initialized via reset().
    @memset(std.mem.asBytes(arena), 0xAA);
    arena.reset();
    try std.testing.expect(arena.text_measurer.callback == null);

    // Leaf with explicit width=300 AND fill_w=true inside a 100pt container must measure at 100pt.
    _ = try arena.upsertNode(1, ROOT_PARENT_ID, .{ .dir = .column, .width = 100.0, .height = 400.0 }, "root");
    const leaf_idx = try arena.upsertNode(2, 1, .{
        .role = .text,
        .width = 300.0,
        .fill_w = true,
        .font_size = 10.0,
        .wrap_text = true,
    }, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
    arena.computeLayout(100.0, 400.0);
    const expected_100 = measureTextDefault("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", 100.0, 10.0, 0);
    try std.testing.expectApproxEqAbs(@as(f32, 100.0), arena.nodes[leaf_idx].target_rect[2], 0.01);
    try std.testing.expectApproxEqAbs(expected_100.height_pt, arena.nodes[leaf_idx].target_rect[3], 0.01);

    // Zero remaining width (padding*2 >= avail_w) with wrap_text=true must still wrap, not disable wrapping.
    const tight_idx = try arena.upsertNode(3, 1, .{
        .role = .text,
        .fill_w = true,
        .padding = 60.0,
        .font_size = 10.0,
        .wrap_text = true,
    }, "ABCDE");
    arena.computeLayout(100.0, 400.0);
    const single_line_h = measureTextDefault("ABCDE", 0.0, 10.0, 0).height_pt;
    try std.testing.expect(arena.nodes[tight_idx].target_rect[3] - 120.0 > single_line_h);
}

test "deep pending siblings retain depth, paint order and hit targets" {
    const arena = try std.testing.allocator.create(LayoutArena);
    defer std.testing.allocator.destroy(arena);
    arena.reset();
    for (1..258) |i| {
        _ = try arena.upsertNode(@intCast(i), @intCast(i - 1), .{ .position = .absolute, .width = 32, .height = 32 }, "");
    }
    const first = try arena.upsertNode(258, 257, .{ .position = .absolute, .width = 10, .height = 10, .pos_x = 2 }, "");
    const second = try arena.upsertNode(259, 257, .{ .position = .absolute, .width = 10, .height = 10, .pos_x = 18 }, "");
    const child = try arena.upsertNode(260, 258, .{ .position = .absolute, .width = 5, .height = 5, .pos_x = 1 }, "");
    arena.computeLayout(32, 32);
    try std.testing.expectEqualSlices(u32, &.{ first, child, second }, arena.visualOrder()[257..]);
    try std.testing.expectEqual(@as(?u32, 260), arena.hitTest(4, 2));
    try std.testing.expectEqual(@as(?u32, 259), arena.hitTest(20, 2));
}
