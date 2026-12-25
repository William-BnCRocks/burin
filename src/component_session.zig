const std = @import("std");
const ui = @import("components.zig");
const controls = @import("component_control.zig");

/// Keep a .{} session at a stable address alongside one State. Reset both
/// together. current() borrows until the next accepted submit or reset.
///
/// Interaction.Model must copy by value. update may only mutate that copy,
/// and must copy any edits it retains. Return null for normal host handling,
/// zero for a local submit, or the ID of a draft consumed by that submit.
/// view may borrow only constants, its model and its View storage. Both
/// types default to .{} and the initial declaration is Application.app.
/// IDs identify records across views. If an ID can change owners without
/// disappearing, provide Interaction.identity(*const Model, u32) u64
/// returning a stable generation. Optional retainsDraft(*const Model, u32)
/// bool keeps a filtered editor alive only while its record still exists.
/// Removing a password input always discards its draft on acceptance.
/// Filtered drafts share 16 KiB for exact field names and checkbox values.
/// If the signatures do not fit, dispatch returns error.Capacity and
/// leaves the displayed view and all drafts intact.
pub fn Session(comptime Application: type) type {
    return struct {
        const Self = @This();
        pub const dynamic = @hasDecl(Application, "Interaction");
        const I = if (dynamic) Application.Interaction else void;
        const filtering = dynamic and @hasDecl(I, "retainsDraft");
        const Frame = struct {
            hidden: if (filtering) Hidden else void = if (filtering) .{} else {},
            model: I.Model = .{},
            storage: I.View = .{},
            app: ui.App = Application.app,
            fn owner(self: *const Frame, id: u32) u64 {
                if (!@hasDecl(I, "identity") or id == 0) return 0;
                return I.identity(&self.model, id);
            }
            fn sameOwner(self: *const Frame, other: *const Frame, id: u32) bool {
                return self.owner(id) == other.owner(id);
            }

            // A filtered editor may still belong to a live record.
            fn retains(self: *const Frame, id: u32) bool {
                return @hasDecl(I, "retainsDraft") and I.retainsDraft(&self.model, id);
            }
        };
        frames: if (dynamic) [2]Frame else void = if (dynamic) .{ .{}, .{} } else {},
        active: if (dynamic) u1 else void = if (dynamic) 0 else {},

        pub fn current(self: *const Self) ui.App {
            return if (dynamic) self.frames[self.active].app else Application.app;
        }

        /// Record generation for mounted controls and drafts hidden by a resize.
        /// Applications that never reuse IDs need no identity callback.
        pub fn owner(self: *const Self, id: u32) u64 {
            return if (dynamic) self.frames[self.active].owner(id) else 0;
        }

        pub fn reset(self: *Self) void {
            if (dynamic) {
                self.active = 0;
                if (filtering) self.frames[0].hidden.count = 0;
                self.frames[0].model = .{};
                self.frames[0].app = Application.app;
            }
        }

        /// Call before State.activate. On false, continue normal activation.
        /// On error, leave the published view, model and State untouched.
        pub fn dispatch(self: *Self, state: *ui.State, id: u32) !bool {
            return self.dispatchChecked(state, id, null);
        }

        /// check(app, state) inspects the reconciled candidate synchronously.
        /// Pass null, a function or a pointer to a struct with a check method.
        /// Do not retain its arguments or reenter this session. Any error
        /// rejects the submit and propagates unchanged.
        pub fn dispatchChecked(self: *Self, state: *ui.State, id: u32, check: anytype) !bool {
            if (!dynamic) return false;
            const old = self.current();
            const hit = controls.target(old, state.page, id, state.viewport_width) orelse return false;
            if (hit.node != .submit or !state.hasControl(old, id)) return false;

            const form = hit.form orelse return error.MissingForm;
            if (hit.node.submit.validate and state.required(form.children) != null) return error.Required;
            if (hit.node.submit.delegate) return false;

            const previous = &self.frames[self.active];
            const next = &self.frames[self.active ^ 1];
            next.model = previous.model;
            const consumed = try I.update(&next.model, id, state, old) orelse return false;
            next.storage = .{};
            next.app = try I.view(&next.model, &next.storage);
            try ui.validate(next.app);

            // Hide rejected edits by ID until the host accepts. State reads
            // scan every slot, so no draft bytes need moving or backing up.
            const old_page = state.page;
            const old_focus = state.focus;
            var ids: [ui.max_fields]u32 = undefined;
            for (&state.entries, &ids) |*entry, *saved| saved.* = entry.id;
            errdefer {
                state.page = old_page;
                state.focus = old_focus;
                for (&state.entries, ids) |*entry, saved| entry.id = saved;
            }
            const page = ui.pageFor(next.app, old.pages[old_page].path);
            state.page = page orelse 0;
            if (filtering) next.hidden.count = 0;
            for (&state.entries) |*entry| {
                const key = entry.id;
                if (key == 0) continue;
                entry.id = 0;
                if (key == consumed or !next.sameOwner(previous, key)) continue;
                const visible = lookup(old, key);
                const before = if (visible) |node|
                    Signature.from(node) orelse continue
                else if (filtering and next.retains(key))
                    previous.hidden.get(key) orelse continue
                else
                    continue;
                if (lookup(next.app, key)) |node| {
                    if (!before.matchesNode(node)) continue;
                    if (node == .select) {
                        for (node.select.options) |option| {
                            if (equal(option.value, entry.text[0..entry.len])) break;
                        } else continue;
                    }
                } else {
                    if (before.kind == .password) continue;
                    if (!filtering or (visible != null and !next.retains(key))) continue;
                    if (!next.hidden.save(key, before)) return error.Capacity;
                }
                entry.id = key;
            }
            if (state.focus != 0 and (page == null or !state.hasControl(next.app, state.focus) or
                !next.sameOwner(previous, state.focus) or !matches(old, next.app, state.focus))) state.focus = 0;
            const T = @TypeOf(check);
            if (T != @TypeOf(null)) {
                if (@typeInfo(T) == .pointer and @typeInfo(@typeInfo(T).pointer.child) == .@"struct") {
                    try check.check(next.app, @as(*const ui.State, state));
                } else {
                    try check(next.app, @as(*const ui.State, state));
                }
            }

            var kept: usize = 0;
            for (&state.entries, 0..) |*entry, i| {
                if (entry.id == 0) continue;
                // State.store stops at the first empty slot.
                if (i != kept) state.entries[kept] = entry.*;
                kept += 1;
            }
            for (state.entries[kept..]) |*entry| {
                if (entry.len != 0) @memset(entry.text[0..entry.len], 0);
                entry.id = 0;
                entry.len = 0;
            }
            self.active ^= 1;
            return true;
        }
    };
}

