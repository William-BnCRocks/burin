const std = @import("std");
const assert = std.debug.assert;
const theme = @import("theme.zig");
const layout = @import("layout.zig");
const spring = @import("spring.zig");
const effect_ir = @import("effect_ir.zig");
const etch_v2 = @import("etch_v2.zig");

pub const MAX_REFLECT_DEPTH: usize = 4;

pub const FieldKind = enum(u8) {
    f32 = 0,
    f64 = 1,
    u8 = 2,
    u16 = 3,
    u32 = 4,
    u64 = 5,
    i32 = 6,
    bool = 7,
    color_rgba = 8,
    vec4_f32 = 9,
    enum_u8 = 10,

    pub fn typeName(self: FieldKind) []const u8 {
        return switch (self) {
            .f32 => "f32",
            .f64 => "f64",
            .u8 => "u8",
            .u16 => "u16",
            .u32 => "u32",
            .u64 => "u64",
            .i32 => "i32",
            .bool => "bool",
            .color_rgba => "color_rgba",
            .vec4_f32 => "vec4_f32",
            .enum_u8 => "enum_u8",
        };
    }
};

pub const FieldBounds = struct {
    min: f64 = -std.math.inf(f64),
    max: f64 = std.math.inf(f64),
    strict_min: bool = false,
    strict_max: bool = false,
    read_only: bool = false,
    enum_count: u16 = 0,

    pub fn contains(self: FieldBounds, v: f64) bool {
        if (!std.math.isFinite(v)) return false;
        if (std.math.isNan(self.min) or std.math.isNan(self.max)) return false;
        if (self.strict_min) {
            if (!(v > self.min)) return false;
        } else {
            if (!(v >= self.min)) return false;
        }
        if (self.strict_max) {
            if (!(v < self.max)) return false;
        } else {
            if (!(v <= self.max)) return false;
        }
        return true;
    }

    /// Exact comparison for `u64` using IEEE-754 binary128 (`f128`), which represents
    /// every 64-bit unsigned integer and every `f64` bound without rounding loss.
    pub fn containsU64(self: FieldBounds, v: u64) bool {
        if (std.math.isNan(self.min) or std.math.isNan(self.max)) return false;
        const vf: f128 = @floatFromInt(v);
        const lo: f128 = @floatCast(self.min);
        const hi: f128 = @floatCast(self.max);
        if (self.strict_min) {
            if (!(vf > lo)) return false;
        } else {
            if (!(vf >= lo)) return false;
        }
        if (self.strict_max) {
            if (!(vf < hi)) return false;
        } else {
            if (!(vf <= hi)) return false;
        }
        return true;
    }

    pub fn clamp(self: FieldBounds, v: f64) f64 {
        if (std.math.isNan(self.min) or std.math.isNan(self.max)) return 0.0;
        const lo = if (self.strict_min and std.math.isFinite(self.min))
            std.math.nextAfter(f64, self.min, std.math.inf(f64))
        else
            self.min;
        const hi = if (self.strict_max and std.math.isFinite(self.max))
            std.math.nextAfter(f64, self.max, -std.math.inf(f64))
        else
            self.max;
        if (!std.math.isFinite(v)) {
            if (std.math.isFinite(lo) and std.math.isFinite(hi) and lo <= hi) {
                return if (v < 0.0) lo else if (v > 0.0) hi else lo;
            }
            if (std.math.isFinite(lo)) return lo;
            if (std.math.isFinite(hi)) return hi;
            return 0.0;
        }
        if (lo > hi) return lo;
        var out = v;
        if (out < lo) out = lo;
        if (out > hi) out = hi;
        return out;
    }
};

pub const FieldMeta = struct {
    path: []const u8,
    kind: FieldKind,
    bounds: FieldBounds,
    enum_names: []const []const u8 = &.{},
};

pub const Value = union(FieldKind) {
    f32: f32,
    f64: f64,
    u8: u8,
    u16: u16,
    u32: u32,
    u64: u64,
    i32: i32,
    bool: bool,
    color_rgba: [4]f32,
    vec4_f32: [4]f32,
    enum_u8: u8,
};

pub const ReflectError = error{
    FieldNotFound,
    TypeMismatch,
    ReadOnlyField,
    OutOfBounds,
    ValidationFailed,
};

fn isColorFieldName(comptime name: []const u8) bool {
    @setEvalBranchQuota(20000);
    const color_names = [_][]const u8{
        "bg",
        "surface",
        "surface_elevated",
        "border",
        "text_primary",
        "text_muted",
        "accent",
        "control_off",
        "knob",
        "shadow",
        "success",
        "danger",
        "fill",
        "color",
    };
    for (color_names) |cn| {
        if (std.mem.eql(u8, name, cn)) return true;
    }
    return false;
}

fn classifyLeafType(comptime FieldT: type, comptime field_name: []const u8) ?FieldKind {
    return switch (FieldT) {
        f32 => .f32,
        f64 => .f64,
        u8 => .u8,
        u16 => .u16,
        u32 => .u32,
        u64 => .u64,
        i32 => .i32,
        bool => .bool,
        [4]f32 => if (isColorFieldName(field_name)) .color_rgba else .vec4_f32,
        else => switch (@typeInfo(FieldT)) {
            .@"enum" => |e| if (e.tag_type == u8) .enum_u8 else null,
            else => null,
        },
    };
}

