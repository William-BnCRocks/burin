const std = @import("std");
const theme = @import("theme.zig");

pub const MAX_TOKENS_PER_LINE: u32 = 64;
pub const MAX_LINE_BYTES: usize = std.math.maxInt(u16);

pub const TokenizeError = error{
    LineTooLong,
};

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

/// Checked single-pass syntax highlighter that rejects inputs longer than `MAX_LINE_BYTES`
/// (`std.math.maxInt(u16)`) with `error.LineTooLong` instead of truncating or aborting.
pub fn tokenizeLineChecked(
    line: []const u8,
    out: *[MAX_TOKENS_PER_LINE]TokenSpan,
) TokenizeError![]const TokenSpan {
    if (line.len > MAX_LINE_BYTES) return error.LineTooLong;
    return tokenizeLine(line, out);
}

/// Zero-allocation single-pass syntax highlighter for systems code lines.
/// Produces bounded `TokenSpan` slices and maps each token kind to semantic RGBA colors.
/// Inputs exceeding `MAX_LINE_BYTES` (`std.math.maxInt(u16)`) are safely capped on a UTF-8
/// codepoint boundary at or below `MAX_LINE_BYTES` bytes so `u16` span offsets never overflow
/// or abort; callers that need strict rejection should use `tokenizeLineChecked`.
pub fn tokenizeLine(line: []const u8, out: *[MAX_TOKENS_PER_LINE]TokenSpan) []const TokenSpan {
    const bounded = clampUtf8Prefix(line, MAX_LINE_BYTES);
    var count: u32 = 0;
    var i: usize = 0;

    while (i < bounded.len and count < MAX_TOKENS_PER_LINE) {
        const c = bounded[i];

        // Skip whitespace.
        if (c == ' ' or c == '\t') {
            i += 1;
            continue;
        }

        // Line comment `//...`
        if (c == '/' and i + 1 < bounded.len and bounded[i + 1] == '/') {
            out[count] = .{ .start = @intCast(i), .end = @intCast(bounded.len), .kind = .comment };
            count += 1;
            break;
        }

        // String literal `"..."`
        if (c == '"') {
            const start = i;
            i += 1;
            while (i < bounded.len) : (i += 1) {
                if (bounded[i] == '\\' and i + 1 < bounded.len) {
                    i += 1;
                    continue;
                }
                if (bounded[i] == '"') {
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
            while (i < bounded.len and (std.ascii.isAlphanumeric(bounded[i]) or bounded[i] == '_')) : (i += 1) {}
            out[count] = .{ .start = @intCast(start), .end = @intCast(i), .kind = .builtin };
            count += 1;
            continue;
        }

        // Numeric literal.
        if (std.ascii.isDigit(c)) {
            const start = i;
            i += 1;
            while (i < bounded.len and (std.ascii.isAlphanumeric(bounded[i]) or bounded[i] == '.' or bounded[i] == '_')) : (i += 1) {}
            out[count] = .{ .start = @intCast(start), .end = @intCast(i), .kind = .number_lit };
            count += 1;
            continue;
        }

        // Identifier or keyword.
        if (std.ascii.isAlphabetic(c) or c == '_') {
            const start = i;
            i += 1;
            while (i < bounded.len and (std.ascii.isAlphanumeric(bounded[i]) or bounded[i] == '_')) : (i += 1) {}
            const word = bounded[start..i];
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

fn clampUtf8Prefix(line: []const u8, max_bytes: usize) []const u8 {
    if (line.len <= max_bytes) return line;
    var end: usize = max_bytes;
    var steps: u8 = 0;
    while (end > 0 and steps < 4 and (line[end] & 0xC0) == 0x80) : (steps += 1) {
        end -= 1;
    }
    return line[0..end];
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

test "syntax tokenizer handles MAX_LINE_BYTES boundary and overlong lines without aborting" {
    const gpa = std.testing.allocator;
    const overlong = try gpa.alloc(u8, MAX_LINE_BYTES + 128);
    defer gpa.free(overlong);
    @memset(overlong, 'a');

    var spans: [MAX_TOKENS_PER_LINE]TokenSpan = undefined;

    // Exact MAX_LINE_BYTES boundary succeeds in both checked and clamping APIs.
    const exact_toks = try tokenizeLineChecked(overlong[0..MAX_LINE_BYTES], &spans);
    try std.testing.expectEqual(@as(usize, 1), exact_toks.len);
    try std.testing.expectEqual(@as(u16, 0), exact_toks[0].start);
    try std.testing.expectEqual(@as(u16, MAX_LINE_BYTES), exact_toks[0].end);
    try std.testing.expectEqual(TokenKind.plain, exact_toks[0].kind);

    // Overlong input returns error.LineTooLong from tokenizeLineChecked and caps cleanly in tokenizeLine.
    try std.testing.expectError(error.LineTooLong, tokenizeLineChecked(overlong[0 .. MAX_LINE_BYTES + 1], &spans));
    const capped_ident = tokenizeLine(overlong, &spans);
    try std.testing.expectEqual(@as(usize, 1), capped_ident.len);
    try std.testing.expectEqual(@as(u16, MAX_LINE_BYTES), capped_ident[0].end);

    // Overlong line comment and unterminated string literal also cap at MAX_LINE_BYTES without overflow.
    overlong[0] = '/';
    overlong[1] = '/';
    const capped_comment = tokenizeLine(overlong, &spans);
    try std.testing.expectEqual(@as(usize, 1), capped_comment.len);
    try std.testing.expectEqual(TokenKind.comment, capped_comment[0].kind);
    try std.testing.expectEqual(@as(u16, MAX_LINE_BYTES), capped_comment[0].end);

    overlong[0] = '"';
    overlong[1] = 'x';
    const capped_str = tokenizeLine(overlong, &spans);
    try std.testing.expectEqual(@as(usize, 1), capped_str.len);
    try std.testing.expectEqual(TokenKind.string_lit, capped_str[0].kind);
    try std.testing.expectEqual(@as(u16, MAX_LINE_BYTES), capped_str[0].end);

    // Overlong comment with a multi-byte UTF-8 character straddling MAX_LINE_BYTES clamps on a valid codepoint boundary.
    const utf8_comment = try gpa.alloc(u8, MAX_LINE_BYTES + 1);
    defer gpa.free(utf8_comment);
    @memset(utf8_comment, 'a');
    utf8_comment[0] = '/';
    utf8_comment[1] = '/';
    utf8_comment[MAX_LINE_BYTES - 1] = 0xC3; // 'é' lead byte at 65534
    utf8_comment[MAX_LINE_BYTES] = 0xA9; // 'é' continuation byte at 65535
    const utf8_toks = tokenizeLine(utf8_comment, &spans);
    try std.testing.expectEqual(@as(usize, 1), utf8_toks.len);
    try std.testing.expectEqual(TokenKind.comment, utf8_toks[0].kind);
    try std.testing.expectEqual(@as(u16, MAX_LINE_BYTES - 1), utf8_toks[0].end);
    try std.testing.expect(std.unicode.utf8ValidateSlice(utf8_comment[utf8_toks[0].start..utf8_toks[0].end]));
}
