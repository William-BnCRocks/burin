//! Compiles the HLSL with d3dcompiler_47 and links the GLSL 330 programs on the
//! installed OpenGL driver. Windows only.

const std = @import("std");
const windows = std.os.windows;
const shader = @import("burin_mesh").shader;

const Blob = extern struct {
    vtable: *const extern struct {
        query_interface: *const anyopaque,
        add_ref: *const anyopaque,
        release: *const fn (*Blob) callconv(.winapi) u32,
        pointer: *const fn (*Blob) callconv(.winapi) [*]const u8,
        size: *const fn (*Blob) callconv(.winapi) usize,
    },

    fn bytes(blob: *Blob) []const u8 {
        return blob.vtable.pointer(blob)[0..blob.vtable.size(blob)];
    }
};

extern "d3dcompiler_47" fn D3DCompile(source: [*]const u8, len: usize, name: ?[*:0]const u8, defines: ?*const anyopaque, include: ?*const anyopaque, entry: [*:0]const u8, target: [*:0]const u8, flags1: u32, flags2: u32, code: *?*Blob, errors: *?*Blob) callconv(.winapi) i32;

const compile_strict = 1 << 11;
const compile_warnings_are_errors = 1 << 18;

test "every HLSL entry point compiles without warnings" {
    for (std.enums.values(shader.Stage)) |stage| {
        const entry = stage.entry() orelse continue;
        var code: ?*Blob = null;
        var errors: ?*Blob = null;
        defer for ([_]?*Blob{ code, errors }) |blob| if (blob) |b| {
            _ = b.vtable.release(b);
        };
        const target = if (stage.isVertex()) "vs_5_0" else "ps_5_0";
        const result = D3DCompile(shader.hlsl.ptr, shader.hlsl.len, "mesh.hlsl", null, null, entry, target, compile_strict | compile_warnings_are_errors, 0, &code, &errors);
        if (errors) |blob| std.debug.print("{s}: {s}\n", .{ entry, blob.bytes() });
        try std.testing.expect(result >= 0 and errors == null);
        try std.testing.expect(code.?.bytes().len > 0);
    }
}

const PixelFormat = extern struct {
    size: u16 = @sizeOf(PixelFormat),
    version: u16 = 1,
    /// Draw to window, support OpenGL.
    flags: u32 = 0x4 | 0x20,
    pixel_type: u8 = 0,
    color_bits: u8 = 32,
    unused: [30]u8 = @splat(0),
};
comptime {
    std.debug.assert(@sizeOf(PixelFormat) == 40);
}

const Handle = ?*anyopaque;
extern "user32" fn CreateWindowExA(ex_style: u32, class: [*:0]const u8, title: [*:0]const u8, style: u32, x: i32, y: i32, w: i32, h: i32, parent: Handle, menu: Handle, instance: Handle, param: Handle) callconv(.winapi) Handle;
extern "user32" fn DestroyWindow(window: Handle) callconv(.winapi) i32;
extern "user32" fn GetDC(window: Handle) callconv(.winapi) Handle;
extern "gdi32" fn ChoosePixelFormat(dc: Handle, format: *const PixelFormat) callconv(.winapi) i32;
extern "gdi32" fn SetPixelFormat(dc: Handle, index: i32, format: *const PixelFormat) callconv(.winapi) i32;
extern "opengl32" fn wglCreateContext(dc: Handle) callconv(.winapi) Handle;
extern "opengl32" fn wglDeleteContext(context: Handle) callconv(.winapi) i32;
extern "opengl32" fn wglMakeCurrent(dc: Handle, context: Handle) callconv(.winapi) i32;
extern "opengl32" fn wglGetProcAddress(name: [*:0]const u8) callconv(.winapi) Handle;
extern "opengl32" fn glGetString(name: u32) callconv(.winapi) ?[*:0]const u8;

fn load(comptime T: type, name: [*:0]const u8) !*const T {
    return @ptrCast(wglGetProcAddress(name) orelse return error.MissingOpenGlFunction);
}

