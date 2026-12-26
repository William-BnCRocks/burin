//! Offline guards for check.zig and run.sh: no device, no SDK, a fake adb only.
//!
//! Run from the repository root with a host C compiler and Zig 0.17.1 on Linux:
//! zig test tests/android_image_runtime/check_test.zig
const std = @import("std");
const check = @import("check.zig");
const Io = std.Io;
const posix = std.posix;
const testing = std.testing;
const Allocator = std.mem.Allocator;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const Value = check.Value;

const here = "tests/android_image_runtime";
const pkg = check.fixture_package;
const usb = "usb:1-1";
const max_file = Io.Limit.limited(16 << 20);

const emulator: check.Props = .{
    .@"ro.build.version.sdk" = "35",
    .@"ro.product.cpu.abi" = "x86_64",
    .@"ro.kernel.qemu" = "1",
    .@"ro.product.cpu.abilist" = "x86_64,arm64-v8a",
    .@"ro.hardware" = "ranchu",
    .@"ro.product.model" = "sdk_gphone64_x86_64",
    .@"ro.product.device" = "emu64x",
};
const phone: check.Props = .{
    .@"ro.build.version.sdk" = "35",
    .@"ro.product.cpu.abi" = "arm64-v8a",
    .@"ro.product.cpu.abilist" = "arm64-v8a",
    .@"ro.hardware" = "tensor",
    .@"ro.product.model" = "Lab Phone",
    .@"ro.product.device" = "labphone",
    .@"ro.build.characteristics" = "nosdcard",
};

/// Only tests that provide a synthetic control frame can complete a mode.
const fake_adb =
    \\#!/bin/sh
    \\echo "$*" >> "$FAKE_DIR/log"
    \\eval "last=\${$#}"
    \\pause_operation() {
    \\    trap 'exit 99' INT TERM
    \\    touch "$FAKE_DIR/$1"
    \\    tries=0
    \\    while [ ! -f "$FAKE_DIR/resume" ]; do
    \\        tries=$((tries + 1))
    \\        [ "$tries" -lt 500 ] || exit 98
    \\        sleep 0.02
    \\    done
    \\}
    \\case "$*" in
    \\    *" get-state") echo device; exit 0 ;;
    \\    *" get-devpath") echo "$FAKE_DEVPATH"; exit 0 ;;
    \\    *" shell getprop "*) sed -n "s/^$last=//p" "$FAKE_DIR/props"; exit 0 ;;
    \\    *"pm list packages"*) [ -f "$FAKE_DIR/list_fail" ] && exit 1
    \\        [ -f "$FAKE_DIR/present" ] && echo "package:$FAKE_PACKAGE"; exit 0 ;;
    \\    *" install "*) [ -n "$FAKE_INSTALL_FAIL" ] && exit 1
    \\        [ -n "$FAKE_SLOW_INSTALL" ] && pause_operation installing
    \\        touch "$FAKE_DIR/present"
    \\        [ -n "$FAKE_LIST_FAIL_AFTER_INSTALL" ] && touch "$FAKE_DIR/list_fail"; exit 0 ;;
    \\    *" uninstall "*) [ -n "$FAKE_SLOW_UNINSTALL" ] && pause_operation uninstalling
    \\        [ -n "$FAKE_UNINSTALL_FAIL" ] && exit 1; rm -f "$FAKE_DIR/present"; exit 0 ;;
    \\    *" shell am force-stop "*) [ -f "$FAKE_DIR/stop_fail" ] && { echo denied >&2; exit 7; } ;;
    \\    *" shell am start "*) [ -n "$FAKE_HANG_ON_START" ] && { touch "$FAKE_DIR/started"; exec sleep 30; } ;;
    \\esac
    \\if [ -f "$FAKE_DIR/frame" ]; then
    \\    case "$*" in
    \\        *" shell am start "*)
    \\            while [ "$#" -gt 1 ] && [ "$1" != nonce ]; do shift; done
    \\            sed "s/NONCE/$2/g" "$FAKE_DIR/initial" > "$FAKE_DIR/ack"
    \\            echo "Status: ok"; exit 0 ;;
    \\        *" shell am broadcast "*)
    \\            while [ "$#" -gt 1 ] && [ "$1" != nonce ]; do shift; done
    \\            sed "s/NONCE/$2/g" "$FAKE_DIR/finish" > "$FAKE_DIR/ack"
    \\            echo "Broadcast completed"; exit 0 ;;
    \\        *" shell logcat "*) cat "$FAKE_DIR/ack"; exit 0 ;;
    \\        *" exec-out screencap") cat "$FAKE_DIR/frame"; exit 0 ;;
    \\        *" logcat "*|*" shell am force-stop "*) exit 0 ;;
    \\    esac
    \\fi
    \\echo "error: device '$2' refused" >&2
    \\exit 1
    \\
;
/// Prints a badging line naming $FAKE_AAPT_PACKAGE (default the fixture), or $FAKE_AAPT_OUTPUT verbatim.
const fake_aapt =
    \\#!/bin/sh
    \\echo "aapt $*" >> "$FAKE_DIR/aapt_log"
    \\[ "$1" = link ] && exit 0
    \\[ "$1 $2" = "dump badging" ] || exit 2
    \\[ -n "$FAKE_AAPT_FAIL" ] && exit 1
    \\if [ -n "$FAKE_AAPT_OUTPUT" ]; then printf '%s\n' "$FAKE_AAPT_OUTPUT"; exit 0; fi
    \\echo "package: name='${FAKE_AAPT_PACKAGE:-$FAKE_PACKAGE}' versionCode='1' versionName='1'"
    \\echo "sdkVersion:'30'"
    \\
;
/// Stands in for every build tool of run.sh. The compiler for the checker hands out the real one.
const fake_tool =
    \\#!/bin/sh
    \\case "$1" in version) echo 0.17.1 ;; esac
    \\while [ "$#" -gt 1 ]; do
    \\    case "$1" in
    \\        --prefix) mkdir -p "$2/lib"; touch "$2/lib/libburin.a" ;;
    \\        --output) touch "$2/classes.dex" ;;
    \\        --out) touch "$2" ;;
    \\        -o) cp "$FAKE_DIR/lib.so" "$2" ;;
    \\        -femit-bin=*/check) cp "$FAKE_DIR/driver" "${1#-femit-bin=}" ;;
    \\    esac
    \\    shift
    \\done
    \\
;

/// Runs the actual callback and ACK serializer with a stand-in for the JNI string sink.
const jni =
    \\#define JNIEXPORT
    \\#define JNICALL
    \\typedef long long jlong;
    \\typedef int jint;
    \\typedef unsigned char jboolean;
    \\typedef float jfloat;
    \\typedef void *jobject, *jstring;
    \\typedef const struct Methods *JNIEnv;
    \\struct Methods { jstring (*NewStringUTF)(JNIEnv *, const char *); };
    \\
;
const probe =
    \\#include "atlas_runtime.c"
    \\static BurinMobileRuntime rt;
    \\const BurinMobileRuntime *burin_android_session_runtime_state(const BurinAndroidSession *s) { return &rt; }
    \\uint8_t burin_android_session_is_gpu_mode(const BurinAndroidSession *s) { return 1; }
    \\const uint8_t *burin_image_atlas_pixels_rgba(const BurinImageAtlasHandle *a, uint32_t *w,
    \\                                            uint32_t *h, uint32_t *gen) { abort(); }
    \\static jstring report(JNIEnv *env, const char *json) { puts(json); return NULL; }
    \\int main(void) {
    \\    struct Methods methods = {report};
    \\    JNIEnv env = &methods;
    \\    Fixture f = {0};
    \\    unsigned width, height;
    \\    while (scanf("%u%u%f%d", &width, &height, &rt.scale_factor, &f.has_regions) == 4) {
    \\        rt.width = (uint32_t)((float)width / rt.scale_factor);
    \\        rt.height = (uint32_t)((float)height / rt.scale_factor);
    \\        FIXTURE(info)(&env, NULL, (jlong)(intptr_t)&f);
    \\        const BurinInstance *draw = NULL;
    \\        uint32_t n = 0;
    \\        atlas_on_frame(&f, 0, rt.width, rt.height, rt.scale_factor, 0, NULL, &draw, &n);
    \\        if (n != (f.has_regions ? 4U : 2U)) return 1;
    \\        for (uint32_t i = 0; i < n; i++) {
    \\            const float *r = draw[i].rect;
    \\            printf("[%g,%g,%g,%g]\n", r[0], r[1], r[2], r[3]);
    \\        }
    \\    }
    \\}
    \\
;

fn contains(text: []const u8, part: []const u8) bool {
    return std.mem.find(u8, text, part) != null;
}

fn expectContains(text: []const u8, part: []const u8) !void {
    if (contains(text, part)) return;
    std.debug.print("missing \"{s}\" in: {s}\n", .{ part, text });
    return error.TestExpectedText;
}

/// Follows object keys.
fn at(value: Value, path: []const []const u8) !Value {
    var found = value;
    for (path) |key| {
        if (found != .object) return error.TestNotAnObject;
        found = found.object.get(key) orelse {
            std.debug.print("missing key {s}\n", .{key});
            return error.TestMissingKey;
        };
    }
    return found;
}

fn number(value: Value) !f64 {
    return switch (value) {
        .integer => |n| @floatFromInt(n),
        .number_string => |text| std.fmt.parseFloat(f64, text),
        else => error.TestNotANumber,
    };
}

fn expectJson(expected: Value, actual: Value) !void {
    const gpa = testing.allocator;
    const a = try std.json.Stringify.valueAlloc(gpa, expected, .{});
    defer gpa.free(a);
    const b = try std.json.Stringify.valueAlloc(gpa, actual, .{});
    defer gpa.free(b);
    try expectEqualStrings(a, b);
}

fn commandName(argv: []const []const u8) []const u8 {
    return if (std.mem.eql(u8, argv[3], "shell")) argv[4] else argv[3];
}

/// A clock that only moves when told to, and an adb that follows a script of expected calls.
const Script = struct {
    time: f64 = 0,
    steps: []const Step = &.{},
    calls: usize = 0,
    problem: ?[]const u8 = null,
    /// Charged to every evaluation.
    evaluation: f64 = 0,

    const Step = struct {
        /// adb command, or the shell command.
        name: []const u8,
        budget: f64,
        elapsed: f64 = 0,
        reply: union(enum) { text: []const u8, timeout } = .{ .text = "" },
    };

    fn host(script: *Script) check.Host {
        return .{ .context = script, .vtable = &.{ .now = now, .sleep = sleep, .exec = exec } };
    }

    fn now(context: *anyopaque) f64 {
        const script: *Script = @ptrCast(@alignCast(context));
        return script.time;
    }

    fn sleep(context: *anyopaque, seconds: f64) error{Interrupted}!void {
        const script: *Script = @ptrCast(@alignCast(context));
        script.time += seconds;
    }

    fn exec(context: *anyopaque, gpa: Allocator, command: check.Command) anyerror!check.Output {
        const script: *Script = @ptrCast(@alignCast(context));
        defer script.calls += 1;
        if (script.calls >= script.steps.len) {
            script.problem = "more calls than expected";
            return error.UnexpectedCall;
        }
        const step = script.steps[script.calls];
        if (!std.mem.eql(u8, step.name, commandName(command.argv))) script.problem = "wrong command";
        if (step.budget != command.timeout) script.problem = "wrong timeout";
        script.time += step.elapsed;
        return switch (step.reply) {
            .timeout => error.TimedOut,
            .text => |text| .{ .code = 0, .stdout = try gpa.dupe(u8, text), .stderr = try gpa.dupe(u8, "") },
        };
    }

    /// Every expected call was made with its exact timeout, and no other.
    fn done(script: *const Script) !void {
        if (script.problem) |text| {
            std.debug.print("call {d}: {s}\n", .{ script.calls, text });
            return error.TestUnexpectedCall;
        }
        try expectEqual(script.steps.len, script.calls);
    }
};

