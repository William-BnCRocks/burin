const std = @import("std");
const assert = std.debug.assert;
const protocol = @import("protocol.zig");
const transport = @import("transport.zig");
const kernel_mod = @import("kernel.zig");
const layout = @import("layout.zig");
const spring = @import("spring.zig");

pub const MAX_RECORDED_COMMANDS = transport.MAX_RECORDED_COMMANDS;

pub const CommandDiffKind = enum(u8) {
    replace = 0,
    insert = 1,
    remove = 2,
};

pub const CommandDiffOp = struct {
    kind: CommandDiffKind = .replace,
    index: u32 = 0,
    command: protocol.Command = .{},
};

pub fn replaceAt(log: *transport.CommandLog, index: u32, cmd: protocol.Command) error{OutOfRange}!void {
    if (log.count > MAX_RECORDED_COMMANDS) return error.OutOfRange;
    if (index >= log.count) return error.OutOfRange;
    log.commands[index] = cmd;
}

pub fn insertAt(log: *transport.CommandLog, index: u32, cmd: protocol.Command) error{ OutOfRange, LogFull }!void {
    if (log.count > MAX_RECORDED_COMMANDS) return error.OutOfRange;
    if (index > log.count) return error.OutOfRange;
    if (log.count >= MAX_RECORDED_COMMANDS) return error.LogFull;
    var i: u32 = log.count;
    while (i > index) : (i -= 1) {
        log.commands[i] = log.commands[i - 1];
    }
    log.commands[index] = cmd;
    log.count += 1;
}

pub fn removeAt(log: *transport.CommandLog, index: u32) error{OutOfRange}!void {
    if (log.count > MAX_RECORDED_COMMANDS) return error.OutOfRange;
    if (index >= log.count) return error.OutOfRange;
    var i: u32 = index;
    while (i + 1 < log.count) : (i += 1) {
        log.commands[i] = log.commands[i + 1];
    }
    log.count -= 1;
    log.commands[log.count] = .{};
}

/// Validates all diff operations with a simulated length dry-run before applying them
/// atomically so a bad op never leaves the log half-patched.
pub fn applyDiff(log: *transport.CommandLog, ops: []const CommandDiffOp) error{ OutOfRange, LogFull }!void {
    if (log.count > MAX_RECORDED_COMMANDS) return error.OutOfRange;
    var sim_count: u32 = log.count;
    for (ops) |op| {
        switch (op.kind) {
            .replace => {
                if (op.index >= sim_count) return error.OutOfRange;
            },
            .insert => {
                if (op.index > sim_count) return error.OutOfRange;
                if (sim_count >= MAX_RECORDED_COMMANDS) return error.LogFull;
                sim_count += 1;
            },
            .remove => {
                if (op.index >= sim_count) return error.OutOfRange;
                sim_count -= 1;
            },
        }
    }
    for (ops) |op| {
        switch (op.kind) {
            .replace => replaceAt(log, op.index, op.command) catch unreachable,
            .insert => insertAt(log, op.index, op.command) catch unreachable,
            .remove => removeAt(log, op.index) catch unreachable,
        }
    }
}

pub fn commandsEqual(a: *const protocol.Command, b: *const protocol.Command) bool {
    const ba = a.toBytes();
    const bb = b.toBytes();
    return std.mem.eql(u8, &ba, &bb);
}

/// Computes a deterministic bounded O(N) prefix/suffix positional diff transforming
/// `before` into `after` with zero heap allocation.
pub fn diffCommands(
    before: []const protocol.Command,
    after: []const protocol.Command,
    out_ops: []CommandDiffOp,
) error{BufferTooSmall}![]const CommandDiffOp {
    var prefix: usize = 0;
    const min_len = @min(before.len, after.len);
    while (prefix < min_len and commandsEqual(&before[prefix], &after[prefix])) : (prefix += 1) {}

    var before_end: usize = before.len;
    var after_end: usize = after.len;
    while (before_end > prefix and after_end > prefix and
        commandsEqual(&before[before_end - 1], &after[after_end - 1]))
    {
        before_end -= 1;
        after_end -= 1;
    }

    const before_mid = before_end - prefix;
    const after_mid = after_end - prefix;
    const overlap = @min(before_mid, after_mid);
    var out_len: usize = 0;

    var i: usize = 0;
    while (i < overlap) : (i += 1) {
        if (!commandsEqual(&before[prefix + i], &after[prefix + i])) {
            if (out_len >= out_ops.len) return error.BufferTooSmall;
            out_ops[out_len] = .{
                .kind = .replace,
                .index = @intCast(prefix + i),
                .command = after[prefix + i],
            };
            out_len += 1;
        }
    }

    if (after_mid > before_mid) {
        var j: usize = overlap;
        while (j < after_mid) : (j += 1) {
            if (out_len >= out_ops.len) return error.BufferTooSmall;
            out_ops[out_len] = .{
                .kind = .insert,
                .index = @intCast(prefix + j),
                .command = after[prefix + j],
            };
            out_len += 1;
        }
    } else if (before_mid > after_mid) {
        var rem: usize = before_mid - after_mid;
        while (rem > 0) : (rem -= 1) {
            if (out_len >= out_ops.len) return error.BufferTooSmall;
            out_ops[out_len] = .{
                .kind = .remove,
                .index = @intCast(prefix + overlap),
                .command = .{},
            };
            out_len += 1;
        }
    }

    return out_ops[0..out_len];
}

