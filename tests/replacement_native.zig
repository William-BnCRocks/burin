//! Arguments: wasm-c-api library and shared replacement fixtures in variant order.
const std = @import("std");
const native = @import("replacement_native");
const host = if (@hasDecl(@import("root"), "use_interpreter")) native.interpreted() else native;
const t = std.testing;

fn packet(set: host.Set, generation: u32) ![32]u8 {
    const offer: host.Offer = .{
        .region = 7,
        .incarnation = 11,
        .expected_generation = generation,
        .version = set.version,
        .set_id = set.set_id,
    };
    return offer.encode();
}

fn value(session: *host.Session, name: []const u8) !u32 {
    return session.call(session.generation(), name, "add", &.{0});
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(allocator);
    if (argv.len != 6 and argv.len != 7) return error.ExpectedLibraryAndFixtures;
    var vm = try host.Engine.open(argv[1]);
    defer vm.close();
    var wasm: [4][]const u8 = undefined;
    for (&wasm, argv[2..6]) |*out, path|
        out.* = try std.Io.Dir.cwd().readFileAlloc(init.io, path, allocator, .limited(1024 * 1024));

    const v1: host.Version = .{ .core = 1, .schema = 1, .revision = 1 };
    const v2: host.Version = .{ .core = 1, .schema = 2, .revision = 2 };
    const v3: host.Version = .{ .core = 2, .schema = 2, .revision = 3 };
    const initial: host.Set = .{ .version = v1, .set_id = 11, .core_module = wasm[0], .modules = &.{
        .{ .name = "left", .bytes = wasm[0] },
        .{ .name = "right", .bytes = wasm[0] },
    } };
    const hot: host.Set = .{ .version = v2, .set_id = 12, .modules = &.{
        .{ .name = "right", .bytes = wasm[1] },
        .{ .name = "left", .bytes = wasm[1] },
    } };
    const refusing: host.Set = .{ .version = v2, .set_id = 13, .modules = &.{
        .{ .name = "left", .bytes = wasm[1] },
        .{ .name = "right", .bytes = wasm[2] },
    } };
    const cold: host.Set = .{ .version = v3, .set_id = 14, .core_module = wasm[3], .modules = &.{
        .{ .name = "left", .bytes = wasm[3] },
        .{ .name = "right", .bytes = wasm[3] },
    } };
    const options: host.Options = .{ .region = 7, .incarnation = 11, .allow_cold = true };
    if (host == native) try exerciseWorker(&vm, options, initial, hot, cold);
    if (argv.len == 7) {
        var malformed = initial;
        malformed.core_module = try std.Io.Dir.cwd().readFileAlloc(init.io, argv[6], allocator, .limited(1024 * 1024));
        try t.expectError(error.InvalidSignature, host.Session.init(&vm, options, malformed));
    }
    var s = try host.Session.init(&vm, options, initial);
    defer s.deinit();
    const before = try s.acknowledgement();
    try t.expectEqual(11, (try host.Ack.decode(&before)).set_id);
    try t.expectEqual(7, try s.call(1, "$core", "add", &.{7}));
    try t.expectEqual(4, try s.call(1, "left", "add", &.{4}));
    try t.expectEqual(9, try s.call(1, "right", "add", &.{9}));
    try t.expectError(error.InvalidSignature, s.call(1, "left", "add", &.{}));
    try t.expectError(error.ReservedOperation, s.call(1, "left", "burin_save", &.{}));
    try t.expectError(error.UnknownSlot, s.call(1, "absent", "add", &.{0}));
    try t.expectError(error.InvalidMagic, s.prepare(&before, hot));
    try t.expectError(error.UnapprovedSet, s.prepare(&try packet(hot, 1), refusing));
    var wrong = try packet(hot, 1);
    wrong[4] = 8;
    try t.expectError(error.WrongRegion, s.prepare(&wrong, hot));
    var mismatch = hot;
    mismatch.modules = initial.modules;
    try t.expectError(error.VersionMismatch, s.prepare(&try packet(hot, 1), mismatch));
    mismatch.modules = &.{ hot.modules[0], hot.modules[0] };
    try t.expectError(error.InvalidSlots, s.prepare(&try packet(hot, 1), mismatch));
    mismatch.modules = &.{ hot.modules[0], .{ .name = "left", .bytes = "invalid" } };
    try t.expectError(error.InvalidModule, s.prepare(&try packet(hot, 1), mismatch));

    // Valid Wasm declaring an imported i32 global, with no host bindings.
    mismatch.modules = &.{ hot.modules[0], .{ .name = "left", .bytes = "\x00asm\x01\x00\x00\x00\x02\x08\x01\x01a\x01b\x03\x7f\x00" } };
    try t.expectError(error.ImportsForbidden, s.prepare(&try packet(hot, 1), mismatch));
    mismatch = hot;
    mismatch.core_module = wasm[0];
    try t.expectError(error.UnexpectedCore, s.prepare(&try packet(hot, 1), mismatch));

    // The second slot refuses after the first migrated. Neither is published.
    try s.prepare(&try packet(refusing, 1), refusing);
    try t.expectError(error.MigrationFailed, s.activate());
    try t.expectEqualDeep(before, try s.acknowledgement());
    try t.expectEqual(4, try value(&s, "left"));
    try t.expectEqual(9, try value(&s, "right"));
    try s.prepare(&try packet(hot, 1), hot);
    s.cancel();
    try t.expectError(error.NoCandidate, s.activate());
    try s.prepare(&try packet(hot, 1), hot);
    try t.expectError(error.Busy, s.prepare(&try packet(hot, 1), hot));
    try t.expectEqual(6, try s.call(1, "left", "add", &.{2}));
    const receipt = try s.beginEffect(1);
    try t.expectError(error.Busy, s.activate());
    var other = try host.Session.init(&vm, .{ .region = 8, .incarnation = 11 }, initial);
    defer other.deinit();
    const unrelated = try other.beginEffect(1);
    try t.expectError(error.StaleEffect, s.finishEffect(unrelated));
    try other.finishEffect(unrelated);
    var stale = receipt;
    stale.incarnation -= 1;
    try t.expectError(error.StaleEffect, s.finishEffect(stale));
    stale = receipt;
    stale.id += 1;
    try t.expectError(error.StaleEffect, s.finishEffect(stale));
    try t.expectError(error.Busy, s.activate());
    try s.finishEffect(receipt);
    try t.expectError(error.StaleEffect, s.finishEffect(receipt));
    try t.expectEqual(host.Plan.hot, try s.activate());
    try t.expectEqual(2, s.generation());
    try t.expectEqual(7, try value(&s, "$core"));
    try t.expectEqual(16, try value(&s, "left"));
    try t.expectEqual(19, try value(&s, "right"));
    try t.expectError(error.StaleGeneration, s.call(1, "left", "add", &.{1}));
    try t.expectError(error.StaleGeneration, s.beginEffect(1));
    try t.expectError(error.StaleGeneration, s.prepare(&try packet(cold, 1), cold));

    try s.prepare(&try packet(cold, 2), cold);
    try t.expectEqual(host.Plan.cold, try s.activate());
    try t.expectEqual(107, try value(&s, "$core"));
    try t.expectEqual(116, try value(&s, "left"));
    try t.expectEqual(119, try value(&s, "right"));
    const ack = try host.Ack.decode(&try s.acknowledgement());
    try t.expectEqual(3, ack.generation);
    try t.expectEqual(14, ack.set_id);
    try t.expectEqualDeep(v3, ack.version);

    var guarded = try host.Session.init(&vm, .{ .region = 7, .incarnation = 11 }, initial);
    defer guarded.deinit();
    try t.expectError(error.ColdDisabled, guarded.prepare(&try packet(cold, 1), cold));
    _ = try guarded.call(1, "right", "add", &.{656});
    try guarded.prepare(&try packet(hot, 1), hot);
    try t.expectError(error.ValidationFailed, guarded.activate());
    try t.expectEqual(656, try value(&guarded, "right"));
    try t.expectEqualDeep(before, try guarded.acknowledgement());

    var bounded = try host.Session.init(&vm, .{ .region = 7, .incarnation = 11, .max_state_bytes = 7 }, initial);
    defer bounded.deinit();
    try bounded.prepare(&try packet(hot, 1), hot);
    try t.expectError(error.StateLimit, bounded.activate());
    try t.expectEqualDeep(before, try bounded.acknowledgement());
    // A cold transfer counts the core against the same total budget. Failure
    // after the new core has loaded must leave the old core and slots usable.
    var tight = try host.Session.init(&vm, .{ .region = 7, .incarnation = 11, .max_state_bytes = 8, .allow_cold = true }, initial);
    defer tight.deinit();
    _ = try tight.call(1, "$core", "add", &.{33});
    try tight.prepare(&try packet(hot, 1), hot);
    _ = try tight.activate();
    const prior = try tight.acknowledgement();
    try tight.prepare(&try packet(cold, 2), cold);
    try t.expectError(error.StateLimit, tight.activate());
    try t.expectEqualDeep(prior, try tight.acknowledgement());
    try t.expectEqual(33, try value(&tight, "$core"));
    try t.expectEqual(10, try value(&tight, "right"));
    std.debug.print("Native Wasm hot and cold migration, rollback, generation and effects passed.\n", .{});
}

