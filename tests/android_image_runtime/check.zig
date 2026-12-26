//! Drive the Android image atlas runtime fixture on one emulator and judge composited pixels.
//!
//! Every adb call reads stdin from /dev/null. The exit status is zero only when every requested
//! mode ran every stage and each stage matched its reference on consecutive screenshots.
//! --lab-arm64 targets one named USB-attached arm64-v8a lab unit instead, and only with --install
//! of the fixture package (see README).
const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const Allocator = std.mem.Allocator;
pub const Value = std.json.Value;
pub const ObjectMap = std.json.ObjectMap;

const tag = "BurinAtlasRT";
/// The only package a lab unit may install, drive, force-stop and uninstall.
pub const fixture_package = "dev.burin.imageatlasruntime";
const action = fixture_package ++ ".STAGE";
/// -R makes pm refuse to replace an existing package, so a racing install is never overwritten.
const install_flags = [_][]const u8{ "--no-incremental", "-R" };
const activity = ".AtlasRuntimeActivity";
const tolerance = 2;
const stable_captures = 2;
/// The host clear color and an unpresented black surface.
const blank = [_]Rgb{ .{ 17, 19, 23 }, .{ 0, 0, 0 } };
const grid = [_]f64{ 0.3, 0.5, 0.7 };
/// Substrings in hardware, model, device or characteristics that mark an emulator or virtual device.
const emulator_hints = [_][]const u8{ "emulator", "sdk_gphone", "generic", "goldfish", "ranchu", "cutf", "cuttlefish", "vbox", "qemu" };
/// Every PT_LOAD must be aligned to at least this page size.
const page_16k = 16384;

pub const Rgb = [3]u8;
pub const Mode = enum { cpu, gpu };
pub const Abi = enum {
    @"arm64-v8a",
    x86_64,

    /// ELF e_machine of the packaged library.
    fn machine(abi: Abi) u16 {
        return switch (abi) {
            .@"arm64-v8a" => 183,
            .x86_64 => 62,
        };
    }
};

pub const Stage = enum {
    initial,
    regen,
    rebind,
    unbind,
    recover,
    hide_show,
    resize,
    restore_size,
    resize_again,

    fn needsSurface(stage: Stage) bool {
        return switch (stage) {
            .hide_show, .resize, .restore_size, .resize_again => true,
            else => false,
        };
    }

    /// Palette the stage must show. Null means no atlas is bound.
    fn palette(stage: Stage) ?[]const u8 {
        return switch (stage) {
            .initial => "initial",
            .regen => "regen",
            .rebind => "rebind",
            .unbind => null,
            else => "recover",
        };
    }

    /// Fixture-owned atlases after the stage, proving retirement really freed.
    fn atlases(stage: Stage) struct { created: i64, live: i64 } {
        return switch (stage) {
            .initial, .regen => .{ .created = 1, .live = 1 },
            .rebind => .{ .created = 2, .live = 1 },
            .unbind => .{ .created = 2, .live = 0 },
            else => .{ .created = 3, .live = 1 },
        };
    }

    /// A stage that returns to a size used before must report exactly the view and Surface
    /// dimensions that earlier stage captured, not merely any size on which the two agree.
    fn sameSizeAs(stage: Stage) ?Stage {
        return switch (stage) {
            .restore_size => .hide_show,
            .resize_again => .resize,
            else => null,
        };
    }
};

/// Failure, AdbTimeout and LateAck leave their text in `Run.message`. A stage records them.
/// Interrupted is SIGTERM or SIGINT: no stage may absorb it, and every cleanup still runs.
pub const Error = error{
    Failure,
    /// The client timed out without confirming the device-side result.
    AdbTimeout,
    /// A matched ACK retained in `Run.detail` for diagnostics only.
    LateAck,
    Interrupted,
    OutOfMemory,
};

fn isFailure(err: Error) bool {
    return switch (err) {
        error.Failure, error.AdbTimeout, error.LateAck => true,
        error.Interrupted, error.OutOfMemory => false,
    };
}

/// SIGTERM and SIGINT. The handler only records the first signal. The driver polls for it while it
/// waits for a child or sleeps, so an interruption unwinds through the ordinary cleanup.
pub const Signals = struct {
    var received: std.atomic.Value(u32) = .init(0);
    var raised = false;
    var shield: u32 = 0;
    var previous: [2]posix.Sigaction = undefined;
    const handled = [2]posix.SIG{ .TERM, .INT };

    fn onSignal(sig: posix.SIG) callconv(.c) void {
        // Only the first signal counts: a repeated one must not cut cleanup short.
        _ = received.cmpxchgStrong(0, @intCast(@backingInt(sig)), .monotonic, .monotonic);
    }

    fn reset() void {
        received.store(0, .monotonic);
        raised = false;
        shield = 0;
    }

    fn install() void {
        reset();
        for (handled, &previous) |sig, *old| posix.sigaction(sig, &.{
            .handler = .{ .handler = onSignal },
            .mask = posix.sigemptyset(),
            .flags = 0,
        }, old);
    }

    fn restore() void {
        for (handled, &previous) |sig, *old| posix.sigaction(sig, old, null);
        reset();
    }

    pub fn check() error{Interrupted}!void {
        if (raised or shield > 0 or received.load(.monotonic) == 0) return;
        raised = true;
        return error.Interrupted;
    }

    /// Defers interruption until an install or uninstall has finished and been recorded.
    fn hold() void {
        shield += 1;
    }

    fn release() error{Interrupted}!void {
        shield -= 1;
        try check();
    }
};

pub const Command = struct {
    argv: []const []const u8,
    /// Seconds.
    timeout: f64,
    /// Runs the child in its own process group.
    isolated: bool,
};

/// Both streams are owned by the caller's allocator. A child killed by a signal has a negative code.
pub const Output = struct {
    code: i32,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(output: Output, gpa: Allocator) void {
        gpa.free(output.stdout);
        gpa.free(output.stderr);
    }
};

/// The clock and the processes of the machine running the driver, replaced by a fake in tests.
pub const Host = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Monotonic seconds.
        now: *const fn (*anyopaque) f64,
        sleep: *const fn (*anyopaque, f64) error{Interrupted}!void,
        /// Fails with TimedOut, Interrupted, OutOfMemory or the reason the child could not run.
        exec: *const fn (*anyopaque, Allocator, Command) anyerror!Output,
    };
};

pub const RealHost = struct {
    io: Io,
    /// Environment of the children. Null inherits.
    environ_map: ?*const std.process.Environ.Map = null,

    /// Longest delay between a signal and the reaction to it.
    const tick_ms = 20;

    pub fn host(real: *RealHost) Host {
        return .{ .context = real, .vtable = &.{ .now = now, .sleep = sleep, .exec = exec } };
    }

    fn now(context: *anyopaque) f64 {
        const real: *RealHost = @ptrCast(@alignCast(context));
        const ns: f64 = @floatFromInt(Io.Timestamp.now(real.io, .awake).nanoseconds);
        return ns / std.time.ns_per_s;
    }

    fn sleep(context: *anyopaque, seconds: f64) error{Interrupted}!void {
        const end = now(context) + seconds;
        while (true) {
            try Signals.check();
            const left = end - now(context);
            if (left <= 0) return;
            pause(left);
        }
    }

    fn pause(seconds: f64) void {
        const ms: i32 = @trunc(@min(tick_ms, @ceil(seconds * 1000)));
        // poll only sleeps here: it skips a negative descriptor.
        var fds = [_]posix.pollfd{.{ .fd = -1, .events = 0, .revents = 0 }};
        _ = posix.poll(&fds, ms) catch {};
    }

    fn exec(context: *anyopaque, gpa: Allocator, command: Command) anyerror!Output {
        const real: *RealHost = @ptrCast(@alignCast(context));
        try Signals.check();
        const deadline = now(context) + command.timeout;
        var child = try std.process.spawn(real.io, .{
            .argv = command.argv,
            .environ_map = real.environ_map,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = if (command.isolated) 0 else null,
        });
        errdefer {
            posix.kill(child.id.?, .KILL) catch {};
            _ = child.wait(real.io) catch {};
        }
        var streams: [2]std.ArrayList(u8) = .{ .empty, .empty };
        errdefer for (&streams) |*stream| stream.deinit(gpa);
        var fds = [2]posix.pollfd{
            .{ .fd = child.stdout.?.handle, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = child.stderr.?.handle, .events = posix.POLL.IN, .revents = 0 },
        };
        while (true) {
            // poll skips negative descriptors, which mark a stream that reached its end.
            const reading = fds[0].fd >= 0 or fds[1].fd >= 0;
            if (!reading and exited(child.id.?)) break;
            const left = deadline - now(context);
            if (left <= 0) return error.TimedOut;
            try Signals.check();
            if (!reading) {
                pause(@min(left, 0.001));
                continue;
            }
            const ms: i32 = @trunc(@min(tick_ms, @ceil(left * 1000)));
            if (try posix.poll(&fds, ms) == 0) continue;
            for (&fds, &streams) |*fd, *stream| {
                if (fd.fd < 0 or fd.revents == 0) continue;
                try stream.ensureUnusedCapacity(gpa, 64 * 1024);
                const n = try posix.read(fd.fd, stream.unusedCapacitySlice());
                stream.items.len += n;
                if (n == 0) fd.fd = -1;
            }
        }
        const stdout = try streams[0].toOwnedSlice(gpa);
        errdefer gpa.free(stdout);
        const stderr = try streams[1].toOwnedSlice(gpa);
        errdefer gpa.free(stderr);
        const term = try child.wait(real.io);
        return .{ .stdout = stdout, .stderr = stderr, .code = switch (term) {
            .exited => |code| code,
            .signal => |sig| -@as(i32, @intCast(@backingInt(sig))),
            else => -1,
        } };
    }
};

/// Whether the child ended. It stays unreaped, so `wait` still collects its status.
pub fn exited(pid: posix.pid_t) bool {
    const linux = std.os.linux;
    var info = std.mem.zeroes(linux.siginfo_t);
    const rc = linux.waitid(.PID, pid, &info, linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT, null);
    return linux.errno(rc) == .SUCCESS and info.signo != @as(@TypeOf(info.signo), @fromBackingInt(0));
}

fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, &std.ascii.whitespace);
}

/// Replaces invalid UTF-8, which JSON cannot hold.
fn decode(arena: Allocator, bytes: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{f}", .{std.unicode.fmtUtf8(bytes)});
}

fn string(text: []const u8) Value {
    return .{ .string = text };
}

fn int(n: anytype) Value {
    return .{ .integer = @intCast(n) };
}

/// Keeps a decimal point so that readers still see a float.
fn float(arena: Allocator, n: f64) error{OutOfMemory}!Value {
    const text = try std.fmt.allocPrint(arena, "{d}", .{n});
    const whole = std.mem.findScalar(u8, text, '.') == null;
    return .{ .number_string = if (whole) try std.mem.concat(arena, u8, &.{ text, ".0" }) else text };
}

