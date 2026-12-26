//! A tab for the browser tests: `loupe` with waiting, routes and history.
//!
//! Every `code` is JavaScript that sees the helpers in `prelude`. It is a value or
//! a function, and a function gets `args`. A `target` is code for one element,
//! or for a string that `one` takes as a selector.
//!
//! One connection carries everything. Events are read while a command waits for
//! its reply, so a held request can never block the browser from answering.

const std = @import("std");
const loupe = @import("loupe");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const member = loupe.connection.member;
const string = loupe.connection.string;
const integer = loupe.connection.integer;

pub const Server = loupe.Server;
pub const Header = std.http.Header;

const WAIT_MS: u32 = 5_000;
const LOAD_MS: u32 = 30_000;
const POLL_MS: i64 = 15;

/// Kept apart from the page's own names, because every call is a function of its own.
const prelude =
    \\const norm = (text) => (text ?? "").replace(/\s+/g, " ").trim();
    \\const all = (selector, root = document) => [...root.querySelectorAll(selector)];
    \\const one = (found, root = document) => {
    \\  const list = typeof found === "string" ? all(found, root) : found?.nodeType ? [found] : [...(found ?? [])];
    \\  if (list.length !== 1) throw Error(`expected one element, found ${list.length}`);
    \\  return list[0];
    \\};
    \\const shown = (el) => {
    \\  if (!el.isConnected || !el.checkVisibility({ visibilityProperty: true })) return false;
    \\  const box = el.getBoundingClientRect();
    \\  return box.width > 0 && box.height > 0;
    \\};
    \\const enabled = (el) => !el.matches(":disabled") && !el.closest("[aria-disabled=true]");
    \\const roles = { link: "a,[role=link]", button: "button,summary,input,[role=button]", heading: "h1,h2,h3,h4,h5,h6", option: "option,[role=option]",
    \\  combobox: "select,input,[role=combobox]", dialog: "dialog,[role=dialog]", alert: "[role=alert]", radio: "input,[role=radio]", checkbox: "input,[role=checkbox]",
    \\  textbox: "input,textarea,[role=textbox]", img: "img,svg,[role=img]" };
    \\// The browser names elements as it does for assistive tools. A command's name may be followed by its shortcut.
    \\const named = (el, name) => { const own = norm(el.computedName); return own === name || own.startsWith(name + " "); };
    \\const role = (kind, name, root = document) => all(roles[kind], root).filter((el) => el.checkVisibility({ visibilityProperty: true }) && !el.closest("[aria-hidden=true]") &&
    \\  (el.computedRole === kind || (kind === "img" && el.computedRole === "image")) && (name === undefined || named(el, name)));
    \\// The image in the main part with exactly this name.
    \\const exactly = (name) => one(role("img", name, one("main")).filter((el) => norm(el.computedName) === name));
    \\// The innermost elements that hold the text. A capital matters.
    \\const text = (part, root = document) => all("body *", root).filter((el) => !el.matches("script,style,noscript") &&
    \\  norm(el.textContent).includes(part) && ![...el.children].some((child) => norm(child.textContent).includes(part)));
    \\const exact = (part, root = document) => text(part, root).filter((el) => norm(el.textContent) === part);
    \\const id = (key) => one(`[data-burin-id="${key}"]`);
    \\const css = (el, name, pseudo) => getComputedStyle(one(el), pseudo).getPropertyValue(name);
    \\const focused = (el) => { const own = one(el); return own.ownerDocument.activeElement === own; };
    \\const near = (a, b, by = 1) => Math.abs(a - b) < by;
    \\const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
    \\const frame = () => one("iframe").contentWindow;
    \\const settled = () => new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(() => done(true))));
    \\
;

/// Why an element cannot be clicked yet, or the point to click, in the outermost page.
const find_point =
    \\(target, force) => {
    \\  const el = one(target);
    \\  if (!shown(el)) return "it is not visible";
    \\  if (!force && !enabled(el)) return "it is disabled";
    \\  el.scrollIntoViewIfNeeded(true);
    \\  const box = [...el.getClientRects()].find((rect) => rect.width > 0 && rect.height > 0) ?? el.getBoundingClientRect();
    \\  let [x, y] = [box.left + box.width / 2, box.top + box.height / 2];
    \\  const top = el.ownerDocument.elementFromPoint(x, y);
    \\  if (!force && !(top && (el.contains(top) || top.closest("label")?.control === el))) return `<${top?.localName}> covers it`;
    \\  for (let view = el.ownerDocument.defaultView; view.frameElement; view = view.parent) {
    \\    const own = view.frameElement, outer = own.getBoundingClientRect();
    \\    // The frame may be drawn at another scale.
    \\    x = outer.left + (own.clientLeft + x) * outer.width / own.offsetWidth;
    \\    y = outer.top + (own.clientTop + y) * outer.height / own.offsetHeight;
    \\    if (own.ownerDocument.elementFromPoint(x, y) !== own) return "its frame is covered";
    \\  }
    \\  return [x, y];
    \\}
;

