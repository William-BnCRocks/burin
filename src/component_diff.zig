//! Keyed edit script between two flat, END-terminated projections. Applying
//! the patches in order to the previous records yields the next ones exactly.
const std = @import("std");

pub const Kind = enum(u32) { insert = 1, remove, move, set_text, set_state, set_style };

pub fn Diff(comptime Element: type, comptime Layout: type, comptime capacity: usize, comptime pool: usize) type {
    return struct {
        pub const Patch = extern struct {
            kind: Kind,
            id: u32,
            index: u32,
            count: u32,
            from: u32 = 0,
            element: ?*const Element = null,
            layout: ?*const Layout = null,
        };
        /// Element, layout and family slices are parallel. All text lies in `strings`.
        pub const Tree = struct {
            elements: []const Element,
            layouts: []const Layout,
            families: []const ?[*:0]const u8,
            strings: []const u8,
            max_width: u16,
            passwords: *const std.StaticBitSet(capacity),
        };
        /// A child of the next tree, with its previous record when it has one.
        const Child = struct { at: u32, old: ?u32 = null, prior: ?u32 = null, stays: bool = false };
        const Former = struct { at: u32, child: ?u32 = null };

        // The tree the host holds.
        var elements: [capacity]Element = undefined;
        var layouts: [capacity]Layout = undefined;
        var families: [capacity]?[*:0]const u8 = undefined;
        var strings: [pool]u8 = undefined;
        var passwords: std.StaticBitSet(capacity) = undefined;
        var held: Tree = undefined;

        var old_spans: [capacity]u32 = undefined;
        var new_spans: [capacity]u32 = undefined;
        // Siblings on one path never outnumber the records.
        var children: [capacity]Child = undefined;
        var children_len: usize = 0;
        var formers: [capacity]Former = undefined;
        var order: [capacity]u32 = undefined;
        var tails: [capacity]u32 = undefined;
        // At most one removal per old record, and a move or insertion with
        // three updates per new one, so the script always fits.
        var patches: [capacity * 5]Patch = undefined;
        var patches_len: usize = 0;

        /// The whole tree, for a host that holds none or another one.
        pub fn replace(next: Tree) []const Patch {
            patches_len = 0;
            push(next, .insert, 0, @intCast(next.elements.len), 0);
            return patches[0..patches_len];
        }

        /// Requires a tree previously passed to `keep`.
        pub fn update(next: Tree) []const Patch {
            patches_len = 0;
            children_len = 0;
            measure(held.elements, &old_spans);
            measure(next.elements, &new_spans);
            node(next, 0, 0);
            return patches[0..patches_len];
        }

        /// Copy the tree, because the caller reuses its buffers.
        pub fn keep(next: Tree) void {
            const n = next.elements.len;
            @memcpy(strings[0..next.strings.len], next.strings);
            for (next.elements, elements[0..n]) |from, *to| {
                to.* = from;
                to.text = rebase(next, from.text);
                to.value = rebase(next, from.value);
            }
            @memcpy(layouts[0..n], next.layouts);
            for (next.families, families[0..n]) |from, *to| to.* = if (from) |family| rebase(next, family) else null;
            passwords = next.passwords.*;
            held = .{
                .elements = elements[0..n],
                .layouts = layouts[0..n],
                .families = families[0..n],
                .strings = strings[0..next.strings.len],
                .max_width = next.max_width,
                .passwords = &passwords,
            };
        }

        fn rebase(from: Tree, text: [*:0]const u8) [*:0]const u8 {
            return @ptrCast(strings[@intFromPtr(text) - @intFromPtr(from.strings.ptr) ..].ptr);
        }

        fn container(element: Element) bool {
            return switch (element.role) {
                .app, .nav, .page, .panel, .column, .row, .card, .form => true,
                else => false,
            };
        }

        /// Records in the subtree starting at each index, including its END.
        fn measure(records: []const Element, spans: *[capacity]u32) void {
            var open: ?u32 = null;
            for (records, 0..) |record, i| {
                if (record.role == .end) {
                    // An open container holds its parent here until it closes.
                    const start = open.?;
                    open = if (spans[start] == capacity) null else spans[start];
                    spans[start] = @intCast(i + 1 - start);
                } else if (container(record)) {
                    spans[i] = open orelse capacity;
                    open = @intCast(i);
                } else spans[i] = 1;
            }
        }

        /// One widget can become the other in place. A different page or a
        /// change of password mode needs new widgets.
        fn same(next: Tree, old: u32, new: u32) bool {
            const a = held.elements[old];
            const b = next.elements[new];
            return a.role == b.role and a.id == b.id and
                held.passwords.isSet(old) == next.passwords.isSet(new) and
                (a.role != .page or equal(a.value, b.value));
        }

        fn equal(a: ?[*:0]const u8, b: ?[*:0]const u8) bool {
            const left = a orelse return b == null;
            return std.mem.orderZ(u8, left, b orelse return false) == .eq;
        }

        fn push(next: Tree, kind: Kind, index: u32, count: u32, new: u32) void {
            patches[patches_len] = .{
                .kind = kind,
                .id = next.elements[new].id,
                .index = index,
                .count = count,
                .element = &next.elements[new],
                .layout = &next.layouts[new],
            };
            patches_len += 1;
        }

        /// Everything before `new` already matches the next tree, so its
        /// index there is also its index in the host.
        fn node(next: Tree, old: u32, new: u32) void {
            const a = held.elements[old];
            const b = next.elements[new];
            if (!equal(a.text, b.text)) push(next, .set_text, new, 1, new);
            if (!equal(a.value, b.value)) push(next, .set_state, new, 1, new);
            if (!std.meta.eql(a.style, b.style) or !std.meta.eql(held.layouts[old], next.layouts[new]) or
                !equal(held.families[old], next.families[new]) or
                (b.role == .app and held.max_width != next.max_width)) push(next, .set_style, new, 1, new);
            if (container(b)) siblings(next, old + 1, old + old_spans[old] - 1, new + 1, new + new_spans[new] - 1);
        }

        fn siblings(next: Tree, old_start: u32, old_end: u32, new_start: u32, new_end: u32) void {
            var old = old_start;
            var new = new_start;
            while (old < old_end and new < new_end and same(next, old, new)) {
                node(next, old, new);
                old += old_spans[old];
                new += new_spans[new];
            }
            if (old == old_end and new == new_end) return;

            const saved = children_len;
            defer children_len = saved;
            const base = new;
            var formers_len: usize = 0;
            while (old < old_end) : (old += old_spans[old]) {
                formers[formers_len] = .{ .at = old };
                formers_len += 1;
            }
            const former = formers[0..formers_len];
            while (new < new_end) : (new += new_spans[new]) {
                children[children_len] = .{ .at = new };
                children_len += 1;
            }
            const group = children[saved..children_len];

            // IDs match exactly. Unnamed siblings pair up by role, in order.
            var first: usize = 0;
            for (group, 0..) |*child, i| {
                while (first < former.len and former[first].child != null) first += 1;
                for (former[first..]) |*candidate| {
                    if (candidate.child != null or !same(next, candidate.at, child.at)) continue;
                    candidate.child = @intCast(i);
                    child.old = candidate.at;
                    break;
                }
            }

            var order_len: usize = 0;
            var at = base;
            for (former) |entry| {
                const span = old_spans[entry.at];
                if (entry.child) |child| {
                    order[order_len] = child;
                    order_len += 1;
                    at += span;
                } else {
                    patches[patches_len] = .{ .kind = .remove, .id = held.elements[entry.at].id, .index = at, .count = span };
                    patches_len += 1;
                }
            }

            settle(group);
            var slot: usize = 0;
            at = base;
            for (group, 0..) |child, i| {
                const old_at = child.old orelse {
                    const span = new_spans[child.at];
                    push(next, .insert, at, span, child.at);
                    @memmove(order[slot + 1 .. order_len + 1], order[slot..order_len]);
                    order[slot] = @intCast(i);
                    order_len += 1;
                    slot += 1;
                    at += span;
                    continue;
                };
                const span = old_spans[old_at];
                if (child.stays) {
                    // Skipped siblings move behind this one later.
                    while (order[slot] != i) : (slot += 1) at += width(group, order[slot]);
                } else {
                    var from = base;
                    var place: usize = 0;
                    while (order[place] != i) : (place += 1) from += width(group, order[place]);
                    if (place < slot) {
                        slot -= 1;
                        at -= span;
                    }
                    push(next, .move, at, span, child.at);
                    patches[patches_len - 1].from = from;
                    @memmove(order[place .. order_len - 1], order[place + 1 .. order_len]);
                    @memmove(order[slot + 1 .. order_len], order[slot .. order_len - 1]);
                    order[slot] = @intCast(i);
                }
                slot += 1;
                at += span;
            }
            for (group) |child| if (child.old) |old_at| node(next, old_at, child.at);
        }

        fn width(group: []const Child, index: u32) u32 {
            const child = group[index];
            return if (child.old) |old| old_spans[old] else new_spans[child.at];
        }

        /// The longest run already in order stays, so the fewest siblings move.
        fn settle(group: []Child) void {
            var len: usize = 0;
            for (group, 0..) |*child, i| {
                const old = child.old orelse continue;
                var low: usize = 0;
                var high = len;
                while (low < high) {
                    const mid = (low + high) / 2;
                    if (group[tails[mid]].old.? < old) low = mid + 1 else high = mid;
                }
                child.prior = if (low == 0) null else tails[low - 1];
                tails[low] = @intCast(i);
                len = @max(len, low + 1);
            }
            var last: ?u32 = if (len == 0) null else tails[len - 1];
            while (last) |i| : (last = group[i].prior) group[i].stays = true;
        }
    };
}