fn evaluateSlowly(run: *check.Run, frame: check.Frame, ack: check.Ack, stage: check.Stage, mode: check.Mode, control: bool) check.Error!check.Verdict {
    const script: *Script = @ptrCast(@alignCast(run.host.context));
    script.time += script.evaluation;
    return check.evaluateFrame(run, frame, ack, stage, mode, control);
}

const control_ack =
    \\{"nonce":"n","mode":"gpu","seq":0,"ok":true,"boundAtlas":false,"noAtlasControl":true,
    \\"view":{"width":48,"height":64,"top":0,"left":0},
    \\"native":{"width":48,"height":64,"scale":1,"gpu":1,"lastError":null,"created":0,"destroyed":0,
    \\"generations":[],"background":[200,180,150,255],"footer":[60,90,120,255],"tint":[1,1,1,1],"palettes":{},
    \\"layout":{"width":48,"height":64,"normal":[4,18],"multiply":[26,18],"quadTop":12,"quadHeight":21,
    \\"footerTop":43,"footerHeight":5}}}
;

/// A capture whose rows 43 to 47 show the footer and all others the background.
fn controlFrame(arena: Allocator) ![]u8 {
    var raw: std.ArrayList(u8) = .empty;
    for ([_]u32{ 48, 64, 1 }) |word| try raw.appendSlice(arena, &std.mem.toBytes(std.mem.nativeToLittle(u32, word)));
    for (0..64) |row| for (0..48) |_| {
        try raw.appendSlice(arena, if (row >= 43 and row < 48) &.{ 60, 90, 120, 255 } else &.{ 200, 180, 150, 255 });
    };
    return raw.items;
}

/// The control acknowledgement on one log line, with some fields replaced or added.
fn controlLine(arena: Allocator, changes: anytype) ![]const u8 {
    var ack = try check.parseJson(arena, control_ack);
    inline for (@typeInfo(@TypeOf(changes)).@"struct".field_names) |name| {
        try ack.object.put(arena, name, try check.parseJson(arena, @field(changes, name)));
    }
    return std.fmt.allocPrint(arena, "ACK {f}\n", .{std.json.fmt(ack, .{})});
}

const zero_result = "{\"created\":0,\"destroyed\":0,\"liveAtCleanup\":0}";

/// The control acknowledgement and capture under a scripted clock whose stage deadline is 1.
const Deadline = struct {
    arena_state: std.heap.ArenaAllocator,
    script: Script = .{},
    run: check.Run,
    ack: check.Ack,
    raw: []const u8,
    line: []const u8,
    tmp: testing.TmpDir,
    screens: []const u8,

    fn init(d: *Deadline) !void {
        d.arena_state = .init(testing.allocator);
        errdefer d.arena_state.deinit();
        const arena = d.arena_state.allocator();
        d.script = .{};
        d.run = .{
            .io = testing.io,
            .arena = arena,
            .gpa = testing.allocator,
            .host = d.script.host(),
            .adb = "adb",
            .serial = "LAB123",
        };
        d.ack = try .init(arena, try check.parseJson(arena, control_ack));
        d.raw = try controlFrame(arena);
        d.line = try controlLine(arena, .{});
        d.tmp = testing.tmpDir(.{});
        errdefer d.tmp.cleanup();
        d.screens = try d.tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    }

    fn deinit(d: *Deadline) void {
        d.tmp.cleanup();
        d.arena_state.deinit();
    }

    fn pixels(d: *Deadline, screens: ?[]const u8) check.Error!Value {
        return check.verifyPixels(&d.run, d.ack, .initial, .gpu, 1, screens, true);
    }

    fn captureStep(d: *const Deadline, budget: f64, elapsed: f64) Script.Step {
        return .{ .name = "exec-out", .budget = budget, .elapsed = elapsed, .reply = .{ .text = d.raw } };
    }

    fn request(seq: usize) check.Request {
        return .{ .package = pkg, .nonce = "n", .mode = .gpu, .seq = seq, .deadline = 1 };
    }

    fn runControl(d: *Deadline, steps: []const Script.Step) !Value {
        d.script.steps = steps;
        const record = try check.runMode(&d.run, .{
            .package = pkg,
            .stage_timeout = 1,
            .lab = true,
            .control = true,
        }, .gpu, "n", d.screens);
        try d.script.done();
        return .{ .object = record };
    }

    fn detail(d: *const Deadline, path: []const []const u8) !Value {
        return at(d.run.detail orelse return error.TestNoDetail, path);
    }
};

test "Geometry: callback and oracle agree" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const root = try Io.Dir.cwd().realPathFileAlloc(io, ".", arena);
    try tmp.dir.writeFile(io, .{ .sub_path = "jni.h", .data = jni });
    try tmp.dir.writeFile(io, .{ .sub_path = "probe.c", .data = probe });
    try runTool(arena, &.{
        zigPath(),     "build-obj",   "-j2",   here ++ "/frame.zig",
        "-O",          "ReleaseSafe", "-fPIC", try std.fmt.allocPrint(arena, "-femit-bin={s}/frame.o", .{dir}),
        "--cache-dir", ".zig-cache",
    }, .inherit);
    try runTool(arena, &.{
        "cc",                                                          "-std=c11",
        "-Wall",                                                       "-Wextra",
        "-Werror",                                                     "-Wno-unused-parameter",
        "-ffunction-sections",                                         "-Wl,--gc-sections",
        "-I.",                                                         try std.fmt.allocPrint(arena, "-I{s}/" ++ here, .{root}),
        try std.fmt.allocPrint(arena, "-I{s}/hosts/android", .{root}), try std.fmt.allocPrint(arena, "-I{s}/include", .{root}),
        "probe.c",                                                     "frame.o",
        "-o",                                                          "probe",
    }, .{ .dir = tmp.dir });

    const Size = struct { w: u32, full: u32, density: f64 };
    var sizes: std.ArrayList(Size) = .empty;
    try sizes.appendSlice(arena, &.{
        .{ .w = 400, .full = 800, .density = 1 },   .{ .w = 1081, .full = 2101, .density = 2.625 },
        .{ .w = 800, .full = 360, .density = 1 },   .{ .w = 641, .full = 321, .density = 1.5 },
        .{ .w = 48, .full = 64, .density = 1 },     .{ .w = 72, .full = 96, .density = 1.5 },
        .{ .w = 24, .full = 32, .density = 1 },     .{ .w = 1050, .full = 2100, .density = 2.625 },
        .{ .w = 352, .full = 880, .density = 1.1 }, .{ .w = 1080, .full = 1920, .density = 2.4 },
    });
    var prng: std.Random.DefaultPrng = .init(197);
    const random = prng.random();
    for (0..20) |_| try sizes.append(arena, .{
        .w = random.intRangeLessThan(u32, 120, 2400),
        .full = random.intRangeLessThan(u32, 160, 2400),
        .density = ([_]f64{ 1, 1.25, 1.5, 2.625, 3.5 })[random.uintLessThan(usize, 5)],
    });
    var cases: std.ArrayList(Geometry) = .empty;
    var input: Io.Writer.Allocating = .init(arena);
    for (sizes.items) |size| for ([_]u32{ size.full, size.full * 7 / 10, size.full, size.full * 7 / 10 }) |h| {
        for ([_]bool{ false, true }) |control| {
            try cases.append(arena, .{ .w = size.w, .h = h, .density = size.density, .control = control });
            try input.writer.print("{d} {d} {d} {d}\n", .{ size.w, h, size.density, @intFromBool(!control) });
        }
    };
    try tmp.dir.writeFile(io, .{ .sub_path = "input", .data = input.written() });
    const stdin = try tmp.dir.openFile(io, "input", .{});
    defer stdin.close(io);
    const stdout = try tmp.dir.createFile(io, "output", .{});
    defer stdout.close(io);
    var child = try std.process.spawn(io, .{
        .argv = &.{try std.fmt.allocPrint(arena, "{s}/probe", .{dir})},
        .stdin = .{ .file = stdin },
        .stdout = .{ .file = stdout },
    });
    try expect((try child.wait(io)).success());
    const output = try tmp.dir.readFileAlloc(io, "output", arena, max_file);
    var lines = std.mem.tokenizeScalar(u8, output, '\n');

    var script: Script = .{};
    var run: check.Run = .{ .io = io, .arena = arena, .gpa = testing.allocator, .host = script.host(), .adb = "adb", .serial = "s" };
    // A control case follows its atlas case, so the same kind and mode at the previous height is two
    // cases back. Each size contributes eight cases.
    var checked: usize = 0;
    for (cases.items, 0..) |*case, i| {
        case.native = try check.parseJson(arena, lines.next() orelse return error.TestShortOutput);
        const count: usize = if (case.control) 2 else 4;
        const boxes = try arena.alloc(Box, count);
        for (boxes) |*box| box.* = try std.json.parseFromSliceLeaky(Box, arena, lines.next().?, .{});
        case.boxes = boxes;
        const previous: ?Geometry = if (i % 8 >= 2) cases.items[i - 2] else null;
        const modes: []const check.Mode = if (case.control) &.{.gpu} else &.{ .cpu, .gpu };
        for (modes) |mode| {
            case.expectAgreement(&run, mode, previous) catch |err| {
                std.debug.print("{d}x{d} density {d} control {} {t}: {s}\n", .{ case.w, case.h, case.density, case.control, mode, run.message });
                return err;
            };
            checked += 1;
        }
    }
    try expectEqual(30 * 4 * 3, checked);
    try expect(lines.next() == null);
}

/// Left, top, width and height in logical units.
const Box = [4]f64;

