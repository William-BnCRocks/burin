const std = @import("std");
const assert = std.debug.assert;
const layout = @import("layout.zig");
const dom_patch = @import("etch_dom_patch.zig");
const event_inbox = @import("event_inbox.zig");

pub const A11ySnapshotNode = struct {
    id: u32 = 0,
    parent_id: u32 = 0,
    node_incarnation: u64 = 0,
    role: layout.Role = .container,
    focusable: bool = false,
    checked: bool = false,
    toggled: bool = false,
    rect: [4]f32 = .{ 0, 0, 0, 0 },
    label: [64]u8 = @splat(0),
    label_len: u8 = 0,

    pub fn labelSlice(self: *const A11ySnapshotNode) []const u8 {
        return self.label[0..self.label_len];
    }

    pub fn eql(self: *const A11ySnapshotNode, other: *const A11ySnapshotNode) bool {
        if (self.id != other.id or self.parent_id != other.parent_id or self.role != other.role or
            self.focusable != other.focusable or self.checked != other.checked or
            self.toggled != other.toggled or self.label_len != other.label_len)
        {
            return false;
        }
        if (!std.mem.eql(u8, self.label[0..self.label_len], other.label[0..other.label_len])) return false;
        for (self.rect, other.rect) |a, b| {
            if (@abs(a - b) > 0.25) return false;
        }
        return true;
    }
};

pub const A11yDiffSummary = struct {
    added: u32 = 0,
    updated: u32 = 0,
    removed: u32 = 0,
};

/// Static-capacity accessibility tree snapshot and incremental diff engine
/// for platform bridges (NSAccessibility, Windows UIA, Linux AT-SPI, Web ARIA DOM mirror).
pub const A11ySnapshot = struct {
    nodes: [layout.MAX_NODES]A11ySnapshotNode = @splat(.{}),
    count: u32 = 0,
    // Preserve tree order for keyboard traversal and the accessibility mirror.
    visual_indices: [layout.MAX_NODES]u16 = @splat(0),
    has_visual_order: bool = false,

    /// Initializes a caller-allocated (possibly undefined) A11ySnapshot in place
    /// without materializing the full snapshot array on the stack.
    pub fn initInPlace(self: *A11ySnapshot) void {
        for (&self.nodes) |*n| n.* = .{};
        self.reset();
    }

    pub fn reset(self: *A11ySnapshot) void {
        self.count = 0;
        self.has_visual_order = false;
    }

    pub fn visualNode(self: *const A11ySnapshot, pos: u32) *const A11ySnapshotNode {
        assert(pos < self.count);
        return &self.nodes[if (self.has_visual_order) self.visual_indices[pos] else pos];
    }

    pub fn capture(self: *A11ySnapshot, arena: *const layout.LayoutArena) void {
        self.reset();
        var indices: [layout.MAX_NODES]u16 = undefined;
        const order = arena.order_buf[0..arena.order_len];
        for (order) |idx| {
            const n = &arena.nodes[idx];
            if (!n.alive) continue;
            const parent_id: u32 = if (n.parent_idx != layout.INVALID_INDEX and arena.nodes[n.parent_idx].alive)
                arena.nodes[n.parent_idx].id
            else
                0;
            var sn: A11ySnapshotNode = .{
                .id = n.id,
                .parent_id = parent_id,
                .node_incarnation = n.incarnation,
                .role = n.style.role,
                .focusable = n.style.focusable,
                .checked = n.style.checked,
                .toggled = n.style.toggled or n.style.checked,
                .rect = n.presentedRect(),
                .label_len = @intCast(@min(@as(usize, n.label_len), 64)),
            };
            const copy_len: usize = sn.label_len;
            @memcpy(sn.label[0..copy_len], n.label[0..copy_len]);
            if (arena.has_visual_order) indices[idx] = @intCast(self.count);
            self.nodes[self.count] = sn;
            self.count += 1;
        }
        if (arena.has_visual_order) {
            var pos: u32 = 0;
            for (arena.visualOrder()) |idx| {
                if (!arena.nodes[idx].alive) continue;
                self.visual_indices[pos] = indices[idx];
                pos += 1;
            }
            assert(pos == self.count);
            self.has_visual_order = true;
        }
    }

    pub fn findById(self: *const A11ySnapshot, id: u32) ?*const A11ySnapshotNode {
        var i: u32 = 0;
        while (i < self.count) : (i += 1) {
            if (self.nodes[i].id == id) return &self.nodes[i];
        }
        return null;
    }

    pub fn diff(prev: *const A11ySnapshot, curr: *const A11ySnapshot) A11yDiffSummary {
        var out: A11yDiffSummary = .{};
        var i: u32 = 0;
        while (i < curr.count) : (i += 1) {
            const cn = &curr.nodes[i];
            if (prev.findById(cn.id)) |pn| {
                if (!pn.eql(cn)) out.updated += 1;
            } else {
                out.added += 1;
            }
        }
        i = 0;
        while (i < prev.count) : (i += 1) {
            if (curr.findById(prev.nodes[i].id) == null) out.removed += 1;
        }
        return out;
    }

    fn enclosingContainerId(self: *const A11ySnapshot, start_node: *const A11ySnapshotNode) u32 {
        var pid = start_node.parent_id;
        var depth: u32 = 0;
        while (pid != 0 and depth < layout.MAX_DEPTH) : (depth += 1) {
            const p = self.findById(pid) orelse return 0;
            if (p.role == .nav or p.role == .tablist) return p.id;
            pid = p.parent_id;
        }
        return 0;
    }

    fn writeMirrorLeafOrGroup(
        n: *const A11ySnapshotNode,
        focused_id: u32,
        hrefs_opt: ?*const dom_patch.NodeHrefTable,
        origin_x: f32,
        origin_y: f32,
        writer: anytype,
    ) !void {
        const r = [4]f32{ n.rect[0] - origin_x, n.rect[1] - origin_y, n.rect[2], n.rect[3] };
        const tabindex: i32 = if (n.focusable) 0 else -1;
        const focused_attr = if (n.id == focused_id and focused_id != 0) " data-focused=\"true\"" else "";
        const lbl = n.labelSlice();

        switch (n.role) {
            .button => {
                const pressed_attr = if (n.checked)
                    " aria-pressed=\"true\""
                else if (n.toggled)
                    " aria-pressed=\"false\""
                else
                    "";
                try writer.print(
                    "<button type=\"button\" data-node-id=\"{d}\"{s} tabindex=\"{d}\"{s} style=\"position:absolute;left:{d:.0}px;top:{d:.0}px;width:{d:.0}px;height:{d:.0}px\">",
                    .{ n.id, pressed_attr, tabindex, focused_attr, r[0], r[1], r[2], r[3] },
                );
                try writeHtmlEscaped(writer, lbl);
                try writer.writeAll("</button>");
            },
            .tablist => {
                try writer.print(
                    "<div role=\"tablist\" data-node-id=\"{d}\" tabindex=\"{d}\"{s} style=\"position:absolute;left:{d:.0}px;top:{d:.0}px;width:{d:.0}px;height:{d:.0}px\">",
                    .{ n.id, tabindex, focused_attr, r[0], r[1], r[2], r[3] },
                );
                try writeHtmlEscaped(writer, lbl);
                try writer.writeAll("</div>");
            },
            .tab => {
                const selected_str = if (n.checked) "true" else "false";
                try writer.print(
                    "<button type=\"button\" role=\"tab\" aria-selected=\"{s}\" data-node-id=\"{d}\" tabindex=\"{d}\"{s} style=\"position:absolute;left:{d:.0}px;top:{d:.0}px;width:{d:.0}px;height:{d:.0}px\">",
                    .{ selected_str, n.id, tabindex, focused_attr, r[0], r[1], r[2], r[3] },
                );
                try writeHtmlEscaped(writer, lbl);
                try writer.writeAll("</button>");
            },
            .switch_ctrl => {
                const checked_str = if (n.checked) "true" else "false";
                try writer.print(
                    "<div role=\"switch\" aria-checked=\"{s}\" data-node-id=\"{d}\" tabindex=\"{d}\"{s} style=\"position:absolute;left:{d:.0}px;top:{d:.0}px;width:{d:.0}px;height:{d:.0}px\">",
                    .{ checked_str, n.id, tabindex, focused_attr, r[0], r[1], r[2], r[3] },
                );
                try writeHtmlEscaped(writer, lbl);
                try writer.writeAll("</div>");
            },
            .text => {
                if (n.focusable) {
                    try writer.print(
                        "<input type=\"text\" data-node-id=\"{d}\" tabindex=\"{d}\"{s} aria-label=\"",
                        .{ n.id, tabindex, focused_attr },
                    );
                    try writeHtmlEscaped(writer, lbl);
                    try writer.print(
                        "\" style=\"position:absolute;left:{d:.0}px;top:{d:.0}px;width:{d:.0}px;height:{d:.0}px\"/>",
                        .{ r[0], r[1], r[2], r[3] },
                    );
                } else {
                    try writer.print(
                        "<div role=\"note\" data-node-id=\"{d}\" tabindex=\"{d}\"{s} style=\"position:absolute;left:{d:.0}px;top:{d:.0}px;width:{d:.0}px;height:{d:.0}px\">",
                        .{ n.id, tabindex, focused_attr, r[0], r[1], r[2], r[3] },
                    );
                    try writeHtmlEscaped(writer, lbl);
                    try writer.writeAll("</div>");
                }
            },
            .input => {
                try writer.print(
                    "<input type=\"text\" role=\"textbox\" data-node-id=\"{d}\" tabindex=\"{d}\"{s} aria-label=\"",
                    .{ n.id, tabindex, focused_attr },
                );
                try writeHtmlEscaped(writer, lbl);
                try writer.print(
                    "\" style=\"position:absolute;left:{d:.0}px;top:{d:.0}px;width:{d:.0}px;height:{d:.0}px\"/>",
                    .{ r[0], r[1], r[2], r[3] },
                );
            },
            .link => {
                try writer.print(
                    "<a role=\"link\" data-node-id=\"{d}\" tabindex=\"{d}\"{s}",
                    .{ n.id, tabindex, focused_attr },
                );
                if (hrefs_opt) |ht| {
                    if (ht.get(n.id)) |href| {
                        try writer.writeAll(" href=\"");
                        try writeHtmlEscaped(writer, href);
                        try writer.writeByte('"');
                    }
                }
                try writer.print(
                    " style=\"position:absolute;left:{d:.0}px;top:{d:.0}px;width:{d:.0}px;height:{d:.0}px\">",
                    .{ r[0], r[1], r[2], r[3] },
                );
                try writeHtmlEscaped(writer, lbl);
                try writer.writeAll("</a>");
            },
            .heading => {
                try writer.print(
                    "<h2 role=\"heading\" aria-level=\"2\" data-node-id=\"{d}\" tabindex=\"{d}\"{s} style=\"position:absolute;left:{d:.0}px;top:{d:.0}px;width:{d:.0}px;height:{d:.0}px\">",
                    .{ n.id, tabindex, focused_attr, r[0], r[1], r[2], r[3] },
                );
                try writeHtmlEscaped(writer, lbl);
                try writer.writeAll("</h2>");
            },
            else => {
                try writer.print(
                    "<div role=\"group\" data-node-id=\"{d}\" tabindex=\"{d}\"{s} style=\"position:absolute;left:{d:.0}px;top:{d:.0}px;width:{d:.0}px;height:{d:.0}px\">",
                    .{ n.id, tabindex, focused_attr, r[0], r[1], r[2], r[3] },
                );
                try writeHtmlEscaped(writer, lbl);
                try writer.writeAll("</div>");
            },
        }
    }

    /// Writes a hidden, screen-reader and keyboard-focusable ARIA DOM mirror (`<div class="burin-aria-mirror">`)
    /// with positioned `<button>`, `<input>`, and `role="..."` elements matching the canvas geometry.
    pub fn writeAriaDomMirrorHtml(self: *const A11ySnapshot, focused_id: u32, writer: anytype) !void {
        return self.writeAriaDomMirrorHtmlWithHrefs(focused_id, null, writer);
    }

    fn writeContainerOpenTag(
        n: *const A11ySnapshotNode,
        focused_id: u32,
        origin_x: f32,
        origin_y: f32,
        writer: anytype,
    ) !void {
        const r = [4]f32{ n.rect[0] - origin_x, n.rect[1] - origin_y, n.rect[2], n.rect[3] };
        const tabindex: i32 = if (n.focusable) 0 else -1;
        const focused_attr = if (n.id == focused_id and focused_id != 0) " data-focused=\"true\"" else "";
        const lbl = n.labelSlice();
        if (n.role == .tablist) {
            try writer.print(
                "<div role=\"tablist\" data-node-id=\"{d}\" tabindex=\"{d}\"{s} aria-label=\"",
                .{ n.id, tabindex, focused_attr },
            );
        } else {
            try writer.print(
                "<nav role=\"navigation\" data-node-id=\"{d}\" tabindex=\"{d}\"{s} aria-label=\"",
                .{ n.id, tabindex, focused_attr },
            );
        }
        try writeHtmlEscaped(writer, lbl);
        try writer.print(
            "\" style=\"position:absolute;left:{d:.0}px;top:{d:.0}px;width:{d:.0}px;height:{d:.0}px\">",
            .{ r[0], r[1], r[2], r[3] },
        );
    }

    pub fn writeAriaDomMirrorHtmlWithHrefs(
        self: *const A11ySnapshot,
        focused_id: u32,
        hrefs_opt: ?*const dom_patch.NodeHrefTable,
        writer: anytype,
    ) !void {
        var enclosing_container_ids: [layout.MAX_NODES]u32 = @splat(0);
        var k: u32 = 0;
        while (k < self.count) : (k += 1) {
            enclosing_container_ids[k] = self.enclosingContainerId(&self.nodes[k]);
        }

        const ContainerFrame = struct {
            container_idx: u32 = 0,
            child_cursor: u32 = 0,
        };
        var container_stack: [layout.MAX_DEPTH]ContainerFrame = @splat(.{});

        try writer.writeAll("<div class=\"burin-aria-mirror\" role=\"region\" aria-label=\"Application Canvas\" style=\"position:absolute;width:1px;height:1px;overflow:hidden;clip-path:inset(50%);white-space:nowrap\">");
        var i: u32 = 0;
        while (i < self.count) : (i += 1) {
            const n = &self.nodes[i];
            if (!n.focusable and n.label_len == 0 and n.role == .container) continue;
            if (enclosing_container_ids[i] != 0) continue;
            if (n.role == .nav or n.role == .tablist) {
                try writeContainerOpenTag(n, focused_id, 0.0, 0.0, writer);
                var stack_len: usize = 1;
                container_stack[0] = .{ .container_idx = i, .child_cursor = 0 };
                while (stack_len > 0) {
                    const top = &container_stack[stack_len - 1];
                    const container_node = &self.nodes[top.container_idx];
                    var pushed_child_container = false;
                    while (top.child_cursor < self.count) {
                        const j = top.child_cursor;
                        top.child_cursor += 1;
                        if (enclosing_container_ids[j] != container_node.id) continue;
                        const child = &self.nodes[j];
                        if (!child.focusable and child.label_len == 0 and child.role == .container) continue;
                        if ((child.role == .nav or child.role == .tablist) and stack_len < layout.MAX_DEPTH) {
                            try writeContainerOpenTag(child, focused_id, container_node.rect[0], container_node.rect[1], writer);
                            container_stack[stack_len] = .{ .container_idx = j, .child_cursor = 0 };
                            stack_len += 1;
                            pushed_child_container = true;
                            break;
                        } else {
                            try writeMirrorLeafOrGroup(child, focused_id, hrefs_opt, container_node.rect[0], container_node.rect[1], writer);
                        }
                    }
                    if (!pushed_child_container) {
                        if (container_node.role == .tablist) {
                            try writer.writeAll("</div>");
                        } else {
                            try writer.writeAll("</nav>");
                        }
                        stack_len -= 1;
                    }
                }
            } else {
                try writeMirrorLeafOrGroup(n, focused_id, hrefs_opt, 0.0, 0.0, writer);
            }
        }
        try writer.writeAll("</div>");
    }
};

