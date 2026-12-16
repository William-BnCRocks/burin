//! Bounded framing checks for Etch's low-delay Annex B transport profile.
//! This is not a video decoder. The encoder owns slice syntax and ordering.
const std = @import("std");

pub const max_nals = 256;
const prefix = "\x00\x00\x01";

/// Validate one complete access unit, with decoder configuration on every IDR.
/// Three- and four-byte start codes are accepted. No allocations or retained slices.
pub fn validate(bytes: []const u8, key: bool) error{InvalidAccessUnit}!void {
    var start: usize = if (std.mem.startsWith(u8, bytes, prefix))
        3
    else if (std.mem.startsWith(u8, bytes, "\x00" ++ prefix))
        4
    else
        return error.InvalidAccessUnit;
    var sps = false;
    var pps = false;
    var slice = false;
    var count: usize = 0;
    while (true) {
        if (count == max_nals) return error.InvalidAccessUnit;
        const next = std.mem.findPos(u8, bytes, start, prefix);
        var end = next orelse bytes.len;
        while (end > start and bytes[end - 1] == 0) end -= 1;
        if (end - start < 2) return error.InvalidAccessUnit;
        const header = bytes[start];
        if (header & 0x80 != 0) return error.InvalidAccessUnit;
        const reference = header & 0x60 != 0;
        switch (header & 0x1f) {
            9 => if (count != 0) return error.InvalidAccessUnit, // AUD
            6 => if (slice) return error.InvalidAccessUnit, // SEI
            7 => {
                if (!key or !reference or sps or end - start < 4) return error.InvalidAccessUnit;
                sps = true;
            },
            8 => {
                if (!sps or !reference or pps) return error.InvalidAccessUnit;
                pps = true;
            },
            5 => {
                if (!pps or !reference) return error.InvalidAccessUnit;
                slice = true;
            },
            1 => {
                if (key) return error.InvalidAccessUnit;
                slice = true;
            },
            else => return error.InvalidAccessUnit,
        }
        count += 1;
        start = (next orelse break) + prefix.len;
    }
    if (!slice) return error.InvalidAccessUnit;
}

test "Annex B access units require complete ordered configuration and bounded slices" {
    const sps = "\x00" ++ prefix ++ "\x67\x64\x00\x33";
    const pps = prefix ++ "\x68\x80";
    const idr = prefix ++ "\x65\x88";
    const delta = prefix ++ "\x41\x80";
    const aud = prefix ++ "\x09\xf0";
    const sei = prefix ++ "\x06\x80";
    const key = sps ++ pps ++ idr;
    try validate(aud ++ sps ++ pps ++ sei ++ idr ++ idr ++ "\x00", true);
    var many: [(max_nals + 1) * delta.len]u8 = undefined;
    for (0..max_nals + 1) |i| @memcpy(many[i * delta.len ..][0..delta.len], delta);
    try validate(many[0 .. max_nals * delta.len], false);
    try std.testing.expectError(error.InvalidAccessUnit, validate(&many, false));
    for ([_][]const u8{
        "",         prefix,            sps,                                    pps ++ sps ++ idr,                  sps ++ idr, sps ++ pps,
        idr,        sps ++ key,        sps ++ pps ++ pps ++ idr,               key ++ delta,                       key ++ sei, key ++ prefix,
        key ++ aud, aud ++ aud ++ key, prefix ++ "\x67\x42\x01" ++ pps ++ idr, sps ++ pps ++ prefix ++ "\x05\x80",
    }) |bad| try std.testing.expectError(error.InvalidAccessUnit, validate(bad, true));
    for ([_][]const u8{
        key,                  delta ++ sps,               prefix ++ "\x81\x80", prefix ++ "\x41\x00",
        prefix ++ "\x0a\x80", "\x00\x00\x00\x02\x41\x80", aud ++ sei,
    }) |bad| try std.testing.expectError(error.InvalidAccessUnit, validate(bad, false));
}
