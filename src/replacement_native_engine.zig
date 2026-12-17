//! Small dynamically resolved subset of wasm-c-api. One store per instance
//! lets a discarded candidate release its memory independently of live slots.
//! The host supplies a trusted library path and pre-approved, terminating Wasm.
const std = @import("std");

// Wasmtime permits shared engine access across threads. Each store has
// exactly one owner, including through a synchronized worker handoff.
pub const supports_worker = true;

const Handle = *anyopaque;
// Zig 0.17's std.DynLib does not implement Windows. Resolve the supplied
// path once and look for dependencies only beside the DLL or in System32.
const Library = if (@import("builtin").os.tag == .windows) struct {
    const windows = std.os.windows;
    const Self = @This();
    module: windows.HMODULE,

    extern "kernel32" fn GetFullPathNameW([*:0]const u16, u32, [*]u16, ?*?[*:0]u16) callconv(.winapi) u32;
    extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?Handle, u32) callconv(.winapi) ?windows.HMODULE;
    extern "kernel32" fn GetProcAddress(windows.HMODULE, [*:0]const u8) callconv(.winapi) ?*const anyopaque;
    extern "kernel32" fn FreeLibrary(windows.HMODULE) callconv(.winapi) windows.BOOL;

    fn open(path: []const u8) !Self {
        if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) return error.BadPathName;
        var input: [windows.PATH_MAX_WIDE]u16 = undefined;
        const n = try windows.wtf8ToWtf16Le(input[0 .. input.len - 1], path);
        input[n] = 0;
        var full: [windows.PATH_MAX_WIDE]u16 = undefined;
        const len = GetFullPathNameW(input[0..n :0], full.len, &full, null);
        if (len == 0) return error.BadPathName;
        if (len >= full.len) return error.NameTooLong;
        const dll_load_dir = 0x100;
        const system32 = 0x800;
        return .{ .module = LoadLibraryExW(full[0..len :0], null, dll_load_dir | system32) orelse return error.LibraryNotFound };
    }

    fn lookup(self: Self, comptime T: type, name: [*:0]const u8) ?T {
        return @ptrCast(GetProcAddress(self.module, name) orelse return null);
    }

    fn close(self: Self) void {
        _ = FreeLibrary(self.module);
    }
} else std.DynLib;

const Bytes = extern struct { len: usize, data: [*]const u8 };
const Handles = extern struct { len: usize = 0, data: ?[*]Handle = null };
const Value = extern struct {
    kind: u8 = 0, // WASM_I32
    of: extern union { word: u32, wide: u64, real: f64, reference: ?Handle },
};
const Values = extern struct { len: usize, data: [*]Value };

const Api = struct {
    engine_new: *const fn () callconv(.c) ?Handle,
    engine_delete: *const fn (Handle) callconv(.c) void,
    store_new: *const fn (Handle) callconv(.c) ?Handle,
    store_delete: *const fn (Handle) callconv(.c) void,
    module_new: *const fn (Handle, *const Bytes) callconv(.c) ?Handle,
    module_delete: *const fn (Handle) callconv(.c) void,
    module_imports: *const fn (Handle, *Handles) callconv(.c) void,
    importtype_vec_delete: *const fn (*Handles) callconv(.c) void,
    module_exports: *const fn (Handle, *Handles) callconv(.c) void,
    exporttype_vec_delete: *const fn (*Handles) callconv(.c) void,
    exporttype_name: *const fn (Handle) callconv(.c) *const Bytes,
    instance_new: *const fn (Handle, Handle, *const Handles, *?Handle) callconv(.c) ?Handle,
    instance_delete: *const fn (Handle) callconv(.c) void,
    instance_exports: *const fn (Handle, *Handles) callconv(.c) void,
    extern_vec_delete: *const fn (*Handles) callconv(.c) void,
    extern_as_func: *const fn (Handle) callconv(.c) ?Handle,
    extern_as_memory: *const fn (Handle) callconv(.c) ?Handle,
    func_type: *const fn (Handle) callconv(.c) Handle,
    functype_delete: *const fn (Handle) callconv(.c) void,
    functype_params: *const fn (Handle) callconv(.c) *const Handles,
    functype_results: *const fn (Handle) callconv(.c) *const Handles,
    valtype_kind: *const fn (Handle) callconv(.c) u8,
    func_call: *const fn (Handle, *const Values, *Values) callconv(.c) ?Handle,
    trap_delete: *const fn (Handle) callconv(.c) void,
    memory_data: *const fn (Handle) callconv(.c) [*]u8,
    memory_data_size: *const fn (Handle) callconv(.c) usize,
};

