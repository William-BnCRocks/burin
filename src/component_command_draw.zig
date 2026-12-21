//! Optional canvas layer. Keep one Controller per ui.input.Input and give
//! actions a distinct surface ID. Use controller.input and call drawOverlay
//! after ui.draw. While open, expose only this surface to
//! accessibility. Route input here first and redraw on a non-null effect
//! (including .none). Forward unhandled events to the ordinary input path.
//! The command runtime owns filtering, bindings, selection and toast timing.
const std = @import("std");
const ui = @import("components.zig");
const kit = @import("kit.zig");
const atlas = @import("atlas.zig");
const theme = @import("theme.zig");
const a11y = @import("a11y.zig");
const Input = ui.input.Input;
const Item = a11y.ActionItem;
const Rect = [4]f32;
const Text = []const u8;

pub const launcher = 1;
pub const dismiss = 2;
pub const query = 3;
pub const body = 5;
pub const first_result = 6;
// Result IDs occupy first_result + the command index. Keep pagination
// outside that range, including for a full 128-item popover.
pub const previous_page = first_result + @import("fuzzy.zig").MAX_COMMANDS;
pub const next_page = previous_page + 1;
pub const previous_results = next_page + 1;
pub const next_results = previous_results + 1;

pub const Controller = struct {
    commands: ui.CommandState = .{ .native_projection = true },
    actions: a11y.ActionSurface,
    first: u32 = 0,
    page_size: u32 = 1,
    browsing_results: bool = false,
    body_start: usize = 0,
    body_end: usize = 0,
    page_back: bool = false,
    last_ms: ?u64 = null,
    pressed: ?u32 = null,
    // A resize can supply the first match between frames, even on a timer tick.
    undrawn_match: u32 = 0,
    launcher_present: bool = false,
    launcher_focused: bool = false,

    pub fn init(surface_id: u32) Controller {
        return .{ .actions = a11y.ActionSurface.init(surface_id) };
    }

    /// The returned input borrows this controller, state and surface. Keep
    /// all three at stable addresses until the input is retired.
    pub fn input(self: *Controller, app: ui.App, state: *ui.State, surface: *a11y.ActionSurface) Input {
        return .{ .app = app, .state = state, .surface = surface, .command_state = &self.commands };
    }

    pub fn mode(self: *const Controller, app: ui.App) u32 {
        return self.commands.get(app, 1, 0);
    }

    /// Schedule ticks only while this is nonzero.
    pub fn remainingMs(self: *const Controller, app: ui.App) u32 {
        return self.commands.get(app, 8, 0);
    }

    /// Call before dispatching input and on timer wakeups, using one monotonic
    /// clock. Sample even when idle so a new notice starts at the push time.
    pub fn advanceTo(self: *Controller, in: *Input, now_ms: u64) !?ui.Effect {
        const previous = self.last_ms orelse now_ms;
        self.last_ms = @max(previous, now_ms);
        return self.tick(in, std.math.cast(u32, now_ms -| previous) orelse std.math.maxInt(u32));
    }

    pub fn tick(self: *Controller, in: *Input, delta_ms: u32) !?ui.Effect {
        if (self.commands.get(in.app, 5, 0) == 0) return null;
        return self.event(in, 6, delta_ms, "");
    }

    fn projectionChanged(self: *const Controller, in: *Input, width: ?f32) bool {
        return self.commands.viewport_width != width or self.commands.page != in.state.page;
    }

    fn resize(self: *Controller, in: *Input, width: ?f32) void {
        // Page and width changes can rebind result indices even when the
        // new list has the same length and enabled flags.
        if (self.projectionChanged(in, width)) {
            self.pressed = null;
            self.actions.publish(&.{});
        }
        const previous = self.commands.selected_id;
        self.commands.resize(in.app, in.state, width);
        if (self.commands.selected_id != previous) self.undrawn_match = self.commands.selected_id;
    }

    /// Raw command protocol. Send event 2 for a complete query replacement.
    pub fn event(self: *Controller, in: *Input, kind: u32, arg: u32, bytes: Text) !?ui.Effect {
        const app = in.app;
        if (self.commands.get(app, 0, 0) == 0) return null;
        const old = self.mode(app);
        const width = in.surface.component_width orelse in.state.viewport_width;
        const changed = self.projectionChanged(in, width);
        if (in.surface.component_width != null or changed) self.resize(in, width);
        if (changed and (kind == 3 or kind == 8)) return .none;
        if (old == 1 and kind == 5 and arg & 255 == 13 and self.undrawn_match != 0) return null;
        const result = self.commands.event(app, in.state, kind, arg, bytes);
        if (result == 0) return null;
        const current = self.mode(app);
        // Query edits and explicit selection are valid without an intervening frame.
        if (old != current or kind == 2 or kind == 8 or
            (kind == 5 and (arg & 255 == 38 or arg & 255 == 40))) self.undrawn_match = 0;
        if (kind != 6 and kind != 7) {
            self.browsing_results = false;
            self.pressed = null;
            in.press = null;
            if (old != current or kind == 2) self.first = 0;
            if (old != current or kind == 3 or (kind == 5 and arg & 255 == 13)) {
                self.body_start = 0;
                self.page_back = false;
            }
            self.actions.publish(&.{});
        }
        if (old != 0 and current == 0) {
            in.state.focus = self.commands.get(app, 9, 0);
            self.launcher_focused = self.launcher_focused and in.state.focus == 0 and result != 2;
        }
        if (current != 0) in.surface.clearFocus();
        defer if (current == 0) {
            in.surface.focusById(in.state.focus) catch in.surface.clearFocus();
        };
        if (result == 2) {
            self.launcher_focused = false;
            return try in.state.activate(app, self.commands.get(app, 10, 0));
        }
        return .none;
    }

    /// Pass lowercase ASCII, Enter 13, Escape 27, Up 38 or Down 40 and
    /// platform.MOD_* bits. Suppress repeat and composing keydowns at source.
    pub fn key(self: *Controller, in: *Input, code: u8, mods: u8, editable: bool) !?ui.Effect {
        if (self.commands.get(in.app, 0, 0) == 0) return null;
        const open = self.mode(in.app) != 0;
        if (!open and !editable and in.state.focus == 0 and self.launcher_focused and mods == 0 and (code == 13 or code == ' ')) return self.invoke(in, launcher);
        // Page Up/Down and Left/Right page the description independently
        // of result selection. Enter still invokes the selected command.
        if (self.mode(in.app) == 2 and mods == 0) switch (code) {
            33, 37 => return try self.invoke(in, previous_page) orelse ui.Effect.none,
            34, 39 => return try self.invoke(in, next_page) orelse ui.Effect.none,
            else => {},
        };
        if (code == 13 and mods == 0) {
            if (self.actions.findById(dismiss)) |close| {
                if (close.focused) return self.invoke(in, dismiss);
            }
        }
        if (self.browsing_results and code == 13 and
            (self.commands.get(in.app, 3, 0) < self.first or
                self.commands.get(in.app, 3, 0) >= self.first + self.page_size)) return .none;
        if (self.mode(in.app) == 1 and mods == 0) switch (code) {
            33 => return try self.invoke(in, previous_results) orelse ui.Effect.none,
            34 => return try self.invoke(in, next_results) orelse ui.Effect.none,
            else => {},
        };
        const arg = @as(u32, code) | (@as(u32, mods & 15) << 8) | @as(u32, if (editable) 4096 else 0);
        return try self.event(in, 5, arg, "") orelse if (open) ui.Effect.none else null;
    }

    /// Pass committed mobile IME text here, or null for scalar backspace.
    pub fn edit(self: *Controller, in: *Input, append: ?Text) !?ui.Effect {
        switch (self.mode(in.app)) {
            0 => return null,
            1 => {},
            else => return .none,
        }
        const old = self.commands.text(in.app, 6, 0);
        var buf: @TypeOf(self.commands.query) = undefined;
        var n = old.len;
        if (n > buf.len) return error.TextTooLong;
        @memcpy(buf[0..n], old);
        if (append) |bytes| {
            if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
            if (bytes.len > buf.len - n) return error.TextTooLong;
            @memcpy(buf[n..][0..bytes.len], bytes);
            n += bytes.len;
        } else {
            if (n == 0) return .none;
            n -= 1;
            while (n > 0 and buf[n] & 0xc0 == 0x80) n -= 1;
        }
        return try self.event(in, 2, 0, buf[0..n]) orelse ui.Effect.none;
    }

    fn discardStaleActions(self: *Controller, in: *Input) bool {
        const width = in.surface.component_width orelse in.state.viewport_width;
        if (!self.projectionChanged(in, width)) return false;
        self.resize(in, width);
        return true;
    }

    /// Invoke a current action after the host validates its generation.
    pub fn invoke(self: *Controller, in: *Input, id: u32) !?ui.Effect {
        if (self.discardStaleActions(in)) return .none;
        const item = self.actions.findById(id) orelse return null;
        if (!item.enabled) return .none;
        // Notice actions follow the fixed IDs. Event 7 always removes the
        // front notice, which may have changed since publication.
        if (id > next_results) {
            if (id - next_results != self.commands.get(in.app, 5, 0)) return .none;
            return self.event(in, 7, 0, "");
        }
        switch (id) {
            launcher => {
                const effect = try self.event(in, 1, 0, "");
                if (effect != null) self.launcher_focused = true;
                return effect;
            },
            dismiss => return self.event(in, 4, 0, ""),
            previous_results, next_results => {
                const count = self.commands.get(in.app, 2, 0);
                const start = if (id == previous_results) self.first -| self.page_size else @min(self.first + self.page_size, count -| self.page_size);
                const end = @min(count, start + self.page_size);
                for (start..end) |i| {
                    if (self.commands.get(in.app, 4, @intCast(i)) != 0) {
                        _ = try self.event(in, 8, @intCast(i), "");
                        break;
                    }
                }
                self.first = start;
                self.browsing_results = true;
                self.pressed = null;
                in.press = null;
                self.actions.publish(&.{});
                return .none;
            },
            previous_page, next_page => {
                self.page_back = id == previous_page;
                if (!self.page_back) self.body_start = self.body_end;
                self.pressed = null;
                in.press = null;
                self.actions.publish(&.{});
                return .none;
            },
            query, body => return .none,
            first_result...previous_page - 1 => return self.event(in, 3, id - first_result, ""),
            else => return null,
        }
    }

    fn hit(self: *const Controller, x: f32, y: f32) ?u32 {
        const items = self.actions.slice();
        var n = items.len;
        while (n > 0) {
            n -= 1;
            if (items[n].containsPoint(x, y)) return items[n].action_id;
        }
        return null;
    }

    /// Use for a completed mobile tap after drag/contact rejection.
    pub fn tap(self: *Controller, in: *Input, x: f32, y: f32) !?ui.Effect {
        if (self.hit(x, y)) |id| return self.invoke(in, id);
        if (self.mode(in.app) != 0) return self.event(in, 4, 0, "");
        self.launcher_focused = false;
        return null;
    }

    /// Pass editable=true when a base text control owns keyboard focus.
    /// For keys missing from DesktopEvent call key directly, once per press.
    pub fn desktop(self: *Controller, in: *Input, e: @import("shell.zig").DesktopEvent, editable: bool) !?ui.Effect {
        if (self.commands.get(in.app, 0, 0) == 0) return null;
        const open = self.mode(in.app) != 0;
        switch (e) {
            .pointer_down => |p| if (p.button == 0) {
                self.pressed = self.hit(p.x, p.y) orelse if (open) 0 else null;
                if (self.pressed != null) {
                    in.press = null;
                    return .none;
                }
                self.launcher_focused = false;
            },
            .pointer_up => |p| if (p.button == 0) {
                const down = self.pressed;
                self.pressed = null;
                if (down) |id| {
                    if (self.discardStaleActions(in)) return .none;
                    if (id == (self.hit(p.x, p.y) orelse 0)) return self.tap(in, p.x, p.y);
                    return .none;
                }
            },
            .text_input, .ime_commit, .clipboard_paste => |bytes| return self.edit(in, bytes),
            .backspace => return self.edit(in, null),
            .key_chord => |k| {
                if (k.key == .backspace and k.mods == 0) return self.edit(in, null);
                if (self.mode(in.app) == 2 and k.mods == 0) switch (k.key) {
                    .arrow_left => return self.key(in, 37, 0, false),
                    .arrow_right => return self.key(in, 39, 0, false),
                    else => {},
                };
                const name = @tagName(k.key);
                if (name.len == 1) return self.key(in, name[0], k.mods, editable);
            },
            .tab_key => |t| {
                if (open) return self.key(in, if (t.shift) 38 else 40, 0, false);
                if (!self.launcher_present) return null;
                if (self.launcher_focused) {
                    // Let native Tab move once. An empty control order leaves
                    // the launcher as the only stop in either direction.
                    const effect = try in.desktop(e);
                    self.launcher_focused = in.state.focus == 0;
                    return effect;
                }
                // Ask native Tab for the opposite endpoint, including offscreen controls.
                const previous = in.state.focus;
                in.state.focus = 0;
                _ = try in.desktop(.{ .tab_key = .{ .shift = !t.shift } });
                const endpoint = in.state.focus;
                in.state.focus = previous;
                in.surface.focusById(previous) catch in.surface.clearFocus();
                if (previous == 0 or previous == endpoint) {
                    in.state.focus = 0;
                    in.surface.clearFocus();
                    self.launcher_focused = true;
                    return .none;
                }
            },
            .scroll_wheel => |w| if (open and w.dy != 0) return self.key(in, if (w.dy > 0) 40 else 38, 0, false),
            .focus_changed, .resize, .close_requested => {
                self.pressed = null;
                return null;
            },
            else => {},
        }
        return if (open) ui.Effect.none else null;
    }

    /// Draw dialogs and notices without reserving a separate launcher.
    pub fn drawOverlay(self: *Controller, in: *Input, vp: @import("viewport.zig").ViewportMetrics, b: *kit.DrawBuilder) !void {
        try self.draw(in, vp, b, .{ 0, 0, 0, 0 });
    }

    /// For hosts that explicitly reserve an extra launcher in logical coordinates.
    pub fn draw(self: *Controller, in: *Input, vp: @import("viewport.zig").ViewportMetrics, b: *kit.DrawBuilder, slot: Rect) !void {
        const app = in.app;
        // Failed and zero-area frames present nothing but keep the focus
        // claim. Only a successful frame without the slot releases it.
        self.launcher_present = false;
        errdefer self.actions.publish(&.{});
        if (self.commands.get(app, 0, 0) == 0) {
            self.launcher_focused = false;
            return self.actions.publish(&.{});
        }
        var area = try vp.usableRect();
        if (try vp.foldPanes()) |panes| area = panes[0];
        if (b.clip_depth >= kit.MAX_CLIP_DEPTH) return error.ClipDepthExceeded;
        b.pushClip(area);
        defer b.popClip();
        area = b.currentClip().?;
        if (area[2] <= 0 or area[3] <= 0) return self.actions.publish(&.{});
        var f: Frame = .{ .app = app, .b = b, .scale = vp.font_scale };
        const c = &self.commands;
        self.resize(in, area[2]);
        const m = self.mode(app);

        const button = ui.resolve(app, .submit, .{});
        const row = @max(dp(button.min_height), f.style(button).lineHeightPx() + 2 * dp(button.padding), 1);
        const launch = kit.intersectRects(slot, area);
        const has_slot = launch[2] > 0 and launch[3] > 0;
        const focused = has_slot and self.launcher_focused and in.state.focus == 0;
        const toast_h = if (c.get(app, 5, 0) != 0) @min(row, area[3] / 4) else 0;
        if (m == 0) {
            if (has_slot) try f.cell(launcher, launch, button, c.text(app, 0, 0), "", true, focused);
        } else {
            in.surface.clearFocus();
            area[3] -= toast_h;
            const anchor = if (in.surface.findById(c.get(app, 7, 0))) |item|
                item.rect
            else if (in.surface.findById(c.get(app, 9, 0))) |opener|
                opener.rect
            else if (has_slot) launch else Rect{ area[0], area[1], area[2], 0 };
            const count = c.get(app, 2, 0);
            const selected = c.get(app, 3, 0);
            const description = if (m == 2) c.text(app, 5, 0) else "";
            const has_body = description.len != 0;
            const width = @min(area[2], row * 12);
            const body_style = ui.resolve(app, .text, .{});
            const base_header: f32 = if (m == 1) 2 else if (has_body) 3 else 1;
            var header: f32 = undefined;
            var h: f32 = undefined;
            var capacity: u32 = undefined;
            var paged = false;
            var paged_results = false;
            // Either pager can reduce body space and require the other pager.
            // Each reservation is added at most once, then layout is stable.
            while (true) {
                header = base_header + @as(f32, if (paged) 1 else 0) + @as(f32, if (paged_results) 1 else 0);
                h = @min(row, area[3] / (header + 1));
                capacity = @intFromFloat(std.math.clamp(@floor(area[3] / h - header + 0.001), 1, dp(a11y.MAX_SURFACE_ACTIONS - 7)));
                const needs_body_pager = paged or (has_body and f.bodyBytes(description, body_style, width, 2 * h) < description.len);
                const needs_result_pager = paged_results or count > capacity;
                if (needs_body_pager == paged and needs_result_pager == paged_results) break;
                paged = needs_body_pager;
                paged_results = needs_result_pager;
            }
            const visible = @min(count, capacity);
            self.page_size = @max(visible, 1);
            self.first = @min(self.first, count - visible);
            if (!self.browsing_results) {
                self.first = @min(self.first, selected);
                if (selected < count and selected >= self.first + visible) self.first = selected - visible + 1;
            }
            const height = @min(area[3], h * (header + dp(visible)));
            const x = area[0] + std.math.clamp(anchor[0] - area[0], 0, area[2] - width);
            const below = anchor[1] + anchor[3];
            const top = if (below + height > area[1] + area[3] and anchor[1] - height >= area[1]) anchor[1] - height else below;
            var y = area[1] + std.math.clamp(top - area[1], 0, area[3] - height);
            try f.box(0, .{ x, y, width, height }, ui.resolve(app, .panel, .{}));
            try f.cell(dismiss, .{ x, y, width, h }, button, c.text(app, 1, 0), "Close", true, m == 2 and c.get(app, 4, selected) == 0);
            y += h;
            if (m == 1) {
                try f.cell(query, .{ x, y, width, h }, ui.resolve(app, .input, .{}), c.text(app, 6, 0), "", true, true);
                y += h;
            } else if (has_body) {
                // Reflow around the current byte on resize. Only a backward
                // turn needs to scan preceding pages; retain no borrowed text.
                if (!paged or self.body_start >= description.len) self.body_start = 0;
                while (self.body_start > 0 and description[self.body_start] & 0xc0 == 0x80) self.body_start -= 1;
                if (self.page_back and self.body_start != 0) {
                    var start: usize = 0;
                    while (true) {
                        const end = start + f.bodyBytes(description[start..], body_style, width, 2 * h);
                        if (end == start or end >= self.body_start) break;
                        start = end;
                    }
                    self.body_start = start;
                }
                self.page_back = false;
                self.body_end = self.body_start + f.bodyBytes(description[self.body_start..], body_style, width, 2 * h);
                try f.cell(body, .{ x, y, width, 2 * h }, body_style, description[self.body_start..self.body_end], "", true, false);
                y += 2 * h;
                if (paged) {
                    const prev = self.body_start != 0;
                    const next = self.body_end > self.body_start and self.body_end < description.len;
                    const disabled = ui.resolve(app, .caption, .{});
                    try f.cell(previous_page, .{ x, y, width / 2, h }, if (prev) button else disabled, "Previous", "", prev, false);
                    try f.cell(next_page, .{ x + width / 2, y, width / 2, h }, if (next) button else disabled, "Next", "", next, false);
                    y += h;
                }
            }
            for (0..visible) |j| {
                const i = self.first + @as(u32, @intCast(j));
                const enabled = c.get(app, 4, i) != 0;
                const active = enabled and i == selected;
                const s = ui.resolve(app, if (!enabled) .caption else if (active) .submit else .link, .{});
                const title = c.text(app, 2, i);
                // Runtime slices may be transient. Copy before asking for the hint.
                var copy: [ui.max_value_bytes]u8 = undefined;
                const n = a11y.utf8SafePrefixLen(title, copy.len);
                @memcpy(copy[0..n], title[0..n]);
                try f.cell(first_result + i, .{ x, y, width, h }, s, copy[0..n], if (enabled) c.text(app, 3, i) else "", enabled, active);
                y += h;
            }
            if (paged_results) {
                const prev = self.first > 0;
                const next = self.first + visible < count;
                const disabled = ui.resolve(app, .caption, .{});
                try f.cell(previous_results, .{ x, y, width / 2, h }, if (prev) button else disabled, "Previous results", "", prev, false);
                try f.cell(next_results, .{ x + width / 2, y, width / 2, h }, if (next) button else disabled, "Next results", "", next, false);
            }
        }
        if (toast_h > 0) {
            const s = ui.resolve(app, if (c.get(app, 6, 0) != 0) .alert else .status, .{});
            const h = toast_h;
            if (m != 0) area[3] += h;
            const notice_action = try std.math.add(u32, next_results, c.get(app, 5, 0));
            try f.cell(notice_action, .{ area[0], area[1] + area[3] - h, area[2], h }, s, c.text(app, 4, 0), "Dismiss", true, false);
        }
        if (b.truncated) return error.BufferFull;
        self.launcher_present = has_slot;
        self.launcher_focused = focused;
        self.actions.publish(f.items[0..f.n]);
        self.actions.clearFocus();
        if (f.focus != 0) try self.actions.focusById(f.focus);
        if (self.undrawn_match != 0 and c.get(app, 15, c.selected) == self.undrawn_match and
            self.actions.findById(first_result + c.selected) != null) self.undrawn_match = 0;
    }
};

