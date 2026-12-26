//! Draws a fresh Zig parity fixture and checks both the readback and a negative
//! control. Run from the repository root.
//!
//! Usage: gpu_parity metal|gles3 OUTPUT [--oracle PATH] [--allow-missing-metal] [--fixture normal|multiply]
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const pixel_count = 160 * 96;
/// The control inverts alpha on the first scanline only.
const control_count = 160;
const max_file_bytes = 16 * 1024 * 1024;

const Output = struct {
    code: i64,
    stdout: []const u8 = "",
    stderr: []const u8 = "",

    fn check(self: Output) !void {
        if (self.code != 0) return error.CommandFailed;
    }
};

const Command = struct {
    argv: []const []const u8,
    cwd: ?[]const u8 = null,
    env: ?*const std.process.Environ.Map = null,
};

/// Starts processes. Tests replace it to stand in for the oracle and renderer.
const Runner = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque, Command) anyerror!Output,

    fn run(self: Runner, command: Command) !Output {
        return self.call(self.context, command);
    }
};

const Options = struct {
    api: enum { metal, gles3 },
    output: []const u8,
    oracle: ?[]const u8 = null,
    allow_missing_metal: bool = false,
    fixture: enum { normal, multiply } = .normal,
};

const Parity = struct {
    alloc: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    runner: Runner,
    host: []const u8,
    quiet: bool = false,
    evidence: std.json.ObjectMap = .empty,

    fn put(self: *Parity, name: []const u8, value: Value) !void {
        try self.evidence.put(self.alloc, name, value);
    }

    fn putText(self: *Parity, name: []const u8, text: []const u8) !void {
        try self.put(name, .{ .string = text });
    }

    fn print(self: Parity, parts: []const []const u8) !void {
        if (self.quiet) return;
        for (parts) |part| try Io.File.stdout().writeStreamingAll(self.io, part);
        try Io.File.stdout().writeStreamingAll(self.io, "\n");
    }

    fn join(self: Parity, folder: []const u8, name: []const u8) ![]const u8 {
        return std.fs.path.join(self.alloc, &.{ folder, name });
    }

    fn read(self: Parity, path: []const u8) ![]u8 {
        return Io.Dir.cwd().readFileAlloc(self.io, path, self.alloc, .limited(max_file_bytes));
    }

    fn write(self: Parity, path: []const u8, data: []const u8) !void {
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = data });
    }

    fn hex(self: Parity, bytes: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.alloc, "{x}", .{bytes});
    }

    fn digest(self: Parity, path: []const u8) !Value {
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(try self.read(path), &hash, .{});
        return .{ .string = try self.hex(&hash) };
    }

    /// Joins both streams because the Zig tools report on either one.
    fn runMerged(self: Parity, argv: []const []const u8) !Output {
        const result = try self.runner.run(.{ .argv = argv });
        const gap = if (result.stdout.len == 0 or result.stdout[result.stdout.len - 1] == '\n') "" else "\n";
        return .{ .code = result.code, .stdout = try std.mem.concat(self.alloc, u8, &.{ result.stdout, gap, result.stderr }) };
    }

    fn gles3(self: *Parity, fixture: []const u8, binary: []const u8, mode: []const []const u8) !Output {
        // The WebGL2 literals are byte-for-byte the GLSL ES generated for Android.
        // tests/web_parity.mjs checks this against Zig's exported shader strings.
        const host = try self.read("hosts/web/burin_dom.mjs");
        for ([_][2][]const u8{ .{ "VERTEX", "vertex.glsl" }, .{ "FRAGMENT", "fragment.glsl" } }) |stage| {
            const code = try shaderLiteral(self.alloc, host, stage[0]);
            try self.write(try self.join(fixture, stage[1]), code);
        }
        const built = try self.runner.run(.{ .argv = &.{ "cc", "-std=c11", "-Wall", "-Wextra", "-Werror", "tests/gles3_parity.c", "-lEGL", "-lGLESv2", "-o", binary } });
        if (built.stdout.len + built.stderr.len != 0) try self.print(&.{ built.stdout, built.stderr });
        try built.check();
        const argv = try std.mem.concat(self.alloc, []const u8, &.{ &.{binary}, mode });
        if (builtin.os.tag == .macos) if (self.env.get("BURIN_ANGLE_DIR")) |angle| if (angle.len != 0) {
            var env = try self.env.clone(self.alloc);
            try env.put("DYLD_LIBRARY_PATH", angle);
            return self.runner.run(.{ .argv = argv, .cwd = fixture, .env = &env });
        };
        return self.runner.run(.{ .argv = argv, .cwd = fixture });
    }

    /// Every multiply-* line reports the same metrics against the continuous reference.
    fn recordBudget(self: *Parity, text: []const u8) !void {
        const marker = ": PASS=";
        var lines = splitLines(text);
        while (lines.next()) |raw| {
            const line = trimReturn(raw);
            const at = std.mem.indexOf(u8, line, marker) orelse continue;
            if (!std.mem.startsWith(u8, line, "multiply-")) continue;
            var metrics: std.json.ObjectMap = .empty;
            var pairs = std.mem.tokenizeAny(u8, line[at + 2 ..], &std.ascii.whitespace);
            while (pairs.next()) |pair| {
                const key, const value = std.mem.cutScalar(u8, pair, '=') orelse return error.InvalidReport;
                try metrics.put(self.alloc, key, if (std.mem.eql(u8, key, "PASS"))
                    .{ .bool = std.mem.eql(u8, value, "true") }
                else if (std.mem.eql(u8, key, "mae"))
                    .{ .float = try std.fmt.parseFloat(f64, value) }
                else
                    .{ .integer = try std.fmt.parseInt(i64, value, 10) });
            }
            const slot = try self.evidence.getOrPut(self.alloc, "multiply");
            if (!slot.found_existing) slot.value_ptr.* = .{ .object = .empty };
            try slot.value_ptr.object.put(self.alloc, line[0..at], .{ .object = metrics });
        }
    }

    fn recordComparison(self: *Parity, result: Output, expected: bool) !void {
        var found: ?[]const u8 = null;
        var lines = splitLines(result.stdout);
        while (lines.next()) |line| if (std.mem.startsWith(u8, line, "metal-parity: PASS=")) {
            if (found != null) return error.AmbiguousComparison;
            found = trimReturn(line);
        };
        const line = found orelse return error.MissingComparison;
        const passed = try reportField(line, "PASS");
        const actual = std.mem.eql(u8, passed, "true");
        if (!actual and !std.mem.eql(u8, passed, "false")) return error.InvalidReport;
        const pixels = try std.fmt.parseInt(i64, try reportField(line, "pixels"), 10);
        const mismatched = try std.fmt.parseInt(i64, try reportField(line, "mismatched"), 10);
        var metrics: std.json.ObjectMap = .empty;
        try metrics.put(self.alloc, "passed", .{ .bool = actual });
        try metrics.put(self.alloc, "pixels", .{ .integer = pixels });
        try metrics.put(self.alloc, "mismatched", .{ .integer = mismatched });
        try metrics.put(self.alloc, "max_delta", .{ .integer = try std.fmt.parseInt(i64, try reportField(line, "max_delta"), 10) });
        try metrics.put(self.alloc, "mae", .{ .float = try std.fmt.parseFloat(f64, try reportField(line, "mae")) });
        // Preserve the measured result in the failure report before enforcing the contract.
        try self.put(if (expected) "parity" else "negative_control", .{ .object = metrics });
        if (actual != expected or pixels != pixel_count or (result.code == 0) != actual) return error.UnexpectedComparison;
        // The control must fail for its pixels, not for an arbitrary error.
        if (!expected and (mismatched != control_count or std.mem.indexOf(u8, result.stdout, "MetalParityFailed") == null))
            return error.UnexpectedComparison;
    }

    /// Preserves any identity printed before a renderer failure, then enforces its exit status.
    fn recordDevice(self: *Parity, result: Output) !void {
        var device: std.json.ObjectMap = .empty;
        var lines = splitLines(result.stdout);
        while (lines.next()) |line| {
            const key, const value = std.mem.cutScalar(u8, trimReturn(line), '=') orelse continue;
            try device.put(self.alloc, key, .{ .string = value });
        }
        if (device.count() != 0) try self.put("device", .{ .object = device });
        const renderer = if (device.get("renderer")) |value| value.string else "";
        const name = std.mem.trim(u8, renderer, &std.ascii.whitespace);
        if (name.len != 0) try self.putText("device_class", deviceClass(name));
        try result.check();
        if (name.len == 0) return error.MissingRendererIdentity;
    }

    fn compare(self: *Parity, oracle: []const []const u8, flag: []const u8, fixture: []const u8, path: []const u8, passing: bool) !void {
        const result = try self.runMerged(try std.mem.concat(self.alloc, []const u8, &.{ oracle, &.{ flag, fixture, path } }));
        if (passing) {
            try self.print(&.{result.stdout});
            try self.recordBudget(result.stdout);
        }
        try self.recordComparison(result, passing);
    }

    fn run(self: *Parity, options: Options, tmp: []const u8) !void {
        const fixture = try self.join(tmp, "fixture");
        // The existing Zig comparator is named --compare-metal but accepts either
        // backend's top-down RGBA8 data, validating the oracle and inputs anew.
        const oracle: []const []const u8 = if (options.oracle) |path|
            &.{try std.fs.path.resolve(self.alloc, &.{ try std.process.currentPathAlloc(self.io, self.alloc), path })}
        else
            &.{ "zig", "build", "shader-parity", "-Dsluice=false", "-j2", "--" };
        // The multiply fixture is checked against a premultiplied continuous reference
        // with a budget of 1 LSB per blend operation that touched each pixel.
        const multiply = options.fixture == .multiply;
        const mode: []const []const u8 = if (multiply) &.{"--multiply"} else &.{};
        const export_flag = if (multiply) "--export-multiply" else "--export-metal";
        const compare_flag = if (multiply) "--compare-multiply" else "--compare-metal";
        const expected = try self.join(fixture, if (multiply) "reference.rgba" else "cpu.rgba");

        const exported = try self.runMerged(try std.mem.concat(self.alloc, []const u8, &.{ oracle, &.{ export_flag, fixture } }));
        try self.print(&.{exported.stdout});
        try exported.check();
        try self.recordBudget(exported.stdout);
        try self.putText("inputs_sha256", try self.hex(try self.read(try self.join(fixture, "inputs.sha256"))));
        try self.put("cpu_sha256", try self.digest(try self.join(fixture, "cpu.rgba")));
        if (multiply) try self.put("reference_sha256", try self.digest(expected));

        const pixels = try self.join(options.output, try std.fmt.allocPrint(self.alloc, "{t}{s}.rgba", .{ options.api, if (multiply) "-multiply" else "" }));
        const renderer = switch (options.api) {
            .metal => try self.runner.run(.{ .argv = try std.mem.concat(self.alloc, []const u8, &.{ &.{ "sh", "tests/metal_parity.sh", fixture, pixels }, mode }) }),
            .gles3 => try self.gles3(fixture, try self.join(tmp, "gles3"), mode),
        };
        if (options.api == .metal) {
            if (renderer.code == 77 and std.mem.eql(u8, std.mem.trim(u8, renderer.stderr, &std.ascii.whitespace), "metal-parity: no Metal device")) {
                try self.putText("status", "no_device");
                try self.putText("device_class", "absent");
                if (options.allow_missing_metal)
                    return self.print(&.{"::warning::No Metal device. Metal pixel parity was not measured."});
            }
        } else {
            var shaders: std.json.ObjectMap = .empty;
            var folder = try Io.Dir.cwd().openDir(self.io, fixture, .{ .iterate = true });
            defer folder.close(self.io);
            var files = folder.iterate();
            while (try files.next(self.io)) |entry| if (std.mem.endsWith(u8, entry.name, ".glsl")) {
                const name = try self.alloc.dupe(u8, entry.name);
                try shaders.put(self.alloc, name, try self.digest(try self.join(fixture, name)));
            };
            try self.put("glsl_sha256", .{ .object = shaders });
        }
        try self.print(&.{ renderer.stdout, " ", renderer.stderr });
        try self.recordDevice(renderer);
        if (options.api == .gles3) try self.write(pixels, try self.read(try self.join(fixture, "gles3.rgba")));
        try self.put("readback_sha256", try self.digest(pixels));

        try self.compare(oracle, compare_flag, fixture, pixels, true);
        // Start with the expected image so tolerated GPU differences cannot change
        // the control count. The bad pixels exceed the shared 0.5% tolerance and
        // every per-pixel multiply budget.
        const changed = try self.read(expected);
        for (0..control_count) |pixel| changed[pixel * 4 + 3] ^= 255;
        const negative = try self.join(tmp, "wrong-alpha.rgba");
        try self.write(negative, changed);
        try self.compare(oracle, compare_flag, fixture, negative, false);
        try self.putText("status", "passed");
    }

    /// Runs the checks and always leaves evidence.json, including after a failure.
    fn execute(self: *Parity, options: Options) !void {
        const cwd = Io.Dir.cwd();
        // An existing directory could hold evidence from another run.
        if (std.fs.path.dirname(options.output)) |parent| try cwd.createDirPath(self.io, parent);
        try cwd.createDir(self.io, options.output, .default_dir);
        try self.putText("api", @tagName(options.api));
        try self.putText("fixture", @tagName(options.fixture));
        try self.putText("host", self.host);
        try self.putText("status", "failed");
        try self.put("revision", if (self.env.get("GITHUB_SHA")) |sha| .{ .string = sha } else .null);

        const result = self.runInTemp(options);
        sortKeys(&self.evidence);
        const report = try std.json.Stringify.valueAlloc(self.alloc, Value{ .object = self.evidence }, .{ .whitespace = .indent_2, .escape_unicode = true });
        try self.print(&.{report});
        try self.write(try self.join(options.output, "evidence.json"), try std.mem.concat(self.alloc, u8, &.{ report, "\n" }));
        return result;
    }

    fn runInTemp(self: *Parity, options: Options) !void {
        const cwd = Io.Dir.cwd();
        const base = if (self.env.get("TMPDIR")) |path| (if (path.len != 0) path else "/tmp") else "/tmp";
        var random: [8]u8 = undefined;
        self.io.random(&random);
        const name = try std.fmt.allocPrint(self.alloc, "burin-parity-{x}", .{&random});
        const path = try self.join(try cwd.realPathFileAlloc(self.io, base, self.alloc), name);
        const Permissions = Io.File.Permissions;
        try cwd.createDir(self.io, path, if (@hasDecl(Permissions, "fromMode")) .fromMode(0o700) else .default_dir);
        defer cwd.deleteTree(self.io, path) catch |err| std.debug.print("{s}: {t}\n", .{ path, err });
        try self.run(options, path);
    }
};