/// Timers that a test can move forward. Time goes on by itself as well.
pub const fake_clock =
    \\(() => {
    \\  const real = { now: Date.now, set: window.setTimeout.bind(window), clear: window.clearTimeout.bind(window), perf: performance.now.bind(performance) };
    \\  let ahead = 0, last = 1e6;
    \\  const timers = new Map();
    \\  const now = () => real.perf() + ahead;
    \\  const fire = (key) => {
    \\    const timer = timers.get(key);
    \\    if (!timers.delete(key)) return;
    \\    real.clear(timer.handle);
    \\    timer.run();
    \\  };
    \\  window.setTimeout = (run, wait = 0, ...args) => {
    \\    const key = ++last;
    \\    timers.set(key, { due: now() + wait, run: () => run(...args), handle: real.set(() => fire(key), wait) });
    \\    return key;
    \\  };
    \\  window.clearTimeout = (key) => {
    \\    const timer = timers.get(key);
    \\    if (timer) real.clear(timer.handle);
    \\    timers.delete(key);
    \\  };
    \\  performance.now = now;
    \\  Date.now = () => real.now() + ahead;
    \\  window.skipTime = (count) => {
    \\    ahead += count;
    \\    const due = [...timers].filter(([, timer]) => timer.due <= now()).sort((a, b) => a[1].due - b[1].due);
    \\    for (const [key] of due) fire(key);
    \\    for (const [key, timer] of timers) {
    \\      real.clear(timer.handle);
    \\      timer.handle = real.set(() => fire(key), Math.max(0, timer.due - now()));
    \\    }
    \\  };
    \\})()
;

const switches = [_][]const u8{
    // Back has to load a page again, as it does in a browser that dropped it.
    "--disable-back-forward-cache",
    // The tests go through history faster than a person could.
    "--disable-ipc-flooding-protection",
    "--disable-prompt-on-repost",
    "--disable-popup-blocking",
    "--hide-scrollbars",
    // Scrolling ends at once, so that a test can read where it went.
    "--disable-smooth-scrolling",
    "--enable-blink-features=ComputedAccessibilityInfo",
    // Headless has no mouse, so media queries would not find one.
    "--blink-settings=primaryHoverType=2,availableHoverTypes=2,primaryPointerType=4,availablePointerTypes=4",
};

pub fn launch(init: std.process.Init) !loupe.Browser {
    var stderr = Io.File.stderr().writerStreaming(init.io, &.{});
    return loupe.Browser.launch(init.gpa, init.io, init.environ_map, .{
        // The only pages are our own.
        .has_no_sandbox = true,
        .extra_args = &switches,
        .log = &stderr.interface,
        .timeout_ms = LOAD_MS,
    });
}

/// One request as the browser made it.
pub const Request = struct {
    id: []const u8,
    url: []const u8,
    method: []const u8,
    body: []const u8,
    /// A document for the main frame, and not a script or an image.
    is_document: bool,
    /// Made by a script with `fetch`.
    is_fetch: bool,
    status: i64 = 0,
    content_type: []const u8 = "",
    failure: []const u8 = "",

    pub fn path(self: Request) []const u8 {
        return pathOf(self.url);
    }
};

/// Path and query of an address.
pub fn pathOf(url: []const u8) []const u8 {
    const start = if (std.mem.find(u8, url, "://")) |at| at + 3 else 0;
    return url[std.mem.findScalarPos(u8, url, start, '/') orelse url.len ..];
}

pub const Response = struct {
    status: u16 = 200,
    content_type: []const u8 = "text/html; charset=utf-8",
    headers: []const Header = &.{},
    body: []const u8 = "",
};

pub const Action = union(enum) {
    /// Let the server answer.
    pass,
    abort,
    /// Leave the request open until `release`.
    hold,
    /// Hold it for this long, and then let the server answer.
    delay_ms: u32,
    respond: Response,

    pub const not_found: Action = .{ .respond = .{ .status = 404 } };
};

pub const Held = struct {
    /// Of the interception, not of the request.
    id: []const u8,
    url: []const u8,
    due: ?Io.Timestamp = null,
};

/// Decides about every request of a tab. `context` belongs to the caller.
pub const Route = struct {
    context: *anyopaque,
    decide: *const fn (context: *anyopaque, request: Request) anyerror!Action,

    /// `context` is a pointer to a struct with `fn route(self, request) !Action`.
    pub fn of(context: anytype) Route {
        const Own = @TypeOf(context);
        return .{ .context = @ptrCast(context), .decide = struct {
            fn decide(any: *anyopaque, request: Request) anyerror!Action {
                const own: Own = @ptrCast(@alignCast(any));
                return own.route(request);
            }
        }.decide };
    }
};