fn enumNamesOf(comptime FieldT: type) []const []const u8 {
    return comptime switch (@typeInfo(FieldT)) {
        .@"enum" => |e| blk: {
            var names: [e.field_names.len][]const u8 = undefined;
            for (e.field_names, 0..) |fnm, i| {
                names[i] = fnm;
            }
            const final = names;
            break :blk &final;
        },
        else => &.{},
    };
}

fn isReflectableNestedStruct(comptime FieldT: type) bool {
    return switch (@typeInfo(FieldT)) {
        .@"struct" => |s| s.layout != .@"packed",
        else => false,
    };
}

fn countFieldsRec(comptime T: type, comptime depth: usize) usize {
    if (depth >= MAX_REFLECT_DEPTH) return 0;
    const info = @typeInfo(T);
    if (info != .@"struct" or info.@"struct".layout == .@"packed") return 0;
    const s = info.@"struct";
    var total: usize = 0;
    for (s.field_names, s.field_types) |fname, ftype| {
        if (classifyLeafType(ftype, fname) != null) {
            total += 1;
        } else if (isReflectableNestedStruct(ftype)) {
            total += countFieldsRec(ftype, depth + 1);
        }
    }
    return total;
}

fn fillFieldsRec(
    comptime T: type,
    comptime Policy: type,
    comptime prefix: []const u8,
    comptime depth: usize,
    comptime out: []FieldMeta,
    comptime idx: *usize,
) void {
    if (depth >= MAX_REFLECT_DEPTH) return;
    const s = @typeInfo(T).@"struct";
    for (s.field_names, s.field_types) |fname, ftype| {
        const path = if (prefix.len == 0) fname else prefix ++ "." ++ fname;
        if (classifyLeafType(ftype, fname)) |kind| {
            var bounds: FieldBounds = Policy.fieldBounds(path);
            const enames = enumNamesOf(ftype);
            if (kind == .enum_u8) {
                bounds.enum_count = @intCast(enames.len);
            }
            out[idx.*] = .{
                .path = path,
                .kind = kind,
                .bounds = bounds,
                .enum_names = enames,
            };
            idx.* += 1;
        } else if (isReflectableNestedStruct(ftype)) {
            fillFieldsRec(ftype, Policy, path, depth + 1, out, idx);
        }
    }
}

fn writeJsonEscaped(writer: anytype, s: []const u8) !void {
    try writer.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => {
                if (c < 0x20) {
                    try writer.print("\\u00{x:0>2}", .{c});
                } else {
                    try writer.writeByte(c);
                }
            },
        }
    }
    try writer.writeByte('"');
}

fn writeCleanF64(writer: anytype, v: f64) !void {
    if (!std.math.isFinite(v)) return error.NonFiniteFloat;
    const clean: f64 = if (v == 0.0) 0.0 else v;
    try writer.print("{d}", .{clean});
}

fn writeCleanF32(writer: anytype, v: f32) !void {
    if (!std.math.isFinite(v)) return error.NonFiniteFloat;
    const clean: f32 = if (v == 0.0) 0.0 else v;
    try writer.print("{d}", .{clean});
}

fn writeValueJson(writer: anytype, val: Value) !void {
    switch (val) {
        .f32 => |v| try writeCleanF32(writer, v),
        .f64 => |v| try writeCleanF64(writer, v),
        .u8 => |v| try writer.print("{d}", .{v}),
        .u16 => |v| try writer.print("{d}", .{v}),
        .u32 => |v| try writer.print("{d}", .{v}),
        .u64 => |v| try writer.print("{d}", .{v}),
        .i32 => |v| try writer.print("{d}", .{v}),
        .bool => |v| try writer.writeAll(if (v) "true" else "false"),
        .enum_u8 => |v| try writer.print("{d}", .{v}),
        .color_rgba, .vec4_f32 => |arr| {
            try writer.writeByte('[');
            for (arr, 0..) |c, i| {
                if (i > 0) try writer.writeByte(',');
                try writeCleanF32(writer, c);
            }
            try writer.writeByte(']');
        },
    }
}

fn validateLeafValue(comptime FieldT: type, kind: FieldKind, bounds: FieldBounds, val: Value) ReflectError!void {
    if (bounds.read_only) return error.ReadOnlyField;
    if (std.meta.activeTag(val) != kind) return error.TypeMismatch;
    switch (kind) {
        .f32 => {
            if (!bounds.contains(@as(f64, val.f32))) return error.OutOfBounds;
        },
        .f64 => {
            if (!bounds.contains(val.f64)) return error.OutOfBounds;
        },
        .u8 => {
            if (!bounds.contains(@as(f64, @floatFromInt(val.u8)))) return error.OutOfBounds;
        },
        .u16 => {
            if (!bounds.contains(@as(f64, @floatFromInt(val.u16)))) return error.OutOfBounds;
        },
        .u32 => {
            if (!bounds.contains(@as(f64, @floatFromInt(val.u32)))) return error.OutOfBounds;
        },
        .u64 => {
            if (!bounds.containsU64(val.u64)) return error.OutOfBounds;
        },
        .i32 => {
            if (!bounds.contains(@as(f64, @floatFromInt(val.i32)))) return error.OutOfBounds;
        },
        .bool => {},
        .color_rgba => {
            for (val.color_rgba) |c| {
                if (!bounds.contains(@as(f64, c))) return error.OutOfBounds;
            }
        },
        .vec4_f32 => {
            for (val.vec4_f32) |c| {
                if (!bounds.contains(@as(f64, c))) return error.OutOfBounds;
            }
        },
        .enum_u8 => {
            if (@typeInfo(FieldT) == .@"enum") {
                _ = std.enums.fromInt(FieldT, val.enum_u8) orelse return error.OutOfBounds;
            } else {
                return error.TypeMismatch;
            }
        },
    }
}