fn splitLines(text: []const u8) std.mem.SplitIterator(u8, .scalar) {
    return std.mem.splitScalar(u8, text, '\n');
}

fn trimReturn(line: []const u8) []const u8 {
    return if (std.mem.endsWith(u8, line, "\r")) line[0 .. line.len - 1] else line;
}

/// Finds `name=value` after the line's label.
fn reportField(line: []const u8, name: []const u8) ![]const u8 {
    var pairs = std.mem.tokenizeAny(u8, line, &std.ascii.whitespace);
    _ = pairs.next();
    while (pairs.next()) |pair| {
        const key, const value = std.mem.cutScalar(u8, pair, '=') orelse return error.InvalidReport;
        if (std.mem.eql(u8, key, name)) return value;
    }
    return error.InvalidReport;
}

fn deviceClass(name: []const u8) []const u8 {
    for ([_][]const u8{ "swiftshader", "llvmpipe", "softpipe", "software", "swrast", "warp" }) |word|
        if (std.ascii.findIgnoreCase(name, word) != null) return "software";
    for ([_][]const u8{ "virtual", "vmware", "virgl" }) |word|
        if (std.ascii.findIgnoreCase(name, word) != null) return "virtual";
    return "device";
}

/// Decodes the one exported shader string for `stage`.
fn shaderLiteral(alloc: Allocator, module: []const u8, stage: []const u8) ![]const u8 {
    const prefix = try std.fmt.allocPrint(alloc, "export const WEBGL2_UBER_{s}_GLSL = ", .{stage});
    var found: ?[]const u8 = null;
    var lines = splitLines(module);
    while (lines.next()) |line| if (std.mem.startsWith(u8, line, prefix)) {
        if (found != null) return error.AmbiguousShader;
        found = trimReturn(line)[prefix.len..];
    };
    var literal = found orelse return error.MissingShader;
    if (std.mem.endsWith(u8, literal, ";")) literal = literal[0 .. literal.len - 1];
    return std.json.parseFromSliceLeaky([]const u8, alloc, literal, .{ .allocate = .alloc_always });
}