fn lookup(app: ui.App, id: u32) ?ui.Node {
    for (app.navigation) |link| if (link.id == id) return .{ .link = link };
    for (app.pages) |page| {
        if (controls.find(page.children, id, null, null, null)) |hit| return hit.node;
    }
    return (controls.find(app.panel, id, null, null, null) orelse return null).node;
}

fn matches(old: ui.App, new: ui.App, id: u32) bool {
    return sameControl(lookup(old, id) orelse return false, lookup(new, id) orelse return false);
}

fn equal(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const Signature = struct {
    tag: std.meta.Tag(ui.Node),
    kind: ui.InputKind = .text,
    name: []const u8 = "",
    value: []const u8 = "",

    fn from(node: ui.Node) ?Signature {
        return switch (node) {
            .input => |f| .{ .tag = .input, .kind = f.kind, .name = f.name },
            .textarea => |f| .{ .tag = .textarea, .name = f.name },
            .select => |f| .{ .tag = .select, .name = f.name },
            .checkbox => |f| .{ .tag = .checkbox, .name = f.name, .value = f.value },
            .disclosure => .{ .tag = .disclosure },
            else => null,
        };
    }

    fn matchesNode(self: Signature, node: ui.Node) bool {
        const other = from(node) orelse return false;
        return self.tag == other.tag and self.kind == other.kind and
            equal(self.name, other.name) and equal(self.value, other.value);
    }
};

// Key by ID independently of State compaction. Only write the inactive frame
// before preflight, including when a draft stays hidden across many views.
const Hidden = struct {
    const Slot = struct {
        id: u32,
        tag: std.meta.Tag(ui.Node),
        kind: ui.InputKind,
        start: u16,
        split: u16,
        end: u16,
    };
    slots: [ui.max_fields]Slot = undefined,
    bytes: [16 * 1024]u8 = undefined,
    count: usize = 0,

    fn save(self: *Hidden, id: u32, sig: Signature) bool {
        const start: usize = if (self.count == 0) 0 else self.slots[self.count - 1].end;
        if (sig.name.len > self.bytes.len - start) return false;
        const split = start + sig.name.len;
        if (sig.value.len > self.bytes.len - split) return false;
        const end = split + sig.value.len;
        @memcpy(self.bytes[start..split], sig.name);
        @memcpy(self.bytes[split..end], sig.value);
        self.slots[self.count] = .{
            .id = id,
            .tag = sig.tag,
            .kind = sig.kind,
            .start = @intCast(start),
            .split = @intCast(split),
            .end = @intCast(end),
        };
        self.count += 1;
        return true;
    }

    fn get(self: *const Hidden, id: u32) ?Signature {
        for (self.slots[0..self.count]) |s| {
            if (s.id != id) continue;
            return .{
                .tag = s.tag,
                .kind = s.kind,
                .name = self.bytes[s.start..s.split],
                .value = self.bytes[s.split..s.end],
            };
        }
        return null;
    }
};

fn sameControl(a: ui.Node, b: ui.Node) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    if (Signature.from(a)) |sig| return sig.matchesNode(b);
    return switch (a) {
        .submit => |f| equal(f.name, b.submit.name) and equal(f.value, b.submit.value),
        .link => |l| equal(l.path, b.link.path) and equal(l.query, b.link.query),
        .embed => |e| equal(e.src, b.embed.src),
        .palette_button => true,
        else => false,
    };
}
