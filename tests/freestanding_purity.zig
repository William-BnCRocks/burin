//! Non-WASM freestanding compile-time purity gate (`x86_64-freestanding-none`).
//! Uses direct `_ = &@field(...)` references (not `std.testing.refAllDecls`, which
//! is a no-op when `!builtin.is_test`) to force semantic analysis of all public
//! declarations across pure Burin modules up to bounded depth 4.

const std = @import("std");
const burin = @import("burin");

const MAX_WALK_DEPTH: usize = 4;

fn refPureType(comptime T: type, comptime depth: usize) void {
    if (depth == 0) return;
    comptime {
        @setEvalBranchQuota(100_000);
        for (std.meta.declarations(T)) |decl_name| {
            if (std.mem.eql(u8, decl_name, "resetArenaNodeIncarnationForTest")) continue;
            _ = &@field(T, decl_name);
            const val = @field(T, decl_name);
            if (@TypeOf(val) == type) {
                switch (@typeInfo(val)) {
                    .@"struct", .@"enum", .@"union", .@"opaque" => refPureType(val, depth - 1),
                    else => {},
                }
            }
        }
    }
}

comptime {
    @setEvalBranchQuota(100_000);
    for (std.meta.declarations(burin)) |decl_name| {
        if (std.mem.eql(u8, decl_name, "has_sluice") or
            std.mem.eql(u8, decl_name, "c_api") or
            std.mem.eql(u8, decl_name, "etch_server"))
        {
            continue;
        }
        const sub = @field(burin, decl_name);
        if (@TypeOf(sub) == type) {
            refPureType(sub, MAX_WALK_DEPTH);
        }
    }
}

export fn _burin_freestanding_purity_anchor() callconv(.c) void {}