fn writeHtmlEscaped(writer: anytype, s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '&' => try writer.writeAll("&amp;"),
            '<' => try writer.writeAll("&lt;"),
            '>' => try writer.writeAll("&gt;"),
            '"' => try writer.writeAll("&quot;"),
            '\'' => try writer.writeAll("&#39;"),
            else => try writer.writeByte(c),
        }
    }
}

test "a11y snapshot detects added, updated, and removed nodes cleanly and emits ARIA DOM mirror HTML" {
    const gpa = std.testing.allocator;
    const arena = try gpa.create(layout.LayoutArena);
    defer gpa.destroy(arena);
    arena.* = .{};

    const s1 = try gpa.create(A11ySnapshot);
    defer gpa.destroy(s1);
    const s2 = try gpa.create(A11ySnapshot);
    defer gpa.destroy(s2);

    _ = try arena.upsertNode(1, 0, .{ .fill_w = true, .fill_h = true }, "root");
    _ = try arena.upsertNode(2, 1, .{ .width = 80, .height = 30, .focusable = true, .role = .button }, "ok");
    arena.computeLayout(400, 300);
    s1.capture(arena);

    _ = try arena.upsertNode(2, 1, .{ .width = 80, .height = 30, .focusable = true, .checked = true, .role = .button }, "ok");
    _ = try arena.upsertNode(3, 1, .{ .width = 80, .height = 30, .focusable = true, .role = .text }, "search");
    arena.computeLayout(400, 300);
    s2.capture(arena);

    const d = A11ySnapshot.diff(s1, s2);
    try std.testing.expectEqual(@as(u32, 1), d.added);
    try std.testing.expectEqual(@as(u32, 1), d.updated);
    try std.testing.expectEqual(@as(u32, 0), d.removed);

    var html_buf: [2048]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&html_buf);
    try s2.writeAriaDomMirrorHtml(2, &fbs);
    const html = fbs.buffered();
    try std.testing.expect(std.mem.indexOf(u8, html, "<button type=\"button\" data-node-id=\"2\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<input type=\"text\" data-node-id=\"3\"") != null);

    // 47-byte label (> 32 bytes) must capture without truncation or panic.
    const long_lbl = "https://example.com/telemetry/live-stream-47byt";
    _ = try arena.upsertNode(4, 1, .{ .width = 160, .height = 30, .focusable = true, .role = .input }, long_lbl);
    arena.computeLayout(400, 300);
    s2.capture(arena);
    const n4 = s2.findById(4) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(long_lbl, n4.labelSlice());
}

test "a11y ARIA DOM mirror preserves input, link, heading, and nested navigation roles" {
    const gpa = std.testing.allocator;
    const arena = try gpa.create(layout.LayoutArena);
    defer gpa.destroy(arena);
    arena.* = .{};

    const snap = try gpa.create(A11ySnapshot);
    defer gpa.destroy(snap);

    _ = try arena.upsertNode(1, 0, .{ .fill_w = true, .fill_h = true }, "root");
    _ = try arena.upsertNode(2, 1, .{ .width = 180, .height = 36, .role = .nav }, "Main Nav");
    _ = try arena.upsertNode(3, 1, .{ .width = 180, .height = 28, .role = .heading }, "Settings");
    _ = try arena.upsertNode(4, 1, .{ .width = 180, .height = 32, .focusable = true, .role = .input }, "Search");
    _ = try arena.upsertNode(5, 2, .{ .width = 120, .height = 20, .focusable = true, .role = .link }, "Docs");
    arena.computeLayout(400, 300);
    snap.capture(arena);

    var html_buf: [2048]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&html_buf);
    try snap.writeAriaDomMirrorHtml(4, &fbs);
    const html = fbs.buffered();
    const nav_open = std.mem.indexOf(u8, html, "<nav role=\"navigation\"") orelse return error.TestUnexpectedResult;
    const link_pos = std.mem.indexOf(u8, html, "<a role=\"link\" data-node-id=\"5\"") orelse return error.TestUnexpectedResult;
    const nav_close = std.mem.indexOf(u8, html, "</nav>") orelse return error.TestUnexpectedResult;
    try std.testing.expect(nav_open < link_pos and link_pos < nav_close);
    try std.testing.expect(std.mem.indexOf(u8, html, "href=\"#\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<h2 role=\"heading\" aria-level=\"2\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<input type=\"text\" role=\"textbox\"") != null);
}