const Geometry = struct {
    w: u32,
    h: u32,
    density: f64,
    control: bool,
    native: Value = .null,
    boxes: []const Box = &.{},

    /// Classifies pixel centers against the emitted boxes, independently of sampling.
    const Synthetic = struct {
        boxes: []const Box,
        colors: [4]check.Rgb,
        sx: f64,
        sy: f64,

        pub fn rgb(s: Synthetic, x: i64, y: i64) ?check.Rgb {
            const lx = (@as(f64, @floatFromInt(x - 7)) + 0.5) / s.sx;
            const ly = (@as(f64, @floatFromInt(y - 13)) + 0.5) / s.sy;
            var color: check.Rgb = .{ 0, 0, 0 };
            for (s.boxes, s.colors[0..s.boxes.len]) |box, candidate| {
                if (box[0] < lx and lx < box[0] + box[2] and box[1] < ly and ly < box[1] + box[3]) color = candidate;
            }
            return color;
        }
    };

    fn expectAgreement(case: Geometry, run: *check.Run, mode: check.Mode, previous: ?Geometry) !void {
        const arena = run.arena;
        const view: check.View = .{ .width = @intCast(case.w), .height = @intCast(case.h), .left = 7, .top = 13 };
        var ack = try check.Ack.init(arena, try check.parseJson(arena, try std.fmt.allocPrint(
            arena,
            "{{\"ok\":true,\"view\":{f},\"native\":{f}}}",
            .{ std.json.fmt(view, .{}), std.json.fmt(case.native, .{}) },
        )));
        const native = &ack.native.?;
        native.gpu = @intFromBool(mode == .gpu);
        const w: f64 = @floatFromInt(case.w);
        const h: f64 = @floatFromInt(case.h);
        const density: f64 = @as(f32, @floatCast(case.density));
        const logical = [2]f64{ @floatFromInt(native.width), @floatFromInt(native.height) };
        try expectEqual(Box{ 0, 0, logical[0], logical[1] }, case.boxes[0]);
        if (case.w == 352 and case.h == 880) try expectEqual(Box{ 0, 0, 320, 800 }, case.boxes[0]);
        if (case.w == 1080 and case.h == 1920) try expectEqual(Box{ 0, 0, 449, 799 }, case.boxes[0]);
        const layout = native.layout;
        const footer_top: f64 = @floatFromInt(layout.footerTop);
        const bar: f64 = @floatFromInt(layout.footerHeight);
        try expectEqual(Box{ 0, footer_top, logical[0], bar }, case.boxes[1]);
        const quads = [_][2]i32{ layout.normal, layout.multiply };
        for (case.boxes[2..], quads[0 .. case.boxes.len - 2]) |box, quad| {
            try expectEqual(Box{
                @floatFromInt(quad[0]), @floatFromInt(layout.quadTop),
                @floatFromInt(quad[1]), @floatFromInt(layout.quadHeight),
            }, box);
        }
        const points = try check.samplePoints(run, native.*, view);
        try expectEqual(26, points.len);
        var counts: std.EnumArray(check.Region, usize) = .initFill(0);
        for (points, 0..) |point, i| {
            counts.getPtr(point.region).* += 1;
            for (points[0..i]) |other| try expect(point.x != other.x or point.y != other.y);
            try expect(7 <= point.x and point.x < case.w + 7 and 13 <= point.y and point.y < case.h + 13);
        }
        try expectEqual([4]usize{ 9, 9, 5, 3 }, counts.values);

        const want = try check.expectations(run, .initial, mode, native.*, case.control);
        var frame: Synthetic = .{
            .boxes = case.boxes,
            .colors = .{
                want.get(.background)[0].rgb, want.get(.footer)[0].rgb,
                want.get(.normal)[0].rgb,     want.get(.multiply)[0].rgb,
            },
            .sx = if (mode == .gpu) w / case.boxes[0][2] else density,
            .sy = if (mode == .gpu) h / case.boxes[0][3] else density,
        };
        try expect((try check.evaluateWith(run, frame, ack, .initial, mode, case.control)).pass());
        try expectEqual(check.Point{
            .region = .footer,
            .x = 7 + @as(i64, @trunc(logical[0] * 0.75 * frame.sx)),
            .y = 13 + @as(i64, @trunc((footer_top + bar / 2) * frame.sy)),
        }, points[points.len - 1]);
        if (previous) |old| {
            const old_h: f64 = @floatFromInt(old.h);
            for ([_]f64{ 1, h / old_h }) |stretch| {
                frame.boxes = old.boxes;
                frame.sx = if (mode == .gpu) w / old.boxes[0][2] else density;
                frame.sy = (if (mode == .gpu) old_h / old.boxes[0][3] else density) * stretch;
                try expect(!(try check.evaluateWith(run, frame, ack, .initial, mode, case.control)).pass());
            }
        }
        var bad = native.*;
        bad.layout.footerTop = layout.quadTop + layout.quadHeight;
        try testing.expectError(error.Failure, check.samplePoints(run, bad, view));
    }
};

test "Deadlines: insufficient space and stale size fail explicitly" {
    var d: Deadline = undefined;
    try d.init();
    defer d.deinit();
    var native = d.ack.native.?;
    native.layout.quadHeight = 2;
    var view = d.ack.fields.view.?;
    try testing.expectError(error.Failure, check.samplePoints(&d.run, native, view));
    try expectContains(d.run.message, "distinct");
    view.height = 80;
    try testing.expectError(error.Failure, check.samplePoints(&d.run, native, view));
    try expectContains(d.run.message, "inconsistent");
}

test "Deadlines: capture boundary" {
    var d: Deadline = undefined;
    try d.init();
    defer d.deinit();
    d.script.steps = &.{ d.captureStep(1, 0.25), d.captureStep(0.75, 0.75) };
    try expect((try at(try d.pixels(null), &.{"pass"})).bool);
    try testing.expectError(error.Failure, d.pixels(null));
    try expectContains(d.run.message, "deadline");
    try d.script.done();
}

test "Deadlines: late match keeps evidence" {
    var d: Deadline = undefined;
    try d.init();
    defer d.deinit();
    const arena = d.run.arena;
    d.script.steps = &.{ d.captureStep(1, 0.25), d.captureStep(0.75, 0.751) };
    try testing.expectError(error.Failure, d.pixels(d.screens));
    try d.script.done();
    try expectContains(d.run.message, "deadline");
    try expect(!(try d.detail(&.{"pass"})).bool);
    try expectEqual(2, (try d.detail(&.{"captures"})).integer);
    try expectEqual(26, (try d.detail(&.{"samples"})).array.items.len);
    try expectEqual(2, (try d.detail(&.{"history"})).array.items.len);
    const regions = (try d.detail(&.{"regions"})).object;
    try expectEqual(4, regions.count());
    for (regions.values()) |region| try expect((try at(region, &.{"matched"})) == .string);
    const name = (try d.detail(&.{"screenshot"})).string;
    try expectEqualStrings("gpu-control-initial-fail.screencap.gz", name);
    const file = try d.tmp.dir.readFileAlloc(testing.io, name, arena, max_file);
    var input: Io.Reader = .fixed(file);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var unzip: std.compress.flate.Decompress = .init(&input, .gzip, &window);
    try testing.expectEqualSlices(u8, d.raw, try unzip.reader.allocRemaining(arena, max_file));
}

test "Deadlines: single match at deadline cannot start second capture" {
    var d: Deadline = undefined;
    try d.init();
    defer d.deinit();
    d.script.steps = &.{d.captureStep(1, 1)};
    try testing.expectError(error.Failure, d.pixels(null));
    try expectContains(d.run.message, "deadline");
    try expectEqual(1, (try d.detail(&.{"captures"})).integer);
    try expect(!(try d.detail(&.{"pass"})).bool);
    try d.script.done();
}

test "Deadlines: timeout retains previous frame" {
    var d: Deadline = undefined;
    try d.init();
    defer d.deinit();
    d.script.steps = &.{ d.captureStep(1, 0.75), .{ .name = "exec-out", .budget = 0.25, .reply = .timeout } };
    try testing.expectError(error.Failure, d.pixels(d.screens));
    try expectContains(d.run.message, "timed out");
    try expectEqual(1, (try d.detail(&.{"captures"})).integer);
    try d.tmp.dir.access(testing.io, (try d.detail(&.{"screenshot"})).string, .{});
    try d.script.done();
}

test "Deadlines: evaluation counts and lab has no screenshot" {
    var d: Deadline = undefined;
    try d.init();
    defer d.deinit();
    d.run.evaluate = evaluateSlowly;
    d.script.evaluation = 0.125;
    d.script.steps = &.{ d.captureStep(1, 0.25), d.captureStep(0.625, 0.625) };
    try testing.expectError(error.Failure, d.pixels(null));
    try expect((try d.detail(&.{"screenshot"})) == .null);
    try expectEqual(2, (try d.detail(&.{"captures"})).integer);
    try d.script.done();
}

test "Deadlines: ack boundary and late exit race" {
    var d: Deadline = undefined;
    try d.init();
    defer d.deinit();
    for ([_]bool{ true, false }) |retry| for ([_]f64{ 1, 1.001 }) |end| {
        const steps = [_]Script.Step{
            .{ .name = "logcat", .budget = 1, .elapsed = 0.25 },
            .{ .name = "pidof", .budget = 0.75, .elapsed = 0.25 },
            .{ .name = "logcat", .budget = if (retry) 0.5 else 1, .elapsed = if (retry) end - 0.5 else end, .reply = .{ .text = d.line } },
        };
        d.script = .{ .steps = steps[if (retry) 0 else 2..] };
        const result = check.waitAck(&d.run, Deadline.request(0));
        if (end == 1) {
            try expectJson(d.ack.raw, (try result).raw);
        } else {
            try testing.expectError(error.LateAck, result);
            try expectContains(d.run.message, "late acknowledgement");
            try expectJson(d.ack.raw, d.run.detail.?);
        }
        try d.script.done();
    };
}

test "Deadlines: poll sleep cannot start another call" {
    var d: Deadline = undefined;
    try d.init();
    defer d.deinit();
    d.script = .{ .time = 0.875, .steps = &.{
        .{ .name = "logcat", .budget = 0.125 },
        .{ .name = "pidof", .budget = 0.125, .reply = .{ .text = "12" } },
    } };
    try testing.expectError(error.Failure, check.waitAck(&d.run, Deadline.request(0)));
    try expectContains(d.run.message, "deadline");
    try expectEqual(1, d.script.time);
    try d.script.done();
}

test "Deadlines: broadcast at deadline leaves no time for ack" {
    var d: Deadline = undefined;
    try d.init();
    defer d.deinit();
    d.script.steps = &.{.{ .name = "am", .budget = 1, .elapsed = 1, .reply = .{ .text = "Broadcast completed" } }};
    try check.broadcast(&d.run, Deadline.request(6), "resize");
    try testing.expectError(error.Failure, check.waitAck(&d.run, Deadline.request(6)));
    try testing.expectStringStartsWith(d.run.message, "logcat");
    try expectContains(d.run.message, "deadline");
    try d.script.done();
}

test "Deadlines: broadcast completion" {
    var d: Deadline = undefined;
    try d.init();
    defer d.deinit();
    d.script = .{ .time = 0.75, .steps = &.{
        .{ .name = "am", .budget = 0.25, .elapsed = 0.5, .reply = .{ .text = "Broadcast completed" } },
    } };
    try testing.expectError(error.Failure, check.broadcast(&d.run, Deadline.request(6), "resize"));
    try expectContains(d.run.message, "deadline");
    try d.script.done();
}