fn list(arena: Allocator, items: []const Value) error{OutOfMemory}!Value {
    var array: std.json.Array = .init(arena);
    try array.appendSlice(items);
    return .{ .array = array };
}

fn rgbValue(arena: Allocator, rgb: Rgb) error{OutOfMemory}!Value {
    return list(arena, &.{ int(rgb[0]), int(rgb[1]), int(rgb[2]) });
}

/// Appends the fields of an anonymous struct whose values are JSON values.
fn putAll(arena: Allocator, map: *ObjectMap, fields: anytype) error{OutOfMemory}!void {
    inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |name| {
        try map.put(arena, name, @field(fields, name));
    }
}

fn object(arena: Allocator, fields: anytype) error{OutOfMemory}!Value {
    var map: ObjectMap = .empty;
    try putAll(arena, &map, fields);
    return .{ .object = map };
}

/// Properties read to accept a target. Missing or unreadable values fail closed.
pub const Props = struct {
    @"ro.build.version.sdk": []const u8 = "",
    @"ro.product.cpu.abi": []const u8 = "",
    @"ro.product.cpu.abilist": []const u8 = "",
    @"ro.kernel.qemu": []const u8 = "",
    @"ro.boot.qemu": []const u8 = "",
    @"ro.hardware": []const u8 = "",
    @"ro.product.model": []const u8 = "",
    @"ro.product.device": []const u8 = "",
    @"ro.build.characteristics": []const u8 = "",
};

/// Null when props (and, for a lab unit, adb get-devpath) describe an acceptable target, else the
/// reason. Pure, so tested offline.
pub fn targetProblem(arena: Allocator, serial: []const u8, props: Props, lab: bool, devpath: []const u8) error{OutOfMemory}!?[]const u8 {
    const api = std.fmt.parseInt(i64, props.@"ro.build.version.sdk", 10) catch return "unreadable API level";
    if (api < 35) return try std.fmt.allocPrint(arena, "API {d}, API 35 or later required", .{api});
    const abi = props.@"ro.product.cpu.abi";
    const qemu = [_][]const u8{ props.@"ro.kernel.qemu", props.@"ro.boot.qemu" };
    if (!lab) {
        if (!std.mem.eql(u8, qemu[0], "1") and !std.mem.eql(u8, qemu[1], "1")) return "no emulator property";
        if (!std.mem.eql(u8, abi, "x86_64")) {
            return try std.fmt.allocPrint(arena, "ABI '{s}', an x86_64 emulator is required", .{abi});
        }
        return null;
    }
    if (serial.len == 0 or std.mem.startsWith(u8, serial, "emulator-") or std.mem.findScalar(u8, serial, ':') != null) {
        return "lab mode needs the serial of a USB-attached unit, not an emulator or network device";
    }
    if (!std.mem.startsWith(u8, devpath, "usb:")) {
        return "lab mode needs a USB-attached unit (adb get-devpath does not start with usb:)";
    }
    var listed = false;
    var abis = std.mem.splitScalar(u8, props.@"ro.product.cpu.abilist", ',');
    while (abis.next()) |entry| listed = listed or std.mem.eql(u8, entry, "arm64-v8a");
    if (!listed or !std.mem.eql(u8, abi, "arm64-v8a")) {
        return try std.fmt.allocPrint(arena, "ABI '{s}', arm64-v8a required", .{abi});
    }
    for (qemu) |value| {
        if (value.len != 0 and !std.mem.eql(u8, value, "0")) return "reports an emulator property";
    }
    const names = [_][]const u8{ props.@"ro.hardware", props.@"ro.product.model", props.@"ro.product.device" };
    for (names) |name| if (name.len == 0) return "hardware, model or device property unreadable";
    for (names ++ .{props.@"ro.build.characteristics"}) |text| for (emulator_hints) |hint| {
        if (std.ascii.findIgnoreCase(text, hint) != null) return "reports emulator or virtual hardware";
    };
    return null;
}

/// Null when a shared object matches abi and every PT_LOAD is aligned to at least 16 KiB.
pub fn elfProblem(arena: Allocator, data: []const u8, abi: Abi) error{OutOfMemory}!?[]const u8 {
    if (!std.mem.startsWith(u8, data, "\x7fELF\x02\x01")) return "not a little-endian ELF64 file";
    const truncated = "truncated ELF file";
    if (data.len < 64) return truncated;
    const machine = std.mem.readInt(u16, data[18..20], .little);
    if (machine != abi.machine()) {
        return try std.fmt.allocPrint(arena, "e_machine {d}, {t} needs {d}", .{ machine, abi, abi.machine() });
    }
    const phoff = std.mem.readInt(u64, data[32..40], .little);
    const phentsize = std.mem.readInt(u16, data[54..56], .little);
    const phnum = std.mem.readInt(u16, data[56..58], .little);
    var aligns: std.ArrayList([]const u8) = .empty;
    var aligned = true;
    for (0..phnum) |i| {
        if (phoff > data.len) return truncated;
        const start = phoff + i * phentsize;
        if (start + 56 > data.len) return truncated;
        const header = data[@intCast(start)..][0..56];
        if (std.mem.readInt(u32, header[0..4], .little) != 1) continue;
        const alignment = std.mem.readInt(u64, header[48..56], .little);
        try aligns.append(arena, try std.fmt.allocPrint(arena, "{d}", .{alignment}));
        aligned = aligned and alignment >= page_16k;
    }
    if (aligns.items.len == 0 or !aligned) {
        const found = try std.mem.join(arena, ", ", aligns.items);
        return try std.fmt.allocPrint(arena, "PT_LOAD alignments [{s}], 16 KiB pages need {d}", .{ found, page_16k });
    }
    return null;
}

/// Replaces serial as a whole token inside strings only, so JSON numbers, keys and structure
/// survive even a digits-only serial.
pub fn scrub(arena: Allocator, value: Value, serial: []const u8) error{OutOfMemory}!Value {
    switch (value) {
        .string => |text| return string(try scrubText(arena, text, serial)),
        .array => |array| {
            var copy: std.json.Array = try .initCapacity(arena, array.items.len);
            for (array.items) |item| copy.appendAssumeCapacity(try scrub(arena, item, serial));
            return .{ .array = copy };
        },
        .object => |map| {
            var copy: ObjectMap = .empty;
            var it = map.iterator();
            while (it.next()) |entry| try copy.put(arena, entry.key_ptr.*, try scrub(arena, entry.value_ptr.*, serial));
            return .{ .object = copy };
        },
        else => return value,
    }
}

fn scrubText(arena: Allocator, text: []const u8, serial: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const end = i + serial.len;
        if (serial.len != 0 and std.mem.startsWith(u8, text[i..], serial) and
            (i == 0 or !std.ascii.isAlphanumeric(text[i - 1])) and
            (end == text.len or !std.ascii.isAlphanumeric(text[end])))
        {
            try out.appendSlice(arena, "<lab-unit>");
            i = end;
        } else {
            try out.append(arena, text[i]);
            i += 1;
        }
    }
    return out.items;
}

pub const View = struct { width: i32, height: i32, left: i32 = 0, top: i32 = 0 };
pub const Surface = struct { width: i32, height: i32, creates: i64, destroys: i64 };

pub const Layout = struct {
    width: i32,
    height: i32,
    /// Left edge and width.
    normal: [2]i32,
    multiply: [2]i32,
    quadTop: i32,
    quadHeight: i32,
    footerTop: i32,
    footerHeight: i32,
};

/// Fixture state serialized by atlas_runtime.c.
pub const Native = struct {
    width: i32,
    height: i32,
    scale: f64,
    gpu: i64,
    lastError: ?[]const u8,
    created: i64,
    destroyed: i64,
    generations: []const i64,
    background: [4]u8,
    footer: [4]u8,
    tint: [4]f64,
    /// Name to the texels of the normal and the multiply quad.
    palettes: Value,
    layout: Layout,

    fn paletteTexels(native: Native, arena: Allocator, name: []const u8) !?[2][4]u8 {
        if (native.palettes != .object) return null;
        const texels = native.palettes.object.get(name) orelse return null;
        return try std.json.parseFromValueLeaky([2][4]u8, arena, texels, .{});
    }
};

/// One acknowledgement: the JSON as received, for the evidence, and the fields the checks read.
pub const Ack = struct {
    raw: Value,
    fields: Fields,
    /// Null when the fixture state is missing or reports an error instead.
    native: ?Native,

    const Fields = struct {
        ok: bool,
        @"error": ?[]const u8 = null,
        pid: ?i64 = null,
        foreground: bool = false,
        boundAtlas: bool = false,
        presentationError: ?[]const u8 = null,
        noAtlasControl: bool = false,
        view: ?View = null,
        surface: ?Surface = null,
        result: ?Value = null,
    };

    pub fn init(arena: Allocator, raw: Value) !Ack {
        const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
        var native: ?Native = null;
        if (raw == .object) if (raw.object.get("native")) |state| {
            if (state == .object and state.object.count() != 0 and !state.object.contains("error")) {
                native = try std.json.parseFromValueLeaky(Native, arena, state, options);
            }
        };
        return .{
            .raw = raw,
            .fields = try std.json.parseFromValueLeaky(Fields, arena, raw, options),
            .native = native,
        };
    }
};

/// Numbers stay as received, so the evidence repeats them exactly.
pub fn parseJson(arena: Allocator, text: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, arena, text, .{
        .parse_numbers = false,
        .duplicate_field_behavior = .use_last,
        .allocate = .alloc_always,
    });
}

pub const Frame = struct {
    raw: []const u8,
    width: u32,
    height: u32,
    header: usize,

    pub fn init(run: *Run, raw: []const u8) Error!Frame {
        if (raw.len < 12) return run.fail("screencap returned {d} bytes", .{raw.len});
        const width = std.mem.readInt(u32, raw[0..4], .little);
        const height = std.mem.readInt(u32, raw[4..8], .little);
        const format = std.mem.readInt(u32, raw[8..12], .little);
        const pixels = @as(u128, width) * height * 4;
        const header = if (pixels <= raw.len) raw.len - @as(usize, @intCast(pixels)) else 0;
        if (pixels == 0 or (header != 12 and header != 16)) {
            return run.fail("screencap size {d} does not fit {d}x{d} RGBA", .{ raw.len, width, height });
        }
        if (format != 1 and format != 2) {
            return run.fail("screencap pixel format {d} is not RGBA_8888 or RGBX_8888", .{format});
        }
        return .{ .raw = raw, .width = width, .height = height, .header = header };
    }

    pub fn rgb(frame: Frame, x: i64, y: i64) ?Rgb {
        if (x < 0 or y < 0 or x >= frame.width or y >= frame.height) return null;
        const offset = frame.header + (@as(usize, @intCast(y)) * frame.width + @as(usize, @intCast(x))) * 4;
        return frame.raw[offset..][0..3].*;
    }

    fn save(frame: Frame, run: *Run, dir: []const u8, name: []const u8) !void {
        const io = run.io;
        const path = try std.fs.path.join(run.arena, &.{ dir, name });
        const file = try Io.Dir.cwd().createFile(io, path, .{});
        defer file.close(io);
        var buffer: [16 * 1024]u8 = undefined;
        var writer = file.writer(io, &buffer);
        try deflate(run.gpa, &writer.interface, frame.raw, .gzip);
        try writer.interface.flush();
    }
};

