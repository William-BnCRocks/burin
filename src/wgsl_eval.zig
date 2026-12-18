//! Bounded, zero-heap CPU WGSL-subset parser and pixel evaluator for differential
//! GPU-vs-CPU parity verification inside `zig build audit`.
//! Parses and executes Burin's emitted WGSL source (`shaders/uber.wgsl`) directly:
//! evaluates `vs_main` to compute screen-space quad bounds and `fs_main` per pixel,
//! compositing straight-RGBA output onto a `cpu_raster.Framebuffer`.

const std = @import("std");
const instance = @import("instance.zig");
const cpu_raster = @import("cpu_raster.zig");
const atlas_mod = @import("atlas.zig");
const image_atlas_mod = @import("image_atlas.zig");
const theme = @import("theme.zig");

pub const MAX_TOKENS: usize = 8192;
pub const MAX_EXPRS: usize = 4096;
pub const MAX_STMTS: usize = 768;
pub const MAX_ARGS: usize = 2048;
pub const MAX_STMT_LIST: usize = 1024;
pub const MAX_FUNCS: usize = 24;
pub const MAX_CONSTS: usize = 48;
pub const MAX_LOCALS: usize = 48;
pub const MAX_CALL_DEPTH: usize = 8;
pub const MAX_NESTING_DEPTH: usize = 64;

pub const ParseError = error{
    UnexpectedToken,
    TokenOverflow,
    ExprOverflow,
    StmtOverflow,
    ArgOverflow,
    FuncOverflow,
    ConstOverflow,
    InvalidNumber,
    MissingEntryPoint,
    NestingTooDeep,
};

pub const EvalError = error{
    UnknownIdentifier,
    TypeMismatch,
    InvalidMember,
    InvalidCall,
    InvalidIndex,
    CallDepthExceeded,
    NestingTooDeep,
    LocalOverflow,
    StepLimitExceeded,
    FragmentDiscarded,
};

const TokKind = enum {
    eof,
    ident,
    int_lit,
    float_lit,
    lparen,
    rparen,
    lbrace,
    rbrace,
    lbracket,
    rbracket,
    comma,
    colon,
    semicolon,
    dot,
    at,
    arrow,
    plus,
    minus,
    star,
    slash,
    plus_eq,
    minus_eq,
    eq,
    eq_eq,
    bang,
    bang_eq,
    lt,
    lt_eq,
    gt,
    gt_eq,
    shr,
    amp,
    amp_amp,
    pipe,
    pipe_pipe,
};

const Token = struct {
    kind: TokKind = .eof,
    start: u32 = 0,
    len: u16 = 0,
};

const BinOp = enum {
    add,
    sub,
    mul,
    div,
    bit_and,
    bit_or,
    shr,
    eq,
    neq,
    lt,
    lte,
    gt,
    gte,
    log_and,
    log_or,
};

const UnOp = enum {
    neg,
    not,
};

const Expr = union(enum) {
    float_lit: f32,
    uint_lit: u32,
    bool_lit: bool,
    ident: []const u8,
    unary: struct { op: UnOp, expr: u16 },
    binary: struct { op: BinOp, lhs: u16, rhs: u16 },
    member: struct { obj: u16, field: []const u8 },
    index: struct { obj: u16, idx: u16 },
    call: struct { name: []const u8, arg_start: u16, arg_count: u8 },
};

const Stmt = union(enum) {
    var_decl: struct { name: []const u8, init_expr: ?u16, is_vs_out: bool },
    assign: struct { target: []const u8, field: ?[]const u8, op: enum { set, add, sub }, expr: u16 },
    if_stmt: struct { cond: u16, then_start: u16, then_len: u16, else_start: u16, else_len: u16 },
    for_stmt: struct { init_stmt: u16, cond: u16, step_stmt: u16, body_start: u16, body_len: u16 },
    ret: ?u16,
    discard: void,
    brk: void,
    cont: void,
};

const BuiltinAttr = enum { none, vertex_index, instance_index, position, other };

const FuncDecl = struct {
    name: []const u8 = "",
    params: [8][]const u8 = @splat(""),
    param_builtins: [8]BuiltinAttr = @splat(.none),
    param_count: u8 = 0,
    body_start: u16 = 0,
    body_len: u16 = 0,
};

const ConstDecl = struct {
    name: []const u8 = "",
    val: Value = .{ .void = {} },
};

pub const VsOutVal = struct {
    clip_pos: [4]f32 = .{ 0, 0, 0, 1 },
    pixel_pos: [2]f32 = .{ 0, 0 },
    inst_idx: u32 = 0,
};

pub const Value = union(enum) {
    f32: f32,
    u32: u32,
    bool: bool,
    vec2: [2]f32,
    vec3: [3]f32,
    vec4: [4]f32,
    vs_out: VsOutVal,
    inst_ref: u32,
    viewport_ref: void,
    tex_glyph: void,
    tex_image: void,
    sampler_ref: void,
    void: void,

    fn asF32(self: Value) EvalError!f32 {
        return switch (self) {
            .f32 => |v| v,
            .u32 => |v| @floatFromInt(v),
            .bool => |b| if (b) 1.0 else 0.0,
            else => error.TypeMismatch,
        };
    }

    fn asU32(self: Value) EvalError!u32 {
        return switch (self) {
            .u32 => |v| v,
            .f32 => |v| {
                if (!std.math.isFinite(v)) return error.TypeMismatch;
                return @intFromFloat(std.math.clamp(v, 0.0, 4294967040.0));
            },
            .bool => |b| if (b) 1 else 0,
            else => error.TypeMismatch,
        };
    }

    fn asBool(self: Value) EvalError!bool {
        return switch (self) {
            .bool => |b| b,
            else => error.TypeMismatch,
        };
    }
};

pub const EvalContext = struct {
    viewport_w: f32,
    viewport_h: f32,
    atlas_w: f32,
    atlas_h: f32,
    instances: []const instance.Instance,
    glyph_atlas: ?*const atlas_mod.GlyphAtlas = null,
    image_atlas: ?*const image_atlas_mod.ImageAtlas = null,
};