fn fnvMixBytes(h: u64, bytes: []const u8) u64 {
    var out = h;
    for (bytes) |b| {
        out ^= b;
        out *%= 1099511628211;
    }
    return out;
}

fn fnvMixU64(h: u64, v: u64) u64 {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, v, .little);
    return fnvMixBytes(h, &buf);
}

fn fnvMixBool(h: u64, v: bool) u64 {
    return fnvMixU64(h, if (v) 1 else 0);
}

fn fnvMixF32(h: u64, v: f32) u64 {
    const clean: f32 = if (v == 0.0) 0.0 else v;
    const bits: u32 = @bitCast(clean);
    return fnvMixU64(h, bits);
}

fn fnvMixF64(h: u64, v: f64) u64 {
    const clean: f64 = if (v == 0.0) 0.0 else v;
    const bits: u64 = @bitCast(clean);
    return fnvMixU64(h, bits);
}

fn fnvMixSpringTrack(h_in: u64, t: *const spring.SpringTrack) u64 {
    var h = h_in;
    h = fnvMixF32(h, t.value);
    h = fnvMixF32(h, t.velocity);
    h = fnvMixF32(h, t.target);
    h = fnvMixF32(h, t.config.duration_s);
    h = fnvMixF32(h, t.config.bounce);
    h = fnvMixF32(h, t.config.settle_pos_eps);
    h = fnvMixF32(h, t.config.settle_vel_eps);
    h = fnvMixBool(h, t.active);
    h = fnvMixF64(h, t.rel_pos);
    return h;
}

/// Deterministic FNV-1a 64-bit hash over a `Kernel`'s observable state and draw list.
/// Iterates all `layout.MAX_NODES` slots so live nodes past freed holes are never missed.
pub fn computeKernelHash(k: *const kernel_mod.Kernel) u64 {
    var h: u64 = 14695981039346656037;
    h = fnvMixU64(h, k.viewport_w);
    h = fnvMixU64(h, k.viewport_h);
    h = fnvMixF32(h, k.scale_factor);
    h = fnvMixBool(h, k.layout_dirty);
    h = fnvMixU64(h, k.frame_index);
    h = fnvMixU64(h, k.clock_ns);
    h = fnvMixU64(h, k.last_seq);
    if (k.last_hit_node) |hit_id| {
        h = fnvMixU64(h, 1);
        h = fnvMixU64(h, hit_id);
    } else {
        h = fnvMixU64(h, 0);
    }
    h = fnvMixU64(h, k.arena.node_count);
    h = fnvMixU64(h, k.arena.root_idx);
    var ni: u32 = 0;
    while (ni < layout.MAX_NODES) : (ni += 1) {
        const node = &k.arena.nodes[ni];
        if (!node.alive) continue;
        h = fnvMixU64(h, ni);
        h = fnvMixU64(h, node.id);
        h = fnvMixU64(h, node.parent_idx);
        h = fnvMixU64(h, node.first_child);
        h = fnvMixU64(h, node.last_child);
        h = fnvMixU64(h, node.next_sibling);
        for (node.target_rect) |r| h = fnvMixF32(h, r);
        for (node.clip_rect) |r| h = fnvMixF32(h, r);
        h = fnvMixBool(h, node.has_clip);
        h = fnvMixBool(h, node.has_laid_out);
        h = fnvMixU64(h, node.client_geom_mask);
        h = fnvMixF32(h, node.style.width);
        h = fnvMixF32(h, node.style.height);
        h = fnvMixF32(h, node.style.pos_x);
        h = fnvMixF32(h, node.style.pos_y);
        h = fnvMixF32(h, node.style.padding);
        h = fnvMixF32(h, node.style.gap);
        h = fnvMixF32(h, node.style.radius);
        h = fnvMixF32(h, node.style.border_width);
        h = fnvMixF32(h, node.style.shadow_blur);
        h = fnvMixF32(h, node.style.shadow_offset_y);
        for (node.style.fill) |c| h = fnvMixF32(h, c);
        for (node.style.border) |c| h = fnvMixF32(h, c);
        for (node.style.shadow) |c| h = fnvMixF32(h, c);
        h = fnvMixU64(h, @backingInt(node.style.dir));
        h = fnvMixU64(h, @backingInt(node.style.align_items));
        h = fnvMixU64(h, @backingInt(node.style.position));
        h = fnvMixU64(h, @backingInt(node.style.role));
        h = fnvMixBool(h, node.style.fill_w);
        h = fnvMixBool(h, node.style.fill_h);
        h = fnvMixBool(h, node.style.justify_center);
        h = fnvMixBool(h, node.style.clip_children);
        h = fnvMixBool(h, node.style.focusable);
        h = fnvMixBool(h, node.style.checked);
        h = fnvMixBool(h, node.style.toggled);
        h = fnvMixF32(h, node.style.font_size);
        h = fnvMixU64(h, node.style.font_weight);
        h = fnvMixBool(h, node.style.wrap_text);
        h = fnvMixSpringTrack(h, &node.anim_x);
        h = fnvMixSpringTrack(h, &node.anim_y);
        h = fnvMixSpringTrack(h, &node.anim_w);
        h = fnvMixSpringTrack(h, &node.anim_h);
        h = fnvMixSpringTrack(h, &node.anim_r);
        h = fnvMixSpringTrack(h, &node.anim_g);
        h = fnvMixSpringTrack(h, &node.anim_b);
        h = fnvMixSpringTrack(h, &node.anim_a);
        h = fnvMixU64(h, node.label_len);
        h = fnvMixBytes(h, node.labelSlice());
    }
    const draws = k.drawList();
    h = fnvMixU64(h, draws.len);
    for (draws) |*inst| {
        h = fnvMixBytes(h, std.mem.asBytes(inst));
    }
    return h;
}