fn deflate(gpa: Allocator, out: *Io.Writer, data: []const u8, container: std.compress.flate.Container) !void {
    const Compress = std.compress.flate.Compress;
    // The match tables are too large for the stack of a caller to assume.
    const compress = try gpa.create(Compress);
    defer gpa.destroy(compress);
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    compress.* = try .init(out, window, container, .default);
    try compress.writer.writeAll(data);
    try compress.finish();
}

/// Straight texel times tint over an opaque background: source-over or W3C multiply.
pub fn composite(texel: [4]u8, tint: [4]f64, background: [4]u8, multiply: bool) Rgb {
    var source: [4]f64 = undefined;
    for (&source, texel, tint) |*s, t, scale| s.* = @as(f64, @floatFromInt(t)) / 255 * scale;
    const alpha = source[3];
    var out: Rgb = undefined;
    for (&out, source[0..3], background[0..3]) |*o, s, channel| {
        const b = @as(f64, @floatFromInt(channel)) / 255;
        const c = if (multiply) s * b * alpha + b * (1 - alpha) else s * alpha + b * (1 - alpha);
        o.* = std.math.lossyCast(u8, roundEven(c * 255));
    }
    return out;
}

/// Rounds halves to the even neighbour.
fn roundEven(x: f64) f64 {
    const nearest = @round(x);
    return if (@abs(x - @trunc(x)) == 0.5) 2 * @round(x / 2) else nearest;
}

fn close(observed: Rgb, expected: Rgb) bool {
    for (observed, expected) |o, e| if (@max(o, e) - @min(o, e) > tolerance) return false;
    return true;
}

fn allClose(values: []const Rgb, expected: Rgb) bool {
    for (values) |value| if (!close(value, expected)) return false;
    return true;
}

pub const Region = enum { normal, multiply, background, footer };
/// One acceptable color of a region and the name the evidence records for it.
pub const Reference = struct { name: []const u8, rgb: Rgb };
pub const Expected = std.EnumArray(Region, []const Reference);

pub fn expectations(run: *Run, stage: Stage, mode: Mode, native: Native, control: bool) Error!Expected {
    const arena = run.arena;
    if (native.background[3] != 255) return run.fail("fixture background must be opaque for the reference", .{});
    const plain = native.background[0..3].*;
    const background: []const Reference = try arena.dupe(Reference, &.{.{ .name = "background", .rgb = plain }});
    var want: Expected = .init(.{
        .normal = background,
        .multiply = background,
        .background = background,
        .footer = try arena.dupe(Reference, &.{.{ .name = "footer", .rgb = native.footer[0..3].* }}),
    });
    // No image instance exists, so the former quad positions must show plain background.
    if (control) return want;
    const quads = [_]struct { region: Region, half: usize }{
        .{ .region = .normal, .half = 0 },
        .{ .region = .multiply, .half = 1 },
    };
    if (stage.palette()) |name| {
        const texels = native.paletteTexels(arena, name) catch null orelse
            return run.fail("{t}: fixture state has no {s} palette", .{ stage, name });
        for (quads) |quad| want.set(quad.region, try arena.dupe(Reference, &.{.{
            .name = name,
            .rgb = composite(texels[quad.half], native.tint, native.background, quad.half == 1),
        }}));
        return want;
    }
    // Unbound: the GPU host samples an empty texture and the quads vanish. The CPU rasterizer may
    // instead keep its legacy no-atlas path, which paints the tint (white here) as the texel.
    for (quads) |quad| {
        const references = [_]Reference{ .{ .name = "empty", .rgb = plain }, .{
            .name = "tint-fallback",
            .rgb = composite(@splat(255), native.tint, native.background, quad.half == 1),
        } };
        want.set(quad.region, try arena.dupe(Reference, references[0..if (mode == .cpu) 2 else 1]));
    }
    return want;
}

pub const Point = struct { region: Region, x: i64, y: i64 };

pub fn samplePoints(run: *Run, native: Native, view: View) Error![]const Point {
    const layout = native.layout;
    // Match the host's Float division and truncation, including aligned edges.
    const scale: f64 = @as(f32, @floatCast(native.scale));
    var consistent = std.math.isFinite(scale) and scale >= 1;
    if (consistent) for (
        [_]i32{ native.width, native.height },
        [_]i32{ layout.width, layout.height },
        [_]i32{ view.width, view.height },
    ) |size, laid_out, viewed| {
        const logical: f32 = @floatCast(@as(f64, @floatFromInt(viewed)) / scale);
        if (size <= 0 or laid_out != size or size != std.math.lossyCast(i64, @trunc(logical))) consistent = false;
    };
    if (!consistent) return run.fail("inconsistent viewport: native {d}x{d} at {d}, view {f}", .{
        native.width, native.height, scale, std.json.fmt(view, .{}),
    });
    const w: i64 = native.width;
    const h: i64 = native.height;
    const top: i64 = layout.quadTop;
    const height: i64 = layout.quadHeight;
    const footer: i64 = layout.footerTop;
    const bar: i64 = layout.footerHeight;
    const left: i64 = layout.normal[0];
    const first: i64 = layout.normal[1];
    const right: i64 = layout.multiply[0];
    const second: i64 = layout.multiply[1];
    if (!(0 < left and 0 < first and left + first < right and 0 < second and right + second < w and
        0 < top and 0 < height and top + height < footer and 0 < bar and footer + bar <= h))
    {
        return run.fail("invalid fixture layout: {f}", .{std.json.fmt(layout, .{})});
    }

    // GLES maps the logical viewport to the entire Surface. CPU presentation clamps leftover edge
    // pixels without stretching the interior.
    var sampler: Sampler = .{ .run = run, .view = view, .w = w, .h = h, .scale = scale, .sx = scale, .sy = scale };
    if (native.gpu != 0) {
        sampler.sx = @as(f64, @floatFromInt(view.width)) / @as(f64, @floatFromInt(w));
        sampler.sy = @as(f64, @floatFromInt(view.height)) / @as(f64, @floatFromInt(h));
    }
    for ([_]Region{ .normal, .multiply }, [_][2]i64{ .{ left, first }, .{ right, second } }) |region, quad| {
        for (grid) |gx| for (grid) |gy| try sampler.add(region, .{ quad[0], top, quad[1], height }, gx, gy);
    }
    for ([_][2]i64{ .{ left + first, right }, .{ 0, left }, .{ right + second, w } }) |span| {
        try sampler.add(.background, .{ span[0], top, span[1] - span[0], height }, 0.5, 0.5);
    }
    for ([_][2]i64{ .{ 0, top }, .{ top + height, footer } }) |span| {
        try sampler.add(.background, .{ 0, span[0], w, span[1] - span[0] }, 0.5, 0.5);
    }
    for ([_]f64{ 0.25, 0.5, 0.75 }) |fx| try sampler.add(.footer, .{ 0, footer, w, bar }, fx, 0.5);

    const points = sampler.points.items;
    for (points, 0..) |a, i| for (points[0..i]) |b| {
        if (a.x == b.x and a.y == b.y) return run.fail("viewport {d}x{d} too small for distinct samples", .{ w, h });
    };
    return points;
}

const Sampler = struct {
    run: *Run,
    view: View,
    w: i64,
    h: i64,
    scale: f64,
    sx: f64,
    sy: f64,
    points: std.ArrayList(Point) = .empty,

    /// Adds the pixel at a fraction of a logical box given as left, top, width and height.
    fn add(sampler: *Sampler, region: Region, box: [4]i64, fx: f64, fy: f64) Error!void {
        const x: f64 = @floatFromInt(box[0]);
        const y: f64 = @floatFromInt(box[1]);
        const width: f64 = @floatFromInt(box[2]);
        const height: f64 = @floatFromInt(box[3]);
        const px = @trunc((x + width * fx) * sampler.sx);
        const py = @trunc((y + height * fy) * sampler.sy);
        // Require the actual pixel center to be strictly inside the intended box.
        if (!(x * sampler.sx < px + 0.5 and px + 0.5 < (x + width) * sampler.sx and
            y * sampler.sy < py + 0.5 and py + 0.5 < (y + height) * sampler.sy and
            0 <= px and px < @as(f64, @floatFromInt(sampler.view.width)) and
            0 <= py and py < @as(f64, @floatFromInt(sampler.view.height))))
        {
            return sampler.run.fail("no interior {t} sample at {d}x{d} scale {d}", .{ region, sampler.w, sampler.h, sampler.scale });
        }
        try sampler.points.append(sampler.run.arena, .{
            .region = region,
            .x = sampler.view.left + @as(i64, @trunc(px)),
            .y = sampler.view.top + @as(i64, @trunc(py)),
        });
    }
};

/// Names what a failing region shows instead: blank, poison, a stale palette, or neither.
fn describe(run: *Run, values: []const Rgb, region: Region, native: Native) Error![]const u8 {
    const arena = run.arena;
    for (values) |value| {
        if (!close(value, blank[0]) and !close(value, blank[1])) break;
    } else return "blank";
    if ((region == .normal or region == .multiply) and native.palettes == .object) {
        const half: usize = if (region == .normal) 0 else 1;
        for (native.palettes.object.keys()) |name| {
            const texels = native.paletteTexels(arena, name) catch null orelse continue;
            if (!allClose(values, composite(texels[half], native.tint, native.background, half == 1))) continue;
            if (std.mem.eql(u8, name, "poison")) return "poison";
            return std.fmt.allocPrint(arena, "stale:{s}", .{name});
        }
    }
    const sorted = try arena.dupe(Rgb, values);
    std.mem.sort(Rgb, sorted, {}, struct {
        fn lessThan(_: void, a: Rgb, b: Rgb) bool {
            return std.mem.order(u8, &a, &b) == .lt;
        }
    }.lessThan);
    var out: Io.Writer.Allocating = .init(arena);
    var distinct: usize = 0;
    for (sorted, 0..) |value, i| {
        if (i != 0 and std.mem.eql(u8, &value, &sorted[i - 1])) continue;
        distinct += 1;
        if (distinct > 4) break;
        out.writer.print("{s}({d}, {d}, {d})", .{ if (distinct == 1) "" else ", ", value[0], value[1], value[2] }) catch
            return error.OutOfMemory;
    }
    if (distinct == 1) return std.fmt.allocPrint(arena, "mismatch:{s}", .{out.written()});
    return std.fmt.allocPrint(arena, "nonuniform:[{s}]", .{out.written()});
}

