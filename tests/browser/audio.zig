//! Audio decks, LUFS gain matching, hotkeys, portable src pinning and crossfade ramps.
//! Arguments: the site of tests/audio_site.zig at / and at ./.

const std = @import("std");
const loupe = @import("loupe");
const tabs = @import("tab.zig");
const Tab = tabs.Tab;

const sample_rate: u32 = 8000;
const duration_s: u32 = 2;

/// Tiny 16-bit mono PCM WAV so Chromium decodes, seeks and plays without external media.
fn makeWav(arena: std.mem.Allocator) ![]const u8 {
    const sample_count = sample_rate * duration_s;
    const data_bytes = sample_count * 2;
    const out = try arena.alloc(u8, 44 + data_bytes);
    @memcpy(out[0..4], "RIFF");
    std.mem.writeInt(u32, out[4..8], 36 + data_bytes, .little);
    @memcpy(out[8..12], "WAVE");
    @memcpy(out[12..16], "fmt ");
    std.mem.writeInt(u32, out[16..20], 16, .little);
    std.mem.writeInt(u16, out[20..22], 1, .little);
    std.mem.writeInt(u16, out[22..24], 1, .little);
    std.mem.writeInt(u32, out[24..28], sample_rate, .little);
    std.mem.writeInt(u32, out[28..32], sample_rate * 2, .little);
    std.mem.writeInt(u16, out[32..34], 2, .little);
    std.mem.writeInt(u16, out[34..36], 16, .little);
    @memcpy(out[36..40], "data");
    std.mem.writeInt(u32, out[40..44], data_bytes, .little);
    for (0..sample_count) |i| {
        const phase = @as(f32, @floatFromInt(i % 18)) / 18.0;
        const tri = if (phase < 0.5) phase * 4.0 - 1.0 else 3.0 - phase * 4.0;
        const pcm: i16 = @intFromFloat(tri * 4000.0);
        std.mem.writeInt(i16, out[44 + i * 2 ..][0..2], pcm, .little);
    }
    return out;
}

const WavRoute = struct {
    wav: []const u8,
    cors_url: ?[]const u8 = null,

    pub fn route(self: *WavRoute, request: tabs.Request) !tabs.Action {
        if (!std.mem.eql(u8, request.method, "GET")) return .pass;
        if (self.cors_url) |url| {
            if (std.mem.eql(u8, request.url, url)) {
                return .{ .respond = .{
                    .content_type = "audio/wav",
                    .headers = &.{.{ .name = "Accept-Ranges", .value = "none" }},
                    .body = self.wav,
                } };
            }
        }
        if (std.mem.endsWith(u8, request.path(), ".wav")) {
            return .{ .respond = .{
                .content_type = "audio/wav",
                .headers = &.{.{ .name = "Accept-Ranges", .value = "none" }},
                .body = self.wav,
            } };
        }
        return .pass;
    }
};

fn checkStaticPolicy(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const source = try std.Io.Dir.cwd().readFileAlloc(init.io, "src/audio.js", arena, .limited(1 << 20));
    const forbidden = [_][]const u8{
        "innerHTML",
        "outerHTML",
        "insertAdjacentHTML",
        "document.write",
        "eval(",
        "new Function",
        ".style.",
    };
    for (forbidden) |token| {
        if (std.mem.find(u8, source, token) != null) {
            std.debug.print("forbidden token in src/audio.js: {s}\n", .{token});
            return error.ForbiddenAudioJsToken;
        }
    }
}

fn stage(init: std.process.Init, path: []const u8, prefix: []const u8) ![]const loupe.static_server.MemoryFile {
    const arena = init.arena.allocator();
    var files: std.ArrayList(loupe.static_server.MemoryFile) = .empty;
    var dir = try std.Io.Dir.cwd().openDir(init.io, path, .{ .iterate = true });
    defer dir.close(init.io);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(init.io)) |entry| {
        if (entry.kind != .file) continue;
        try files.append(arena, .{
            .path = try std.mem.concat(arena, u8, &.{ prefix, entry.path }),
            .body = try dir.readFileAlloc(init.io, entry.path, arena, .limited(16 << 20)),
        });
    }
    return files.items;
}

