//! Decode the benchmark's closed vocabulary as data. No model source is run.
const std = @import("std");
const event = @import("event.zig");

const Cursor = struct {
    rest: []const u8,

    fn take(self: *Cursor, word: []const u8) bool {
        self.rest = std.mem.trimStart(u8, self.rest, " \t\r\n");
        if (!std.mem.startsWith(u8, self.rest, word)) return false;
        self.rest = self.rest[word.len..];
        return true;
    }

    fn need(self: *Cursor, word: []const u8) !void {
        if (!self.take(word)) return error.ExpectedEventLiteral;
    }

    fn field(self: *Cursor, name: []const u8) !void {
        try self.need(".");
        try self.need(name);
        try self.need("=");
    }

    fn value(self: *Cursor, comptime E: type) !E {
        try self.need(".");
        for (std.enums.values(E)) |item| {
            if (self.take(@tagName(item))) return item;
        }
        return error.UnknownChoice;
    }
};

pub fn decode(bytes: []const u8) !event.Event {
    var c = Cursor{ .rest = bytes };
    if (!c.take("Event")) try c.need(".");
    try c.need("{");
    var result = event.sample;
    try c.field("family");
    result.family = try c.value(event.Family);
    try c.need(",");
    try c.field("policy");
    result.policy = try c.value(event.Policy);
    inline for (.{ "title", "detail", "label", "action" }) |key| {
        try c.need(",");
        try c.field(key);
        try c.need("\"" ++ @field(event.sample, key) ++ "\"");
    }
    _ = c.take(",");
    try c.need("}");
    if (std.mem.trim(u8, c.rest, " \t\r\n").len != 0) return error.TrailingInput;
    return result;
}

test "both literal spellings preserve exact copy and reject extra instructions" {
    const fields =
        \\{ .family = .editorial, .policy = .prefer_inline,
        \\  .title = "Signal Bloom", .detail = "Room 02 / 21:00",
        \\  .label = "Two seats left", .action = "Reserve seats", }
    ;
    try std.testing.expectEqualDeep(event.sample, try decode("." ++ fields));
    try std.testing.expectEqualDeep(event.sample, try decode("Event" ++ fields ++ "\n"));
    try std.testing.expectError(error.ExpectedEventLiteral, decode(fields));
    try std.testing.expectError(error.TrailingInput, decode("." ++ fields ++ ";comptime {}"));
    try std.testing.expectError(error.UnknownChoice, decode(".{.family=.custom}"));
}