pub const Verdict = struct {
    regions: std.EnumArray(Region, RegionResult),
    samples: []const Sample,

    pub const Sample = struct { point: Point, rgb: Rgb };
    pub const RegionResult = struct { matched: ?[]const u8, expected: []const Reference, observed: []const u8 };

    pub fn pass(verdict: Verdict) bool {
        for (verdict.regions.values) |result| if (result.matched == null) return false;
        return true;
    }

    fn regionsValue(verdict: Verdict, arena: Allocator) error{OutOfMemory}!Value {
        var regions: ObjectMap = .empty;
        for (std.enums.values(Region), verdict.regions.values) |region, result| {
            var expected: ObjectMap = .empty;
            for (result.expected) |reference| try expected.put(arena, reference.name, try rgbValue(arena, reference.rgb));
            try regions.put(arena, @tagName(region), try object(arena, .{
                .matched = if (result.matched) |name| string(name) else .null,
                .expected = Value{ .object = expected },
                .observed = string(result.observed),
            }));
        }
        return .{ .object = regions };
    }

    fn samplesValue(verdict: Verdict, arena: Allocator) error{OutOfMemory}!Value {
        var samples: std.json.Array = .init(arena);
        for (verdict.samples) |sample| try samples.append(try object(arena, .{
            .region = string(@tagName(sample.point.region)),
            .x = int(sample.point.x),
            .y = int(sample.point.y),
            .rgb = try rgbValue(arena, sample.rgb),
        }));
        return .{ .array = samples };
    }

    fn observedValue(verdict: Verdict, arena: Allocator) error{OutOfMemory}!Value {
        var observed: ObjectMap = .empty;
        for (std.enums.values(Region), verdict.regions.values) |region, result| {
            try observed.put(arena, @tagName(region), string(result.observed));
        }
        return .{ .object = observed };
    }
};

/// Judges anything with an `rgb(x, y) ?Rgb`, so tests need no full-size screenshot.
pub fn evaluateWith(run: *Run, frame: anytype, ack: Ack, stage: Stage, mode: Mode, control: bool) Error!Verdict {
    const native = try run.nativeOf(ack, stage);
    const view = try run.viewOf(ack, stage);
    const want = try expectations(run, stage, mode, native, control);
    const points = try samplePoints(run, native, view);
    const samples = try run.arena.alloc(Verdict.Sample, points.len);
    var groups: std.EnumArray(Region, std.ArrayList(Rgb)) = .initFill(.empty);
    for (points, samples) |point, *sample| {
        const rgb = frame.rgb(point.x, point.y) orelse
            return run.fail("sample ({d}, {d}) lies outside the screenshot", .{ point.x, point.y });
        try groups.getPtr(point.region).append(run.arena, rgb);
        sample.* = .{ .point = point, .rgb = rgb };
    }
    var verdict: Verdict = .{ .samples = samples, .regions = undefined };
    for (std.enums.values(Region)) |region| {
        const values = groups.get(region).items;
        const matched = for (want.get(region)) |reference| {
            if (allClose(values, reference.rgb)) break reference.name;
        } else null;
        verdict.regions.set(region, .{
            .matched = matched,
            .expected = want.get(region),
            .observed = matched orelse try describe(run, values, region, native),
        });
    }
    return verdict;
}

pub fn evaluateFrame(run: *Run, frame: Frame, ack: Ack, stage: Stage, mode: Mode, control: bool) Error!Verdict {
    return evaluateWith(run, frame, ack, stage, mode, control);
}