/// Zero-registration comptime struct reflection backed by `@typeInfo(T)`.
/// `Policy` must provide:
/// - `pub fn fieldBounds(comptime path: []const u8) FieldBounds`
/// - `pub fn validate(target: *const T) bool`
/// And may optionally provide:
/// - `pub fn onAfterSet(target: *T, path: []const u8) void`
pub fn Schema(comptime T: type, comptime Policy: type) type {
    comptime {
        assert(@typeInfo(T) == .@"struct" and @typeInfo(T).@"struct".layout != .@"packed");
    }
    return struct {
        const Self = @This();

        pub const field_count: usize = countFieldsRec(T, 0);
        pub const fields: [field_count]FieldMeta = blk: {
            var arr: [field_count]FieldMeta = undefined;
            var idx: usize = 0;
            fillFieldsRec(T, Policy, "", 0, &arr, &idx);
            assert(idx == field_count);
            break :blk arr;
        };

        pub fn findField(path: []const u8) ?usize {
            inline for (fields, 0..) |m, i| {
                if (std.mem.eql(u8, m.path, path)) return i;
            }
            return null;
        }

        pub fn get(target: *const T, path: []const u8) error{FieldNotFound}!Value {
            return getRec(T, "", 0, target, path);
        }

        fn getRec(
            comptime SubT: type,
            comptime prefix: []const u8,
            comptime depth: usize,
            ptr: *const SubT,
            path: []const u8,
        ) error{FieldNotFound}!Value {
            if (depth >= MAX_REFLECT_DEPTH) return error.FieldNotFound;
            const s = @typeInfo(SubT).@"struct";
            inline for (s.field_names, s.field_types) |fname, ftype| {
                const full_path = if (prefix.len == 0) fname else prefix ++ "." ++ fname;
                if (comptime classifyLeafType(ftype, fname)) |kind| {
                    if (std.mem.eql(u8, path, full_path)) {
                        const raw = @field(ptr, fname);
                        return switch (kind) {
                            .f32 => .{ .f32 = raw },
                            .f64 => .{ .f64 = raw },
                            .u8 => .{ .u8 = raw },
                            .u16 => .{ .u16 = raw },
                            .u32 => .{ .u32 = raw },
                            .u64 => .{ .u64 = raw },
                            .i32 => .{ .i32 = raw },
                            .bool => .{ .bool = raw },
                            .color_rgba => .{ .color_rgba = raw },
                            .vec4_f32 => .{ .vec4_f32 = raw },
                            .enum_u8 => .{ .enum_u8 = @backingInt(raw) },
                        };
                    }
                } else if (comptime isReflectableNestedStruct(ftype)) {
                    if (getRec(ftype, full_path, depth + 1, &@field(ptr, fname), path)) |v| {
                        return v;
                    } else |_| {}
                }
            }
            return error.FieldNotFound;
        }

        /// Atomically validates bounds, writes the field, runs `Policy.validate(target)`,
        /// and invokes optional `Policy.onAfterSet(target, path)` for coupled state updates.
        /// Any error restores the exact prior struct value before returning.
        pub fn set(target: *T, path: []const u8, val: Value) ReflectError!void {
            const prev = target.*;
            setRec(T, "", 0, target, path, val) catch |err| {
                target.* = prev;
                return err;
            };
            if (!Policy.validate(target)) {
                target.* = prev;
                return error.ValidationFailed;
            }
            if (comptime @hasDecl(Policy, "onAfterSet")) {
                Policy.onAfterSet(target, path);
            }
        }

        fn setRec(
            comptime SubT: type,
            comptime prefix: []const u8,
            comptime depth: usize,
            ptr: *SubT,
            path: []const u8,
            val: Value,
        ) ReflectError!void {
            if (depth >= MAX_REFLECT_DEPTH) return error.FieldNotFound;
            const s = @typeInfo(SubT).@"struct";
            inline for (s.field_names, s.field_types) |fname, ftype| {
                const full_path = if (prefix.len == 0) fname else prefix ++ "." ++ fname;
                if (comptime classifyLeafType(ftype, fname)) |kind| {
                    if (std.mem.eql(u8, path, full_path)) {
                        const bounds = comptime Policy.fieldBounds(full_path);
                        try validateLeafValue(ftype, kind, bounds, val);
                        switch (kind) {
                            .f32 => @field(ptr, fname) = val.f32,
                            .f64 => @field(ptr, fname) = val.f64,
                            .u8 => @field(ptr, fname) = val.u8,
                            .u16 => @field(ptr, fname) = val.u16,
                            .u32 => @field(ptr, fname) = val.u32,
                            .u64 => @field(ptr, fname) = val.u64,
                            .i32 => @field(ptr, fname) = val.i32,
                            .bool => @field(ptr, fname) = val.bool,
                            .color_rgba => @field(ptr, fname) = val.color_rgba,
                            .vec4_f32 => @field(ptr, fname) = val.vec4_f32,
                            .enum_u8 => {
                                if (@typeInfo(ftype) == .@"enum") {
                                    @field(ptr, fname) = std.enums.fromInt(ftype, val.enum_u8) orelse return error.OutOfBounds;
                                }
                            },
                        }
                        return;
                    }
                } else if (comptime isReflectableNestedStruct(ftype)) {
                    const sub_res = setRec(ftype, full_path, depth + 1, &@field(ptr, fname), path, val);
                    if (sub_res) |_| {
                        return;
                    } else |err| {
                        if (err != error.FieldNotFound) return err;
                    }
                }
            }
            return error.FieldNotFound;
        }

        pub fn writeSchemaJson(writer: anytype) !void {
            try writer.writeAll("{\"fields\":[");
            for (fields, 0..) |m, i| {
                if (i > 0) try writer.writeByte(',');
                try writer.writeAll("{\"path\":");
                try writeJsonEscaped(writer, m.path);
                try writer.writeAll(",\"kind\":");
                try writeJsonEscaped(writer, m.kind.typeName());
                if (m.bounds.read_only) {
                    try writer.writeAll(",\"read_only\":true");
                }
                if (m.kind != .bool and m.kind != .enum_u8) {
                    if (std.math.isFinite(m.bounds.min)) {
                        try writer.writeAll(",\"min\":");
                        try writeCleanF64(writer, m.bounds.min);
                        if (m.bounds.strict_min) {
                            try writer.writeAll(",\"strict_min\":true");
                        }
                    }
                    if (std.math.isFinite(m.bounds.max)) {
                        try writer.writeAll(",\"max\":");
                        try writeCleanF64(writer, m.bounds.max);
                        if (m.bounds.strict_max) {
                            try writer.writeAll(",\"strict_max\":true");
                        }
                    }
                }
                if (m.enum_names.len > 0) {
                    try writer.writeAll(",\"enum\":[");
                    for (m.enum_names, 0..) |en, ei| {
                        if (ei > 0) try writer.writeByte(',');
                        try writeJsonEscaped(writer, en);
                    }
                    try writer.writeByte(']');
                }
                try writer.writeByte('}');
            }
            try writer.writeAll("]}");
        }

        pub fn writeValuesJson(target: *const T, writer: anytype) !void {
            try writer.writeByte('{');
            inline for (fields, 0..) |m, i| {
                if (i > 0) try writer.writeByte(',');
                try writeJsonEscaped(writer, m.path);
                try writer.writeByte(':');
                const val = Self.get(target, m.path) catch unreachable;
                try writeValueJson(writer, val);
            }
            try writer.writeByte('}');
        }
    };
}