pub const KeyframeSnapshot = struct {
    cmd_index: u32 = 0,
    clock_ns: u64 = 0,
    state_hash: u64 = 0,
    kernel: kernel_mod.Kernel = .{},
};

/// Bounded keyframed command timeline for deterministic time-travel replay and
/// mid-stream patching. Always initialize via `initInPlace` on a caller/heap pointer
/// because each keyframe embeds a `Kernel`.
pub fn KeyframeTimeline(comptime max_keyframes: usize) type {
    comptime {
        assert(max_keyframes >= 2);
    }
    return struct {
        const Self = @This();

        log: transport.CommandLog = .{},
        kernel: kernel_mod.Kernel = .{},
        keyframes: [max_keyframes]KeyframeSnapshot = undefined,
        keyframe_count: u32 = 0,
        keyframe_interval: u32 = 32,
        cursor: u32 = 0,
        init_width: u32 = 800,
        init_height: u32 = 600,
        last_replay_steps: u32 = 0,

        pub fn initInPlace(self: *Self, width: u32, height: u32, keyframe_interval: u32) void {
            assert(width > 0 and height > 0);
            self.log.reset();
            self.kernel.initInPlace(width, height);
            self.init_width = width;
            self.init_height = height;
            self.keyframe_interval = if (keyframe_interval == 0) 1 else keyframe_interval;
            self.cursor = 0;
            self.last_replay_steps = 0;
            self.keyframe_count = 1;
            self.keyframes[0].cmd_index = 0;
            self.keyframes[0].clock_ns = 0;
            self.keyframes[0].kernel.initInPlace(width, height);
            self.keyframes[0].state_hash = computeKernelHash(&self.keyframes[0].kernel);
        }

        pub fn stateHash(self: *const Self) u64 {
            return computeKernelHash(&self.kernel);
        }

        fn trimKeyframesAfter(self: *Self, max_cmd_index: u32) void {
            var keep: u32 = 0;
            while (keep < self.keyframe_count and self.keyframes[keep].cmd_index <= max_cmd_index) : (keep += 1) {}
            self.keyframe_count = @max(@as(u32, 1), keep);
        }

        fn thinKeyframes(self: *Self) void {
            assert(self.keyframe_count == max_keyframes);
            var write_idx: u32 = 1;
            var read_idx: u32 = 2;
            while (read_idx < self.keyframe_count) : (read_idx += 2) {
                self.keyframes[write_idx] = self.keyframes[read_idx];
                write_idx += 1;
            }
            self.keyframe_count = write_idx;
        }

        fn captureKeyframe(self: *Self) void {
            if (self.keyframe_count > 0 and self.keyframes[self.keyframe_count - 1].cmd_index == self.cursor) {
                self.keyframes[self.keyframe_count - 1].clock_ns = self.kernel.clock_ns;
                self.keyframes[self.keyframe_count - 1].kernel = self.kernel;
                self.keyframes[self.keyframe_count - 1].state_hash = computeKernelHash(&self.kernel);
                return;
            }
            if (self.keyframe_count >= max_keyframes) {
                self.thinKeyframes();
            }
            const slot = self.keyframe_count;
            self.keyframes[slot].cmd_index = self.cursor;
            self.keyframes[slot].clock_ns = self.kernel.clock_ns;
            self.keyframes[slot].kernel = self.kernel;
            self.keyframes[slot].state_hash = computeKernelHash(&self.kernel);
            self.keyframe_count += 1;
        }

        fn findNearestKeyframe(self: *const Self, target_index: u32) u32 {
            assert(self.keyframe_count >= 1);
            var best: u32 = 0;
            var i: u32 = 1;
            while (i < self.keyframe_count) : (i += 1) {
                if (self.keyframes[i].cmd_index <= target_index) {
                    best = i;
                } else {
                    break;
                }
            }
            return best;
        }

        /// Records `cmd` at the current cursor (truncating any future history if rewound),
        /// ingests it into `self.kernel`, and captures a periodic keyframe when due.
        /// Atomically restores prior state (including `self.kernel`) on ingest or log error.
        pub fn record(self: *Self, cmd: protocol.Command) !void {
            if (self.log.count > MAX_RECORDED_COMMANDS) return error.OutOfRange;
            const prev_cursor = self.cursor;
            const prev_count = self.log.count;
            const prev_kf_count = self.keyframe_count;
            if (self.cursor < self.log.count) {
                self.log.count = self.cursor;
                self.trimKeyframesAfter(self.cursor);
            }
            if (self.log.count >= MAX_RECORDED_COMMANDS) {
                self.log.count = prev_count;
                self.keyframe_count = prev_kf_count;
                self.cursor = prev_cursor;
                return error.LogFull;
            }
            self.kernel.ingest(&cmd) catch |err| {
                self.log.count = prev_count;
                self.keyframe_count = prev_kf_count;
                self.cursor = prev_cursor;
                self.restoreFromKeyframes(prev_cursor);
                return err;
            };
            self.log.commands[self.log.count] = cmd;
            self.log.count += 1;
            self.cursor = self.log.count;
            self.last_replay_steps = 1;
            if (self.cursor % self.keyframe_interval == 0) {
                self.captureKeyframe();
            }
        }

        /// Seeks `self.kernel` to `target_index` (0..=log.count) using the nearest keyframe
        /// at or before `target_index`. Restores prior cursor/kernel on replay error.
        pub fn seekToCommand(self: *Self, target_index: u32) !void {
            if (self.log.count > MAX_RECORDED_COMMANDS) return error.OutOfRange;
            if (target_index > self.log.count) return error.OutOfRange;
            const prev_cursor = self.cursor;
            const kf_idx = self.findNearestKeyframe(target_index);
            const kf_cmd = self.keyframes[kf_idx].cmd_index;
            self.kernel = self.keyframes[kf_idx].kernel;
            var idx: u32 = kf_cmd;
            var steps: u32 = 0;
            while (idx < target_index) : (idx += 1) {
                self.kernel.ingest(&self.log.commands[idx]) catch |err| {
                    self.cursor = prev_cursor;
                    self.restoreFromKeyframes(prev_cursor);
                    return err;
                };
                steps += 1;
            }
            self.cursor = target_index;
            self.last_replay_steps = steps;
        }

        fn restoreFromKeyframes(self: *Self, target_index: u32) void {
            const clamped = @min(target_index, self.log.count);
            const kf_idx = self.findNearestKeyframe(clamped);
            self.kernel = self.keyframes[kf_idx].kernel;
            var idx: u32 = self.keyframes[kf_idx].cmd_index;
            while (idx < clamped) : (idx += 1) {
                self.kernel.ingest(&self.log.commands[idx]) catch break;
            }
            self.cursor = clamped;
        }

        /// Seeks to the latest command index whose cumulative commit clock does not exceed
        /// `target_clock_ns`, using overflow-safe addition.
        pub fn seekToTime(self: *Self, target_clock_ns: u64) !u32 {
            if (self.log.count > MAX_RECORDED_COMMANDS) return error.OutOfRange;
            var acc_clock: u64 = 0;
            var target_idx: u32 = 0;
            var i: u32 = 0;
            while (i < self.log.count) : (i += 1) {
                const cmd = &self.log.commands[i];
                if (cmd.header.opcode == @backingInt(protocol.Opcode.commit_frame)) {
                    const add_res = @addWithOverflow(acc_clock, cmd.payload.commit.dt_ns);
                    if (add_res[1] != 0 or add_res[0] > target_clock_ns) {
                        break;
                    }
                    acc_clock = add_res[0];
                }
                target_idx = i + 1;
            }
            try self.seekToCommand(target_idx);
            return target_idx;
        }

        fn revalidateAndRebuildTail(self: *Self, edit_index: u32, target_cursor: u32) !void {
            // Pass 1: Validate the entire log tail from the nearest keyframe without
            // mutating `self.keyframes` or `self.keyframe_count`. Any failure leaves
            // every cached keyframe intact so callers can roll back atomically.
            const kf_idx = self.findNearestKeyframe(edit_index);
            const start_idx = self.keyframes[kf_idx].cmd_index;
            self.kernel = self.keyframes[kf_idx].kernel;

            var idx: u32 = start_idx;
            var replay_steps: u32 = 0;
            var has_kf_boundary = false;
            while (idx < self.log.count) : (idx += 1) {
                try self.kernel.ingest(&self.log.commands[idx]);
                replay_steps += 1;
                if ((idx + 1) % self.keyframe_interval == 0) {
                    has_kf_boundary = true;
                }
            }

            // Pass 2: Validation succeeded; now trim stale keyframes after `edit_index`
            // and rebuild periodic snapshots along the validated tail.
            self.trimKeyframesAfter(edit_index);
            if (has_kf_boundary) {
                self.kernel = self.keyframes[kf_idx].kernel;
                var cap_idx: u32 = start_idx;
                while (cap_idx < self.log.count) : (cap_idx += 1) {
                    self.kernel.ingest(&self.log.commands[cap_idx]) catch unreachable;
                    self.cursor = cap_idx + 1;
                    if (self.cursor % self.keyframe_interval == 0) {
                        self.captureKeyframe();
                    }
                }
            }

            if (target_cursor < self.log.count) {
                try self.seekToCommand(target_cursor);
            } else {
                self.cursor = self.log.count;
                self.last_replay_steps = replay_steps;
            }
        }

        pub fn patchReplace(self: *Self, index: u32, cmd: protocol.Command) !void {
            if (self.log.count > MAX_RECORDED_COMMANDS) return error.OutOfRange;
            if (index >= self.log.count) return error.OutOfRange;
            const prev_cmd = self.log.commands[index];
            const prev_cursor = self.cursor;
            self.log.commands[index] = cmd;
            self.revalidateAndRebuildTail(index, prev_cursor) catch |err| {
                self.log.commands[index] = prev_cmd;
                self.restoreFromKeyframes(prev_cursor);
                return err;
            };
        }

        pub fn patchInsert(self: *Self, index: u32, cmd: protocol.Command) !void {
            if (self.log.count > MAX_RECORDED_COMMANDS) return error.OutOfRange;
            if (index > self.log.count) return error.OutOfRange;
            if (self.log.count >= MAX_RECORDED_COMMANDS) return error.LogFull;
            const prev_cursor = self.cursor;
            const target_cursor: u32 = if (prev_cursor >= index) prev_cursor + 1 else prev_cursor;
            try insertAt(&self.log, index, cmd);
            self.revalidateAndRebuildTail(index, target_cursor) catch |err| {
                removeAt(&self.log, index) catch unreachable;
                self.restoreFromKeyframes(prev_cursor);
                return err;
            };
        }

        pub fn patchRemove(self: *Self, index: u32) !void {
            if (self.log.count > MAX_RECORDED_COMMANDS) return error.OutOfRange;
            if (index >= self.log.count) return error.OutOfRange;
            const prev_cmd = self.log.commands[index];
            const prev_cursor = self.cursor;
            const target_cursor: u32 = if (prev_cursor > index) prev_cursor - 1 else prev_cursor;
            try removeAt(&self.log, index);
            self.revalidateAndRebuildTail(index, target_cursor) catch |err| {
                insertAt(&self.log, index, prev_cmd) catch unreachable;
                self.restoreFromKeyframes(prev_cursor);
                return err;
            };
        }

        pub fn assertInvariants(self: *const Self) void {
            assert(self.log.count <= MAX_RECORDED_COMMANDS);
            assert(self.cursor <= self.log.count);
            assert(self.keyframe_count >= 1 and self.keyframe_count <= max_keyframes);
            assert(self.keyframes[0].cmd_index == 0);
            var i: u32 = 1;
            while (i < self.keyframe_count) : (i += 1) {
                assert(self.keyframes[i].cmd_index > self.keyframes[i - 1].cmd_index);
                assert(self.keyframes[i].cmd_index <= self.log.count);
            }
        }
    };
}