/// Files of a directory as if a server on `origin` had them.
pub const Site = struct {
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    origin: []const u8 = "http://localhost/",
    /// Answer 404 for the root, as hosts without a directory index do.
    has_no_index: bool = false,
    /// Name in the address, and file from the working directory.
    extra: []const struct { []const u8, []const u8 } = &.{},
    /// Files last read. The answer is on its way before the next one is.
    buffer: []u8 = &.{},

    pub fn init(process: std.process.Init, path: []const u8) !Site {
        return .{ .gpa = process.gpa, .io = process.io, .dir = try Io.Dir.cwd().openDir(process.io, path, .{}) };
    }

    pub fn deinit(self: *Site) void {
        self.gpa.free(self.buffer);
        self.dir.close(self.io);
    }

    pub fn route(self: *Site, request: Request) !Action {
        if (!std.mem.eql(u8, request.method, "GET")) return .abort;
        const name = std.mem.cutPrefix(u8, request.url, self.origin) orelse return .not_found;
        return self.file(name);
    }

    pub fn file(self: *Site, name: []const u8) !Action {
        const bare = name[0 .. std.mem.findScalar(u8, name, '?') orelse name.len];
        if (bare.len == 0 and self.has_no_index) return .not_found;
        const path = if (bare.len == 0) "index.html" else bare;
        const from: Io.Dir, const source = for (self.extra) |own| {
            if (std.mem.eql(u8, own[0], path)) break .{ Io.Dir.cwd(), own[1] };
        } else .{ self.dir, path };
        const body = from.readFileAlloc(self.io, source, self.gpa, .limited(64 << 20)) catch |err| switch (err) {
            error.FileNotFound, error.IsDir, error.NotDir, error.NameTooLong => return .not_found,
            else => return err,
        };
        self.gpa.free(self.buffer);
        self.buffer = body;
        return .{ .respond = .{ .content_type = loupe.static_server.contentType(path), .body = body } };
    }
};

pub const Options = struct {
    has_scripts: bool = true,
    width: u32 = 1280,
    height: u32 = 720,
    dpr: f64 = 1,
    is_touch: bool = false,
    reduced_motion: bool = false,
    /// Runs before the scripts of each page.
    script: ?[]const u8 = null,
    route: ?Route = null,
};