fn dp(value: anytype) f32 {
    return @floatFromInt(value);
}
fn color(v: u32) theme.Color {
    var c: theme.Color = undefined;
    inline for (0..4) |i| c[i] = dp((v >> ((3 - i) * 8)) & 255) / 255;
    return c;
}

const Frame = struct {
    app: ui.App,
    b: *kit.DrawBuilder,
    scale: f32,
    items: [a11y.MAX_SURFACE_ACTIONS]Item = undefined,
    n: usize = 0,
    focus: u32 = 0,

    fn style(self: *Frame, s: ui.Resolved) atlas.TextStyle {
        return .{ .px_height = atlas.clampFontPxHeight(@intFromFloat(std.math.clamp(@round(dp(s.font_size) * self.scale), 8, 64))), .color = color(s.foreground), .weight = if (s.weight >= 700) .bold else if (s.weight >= 600) .semibold else if (s.weight >= 500) .medium else .regular };
    }
    fn box(self: *Frame, id: u32, r: Rect, s: ui.Resolved) !void {
        try self.b.rectId(r[0], r[1], r[2], r[3], color(s.background), color(s.border), dp(s.border_width), dp(s.radius), id);
    }
    // On short viewports fit one line by reducing only the description font.
    fn bodyStyle(self: *Frame, s: ui.Resolved, height: f32) atlas.TextStyle {
        var t = self.style(s);
        if (dp(t.px_height) > height + 0.5)
            t.px_height = atlas.clampFontPxHeight(@intFromFloat(@max(0, @floor(height))));
        return t;
    }

    // Use the same glyph advances, word boundaries and line height as
    // DrawBuilder.paragraph. Keep every visible page within its accessibility
    // label and make progress even when one glyph exceeds the available width.
    fn bodyBytes(self: *Frame, text: Text, s: ui.Resolved, width: f32, height: f32) usize {
        const t = self.bodyStyle(s, height);
        const line = @max(dp(t.px_height) + 4, t.lineHeightPx());
        const w = width - 2 * @min(dp(s.padding), width / 4);
        if (w <= 4 or height <= 4) return 0;
        const limit = a11y.utf8SafePrefixLen(text, @sizeOf(@FieldType(Item, "label")));
        var pos: usize = 0;
        var y: f32 = 0;
        while (pos < limit and y + dp(t.px_height) <= height + 0.5 and y < 8 * line) : (y += line) {
            while (pos < limit and text[pos] == ' ') pos += 1;
            const start = pos;
            var word = pos;
            var used: f32 = 0;
            var prev: ?u21 = null;
            while (pos < limit and text[pos] != '\n') {
                const step = atlas.decodeOneUtf8(text[pos..]);
                used += self.b.atlas.measureCodepointStep(prev, step.cp, t);
                if (used > w and pos != start) {
                    if (word > start) pos = word;
                    break;
                }
                if (text[pos] == ' ') word = pos;
                prev = step.cp;
                pos += step.len;
            }
            while (pos < limit and text[pos] == ' ') pos += 1;
            if (pos < limit and text[pos] == '\n') pos += 1;
        }
        return pos;
    }

    fn cell(self: *Frame, id: u32, bounds: Rect, s: ui.Resolved, title: Text, hint: Text, enabled: bool, active: bool) !void {
        const r = kit.intersectRects(bounds, self.b.currentClip().?);
        if (r[2] <= 0 or r[3] <= 0) return;
        try self.box(id, r, s);
        const t = if (id == body) self.bodyStyle(s, r[3]) else self.style(s);
        const pad = @min(dp(s.padding), r[2] / 4);
        const width = r[2] - 2 * pad;
        const tail = @min(width * 0.45, self.b.atlas.measureTextStyled(hint, t));
        const y = r[1] + @max(0, (r[3] - t.lineHeightPx()) / 2);
        if (id == body) {
            _ = try self.b.paragraph(r[0] + pad, r[1], width, r[3], title, t, 8);
        } else {
            const w = @max(0, width - tail - if (tail > 0) dp(t.px_height) / 2 else @as(f32, 0));
            const offset = if (id == query) @min(0, w - self.b.atlas.measureTextStyled(title, t)) else 0;
            try self.b.emitTextStyled(title, r[0] + pad + offset, y, t, .{ r[0] + pad, r[1], w, r[3] });
            if (tail > 0) {
                const x = r[0] + r[2] - pad - tail;
                try self.b.emitTextStyled(hint, x, y, t, .{ x, r[1], tail, r[3] });
            }
        }
        if (active) {
            try self.b.focusRing(r[0], r[1], r[2], r[3], dp(s.radius), color((self.app.tokens orelse ui.Tokens{}).focusColor()));
            if (self.focus == 0) self.focus = id;
        }
        if (enabled and id != body) self.b.registerCursor(r[0], r[1], r[2], r[3], if (id == query) .text else .pointer);
        const caps: u16 = if (id == body) Item.CAP_INSPECT else if (id == query) Item.DEFAULT_UI_INPUT_CAPS else if (enabled) Item.DEFAULT_UI_BUTTON_CAPS else 0;
        var buf: [128]u8 = undefined;
        const prefix: Text = switch (id) {
            query => "Search ",
            dismiss => "Close ",
            next_results + 1...std.math.maxInt(u32) => "Dismiss ",
            else => "",
        };
        @memcpy(buf[0..prefix.len], prefix);
        const n = @min(title.len, buf.len - prefix.len);
        @memcpy(buf[prefix.len..][0..n], title[0..n]);
        self.items[self.n] = Item.initWithCaps(id, buf[0 .. prefix.len + n], caps, enabled, r);
        self.items[self.n].checked = active and id >= first_result;
        self.n += 1;
    }
};