pub const ThemeTokensPolicy = struct {
    pub fn fieldBounds(comptime path: []const u8) FieldBounds {
        _ = path;
        return .{ .min = 0.0, .max = 1.0 };
    }

    pub fn validate(target: *const theme.ThemeTokens) bool {
        const colors = [_]theme.Color{
            target.bg,
            target.surface,
            target.surface_elevated,
            target.border,
            target.text_primary,
            target.text_muted,
            target.accent,
            target.control_off,
            target.knob,
            target.shadow,
            target.success,
            target.danger,
        };
        for (colors) |col| {
            for (col) |v| {
                if (!std.math.isFinite(v) or v < 0.0 or v > 1.0) return false;
            }
        }
        return true;
    }
};

pub const NodeStylePolicy = struct {
    pub fn fieldBounds(comptime path: []const u8) FieldBounds {
        if (std.mem.eql(u8, path, "width") or std.mem.eql(u8, path, "height")) {
            return .{ .min = 0.0, .max = layout.MAX_DIMENSION };
        }
        if (std.mem.eql(u8, path, "pos_x") or std.mem.eql(u8, path, "pos_y")) {
            return .{ .min = -layout.MAX_COORD, .max = layout.MAX_COORD };
        }
        if (std.mem.eql(u8, path, "padding") or
            std.mem.eql(u8, path, "gap") or
            std.mem.eql(u8, path, "radius") or
            std.mem.eql(u8, path, "border_width") or
            std.mem.eql(u8, path, "shadow_blur"))
        {
            return .{ .min = 0.0, .max = layout.MAX_STYLE_METRIC };
        }
        if (std.mem.eql(u8, path, "shadow_offset_y")) {
            return .{ .min = -layout.MAX_STYLE_METRIC, .max = layout.MAX_STYLE_METRIC };
        }
        if (std.mem.eql(u8, path, "fill") or std.mem.eql(u8, path, "border") or std.mem.eql(u8, path, "shadow")) {
            return .{ .min = 0.0, .max = 1.0 };
        }
        if (std.mem.eql(u8, path, "font_size")) {
            return .{ .min = 0.0, .max = layout.MAX_STYLE_METRIC };
        }
        if (std.mem.eql(u8, path, "font_weight")) {
            return .{ .min = 0.0, .max = 3.0 };
        }
        return .{};
    }

    pub fn validate(target: *const layout.NodeStyle) bool {
        return target.isValid();
    }
};