pub const WgslProgram = struct {
    src: []const u8 = "",
    tokens: [MAX_TOKENS]Token = undefined,
    token_len: usize = 0,
    pos: usize = 0,

    exprs: [MAX_EXPRS]Expr = undefined,
    expr_len: u16 = 0,
    stmts: [MAX_STMTS]Stmt = undefined,
    stmt_len: u16 = 0,
    args: [MAX_ARGS]u16 = undefined,
    arg_len: u16 = 0,
    stmt_list: [MAX_STMT_LIST]u16 = undefined,
    stmt_list_len: u16 = 0,

    funcs: [MAX_FUNCS]FuncDecl = undefined,
    func_len: usize = 0,
    consts: [MAX_CONSTS]ConstDecl = undefined,
    const_len: usize = 0,

    vs_idx: ?usize = null,
    fs_idx: ?usize = null,
    parse_depth: usize = 0,
    resource_bindings: [16]u16 = @splat(0),
    resource_binding_len: u8 = 0,

    pub fn parseInto(self: *WgslProgram, src: []const u8) ParseError!void {
        self.src = src;
        self.token_len = 0;
        self.pos = 0;
        self.parse_depth = 0;
        self.expr_len = 0;
        self.stmt_len = 0;
        self.arg_len = 0;
        self.stmt_list_len = 0;
        self.func_len = 0;
        self.const_len = 0;
        self.vs_idx = null;
        self.fs_idx = null;
        self.resource_binding_len = 0;

        try self.tokenize();
        while (self.peek().kind != .eof) {
            try self.parseTopLevel();
        }
        if (self.vs_idx == null or self.fs_idx == null) return error.MissingEntryPoint;
    }

    fn tokText(self: *const WgslProgram, t: Token) []const u8 {
        return self.src[t.start .. t.start + t.len];
    }

    fn peek(self: *const WgslProgram) Token {
        if (self.pos >= self.token_len) return .{ .kind = .eof };
        return self.tokens[self.pos];
    }

    fn peekAt(self: *const WgslProgram, offset: usize) Token {
        if (self.pos + offset >= self.token_len) return .{ .kind = .eof };
        return self.tokens[self.pos + offset];
    }

    fn advance(self: *WgslProgram) Token {
        const t = self.peek();
        if (self.pos < self.token_len) self.pos += 1;
        return t;
    }

    fn expect(self: *WgslProgram, kind: TokKind) ParseError!Token {
        const t = self.peek();
        if (t.kind != kind) return error.UnexpectedToken;
        self.pos += 1;
        return t;
    }

    fn matchKind(self: *WgslProgram, kind: TokKind) bool {
        if (self.peek().kind == kind) {
            self.pos += 1;
            return true;
        }
        return false;
    }

    fn matchIdent(self: *WgslProgram, name: []const u8) bool {
        const t = self.peek();
        if (t.kind == .ident and std.mem.eql(u8, self.tokText(t), name)) {
            self.pos += 1;
            return true;
        }
        return false;
    }

    fn pushTok(self: *WgslProgram, kind: TokKind, start: usize, len: usize) ParseError!void {
        if (self.token_len >= MAX_TOKENS) return error.TokenOverflow;
        if (start > std.math.maxInt(u32) or len > std.math.maxInt(u16)) return error.TokenOverflow;
        self.tokens[self.token_len] = .{
            .kind = kind,
            .start = @intCast(start),
            .len = @intCast(len),
        };
        self.token_len += 1;
    }

    fn tokenize(self: *WgslProgram) ParseError!void {
        var i: usize = 0;
        const s = self.src;
        while (i < s.len) {
            const c = s[i];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                i += 1;
                continue;
            }
            if (c == '/' and i + 1 < s.len and s[i + 1] == '/') {
                i += 2;
                while (i < s.len and s[i] != '\n') : (i += 1) {}
                continue;
            }
            if (c == '/' and i + 1 < s.len and s[i + 1] == '*') {
                i += 2;
                var comment_depth: u32 = 1;
                while (i + 1 < s.len and comment_depth > 0) {
                    if (s[i] == '/' and s[i + 1] == '*') {
                        comment_depth += 1;
                        i += 2;
                    } else if (s[i] == '*' and s[i + 1] == '/') {
                        comment_depth -= 1;
                        i += 2;
                    } else {
                        i += 1;
                    }
                }
                if (comment_depth != 0) return error.UnexpectedToken;
                continue;
            }
            if ((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_') {
                const start = i;
                while (i < s.len and ((s[i] >= 'a' and s[i] <= 'z') or (s[i] >= 'A' and s[i] <= 'Z') or (s[i] >= '0' and s[i] <= '9') or s[i] == '_')) : (i += 1) {}
                try self.pushTok(.ident, start, i - start);
                continue;
            }
            if (c >= '0' and c <= '9') {
                const start = i;
                var is_float = false;
                if (c == '0' and i + 1 < s.len and (s[i + 1] == 'x' or s[i + 1] == 'X')) {
                    i += 2;
                    while (i < s.len and ((s[i] >= '0' and s[i] <= '9') or (s[i] >= 'a' and s[i] <= 'f') or (s[i] >= 'A' and s[i] <= 'F'))) : (i += 1) {}
                    if (i < s.len and (s[i] == 'u' or s[i] == 'i')) i += 1;
                    try self.pushTok(.int_lit, start, i - start);
                    continue;
                }
                while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {}
                if (i < s.len and s[i] == '.') {
                    is_float = true;
                    i += 1;
                    while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {}
                }
                if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
                    is_float = true;
                    i += 1;
                    if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
                    while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {}
                }
                if (i < s.len and (s[i] == 'u' or s[i] == 'f')) {
                    if (s[i] == 'f') is_float = true;
                    i += 1;
                }
                try self.pushTok(if (is_float) .float_lit else .int_lit, start, i - start);
                continue;
            }
            const next_c: u8 = if (i + 1 < s.len) s[i + 1] else 0;
            if (c == '-' and next_c == '>') {
                try self.pushTok(.arrow, i, 2);
                i += 2;
            } else if (c == '+' and next_c == '=') {
                try self.pushTok(.plus_eq, i, 2);
                i += 2;
            } else if (c == '-' and next_c == '=') {
                try self.pushTok(.minus_eq, i, 2);
                i += 2;
            } else if (c == '=' and next_c == '=') {
                try self.pushTok(.eq_eq, i, 2);
                i += 2;
            } else if (c == '!' and next_c == '=') {
                try self.pushTok(.bang_eq, i, 2);
                i += 2;
            } else if (c == '<' and next_c == '=') {
                try self.pushTok(.lt_eq, i, 2);
                i += 2;
            } else if (c == '>' and next_c == '=') {
                try self.pushTok(.gt_eq, i, 2);
                i += 2;
            } else if (c == '>' and next_c == '>') {
                try self.pushTok(.shr, i, 2);
                i += 2;
            } else if (c == '&' and next_c == '&') {
                try self.pushTok(.amp_amp, i, 2);
                i += 2;
            } else if (c == '|' and next_c == '|') {
                try self.pushTok(.pipe_pipe, i, 2);
                i += 2;
            } else {
                const kind: TokKind = switch (c) {
                    '(' => .lparen,
                    ')' => .rparen,
                    '{' => .lbrace,
                    '}' => .rbrace,
                    '[' => .lbracket,
                    ']' => .rbracket,
                    ',' => .comma,
                    ':' => .colon,
                    ';' => .semicolon,
                    '.' => .dot,
                    '@' => .at,
                    '+' => .plus,
                    '-' => .minus,
                    '*' => .star,
                    '/' => .slash,
                    '=' => .eq,
                    '!' => .bang,
                    '<' => .lt,
                    '>' => .gt,
                    '&' => .amp,
                    '|' => .pipe,
                    else => return error.UnexpectedToken,
                };
                try self.pushTok(kind, i, 1);
                i += 1;
            }
        }
        try self.pushTok(.eof, s.len, 0);
    }

    const StageAttr = enum { none, vertex, fragment };
    const AttrInfo = struct {
        stage: StageAttr = .none,
        builtin: BuiltinAttr = .none,
        group: ?u8 = null,
        binding: ?u8 = null,
    };

    fn skipAttributes(self: *WgslProgram) ParseError!AttrInfo {
        var info: AttrInfo = .{};
        while (self.matchKind(.at)) {
            const attr_tok = try self.expect(.ident);
            const attr_name = self.tokText(attr_tok);
            if (std.mem.eql(u8, attr_name, "vertex")) {
                info.stage = .vertex;
            } else if (std.mem.eql(u8, attr_name, "fragment")) {
                info.stage = .fragment;
            } else if (std.mem.eql(u8, attr_name, "builtin")) {
                _ = try self.expect(.lparen);
                const b_tok = try self.expect(.ident);
                const b_name = self.tokText(b_tok);
                _ = try self.expect(.rparen);
                info.builtin = if (std.mem.eql(u8, b_name, "vertex_index"))
                    .vertex_index
                else if (std.mem.eql(u8, b_name, "instance_index"))
                    .instance_index
                else if (std.mem.eql(u8, b_name, "position"))
                    .position
                else
                    .other;
                continue;
            } else if (std.mem.eql(u8, attr_name, "group") or std.mem.eql(u8, attr_name, "binding")) {
                _ = try self.expect(.lparen);
                const n_tok = try self.expect(.int_lit);
                _ = try self.expect(.rparen);
                var txt = self.tokText(n_tok);
                if (txt.len > 0 and txt[txt.len - 1] == 'u') txt = txt[0 .. txt.len - 1];
                const num = std.fmt.parseInt(u8, txt, 10) catch return error.InvalidNumber;
                if (std.mem.eql(u8, attr_name, "group")) {
                    if (info.group != null) return error.UnexpectedToken;
                    info.group = num;
                } else {
                    if (info.binding != null) return error.UnexpectedToken;
                    info.binding = num;
                }
                continue;
            }
            if (self.matchKind(.lparen)) {
                var depth: u32 = 1;
                while (depth > 0 and self.peek().kind != .eof) {
                    const t = self.advance();
                    if (t.kind == .lparen) depth += 1 else if (t.kind == .rparen) depth -= 1;
                }
                if (depth != 0) return error.UnexpectedToken;
            }
        }
        return info;
    }

    fn skipTypeSpec(self: *WgslProgram) ParseError![]const u8 {
        const base = try self.expect(.ident);
        const name = self.tokText(base);
        if (self.matchKind(.lt)) {
            var depth: u32 = 1;
            while (depth > 0 and self.peek().kind != .eof) {
                const t = self.advance();
                if (t.kind == .lt) depth += 1 else if (t.kind == .gt) depth -= 1;
            }
            if (depth != 0) return error.UnexpectedToken;
        }
        return name;
    }

    fn parseTopLevel(self: *WgslProgram) ParseError!void {
        const attrs = try self.skipAttributes();
        if (self.matchIdent("struct")) {
            _ = try self.expect(.ident);
            _ = try self.expect(.lbrace);
            var depth: u32 = 1;
            while (depth > 0 and self.peek().kind != .eof) {
                const t = self.advance();
                if (t.kind == .lbrace) depth += 1 else if (t.kind == .rbrace) depth -= 1;
            }
            if (depth != 0) return error.UnexpectedToken;
            _ = self.matchKind(.semicolon);
            return;
        }
        if (self.matchIdent("var")) {
            if (self.matchKind(.lt)) {
                var depth: u32 = 1;
                while (depth > 0 and self.peek().kind != .eof) {
                    const t = self.advance();
                    if (t.kind == .lt) depth += 1 else if (t.kind == .gt) depth -= 1;
                }
                if (depth != 0) return error.UnexpectedToken;
            }
            const var_tok = try self.expect(.ident);
            const var_name = self.tokText(var_tok);
            if (attrs.group != null or attrs.binding != null) {
                const g = attrs.group orelse return error.UnexpectedToken;
                const b = attrs.binding orelse return error.UnexpectedToken;
                const key: u16 = (@as(u16, g) << 8) | b;
                for (self.resource_bindings[0..self.resource_binding_len]) |existing| {
                    if (existing == key) return error.UnexpectedToken;
                }
                if (self.resource_binding_len >= self.resource_bindings.len) return error.ConstOverflow;
                self.resource_bindings[self.resource_binding_len] = key;
                self.resource_binding_len += 1;

                if (std.mem.eql(u8, var_name, "viewport") and (g != 0 or b != 0)) return error.UnexpectedToken;
                if (std.mem.eql(u8, var_name, "instances") and (g != 0 or b != 1)) return error.UnexpectedToken;
                if (std.mem.eql(u8, var_name, "glyph_atlas") and (g != 0 or b != 2)) return error.UnexpectedToken;
                if (std.mem.eql(u8, var_name, "glyph_sampler") and (g != 0 or b != 3)) return error.UnexpectedToken;
                if (std.mem.eql(u8, var_name, "bezier_curves") and (g != 0 or b != 4)) return error.UnexpectedToken;
                if (std.mem.eql(u8, var_name, "bezier_bands") and (g != 0 or b != 5)) return error.UnexpectedToken;
                if (std.mem.eql(u8, var_name, "image_atlas") and (g != 0 or b != 6)) return error.UnexpectedToken;
            }
            while (self.peek().kind != .eof and self.peek().kind != .semicolon) {
                _ = self.advance();
            }
            _ = try self.expect(.semicolon);
            return;
        }
        if (self.matchIdent("const")) {
            const name_tok = try self.expect(.ident);
            if (self.matchKind(.colon)) _ = try self.skipTypeSpec();
            _ = try self.expect(.eq);
            const expr_idx = try self.parseExpr();
            _ = try self.expect(.semicolon);
            if (self.const_len >= MAX_CONSTS) return error.ConstOverflow;
            const val: Value = switch (self.exprs[expr_idx]) {
                .uint_lit => |u| .{ .u32 = u },
                .float_lit => |f| .{ .f32 = f },
                .bool_lit => |b| .{ .bool = b },
                else => return error.UnexpectedToken,
            };
            self.consts[self.const_len] = .{ .name = self.tokText(name_tok), .val = val };
            self.const_len += 1;
            return;
        }
        if (self.matchIdent("fn")) {
            if (self.func_len >= MAX_FUNCS) return error.FuncOverflow;
            const name_tok = try self.expect(.ident);
            const fname = self.tokText(name_tok);
            var fd: FuncDecl = .{ .name = fname };
            _ = try self.expect(.lparen);
            while (self.peek().kind != .rparen and self.peek().kind != .eof) {
                const p_attrs = try self.skipAttributes();
                const p_tok = try self.expect(.ident);
                _ = try self.expect(.colon);
                _ = try self.skipTypeSpec();
                if (fd.param_count < fd.params.len) {
                    fd.params[fd.param_count] = self.tokText(p_tok);
                    fd.param_builtins[fd.param_count] = p_attrs.builtin;
                    fd.param_count += 1;
                }
                _ = self.matchKind(.comma);
            }
            _ = try self.expect(.rparen);
            if (attrs.stage == .vertex) {
                if (fd.param_count != 2) return error.UnexpectedToken;
                const valid_order = (fd.param_builtins[0] == .vertex_index and fd.param_builtins[1] == .instance_index) or
                    (fd.param_builtins[0] == .instance_index and fd.param_builtins[1] == .vertex_index);
                if (!valid_order) return error.UnexpectedToken;
            }
            if (self.matchKind(.arrow)) {
                _ = try self.skipAttributes();
                _ = try self.skipTypeSpec();
            }
            const blk = try self.parseBlock();
            fd.body_start = blk.start;
            fd.body_len = blk.len;
            const idx = self.func_len;
            self.funcs[idx] = fd;
            self.func_len += 1;
            if (attrs.stage == .vertex and std.mem.eql(u8, fname, "vs_main")) self.vs_idx = idx;
            if (attrs.stage == .fragment and std.mem.eql(u8, fname, "fs_main")) self.fs_idx = idx;
            return;
        }
        return error.UnexpectedToken;
    }

    const BlockSpan = struct { start: u16, len: u16 };

    fn parseBlock(self: *WgslProgram) ParseError!BlockSpan {
        if (self.parse_depth >= MAX_NESTING_DEPTH) return error.NestingTooDeep;
        self.parse_depth += 1;
        defer self.parse_depth -= 1;
        _ = try self.expect(.lbrace);
        var local_stmts: [128]u16 = undefined;
        var count: usize = 0;
        while (self.peek().kind != .rbrace and self.peek().kind != .eof) {
            const si = try self.parseStmt();
            if (count >= local_stmts.len) return error.StmtOverflow;
            local_stmts[count] = si;
            count += 1;
        }
        _ = try self.expect(.rbrace);
        if (self.stmt_list_len + count > MAX_STMT_LIST) return error.StmtOverflow;
        const start = self.stmt_list_len;
        for (local_stmts[0..count]) |si| {
            self.stmt_list[self.stmt_list_len] = si;
            self.stmt_list_len += 1;
        }
        return .{ .start = start, .len = @intCast(count) };
    }

    fn addStmt(self: *WgslProgram, st: Stmt) ParseError!u16 {
        if (self.stmt_len >= MAX_STMTS) return error.StmtOverflow;
        const idx = self.stmt_len;
        self.stmts[idx] = st;
        self.stmt_len += 1;
        return idx;
    }

    fn addExpr(self: *WgslProgram, ex: Expr) ParseError!u16 {
        if (self.expr_len >= MAX_EXPRS) return error.ExprOverflow;
        const idx = self.expr_len;
        self.exprs[idx] = ex;
        self.expr_len += 1;
        return idx;
    }

    fn parseStmt(self: *WgslProgram) ParseError!u16 {
        if (self.parse_depth >= MAX_NESTING_DEPTH) return error.NestingTooDeep;
        self.parse_depth += 1;
        defer self.parse_depth -= 1;
        if (self.matchIdent("let") or self.matchIdent("var")) {
            const name_tok = try self.expect(.ident);
            var is_vs_out = false;
            if (self.matchKind(.colon)) {
                const ty = try self.skipTypeSpec();
                is_vs_out = std.mem.eql(u8, ty, "VsOut");
            }
            var init_expr: ?u16 = null;
            if (self.matchKind(.eq)) {
                init_expr = try self.parseExpr();
            }
            _ = try self.expect(.semicolon);
            return self.addStmt(.{ .var_decl = .{ .name = self.tokText(name_tok), .init_expr = init_expr, .is_vs_out = is_vs_out } });
        }
        if (self.matchIdent("if")) {
            _ = try self.expect(.lparen);
            const cond = try self.parseExpr();
            _ = try self.expect(.rparen);
            const then_blk = try self.parseBlock();
            var else_blk: BlockSpan = .{ .start = 0, .len = 0 };
            if (self.matchIdent("else")) {
                if (self.peek().kind == .ident and std.mem.eql(u8, self.tokText(self.peek()), "if")) {
                    const nested = try self.parseStmt();
                    if (self.stmt_list_len >= MAX_STMT_LIST) return error.StmtOverflow;
                    const es = self.stmt_list_len;
                    self.stmt_list[self.stmt_list_len] = nested;
                    self.stmt_list_len += 1;
                    else_blk = .{ .start = es, .len = 1 };
                } else {
                    else_blk = try self.parseBlock();
                }
            }
            return self.addStmt(.{ .if_stmt = .{
                .cond = cond,
                .then_start = then_blk.start,
                .then_len = then_blk.len,
                .else_start = else_blk.start,
                .else_len = else_blk.len,
            } });
        }
        if (self.matchIdent("for")) {
            _ = try self.expect(.lparen);
            const init_s = try self.parseStmt();
            const cond = try self.parseExpr();
            _ = try self.expect(.semicolon);
            const step_s = try self.parseAssignNoSemi();
            _ = try self.expect(.rparen);
            const body = try self.parseBlock();
            return self.addStmt(.{ .for_stmt = .{
                .init_stmt = init_s,
                .cond = cond,
                .step_stmt = step_s,
                .body_start = body.start,
                .body_len = body.len,
            } });
        }
        if (self.matchIdent("return")) {
            var rv: ?u16 = null;
            if (self.peek().kind != .semicolon) rv = try self.parseExpr();
            _ = try self.expect(.semicolon);
            return self.addStmt(.{ .ret = rv });
        }
        if (self.matchIdent("discard")) {
            _ = try self.expect(.semicolon);
            return self.addStmt(.{ .discard = {} });
        }
        if (self.matchIdent("break")) {
            _ = try self.expect(.semicolon);
            return self.addStmt(.{ .brk = {} });
        }
        if (self.matchIdent("continue")) {
            _ = try self.expect(.semicolon);
            return self.addStmt(.{ .cont = {} });
        }
        const assign_s = try self.parseAssignNoSemi();
        _ = try self.expect(.semicolon);
        return assign_s;
    }

    fn parseAssignNoSemi(self: *WgslProgram) ParseError!u16 {
        const target = try self.expect(.ident);
        var field: ?[]const u8 = null;
        if (self.matchKind(.dot)) {
            const ft = try self.expect(.ident);
            field = self.tokText(ft);
        }
        const op: @FieldType(@FieldType(Stmt, "assign"), "op") = if (self.matchKind(.eq))
            .set
        else if (self.matchKind(.plus_eq))
            .add
        else if (self.matchKind(.minus_eq))
            .sub
        else
            return error.UnexpectedToken;
        const ex = try self.parseExpr();
        return self.addStmt(.{ .assign = .{
            .target = self.tokText(target),
            .field = field,
            .op = op,
            .expr = ex,
        } });
    }

    fn parseExpr(self: *WgslProgram) ParseError!u16 {
        if (self.parse_depth >= MAX_NESTING_DEPTH) return error.NestingTooDeep;
        self.parse_depth += 1;
        defer self.parse_depth -= 1;
        return self.parseLogOr();
    }

    fn parseLogOr(self: *WgslProgram) ParseError!u16 {
        var lhs = try self.parseLogAnd();
        while (self.matchKind(.pipe_pipe)) {
            const rhs = try self.parseLogAnd();
            lhs = try self.addExpr(.{ .binary = .{ .op = .log_or, .lhs = lhs, .rhs = rhs } });
        }
        return lhs;
    }

    fn parseLogAnd(self: *WgslProgram) ParseError!u16 {
        var lhs = try self.parseBitOr();
        while (self.matchKind(.amp_amp)) {
            const rhs = try self.parseBitOr();
            lhs = try self.addExpr(.{ .binary = .{ .op = .log_and, .lhs = lhs, .rhs = rhs } });
        }
        return lhs;
    }

    fn parseBitOr(self: *WgslProgram) ParseError!u16 {
        var lhs = try self.parseBitAnd();
        while (self.matchKind(.pipe)) {
            const rhs = try self.parseBitAnd();
            lhs = try self.addExpr(.{ .binary = .{ .op = .bit_or, .lhs = lhs, .rhs = rhs } });
        }
        return lhs;
    }

    fn parseBitAnd(self: *WgslProgram) ParseError!u16 {
        var lhs = try self.parseEq();
        while (self.matchKind(.amp)) {
            const rhs = try self.parseEq();
            lhs = try self.addExpr(.{ .binary = .{ .op = .bit_and, .lhs = lhs, .rhs = rhs } });
        }
        return lhs;
    }

    fn parseEq(self: *WgslProgram) ParseError!u16 {
        var lhs = try self.parseCmp();
        while (true) {
            const op: BinOp = if (self.matchKind(.eq_eq))
                .eq
            else if (self.matchKind(.bang_eq))
                .neq
            else
                break;
            const rhs = try self.parseCmp();
            lhs = try self.addExpr(.{ .binary = .{ .op = op, .lhs = lhs, .rhs = rhs } });
        }
        return lhs;
    }

    fn parseCmp(self: *WgslProgram) ParseError!u16 {
        var lhs = try self.parseShift();
        while (true) {
            const op: BinOp = if (self.matchKind(.lt))
                .lt
            else if (self.matchKind(.lt_eq))
                .lte
            else if (self.matchKind(.gt))
                .gt
            else if (self.matchKind(.gt_eq))
                .gte
            else
                break;
            const rhs = try self.parseShift();
            lhs = try self.addExpr(.{ .binary = .{ .op = op, .lhs = lhs, .rhs = rhs } });
        }
        return lhs;
    }

    fn parseShift(self: *WgslProgram) ParseError!u16 {
        var lhs = try self.parseAdd();
        while (self.matchKind(.shr)) {
            const rhs = try self.parseAdd();
            lhs = try self.addExpr(.{ .binary = .{ .op = .shr, .lhs = lhs, .rhs = rhs } });
        }
        return lhs;
    }

    fn parseAdd(self: *WgslProgram) ParseError!u16 {
        var lhs = try self.parseMul();
        while (true) {
            const op: BinOp = if (self.matchKind(.plus))
                .add
            else if (self.matchKind(.minus))
                .sub
            else
                break;
            const rhs = try self.parseMul();
            lhs = try self.addExpr(.{ .binary = .{ .op = op, .lhs = lhs, .rhs = rhs } });
        }
        return lhs;
    }

    fn parseMul(self: *WgslProgram) ParseError!u16 {
        var lhs = try self.parseUnary();
        while (true) {
            const op: BinOp = if (self.matchKind(.star))
                .mul
            else if (self.matchKind(.slash))
                .div
            else
                break;
            const rhs = try self.parseUnary();
            lhs = try self.addExpr(.{ .binary = .{ .op = op, .lhs = lhs, .rhs = rhs } });
        }
        return lhs;
    }

    fn parseUnary(self: *WgslProgram) ParseError!u16 {
        if (self.parse_depth >= MAX_NESTING_DEPTH) return error.NestingTooDeep;
        self.parse_depth += 1;
        defer self.parse_depth -= 1;
        if (self.matchKind(.minus)) {
            const sub = try self.parseUnary();
            return self.addExpr(.{ .unary = .{ .op = .neg, .expr = sub } });
        }
        if (self.matchKind(.bang)) {
            const sub = try self.parseUnary();
            return self.addExpr(.{ .unary = .{ .op = .not, .expr = sub } });
        }
        return self.parsePostfix();
    }

    fn parsePostfix(self: *WgslProgram) ParseError!u16 {
        var lhs = try self.parsePrimary();
        while (true) {
            if (self.matchKind(.dot)) {
                const ft = try self.expect(.ident);
                lhs = try self.addExpr(.{ .member = .{ .obj = lhs, .field = self.tokText(ft) } });
            } else if (self.matchKind(.lbracket)) {
                const idx = try self.parseExpr();
                _ = try self.expect(.rbracket);
                lhs = try self.addExpr(.{ .index = .{ .obj = lhs, .idx = idx } });
            } else {
                break;
            }
        }
        return lhs;
    }

    fn parsePrimary(self: *WgslProgram) ParseError!u16 {
        const t = self.peek();
        if (t.kind == .lparen) {
            self.pos += 1;
            const ex = try self.parseExpr();
            _ = try self.expect(.rparen);
            return ex;
        }
        if (t.kind == .float_lit) {
            self.pos += 1;
            var txt = self.tokText(t);
            if (txt.len > 0 and txt[txt.len - 1] == 'f') txt = txt[0 .. txt.len - 1];
            const val = std.fmt.parseFloat(f32, txt) catch return error.InvalidNumber;
            return self.addExpr(.{ .float_lit = val });
        }
        if (t.kind == .int_lit) {
            self.pos += 1;
            var txt = self.tokText(t);
            if (txt.len > 0 and (txt[txt.len - 1] == 'u' or txt[txt.len - 1] == 'i')) txt = txt[0 .. txt.len - 1];
            const val = if (txt.len > 2 and txt[0] == '0' and (txt[1] == 'x' or txt[1] == 'X'))
                std.fmt.parseInt(u32, txt[2..], 16) catch return error.InvalidNumber
            else
                std.fmt.parseInt(u32, txt, 10) catch return error.InvalidNumber;
            return self.addExpr(.{ .uint_lit = val });
        }
        if (t.kind == .ident) {
            self.pos += 1;
            const name = self.tokText(t);
            if (std.mem.eql(u8, name, "true")) return self.addExpr(.{ .bool_lit = true });
            if (std.mem.eql(u8, name, "false")) return self.addExpr(.{ .bool_lit = false });

            // Handle generic vector constructors like vec2<f32>(...) / vec4<f32>(...).
            if ((std.mem.eql(u8, name, "vec2") or std.mem.eql(u8, name, "vec3") or std.mem.eql(u8, name, "vec4")) and self.peek().kind == .lt) {
                self.pos += 1;
                while (self.peek().kind != .gt and self.peek().kind != .eof) _ = self.advance();
                _ = try self.expect(.gt);
            }

            if (self.matchKind(.lparen)) {
                var local_args: [8]u16 = undefined;
                var argc: usize = 0;
                while (self.peek().kind != .rparen and self.peek().kind != .eof) {
                    const ae = try self.parseExpr();
                    if (argc >= local_args.len) return error.ArgOverflow;
                    local_args[argc] = ae;
                    argc += 1;
                    _ = self.matchKind(.comma);
                }
                _ = try self.expect(.rparen);
                if (self.arg_len + argc > MAX_ARGS) return error.ArgOverflow;
                const arg_start = self.arg_len;
                for (local_args[0..argc]) |ae| {
                    self.args[self.arg_len] = ae;
                    self.arg_len += 1;
                }
                return self.addExpr(.{ .call = .{ .name = name, .arg_start = arg_start, .arg_count = @intCast(argc) } });
            }
            return self.addExpr(.{ .ident = name });
        }
        return error.UnexpectedToken;
    }

    const Flow = union(enum) {
        none,
        returned: Value,
        discarded,
        brk,
        cont,
    };

    const Env = struct {
        names: [MAX_LOCALS][]const u8 = @splat(""),
        vals: [MAX_LOCALS]Value = @splat(.{ .void = {} }),
        len: usize = 0,

        fn get(self: *const Env, name: []const u8) ?Value {
            var i: usize = self.len;
            while (i > 0) {
                i -= 1;
                if (std.mem.eql(u8, self.names[i], name)) return self.vals[i];
            }
            return null;
        }

        fn getPtr(self: *Env, name: []const u8) ?*Value {
            var i: usize = self.len;
            while (i > 0) {
                i -= 1;
                if (std.mem.eql(u8, self.names[i], name)) return &self.vals[i];
            }
            return null;
        }

        fn push(self: *Env, name: []const u8, val: Value) EvalError!void {
            if (self.len >= MAX_LOCALS) return error.LocalOverflow;
            self.names[self.len] = name;
            self.vals[self.len] = val;
            self.len += 1;
        }
    };

    fn evalFunc(self: *const WgslProgram, func_idx: usize, args: []const Value, ctx: *const EvalContext, call_depth: usize, steps: *u32) EvalError!Flow {
        if (call_depth >= MAX_CALL_DEPTH) return error.CallDepthExceeded;
        const fd = &self.funcs[func_idx];
        var env: Env = .{};
        for (0..fd.param_count) |pi| {
            try env.push(fd.params[pi], if (pi < args.len) args[pi] else .{ .void = {} });
        }
        return self.evalBlock(fd.body_start, fd.body_len, &env, ctx, call_depth, 0, steps) catch |err| switch (err) {
            error.FragmentDiscarded => if (call_depth == 0) .discarded else error.FragmentDiscarded,
            else => err,
        };
    }

    fn evalBlock(self: *const WgslProgram, start: u16, len: u16, env: *Env, ctx: *const EvalContext, call_depth: usize, block_depth: usize, steps: *u32) EvalError!Flow {
        if (block_depth >= MAX_NESTING_DEPTH) return error.NestingTooDeep;
        const saved_len = env.len;
        defer env.len = saved_len;
        var i: u16 = 0;
        while (i < len) : (i += 1) {
            if (steps.* == 0) return error.StepLimitExceeded;
            steps.* -= 1;
            const fl = try self.evalStmt(self.stmt_list[start + i], env, ctx, call_depth, block_depth + 1, steps);
            if (fl != .none) return fl;
        }
        return .none;
    }

    fn evalStmt(self: *const WgslProgram, stmt_idx: u16, env: *Env, ctx: *const EvalContext, call_depth: usize, block_depth: usize, steps: *u32) EvalError!Flow {
        if (block_depth >= MAX_NESTING_DEPTH) return error.NestingTooDeep;
        switch (self.stmts[stmt_idx]) {
            .var_decl => |vd| {
                const val: Value = if (vd.init_expr) |ie|
                    try self.evalExpr(ie, env, ctx, call_depth, 0, steps)
                else if (vd.is_vs_out)
                    .{ .vs_out = .{} }
                else
                    .{ .f32 = 0.0 };
                try env.push(vd.name, val);
                return .none;
            },
            .assign => |as| {
                const rhs = try self.evalExpr(as.expr, env, ctx, call_depth, 0, steps);
                const ptr = env.getPtr(as.target) orelse return error.UnknownIdentifier;
                if (as.field) |fld| {
                    if (ptr.* == .vs_out) {
                        if (std.mem.eql(u8, fld, "clip_pos")) {
                            if (rhs != .vec4) return error.TypeMismatch;
                            ptr.vs_out.clip_pos = rhs.vec4;
                        } else if (std.mem.eql(u8, fld, "pixel_pos")) {
                            if (rhs != .vec2) return error.TypeMismatch;
                            ptr.vs_out.pixel_pos = rhs.vec2;
                        } else if (std.mem.eql(u8, fld, "inst_idx")) {
                            ptr.vs_out.inst_idx = try rhs.asU32();
                        } else return error.InvalidMember;
                        return .none;
                    }
                    return error.InvalidMember;
                }
                switch (as.op) {
                    .set => ptr.* = rhs,
                    .add => ptr.* = try evalBinaryVal(.add, ptr.*, rhs),
                    .sub => ptr.* = try evalBinaryVal(.sub, ptr.*, rhs),
                }
                return .none;
            },
            .if_stmt => |ifs| {
                const cval = try (try self.evalExpr(ifs.cond, env, ctx, call_depth, 0, steps)).asBool();
                if (cval) {
                    return self.evalBlock(ifs.then_start, ifs.then_len, env, ctx, call_depth, block_depth + 1, steps);
                } else if (ifs.else_len > 0) {
                    return self.evalBlock(ifs.else_start, ifs.else_len, env, ctx, call_depth, block_depth + 1, steps);
                }
                return .none;
            },
            .for_stmt => |fs| {
                const saved_len = env.len;
                defer env.len = saved_len;
                _ = try self.evalStmt(fs.init_stmt, env, ctx, call_depth, block_depth + 1, steps);
                while (true) {
                    if (steps.* == 0) return error.StepLimitExceeded;
                    steps.* -= 1;
                    const cond = try (try self.evalExpr(fs.cond, env, ctx, call_depth, 0, steps)).asBool();
                    if (!cond) break;
                    const fl = try self.evalBlock(fs.body_start, fs.body_len, env, ctx, call_depth, block_depth + 1, steps);
                    switch (fl) {
                        .none, .cont => {},
                        .brk => break,
                        .returned, .discarded => return fl,
                    }
                    _ = try self.evalStmt(fs.step_stmt, env, ctx, call_depth, block_depth + 1, steps);
                }
                return .none;
            },
            .ret => |rv| {
                const val: Value = if (rv) |e| try self.evalExpr(e, env, ctx, call_depth, 0, steps) else .{ .void = {} };
                return .{ .returned = val };
            },
            .discard => return .discarded,
            .brk => return .brk,
            .cont => return .cont,
        }
    }

    fn evalExpr(self: *const WgslProgram, expr_idx: u16, env: *Env, ctx: *const EvalContext, call_depth: usize, expr_depth: usize, steps: *u32) EvalError!Value {
        if (expr_depth >= MAX_NESTING_DEPTH) return error.NestingTooDeep;
        const next_depth = expr_depth + 1;
        switch (self.exprs[expr_idx]) {
            .float_lit => |f| return .{ .f32 = f },
            .uint_lit => |u| return .{ .u32 = u },
            .bool_lit => |b| return .{ .bool = b },
            .ident => |name| {
                if (env.get(name)) |v| return v;
                for (self.consts[0..self.const_len]) |cd| {
                    if (std.mem.eql(u8, cd.name, name)) return cd.val;
                }
                if (std.mem.eql(u8, name, "viewport")) return .{ .viewport_ref = {} };
                if (std.mem.eql(u8, name, "glyph_atlas")) return .{ .tex_glyph = {} };
                if (std.mem.eql(u8, name, "image_atlas")) return .{ .tex_image = {} };
                if (std.mem.eql(u8, name, "glyph_sampler")) return .{ .sampler_ref = {} };
                return error.UnknownIdentifier;
            },
            .unary => |u| {
                const v = try self.evalExpr(u.expr, env, ctx, call_depth, next_depth, steps);
                return switch (u.op) {
                    .neg => switch (v) {
                        .f32 => |f| .{ .f32 = -f },
                        .vec2 => |a| .{ .vec2 = .{ -a[0], -a[1] } },
                        .vec3 => |a| .{ .vec3 = .{ -a[0], -a[1], -a[2] } },
                        .vec4 => |a| .{ .vec4 = .{ -a[0], -a[1], -a[2], -a[3] } },
                        else => error.TypeMismatch,
                    },
                    .not => .{ .bool = !(try v.asBool()) },
                };
            },
            .binary => |b| {
                if (b.op == .log_and) {
                    const lv = try (try self.evalExpr(b.lhs, env, ctx, call_depth, next_depth, steps)).asBool();
                    if (!lv) return .{ .bool = false };
                    return .{ .bool = try (try self.evalExpr(b.rhs, env, ctx, call_depth, next_depth, steps)).asBool() };
                }
                if (b.op == .log_or) {
                    const lv = try (try self.evalExpr(b.lhs, env, ctx, call_depth, next_depth, steps)).asBool();
                    if (lv) return .{ .bool = true };
                    return .{ .bool = try (try self.evalExpr(b.rhs, env, ctx, call_depth, next_depth, steps)).asBool() };
                }
                const lv = try self.evalExpr(b.lhs, env, ctx, call_depth, next_depth, steps);
                const rv = try self.evalExpr(b.rhs, env, ctx, call_depth, next_depth, steps);
                return evalBinaryVal(b.op, lv, rv);
            },
            .index => |ix| {
                const idx_val = try (try self.evalExpr(ix.idx, env, ctx, call_depth, next_depth, steps)).asU32();
                if (self.exprs[ix.obj] == .ident and std.mem.eql(u8, self.exprs[ix.obj].ident, "instances")) {
                    if (idx_val >= ctx.instances.len) return error.InvalidIndex;
                    return .{ .inst_ref = idx_val };
                }
                return error.InvalidIndex;
            },
            .member => |m| {
                const ov = try self.evalExpr(m.obj, env, ctx, call_depth, next_depth, steps);
                return evalMemberVal(ov, m.field, ctx);
            },
            .call => |c| {
                var argv: [8]Value = undefined;
                for (0..c.arg_count) |ai| {
                    argv[ai] = try self.evalExpr(self.args[c.arg_start + ai], env, ctx, call_depth, next_depth, steps);
                }
                const sl = argv[0..c.arg_count];
                if (try evalBuiltin(c.name, sl, ctx)) |res| return res;
                for (self.funcs[0..self.func_len], 0..) |fd, fi| {
                    if (std.mem.eql(u8, fd.name, c.name)) {
                        const fl = try self.evalFunc(fi, sl, ctx, call_depth + 1, steps);
                        return switch (fl) {
                            .returned => |v| v,
                            .none => .{ .void = {} },
                            .discarded => error.FragmentDiscarded,
                            else => error.InvalidCall,
                        };
                    }
                }
                return error.InvalidCall;
            },
        }
    }

    /// Evaluates `vs_main` and `fs_main` from the parsed WGSL program across all instances
    /// and composites them into `fb` (straight RGBA8). Normal instances use Porter-Duff
    /// `SRC_ALPHA, ONE_MINUS_SRC_ALPHA`; `Kind.image` instances with `FLAG_BLEND_MULTIPLY`
    /// output premultiplied RGB and run the exact two-pass 8-bit UNORM GPU multiply blend.
    pub fn rasterize(
        self: *const WgslProgram,
        fb: *cpu_raster.Framebuffer,
        instances: []const instance.Instance,
        clear_color: theme.Color,
        glyph_atlas: ?*const atlas_mod.GlyphAtlas,
        image_atlas: ?*const image_atlas_mod.ImageAtlas,
    ) EvalError!void {
        return self.rasterizeWithTarget(false, fb, instances, clear_color, glyph_atlas, image_atlas);
    }

    /// Same as `rasterize`, but keeps `fb` in premultiplied 8-bit UNORM throughout the frame
    /// to match hardware GPU render targets (`RGBA8Unorm`/`BGRA8Unorm`) end-to-end.
    pub fn rasterizePremulUnorm8(
        self: *const WgslProgram,
        fb: *cpu_raster.Framebuffer,
        instances: []const instance.Instance,
        clear_color: theme.Color,
        glyph_atlas: ?*const atlas_mod.GlyphAtlas,
        image_atlas: ?*const image_atlas_mod.ImageAtlas,
    ) EvalError!void {
        return self.rasterizeWithTarget(true, fb, instances, clear_color, glyph_atlas, image_atlas);
    }

    fn rasterizeWithTarget(
        self: *const WgslProgram,
        comptime premul_target: bool,
        fb: *cpu_raster.Framebuffer,
        instances: []const instance.Instance,
        clear_color: theme.Color,
        glyph_atlas: ?*const atlas_mod.GlyphAtlas,
        image_atlas: ?*const image_atlas_mod.ImageAtlas,
    ) EvalError!void {
        if (premul_target) {
            const ca = safeClampF32(clear_color[3], 0.0, 1.0);
            const px: [4]u8 = .{
                unorm8ToU8(safeClampF32(clear_color[0], 0.0, 1.0) * ca),
                unorm8ToU8(safeClampF32(clear_color[1], 0.0, 1.0) * ca),
                unorm8ToU8(safeClampF32(clear_color[2], 0.0, 1.0) * ca),
                unorm8ToU8(ca),
            };
            var off: usize = 0;
            while (off + 4 <= fb.pixels.len) : (off += 4) {
                fb.pixels[off..][0..4].* = px;
            }
        } else {
            fb.clear(clear_color);
        }
        const vs_i = self.vs_idx orelse return error.InvalidCall;
        const fs_i = self.fs_idx orelse return error.InvalidCall;

        const ctx: EvalContext = .{
            .viewport_w = @floatFromInt(fb.width),
            .viewport_h = @floatFromInt(fb.height),
            .atlas_w = @floatFromInt(atlas_mod.ATLAS_W),
            .atlas_h = @floatFromInt(atlas_mod.ATLAS_H),
            .instances = instances,
            .glyph_atlas = glyph_atlas,
            .image_atlas = image_atlas,
        };

        const fb_w_f: f32 = @floatFromInt(fb.width);
        const fb_h_f: f32 = @floatFromInt(fb.height);

        const vs_fd = &self.funcs[vs_i];
        for (instances, 0..) |inst_rec, iid_usize| {
            // GPU-only Bezier glyph outlines rely on band/curve storage buffers not present in CPU parity.
            if (inst_rec.kind == @backingInt(instance.Kind.bezier_glyph)) return error.InvalidCall;
            const iid: u32 = @intCast(iid_usize);
            var min_x: f32 = fb_w_f;
            var min_y: f32 = fb_h_f;
            var max_x: f32 = 0.0;
            var max_y: f32 = 0.0;

            var quad_inst_idx: ?u32 = null;
            var quad_w: ?f32 = null;
            var clipped_out = false;
            var vid: u32 = 0;
            while (vid < 4) : (vid += 1) {
                var steps: u32 = 4096;
                const arg0: Value = if (vs_fd.param_builtins[0] == .instance_index) .{ .u32 = iid } else .{ .u32 = vid };
                const arg1: Value = if (vs_fd.param_builtins[1] == .vertex_index) .{ .u32 = vid } else .{ .u32 = iid };
                const fl = try self.evalFunc(vs_i, &.{ arg0, arg1 }, &ctx, 0, &steps);
                const vs_out = switch (fl) {
                    .returned => |v| switch (v) {
                        .vs_out => |vo| vo,
                        else => return error.TypeMismatch,
                    },
                    else => return error.InvalidCall,
                };
                if (quad_inst_idx) |prev| {
                    if (prev != vs_out.inst_idx) return error.TypeMismatch;
                } else {
                    quad_inst_idx = vs_out.inst_idx;
                }
                const cw = vs_out.clip_pos[3];
                if (!std.math.isFinite(cw) or cw <= 0.0) {
                    clipped_out = true;
                    break;
                }
                if (quad_w) |qw| {
                    if (@abs(cw - qw) > 1e-5) return error.TypeMismatch;
                } else {
                    quad_w = cw;
                }
                const ndc_x = vs_out.clip_pos[0] / cw;
                const ndc_y = vs_out.clip_pos[1] / cw;
                const vx = (ndc_x * 0.5 + 0.5) * fb_w_f;
                const vy = (0.5 - ndc_y * 0.5) * fb_h_f;
                if (!std.math.isFinite(vs_out.pixel_pos[0]) or !std.math.isFinite(vs_out.pixel_pos[1]) or
                    @abs(vs_out.pixel_pos[0] - vx) > 1e-2 or @abs(vs_out.pixel_pos[1] - vy) > 1e-2)
                {
                    return error.TypeMismatch;
                }
                min_x = @min(min_x, vx);
                min_y = @min(min_y, vy);
                max_x = @max(max_x, vx);
                max_y = @max(max_y, vy);
            }
            if (clipped_out) continue;

            min_x = std.math.clamp(min_x, 0.0, fb_w_f);
            min_y = std.math.clamp(min_y, 0.0, fb_h_f);
            max_x = std.math.clamp(max_x, 0.0, fb_w_f);
            max_y = std.math.clamp(max_y, 0.0, fb_h_f);
            if (max_x <= min_x or max_y <= min_y) continue;

            const x0: u32 = @intFromFloat(@floor(min_x));
            const y0: u32 = @intFromFloat(@floor(min_y));
            const x1: u32 = @intFromFloat(@ceil(max_x));
            const y1: u32 = @intFromFloat(@ceil(max_y));
            const fs_inst_idx = quad_inst_idx orelse iid;
            const is_mul_img = inst_rec.kind == @backingInt(instance.Kind.image) and inst_rec.multiplyBlendEnabled();

            var py: u32 = y0;
            while (py < y1) : (py += 1) {
                const sy: f32 = @as(f32, @floatFromInt(py)) + 0.5;
                if (sy < min_y or sy > max_y) continue;
                const row_off: usize = @as(usize, py) * @as(usize, fb.width) * 4;
                var px: u32 = x0;
                while (px < x1) : (px += 1) {
                    const sx: f32 = @as(f32, @floatFromInt(px)) + 0.5;
                    if (sx < min_x or sx > max_x) continue;
                    var steps: u32 = 4096;
                    const fl = try self.evalFunc(fs_i, &.{.{ .vs_out = .{
                        .pixel_pos = .{ sx, sy },
                        .inst_idx = fs_inst_idx,
                    } }}, &ctx, 0, &steps);
                    switch (fl) {
                        .discarded => continue,
                        .returned => |val| {
                            if (val != .vec4) return error.TypeMismatch;
                            const src = val.vec4;
                            const sa = safeClampF32(src[3], 0.0, 1.0);
                            if (sa <= 0.0001) continue;
                            const off = row_off + @as(usize, px) * 4;
                            const dr = @as(f32, @floatFromInt(fb.pixels[off + 0])) / 255.0;
                            const dg = @as(f32, @floatFromInt(fb.pixels[off + 1])) / 255.0;
                            const db = @as(f32, @floatFromInt(fb.pixels[off + 2])) / 255.0;
                            const da = @as(f32, @floatFromInt(fb.pixels[off + 3])) / 255.0;
                            const inv_sa = 1.0 - sa;
                            if (premul_target) {
                                if (is_mul_img) {
                                    const sp_r = safeClampF32(src[0], 0.0, 1.0);
                                    const sp_g = safeClampF32(src[1], 0.0, 1.0);
                                    const sp_b = safeClampF32(src[2], 0.0, 1.0);
                                    // Pass 1: RGB (DST_COLOR, ONE_MINUS_SRC_ALPHA), A (ZERO, ONE).
                                    const p1_r = quantizeUnorm8(sp_r * dr + dr * inv_sa);
                                    const p1_g = quantizeUnorm8(sp_g * dg + dg * inv_sa);
                                    const p1_b = quantizeUnorm8(sp_b * db + db * inv_sa);
                                    // Pass 2: RGB (ONE_MINUS_DST_ALPHA, ONE), A (ONE, ONE_MINUS_SRC_ALPHA).
                                    const inv_da = 1.0 - da;
                                    fb.pixels[off + 0] = unorm8ToU8(sp_r * inv_da + p1_r);
                                    fb.pixels[off + 1] = unorm8ToU8(sp_g * inv_da + p1_g);
                                    fb.pixels[off + 2] = unorm8ToU8(sp_b * inv_da + p1_b);
                                    fb.pixels[off + 3] = unorm8ToU8(sa + da * inv_sa);
                                } else {
                                    fb.pixels[off + 0] = unorm8ToU8(src[0] * sa + dr * inv_sa);
                                    fb.pixels[off + 1] = unorm8ToU8(src[1] * sa + dg * inv_sa);
                                    fb.pixels[off + 2] = unorm8ToU8(src[2] * sa + db * inv_sa);
                                    fb.pixels[off + 3] = unorm8ToU8(sa + da * inv_sa);
                                }
                            } else if (is_mul_img) {
                                const sp_r = safeClampF32(src[0], 0.0, 1.0);
                                const sp_g = safeClampF32(src[1], 0.0, 1.0);
                                const sp_b = safeClampF32(src[2], 0.0, 1.0);
                                const dp_r = quantizeUnorm8(dr * da);
                                const dp_g = quantizeUnorm8(dg * da);
                                const dp_b = quantizeUnorm8(db * da);
                                // Pass 1: RGB (DST_COLOR, ONE_MINUS_SRC_ALPHA), A (ZERO, ONE).
                                const p1_r = quantizeUnorm8(sp_r * dp_r + dp_r * inv_sa);
                                const p1_g = quantizeUnorm8(sp_g * dp_g + dp_g * inv_sa);
                                const p1_b = quantizeUnorm8(sp_b * dp_b + dp_b * inv_sa);
                                // Pass 2: RGB (ONE_MINUS_DST_ALPHA, ONE), A (ONE, ONE_MINUS_SRC_ALPHA).
                                const inv_da = 1.0 - da;
                                const p2_r = quantizeUnorm8(sp_r * inv_da + p1_r);
                                const p2_g = quantizeUnorm8(sp_g * inv_da + p1_g);
                                const p2_b = quantizeUnorm8(sp_b * inv_da + p1_b);
                                const p2_a = quantizeUnorm8(sa + da * inv_sa);
                                if (p2_a <= 0.0001) continue;
                                fb.pixels[off + 0] = unorm8ToU8(p2_r / p2_a);
                                fb.pixels[off + 1] = unorm8ToU8(p2_g / p2_a);
                                fb.pixels[off + 2] = unorm8ToU8(p2_b / p2_a);
                                fb.pixels[off + 3] = unorm8ToU8(p2_a);
                            } else {
                                const out_a = sa + da * inv_sa;
                                if (out_a <= 0.0001) continue;
                                const out_r = (src[0] * sa + dr * da * inv_sa) / out_a;
                                const out_g = (src[1] * sa + dg * da * inv_sa) / out_a;
                                const out_b = (src[2] * sa + db * da * inv_sa) / out_a;
                                fb.pixels[off + 0] = unorm8ToU8(out_r);
                                fb.pixels[off + 1] = unorm8ToU8(out_g);
                                fb.pixels[off + 2] = unorm8ToU8(out_b);
                                fb.pixels[off + 3] = unorm8ToU8(out_a);
                            }
                        },
                        else => return error.InvalidCall,
                    }
                }
            }
        }
    }
};