test "launcher, committed UTF-8, clipped selection and control activation" {
    const t = std.testing;
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    var buf: [1024]@import("instance.zig").Instance = undefined;
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    const vp = try @import("viewport.zig").ViewportMetrics.desktop(300, 140, 1);
    var surface = a11y.ActionSurface.init(1);
    var state: ui.State = .{};
    var in: Input = .{ .app = .{ .name = "Test", .pages = &.{ .{ .title = "Home", .path = "/", .children = &.{.{ .link = .{ .id = 1, .label = "Next", .path = "/next" } }} }, .{ .title = "Next", .path = "/next", .children = &.{} } } }, .state = &state, .surface = &surface };
    var c = Controller.init(2);
    const slot: Rect = .{ 10, 10, 120, 44 };
    try c.draw(&in, vp, &b, slot);
    try t.expectEqual(0, c.actions.count);
    in.app.commands = &.{
        .{ .id = 10, .title = "One", .action = .{ .activate = 1 } },
        .{ .id = 11, .title = "Two", .action = .{ .activate = 1 } },
        .{ .id = 12, .title = "Three", .action = .{ .activate = 1 } },
    };
    try c.draw(&in, vp, &b, slot);
    _ = try c.desktop(&in, .{ .pointer_down = .{ .x = 30, .y = 30, .button = 0 } }, false);
    _ = try c.desktop(&in, .{ .pointer_up = .{ .x = 30, .y = 30, .button = 0 } }, false);
    try t.expectEqual(1, c.mode(in.app));
    _ = try c.desktop(&in, .{ .ime_commit = "é" }, false);
    try t.expectEqualStrings("é", c.commands.text(in.app, 6, 0));
    _ = try c.desktop(&in, .backspace, false);
    try t.expectEqualStrings("", c.commands.text(in.app, 6, 0));
    _ = try c.key(&in, 40, 0, false);
    try c.draw(&in, vp, &b, slot);
    try t.expect(c.actions.findById(query).?.canFocus());
    try t.expect(c.actions.findById(first_result) == null);
    const item = c.actions.findById(first_result + 1).?;
    try t.expect(item.rect[1] + item.rect[3] <= 140);
    const p = item.centerLogical();
    const effect = (try c.tap(&in, p[0], p[1])).?;
    try t.expect(effect == .navigate);
    try t.expectEqual(1, state.page);
    try t.expectEqual(0, b.clip_depth);
    try t.expect(try c.tick(&in, 10) == null);
}