pub const SpringConfigPolicy = struct {
    pub fn fieldBounds(comptime path: []const u8) FieldBounds {
        if (std.mem.eql(u8, path, "duration_s")) {
            return .{ .min = 0.0, .max = 60.0, .strict_min = true };
        }
        if (std.mem.eql(u8, path, "bounce")) {
            return .{ .min = -1.0, .max = 1.0, .strict_min = true, .strict_max = true };
        }
        if (std.mem.eql(u8, path, "settle_pos_eps") or std.mem.eql(u8, path, "settle_vel_eps")) {
            return .{ .min = 0.0, .max = 1000.0, .strict_min = true };
        }
        return .{};
    }

    pub fn validate(target: *const spring.SpringConfig) bool {
        if (!std.math.isFinite(target.duration_s) or target.duration_s <= 0.0 or target.duration_s > 60.0) return false;
        if (!std.math.isFinite(target.bounce) or target.bounce <= -1.0 or target.bounce >= 1.0) return false;
        if (!std.math.isFinite(target.settle_pos_eps) or target.settle_pos_eps <= 0.0 or target.settle_pos_eps > 1000.0) return false;
        if (!std.math.isFinite(target.settle_vel_eps) or target.settle_vel_eps <= 0.0 or target.settle_vel_eps > 1000.0) return false;
        return true;
    }
};

pub const SpringTrackPolicy = struct {
    pub fn fieldBounds(comptime path: []const u8) FieldBounds {
        if (std.mem.startsWith(u8, path, "config.")) {
            return SpringConfigPolicy.fieldBounds(path["config.".len..]);
        }
        if (std.mem.eql(u8, path, "active")) {
            return .{};
        }
        if (std.mem.eql(u8, path, "rel_pos")) {
            return .{ .read_only = true };
        }
        return .{ .min = -layout.MAX_COORD, .max = layout.MAX_COORD };
    }

    pub fn validate(target: *const spring.SpringTrack) bool {
        if (!std.math.isFinite(target.value) or @abs(target.value) > layout.MAX_COORD) return false;
        if (!std.math.isFinite(target.velocity) or @abs(target.velocity) > layout.MAX_COORD) return false;
        if (!std.math.isFinite(target.target) or @abs(target.target) > layout.MAX_COORD) return false;
        if (!std.math.isFinite(target.rel_pos)) return false;
        return SpringConfigPolicy.validate(&target.config);
    }

    /// Re-arms a settled spring track via `retarget` whenever `target` is updated so
    /// subsequent `step()` calls animate toward the new target.
    pub fn onAfterSet(target: *spring.SpringTrack, path: []const u8) void {
        if (std.mem.eql(u8, path, "target")) {
            target.retarget(target.target, target.config);
        }
    }
};

pub const EffectOpPolicy = struct {
    pub fn fieldBounds(comptime path: []const u8) FieldBounds {
        if (std.mem.eql(u8, path, "color")) {
            return .{ .min = 0.0, .max = 1.0 };
        }
        if (std.mem.eql(u8, path, "p0") or
            std.mem.eql(u8, path, "p1") or
            std.mem.eql(u8, path, "p2") or
            std.mem.eql(u8, path, "p3"))
        {
            return .{ .min = -effect_ir.MAX_EFFECT_PARAM, .max = effect_ir.MAX_EFFECT_PARAM };
        }
        return .{};
    }

    pub fn validate(target: *const effect_ir.EffectOp) bool {
        return target.isValid();
    }
};

pub const EffectRecipePolicy = struct {
    pub fn fieldBounds(comptime path: []const u8) FieldBounds {
        if (std.mem.eql(u8, path, "len")) {
            return .{ .min = 0.0, .max = @as(f64, @floatFromInt(effect_ir.MAX_EFFECT_OPS)), .read_only = true };
        }
        if (std.mem.eql(u8, path, "z_order")) {
            return .{ .min = 0.0, .max = @as(f64, @floatFromInt(std.math.maxInt(u32))) };
        }
        if (std.mem.eql(u8, path, "region")) {
            return .{ .min = -effect_ir.MAX_EFFECT_COORD, .max = effect_ir.MAX_EFFECT_COORD };
        }
        if (std.mem.eql(u8, path, "corner_radius")) {
            return .{ .min = 0.0, .max = effect_ir.MAX_EFFECT_PARAM };
        }
        return .{};
    }

    pub fn validate(target: *const effect_ir.EffectRecipe) bool {
        return target.isValid();
    }
};

pub const ThemeTokensSchema = Schema(theme.ThemeTokens, ThemeTokensPolicy);
pub const NodeStyleSchema = Schema(layout.NodeStyle, NodeStylePolicy);
pub const SpringConfigSchema = Schema(spring.SpringConfig, SpringConfigPolicy);
pub const SpringTrackSchema = Schema(spring.SpringTrack, SpringTrackPolicy);
pub const EffectOpSchema = Schema(effect_ir.EffectOp, EffectOpPolicy);
pub const EffectRecipeSchema = Schema(effect_ir.EffectRecipe, EffectRecipePolicy);

pub const EtchInspectResult = struct {
    action: etch_v2.ActionOutcome,
    bytes_written: usize = 0,
};

pub const EtchSetValueResult = struct {
    action: etch_v2.ActionOutcome,
    reflect_error: ?ReflectError = null,
};

/// Routes an `inspect` request through `etch_v2.DualTrackSurface` capability & generation
/// locking, serializing reflected field values as JSON into `out_buf` only when accepted.
pub fn dispatchEtchInspect(
    comptime T: type,
    comptime Policy: type,
    surface: *const etch_v2.DualTrackSurface,
    expected_incarnation: u64,
    expected_action_gen: u64,
    node_id: u32,
    allow_revalidate: bool,
    target: *const T,
    out_buf: []u8,
) error{ NoSpaceLeft, NonFiniteFloat }!EtchInspectResult {
    const outcome = surface.resolveActionById(
        expected_incarnation,
        expected_action_gen,
        node_id,
        .inspect,
        allow_revalidate,
    );
    if (outcome.status != .accepted) {
        return .{ .action = outcome, .bytes_written = 0 };
    }
    var writer = std.Io.Writer.fixed(out_buf);
    Schema(T, Policy).writeValuesJson(target, &writer) catch |err| switch (err) {
        error.NonFiniteFloat => return error.NonFiniteFloat,
        else => return error.NoSpaceLeft,
    };
    return .{ .action = outcome, .bytes_written = writer.end };
}

