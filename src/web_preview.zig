const std = @import("std");
const atlas_mod = @import("atlas.zig");
const cpu_raster = @import("cpu_raster.zig");
const instance = @import("instance.zig");
const kit = @import("kit.zig");
const theme = @import("theme.zig");

pub const MIN_PREVIEW_W: u32 = 160;
pub const MIN_PREVIEW_H: u32 = 120;
pub const MAX_PREVIEW_W: u32 = 960;
pub const MAX_PREVIEW_H: u32 = 844;
pub const MAX_PREVIEW_INSTANCES: u32 = 1024;

pub const PointerEventKind = enum(u8) {
    move = 0,
    down = 1,
    up = 2,
};

pub fn PreviewRunner(comptime Controller: type) type {
    return struct {
        const Self = @This();

        controller: Controller = .{},
        atlas: atlas_mod.GlyphAtlas = undefined,
        atlas_ready: bool = false,
        instances: [MAX_PREVIEW_INSTANCES]instance.Instance = undefined,
        instance_count: u32 = 0,
        pixels: [MAX_PREVIEW_W * MAX_PREVIEW_H * 4]u8 = undefined,
        scratch: [MAX_PREVIEW_W * MAX_PREVIEW_H * 4]u8 = undefined,
        width: u32 = 0,
        height: u32 = 0,
        initialized: bool = false,
        hovered_id: ?u32 = null,
        pressed_id: ?u32 = null,
        cursor: kit.CursorKind = .default,
        dirty: bool = false,
        frame_hash: u64 = 0,

        pub fn init(self: *Self, width: u32, height: u32) bool {
            if (width < MIN_PREVIEW_W or height < MIN_PREVIEW_H or width > MAX_PREVIEW_W or height > MAX_PREVIEW_H) {
                self.initialized = false;
                self.width = 0;
                self.height = 0;
                self.instance_count = 0;
                self.hovered_id = null;
                self.pressed_id = null;
                self.cursor = .default;
                self.dirty = false;
                self.frame_hash = 0;
                return false;
            }
            self.controller = .{};
            self.atlas.reset();
            self.atlas_ready = true;
            self.width = width;
            self.height = height;
            self.initialized = true;
            self.instance_count = 0;
            self.hovered_id = null;
            self.pressed_id = null;
            self.cursor = .default;
            self.dirty = true;
            _ = self.render();
            return true;
        }

        pub fn resize(self: *Self, width: u32, height: u32) bool {
            if (!self.initialized) return false;
            if (width < MIN_PREVIEW_W or height < MIN_PREVIEW_H or width > MAX_PREVIEW_W or height > MAX_PREVIEW_H) return false;
            if (self.width == width and self.height == height) return true;
            self.width = width;
            self.height = height;
            self.dirty = true;
            _ = self.render();
            return true;
        }

        pub fn activeTheme(self: *const Self) *const theme.ThemeTokens {
            if (@hasDecl(Controller, "activeTheme")) {
                return self.controller.activeTheme();
            }
            return &theme.DARK;
        }

        pub fn render(self: *Self) u32 {
            if (!self.initialized or self.width == 0 or self.height == 0) return 0;
            if (!self.atlas_ready) {
                self.atlas.reset();
                self.atlas_ready = true;
            }
            const tok = self.activeTheme();
            var ui = kit.DrawBuilder.initTruncating(&self.instances, tok, &self.atlas);
            self.controller.renderWithState(&ui, @floatFromInt(self.width), @floatFromInt(self.height), self.hovered_id) catch {};
            const drawn = ui.slice();
            self.instance_count = @intCast(drawn.len);

            const len: usize = @as(usize, self.width) * @as(usize, self.height) * 4;
            var fb = cpu_raster.Framebuffer.init(self.width, self.height, self.pixels[0..len]);
            cpu_raster.rasterizeWithAtlas(&fb, drawn, tok.bg, &self.atlas, self.scratch[0..len]);
            self.frame_hash = fb.hash64();
            self.dirty = false;
            return self.instance_count;
        }

        pub fn hitTest(self: *const Self, x: f32, y: f32) ?u32 {
            if (!self.initialized) return null;
            return kit.hitTest(self.instances[0..self.instance_count], x, y);
        }

        pub fn pointer(self: *Self, kind: PointerEventKind, x: f32, y: f32) bool {
            if (!self.initialized) return false;
            const hit = self.hitTest(x, y);
            const next_cursor: kit.CursorKind = if (hit != null) .pointer else .default;
            var changed = self.cursor != next_cursor;
            self.cursor = next_cursor;

            switch (kind) {
                .move => {
                    if (self.hovered_id != hit) {
                        self.hovered_id = hit;
                        changed = true;
                    }
                },
                .down => {
                    self.hovered_id = hit;
                    self.pressed_id = hit;
                    if (hit) |node_id| {
                        if (self.controller.actionForNode(node_id)) |act| {
                            if (self.controller.dispatch(act)) {
                                changed = true;
                            }
                        }
                    }
                },
                .up => {
                    if (self.pressed_id != null) {
                        self.pressed_id = null;
                        changed = true;
                    }
                },
            }

            if (changed) {
                self.dirty = true;
                _ = self.render();
            }
            return changed;
        }

        pub fn scroll(self: *Self, dx: f32, dy: f32) bool {
            if (!self.initialized) return false;
            if (@hasDecl(Controller, "onScroll")) {
                if (self.controller.onScroll(dx, dy)) {
                    self.dirty = true;
                    _ = self.render();
                    return true;
                }
            }
            return false;
        }

        pub fn key(self: *Self, key_code: u32, modifiers: u32) bool {
            if (!self.initialized) return false;
            if (@hasDecl(Controller, "onKey")) {
                if (self.controller.onKey(key_code, modifiers)) {
                    self.dirty = true;
                    _ = self.render();
                    return true;
                }
            }
            return false;
        }

        pub fn tick(self: *Self, dt_ms: u32) bool {
            if (!self.initialized) return false;
            if (@hasDecl(Controller, "tick")) {
                if (self.controller.tick(dt_ms)) {
                    self.dirty = true;
                    _ = self.render();
                    return true;
                }
            }
            return false;
        }

        pub fn pixelsSlice(self: *const Self) []const u8 {
            const len: usize = @as(usize, self.width) * @as(usize, self.height) * 4;
            return self.pixels[0..len];
        }

        pub fn frameHash64(self: *const Self) u64 {
            return self.frame_hash;
        }
    };
}