test "touch and keyboard page a long popover without losing UTF-8, focus or the selected action" {
    const t = std.testing;
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    var buf: [1024]@import("instance.zig").Instance = undefined;
    const vp = try @import("viewport.zig").ViewportMetrics.desktop(205, 228, 1);
    const slot: Rect = .{ 10, 10, 120, 44 };
    const sample = "A narrow column wraps by words.\nA very long word: 123456789012345678901234567890123456789012345678901234567890" ++
        "\nLast line " ++ "\xc3\xa9\xe6\xbc\xa2" ++ " and another line for the next page.\nEnd.";
    var text: [4096]u8 = @splat('x');
    @memcpy(text[0..sample.len], sample);
    @memcpy(text[4091..], "\xc3\xa9\xe6\xbc\xa2");
    var surface = a11y.ActionSurface.init(1);
    var state: ui.State = .{};
    var in: Input = .{ .app = .{
        .name = "Test",
        .pages = &.{.{ .title = "Home", .path = "/", .children = &.{} }},
        .commands = &.{
            .{ .id = 1, .title = "Details", .action = .{ .popover = .{ .title = "Details", .body = &text, .items = &.{2} } } },
            .{ .id = 2, .title = "Save", .action = .{ .toast = .{ .title = "Saved" } } },
        },
    }, .state = &state, .surface = &surface };
    var c = Controller.init(2);
    _ = try c.event(&in, 1, 0, "");
    _ = try c.event(&in, 3, 0, "");
    var pos: usize = 0;
    var pages: usize = 0;
    while (true) {
        var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
        try c.draw(&in, vp, &b, slot);
        const part = c.actions.findById(body).?;
        const label = part.labelSlice();
        try t.expect(label.len > 0 and std.unicode.utf8ValidateSlice(label));
        try t.expectEqualStrings(text[pos..][0..label.len], label);
        try t.expect(!part.canInvoke() and part.enabled);
        try t.expectEqual(pos != 0, c.actions.findById(previous_page).?.enabled);
        try t.expect(c.actions.findById(first_result).?.focused);
        try t.expectEqual(2, c.mode(in.app));
        try t.expectEqual(0, c.remainingMs(in.app));
        pos += label.len;
        pages += 1;
        const next = c.actions.findById(next_page).?;
        const point = next.centerLogical();
        if (!next.enabled) {
            _ = try c.tap(&in, point[0], point[1]);
            try t.expectEqual(2, c.mode(in.app));
            break;
        }
        const e = (try c.tap(&in, point[0], point[1])).?;
        try t.expect(e == .none);
    }
    try t.expectEqual(text.len, pos);
    try t.expect(pages >= 64);
    while (pages > 1) : (pages -= 1) {
        const end = c.body_start;
        _ = try c.desktop(&in, .{ .key_chord = .{ .key = .arrow_left, .mods = 0 } }, false);
        var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
        try c.draw(&in, vp, &b, slot);
        try t.expectEqual(end, c.body_end);
    }
    try t.expectEqual(0, c.body_start);
    _ = try c.key(&in, 34, 0, false);
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try c.draw(&in, vp, &b, slot);
    try t.expect(c.body_start > 0);
    _ = try c.key(&in, 13, 0, false);
    try t.expectEqual(0, c.mode(in.app));
    try t.expect(c.remainingMs(in.app) > 0);
}

test "raw keys open and close a disabled popover with a fitted description line" {
    const t = std.testing;
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    var buf: [1024]@import("instance.zig").Instance = undefined;
    var vp = try @import("viewport.zig").ViewportMetrics.desktop(240, 60, 1);
    vp.font_scale = 2;
    var surface = a11y.ActionSurface.init(1);
    var state: ui.State = .{};
    var in: Input = .{ .app = .{
        .name = "Test",
        .pages = &.{.{ .title = "Home", .path = "/", .children = &.{} }},
        .commands = &.{
            .{ .id = 1, .title = "Details", .action = .{ .popover = .{ .title = "Details", .body = "First\nSecond", .items = &.{2} } } },
            .{ .id = 2, .title = "Save", .enabled = false, .action = .{ .toast = .{ .title = "Saved" } } },
        },
    }, .state = &state, .surface = &surface };
    var c = Controller.init(2);
    _ = try c.key(&in, 'k', @import("platform.zig").MOD_CTRL, false);
    _ = try c.key(&in, 13, 0, false);
    for ([_]Text{ "First\n", "Second" }, 0..) |expected, i| {
        if (i != 0) _ = try c.key(&in, 34, 0, false);
        var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
        try c.draw(&in, vp, &b, .{ 0, 0, 120, 44 });
        try t.expect(c.actions.findById(dismiss).?.focused);
        try t.expect(!c.actions.findById(first_result).?.enabled);
        const part = c.actions.findById(body).?;
        try t.expectEqualStrings(expected, part.labelSlice());
        var f: Frame = .{ .app = in.app, .b = &b, .scale = vp.font_scale };
        const s = ui.resolve(in.app, .text, .{});
        try t.expectEqual(0, f.bodyBytes(expected, s, 240, 5));
        const size = try b.paragraph(0, 0, 240, part.rect[3], expected, f.bodyStyle(s, part.rect[3]), 8);
        try t.expect(size[0] > 0);
    }
    _ = try c.key(&in, 27, 0, false);
    try t.expectEqual(0, c.mode(in.app));
}