test "Deadlines: late ack fails stage and cleanup has own budget" {
    var d: Deadline = undefined;
    try d.init();
    defer d.deinit();
    const cleanup = try controlLine(d.run.arena, .{ .seq = "101" });
    // The script holds no capture, and the force-stop is the last call.
    const record = try d.runControl(&.{
        .{ .name = "am", .budget = 1, .elapsed = 0.25, .reply = .{ .text = "Status: ok" } },
        .{ .name = "logcat", .budget = 0.75, .elapsed = 1, .reply = .{ .text = d.line } },
        .{ .name = "am", .budget = 10, .elapsed = 0.25, .reply = .{ .text = "Broadcast completed" } },
        .{ .name = "logcat", .budget = 9.75, .reply = .{ .text = cleanup } },
        .{ .name = "am", .budget = 60 },
    });
    try expectEqualStrings("fail", (try at(record, &.{"result"})).string);
    try expectEqual(0, (try at(record, &.{"stages_executed"})).integer);
    try expectJson(d.ack.raw, try at((try at(record, &.{"stages"})).array.items[0], &.{"late_ack"}));
    try expectJson(try check.parseJson(d.run.arena, cleanup[4..]), try at(record, &.{"finish"}));
}

test "Deadlines: stop timeout keeps late ack and primary failure" {
    var d: Deadline = undefined;
    try d.init();
    defer d.deinit();
    const record = try d.runControl(&.{
        .{ .name = "am", .budget = 1, .elapsed = 0.25, .reply = .{ .text = "Status: ok" } },
        .{ .name = "logcat", .budget = 0.75, .elapsed = 1, .reply = .{ .text = d.line } },
        .{ .name = "am", .budget = 10, .reply = .{ .text = "Broadcast completed" } },
        .{ .name = "logcat", .budget = 10, .reply = .{ .text = try controlLine(d.run.arena, .{ .seq = "101" }) } },
        .{ .name = "am", .budget = 60, .reply = .timeout },
    });
    try expectEqualStrings("fail", (try at(record, &.{"result"})).string);
    try expectContains((try at(record, &.{"error"})).string, "late acknowledgement");
    try expectJson(d.ack.raw, try at((try at(record, &.{"stages"})).array.items[0], &.{"late_ack"}));
    try expectContains((try at(record, &.{"force_stop_error"})).string, "am force-stop " ++ pkg ++ " timed out");
}

test "Deadlines: launch and finish share each stage budget" {
    var d: Deadline = undefined;
    try d.init();
    defer d.deinit();
    const finish = try controlLine(d.run.arena, .{ .seq = "1", .result = zero_result });
    const record = try d.runControl(&.{
        .{ .name = "am", .budget = 1, .elapsed = 0.25, .reply = .{ .text = "Status: ok" } },
        .{ .name = "logcat", .budget = 0.75, .elapsed = 0.25, .reply = .{ .text = d.line } },
        d.captureStep(0.5, 0),
        d.captureStep(0.5, 0),
        .{ .name = "am", .budget = 1, .elapsed = 0.25, .reply = .{ .text = "Broadcast completed" } },
        .{ .name = "logcat", .budget = 0.75, .elapsed = 0.25, .reply = .{ .text = finish } },
        .{ .name = "am", .budget = 60 },
    });
    try expectEqualStrings("pass", (try at(record, &.{"result"})).string);
    try expectEqual(1, (try at(record, &.{"stages_executed"})).integer);
    try expectJson(try check.parseJson(d.run.arena, finish[4..]), try at(record, &.{"finish"}));
}

test "Target: emulator default" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectEqual(null, try check.targetProblem(arena, "emulator-5554", emulator, false, ""));
    var props = emulator;
    props.@"ro.kernel.qemu" = "";
    try expect(try check.targetProblem(arena, "emulator-5554", props, false, "") != null);
    props = emulator;
    props.@"ro.product.cpu.abi" = "arm64-v8a";
    try expect(try check.targetProblem(arena, "emulator-5554", props, false, "") != null);
    // Without the lab opt-in a physical phone is never a target.
    try expect(try check.targetProblem(arena, "LAB123", phone, false, usb) != null);
}

test "Target: lab unit" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectEqual(null, try check.targetProblem(arena, "LAB123", phone, true, usb));
    // The reason is pinned too, so a case cannot pass for another case's reason.
    const units = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "emulator-5554", usb, "serial of a USB-attached unit" },
        .{ "10.0.0.2:5555", usb, "serial of a USB-attached unit" },
        .{ "", usb, "serial of a USB-attached unit" },
        .{ "LAB123", "", "get-devpath" },
        .{ "LAB123", "unknown", "get-devpath" },
        .{ "LAB123", "pci:0", "get-devpath" },
    };
    for (units) |unit| {
        const problem = try check.targetProblem(arena, unit[0], phone, true, unit[1]);
        try expectContains(problem orelse return error.TestAcceptedTarget, unit[2]);
    }
    const changes = .{
        .{ "ro.build.version.sdk", "34", "API 35 or later" },
        .{ "ro.build.version.sdk", "", "unreadable API level" },
        .{ "ro.product.cpu.abi", "armeabi-v7a", "arm64-v8a required" },
        .{ "ro.product.cpu.abilist", "", "arm64-v8a required" },
        .{ "ro.boot.qemu", "1", "emulator property" },
        .{ "ro.kernel.qemu", "?", "emulator property" },
        .{ "ro.hardware", "", "unreadable" },
        .{ "ro.product.model", "", "unreadable" },
        .{ "ro.hardware", "ranchu", "virtual hardware" },
        .{ "ro.product.device", "generic_arm64", "virtual hardware" },
        .{ "ro.build.characteristics", "emulator", "virtual hardware" },
    };
    inline for (changes) |change| {
        var props = phone;
        @field(props, change[0]) = change[1];
        const problem = try check.targetProblem(arena, "LAB123", props, true, usb);
        try expectContains(problem orelse return error.TestAcceptedTarget, change[2]);
    }
    try expect(try check.targetProblem(arena, "LAB123", emulator, true, usb) != null);
}

test "Target: scrub keeps JSON numbers for digit serial" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const value = try check.parseJson(arena,
        \\{"tolerance":2,"timeout":2.0,"msg":"device '2' gone","nonce":"a2b2","list":["2",22]}
    );
    try expectJson(try check.parseJson(arena,
        \\{"tolerance":2,"timeout":2.0,"msg":"device '<lab-unit>' gone","nonce":"a2b2","list":["<lab-unit>",22]}
    ), try check.scrub(arena, value, "2"));
}

fn elf(comptime machine: u16, comptime aligns: []const u64) [64 + aligns.len * 56]u8 {
    var file: [64 + aligns.len * 56]u8 = @splat(0);
    file[0..6].* = "\x7fELF\x02\x01".*;
    std.mem.writeInt(u16, file[18..20], machine, .little);
    std.mem.writeInt(u64, file[32..40], 64, .little);
    std.mem.writeInt(u16, file[54..56], 56, .little);
    std.mem.writeInt(u16, file[56..58], aligns.len, .little);
    for (aligns, 0..) |alignment, i| {
        const header = file[64 + i * 56 ..][0..56];
        std.mem.writeInt(u32, header[0..4], 1, .little);
        std.mem.writeInt(u32, header[4..8], 5, .little);
        std.mem.writeInt(u64, header[48..56], alignment, .little);
    }
    return file;
}

test "Elf: alignment and machine" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectEqual(null, try check.elfProblem(arena, &elf(183, &.{ 16384, 65536 }), .@"arm64-v8a"));
    try expectEqual(null, try check.elfProblem(arena, &elf(62, &.{16384}), .x86_64));
    try expect(try check.elfProblem(arena, &elf(183, &.{ 16384, 4096 }), .@"arm64-v8a") != null);
    try expect(try check.elfProblem(arena, &elf(62, &.{16384}), .@"arm64-v8a") != null);
    try expect(try check.elfProblem(arena, "not elf", .x86_64) != null);
    // A file cut short is a refusal, not a crash.
    try expect(try check.elfProblem(arena, elf(62, &.{16384})[0..100], .x86_64) != null);
}

/// Path of the compiler, as run.sh and the CI environment name it.
fn zigPath() []const u8 {
    return testing.environ.getPosix("ZIG") orelse "zig";
}

fn runTool(arena: Allocator, argv: []const []const u8, cwd: std.process.Child.Cwd) !void {
    const result = try std.process.run(arena, testing.io, .{ .argv = argv, .cwd = cwd });
    if (result.term.success()) return;
    std.debug.print("{s} {f}: {s}\n", .{ argv[0], result.term, result.stderr });
    return error.TestToolFailed;
}

fn exists(dir: Io.Dir, path: []const u8) bool {
    dir.access(testing.io, path, .{}) catch return false;
    return true;
}

