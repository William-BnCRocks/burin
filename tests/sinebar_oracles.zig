const std = @import("std");
const burin = @import("burin");
const sinebar = @import("sinebar");

const etch = burin.etch;
const etch_v2 = burin.etch_v2;
const protocol = burin.protocol;
const transport = burin.transport;
const cpu_raster = burin.cpu_raster;
const instance = burin.instance;
const damage_mod = burin.damage;
const spatial_grid = burin.spatial_grid;
const theme = burin.theme;

/// Derives independent 64-bit seeds for seeded oracle runs without stepping by
/// `SplitMix64`'s internal state increment (`0x9e37_79b9_7f4a_7c15`), which would
/// otherwise cause consecutive `SplitMix64.init(seed)` streams to overlap by 1 step.
fn deriveSeed(base_seed: u64, seed_idx: usize) u64 {
    var buf: [16]u8 = undefined;
    std.mem.writeInt(u64, buf[0..8], base_seed, .little);
    std.mem.writeInt(u64, buf[8..16], @as(u64, @intCast(seed_idx)), .little);
    return std.hash.Wyhash.hash(base_seed, &buf);
}

// ============================================================================
// Oracle 1: EtchHub ownership & history-rewind (BfsModelChecker + ShadowRunner + shrinkTrace)
// ============================================================================

const EtchHubAction = union(enum) {
    connect: u1,
    disconnect: u1,
    create_surface: struct { slot: u1, surface_idx: u1 },
    destroy_surface: struct { slot: u1, surface_idx: u1 },
    replay_seek_zero: u1,
};

const EtchHubModel = struct {
    pub const State = struct {
        pub const DestroyOutcome = enum(u8) {
            none,
            destroyed_live,
            rejected_missing,
            rejected_foreign,
        };

        connected: [2]bool = .{ false, false },
        client_ids: [2]u32 = .{ 0, 0 },
        next_cid: u32 = 1,
        /// Owning client_id for surface IDs 1 and 2 (0 = not alive / unowned).
        surface_owner: [2]u32 = .{ 0, 0 },
        /// Number of recorded history commands in the compositor.
        history_len: u32 = 0,
        /// Current replay cursor inside compositor history (`<= history_len`).
        history_cursor: u32 = 0,
        /// Owning client_id if all recorded history commands belong to one client; 0 if empty or mixed.
        history_single_owner: u32 = 0,
        /// True if recorded history contains commands from more than one client_id.
        history_mixed: bool = false,
        /// Outcome of the most recent command (0 = ok, 1 = rejected/err).
        last_rejected: bool = false,
        /// True iff the most recent action was a rejected `replay_seek_zero`.
        last_rewind_rejected: bool = false,
        /// Outcome of the most recent `destroy_surface` action (`.none` for other actions).
        last_destroy_outcome: DestroyOutcome = .none,
    };

    pub const max_actions: usize = 16;

    pub fn init() State {
        return .{};
    }

    fn connectedCount(state: *const State) u32 {
        return @as(u32, @intFromBool(state.connected[0])) + @as(u32, @intFromBool(state.connected[1]));
    }

    fn recordHistory(state: *State, cid: u32) void {
        // Dispatching a new command after rewinding truncates forward history at history_cursor.
        state.history_len = state.history_cursor;
        if (state.history_len == 0) {
            state.history_single_owner = cid;
            state.history_mixed = false;
        } else if (state.history_mixed or state.history_single_owner != cid) {
            state.history_single_owner = 0;
            state.history_mixed = true;
        }
        state.history_len += 1;
        state.history_cursor = state.history_len;
    }

    fn historyHasForeign(state: *const State, cid: u32) bool {
        if (state.history_len == 0) return false;
        return state.history_mixed or state.history_single_owner != cid;
    }

    pub fn step(state: *State, action: EtchHubAction) void {
        state.last_rejected = false;
        state.last_rewind_rejected = false;
        state.last_destroy_outcome = .none;
        switch (action) {
            .connect => |slot| {
                if (state.connected[slot]) {
                    state.last_rejected = true;
                    return;
                }
                const cid = state.next_cid;
                state.next_cid +%= 1;
                if (state.next_cid == 0) state.next_cid = 1;
                state.connected[slot] = true;
                state.client_ids[slot] = cid;
            },
            .disconnect => |slot| {
                if (!state.connected[slot]) {
                    state.last_rejected = true;
                    return;
                }
                const cid = state.client_ids[slot];
                for (&state.surface_owner) |*owner| {
                    if (owner.* == cid) {
                        owner.* = 0;
                        recordHistory(state, cid);
                    }
                }
                state.connected[slot] = false;
                state.client_ids[slot] = 0;
            },
            .create_surface => |op| {
                if (!state.connected[op.slot]) {
                    state.last_rejected = true;
                    return;
                }
                const cid = state.client_ids[op.slot];
                const cur_owner = state.surface_owner[op.surface_idx];
                if (cur_owner != 0 and cur_owner != cid) {
                    // Cross-client surface hijack must be rejected.
                    state.last_rejected = true;
                    return;
                }
                state.surface_owner[op.surface_idx] = cid;
                recordHistory(state, cid);
            },
            .destroy_surface => |op| {
                if (!state.connected[op.slot]) {
                    state.last_rejected = true;
                    return;
                }
                const cid = state.client_ids[op.slot];
                const cur_owner = state.surface_owner[op.surface_idx];
                if (cur_owner != 0 and cur_owner != cid) {
                    // Cross-client destroy must be rejected.
                    state.last_rejected = true;
                    state.last_destroy_outcome = .rejected_foreign;
                    return;
                }
                if (cur_owner == cid) {
                    state.surface_owner[op.surface_idx] = 0;
                    recordHistory(state, cid);
                    state.last_destroy_outcome = .destroyed_live;
                } else {
                    // Destroying a non-existent surface is rejected by compositor.
                    state.last_rejected = true;
                    state.last_destroy_outcome = .rejected_missing;
                }
            },
            .replay_seek_zero => |slot| {
                if (!state.connected[slot]) {
                    state.last_rejected = true;
                    state.last_rewind_rejected = true;
                    return;
                }
                const cid = state.client_ids[slot];
                if (connectedCount(state) > 1 or historyHasForeign(state, cid)) {
                    state.last_rejected = true;
                    state.last_rewind_rejected = true;
                    return;
                }
                // Rewinding to 0 clears all live surfaces and resets history_cursor to 0
                // while preserving history_len until a new command truncates forward history.
                state.surface_owner = .{ 0, 0 };
                state.history_cursor = 0;
            },
        }
    }

    pub fn actions(state: *const State, out: []EtchHubAction) []const EtchHubAction {
        var n: usize = 0;
        const slots = [_]u1{ 0, 1 };
        const surfs = [_]u1{ 0, 1 };
        for (slots) |s| {
            if (!state.connected[s]) {
                out[n] = .{ .connect = s };
                n += 1;
            } else {
                out[n] = .{ .disconnect = s };
                n += 1;
                for (surfs) |si| {
                    out[n] = .{ .create_surface = .{ .slot = s, .surface_idx = si } };
                    n += 1;
                    out[n] = .{ .destroy_surface = .{ .slot = s, .surface_idx = si } };
                    n += 1;
                }
                out[n] = .{ .replay_seek_zero = s };
                n += 1;
            }
        }
        return out[0..n];
    }

    pub fn inv_every_live_surface_has_connected_owner(state: *const State) bool {
        for (state.surface_owner) |owner| {
            if (owner == 0) continue;
            const owned_by_0 = state.connected[0] and state.client_ids[0] == owner;
            const owned_by_1 = state.connected[1] and state.client_ids[1] == owner;
            if (!owned_by_0 and !owned_by_1) return false;
        }
        return true;
    }

    pub fn checkTransition(before: *const State, after: *const State, action: EtchHubAction) ?[]const u8 {
        // No surface may transfer ownership directly from one non-zero client to another.
        for (before.surface_owner, after.surface_owner) |b_own, a_own| {
            if (b_own != 0 and a_own != 0 and b_own != a_own) {
                return "cross_client_surface_ownership_hijack";
            }
        }
        // replay_seek_zero must never succeed when multiple clients are connected or foreign history exists.
        switch (action) {
            .replay_seek_zero => |slot| {
                if (before.connected[slot]) {
                    const cid = before.client_ids[slot];
                    if ((connectedCount(before) > 1 or historyHasForeign(before, cid)) and !after.last_rejected) {
                        return "foreign_history_rewind_allowed";
                    }
                }
            },
            else => {},
        }
        return null;
    }

    pub fn sometimes_both_clients_own_surfaces(state: *const State) bool {
        return state.connected[0] and state.connected[1] and
            state.surface_owner[0] != 0 and state.surface_owner[1] != 0 and
            state.surface_owner[0] != state.surface_owner[1];
    }

    pub fn sometimes_history_rewound(state: *const State) bool {
        return state.history_len > 0 and state.history_cursor == 0;
    }

    pub fn reachable_mixed_history_rewind_rejected(state: *const State) bool {
        return state.history_mixed and connectedCount(state) == 1 and state.last_rewind_rejected;
    }

    pub fn sometimes_live_surface_destroyed(state: *const State) bool {
        return state.last_destroy_outcome == .destroyed_live and !state.last_rejected;
    }

    pub fn sometimes_missing_surface_destroy_rejected(state: *const State) bool {
        return state.last_destroy_outcome == .rejected_missing and state.last_rejected;
    }

    pub fn reachable_cross_client_destroy_rejected(state: *const State) bool {
        return state.last_destroy_outcome == .rejected_foreign and state.last_rejected;
    }
};