const ByKey = struct {
    keys: []const []const u8,

    pub fn lessThan(self: ByKey, a: usize, b: usize) bool {
        return std.mem.lessThan(u8, self.keys[a], self.keys[b]);
    }
};

fn sortKeys(map: *std.json.ObjectMap) void {
    map.sort(ByKey{ .keys = map.keys() });
    for (map.values()) |*value| if (value.* == .object) sortKeys(&value.object);
}

const System = struct {
    alloc: Allocator,
    io: Io,

    fn call(context: *anyopaque, command: Command) anyerror!Output {
        const self: *System = @ptrCast(@alignCast(context));
        const result = try std.process.run(self.alloc, self.io, .{
            .argv = command.argv,
            .cwd = if (command.cwd) |path| .{ .path = path } else .inherit,
            .environ_map = command.env,
        });
        return .{
            .code = switch (result.term) {
                .exited => |code| code,
                else => -1,
            },
            .stdout = result.stdout,
            .stderr = result.stderr,
        };
    }
};

fn hostName(alloc: Allocator) ![]const u8 {
    if (builtin.os.tag == .windows) return "Windows";
    const uts = std.posix.uname();
    return std.fmt.allocPrint(alloc, "{s}-{s}-{s}", .{
        std.mem.sliceTo(&uts.sysname, 0), std.mem.sliceTo(&uts.release, 0), std.mem.sliceTo(&uts.machine, 0),
    });
}