pub const Tab = struct {
    gpa: Allocator,
    io: Io,
    page: loupe.Page,
    /// Holds what the test reads and the log. A tab lives for one test.
    arena_state: std.heap.ArenaAllocator,
    requests: std.ArrayList(Request) = .empty,
    held: std.ArrayList(Held) = .empty,
    route: ?Route = null,
    /// Document that the main frame shows, and whether it has loaded.
    loader: []const u8 = "",
    is_loaded: bool = true,
    /// Entries of the history that the main frame went to.
    moves: usize = 0,
    mouse: struct { f64, f64 } = .{ 0, 0 },
    /// Decides how the mouse is reported.
    is_touch: bool,

    pub fn open(browser: *loupe.Browser, options: Options) !*Tab {
        const self = try browser.gpa.create(Tab);
        errdefer browser.gpa.destroy(self);
        self.* = .{
            .gpa = browser.gpa,
            .io = browser.io,
            .page = try browser.openPage(),
            .arena_state = .init(browser.gpa),
            .is_touch = options.is_touch,
        };
        errdefer {
            self.page.deinit();
            self.arena_state.deinit();
        }
        try self.command("Network.enable", struct {}{});
        // Otherwise only the tab opened last would act as if it had the keyboard.
        try self.command("Emulation.setFocusEmulationEnabled", .{ .enabled = true });
        try self.setViewport(options.width, options.height, options.dpr);
        if (options.is_touch) try self.command("Emulation.setTouchEmulationEnabled", .{ .enabled = true });
        try self.setReducedMotion(options.reduced_motion);
        if (options.script) |source| try self.command("Page.addScriptToEvaluateOnNewDocument", .{ .source = source });
        if (!options.has_scripts) try self.command("Emulation.setScriptExecutionDisabled", .{ .value = true });
        if (options.route) |route| try self.setRoute(route);
        return self;
    }

    pub fn close(self: *Tab) void {
        self.page.deinit();
        self.arena_state.deinit();
        self.gpa.destroy(self);
    }

    pub fn arena(self: *Tab) Allocator {
        return self.arena_state.allocator();
    }

    // Commands and events.

    pub fn command(self: *Tab, method: []const u8, params: anytype) !void {
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        _ = try self.call(scratch.allocator(), method, params);
    }

    /// Sends any command of the protocol. The result lives in `result_arena`.
    pub fn call(self: *Tab, result_arena: Allocator, method: []const u8, params: anytype) !Value {
        try self.releaseDue();
        return self.page.connection.call(result_arena, method, params, self.deadline(LOAD_MS), self) catch |err| {
            std.debug.print("{s}: {t}: {s}\n", .{ method, err, self.page.problem() });
            return err;
        };
    }

    fn deadline(self: *Tab, ms: u32) Io.Timeout {
        return loupe.websocket.milliseconds(self.io, ms);
    }

    /// For `Connection`.
    pub fn onEvent(self: *Tab, method: []const u8, params: ?Value) !void {
        try self.page.onEvent(method, params);
        const Event = enum {
            @"Fetch.requestPaused",
            @"Network.loadingFailed",
            @"Network.requestWillBeSent",
            @"Network.responseReceived",
            @"Page.frameNavigated",
            @"Page.lifecycleEvent",
            @"Page.navigatedWithinDocument",
        };
        const own = self.arena();
        switch (std.meta.stringToEnum(Event, method) orelse return) {
            .@"Fetch.requestPaused" => try self.decide(params),
            .@"Network.requestWillBeSent" => {
                const request = try self.describe(params, "requestId");
                if (!isFavicon(request.url)) try self.requests.append(own, request);
            },
            .@"Network.responseReceived" => {
                const request = self.find(string(member(params, "requestId")) orelse return) orelse return;
                const response = member(params, "response");
                request.status = integer(member(response, "status")) orelse 0;
                request.content_type = try own.dupe(u8, string(member(response, "mimeType")) orelse "");
            },
            .@"Network.loadingFailed" => {
                const request = self.find(string(member(params, "requestId")) orelse return) orelse return;
                request.failure = try own.dupe(u8, string(member(params, "errorText")) orelse "failed");
            },
            .@"Page.frameNavigated" => {
                const frame = member(params, "frame");
                if (!self.isMain(member(frame, "id"))) return;
                self.loader = try own.dupe(u8, string(member(frame, "loaderId")) orelse "");
                self.is_loaded = false;
                self.moves += 1;
            },
            .@"Page.navigatedWithinDocument" => if (self.isMain(member(params, "frameId"))) {
                self.moves += 1;
            },
            .@"Page.lifecycleEvent" => {
                if (!self.isMain(member(params, "frameId"))) return;
                if (!std.mem.eql(u8, string(member(params, "name")) orelse return, "load")) return;
                if (std.mem.eql(u8, string(member(params, "loaderId")) orelse return, self.loader)) self.is_loaded = true;
            },
        }
    }

    fn isMain(self: *const Tab, frame: ?Value) bool {
        return std.mem.eql(u8, string(frame) orelse return false, self.page.main_frame);
    }

    fn isFavicon(url: []const u8) bool {
        return std.mem.endsWith(u8, url, "/favicon.ico");
    }

    fn find(self: *Tab, request_id: []const u8) ?*Request {
        var index = self.requests.items.len;
        while (index > 0) {
            index -= 1;
            const request = &self.requests.items[index];
            if (std.mem.eql(u8, request.id, request_id)) return request;
        }
        return null;
    }

    fn describe(self: *Tab, params: ?Value, id_name: []const u8) !Request {
        const own = self.arena();
        const request = member(params, "request");
        const kind = string(member(params, "type")) orelse string(member(params, "resourceType")) orelse "";
        return .{
            .id = try own.dupe(u8, string(member(params, id_name)) orelse return error.UnexpectedEvent),
            .url = try own.dupe(u8, string(member(request, "url")) orelse ""),
            .method = try own.dupe(u8, string(member(request, "method")) orelse ""),
            .body = try own.dupe(u8, string(member(request, "postData")) orelse ""),
            .is_document = std.mem.eql(u8, kind, "Document") and self.isMain(member(params, "frameId")),
            .is_fetch = std.mem.eql(u8, kind, "Fetch"),
        };
    }

    // Requests.

    /// Asks `route` about every request from now on.
    pub fn setRoute(self: *Tab, route: Route) !void {
        const is_new = self.route == null;
        self.route = route;
        if (!is_new) return;
        try self.command("Fetch.enable", .{ .patterns = .{.{ .urlPattern = "*" }} });
        // The answers may change, so none may come from an earlier one.
        try self.command("Network.setCacheDisabled", .{ .cacheDisabled = true });
    }

    fn decide(self: *Tab, params: ?Value) !void {
        const request = try self.describe(params, "requestId");
        if (isFavicon(request.url)) return self.answer(request.id, .not_found);
        const route = self.route.?;
        const action = try route.decide(route.context, request);
        switch (action) {
            .hold => try self.held.append(self.arena(), .{ .id = request.id, .url = request.url }),
            .delay_ms => |ms| try self.held.append(self.arena(), .{
                .id = request.id,
                .url = request.url,
                .due = Io.Timestamp.now(self.io, .awake).addDuration(.fromMilliseconds(ms)),
            }),
            else => try self.answer(request.id, action),
        }
    }

    /// Never waits, because it also runs while a reply is awaited. A request that
    /// the page gave up refuses the answer, and that is fine.
    fn answer(self: *Tab, request_id: []const u8, action: Action) !void {
        const connection = &self.page.connection;
        switch (action) {
            .pass => _ = try connection.post("Fetch.continueRequest", .{ .requestId = request_id }),
            .abort => _ = try connection.post("Fetch.failRequest", .{ .requestId = request_id, .errorReason = "Failed" }),
            .hold, .delay_ms => unreachable,
            .respond => |response| {
                var scratch: std.heap.ArenaAllocator = .init(self.gpa);
                defer scratch.deinit();
                const temporary = scratch.allocator();
                const headers = try std.mem.concat(temporary, Header, &.{ &.{
                    .{ .name = "Content-Type", .value = response.content_type },
                    .{ .name = "Cache-Control", .value = "no-store" },
                }, response.headers });
                const encoder = std.base64.standard.Encoder;
                const body = encoder.encode(try temporary.alloc(u8, encoder.calcSize(response.body.len)), response.body);
                _ = try connection.post("Fetch.fulfillRequest", .{ .requestId = request_id, .responseCode = response.status, .responseHeaders = headers, .body = body });
            },
        }
    }

    /// Answers the oldest held request whose address ends in `suffix`.
    pub fn release(self: *Tab, suffix: []const u8, action: Action) !void {
        for (self.held.items, 0..) |held, index| if (std.mem.endsWith(u8, held.url, suffix)) {
            _ = self.held.orderedRemove(index);
            return self.answer(held.id, action);
        };
        return self.fail("no held request for {s}", .{suffix});
    }

    fn releaseDue(self: *Tab) !void {
        var index: usize = 0;
        while (index < self.held.items.len) {
            const held = self.held.items[index];
            if (held.due == null or held.due.?.durationTo(.now(self.io, .awake)).nanoseconds < 0) {
                index += 1;
                continue;
            }
            _ = self.held.orderedRemove(index);
            try self.answer(held.id, .pass);
        }
    }

    pub fn waitHeld(self: *Tab, count: usize) !void {
        const end = self.deadline(WAIT_MS);
        while (self.held.items.len < count) try self.poll(end, "{d} held requests, and there are {d}", .{ count, self.held.items.len });
    }

    /// The last request so far that `method` and the end of the address describe.
    pub fn lastRequest(self: *Tab, method: []const u8, suffix: []const u8) ?Request {
        var index = self.requests.items.len;
        while (index > 0) {
            index -= 1;
            const request = self.requests.items[index];
            if (std.mem.eql(u8, request.method, method) and std.mem.endsWith(u8, request.url, suffix)) return request;
        }
        return null;
    }

    pub fn countRequests(self: *Tab, method: []const u8, suffix: []const u8) usize {
        var count: usize = 0;
        for (self.requests.items) |request| {
            if (std.mem.eql(u8, request.method, method) and std.mem.endsWith(u8, request.url, suffix)) count += 1;
        }
        return count;
    }

    pub fn countDocuments(self: *Tab, suffix: []const u8) usize {
        var count: usize = 0;
        for (self.requests.items) |request| {
            if (request.is_document and std.mem.endsWith(u8, request.url, suffix)) count += 1;
        }
        return count;
    }

    pub fn setOffline(self: *Tab, is_offline: bool) !void {
        try self.command("Network.emulateNetworkConditions", .{ .offline = is_offline, .latency = 0, .downloadThroughput = -1, .uploadThroughput = -1 });
    }

    // Reading the page.

    fn script(self: *Tab, scratch: Allocator, code: []const u8, args: anytype) ![]const u8 {
        _ = self;
        const list = try std.json.Stringify.valueAlloc(scratch, args, .{});
        const own = if (args.len == 0) "[]" else list;
        return std.mem.concat(scratch, u8, &.{ "(async () => {\n", prelude, "const value = (", code, "\n);\nreturn typeof value === 'function' ? value(...", own, ") : value;\n})()" });
    }

    /// Runs `code` and gives its value as JSON. After `error.ScriptFailed`,
    /// `page.problem()` has the exception.
    fn evaluate(self: *Tab, scratch: Allocator, code: []const u8, args: anytype) !Value {
        try self.releaseDue();
        const reply = try self.page.connection.call(scratch, "Runtime.evaluate", .{
            .expression = try self.script(scratch, code, args),
            .returnByValue = true,
            .awaitPromise = true,
            .userGesture = true,
        }, self.deadline(LOAD_MS), self);
        if (member(reply, "exceptionDetails")) |details| {
            const exception = member(details, "exception");
            try self.page.connection.setProblem(string(member(exception, "description")) orelse string(member(details, "text")) orelse "exception");
            return error.ScriptFailed;
        }
        return member(member(reply, "result"), "value") orelse .null;
    }

    /// The value of `code`, which lives as long as the tab.
    pub fn get(self: *Tab, comptime T: type, code: []const u8, args: anytype) !T {
        const found = self.evaluate(self.arena(), code, args) catch |err| {
            return self.fail("{t}: {s}\n  {s}", .{ err, self.page.problem(), code });
        };
        return std.json.parseFromValueLeaky(T, self.arena(), found, .{ .ignore_unknown_fields = true }) catch |err| {
            return self.fail("{t}: {f}\n  {s}", .{ err, std.json.fmt(found, .{}), code });
        };
    }

    /// Runs `code` for what it does.
    pub fn run(self: *Tab, code: []const u8, args: anytype) !void {
        _ = try self.get(Value, code, args);
    }

    /// Fails unless `code` is true at once.
    pub fn is(self: *Tab, code: []const u8, args: anytype) !void {
        const found = try self.get(Value, code, args);
        if (!isTrue(found)) return self.fail("not true but {f}\n  {s}\n  {f}", .{ std.json.fmt(found, .{}), code, std.json.fmt(args, .{}) });
    }

    /// Waits until `code` is true. Exceptions count as not yet.
    pub fn until(self: *Tab, code: []const u8, args: anytype) !void {
        return self.untilWithin(WAIT_MS, code, args);
    }

    pub fn untilWithin(self: *Tab, ms: u32, code: []const u8, args: anytype) !void {
        const end = self.deadline(ms);
        while (!try self.holds(code, args)) {
            try self.poll(end, "still not true: {s}\n  {s}\n  {f}", .{ self.page.problem(), code, std.json.fmt(args, .{}) });
        }
    }

    /// Whether `code` is true now. Exceptions and a page about to change are not.
    pub fn holds(self: *Tab, code: []const u8, args: anytype) !bool {
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const found = self.evaluate(scratch.allocator(), code, args) catch |err| switch (err) {
            error.ScriptFailed, error.BrowserRefused => return false,
            else => return err,
        };
        if (!isTrue(found)) try self.page.connection.setProblem(try std.json.Stringify.valueAlloc(scratch.allocator(), found, .{}));
        return isTrue(found);
    }

    fn isTrue(value: Value) bool {
        return switch (value) {
            .null => false,
            .bool => |own| own,
            .string => |own| own.len > 0,
            .integer => |own| own != 0,
            .float => |own| own != 0,
            .number_string => |own| !std.mem.eql(u8, own, "0"),
            .array, .object => true,
        };
    }

    fn poll(self: *Tab, end: Io.Timeout, comptime reason: []const u8, args: anytype) !void {
        if (end.toDurationFromNow(self.io).?.raw.nanoseconds <= 0) return self.fail(reason, args);
        try self.sleep(POLL_MS);
        // Reading the events needs a command.
        try self.command("Runtime.getIsolateId", struct {}{});
    }

    pub fn sleep(self: *Tab, ms: i64) !void {
        try self.io.sleep(.fromMilliseconds(ms), .awake);
    }

    /// Says what is wrong and where the page is.
    pub fn fail(self: *Tab, comptime reason: []const u8, args: anytype) error{CheckFailed} {
        std.debug.print("check failed: " ++ reason ++ "\n", args);
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        if (self.evaluate(scratch.allocator(), "[location.href, document.title]", .{})) |found| {
            std.debug.print("  on {f}\n", .{std.json.fmt(found, .{})});
        } else |_| {}
        for (self.page.error_list.items) |own| std.debug.print("  {t}: {s} {s}\n", .{ own.kind, own.text, own.url });
        return error.CheckFailed;
    }

    pub fn expect(self: *Tab, is_true: bool, comptime reason: []const u8, args: anytype) !void {
        if (!is_true) return self.fail(reason, args);
    }

    /// Fails if a script of the page threw something that nothing caught.
    pub fn noErrors(self: *Tab) !void {
        try self.command("Runtime.getIsolateId", struct {}{});
        for (self.page.error_list.items) |own| if (own.kind == .page_error) return self.fail("the page threw", .{});
    }

    pub fn title(self: *Tab, expected: []const u8) !void {
        try self.until("(title) => document.title === title", .{expected});
    }

    pub fn address(self: *Tab, expected: []const u8) !void {
        try self.until("(url) => location.href === url", .{expected});
    }

    /// Waits until the generated page's Wasm has taken over.
    pub fn ready(self: *Tab) !void {
        try self.until("one('main').hasAttribute('data-burin-ready')", .{});
    }

    // Moving between pages.

    pub fn goto(self: *Tab, url: []const u8) !void {
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const reply = try self.call(scratch.allocator(), "Page.navigate", .{ .url = url });
        if (string(member(reply, "errorText"))) |text| if (text.len > 0) return self.fail("{s}: {s}", .{ url, text });
        const loader = string(member(reply, "loaderId")) orelse return;
        const end = self.deadline(LOAD_MS);
        while (!std.mem.eql(u8, self.loader, loader)) try self.poll(end, "{s} did not open", .{url});
        try self.waitLoaded();
    }

    pub fn waitLoaded(self: *Tab) !void {
        const end = self.deadline(LOAD_MS);
        while (!self.is_loaded) try self.poll(end, "the page did not finish loading", .{});
    }

    pub fn back(self: *Tab) !void {
        try self.travel(-1);
        try self.waitLoaded();
    }

    pub fn forward(self: *Tab) !void {
        try self.travel(1);
        try self.waitLoaded();
    }

    /// Goes through the history, and waits only until the entry shows.
    pub fn travel(self: *Tab, by: i64) !void {
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const history = try self.call(scratch.allocator(), "Page.getNavigationHistory", struct {}{});
        const entries = member(history, "entries").?.array.items;
        const index = integer(member(history, "currentIndex")).? + by;
        if (index < 0 or index >= entries.len) return self.fail("the history has no entry {d}", .{index});
        const before = self.moves;
        try self.command("Page.navigateToHistoryEntry", .{ .entryId = integer(member(entries[@intCast(index)], "id")).? });
        const end = self.deadline(WAIT_MS);
        while (self.moves == before) try self.poll(end, "the history did not move", .{});
    }

    pub fn reload(self: *Tab) !void {
        try self.startReload();
        try self.waitLoaded();
    }

    pub fn startReload(self: *Tab) !void {
        const before = self.moves;
        try self.command("Page.reload", struct {}{});
        const end = self.deadline(WAIT_MS);
        while (self.moves == before) try self.poll(end, "the page did not reload", .{});
    }

    // Looks and size.

    pub fn setViewport(self: *Tab, width: u32, height: u32, dpr: f64) !void {
        try self.command("Emulation.setDeviceMetricsOverride", .{ .width = width, .height = height, .deviceScaleFactor = dpr, .mobile = self.is_touch });
    }

    pub fn setReducedMotion(self: *Tab, is_reduced: bool) !void {
        try self.command("Emulation.setEmulatedMedia", .{ .features = .{.{ .name = "prefers-reduced-motion", .value = if (is_reduced) "reduce" else "no-preference" }} });
    }

    /// PNG of a part of the page, in CSS pixels from the top of the document.
    pub fn screenshot(self: *Tab, x: f64, y: f64, width: f64, height: f64) ![]u8 {
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const reply = try self.call(scratch.allocator(), "Page.captureScreenshot", .{
            .format = "png",
            .clip = .{ .x = x, .y = y, .width = width, .height = height, .scale = 1 },
            .captureBeyondViewport = true,
        });
        const data = string(member(reply, "data")) orelse return error.UnexpectedReply;
        const decoder = std.base64.standard.Decoder;
        const png = try self.arena().alloc(u8, try decoder.calcSizeForSlice(data));
        try decoder.decode(png, data);
        return png;
    }

    // Hands.

    /// Waits until the target can be clicked, and clicks on its middle.
    pub fn click(self: *Tab, target: []const u8) !void {
        const x, const y = try self.pointOf(target, false);
        try self.clickAt(x, y);
    }

    /// Clicks on the middle of the target even if it is disabled or covered.
    pub fn clickAnyway(self: *Tab, target: []const u8) !void {
        const x, const y = try self.pointOf(target, true);
        try self.clickAt(x, y);
    }

    pub fn tap(self: *Tab, target: []const u8) !void {
        const x, const y = try self.pointOf(target, false);
        try self.command("Input.dispatchTouchEvent", .{ .type = "touchStart", .touchPoints = .{.{ .x = x, .y = y }} });
        try self.command("Input.dispatchTouchEvent", .{ .type = "touchEnd", .touchPoints = [0]struct { x: f64 }{} });
    }

    fn pointOf(self: *Tab, target: []const u8, is_forced: bool) !struct { f64, f64 } {
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const code = try std.mem.concat(scratch.allocator(), u8, &.{ "(force) => (", find_point, ")((", target, "), force)" });
        const end = self.deadline(WAIT_MS);
        var last: ?[2]f64 = null;
        while (true) {
            if (self.evaluate(scratch.allocator(), code, .{is_forced})) |found| {
                if (std.json.parseFromValueLeaky([2]f64, scratch.allocator(), found, .{})) |point| {
                    // It may still be moving.
                    if (last != null and std.meta.eql(last.?, point)) return .{ point[0], point[1] };
                    last = point;
                } else |_| {
                    last = null;
                    try self.page.connection.setProblem(string(found) orelse "no point");
                }
            } else |err| switch (err) {
                error.ScriptFailed, error.BrowserRefused => last = null,
                else => return err,
            }
            try self.poll(end, "cannot click: {s}\n  {s}", .{ self.page.problem(), target });
        }
    }

    pub fn clickAt(self: *Tab, x: f64, y: f64) !void {
        try self.moveTo(x, y);
        try self.command("Input.dispatchMouseEvent", .{ .type = "mousePressed", .x = x, .y = y, .button = "left", .buttons = 1, .clickCount = 1 });
        try self.command("Input.dispatchMouseEvent", .{ .type = "mouseReleased", .x = x, .y = y, .button = "left", .buttons = 0, .clickCount = 1 });
    }

    pub fn moveTo(self: *Tab, x: f64, y: f64) !void {
        self.mouse = .{ x, y };
        try self.command("Input.dispatchMouseEvent", .{ .type = "mouseMoved", .x = x, .y = y });
    }

    pub fn wheel(self: *Tab, by: f64) !void {
        try self.command("Input.dispatchMouseEvent", .{ .type = "mouseWheel", .x = self.mouse[0], .y = self.mouse[1], .deltaX = 0, .deltaY = by });
    }

    /// Presses a key by its `KeyboardEvent.key`, with modifiers as in `Control+k`.
    pub fn press(self: *Tab, combination: []const u8) !void {
        var parts = std.mem.splitScalar(u8, combination, '+');
        var held_down: std.ArrayList(Modifier) = .empty;
        defer held_down.deinit(self.gpa);
        var modifiers: u8 = 0;
        const name = while (parts.next()) |part| {
            const modifier = std.meta.stringToEnum(Modifier, part) orelse break part;
            try held_down.append(self.gpa, modifier);
            modifiers |= modifier.bit();
            try self.command("Input.dispatchKeyEvent", .{ .type = "rawKeyDown", .key = part, .code = modifier.code(), .windowsVirtualKeyCode = modifier.number(), .modifiers = modifiers });
        } else return self.fail("no key in {s}", .{combination});
        const key: Key = .named(name);
        const typed: ?[]const u8 = if (modifiers & ~Modifier.Shift.bit() != 0) null else key.text;
        try self.command("Input.dispatchKeyEvent", .{
            .type = if (typed != null) "keyDown" else "rawKeyDown",
            .key = key.key,
            .code = key.code(),
            .windowsVirtualKeyCode = key.number,
            .text = typed,
            .modifiers = modifiers,
        });
        try self.command("Input.dispatchKeyEvent", .{ .type = "keyUp", .key = key.key, .code = key.code(), .windowsVirtualKeyCode = key.number, .modifiers = modifiers });
        while (held_down.pop()) |modifier| {
            modifiers &= ~modifier.bit();
            try self.command("Input.dispatchKeyEvent", .{ .type = "keyUp", .key = @tagName(modifier), .code = modifier.code(), .windowsVirtualKeyCode = modifier.number(), .modifiers = modifiers });
        }
    }

    pub fn focus(self: *Tab, target: []const u8) !void {
        const code = try std.mem.concat(self.arena(), u8, &.{ "(() => { const el = one(", target, "); el.focus(); return focused(el); })()" });
        try self.until(code, .{});
    }

    /// Focuses the target, and presses a key there.
    pub fn pressOn(self: *Tab, target: []const u8, combination: []const u8) !void {
        try self.focus(target);
        try self.press(combination);
    }

    pub fn typeText(self: *Tab, typed: []const u8) !void {
        for (typed) |byte| try self.press(&.{byte});
    }

    /// Puts `typed` in the place of all text in a field, as a paste would.
    pub fn fill(self: *Tab, target: []const u8, typed: []const u8) !void {
        const code = try std.mem.concat(self.arena(), u8, &.{
            "(() => { const el = one(", target, "); if (!shown(el) || !enabled(el) || el.readOnly) return false; el.focus(); el.select(); return focused(el); })()",
        });
        try self.until(code, .{});
        if (typed.len > 0) try self.command("Input.insertText", .{ .text = typed }) else try self.press("Delete");
    }

    /// Clicks a checkbox unless it has that state already.
    pub fn setChecked(self: *Tab, target: []const u8, is_checked: bool) !void {
        const code = try std.mem.concat(self.arena(), u8, &.{ "(on) => one(", target, ").checked === on" });
        if (!try self.holds(code, .{is_checked})) try self.click(target);
        try self.is(code, .{is_checked});
    }
};