fn waitAudioReady(tab: *Tab) !void {
    try tab.until("all('[data-burin-audio-deck]').length === 2 && all('[data-burin-audio-tab]').length === 5", .{});
    try tab.until("all('audio').every((el) => Number.isFinite(el.duration) && el.duration > 0.5)", .{});
}

fn renderingAndLufs(browser: *loupe.Browser, origin: []const u8, wav: []const u8) !void {
    var wav_route: WavRoute = .{ .wav = wav };
    const tab = try Tab.open(browser, .{ .route = .of(&wav_route) });
    defer tab.close();

    // Client-routed sites that use audio load audio-v1.js on every route so in-place navigation hydrates decks.
    try tab.goto(try std.fmt.allocPrint(tab.arena(), "{s}/plain.html", .{origin}));
    try tab.ready();
    try tab.is("all('script[src$=\"_burin/audio-v1.js\"]').length === 1", .{});
    try tab.is("all('[data-burin-audio-deck], [data-burin-audio]').length === 0", .{});

    try tab.goto(try std.fmt.allocPrint(tab.arena(), "{s}/", .{origin}));
    try waitAudioReady(tab);
    try tab.is("all('script[src$=\"_burin/audio-v1.js\"]').length === 1", .{});
    try tab.is(
        \\(() => {
        \\  const ab = one('[data-burin-audio-deck][data-burin-audio-group="ab"]');
        \\  const alt = one('[data-burin-audio-deck][data-burin-audio-group="alt"]');
        \\  const abFigs = all('[data-burin-audio][data-burin-audio-group="ab"]');
        \\  const altFigs = all('[data-burin-audio][data-burin-audio-group="alt"]');
        \\  const abTabs = all('[data-burin-audio-tab]', ab).map((el) => el.textContent);
        \\  const abGains = abFigs.map((el) => one('[data-burin-audio-gain]', el).textContent);
        \\  const altGains = altFigs.map((el) => one('[data-burin-audio-gain]', el).textContent);
        \\  const abSelectC = one('[data-burin-audio-select]', abFigs[2]).textContent;
        \\  return norm(one('strong', ab).textContent) === 'A/B <Deck>' &&
        \\    norm(one('figcaption', abFigs[0]).textContent) === 'Control & "reference"' &&
        \\    same(abTabs, ['Take <A> [A]', 'Take B [B]', 'Take C [E]']) &&
        \\    abSelectC === 'Take C [E]' &&
        \\    same(abGains, ['-5.3 dB', '+0.7 dB', '-3.3 dB']) &&
        \\    same(altGains, ['-0.3 dB', '+2.7 dB']);
        \\})()
    , .{});

    // Runtime defense-in-depth: duplicate ('A') and reserved ('L', '1') hotkeys are suppressed on tabs and keydown.
    try tab.run(
        \\() => {
        \\  const figs = all('[data-burin-audio][data-burin-audio-group="ab"]');
        \\  const dup = figs[2].cloneNode(true);
        \\  dup.setAttribute('data-burin-audio-hotkey', 'A');
        \\  figs[2].replaceWith(dup);
        \\  const resL = figs[1].cloneNode(true);
        \\  resL.setAttribute('data-burin-audio-hotkey', 'L');
        \\  figs[1].replaceWith(resL);
        \\}
    , .{});
    try tab.until(
        \\same(all('[data-burin-audio-deck][data-burin-audio-group="ab"] [data-burin-audio-tab]').map((el) => el.textContent), ['Take <A> [A]', 'Take B', 'Take C'])
    , .{});
    try tab.press("a");
    try tab.is(
        \\all('[data-burin-audio][data-burin-audio-group="ab"]')[0].getAttribute('data-burin-audio-active') === 'true' &&
        \\all('[data-burin-audio][data-burin-audio-group="ab"]')[2].getAttribute('data-burin-audio-active') === 'false'
    , .{});

    // Toggle LUFS Match OFF -> Bypass -> ON.
    try tab.click("one('[data-burin-audio-deck][data-burin-audio-group=\"ab\"] [data-burin-audio-match-toggle]')");
    try tab.until(
        \\all('[data-burin-audio][data-burin-audio-group="ab"] [data-burin-audio-gain]')
        \\  .every((el) => el.textContent === 'Bypass')
    , .{});
    try tab.is("one('[data-burin-audio-deck][data-burin-audio-group=\"ab\"] [data-burin-audio-match-toggle]').getAttribute('aria-pressed') === 'false'", .{});
    try tab.click("one('[data-burin-audio-deck][data-burin-audio-group=\"ab\"] [data-burin-audio-match-toggle]')");
    try tab.until("same(all('[data-burin-audio][data-burin-audio-group=\"ab\"] [data-burin-audio-gain]').map((el) => el.textContent), ['-5.3 dB', '+0.7 dB', '-3.3 dB'])", .{});
    try tab.noErrors();
}

