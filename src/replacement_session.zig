const std = @import("std");
const runtime = @import("replacement.zig");
/// Both hosts use the same state machine, ABI validation and migration logic.
pub fn Host(comptime engine: type) type {
    return struct {
        pub const Engine = engine.Engine;
        pub const Version = runtime.Version;
        pub const Offer = runtime.Offer;
        pub const Ack = runtime.Ack;
        pub const Plan = runtime.Plan;

        const max_slots = 16;
        const max_name = 64;

        pub const Options = struct {
            region: u32,
            incarnation: u32,
            allow_cold: bool = false,
            max_state_bytes: u32 = 1024 * 1024,
        };
        pub const Module = struct { name: []const u8, bytes: []const u8 };
        pub const Set = struct {
            version: Version,
            set_id: u32,
            /// Required for the initial set and a cold upgrade. Omit for hot swaps.
            core_module: ?[]const u8 = null,
            modules: []const Module,
        };

        const Slot = struct {
            name_bytes: [max_name]u8 = undefined,
            len: usize,
            instance: engine.Instance,

            fn name(self: *const Slot) []const u8 {
                return self.name_bytes[0..self.len];
            }
        };

        const Instances = struct {
            core: ?engine.Instance = null,
            slots: [max_slots]Slot = undefined,
            count: usize = 0,

            fn deinit(self: *Instances) void {
                if (self.core) |*core| core.deinit();
                for (self.slots[0..self.count]) |*slot| slot.instance.deinit();
                self.* = undefined;
            }

            fn find(self: *const Instances, name: []const u8) ?*const engine.Instance {
                for (self.slots[0..self.count]) |*slot| {
                    if (std.mem.eql(u8, slot.name(), name)) return &slot.instance;
                }
                return null;
            }

            fn load(vm: *Engine, set: Set, live: ?*const Instances, hot: bool) !Instances {
                if (set.modules.len == 0 or set.modules.len > max_slots) return error.InvalidSlots;
                if (live) |prior| if (prior.count != set.modules.len) return error.InvalidSlots;
                var result: Instances = .{};
                errdefer result.deinit();
                if (hot) {
                    if (set.core_module != null) return error.UnexpectedCore;
                } else {
                    result.core = try engine.Instance.init(vm, set.core_module orelse return error.MissingCore);
                    try checkAbi(&result.core.?, set.version, true, live == null);
                }
                for (set.modules) |module| {
                    const name = module.name;
                    if (name.len == 0 or name.len > max_name or std.mem.eql(u8, name, "$core") or
                        result.find(name) != null) return error.InvalidSlots;
                    if (live) |prior| if (prior.find(name) == null) return error.InvalidSlots;
                    const slot = &result.slots[result.count];
                    slot.* = .{ .instance = try engine.Instance.init(vm, module.bytes), .len = name.len };
                    result.count += 1;
                    @memcpy(slot.name_bytes[0..name.len], name);
                    try checkAbi(&slot.instance, set.version, false, live == null);
                }
                return result;
            }
        };

        fn checkAbi(instance: *const engine.Instance, version: Version, core: bool, initial: bool) !void {
            if (try instance.call("burin_core", &.{}) != version.core) return error.VersionMismatch;
            if (!core) {
                if (try instance.call("burin_schema", &.{}) != version.schema or
                    try instance.call("burin_revision", &.{}) != version.revision) return error.VersionMismatch;
                _ = try instance.function("burin_restore", 2);
            }
            _ = try instance.function("burin_save", 0);
            _ = try instance.function("burin_validate", 0);
            _ = try instance.buffer(0);
            if (initial and try instance.call("burin_validate", &.{}) != 1) return error.ValidationFailed;
        }

        fn transfer(old: *const engine.Instance, next: *const engine.Instance, from: Version, path: Plan, remaining: *u32) !void {
            const size = try old.call("burin_save", &.{});
            if (size == 0xffffffff or size > remaining.*) return error.StateLimit;
            remaining.* -= size;
            const source = try old.buffer(size);
            const destination = try next.buffer(size);
            @memcpy(destination, source);
            const accepted = switch (path) {
                .hot => try next.call("burin_restore", &.{ from.schema, size }),
                .cold => try next.call("burin_cold", &.{ from.core, from.schema, size }),
            };
            if (accepted != 1) return error.MigrationFailed;
            if (try next.call("burin_validate", &.{}) != 1) return error.ValidationFailed;
        }

        // The typed policy publishes the descriptor only after every local instance
        // has accepted its own versioned payload.
        const Descriptor = struct {
            version: Version,
            pub fn schema(self: Descriptor) u32 {
                return self.version.schema;
            }
            fn migrated(_: Descriptor, _: Version, to: Version, _: Plan) !Descriptor {
                return .{ .version = to };
            }
        };
        const Policy = runtime.Session(Descriptor);

        pub const Session = struct {
            const Pending = struct { offer: Offer, instances: Instances };

            vm: *Engine,
            options: Options,
            policy: Policy,
            live: Instances,
            pending: ?Pending = null,

            pub fn init(vm: *Engine, options: Options, initial: Set) !Session {
                if (options.region == 0 or options.incarnation == 0 or options.max_state_bytes == 0) return error.InvalidOptions;
                const policy = try Policy.init(initial.version, initial.set_id, .{ .version = initial.version });
                return .{ .vm = vm, .options = options, .policy = policy, .live = try Instances.load(vm, initial, null, false) };
            }

            pub fn deinit(self: *Session) void {
                self.cancel();
                self.live.deinit();
                self.* = undefined;
            }

            pub fn generation(self: *const Session) u32 {
                return self.policy.active.generation;
            }

            pub fn acknowledgement(self: *const Session) ![runtime.CONTROL_BYTES]u8 {
                const current = self.policy.active;
                const ack: Ack = .{
                    .region = self.options.region,
                    .incarnation = self.options.incarnation,
                    .generation = current.generation,
                    .version = current.version,
                    .set_id = current.instance,
                };
                return ack.encode();
            }

            /// Compiles and checks the complete candidate set. No state is sampled
            /// here. Input may continue on the old generation until activate().
            pub fn prepare(self: *Session, bytes: []const u8, approved: Set) !void {
                if (self.pending != null) return error.Busy;
                const offer = try Offer.decode(bytes);
                if (offer.region != self.options.region or offer.incarnation != self.options.incarnation)
                    return error.WrongRegion;
                try self.policy.check(offer.expected_generation);
                if (offer.set_id != approved.set_id or !std.meta.eql(offer.version, approved.version))
                    return error.UnapprovedSet;
                const current = self.policy.active;
                if (offer.set_id == current.instance or offer.version.revision <= current.version.revision)
                    return error.StaleRevision;
                const hot = offer.version.core == current.version.core;
                if (!hot and !self.options.allow_cold) return error.ColdDisabled;
                const instances = try Instances.load(self.vm, approved, &self.live, hot);
                self.pending = .{ .offer = offer, .instances = instances };
            }

            pub fn cancel(self: *Session) void {
                if (self.pending) |*candidate| candidate.instances.deinit();
                self.pending = null;
            }

            /// Call at a frame boundary. Busy effects keep preparation intact. Once
            /// migration starts, any failure discards the entire candidate set.
            pub fn activate(self: *Session) !Plan {
                if (self.pending == null) return error.NoCandidate;
                const candidate = &self.pending.?;
                const offer = candidate.offer;
                const ticket = try self.policy.begin(offer.expected_generation, offer.version, offer.set_id);
                errdefer {
                    self.policy.abort(ticket) catch {};
                    self.cancel();
                }
                const path = try self.policy.plan(ticket);
                const from = self.policy.active.version;
                var remaining = self.options.max_state_bytes;
                const next = &candidate.instances;
                if (path == .cold) try transfer(&self.live.core.?, &next.core.?, from, path, &remaining);
                for (self.live.slots[0..self.live.count]) |*slot| {
                    try transfer(&slot.instance, next.find(slot.name()).?, from, path, &remaining);
                }
                try self.policy.stage(ticket, Descriptor.migrated);
                _ = try self.policy.commit(ticket);
                if (path == .hot) {
                    next.core = self.live.core;
                    self.live.core = null;
                }
                self.live.deinit();
                self.live = next.*;
                self.pending = null;
                return path;
            }

            /// Invoke a host-selected operation with up to eight i32 arguments and
            /// one i32 result. The reserved ABI cannot be called as an application op.
            pub fn call(self: *Session, expected: u32, name: []const u8, operation: []const u8, args: []const u32) !u32 {
                try self.policy.check(expected);
                if (std.mem.startsWith(u8, operation, "burin_")) return error.ReservedOperation;
                const instance = if (std.mem.eql(u8, name, "$core")) &self.live.core.? else self.live.find(name) orelse return error.UnknownSlot;
                return instance.call(operation, args);
            }

            pub const Receipt = struct {
                region: u32,
                incarnation: u32,
                generation: u32,
                id: u32,
            };

            pub fn beginEffect(self: *Session, expected: u32) !Receipt {
                return .{
                    .region = self.options.region,
                    .incarnation = self.options.incarnation,
                    .generation = expected,
                    .id = try self.policy.beginEffect(expected),
                };
            }

            pub fn finishEffect(self: *Session, receipt: Receipt) !void {
                if (receipt.region != self.options.region or receipt.incarnation != self.options.incarnation)
                    return error.StaleEffect;
                try self.policy.finishEffect(receipt.generation, receipt.id);
            }
        };
    };
}