pub const DemoController = struct {
    pub const TAB_TRIAGE: usize = 0;
    pub const TAB_CHECKIN: usize = 1;
    pub const TAB_THEMES: usize = 2;

    pub const ID_TAB_BASE: u32 = 100;
    pub const ID_TRIAGE_ROW_BASE: u32 = 200;
    pub const ID_BTN_APPROVE: u32 = 250;
    pub const ID_BTN_DEFER: u32 = 251;
    pub const ID_BTN_UNDO: u32 = 252;
    pub const ID_BTN_TIMER_TOGGLE: u32 = 300;
    pub const ID_BTN_TIMER_RESET: u32 = 301;
    pub const ID_BTN_QUORUM_TOGGLE: u32 = 302;
    pub const ID_BTN_THEME_DARK: u32 = 400;
    pub const ID_BTN_THEME_LIGHT: u32 = 401;
    pub const ID_BTN_THEME_PARCHMENT: u32 = 402;
    pub const ID_BTN_ACCENT_DEFAULT: u32 = 410;
    pub const ID_BTN_ACCENT_TEAL: u32 = 411;
    pub const ID_BTN_ACCENT_AMBER: u32 = 412;

    pub const TriageState = enum(u8) {
        pending = 0,
        approved = 1,
        deferred = 2,
    };

    pub const UndoEntry = struct {
        index: u8,
        prev_state: TriageState,
    };

    pub const Action = union(enum) {
        select_tab: usize,
        select_triage: usize,
        approve_selected,
        defer_selected,
        undo_triage,
        toggle_timer,
        reset_timer,
        toggle_quorum,
        set_preset: theme.Preset,
        set_accent: u8,
    };

    tab: usize = TAB_TRIAGE,
    selected_triage: usize = 0,
    triage_states: [4]TriageState = @splat(.pending),
    undo_stack: [16]UndoEntry = undefined,
    undo_len: u8 = 0,
    timer_running: bool = false,
    timer_ms: u32 = 42_000,
    quorum_count: u8 = 2,
    quorum_required: u8 = 3,
    quorum_override: bool = false,
    preset: theme.Preset = .dark,
    accent_idx: u8 = 0,
    custom_tokens: theme.ThemeTokens = theme.DARK,
    scroll_offset: f32 = 0.0,

    pub fn activeTheme(self: *const DemoController) *const theme.ThemeTokens {
        return &self.custom_tokens;
    }

    fn syncTheme(self: *DemoController) void {
        const base = theme.preset(self.preset).*;
        self.custom_tokens = switch (self.accent_idx) {
            1 => theme.withAccent(base, theme.rgba8(0x0D9488FF)),
            2 => theme.withAccent(base, theme.rgba8(0xD97706FF)),
            else => base,
        };
    }

    pub fn actionForNode(_: *const DemoController, node_id: u32) ?Action {
        if (node_id >= ID_TAB_BASE and node_id < ID_TAB_BASE + 3) {
            return .{ .select_tab = node_id - ID_TAB_BASE };
        }
        if (node_id >= ID_TRIAGE_ROW_BASE and node_id < ID_TRIAGE_ROW_BASE + 4) {
            return .{ .select_triage = node_id - ID_TRIAGE_ROW_BASE };
        }
        return switch (node_id) {
            ID_BTN_APPROVE => .approve_selected,
            ID_BTN_DEFER => .defer_selected,
            ID_BTN_UNDO => .undo_triage,
            ID_BTN_TIMER_TOGGLE => .toggle_timer,
            ID_BTN_TIMER_RESET => .reset_timer,
            ID_BTN_QUORUM_TOGGLE => .toggle_quorum,
            ID_BTN_THEME_DARK => .{ .set_preset = .dark },
            ID_BTN_THEME_LIGHT => .{ .set_preset = .light },
            ID_BTN_THEME_PARCHMENT => .{ .set_preset = .parchment },
            ID_BTN_ACCENT_DEFAULT => .{ .set_accent = 0 },
            ID_BTN_ACCENT_TEAL => .{ .set_accent = 1 },
            ID_BTN_ACCENT_AMBER => .{ .set_accent = 2 },
            else => null,
        };
    }

    pub fn dispatch(self: *DemoController, action: Action) bool {
        switch (action) {
            .select_tab => |idx| {
                if (idx >= 3 or self.tab == idx) return false;
                self.tab = idx;
                self.scroll_offset = 0.0;
                return true;
            },
            .select_triage => |idx| {
                if (idx >= self.triage_states.len or self.selected_triage == idx) return false;
                self.selected_triage = idx;
                return true;
            },
            .approve_selected => return self.applyTriage(.approved),
            .defer_selected => return self.applyTriage(.deferred),
            .undo_triage => {
                if (self.undo_len == 0) return false;
                self.undo_len -= 1;
                const entry = self.undo_stack[self.undo_len];
                self.triage_states[entry.index] = entry.prev_state;
                self.selected_triage = entry.index;
                return true;
            },
            .toggle_timer => {
                self.timer_running = !self.timer_running;
                return true;
            },
            .reset_timer => {
                self.timer_running = false;
                self.timer_ms = 0;
                return true;
            },
            .toggle_quorum => {
                self.quorum_override = !self.quorum_override;
                self.quorum_count = if (self.quorum_override) 3 else 2;
                return true;
            },
            .set_preset => |p| {
                if (self.preset == p) return false;
                self.preset = p;
                self.syncTheme();
                return true;
            },
            .set_accent => |idx| {
                if (self.accent_idx == idx) return false;
                self.accent_idx = idx;
                self.syncTheme();
                return true;
            },
        }
    }

    fn applyTriage(self: *DemoController, next_state: TriageState) bool {
        const idx = self.selected_triage;
        if (self.triage_states[idx] == next_state) return false;
        if (self.undo_len == self.undo_stack.len) {
            std.mem.copyForwards(UndoEntry, self.undo_stack[0 .. self.undo_stack.len - 1], self.undo_stack[1..]);
            self.undo_len = @intCast(self.undo_stack.len - 1);
        }
        self.undo_stack[self.undo_len] = .{
            .index = @intCast(idx),
            .prev_state = self.triage_states[idx],
        };
        self.undo_len += 1;
        self.triage_states[idx] = next_state;
        return true;
    }

    pub fn tick(self: *DemoController, dt_ms: u32) bool {
        if (!self.timer_running or dt_ms == 0) return false;
        const prev_sec = self.timer_ms / 1000;
        self.timer_ms +|= dt_ms;
        return (self.timer_ms / 1000) != prev_sec;
    }

    pub fn onScroll(self: *DemoController, _: f32, dy: f32) bool {
        if (!std.math.isFinite(dy)) return false;
        const next = std.math.clamp(self.scroll_offset + dy * 0.5, 0.0, 120.0);
        if (next == self.scroll_offset) return false;
        self.scroll_offset = next;
        return true;
    }

    pub fn onKey(self: *DemoController, key_code: u32, _: u32) bool {
        return switch (key_code) {
            '1' => self.dispatch(.{ .select_tab = TAB_TRIAGE }),
            '2' => self.dispatch(.{ .select_tab = TAB_CHECKIN }),
            '3' => self.dispatch(.{ .select_tab = TAB_THEMES }),
            'z', 'Z' => self.dispatch(.undo_triage),
            ' ' => self.dispatch(.toggle_timer),
            else => false,
        };
    }

    pub fn renderWithState(self: *const DemoController, ui: *kit.DrawBuilder, width: f32, height: f32, hovered_id: ?u32) !void {
        const pad: f32 = if (width < 480.0) 14.0 else 20.0;
        const stack = kit.VStack.begin(ui, 0.0, -self.scroll_offset, width, height + 120.0, pad, 10.0);
        defer stack.end();

        _ = try ui.nextText(24.0, "Burin Interactive WASM Preview", 18, ui.tokens.text_primary);
        _ = try kit.TabBar.auto(ui, 38.0, ID_TAB_BASE, &.{ "Triage", "Check-in", "Themes" }, self.tab, hovered_id);

        const content_w = @max(0.0, width - pad * 2.0);
        switch (self.tab) {
            TAB_TRIAGE => try self.renderTriage(ui, content_w, hovered_id),
            TAB_CHECKIN => try self.renderCheckin(ui, content_w, hovered_id),
            else => try self.renderThemes(ui, content_w, hovered_id),
        }
    }

    fn renderTriage(self: *const DemoController, ui: *kit.DrawBuilder, content_w: f32, hovered_id: ?u32) !void {
        const titles = [4][]const u8{
            "PR #76: HTML/WASM Preview",
            "Atlas: Compact Glyph Packing",
            "Android JNI: PIC Link Probe",
            "Theme: Parchment Token Set",
        };
        const subs = [4][]const u8{
            "Self-contained offline canvas bundle",
            "Zero-alloc runtime glyph table",
            "Verify aarch64 shared-lib link",
            "Warm paper surface & contrast",
        };

        var done_count: usize = 0;
        for (self.triage_states) |st| {
            if (st != .pending) done_count += 1;
        }
        const ratio = @as(f32, @floatFromInt(done_count)) / @as(f32, @floatFromInt(self.triage_states.len));
        _ = try kit.ProgressBar.auto(ui, 10.0, ratio, ui.tokens.accent, ui.tokens.success);

        for (0..4) |idx| {
            const badge_txt = switch (self.triage_states[idx]) {
                .pending => "PENDING",
                .approved => "APPROVED",
                .deferred => "DEFERRED",
            };
            const row_id: u32 = ID_TRIAGE_ROW_BASE + @as(u32, @intCast(idx));
            _ = try kit.ListRow.auto(
                ui,
                52.0,
                row_id,
                titles[idx],
                subs[idx],
                badge_txt,
                self.selected_triage == idx,
                hovered_id != null and hovered_id.? == row_id,
            );
        }

        const btn_bar = ui.nextSlot(0.0, 38.0);
        const hstack = kit.HStack.begin(ui, btn_bar[0], btn_bar[1], content_w, 38.0, 0.0, 8.0);
        defer hstack.end();
        const btn_w = @max(1.0, (content_w - 16.0) / 3.0);
        _ = try ui.nextButton(btn_w, 36.0, ID_BTN_APPROVE, "Approve", self.triage_states[self.selected_triage] == .approved, hovered_id != null and hovered_id.? == ID_BTN_APPROVE);
        _ = try ui.nextButton(btn_w, 36.0, ID_BTN_DEFER, "Defer", self.triage_states[self.selected_triage] == .deferred, hovered_id != null and hovered_id.? == ID_BTN_DEFER);
        _ = try ui.nextButton(btn_w, 36.0, ID_BTN_UNDO, "Undo", self.undo_len > 0, hovered_id != null and hovered_id.? == ID_BTN_UNDO);
    }

    fn renderCheckin(self: *const DemoController, ui: *kit.DrawBuilder, content_w: f32, hovered_id: ?u32) !void {
        _ = content_w;
        const card_rect = try kit.Card.auto(ui, 118.0, 12.0, false);
        const secs = self.timer_ms / 1000;
        var buf: [32]u8 = undefined;
        const timer_str = std.fmt.bufPrint(&buf, "Check-in Timer: {d:0>2}:{d:0>2}", .{ secs / 60, secs % 60 }) catch "Check-in Timer";
        const inner_w = @max(0.0, card_rect[2] - 32.0);
        if (inner_w > 0.0) {
            try ui.textBox(card_rect[0] + 16.0, card_rect[1] + 16.0, inner_w, 22.0, timer_str, 16, ui.tokens.text_primary, .ellipsis, 0.0);
            const cycle_ratio = @as(f32, @floatFromInt(secs % 60)) / 60.0;
            try kit.ProgressBar.draw(ui, card_rect[0] + 16.0, card_rect[1] + 46.0, inner_w, 10.0, cycle_ratio, ui.tokens.accent, ui.tokens.success);
        }
        const half_w = @max(1.0, (card_rect[2] - 40.0) * 0.5);
        try ui.stateButton(card_rect[0] + 16.0, card_rect[1] + 68.0, half_w, 34.0, ID_BTN_TIMER_TOGGLE, if (self.timer_running) "Pause" else "Start", self.timer_running, hovered_id != null and hovered_id.? == ID_BTN_TIMER_TOGGLE);
        try ui.stateButton(card_rect[0] + 24.0 + half_w, card_rect[1] + 68.0, half_w, 34.0, ID_BTN_TIMER_RESET, "Reset", false, hovered_id != null and hovered_id.? == ID_BTN_TIMER_RESET);

        const quorum_met = self.quorum_count >= self.quorum_required;
        var qbuf: [32]u8 = undefined;
        const q_txt = std.fmt.bufPrint(&qbuf, "{d}/{d} ({s})", .{ self.quorum_count, self.quorum_required, if (quorum_met) "QUORUM" else "WAITING" }) catch "QUORUM";
        _ = try kit.ListRow.auto(
            ui,
            56.0,
            ID_BTN_QUORUM_TOGGLE,
            "Quorum Gate",
            "Click to toggle reviewer quorum",
            q_txt,
            quorum_met,
            hovered_id != null and hovered_id.? == ID_BTN_QUORUM_TOGGLE,
        );
        const q_ratio = @as(f32, @floatFromInt(self.quorum_count)) / @as(f32, @floatFromInt(self.quorum_required));
        _ = try kit.ProgressBar.auto(ui, 10.0, q_ratio, ui.tokens.accent, ui.tokens.success);
    }

    fn renderThemes(self: *const DemoController, ui: *kit.DrawBuilder, content_w: f32, hovered_id: ?u32) !void {
        const bw = @max(1.0, (content_w - 16.0) / 3.0);
        {
            const p_bar = ui.nextSlot(0.0, 38.0);
            const p_stack = kit.HStack.begin(ui, p_bar[0], p_bar[1], content_w, 38.0, 0.0, 8.0);
            defer p_stack.end();
            _ = try ui.nextButton(bw, 36.0, ID_BTN_THEME_DARK, "Dark", self.preset == .dark, hovered_id != null and hovered_id.? == ID_BTN_THEME_DARK);
            _ = try ui.nextButton(bw, 36.0, ID_BTN_THEME_LIGHT, "Light", self.preset == .light, hovered_id != null and hovered_id.? == ID_BTN_THEME_LIGHT);
            _ = try ui.nextButton(bw, 36.0, ID_BTN_THEME_PARCHMENT, "Parchment", self.preset == .parchment, hovered_id != null and hovered_id.? == ID_BTN_THEME_PARCHMENT);
        }

        {
            const a_bar = ui.nextSlot(0.0, 38.0);
            const a_stack = kit.HStack.begin(ui, a_bar[0], a_bar[1], content_w, 38.0, 0.0, 8.0);
            defer a_stack.end();
            _ = try ui.nextButton(bw, 36.0, ID_BTN_ACCENT_DEFAULT, "Default", self.accent_idx == 0, hovered_id != null and hovered_id.? == ID_BTN_ACCENT_DEFAULT);
            _ = try ui.nextButton(bw, 36.0, ID_BTN_ACCENT_TEAL, "Teal", self.accent_idx == 1, hovered_id != null and hovered_id.? == ID_BTN_ACCENT_TEAL);
            _ = try ui.nextButton(bw, 36.0, ID_BTN_ACCENT_AMBER, "Amber", self.accent_idx == 2, hovered_id != null and hovered_id.? == ID_BTN_ACCENT_AMBER);
        }

        const cmp_slot = ui.nextSlot(0.0, 110.0);
        const cmp_w = @max(1.0, (content_w - 16.0) / 3.0);
        const inner_cmp_w = @max(0.0, cmp_w - 24.0);
        const presets = [3]theme.Preset{ .dark, .light, .parchment };
        const names = [3][]const u8{ "Dark", "Light", "Parchment" };
        for (presets, 0..) |p, idx| {
            const prev = ui.withTheme(theme.preset(p));
            defer ui.setTheme(prev);
            const cx = cmp_slot[0] + @as(f32, @floatFromInt(idx)) * (cmp_w + 8.0);
            try kit.Card.draw(ui, cx, cmp_slot[1], cmp_w, 108.0, 10.0, false);
            if (inner_cmp_w > 0.0) {
                try ui.textBox(cx + 12.0, cmp_slot[1] + 12.0, inner_cmp_w, 18.0, names[idx], 13, ui.tokens.text_primary, .ellipsis, 0.0);
                try kit.ProgressBar.draw(ui, cx + 12.0, cmp_slot[1] + 40.0, inner_cmp_w, 8.0, 0.68, ui.tokens.accent, ui.tokens.success);
            }
            try ui.badge(cx + 12.0, cmp_slot[1] + 62.0, "Ready", ui.tokens.accent);
        }
    }
};