fn evalMemberVal(ov: Value, field: []const u8, ctx: *const EvalContext) EvalError!Value {
    switch (ov) {
        .viewport_ref => {
            if (std.mem.eql(u8, field, "size")) return .{ .vec2 = .{ ctx.viewport_w, ctx.viewport_h } };
            if (std.mem.eql(u8, field, "atlas_size")) return .{ .vec2 = .{ ctx.atlas_w, ctx.atlas_h } };
            return error.InvalidMember;
        },
        .vs_out => |v| {
            if (std.mem.eql(u8, field, "clip_pos")) return .{ .vec4 = v.clip_pos };
            if (std.mem.eql(u8, field, "pixel_pos")) return .{ .vec2 = v.pixel_pos };
            if (std.mem.eql(u8, field, "inst_idx")) return .{ .u32 = v.inst_idx };
            return error.InvalidMember;
        },
        .inst_ref => |idx| {
            const inst = &ctx.instances[idx];
            if (std.mem.eql(u8, field, "rect")) return .{ .vec4 = inst.rect };
            if (std.mem.eql(u8, field, "radii")) return .{ .vec4 = inst.radii };
            if (std.mem.eql(u8, field, "fill_rgba")) return .{ .vec4 = inst.fill_rgba };
            if (std.mem.eql(u8, field, "border_rgba")) return .{ .vec4 = inst.border_rgba };
            if (std.mem.eql(u8, field, "shadow_rgba")) return .{ .vec4 = inst.shadow_rgba };
            if (std.mem.eql(u8, field, "clip_rect")) return .{ .vec4 = inst.clip_rect };
            if (std.mem.eql(u8, field, "border_width")) return .{ .f32 = inst.border_width };
            if (std.mem.eql(u8, field, "shadow_blur")) return .{ .f32 = inst.shadow_blur };
            if (std.mem.eql(u8, field, "shadow_offset_x")) return .{ .f32 = inst.shadow_offset_x };
            if (std.mem.eql(u8, field, "shadow_offset_y")) return .{ .f32 = inst.shadow_offset_y };
            if (std.mem.eql(u8, field, "kind")) return .{ .u32 = inst.kind };
            if (std.mem.eql(u8, field, "flags")) return .{ .u32 = inst.flags };
            if (std.mem.eql(u8, field, "node_id")) return .{ .u32 = inst.node_id };
            if (std.mem.eql(u8, field, "z_order")) return .{ .u32 = inst.z_order };
            return error.InvalidMember;
        },
        .vec2 => |v| return evalSwizzle(&v, field),
        .vec3 => |v| return evalSwizzle(&v, field),
        .vec4 => |v| return evalSwizzle(&v, field),
        else => return error.InvalidMember,
    }
}