test "notice expiry before release cannot dismiss the older notice" {
    const t = std.testing;
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    var buf: [1024]@import("instance.zig").Instance = undefined;
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    const vp = try @import("viewport.zig").ViewportMetrics.desktop(300, 200, 1);
    const slot: Rect = .{ 0, 0, 120, 44 };
    var surface = a11y.ActionSurface.init(1);
    var state: ui.State = .{};
    var in: Input = .{ .app = .{
        .name = "Test",
        .pages = &.{.{ .title = "Home", .path = "/", .children = &.{} }},
        .commands = &.{
            .{ .id = 1, .title = "Long", .action = .{ .toast = .{ .title = "Same", .ttl_ms = 500 } } },
            .{ .id = 2, .title = "Short", .action = .{ .toast = .{ .title = "Same", .ttl_ms = 50 } } },
        },
    }, .state = &state, .surface = &surface };
    var c = Controller.init(2);
    for (0..2) |i| {
        _ = try c.advanceTo(&in, 1000 + i * 100);
        _ = try c.event(&in, 1, 0, "");
        _ = try c.event(&in, 3, @intCast(i), "");
    }
    try c.draw(&in, vp, &b, slot);
    const stale = c.actions.slice()[1].action_id;
    const p = c.actions.slice()[1].centerLogical();
    _ = try c.desktop(&in, .{ .pointer_down = .{ .x = p[0], .y = p[1], .button = 0 } }, false);
    _ = try c.advanceTo(&in, 1150);
    _ = try c.invoke(&in, stale);
    try t.expectEqual(350, c.remainingMs(in.app));
    try c.draw(&in, vp, &b, slot);
    const current = c.actions.slice()[1].action_id;
    try t.expect(current != stale);
    _ = try c.desktop(&in, .{ .pointer_up = .{ .x = p[0], .y = p[1], .button = 0 } }, false);
    try t.expectEqual(350, c.remainingMs(in.app));
    _ = try c.advanceTo(&in, 1160);
    _ = try c.invoke(&in, current);
    try t.expectEqual(0, c.remainingMs(in.app));
}

test "touch pages every palette and popover result including disabled pages" {
    const t = std.testing;
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    var buf: [2048]@import("instance.zig").Instance = undefined;
    const vp = try @import("viewport.zig").ViewportMetrics.desktop(300, 140, 1);
    const slot: Rect = .{ 0, 0, 100, 44 };
    var commands: [128]ui.Command = undefined;
    var ids: [127]u32 = undefined;
    for (&commands, 0..) |*cmd, i| {
        cmd.* = .{ .id = @intCast(i + 1), .title = "Entry", .enabled = i == 0 or i > 8, .action = .{ .toast = .{ .title = "Done" } } };
        if (i > 0) ids[i - 1] = @intCast(i + 1);
    }
    commands[0].action = .{ .popover = .{ .title = "Details", .body = "One\nTwo\nThree\nFour\nFive\nSix\nSeven\nEight", .items = &ids } };
    var surface = a11y.ActionSurface.init(1);
    var state: ui.State = .{};
    var in: Input = .{ .app = .{
        .name = "Test",
        .pages = &.{.{ .title = "Home", .path = "/", .children = &.{} }},
        .commands = &commands,
    }, .state = &state, .surface = &surface };
    var c = Controller.init(2);
    _ = try c.event(&in, 1, 0, "");
    for (0..2) |variant| {
        if (variant == 1) _ = try c.event(&in, 3, 0, "");
        const count: usize = if (variant == 0) 128 else 127;
        // Initial keyboard selection can skip disabled leading entries.
        // Touch can still inspect those entries by paging backward.
        while (true) {
            var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
            try c.draw(&in, vp, &b, slot);
            const prev = c.actions.findById(previous_results).?;
            if (!prev.enabled) break;
            const p = prev.centerLogical();
            _ = try c.tap(&in, p[0], p[1]);
        }
        if (variant == 0) {
            _ = try c.key(&in, 34, 0, false);
            try t.expect(c.first > 0);
            var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
            try c.draw(&in, vp, &b, slot);
            _ = try c.key(&in, 33, 0, false);
            try t.expectEqual(0, c.first);
        } else {
            const p = c.actions.findById(next_page).?.centerLogical();
            _ = try c.tap(&in, p[0], p[1]);
            try t.expect(c.body_start > 0);
        }
        const description_start = c.body_start;
        var seen: [128]bool = @splat(false);
        var pages: usize = 0;
        while (true) {
            var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
            try c.draw(&in, vp, &b, slot);
            for (c.actions.slice()) |item| {
                try t.expect(item.rect[1] + item.rect[3] <= 140.01);
                if (item.action_id >= first_result and item.action_id < previous_page)
                    seen[item.action_id - first_result] = true;
            }
            try t.expectEqual(description_start, c.body_start);
            const next = c.actions.findById(next_results).?;
            try t.expect(next.canInvoke() == next.enabled);
            const selected = c.commands.get(in.app, 3, 0);
            if (selected < c.first or selected >= c.first + c.page_size) {
                _ = try c.key(&in, 13, 0, false);
                try t.expectEqual(@as(u32, @intCast(variant + 1)), c.mode(in.app));
            }
            pages += 1;
            if (!next.enabled) break;
            const p = next.centerLogical();
            _ = try c.tap(&in, p[0], p[1]);
            try t.expectEqual(@as(u32, @intCast(variant + 1)), c.mode(in.app));
            try t.expectEqual(0, c.remainingMs(in.app));
            try t.expect(pages <= 128);
        }
        for (seen[0..count]) |visited| try t.expect(visited);
        // Move back by touch, then return keyboard selection to the visible page.
        const old = c.first;
        const prev = c.actions.findById(previous_results).?.centerLogical();
        _ = try c.tap(&in, prev[0], prev[1]);
        try t.expect(c.first < old);
        _ = try c.key(&in, 38, 0, false);
        var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
        try c.draw(&in, vp, &b, slot);
        const selected = c.commands.get(in.app, 3, 0);
        try t.expect(c.actions.findById(first_result + selected).?.focused or variant == 0);
        if (variant == 0) {
            // A new query resets browsing and pagination to the filtered list.
            _ = try c.event(&in, 2, 0, "Missing");
            b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
            try c.draw(&in, vp, &b, slot);
            try t.expectEqual(0, c.first);
            try t.expect(c.actions.findById(next_results) == null);
            _ = try c.event(&in, 2, 0, "");
        }
    }
    // Touch activates the final popover item without a keyboard or wheel.
    const selected = c.commands.get(in.app, 3, 0);
    const p = c.actions.findById(first_result + selected).?.centerLogical();
    _ = try c.tap(&in, p[0], p[1]);
    try t.expectEqual(0, c.mode(in.app));
    try t.expect(c.remainingMs(in.app) > 0);
}

test "Enter invokes focused Close for empty and disabled popovers and enabled results" {
    const t = std.testing;
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    var buf: [1024]@import("instance.zig").Instance = undefined;
    const vp = try @import("viewport.zig").ViewportMetrics.desktop(300, 220, 1);
    var surface = a11y.ActionSurface.init(1);
    var state: ui.State = .{};
    var commands = [_]ui.Command{
        .{ .id = 1, .title = "Details", .action = .{ .popover = .{ .title = "Details", .items = &.{} } } },
        .{ .id = 2, .title = "Save", .enabled = false, .action = .{ .toast = .{ .title = "Saved" } } },
    };
    var in: Input = .{ .app = .{
        .name = "Test",
        .pages = &.{.{ .title = "Home", .path = "/", .children = &.{} }},
        .commands = &commands,
    }, .state = &state, .surface = &surface };
    var c = Controller.init(2);
    for (0..3) |variant| {
        if (variant > 0) commands[0].action.popover.items = &.{2};
        commands[1].enabled = variant == 2;
        _ = try c.event(&in, 1, 0, "");
        _ = try c.event(&in, 3, 0, "");
        var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
        try c.draw(&in, vp, &b, .{ 0, 0, 100, 44 });
        try t.expectEqual(variant != 2, c.actions.findById(dismiss).?.focused);
        _ = try c.key(&in, 13, 0, false);
        try t.expectEqual(0, c.mode(in.app));
        try t.expectEqual(variant == 2, c.remainingMs(in.app) > 0);
    }
}