const Modifier = enum {
    Alt,
    Control,
    Meta,
    Shift,

    fn bit(self: Modifier) u8 {
        return @as(u8, 1) << @backingInt(self);
    }

    fn code(self: Modifier) []const u8 {
        return switch (self) {
            .Alt => "AltLeft",
            .Control => "ControlLeft",
            .Meta => "MetaLeft",
            .Shift => "ShiftLeft",
        };
    }

    fn number(self: Modifier) u16 {
        return switch (self) {
            .Alt => 18,
            .Control => 17,
            .Meta => 91,
            .Shift => 16,
        };
    }
};

const Key = struct {
    key: []const u8,
    number: u16,
    text: ?[]const u8 = null,

    fn named(name: []const u8) Key {
        const table = [_]Key{
            .{ .key = "Enter", .number = 13, .text = "\r" }, .{ .key = "Tab", .number = 9 },
            .{ .key = "Escape", .number = 27 },              .{ .key = "Delete", .number = 46 },
            .{ .key = "Home", .number = 36 },                .{ .key = "PageDown", .number = 34 },
            .{ .key = "ArrowLeft", .number = 37 },           .{ .key = "ArrowUp", .number = 38 },
            .{ .key = "ArrowRight", .number = 39 },          .{ .key = "ArrowDown", .number = 40 },
        };
        for (table) |key| if (std.mem.eql(u8, key.key, name)) return key;
        std.debug.assert(name.len == 1 and std.ascii.isLower(name[0]));
        return .{ .key = name, .number = std.ascii.toUpper(name[0]), .text = name };
    }

    fn code(self: Key) []const u8 {
        const letters = "KeyAKeyBKeyCKeyDKeyEKeyFKeyGKeyHKeyIKeyJKeyKKeyLKeyMKeyNKeyOKeyPKeyQKeyRKeySKeyTKeyUKeyVKeyWKeyXKeyYKeyZ";
        return if (self.key.len == 1) letters[(self.number - 'A') * 4 ..][0..4] else self.key;
    }
};