test "CommandLog patching rejects corrupted count > MAX_RECORDED_COMMANDS unconditionally" {
    const gpa = std.testing.allocator;
    const log = try gpa.create(transport.CommandLog);
    defer gpa.destroy(log);
    log.reset();
    log.count = MAX_RECORDED_COMMANDS + 1;

    var cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.commit_frame), .seq = 1 },
        .payload = .{ .commit = .{ .dt_ns = 16_000_000 } },
    };
    cmd.finalize();

    try std.testing.expectError(error.OutOfRange, replaceAt(log, 0, cmd));
    try std.testing.expectError(error.OutOfRange, insertAt(log, 0, cmd));
    try std.testing.expectError(error.OutOfRange, removeAt(log, 0));
    const ops = [_]CommandDiffOp{.{ .kind = .replace, .index = 0, .command = cmd }};
    try std.testing.expectError(error.OutOfRange, applyDiff(log, &ops));
}

test "CommandLog patching and diffCommands round-trip with atomic applyDiff rollback" {
    const gpa = std.testing.allocator;
    const log_a = try gpa.create(transport.CommandLog);
    defer gpa.destroy(log_a);
    log_a.reset();

    const log_b = try gpa.create(transport.CommandLog);
    defer gpa.destroy(log_b);
    log_b.reset();

    var cmds: [5]protocol.Command = undefined;
    for (&cmds, 0..) |*c, idx| {
        c.* = .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.commit_frame), .seq = @intCast(idx + 1) },
            .payload = .{ .commit = .{ .dt_ns = 16_000_000 + @as(u64, idx) * 1_000 } },
        };
        c.finalize();
        try log_a.record(c.*);
        try log_b.record(c.*);
    }

    var patched_cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.commit_frame), .seq = 99 },
        .payload = .{ .commit = .{ .dt_ns = 8_333_333 } },
    };
    patched_cmd.finalize();
    try replaceAt(log_b, 2, patched_cmd);
    try insertAt(log_b, 4, patched_cmd);

    var ops_buf: [16]CommandDiffOp = undefined;
    const ops = try diffCommands(log_a.slice(), log_b.slice(), &ops_buf);
    try std.testing.expect(ops.len >= 2);

    // Atomic dry-run rejects invalid op batch without mutating log_a.
    const bad_ops = [_]CommandDiffOp{
        ops[0],
        .{ .kind = .remove, .index = 999, .command = .{} },
    };
    try std.testing.expectError(error.OutOfRange, applyDiff(log_a, &bad_ops));
    try std.testing.expectEqual(@as(u32, 5), log_a.count);
    try std.testing.expectEqual(@as(u32, 3), log_a.commands[2].header.seq);

    // Applying valid diff transforms log_a into exact byte-for-byte parity with log_b.
    try applyDiff(log_a, ops);
    try std.testing.expectEqual(log_b.count, log_a.count);
    var i: u32 = 0;
    while (i < log_b.count) : (i += 1) {
        try std.testing.expect(commandsEqual(&log_a.commands[i], &log_b.commands[i]));
    }
}