/// One driver process: the target, the allocators and the text of the last failure.
pub const Run = struct {
    io: Io,
    /// Lives as long as the run. Holds everything the evidence refers to.
    arena: Allocator,
    /// Screenshots and process output, freed as the run goes on.
    gpa: Allocator,
    host: Host,
    adb: []const u8,
    serial: []const u8,
    message: []const u8 = "",
    /// The late ACK or the last evaluated frame of a failure.
    detail: ?Value = null,
    /// Replaced by a test that charges the evaluation to the stage budget.
    evaluate: *const fn (*Run, Frame, Ack, Stage, Mode, bool) Error!Verdict = evaluateFrame,

    /// Records the text of a failure.
    fn note(run: *Run, comptime format: []const u8, args: anytype) error{OutOfMemory}!void {
        run.message = try decode(run.arena, try std.fmt.allocPrint(run.arena, format, args));
        run.detail = null;
    }

    pub fn fail(run: *Run, comptime format: []const u8, args: anytype) error{ Failure, OutOfMemory } {
        run.note(format, args) catch |err| return err;
        return error.Failure;
    }

    pub fn now(run: *Run) f64 {
        return run.host.vtable.now(run.host.context);
    }

    /// Runs adb and returns its raw output, owned by `gpa`. `any_exit` accepts a nonzero status.
    pub fn adbRaw(run: *Run, args: []const []const u8, options: struct { timeout: f64 = 60, any_exit: bool = false }) Error![]u8 {
        const argv = try std.mem.concat(run.arena, []const u8, &.{ &.{ run.adb, "-s", run.serial }, args });
        const text = try std.mem.join(run.arena, " ", args);
        const output = run.host.vtable.exec(run.host.context, run.gpa, .{
            .argv = argv,
            .timeout = options.timeout,
            // Terminal SIGINT reaches the entire foreground group. While interruption is deferred,
            // let the bounded package operation finish independently.
            .isolated = Signals.shield > 0,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Interrupted => return error.Interrupted,
            error.TimedOut => {
                try run.note("adb {s} timed out after {d}s", .{ text, options.timeout });
                return error.AdbTimeout;
            },
            else => return run.fail("adb {s} could not run: {t}", .{ text, err }),
        };
        if (output.code != 0 and !options.any_exit) {
            defer output.deinit(run.gpa);
            return run.fail("adb {s} exited {d}: {s}", .{ text, output.code, trim(output.stderr) });
        }
        run.gpa.free(output.stderr);
        return output.stdout;
    }

    /// Runs adb and returns its output as text, owned by `arena`.
    fn adbText(run: *Run, args: []const []const u8, timeout: f64, any_exit: bool) Error![]const u8 {
        const raw = try run.adbRaw(args, .{ .timeout = timeout, .any_exit = any_exit });
        defer run.gpa.free(raw);
        return decode(run.arena, raw);
    }

    fn shell(run: *Run, args: []const []const u8, timeout: f64) Error![]const u8 {
        return run.adbText(try std.mem.concat(run.arena, []const u8, &.{ &.{"shell"}, args }), timeout, false);
    }

    fn prop(run: *Run, name: []const u8) Error![]const u8 {
        return trim(try run.shell(&.{ "getprop", name }, 60));
    }

    fn nativeOf(run: *Run, ack: Ack, stage: Stage) Error!Native {
        return ack.native orelse run.fail("{t}: no fixture state in acknowledgement", .{stage});
    }

    fn viewOf(run: *Run, ack: Ack, stage: Stage) Error!View {
        return ack.fields.view orelse run.fail("{t}: no view in acknowledgement", .{stage});
    }

    fn surfaceOf(run: *Run, ack: Ack, stage: Stage) Error!Surface {
        return ack.fields.surface orelse run.fail("{t}: no surface in acknowledgement", .{stage});
    }

    /// Seconds an operation may take. Fails once the shared stage deadline leaves none.
    fn remaining(run: *Run, deadline: f64, operation: []const u8, limit: f64) Error!f64 {
        const seconds = deadline - run.now();
        if (seconds <= 0) return run.fail("{s}: stage deadline reached", .{operation});
        return @min(limit, seconds);
    }
};

/// The manifest package of apk from `aapt dump badging` (aapt or aapt2). Fails closed.
fn apkPackage(run: *Run, aapt: []const u8, apk: []const u8) Error![]const u8 {
    const output = run.host.vtable.exec(run.host.context, run.gpa, .{
        .argv = &.{ aapt, "dump", "badging", apk },
        .timeout = 60,
        .isolated = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Interrupted => return error.Interrupted,
        else => return run.fail("aapt dump badging failed: {t}", .{err}),
    };
    defer output.deinit(run.gpa);
    if (output.code != 0) {
        return run.fail("aapt dump badging exited {d}: {s}", .{ output.code, trim(output.stderr) });
    }
    var name: []const u8 = "";
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, output.stdout, '\n');
    while (lines.next()) |line| {
        const prefix = "package: name='";
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        const end = std.mem.findScalar(u8, line[prefix.len..], '\'') orelse continue;
        if (end == 0) continue;
        name = line[prefix.len..][0..end];
        count += 1;
    }
    if (count != 1) return run.fail("aapt dump badging reported {d} package names, expected one", .{count});
    return decode(run.arena, name);
}

/// Re-reads the target. Failures never name the serial, so lab evidence does not record it.
fn verifyTarget(run: *Run, lab: bool) Error!void {
    if (!std.mem.eql(u8, trim(try run.adbText(&.{"get-state"}, 15, false)), "device")) {
        return run.fail("target is not an attached device", .{});
    }
    const devpath = if (lab) trim(try run.adbText(&.{"get-devpath"}, 15, false)) else "";
    var props: Props = .{};
    inline for (@typeInfo(Props).@"struct".field_names) |name| @field(props, name) = try run.prop(name);
    if (try targetProblem(run.arena, run.serial, props, lab, devpath)) |problem| {
        return run.fail("target refused: {s}", .{problem});
    }
}

/// Includes packages kept for another user or with data retained. adb errors fail.
pub fn packagePresent(run: *Run, package: []const u8) Error!bool {
    const out = try run.shell(&.{ "pm", "list", "packages", "-u", package }, 60);
    var words = std.mem.tokenizeAny(u8, out, &std.ascii.whitespace);
    while (words.next()) |word| {
        if (std.mem.cutPrefix(u8, word, "package:")) |name| if (std.mem.eql(u8, name, package)) return true;
    }
    return false;
}

/// Installs only when package is absent, never replacing (-R). After success the caller owes one
/// `uninstall`. On failure this has already removed exactly an install it completed, even when the
/// presence check after it faults. A signal during the install is deferred until that call returns.
pub fn freshInstall(run: *Run, package: []const u8, apk: []const u8, record: *ObjectMap) Error!void {
    if (try packagePresent(run, package)) {
        return run.fail("{s} is already installed; refusing to replace it (remove it by hand)", .{package});
    }
    try record.put(run.arena, "install_flags", try list(run.arena, &.{ string(install_flags[0]), string(install_flags[1]) }));
    try Signals.check();
    Signals.hold();
    const installed = installShielded(run, package, apk, record);
    const interruption = Signals.release();
    installed catch |err| {
        try interruption;
        return err;
    };
    // From here every failure owes the removal. A signal deferred during it wins.
    confirmInstall(run, package, interruption) catch |err| {
        try uninstall(run, package, record);
        return err;
    };
}

fn confirmInstall(run: *Run, package: []const u8, interruption: error{Interrupted}!void) Error!void {
    try interruption;
    if (!try packagePresent(run, package)) {
        return run.fail("install reported success but {s} is absent", .{package});
    }
}

fn installShielded(run: *Run, package: []const u8, apk: []const u8, record: *ObjectMap) Error!void {
    const out = run.adbRaw(&.{ "install", install_flags[0], install_flags[1], apk }, .{ .timeout = 300 }) catch |err| {
        if (err != error.AdbTimeout) return err;
        const failure = run.fail("{s} (outcome unknown, inspect {s} manually)", .{ run.message, package });
        try record.put(run.arena, "install_result", string("unknown"));
        try record.put(run.arena, "install_error", string(run.message));
        return failure;
    };
    run.gpa.free(out);
    try record.put(run.arena, "installed_by_run", .{ .bool = true });
    try record.put(run.arena, "uninstalled", .{ .bool = false });
}

/// Removes the install this run completed and records the result. Only a signal deferred during the
/// removal makes this fail. The text of an earlier failure survives.
pub fn uninstall(run: *Run, package: []const u8, record: *ObjectMap) Error!void {
    const message = run.message;
    const detail = run.detail;
    defer {
        run.message = message;
        run.detail = detail;
    }
    Signals.hold();
    const recorded = recordRemoval(run, package, record);
    try Signals.release();
    try recorded;
}

fn recordRemoval(run: *Run, package: []const u8, record: *ObjectMap) Error!void {
    const gone = removePackage(run, package) catch |err| {
        if (!isFailure(err)) return err;
        return record.put(run.arena, "uninstall_error", string(run.message));
    };
    try record.put(run.arena, "uninstalled", .{ .bool = gone });
}

fn removePackage(run: *Run, package: []const u8) Error!bool {
    run.gpa.free(try run.adbRaw(&.{ "uninstall", package }, .{ .timeout = 120 }));
    return !try packagePresent(run, package);
}

/// Checks captures until enough consecutive ones match. A failure after the first capture keeps the
/// last evaluated frame in `Run.detail`, even when the next capture times out.
pub fn verifyPixels(run: *Run, ack: Ack, stage: Stage, mode: Mode, deadline: f64, screens: ?[]const u8, control: bool) Error!Value {
    const arena = run.arena;
    const started = run.now();
    var completed = started;
    var captures: usize = 0;
    var stable: usize = 0;
    var history: std.ArrayList(Value) = .empty;
    var raw: []u8 = &.{};
    defer run.gpa.free(raw);
    var frame: Frame = undefined;
    var verdict: Verdict = undefined;
    const problem: ?[]const u8 = while (true) {
        const next = capture(run, stage, deadline) catch |err| {
            if (captures == 0 or !isFailure(err)) return err;
            completed = run.now();
            break run.message;
        };
        const next_frame = Frame.init(run, next) catch |err| {
            run.gpa.free(next);
            if (captures == 0 or !isFailure(err)) return err;
            completed = run.now();
            break run.message;
        };
        run.gpa.free(raw);
        raw = next;
        frame = next_frame;
        captures += 1;
        verdict = try run.evaluate(run, frame, ack, stage, mode, control);
        if (history.items.len == 8) _ = history.orderedRemove(0);
        try history.append(arena, try verdict.observedValue(arena));
        stable = if (verdict.pass()) stable + 1 else 0;
        completed = run.now();
        if (completed > deadline) break try std.fmt.allocPrint(arena, "{t}: pixels evaluated after stage deadline", .{stage});
        if (stable >= stable_captures) break null;
    };

    var screenshot: Value = .null;
    if (screens) |dir| {
        const name = try std.fmt.allocPrint(arena, "{t}{s}-{t}{s}.screencap.gz", .{
            mode, if (control) "-control" else "", stage, if (problem != null) "-fail" else "",
        });
        frame.save(run, dir, name) catch |err| return run.fail("{t}: cannot save {s}: {t}", .{ stage, name, err });
        screenshot = string(name);
    }
    const result = try object(arena, .{
        .pass = Value{ .bool = problem == null },
        .captures = int(captures),
        .elapsed_s = try float(arena, @round((completed - started) * 1000) / 1000),
        .screen = try list(arena, &.{ int(frame.width), int(frame.height) }),
        .regions = try verdict.regionsValue(arena),
        .samples = try verdict.samplesValue(arena),
        .history = try list(arena, history.items),
        .screenshot = screenshot,
    });
    const text = problem orelse return result;
    var seen: std.ArrayList([]const u8) = .empty;
    for (std.enums.values(Region), verdict.regions.values) |region, judged| {
        if (judged.matched == null) try seen.append(arena, try std.fmt.allocPrint(arena, "{t}={s}", .{ region, judged.observed }));
    }
    const failure = if (seen.items.len == 0)
        run.fail("{s}", .{text})
    else
        run.fail("{s} ({s})", .{ text, try std.mem.join(arena, ", ", seen.items) });
    run.detail = result;
    return failure;
}

fn capture(run: *Run, stage: Stage, deadline: f64) Error![]u8 {
    return run.adbRaw(&.{ "exec-out", "screencap" }, .{ .timeout = try run.remaining(deadline, @tagName(stage), 30) });
}

/// The earlier acknowledgements a stage is compared with.
pub const Earlier = struct {
    previous: ?Ack = null,
    stages: std.EnumArray(Stage, ?Ack) = .initFill(null),
};

/// A return to an earlier size: same view and Surface dimensions, same live process and Surface.
fn checkSize(run: *Run, ack: Ack, stage: Stage, name: Stage, previous: Ack, earlier: *const Earlier) Error!void {
    const reference = earlier.stages.get(name) orelse
        return run.fail("{t}: no {t} capture to compare the size against", .{ stage, name });
    const view = try run.viewOf(ack, stage);
    const surface = try run.surfaceOf(ack, stage);
    const wanted_view = try run.viewOf(reference, name);
    const wanted_surface = try run.surfaceOf(reference, name);
    if (view.height == (try run.viewOf(previous, stage)).height) {
        return run.fail("{t}: view height stayed {d}", .{ stage, view.height });
    }
    if (view.width != wanted_view.width or view.height != wanted_view.height or
        surface.width != wanted_surface.width or surface.height != wanted_surface.height)
    {
        return run.fail("{t}: view ({d}, {d}) and surface ({d}, {d}) differ from {t}'s view ({d}, {d}) and surface ({d}, {d})", .{
            stage,             view.width,         view.height,          surface.width,         surface.height, name,
            wanted_view.width, wanted_view.height, wanted_surface.width, wanted_surface.height,
        });
    }
    if (surface.width != view.width or surface.height != view.height) {
        return run.fail("{t}: surface ({d}, {d}) does not match view ({d}, {d})", .{
            stage, surface.width, surface.height, view.width, view.height,
        });
    }
    if (ack.fields.pid == null or ack.fields.pid != reference.fields.pid or !ack.fields.foreground) {
        return run.fail("{t}: process {?d} (foreground {}) is not {t}'s foreground process {?d}", .{
            stage, ack.fields.pid, ack.fields.foreground, name, reference.fields.pid,
        });
    }
    if (surface.creates - surface.destroys != 1) {
        return run.fail("{t}: no single live surface ({f})", .{ stage, std.json.fmt(surface, .{}) });
    }
}

/// The checks the atlas test and its control share.
fn checkFixture(run: *Run, ack: Ack, stage: Stage) Error!Native {
    if (!ack.fields.ok) return run.fail("{t}: fixture reported {?s}", .{ stage, ack.fields.@"error" });
    if (ack.fields.presentationError) |text| {
        if (text.len != 0) return run.fail("{t}: BurinHostView presentationError {s}", .{ stage, text });
    }
    const native = try run.nativeOf(ack, stage);
    if (native.lastError) |text| {
        if (text.len != 0) return run.fail("{t}: fixture error {s}", .{ stage, text });
    }
    return native;
}

pub fn checkAck(run: *Run, ack: Ack, stage: Stage, mode: Mode, earlier: *const Earlier) Error!void {
    const native = try checkFixture(run, ack, stage);
    if (native.gpu != @intFromBool(mode == .gpu)) {
        return run.fail("{t}: session gpu mode {d} does not match {t}", .{ stage, native.gpu, mode });
    }
    const atlases = stage.atlases();
    if (native.created != atlases.created or native.created - native.destroyed != atlases.live) {
        return run.fail("{t}: fixture atlases created/destroyed {d}/{d}, expected {d} created and {d} live", .{
            stage, native.created, native.destroyed, atlases.created, atlases.live,
        });
    }
    if (ack.fields.boundAtlas != (stage.palette() != null)) {
        return run.fail("{t}: unexpected binding state {}", .{ stage, ack.fields.boundAtlas });
    }
    const previous = earlier.previous orelse {
        if (stage == .initial) return;
        return run.fail("{t}: no earlier acknowledgement to compare against", .{stage});
    };
    switch (stage) {
        .regen => if (std.mem.eql(i64, native.generations, (try run.nativeOf(previous, stage)).generations)) {
            return run.fail("{t}: atlas generation did not advance", .{stage});
        },
        .hide_show => {
            const before = try run.surfaceOf(previous, stage);
            const after = try run.surfaceOf(ack, stage);
            if (after.destroys <= before.destroys or after.creates <= before.creates) {
                return run.fail("{t}: surface was not recreated ({f} -> {f})", .{
                    stage, std.json.fmt(before, .{}), std.json.fmt(after, .{}),
                });
            }
        },
        .resize => {
            const before = try run.viewOf(previous, stage);
            const view = try run.viewOf(ack, stage);
            const surface = try run.surfaceOf(ack, stage);
            if (view.height == before.height or surface.height != view.height) {
                return run.fail("{t}: view/surface not resized ({f} -> {f}, surface {f})", .{
                    stage, std.json.fmt(before, .{}), std.json.fmt(view, .{}), std.json.fmt(surface, .{}),
                });
            }
        },
        else => {},
    }
    if (stage.sameSizeAs()) |name| try checkSize(run, ack, stage, name, previous, earlier);
}

/// The no-atlas control: a GPU session that never created, bound or drew an image atlas.
fn checkControlAck(run: *Run, ack: Ack, stage: Stage) Error!void {
    if (!ack.fields.noAtlasControl) return run.fail("{t}: fixture did not run as the no-atlas control", .{stage});
    const native = try checkFixture(run, ack, stage);
    if (native.gpu != 1) return run.fail("{t}: session gpu mode {d}, control requires 1", .{ stage, native.gpu });
    if (native.created != 0 or native.destroyed != 0 or native.generations.len != 0) {
        return run.fail("{t}: control touched image atlases (created {d}, destroyed {d})", .{
            stage, native.created, native.destroyed,
        });
    }
    if (ack.fields.boundAtlas) return run.fail("{t}: control reports a bound atlas", .{stage});
}

/// Identifies one acknowledgement in the log.
pub const Request = struct { package: []const u8, nonce: []const u8, mode: Mode, seq: usize, deadline: f64 };

fn findAck(run: *Run, request: Request) Error!?Ack {
    const out = try run.shell(&.{ "logcat", "-d", "-v", "raw", "-s", tag ++ ":I" }, try run.remaining(request.deadline, "logcat", 60));
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        const text = std.mem.cutPrefix(u8, line, "ACK ") orelse continue;
        const raw = parseJson(run.arena, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (!answers(raw, request)) continue;
        if (run.now() > request.deadline) {
            try run.note("late acknowledgement for sequence {d} after deadline", .{request.seq});
            run.detail = raw;
            return error.LateAck;
        }
        return Ack.init(run.arena, raw) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return run.fail("malformed acknowledgement for sequence {d}: {t}", .{ request.seq, err }),
        };
    }
    return null;
}