/// Routes a `set_value` request through `etch_v2.DualTrackSurface` capability & generation
/// locking, applying the reflected field write atomically only when accepted.
pub fn dispatchEtchSetValue(
    comptime T: type,
    comptime Policy: type,
    surface: *const etch_v2.DualTrackSurface,
    expected_incarnation: u64,
    expected_action_gen: u64,
    node_id: u32,
    allow_revalidate: bool,
    target: *T,
    field_path: []const u8,
    val: Value,
) EtchSetValueResult {
    const outcome = surface.resolveActionById(
        expected_incarnation,
        expected_action_gen,
        node_id,
        .set_value,
        allow_revalidate,
    );
    if (outcome.status != .accepted) {
        return .{ .action = outcome, .reflect_error = null };
    }
    Schema(T, Policy).set(target, field_path, val) catch |err| {
        return .{ .action = outcome, .reflect_error = err };
    };
    return .{ .action = outcome, .reflect_error = null };
}

test "comptime schemas reflect core Burin structs with zero manual registration" {
    try std.testing.expectEqual(@as(usize, 12), ThemeTokensSchema.field_count);
    try std.testing.expect(NodeStyleSchema.field_count >= 25);
    try std.testing.expectEqual(@as(usize, 4), SpringConfigSchema.field_count);
    try std.testing.expectEqual(@as(usize, 9), SpringTrackSchema.field_count);
    try std.testing.expectEqual(@as(usize, 6), EffectOpSchema.field_count);
    try std.testing.expectEqual(@as(usize, 4), EffectRecipeSchema.field_count);

    // Nested SpringTrack.config.* paths are flattened automatically at comptime.
    try std.testing.expect(SpringTrackSchema.findField("config.duration_s") != null);
    try std.testing.expect(SpringTrackSchema.findField("config.bounce") != null);
    try std.testing.expect(SpringTrackSchema.findField("rel_pos") != null);
    try std.testing.expect(SpringTrackSchema.findField("active") != null);

    // EffectRecipe.ops array is skipped cleanly while scalar/vec4 fields are exposed.
    try std.testing.expect(EffectRecipeSchema.findField("ops") == null);
    try std.testing.expect(EffectRecipeSchema.findField("region") != null);
    try std.testing.expect(EffectRecipeSchema.findField("corner_radius") != null);
}

test "FieldBounds handles NaN, Inf, strict inequality boundaries, and exact u64 above 2^53" {
    const b: FieldBounds = .{ .min = -1.0, .max = 1.0, .strict_min = true, .strict_max = true };
    try std.testing.expect(b.contains(0.0));
    try std.testing.expect(!b.contains(-1.0));
    try std.testing.expect(!b.contains(1.0));
    try std.testing.expect(!b.contains(std.math.nan(f64)));
    try std.testing.expect(!b.contains(std.math.inf(f64)));
    try std.testing.expect(!b.contains(-std.math.inf(f64)));

    const clamped_hi = b.clamp(5.0);
    try std.testing.expect(b.contains(clamped_hi));
    const clamped_lo = b.clamp(-5.0);
    try std.testing.expect(b.contains(clamped_lo));
    const clamped_nan = b.clamp(std.math.nan(f64));
    try std.testing.expect(b.contains(clamped_nan));

    const nan_bounds: FieldBounds = .{ .min = std.math.nan(f64), .max = 1.0 };
    try std.testing.expect(!nan_bounds.contains(0.5));
    try std.testing.expect(!nan_bounds.containsU64(0));

    // Exact u64 comparison above 2^53 where f64 loses unit precision.
    const two_pow_53: u64 = @as(u64, 1) << 53;
    const u64_bounds: FieldBounds = .{ .min = 0.0, .max = @as(f64, @floatFromInt(two_pow_53)) };
    try std.testing.expect(u64_bounds.containsU64(two_pow_53));
    try std.testing.expect(!u64_bounds.containsU64(two_pow_53 + 1));
    try std.testing.expect(!u64_bounds.containsU64(std.math.maxInt(u64)));
}