test "canvas edits reject oversize queries and preserve valid Unicode edits" {
    const t = std.testing;
    var surface = a11y.ActionSurface.init(1);
    var state: ui.State = .{};
    var in: Input = .{ .app = .{
        .name = "Test",
        .pages = &.{.{ .title = "Home", .path = "/", .children = &.{} }},
        .commands = &.{.{ .id = 1, .title = "Entry", .action = .{ .toast = .{ .title = "Done" } } }},
    }, .state = &state, .surface = &surface };
    var c = Controller.init(2);
    _ = try c.event(&in, 1, 0, "");
    const oversized: [257]u8 = @splat('x');
    try t.expectError(error.TextTooLong, c.edit(&in, &oversized));
    try t.expectEqualStrings("", c.commands.text(in.app, 6, 0));
    try t.expectEqual(1, c.commands.get(in.app, 2, 0));
    var boundary: [256]u8 = @splat('a');
    boundary[254] = 0xc3;
    boundary[255] = 0xa9;
    _ = try c.edit(&in, &boundary);
    try t.expectEqualStrings(&boundary, c.commands.text(in.app, 6, 0));
    try t.expectError(error.TextTooLong, c.edit(&in, "z"));
    try t.expectEqualStrings(&boundary, c.commands.text(in.app, 6, 0));
    _ = try c.edit(&in, null);
    try t.expectEqualStrings(boundary[0..254], c.commands.text(in.app, 6, 0));
    _ = try c.edit(&in, "z");
    try t.expectEqual(255, c.commands.text(in.app, 6, 0).len);
    try t.expectError(error.InvalidUtf8, c.edit(&in, "\xff"));
    try t.expectEqual(255, c.commands.text(in.app, 6, 0).len);
}

test "canvas shortcuts reach all controls in nested closed disclosures while web waits for visibility" {
    const t = std.testing;
    const app: ui.App = .{ .name = "Test", .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
        .{ .disclosure = .{ .summary = "Outer", .children = &.{
            .{ .disclosure = .{ .summary = "Inner", .children = &.{
                .{ .link = .{ .id = 1, .label = "Home", .path = "/" } },
                .{ .form = .{ .action = "/save", .children = &.{
                    .{ .checkbox = .{ .id = 2, .name = "flag", .label = "Flag" } },
                    .{ .select = .{ .id = 3, .name = "choice", .label = "Choice", .options = &.{.{ .label = "One", .value = "1" }} } },
                    .{ .submit = .{ .id = 4, .label = "Save", .name = "intent", .value = "save" } },
                } } },
            } } },
        } } },
    } }}, .commands = &.{
        .{ .id = 11, .title = "Home", .binding = .{ .key = 'a' }, .action = .{ .activate = 1 } },
        .{ .id = 12, .title = "Flag", .binding = .{ .key = 'b' }, .action = .{ .activate = 2 } },
        .{ .id = 13, .title = "Choice", .binding = .{ .key = 'c' }, .action = .{ .activate = 3 } },
        .{ .id = 14, .title = "Save", .binding = .{ .key = 'd' }, .action = .{ .activate = 4 } },
    } };
    try ui.validate(app);
    var state: ui.State = .{};
    var canvas = Controller.init(1);
    var web: ui.CommandState = .{};
    for (app.commands) |cmd| {
        const key: u32 = 512 | @as(u32, cmd.binding.?.key);
        try t.expectEqual(0, web.event(app, &state, 5, key, ""));
        try t.expectEqual(2, canvas.commands.event(app, &state, 5, key, ""));
        try t.expectEqual(cmd.action.activate, canvas.commands.activation);
    }
}

test "short popover body remains reachable after result pager reduces row height" {
    const t = std.testing;
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    var buf: [2048]@import("instance.zig").Instance = undefined;
    var surface = a11y.ActionSurface.init(1);
    var state: ui.State = .{};
    const description = "One\nTwo\nThree";
    var in: Input = .{ .app = .{
        .name = "Test",
        .pages = &.{.{ .title = "Home", .path = "/", .children = &.{} }},
        .commands = &.{
            .{ .id = 1, .title = "Details", .action = .{ .popover = .{ .title = "Details", .body = description, .items = &.{ 2, 3, 4 } } } },
            .{ .id = 2, .title = "First", .action = .{ .toast = .{ .title = "Done" } } },
            .{ .id = 3, .title = "Second", .action = .{ .toast = .{ .title = "Done" } } },
            .{ .id = 4, .title = "Third", .action = .{ .toast = .{ .title = "Done" } } },
        },
    }, .state = &state, .surface = &surface };
    const vp = try @import("viewport.zig").ViewportMetrics.desktop(300, 130, 1);
    var c = Controller.init(2);
    _ = try c.event(&in, 1, 0, "");
    _ = try c.event(&in, 3, 0, "");
    var offset: usize = 0;
    var pages: usize = 0;
    while (true) {
        var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
        try c.draw(&in, vp, &b, .{ 0, 0, 100, 44 });
        try t.expect(c.actions.findById(next_results) != null);
        const label = c.actions.findById(body).?.labelSlice();
        try t.expect(label.len != 0);
        try t.expectEqualStrings(description[offset..][0..label.len], label);
        offset += label.len;
        pages += 1;
        if (offset == description.len) break;
        const next = c.actions.findById(next_page) orelse return error.MissingDescriptionPager;
        try t.expect(next.enabled);
        const point = next.centerLogical();
        _ = try c.tap(&in, point[0], point[1]);
        try t.expect(pages < description.len);
    }
    try t.expect(pages > 1);
    const point = c.actions.findById(previous_page).?.centerLogical();
    _ = try c.tap(&in, point[0], point[1]);
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try c.draw(&in, vp, &b, .{ 0, 0, 100, 44 });
    try t.expectEqual(0, c.body_start);
}

test "Tab retains the only launcher or moves once to the nearest canvas control" {
    const t = std.testing;
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    var buf: [1024]@import("instance.zig").Instance = undefined;
    const vp = try @import("viewport.zig").ViewportMetrics.desktop(300, 140, 1);
    for ([_]bool{ false, true }) |reverse| {
        var surface = a11y.ActionSurface.init(1);
        var state: ui.State = .{};
        var in: Input = .{ .app = .{
            .name = "Test",
            .pages = &.{.{ .title = "Home", .path = "/", .children = &.{.{ .heading = "Read only" }} }},
            .commands = &.{.{ .id = 1, .title = "Entry", .action = .{ .toast = .{ .title = "Done" } } }},
        }, .state = &state, .surface = &surface };
        var c = Controller.init(2);
        const tab = @import("shell.zig").DesktopEvent{ .tab_key = .{ .shift = reverse } };
        try t.expect(try c.desktop(&in, tab, false) == null);
        _ = try c.key(&in, 'k', 2, false);
        try t.expectEqual(1, c.mode(in.app));
        _ = try c.key(&in, 27, 0, false);
        try t.expect(!c.launcher_focused);
        var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
        try c.draw(&in, vp, &b, .{ 10, 10, 120, 44 });
        for (0..2) |_| {
            if (try c.desktop(&in, tab, false) == null) _ = try in.desktop(tab);
            try t.expect(c.launcher_focused);
            try t.expectEqual(0, state.focus);
        }
        try t.expect(try c.key(&in, 13, 0, false) != null);
        try t.expectEqual(1, c.mode(in.app));
        _ = try c.key(&in, 27, 0, false);
        try t.expect(c.launcher_focused);

        in.app.navigation = &.{
            .{ .id = 2, .label = "Home", .path = "/" },
            .{ .id = 3, .label = "Next", .path = "/next" },
        };
        const order = if (reverse) [_]u32{ 3, 2, 0 } else [_]u32{ 2, 3, 0 };
        for (order) |id| {
            if (try c.desktop(&in, tab, false) == null) _ = try in.desktop(tab);
            try t.expectEqual(id, state.focus);
            try t.expectEqual(id == 0, c.launcher_focused);
        }
        try c.drawOverlay(&in, vp, &b);
        try t.expect(!c.launcher_focused);
        try t.expect(try c.desktop(&in, tab, false) == null);
    }
}