test "KeyframeTimeline 200-command mid-stream patch matches full replay hash and cpu_raster pixels" {
    const cpu_raster = @import("cpu_raster.zig");
    const gpa = std.testing.allocator;

    const tl = try gpa.create(KeyframeTimeline(16));
    defer gpa.destroy(tl);
    tl.initInPlace(160, 120, 25);

    // Record 200 valid commands: viewport + root + 99 updates + 99 commits.
    var seq: u32 = 1;
    var c_vp: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.set_viewport), .seq = seq },
        .payload = .{ .viewport = .{ .width = 160, .height = 120, .scale_factor = 1.0 } },
    };
    c_vp.finalize();
    try tl.record(c_vp);
    seq += 1;

    var c_root: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.upsert_node), .seq = seq },
        .payload = .{ .upsert_node = .{
            .node_id = 1,
            .parent_id = 0,
            .width = 160,
            .height = 120,
            .pos_x = 0,
            .pos_y = 0,
            .padding = 8,
            .gap = 4,
            .radius = 4,
            .border_width = 1,
            .shadow_blur = 0,
            .shadow_offset_y = 0,
            .fill_rgba = .{ 0.1, 0.12, 0.16, 1.0 },
            .border_rgba = .{ 0.3, 0.35, 0.4, 1.0 },
            .shadow_rgba = .{ 0, 0, 0, 0 },
            .dir = 0,
            .align_items = 0,
            .position_mode = 0,
            .role = 0,
            .flags = 0,
            .label_len = 0,
            .label = @splat(0),
        } },
    };
    c_root.finalize();
    try tl.record(c_root);
    seq += 1;

    var step_i: u32 = 0;
    while (step_i < 99) : (step_i += 1) {
        const w: f32 = 24.0 + @as(f32, @floatFromInt(step_i % 40));
        var c_child: protocol.Command = .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.upsert_node), .seq = seq },
            .payload = .{ .upsert_node = .{
                .node_id = 2,
                .parent_id = 1,
                .width = w,
                .height = 32,
                .pos_x = 12,
                .pos_y = 12,
                .padding = 2,
                .gap = 0,
                .radius = 6,
                .border_width = 1,
                .shadow_blur = 0,
                .shadow_offset_y = 0,
                .fill_rgba = .{ 0.25, 0.55, 0.9, 1.0 },
                .border_rgba = .{ 0.8, 0.9, 1.0, 1.0 },
                .shadow_rgba = .{ 0, 0, 0, 0 },
                .dir = 0,
                .align_items = 0,
                .position_mode = 0,
                .role = 1,
                .flags = 0,
                .label_len = 0,
                .label = @splat(0),
            } },
        };
        c_child.finalize();
        try tl.record(c_child);
        seq += 1;

        var c_commit: protocol.Command = .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.commit_frame), .seq = seq },
            .payload = .{ .commit = .{ .dt_ns = 16_000_000 } },
        };
        c_commit.finalize();
        try tl.record(c_commit);
        seq += 1;
    }

    try std.testing.expectEqual(@as(u32, 200), tl.log.count);
    tl.assertInvariants();

    // Patch command 150 (mid-stream) with a distinct color & width; verify nearest-keyframe replay.
    var c_patch = tl.log.commands[150];
    c_patch.payload.upsert_node.width = 96.0;
    c_patch.payload.upsert_node.fill_rgba = .{ 0.9, 0.25, 0.2, 1.0 };
    c_patch.finalize();
    try tl.patchReplace(150, c_patch);
    tl.assertInvariants();
    try std.testing.expect(tl.last_replay_steps < 200);

    // Full from-scratch replay of the patched log must match state hash and 0-pixel-diff raster.
    const ref_kernel = try gpa.create(kernel_mod.Kernel);
    defer gpa.destroy(ref_kernel);
    ref_kernel.initInPlace(160, 120);
    for (tl.log.slice()) |*cmd| {
        try ref_kernel.ingest(cmd);
    }
    try std.testing.expectEqual(computeKernelHash(ref_kernel), tl.stateHash());

    const fb_bytes_a = try gpa.alloc(u8, 160 * 120 * 4);
    defer gpa.free(fb_bytes_a);
    const fb_bytes_b = try gpa.alloc(u8, 160 * 120 * 4);
    defer gpa.free(fb_bytes_b);
    var fb_a = cpu_raster.Framebuffer.init(160, 120, fb_bytes_a);
    var fb_b = cpu_raster.Framebuffer.init(160, 120, fb_bytes_b);
    cpu_raster.rasterize(&fb_a, tl.kernel.drawList(), .{ 0.0, 0.0, 0.0, 1.0 });
    cpu_raster.rasterize(&fb_b, ref_kernel.drawList(), .{ 0.0, 0.0, 0.0, 1.0 });
    try std.testing.expectEqualSlices(u8, fb_b.pixels, fb_a.pixels);

    // Invalid mid-stream patch (corrupt checksum) fails atomically without altering hash or cursor.
    const hash_before_bad = tl.stateHash();
    const cursor_before_bad = tl.cursor;
    var bad_cmd = c_patch;
    bad_cmd.header.checksum ^= 0xFFFF;
    try std.testing.expectError(error.ChecksumMismatch, tl.patchReplace(150, bad_cmd));
    try std.testing.expectEqual(hash_before_bad, tl.stateHash());
    try std.testing.expectEqual(cursor_before_bad, tl.cursor);

    // Time-based seek + overflow-safe maxInt(u64) seek.
    const idx_mid = try tl.seekToTime(16_000_000 * 10);
    try std.testing.expect(idx_mid > 0 and idx_mid < tl.log.count);
    const idx_end = try tl.seekToTime(std.math.maxInt(u64));
    try std.testing.expectEqual(tl.log.count, idx_end);
    try std.testing.expectEqual(hash_before_bad, tl.stateHash());
}