fn switchingHotkeysAndSync(browser: *loupe.Browser, origin: []const u8, wav: []const u8) !void {
    var wav_route: WavRoute = .{ .wav = wav };
    const tab = try Tab.open(browser, .{ .route = .of(&wav_route) });
    defer tab.close();

    try tab.goto(try std.fmt.allocPrint(tab.arena(), "{s}/", .{origin}));
    try waitAudioReady(tab);

    // Start playback on Track A via toggle button.
    try tab.click("one('[data-burin-audio-deck][data-burin-audio-group=\"ab\"] [data-burin-audio-toggle]')");
    try tab.until("!all('[data-burin-audio][data-burin-audio-group=\"ab\"] audio')[0].paused", .{});
    try tab.until("all('[data-burin-audio][data-burin-audio-group=\"ab\"] audio')[0].currentTime >= 0.15", .{});

    // Switch to Track B via tab click: playhead transfers and A pauses after fade.
    try tab.click("one('[data-burin-audio-deck][data-burin-audio-group=\"ab\"] [data-burin-audio-tab=\"1\"]')");
    try tab.until(
        \\(() => {
        \\  const audios = all('[data-burin-audio][data-burin-audio-group="ab"] audio');
        \\  return audios[0].paused && !audios[1].paused && audios[1].currentTime >= 0.1;
        \\})()
    , .{});

    // Hotkey 'a' returns to Track A (index 0), never duplicate-hotkey Track C (index 2).
    try tab.press("a");
    try tab.until(
        \\(() => {
        \\  const figs = all('[data-burin-audio][data-burin-audio-group="ab"]');
        \\  return figs[0].getAttribute('data-burin-audio-active') === 'true' &&
        \\    figs[2].getAttribute('data-burin-audio-active') === 'false';
        \\})()
    , .{});

    // Hotkey 'r' restarts active track; 'l' toggles LUFS matching.
    try tab.until("all('[data-burin-audio][data-burin-audio-group=\"ab\"] audio')[0].currentTime >= 0.2", .{});
    try tab.press("r");
    try tab.until("all('[data-burin-audio][data-burin-audio-group=\"ab\"] audio')[0].currentTime < 0.2", .{});
    try tab.press("l");
    try tab.until("one('[data-burin-audio-deck][data-burin-audio-group=\"ab\"] [data-burin-audio-match-toggle]').textContent === 'LUFS Match: OFF'", .{});
    try tab.press("l");
    try tab.until("one('[data-burin-audio-deck][data-burin-audio-group=\"ab\"] [data-burin-audio-match-toggle]').textContent === 'LUFS Match: ON'", .{});

    // Typing inside an editable input must not trigger hotkeys.
    try tab.run(
        \\() => {
        \\  const input = document.createElement('input');
        \\  input.id = 'hk-guard';
        \\  document.body.append(input);
        \\  input.focus();
        \\}
    , .{});
    try tab.press("b");
    try tab.is("all('[data-burin-audio][data-burin-audio-group=\"ab\"]')[0].getAttribute('data-burin-audio-active') === 'true'", .{});
    try tab.run("() => one('#hk-guard').remove()", .{});

    // Focusing/clicking inside the alt deck routes hotkeys to alt, leaving ab untouched.
    try tab.click("one('[data-burin-audio-deck][data-burin-audio-group=\"alt\"] [data-burin-audio-tab=\"0\"]')");
    try tab.press("d");
    try tab.until(
        \\(() => {
        \\  const abFigs = all('[data-burin-audio][data-burin-audio-group="ab"]');
        \\  const altFigs = all('[data-burin-audio][data-burin-audio-group="alt"]');
        \\  return abFigs[0].getAttribute('data-burin-audio-active') === 'true' &&
        \\    altFigs[1].getAttribute('data-burin-audio-active') === 'true';
        \\})()
    , .{});

    // Native pause updates status text cleanly.
    try tab.run("() => all('[data-burin-audio][data-burin-audio-group=\"ab\"] audio')[0].pause()", .{});
    try tab.until("norm(one('[data-burin-audio-deck][data-burin-audio-group=\"ab\"] [data-burin-audio-status]').textContent) === 'Paused Take <A>'", .{});
    try tab.noErrors();
}