fn compIdx(ch: u8) ?usize {
    return switch (ch) {
        'x', 'r' => 0,
        'y', 'g' => 1,
        'z', 'b' => 2,
        'w', 'a' => 3,
        else => null,
    };
}

fn evalSwizzle(v: []const f32, field: []const u8) EvalError!Value {
    if (field.len == 1) {
        const ci = compIdx(field[0]) orelse return error.InvalidMember;
        if (ci >= v.len) return error.InvalidMember;
        return .{ .f32 = v[ci] };
    }
    if (field.len == 2) {
        const c0 = compIdx(field[0]) orelse return error.InvalidMember;
        const c1 = compIdx(field[1]) orelse return error.InvalidMember;
        if (c0 >= v.len or c1 >= v.len) return error.InvalidMember;
        return .{ .vec2 = .{ v[c0], v[c1] } };
    }
    if (field.len == 3) {
        const c0 = compIdx(field[0]) orelse return error.InvalidMember;
        const c1 = compIdx(field[1]) orelse return error.InvalidMember;
        const c2 = compIdx(field[2]) orelse return error.InvalidMember;
        if (c0 >= v.len or c1 >= v.len or c2 >= v.len) return error.InvalidMember;
        return .{ .vec3 = .{ v[c0], v[c1], v[c2] } };
    }
    if (field.len == 4) {
        const c0 = compIdx(field[0]) orelse return error.InvalidMember;
        const c1 = compIdx(field[1]) orelse return error.InvalidMember;
        const c2 = compIdx(field[2]) orelse return error.InvalidMember;
        const c3 = compIdx(field[3]) orelse return error.InvalidMember;
        if (c0 >= v.len or c1 >= v.len or c2 >= v.len or c3 >= v.len) return error.InvalidMember;
        return .{ .vec4 = .{ v[c0], v[c1], v[c2], v[c3] } };
    }
    return error.InvalidMember;
}