test "Schema get/set enforces bounds, enum validity, read-only fields, spring retarget, and atomic rollback" {
    var tokens = theme.DARK;
    const orig_accent = tokens.accent;
    try ThemeTokensSchema.set(&tokens, "accent", .{ .color_rgba = .{ 0.25, 0.5, 0.75, 1.0 } });
    const got_accent = try ThemeTokensSchema.get(&tokens, "accent");
    try std.testing.expectEqual(@as(f32, 0.25), got_accent.color_rgba[0]);
    try std.testing.expect(orig_accent[0] != got_accent.color_rgba[0]);

    // Invalid color channel (> 1.0 or NaN) fails atomically.
    const before_bad = tokens;
    try std.testing.expectError(
        error.OutOfBounds,
        ThemeTokensSchema.set(&tokens, "accent", .{ .color_rgba = .{ 1.5, 0.0, 0.0, 1.0 } }),
    );
    try std.testing.expectEqual(before_bad, tokens);
    try std.testing.expectError(
        error.OutOfBounds,
        ThemeTokensSchema.set(&tokens, "bg", .{ .color_rgba = .{ std.math.nan(f32), 0.0, 0.0, 1.0 } }),
    );
    try std.testing.expectEqual(before_bad, tokens);

    // NodeStyle: valid edits succeed; negative width, Inf, font_weight > 3, bad enum roll back atomically.
    var style: layout.NodeStyle = .{ .width = 320, .height = 240, .position = .relative };
    try NodeStyleSchema.set(&style, "width", .{ .f32 = 480.0 });
    try NodeStyleSchema.set(&style, "position", .{ .enum_u8 = @backingInt(layout.PositionMode.absolute) });
    try NodeStyleSchema.set(&style, "font_weight", .{ .u8 = 3 });
    try std.testing.expectEqual(@as(f32, 480.0), style.width);
    try std.testing.expectEqual(layout.PositionMode.absolute, style.position);
    try std.testing.expectEqual(@as(u8, 3), style.font_weight);

    const style_snap = style;
    try std.testing.expectError(error.OutOfBounds, NodeStyleSchema.set(&style, "width", .{ .f32 = -10.0 }));
    try std.testing.expectError(error.OutOfBounds, NodeStyleSchema.set(&style, "height", .{ .f32 = std.math.inf(f32) }));
    try std.testing.expectError(error.OutOfBounds, NodeStyleSchema.set(&style, "font_weight", .{ .u8 = 4 }));
    try std.testing.expectError(error.OutOfBounds, NodeStyleSchema.set(&style, "position", .{ .enum_u8 = 99 }));
    try std.testing.expectError(error.TypeMismatch, NodeStyleSchema.set(&style, "width", .{ .bool = true }));
    try std.testing.expectEqual(style_snap, style);

    // SpringTrack: setting target on a settled track re-arms it so step() animates value.
    var track = spring.SpringTrack.initSettled(10.0, .SNAPPY);
    try std.testing.expect(!track.active);
    try SpringTrackSchema.set(&track, "target", .{ .f32 = 100.0 });
    try std.testing.expect(track.active);
    _ = track.step(16_000_000);
    try std.testing.expect(track.value > 10.0);

    try SpringTrackSchema.set(&track, "config.bounce", .{ .f32 = 0.25 });
    try std.testing.expectEqual(@as(f32, 0.25), track.config.bounce);

    const track_snap = track;
    try std.testing.expectError(error.OutOfBounds, SpringTrackSchema.set(&track, "config.bounce", .{ .f32 = 1.0 }));
    try std.testing.expectError(error.OutOfBounds, SpringTrackSchema.set(&track, "config.duration_s", .{ .f32 = 0.0 }));
    try std.testing.expectError(error.ReadOnlyField, SpringTrackSchema.set(&track, "rel_pos", .{ .f64 = 1.0 }));
    try std.testing.expectEqual(track_snap, track);

    // EffectOp & EffectRecipe: cross-field validation (vignette p0 in 0..1) and MAX_EFFECT_COORD region.
    var op: effect_ir.EffectOp = .{ .kind = .vignette, .p0 = 0.5, .color = .{ 0.1, 0.1, 0.1, 1.0 } };
    try EffectOpSchema.set(&op, "p0", .{ .f32 = 0.8 });
    try std.testing.expectEqual(@as(f32, 0.8), op.p0);
    try std.testing.expectError(error.ValidationFailed, EffectOpSchema.set(&op, "p0", .{ .f32 = 2.0 }));
    try std.testing.expectEqual(@as(f32, 0.8), op.p0);

    var recipe: effect_ir.EffectRecipe = .{};
    try EffectRecipeSchema.set(&recipe, "region", .{ .vec4_f32 = .{ 10.0, 20.0, 320.0, 240.0 } });
    try std.testing.expectEqual(@as(f32, 320.0), recipe.region[2]);
    // Negative width fails EffectRecipe.isValid() and rolls back atomically.
    const recipe_snap = recipe;
    try std.testing.expectError(
        error.ValidationFailed,
        EffectRecipeSchema.set(&recipe, "region", .{ .vec4_f32 = .{ 10.0, 20.0, -5.0, 240.0 } }),
    );
    try std.testing.expectError(error.ReadOnlyField, EffectRecipeSchema.set(&recipe, "len", .{ .u8 = 3 }));
    try std.testing.expectEqual(recipe_snap, recipe);
}

test "Schema writes deterministic JSON schema with strict bounds and omits bool/enum min/max" {
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try SpringTrackSchema.writeSchemaJson(&w);
    const json = buf[0..w.end];

    try std.testing.expect(std.mem.indexOf(u8, json, "\"path\":\"config.bounce\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"strict_min\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"strict_max\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"path\":\"rel_pos\",\"kind\":\"f64\",\"read_only\":true") != null);
    // Bool field "active" must not emit numeric min/max.
    try std.testing.expect(std.mem.indexOf(u8, json, "{\"path\":\"active\",\"kind\":\"bool\"}") != null);

    var ebuf: [4096]u8 = undefined;
    var ew = std.Io.Writer.fixed(&ebuf);
    try EffectOpSchema.writeSchemaJson(&ew);
    const ejson = ebuf[0..ew.end];
    try std.testing.expect(std.mem.indexOf(u8, ejson, "\"path\":\"kind\",\"kind\":\"enum_u8\",\"enum\":[") != null);
}