fn portableNavigationPinning(browser: *loupe.Browser, origin: []const u8, wav: []const u8) !void {
    var wav_route: WavRoute = .{ .wav = wav };
    const tab = try Tab.open(browser, .{ .route = .of(&wav_route) });
    defer tab.close();

    try tab.goto(try std.fmt.allocPrint(tab.arena(), "{s}/plain.html", .{origin}));
    try tab.ready();
    try tab.run("window.kept = true", .{});
    try tab.click("role('link', 'Nested deck')");
    try tab.until("location.pathname.endsWith('/nested/deck.html') && all('audio').length === 1", .{});
    try tab.is("window.kept", .{});
    try tab.is("(expected) => one('audio').getAttribute('src') === expected", .{try std.fmt.allocPrint(tab.arena(), "{s}/media/nested.wav", .{origin})});
    try tab.until("all('[data-burin-audio-tab]').length === 1", .{});
    try tab.click("one('[data-burin-audio-match-toggle]')");
    try tab.until("one('[data-burin-audio-match-toggle]').textContent === 'LUFS Match: OFF'", .{});
    try tab.noErrors();
}

fn fragmentSwapPreservesPlayback(browser: *loupe.Browser, origin: []const u8, wav: []const u8) !void {
    var wav_route: WavRoute = .{ .wav = wav };
    const tab = try Tab.open(browser, .{ .route = .of(&wav_route) });
    defer tab.close();

    try tab.goto(try std.fmt.allocPrint(tab.arena(), "{s}/", .{origin}));
    try waitAudioReady(tab);

    // Disable LUFS match and start Track A.
    try tab.click("one('[data-burin-audio-deck][data-burin-audio-group=\"ab\"] [data-burin-audio-match-toggle]')");
    try tab.click("one('[data-burin-audio-deck][data-burin-audio-group=\"ab\"] [data-burin-audio-toggle]')");
    try tab.until("!all('[data-burin-audio][data-burin-audio-group=\"ab\"] audio')[0].paused", .{});

    // Replace Track C (non-active) while keeping Track A connected.
    try tab.run(
        \\() => {
        \\  const figs = all('[data-burin-audio][data-burin-audio-group="ab"]');
        \\  const replacement = figs[2].cloneNode(true);
        \\  figs[2].replaceWith(replacement);
        \\}
    , .{});
    try tab.run("settled()", .{});
    try tab.is(
        \\(() => {
        \\  const deck = one('[data-burin-audio-deck][data-burin-audio-group="ab"]');
        \\  const figs = all('[data-burin-audio][data-burin-audio-group="ab"]');
        \\  const audios = figs.map((el) => one('audio', el));
        \\  return !audios[0].paused &&
        \\    figs[0].getAttribute('data-burin-audio-active') === 'true' &&
        \\    one('[data-burin-audio-match-toggle]', deck).textContent === 'LUFS Match: OFF';
        \\})()
    , .{});

    // Replace active Track A: old detached audio must be paused.
    try tab.run(
        \\() => {
        \\  const oldFig = all('[data-burin-audio][data-burin-audio-group="ab"]')[0];
        \\  window.__oldAudio = one('audio', oldFig);
        \\  oldFig.replaceWith(oldFig.cloneNode(true));
        \\}
    , .{});
    try tab.until("window.__oldAudio.paused", .{});
    try tab.noErrors();
}