fn parseOptions(args: []const []const u8) !Options {
    var options: Options = undefined;
    var positional: usize = 0;
    var oracle: ?[]const u8 = null;
    var allow_missing_metal = false;
    var fixture: @FieldType(Options, "fixture") = .normal;
    var at: usize = 0;
    while (at < args.len) : (at += 1) {
        const arg = args[at];
        if (std.mem.eql(u8, arg, "--allow-missing-metal")) {
            allow_missing_metal = true;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            at += 1;
            if (at == args.len) return error.MissingValue;
            if (std.mem.eql(u8, arg, "--oracle")) {
                oracle = args[at];
            } else if (std.mem.eql(u8, arg, "--fixture")) {
                fixture = std.meta.stringToEnum(@TypeOf(fixture), args[at]) orelse return error.UnknownFixture;
            } else return error.UnknownOption;
        } else {
            switch (positional) {
                0 => options.api = std.meta.stringToEnum(@TypeOf(options.api), arg) orelse return error.UnknownApi,
                1 => options.output = arg,
                else => return error.TooManyArguments,
            }
            positional += 1;
        }
    }
    if (positional != 2) return error.MissingArgument;
    options.oracle = oracle;
    options.allow_missing_metal = allow_missing_metal;
    options.fixture = fixture;
    return options;
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const args = (try init.minimal.args.toSlice(alloc))[1..];
    const options = parseOptions(args) catch |err|
        std.process.fatal("{t}\nusage: gpu_parity metal|gles3 OUTPUT [--oracle PATH] [--allow-missing-metal] [--fixture normal|multiply]", .{err});
    var system: System = .{ .alloc = alloc, .io = init.io };
    var parity: Parity = .{
        .alloc = alloc,
        .io = init.io,
        .env = init.environ_map,
        .runner = .{ .context = &system, .call = System.call },
        .host = try hostName(alloc),
    };
    try parity.execute(options);
}