fn answers(raw: Value, request: Request) bool {
    if (raw != .object) return false;
    const nonce = raw.object.get("nonce") orelse return false;
    const mode = raw.object.get("mode") orelse return false;
    const seq = raw.object.get("seq") orelse return false;
    if (nonce != .string or mode != .string or seq != .number_string) return false;
    return std.mem.eql(u8, nonce.string, request.nonce) and std.mem.eql(u8, mode.string, @tagName(request.mode)) and
        request.seq == std.fmt.parseInt(usize, seq.number_string, 10) catch return false;
}

pub fn waitAck(run: *Run, request: Request) Error!Ack {
    while (true) {
        if (try findAck(run, request)) |ack| return ack;
        const pid = try run.adbText(&.{ "shell", "pidof", request.package }, try run.remaining(request.deadline, "pidof", 60), true);
        if (trim(pid).len == 0) {
            if (try findAck(run, request)) |ack| return ack;
            return run.fail("test process exited before acknowledging sequence {d}", .{request.seq});
        }
        try run.host.vtable.sleep(run.host.context, try run.remaining(request.deadline, "ACK poll", 0.2));
    }
}

pub fn broadcast(run: *Run, request: Request, stage: []const u8) Error!void {
    const seq = try std.fmt.allocPrint(run.arena, "{d}", .{request.seq});
    const out = try run.shell(&.{
        "am",          "broadcast", "-a",    action, "-p",   request.package, "--es", "nonce",
        request.nonce, "--es",      "stage", stage,  "--ei", "seq",           seq,
    }, try run.remaining(request.deadline, stage, 60));
    if (run.now() > request.deadline) return run.fail("{s}: broadcast completed after stage deadline", .{stage});
    if (std.mem.find(u8, out, "Broadcast completed") == null) {
        return run.fail("{s}: broadcast not delivered: {s}", .{ stage, trim(out) });
    }
}

pub const Options = struct {
    package: []const u8,
    stage_timeout: f64 = 30,
    lab: bool = false,
    skip_surface: bool = false,
    control: bool = false,
};

/// Everything the evidence keeps about one mode, filled in while it runs.
const ModeRun = struct {
    run: *Run,
    options: Options,
    mode: Mode,
    nonce: []const u8,
    out: []const u8,
    stages: std.ArrayList(Stage) = .empty,
    record: ObjectMap = .empty,
    entries: std.ArrayList(ObjectMap) = .empty,
    executed: usize = 0,
    pid: ?i64 = null,
    finished: bool = false,

    fn request(m: *const ModeRun, seq: usize, seconds: f64) Request {
        return .{ .package = m.options.package, .nonce = m.nonce, .mode = m.mode, .seq = seq, .deadline = m.run.now() + seconds };
    }

    fn put(m: *ModeRun, key: []const u8, value: Value) error{OutOfMemory}!void {
        try m.record.put(m.run.arena, key, value);
    }

    fn drive(m: *ModeRun) Error!void {
        const run = m.run;
        const arena = run.arena;
        const control = m.options.control;
        var wanted = m.request(0, m.options.stage_timeout);
        const component = try std.fmt.allocPrint(arena, "{s}/{s}", .{ m.options.package, activity });
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(arena, &.{
            "am",   "start", "-W",    "-S", "-n", component, "--es", "mode", @tagName(m.mode),
            "--es", "nonce", m.nonce,
        });
        if (control) try args.appendSlice(arena, &.{ "--ez", "noAtlasControl", "true" });
        const start = trim(try run.shell(args.items, try run.remaining(wanted.deadline, "initial", 60)));
        var lines: std.json.Array = .init(arena);
        var it = std.mem.splitScalar(u8, start, '\n');
        while (it.next()) |line| if (start.len != 0) try lines.append(string(std.mem.trimEnd(u8, line, "\r")));
        try m.put("start", .{ .array = lines });
        if (std.mem.find(u8, start, "Error") != null or std.mem.find(u8, start, "Status: ok") == null) {
            return run.fail("activity did not start: {s}", .{start});
        }
        var earlier: Earlier = .{};
        for (m.stages.items, 0..) |stage, seq| {
            const entry = try m.entries.addOne(arena);
            entry.* = .empty;
            try putAll(arena, entry, .{ .stage = string(@tagName(stage)), .seq = int(seq) });
            if (seq != 0) {
                wanted = m.request(seq, m.options.stage_timeout);
                try broadcast(run, wanted, @tagName(stage));
            }
            const ack = try waitAck(run, wanted);
            try entry.put(arena, "ack", ack.raw);
            m.pid = ack.fields.pid orelse m.pid;
            if (control) try checkControlAck(run, ack, stage) else try checkAck(run, ack, stage, m.mode, &earlier);
            if (stage == .rebind) try entry.put(arena, "generation_matches_replaced_atlas", .{
                .bool = std.mem.eql(i64, ack.native.?.generations, earlier.previous.?.native.?.generations),
            });
            // A lab unit keeps no screenshots.
            const screens = if (m.options.lab) null else try std.fs.path.join(arena, &.{ m.out, "screens" });
            const pixels = verifyPixels(run, ack, stage, m.mode, wanted.deadline, screens, control) catch |err| {
                if (isFailure(err)) if (run.detail) |detail| try entry.put(arena, "pixels", detail);
                return err;
            };
            try entry.put(arena, "pixels", pixels);
            try entry.put(arena, "result", string("pass"));
            m.executed += 1;
            earlier.previous = ack;
            earlier.stages.set(stage, ack);
        }
        wanted = m.request(m.stages.items.len, m.options.stage_timeout);
        try broadcast(run, wanted, "finish");
        const ack = try waitAck(run, wanted);
        m.finished = true;
        try m.put("finish", ack.raw);
        if (!ack.fields.ok) return run.fail("finish: {?s}", .{ack.fields.@"error"});
        if (control) {
            const Counts = struct { created: i64, destroyed: i64, liveAtCleanup: i64 };
            const result = ack.fields.result orelse .null;
            const counts: ?Counts = std.json.parseFromValueLeaky(Counts, arena, result, .{ .ignore_unknown_fields = true }) catch null;
            if (!ack.fields.noAtlasControl or !std.meta.eql(counts, Counts{ .created = 0, .destroyed = 0, .liveAtCleanup = 0 })) {
                return run.fail("finish: control cleanup touched image atlases: {f}", .{std.json.fmt(result, .{})});
            }
        }
        try m.put("result", string("pass"));
    }

    /// Records a failure and asks the fixture to finish. The cleanup has a budget of its own.
    fn noteFailure(m: *ModeRun, err: Error) Error!void {
        const run = m.run;
        try m.put("error", string(run.message));
        const last = if (m.entries.items.len != 0) &m.entries.items[m.entries.items.len - 1] else null;
        const failed = if (last != null and !last.?.contains("result")) last.? else &m.record;
        if (failed != &m.record) try failed.put(run.arena, "result", string("fail"));
        if (err == error.LateAck) try failed.put(run.arena, "late_ack", run.detail.?);
        if (m.finished) return;
        const wanted = m.request(m.entries.items.len + 100, 10);
        const ack = finish(run, wanted) catch |cleanup| {
            if (!isFailure(cleanup)) return cleanup;
            return m.put("finish_error", string(run.message));
        };
        try m.put("finish", ack.raw);
    }

    fn finish(run: *Run, wanted: Request) Error!Ack {
        try broadcast(run, wanted, "finish");
        return waitAck(run, wanted);
    }

    fn keepLog(m: *ModeRun) Error!void {
        // Tag filters and reused pids can catch other apps: a lab unit keeps no logcat at all.
        if (m.options.lab) return m.put("log_error", string("lab unit: logcat not kept"));
        const run = m.run;
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(run.arena, &.{ "logcat", "-d", "-v", "threadtime" });
        if (m.pid orelse 0 != 0) {
            try args.append(run.arena, try std.fmt.allocPrint(run.arena, "--pid={d}", .{m.pid.?}));
        } else try args.appendSlice(run.arena, &.{ "-s", tag ++ ":V", "Burin:V", "AndroidRuntime:E" });
        const log = run.adbRaw(args.items, .{ .any_exit = true }) catch |err| {
            if (!isFailure(err)) return err;
            return m.put("log_error", string(run.message));
        };
        defer run.gpa.free(log);
        const path = try std.fmt.allocPrint(run.arena, "{s}/logs/{s}-logcat.txt", .{ m.out, try m.label() });
        Io.Dir.cwd().writeFile(run.io, .{ .sub_path = path, .data = log }) catch |err| {
            return m.put("log_error", string(try std.fmt.allocPrint(run.arena, "cannot write {s}: {t}", .{ path, err })));
        };
    }

    fn stop(m: *ModeRun) Error!void {
        _ = m.run.shell(&.{ "am", "force-stop", m.options.package }, 60) catch |err| {
            if (!isFailure(err)) return err;
            try m.put("force_stop_error", string(m.run.message));
            try m.put("result", string("fail"));
        };
    }

    fn label(m: *const ModeRun) error{OutOfMemory}![]const u8 {
        return std.fmt.allocPrint(m.run.arena, "{t}{s}", .{ m.mode, if (m.options.control) "-control" else "" });
    }
};

pub fn runMode(run: *Run, options: Options, mode: Mode, nonce: []const u8, out: []const u8) Error!ObjectMap {
    const arena = run.arena;
    var m: ModeRun = .{ .run = run, .options = options, .mode = mode, .nonce = nonce, .out = out };
    for (std.enums.values(Stage)) |stage| {
        if (options.control and stage != .initial) continue;
        if (options.skip_surface and stage.needsSurface()) continue;
        try m.stages.append(arena, stage);
    }
    try putAll(arena, &m.record, .{
        .mode = string(@tagName(mode)),
        .control_no_atlas = Value{ .bool = options.control },
        .stages = Value.null,
        .result = string("fail"),
    });
    // An interruption still collects the log and stops the fixture before it unwinds further.
    var fatal: ?Error = null;
    m.drive() catch |err| if (isFailure(err)) {
        m.noteFailure(err) catch |e| {
            fatal = e;
        };
    } else {
        fatal = err;
    };
    try m.put("stages_executed", int(m.executed));
    try m.put("stages_planned", int(m.stages.items.len));
    m.keepLog() catch |err| {
        fatal = fatal orelse err;
    };
    m.stop() catch |err| {
        fatal = fatal orelse err;
    };
    if (fatal) |err| return err;
    const entries = try arena.alloc(Value, m.entries.items.len);
    for (entries, m.entries.items) |*value, entry| value.* = .{ .object = entry };
    try m.put("stages", try list(arena, entries));
    return m.record;
}

