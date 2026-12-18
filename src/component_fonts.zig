//! Caller-owned, static TrueType residents for the component canvas.
//! Keep the borrowed descriptor strings and records alive while drawing.
//! The parser copies outlines. Web src is metadata only, never fetched.
//! Supply static TTF counterparts for web WOFF2 and variable font assets.
const std = @import("std");
const ui = @import("components.zig");
const atlas = @import("atlas.zig");

pub const FontAsset = struct {
    descriptor: ui.FontFace,
    resident: atlas.ResidentFace,

    /// Initialize fresh storage. Only pass successfully initialized entries
    /// to drawWithAssets. Unsupported faces return errors before rendering.
    pub fn initInPlace(self: *FontAsset, face: ui.FontFace, bytes: []const u8) !void {
        if (face.italic) return error.UnsupportedItalic;
        if (face.family.len == 0 or face.weight == 0 or face.weight > 1000) return error.InvalidFont;
        try self.resident.initInPlace(bytes);
        self.descriptor = face;
    }

    /// Match one static face per descriptor. Ties prefer lower weight, then
    /// lexical src. A missing family uses the atlas's normal weight fallback.
    pub fn resolve(assets: []const FontAsset, family: ?[]const u8, weight: u16) ?*const atlas.ResidentFace {
        var best: ?*const FontAsset = null;
        var distance: u16 = std.math.maxInt(u16);
        const name = family orelse return null;
        for (assets) |*asset| {
            const face = asset.descriptor;
            if (!std.ascii.eqlIgnoreCase(face.family, name)) continue;
            const delta = @max(weight, face.weight) - @min(weight, face.weight);
            if (best) |prev| {
                const other = prev.descriptor;
                if (delta > distance or (delta == distance and (face.weight > other.weight or
                    (face.weight == other.weight and std.mem.order(u8, face.src, other.src) != .lt)))) continue;
            }
            distance = delta;
            best = asset;
        }
        return if (best) |asset| &asset.resident else null;
    }
};