const t = std.testing;

/// Stands in for the oracle, renderer and comparator without starting a process.
const Fake = struct {
    alloc: Allocator,
    code: i64 = 0,
    stdout: []const u8 = "",
    stderr: []const u8 = "metal-parity: readback failed\n",

    const passed = "metal-parity: PASS=true pixels=15360 mismatched=0 max_delta=0 mae=0.0000\n";

    fn write(path: []const u8, bytes: []const u8) !void {
        try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = path, .data = bytes });
    }

    fn call(context: *anyopaque, command: Command) anyerror!Output {
        const self: *Fake = @ptrCast(@alignCast(context));
        const argv = command.argv;
        if (std.mem.eql(u8, argv[0], "sh")) {
            try t.expectEqualStrings("tests/metal_parity.sh", argv[1]);
            if (self.code != 77) try write(argv[3], &@as([64]u8, @splat(0)));
            return .{ .code = self.code, .stdout = self.stdout, .stderr = self.stderr };
        }
        const fixture = argv[2];
        if (std.mem.eql(u8, argv[1], "--export-metal")) {
            try Io.Dir.cwd().createDir(t.io, fixture, .default_dir);
            try write(try std.fs.path.join(self.alloc, &.{ fixture, "inputs.sha256" }), &@as([32]u8, @splat(0)));
            try write(try std.fs.path.join(self.alloc, &.{ fixture, "cpu.rgba" }), &@as([640]u8, @splat(0)));
            return .{ .code = 0 };
        }
        try t.expectEqualStrings("--compare-metal", argv[1]);
        if (std.mem.endsWith(u8, argv[3], "metal.rgba")) return .{ .code = 0, .stdout = passed };
        // Only the alpha bytes of the first row may differ from the oracle.
        const changed = try Io.Dir.cwd().readFileAlloc(t.io, argv[3], self.alloc, .limited(max_file_bytes));
        try t.expectEqual(640, changed.len);
        for (changed, 0..) |byte, i| try t.expectEqual(@as(u8, if (i % 4 == 3) 255 else 0), byte);
        return failure(self.alloc, 160, "MetalParityFailed");
    }
};