const usage =
    \\usage: check --adb ADB --serial S --package P --out DIR [options]
    \\       check --preflight [--lab-arm64] --adb ADB --serial S --package P
    \\       check --check-elf SO [--abi ABI]
    \\       check --add-to-apk APK NAME=FILE...
    \\  --check-elf SO     only check SO against --abi, no device
    \\  --abi ABI          arm64-v8a or x86_64 (default)
    \\  --add-to-apk APK   only add each FILE to APK as NAME, deflated, no device
    \\  --preflight        only check the target and that --package is absent
    \\  --apk APK          the fixture, hashed into the evidence
    \\  --aapt AAPT        aapt or aapt2 used to read the --apk manifest package before --install
    \\  --install          install --apk only if --package is absent; uninstall it afterwards
    \\  --lab-arm64        target a named physical arm64-v8a lab unit instead of an emulator
    \\  --modes LIST       cpu,gpu (default), cpu or gpu
    \\  --stage-timeout S  per-stage deadline in seconds (default 30)
    \\  --skip-surface     omit the hide/show and resize recovery stages
    \\  --control-no-atlas GPU session without any image atlas: initial and finish only
    \\
;

const Args = struct {
    check_elf: []const u8 = "",
    abi: Abi = .x86_64,
    adb: []const u8 = "",
    serial: []const u8 = "",
    out: []const u8 = "",
    package: []const u8 = "",
    apk: []const u8 = "",
    aapt: []const u8 = "",
    modes: []const u8 = "cpu,gpu",
    stage_timeout: f64 = 30,
    lab_arm64: bool = false,
    preflight: bool = false,
    install: bool = false,
    skip_surface: bool = false,
    control_no_atlas: bool = false,
    help: bool = false,
};

/// Where the driver writes and what it runs on.
pub const Cli = struct {
    io: Io,
    arena: Allocator,
    gpa: Allocator,
    host: Host,
    stdout: *Io.Writer,
    stderr: *Io.Writer,

    fn usageError(cli: Cli, comptime format: []const u8, args: anytype) !u8 {
        try cli.stderr.writeAll(usage);
        try cli.stderr.print("check: error: " ++ format ++ "\n", args);
        return 2;
    }
};

/// Parses `--name value`, `--name=value` and flags. Returns null after setting `problem`.
fn parseArgs(arena: Allocator, argv: []const []const u8, problem: *[]const u8) error{OutOfMemory}!?Args {
    var args: Args = .{};
    var i: usize = 0;
    next: while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        const equals = std.mem.findScalar(u8, arg, '=');
        const name = arg[0 .. equals orelse arg.len];
        inline for (@typeInfo(Args).@"struct".field_names) |field| {
            const option = comptime blk: {
                var text = ("--" ++ field)[0..].*;
                std.mem.replaceScalar(u8, &text, '_', '-');
                break :blk text;
            };
            if (std.mem.eql(u8, name, &option)) {
                const T = @FieldType(Args, field);
                if (T == bool) {
                    if (equals != null) {
                        problem.* = try std.fmt.allocPrint(arena, "{s} takes no value", .{name});
                        return null;
                    }
                    @field(args, field) = true;
                    continue :next;
                }
                const value = if (equals) |at| arg[at + 1 ..] else value: {
                    i += 1;
                    if (i == argv.len or (argv[i].len > 1 and argv[i][0] == '-')) {
                        problem.* = try std.fmt.allocPrint(arena, "{s} expects a value", .{name});
                        return null;
                    }
                    break :value argv[i];
                };
                const parsed: ?T = switch (T) {
                    []const u8 => value,
                    f64 => std.fmt.parseFloat(f64, trim(value)) catch null,
                    Abi => std.meta.stringToEnum(Abi, value),
                    else => comptime unreachable,
                };
                @field(args, field) = parsed orelse {
                    problem.* = try std.fmt.allocPrint(arena, "invalid value for {s}: '{s}'", .{ name, value });
                    return null;
                };
                continue :next;
            }
        }
        if (std.mem.eql(u8, arg, "-h")) {
            args.help = true;
            continue;
        }
        problem.* = try std.fmt.allocPrint(arena, "unrecognized argument: {s}", .{arg});
        return null;
    }
    return args;
}

/// Returns null when the list is empty, repeats a mode or names an unknown one.
fn parseModes(arena: Allocator, text: []const u8) error{OutOfMemory}!?[]const Mode {
    var modes: std.ArrayList(Mode) = .empty;
    var names = std.mem.tokenizeScalar(u8, text, ',');
    while (names.next()) |name| {
        const mode = std.meta.stringToEnum(Mode, name) orelse return null;
        if (std.mem.findScalar(Mode, modes.items, mode) != null) return null;
        try modes.append(arena, mode);
    }
    return if (modes.items.len == 0) null else modes.items;
}

/// Runs the driver and returns its exit status: 0 passed, 1 failed, 2 usage, 130 or 143 interrupted.
pub fn runCli(cli: Cli, argv: []const []const u8) !u8 {
    const arena = cli.arena;
    if (argv.len != 0 and std.mem.eql(u8, argv[0], "--add-to-apk")) {
        if (argv.len < 3) return cli.usageError("--add-to-apk requires an APK and at least one NAME=FILE", .{});
        addToApk(cli.io, arena, cli.gpa, argv[1], argv[2..]) catch |err| {
            try cli.stderr.print("cannot add to {s}: {t}\n", .{ argv[1], err });
            return 1;
        };
        return 0;
    }
    var problem: []const u8 = "";
    const args = try parseArgs(arena, argv, &problem) orelse return cli.usageError("{s}", .{problem});
    if (args.help) {
        try cli.stdout.writeAll(usage);
        return 0;
    }
    if (!std.math.isFinite(args.stage_timeout) or args.stage_timeout <= 0) {
        return cli.usageError("--stage-timeout must be finite and positive", .{});
    }
    if (args.check_elf.len != 0) {
        const data = Io.Dir.cwd().readFileAlloc(cli.io, args.check_elf, arena, .unlimited) catch |err| {
            try cli.stderr.print("{s}: {t}\n", .{ args.check_elf, err });
            return 1;
        };
        const reason = try elfProblem(arena, data, args.abi) orelse return 0;
        try cli.stderr.print("{s}: {s}\n", .{ args.check_elf, reason });
        return 1;
    }
    if (args.adb.len == 0 or args.serial.len == 0 or args.package.len == 0 or (args.out.len == 0 and !args.preflight)) {
        return cli.usageError("--adb, --serial, --package and --out are required", .{});
    }
    if (args.install and (args.apk.len == 0 or args.aapt.len == 0)) {
        return cli.usageError("--install requires --apk and --aapt", .{});
    }
    // Only a fixture install made by this run may be started, force-stopped or removed.
    if (args.lab_arm64 and (!std.mem.eql(u8, args.package, fixture_package) or !(args.install or args.preflight))) {
        return cli.usageError("--lab-arm64 requires --package {s} and --install", .{fixture_package});
    }
    const modes = try parseModes(arena, args.modes) orelse
        return cli.usageError("--modes takes cpu, gpu or cpu,gpu", .{});
    if (args.control_no_atlas and !std.mem.eql(Mode, modes, &.{.gpu})) {
        return cli.usageError("--control-no-atlas requires --modes gpu", .{});
    }
    var run: Run = .{
        .io = cli.io,
        .arena = arena,
        .gpa = cli.gpa,
        .host = cli.host,
        .adb = args.adb,
        .serial = args.serial,
    };
    if (args.preflight) {
        preflight(&run, args) catch |err| {
            if (!isFailure(err)) return err;
            const message = if (args.lab_arm64) try scrubText(arena, run.message, args.serial) else run.message;
            try cli.stderr.print("preflight: {s}\n", .{message});
            return 1;
        };
        return 0;
    }
    var driver: Driver = .{ .cli = cli, .run = &run, .args = args, .modes = modes };
    return driver.start();
}

fn preflight(run: *Run, args: Args) Error!void {
    try verifyTarget(run, args.lab_arm64);
    if (try packagePresent(run, args.package)) {
        return run.fail("{s} is already installed; refusing to replace it", .{args.package});
    }
}