const EtchHubSut = struct {
    allocator: std.mem.Allocator,
    comp: *etch.EtchCompositor,
    hub: *transport.EtchHub,
    connected: [2]bool = .{ false, false },
    client_ids: [2]u32 = .{ 0, 0 },
    seq: u32 = 1,
    last_rejected: bool = false,
    last_rewind_rejected: bool = false,
    last_destroy_outcome: EtchHubModel.State.DestroyOutcome = .none,
    inject_cross_client_destroy_bug: bool = false,

    pub fn init(allocator: std.mem.Allocator) !EtchHubSut {
        const comp = try allocator.create(etch.EtchCompositor);
        errdefer allocator.destroy(comp);
        comp.initInPlace(800, 600);

        const hub = try allocator.create(transport.EtchHub);
        errdefer allocator.destroy(hub);
        hub.* = transport.EtchHub.init(comp);

        return .{
            .allocator = allocator,
            .comp = comp,
            .hub = hub,
        };
    }

    pub fn deinit(self: *EtchHubSut) void {
        self.allocator.destroy(self.hub);
        self.allocator.destroy(self.comp);
    }

    fn sendCommandAndCheckRejected(self: *EtchHubSut, cid: u32, cmd: *protocol.Command) bool {
        cmd.header.seq = self.seq;
        self.seq +%= 1;
        cmd.finalize();
        const bytes = cmd.toBytes();
        _ = self.hub.feedClientBytes(cid, &bytes) catch return true;

        var drain_buf: [2048]u8 = undefined;
        const out = self.hub.drainClientBytes(cid, &drain_buf);
        var saw_err = false;
        var pos: usize = 0;
        while (pos + 128 <= out.len) : (pos += 128) {
            const resp = protocol.Response.fromBytes(out[pos .. pos + 128][0..128]) catch continue;
            if (resp.header.kind == @backingInt(protocol.ResponseKind.err)) {
                saw_err = true;
            }
        }
        return saw_err;
    }

    pub fn step(self: *EtchHubSut, action: EtchHubAction) void {
        self.last_rejected = false;
        self.last_rewind_rejected = false;
        self.last_destroy_outcome = .none;
        switch (action) {
            .connect => |slot| {
                if (self.connected[slot]) {
                    self.last_rejected = true;
                    return;
                }
                const cid = self.hub.connect() catch {
                    self.last_rejected = true;
                    return;
                };
                self.connected[slot] = true;
                self.client_ids[slot] = cid;
            },
            .disconnect => |slot| {
                if (!self.connected[slot]) {
                    self.last_rejected = true;
                    return;
                }
                self.hub.disconnect(self.client_ids[slot]);
                self.connected[slot] = false;
                self.client_ids[slot] = 0;
            },
            .create_surface => |op| {
                if (!self.connected[op.slot]) {
                    self.last_rejected = true;
                    return;
                }
                const sid: u32 = @as(u32, op.surface_idx) + 1;
                const root_id: u32 = 100 + @as(u32, op.surface_idx) * 10;
                var title: [31]u8 = @splat(0);
                @memcpy(title[0..4], "surf");
                var cmd: protocol.Command = .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = 0 },
                    .payload = .{ .create_surface = .{
                        .surface_id = sid,
                        .root_node_id = root_id,
                        .bounds = .{ 0, 0, 320, 200 },
                        .title_len = 4,
                        .title = title,
                    } },
                };
                self.last_rejected = self.sendCommandAndCheckRejected(self.client_ids[op.slot], &cmd);
            },
            .destroy_surface => |op| {
                if (!self.connected[op.slot]) {
                    self.last_rejected = true;
                    return;
                }
                const sid: u32 = @as(u32, op.surface_idx) + 1;
                const owner_before = self.hub.ownerOfSurface(sid);
                if (self.inject_cross_client_destroy_bug) {
                    if (owner_before != 0 and owner_before != self.client_ids[op.slot]) {
                        // Synthetic regression used only by the shrinker self-check.
                        self.last_rejected = false;
                        return;
                    }
                }
                var cmd: protocol.Command = .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.destroy_surface), .seq = 0 },
                    .payload = .{ .destroy_surface = .{ .surface_id = sid } },
                };
                self.last_rejected = self.sendCommandAndCheckRejected(self.client_ids[op.slot], &cmd);
                if (!self.last_rejected) {
                    self.last_destroy_outcome = .destroyed_live;
                } else if (owner_before != 0 and owner_before != self.client_ids[op.slot]) {
                    self.last_destroy_outcome = .rejected_foreign;
                } else {
                    self.last_destroy_outcome = .rejected_missing;
                }
            },
            .replay_seek_zero => |slot| {
                if (!self.connected[slot]) {
                    self.last_rejected = true;
                    self.last_rewind_rejected = true;
                    return;
                }
                var cmd: protocol.Command = .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.replay_seek), .seq = 0 },
                    .payload = .{ .replay_seek = .{ .target_len = 0 } },
                };
                self.last_rejected = self.sendCommandAndCheckRejected(self.client_ids[slot], &cmd);
                self.last_rewind_rejected = self.last_rejected;
            },
        }
    }

    pub fn projectToModel(self: *const EtchHubSut) EtchHubModel.State {
        const hlen = self.comp.history_len;
        var single_owner: u32 = 0;
        var mixed = false;
        if (hlen > 0) {
            const limit = @min(hlen, etch.MAX_HISTORY);
            single_owner = self.hub.history_client_id[0];
            var i: u32 = 1;
            while (i < limit) : (i += 1) {
                if (self.hub.history_client_id[i] != single_owner) {
                    single_owner = 0;
                    mixed = true;
                    break;
                }
            }
        }
        return .{
            .connected = self.connected,
            .client_ids = self.client_ids,
            .next_cid = self.hub.next_client_id,
            .surface_owner = .{
                self.hub.ownerOfSurface(1),
                self.hub.ownerOfSurface(2),
            },
            .history_len = hlen,
            .history_cursor = self.comp.history_cursor,
            .history_single_owner = single_owner,
            .history_mixed = mixed,
            .last_rejected = self.last_rejected,
            .last_rewind_rejected = self.last_rewind_rejected,
            .last_destroy_outcome = self.last_destroy_outcome,
        };
    }

    pub fn inv_hub_structural_invariants(self: *const EtchHubSut) bool {
        self.hub.assertInvariants();
        return true;
    }
};

