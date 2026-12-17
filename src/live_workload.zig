//! Single-owner measurement fixture. The fixed route and revision schedule
//! are assertions for the benchmark, never an application update policy.
const std = @import("std");
const scene = @import("web_workloads.zig");
const native = @import("replacement_native.zig");
const v2 = @import("etch_v2.zig");
const modules = @import("modules");

var engine: native.Engine = undefined;
var session: native.Session = undefined;
const full_scene = @hasDecl(modules, "scene");
const limit = if (full_scene) 131072 else 65536;
var scene_id: u32 = 0;
var initialized: u32 = 0;
// The benchmark owns one job per process. The owner starts it before
// publishing READING, and only consumes it after READY or a worker join.
var job: if (full_scene) ?native.Session.Preparation else void = if (full_scene) null else {};
var active = false;
var w: u32 = 0;
var h: u32 = 0;
var generation: u32 = 1;
var calls: u32 = 0;
var label: [93:0]u8 = @splat(0);
var metric: [93:0]u8 = @splat(0);

fn copy(dst: *[93:0]u8, bytes: []const u8) void {
    @memcpy(dst[0..bytes.len], bytes);
    dst[bytes.len] = 0;
}

export fn live_init(path: ?[*:0]const u8, which: u32, width: u32, height: u32) c_int {
    if (active or width == 0 or height == 0 or scene.init(which) != 1) return 1;
    scene_id = which;
    initialized = 0;
    w = width;
    h = height;
    generation = 1;
    calls = 0;
    copy(&label, scene.currentName(0));
    copy(&metric, "");
    {
        engine = native.Engine.open(if (path) |p| std.mem.span(p) else "") catch return 3;
        session = native.Session.init(&engine, .{ .region = 9, .incarnation = 42 }, .{ .version = .{ .core = 1, .schema = 1, .revision = 1 }, .set_id = 1, .core_module = modules.bytes[0], .modules = &.{.{ .name = "view", .bytes = modules.bytes[0] }} }) catch {
            engine.close();
            return 4;
        };
    }
    active = true;
    return 0;
}

export fn live_close() void {
    if (active) {
        if (full_scene) discard();
        session.deinit();
        engine.close();
    }
    active = false;
}
export fn live_generation() u32 {
    return generation;
}
export fn live_calls() u32 {
    return calls;
}
export fn live_records() *const anyopaque {
    return scene.records();
}
export fn live_label() [*:0]const u8 {
    return &label;
}
export fn live_metric() [*:0]const u8 {
    return &metric;
}

export fn live_step(tick: u32) u32 {
    if (!active or tick != calls) return 0;
    const expected = (tick / 30 + generation - 1) % 4;
    const selected = session.call(generation, "view", "select", &.{tick}) catch return 0;
    if (selected != expected) return 0;
    if (full_scene and initialized != generation) {
        if ((session.call(generation, "view", "init", &.{scene_id}) catch return 0) != 1) return 0;
        initialized = generation;
    }
    const count = scene.frame(tick, selected, tick *% 7 % 1001, tick *% 19 % 1001, w, h);
    if (count == 0) return 0;
    if (full_scene) {
        const actual = session.call(generation, "view", "frame", &.{ tick, selected, tick *% 7 % 1001, tick *% 19 % 1001, w, h }) catch return 0;
        if (actual != count) return 0;
        const records = session.moduleBytes(generation, "view", "instances_ptr", count * 128) catch return 0;
        if (!std.mem.eql(u8, records, std.mem.sliceAsBytes(scene.records()[0..count]))) return 0;
    }
    calls = session.call(generation, "view", "calls", &.{}) catch return 0;
    if (calls != tick + 1) return 0;
    copy(&label, scene.currentName(selected));
    copy(&metric, scene.currentMetric());
    return count;
}

export fn live_offer(packet: *const [96]u8, ack: *[96]u8) c_int {
    if (@hasDecl(modules, "pins")) return 5;
    return deliver(packet, ack);
}

// Keep the approved bytes alive as long as any interpreter can reference them.
var storage: [4][limit]u8 = undefined;

export fn live_deliver(ptr: [*]const u8, len: u32, ack: *[96]u8) c_int {
    if (!@hasDecl(modules, "pins") or len <= 96 or len > 96 + limit) return 5;
    return deliver(ptr[0..len], ack);
}

fn deliver(packet: []const u8, ack: *[96]u8) c_int {
    return process(packet, generation, ack);
}

fn discard() void {
    if (job) |*candidate| candidate.deinit();
    job = null;
}

export fn live_snapshot() c_int {
    if (!full_scene or !active or job != null) return 1;
    job = session.beginPreparation() catch return 2;
    return 0;
}

export fn live_prepare(ptr: [*]const u8, len: u32, seq: u32) c_int {
    if (!full_scene or len <= 96 or len > 96 + limit or seq < 1 or seq > 4) return 1;
    if (job == null) return 0; // synchronous control
    return process(ptr[0..len], seq, null);
}

fn process(packet: []const u8, seq: u32, reply_bytes: ?*[96]u8) c_int {
    if (reply_bytes != null and !active) return 5;
    const header = v2.MultiplexHeader.fromBytes(packet[0..64], packet[64..]) catch return 6;
    if (header.track != @backingInt(v2.TrackKind.reliable_input) or header.surface_id != 7 or
        header.frame.surface_incarnation != 11 or header.frame.presentation_frame_id != 0 or
        header.frame.hit_test_snapshot_id != 0 or header.frame.action_gen != 0 or header.seq != seq) return 6;
    const offer = native.Offer.decode(packet[64..96]) catch return 6;
    const id = offer.set_id;
    if (offer.region != 9 or offer.incarnation != 42 or offer.expected_generation != seq or id != seq + 1 or id > 5 or
        offer.version.core != 1 or offer.version.schema != 1 or offer.version.revision != id) return 7;
    if (full_scene and reply_bytes != null and job != null) {
        defer discard();
        session.acceptPrepared(&job.?) catch return 8;
    } else {
        const code = if (@hasDecl(modules, "pins")) blk: {
            const bytes = packet[96..];
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
            if (!std.mem.eql(u8, &digest, &modules.pins[id - 2])) return 12;
            const dest = storage[id - 2][0..bytes.len];
            @memcpy(dest, bytes);
            break :blk dest;
        } else modules.bytes[id - 1];
        const approved: native.Set = .{ .set_id = id, .version = offer.version, .modules = &.{.{ .name = "view", .bytes = code }} };
        if (full_scene and reply_bytes == null) {
            job.?.run(packet[64..96], approved) catch return 8;
            return 0;
        }
        session.prepare(packet[64..96], approved) catch return 8;
    }
    _ = session.activate() catch return 9;
    generation = session.generation();
    const payload = session.acknowledgement() catch return 10;
    const reply = v2.MultiplexHeader.init(.reliable_input, 7, header.frame, header.seq, &payload) catch return 11;
    reply_bytes.?.* = reply.toBytes() ++ payload;
    return 0;
}