/// The main run and its evidence.
const Driver = struct {
    cli: Cli,
    run: *Run,
    args: Args,
    modes: []const Mode,
    nonce: []const u8 = "",
    evidence: ObjectMap = .empty,
    records: std.ArrayList(ObjectMap) = .empty,
    passed: bool = false,

    fn redact(d: *Driver, value: Value) error{OutOfMemory}!Value {
        return if (d.args.lab_arm64) scrub(d.run.arena, value, d.args.serial) else value;
    }

    fn redactText(d: *Driver, text: []const u8) error{OutOfMemory}![]const u8 {
        return (try d.redact(string(text))).string;
    }

    fn start(d: *Driver) !u8 {
        const io = d.cli.io;
        const arena = d.run.arena;
        const args = d.args;
        const lab = args.lab_arm64;
        const cwd = Io.Dir.cwd();
        try cwd.createDirPath(io, try std.fs.path.join(arena, &.{ args.out, "logs" }));
        if (!lab) try cwd.createDirPath(io, try std.fs.path.join(arena, &.{ args.out, "screens" }));
        var random: [8]u8 = undefined;
        io.random(&random);
        d.nonce = try arena.dupe(u8, &std.fmt.bytesToHex(random, .lower));
        const note = "pixel correctness only; elapsed times are not performance data";
        try putAll(arena, &d.evidence, .{
            .serial = string(if (lab) "<lab-unit>" else args.serial),
            .package = string(args.package),
            .nonce = string(d.nonce),
            .modes = Value{ .object = .empty },
            .tolerance_lsb = int(tolerance),
            .stable_captures = int(stable_captures),
            .stage_timeout_s = try float(arena, args.stage_timeout),
            .control_no_atlas = Value{ .bool = args.control_no_atlas },
            .target = try object(arena, .{
                .kind = string(if (lab) "physical-lab-arm64" else "emulator-x86_64"),
                .note = string(if (lab) note else note ++ "; emulator GPU mode is not hardware evidence"),
            }),
            .result = string("fail"),
        });
        if (args.apk.len != 0) {
            const Sha256 = std.crypto.hash.sha2.Sha256;
            const apk = cwd.readFileAlloc(io, args.apk, d.run.gpa, .unlimited) catch |err| {
                try d.cli.stderr.print("cannot read {s}: {t}\n", .{ args.apk, err });
                return 1;
            };
            defer d.run.gpa.free(apk);
            var digest: [Sha256.digest_length]u8 = undefined;
            Sha256.hash(apk, &digest, .{});
            try d.evidence.put(arena, "apk_sha256", string(try arena.dupe(u8, &std.fmt.bytesToHex(digest, .lower))));
        }
        const status = try d.guarded();
        try d.report();
        return status;
    }

    /// The part of the run a signal unwinds instead of killing. The evidence is always written.
    fn guarded(d: *Driver) !u8 {
        const arena = d.run.arena;
        Signals.install();
        defer Signals.restore();
        var fatal: ?Error = null;
        // A signal after the last device call still counts.
        const outcome: Error!void = if (d.drive()) Signals.check() else |err| err;
        const status: u8 = if (outcome) |_| @intFromBool(!d.passed) else |err| status: {
            if (isFailure(err)) {
                try d.evidence.put(arena, "error", string(d.run.message));
                break :status 1;
            }
            if (err != error.Interrupted) {
                fatal = err;
                break :status 1;
            }
            const number = Signals.received.load(.monotonic);
            const name = if (number == @backingInt(posix.SIG.INT)) "SIGINT" else "SIGTERM";
            try d.evidence.put(arena, "error", string(try std.fmt.allocPrint(arena, "interrupted by {s}", .{name})));
            break :status @intCast(128 + number);
        };
        if (outcome) |_| {
            try d.evidence.put(arena, "result", string(if (d.passed) "pass" else "fail"));
        } else |_| {}
        const path = try std.fs.path.join(arena, &.{ d.args.out, "evidence.json" });
        const text = try std.json.Stringify.valueAlloc(arena, try d.redact(.{ .object = d.evidence }), .{
            .whitespace = .indent_2,
            .escape_unicode = true,
        });
        try Io.Dir.cwd().writeFile(d.cli.io, .{ .sub_path = path, .data = try std.mem.concat(arena, u8, &.{ text, "\n" }) });
        return fatal orelse status;
    }

    fn drive(d: *Driver) Error!void {
        const run = d.run;
        const args = d.args;
        const arena = run.arena;
        if (args.install) {
            // Only the package that cleanup will remove may be installed: check the manifest first.
            const package = try apkPackage(run, args.aapt, args.apk);
            try d.evidence.put(arena, "apk_package", string(package));
            if (!std.mem.eql(u8, package, args.package)) {
                return run.fail("APK manifest package '{s}' is not {s}", .{ package, args.package });
            }
        }
        try verifyTarget(run, args.lab_arm64);
        var device: ObjectMap = .empty;
        for ([_][]const u8{ "ro.build.version.sdk", "ro.product.model", "ro.product.cpu.abi", "ro.build.fingerprint" }) |name| {
            try device.put(arena, name, string(try run.prop(name)));
        }
        try d.evidence.put(arena, "device", .{ .object = device });
        if (args.install) {
            try freshInstall(run, args.package, args.apk, &d.evidence);
            const outcome = d.runModes();
            try uninstall(run, args.package, &d.evidence);
            try outcome;
            const uninstalled = d.evidence.get("uninstalled") orelse Value{ .bool = false };
            if (!uninstalled.bool) return run.fail("could not uninstall {s} after the run", .{args.package});
        } else try d.runModes();
        var planned: i64 = 0;
        var executed: i64 = 0;
        var passed = d.records.items.len == d.modes.len;
        for (d.records.items) |record| {
            planned += record.get("stages_planned").?.integer;
            executed += record.get("stages_executed").?.integer;
            passed = passed and std.mem.eql(u8, record.get("result").?.string, "pass");
        }
        try d.evidence.put(arena, "checks_planned", int(planned));
        try d.evidence.put(arena, "checks_executed", int(executed));
        d.passed = passed and executed > 0 and executed == planned;
    }

    fn runModes(d: *Driver) Error!void {
        const run = d.run;
        const arena = run.arena;
        const args = d.args;
        for (d.modes) |mode| {
            try verifyTarget(run, args.lab_arm64);
            const record = try runMode(run, .{
                .package = args.package,
                .stage_timeout = args.stage_timeout,
                .lab = args.lab_arm64,
                .skip_surface = args.skip_surface,
                .control = args.control_no_atlas,
            }, mode, d.nonce, args.out);
            try d.records.append(arena, record);
            try d.evidence.getPtr("modes").?.object.put(arena, @tagName(mode), .{ .object = record });
            var lines: Io.Writer.Allocating = .init(arena);
            for (record.get("stages").?.array.items) |entry| {
                std.json.Stringify.value(try d.redact(entry), .{ .escape_unicode = true }, &lines.writer) catch return error.OutOfMemory;
                lines.writer.writeByte('\n') catch return error.OutOfMemory;
            }
            const path = try std.fmt.allocPrint(arena, "{s}/logs/{t}{s}-stages.jsonl", .{
                args.out, mode, if (args.control_no_atlas) "-control" else "",
            });
            Io.Dir.cwd().writeFile(run.io, .{ .sub_path = path, .data = lines.written() }) catch |err| {
                return run.fail("cannot write {s}: {t}", .{ path, err });
            };
        }
    }

    fn report(d: *Driver) !void {
        const cli = d.cli;
        const arena = d.run.arena;
        for (d.modes[0..d.records.items.len], d.records.items) |mode, record| {
            var line: []const u8 = try std.fmt.allocPrint(arena, "{t}: {s} ({d}/{d} stages)", .{
                mode,
                record.get("result").?.string,
                record.get("stages_executed").?.integer,
                record.get("stages_planned").?.integer,
            });
            if (record.get("error")) |text| line = try std.mem.concat(arena, u8, &.{ line, " - ", text.string });
            try cli.stdout.print("{s}\n", .{try d.redactText(line)});
            if (record.get("force_stop_error")) |text| {
                try cli.stderr.print("{t}: {s}\n", .{ mode, try d.redactText(text.string) });
            }
        }
        if (d.evidence.get("error")) |text| try cli.stderr.print("error: {s}\n", .{try d.redactText(text.string)});
        try cli.stdout.print("overall{s}: {s} - evidence in {s}\n", .{
            if (d.args.control_no_atlas) " (no-atlas GPU control, not the atlas test)" else "",
            d.evidence.get("result").?.string,
            try std.fs.path.join(arena, &.{ d.args.out, "evidence.json" }),
        });
    }
};

/// Adds deflated entries to the archive a packaging tool produced, or starts one. The existing
/// entries keep their bytes. Fixed timestamps make equal inputs give equal archives.
fn addToApk(io: Io, arena: Allocator, gpa: Allocator, apk: []const u8, additions: []const []const u8) !void {
    const zip = std.zip;
    const cwd = Io.Dir.cwd();
    const old: []const u8 = cwd.readFileAlloc(io, apk, arena, .unlimited) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    var entries: []const u8 = "";
    var central: []const u8 = "";
    var count: u16 = 0;
    if (old.len != 0) {
        const at = std.mem.findLast(u8, old, &zip.end_record_sig) orelse return error.NotAnArchive;
        if (at + @sizeOf(zip.EndRecord) > old.len) return error.NotAnArchive;
        const end = old[at..];
        count = std.mem.readInt(u16, end[10..12], .little);
        const size: usize = std.mem.readInt(u32, end[12..16], .little);
        const offset: usize = std.mem.readInt(u32, end[16..20], .little);
        // This also refuses ZIP64, whose real offsets live in another record.
        if (offset + size != at) return error.UnsupportedArchive;
        entries = old[0..offset];
        central = old[offset..at];
    }
    var out: Io.Writer.Allocating = .init(arena);
    var directory: Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll(entries);
    try directory.writer.writeAll(central);
    for (additions) |addition| {
        const equals = std.mem.findScalar(u8, addition, '=') orelse return error.ExpectedNameAndFile;
        const name = addition[0..equals];
        if (name.len == 0) return error.ExpectedNameAndFile;
        if (try hasEntry(directory.written(), name)) return error.DuplicateEntry;
        const data = try cwd.readFileAlloc(io, addition[equals + 1 ..], arena, .unlimited);
        var packed_data: Io.Writer.Allocating = try .initCapacity(arena, 64);
        try deflate(gpa, &packed_data.writer, data, .raw);
        const offset = std.math.cast(u32, out.written().len) orelse return error.ArchiveTooLarge;
        // Version 2.0, no flags, deflate, 1980-01-01 00:00, checksum, sizes, name, no extra field.
        var common: [26]u8 = undefined;
        for ([_]u16{ 20, 0, 8, 0, 0x21 }, 0..) |word, i| std.mem.writeInt(u16, common[i * 2 ..][0..2], word, .little);
        std.mem.writeInt(u32, common[10..14], std.hash.Crc32.hash(data), .little);
        std.mem.writeInt(u32, common[14..18], std.math.cast(u32, packed_data.written().len) orelse return error.ArchiveTooLarge, .little);
        std.mem.writeInt(u32, common[18..22], std.math.cast(u32, data.len) orelse return error.ArchiveTooLarge, .little);
        std.mem.writeInt(u16, common[22..24], std.math.cast(u16, name.len) orelse return error.NameTooLong, .little);
        std.mem.writeInt(u16, common[24..26], 0, .little);
        try out.writer.writeAll(&zip.local_file_header_sig);
        try out.writer.writeAll(&common);
        try out.writer.writeAll(name);
        try out.writer.writeAll(packed_data.written());
        try directory.writer.writeAll(&zip.central_file_header_sig);
        // Made on Unix, so the mode in the external attributes counts.
        try directory.writer.writeInt(u16, 3 << 8 | 20, .little);
        try directory.writer.writeAll(&common);
        try directory.writer.splatByteAll(0, 6);
        try directory.writer.writeInt(u32, 0o100644 << 16, .little);
        try directory.writer.writeInt(u32, offset, .little);
        try directory.writer.writeAll(name);
        count = std.math.add(u16, count, 1) catch return error.ArchiveTooLarge;
    }
    const offset = std.math.cast(u32, out.written().len) orelse return error.ArchiveTooLarge;
    const size = std.math.cast(u32, directory.written().len) orelse return error.ArchiveTooLarge;
    try out.writer.writeAll(directory.written());
    try out.writer.writeAll(&zip.end_record_sig);
    try out.writer.splatByteAll(0, 4);
    try out.writer.writeInt(u16, count, .little);
    try out.writer.writeInt(u16, count, .little);
    try out.writer.writeInt(u32, size, .little);
    try out.writer.writeInt(u32, offset, .little);
    try out.writer.writeInt(u16, 0, .little);
    try cwd.writeFile(io, .{ .sub_path = apk, .data = out.written() });
}

fn hasEntry(central: []const u8, name: []const u8) !bool {
    var rest = central;
    while (rest.len != 0) {
        if (rest.len < 46 or !std.mem.startsWith(u8, rest, &std.zip.central_file_header_sig)) return error.UnsupportedArchive;
        const name_len: usize = std.mem.readInt(u16, rest[28..30], .little);
        const extra = @as(usize, std.mem.readInt(u16, rest[30..32], .little)) + std.mem.readInt(u16, rest[32..34], .little);
        if (rest.len < 46 + name_len + extra) return error.UnsupportedArchive;
        if (std.mem.eql(u8, rest[46..][0..name_len], name)) return true;
        rest = rest[46 + name_len + extra ..];
    }
    return false;
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    var stdout_buffer: [1024]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(init.io, &stdout_buffer);
    var stderr_buffer: [1024]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(init.io, &stderr_buffer);
    var real: RealHost = .{ .io = init.io };
    const args = try arena.alloc([]const u8, argv.len -| 1);
    for (args, argv[1..]) |*arg, text| arg.* = text;
    const status = try runCli(.{
        .io = init.io,
        .arena = arena,
        .gpa = init.gpa,
        .host = real.host(),
        .stdout = &stdout.interface,
        .stderr = &stderr.interface,
    }, args);
    try stdout.interface.flush();
    try stderr.interface.flush();
    return status;
}