fn nextEtchHubStep(_: void, prng: *std.Random.SplitMix64, _: usize) sinebar.TraceStep(EtchHubAction) {
    const r = prng.next();
    const slot: u1 = @truncate(r);
    const surf: u1 = @truncate(r >> 1);
    const kind: u3 = @truncate(r >> 2);
    const action: EtchHubAction = switch (kind) {
        0 => .{ .connect = slot },
        1 => .{ .disconnect = slot },
        2, 3 => .{ .create_surface = .{ .slot = slot, .surface_idx = surf } },
        4, 5 => .{ .destroy_surface = .{ .slot = slot, .surface_idx = surf } },
        6, 7 => .{ .replay_seek_zero = slot },
    };
    return .{ .action = action };
}

test "sinebar oracle: EtchHub ownership & history-rewind BFS + ShadowRunner + shrinkTrace" {
    const gpa = std.testing.allocator;

    // 1. Exhaustive BFS transition, safety, and witness-corpus synthesis on EtchHubModel.
    const Bfs = sinebar.BfsModelChecker(EtchHubModel, EtchHubAction);
    var bfs_res = try Bfs.check(gpa, .{
        .max_states = 2048,
        .max_depth = 8,
        .min_depth_reached = 4,
        .record_witness_corpus = true,
    });
    defer bfs_res.deinit(gpa);
    try std.testing.expect(bfs_res.status == .completed or bfs_res.status == .budget_exhausted);
    try bfs_res.expectExploredAtLeast(64, 4);
    try bfs_res.expectAllPropertiesReached();
    try std.testing.expectEqual(@as(usize, 6), bfs_res.properties_total);
    try std.testing.expectEqual(@as(usize, 6), bfs_res.properties_reached);
    try std.testing.expect(bfs_res.witness_corpus.len >= 6);

    const mixed_rewind_witness = bfs_res.propertyWitness("reachable_mixed_history_rewind_rejected") orelse return error.TestUnexpectedResult;
    try std.testing.expect(mixed_rewind_witness.reached);
    try std.testing.expect(mixed_rewind_witness.steps.len > 0);
    try std.testing.expect(std.meta.activeTag(mixed_rewind_witness.steps[mixed_rewind_witness.steps.len - 1].action) == .replay_seek_zero);

    // Verify the synthesized corpus explicitly distinguishes live vs rejected destroy_surface outcomes.
    for ([_][]const u8{
        "sometimes_live_surface_destroyed",
        "sometimes_missing_surface_destroy_rejected",
        "reachable_cross_client_destroy_rejected",
    }) |prop_name| {
        const w = bfs_res.propertyWitness(prop_name) orelse return error.TestUnexpectedResult;
        try std.testing.expect(w.reached and w.steps.len > 0);
        try std.testing.expect(std.meta.activeTag(w.steps[w.steps.len - 1].action) == .destroy_surface);
    }

    // 2. Model-vs-SUT ShadowRunner replaying the full BFS-synthesized witness corpus
    //    (properties + accepted/rejected action transitions) against the real EtchHub + EtchCompositor.
    const Runner = sinebar.ShadowRunner(EtchHubModel, EtchHubSut, EtchHubAction);
    const etch_corpus = try Runner.runCorpus(gpa, bfs_res.witness_corpus, .{
        .require_all_properties = true,
    });
    try std.testing.expect(etch_corpus.passed);
    try etch_corpus.expectAllPropertiesReached();
    try std.testing.expectEqual(bfs_res.witness_corpus.len, etch_corpus.witnesses_run);
    const profile = sinebar.activeAuditProfile();
    const seeds: usize = if (profile == .deep) 32 else 8;
    const steps_per_seed: usize = if (profile == .deep) 64 else 32;

    for (0..seeds) |seed_idx| {
        const seed: u64 = deriveSeed(0x4554_4348_0000_0001, seed_idx);
        var res = try Runner.runSeeded(gpa, seed, steps_per_seed, .{ .seed = seed }, {}, nextEtchHubStep);
        defer res.deinit(gpa);
        try std.testing.expect(res.summary.passed);
    }

    // 2b. Projection-field sensitivity self-audit verifying every EtchHubModel.State field
    //     (including nested array elements) is observed by ShadowRunner.
    const etch_sens_trace = [_]sinebar.TraceStep(EtchHubAction){
        .{ .action = .{ .connect = 0 } },
        .{ .action = .{ .create_surface = .{ .slot = 0, .surface_idx = 0 } } },
        .{ .action = .{ .connect = 1 } },
        .{ .action = .{ .create_surface = .{ .slot = 1, .surface_idx = 1 } } },
        .{ .action = .{ .destroy_surface = .{ .slot = 1, .surface_idx = 0 } } }, // rejected cross-client destroy
        .{ .action = .{ .disconnect = 1 } },
        .{ .action = .{ .replay_seek_zero = 0 } },
    };
    const etch_sens = Runner.auditSensitivityWithConfig(&etch_sens_trace, .{}, .{ .deep_nested = true });
    try etch_sens.expectAllDetected();

    // 3. Signature-locked shrinker falsification check on a synthetic cross-client destroy regression.
    const BuggySut = struct {
        inner: EtchHubSut,
        pub fn init(allocator: std.mem.Allocator) !@This() {
            var inner = try EtchHubSut.init(allocator);
            inner.inject_cross_client_destroy_bug = true;
            return .{ .inner = inner };
        }
        pub fn deinit(self: *@This()) void {
            self.inner.deinit();
        }
        pub fn step(self: *@This(), action: EtchHubAction) void {
            self.inner.step(action);
        }
        pub fn projectToModel(self: *const @This()) EtchHubModel.State {
            return self.inner.projectToModel();
        }
    };
    const BuggyRunner = sinebar.ShadowRunner(EtchHubModel, BuggySut, EtchHubAction);
    const long_trace = [_]sinebar.TraceStep(EtchHubAction){
        .{ .action = .{ .connect = 0 } },
        .{ .action = .{ .create_surface = .{ .slot = 0, .surface_idx = 0 } } },
        .{ .action = .{ .create_surface = .{ .slot = 0, .surface_idx = 1 } } },
        .{ .action = .{ .replay_seek_zero = 0 } },
        .{ .action = .{ .create_surface = .{ .slot = 0, .surface_idx = 0 } } },
        .{ .action = .{ .connect = 1 } },
        .{ .action = .{ .create_surface = .{ .slot = 1, .surface_idx = 1 } } },
        .{ .action = .{ .destroy_surface = .{ .slot = 1, .surface_idx = 1 } } },
        .{ .action = .{ .destroy_surface = .{ .slot = 1, .surface_idx = 0 } } }, // cross-client hijack
    };
    const bug_summary = BuggyRunner.runTrace(&long_trace, .{});
    try std.testing.expect(!bug_summary.passed);
    const sig = bug_summary.signature().?;
    try std.testing.expectEqual(sinebar.FailureKind.state_mismatch, sig.failure_kind);

    var shrunk = try BuggyRunner.shrinkFailure(gpa, &long_trace, sig, .{}, .{});
    defer shrunk.deinit(gpa);
    try std.testing.expect(shrunk.steps.len <= 4);
    try std.testing.expect(shrunk.steps.len < long_trace.len);
    const recheck = BuggyRunner.runTrace(shrunk.steps, .{});
    try std.testing.expect(!recheck.passed);
    try std.testing.expect(recheck.signature().?.eql(sig));
}

