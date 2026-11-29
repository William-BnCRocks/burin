const std = @import("std");
const assert = std.debug.assert;
const theme = @import("theme.zig");

pub const MAX_TOKENS_PER_LINE: u32 = 64;

pub const TokenKind = enum(u8) {
    plain,
    keyword,
    builtin,
    string_lit,
    number_lit,
    comment,
    punctuation,
};

pub const TokenSpan = struct {
    start: u16 = 0,
    end: u16 = 0,
    kind: TokenKind = .plain,
};

const KEYWORDS = [_][]const u8{
    "const",
    "var",
    "fn",
    "pub",
    "return",
    "try",
    "if",
    "else",
    "while",
    "for",
    "switch",
    "struct",
    "enum",
    "extern",
    "test",
    "defer",
    "u8",
    "u16",
    "u32",
    "u64",
    "i32",
    "f32",
    "f64",
    "bool",
    "usize",
    "void",
};

/// Zero-allocation single-pass syntax highlighter for systems code lines.
/// Produces bounded `TokenSpan` slices and maps each token kind to semantic RGBA colors.
pub fn tokenizeLine(line: []const u8, out: *[MAX_TOKENS_PER_LINE]TokenSpan) []const TokenSpan {
    assert(line.len <= std.math.maxInt(u16));
    var count: u32 = 0;
    var i: usize = 0;

    while (i < line.len and count < MAX_TOKENS_PER_LINE) {
        const c = line[i];

        // Skip whitespace.
        if (c == ' ' or c == '\t') {
            i += 1;
            continue;
        }

        // Line comment `//...`
        if (c == '/' and i + 1 < line.len and line[i + 1] == '/') {
            out[count] = .{ .start = @intCast(i), .end = @intCast(line.len), .kind = .comment };
            count += 1;
            break;
        }

        // String literal `"..."`
        if (c == '"') {
            const start = i;
            i += 1;
            while (i < line.len) : (i += 1) {
                if (line[i] == '\\' and i + 1 < line.len) {
                    i += 1;
                    continue;
                }
                if (line[i] == '"') {
                    i += 1;
                    break;
                }
            }
            out[count] = .{ .start = @intCast(start), .end = @intCast(i), .kind = .string_lit };
            count += 1;
            continue;
        }

        // Builtin `@import`, `@splat`, etc.
        if (c == '@') {
            const start = i;
            i += 1;
            while (i < line.len and (std.ascii.isAlphanumeric(line[i]) or line[i] == '_')) : (i += 1) {}
            out[count] = .{ .start = @intCast(start), .end = @intCast(i), .kind = .builtin };
            count += 1;
            continue;
        }

        // Numeric literal.
        if (std.ascii.isDigit(c)) {
            const start = i;
            i += 1;
            while (i < line.len and (std.ascii.isAlphanumeric(line[i]) or line[i] == '.' or line[i] == '_')) : (i += 1) {}
            out[count] = .{ .start = @intCast(start), .end = @intCast(i), .kind = .number_lit };
            count += 1;
            continue;
        }

        // Identifier or keyword.
        if (std.ascii.isAlphabetic(c) or c == '_') {
            const start = i;
            i += 1;
            while (i < line.len and (std.ascii.isAlphanumeric(line[i]) or line[i] == '_')) : (i += 1) {}
            const word = line[start..i];
            const kind: TokenKind = if (isKeyword(word)) .keyword else .plain;
            out[count] = .{ .start = @intCast(start), .end = @intCast(i), .kind = kind };
            count += 1;
            continue;
        }

        // Punctuation run.
        const start = i;
        i += 1;
        out[count] = .{ .start = @intCast(start), .end = @intCast(i), .kind = .punctuation };
        count += 1;
    }

    return out[0..count];
}

pub fn colorForKind(kind: TokenKind) theme.Color {
    return switch (kind) {
        .keyword => .{ 0.78, 0.52, 0.98, 1.0 },
        .builtin => .{ 0.22, 0.74, 0.97, 1.0 },
        .string_lit => .{ 0.20, 0.83, 0.60, 1.0 },
        .number_lit => .{ 0.98, 0.75, 0.35, 1.0 },
        .comment => .{ 0.45, 0.52, 0.64, 1.0 },
        .punctuation => .{ 0.58, 0.64, 0.72, 1.0 },
        .plain => .{ 0.90, 0.93, 0.98, 1.0 },
    };
}

fn isKeyword(word: []const u8) bool {
    for (KEYWORDS) |kw| {
        if (std.mem.eql(u8, word, kw)) return true;
    }
    return false;
}

test "syntax tokenizer classifies keywords, builtins, numbers, strings, and comments" {
    var spans: [MAX_TOKENS_PER_LINE]TokenSpan = undefined;
    const line = "pub const x: u32 = @intCast(42); // answer";
    const toks = tokenizeLine(line, &spans);

    try std.testing.expect(toks.len >= 9);
    try std.testing.expectEqual(TokenKind.keyword, toks[0].kind); // pub
    try std.testing.expectEqual(TokenKind.keyword, toks[1].kind); // const
    try std.testing.expectEqual(TokenKind.plain, toks[2].kind); // x
    try std.testing.expectEqual(TokenKind.keyword, toks[4].kind); // u32
    try std.testing.expectEqual(TokenKind.builtin, toks[6].kind); // @intCast
    try std.testing.expectEqual(TokenKind.number_lit, toks[8].kind); // 42
    try std.testing.expectEqual(TokenKind.comment, toks[toks.len - 1].kind);
}