fn applyScalarOp(op: BinOp, a: f32, b: f32) f32 {
    return switch (op) {
        .add => a + b,
        .sub => a - b,
        .mul => a * b,
        .div => a / b,
        else => unreachable,
    };
}

fn evalBinaryVal(op: BinOp, lv: Value, rv: Value) EvalError!Value {
    switch (op) {
        .bit_and => return .{ .u32 = (try lv.asU32()) & (try rv.asU32()) },
        .bit_or => return .{ .u32 = (try lv.asU32()) | (try rv.asU32()) },
        .shr => return .{ .u32 = (try lv.asU32()) >> @intCast((try rv.asU32()) & 31) },
        .eq, .neq, .lt, .lte, .gt, .gte => {
            if (lv == .u32 and rv == .u32) {
                const a = lv.u32;
                const b = rv.u32;
                return .{ .bool = switch (op) {
                    .eq => a == b,
                    .neq => a != b,
                    .lt => a < b,
                    .lte => a <= b,
                    .gt => a > b,
                    .gte => a >= b,
                    else => unreachable,
                } };
            }
            const a = try lv.asF32();
            const b = try rv.asF32();
            return .{ .bool = switch (op) {
                .eq => a == b,
                .neq => a != b,
                .lt => a < b,
                .lte => a <= b,
                .gt => a > b,
                .gte => a >= b,
                else => unreachable,
            } };
        },
        .add, .sub, .mul, .div => {
            if (lv == .u32 and rv == .u32) {
                return .{ .u32 = switch (op) {
                    .add => lv.u32 +% rv.u32,
                    .sub => lv.u32 -% rv.u32,
                    .mul => lv.u32 *% rv.u32,
                    .div => if (rv.u32 != 0) lv.u32 / rv.u32 else 0,
                    else => unreachable,
                } };
            }
            if (lv == .f32 and rv == .f32) return .{ .f32 = applyScalarOp(op, lv.f32, rv.f32) };
            if (lv == .vec2 and rv == .vec2) return .{ .vec2 = .{ applyScalarOp(op, lv.vec2[0], rv.vec2[0]), applyScalarOp(op, lv.vec2[1], rv.vec2[1]) } };
            if (lv == .vec2 and rv == .f32) return .{ .vec2 = .{ applyScalarOp(op, lv.vec2[0], rv.f32), applyScalarOp(op, lv.vec2[1], rv.f32) } };
            if (lv == .f32 and rv == .vec2) return .{ .vec2 = .{ applyScalarOp(op, lv.f32, rv.vec2[0]), applyScalarOp(op, lv.f32, rv.vec2[1]) } };
            if (lv == .vec3 and rv == .vec3) return .{ .vec3 = .{ applyScalarOp(op, lv.vec3[0], rv.vec3[0]), applyScalarOp(op, lv.vec3[1], rv.vec3[1]), applyScalarOp(op, lv.vec3[2], rv.vec3[2]) } };
            if (lv == .vec3 and rv == .f32) return .{ .vec3 = .{ applyScalarOp(op, lv.vec3[0], rv.f32), applyScalarOp(op, lv.vec3[1], rv.f32), applyScalarOp(op, lv.vec3[2], rv.f32) } };
            if (lv == .f32 and rv == .vec3) return .{ .vec3 = .{ applyScalarOp(op, lv.f32, rv.vec3[0]), applyScalarOp(op, lv.f32, rv.vec3[1]), applyScalarOp(op, lv.f32, rv.vec3[2]) } };
            if (lv == .vec4 and rv == .vec4) return .{ .vec4 = .{ applyScalarOp(op, lv.vec4[0], rv.vec4[0]), applyScalarOp(op, lv.vec4[1], rv.vec4[1]), applyScalarOp(op, lv.vec4[2], rv.vec4[2]), applyScalarOp(op, lv.vec4[3], rv.vec4[3]) } };
            if (lv == .vec4 and rv == .f32) return .{ .vec4 = .{ applyScalarOp(op, lv.vec4[0], rv.f32), applyScalarOp(op, lv.vec4[1], rv.f32), applyScalarOp(op, lv.vec4[2], rv.f32), applyScalarOp(op, lv.vec4[3], rv.f32) } };
            return error.TypeMismatch;
        },
        else => return error.TypeMismatch,
    }
}