// ============================================================================
// Oracle 2: DualTrackSurface incarnation safety (BfsModelChecker checkTransition + ShadowRunner)
// ============================================================================

const DualTrackAction = enum(u8) {
    publish_btn_a,
    remove_all_nodes,
    present_retained,
    present_non_retained,
    enqueue_reliable_input,
    recreate_surface,
    probe_stale_surface_id,
    probe_stale_surface_spatial,
    probe_stale_node_incarnation,
};

const DualTrackModel = struct {
    pub const State = struct {
        pub const ProbeKind = enum(u8) {
            none,
            surface_id,
            surface_spatial,
            node_incarnation,
        };

        incarnation_delta: u32 = 0,
        presentation_frame_id: u64 = 0,
        action_gen: u64 = 0,
        has_btn_a: bool = false,
        btn_a_incarnation_epoch: u32 = 0,
        has_retained_snapshot: bool = false,
        reliable_input_len: u32 = 0,
        /// Captured prior incarnation delta (1-based; 0 = none captured yet).
        saved_old_incarnation: bool = false,
        /// Captured prior btn_a incarnation epoch before removal/re-publish.
        saved_old_btn_epoch: u32 = 0,
        /// Kind of the most recent probe action (`.none` for non-probe actions).
        last_probe_kind: ProbeKind = .none,
        /// Status of last probe action.
        last_probe_status: etch_v2.ActionStatus = .accepted,
    };

    pub const max_actions: usize = 16;

    pub fn init() State {
        return .{};
    }

    pub fn step(state: *State, action: DualTrackAction) void {
        state.last_probe_kind = .none;
        switch (action) {
            .publish_btn_a => {
                if (!state.has_btn_a) {
                    state.has_btn_a = true;
                    state.btn_a_incarnation_epoch += 1;
                    state.action_gen += 1;
                }
                state.last_probe_status = .accepted;
            },
            .remove_all_nodes => {
                if (state.has_btn_a) {
                    state.saved_old_btn_epoch = state.btn_a_incarnation_epoch;
                    state.has_btn_a = false;
                    state.action_gen += 1;
                }
                state.last_probe_status = .accepted;
            },
            .present_retained => {
                state.presentation_frame_id += 1;
                state.has_retained_snapshot = true;
                state.last_probe_status = .accepted;
            },
            .present_non_retained => {
                state.presentation_frame_id += 1;
                state.last_probe_status = .accepted;
            },
            .enqueue_reliable_input => {
                if (state.reliable_input_len < etch_v2.RELIABLE_INPUT_CAP) {
                    state.reliable_input_len += 1;
                }
                state.last_probe_status = .accepted;
            },
            .recreate_surface => {
                state.saved_old_incarnation = true;
                state.incarnation_delta += 1;
                state.presentation_frame_id = 0;
                state.action_gen += 1;
                state.has_btn_a = false;
                state.has_retained_snapshot = false;
                state.saved_old_btn_epoch = 0;
                state.last_probe_status = .accepted;
            },
            .probe_stale_surface_id => {
                state.last_probe_kind = .surface_id;
                if (state.saved_old_incarnation) {
                    state.last_probe_status = .stale_incarnation;
                } else {
                    state.last_probe_status = .accepted;
                }
            },
            .probe_stale_surface_spatial => {
                state.last_probe_kind = .surface_spatial;
                if (state.saved_old_incarnation) {
                    state.last_probe_status = .stale_incarnation;
                } else {
                    state.last_probe_status = .accepted;
                }
            },
            .probe_stale_node_incarnation => {
                state.last_probe_kind = .node_incarnation;
                if (state.has_btn_a and state.saved_old_btn_epoch > 0 and state.saved_old_btn_epoch != state.btn_a_incarnation_epoch) {
                    state.last_probe_status = .stale_generation;
                } else {
                    state.last_probe_status = .accepted;
                }
            },
        }
    }

    pub fn actions(state: *const State, out: []DualTrackAction) []const DualTrackAction {
        _ = state;
        const all = [_]DualTrackAction{
            .publish_btn_a,
            .remove_all_nodes,
            .present_retained,
            .present_non_retained,
            .enqueue_reliable_input,
            .recreate_surface,
            .probe_stale_surface_id,
            .probe_stale_surface_spatial,
            .probe_stale_node_incarnation,
        };
        @memcpy(out[0..all.len], &all);
        return out[0..all.len];
    }

    pub fn inv_reliable_input_bounded(state: *const State) bool {
        return state.reliable_input_len <= etch_v2.RELIABLE_INPUT_CAP;
    }

    pub fn checkTransition(before: *const State, after: *const State, action: DualTrackAction) ?[]const u8 {
        if (after.incarnation_delta < before.incarnation_delta) {
            return "surface_incarnation_regressed";
        }
        if (after.action_gen < before.action_gen) {
            return "action_gen_regressed";
        }
        switch (action) {
            .recreate_surface => {
                if (after.incarnation_delta != before.incarnation_delta + 1) {
                    return "recreate_did_not_advance_incarnation";
                }
                if (after.presentation_frame_id != 0) {
                    return "recreate_did_not_reset_frame_id";
                }
                if (after.action_gen != before.action_gen + 1) {
                    return "recreate_did_not_advance_action_gen";
                }
                if (after.has_retained_snapshot) {
                    return "recreate_leaked_retained_snapshot";
                }
                if (after.reliable_input_len != before.reliable_input_len) {
                    return "recreate_dropped_reliable_input";
                }
            },
            .present_retained, .present_non_retained => {
                if (after.presentation_frame_id != before.presentation_frame_id + 1) {
                    return "present_frame_did_not_increment";
                }
            },
            .probe_stale_surface_id, .probe_stale_surface_spatial => {
                if (before.saved_old_incarnation and after.last_probe_status != .stale_incarnation) {
                    return "stale_surface_incarnation_accepted";
                }
            },
            .probe_stale_node_incarnation => {
                if (before.has_btn_a and before.saved_old_btn_epoch > 0 and before.saved_old_btn_epoch != before.btn_a_incarnation_epoch) {
                    if (after.last_probe_status != .stale_generation) {
                        return "stale_node_incarnation_accepted";
                    }
                }
            },
            else => {},
        }
        return null;
    }

    pub fn sometimes_recreated_with_retained_input(state: *const State) bool {
        return state.incarnation_delta > 0 and state.reliable_input_len > 0 and !state.has_retained_snapshot;
    }

    pub fn sometimes_stale_surface_id_rejected(state: *const State) bool {
        return state.saved_old_incarnation and
            state.last_probe_kind == .surface_id and
            state.last_probe_status == .stale_incarnation;
    }

    pub fn sometimes_stale_surface_spatial_rejected(state: *const State) bool {
        return state.saved_old_incarnation and
            state.last_probe_kind == .surface_spatial and
            state.last_probe_status == .stale_incarnation;
    }

    pub fn reachable_stale_node_rejected(state: *const State) bool {
        return state.has_btn_a and
            state.saved_old_btn_epoch > 0 and
            state.saved_old_btn_epoch != state.btn_a_incarnation_epoch and
            state.last_probe_kind == .node_incarnation and
            state.last_probe_status == .stale_generation;
    }
};

