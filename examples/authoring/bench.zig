const std = @import("std");
const Writer = std.Io.Writer;

pub fn brief(w: *Writer) !void {
    try w.writeAll(
        \\Theme a live music event poster in Zig. Use the supplied API and no JavaScript.
        \\Give the show a distinct visual identity and make the reservation action easy to find.
        \\Use the following copy exactly.
        \\  Title   "Signal Bloom"
        \\  Detail  "Room 02 / 21:00"
        \\  Label   "Two seats left"
        \\  Action  "Reserve seats"
        \\Adapt the layout for widths 320, 768 and 1440. Verify that the action stays
        \\fully visible and usable at each width and at 320 with the on-screen keyboard open.
        \\
    );
}

const Ids = std.StaticBitSet(256);
const max_line = 512;

// Zig's JSON integer decoder also accepts quoted numbers and integral floats.
// Keep the original tokens so the trial format can require unsigned integers.
const Trial = struct {
    version: std.json.Value,
    pair: std.json.Value,
    arm: std.json.Value,
    tokens: std.json.Value,
    elapsed_ms: std.json.Value,
    repairs: std.json.Value,
    accepted: bool,
};

fn uint(v: std.json.Value) !u32 {
    if (v != .number_string) return error.InvalidRecord;
    return std.fmt.parseUnsigned(u32, v.number_string, 10) catch error.InvalidRecord;
}

const Arm = struct {
    seen: Ids = .empty,
    first_pass: Ids = .empty,
    accepted: Ids = .empty,
    tokens: u64 = 0,
    elapsed_ms: u64 = 0,
    repairs: u64 = 0,

    fn add(self: *Arm, trial: Trial) !void {
        const id = try uint(trial.pair);
        if (id >= Ids.bit_length) return error.PairOutOfRange;
        if (self.seen.isSet(id)) return error.DuplicateTrial;
        const repairs = try uint(trial.repairs);
        self.seen.set(id);
        self.first_pass.setValue(id, trial.accepted and repairs == 0);
        self.accepted.setValue(id, trial.accepted);
        // At most 256 u32 values contribute to each total, including failures.
        self.tokens += try uint(trial.tokens);
        self.elapsed_ms += try uint(trial.elapsed_ms);
        self.repairs += repairs;
    }

    fn totals(self: *const Arm) Totals {
        return .{
            .first_pass = self.first_pass.count(),
            .accepted = self.accepted.count(),
            .tokens = self.tokens,
            .elapsed_ms = self.elapsed_ms,
            .repairs = self.repairs,
        };
    }
};

const Totals = struct {
    first_pass: usize,
    accepted: usize,
    tokens: u64,
    elapsed_ms: u64,
    repairs: u64,
};

const Outcomes = struct {
    both: usize,
    baseline_only: usize,
    assisted_only: usize,
    neither: usize,

    fn compare(baseline: Ids, assisted: Ids, pairs: usize) Outcomes {
        return .{
            .both = baseline.intersectWith(assisted).count(),
            .baseline_only = baseline.differenceWith(assisted).count(),
            .assisted_only = assisted.differenceWith(baseline).count(),
            .neither = pairs - baseline.unionWith(assisted).count(),
        };
    }
};

pub fn score(w: *Writer, data: []const u8) !void {
    if (data.len > 2 * Ids.bit_length * (max_line + 1)) return error.InputTooLong;
    var baseline: Arm = .{};
    var assisted: Arm = .{};
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (line.len > max_line) return error.LineTooLong;
        if (std.mem.trim(u8, line, " \t\r").len == 0) continue;

        var scratch: [4096]u8 = undefined;
        var arena = std.heap.FixedBufferAllocator.init(&scratch);
        const trial = std.json.parseFromSliceLeaky(Trial, arena.allocator(), line, .{
            .parse_numbers = false,
        }) catch return error.InvalidRecord;
        if (try uint(trial.version) != 1) return error.UnsupportedVersion;
        if (trial.arm != .string) return error.InvalidRecord;
        if (std.mem.eql(u8, trial.arm.string, "baseline")) {
            try baseline.add(trial);
        } else if (std.mem.eql(u8, trial.arm.string, "assisted")) {
            try assisted.add(trial);
        } else return error.InvalidRecord;
    }

    if (!baseline.seen.eql(assisted.seen)) return error.MissingPair;
    const pairs = baseline.seen.count();
    if (pairs == 0) return error.NoTrials;
    try std.json.Stringify.value(.{
        .version = 1,
        .pairs = pairs,
        .baseline = baseline.totals(),
        .assisted = assisted.totals(),
        .first_pass = Outcomes.compare(baseline.first_pass, assisted.first_pass, pairs),
        .accepted = Outcomes.compare(baseline.accepted, assisted.accepted, pairs),
    }, .{}, w);
    try w.writeByte('\n');
}

// Synthetic test fixtures only.
const b0 =
    \\{"version":1,"pair":0,"arm":"baseline","tokens":11,"elapsed_ms":23,"repairs":2,"accepted":false}