fn failure(alloc: Allocator, mismatched: usize, name: []const u8) !Output {
    return .{ .code = 1, .stdout = try std.fmt.allocPrint(alloc, "metal-parity: PASS=false pixels=15360 mismatched={d} max_delta=255 mae=0.32\nerror: {s}", .{ mismatched, name }) };
}

fn testParity(alloc: Allocator, env: *const std.process.Environ.Map, fake: *Fake) Parity {
    return .{ .alloc = alloc, .io = t.io, .env = env, .runner = .{ .context = fake, .call = Fake.call }, .host = "test-host", .quiet = true };
}

fn expectJson(alloc: Allocator, expected: []const u8, actual: ?Value) !void {
    var value = actual orelse return error.MissingEvidence;
    if (value == .object) sortKeys(&value.object);
    try t.expectEqualStrings(expected, try std.json.Stringify.valueAlloc(alloc, value, .{}));
}

test "a failed measurement is preserved" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const env: std.process.Environ.Map = .init(alloc);
    var fake: Fake = .{ .alloc = alloc };
    var parity = testParity(alloc, &env, &fake);
    try t.expectError(error.UnexpectedComparison, parity.recordComparison(try failure(alloc, 77, "MetalParityFailed"), true));
    const metrics = parity.evidence.get("parity").?.object;
    try t.expectEqual(5, metrics.count());
    try t.expectEqual(false, metrics.get("passed").?.bool);
    try t.expectEqual(15360, metrics.get("pixels").?.integer);
    try t.expectEqual(77, metrics.get("mismatched").?.integer);
    try t.expectEqual(255, metrics.get("max_delta").?.integer);
    try t.expectEqual(0.32, metrics.get("mae").?.float);
}

test "only the exact pixel rejection satisfies the control" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const env: std.process.Environ.Map = .init(alloc);
    var fake: Fake = .{ .alloc = alloc };
    var parity = testParity(alloc, &env, &fake);
    try parity.recordComparison(try failure(alloc, 160, "MetalParityFailed"), false);
    for ([_]Output{
        try failure(alloc, 159, "MetalParityFailed"),
        try failure(alloc, 161, "MetalParityFailed"),
        try failure(alloc, 160, "DriverError"),
    }) |result| try t.expectError(error.UnexpectedComparison, parity.recordComparison(result, false));
}

test "the multiply budget is recorded" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const env: std.process.Environ.Map = .init(alloc);
    var fake: Fake = .{ .alloc = alloc };
    var parity = testParity(alloc, &env, &fake);
    try parity.recordBudget("metal-parity: PASS=false pixels=15360 mismatched=2 max_delta=3 mae=0.01\n" ++
        "multiply-gpu: PASS=false pixels=15360 over_budget=2 max_delta=3 max_excess=1 " ++
        "max_delta_mul0=1 max_delta_mul1=3 max_delta_mul2=2 mae=0.0100\n");
    try t.expectEqual(1, parity.evidence.count());
    const budget = parity.evidence.get("multiply").?.object;
    try t.expectEqual(1, budget.count());
    const metrics = budget.get("multiply-gpu").?.object;
    try t.expectEqual(9, metrics.count());
    try t.expectEqual(false, metrics.get("PASS").?.bool);
    try t.expectEqual(0.01, metrics.get("mae").?.float);
    inline for (.{ .{ "pixels", 15360 }, .{ "over_budget", 2 }, .{ "max_delta", 3 }, .{ "max_excess", 1 }, .{ "max_delta_mul0", 1 }, .{ "max_delta_mul1", 3 }, .{ "max_delta_mul2", 2 } }) |item|
        try t.expectEqual(item[1], metrics.get(item[0]).?.integer);
}