const DualTrackSut = struct {
    surf: etch_v2.DualTrackSurface,
    base_incarnation: u64,
    incarnation_delta: u32 = 0,
    saved_old_incarnation_val: u64 = 0,
    saved_old_frame_id: u64 = 0,
    btn_a_epoch: u32 = 0,
    saved_old_btn_epoch: u32 = 0,
    saved_old_btn_node_inc: u64 = 0,
    last_probe_kind: DualTrackModel.State.ProbeKind = .none,
    last_probe_status: etch_v2.ActionStatus = .accepted,

    pub fn init() DualTrackSut {
        const surf = etch_v2.DualTrackSurface.init(1, etch_v2.ActionCapabilities.uiButton(), .media_frame);
        return .{
            .surf = surf,
            .base_incarnation = surf.frame.surface_incarnation,
        };
    }

    pub fn step(self: *DualTrackSut, action: DualTrackAction) void {
        self.last_probe_kind = .none;
        const btn_a = [_]etch_v2.SemanticNode{
            etch_v2.SemanticNode.init(101, "Button A", etch_v2.ActionCapabilities.uiButton(), true, .{ 10, 20, 120, 32 }),
        };
        switch (action) {
            .publish_btn_a => {
                const had_before = self.surf.findLiveItem(101) != null;
                self.surf.publishSemantic(&btn_a);
                if (!had_before and self.surf.findLiveItem(101) != null) {
                    self.btn_a_epoch += 1;
                }
                self.last_probe_status = .accepted;
            },
            .remove_all_nodes => {
                if (self.surf.findLiveItem(101)) |live| {
                    self.saved_old_btn_epoch = self.btn_a_epoch;
                    self.saved_old_btn_node_inc = live.node_incarnation;
                    self.surf.publishSemantic(&.{});
                }
                self.last_probe_status = .accepted;
            },
            .present_retained => {
                _ = self.surf.presentFrame(640, 360, 0xABCD, true);
                self.last_probe_status = .accepted;
            },
            .present_non_retained => {
                _ = self.surf.presentFrame(640, 360, 0xABCD, false);
                self.last_probe_status = .accepted;
            },
            .enqueue_reliable_input => {
                var cmd: protocol.Command = .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.commit_frame), .seq = 1 },
                    .payload = .{ .commit = .{ .dt_ns = 16_666_667 } },
                };
                cmd.finalize();
                self.surf.enqueueReliableInput(cmd) catch {};
                self.last_probe_status = .accepted;
            },
            .recreate_surface => {
                self.saved_old_incarnation_val = self.surf.frame.surface_incarnation;
                self.saved_old_frame_id = if (self.surf.frame.presentation_frame_id > 0) self.surf.frame.presentation_frame_id else 1;
                self.surf.recreate();
                self.incarnation_delta += 1;
                self.saved_old_btn_epoch = 0;
                self.saved_old_btn_node_inc = 0;
                self.last_probe_status = .accepted;
            },
            .probe_stale_surface_id => {
                self.last_probe_kind = .surface_id;
                if (self.saved_old_incarnation_val != 0) {
                    const out = self.surf.resolveActionByIdWithIncarnation(
                        self.saved_old_incarnation_val,
                        self.surf.frame.action_gen,
                        101,
                        0,
                        .invoke,
                        true,
                    );
                    self.last_probe_status = out.status;
                } else {
                    self.last_probe_status = .accepted;
                }
            },
            .probe_stale_surface_spatial => {
                self.last_probe_kind = .surface_spatial;
                if (self.saved_old_incarnation_val != 0) {
                    const out = self.surf.resolveSpatialAction(
                        self.saved_old_incarnation_val,
                        self.saved_old_frame_id,
                        25,
                        30,
                        .invoke,
                    );
                    self.last_probe_status = out.status;
                } else {
                    self.last_probe_status = .accepted;
                }
            },
            .probe_stale_node_incarnation => {
                self.last_probe_kind = .node_incarnation;
                if (self.surf.findLiveItem(101) != null and self.saved_old_btn_node_inc != 0 and self.saved_old_btn_epoch != self.btn_a_epoch) {
                    const out = self.surf.resolveActionByIdWithIncarnation(
                        self.surf.frame.surface_incarnation,
                        self.surf.frame.action_gen,
                        101,
                        self.saved_old_btn_node_inc,
                        .invoke,
                        true,
                    );
                    self.last_probe_status = out.status;
                } else {
                    self.last_probe_status = .accepted;
                }
            },
        }
    }

    pub fn projectToModel(self: *const DualTrackSut) DualTrackModel.State {
        return .{
            .incarnation_delta = self.incarnation_delta,
            .presentation_frame_id = self.surf.frame.presentation_frame_id,
            .action_gen = self.surf.frame.action_gen,
            .has_btn_a = self.surf.findLiveItem(101) != null,
            .btn_a_incarnation_epoch = self.btn_a_epoch,
            .has_retained_snapshot = self.surf.has_retained_snapshot,
            .reliable_input_len = @intCast(self.surf.input_head -% self.surf.input_tail),
            .saved_old_incarnation = self.saved_old_incarnation_val != 0,
            .saved_old_btn_epoch = self.saved_old_btn_epoch,
            .last_probe_kind = self.last_probe_kind,
            .last_probe_status = self.last_probe_status,
        };
    }

    pub fn inv_monotonic_global_incarnation(self: *const DualTrackSut) bool {
        return self.surf.frame.surface_incarnation >= self.base_incarnation + self.incarnation_delta;
    }
};