const Worker = struct {
    ticket: host.Session.Preparation,
    offer: [32]u8,
    approved: host.Set,
    failure: ?anyerror = null,

    fn run(self: *Worker) void {
        self.ticket.run(&self.offer, self.approved) catch |err| {
            self.failure = err;
        };
    }
};

fn exerciseWorker(vm: *host.Engine, options: host.Options, initial: host.Set, hot: host.Set, cold: host.Set) !void {
    const offer = try packet(hot, 1);
    var s = try host.Session.init(vm, options, initial);
    // Jobs survive session shutdown, but not engine shutdown. Reusing the
    // same address and identical metadata must never revive an old ticket.
    var orphan = s.beginPreparation() catch |err| {
        s.deinit();
        return err;
    };
    defer orphan.deinit();
    s.deinit();
    try orphan.run(&offer, hot);
    s = try host.Session.init(vm, options, initial);
    defer s.deinit();
    var cancelled = try s.beginPreparation();
    defer cancelled.deinit();
    try t.expectError(error.StalePreparation, s.acceptPrepared(&orphan));
    s.cancel();
    try cancelled.run(&offer, hot);
    try t.expectError(error.StalePreparation, s.acceptPrepared(&cancelled));
    try t.expectError(error.AlreadyStarted, cancelled.run(&offer, hot));

    var old = Worker{ .ticket = try s.beginPreparation(), .offer = offer, .approved = hot };
    defer old.ticket.deinit();
    var current = Worker{ .ticket = try s.beginPreparation(), .offer = offer, .approved = hot };
    defer current.ticket.deinit();
    try t.expectError(error.NoCandidate, s.acceptPrepared(&current.ticket));
    {
        const first = try std.Thread.spawn(.{}, Worker.run, .{&old});
        defer first.join();
        const second = try std.Thread.spawn(.{}, Worker.run, .{&current});
        defer second.join();
        try t.expectEqual(7, try s.call(1, "left", "add", &.{7}));
    }
    if (old.failure) |err| return err;
    if (current.failure) |err| return err;
    try t.expectError(error.StalePreparation, s.acceptPrepared(&old.ticket));
    try s.acceptPrepared(&current.ticket);
    try t.expectError(error.NoCandidate, s.acceptPrepared(&current.ticket));
    try t.expectError(error.Busy, s.beginPreparation());
    const receipt = try s.beginEffect(1);
    try t.expectError(error.Busy, s.activate());
    try s.finishEffect(receipt);
    try t.expectEqual(9, try s.call(1, "left", "add", &.{2}));
    try t.expectEqual(host.Plan.hot, try s.activate());
    try t.expectEqual(19, try value(&s, "left"));
    try t.expectError(error.StaleGeneration, s.moduleBytes(1, "left", "add", 0));
    try t.expectError(error.ReservedOperation, s.moduleBytes(2, "left", "burin_buffer", 0));
    try t.expectError(error.InvalidSignature, s.moduleBytes(2, "left", "add", 0));
    try t.expectError(error.InvalidTransfer, s.moduleBytes(2, "left", "state_ptr", std.math.maxInt(u32)));
    try t.expectEqualSlices(u8, &.{ 19, 0, 0, 0 }, try s.moduleBytes(2, "left", "state_ptr", 4));

    var next = Worker{ .ticket = try s.beginPreparation(), .offer = try packet(cold, 2), .approved = cold };
    defer next.ticket.deinit();
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&next});
    thread.join();
    if (next.failure) |err| return err;
    try s.acceptPrepared(&next.ticket);
    try t.expectEqual(host.Plan.cold, try s.activate());
    try t.expectEqual(119, try value(&s, "left"));
}