/// Keep the engine at a stable address until all sessions and preparation jobs are destroyed.
pub const Engine = struct {
    lib: Library,
    api: Api,
    engine: Handle,
    // Session addresses may be reused while a prior job is still running.
    preparation_serial: std.atomic.Value(u64) = .init(0),

    pub fn open(path: []const u8) !Engine {
        var lib = try Library.open(path);
        errdefer lib.close();
        var api: Api = undefined;
        inline for (@typeInfo(Api).@"struct".field_names) |name| {
            @field(api, name) = lib.lookup(@FieldType(Api, name), "wasm_" ++ name) orelse return error.MissingWasmApi;
        }
        return .{ .lib = lib, .api = api, .engine = api.engine_new() orelse return error.EngineFailed };
    }

    pub fn close(self: *Engine) void {
        self.api.engine_delete(self.engine);
        self.lib.close();
        self.* = undefined;
    }
};

pub const Instance = struct {
    api: *const Api,
    store: Handle,
    instance: Handle,
    names: Handles,
    exports: Handles,

    pub fn init(engine: *const Engine, bytes: []const u8) !Instance {
        const api = &engine.api;
        const store = api.store_new(engine.engine) orelse return error.StoreFailed;
        errdefer api.store_delete(store);
        const module = api.module_new(store, &.{ .len = bytes.len, .data = bytes.ptr }) orelse return error.InvalidModule;
        defer api.module_delete(module);
        var imports: Handles = .{};
        api.module_imports(module, &imports);
        defer api.importtype_vec_delete(&imports);
        if (imports.len != 0) return error.ImportsForbidden;

        var trap: ?Handle = null;
        const instance = api.instance_new(store, module, &.{}, &trap) orelse {
            if (trap) |failure| api.trap_delete(failure);
            return error.InstantiationFailed;
        };
        var result: Instance = .{ .api = api, .store = store, .instance = instance, .names = .{}, .exports = .{} };
        api.module_exports(module, &result.names);
        api.instance_exports(instance, &result.exports);
        return result;
    }

    pub fn deinit(self: *Instance) void {
        const api = self.api;
        api.extern_vec_delete(&self.exports);
        api.exporttype_vec_delete(&self.names);
        api.instance_delete(self.instance);
        api.store_delete(self.store);
        self.* = undefined;
    }

    fn lookup(self: *const Instance, name: []const u8) !Handle {
        if (self.names.len != self.exports.len) return error.InvalidExports;
        for (0..self.names.len) |i| {
            const key = self.api.exporttype_name(self.names.data.?[i]);
            if (std.mem.eql(u8, name, key.data[0..key.len])) return self.exports.data.?[i];
        }
        return error.MissingExport;
    }

    fn checkTypes(self: *const Instance, types: *const Handles, count: usize) !void {
        if (types.len != count) return error.InvalidSignature;
        for (0..count) |i| {
            if (self.api.valtype_kind(types.data.?[i]) != 0) return error.InvalidSignature;
        }
    }

    pub fn function(self: *const Instance, name: []const u8, arity: usize) !Handle {
        const api = self.api;
        const func = api.extern_as_func(try self.lookup(name)) orelse return error.InvalidSignature;
        const signature = api.func_type(func);
        defer api.functype_delete(signature);
        try self.checkTypes(api.functype_params(signature), arity);
        try self.checkTypes(api.functype_results(signature), 1);
        return func;
    }

    pub fn call(self: *const Instance, name: []const u8, args: []const u32) !u32 {
        var values: [8]Value = undefined;
        if (args.len > values.len) return error.InvalidSignature;
        const func = try self.function(name, args.len);
        for (args, 0..) |arg, i| values[i] = .{ .of = .{ .word = arg } };
        var output: [1]Value = .{.{ .of = .{ .word = 0 } }};
        var results: Values = .{ .len = 1, .data = &output };
        if (self.api.func_call(func, &.{ .len = args.len, .data = &values }, &results)) |trap| {
            self.api.trap_delete(trap);
            return error.WasmTrap;
        }
        return output[0].of.word;
    }

    /// Borrow a range at an exported address until the next instance call.
    pub fn moduleBytes(self: *const Instance, pointer_export: []const u8, size: u32) ![]const u8 {
        const ptr = try self.call(pointer_export, &.{});
        const memory = self.api.extern_as_memory(try self.lookup("memory")) orelse return error.InvalidMemory;
        const len = self.api.memory_data_size(memory);
        if (ptr > len or size > len - ptr) return error.InvalidTransfer;
        return self.api.memory_data(memory)[ptr..][0..size];
    }

    /// No further calls into this instance until the returned slice is consumed.
    pub fn buffer(self: *const Instance, size: u32) ![]u8 {
        const ptr = try self.call("burin_buffer", &.{});
        const capacity = try self.call("burin_capacity", &.{});
        const memory = self.api.extern_as_memory(try self.lookup("memory")) orelse return error.InvalidMemory;
        const len = self.api.memory_data_size(memory);
        if (ptr > len or capacity > len - ptr or size > capacity) return error.InvalidTransfer;
        return self.api.memory_data(memory)[ptr..][0..size];
    }
};