test "web_preview runner executes click-through triage, undo, timer, quorum, themes, and resize" {
    const gpa = std.testing.allocator;
    const runner = try gpa.create(PreviewRunner(DemoController));
    defer gpa.destroy(runner);

    try std.testing.expect(runner.init(960, 540));
    try std.testing.expect(runner.instance_count > 0);
    const initial_hash = runner.frameHash64();
    try std.testing.expect(initial_hash != 0);

    try std.testing.expect(runner.controller.dispatch(.approve_selected));
    _ = runner.render();
    try std.testing.expectEqual(DemoController.TriageState.approved, runner.controller.triage_states[0]);
    try std.testing.expect(runner.frameHash64() != initial_hash);

    try std.testing.expect(runner.controller.dispatch(.undo_triage));
    _ = runner.render();
    try std.testing.expectEqual(DemoController.TriageState.pending, runner.controller.triage_states[0]);
    try std.testing.expectEqual(initial_hash, runner.frameHash64());

    try std.testing.expect(runner.pointer(.down, 480.0, 72.0));
    try std.testing.expectEqual(DemoController.TAB_CHECKIN, runner.controller.tab);
    try std.testing.expect(runner.controller.dispatch(.toggle_timer));
    try std.testing.expect(runner.tick(1000));
    try std.testing.expect(runner.controller.dispatch(.toggle_quorum));
    try std.testing.expectEqual(@as(u8, 3), runner.controller.quorum_count);

    try std.testing.expect(runner.controller.dispatch(.{ .select_tab = DemoController.TAB_THEMES }));
    _ = runner.render();
    const dark_themes_hash = runner.frameHash64();
    try std.testing.expect(runner.controller.dispatch(.{ .set_preset = .parchment }));
    _ = runner.render();
    try std.testing.expect(runner.frameHash64() != dark_themes_hash);

    try std.testing.expect(runner.resize(390, 844));
    try std.testing.expect(runner.instance_count > 0);
    try std.testing.expect(runner.resize(844, 390));
    try std.testing.expect(runner.instance_count > 0);
}