test "the report keeps the renderer identity" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env: std.process.Environ.Map = .init(alloc);
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", alloc);
    try env.put("TMPDIR", root);

    const identity = "vendor=Mesa\nrenderer=llvmpipe (LLVM 17.0.6, 256 bits)\nversion=OpenGL ES 3.2\n";
    const Case = struct {
        code: i64,
        stdout: []const u8,
        stderr: []const u8 = "metal-parity: readback failed\n",
        allow: bool = false,
        raised: ?anyerror,
        status: []const u8,
        device: ?[]const u8,
        class: ?[]const u8,
    };
    const no_device = "metal-parity: no Metal device\n";
    const cases = [_]Case{
        .{ .code = 1, .stdout = identity, .raised = error.CommandFailed, .status = "failed", .device = "{\"renderer\":\"llvmpipe (LLVM 17.0.6, 256 bits)\",\"vendor\":\"Mesa\",\"version\":\"OpenGL ES 3.2\"}", .class = "software" },
        .{ .code = 1, .stdout = "", .raised = error.CommandFailed, .status = "failed", .device = null, .class = null },
        .{ .code = 1, .stdout = "renderer= \nvendor=Me", .raised = error.CommandFailed, .status = "failed", .device = "{\"renderer\":\" \",\"vendor\":\"Me\"}", .class = null },
        .{ .code = 0, .stdout = "renderer=\t\nos=15.1\n", .raised = error.MissingRendererIdentity, .status = "failed", .device = "{\"os\":\"15.1\",\"renderer\":\"\\t\"}", .class = null },
        .{ .code = 0, .stdout = "renderer=Apple M2\n", .raised = null, .status = "passed", .device = "{\"renderer\":\"Apple M2\"}", .class = "device" },
        // A missing device is only acceptable when the caller says so.
        .{ .code = 77, .stdout = "", .stderr = no_device, .raised = error.CommandFailed, .status = "no_device", .device = null, .class = "absent" },
        .{ .code = 77, .stdout = "", .stderr = no_device, .allow = true, .raised = null, .status = "no_device", .device = null, .class = "absent" },
        .{ .code = 77, .stdout = "", .allow = true, .raised = error.CommandFailed, .status = "failed", .device = null, .class = null },
    };
    for (cases, 0..) |case, i| {
        var fake: Fake = .{ .alloc = alloc, .code = case.code, .stdout = case.stdout, .stderr = case.stderr };
        var parity = testParity(alloc, &env, &fake);
        const output = try std.fmt.allocPrint(alloc, "{s}/out-{d}", .{ root, i });
        const result = parity.execute(.{ .api = .metal, .output = output, .oracle = "oracle", .allow_missing_metal = case.allow });
        if (case.raised) |err| try t.expectError(err, result) else try result;
        const report = try parity.read(try parity.join(output, "evidence.json"));
        const evidence = try std.json.parseFromSliceLeaky(Value, alloc, report, .{});
        try t.expectEqualStrings(case.status, evidence.object.get("status").?.string);
        try t.expectEqualStrings("test-host", evidence.object.get("host").?.string);
        if (case.device) |device| try expectJson(alloc, device, evidence.object.get("device")) else try t.expect(evidence.object.get("device") == null);
        if (case.class) |class| try t.expectEqualStrings(class, evidence.object.get("device_class").?.string) else try t.expect(evidence.object.get("device_class") == null);
        // The renderer's own error text belongs in the log, not in the evidence.
        try t.expect(std.mem.indexOf(u8, report, "readback failed") == null);
        // Evidence from an earlier run is never overwritten.
        try t.expectError(error.PathAlreadyExists, parity.execute(.{ .api = .metal, .output = output, .oracle = "oracle" }));
    }
}

test "options" {
    const full = try parseOptions(&.{ "metal", "out", "--allow-missing-metal", "--fixture", "multiply", "--oracle", "bin" });
    try t.expect(full.api == .metal and full.fixture == .multiply and full.allow_missing_metal);
    try t.expectEqualStrings("bin", full.oracle.?);
    for ([_][]const []const u8{ &.{"metal"}, &.{ "vulkan", "out" }, &.{ "metal", "out", "--fixture", "other" }, &.{ "metal", "out", "--oracle" }, &.{ "metal", "out", "extra" }, &.{ "metal", "out", "--unknown", "x" } }) |args|
        try t.expect(std.meta.isError(parseOptions(args)));
}