test "nested nav children use relative coordinates inside enclosing nav landmark" {
    const gpa = std.testing.allocator;
    const arena = try gpa.create(layout.LayoutArena);
    defer gpa.destroy(arena);
    arena.* = .{};

    const snap = try gpa.create(A11ySnapshot);
    defer gpa.destroy(snap);

    _ = try arena.upsertNode(1, 0, .{ .fill_w = true, .fill_h = true }, "root");
    _ = try arena.upsertNode(2, 1, .{ .position = .absolute, .pos_x = 20, .pos_y = 10, .width = 200, .height = 100, .role = .nav }, "Main Nav");
    _ = try arena.upsertNode(3, 2, .{ .position = .absolute, .pos_x = 20, .pos_y = 50, .width = 80, .height = 24, .focusable = true, .role = .link }, "Docs");
    arena.computeLayout(400, 300);
    snap.capture(arena);

    var html_buf: [2048]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&html_buf);
    try snap.writeAriaDomMirrorHtml(0, &fbs);
    const html = fbs.buffered();
    // Nav is at (20, 10) and link is at absolute (40, 60), so inside <nav> the link must be at left:20px;top:50px.
    try std.testing.expect(std.mem.indexOf(u8, html, "<nav role=\"navigation\" data-node-id=\"2\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "left:20px;top:10px") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<a role=\"link\" data-node-id=\"3\" tabindex=\"0\" style=\"position:absolute;left:20px;top:50px;width:80px;height:24px\">Docs</a>") != null);
}

test "nested inner nav inside outer nav preserves traversal order and relative coordinates" {
    const gpa = std.testing.allocator;
    const arena = try gpa.create(layout.LayoutArena);
    defer gpa.destroy(arena);
    arena.* = .{};

    const snap = try gpa.create(A11ySnapshot);
    defer gpa.destroy(snap);

    _ = try arena.upsertNode(1, 0, .{ .fill_w = true, .fill_h = true }, "root");
    _ = try arena.upsertNode(2, 1, .{ .position = .absolute, .pos_x = 10, .pos_y = 20, .width = 300, .height = 120, .role = .nav }, "Outer Nav");
    _ = try arena.upsertNode(3, 2, .{ .position = .absolute, .pos_x = 15, .pos_y = 25, .width = 140, .height = 60, .role = .nav }, "Inner Nav");
    _ = try arena.upsertNode(4, 3, .{ .position = .absolute, .pos_x = 5, .pos_y = 8, .width = 80, .height = 20, .focusable = true, .role = .link }, "Link A");
    _ = try arena.upsertNode(5, 2, .{ .position = .absolute, .pos_x = 180, .pos_y = 30, .width = 80, .height = 20, .focusable = true, .role = .link }, "Link B");
    arena.computeLayout(400, 300);
    snap.capture(arena);

    var html_buf: [2048]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&html_buf);
    try snap.writeAriaDomMirrorHtml(0, &fbs);
    const html = fbs.buffered();
    const pos_outer = std.mem.indexOf(u8, html, "data-node-id=\"2\"") orelse return error.TestUnexpectedResult;
    const pos_inner = std.mem.indexOf(u8, html, "data-node-id=\"3\"") orelse return error.TestUnexpectedResult;
    const pos_a = std.mem.indexOf(u8, html, "data-node-id=\"4\"") orelse return error.TestUnexpectedResult;
    const pos_b = std.mem.indexOf(u8, html, "data-node-id=\"5\"") orelse return error.TestUnexpectedResult;
    try std.testing.expect(pos_outer < pos_inner and pos_inner < pos_a and pos_a < pos_b);
}

test "a11y ARIA DOM mirror nests tabs inside tablist (including inside nav) and preserves toggle button aria-pressed" {
    const gpa = std.testing.allocator;
    const arena = try gpa.create(layout.LayoutArena);
    defer gpa.destroy(arena);
    arena.* = .{};

    const snap = try gpa.create(A11ySnapshot);
    defer gpa.destroy(snap);

    _ = try arena.upsertNode(1, 0, .{ .fill_w = true, .fill_h = true }, "root");
    _ = try arena.upsertNode(10, 1, .{ .position = .absolute, .pos_x = 8, .pos_y = 6, .width = 280, .height = 50, .role = .nav }, "Header Nav");
    _ = try arena.upsertNode(2, 10, .{ .position = .absolute, .pos_x = 12, .pos_y = 4, .width = 240, .height = 36, .role = .tablist }, "Views");
    _ = try arena.upsertNode(3, 2, .{ .position = .absolute, .pos_x = 10, .pos_y = 2, .width = 100, .height = 32, .focusable = true, .checked = true, .role = .tab }, "Overview");
    _ = try arena.upsertNode(4, 2, .{ .position = .absolute, .pos_x = 120, .pos_y = 2, .width = 100, .height = 32, .focusable = true, .checked = false, .role = .tab }, "Metrics");
    _ = try arena.upsertNode(5, 1, .{ .width = 90, .height = 32, .focusable = true, .checked = true, .role = .button }, "Pinned");
    _ = try arena.upsertNode(6, 1, .{ .width = 90, .height = 32, .focusable = true, .checked = false, .role = .button }, "Action");
    arena.computeLayout(400, 300);
    snap.capture(arena);

    var html_buf: [2048]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&html_buf);
    try snap.writeAriaDomMirrorHtml(0, &fbs);
    const html = fbs.buffered();
    const nav_open = std.mem.indexOf(u8, html, "<nav role=\"navigation\" data-node-id=\"10\"") orelse return error.TestUnexpectedResult;
    const tl_open = std.mem.indexOf(u8, html, "<div role=\"tablist\" data-node-id=\"2\"") orelse return error.TestUnexpectedResult;
    const tab3_pos = std.mem.indexOf(u8, html, "<button type=\"button\" role=\"tab\" aria-selected=\"true\" data-node-id=\"3\" tabindex=\"0\" style=\"position:absolute;left:10px;top:2px;width:100px;height:32px\">Overview</button>") orelse return error.TestUnexpectedResult;
    const tab4_pos = std.mem.indexOf(u8, html, "<button type=\"button\" role=\"tab\" aria-selected=\"false\" data-node-id=\"4\" tabindex=\"0\" style=\"position:absolute;left:120px;top:2px;width:100px;height:32px\">Metrics</button>") orelse return error.TestUnexpectedResult;
    const tl_close = std.mem.indexOfPos(u8, html, tab4_pos, "</div>") orelse return error.TestUnexpectedResult;
    const nav_close = std.mem.indexOfPos(u8, html, tl_close, "</nav>") orelse return error.TestUnexpectedResult;
    try std.testing.expect(nav_open < tl_open and tl_open < tab3_pos and tab3_pos < tab4_pos and tab4_pos < tl_close and tl_close < nav_close);
    try std.testing.expect(std.mem.indexOf(u8, html, "<button type=\"button\" data-node-id=\"5\" aria-pressed=\"true\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<button type=\"button\" data-node-id=\"6\" tabindex=\"0\"") != null);

    // Upserting toggle button 5 back to checked=false preserves its aria-pressed="false" toggle semantics.
    _ = try arena.upsertNode(5, 1, .{ .width = 90, .height = 32, .focusable = true, .checked = false, .role = .button }, "Pinned");
    arena.computeLayout(400, 300);
    snap.capture(arena);
    var fbs2 = std.Io.Writer.fixed(&html_buf);
    try snap.writeAriaDomMirrorHtml(0, &fbs2);
    const html2 = fbs2.buffered();
    try std.testing.expect(std.mem.indexOf(u8, html2, "<button type=\"button\" data-node-id=\"5\" aria-pressed=\"false\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html2, "<button type=\"button\" data-node-id=\"6\" tabindex=\"0\"") != null);
}

pub const MAX_SURFACE_ACTIONS: usize = 128;

pub const ActionPageWindow = struct {
    total_items: u32 = 0,
    page_idx: u32 = 0,
    total_pages: u32 = 1,
    start_index: u32 = 0,
    published_count: u32 = 0,
    truncated: bool = false,
};
pub const MAX_EXPLICIT_NODE_INCARNATION: u64 = std.math.maxInt(u64) - (1 << 32);

pub const ActionInvokeSource = enum(u8) {
    pointer = 0,
    keyboard = 1,
    uia_invoke = 2,
};

pub const ActionNavKey = enum(u8) {
    next = 0,
    prev = 1,
    first = 2,
    last = 3,
};

/// Named, geometry-backed canvas action published by a surface for keyboard navigation
/// and Windows UI Automation (`IRawElementProviderFragment` + `IInvokeProvider`).
pub const ActionItem = struct {
    pub const CAP_INVOKE: u16 = 1 << 0;
    pub const CAP_TOGGLE: u16 = 1 << 1;
    pub const CAP_FOCUS: u16 = 1 << 2;
    pub const CAP_SET_VALUE: u16 = 1 << 3;
    pub const CAP_SCROLL: u16 = 1 << 4;
    pub const CAP_NAVIGATE: u16 = 1 << 5;
    pub const CAP_PICK: u16 = 1 << 6;
    pub const CAP_SELECT: u16 = 1 << 7;
    pub const CAP_INSPECT: u16 = 1 << 8;
    pub const CAP_TRANSFORM: u16 = 1 << 9;
    /// Default capability bitmask for standard 2D UI buttons (`invoke = true`, `focus = true`).
    pub const DEFAULT_UI_BUTTON_CAPS: u16 = CAP_INVOKE | CAP_FOCUS;
    /// Default capability bitmask for 2D toggle controls (`invoke = true`, `toggle = true`, `focus = true`).
    pub const DEFAULT_UI_TOGGLE_CAPS: u16 = CAP_INVOKE | CAP_TOGGLE | CAP_FOCUS;
    /// Default capability bitmask for 2D hyperlink controls (`invoke = true`, `navigate = true`, `focus = true`).
    pub const DEFAULT_UI_LINK_CAPS: u16 = CAP_INVOKE | CAP_NAVIGATE | CAP_FOCUS;
    /// Default capability bitmask for 2D text inputs (`focus = true`, `set_value = true`).
    pub const DEFAULT_UI_INPUT_CAPS: u16 = CAP_FOCUS | CAP_SET_VALUE;

    pub fn capabilitiesForRole(role: layout.Role) u16 {
        return switch (role) {
            .switch_ctrl => DEFAULT_UI_TOGGLE_CAPS,
            .link => DEFAULT_UI_LINK_CAPS,
            .input => DEFAULT_UI_INPUT_CAPS,
            else => DEFAULT_UI_BUTTON_CAPS,
        };
    }

    pub fn canFocus(self: *const ActionItem) bool {
        return self.enabled and (self.capabilities_mask & CAP_FOCUS) != 0;
    }

    pub fn canInvoke(self: *const ActionItem) bool {
        return self.enabled and (self.capabilities_mask & CAP_INVOKE) != 0;
    }

    action_id: u32 = 0,
    node_incarnation: u64 = 0,
    source_incarnation: u64 = 0,
    origin_generation: u64 = 0,
    enabled: bool = true,
    focused: bool = false,
    checked: bool = false,
    capabilities_mask: u16 = DEFAULT_UI_BUTTON_CAPS,
    rect: [4]f32 = .{ 0, 0, 0, 0 },
    label: [64]u8 = @splat(0),
    label_len: u8 = 0,

    pub fn init(
        action_id: u32,
        label_str: []const u8,
        enabled: bool,
        rect: [4]f32,
    ) ActionItem {
        var item: ActionItem = .{
            .action_id = action_id,
            .enabled = enabled,
            .capabilities_mask = DEFAULT_UI_BUTTON_CAPS,
            .rect = rect,
        };
        item.setLabel(label_str);
        return item;
    }

    pub fn initWithCaps(
        action_id: u32,
        label_str: []const u8,
        capabilities_mask: u16,
        enabled: bool,
        rect: [4]f32,
    ) ActionItem {
        var item: ActionItem = .{
            .action_id = action_id,
            .enabled = enabled,
            .capabilities_mask = capabilities_mask,
            .rect = rect,
        };
        item.setLabel(label_str);
        return item;
    }

    pub fn withIncarnation(self: ActionItem, node_incarnation: u64) ActionItem {
        var out = self;
        out.node_incarnation = node_incarnation;
        return out;
    }

    pub fn setLabel(self: *ActionItem, label_str: []const u8) void {
        const n = utf8SafePrefixLen(label_str, self.label.len);
        @memset(&self.label, 0);
        if (n > 0) @memcpy(self.label[0..n], label_str[0..n]);
        self.label_len = @intCast(n);
    }

    pub fn labelSlice(self: *const ActionItem) []const u8 {
        const n: usize = @min(@as(usize, self.label_len), self.label.len);
        return self.label[0..n];
    }

    /// Returns the logical center `(cx, cy)` of the action's bounding box so non-pointer
    /// invocations (keyboard/UIA) route to the exact same coordinates as pointer clicks.
    pub fn centerLogical(self: *const ActionItem) [2]f32 {
        return .{
            self.rect[0] + self.rect[2] * 0.5,
            self.rect[1] + self.rect[3] * 0.5,
        };
    }

    pub fn containsPoint(self: *const ActionItem, x: f32, y: f32) bool {
        if (self.rect[2] <= 0.0 or self.rect[3] <= 0.0) return false;
        return x >= self.rect[0] and x <= (self.rect[0] + self.rect[2]) and
            y >= self.rect[1] and y <= (self.rect[1] + self.rect[3]);
    }
};