/// A scratch directory holding a fake adb and aapt2, and the environment that steers them.
const Fake = struct {
    arena_state: std.heap.ArenaAllocator,
    arena: Allocator,
    tmp: testing.TmpDir,
    dir: Io.Dir,
    path: []const u8,
    env: std.process.Environ.Map,
    real: check.RealHost,
    recorder: Recorder,
    run: check.Run,

    /// Passes calls to the real host and remembers how they were launched.
    const Recorder = struct {
        fake: *Fake,
        calls: std.ArrayList(Call) = .empty,
        /// Pretends that installs take effect but the client times out.
        time_out_install: bool = false,

        const Call = struct { name: []const u8, timeout: f64, isolated: bool };

        fn host(recorder: *Recorder) check.Host {
            return .{ .context = recorder, .vtable = &.{ .now = now, .sleep = sleep, .exec = exec } };
        }

        fn now(context: *anyopaque) f64 {
            const recorder: *Recorder = @ptrCast(@alignCast(context));
            const real = recorder.fake.real.host();
            return real.vtable.now(real.context);
        }

        fn sleep(context: *anyopaque, seconds: f64) error{Interrupted}!void {
            const recorder: *Recorder = @ptrCast(@alignCast(context));
            const real = recorder.fake.real.host();
            return real.vtable.sleep(real.context, seconds);
        }

        fn exec(context: *anyopaque, gpa: Allocator, command: check.Command) anyerror!check.Output {
            const recorder: *Recorder = @ptrCast(@alignCast(context));
            const fake = recorder.fake;
            try recorder.calls.append(fake.arena, .{
                .name = try fake.arena.dupe(u8, command.argv[@min(3, command.argv.len - 1)]),
                .timeout = command.timeout,
                .isolated = command.isolated,
            });
            if (recorder.time_out_install and std.mem.eql(u8, command.argv[3], "install")) {
                try fake.touch("present");
                return error.TimedOut;
            }
            const real = fake.real.host();
            return real.vtable.exec(real.context, gpa, command);
        }
    };

    fn init(fake: *Fake) !void {
        if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
        fake.arena_state = .init(testing.allocator);
        errdefer fake.arena_state.deinit();
        const arena = fake.arena_state.allocator();
        fake.arena = arena;
        fake.tmp = testing.tmpDir(.{});
        errdefer fake.tmp.cleanup();
        fake.dir = fake.tmp.dir;
        fake.path = try fake.dir.realPathFileAlloc(testing.io, ".", arena);
        try fake.script("adb", fake_adb);
        try fake.script("aapt2", fake_aapt);
        try fake.write("x.apk", "apk");
        try fake.setProps(phone);
        fake.env = try testing.environ.createMap(arena);
        for ([_][]const u8{
            "FAKE_INSTALL_FAIL",   "FAKE_LIST_FAIL_AFTER_INSTALL", "FAKE_UNINSTALL_FAIL", "FAKE_SLOW_INSTALL",
            "FAKE_SLOW_UNINSTALL", "FAKE_HANG_ON_START",           "FAKE_AAPT_FAIL",      "FAKE_AAPT_OUTPUT",
            "FAKE_AAPT_PACKAGE",
        }) |name| _ = fake.env.swapRemove(name);
        try fake.env.put("FAKE_DIR", fake.path);
        try fake.env.put("FAKE_DEVPATH", usb);
        try fake.env.put("FAKE_PACKAGE", pkg);
        fake.real = .{ .io = testing.io, .environ_map = &fake.env };
        fake.recorder = .{ .fake = fake };
        fake.run = .{
            .io = testing.io,
            .arena = arena,
            .gpa = testing.allocator,
            .host = fake.recorder.host(),
            .adb = try fake.file("adb"),
            .serial = "LAB123",
        };
    }

    fn deinit(fake: *Fake) void {
        fake.tmp.cleanup();
        fake.arena_state.deinit();
    }

    fn file(fake: *Fake, name: []const u8) ![]const u8 {
        return std.fs.path.join(fake.arena, &.{ fake.path, name });
    }

    fn write(fake: *Fake, name: []const u8, data: []const u8) !void {
        try fake.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
    }

    fn touch(fake: *Fake, name: []const u8) !void {
        try fake.write(name, "");
    }

    fn remove(fake: *Fake, name: []const u8) !void {
        fake.dir.deleteFile(testing.io, name) catch |err| if (err != error.FileNotFound) return err;
    }

    fn script(fake: *Fake, name: []const u8, text: []const u8) !void {
        if (std.fs.path.dirname(name)) |parent| try fake.dir.createDirPath(testing.io, parent);
        try fake.dir.writeFile(testing.io, .{
            .sub_path = name,
            .data = text,
            .flags = .{ .permissions = .fromMode(0o755) },
        });
    }

    fn read(fake: *Fake, name: []const u8) ![]const u8 {
        return fake.dir.readFileAlloc(testing.io, name, fake.arena, max_file);
    }

    fn setProps(fake: *Fake, props: check.Props) !void {
        var text: std.ArrayList(u8) = .empty;
        inline for (@typeInfo(check.Props).@"struct".field_names) |name| {
            try text.appendSlice(fake.arena, name ++ "=");
            try text.appendSlice(fake.arena, @field(props, name));
            try text.append(fake.arena, '\n');
        }
        try fake.write("props", text.items);
    }

    /// The arguments of every adb call so far.
    fn calls(fake: *Fake) ![]const []const u8 {
        const log = fake.read("log") catch |err| switch (err) {
            error.FileNotFound => return &.{},
            else => return err,
        };
        var lines: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeScalar(u8, log, '\n');
        while (it.next()) |line| try lines.append(fake.arena, line);
        return lines.items;
    }

    /// The calls that contain any of the words.
    fn touched(fake: *Fake, words: []const []const u8) ![]const []const u8 {
        var found: std.ArrayList([]const u8) = .empty;
        next: for (try fake.calls()) |call| {
            var it = std.mem.tokenizeScalar(u8, call, ' ');
            while (it.next()) |token| for (words) |word| if (std.mem.eql(u8, token, word)) {
                try found.append(fake.arena, call);
                continue :next;
            };
        }
        return found.items;
    }

    const Main = struct { serial: []const u8 = "LAB123", lab: bool = true, aapt: bool = true, stage_timeout: []const u8 = "1" };

    fn argv(fake: *Fake, options: Main, extra: []const []const u8) ![]const []const u8 {
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(fake.arena, &.{
            "--adb", fake.run.adb,           "--serial", options.serial, "--out",           try fake.file("out"),
            "--apk", try fake.file("x.apk"), "--modes",  "gpu",          "--stage-timeout", options.stage_timeout,
        });
        if (options.lab) try args.append(fake.arena, "--lab-arm64");
        if (options.aapt) try args.appendSlice(fake.arena, &.{ "--aapt", try fake.file("aapt2") });
        try args.appendSlice(fake.arena, extra);
        return args.items;
    }

    /// Runs the driver in this process and returns its exit status.
    fn main(fake: *Fake, options: Main, extra: []const []const u8) !u8 {
        var stdout: Io.Writer.Allocating = .init(fake.arena);
        var stderr: Io.Writer.Allocating = .init(fake.arena);
        return check.runCli(.{
            .io = testing.io,
            .arena = fake.arena,
            .gpa = testing.allocator,
            .host = fake.recorder.host(),
            .stdout = &stdout.writer,
            .stderr = &stderr.writer,
        }, try fake.argv(options, extra));
    }

    fn evidence(fake: *Fake) !Value {
        return check.parseJson(fake.arena, try fake.read("out/evidence.json"));
    }

    /// Lets the fake device complete a no-atlas control run.
    fn passingControl(fake: *Fake) !void {
        try fake.write("initial", try controlLine(fake.arena, .{ .nonce = "\"NONCE\"", .stage = "\"initial\"" }));
        try fake.write("finish", try controlLine(fake.arena, .{
            .nonce = "\"NONCE\"",
            .seq = "1",
            .result = zero_result,
            .stage = "\"finish\"",
        }));
        try fake.write("frame", try controlFrame(fake.arena));
    }

    /// Builds the checker. The compiler cache makes this cheap after the first test.
    fn buildDriver(fake: *Fake) ![]const u8 {
        const driver = try fake.file("driver");
        try runTool(fake.arena, &.{
            zigPath(),            "build-exe",  "-j2",
            "--cache-dir",        ".zig-cache", try std.fmt.allocPrint(fake.arena, "-femit-bin={s}", .{driver}),
            here ++ "/check.zig",
        }, .inherit);
        return driver;
    }

    /// Stubs every build tool. The actual shell, checker and ELF gate run.
    fn wrapperCommand(fake: *Fake) ![]const []const u8 {
        _ = try fake.buildDriver();
        try fake.dir.createDirPath(testing.io, "platforms/android-35");
        try fake.touch("platforms/android-35/android.jar");
        try fake.write("lib.so", &elf(62, &.{16384}));
        for ([_][]const u8{
            "zig",                                                                    "d8", "apksigner", "zipalign", "kotlinc", "bin/java", "bin/keytool",
            "toolchains/llvm/prebuilt/linux-x86_64/bin/x86_64-linux-android30-clang",
        }) |name| try fake.script(name, fake_tool);
        try fake.env.put("KOTLIN_COMPILE", try fake.file("kotlinc"));
        try fake.env.put("KOTLIN_STDLIB", try fake.file("platforms/android-35/android.jar"));
        return fake.arena.dupe([]const u8, &.{
            "sh",            here ++ "/run.sh", "--sdk",           fake.path,       "--ndk",              fake.path,
            "--build-tools", fake.path,         "--java-home",     fake.path,       "--zig",              try fake.file("zig"),
            "--adb",         fake.run.adb,      "--serial",        "emulator-5554", "--out",              try fake.file("out"),
            "--modes",       "gpu",             "--stage-timeout", "5",             "--control-no-atlas",
        });
    }

    const Terminate = struct { sig: posix.SIG = .TERM, group: bool = false, wrapper: bool = false };

    /// Signals only the new checker process or its private foreground group once a marker appears.
    fn terminateDuring(fake: *Fake, marker: []const u8, options: Terminate) !u8 {
        const io = testing.io;
        const clock = fake.real.host();
        try fake.remove("resume");
        try fake.setProps(emulator);
        try fake.remove("log");
        const command = if (options.wrapper) try fake.wrapperCommand() else command: {
            const extra: []const []const u8 = &.{ "--package", pkg, "--install", "--control-no-atlas" };
            const args = try fake.argv(
                .{ .serial = "emulator-5554", .lab = false },
                extra[0..if (exists(fake.dir, "frame")) 4 else 3],
            );
            break :command try std.mem.concat(fake.arena, []const u8, &.{ &.{try fake.buildDriver()}, args });
        };
        var child = try std.process.spawn(io, .{
            .argv = command,
            .environ_map = &fake.env,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
            .pgid = 0,
        });
        const pid = child.id.?;
        const status = status: {
            defer {
                fake.touch("resume") catch {};
                if (child.id != null) {
                    posix.kill(pid, .KILL) catch {};
                    _ = child.wait(io) catch {};
                }
            }
            const limit = clock.vtable.now(clock.context) + 20;
            while (!exists(fake.dir, marker)) {
                if (check.exited(pid)) {
                    std.debug.print("the checker exited before {s}\n", .{marker});
                    return error.TestExitedEarly;
                }
                if (clock.vtable.now(clock.context) > limit) return error.TestNoMarker;
                try clock.vtable.sleep(clock.context, 0.01);
            }
            if (options.group) {
                const linux = std.os.linux;
                try expectEqual(pid, @as(posix.pid_t, @intCast(linux.getpgid(pid))));
                try expect(@as(posix.pid_t, @intCast(linux.getpgid(0))) != pid);
                try posix.kill(-pid, options.sig);
            } else try posix.kill(pid, options.sig);
            try fake.touch("resume");
            const end = clock.vtable.now(clock.context) + 30;
            while (!check.exited(pid)) {
                if (clock.vtable.now(clock.context) > end) return error.TestCheckerHangs;
                try clock.vtable.sleep(clock.context, 0.01);
            }
            break :status try child.wait(io);
        };
        try fake.remove(marker);
        try expect(exists(fake.dir, "out/evidence.json"));
        return switch (status) {
            .exited => |code| code,
            else => error.TestCheckerKilled,
        };
    }

    fn expectWrapperInterrupt(fake: *Fake, marker: []const u8, sig: posix.SIG) !void {
        try fake.passingControl();
        const status = try fake.terminateDuring(marker, .{ .sig = sig, .group = sig == .INT, .wrapper = true });
        try expectEqual(128 + @as(u32, @intCast(@backingInt(sig))), status);
        try fake.expectInterrupted(sig);
        try expect(!exists(fake.dir, "out/tmp"));
    }

    /// The evidence names the signal, and the one install was removed exactly once.
    fn expectInterrupted(fake: *Fake, sig: posix.SIG) !void {
        const found = try fake.evidence();
        try expectEqualStrings(if (sig == .INT) "interrupted by SIGINT" else "interrupted by SIGTERM", (try at(found, &.{"error"})).string);
        try expectEqualStrings("fail", (try at(found, &.{"result"})).string);
        try expect((try at(found, &.{"installed_by_run"})).bool);
        try expect((try at(found, &.{"uninstalled"})).bool);
        try expect(!found.object.contains("uninstall_error"));
        try expectEqual(1, (try fake.touched(&.{"uninstall"})).len);
        try expect(!exists(fake.dir, "present"));
    }
};

