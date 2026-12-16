//! One serialized owner per live region. The host loads, validates and disposes
//! instances. This module performs no I/O and never runs a candidate's effects.
//! Generations are local to the session. Etch surface incarnation, presentation
//! frame and action generation remain independent checks at the transport edge.
const std = @import("std");

pub const Version = struct {
    core: u32,
    schema: u32,
    revision: u32,

    fn valid(self: Version) bool {
        return self.core != 0 and self.schema != 0 and self.revision != 0;
    }
};

pub const Plan = enum(u32) {
    /// Replace logic while retaining the host core.
    hot = 1,
    /// Only a different core ABI permits a fresh core instance.
    cold = 2,
};

// A shallow copy of a slice or pointer would allow a failed migration to
// mutate the live tree. Store bounded values or stable, host-owned IDs.
fn selfContained(comptime T: type) bool {
    switch (@typeInfo(T)) {
        .void, .bool, .int, .float, .@"enum" => return true,
        .array => |a| return selfContained(a.child),
        .optional => |o| return selfContained(o.child),
        inline .@"struct", .@"union" => |info| {
            inline for (info.field_types) |Field| if (!selfContained(Field)) return false;
            return true;
        },
        else => return false,
    }
}

/// State supplies schema() u32. A tagged union can represent several schemas.
/// Keep large resources outside the transaction and reference them by ID.
/// The host must serialize calls and never reenter a migration.
pub fn Session(comptime State: type) type {
    if (!selfContained(State)) @compileError("replacement state must own its values without pointers");
    return struct {
        const Self = @This();

        pub const Active = struct {
            version: Version,
            instance: u32,
            generation: u32,
            state: State,
        };

        const Candidate = struct {
            attempt: u32,
            version: Version,
            instance: u32,
            state: ?State = null,
        };

        active: Active,
        pending: ?Candidate = null,
        last_attempt: u32 = 0,
        last_effect: u32 = 0,
        effect_pending: bool = false,

        pub fn init(version: Version, instance: u32, state: State) !Self {
            if (!version.valid() or instance == 0) return error.InvalidVersion;
            if (state.schema() != version.schema) return error.SchemaMismatch;
            return .{ .active = .{ .version = version, .instance = instance, .generation = 1, .state = state } };
        }

        pub fn check(self: *const Self, generation: u32) !void {
            if (generation != self.active.generation) return error.StaleGeneration;
        }

        /// Publish an ordinary input result without changing the code generation.
        /// Queue input in the host while a replacement is being validated.
        pub fn update(self: *Self, generation: u32, state: State) !void {
            try self.check(generation);
            if (self.pending != null) return error.Busy;
            if (state.schema() != self.active.version.schema) return error.SchemaMismatch;
            self.active.state = state;
        }

        /// Each attempt gets a fresh ID, including retries of an aborted version.
        pub fn begin(self: *Self, generation: u32, target: Version, instance: u32) !u32 {
            try self.check(generation);
            if (self.pending != null or self.effect_pending) return error.Busy;
            if (!target.valid() or instance == 0) return error.InvalidVersion;
            if (instance == self.active.instance) return error.InstanceInUse;
            if (target.revision <= self.active.version.revision) return error.StaleRevision;
            if (generation == std.math.maxInt(u32) or self.last_attempt == std.math.maxInt(u32))
                return error.Exhausted;
            self.last_attempt += 1;
            self.pending = .{ .attempt = self.last_attempt, .version = target, .instance = instance };
            return self.last_attempt;
        }

        pub fn plan(self: *const Self, attempt: u32) !Plan {
            const candidate = &(self.pending orelse return error.StaleAttempt);
            if (candidate.attempt != attempt) return error.StaleAttempt;
            return if (candidate.version.core == self.active.version.core) .hot else .cold;
        }

        /// migrate(State, from, to, plan) returns a complete, independently
        /// owned State or an error. Migration failure cancels this attempt.
        pub fn stage(self: *Self, attempt: u32, comptime migrate: anytype) !void {
            const path = try self.plan(attempt);
            const candidate = &self.pending.?;
            if (candidate.state != null) return error.AlreadyStaged;
            errdefer self.pending = null;
            const next: State = try migrate(self.active.state, self.active.version, candidate.version, path);
            if (next.schema() != candidate.version.schema) return error.SchemaMismatch;
            candidate.state = next;
        }

        /// Validate the candidate's output in the host before publishing. All
        /// fallible steps precede the single publication on the owner thread.
        pub fn commit(self: *Self, attempt: u32) !u32 {
            _ = try self.plan(attempt);
            const candidate = &self.pending.?;
            const state = candidate.state orelse return error.NotStaged;
            self.active = .{
                .version = candidate.version,
                .instance = candidate.instance,
                .generation = self.active.generation + 1,
                .state = state,
            };
            self.pending = null;
            return self.active.generation;
        }

        pub fn abort(self: *Self, attempt: u32) !void {
            _ = try self.plan(attempt);
            self.pending = null;
        }

        /// Reserve before handing an irreversible action to the host. Never
        /// release on timeout or unknown outcome. Resolve the original action
        /// first, using the same generation and receipt. This is a local fence,
        /// not a durable network deduplication service.
        pub fn beginEffect(self: *Self, generation: u32) !u32 {
            try self.check(generation);
            if (self.pending != null or self.effect_pending) return error.Busy;
            if (self.last_effect == std.math.maxInt(u32)) return error.Exhausted;
            self.last_effect += 1;
            self.effect_pending = true;
            return self.last_effect;
        }

        pub fn finishEffect(self: *Self, generation: u32, receipt: u32) !void {
            try self.check(generation);
            if (!self.effect_pending or self.last_effect != receipt) return error.StaleEffect;
            self.effect_pending = false;
        }
    };
}