/// The name of a suite's directory argument, and its files.
pub fn arguments(init: std.process.Init, count: usize) ![]const [:0]const u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != count + 1) return error.InvalidArguments;
    return args[1..];
}

/// Fields of a form as the browser sent them, in order.
pub fn formFields(arena: Allocator, body: []const u8) ![]const [2][]const u8 {
    var fields: std.ArrayList([2][]const u8) = .empty;
    var parts = std.mem.splitScalar(u8, body, '&');
    if (body.len > 0) while (parts.next()) |part| {
        const name, const value = std.mem.cutScalar(u8, part, '=') orelse return error.InvalidForm;
        try fields.append(arena, .{ try unescape(arena, name), try unescape(arena, value) });
    };
    return fields.items;
}

fn unescape(arena: Allocator, text: []const u8) ![]const u8 {
    const own = try arena.dupe(u8, text);
    std.mem.replaceScalar(u8, own, '+', ' ');
    return std.Uri.percentDecodeInPlace(own);
}

pub fn expectFields(tab: *Tab, body: []const u8, expected: []const [2][]const u8) !void {
    const fields = try formFields(tab.arena(), body);
    const matches = fields.len == expected.len and for (fields, expected) |got, want| {
        if (!std.mem.eql(u8, got[0], want[0]) or !std.mem.eql(u8, got[1], want[1])) break false;
    } else true;
    if (!matches) return tab.fail("the form sent {s}", .{body});
}