fn evalBuiltin(name: []const u8, args: []const Value, ctx: *const EvalContext) EvalError!?Value {
    if (std.mem.eql(u8, name, "f32")) {
        if (args.len != 1) return error.InvalidCall;
        return .{ .f32 = try args[0].asF32() };
    }
    if (std.mem.eql(u8, name, "u32")) {
        if (args.len != 1) return error.InvalidCall;
        return .{ .u32 = try args[0].asU32() };
    }
    if (std.mem.eql(u8, name, "vec2")) {
        if (args.len == 1) {
            if (args[0] == .vec2) return args[0];
            const f = try args[0].asF32();
            return .{ .vec2 = .{ f, f } };
        }
        if (args.len != 2) return error.InvalidCall;
        return .{ .vec2 = .{ try args[0].asF32(), try args[1].asF32() } };
    }
    if (std.mem.eql(u8, name, "vec3")) {
        if (args.len == 0) return .{ .vec3 = .{ 0.0, 0.0, 0.0 } };
        if (args.len == 1) {
            if (args[0] == .vec3) return args[0];
            const f = try args[0].asF32();
            return .{ .vec3 = .{ f, f, f } };
        }
        var out: [3]f32 = .{ 0, 0, 0 };
        var pos: usize = 0;
        for (args) |a| {
            switch (a) {
                .f32, .u32, .bool => {
                    if (pos + 1 > 3) return error.InvalidCall;
                    out[pos] = try a.asF32();
                    pos += 1;
                },
                .vec2 => |v| {
                    if (pos + 2 > 3) return error.InvalidCall;
                    out[pos] = v[0];
                    out[pos + 1] = v[1];
                    pos += 2;
                },
                else => return error.TypeMismatch,
            }
        }
        if (pos != 3) return error.InvalidCall;
        return .{ .vec3 = out };
    }
    if (std.mem.eql(u8, name, "vec4")) {
        if (args.len == 0) return .{ .vec4 = .{ 0.0, 0.0, 0.0, 0.0 } };
        if (args.len == 1) {
            if (args[0] == .vec4) return args[0];
            const f = try args[0].asF32();
            return .{ .vec4 = .{ f, f, f, f } };
        }
        var out: [4]f32 = .{ 0, 0, 0, 0 };
        var pos: usize = 0;
        for (args) |a| {
            switch (a) {
                .f32, .u32, .bool => {
                    if (pos + 1 > 4) return error.InvalidCall;
                    out[pos] = try a.asF32();
                    pos += 1;
                },
                .vec2 => |v| {
                    if (pos + 2 > 4) return error.InvalidCall;
                    out[pos] = v[0];
                    out[pos + 1] = v[1];
                    pos += 2;
                },
                .vec3 => |v| {
                    if (pos + 3 > 4) return error.InvalidCall;
                    out[pos] = v[0];
                    out[pos + 1] = v[1];
                    out[pos + 2] = v[2];
                    pos += 3;
                },
                else => return error.TypeMismatch,
            }
        }
        if (pos != 4) return error.InvalidCall;
        return .{ .vec4 = out };
    }
    if (std.mem.eql(u8, name, "select")) {
        if (args.len != 3) return error.InvalidCall;
        const cond = try args[2].asBool();
        return if (cond) args[1] else args[0];
    }
    if (std.mem.eql(u8, name, "abs")) {
        if (args.len != 1) return error.InvalidCall;
        return switch (args[0]) {
            .f32 => |f| .{ .f32 = @abs(f) },
            .vec2 => |v| .{ .vec2 = .{ @abs(v[0]), @abs(v[1]) } },
            else => error.TypeMismatch,
        };
    }
    if (std.mem.eql(u8, name, "min")) {
        if (args.len != 2) return error.InvalidCall;
        if (args[0] == .u32 and args[1] == .u32) return .{ .u32 = @min(args[0].u32, args[1].u32) };
        if (args[0] == .f32 and args[1] == .f32) return .{ .f32 = @min(args[0].f32, args[1].f32) };
        if (args[0] == .vec2 and args[1] == .vec2) return .{ .vec2 = .{ @min(args[0].vec2[0], args[1].vec2[0]), @min(args[0].vec2[1], args[1].vec2[1]) } };
        if (args[0] == .vec4 and args[1] == .vec4) return .{ .vec4 = .{ @min(args[0].vec4[0], args[1].vec4[0]), @min(args[0].vec4[1], args[1].vec4[1]), @min(args[0].vec4[2], args[1].vec4[2]), @min(args[0].vec4[3], args[1].vec4[3]) } };
        return error.TypeMismatch;
    }
    if (std.mem.eql(u8, name, "max")) {
        if (args.len != 2) return error.InvalidCall;
        if (args[0] == .u32 and args[1] == .u32) return .{ .u32 = @max(args[0].u32, args[1].u32) };
        if (args[0] == .f32 and args[1] == .f32) return .{ .f32 = @max(args[0].f32, args[1].f32) };
        if (args[0] == .vec2 and args[1] == .vec2) return .{ .vec2 = .{ @max(args[0].vec2[0], args[1].vec2[0]), @max(args[0].vec2[1], args[1].vec2[1]) } };
        if (args[0] == .vec4 and args[1] == .vec4) return .{ .vec4 = .{ @max(args[0].vec4[0], args[1].vec4[0]), @max(args[0].vec4[1], args[1].vec4[1]), @max(args[0].vec4[2], args[1].vec4[2]), @max(args[0].vec4[3], args[1].vec4[3]) } };
        return error.TypeMismatch;
    }
    if (std.mem.eql(u8, name, "clamp")) {
        if (args.len != 3) return error.InvalidCall;
        if (args[0] == .f32) return .{ .f32 = safeClampF32(args[0].f32, try args[1].asF32(), try args[2].asF32()) };
        if (args[0] == .vec2 and args[1] == .vec2 and args[2] == .vec2) return .{ .vec2 = .{
            safeClampF32(args[0].vec2[0], args[1].vec2[0], args[2].vec2[0]),
            safeClampF32(args[0].vec2[1], args[1].vec2[1], args[2].vec2[1]),
        } };
        if (args[0] == .vec4 and args[1] == .vec4 and args[2] == .vec4) return .{ .vec4 = .{
            safeClampF32(args[0].vec4[0], args[1].vec4[0], args[2].vec4[0]),
            safeClampF32(args[0].vec4[1], args[1].vec4[1], args[2].vec4[1]),
            safeClampF32(args[0].vec4[2], args[1].vec4[2], args[2].vec4[2]),
            safeClampF32(args[0].vec4[3], args[1].vec4[3], args[2].vec4[3]),
        } };
        return error.TypeMismatch;
    }
    if (std.mem.eql(u8, name, "mix")) {
        if (args.len != 3) return error.InvalidCall;
        if (args[0] == .f32 and args[1] == .f32) {
            const t = try args[2].asF32();
            return .{ .f32 = args[0].f32 + (args[1].f32 - args[0].f32) * t };
        }
        if (args[0] == .vec2 and args[1] == .vec2) {
            const t = if (args[2] == .vec2) args[2].vec2 else [2]f32{ try args[2].asF32(), try args[2].asF32() };
            return .{ .vec2 = .{
                args[0].vec2[0] + (args[1].vec2[0] - args[0].vec2[0]) * t[0],
                args[0].vec2[1] + (args[1].vec2[1] - args[0].vec2[1]) * t[1],
            } };
        }
        if (args[0] == .vec4 and args[1] == .vec4) {
            const t = try args[2].asF32();
            return .{ .vec4 = .{
                args[0].vec4[0] + (args[1].vec4[0] - args[0].vec4[0]) * t,
                args[0].vec4[1] + (args[1].vec4[1] - args[0].vec4[1]) * t,
                args[0].vec4[2] + (args[1].vec4[2] - args[0].vec4[2]) * t,
                args[0].vec4[3] + (args[1].vec4[3] - args[0].vec4[3]) * t,
            } };
        }
        return error.TypeMismatch;
    }
    if (std.mem.eql(u8, name, "smoothstep")) {
        if (args.len != 3) return error.InvalidCall;
        const e0 = try args[0].asF32();
        const e1 = try args[1].asF32();
        const x = try args[2].asF32();
        const t = safeClampF32((x - e0) / (e1 - e0), 0.0, 1.0);
        return .{ .f32 = t * t * (3.0 - 2.0 * t) };
    }
    if (std.mem.eql(u8, name, "length")) {
        if (args.len != 1) return error.InvalidCall;
        if (args[0] != .vec2) return error.TypeMismatch;
        const v = args[0].vec2;
        return .{ .f32 = @sqrt(v[0] * v[0] + v[1] * v[1]) };
    }
    if (std.mem.eql(u8, name, "dot")) {
        if (args.len != 2) return error.InvalidCall;
        if (args[0] != .vec2 or args[1] != .vec2) return error.TypeMismatch;
        const a = args[0].vec2;
        const b = args[1].vec2;
        return .{ .f32 = a[0] * b[0] + a[1] * b[1] };
    }
    if (std.mem.eql(u8, name, "sqrt")) {
        if (args.len != 1) return error.InvalidCall;
        return .{ .f32 = @sqrt(try args[0].asF32()) };
    }
    if (std.mem.eql(u8, name, "floor")) {
        if (args.len != 1) return error.InvalidCall;
        return .{ .f32 = @floor(try args[0].asF32()) };
    }
    if (std.mem.eql(u8, name, "cos")) {
        if (args.len != 1) return error.InvalidCall;
        return .{ .f32 = @cos(try args[0].asF32()) };
    }
    if (std.mem.eql(u8, name, "sin")) {
        if (args.len != 1) return error.InvalidCall;
        return .{ .f32 = @sin(try args[0].asF32()) };
    }
    if (std.mem.eql(u8, name, "atan2")) {
        if (args.len != 2) return error.InvalidCall;
        return .{ .f32 = std.math.atan2(try args[0].asF32(), try args[1].asF32()) };
    }
    if (std.mem.eql(u8, name, "textureDimensions")) {
        if (args.len != 1) return error.InvalidCall;
        if (args[0] == .tex_image) {
            return .{ .vec2 = .{ @floatFromInt(image_atlas_mod.IMG_ATLAS_W), @floatFromInt(image_atlas_mod.IMG_ATLAS_H) } };
        }
        return .{ .vec2 = .{ @floatFromInt(atlas_mod.ATLAS_W), @floatFromInt(atlas_mod.ATLAS_H) } };
    }
    if (std.mem.eql(u8, name, "textureSampleLevel")) {
        if (args.len != 4) return error.InvalidCall;
        if (args[1] != .sampler_ref or args[2] != .vec2) return error.TypeMismatch;
        const mip_level = try args[3].asF32();
        if (!std.math.isFinite(mip_level) or @abs(mip_level) > 1e-5) return error.InvalidCall;
        const uv = args[2].vec2;
        if (args[0] == .tex_glyph) {
            if (ctx.glyph_atlas) |ga| {
                const u = std.math.clamp(uv[0], 0.0, 0.999999) * @as(f32, @floatFromInt(atlas_mod.ATLAS_W));
                const v = std.math.clamp(uv[1], 0.0, 0.999999) * @as(f32, @floatFromInt(atlas_mod.ATLAS_H));
                const ax: usize = @min(atlas_mod.ATLAS_W - 1, @as(usize, @intFromFloat(@max(0.0, u))));
                const ay: usize = @min(atlas_mod.ATLAS_H - 1, @as(usize, @intFromFloat(@max(0.0, v))));
                const r = @as(f32, @floatFromInt(ga.pixels[ay * atlas_mod.ATLAS_W + ax])) / 255.0;
                return .{ .vec4 = .{ r, 0.0, 0.0, 1.0 } };
            }
            return .{ .vec4 = .{ 0.0, 0.0, 0.0, 1.0 } };
        }
        if (args[0] == .tex_image) {
            if (!std.math.isFinite(uv[0]) or !std.math.isFinite(uv[1])) return error.InvalidCall;
            if (ctx.image_atlas) |ia| {
                const u = std.math.clamp(uv[0], 0.0, 1.0) * image_atlas_mod.IMG_ATLAS_W;
                const v = std.math.clamp(uv[1], 0.0, 1.0) * image_atlas_mod.IMG_ATLAS_H;
                return .{ .vec4 = ia.linearRow(v).sample(u) };
            }
            return .{ .vec4 = .{ 0.0, 0.0, 0.0, 0.0 } };
        }
        return error.InvalidCall;
    }
    return null;
}