test "web_preview rejects narrow viewports, renders minimum viewport across all tabs, and evicts oldest undo beyond 16" {
    const gpa = std.testing.allocator;
    const runner = try gpa.create(PreviewRunner(DemoController));
    defer gpa.destroy(runner);
    runner.* = .{};

    // Uninitialized and narrow viewports are rejected cleanly with zeroed state.
    try std.testing.expectEqual(@as(u32, 0), runner.width);
    try std.testing.expectEqual(@as(u32, 0), runner.height);
    try std.testing.expect(!runner.init(48, 540));
    try std.testing.expectEqual(@as(u32, 0), runner.width);
    try std.testing.expectEqual(@as(u32, 0), runner.height);

    // Minimum viewport renders cleanly on every tab without negative inset widths.
    try std.testing.expect(runner.init(MIN_PREVIEW_W, MIN_PREVIEW_H));
    try std.testing.expect(runner.controller.dispatch(.{ .select_tab = DemoController.TAB_CHECKIN }));
    try std.testing.expect(runner.render() > 0);
    try std.testing.expect(runner.controller.dispatch(.{ .select_tab = DemoController.TAB_THEMES }));
    try std.testing.expect(runner.render() > 0);

    // Narrow resize is rejected without corrupting active viewport.
    try std.testing.expect(!runner.resize(48, 540));
    try std.testing.expectEqual(MIN_PREVIEW_W, runner.width);

    // Undo history beyond 16 entries evicts oldest and undoes the most recent edit.
    var ctrl: DemoController = .{};
    for (0..18) |step| {
        const action: DemoController.Action = if (step % 2 == 0) .approve_selected else .defer_selected;
        try std.testing.expect(ctrl.dispatch(action));
    }
    try std.testing.expectEqual(@as(u8, 16), ctrl.undo_len);
    try std.testing.expectEqual(DemoController.TriageState.deferred, ctrl.triage_states[0]);
    try std.testing.expect(ctrl.dispatch(.undo_triage));
    try std.testing.expectEqual(DemoController.TriageState.approved, ctrl.triage_states[0]);

    // renderThemes restores layout stack depth and active theme on draw error.
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();
    var tiny_buf: [6]instance.Instance = undefined;
    var ui = kit.DrawBuilder.init(&tiny_buf, theme.preset(.parchment), ga);
    var theme_ctrl: DemoController = .{ .tab = DemoController.TAB_THEMES };
    try std.testing.expectError(error.BufferFull, theme_ctrl.renderWithState(&ui, 640.0, 400.0, null));
    try std.testing.expectEqual(@as(u8, 0), ui.layout_depth);
    try std.testing.expect(ui.tokens == theme.preset(.parchment));
}