fn nextDualTrackStep(recreate_hits: *usize, prng: *std.Random.SplitMix64, _: usize) sinebar.TraceStep(DualTrackAction) {
    const all = [_]DualTrackAction{
        .publish_btn_a,
        .remove_all_nodes,
        .present_retained,
        .present_non_retained,
        .enqueue_reliable_input,
        .recreate_surface,
        .probe_stale_surface_id,
        .probe_stale_surface_spatial,
        .probe_stale_node_incarnation,
    };
    const idx = @as(usize, @truncate(prng.next())) % all.len;
    const action = all[idx];
    if (action == .recreate_surface) {
        recreate_hits.* += 1;
    }
    return .{ .action = action };
}

test "sinebar oracle: DualTrackSurface incarnation safety BFS checkTransition + ShadowRunner" {
    const gpa = std.testing.allocator;

    // 1. BFS model check enforcing two-state transition invariants (checkTransition)
    //    and synthesizing a concrete witness corpus across properties and action outcomes.
    const Bfs = sinebar.BfsModelChecker(DualTrackModel, DualTrackAction);
    var bfs_res = try Bfs.check(gpa, .{
        .max_states = 2048,
        .max_depth = 7,
        .min_depth_reached = 3,
        .record_witness_corpus = true,
    });
    defer bfs_res.deinit(gpa);
    try std.testing.expect(bfs_res.status == .completed or bfs_res.status == .budget_exhausted);
    try bfs_res.expectExploredAtLeast(64, 3);
    try bfs_res.expectAllPropertiesReached();
    try std.testing.expectEqual(@as(usize, 4), bfs_res.properties_total);
    try std.testing.expectEqual(@as(usize, 4), bfs_res.properties_reached);
    try std.testing.expect(bfs_res.witness_corpus.len >= 4);

    // Verify the synthesized corpus hits all three stale-probe rejection resolvers.
    for ([_]struct { name: []const u8, action: DualTrackAction }{
        .{ .name = "sometimes_stale_surface_id_rejected", .action = .probe_stale_surface_id },
        .{ .name = "sometimes_stale_surface_spatial_rejected", .action = .probe_stale_surface_spatial },
        .{ .name = "reachable_stale_node_rejected", .action = .probe_stale_node_incarnation },
    }) |spec| {
        const w = bfs_res.propertyWitness(spec.name) orelse return error.TestUnexpectedResult;
        try std.testing.expect(w.reached and w.steps.len > 0);
        try std.testing.expectEqual(spec.action, w.steps[w.steps.len - 1].action);
    }

    // 2. Replay the full BFS-synthesized witness corpus against the real DualTrackSurface,
    //    then verify the targeted recreate/stale-probe regression trace with PropertyTracker.
    const Runner = sinebar.ShadowRunner(DualTrackModel, DualTrackSut, DualTrackAction);
    const dual_corpus = try Runner.runCorpus(gpa, bfs_res.witness_corpus, .{
        .require_all_properties = true,
    });
    try std.testing.expect(dual_corpus.passed);
    try dual_corpus.expectAllPropertiesReached();
    try std.testing.expectEqual(bfs_res.witness_corpus.len, dual_corpus.witnesses_run);

    const recreate_regression_trace = [_]sinebar.TraceStep(DualTrackAction){
        .{ .action = .publish_btn_a },
        .{ .action = .present_retained },
        .{ .action = .enqueue_reliable_input },
        .{ .action = .recreate_surface },
        .{ .action = .probe_stale_surface_id },
        .{ .action = .probe_stale_surface_spatial },
        .{ .action = .publish_btn_a },
        .{ .action = .remove_all_nodes },
        .{ .action = .publish_btn_a },
        .{ .action = .probe_stale_node_incarnation },
        .{ .action = .recreate_surface },
    };
    var reg_props: sinebar.PropertyTracker(DualTrackModel) = .{};
    const recreate_summary = Runner.runTraceObserving(&recreate_regression_trace, .{}, &reg_props);
    try std.testing.expect(recreate_summary.passed);
    try reg_props.expectAllReached();

    // 2b. Projection-field sensitivity self-audit verifying every DualTrackModel.State field
    //     is observed by ShadowRunner.
    const dual_sens = Runner.auditSensitivityWithConfig(&recreate_regression_trace, .{}, .{ .deep_nested = true });
    try dual_sens.expectAllDetected();

    // 3. ShadowRunner verifying real DualTrackSurface matches model across independent seeded traces.
    const profile = sinebar.activeAuditProfile();
    const seeds: usize = if (profile == .deep) 32 else 8;
    const steps_per_seed: usize = if (profile == .deep) 64 else 32;

    var recreate_hits: usize = 0;
    var prev_seed: u64 = 0;
    for (0..seeds) |seed_idx| {
        const seed: u64 = deriveSeed(0x4454_5346_0000_0001, seed_idx);
        if (seed_idx > 0) {
            try std.testing.expect(seed -% prev_seed != 0x9e37_79b9_7f4a_7c15);
        }
        prev_seed = seed;
        var res = try Runner.runSeeded(gpa, seed, steps_per_seed, .{ .seed = seed }, &recreate_hits, nextDualTrackStep);
        defer res.deinit(gpa);
        try std.testing.expect(res.summary.passed);
    }
    try std.testing.expect(recreate_hits > 0);
}