/// Generation-stamped action invocation record enqueued by pointer, keyboard, or UIA
/// and validated at the start of the frame against the active `ActionSurface`.
pub const ActionInvocation = struct {
    surface_id: u32 = 1,
    action_id: u32 = 0,
    generation: u64 = 0,
    logical_x: f32 = 0,
    logical_y: f32 = 0,
    source: ActionInvokeSource = .pointer,
    seq: u64 = 0,
    timestamp_ns: u64 = 0,
};

/// Generation-stamped per-surface action snapshot that exposes named canvas actions
/// by stable `action_id`, preserves keyboard/UIA focus across progress repaints, and
/// bumps `generation` whenever structural command availability changes.
pub const ActionSurface = struct {
    pub const MAX_RETIRED_INCARNATIONS: usize = 64;
    pub const MAX_PENDING_RESERVATIONS: usize = 64;

    surface_id: u32 = 1,
    generation: u64 = 0,
    focused_action_id: u32 = 0,
    structure_changed: bool = false,
    items: [MAX_SURFACE_ACTIONS]ActionItem = @splat(.{}),
    count: u32 = 0,
    truncated: bool = false,
    dropped_count: u32 = 0,
    next_seq: u64 = 1,
    next_node_incarnation: u64 = 1,
    allocated_floor: u64 = 1,
    max_published_incarnation: u64 = 0,
    retired_incarnations: [MAX_RETIRED_INCARNATIONS]u64 = @splat(0),
    retired_count: u32 = 0,
    retired_cursor: u32 = 0,
    evicted_retired_max: u64 = 0,
    pending_reservations: [MAX_PENDING_RESERVATIONS]u64 = @splat(0),
    pending_reservation_cursor: u32 = 0,

    pub fn init(surface_id: u32) ActionSurface {
        var out: ActionSurface = undefined;
        out.initInPlace(surface_id);
        return out;
    }

    /// Initializes a caller-allocated (possibly undefined) `ActionSurface` in place
    /// without materializing the full action array on the stack.
    pub fn initInPlace(self: *ActionSurface, surface_id: u32) void {
        self.surface_id = if (surface_id != 0) surface_id else 1;
        self.generation = 0;
        self.focused_action_id = 0;
        self.structure_changed = false;
        for (&self.items) |*it| it.* = .{};
        self.count = 0;
        self.truncated = false;
        self.dropped_count = 0;
        self.next_seq = 1;
        self.next_node_incarnation = 1;
        self.allocated_floor = 1;
        self.max_published_incarnation = 0;
        @memset(&self.retired_incarnations, 0);
        self.retired_count = 0;
        self.retired_cursor = 0;
        self.evicted_retired_max = 0;
        @memset(&self.pending_reservations, 0);
        self.pending_reservation_cursor = 0;
    }

    fn recordReservation(self: *ActionSurface, inc: u64) void {
        if (inc == 0) return;
        for (&self.pending_reservations) |*slot| {
            if (slot.* == inc) return;
        }
        for (&self.pending_reservations) |*slot| {
            if (slot.* == 0) {
                slot.* = inc;
                return;
            }
        }
        self.pending_reservations[self.pending_reservation_cursor] = inc;
        self.pending_reservation_cursor = @intCast((@as(usize, self.pending_reservation_cursor) + 1) % MAX_PENDING_RESERVATIONS);
    }

    fn consumeReservation(self: *ActionSurface, inc: u64) bool {
        if (inc == 0) return false;
        for (&self.pending_reservations) |*slot| {
            if (slot.* == inc) {
                slot.* = 0;
                return true;
            }
        }
        return false;
    }

    fn retireIncarnation(self: *ActionSurface, inc: u64) void {
        if (inc == 0) return;
        _ = self.consumeReservation(inc);
        var i: u32 = 0;
        while (i < self.retired_count) : (i += 1) {
            if (self.retired_incarnations[i] == inc) return;
        }
        if (self.retired_count < MAX_RETIRED_INCARNATIONS) {
            self.retired_incarnations[self.retired_count] = inc;
            self.retired_count += 1;
            self.retired_cursor = @intCast(@as(usize, self.retired_count) % MAX_RETIRED_INCARNATIONS);
            return;
        }
        const evicted = self.retired_incarnations[self.retired_cursor];
        if (evicted > self.evicted_retired_max) {
            self.evicted_retired_max = evicted;
        }
        self.retired_incarnations[self.retired_cursor] = inc;
        self.retired_cursor = @intCast((@as(usize, self.retired_cursor) + 1) % MAX_RETIRED_INCARNATIONS);
    }

    fn isRetiredIncarnation(self: *const ActionSurface, inc: u64) bool {
        if (inc == 0) return true;
        var i: u32 = 0;
        while (i < self.retired_count) : (i += 1) {
            if (self.retired_incarnations[i] == inc) return true;
        }
        return inc <= self.evicted_retired_max;
    }

    pub fn reset(self: *ActionSurface) void {
        var i: u32 = 0;
        while (i < self.count) : (i += 1) {
            self.retireIncarnation(self.items[i].node_incarnation);
            if (self.items[i].source_incarnation != 0 and self.items[i].source_incarnation != self.items[i].node_incarnation) {
                self.retireIncarnation(self.items[i].source_incarnation);
            }
        }
        self.count = 0;
        self.truncated = false;
        self.dropped_count = 0;
        self.focused_action_id = 0;
        self.structure_changed = true;
        self.bumpGeneration();
    }

    fn bumpGeneration(self: *ActionSurface) void {
        self.generation +%= 1;
        if (self.generation == 0) self.generation = 1;
    }

    /// Allocates a fresh monotonic per-node incarnation for callers that replace a node in-place
    /// while keeping the same `action_id`.
    pub fn allocateNodeIncarnation(self: *ActionSurface) u64 {
        if (self.next_node_incarnation >= std.math.maxInt(u64)) @panic("node incarnation exhausted");
        const arena_inc = layout.nextArenaNodeIncarnation();
        if (arena_inc >= self.next_node_incarnation) {
            self.next_node_incarnation = arena_inc;
        }
        const inc = if (self.next_node_incarnation == 0) 1 else self.next_node_incarnation;
        if (inc >= std.math.maxInt(u64)) @panic("node incarnation exhausted");
        self.next_node_incarnation = inc + 1;
        layout.advanceArenaNodeIncarnationPast(inc);
        self.recordReservation(inc);
        return inc;
    }

    pub fn slice(self: *const ActionSurface) []const ActionItem {
        return self.items[0..self.count];
    }

    /// Returns the number of pages needed to iterate `self.count` published actions at `page_size`
    /// (`page_size == 0` defaults to `MAX_SURFACE_ACTIONS`).
    pub fn pageCount(self: *const ActionSurface, page_size: u32) u32 {
        const eff_size: u32 = if (page_size == 0) @intCast(MAX_SURFACE_ACTIONS) else page_size;
        if (self.count == 0) return 1;
        return 1 + (self.count - 1) / eff_size;
    }

    /// Returns the slice of published actions on `page_idx` (clamped to valid pages;
    /// `page_size == 0` defaults to `MAX_SURFACE_ACTIONS`).
    pub fn slicePage(self: *const ActionSurface, page_idx: u32, page_size: u32) []const ActionItem {
        if (self.count == 0) return self.items[0..0];
        const eff_size: u32 = if (page_size == 0) @intCast(MAX_SURFACE_ACTIONS) else page_size;
        const total = self.pageCount(eff_size);
        const clamped_page = @min(page_idx, total - 1);
        const start = std.math.mul(u32, clamped_page, eff_size) catch return self.items[0..0];
        if (start >= self.count) return self.items[0..0];
        const end = @min(self.count, start +| eff_size);
        return self.items[start..end];
    }

    /// Publishes one paginated window from an arbitrarily large `all_items` slice into this surface
    /// (`page_size == 0` defaults to `MAX_SURFACE_ACTIONS`). Sets `truncated = true` if `page_size`
    /// exceeded `MAX_SURFACE_ACTIONS` and was clamped, or if `publish` truncated items.
    pub fn publishPage(
        self: *ActionSurface,
        all_items: []const ActionItem,
        page_idx: u32,
        page_size: u32,
    ) ActionPageWindow {
        const max_cap: u32 = @intCast(MAX_SURFACE_ACTIONS);
        const clamped_page_size = page_size > max_cap;
        const eff_size: u32 = if (page_size == 0) max_cap else @min(page_size, max_cap);
        const total_items: u32 = @intCast(@min(all_items.len, std.math.maxInt(u32)));
        if (total_items == 0) {
            self.publish(&.{});
            return .{ .total_items = 0, .page_idx = 0, .total_pages = 1, .start_index = 0, .published_count = 0, .truncated = clamped_page_size };
        }
        const total_pages: u32 = 1 + (total_items - 1) / eff_size;
        const clamped_page = @min(page_idx, total_pages - 1);
        const start: usize = @intCast(std.math.mul(u32, clamped_page, eff_size) catch (total_items - 1));
        const end: usize = @min(all_items.len, start + @as(usize, eff_size));
        self.publish(all_items[start..end]);
        return .{
            .total_items = total_items,
            .page_idx = clamped_page,
            .total_pages = total_pages,
            .start_index = @intCast(start),
            .published_count = self.count,
            .truncated = clamped_page_size or self.truncated,
        };
    }

    pub fn findById(self: *const ActionSurface, action_id: u32) ?*const ActionItem {
        if (action_id == 0) return null;
        var i: u32 = 0;
        while (i < self.count) : (i += 1) {
            if (self.items[i].action_id == action_id) return &self.items[i];
        }
        return null;
    }

    pub fn focusedItem(self: *const ActionSurface) ?*const ActionItem {
        if (self.focused_action_id == 0) return null;
        const item = self.findById(self.focused_action_id) orelse return null;
        if (!item.canFocus()) return null;
        return item;
    }

    fn syncFocusFlags(self: *ActionSurface) void {
        var i: u32 = 0;
        while (i < self.count) : (i += 1) {
            self.items[i].focused = (self.items[i].action_id == self.focused_action_id and self.items[i].canFocus());
        }
    }

    /// Publishes the current frame's canvas actions for this surface.
    /// - Preserves `focused_action_id` across progress repaints if the focused action remains present and enabled.
    /// - Advances `generation` only when the ordered `(action_id, enabled)` command set changes.
    pub fn publish(self: *ActionSurface, new_items: []const ActionItem) void {
        var deduped: [MAX_SURFACE_ACTIONS]ActionItem = @splat(.{});
        var new_count: u32 = 0;
        var dropped: u32 = 0;
        var explicit_focus_id: u32 = 0;

        for (new_items, 0..) |raw, raw_idx| {
            if (raw.action_id == 0) continue;
            var exists = false;
            var j: u32 = 0;
            while (j < new_count) : (j += 1) {
                if (deduped[j].action_id == raw.action_id) {
                    exists = true;
                    break;
                }
            }
            if (exists) continue;
            if (new_count >= MAX_SURFACE_ACTIONS) {
                var dup_dropped = false;
                for (new_items[0..raw_idx]) |prev_raw| {
                    if (prev_raw.action_id == raw.action_id) {
                        dup_dropped = true;
                        break;
                    }
                }
                if (!dup_dropped) dropped +|= 1;
                continue;
            }
            var item = raw;
            if (raw.node_incarnation != 0) {
                var matched_live_inc: u64 = 0;
                var old_idx: u32 = 0;
                while (old_idx < self.count) : (old_idx += 1) {
                    const old = &self.items[old_idx];
                    if (old.action_id == item.action_id and
                        (old.node_incarnation == raw.node_incarnation or
                            (old.source_incarnation != 0 and old.source_incarnation == raw.node_incarnation)))
                    {
                        matched_live_inc = old.node_incarnation;
                        break;
                    }
                }
                const arena_watermark = layout.currentArenaNodeIncarnationWatermark();
                const in_allocated_upper = raw.node_incarnation < self.next_node_incarnation or raw.node_incarnation < arena_watermark;
                if (matched_live_inc != 0 and (matched_live_inc <= MAX_EXPLICIT_NODE_INCARNATION or matched_live_inc < self.next_node_incarnation or matched_live_inc < arena_watermark)) {
                    _ = self.consumeReservation(raw.node_incarnation);
                    item.node_incarnation = matched_live_inc;
                    item.source_incarnation = raw.node_incarnation;
                    if (matched_live_inc <= MAX_EXPLICIT_NODE_INCARNATION and matched_live_inc >= self.next_node_incarnation) {
                        self.next_node_incarnation = matched_live_inc + 1;
                        layout.advanceArenaNodeIncarnationPast(matched_live_inc);
                    }
                } else {
                    var used_by_other = false;
                    var k: u32 = 0;
                    while (k < new_count) : (k += 1) {
                        if (deduped[k].node_incarnation == raw.node_incarnation or
                            (deduped[k].source_incarnation != 0 and deduped[k].source_incarnation == raw.node_incarnation))
                        {
                            used_by_other = true;
                            break;
                        }
                    }
                    if (!used_by_other) {
                        var oi: u32 = 0;
                        while (oi < self.count) : (oi += 1) {
                            if (self.items[oi].action_id != item.action_id and
                                (self.items[oi].node_incarnation == raw.node_incarnation or
                                    (self.items[oi].source_incarnation != 0 and self.items[oi].source_incarnation == raw.node_incarnation)))
                            {
                                used_by_other = true;
                                break;
                            }
                        }
                    }
                    const was_reserved = self.consumeReservation(raw.node_incarnation);
                    if (!used_by_other and (was_reserved or (!self.isRetiredIncarnation(raw.node_incarnation) and (raw.node_incarnation <= MAX_EXPLICIT_NODE_INCARNATION or in_allocated_upper)))) {
                        item.node_incarnation = raw.node_incarnation;
                        item.source_incarnation = raw.node_incarnation;
                        if (raw.node_incarnation >= self.next_node_incarnation and raw.node_incarnation < std.math.maxInt(u64)) {
                            self.next_node_incarnation = raw.node_incarnation + 1;
                        }
                        if (raw.node_incarnation <= MAX_EXPLICIT_NODE_INCARNATION or in_allocated_upper) {
                            layout.advanceArenaNodeIncarnationPast(raw.node_incarnation);
                        }
                    } else {
                        const fresh = self.allocateNodeIncarnation();
                        _ = self.consumeReservation(fresh);
                        item.node_incarnation = fresh;
                        item.source_incarnation = raw.node_incarnation;
                    }
                }
            } else {
                var reused_inc: u64 = 0;
                var reused_src: u64 = 0;
                var old_idx: u32 = 0;
                while (old_idx < self.count) : (old_idx += 1) {
                    const old = &self.items[old_idx];
                    if (old.action_id == item.action_id) {
                        if (old.node_incarnation != 0) {
                            reused_inc = old.node_incarnation;
                            reused_src = old.source_incarnation;
                        }
                        break;
                    }
                }
                if (reused_inc != 0) {
                    item.node_incarnation = reused_inc;
                    item.source_incarnation = reused_src;
                } else {
                    const fresh = self.allocateNodeIncarnation();
                    _ = self.consumeReservation(fresh);
                    item.node_incarnation = fresh;
                    item.source_incarnation = 0;
                }
            }
            var preserved_origin_gen: u64 = 0;
            {
                var old_idx: u32 = 0;
                while (old_idx < self.count) : (old_idx += 1) {
                    const old = &self.items[old_idx];
                    if (old.action_id == item.action_id and
                        old.node_incarnation == item.node_incarnation and
                        old.enabled == item.enabled and
                        old.capabilities_mask == item.capabilities_mask)
                    {
                        preserved_origin_gen = old.origin_generation;
                        break;
                    }
                }
            }
            item.origin_generation = preserved_origin_gen;
            deduped[new_count] = item;
            if (raw.focused and deduped[new_count].canFocus() and explicit_focus_id == 0) {
                explicit_focus_id = raw.action_id;
            }
            new_count += 1;
        }

        var sig_changed = (self.generation == 0) or (new_count != self.count);
        if (!sig_changed) {
            var i: u32 = 0;
            while (i < new_count) : (i += 1) {
                if (self.items[i].action_id != deduped[i].action_id or
                    self.items[i].enabled != deduped[i].enabled or
                    self.items[i].capabilities_mask != deduped[i].capabilities_mask or
                    self.items[i].node_incarnation != deduped[i].node_incarnation)
                {
                    sig_changed = true;
                    break;
                }
            }
        }

        var old_i: u32 = 0;
        while (old_i < self.count) : (old_i += 1) {
            const old = &self.items[old_i];
            var kept = false;
            var new_i: u32 = 0;
            while (new_i < new_count) : (new_i += 1) {
                if (deduped[new_i].action_id == old.action_id and deduped[new_i].node_incarnation == old.node_incarnation) {
                    kept = true;
                    break;
                }
            }
            if (!kept) {
                self.retireIncarnation(old.node_incarnation);
                if (old.source_incarnation != 0 and old.source_incarnation != old.node_incarnation) {
                    self.retireIncarnation(old.source_incarnation);
                }
            }
        }

        self.count = new_count;
        self.dropped_count = dropped;
        self.truncated = dropped > 0;
        var i: u32 = 0;
        while (i < new_count) : (i += 1) {
            self.items[i] = deduped[i];
        }

        if (sig_changed) {
            self.bumpGeneration();
            self.structure_changed = true;
        } else {
            self.structure_changed = false;
        }

        // Preserve existing focus across repaints whenever the focused action is still present and focusable.
        var keep_focus = false;
        if (self.focused_action_id != 0) {
            if (self.findById(self.focused_action_id)) |existing| {
                if (existing.canFocus()) keep_focus = true;
            }
        }

        if (!keep_focus) {
            if (explicit_focus_id != 0) {
                self.focused_action_id = explicit_focus_id;
            } else {
                self.focused_action_id = 0;
                var k: u32 = 0;
                while (k < self.count) : (k += 1) {
                    if (self.items[k].canFocus()) {
                        self.focused_action_id = self.items[k].action_id;
                        break;
                    }
                }
            }
        }
        var gi: u32 = 0;
        while (gi < self.count) : (gi += 1) {
            if (self.items[gi].origin_generation == 0) {
                self.items[gi].origin_generation = self.generation;
            }
            if (self.items[gi].node_incarnation > self.max_published_incarnation) {
                self.max_published_incarnation = self.items[gi].node_incarnation;
            }
        }
        self.syncFocusFlags();
        self.allocated_floor = self.max_published_incarnation +| 1;
    }

    /// Populates `ActionSurface` from an `A11ySnapshot` by extracting interactive action roles
    /// (`.button`, `.tab`, `.switch_ctrl`, `.link`, `.input`), mapping `node.focusable` to `enabled`.
    pub fn captureFromSnapshot(self: *ActionSurface, snap: *const A11ySnapshot) void {
        var temp: [MAX_SURFACE_ACTIONS]ActionItem = @splat(.{});
        var n_items: usize = 0;
        var overflow_dropped: u32 = 0;
        var i: u32 = 0;
        while (i < snap.count) : (i += 1) {
            const sn = snap.visualNode(i);
            if (sn.id == 0) continue;
            switch (sn.role) {
                .button, .tab, .switch_ctrl, .link => {
                    if (n_items < MAX_SURFACE_ACTIONS) {
                        var item = ActionItem.initWithCaps(
                            sn.id,
                            sn.labelSlice(),
                            ActionItem.capabilitiesForRole(sn.role),
                            sn.focusable,
                            sn.rect,
                        );
                        item.checked = sn.checked;
                        item.node_incarnation = sn.node_incarnation;
                        temp[n_items] = item;
                        n_items += 1;
                    } else {
                        overflow_dropped +|= 1;
                    }
                },
                .input => {
                    if (!sn.focusable) continue;
                    if (n_items < MAX_SURFACE_ACTIONS) {
                        var item = ActionItem.initWithCaps(
                            sn.id,
                            sn.labelSlice(),
                            ActionItem.capabilitiesForRole(sn.role),
                            true,
                            sn.rect,
                        );
                        item.checked = sn.checked;
                        item.node_incarnation = sn.node_incarnation;
                        temp[n_items] = item;
                        n_items += 1;
                    } else {
                        overflow_dropped +|= 1;
                    }
                },
                else => {},
            }
        }
        self.publish(temp[0..n_items]);
        if (overflow_dropped > 0) {
            self.dropped_count +|= overflow_dropped;
            self.truncated = true;
        }
    }

    /// Populates `ActionSurface` directly from a laid-out `LayoutArena`.
    pub fn captureFromArena(self: *ActionSurface, arena: *const layout.LayoutArena) void {
        var temp: [MAX_SURFACE_ACTIONS]ActionItem = @splat(.{});
        var n_items: usize = 0;
        var overflow_dropped: u32 = 0;
        for (arena.visualOrder()) |idx| {
            const n = &arena.nodes[idx];
            if (!n.alive or n.id == 0) continue;
            switch (n.style.role) {
                .button, .tab, .switch_ctrl, .link => {
                    if (n_items < MAX_SURFACE_ACTIONS) {
                        const lbl_len: usize = @min(@as(usize, n.label_len), 64);
                        var item = ActionItem.initWithCaps(
                            n.id,
                            n.label[0..lbl_len],
                            ActionItem.capabilitiesForRole(n.style.role),
                            n.style.focusable,
                            n.presentedRect(),
                        );
                        item.checked = n.style.checked;
                        item.node_incarnation = n.incarnation;
                        temp[n_items] = item;
                        n_items += 1;
                    } else {
                        overflow_dropped +|= 1;
                    }
                },
                .input => {
                    if (!n.style.focusable) continue;
                    if (n_items < MAX_SURFACE_ACTIONS) {
                        const lbl_len: usize = @min(@as(usize, n.label_len), 64);
                        var item = ActionItem.initWithCaps(
                            n.id,
                            n.label[0..lbl_len],
                            ActionItem.capabilitiesForRole(n.style.role),
                            true,
                            n.presentedRect(),
                        );
                        item.checked = n.style.checked;
                        item.node_incarnation = n.incarnation;
                        temp[n_items] = item;
                        n_items += 1;
                    } else {
                        overflow_dropped +|= 1;
                    }
                },
                else => {},
            }
        }
        self.publish(temp[0..n_items]);
        if (overflow_dropped > 0) {
            self.dropped_count +|= overflow_dropped;
            self.truncated = true;
        }
    }

    pub fn clearFocus(self: *ActionSurface) void {
        self.focused_action_id = 0;
        self.syncFocusFlags();
    }

    pub fn focusById(self: *ActionSurface, action_id: u32) error{ ActionNotFound, ActionDisabled }!void {
        const item = self.findById(action_id) orelse return error.ActionNotFound;
        if (!item.enabled or (item.capabilities_mask & ActionItem.CAP_FOCUS) == 0) return error.ActionDisabled;
        self.focused_action_id = action_id;
        self.syncFocusFlags();
    }

    /// Navigates focus across enabled actions without a pointer (`next`, `prev`, `first`, `last`).
    /// Disabled actions are skipped automatically. Returns the newly focused `action_id` (or `0` if none).
    pub fn navigate(self: *ActionSurface, key: ActionNavKey) u32 {
        if (self.count == 0) {
            self.focused_action_id = 0;
            return 0;
        }

        var enabled_indices: [MAX_SURFACE_ACTIONS]u32 = @splat(0);
        var enabled_count: usize = 0;
        var current_pos: ?usize = null;

        var i: u32 = 0;
        while (i < self.count) : (i += 1) {
            if (self.items[i].enabled and (self.items[i].capabilities_mask & ActionItem.CAP_FOCUS) != 0) {
                if (self.items[i].action_id == self.focused_action_id) {
                    current_pos = enabled_count;
                }
                enabled_indices[enabled_count] = i;
                enabled_count += 1;
            }
        }

        if (enabled_count == 0) {
            self.focused_action_id = 0;
            self.syncFocusFlags();
            return 0;
        }

        const target_pos: usize = switch (key) {
            .first => 0,
            .last => enabled_count - 1,
            .next => if (current_pos) |pos| (pos + 1) % enabled_count else 0,
            .prev => if (current_pos) |pos| (pos + enabled_count - 1) % enabled_count else enabled_count - 1,
        };

        const chosen_idx = enabled_indices[target_pos];
        self.focused_action_id = self.items[chosen_idx].action_id;
        self.syncFocusFlags();
        return self.focused_action_id;
    }

    pub fn isTopmostAtPoint(self: *const ActionSurface, target_index: usize, x: f32, y: f32) bool {
        if (target_index >= self.count) return false;
        const target = &self.items[target_index];
        if (!target.containsPoint(x, y)) return false;
        var j: usize = target_index + 1;
        while (j < self.count) : (j += 1) {
            if (self.items[j].containsPoint(x, y)) return false;
        }
        return true;
    }

    /// Resolves a live logical coordinate inside `action_id` that is not occluded by any higher-z
    /// action item in reverse painter's order, returning `null` if the action is missing, disabled,
    /// or completely covered by higher-z actions.
    pub fn resolveUnhiddenPoint(
        self: *const ActionSurface,
        action_id: u32,
        pref_x: f32,
        pref_y: f32,
        use_pref: bool,
    ) ?[2]f32 {
        var idx: ?usize = null;
        for (0..self.count) |i| {
            if (self.items[i].action_id == action_id) {
                idx = i;
                break;
            }
        }
        const target_idx = idx orelse return null;
        const item = &self.items[target_idx];
        if (!item.enabled or item.rect[2] <= 0.0 or item.rect[3] <= 0.0) return null;

        if (use_pref and self.isTopmostAtPoint(target_idx, pref_x, pref_y)) {
            return .{ pref_x, pref_y };
        }
        const center = item.centerLogical();
        if (self.isTopmostAtPoint(target_idx, center[0], center[1])) {
            return center;
        }
        const ratios = [_]f32{ 0.5, 0.2, 0.8, 0.1, 0.9 };
        for (ratios) |ry| {
            for (ratios) |rx| {
                const sx = item.rect[0] + item.rect[2] * rx;
                const sy = item.rect[1] + item.rect[3] * ry;
                if (self.isTopmostAtPoint(target_idx, sx, sy)) {
                    return .{ sx, sy };
                }
            }
        }
        return null;
    }

    /// Invokes a published action by its stable `action_id` (used by Windows UIA `IInvokeProvider::Invoke`
    /// and programmatic automation). Rejects removed (`error.ActionNotFound`) and disabled (`error.ActionDisabled`)
    /// commands before enqueuing into `inbox`, preserving existing focus if `inbox.push` returns `error.InboxFull`.
    pub fn invokeById(
        self: *ActionSurface,
        action_id: u32,
        source: ActionInvokeSource,
        inbox: anytype,
    ) error{ ActionNotFound, ActionDisabled, InboxFull }!ActionInvocation {
        const item = self.findById(action_id) orelse return error.ActionNotFound;
        if (!item.enabled or (item.capabilities_mask & ActionItem.CAP_INVOKE) == 0) return error.ActionDisabled;

        const center = item.centerLogical();
        const seq = self.next_seq;
        const inv: ActionInvocation = .{
            .surface_id = self.surface_id,
            .action_id = item.action_id,
            .generation = self.generation,
            .logical_x = center[0],
            .logical_y = center[1],
            .source = source,
            .seq = seq,
            .timestamp_ns = seq * 1000,
        };
        try inbox.push(inv);
        self.next_seq +%= 1;
        if (item.canFocus()) {
            self.focused_action_id = action_id;
        }
        self.syncFocusFlags();
        return inv;
    }

    /// Invokes the currently focused action (`Enter` / `Space` keyboard activation).
    pub fn invokeFocused(
        self: *ActionSurface,
        source: ActionInvokeSource,
        inbox: anytype,
    ) error{ ActionNotFound, ActionDisabled, InboxFull }!ActionInvocation {
        if (self.focused_action_id == 0) return error.ActionNotFound;
        return self.invokeById(self.focused_action_id, source, inbox);
    }

    /// Hit-tests a logical pointer coordinate `(logical_x, logical_y)` in reverse painter's order
    /// and routes the click into the exact same `ActionInvocation` pipeline as keyboard and UIA.
    pub fn invokeAtPoint(
        self: *ActionSurface,
        logical_x: f32,
        logical_y: f32,
        inbox: anytype,
    ) error{ ActionNotFound, ActionDisabled, InboxFull }!ActionInvocation {
        var i: usize = self.count;
        while (i > 0) {
            i -= 1;
            const item = &self.items[i];
            if (item.containsPoint(logical_x, logical_y)) {
                if (!item.enabled or (item.capabilities_mask & ActionItem.CAP_INVOKE) == 0) return error.ActionDisabled;
                const seq = self.next_seq;
                const inv: ActionInvocation = .{
                    .surface_id = self.surface_id,
                    .action_id = item.action_id,
                    .generation = self.generation,
                    .logical_x = logical_x,
                    .logical_y = logical_y,
                    .source = .pointer,
                    .seq = seq,
                    .timestamp_ns = seq * 1000,
                };
                try inbox.push(inv);
                self.next_seq +%= 1;
                if (item.canFocus()) {
                    self.focused_action_id = item.action_id;
                }
                self.syncFocusFlags();
                return inv;
            }
        }
        return error.ActionNotFound;
    }
};

