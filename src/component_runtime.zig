//! Optional live view for native component hosts. Without a provider every
//! host keeps projecting the linked application's `app`.
const std = @import("std");
const ui = @import("components.zig");

/// Called on the UI thread for each fresh projection, and before the first
/// control lookup. The returned app and everything it references must stay
/// valid and unchanged until the next call or until another provider is
/// mounted. Do not call the C ABI from inside `view`.
pub const Provider = struct {
    context: ?*anyopaque = null,
    view: *const fn (context: ?*anyopaque) ui.App,
};

pub const Wake = *const fn (context: ?*anyopaque) callconv(.c) void;

var provider: ?Provider = null;
/// The latest tree. Controls resolve here, never against a newer model.
var mounted: ?ui.App = null;
/// Identifies the open page, so pages can be added or reordered around it.
var route: ?u64 = null;
/// Changes with every new tree. Hosts of cached measurements compare it.
var generation: u64 = 0;

/// Zero is reserved for a host that has mounted nothing.
var version: u64 = 1;
/// Separate from `wake_lock`, so a callback can read the revision. A lock
/// because some supported 32-bit targets have no 64-bit atomics.
var version_lock: std.atomic.Mutex = .unlocked;
var wake_lock: std.atomic.Mutex = .unlocked;
var wake_callback: ?Wake = null;
var wake_context: ?*anyopaque = null;

/// Replace the linked `app` with a live view, or restore it with null.
/// Call on the UI thread. Drafts and the page index carry over.
pub fn mountProvider(next_provider: ?Provider) void {
    provider = next_provider;
    mounted = null;
    route = null;
    generation +%= 1;
    invalidate();
}

/// Report new content from any thread. The host pulls it on the UI thread,
/// so a burst of calls costs one projection.
pub fn invalidate() void {
    bump();
    lock(&wake_lock);
    defer wake_lock.unlock();
    if (wake_callback) |wake| wake(wake_context);
}

pub fn revision() u64 {
    lock(&version_lock);
    defer version_lock.unlock();
    return version;
}

/// Name a projection that changed without a call to `invalidate`. If one
/// arrives meanwhile, `revision` stays ahead and the host pulls once more.
pub fn advance(seen: u64) u64 {
    bump();
    return seen + 1;
}

fn bump() void {
    lock(&version_lock);
    defer version_lock.unlock();
    version += 1;
}

/// After this returns the previous callback is neither running nor called again.
pub fn setWake(wake: ?Wake, context: ?*anyopaque) void {
    lock(&wake_lock);
    defer wake_lock.unlock();
    wake_callback = wake;
    wake_context = context;
}

fn lock(mutex: *std.atomic.Mutex) void {
    while (!mutex.tryLock()) std.atomic.spinLoopHint();
}

pub fn currentGeneration() u64 {
    return generation;
}

/// The tree the host last projected, or `linked` without a provider.
pub fn current(linked: *const ui.App, state: *ui.State) *const ui.App {
    if (provider == null) return linked;
    return if (mounted) |*app| app else next(linked, state);
}

/// Pull a fresh tree and carry the open page, drafts and focus over to it.
/// An invalid tree offers no controls, but keeps that state for the next one.
pub fn next(linked: *const ui.App, state: *ui.State) *const ui.App {
    const source = provider orelse return linked;
    if (mounted) |app| if (state.page < app.pages.len) {
        route = routeKey(app.pages[state.page]);
    };
    generation +%= 1;
    mounted = source.view(source.context);
    const app = &mounted.?;
    ui.validate(app.*) catch {
        app.* = .{ .name = "", .pages = &.{} };
        return app;
    };
    const index = if (route) |key| for (app.pages, 0..) |page, i| {
        if (routeKey(page) == key) break i;
    } else null else if (state.page < app.pages.len) state.page else null;
    if (index == null) state.focus = 0;
    state.page = index orelse 0;
    state.retain(app.*);
    return app;
}

fn routeKey(page: ui.Page) u64 {
    return std.hash.Wyhash.hash(0, page.path);
}