// ============================================================================
// Oracle 3: cpu_raster full-vs-tiled parity (DifferentialOracle + poisons)
// ============================================================================

const RASTER_W: u32 = 96;
const RASTER_H: u32 = 64;
const RASTER_PIXELS: usize = RASTER_W * RASTER_H * 4;
const MAX_SCENE_INSTANCES: usize = 8;

const RasterScene = struct {
    instances: [MAX_SCENE_INSTANCES]instance.Instance = @splat(.{}),
    count: usize = 0,
};

fn buildPoisonScene(seed: u64) RasterScene {
    var seed_bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &seed_bytes, seed, .little);
    var cursor = sinebar.poisons.ByteCursor.init(&seed_bytes);

    var scene: RasterScene = .{};
    const count: usize = 2 + (@as(usize, cursor.nextU8()) % (MAX_SCENE_INSTANCES - 1));
    scene.count = count;

    const kinds = [_]instance.Kind{ .rect, .glow, .segment, .arc };
    for (0..count) |i| {
        const inject_poison = (cursor.nextU8() % 4) == 0;
        const kind = cursor.choose(instance.Kind, &kinds);
        var inst: instance.Instance = .{
            .kind = @backingInt(kind),
            .fill_rgba = .{
                @as(f32, @floatFromInt(cursor.nextU8())) / 255.0,
                @as(f32, @floatFromInt(cursor.nextU8())) / 255.0,
                @as(f32, @floatFromInt(cursor.nextU8())) / 255.0,
                0.25 + 0.75 * (@as(f32, @floatFromInt(cursor.nextU8())) / 255.0),
            },
            .border_rgba = .{ 0.9, 0.95, 1.0, 0.6 },
        };

        if (inject_poison) {
            // Hostile geometry from Sinebar's canonical f32 poison pool (NaN, +/-Inf, subnormals, extremes).
            inst.rect = .{
                cursor.choose(f32, &sinebar.poisons.f32_poisons),
                cursor.choose(f32, &sinebar.poisons.f32_poisons),
                cursor.choose(f32, &sinebar.poisons.f32_poisons),
                cursor.choose(f32, &sinebar.poisons.f32_poisons),
            };
            inst.radii = .{
                cursor.choose(f32, &sinebar.poisons.f32_poisons),
                cursor.choose(f32, &sinebar.poisons.f32_poisons),
                cursor.choose(f32, &sinebar.poisons.f32_poisons),
                cursor.choose(f32, &sinebar.poisons.f32_poisons),
            };
        } else {
            // Multi-tile overlapping valid geometry exercising tile boundaries (32x32) and clipping.
            const x = @as(f32, @floatFromInt(cursor.nextU8() % 88)) - 4.0;
            const y = @as(f32, @floatFromInt(cursor.nextU8() % 56)) - 4.0;
            const w = @as(f32, @floatFromInt(4 + (cursor.nextU8() % 48)));
            const h = @as(f32, @floatFromInt(4 + (cursor.nextU8() % 40)));
            inst.rect = .{ x, y, w, h };
            const r = @as(f32, @floatFromInt(cursor.nextU8() % 12));
            inst.radii = .{ r, r, r, r };
            if (kind == .segment) {
                inst.rect = .{ x, y, x + w, y + h };
                inst.radii = .{ 1.5, 0.0, 0.0, 0.0 };
            } else if (kind == .arc) {
                inst.radii = .{ 0.0, 3.1415926, 2.0, 0.0 };
            } else {
                inst.border_width = @as(f32, @floatFromInt(cursor.nextU8() % 3));
            }
            if ((cursor.nextU8() % 3) == 0) {
                inst.flags |= instance.Instance.FLAG_CLIP_ENABLED;
                inst.clip_rect = .{
                    @as(f32, @floatFromInt(cursor.nextU8() % 48)),
                    @as(f32, @floatFromInt(cursor.nextU8() % 32)),
                    @as(f32, @floatFromInt(16 + (cursor.nextU8() % 64))),
                    @as(f32, @floatFromInt(16 + (cursor.nextU8() % 48))),
                };
            }
        }
        scene.instances[i] = inst;
    }
    return scene;
}