/// Static-capacity, lock-free SPSC ring buffer for canvas action invocations from UIA COM threads,
/// keyboard navigation, and pointer input, with frame-boundary generation validation.
pub fn ActionInbox(comptime capacity: usize) type {
    comptime {
        assert(capacity >= 2);
        assert((capacity & (capacity - 1)) == 0);
    }

    return struct {
        const Self = @This();
        const MASK: usize = capacity - 1;

        slots: [capacity]ActionInvocation = @splat(.{}),
        head: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        tail: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        dropped: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        stale_rejected: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        wake_hook: event_inbox.WakeHook = .{},

        pub fn reset(self: *Self) void {
            self.head.store(0, .release);
            self.tail.store(0, .release);
            self.dropped.store(0, .release);
            self.stale_rejected.store(0, .release);
        }

        pub fn setWakeHook(self: *Self, hook: event_inbox.WakeHook) void {
            self.wake_hook = hook;
        }

        pub fn len(self: *const Self) usize {
            const t = self.tail.load(.acquire);
            const h = self.head.load(.acquire);
            const diff = h -% t;
            return if (diff > capacity) 0 else diff;
        }

        pub fn droppedCount(self: *const Self) u64 {
            return @intCast(self.dropped.load(.acquire));
        }

        pub fn staleRejectedCount(self: *const Self) u64 {
            return @intCast(self.stale_rejected.load(.acquire));
        }

        pub fn push(self: *Self, inv: ActionInvocation) error{InboxFull}!void {
            const h = self.head.load(.monotonic);
            const t = self.tail.load(.acquire);
            if ((h -% t) >= capacity) {
                _ = self.dropped.fetchAdd(1, .monotonic);
                return error.InboxFull;
            }
            self.slots[h & MASK] = inv;
            self.head.store(h +% 1, .release);
            self.wake_hook.signal();
        }

        pub fn popRaw(self: *Self) ?ActionInvocation {
            const t = self.tail.load(.monotonic);
            const h = self.head.load(.acquire);
            if (t == h) return null;
            const inv = self.slots[t & MASK];
            self.tail.store(t +% 1, .release);
            return inv;
        }

        /// Pops the next queued invocation that matches `surface.surface_id`, `surface.generation`,
        /// and a currently live, enabled `ActionItem`. Automatically discards stale invocations
        /// queued before a screen transition or command disablement.
        pub fn popValidated(self: *Self, surface: *const ActionSurface) ?ActionInvocation {
            var scanned: usize = 0;
            while (scanned < capacity) : (scanned += 1) {
                var inv = self.popRaw() orelse break;
                if (inv.surface_id != surface.surface_id or inv.generation != surface.generation) {
                    _ = self.stale_rejected.fetchAdd(1, .monotonic);
                    continue;
                }
                if (surface.findById(inv.action_id)) |live_item| {
                    if ((live_item.capabilities_mask & ActionItem.CAP_INVOKE) == 0) {
                        _ = self.stale_rejected.fetchAdd(1, .monotonic);
                        continue;
                    }
                }
                const pt = surface.resolveUnhiddenPoint(
                    inv.action_id,
                    inv.logical_x,
                    inv.logical_y,
                    inv.source == .pointer,
                ) orelse {
                    _ = self.stale_rejected.fetchAdd(1, .monotonic);
                    continue;
                };
                inv.logical_x = pt[0];
                inv.logical_y = pt[1];
                return inv;
            }
            return null;
        }

        pub fn drainValidated(self: *Self, surface: *const ActionSurface, out: []ActionInvocation) usize {
            var n: usize = 0;
            var passes: usize = 0;
            while (n < out.len and self.len() > 0 and passes < capacity) : (passes += 1) {
                if (self.popValidated(surface)) |inv| {
                    out[n] = inv;
                    n += 1;
                }
            }
            return n;
        }
    };
}