test "FakeAdb: refuses preexisting package" {
    var fake: Fake = undefined;
    try fake.init();
    defer fake.deinit();
    try fake.touch("present");
    var record: check.ObjectMap = .empty;
    try testing.expectError(error.Failure, check.freshInstall(&fake.run, pkg, "x.apk", &record));
    try expectEqual(0, (try fake.touched(&.{ "install", "uninstall" })).len);
    try expect(exists(fake.dir, "present"));
}

test "FakeAdb: install uses literal -R then cleans up" {
    var fake: Fake = undefined;
    try fake.init();
    defer fake.deinit();
    var record: check.ObjectMap = .empty;
    try check.freshInstall(&fake.run, pkg, "x.apk", &record);
    try expect(exists(fake.dir, "present"));
    try check.uninstall(&fake.run, pkg, &record);
    const installs = try fake.touched(&.{"install"});
    try expectEqual(1, installs.len);
    try expectEqualStrings("-s LAB123 install --no-incremental -R x.apk", installs[0]);
    for (try fake.calls()) |call| try expect(!std.mem.eql(u8, call, "help") and !contains(call, "--no-replace"));
    try expectJson(try check.parseJson(fake.arena,
        \\{"install_flags":["--no-incremental","-R"],"installed_by_run":true,"uninstalled":true}
    ), .{ .object = record });
}

test "FakeAdb: shielded calls keep timeouts and restore normal launch" {
    var fake: Fake = undefined;
    try fake.init();
    defer fake.deinit();
    var record: check.ObjectMap = .empty;
    try check.freshInstall(&fake.run, pkg, "x.apk", &record);
    try expect(try check.packagePresent(&fake.run, pkg));
    try check.uninstall(&fake.run, pkg, &record);
    try expect(!try check.packagePresent(&fake.run, pkg));
    const expected = [_]Fake.Recorder.Call{
        .{ .name = "shell", .timeout = 60, .isolated = false },
        .{ .name = "install", .timeout = 300, .isolated = true },
        .{ .name = "shell", .timeout = 60, .isolated = false },
        .{ .name = "shell", .timeout = 60, .isolated = false },
        .{ .name = "uninstall", .timeout = 120, .isolated = true },
        .{ .name = "shell", .timeout = 60, .isolated = true },
        .{ .name = "shell", .timeout = 60, .isolated = false },
    };
    try testing.expectEqualDeep(@as([]const Fake.Recorder.Call, &expected), fake.recorder.calls.items);
}

test "FakeAdb: failed install is not uninstalled" {
    var fake: Fake = undefined;
    try fake.init();
    defer fake.deinit();
    try fake.env.put("FAKE_INSTALL_FAIL", "1");
    var record: check.ObjectMap = .empty;
    try testing.expectError(error.Failure, check.freshInstall(&fake.run, pkg, "x.apk", &record));
    try expectEqual(1, (try fake.touched(&.{"install"})).len);
    try expectEqual(0, (try fake.touched(&.{"uninstall"})).len);
    try expect(!record.contains("installed_by_run"));
}

test "FakeAdb: install timeout leaves unknown package alone" {
    var fake: Fake = undefined;
    try fake.init();
    defer fake.deinit();
    fake.recorder.time_out_install = true;
    try expectEqual(1, try fake.main(.{}, &.{ "--package", pkg, "--install" }));
    const evidence = try fake.evidence();
    try expectContains((try at(evidence, &.{"error"})).string, "timed out");
    try expectEqualStrings("unknown", (try at(evidence, &.{"install_result"})).string);
    try expect(!evidence.object.contains("installed_by_run"));
    try expect(!evidence.object.contains("uninstalled"));
    try expect(exists(fake.dir, "present"));
    try expectEqual(0, (try fake.touched(&.{ "uninstall", "start", "force-stop" })).len);
}

test "FakeAdb: faulting presence check still uninstalls" {
    var fake: Fake = undefined;
    try fake.init();
    defer fake.deinit();
    try fake.env.put("FAKE_LIST_FAIL_AFTER_INSTALL", "1");
    var record: check.ObjectMap = .empty;
    try testing.expectError(error.Failure, check.freshInstall(&fake.run, pkg, "x.apk", &record));
    try expectContains(fake.run.message, "pm list packages");
    try expectEqual(1, (try fake.touched(&.{"uninstall"})).len);
    try expect(!exists(fake.dir, "present"));
    // The removal could not be confirmed, so it is not claimed.
    try expect(record.get("installed_by_run").?.bool);
    try expect(!record.get("uninstalled").?.bool);
    try expect(record.contains("uninstall_error"));
}

test "FakeAdb: force-stop failure after passing and failing stage" {
    var fake: Fake = undefined;
    try fake.init();
    defer fake.deinit();
    try fake.passingControl();
    try fake.touch("stop_fail");
    for ([_]bool{ true, false }) |ok| {
        if (!ok) {
            const failed = .{ .nonce = "\"NONCE\"", .ok = "false", .@"error" = "\"stage failed\"" };
            try fake.write("initial", try controlLine(fake.arena, failed));
            try fake.write("finish", try controlLine(fake.arena, .{
                .nonce = failed.nonce,
                .ok = failed.ok,
                .@"error" = failed.@"error",
                .seq = "101",
            }));
        }
        try expectEqual(1, try fake.main(.{ .stage_timeout = "10" }, &.{ "--package", pkg, "--install", "--control-no-atlas" }));
        const evidence = try fake.evidence();
        const mode = try at(evidence, &.{ "modes", "gpu" });
        try expectEqualStrings("fail", (try at(mode, &.{"result"})).string);
        try expectContains((try at(mode, &.{"force_stop_error"})).string, "force-stop " ++ pkg ++ " exited 7: denied");
        try expectEqual(@as(f64, @floatFromInt(@intFromBool(ok))), try number(try at(mode, &.{"stages_executed"})));
        if (ok) {
            const stages = (try at(mode, &.{"stages"})).array.items;
            try expect((try at(stages[0], &.{ "pixels", "pass" })).bool);
            try expect((try at(mode, &.{ "finish", "ok" })).bool);
        } else try expectContains((try at(mode, &.{"error"})).string, "stage failed");
        try expect((try at(evidence, &.{"uninstalled"})).bool);
    }
}

test "FakeAdb: failed cleanup fails emulator run" {
    var fake: Fake = undefined;
    try fake.init();
    defer fake.deinit();
    try fake.setProps(emulator);
    try fake.passingControl();
    for ([_]bool{ false, true }) |fail| {
        try fake.env.put("FAKE_UNINSTALL_FAIL", if (fail) "1" else "");
        try fake.remove("log");
        const status = try fake.main(
            .{ .serial = "emulator-5554", .lab = false, .stage_timeout = "10" },
            &.{ "--package", pkg, "--install", "--control-no-atlas" },
        );
        const evidence = try fake.evidence();
        const mode = try at(evidence, &.{ "modes", "gpu" });
        try expectEqualStrings("pass", (try at(mode, &.{"result"})).string);
        try expectEqual(1, try number(try at(mode, &.{"stages_executed"})));
        try expectEqual(1, try number(try at(mode, &.{"stages_planned"})));
        try expect((try at((try at(mode, &.{"stages"})).array.items[0], &.{ "pixels", "pass" })).bool);
        try expect((try at(mode, &.{ "finish", "ok" })).bool);
        try expect((try at(evidence, &.{"installed_by_run"})).bool);
        const calls = try fake.touched(&.{ "install", "uninstall" });
        try expectEqual(2, calls.len);
        try expectEqualStrings(try std.fmt.allocPrint(fake.arena, "-s emulator-5554 install --no-incremental -R {s}/x.apk", .{fake.path}), calls[0]);
        try expectEqualStrings("-s emulator-5554 uninstall " ++ pkg, calls[1]);
        try expectEqual(fail, exists(fake.dir, "present"));
        try expectEqual(!fail, (try at(evidence, &.{"uninstalled"})).bool);
        try expectEqual(@intFromBool(fail), status);
        try expectEqualStrings(if (fail) "fail" else "pass", (try at(evidence, &.{"result"})).string);
        if (fail) {
            try expectContains((try at(evidence, &.{"uninstall_error"})).string, "adb uninstall " ++ pkg ++ " exited 1");
            try expectEqualStrings("could not uninstall " ++ pkg ++ " after the run", (try at(evidence, &.{"error"})).string);
        } else {
            try expect(!evidence.object.contains("uninstall_error"));
            try expect(!evidence.object.contains("error"));
        }
    }
}

test "FakeAdb: direct emulator mode without install" {
    var fake: Fake = undefined;
    try fake.init();
    defer fake.deinit();
    try fake.setProps(emulator);
    try expectEqual(1, try fake.main(.{ .serial = "emulator-5554", .lab = false }, &.{ "--package", pkg }));
    try expect(!(try fake.evidence()).object.contains("installed_by_run"));
    try expectEqual(0, (try fake.touched(&.{ "install", "uninstall" })).len);
}

test "FakeAdb: lab arguments refused before any adb call" {
    var fake: Fake = undefined;
    try fake.init();
    defer fake.deinit();
    for ([_][]const []const u8{
        &.{ "--package", pkg },
        &.{ "--package", "com.example.other", "--install" },
        &.{"--install"},
    }) |args| try expectEqual(2, try fake.main(.{}, args));
    try expectEqual(0, (try fake.calls()).len);
}

test "FakeAdb: lab refuses non-USB and preinstalled untouched" {
    var fake: Fake = undefined;
    try fake.init();
    defer fake.deinit();
    try fake.env.put("FAKE_DEVPATH", "unknown");
    try expectEqual(1, try fake.main(.{}, &.{ "--package", pkg, "--install" }));
    try expectContains((try at(try fake.evidence(), &.{"error"})).string, "get-devpath");
    try fake.env.put("FAKE_DEVPATH", usb);
    try fake.touch("present");
    try expectEqual(1, try fake.main(.{ .serial = "LAB124" }, &.{ "--package", pkg, "--install" }));
    try expectContains((try at(try fake.evidence(), &.{"error"})).string, "already installed");
    try expectEqual(0, (try fake.touched(&.{ "install", "uninstall", "force-stop", "start" })).len);
    try expect(exists(fake.dir, "present"));
}

