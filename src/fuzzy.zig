const std = @import("std");
const assert = std.debug.assert;

pub const MAX_COMMANDS: u32 = 128;
pub const MAX_MATCHES: u32 = 32;

pub const CommandEntry = struct {
    id: u32 = 0,
    title: [48]u8 = @splat(0),
    title_len: u8 = 0,
    shortcut: [16]u8 = @splat(0),
    shortcut_len: u8 = 0,

    pub fn init(id: u32, title_str: []const u8, shortcut_str: []const u8) CommandEntry {
        var e: CommandEntry = .{ .id = id };
        const tl: u8 = @intCast(@min(title_str.len, e.title.len));
        @memcpy(e.title[0..tl], title_str[0..tl]);
        e.title_len = tl;

        const sl: u8 = @intCast(@min(shortcut_str.len, e.shortcut.len));
        @memcpy(e.shortcut[0..sl], shortcut_str[0..sl]);
        e.shortcut_len = sl;
        return e;
    }

    pub fn titleSlice(self: *const CommandEntry) []const u8 {
        return self.title[0..self.title_len];
    }

    pub fn shortcutSlice(self: *const CommandEntry) []const u8 {
        return self.shortcut[0..self.shortcut_len];
    }
};

pub const ScoredMatch = struct {
    entry_index: u32 = 0,
    id: u32 = 0,
    score: i32 = 0,
    /// Bitmask of matched character positions (bits 0..47) in `title` for UI highlighting.
    match_mask: u64 = 0,
};

/// Static-capacity command palette fuzzy matcher with consecutive-run, word-boundary,
/// prefix, and camelCase bonuses. Zero recursion, zero heap allocations.
pub const CommandPalette = struct {
    entries: [MAX_COMMANDS]CommandEntry = @splat(.{}),
    entry_count: u32 = 0,
    matches: [MAX_MATCHES]ScoredMatch = @splat(.{}),
    match_count: u32 = 0,
    selected_index: u32 = 0,

    pub fn reset(self: *CommandPalette) void {
        self.entry_count = 0;
        self.match_count = 0;
        self.selected_index = 0;
    }

    pub fn register(self: *CommandPalette, id: u32, title: []const u8, shortcut: []const u8) error{PaletteFull}!void {
        if (self.entry_count >= MAX_COMMANDS) return error.PaletteFull;
        self.entries[self.entry_count] = CommandEntry.init(id, title, shortcut);
        self.entry_count += 1;
    }

    pub fn filter(self: *CommandPalette, query: []const u8) []const ScoredMatch {
        assert(query.len <= 48);
        var candidates: [MAX_COMMANDS]ScoredMatch = undefined;
        var cand_len: u32 = 0;

        var i: u32 = 0;
        while (i < self.entry_count) : (i += 1) {
            const entry = &self.entries[i];
            if (scoreFuzzy(query, entry.titleSlice())) |res| {
                candidates[cand_len] = .{
                    .entry_index = i,
                    .id = entry.id,
                    .score = res.score,
                    .match_mask = res.mask,
                };
                cand_len += 1;
            }
        }

        // Deterministic insertion sort descending by score (ties broken by registration order).
        var a: u32 = 1;
        while (a < cand_len) : (a += 1) {
            const key = candidates[a];
            var b: u32 = a;
            while (b > 0 and candidates[b - 1].score < key.score) : (b -= 1) {
                candidates[b] = candidates[b - 1];
            }
            candidates[b] = key;
        }

        self.match_count = @min(cand_len, MAX_MATCHES);
        @memcpy(self.matches[0..self.match_count], candidates[0..self.match_count]);
        self.selected_index = 0;
        return self.matches[0..self.match_count];
    }

    pub fn moveSelection(self: *CommandPalette, delta: i32) ?u32 {
        if (self.match_count == 0) return null;
        const n: i32 = @intCast(self.match_count);
        const curr: i32 = @intCast(self.selected_index);
        const next = @mod(curr + delta, n);
        self.selected_index = @intCast(next);
        return self.matches[self.selected_index].id;
    }
};

const FuzzyScore = struct {
    score: i32,
    mask: u64,
};

pub fn scoreFuzzy(query: []const u8, candidate: []const u8) ?FuzzyScore {
    if (query.len == 0) return .{ .score = 0, .mask = 0 };
    if (query.len > candidate.len) return null;

    var q_idx: usize = 0;
    var c_idx: usize = 0;
    var score: i32 = 0;
    var mask: u64 = 0;
    var prev_matched: bool = false;

    while (c_idx < candidate.len and q_idx < query.len) : (c_idx += 1) {
        const qc = std.ascii.toLower(query[q_idx]);
        const raw_cc = candidate[c_idx];
        const cc = std.ascii.toLower(raw_cc);

        if (qc == cc) {
            score += 10;
            if (c_idx == 0) {
                score += 25; // Leading prefix bonus.
            } else {
                const prev_c = candidate[c_idx - 1];
                if (prev_c == ' ' or prev_c == ':' or prev_c == '/' or prev_c == '_' or prev_c == '-') {
                    score += 20; // Word boundary bonus.
                } else if (std.ascii.isLower(prev_c) and std.ascii.isUpper(raw_cc)) {
                    score += 18; // camelCase boundary bonus.
                }
            }
            if (prev_matched) {
                score += 15; // Consecutive run bonus.
            }
            if (c_idx < 64) {
                mask |= (@as(u64, 1) << @intCast(c_idx));
            }
            q_idx += 1;
            prev_matched = true;
        } else {
            score -= 1; // Gap penalty.
            prev_matched = false;
        }
    }

    if (q_idx < query.len) return null;
    return .{ .score = score, .mask = mask };
}

test "command palette fuzzy matcher ranks word-boundary and consecutive matches first" {
    var pal: CommandPalette = .{};
    pal.reset();
    try pal.register(1, "View: Toggle Telemetry Console", "Ctrl+Shift+T");
    try pal.register(2, "File: Save All Buffers", "Ctrl+S");
    try pal.register(3, "Terminal: Clear Scrollback", "Ctrl+K");
    try pal.register(4, "Telemetry: Export Wire Replay Log", "Ctrl+E");

    const results = pal.filter("telem");
    try std.testing.expectEqual(@as(usize, 2), results.len);
    // "Telemetry: Export..." has "tele" at index 0 (prefix + consecutive), ranking above "View: Toggle Telemetry...".
    try std.testing.expectEqual(@as(u32, 4), results[0].id);
    try std.testing.expectEqual(@as(u32, 1), results[1].id);
    try std.testing.expectEqual(@as(u64, 0b1111), results[0].match_mask & 0b1111);

    try std.testing.expectEqual(@as(?u32, 1), pal.moveSelection(1));
    try std.testing.expectEqual(@as(?u32, 4), pal.moveSelection(1));
}