/// Deterministic bounded action log for recording and replaying accessibility/keyboard/pointer
/// action invocations in headless simulation tests (`src/sim.zig`).
pub fn ActionLog(comptime max_events: usize) type {
    comptime {
        assert(max_events > 0);
    }

    return struct {
        const Self = @This();

        entries: [max_events]ActionInvocation = @splat(.{}),
        count: usize = 0,
        cursor: usize = 0,

        pub fn reset(self: *Self) void {
            self.count = 0;
            self.cursor = 0;
        }

        pub fn record(self: *Self, inv: ActionInvocation) void {
            if (self.count < max_events) {
                self.entries[self.count] = inv;
                self.count += 1;
            }
        }

        pub fn rewind(self: *Self) void {
            self.cursor = 0;
        }

        pub fn replayNext(self: *Self, inbox: anytype) !bool {
            if (self.cursor >= self.count) return false;
            const inv = self.entries[self.cursor];
            try inbox.push(inv);
            self.cursor += 1;
            return true;
        }
    };
}

pub fn utf8SafePrefixLen(slice: []const u8, max_bytes: usize) usize {
    if (slice.len <= max_bytes) return slice.len;
    var end = max_bytes;
    while (end > 0 and (slice[end] & 0xC0) == 0x80) {
        end -= 1;
    }
    return end;
}

