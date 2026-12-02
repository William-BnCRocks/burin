const std = @import("std");
const assert = std.debug.assert;
const layout = @import("layout.zig");
const dom_patch = @import("etch_dom_patch.zig");

pub const A11ySnapshotNode = struct {
    id: u32 = 0,
    parent_id: u32 = 0,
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

    pub fn capture(self: *A11ySnapshot, arena: *const layout.LayoutArena) void {
        self.count = 0;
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
                .role = n.style.role,
                .focusable = n.style.focusable,
                .checked = n.style.checked,
                .toggled = n.style.toggled or n.style.checked,
                .rect = n.presentedRect(),
                .label_len = @intCast(@min(@as(usize, n.label_len), 64)),
            };
            const copy_len: usize = sn.label_len;
            @memcpy(sn.label[0..copy_len], n.label[0..copy_len]);
            self.nodes[self.count] = sn;
            self.count += 1;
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