inline fn safeClampF32(x: f32, lo: f32, hi: f32) f32 {
    return @min(@max(x, lo), hi);
}

inline fn unorm8ToU8(v: f32) u8 {
    return @intFromFloat(safeClampF32(v, 0.0, 1.0) * 255.0 + 0.5);
}

inline fn quantizeUnorm8(v: f32) f32 {
    return @as(f32, @floatFromInt(unorm8ToU8(v))) / 255.0;
}

inline fn srgbToLinear(c: f32) f32 {
    const x = safeClampF32(c, 0.0, 1.0);
    if (x <= 0.04045) return x / 12.92;
    return std.math.pow(f32, (x + 0.055) / 1.055, 2.4);
}

inline fn linearToSrgb(c: f32) f32 {
    const x = safeClampF32(c, 0.0, 1.0);
    if (x <= 0.0031308) return x * 12.92;
    return 1.055 * std.math.pow(f32, x, 1.0 / 2.4) - 0.055;
}

test "wgsl_eval rejects unterminated block comment and deep nesting without overflowing stack" {
    const alloc = std.testing.allocator;
    const prog = try alloc.create(WgslProgram);
    defer alloc.destroy(prog);

    try std.testing.expectError(error.UnexpectedToken, prog.parseInto("/* unterminated comment"));

    var deep_buf: [1024]u8 = undefined;
    var pos: usize = 0;
    const prefix = "@vertex fn vs_main(@builtin(vertex_index) v: u32, @builtin(instance_index) i: u32) -> VsOut { var o: VsOut; return o; } @fragment fn fs_main(in: VsOut) -> vec4<f32> { let x = ";
    @memcpy(deep_buf[pos .. pos + prefix.len], prefix);
    pos += prefix.len;
    for (0..80) |_| {
        deep_buf[pos] = '(';
        pos += 1;
    }
    deep_buf[pos] = '1';
    pos += 1;
    for (0..80) |_| {
        deep_buf[pos] = ')';
        pos += 1;
    }
    const suffix = "; return vec4<f32>(0.0, 0.0, 0.0, 1.0); }";
    @memcpy(deep_buf[pos .. pos + suffix.len], suffix);
    pos += suffix.len;

    try std.testing.expectError(error.NestingTooDeep, prog.parseInto(deep_buf[0..pos]));
}