test "ActionSurface exposes canvas actions by stable ID, rejects disabled/stale commands, preserves focus across progress repaints, and routes pointer and non-pointer invocations identically" {
    const kit = @import("kit.zig");
    const theme = @import("theme.zig");
    const atlas_mod = @import("atlas.zig");
    const instance = @import("instance.zig");
    const hit_test = @import("hit_test.zig");

    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    var surface = ActionSurface.init(2);
    var inbox: ActionInbox(16) = .{};

    // Screen 1: Popup with 3 actions (401 disabled, 402 enabled, 403 enabled).
    const screen1_actions = [_]ActionItem{
        ActionItem.init(401, "Pause Transfer", false, .{ 16, 60, 288, 36 }),
        ActionItem.init(402, "Send File", true, .{ 16, 108, 288, 36 }),
        ActionItem.init(403, "Open Settings", true, .{ 16, 156, 288, 36 }),
    };
    surface.publish(&screen1_actions);
    const gen1 = surface.generation;
    try std.testing.expectEqual(@as(u64, 1), gen1);
    // Initial focus skips disabled 401 and lands on 402.
    try std.testing.expectEqual(@as(u32, 402), surface.focused_action_id);

    // 1. Disabled command cannot be focused or run (via UIA ID or pointer).
    try std.testing.expectError(error.ActionDisabled, surface.focusById(401));
    try std.testing.expectError(error.ActionDisabled, surface.invokeById(401, .uia_invoke, &inbox));
    try std.testing.expectError(error.ActionDisabled, surface.invokeAtPoint(160.0, 78.0, &inbox));
    try std.testing.expectEqual(@as(usize, 0), inbox.len());

    // 2. Navigate without a pointer: Tab moves 402 -> 403 -> wraps to 402 (skipping disabled 401).
    try std.testing.expectEqual(@as(u32, 403), surface.navigate(.next));
    try std.testing.expectEqual(@as(u32, 402), surface.navigate(.next));
    try std.testing.expectEqual(@as(u32, 403), surface.navigate(.prev));

    // 3. Progress repaints preserve focus and do not churn generation.
    const progress_steps = [_]f32{ 0.15, 0.45, 0.75, 1.0 };
    var inst_buf: [256]instance.Instance = @splat(.{});
    for (progress_steps) |prog| {
        var ui = kit.DrawBuilder.init(&inst_buf, &theme.DARK, ga);
        try ui.rect(0, 0, 320, 240, theme.DARK.surface, theme.DARK.border, 1.0, 8.0);
        try ui.progressBar(16, 24, 288, 12, prog, theme.DARK.accent, theme.DARK.success);
        for (screen1_actions) |act| {
            const fill = if (!act.enabled)
                theme.DARK.surface
            else if (act.action_id == surface.focused_action_id)
                theme.DARK.accent
            else
                theme.DARK.surface_elevated;
            try ui.rectId(act.rect[0], act.rect[1], act.rect[2], act.rect[3], fill, theme.DARK.border, 1.0, 6.0, act.action_id);
        }
        surface.publish(&screen1_actions);
        try std.testing.expectEqual(gen1, surface.generation);
        try std.testing.expect(!surface.structure_changed);
        try std.testing.expectEqual(@as(u32, 403), surface.focused_action_id);
    }

    // 4. Invoke focused action via keyboard and invoke 402 via UIA; verify both route to the exact same
    // application action ID and hit-test coordinates as pointer input.
    const kb_inv = try surface.invokeFocused(.keyboard, &inbox);
    try std.testing.expectEqual(@as(u32, 403), kb_inv.action_id);
    const uia_inv = try surface.invokeById(402, .uia_invoke, &inbox);
    try std.testing.expectEqual(@as(u32, 402), uia_inv.action_id);
    const ptr_inv = try surface.invokeAtPoint(160.0, 126.0, &inbox);
    try std.testing.expectEqual(@as(u32, 402), ptr_inv.action_id);

    var ui_check = kit.DrawBuilder.init(&inst_buf, &theme.DARK, ga);
    for (screen1_actions) |act| {
        try ui_check.rectId(act.rect[0], act.rect[1], act.rect[2], act.rect[3], theme.DARK.surface_elevated, theme.DARK.border, 1.0, 6.0, act.action_id);
    }
    const popped1 = inbox.popValidated(&surface).?;
    const popped2 = inbox.popValidated(&surface).?;
    const popped3 = inbox.popValidated(&surface).?;
    try std.testing.expectEqual(@as(u32, 403), hit_test.hitTestInstances(ui_check.slice(), popped1.logical_x, popped1.logical_y).?.node_id);
    try std.testing.expectEqual(@as(u32, 402), hit_test.hitTestInstances(ui_check.slice(), popped2.logical_x, popped2.logical_y).?.node_id);
    try std.testing.expectEqual(popped2.action_id, popped3.action_id);

    // 5. Queue a Screen-1 invocation right before a screen transition, then switch to Screen 2:
    // stale Screen-1 commands must be removed and any queued pre-transition invocation rejected.
    _ = try surface.invokeById(402, .uia_invoke, &inbox);
    const screen2_actions = [_]ActionItem{
        ActionItem.init(501, "Copy Share Link", true, .{ 16, 84, 288, 36 }),
        ActionItem.init(502, "Done", true, .{ 16, 132, 288, 36 }),
    };
    surface.publish(&screen2_actions);
    try std.testing.expect(surface.generation > gen1);
    try std.testing.expect(surface.structure_changed);
    try std.testing.expect(surface.findById(402) == null);
    try std.testing.expectError(error.ActionNotFound, surface.invokeById(402, .uia_invoke, &inbox));
    try std.testing.expectEqual(@as(u32, 501), surface.focused_action_id);

    // Enqueue a valid Screen-2 action after the stale Screen-1 action.
    _ = try surface.invokeById(502, .keyboard, &inbox);
    const valid_screen2 = inbox.popValidated(&surface).?;
    try std.testing.expectEqual(@as(u32, 502), valid_screen2.action_id);
    try std.testing.expectEqual(@as(u64, 1), inbox.staleRejectedCount());
    try std.testing.expect(inbox.popValidated(&surface) == null);
}