const RasterDigest = struct {
    pixel_hash: u64,
    first_pixel: [4]u8,
    mid_pixel: [4]u8,
    last_pixel: [4]u8,
};

fn digestFrame(pixels: []const u8) RasterDigest {
    const mid = (RASTER_PIXELS / 2) & ~@as(usize, 3);
    return .{
        .pixel_hash = std.hash.Wyhash.hash(0x517e_ba70, pixels),
        .first_pixel = pixels[0..4].*,
        .mid_pixel = pixels[mid .. mid + 4].*,
        .last_pixel = pixels[RASTER_PIXELS - 4 .. RASTER_PIXELS].*,
    };
}

fn evalFullRaster(scene: RasterScene) RasterDigest {
    var pixels: [RASTER_PIXELS]u8 = @splat(0);
    var fb = cpu_raster.Framebuffer.init(RASTER_W, RASTER_H, &pixels);
    cpu_raster.rasterizeWithAtlas(&fb, scene.instances[0..scene.count], theme.DARK.bg, null, null);
    return digestFrame(&pixels);
}

fn evalTiledRaster(scene: RasterScene) RasterDigest {
    var pixels: [RASTER_PIXELS]u8 = @splat(0);
    var fb = cpu_raster.Framebuffer.init(RASTER_W, RASTER_H, &pixels);
    var grid = spatial_grid.SpatialGrid.init(RASTER_W, RASTER_H);
    var dmg: damage_mod.DamageTracker = .{};
    dmg.markFull(RASTER_W, RASTER_H);
    _ = cpu_raster.rasterizeTiledDamageWithAtlas(&fb, scene.instances[0..scene.count], theme.DARK.bg, null, null, &grid, &dmg);
    return digestFrame(&pixels);
}

test "sinebar oracle: cpu_raster full-vs-tiled bit-exact DifferentialOracle + Poisons" {
    const gpa = std.testing.allocator;
    const profile = sinebar.activeAuditProfile();
    const batch_len: usize = if (profile == .deep) 64 else 20;

    const scenes = try gpa.alloc(RasterScene, batch_len);
    defer gpa.free(scenes);

    const int_poisons = sinebar.poisons.intPoisons(u64);
    for (0..batch_len) |i| {
        const poison_mix = int_poisons[i % int_poisons.len];
        const seed = deriveSeed(0x5241_5354_0000_0001, i) ^ poison_mix;
        scenes[i] = buildPoisonScene(seed);
    }

    // 1. Batch DifferentialOracle check (bit-exact across all poison + multi-tile scenes).
    const Oracle = sinebar.DifferentialOracle(RasterScene, RasterDigest);
    const batch_res = Oracle.compareBatch(scenes, evalFullRaster, evalTiledRaster, .bit_exact);
    try std.testing.expect(batch_res.passed);
    try std.testing.expectEqual(batch_len, batch_res.compared_count);

    // 2. Incremental partial-damage tiled update vs full-frame pixel-slice DifferentialOracle check.
    var px_full: [RASTER_PIXELS]u8 = @splat(0);
    var px_tiled: [RASTER_PIXELS]u8 = @splat(0);
    var fb_full = cpu_raster.Framebuffer.init(RASTER_W, RASTER_H, &px_full);
    var fb_tiled = cpu_raster.Framebuffer.init(RASTER_W, RASTER_H, &px_tiled);

    const grid = try gpa.create(spatial_grid.SpatialGrid);
    defer gpa.destroy(grid);
    grid.* = spatial_grid.SpatialGrid.init(RASTER_W, RASTER_H);

    // Prime initial frame with scenes[0].
    var dmg: damage_mod.DamageTracker = .{};
    dmg.markFull(RASTER_W, RASTER_H);
    cpu_raster.rasterizeWithAtlas(&fb_full, scenes[0].instances[0..scenes[0].count], theme.DARK.bg, null, null);
    _ = cpu_raster.rasterizeTiledDamageWithAtlas(&fb_tiled, scenes[0].instances[0..scenes[0].count], theme.DARK.bg, null, null, grid, &dmg);

    const init_cmp = sinebar.diff.compareSlices(u8, &px_full, &px_tiled, .bit_exact);
    try std.testing.expect(init_cmp.passed);

    // Incrementally transition across consecutive poison/valid frames using DamageTracker.diffInstances.
    for (1..@min(batch_len, 10)) |i| {
        const prev = scenes[i - 1].instances[0..scenes[i - 1].count];
        const curr = scenes[i].instances[0..scenes[i].count];
        dmg.diffInstances(prev, curr, @floatFromInt(RASTER_W), @floatFromInt(RASTER_H));
        cpu_raster.rasterizeWithAtlas(&fb_full, curr, theme.DARK.bg, null, null);
        _ = cpu_raster.rasterizeTiledDamageWithAtlas(&fb_tiled, curr, theme.DARK.bg, null, null, grid, &dmg);

        const cmp = sinebar.diff.compareSlices(u8, &px_full, &px_tiled, .bit_exact);
        try std.testing.expect(cmp.passed);
        try std.testing.expectEqual(RASTER_PIXELS, cmp.compared_count);
    }
}
