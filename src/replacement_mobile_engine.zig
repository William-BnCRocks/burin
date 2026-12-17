//! Static interpreter for approved, bundled, import-free mobile modules.
//! The immutable Wasm bytes must outlive each instance. No host APIs are linked.
const std = @import("std");
const H = *anyopaque;
const Err = ?[*:0]const u8;
extern fn m3_NewEnvironment() ?H;
extern fn m3_FreeEnvironment(H) void;
extern fn m3_NewRuntime(H, u32, ?H) ?H;
extern fn m3_FreeRuntime(H) void;
extern fn m3_ParseModule(H, *?H, [*]const u8, u32) Err;
extern fn m3_FreeModule(H) void;
extern fn m3_LoadModule(H, H) Err;
extern fn m3_FindFunction(*?H, H, [*:0]const u8) Err;
extern fn m3_GetArgCount(H) u32;
extern fn m3_GetRetCount(H) u32;
extern fn m3_GetArgType(H, u32) c_int;
extern fn m3_GetRetType(H, u32) c_int;
extern fn m3_Call(H, u32, [*]const *const u32) Err;
extern fn m3_GetResults(H, u32, [*]const *u32) Err;
extern fn m3_GetMemory(H, *u32, u32) ?[*]u8;

// The interpreter supports deferred import resolution. Reject import
// declarations before creating a store, even if the function is never called.
fn unsigned(bytes: []const u8, pos: *usize) !u32 {
    var value: u32 = 0;
    for (0..5) |i| {
        if (pos.* >= bytes.len) return error.InvalidModule;
        const byte = bytes[pos.*];
        pos.* += 1;
        if (i == 4 and byte > 15) return error.InvalidModule;
        value |= @as(u32, byte & 127) << @intCast(7 * i);
        if (byte < 128) return value;
    }
    return error.InvalidModule;
}
fn checkBundle(bytes: []const u8) !void {
    if (bytes.len < 8 or bytes.len > std.math.maxInt(u32)) return error.InvalidModule;
    var pos: usize = 8;
    while (pos < bytes.len) {
        const section = bytes[pos];
        pos += 1;
        const size = try unsigned(bytes, &pos);
        if (size > bytes.len - pos) return error.InvalidModule;
        const end = pos + size;
        if (section == 2 and try unsigned(bytes[0..end], &pos) != 0) return error.ImportsForbidden;
        pos = end;
    }
}

pub const Engine = struct {
    env: H,
    pub fn open(path: []const u8) !Engine {
        if (path.len != 0) return error.StaticEngine;
        return .{ .env = m3_NewEnvironment() orelse return error.EngineFailed };
    }
    pub fn close(self: *Engine) void {
        m3_FreeEnvironment(self.env);
        self.* = undefined;
    }
};
pub const Instance = struct {
    vm: H,
    pub fn init(engine: *Engine, bytes: []const u8) !Instance {
        try checkBundle(bytes);
        const vm = m3_NewRuntime(engine.env, 64 * 1024, null) orelse return error.StoreFailed;
        errdefer m3_FreeRuntime(vm);
        var module: ?H = null;
        if (m3_ParseModule(engine.env, &module, bytes.ptr, @intCast(bytes.len)) != null) return error.InvalidModule;
        if (m3_LoadModule(vm, module.?) != null) {
            m3_FreeModule(module.?);
            return error.InstantiationFailed;
        }
        return .{ .vm = vm };
    }
    pub fn deinit(self: *Instance) void {
        m3_FreeRuntime(self.vm);
        self.* = undefined;
    }
    pub fn function(self: *const Instance, name: []const u8, arity: usize) !H {
        var key: [128]u8 = undefined;
        if (name.len >= key.len or std.mem.findScalar(u8, name, 0) != null) return error.MissingExport;
        @memcpy(key[0..name.len], name);
        key[name.len] = 0;
        var target: ?H = null;
        if (m3_FindFunction(&target, self.vm, key[0..name.len :0]) != null) return error.MissingExport;
        const f = target.?;
        if (m3_GetArgCount(f) != arity or m3_GetRetCount(f) != 1 or m3_GetRetType(f, 0) != 1) return error.InvalidSignature;
        for (0..arity) |i| if (m3_GetArgType(f, @intCast(i)) != 1) return error.InvalidSignature;
        return f;
    }
    pub fn call(self: *const Instance, name: []const u8, args: []const u32) !u32 {
        var argv: [8]*const u32 = undefined;
        if (args.len > argv.len) return error.InvalidSignature;
        const f = try self.function(name, args.len);
        for (args, 0..) |*arg, i| argv[i] = arg;
        if (m3_Call(f, @intCast(args.len), &argv) != null) return error.WasmTrap;
        var out: u32 = 0;
        if (m3_GetResults(f, 1, &.{&out}) != null) return error.InvalidSignature;
        return out;
    }
    pub fn buffer(self: *const Instance, size: u32) ![]u8 {
        const start = try self.call("burin_buffer", &.{});
        const cap = try self.call("burin_capacity", &.{});
        var len: u32 = 0;
        const mem = m3_GetMemory(self.vm, &len, 0) orelse return error.InvalidMemory;
        if (start > len or cap > len - start or size > cap) return error.InvalidTransfer;
        return mem[start..][0..size];
    }
};