const Gl = struct {
    createShader: *const fn (u32) callconv(.winapi) u32,
    shaderSource: *const fn (u32, i32, *const [*:0]const u8, ?*const i32) callconv(.winapi) void,
    compileShader: *const fn (u32) callconv(.winapi) void,
    getShaderInfoLog: *const fn (u32, i32, ?*i32, [*]u8) callconv(.winapi) void,
    createProgram: *const fn () callconv(.winapi) u32,
    attachShader: *const fn (u32, u32) callconv(.winapi) void,
    linkProgram: *const fn (u32) callconv(.winapi) void,
    getProgramiv: *const fn (u32, u32, *i32) callconv(.winapi) void,
    getProgramInfoLog: *const fn (u32, i32, ?*i32, [*]u8) callconv(.winapi) void,
    getUniformLocation: *const fn (u32, [*:0]const u8) callconv(.winapi) i32,

    fn init() !Gl {
        var gl: Gl = undefined;
        inline for (comptime std.meta.fieldNames(Gl)) |name| {
            const symbol = "gl" ++ [_]u8{std.ascii.toUpper(name[0])} ++ name[1..];
            @field(gl, name) = try load(@typeInfo(@FieldType(Gl, name)).pointer.child, symbol);
        }
        return gl;
    }

    fn compile(gl: Gl, stage: shader.Stage, source: [:0]const u8) u32 {
        const id = gl.createShader(if (stage.isVertex()) 0x8B31 else 0x8B30);
        gl.shaderSource(id, 1, &source.ptr, null);
        gl.compileShader(id);
        return id;
    }
};

test "every GLSL 330 program links in a core context" {
    const window = CreateWindowExA(0, "STATIC", "mesh shaders", 0, 0, 0, 16, 16, null, null, null, null) orelse return error.NoWindow;
    defer _ = DestroyWindow(window);
    const dc = GetDC(window);
    const format: PixelFormat = .{};
    try std.testing.expect(SetPixelFormat(dc, ChoosePixelFormat(dc, &format), &format) != 0);
    const legacy = wglCreateContext(dc);
    try std.testing.expect(wglMakeCurrent(dc, legacy) != 0);
    const createContext = try load(fn (Handle, Handle, [*:0]const i32) callconv(.winapi) Handle, "wglCreateContextAttribsARB");
    // Version 3.3, core profile.
    const core = createContext(dc, null, &[_:0]i32{ 0x2091, 3, 0x2092, 3, 0x9126, 1 }) orelse return error.NoCoreContext;
    defer {
        _ = wglMakeCurrent(null, null);
        _ = wglDeleteContext(core);
        _ = wglDeleteContext(legacy);
    }
    try std.testing.expect(wglMakeCurrent(dc, core) != 0);
    const gl: Gl = try .init();

    const Program = struct { shader.Stage, shader.Stage, []const [*:0]const u8 };
    const programs = [_]Program{
        .{ .caster_vertex, .caster_fragment, &.{"frame[0]"} },
        .{ .surface_vertex, .surface_fragment, &.{ "frame[0]", "shadowMap" } },
        .{ .screen_vertex, .sky_fragment, &.{"frame[0]"} },
        .{ .screen_vertex, .resolve_fragment, &.{ "frame[0]", "sceneColor", "sceneDepth" } },
        .{ .screen_vertex, .depth_fragment, &.{"sceneDepth"} },
    };
    inline for (programs) |program| {
        const vertex, const fragment, const uniforms = program;
        const id = gl.createProgram();
        inline for (.{ vertex, fragment }) |stage| {
            const compiled = gl.compile(stage, shader.glsl(.glsl_330, stage));
            var log: [2048:0]u8 = @splat(0);
            gl.getShaderInfoLog(compiled, log.len, null, &log);
            const text = std.mem.sliceTo(&log, 0);
            if (text.len > 0) std.debug.print("{s} on {s}: {s}\n", .{ @tagName(stage), glGetString(0x1F01) orelse "unknown", text });
            try std.testing.expectEqual(0, text.len);
            gl.attachShader(id, compiled);
        }
        gl.linkProgram(id);
        var linked: i32 = 0;
        gl.getProgramiv(id, 0x8B82, &linked);
        try std.testing.expect(linked != 0);
        for (uniforms) |name| try std.testing.expect(gl.getUniformLocation(id, name) >= 0);
    }
}