fn corsAndRuntimeFailureFallback(browser: *loupe.Browser, origin: []const u8, wav: []const u8) !void {
    const cross_origin_url = "http://other.example/take-a.wav";
    // 1. Cross-origin <audio src> without crossorigin skips Web Audio entirely.
    {
        var wav_route: WavRoute = .{ .wav = wav, .cors_url = cross_origin_url };
        const tab = try Tab.open(browser, .{
            .route = .of(&wav_route),
            .script =
            \\window.__mediaSourcesCreated = 0;
            \\const OrigAC = window.AudioContext || window.webkitAudioContext;
            \\if (OrigAC) {
            \\  window.AudioContext = class extends OrigAC {
            \\    createMediaElementSource(el) {
            \\      window.__mediaSourcesCreated += 1;
            \\      return super.createMediaElementSource(el);
            \\    }
            \\  };
            \\}
            ,
        });
        defer tab.close();

        try tab.goto(try std.fmt.allocPrint(tab.arena(), "{s}/", .{origin}));
        try waitAudioReady(tab);
        try tab.run(
            \\(url) => {
            \\  window.__mediaSourcesCreated = 0;
            \\  const figs = all('[data-burin-audio][data-burin-audio-group="ab"]');
            \\  const oldFig = figs[0];
            \\  const nextFig = oldFig.cloneNode(true);
            \\  one('audio', nextFig).setAttribute('src', url);
            \\  oldFig.replaceWith(nextFig);
            \\}
        , .{cross_origin_url});
        try tab.until(
            \\same(all('[data-burin-audio][data-burin-audio-group="ab"] [data-burin-audio-gain]').map((el) => el.textContent), ['-6.0 dB', '+0.0 dB', '-4.0 dB'])
        , .{});
        try tab.is("window.__mediaSourcesCreated === 0", .{});
        try tab.is("all('[data-burin-audio][data-burin-audio-group=\"ab\"] audio')[0].volume <= 1", .{});
        try tab.is("near(all('[data-burin-audio][data-burin-audio-group=\"ab\"] audio')[0].volume, Math.pow(10, -6.0 / 20), 0.01)", .{});
        try tab.noErrors();
    }

    // 2. Runtime createMediaElementSource failure falls back cleanly to native gains.
    {
        var wav_route: WavRoute = .{ .wav = wav };
        const tab = try Tab.open(browser, .{
            .route = .of(&wav_route),
            .script =
            \\window.__throwAttempts = 0;
            \\window.AudioContext = class {
            \\  constructor() { this.state = 'running'; this.currentTime = 0; this.destination = {}; }
            \\  createMediaElementSource() { window.__throwAttempts += 1; throw new DOMException('blocked', 'SecurityError'); }
            \\  createGain() { return { gain: { value: 1 }, connect() {} }; }
            \\};
            ,
        });
        defer tab.close();

        try tab.goto(try std.fmt.allocPrint(tab.arena(), "{s}/", .{origin}));
        try waitAudioReady(tab);
        try tab.is("window.__throwAttempts > 0", .{});
        try tab.is("same(all('[data-burin-audio][data-burin-audio-group=\"ab\"] [data-burin-audio-gain]').map((el) => el.textContent), ['-6.0 dB', '+0.0 dB', '-4.0 dB'])", .{});
        try tab.is("near(all('[data-burin-audio][data-burin-audio-group=\"ab\"] audio')[0].volume, Math.pow(10, -6.0 / 20), 0.01)", .{});
        try tab.noErrors();
    }
}