test "canvas Enter waits for a resize-discovered match to be drawn or explicitly selected" {
    const t = std.testing;
    const app: ui.App = .{ .name = "Test", .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
        ui.arrange(.{ .visible_below = 500 }, .{ .column = &.{.{ .link = .{ .id = 1, .label = "Narrow", .path = "/" } }} }),
    } }}, .commands = &.{
        .{ .id = 10, .title = "Narrow", .binding = .{ .key = 'j' }, .action = .{ .activate = 1 } },
        .{ .id = 11, .title = "Notice", .binding = .{ .key = 'n' }, .action = .{ .toast = .{ .title = "Notice" } } },
    } };
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    var buf: [1024]@import("instance.zig").Instance = undefined;
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    const vp = try @import("viewport.zig").ViewportMetrics.desktop(400, 400, 1);
    for (0..4) |variant| {
        var surface = a11y.ActionSurface.init(1);
        var state: ui.State = .{};
        var c = Controller.init(2);
        var in = c.input(app, &state, &surface);
        surface.component_width = 800;
        if (variant == 1) _ = try c.key(&in, 'n', 2, false);
        _ = try c.event(&in, 1, 0, "");
        _ = try c.edit(&in, "Narrow");
        try t.expectEqual(0, c.commands.count);
        try t.expect((try c.key(&in, 13, 0, false)).? == .none);
        surface.component_width = 400;
        if (variant == 1) try t.expect((try c.tick(&in, 1)).? == .none);
        if (variant == 2) {
            surface.component_width = null;
            state.setViewportWidth(app, 400);
            try t.expect(try c.event(&in, 99, 0, "") == null);
        }
        for (0..2) |_| {
            try t.expect((try c.key(&in, 13, 0, false)).? == .none);
            try t.expectEqual(1, c.mode(app));
            try t.expectEqual(0, c.commands.activation);
        }
        switch (variant) {
            0 => try c.drawOverlay(&in, vp, &b),
            1 => _ = try c.key(&in, 40, 0, false),
            2 => _ = try c.edit(&in, null),
            else => {
                _ = try c.key(&in, 27, 0, false);
                try t.expect((try c.key(&in, 'j', 2, false)).? == .navigate);
                continue;
            },
        }
        try t.expect((try c.key(&in, 13, 0, false)).? == .navigate);
        try t.expectEqual(1, c.commands.activation);
    }
}

test "canvas page changes retire pressed and accessible rows at the same width" {
    const t = std.testing;
    const app: ui.App = .{
        .name = "Test",
        .navigation = &.{ .{ .id = 2, .label = "A", .path = "/" }, .{ .id = 3, .label = "B", .path = "/b" } },
        .pages = &.{
            .{ .title = "A", .path = "/", .children = &.{
                ui.arrange(.{ .visible_from = 500 }, .{ .column = &.{.{ .link = .{ .id = 1, .label = "Wide", .path = "/" } }} }),
            } },
            .{ .title = "B", .path = "/b", .children = &.{} },
        },
        .commands = &.{
            .{ .id = 10, .title = "Wide", .action = .{ .activate = 1 } },
            .{ .id = 11, .title = "A", .action = .{ .activate = 2 } },
            .{ .id = 12, .title = "B", .action = .{ .activate = 3 } },
        },
    };
    try ui.validate(app);
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    var buf: [1024]@import("instance.zig").Instance = undefined;
    const vp = try @import("viewport.zig").ViewportMetrics.desktop(400, 600, 1);
    const Case = enum { redraw, release, accessible, indexed, same_row, unchanged };
    for (std.enums.values(Case)) |case| {
        var surface = a11y.ActionSurface.init(1);
        surface.component_width = 400;
        var state: ui.State = .{};
        var c = Controller.init(2);
        var in = c.input(app, &state, &surface);
        var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
        _ = try c.event(&in, 1, 0, "");
        // Filtering to B leaves the same action IDs and flags on both pages.
        if (case == .same_row) _ = try c.edit(&in, "B");
        try c.drawOverlay(&in, vp, &b);
        const index: u32 = if (case == .same_row) 0 else 1;
        const row = first_result + index;
        const generation = c.actions.generation;
        const point = c.actions.findById(row).?.centerLogical();
        try t.expectEqual(12, c.commands.get(app, 15, index));
        _ = try c.desktop(&in, .{ .pointer_down = .{ .x = point[0], .y = point[1], .button = 0 } }, false);
        try t.expectEqual(row, c.pressed.?);
        if (case != .unchanged) state.page = 1;
        if (case == .redraw or case == .same_row or case == .unchanged) {
            b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
            try c.drawOverlay(&in, vp, &b);
            try t.expectEqual(row, c.hit(point[0], point[1]).?);
        }
        const effect = switch (case) {
            .accessible => try c.invoke(&in, row),
            .indexed => try c.event(&in, 3, index, ""),
            else => try c.desktop(&in, .{ .pointer_up = .{ .x = point[0], .y = point[1], .button = 0 } }, false),
        };
        if (case == .unchanged) {
            try t.expect(effect.? == .navigate);
            try t.expectEqual(3, c.commands.activation);
            continue;
        }
        try t.expect(effect.? == .none);
        try t.expectEqual(1, state.page);
        try t.expectEqual(1, c.mode(app));
        try t.expectEqual(0, c.commands.activation);
        try t.expectEqual(@as(u32, if (case == .same_row) 12 else 11), c.commands.get(app, 15, index));
        try t.expect(c.pressed == null);
        try t.expect(c.actions.generation != generation);
        if (case != .redraw and case != .same_row) try t.expectEqual(0, c.actions.count);
    }
}

test "a pressed result cannot activate the replacement at its index after resize" {
    const t = std.testing;
    const app: ui.App = .{ .name = "Test", .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
        ui.arrange(.{ .visible_from = 500 }, .{ .column = &.{.{ .link = .{ .id = 1, .label = "Wide", .path = "/" } }} }),
        ui.arrange(.{ .visible_below = 500 }, .{ .column = &.{.{ .link = .{ .id = 2, .label = "Narrow", .path = "/" } }} }),
    } }}, .commands = &.{
        .{ .id = 10, .title = "Wide", .action = .{ .activate = 1 } },
        .{ .id = 11, .title = "Narrow", .action = .{ .activate = 2 } },
    } };
    var surface = a11y.ActionSurface.init(1);
    var state: ui.State = .{};
    var in: Input = .{ .app = app, .state = &state, .surface = &surface };
    var c = Controller.init(2);
    surface.component_width = 500;
    _ = try c.event(&in, 1, 0, "");
    c.actions.publish(&.{Item.init(first_result, "Wide", true, .{ 0, 0, 20, 20 })});
    _ = try c.desktop(&in, .{ .pointer_down = .{ .x = 5, .y = 5, .button = 0 } }, false);
    try t.expectEqual(first_result, c.pressed.?);
    surface.component_width = 499;
    _ = try c.desktop(&in, .{ .pointer_up = .{ .x = 5, .y = 5, .button = 0 } }, false);
    try t.expectEqual(1, c.mode(app));
    try t.expectEqualStrings("Narrow", c.commands.text(app, 2, 0));
    try t.expectEqual(0, c.actions.count);
}

test "authored palette buttons share command input without a launcher or form submission" {
    const t = std.testing;
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    var buf: [1024]@import("instance.zig").Instance = undefined;
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    const vp = try @import("viewport.zig").ViewportMetrics.desktop(600, 600, 1);
    var surface = a11y.ActionSurface.init(1);
    var state: ui.State = .{};
    var c = Controller.init(2);
    var in = c.input(.{
        .name = "Metadata",
        .command_label = "Find an action",
        .commands = &.{.{ .id = 10, .title = "Entry", .action = .{ .toast = .{ .title = "Done" } } }},
        .styles = &.{.{ .role = .submit, .style = .{ .min_height = 60 } }},
        .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
            ui.styled(.{ .min_height = 72 }, .{ .palette_button = .{ .id = 4, .label = "Commands" } }),
            .{ .form = .{ .action = "/save", .children = &.{
                .{ .palette_button = .{ .id = 5, .label = "More" } },
                .{ .submit = .{ .id = 6, .label = "Save", .name = "intent", .value = "save" } },
            } } },
        } }},
    }, &state, &surface);
    try ui.draw.draw(in.app, &state, vp, &b, &surface);
    try c.drawOverlay(&in, vp, &b);
    try t.expectEqual(0, c.actions.count);
    try t.expectEqual(3, surface.count);
    try t.expectEqual(Rect{ 0, 0, 600, 72 }, surface.findById(4).?.rect);
    try t.expectEqual(60, surface.findById(5).?.rect[3]);
    try t.expectEqualStrings("Commands", surface.findById(4).?.labelSlice());
    const tab = @import("shell.zig").DesktopEvent{ .tab_key = .{ .shift = false } };
    try t.expect(try c.desktop(&in, tab, false) == null);
    _ = try in.desktop(tab);
    try t.expectEqual(4, state.focus);
    var unbound: Input = .{ .app = in.app, .state = &state, .surface = &surface };
    try t.expect(try unbound.activateFocused() == .none);
    try t.expectEqual(4, state.focus);
    try t.expectEqual(0, c.mode(in.app));
    for ([_]u32{ 4, 5 }) |id| {
        const r = surface.findById(id).?.rect;
        if (id == 4) {
            try t.expect(try in.activateFocused() == .none);
        } else {
            _ = try in.desktop(.{ .pointer_down = .{ .x = 10, .y = r[1] + 5, .button = 0 } });
            try t.expect(try in.desktop(.{ .pointer_up = .{ .x = 10, .y = r[1] + 5, .button = 0 } }) == .none);
        }
        try t.expectEqual(1, c.mode(in.app));
        try t.expectEqual(id, c.commands.get(in.app, 9, 0));
        try t.expectEqual(0, surface.focused_action_id);
        try c.drawOverlay(&in, vp, &b);
        try t.expectEqual(r[1] + r[3], c.actions.findById(dismiss).?.rect[1]);
        _ = try c.desktop(&in, .{ .ime_commit = "é" }, false);
        try t.expectEqualStrings("é", c.commands.text(in.app, 6, 0));
        _ = try c.key(&in, 27, 0, false);
        try t.expectEqual(id, surface.focused_action_id);
        try t.expect(!c.launcher_focused);
    }
    _ = try in.desktop(tab);
    try t.expect(try in.activateFocused() == .submit);
}