fn makeTestUpsertCmd(seq: u32, node_id: u32, parent_id: u32, width: f32, height: f32, border_width: f32, border_rgba: [4]f32) protocol.Command {
    var c: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.upsert_node), .seq = seq },
        .payload = .{ .upsert_node = .{
            .node_id = node_id,
            .parent_id = parent_id,
            .width = width,
            .height = height,
            .pos_x = 0,
            .pos_y = 0,
            .padding = 0,
            .gap = 0,
            .radius = 0,
            .border_width = border_width,
            .shadow_blur = 0,
            .shadow_offset_y = 0,
            .fill_rgba = .{ 0.2, 0.2, 0.2, 1.0 },
            .border_rgba = border_rgba,
            .shadow_rgba = .{ 0, 0, 0, 0 },
            .dir = 0,
            .align_items = 0,
            .position_mode = 0,
            .role = 0,
            .flags = 0,
            .label_len = 0,
            .label = @splat(0),
        } },
    };
    c.finalize();
    return c;
}

test "KeyframeTimeline failed patch past keyframe boundary preserves prior keyframes and state" {
    const gpa = std.testing.allocator;
    const tl = try gpa.create(KeyframeTimeline(16));
    defer gpa.destroy(tl);
    tl.initInPlace(160, 120, 2);

    // Record: 0=root(id 1), 1=child(id 2), 2=commit, 3=commit, 4=spring(node 2)
    try tl.record(makeTestUpsertCmd(1, 1, 0, 100, 100, 0, .{ 0, 0, 0, 0 }));
    try tl.record(makeTestUpsertCmd(2, 2, 1, 40, 40, 0, .{ 0, 0, 0, 0 }));

    var c2: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.commit_frame), .seq = 3 },
        .payload = .{ .commit = .{ .dt_ns = 16_000_000 } },
    };
    c2.finalize();
    try tl.record(c2);

    var c3: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.commit_frame), .seq = 4 },
        .payload = .{ .commit = .{ .dt_ns = 16_000_000 } },
    };
    c3.finalize();
    try tl.record(c3);

    var c4: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.set_spring_target), .seq = 5 },
        .payload = .{ .spring_target = .{
            .node_id = 2,
            .field = @backingInt(protocol.SpringField.width),
            .target = 64.0,
            .duration_s = 0.25,
            .bounce = 0.0,
        } },
    };
    c4.finalize();
    try tl.record(c4);

    const hash_before = tl.stateHash();
    const kf_count_before = tl.keyframe_count;

    // Replacing command 1 with a remove_node(2) passes commands 1..3 (crossing keyframe
    // boundaries at cmd 2 and cmd 4!) before failing at command 4 with NodeNotFound.
    // Keyframes must remain completely uncorrupted after rollback.
    var rm_cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.remove_node), .seq = 99 },
        .payload = .{ .remove_node = .{ .node_id = 2 } },
    };
    rm_cmd.finalize();

    try std.testing.expectError(error.NodeNotFound, tl.patchReplace(1, rm_cmd));
    try std.testing.expectEqual(kf_count_before, tl.keyframe_count);
    try std.testing.expectEqual(hash_before, tl.stateHash());

    // Seeking to the end again must still match exact original state hash.
    try tl.seekToCommand(0);
    try tl.seekToCommand(5);
    try std.testing.expectEqual(hash_before, tl.stateHash());
}