/// Deterministic mock AudioContext matching Web Audio spec semantics for cancelAndHoldAtTime:
/// it removes strictly future events, and inserts an anchor at `t` only when a future event existed.
const spec_mock_audio_context =
    \\window.__mockCtx = null;
    \\window.__mockGains = [];
    \\class MockAudioParam {
    \\  constructor(initial = 1) {
    \\    this.baseValue = initial;
    \\    this.events = [];
    \\    this.calls = [];
    \\  }
    \\  get value() {
    \\    return this.valueAt(window.__mockCtx ? window.__mockCtx.currentTime : 0);
    \\  }
    \\  set value(v) {
    \\    this.baseValue = v;
    \\  }
    \\  valueAt(t) {
    \\    let prevTime = 0;
    \\    let prevVal = this.baseValue;
    \\    for (const ev of this.events) {
    \\      if (ev.time > t) {
    \\        if (ev.type === 'linear' && ev.time > prevTime) {
    \\          const frac = (t - prevTime) / (ev.time - prevTime);
    \\          return prevVal + (ev.value - prevVal) * frac;
    \\        }
    \\        return prevVal;
    \\      }
    \\      prevTime = ev.time;
    \\      prevVal = ev.value;
    \\    }
    \\    return prevVal;
    \\  }
    \\  cancelScheduledValues(t) {
    \\    this.calls.push({ op: 'cancelScheduledValues', t });
    \\    this.events = this.events.filter((ev) => ev.time < t);
    \\  }
    \\  cancelAndHoldAtTime(t) {
    \\    this.calls.push({ op: 'cancelAndHoldAtTime', t });
    \\    const hasFuture = this.events.some((ev) => ev.time > t);
    \\    const held = this.valueAt(t);
    \\    this.events = this.events.filter((ev) => ev.time <= t);
    \\    if (hasFuture) {
    \\      this.events.push({ type: 'hold', time: t, value: held });
    \\      this.events.sort((a, b) => a.time - b.time);
    \\    }
    \\  }
    \\  setValueAtTime(v, t) {
    \\    this.calls.push({ op: 'setValueAtTime', v, t });
    \\    this.events = this.events.filter((ev) => !(ev.type === 'set' && ev.time === t));
    \\    this.events.push({ type: 'set', time: t, value: v });
    \\    this.events.sort((a, b) => a.time - b.time);
    \\  }
    \\  linearRampToValueAtTime(v, t) {
    \\    this.calls.push({ op: 'linearRampToValueAtTime', v, t });
    \\    this.events.push({ type: 'linear', time: t, value: v });
    \\    this.events.sort((a, b) => a.time - b.time);
    \\  }
    \\}
    \\window.AudioContext = class {
    \\  constructor() {
    \\    this.state = 'running';
    \\    this.currentTime = 0;
    \\    this.destination = {};
    \\    window.__mockCtx = this;
    \\  }
    \\  resume() { return Promise.resolve(); }
    \\  createMediaElementSource(el) {
    \\    return { el, connect(dest) { dest._sourceEl = el; } };
    \\  }
    \\  createGain() {
    \\    const node = { gain: new MockAudioParam(1), connect() {}, _sourceEl: null };
    \\    window.__mockGains.push(node);
    \\    return node;
    \\  }
    \\};
;