/// Application control records carried on a reliable side channel. The region
/// and incarnation are application IDs, never truncated Etch frame fields.
/// Resolve set_id against a local allowlist before passing a handle to begin().
pub const CONTROL_BYTES = 32;
const offer_magic = 0x31525542;
const ack_magic = 0x31415542;

pub const Offer = struct {
    region: u32,
    incarnation: u32,
    expected_generation: u32,
    version: Version,
    set_id: u32,

    pub fn encode(self: Offer) ![CONTROL_BYTES]u8 {
        return encodeControl(offer_magic, self.region, self.incarnation, self.expected_generation, self.version, self.set_id);
    }

    pub fn decode(bytes: []const u8) !Offer {
        const words = try decodeControl(offer_magic, bytes);
        return .{
            .region = words[1],
            .incarnation = words[2],
            .expected_generation = words[3],
            .version = .{ .core = words[4], .schema = words[5], .revision = words[6] },
            .set_id = words[7],
        };
    }
};

/// Describes the live set, including when answering a reconnect. Never
/// acknowledge a staged candidate as active.
pub const Ack = struct {
    region: u32,
    incarnation: u32,
    generation: u32,
    version: Version,
    set_id: u32,

    pub fn encode(self: Ack) ![CONTROL_BYTES]u8 {
        return encodeControl(ack_magic, self.region, self.incarnation, self.generation, self.version, self.set_id);
    }

    pub fn decode(bytes: []const u8) !Ack {
        const words = try decodeControl(ack_magic, bytes);
        return .{
            .region = words[1],
            .incarnation = words[2],
            .generation = words[3],
            .version = .{ .core = words[4], .schema = words[5], .revision = words[6] },
            .set_id = words[7],
        };
    }
};

fn encodeControl(magic: u32, region: u32, incarnation: u32, generation: u32, version: Version, set_id: u32) ![CONTROL_BYTES]u8 {
    const words = [_]u32{ magic, region, incarnation, generation, version.core, version.schema, version.revision, set_id };
    var bytes: [CONTROL_BYTES]u8 = undefined;
    for (words, 0..) |word, i| {
        if (word == 0) return error.InvalidField;
        std.mem.writeInt(u32, bytes[i * 4 ..][0..4], word, .little);
    }
    return bytes;
}

fn decodeControl(magic: u32, bytes: []const u8) ![8]u32 {
    if (bytes.len != CONTROL_BYTES) return error.InvalidSize;
    var words: [8]u32 = undefined;
    for (&words, 0..) |*word, i| {
        word.* = std.mem.readInt(u32, bytes[i * 4 ..][0..4], .little);
        if (word.* == 0) return error.InvalidField;
    }
    if (words[0] != magic) return error.InvalidMagic;
    return words;
}

const TestState = union(enum) {
    v1: u16,
    v2: struct { count: u32, selected: ?u32, draft: [4]u8 },

    pub fn schema(self: TestState) u32 {
        return switch (self) {
            .v1 => 1,
            .v2 => 2,
        };
    }

    fn migrate(self: TestState, from: Version, to: Version, path: Plan) !TestState {
        if (self.schema() != from.schema) return error.SchemaMismatch;
        if ((from.core == to.core) != (path == .hot)) return error.InvalidPlan;
        if (from.schema == to.schema) return self;
        if (from.schema == 1 and to.schema == 2) {
            return .{ .v2 = .{ .count = self.v1, .selected = null, .draft = "note".* } };
        }
        return error.UnknownSchema;
    }

    fn wrong(self: TestState, _: Version, _: Version, _: Plan) !TestState {
        return self;
    }
};

const initial: Version = .{ .core = 1, .schema = 1, .revision = 1 };
const upgrade: Version = .{ .core = 1, .schema = 2, .revision = 2 };
const t = std.testing;