test "launcher focus survives failed and zero-area frames but not an intentional removal" {
    const t = std.testing;
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    var buf: [1024]@import("instance.zig").Instance = undefined;
    var tiny: [1]@import("instance.zig").Instance = undefined;
    const vp = try @import("viewport.zig").ViewportMetrics.desktop(300, 140, 1);
    var hidden = vp;
    hidden.keyboard_inset = 140;
    const slot: Rect = .{ 10, 10, 120, 44 };
    var surface = a11y.ActionSurface.init(1);
    var state: ui.State = .{};
    var in: Input = .{ .app = .{
        .name = "Test",
        .pages = &.{.{ .title = "Home", .path = "/", .children = &.{.{ .heading = "Read only" }} }},
        .commands = &.{.{ .id = 1, .title = "Entry", .action = .{ .toast = .{ .title = "Done" } } }},
    }, .state = &state, .surface = &surface };
    var c = Controller.init(2);
    const tab = @import("shell.zig").DesktopEvent{ .tab_key = .{ .shift = false } };
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try c.draw(&in, vp, &b, slot);
    try t.expect(try c.desktop(&in, tab, false) != null);
    try t.expect(c.launcher_focused);

    var small = kit.DrawBuilder.init(&tiny, &theme.LIGHT, ga);
    try t.expectError(error.BufferFull, c.draw(&in, vp, &small, slot));
    try t.expectEqual(0, c.actions.count);
    // Nothing is presented, so neither Enter nor Tab reaches the launcher.
    try t.expect(try c.key(&in, 13, 0, false) == null);
    try t.expect(try c.desktop(&in, tab, false) == null);
    try t.expectEqual(0, c.mode(in.app));
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try c.draw(&in, vp, &b, slot);
    try t.expect(c.launcher_focused);
    try t.expectEqual(launcher, c.actions.focused_action_id);

    // A keyboard covering the view fails, and an empty clip has no area.
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try t.expectError(error.InvalidInsets, c.draw(&in, hidden, &b, slot));
    try t.expectEqual(0, c.actions.count);
    try t.expect(try c.key(&in, ' ', 0, false) == null);
    b.pushClip(.{ 0, 0, 0, 0 });
    try c.draw(&in, vp, &b, slot);
    b.popClip();
    try t.expectEqual(0, c.actions.count);
    try t.expect(try c.key(&in, ' ', 0, false) == null);
    try t.expect(c.launcher_focused);
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try c.draw(&in, vp, &b, slot);
    try t.expect(c.launcher_focused);
    try t.expect(try c.key(&in, 13, 0, false) != null);
    try t.expectEqual(1, c.mode(in.app));
    _ = try c.key(&in, 27, 0, false);
    try t.expect(c.launcher_focused);

    // Focus taken elsewhere during a failed frame is released, not regained.
    small = kit.DrawBuilder.init(&tiny, &theme.LIGHT, ga);
    try t.expectError(error.BufferFull, c.draw(&in, vp, &small, slot));
    in.app.navigation = &.{.{ .id = 2, .label = "Home", .path = "/" }};
    state.focus = 2;
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try c.draw(&in, vp, &b, slot);
    try t.expectEqual(2, state.focus);
    try t.expect(!c.launcher_focused);
    in.app.navigation = &.{};
    state.focus = 0;
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try c.draw(&in, vp, &b, slot);
    try t.expect(!c.launcher_focused);
    try t.expect(try c.desktop(&in, tab, false) != null);
    try t.expect(c.launcher_focused);

    // A successful frame without the slot releases focus for good.
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try c.drawOverlay(&in, vp, &b);
    try t.expect(!c.launcher_focused);
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try c.draw(&in, vp, &b, slot);
    try t.expect(!c.launcher_focused);

    // So does removing every command.
    try t.expect(try c.desktop(&in, tab, false) != null);
    try t.expect(c.launcher_focused);
    const commands = in.app.commands;
    in.app.commands = &.{};
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try c.draw(&in, vp, &b, slot);
    try t.expect(!c.launcher_focused);
    in.app.commands = commands;
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try c.draw(&in, vp, &b, slot);
    try t.expect(!c.launcher_focused);
}

test "canvas commands follow identified disclosure state for shortcuts, palette and resize" {
    const t = std.testing;
    const app: ui.App = .{ .name = "Test", .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
        ui.arrange(.{ .visible_below = 500 }, .{ .column = &.{.{ .link = .{ .id = 1, .label = "Narrow", .path = "/" } }} }),
        ui.arrange(.{ .visible_from = 500 }, .{ .column = &.{.{ .disclosure = .{ .id = 5, .summary = "More", .children = &.{
            .{ .link = .{ .id = 2, .label = "Hidden", .path = "/" } },
            .{ .disclosure = .{ .id = 6, .summary = "Nested", .children = &.{} } },
        } } }} }),
        .{ .link = .{ .id = 3, .label = "Always", .path = "/" } },
    } }}, .commands = &.{
        .{ .id = 10, .title = "Narrow", .action = .{ .activate = 1 } },
        .{ .id = 11, .title = "Hidden", .binding = .{ .key = 'a' }, .action = .{ .activate = 2 } },
        .{ .id = 12, .title = "Always", .action = .{ .activate = 3 } },
        .{ .id = 13, .title = "Nested", .binding = .{ .key = 'b' }, .action = .{ .activate = 6 } },
    } };
    try ui.validate(app);
    var surface = a11y.ActionSurface.init(1);
    var state: ui.State = .{};
    var in: Input = .{ .app = app, .state = &state, .surface = &surface };
    var c = Controller.init(2);
    // Open at narrow width with the first command selected, then widen.
    surface.component_width = 400;
    _ = try c.event(&in, 1, 0, "");
    try t.expectEqual(0, c.commands.selected);
    surface.component_width = 800;
    _ = try c.event(&in, 99, 0, "");
    try t.expectEqualStrings("Hidden", c.commands.text(app, 2, 0));
    try t.expectEqual(0, c.commands.get(app, 4, 0));
    try t.expect(try c.event(&in, 5, 13, "") == null);
    try t.expectEqual(0, c.commands.activation);
    _ = try c.event(&in, 5, 40, "");
    try t.expectEqualStrings("Always", c.commands.text(app, 2, c.commands.selected));
    try t.expect((try c.event(&in, 5, 13, "")).? == .navigate);
    try t.expectEqual(3, c.commands.activation);
    try t.expectEqual(0, c.mode(app));

    // Shortcuts to hidden descendants and summaries are ignored, not errors.
    for ([_]u32{ 'a', 'b' }) |key| try t.expect(try c.event(&in, 5, 512 | key, "") == null);
    _ = try in.state.activate(app, 5);
    try t.expect((try c.event(&in, 5, 512 | 'a', "")).? == .navigate);
    // A focused summary still lets shortcuts through.
    state.focus = 5;
    try t.expect((try c.event(&in, 5, 512 | 'b', "")).? == .none);
    try t.expect(state.isOpen(.{ .id = 6, .summary = "Nested", .children = &.{} }));
    // Reclosing disables both again, including in the palette.
    _ = try in.state.activate(app, 5);
    for ([_]u32{ 'a', 'b' }) |key| try t.expect(try c.event(&in, 5, 512 | key, "") == null);
    _ = try c.event(&in, 1, 0, "");
    try t.expectEqual(0, c.commands.get(app, 4, 0));
    try t.expectEqual(1, c.commands.selected);
    _ = try c.event(&in, 4, 0, "");
}