fn rampSteadyStateAndMidRampHold(browser: *loupe.Browser, origin: []const u8, wav: []const u8) !void {
    var wav_route: WavRoute = .{ .wav = wav };
    const tab = try Tab.open(browser, .{
        .route = .of(&wav_route),
        .script = tabs.fake_clock ++ ";\n" ++ spec_mock_audio_context,
    });
    defer tab.close();

    try tab.goto(try std.fmt.allocPrint(tab.arena(), "{s}/", .{origin}));
    try waitAudioReady(tab);

    // Scenario (a): complete a ramp on A, hold steady for 1s, then switch to B.
    // A must retain ~50% of its original steady gain 6 ms after the switch.
    const steady_ok = try tab.get(bool,
        \\(() => {
        \\  const ctx = window.__mockCtx;
        \\  const deck = one('[data-burin-audio-deck][data-burin-audio-group="ab"]');
        \\  const audios = all('[data-burin-audio][data-burin-audio-group="ab"] audio');
        \\  const tabA = one('[data-burin-audio-tab="0"]', deck);
        \\  const tabB = one('[data-burin-audio-tab="1"]', deck);
        \\  const toggle = one('[data-burin-audio-toggle]', deck);
        \\  const gainOf = (el) => window.__mockGains.find((g) => g._sourceEl === el).gain;
        \\
        \\  ctx.currentTime = 0.0;
        \\  // Start A playing, switch A->B->A so A runs a real ramp ending at t=0.012.
        \\  toggle.click();
        \\  tabB.click();
        \\  ctx.currentTime = 0.020;
        \\  window.skipTime(25);
        \\  tabA.click();
        \\  ctx.currentTime = 0.032;
        \\  window.skipTime(25);
        \\  const paramA = gainOf(audios[0]);
        \\  const steadyGain = paramA.valueAt(0.032);
        \\  if (!Number.isFinite(steadyGain) || steadyGain <= 0) {
        \\    throw Error(JSON.stringify({ steadyGain, events: paramA.events }));
        \\  }
        \\
        \\  // Remain at steady gain for 1 full second.
        \\  ctx.currentTime = 1.032;
        \\  window.skipTime(1000);
        \\  paramA.calls.length = 0;
        \\
        \\  // Switch A -> B: must anchor at t=1.032 without calling cancelAndHoldAtTime.
        \\  tabB.click();
        \\  const usedHold = paramA.calls.some((c) => c.op === 'cancelAndHoldAtTime');
        \\  const anchored = paramA.calls.some((c) => c.op === 'setValueAtTime' && c.t === 1.032 && near(c.v, steadyGain, 1e-4));
        \\  const cancelled = paramA.calls.some((c) => c.op === 'cancelScheduledValues' && c.t === 1.032);
        \\  const midGain = paramA.valueAt(1.038);
        \\  const ratio = midGain / steadyGain;
        \\  if (usedHold || !anchored || !cancelled || !Number.isFinite(ratio) || Math.abs(ratio - 0.5) > 0.02) {
        \\    throw Error(JSON.stringify({ usedHold, anchored, cancelled, steadyGain, midGain, ratio, calls: paramA.calls, events: paramA.events }));
        \\  }
        \\
        \\  // Scenario (b): while A is still mid-ramp down [1.032, 1.044], switch B -> A at t=1.038.
        \\  // Must call cancelAndHoldAtTime(1.038) and hold ~0.5 * steadyGain without snapping.
        \\  ctx.currentTime = 1.038;
        \\  paramA.calls.length = 0;
        \\  tabA.click();
        \\  const midHoldUsed = paramA.calls.some((c) => c.op === 'cancelAndHoldAtTime' && c.t === 1.038);
        \\  const heldAtSwitch = paramA.valueAt(1.038);
        \\  const heldMidBack = paramA.valueAt(1.044);
        \\  const switchRatio = heldAtSwitch / steadyGain;
        \\  const midBackRatio = heldMidBack / steadyGain;
        \\  if (!midHoldUsed || !Number.isFinite(switchRatio) || !Number.isFinite(midBackRatio) ||
        \\      Math.abs(switchRatio - 0.5) > 0.02 || Math.abs(midBackRatio - 0.75) > 0.02) {
        \\    throw Error(JSON.stringify({ midHoldUsed, steadyGain, heldAtSwitch, heldMidBack, switchRatio, midBackRatio, calls: paramA.calls, events: paramA.events }));
        \\  }
        \\  return true;
        \\})()
    , .{});
    try tab.expect(steady_ok, "ramp steady-state and mid-ramp hold check failed", .{});
    try tab.noErrors();
}

pub fn main(init: std.process.Init) !void {
    const args = try tabs.arguments(init, 2);
    const arena = init.arena.allocator();
    try checkStaticPolicy(init);
    std.debug.print("static policy passed\n", .{});

    const wav = try makeWav(arena);
    var browser = try tabs.launch(init);
    defer browser.deinit();

    // Serve root site at /.
    const root_server = try loupe.serveFiles(init.gpa, init.io, try stage(init, args[0], ""), &.{});
    defer root_server.deinit();
    const root_origin = try root_server.url(arena, "");

    try renderingAndLufs(&browser, root_origin, wav);
    std.debug.print("rendering and LUFS matching passed\n", .{});

    try switchingHotkeysAndSync(&browser, root_origin, wav);
    std.debug.print("switching, hotkeys and sync passed\n", .{});

    try fragmentSwapPreservesPlayback(&browser, root_origin, wav);
    std.debug.print("fragment swap preservation passed\n", .{});

    try corsAndRuntimeFailureFallback(&browser, root_origin, wav);
    std.debug.print("CORS and runtime fallback passed\n", .{});

    try rampSteadyStateAndMidRampHold(&browser, root_origin, wav);
    std.debug.print("ramp steady-state and mid-ramp hold passed\n", .{});

    // Serve portable site under /mounted/.
    const mounted_server = try loupe.serveFiles(init.gpa, init.io, try stage(init, args[1], "mounted/"), &.{});
    defer mounted_server.deinit();
    const mounted_origin = try mounted_server.url(arena, "/mounted");

    try portableNavigationPinning(&browser, mounted_origin, wav);
    std.debug.print("portable navigation audio src pinning passed\n", .{});
}