test "hot migration publishes one typed state and cold core rebind keeps it" {
    var s = try Session(TestState).init(initial, 17, .{ .v1 = 7 });
    try s.update(1, .{ .v1 = 42 });
    const previous = s.active;
    const id = try s.begin(1, upgrade, 18);
    try t.expectEqual(Plan.hot, try s.plan(id));
    try t.expectError(error.Busy, s.begin(1, upgrade, 19));
    try t.expectError(error.Busy, s.update(1, .{ .v1 = 0 }));
    try t.expectError(error.Busy, s.beginEffect(1));
    try t.expectError(error.NotStaged, s.commit(id));
    try s.stage(id, TestState.migrate);
    try t.expectError(error.AlreadyStaged, s.stage(id, TestState.migrate));
    try t.expectEqualDeep(previous, s.active);
    try t.expectEqual(2, try s.commit(id));
    try t.expectEqual(18, s.active.instance);
    try t.expectEqualDeep(upgrade, s.active.version);
    try t.expectEqual(42, s.active.state.v2.count);
    try t.expectEqualSlices(u8, "note", &s.active.state.v2.draft);
    try t.expectError(error.StaleAttempt, s.commit(id));
    try t.expectError(error.StaleGeneration, s.update(1, .{ .v1 = 111 }));
    try t.expectError(error.StaleGeneration, s.beginEffect(1));
    try t.expectError(error.SchemaMismatch, s.update(2, .{ .v1 = 1 }));
    const cold = try s.begin(2, .{ .core = 2, .schema = 2, .revision = 3 }, 19);
    try t.expectEqual(Plan.cold, try s.plan(cold));
    try s.stage(cold, TestState.migrate);
    try t.expectEqual(3, try s.commit(cold));
    try t.expectEqual(42, s.active.state.v2.count);
    try t.expectEqual(2, s.active.version.core);
}

test "aborts, schema failures and outdated attempts cannot publish a candidate" {
    const S = Session(TestState);
    try t.expectError(error.SchemaMismatch, S.init(upgrade, 1, .{ .v1 = 1 }));
    var s = try S.init(initial, 1, .{ .v1 = 99 });
    const before = s.active;
    const aborted = try s.begin(1, upgrade, 2);
    try s.stage(aborted, TestState.migrate);
    try s.abort(aborted);
    const retry = try s.begin(1, upgrade, 2);
    try t.expect(retry != aborted);
    try t.expectError(error.StaleAttempt, s.abort(aborted));
    try t.expectError(error.StaleAttempt, s.stage(aborted, TestState.migrate));
    try t.expectError(error.StaleAttempt, s.commit(aborted));
    try t.expectError(error.SchemaMismatch, s.stage(retry, TestState.wrong));
    try t.expectError(error.StaleAttempt, s.commit(retry));
    const unknown = try s.begin(1, .{ .core = 1, .schema = 3, .revision = 2 }, 2);
    try t.expectEqual(Plan.hot, try s.plan(unknown));
    try t.expectError(error.UnknownSchema, s.stage(unknown, TestState.migrate));
    try t.expectError(error.StaleAttempt, s.commit(unknown));
    try t.expectEqualDeep(before, s.active);
    try t.expect(!selfContained(struct { bad: ?[]u8 }));
}

test "ambiguous effect blocks replacement until original receipt is resolved" {
    var s = try Session(TestState).init(initial, 1, .{ .v1 = 0 });
    const receipt = try s.beginEffect(1);
    try t.expectError(error.Busy, s.beginEffect(1));
    try t.expectError(error.StaleGeneration, s.finishEffect(2, receipt));
    try t.expectError(error.StaleEffect, s.finishEffect(1, receipt + 1));
    try t.expectError(error.Busy, s.begin(1, upgrade, 2));
    try s.finishEffect(1, receipt);
    try t.expectError(error.StaleEffect, s.finishEffect(1, receipt));
    const second = try s.beginEffect(1);
    try t.expectError(error.StaleEffect, s.finishEffect(1, receipt));
    try t.expectError(error.Busy, s.begin(1, upgrade, 2));
    try s.finishEffect(1, second);
    const change = try s.begin(1, upgrade, 2);
    try s.stage(change, TestState.migrate);
    _ = try s.commit(change);
    try t.expectError(error.StaleGeneration, s.finishEffect(1, second));
    try t.expect((try s.beginEffect(2)) > second);
}