test "KeyframeTimeline record rolls back kernel state when ingest fails mid-validation" {
    const gpa = std.testing.allocator;
    const tl = try gpa.create(KeyframeTimeline(8));
    defer gpa.destroy(tl);
    tl.initInPlace(160, 120, 4);

    var ok_cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.commit_frame), .seq = 10 },
        .payload = .{ .commit = .{ .dt_ns = 16_000_000 } },
    };
    ok_cmd.finalize();
    try tl.record(ok_cmd);

    const hash_before = tl.stateHash();
    const seq_before = tl.kernel.last_seq;

    // Invalid viewport (width=0) mutates `kernel.last_seq` inside `Kernel.ingest` before
    // returning `error.InvalidViewport`; `record` must restore `kernel` atomically.
    var bad_vp: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.set_viewport), .seq = 777 },
        .payload = .{ .viewport = .{ .width = 0, .height = 120, .scale_factor = 1.0 } },
    };
    bad_vp.finalize();
    try std.testing.expectError(error.InvalidViewport, tl.record(bad_vp));
    try std.testing.expectEqual(seq_before, tl.kernel.last_seq);
    try std.testing.expectEqual(hash_before, tl.stateHash());
}

test "computeKernelHash hashes sparse live nodes past freed slots and last_hit_node" {
    const gpa = std.testing.allocator;
    const k1 = try gpa.create(kernel_mod.Kernel);
    defer gpa.destroy(k1);
    const k2 = try gpa.create(kernel_mod.Kernel);
    defer gpa.destroy(k2);
    k1.initInPlace(200, 200);
    k2.initInPlace(200, 200);

    // Create root (slot 0), child A (slot 1), child B (slot 2), then remove child A
    // so live child B sits at index 2 >= node_count (2).
    const setup = [_]protocol.Command{
        makeTestUpsertCmd(1, 1, 0, 200, 200, 0, .{ 0, 0, 0, 0 }),
        makeTestUpsertCmd(2, 2, 1, 50, 50, 0, .{ 0, 0, 0, 0 }),
        makeTestUpsertCmd(3, 3, 1, 60, 60, 0, .{ 0, 0, 0, 0 }),
        blk: {
            var c: protocol.Command = .{
                .header = .{ .opcode = @backingInt(protocol.Opcode.remove_node), .seq = 4 },
                .payload = .{ .remove_node = .{ .node_id = 2 } },
            };
            c.finalize();
            break :blk c;
        },
    };
    for (&setup) |*c| {
        try k1.ingest(c);
        try k2.ingest(c);
    }
    try std.testing.expectEqual(@as(u32, 2), k1.arena.node_count);
    try std.testing.expectEqual(computeKernelHash(k1), computeKernelHash(k2));

    // Mutate live node 3 (sitting at slot index 2 >= node_count) on k2 -> hash must differ.
    const c_upd = makeTestUpsertCmd(5, 3, 1, 60, 60, 4.0, .{ 1.0, 0.0, 0.0, 1.0 });
    try k2.ingest(&c_upd);
    try std.testing.expect(computeKernelHash(k1) != computeKernelHash(k2));

    // Sync k1 and verify last_hit_node changes the hash.
    try k1.ingest(&c_upd);
    try std.testing.expectEqual(computeKernelHash(k1), computeKernelHash(k2));
    k2.last_hit_node = 3;
    try std.testing.expect(computeKernelHash(k1) != computeKernelHash(k2));
}