test "FakeAdb: lab proof output with digit serial" {
    var fake: Fake = undefined;
    try fake.init();
    defer fake.deinit();
    try expectEqual(1, try fake.main(.{ .serial = "2" }, &.{ "--package", pkg, "--install" }));
    const evidence = try fake.evidence();
    try expectEqual(2, try number(try at(evidence, &.{"tolerance_lsb"})));
    try expectEqualStrings("1.0", (try at(evidence, &.{"stage_timeout_s"})).number_string);
    try expectEqualStrings("<lab-unit>", (try at(evidence, &.{"serial"})).string);
    try expectContains((try at(evidence, &.{ "modes", "gpu", "error" })).string, "'<lab-unit>'");
    try expect(!contains(try fake.read("out/evidence.json"), "'2'"));
    try expect((try at(evidence, &.{"installed_by_run"})).bool);
    try expect((try at(evidence, &.{"uninstalled"})).bool);
    try expectEqualStrings(pkg, (try at(evidence, &.{"apk_package"})).string);
    try expect(!exists(fake.dir, "out/screens"));
    var logs = try fake.dir.openDir(testing.io, "out/logs", .{ .iterate = true });
    defer logs.close(testing.io);
    var it = logs.iterate();
    while (try it.next(testing.io)) |entry| try expect(!contains(entry.name, "logcat"));
    const install = try std.fmt.allocPrint(fake.arena, "-s 2 install --no-incremental -R {s}/x.apk", .{fake.path});
    var installed = false;
    for (try fake.calls()) |call| {
        try expect(!(contains(call, "logcat") and contains(call, "threadtime")));
        installed = installed or std.mem.eql(u8, call, install);
        if (!installed) try expect(!contains(call, "force-stop") and !contains(call, " am "));
    }
    try expect(installed);
}

test "FakeAdb: install needs fixture manifest before any adb call" {
    var fake: Fake = undefined;
    try fake.init();
    defer fake.deinit();
    try fake.setProps(emulator);
    const args = [_][]const u8{ "--package", pkg, "--install" };
    try expectEqual(2, try fake.main(.{ .serial = "emulator-5554", .lab = false, .aapt = false }, &args));
    const cases = [_]struct { name: []const u8, value: []const u8, problem: []const u8 }{
        .{ .name = "FAKE_AAPT_PACKAGE", .value = "com.example.other", .problem = "manifest package 'com.example.other'" },
        .{ .name = "FAKE_AAPT_FAIL", .value = "1", .problem = "exited 1" },
        .{ .name = "FAKE_AAPT_OUTPUT", .value = "sdkVersion:'30'", .problem = "0 package names" },
        .{ .name = "FAKE_AAPT_OUTPUT", .value = "package: name='" ++ pkg ++ "'\npackage: name='x'", .problem = "2 package names" },
        .{ .name = "missing", .value = "1", .problem = "dump badging failed" },
    };
    for (cases) |case| for ([_]Fake.Main{ .{ .serial = "emulator-5554", .lab = false }, .{} }) |options| {
        const missing = std.mem.eql(u8, case.name, "missing");
        if (missing) try fake.dir.rename("aapt2", fake.dir, "gone", testing.io);
        try fake.env.put(case.name, case.value);
        const status = try fake.main(options, &args);
        _ = fake.env.swapRemove(case.name);
        if (missing) try fake.dir.rename("gone", fake.dir, "aapt2", testing.io);
        try expectEqual(1, status);
        try expectContains((try at(try fake.evidence(), &.{"error"})).string, case.problem);
    };
    try expectEqual(0, (try fake.calls()).len);
}

test "FakeAdb: wrapper returns checker failure and keeps requested scratch" {
    var fake: Fake = undefined;
    try fake.init();
    defer fake.deinit();
    try fake.setProps(emulator);
    try fake.passingControl();
    try fake.touch("stop_fail");
    const command = try std.mem.concat(fake.arena, []const u8, &.{ try fake.wrapperCommand(), &.{"--keep-build"} });
    const result = try std.process.run(fake.arena, testing.io, .{
        .argv = command,
        .environ_map = &fake.env,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } },
    });
    if (!std.meta.eql(result.term, .{ .exited = 1 })) {
        std.debug.print("{f}: {s}\n", .{ result.term, result.stderr });
        return error.TestUnexpectedStatus;
    }
    const evidence = try fake.evidence();
    try expectContains((try at(evidence, &.{ "modes", "gpu", "force_stop_error" })).string, "denied");
    try expect((try at(evidence, &.{"uninstalled"})).bool);
    try expect(exists(fake.dir, "out/tmp/signed.apk"));
    // run.sh packed the dex files and the library through the checker.
    const apk = try fake.read("out/tmp/unsigned.apk");
    try expectContains(apk, "classes.dex");
    try expectContains(apk, "lib/x86_64/libburinatlastest.so");
}

test "FakeAdb: wrapper PID-only SIGTERM" {
    var fake: Fake = undefined;
    try fake.init();
    defer fake.deinit();
    try fake.env.put("FAKE_HANG_ON_START", "1");
    try fake.expectWrapperInterrupt("started", .TERM);
}

test "FakeAdb: wrapper group interrupt during install" {
    var fake: Fake = undefined;
    try fake.init();
    defer fake.deinit();
    try fake.env.put("FAKE_SLOW_INSTALL", "1");
    try fake.expectWrapperInterrupt("installing", .INT);
    try expectEqual(0, (try fake.touched(&.{"start"})).len);
}

test "FakeAdb: signal during active run unwinds through cleanup" {
    var fake: Fake = undefined;
    try fake.init();
    defer fake.deinit();
    try fake.env.put("FAKE_HANG_ON_START", "1");
    for ([_]posix.SIG{ .TERM, .INT }, [_]u8{ 143, 130 }) |sig, status| {
        try expectEqual(status, try fake.terminateDuring("started", .{ .sig = sig }));
        try fake.expectInterrupted(sig);
    }
}

test "FakeAdb: SIGTERM while installing still uninstalls" {
    var fake: Fake = undefined;
    try fake.init();
    defer fake.deinit();
    try fake.env.put("FAKE_SLOW_INSTALL", "1");
    try expectEqual(143, try fake.terminateDuring("installing", .{}));
    try fake.expectInterrupted(.TERM);
    try expectEqual(0, (try fake.touched(&.{"start"})).len);
}

test "FakeAdb: group SIGINT during protected operations" {
    var fake: Fake = undefined;
    try fake.init();
    defer fake.deinit();
    try fake.passingControl();
    for ([_][2][]const u8{
        .{ "installing", "FAKE_SLOW_INSTALL" },
        .{ "uninstalling", "FAKE_SLOW_UNINSTALL" },
    }) |case| {
        try fake.env.put(case[1], "1");
        try expectEqual(130, try fake.terminateDuring(case[0], .{ .sig = .INT, .group = true }));
        _ = fake.env.swapRemove(case[1]);
        try fake.expectInterrupted(.INT);
        if (std.mem.eql(u8, case[0], "installing")) {
            try expectEqual(0, (try fake.touched(&.{"start"})).len);
        } else {
            try expectEqualStrings("pass", (try at(try fake.evidence(), &.{ "modes", "gpu", "result" })).string);
        }
    }
    const status = try fake.main(
        .{ .serial = "emulator-5554", .lab = false, .stage_timeout = "10" },
        &.{ "--package", pkg, "--install", "--control-no-atlas" },
    );
    try expectEqual(0, status);
    try expect((try at(try fake.evidence(), &.{"uninstalled"})).bool);
}

test "FakeAdb: run.sh refuses before any adb call" {
    var fake: Fake = undefined;
    try fake.init();
    defer fake.deinit();
    const Refusal = struct { args: []const []const u8, code: u8 = 1, diagnostic: []const u8 };
    const build_only = "--build-only takes no --serial or --lab-arm64";
    for ([_]Refusal{
        .{ .args = &.{ "--lab-arm64", "--serial", "LAB123" }, .diagnostic = "--lab-arm64 requires --abi arm64-v8a" },
        .{
            .args = &.{ "--abi", "arm64-v8a", "--serial", "LAB123" },
            .diagnostic = "device runs with --abi arm64-v8a need --lab-arm64 (or use --build-only)",
        },
        .{ .args = &.{ "--build-only", "--serial", "LAB123" }, .diagnostic = build_only },
        .{ .args = &.{ "--build-only", "--lab-arm64", "--abi", "arm64-v8a" }, .diagnostic = build_only },
        .{ .args = &.{ "--abi", "mips", "--build-only" }, .diagnostic = "--abi takes x86_64 or arm64-v8a" },
        .{ .args = &.{ "--lab-arm64", "--abi", "arm64-v8a" }, .code = 2, .diagnostic = "" },
    }) |case| {
        const result = try std.process.run(fake.arena, testing.io, .{
            .argv = try std.mem.concat(fake.arena, []const u8, &.{
                &.{ "sh", here ++ "/run.sh", "--adb", fake.run.adb, "--sdk", try fake.file("missing-sdk") },
                case.args,
                &.{ "--out", try fake.file("out") },
            }),
            .environ_map = &fake.env,
            .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
        });
        try expectEqual(std.process.Child.Term{ .exited = case.code }, result.term);
        if (case.code == 2) {
            try testing.expectStringStartsWith(result.stderr, "usage: sh " ++ here ++ "/run.sh ");
            try expectContains(result.stderr, "--lab-arm64 --abi arm64-v8a --serial S --out DIR");
        } else {
            const expected = try std.fmt.allocPrint(fake.arena, "android_image_runtime: {s}\n", .{case.diagnostic});
            try expectEqualStrings(expected, result.stderr);
        }
    }
    try expectEqual(0, (try fake.calls()).len);
    try expect(!exists(fake.dir, "out"));
}

test "Archive: added entries extract beside the existing ones" {
    var fake: Fake = undefined;
    try fake.init();
    defer fake.deinit();
    const text: [40_000]u8 = @splat('d');
    try fake.write("first", &text);
    try fake.write("empty", "");
    const apk = try fake.file("new.apk");
    // The first call starts the archive, the second extends it, the third repeats a name.
    for ([_][]const []const u8{ &.{"classes.dex=first"}, &.{ "lib/x86_64/lib.so=first", "empty=empty" }, &.{"empty=first"} }, 0..) |names, i| {
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(fake.arena, &.{ "--add-to-apk", apk });
        for (names) |name| {
            const equals = std.mem.findScalar(u8, name, '=').?;
            try args.append(fake.arena, try std.fmt.allocPrint(fake.arena, "{s}={s}/{s}", .{ name[0..equals], fake.path, name[equals + 1 ..] }));
        }
        var ignored: Io.Writer.Allocating = .init(fake.arena);
        const status = try check.runCli(.{
            .io = testing.io,
            .arena = fake.arena,
            .gpa = testing.allocator,
            .host = fake.recorder.host(),
            .stdout = &ignored.writer,
            .stderr = &ignored.writer,
        }, args.items);
        try expectEqual(@intFromBool(i == 2), status);
    }
    const archive = try fake.dir.openFile(testing.io, "new.apk", .{});
    defer archive.close(testing.io);
    try expect(try archive.length(testing.io) < 2000);
    var buffer: [4096]u8 = undefined;
    var reader = archive.reader(testing.io, &buffer);
    try fake.dir.createDirPath(testing.io, "unpacked");
    var unpacked = try fake.dir.openDir(testing.io, "unpacked", .{});
    defer unpacked.close(testing.io);
    try std.zip.extract(unpacked, &reader, .{});
    try expectEqualStrings(&text, try fake.read("unpacked/classes.dex"));
    try expectEqualStrings(&text, try fake.read("unpacked/lib/x86_64/lib.so"));
    try expectEqualStrings("", try fake.read("unpacked/empty"));
}