test "Etch v2 dispatch gates inspect and set_value by capabilities, incarnation, generation, and JSON errors" {
    const gpa = std.testing.allocator;
    const surf = try gpa.create(etch_v2.DualTrackSurface);
    defer gpa.destroy(surf);
    const caps: etch_v2.ActionCapabilities = .{ .inspect = true, .set_value = true };
    surf.initInPlace(1, caps, .etch_gpu);

    const nodes = [_]etch_v2.SemanticNode{
        etch_v2.SemanticNode.init(10, "inspector-panel", caps, true, .{ 0, 0, 300, 200 }),
        etch_v2.SemanticNode.init(11, "read-only-badge", .{ .inspect = true }, true, .{ 0, 210, 100, 30 }),
    };
    surf.publishSemantic(&nodes);
    const frame = surf.frame;

    var style: layout.NodeStyle = .{ .width = 200, .height = 120, .radius = 8 };
    var json_buf: [2048]u8 = undefined;

    // Valid inspect succeeds and serializes JSON.
    const ins_ok = try dispatchEtchInspect(
        layout.NodeStyle,
        NodeStylePolicy,
        surf,
        frame.surface_incarnation,
        frame.action_gen,
        10,
        false,
        &style,
        &json_buf,
    );
    try std.testing.expectEqual(etch_v2.ActionStatus.accepted, ins_ok.action.status);
    try std.testing.expect(ins_ok.bytes_written > 0);
    try std.testing.expect(std.mem.indexOf(u8, json_buf[0..ins_ok.bytes_written], "\"width\":200") != null);

    // Non-finite float returns error.NonFiniteFloat (distinct from error.NoSpaceLeft).
    var nan_style = style;
    nan_style.width = std.math.nan(f32);
    try std.testing.expectError(
        error.NonFiniteFloat,
        dispatchEtchInspect(
            layout.NodeStyle,
            NodeStylePolicy,
            surf,
            frame.surface_incarnation,
            frame.action_gen,
            10,
            false,
            &nan_style,
            &json_buf,
        ),
    );
    var tiny_buf: [4]u8 = undefined;
    try std.testing.expectError(
        error.NoSpaceLeft,
        dispatchEtchInspect(
            layout.NodeStyle,
            NodeStylePolicy,
            surf,
            frame.surface_incarnation,
            frame.action_gen,
            10,
            false,
            &style,
            &tiny_buf,
        ),
    );

    // Valid set_value mutates target.
    const set_ok = dispatchEtchSetValue(
        layout.NodeStyle,
        NodeStylePolicy,
        surf,
        frame.surface_incarnation,
        frame.action_gen,
        10,
        false,
        &style,
        "radius",
        .{ .f32 = 16.0 },
    );
    try std.testing.expectEqual(etch_v2.ActionStatus.accepted, set_ok.action.status);
    try std.testing.expectEqual(@as(?ReflectError, null), set_ok.reflect_error);
    try std.testing.expectEqual(@as(f32, 16.0), style.radius);

    // Node 11 lacks set_value capability -> rejected before mutating target.
    const set_denied = dispatchEtchSetValue(
        layout.NodeStyle,
        NodeStylePolicy,
        surf,
        frame.surface_incarnation,
        frame.action_gen,
        11,
        false,
        &style,
        "radius",
        .{ .f32 = 24.0 },
    );
    try std.testing.expectEqual(etch_v2.ActionStatus.unsupported_action, set_denied.action.status);
    try std.testing.expectEqual(@as(f32, 16.0), style.radius);

    // Stale incarnation -> rejected before mutating target.
    const set_stale = dispatchEtchSetValue(
        layout.NodeStyle,
        NodeStylePolicy,
        surf,
        frame.surface_incarnation + 99,
        frame.action_gen,
        10,
        false,
        &style,
        "radius",
        .{ .f32 = 32.0 },
    );
    try std.testing.expectEqual(etch_v2.ActionStatus.stale_incarnation, set_stale.action.status);
    try std.testing.expectEqual(@as(f32, 16.0), style.radius);

    // Sibling node change bumps action_gen: strict mode rejects; allow_revalidate succeeds.
    const updated_nodes = [_]etch_v2.SemanticNode{
        etch_v2.SemanticNode.init(10, "inspector-panel", caps, true, .{ 0, 0, 300, 200 }),
        etch_v2.SemanticNode.init(11, "read-only-badge-v2", .{ .inspect = true }, false, .{ 0, 220, 120, 30 }),
    };
    surf.publishSemantic(&updated_nodes);

    const set_stale_gen = dispatchEtchSetValue(
        layout.NodeStyle,
        NodeStylePolicy,
        surf,
        frame.surface_incarnation,
        frame.action_gen,
        10,
        false,
        &style,
        "radius",
        .{ .f32 = 28.0 },
    );
    try std.testing.expectEqual(etch_v2.ActionStatus.stale_generation, set_stale_gen.action.status);
    try std.testing.expectEqual(@as(f32, 16.0), style.radius);

    const set_reval = dispatchEtchSetValue(
        layout.NodeStyle,
        NodeStylePolicy,
        surf,
        frame.surface_incarnation,
        frame.action_gen,
        10,
        true,
        &style,
        "radius",
        .{ .f32 = 28.0 },
    );
    try std.testing.expectEqual(etch_v2.ActionStatus.accepted, set_reval.action.status);
    try std.testing.expectEqual(@as(?ReflectError, null), set_reval.reflect_error);
    try std.testing.expectEqual(@as(f32, 28.0), style.radius);
}