;
const a0 =
    \\{"version":1,"pair":0,"arm":"assisted","tokens":3,"elapsed_ms":7,"repairs":0,"accepted":true}
;
const b1 =
    \\{"version":1,"pair":1,"arm":"baseline","tokens":5,"elapsed_ms":13,"repairs":1,"accepted":true}
;
const a1 =
    \\{"version":1,"pair":1,"arm":"assisted","tokens":9,"elapsed_ms":17,"repairs":0,"accepted":false}
;
const both_failed =
    \\{"version":1,"pair":255,"arm":"assisted","tokens":4294967295,"elapsed_ms":10,"repairs":1,"accepted":false}
    \\{"version":1,"pair":255,"arm":"baseline","tokens":4,"elapsed_ms":10,"repairs":1,"accepted":false}
;

test "all pairs count, including failed runs and repairs, independent of order" {
    var buf: [512]u8 = undefined;
    var w = Writer.fixed(&buf);
    try score(&w, a1 ++ "\r\n" ++ b0 ++ "\n" ++ both_failed ++ "\n" ++ b1 ++ "\n" ++ a0);
    const result = try std.json.parseFromSlice(struct {
        version: u32,
        pairs: usize,
        baseline: Totals,
        assisted: Totals,
        first_pass: Outcomes,
        accepted: Outcomes,
    }, std.testing.allocator, w.buffered(), .{});
    defer result.deinit();
    const s = result.value;
    try std.testing.expectEqual(1, s.version);
    try std.testing.expectEqual(3, s.pairs);
    try std.testing.expectEqualDeep(Totals{ .first_pass = 0, .accepted = 1, .tokens = 20, .elapsed_ms = 46, .repairs = 4 }, s.baseline);
    try std.testing.expectEqualDeep(Totals{ .first_pass = 1, .accepted = 1, .tokens = 4_294_967_307, .elapsed_ms = 34, .repairs = 1 }, s.assisted);
    try std.testing.expectEqualDeep(Outcomes{ .both = 0, .baseline_only = 0, .assisted_only = 1, .neither = 2 }, s.first_pass);
    try std.testing.expectEqualDeep(Outcomes{ .both = 0, .baseline_only = 1, .assisted_only = 1, .neither = 1 }, s.accepted);

    var other: [512]u8 = undefined;
    var reordered = Writer.fixed(&other);
    try score(&reordered, b0 ++ "\n" ++ a0 ++ "\n" ++ b1 ++ "\n" ++ a1 ++ "\n" ++ both_failed ++ "\n");
    try std.testing.expectEqualStrings(w.buffered(), reordered.buffered());
}

test "invalid inputs never produce partial summaries" {
    var buf: [512]u8 = undefined;
    var w = Writer.fixed(&buf);
    try std.testing.expectError(error.NoTrials, score(&w, " \r\n"));
    try std.testing.expectError(error.DuplicateTrial, score(&w, b0 ++ "\n" ++ a0 ++ "\n" ++ b0));
    try std.testing.expectError(error.MissingPair, score(&w, b0 ++ "\n" ++ a1));
    try std.testing.expectError(error.MissingPair, score(&w, b0 ++ "\n" ++ a0 ++ "\n" ++ b1));
    const long_line: [max_line + 1]u8 = @splat(' ');
    try std.testing.expectError(error.LineTooLong, score(&w, &long_line));
    const fields = ",\"arm\":\"baseline\",\"tokens\":1,\"elapsed_ms\":4,\"repairs\":0,\"accepted\":false}";
    try std.testing.expectError(error.UnsupportedVersion, score(&w, "{\"version\":2,\"pair\":0" ++ fields));
    try std.testing.expectError(error.PairOutOfRange, score(&w, "{\"version\":1,\"pair\":256" ++ fields));
    for ([_][]const u8{
        "{",
        "{}",
        b0 ++ "{}",
        "{\"version\":1,\"version\":1,\"pair\":0" ++ fields,
        "{\"version\":1,\"pair\":0,\"quality\":5" ++ fields,
        "{\"version\":1,\"pair\":\"0\"" ++ fields,
        "{\"version\":1,\"pair\":-1" ++ fields,
        "{\"version\":1,\"pair\":0.0" ++ fields,
        "{\"version\":1,\"pair\":4294967296" ++ fields,
    }) |bad| try std.testing.expectError(error.InvalidRecord, score(&w, bad));
    try std.testing.expectEqual(0, w.buffered().len);
}

test "brief contains exact copy and covers each viewport" {
    var buf: [1024]u8 = undefined;
    var w = Writer.fixed(&buf);
    try brief(&w);
    for ([_][]const u8{ "Signal Bloom", "Room 02 / 21:00", "Two seats left", "Reserve seats", "320", "768", "1440", "keyboard" }) |s|
        try std.testing.expect(std.mem.find(u8, w.buffered(), s) != null);
}