test "captureFromArena and captureFromSnapshot detect same-id remove+re-upsert replacement and preserve allocator-issued high incarnations" {
    const gpa = std.testing.allocator;
    const arena = try gpa.create(layout.LayoutArena);
    defer gpa.destroy(arena);
    arena.reset();

    _ = try arena.upsertNode(1, layout.ROOT_PARENT_ID, .{ .width = 400, .height = 300, .role = .panel }, "Root");
    _ = try arena.upsertNode(10, 1, .{ .width = 120, .height = 36, .role = .button, .focusable = true }, "Action");
    arena.computeLayout(400, 300);

    var surf: ActionSurface = .{};
    surf.captureFromArena(arena);
    const gen1 = surf.generation;
    const inc1 = surf.findById(10).?.node_incarnation;
    try std.testing.expect(inc1 != 0);

    // Updating the existing live node in place (e.g. label or geometry repaint) preserves node.incarnation and ActionSurface.generation.
    _ = try arena.upsertNode(10, 1, .{ .width = 140, .height = 36, .role = .button, .focusable = true }, "Action (2)");
    arena.computeLayout(400, 300);
    surf.captureFromArena(arena);
    try std.testing.expectEqual(gen1, surf.generation);
    try std.testing.expectEqual(inc1, surf.findById(10).?.node_incarnation);

    // Removing and re-upserting node 10 with the same id and label mints a new node.incarnation and bumps ActionSurface.generation.
    try std.testing.expect(arena.removeSubtree(10));
    _ = try arena.upsertNode(10, 1, .{ .width = 140, .height = 36, .role = .button, .focusable = true }, "Action (2)");
    arena.computeLayout(400, 300);
    surf.captureFromArena(arena);
    const gen2 = surf.generation;
    const inc2 = surf.findById(10).?.node_incarnation;
    try std.testing.expect(gen2 > gen1);
    try std.testing.expect(inc2 > inc1);

    // Same guarantee via A11ySnapshot + captureFromSnapshot.
    const snap = try gpa.create(A11ySnapshot);
    defer gpa.destroy(snap);
    snap.* = .{};
    snap.capture(arena);
    surf.captureFromSnapshot(snap);
    try std.testing.expectEqual(gen2, surf.generation);

    try std.testing.expect(arena.removeSubtree(10));
    _ = try arena.upsertNode(10, 1, .{ .width = 140, .height = 36, .role = .button, .focusable = true }, "Action (2)");
    arena.computeLayout(400, 300);
    snap.capture(arena);
    surf.captureFromSnapshot(snap);
    try std.testing.expect(surf.generation > gen2);

    // Republishing an item that already holds an allocator-issued incarnation above MAX_EXPLICIT_NODE_INCARNATION preserves its incarnation and generation.
    var hi_surf: ActionSurface = .{};
    const at_limit = [_]ActionItem{
        ActionItem.init(1, "Limit", true, .{ 0, 0, 80, 30 }).withIncarnation(MAX_EXPLICIT_NODE_INCARNATION),
    };
    hi_surf.publish(&at_limit);
    const auto_after = [_]ActionItem{
        ActionItem.init(1, "Limit", true, .{ 0, 0, 80, 30 }).withIncarnation(MAX_EXPLICIT_NODE_INCARNATION),
        ActionItem.init(2, "AutoHigh", true, .{ 0, 40, 80, 30 }),
    };
    hi_surf.publish(&auto_after);
    const hi_gen = hi_surf.generation;
    const hi_item = hi_surf.findById(2).?.*;
    try std.testing.expectEqual(MAX_EXPLICIT_NODE_INCARNATION + 1, hi_item.node_incarnation);
    const republished = [_]ActionItem{
        hi_surf.findById(1).?.*,
        hi_item,
    };
    hi_surf.publish(&republished);
    try std.testing.expectEqual(hi_gen, hi_surf.generation);
    try std.testing.expectEqual(MAX_EXPLICIT_NODE_INCARNATION + 1, hi_surf.findById(2).?.node_incarnation);
}

test "A11ySnapshot.initInPlace works on a bounded 64KB stack thread" {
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
    const stack_budget: usize = 64 * 1024;
    try std.testing.expect(@sizeOf(A11ySnapshot) > stack_budget);

    const alloc = std.testing.allocator;
    const arena = try alloc.create(layout.LayoutArena);
    defer alloc.destroy(arena);
    arena.initInPlace();
    _ = try arena.upsertNode(1, layout.ROOT_PARENT_ID, .{ .role = .button, .focusable = true, .width = 100, .height = 40 }, "OK");
    arena.computeLayout(320, 240);

    const Worker = struct {
        arena: *const layout.LayoutArena,
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            self.runInner() catch |e| {
                self.err = e;
            };
        }

        fn runInner(self: *@This()) !void {
            const snap = try std.testing.allocator.create(A11ySnapshot);
            defer std.testing.allocator.destroy(snap);
            snap.initInPlace();
            try std.testing.expectEqual(@as(u32, 0), snap.count);
            snap.capture(self.arena);
            try std.testing.expectEqual(@as(u32, 1), snap.count);
            const node = snap.findById(1) orelse return error.MissingA11yNode;
            try std.testing.expectEqualStrings("OK", node.labelSlice());
        }
    };

    var worker: Worker = .{ .arena = arena };
    try StackRunner.runWorkerOnBoundedStack(Worker, &worker, stack_budget);
    if (worker.err) |e| return e;
}
test "ActionSurface supports >32 actions up to 128, tracks overflow truncation, and paginates large action lists" {
    var surf = ActionSurface.init(7);
    var inbox: ActionInbox(16) = .{};

    // 1. Publishing 80 actions (> old 32 cap) succeeds without truncation and navigates/invokes cleanly.
    var many80: [80]ActionItem = @splat(.{});
    for (0..80) |i| {
        many80[i] = ActionItem.init(
            @intCast(100 + i),
            "Action",
            true,
            .{ 10.0, @as(f32, @floatFromInt(i)) * 24.0, 120.0, 22.0 },
        );
    }
    surf.publish(&many80);
    try std.testing.expectEqual(@as(u32, 80), surf.count);
    try std.testing.expect(!surf.truncated);
    try std.testing.expectEqual(@as(u32, 0), surf.dropped_count);
    const inv = try surf.invokeById(179, .keyboard, &inbox);
    try std.testing.expectEqual(@as(u32, 179), inv.action_id);
    try std.testing.expectEqual(@as(u32, 3), surf.pageCount(32));
    try std.testing.expectEqual(@as(usize, 16), surf.slicePage(2, 32).len);
    try std.testing.expectEqual(@as(u32, 1), surf.pageCount(std.math.maxInt(u32)));

    // 2. Publishing 160 actions records truncation cleanly, and publishPage exposes all 160 across 2 pages.
    var many160: [160]ActionItem = @splat(.{});
    for (0..160) |i| {
        many160[i] = ActionItem.init(
            @intCast(1000 + i),
            "Item",
            true,
            .{ 0.0, @as(f32, @floatFromInt(i)) * 20.0, 100.0, 18.0 },
        );
    }
    surf.publish(&many160);
    try std.testing.expectEqual(@as(u32, MAX_SURFACE_ACTIONS), surf.count);
    try std.testing.expect(surf.truncated);
    try std.testing.expectEqual(@as(u32, 160 - MAX_SURFACE_ACTIONS), surf.dropped_count);

    const w0 = surf.publishPage(&many160, 0, 100);
    try std.testing.expectEqual(@as(u32, 160), w0.total_items);
    try std.testing.expectEqual(@as(u32, 2), w0.total_pages);
    try std.testing.expectEqual(@as(u32, 0), w0.page_idx);
    try std.testing.expectEqual(@as(u32, 100), w0.published_count);
    try std.testing.expect(!w0.truncated);

    const w1 = surf.publishPage(&many160, 1, 100);
    try std.testing.expectEqual(@as(u32, 1), w1.page_idx);
    try std.testing.expectEqual(@as(u32, 100), w1.start_index);
    try std.testing.expectEqual(@as(u32, 60), w1.published_count);
    try std.testing.expectEqual(@as(u32, 1159), surf.slice()[59].action_id);

    // 3. page_size == 0 defaults consistently to MAX_SURFACE_ACTIONS across pageCount/slicePage/publishPage,
    //    and page_size > MAX_SURFACE_ACTIONS marks ActionPageWindow.truncated = true.
    try std.testing.expectEqual(@as(u32, 1), surf.pageCount(0));
    try std.testing.expectEqual(@as(usize, 60), surf.slicePage(0, 0).len);
    const w_clamped = surf.publishPage(&many160, 0, 200);
    try std.testing.expect(w_clamped.truncated);
    try std.testing.expectEqual(@as(u32, MAX_SURFACE_ACTIONS), w_clamped.published_count);

    // 4. Duplicate dropped action IDs past MAX_SURFACE_ACTIONS count once.
    var dup_over: [MAX_SURFACE_ACTIONS + 3]ActionItem = @splat(.{});
    for (0..MAX_SURFACE_ACTIONS) |i| {
        dup_over[i] = ActionItem.init(@intCast(2000 + i), "Base", true, .{ 0, 0, 40, 20 });
    }
    dup_over[MAX_SURFACE_ACTIONS] = ActionItem.init(9999, "Dup", true, .{ 0, 0, 40, 20 });
    dup_over[MAX_SURFACE_ACTIONS + 1] = ActionItem.init(9999, "Dup", true, .{ 0, 0, 40, 20 });
    dup_over[MAX_SURFACE_ACTIONS + 2] = ActionItem.init(9999, "Dup", true, .{ 0, 0, 40, 20 });
    surf.publish(&dup_over);
    try std.testing.expect(surf.truncated);
    try std.testing.expectEqual(@as(u32, 1), surf.dropped_count);
}