/// An emulator whose fixture behaves, except for one injected fault. The colors it shows were
/// computed apart from the driver, so they check the reference blending too.
const Simulated = struct {
    arena: Allocator,
    fault: Fault = .none,
    time: f64 = 0,
    mode: check.Mode = .cpu,
    stage: ?check.Stage = null,
    nonce: []const u8 = "",
    seq: []const u8 = "0",

    const Fault = enum { none, same_generation, stale_pixels, leaked_atlas, still_bound, same_surface, not_resized, other_size, other_process };
    const palettes =
        \\{"initial":[[230,30,40,255],[240,60,50,128]],"regen":[[30,60,220,255],[40,210,70,192]],
        \\"rebind":[[235,190,30,255],[150,60,210,160]],"recover":[[30,200,200,255],[250,140,30,224]],
        \\"poison":[[255,0,255,255],[254,0,254,255]]}
    ;

    fn host(s: *Simulated) check.Host {
        return .{ .context = s, .vtable = &.{ .now = now, .sleep = sleep, .exec = exec } };
    }

    fn now(context: *anyopaque) f64 {
        const s: *Simulated = @ptrCast(@alignCast(context));
        return s.time;
    }

    fn sleep(context: *anyopaque, seconds: f64) error{Interrupted}!void {
        const s: *Simulated = @ptrCast(@alignCast(context));
        s.time += seconds;
    }

    fn exec(context: *anyopaque, gpa: Allocator, command: check.Command) anyerror!check.Output {
        const s: *Simulated = @ptrCast(@alignCast(context));
        s.time += 0.25;
        const reply = try s.answer(command.argv[3..]);
        return .{ .code = 0, .stdout = try gpa.dupe(u8, reply), .stderr = try gpa.dupe(u8, "") };
    }

    fn after(args: []const []const u8, name: []const u8) ![]const u8 {
        for (args[0 .. args.len - 1], args[1..]) |arg, next| if (std.mem.eql(u8, arg, name)) return next;
        return error.TestMissingArgument;
    }

    fn answer(s: *Simulated, args: []const []const u8) ![]const u8 {
        const arena = s.arena;
        const name = args[args.len - 1];
        if (std.mem.eql(u8, args[0], "get-state")) return "device\n";
        if (std.mem.eql(u8, args[0], "exec-out")) return s.screen();
        if (std.mem.eql(u8, args[0], "logcat")) return "log";
        if (std.mem.eql(u8, args[1], "getprop")) {
            inline for (@typeInfo(check.Props).@"struct".field_names) |field| {
                if (std.mem.eql(u8, name, field)) return @field(emulator, field);
            }
            return "fingerprint";
        }
        if (std.mem.eql(u8, args[1], "pidof")) return "42";
        if (std.mem.eql(u8, args[1], "logcat")) return s.acknowledgement();
        try expectEqualStrings("am", args[1]);
        if (std.mem.eql(u8, args[2], "force-stop")) return "";
        s.nonce = try arena.dupe(u8, try after(args, "nonce"));
        if (std.mem.eql(u8, args[2], "start")) {
            s.mode = std.meta.stringToEnum(check.Mode, try after(args, "mode")).?;
            s.stage = .initial;
            s.seq = "0";
            return "Status: ok\nLaunchState: COLD\n";
        }
        s.stage = std.meta.stringToEnum(check.Stage, try after(args, "stage"));
        s.seq = try arena.dupe(u8, try after(args, "seq"));
        return "Broadcast completed: result=0\n";
    }

    fn height(s: *const Simulated) u32 {
        const stage = s.stage orelse return 100;
        return switch (stage) {
            .resize => if (s.fault == .not_resized) 100 else 70,
            .resize_again => 70,
            .restore_size => if (s.fault == .other_size) 98 else 100,
            else => 100,
        };
    }

    fn layoutOf(h: u32) struct { top: u32, quad: u32, footer: u32, bar: u32 } {
        return .{ .top = h / 5, .quad = h / 3, .footer = h - 20, .bar = 4 };
    }

    fn acknowledgement(s: *const Simulated) ![]const u8 {
        const stage = s.stage orelse return std.fmt.allocPrint(
            s.arena,
            "ACK {{\"nonce\":\"{s}\",\"mode\":\"{t}\",\"seq\":{s},\"ok\":true,\"error\":null}}\n",
            .{ s.nonce, s.mode, s.seq },
        );
        const step: usize = @backingInt(stage);
        const h = s.height();
        const l = layoutOf(h);
        const created = ([_]u8{ 1, 1, 2, 2, 3, 3, 3, 3, 3 })[step];
        const live: u8 = if (stage == .unbind and s.fault != .leaked_atlas) 0 else 1;
        // B repeats the generations of A. Only regen has to advance them.
        const generation: u8 = if (stage == .initial or s.fault == .same_generation) 1 else 2;
        const surfaces: u8 = if (step >= @backingInt(check.Stage.hide_show) and s.fault != .same_surface) 2 else 1;
        return std.fmt.allocPrint(s.arena,
            \\noise
            \\ACK not json
            \\ACK {{"nonce":"other","mode":"cpu","seq":0}}
            \\ACK {{"nonce":"{s}","mode":"{t}","seq":{s},"ok":true,"error":null,"pid":{d},"foreground":true,"boundAtlas":{},"presentationError":null,"view":{{"left":3,"top":5,"width":60,"height":{d}}},"surface":{{"width":60,"height":{d},"creates":{d},"destroys":{d}}},"native":{{"width":60,"height":{d},"scale":1,"gpu":{d},"lastError":null,"created":{d},"destroyed":{d},"generations":[{d}],"background":[200,180,150,255],"footer":[60,90,120,255],"tint":[1.0000,1.0000,1.0000,1.0000],"layout":{{"width":60,"height":{d},"normal":[5,20],"multiply":[35,20],"quadTop":{d},"quadHeight":{d},"footerTop":{d},"footerHeight":{d}}},"palettes":{s}}}}}
            \\
        , .{
            s.nonce,                                     s.mode,
            s.seq,                                       @as(u8, if (s.fault == .other_process and stage == .restore_size) 43 else 42),
            stage != .unbind or s.fault == .still_bound, h,
            h,                                           surfaces,
            surfaces - 1,                                h,
            @intFromBool(s.mode == .gpu),                created,
            created - live,                              generation,
            h,                                           l.top,
            l.quad,                                      l.footer,
            l.bar,                                       try std.mem.replaceOwned(u8, s.arena, palettes, "\n", ""),
        });
    }

    fn screen(s: *const Simulated) ![]const u8 {
        const stage = s.stage.?;
        const l = layoutOf(s.height());
        const colors: [2]check.Rgb = switch (stage) {
            .initial => .{ .{ 230, 30, 40 }, .{ 194, 111, 89 } },
            .regen => if (s.fault == .stale_pixels) .{ .{ 230, 30, 40 }, .{ 194, 111, 89 } } else .{ .{ 30, 60, 220 }, .{ 73, 156, 68 } },
            .rebind => .{ .{ 235, 190, 30 }, .{ 148, 94, 133 } },
            // The CPU keeps its legacy path, where the white tint is the texel.
            .unbind => if (s.mode == .cpu) .{ .{ 255, 255, 255 }, .{ 200, 180, 150 } } else @splat(.{ 200, 180, 150 }),
            else => .{ .{ 30, 200, 200 }, .{ 197, 109, 34 } },
        };
        var raw: std.ArrayList(u8) = .empty;
        for ([_]u32{ 70, 110, 1, 0 }) |word| try raw.appendSlice(s.arena, &std.mem.toBytes(std.mem.nativeToLittle(u32, word)));
        for (0..110) |row| for (0..70) |column| {
            const x = @as(i64, @intCast(column)) - 3;
            const y = @as(i64, @intCast(row)) - 5;
            var color: check.Rgb = .{ 200, 180, 150 };
            if (y >= l.footer and y < l.footer + l.bar) color = .{ 60, 90, 120 };
            if (y >= l.top and y < l.top + l.quad) {
                if (x >= 5 and x < 25) color = colors[0];
                if (x >= 35 and x < 55) color = colors[1];
            }
            try raw.appendSlice(s.arena, &(color ++ .{255}));
        };
        return raw.items;
    }
};

test "Stages: a behaving fixture passes every stage and each fault fails its own" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const out = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const Case = struct { fault: Simulated.Fault, executed: f64, problem: []const u8 = "" };
    for ([_]Case{
        .{ .fault = .none, .executed = 18 },
        .{ .fault = .same_generation, .executed = 1, .problem = "regen: atlas generation did not advance" },
        .{ .fault = .stale_pixels, .executed = 1, .problem = "(normal=stale:initial, multiply=stale:initial)" },
        .{ .fault = .leaked_atlas, .executed = 3, .problem = "unbind: fixture atlases created/destroyed 2/1" },
        .{ .fault = .still_bound, .executed = 3, .problem = "unbind: unexpected binding state" },
        .{ .fault = .same_surface, .executed = 5, .problem = "hide_show: surface was not recreated" },
        .{ .fault = .not_resized, .executed = 6, .problem = "resize: view/surface not resized" },
        .{ .fault = .other_size, .executed = 7, .problem = "restore_size: view (60, 98) and surface (60, 98) differ from hide_show's" },
        .{ .fault = .other_process, .executed = 7, .problem = "restore_size: process 43" },
    }) |case| {
        const passing = case.fault == .none;
        var device: Simulated = .{ .arena = arena, .fault = case.fault };
        var ignored: Io.Writer.Allocating = .init(arena);
        const status = try check.runCli(.{
            .io = testing.io,
            .arena = arena,
            .gpa = testing.allocator,
            .host = device.host(),
            .stdout = &ignored.writer,
            .stderr = &ignored.writer,
        }, &.{
            "--adb", "adb", "--serial", "emulator-5554",                   "--package",       pkg,
            "--out", out,   "--modes",  if (passing) "cpu,gpu" else "gpu", "--stage-timeout", "5",
        });
        const evidence = try check.parseJson(arena, try tmp.dir.readFileAlloc(testing.io, "evidence.json", arena, max_file));
        const gpu = try at(evidence, &.{ "modes", "gpu" });
        errdefer std.debug.print("fault {t}: {s}\n", .{ case.fault, ignored.written() });
        try expectEqual(@intFromBool(!passing), status);
        try expectEqual(case.executed, try number(try at(evidence, &.{"checks_executed"})));
        if (!passing) {
            try expectContains((try at(gpu, &.{"error"})).string, case.problem);
            continue;
        }
        const cpu = try at(evidence, &.{ "modes", "cpu" });
        for ([_]Value{ cpu, gpu }, [_][]const u8{ "tint-fallback", "empty" }) |mode, fallback| {
            const stages = (try at(mode, &.{"stages"})).array.items;
            const unbound = try at(stages[3], &.{ "pixels", "regions", "normal", "matched" });
            try expectEqualStrings(fallback, unbound.string);
            try expect((try at(stages[2], &.{"generation_matches_replaced_atlas"})).bool);
        }
        try expect(exists(tmp.dir, "screens/cpu-resize_again.screencap.gz"));
        try expectEqualStrings("log", try tmp.dir.readFileAlloc(testing.io, "logs/gpu-logcat.txt", arena, max_file));
    }
}