test "image textureSampleLevel filters normalized UVs and clamps at atlas edges" {
    const ia = try std.testing.allocator.create(image_atlas_mod.ImageAtlas);
    defer std.testing.allocator.destroy(ia);
    ia.reset();
    const stride = image_atlas_mod.IMG_ATLAS_W * 4;
    ia.pixels[0..8].* = .{ 255, 0, 0, 0, 0, 255, 0, 0 };
    ia.pixels[stride..][0..8].* = .{ 0, 0, 255, 0, 0, 0, 0, 255 };
    ia.pixels[ia.pixels.len - 4 ..].* = .{ 255, 0, 255, 255 };
    const ctx: EvalContext = .{
        .viewport_w = 16,
        .viewport_h = 16,
        .atlas_w = 16,
        .atlas_h = 16,
        .instances = &.{},
        .image_atlas = ia,
    };
    const cases = [_]struct { uv: [2]f32, expected: [4]f32 }{
        .{ .uv = .{ 0.5 / 512.0, 1.5 / 512.0 }, .expected = .{ 0, 0, 1, 0 } },
        .{ .uv = .{ 0.75 / 512.0, 1.25 / 512.0 }, .expected = .{ 0.1875, 0.0625, 0.5625, 0.1875 } },
        .{ .uv = .{ -1, 1.0 / 512.0 }, .expected = .{ 0.5, 0, 0.5, 0 } },
        .{ .uv = .{ 511.25 / 512.0, 1 }, .expected = .{ 0.75, 0, 0.75, 0.75 } },
        .{ .uv = .{ 1, 2 }, .expected = .{ 1, 0, 1, 1 } },
    };
    var args = [_]Value{ .tex_image, .sampler_ref, undefined, .{ .f32 = 0 } };
    for (cases) |case| {
        args[2] = .{ .vec2 = case.uv };
        const result = (try evalBuiltin("textureSampleLevel", &args, &ctx)).?;
        for (case.expected, result.vec4) |expected, actual| {
            try std.testing.expectApproxEqAbs(expected, actual, 1e-6);
        }
    }
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32) }) |invalid| {
        args[2] = .{ .vec2 = .{ 0, invalid } };
        try std.testing.expectError(error.InvalidCall, evalBuiltin("textureSampleLevel", &args, &ctx));
    }
}

test "wgsl_eval clamp handles inverted and NaN bounds without panicking" {
    const ctx: EvalContext = .{
        .viewport_w = 16.0,
        .viewport_h = 16.0,
        .atlas_w = 16.0,
        .atlas_h = 16.0,
        .instances = &.{},
        .glyph_atlas = null,
        .image_atlas = null,
    };
    const inv = (try evalBuiltin("clamp", &.{ .{ .f32 = 0.5 }, .{ .f32 = 2.0 }, .{ .f32 = 1.0 } }, &ctx)).?;
    try std.testing.expectEqual(@as(f32, 1.0), inv.f32);

    const nan_res = (try evalBuiltin("clamp", &.{ .{ .f32 = std.math.nan(f32) }, .{ .f32 = 0.0 }, .{ .f32 = 1.0 } }, &ctx)).?;
    try std.testing.expect(std.math.isFinite(nan_res.f32));
}

test "wgsl_eval validates struct closure, resource bindings, vertex builtins, vec4 arity, and helper discard" {
    const alloc = std.testing.allocator;
    const prog = try alloc.create(WgslProgram);
    defer alloc.destroy(prog);

    // 1. Unclosed top-level struct
    try std.testing.expectError(error.UnexpectedToken, prog.parseInto("struct Foo { a: f32,"));

    // 2. Duplicate @group(0) @binding(2)
    try std.testing.expectError(
        error.UnexpectedToken,
        prog.parseInto(
            "@group(0) @binding(2) var glyph_atlas: texture_2d<f32>; " ++
                "@group(0) @binding(2) var image_atlas: texture_2d<f32>; " ++
                "@vertex fn vs_main(@builtin(vertex_index) v: u32, @builtin(instance_index) i: u32) -> VsOut { var o: VsOut; return o; } " ++
                "@fragment fn fs_main(in: VsOut) -> vec4<f32> { return vec4<f32>(1.0); }",
        ),
    );

    // 3. Missing vertex @builtin attributes
    try std.testing.expectError(
        error.UnexpectedToken,
        prog.parseInto(
            "@vertex fn vs_main(v: u32, i: u32) -> VsOut { var o: VsOut; return o; } " ++
                "@fragment fn fs_main(in: VsOut) -> vec4<f32> { return vec4<f32>(1.0); }",
        ),
    );

    // 4. Extra vec4 constructor components rejected
    const ctx: EvalContext = .{
        .viewport_w = 8.0,
        .viewport_h = 8.0,
        .atlas_w = 8.0,
        .atlas_h = 8.0,
        .instances = &.{},
    };
    try std.testing.expectError(
        error.InvalidCall,
        evalBuiltin("vec4", &.{ .{ .f32 = 1.0 }, .{ .f32 = 1.0 }, .{ .f32 = 1.0 }, .{ .f32 = 1.0 }, .{ .f32 = 1.0 } }, &ctx),
    );

    // 5. Swapped vertex @builtin order + helper discard propagation
    try prog.parseInto(
        "fn helper_clip(x: f32) -> f32 { if (x < 2.0) { discard; } return 1.0; } " ++
            "@vertex fn vs_main(@builtin(instance_index) iid: u32, @builtin(vertex_index) vid: u32) -> VsOut { " ++
            "var o: VsOut; " ++
            "let cx = select(0.0, 4.0, (vid & 1u) != 0u); " ++
            "let cy = select(0.0, 4.0, (vid & 2u) != 0u); " ++
            "o.pixel_pos = vec2<f32>(cx, cy); " ++
            "o.clip_pos = vec4<f32>((cx / 4.0) * 2.0 - 1.0, 1.0 - (cy / 4.0) * 2.0, 0.0, 1.0); " ++
            "o.inst_idx = iid; " ++
            "return o; } " ++
            "@fragment fn fs_main(in: VsOut) -> vec4<f32> { let a = helper_clip(in.pixel_pos.x); return vec4<f32>(1.0, 0.0, 0.0, a); }",
    );
    var px: [4 * 4 * 4]u8 = @splat(0);
    var fb = cpu_raster.Framebuffer.init(4, 4, &px);
    const inst = instance.Instance{ .kind = @backingInt(instance.Kind.rect), .rect = .{ 0, 0, 4, 4 } };
    try prog.rasterize(&fb, &.{inst}, .{ 0, 0, 0, 1 }, null, null);
    try std.testing.expectEqual(@as(u8, 0), px[0]); // x = 0.5 discarded by helper_clip
    try std.testing.expectEqual(@as(u8, 255), px[2 * 4]); // x = 2.5 rendered by fs_main

    // 6. Bezier glyph instance rejected in CPU parity rasterizer
    const bez_inst = instance.Instance{ .kind = @backingInt(instance.Kind.bezier_glyph), .rect = .{ 0, 0, 4, 4 } };
    try std.testing.expectError(error.InvalidCall, prog.rasterize(&fb, &.{bez_inst}, .{ 0, 0, 0, 1 }, null, null));
}
