//! One policy instance per region. All IDs are nonzero u32, zero denotes
//! failure. The host owns the UI and validates the candidate's actual schema
//! and output before stage/commit. Never expose this module to candidate code.
const runtime = @import("replacement.zig");
const Version = runtime.Version;

// The initial handle names the stable host-owned session root. A cold core
// rebinds that root after migration, without adopting the old linear memory.
const Root = struct {
    id: u32,
    schema_id: u32,

    pub fn schema(self: Root) u32 {
        return self.schema_id;
    }

    fn migrate(self: Root, _: Version, to: Version, _: runtime.Plan) !Root {
        return .{ .id = self.id, .schema_id = to.schema };
    }
};

const Policy = runtime.Session(Root);
var session: ?Policy = null;

export fn init(core: u32, schema: u32, revision: u32, handle: u32) u32 {
    if (session != null) return 0;
    session = Policy.init(.{ .core = core, .schema = schema, .revision = revision }, handle, .{
        .id = handle,
        .schema_id = schema,
    }) catch return 0;
    return generation();
}

export fn generation() u32 {
    return if (session) |*s| s.active.generation else 0;
}

export fn begin(expected_generation: u32, core: u32, schema: u32, revision: u32, handle: u32) u32 {
    if (session == null) return 0;
    const s = &session.?;
    return s.begin(expected_generation, .{ .core = core, .schema = schema, .revision = revision }, handle) catch 0;
}

export fn plan(attempt: u32) u32 {
    if (session == null) return 0;
    const s = &session.?;
    return @backingInt(s.plan(attempt) catch return 0);
}

export fn stage(attempt: u32) u32 {
    if (session == null) return 0;
    const s = &session.?;
    s.stage(attempt, Root.migrate) catch return 0;
    return 1;
}

export fn commit(attempt: u32) u32 {
    if (session == null) return 0;
    const s = &session.?;
    return s.commit(attempt) catch 0;
}

export fn abort(attempt: u32) u32 {
    if (session == null) return 0;
    const s = &session.?;
    s.abort(attempt) catch return 0;
    return 1;
}

export fn begin_effect(expected_generation: u32) u32 {
    if (session == null) return 0;
    const s = &session.?;
    return s.beginEffect(expected_generation) catch 0;
}

export fn finish_effect(expected_generation: u32, receipt: u32) u32 {
    if (session == null) return 0;
    const s = &session.?;
    s.finishEffect(expected_generation, receipt) catch return 0;
    return 1;
}

test "policy rejects reinitialization, stale callbacks, live effects and aborted attempts" {
    const t = @import("std").testing;
    defer session = null;
    try t.expectEqual(0, generation());
    try t.expectEqual(0, begin(1, 1, 1, 2, 3));
    try t.expectEqual(0, init(0, 1, 1, 41));
    try t.expectEqual(1, init(1, 1, 1, 41));
    const effect = begin_effect(1);
    try t.expect(effect != 0);
    try t.expectEqual(0, init(1, 1, 1, 42));
    try t.expectEqual(0, begin(1, 1, 2, 2, 42));
    try t.expectEqual(0, finish_effect(1, effect + 1));
    try t.expectEqual(1, finish_effect(1, effect));
    const first = begin(1, 1, 2, 2, 42);
    try t.expectEqual(1, plan(first));
    try t.expectEqual(0, commit(first));
    try t.expectEqual(1, stage(first));
    try t.expectEqual(1, abort(first));
    const second = begin(1, 2, 3, 2, 43);
    try t.expectEqual(2, plan(second));
    try t.expectEqual(0, stage(first));
    try t.expectEqual(0, abort(first));
    try t.expectEqual(1, stage(second));
    try t.expectEqual(0, begin_effect(1));
    try t.expectEqual(2, commit(second));
    try t.expectEqual(2, generation());
    try t.expectEqual(0, begin_effect(1));
    try t.expectEqual(0, commit(second));
    try t.expectEqual(41, session.?.active.state.id);
    try t.expectEqual(3, session.?.active.state.schema_id);
    try t.expectEqual(43, session.?.active.instance);
}