test "invalid metadata, old revisions and exhausted counters fail closed" {
    const S = Session(TestState);
    try t.expectError(error.InvalidVersion, S.init(initial, 0, .{ .v1 = 1 }));
    var s = try S.init(initial, 1, .{ .v1 = 1 });
    try t.expectError(error.InvalidVersion, s.begin(1, .{ .core = 0, .schema = 2, .revision = 3 }, 2));
    try t.expectError(error.InstanceInUse, s.begin(1, upgrade, 1));
    try t.expectError(error.StaleRevision, s.begin(1, initial, 2));
    try t.expectError(error.StaleGeneration, s.begin(2, upgrade, 2));
    const max = std.math.maxInt(u32);
    s.last_effect = max;
    try t.expectError(error.Exhausted, s.beginEffect(1));
    s.last_attempt = max;
    try t.expectError(error.Exhausted, s.begin(1, upgrade, 2));
    s.last_attempt = 0;
    s.active.generation = max;
    try t.expectError(error.Exhausted, s.begin(max, upgrade, 2));
    try t.expect(s.pending == null and !s.effect_pending);
}

test "reliable application offer and live acknowledgement have distinct exact wire images" {
    const offer: Offer = .{ .region = 0x01020304, .incarnation = 2, .expected_generation = 3, .version = .{ .core = 4, .schema = 5, .revision = 6 }, .set_id = 0xffffffff };
    const ack: Ack = .{ .region = offer.region, .incarnation = 2, .generation = 3, .version = offer.version, .set_id = offer.set_id };
    const bytes = try offer.encode();
    const answer = try ack.encode();
    try t.expectEqualSlices(u8, "BUR1\x04\x03\x02\x01\x02\x00\x00\x00\x03\x00\x00\x00\x04\x00\x00\x00\x05\x00\x00\x00\x06\x00\x00\x00\xff\xff\xff\xff", &bytes);
    try t.expectEqualSlices(u8, "BUA1", answer[0..4]);
    try t.expectEqualSlices(u8, bytes[4..], answer[4..]);
    try t.expectEqualDeep(offer, try Offer.decode(&bytes));
    try t.expectEqualDeep(ack, try Ack.decode(&answer));
    try t.expectError(error.InvalidMagic, Offer.decode(&answer));
    try t.expectError(error.InvalidMagic, Ack.decode(&bytes));
    for (0..CONTROL_BYTES) |i| try t.expectError(error.InvalidSize, Offer.decode(bytes[0..i]));
    try t.expectError(error.InvalidSize, Ack.decode(&(answer ++ .{0})));
    for (0..8) |i| {
        var bad = bytes;
        @memset(bad[i * 4 ..][0..4], 0);
        try t.expectError(error.InvalidField, Offer.decode(&bad));
        bad = answer;
        @memset(bad[i * 4 ..][0..4], 0);
        try t.expectError(error.InvalidField, Ack.decode(&bad));
    }
    var invalid = ack;
    invalid.generation = 0;
    try t.expectError(error.InvalidField, invalid.encode());
}

/// Export a bounded transfer buffer and behavior ABI from a Zig Wasm module.
/// save may only write scratch bytes. restore and optional cold run exclusively
/// on a fresh instance. Reject unsupported schemas by returning an error.
pub fn exportBehavior(comptime version: Version, comptime capacity: u32, comptime Behavior: type) void {
    if (!version.valid() or capacity == 0 or capacity == 0xffffffff) @compileError("invalid replacement contract");
    const Abi = struct {
        var bytes: [capacity]u8 = undefined;
        fn core() callconv(.c) u32 {
            return version.core;
        }
        fn schema() callconv(.c) u32 {
            return version.schema;
        }
        fn revision() callconv(.c) u32 {
            return version.revision;
        }
        fn buffer() callconv(.c) usize {
            return @intFromPtr(&bytes);
        }
        fn limit() callconv(.c) u32 {
            return capacity;
        }
        fn save() callconv(.c) u32 {
            const size = Behavior.save(&bytes) catch return 0xffffffff;
            return if (size <= capacity) @intCast(size) else 0xffffffff;
        }
        fn restore(from: u32, size: u32) callconv(.c) u32 {
            if (size > capacity) return 0;
            Behavior.restore(from, bytes[0..size]) catch return 0;
            return 1;
        }
        fn cold(previous: u32, from: u32, size: u32) callconv(.c) u32 {
            if (size > capacity) return 0;
            Behavior.cold(previous, from, bytes[0..size]) catch return 0;
            return 1;
        }
        fn validate() callconv(.c) u32 {
            return @intFromBool(Behavior.validate());
        }
    };
    @export(&Abi.core, .{ .name = "burin_core" });
    @export(&Abi.schema, .{ .name = "burin_schema" });
    @export(&Abi.revision, .{ .name = "burin_revision" });
    @export(&Abi.buffer, .{ .name = "burin_buffer" });
    @export(&Abi.limit, .{ .name = "burin_capacity" });
    @export(&Abi.save, .{ .name = "burin_save" });
    @export(&Abi.restore, .{ .name = "burin_restore" });
    if (@hasDecl(Behavior, "cold")) @export(&Abi.cold, .{ .name = "burin_cold" });
    @export(&Abi.validate, .{ .name = "burin_validate" });
}
