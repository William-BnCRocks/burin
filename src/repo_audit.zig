const std = @import("std");
const Io = std.Io;
const allow = @import("repo_allow.zig");

const MAX_SCAN_DEPTH: usize = 4;
const MAX_SCAN_ENTRIES: usize = 4096;
const MAX_FILE_BYTES: usize = 4 * 1024 * 1024;

const Root = struct {
    path: []const u8,
    /// Shipped code must name its test target in `mapPathToTarget`.
    mapped: bool = false,
};

const audited_roots = [_]Root{
    .{ .path = "src", .mapped = true },
    .{ .path = "hosts", .mapped = true },
    .{ .path = "shaders", .mapped = true },
    .{ .path = "blueprints", .mapped = true },
    .{ .path = "include" },
    .{ .path = "scripts" },
    .{ .path = "tests" },
    .{ .path = "examples" },
    .{ .path = "demo" },
    .{ .path = ".githooks" },
    .{ .path = ".github" },
};

/// Build output. The Git hooks reject these names if they are ever tracked.
const generated_dirs = [_][]const u8{ ".zig-cache", "zig-out", "zig-pkg" };
/// Python writes bytecode beside the scripts it runs. Only that bytecode is
/// skipped, and the Git hooks reject it if tracked; other files are audited.
const python_cache_dir = "__pycache__";
const unaudited_top_level = [_][]const u8{ ".git", "out" };

const runner_paths = [_][]const u8{ "build.zig", ".github/workflows/ci.yml" };

pub const LineCounts = struct {
    non_test: usize = 0,
    test_lines: usize = 0,
};

pub const FileEntry = struct {
    path: []const u8,
    target: ?[]const u8,
    counts: LineCounts,
};

pub const BoundaryViolation = struct {
    path: []const u8,
    line: usize,
    rule: []const u8,
};

pub fn mapPathToTarget(rel_path: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, rel_path, "src/")) {
        const name = rel_path["src/".len..];
        if (std.mem.startsWith(u8, name, "mesh/")) return "zig build test-mesh";
        if (std.mem.eql(u8, name, "kernel.zig") or
            std.mem.eql(u8, name, "protocol.zig") or
            std.mem.eql(u8, name, "spring.zig") or
            std.mem.eql(u8, name, "sim.zig") or
            std.mem.eql(u8, name, "ui_explorer.zig") or
            std.mem.eql(u8, name, "screen_test.zig") or
            std.mem.eql(u8, name, "event_inbox.zig") or
            std.mem.eql(u8, name, "transport.zig") or
            std.mem.eql(u8, name, "etch_fanout.zig") or
            std.mem.eql(u8, name, "keyframe_timeline.zig"))
        {
            return "zig build test-kernel";
        }
        if (std.mem.eql(u8, name, "layout.zig") or
            std.mem.eql(u8, name, "viewport.zig") or
            std.mem.eql(u8, name, "grid.zig") or
            std.mem.eql(u8, name, "dock.zig") or
            std.mem.eql(u8, name, "hit_test.zig") or
            std.mem.eql(u8, name, "spatial_grid.zig") or
            std.mem.eql(u8, name, "scroll.zig") or
            std.mem.eql(u8, name, "drag_drop.zig") or
            std.mem.eql(u8, name, "a11y.zig") or
            std.mem.eql(u8, name, "mobile.zig") or
            std.mem.eql(u8, name, "mobile_trace.zig") or
            std.mem.eql(u8, name, "text_measure.zig"))
        {
            return "zig build test-layout";
        }
        if (std.mem.eql(u8, name, "etch.zig") or
            std.mem.eql(u8, name, "etch_dom_patch.zig") or
            std.mem.eql(u8, name, "etch_html.zig") or
            std.mem.eql(u8, name, "etch_v2.zig") or
            std.mem.eql(u8, name, "etch_v2_bridge.zig") or
            std.mem.eql(u8, name, "etch_h264.zig") or
            std.mem.eql(u8, name, "etch_server.zig") or
            std.mem.eql(u8, name, "etch_tests.zig") or
            std.mem.eql(u8, name, "reflect.zig"))
        {
            return "zig build test-etch";
        }
        if (std.mem.eql(u8, name, "cpu_raster.zig") or
            std.mem.eql(u8, name, "instance.zig") or
            std.mem.eql(u8, name, "damage.zig") or
            std.mem.eql(u8, name, "gpu.zig") or
            std.mem.eql(u8, name, "parity.zig") or
            std.mem.eql(u8, name, "image_atlas.zig") or
            std.mem.eql(u8, name, "svg_export.zig") or
            std.mem.eql(u8, name, "ui_verifier.zig") or
            std.mem.eql(u8, name, "motion_verifier.zig") or
            std.mem.eql(u8, name, "shader_gen.zig") or
            std.mem.eql(u8, name, "wgsl_eval.zig"))
        {
            return "zig build test-raster";
        }
        if (std.mem.eql(u8, name, "effect_ir.zig") or
            std.mem.eql(u8, name, "store_studio.zig"))
        {
            return "zig build test-effect-ir";
        }
        if (std.mem.eql(u8, name, "atlas.zig") or
            std.mem.eql(u8, name, "ttf.zig") or
            std.mem.eql(u8, name, "vector_font.zig") or
            std.mem.eql(u8, name, "font_data.zig") or
            std.mem.eql(u8, name, "font_curves_a.zig") or
            std.mem.eql(u8, name, "font_curves_b.zig") or
            std.mem.eql(u8, name, "text_layout.zig") or
            std.mem.eql(u8, name, "input.zig") or
            std.mem.eql(u8, name, "keymap.zig") or
            std.mem.eql(u8, name, "virtual_list.zig") or
            std.mem.eql(u8, name, "syntax.zig") or
            std.mem.eql(u8, name, "diff_view.zig") or
            std.mem.eql(u8, name, "fuzzy.zig"))
        {
            return "zig build test-text";
        }
        if (std.mem.eql(u8, name, "kit.zig") or
            std.mem.eql(u8, name, "theme.zig") or
            std.mem.eql(u8, name, "chart.zig") or
            std.mem.eql(u8, name, "data_grid.zig") or
            std.mem.eql(u8, name, "flamegraph.zig") or
            std.mem.eql(u8, name, "minimap.zig") or
            std.mem.eql(u8, name, "node_graph.zig") or
            std.mem.eql(u8, name, "particles.zig") or
            std.mem.eql(u8, name, "shatter.zig") or
            std.mem.eql(u8, name, "popover.zig") or
            std.mem.eql(u8, name, "toast.zig") or
            std.mem.eql(u8, name, "anim_timeline.zig") or
            std.mem.eql(u8, name, "contracts.zig") or
            std.mem.eql(u8, name, "games3d.zig") or
            std.mem.eql(u8, name, "profiler.zig"))
        {
            return "zig build test-kit";
        }
        if (std.mem.eql(u8, name, "c_api.zig") or
            std.mem.eql(u8, name, "shell.zig") or
            std.mem.eql(u8, name, "platform.zig"))
        {
            return "zig build test-c-api";
        }
        if (std.mem.startsWith(u8, name, "component_") or std.mem.eql(u8, name, "components.zig") or std.mem.eql(u8, name, "components.css")) return "zig build test-components navigation";
        if (std.mem.eql(u8, name, "etch_preview.zig") or
            std.mem.eql(u8, name, "etch_preview_wasm.zig") or
            std.mem.eql(u8, name, "etch_preview.js") or
            std.mem.eql(u8, name, "etch_preview.css")) return "zig build test-etch etch-preview";
        if (std.mem.eql(u8, name, "etch_replacement.zig")) return "zig build test-etch-replacement";
        if (std.mem.eql(u8, name, "replacement.zig")) return "zig build test-replacement";
        if (std.mem.eql(u8, name, "replacement_native.zig")) return "zig build test-replacement-native";
        if (std.mem.eql(u8, name, "replacement_session.zig")) return "zig build test-replacement-native";
        if (std.mem.eql(u8, name, "replacement_mobile_engine.zig")) return "sh tests/mobile_interpreter.sh";
        if (std.mem.eql(u8, name, "replacement_native_engine.zig")) return "zig build test-replacement-native";
        if (std.mem.eql(u8, name, "replacement_wasm.zig")) return "zig build test-replacement";
        if (std.mem.eql(u8, name, "audio.js")) return "zig build test-browser-audio -Dbrowser=true";
        if (std.mem.eql(u8, name, "fragments.js")) return "zig build test-browser-fragments";
        if (std.mem.eql(u8, name, "navigation.js")) return "zig build navigation";
        if (std.mem.eql(u8, name, "surface.js") or std.mem.eql(u8, name, "surface.css")) return "zig build test-browser-surface";
        if (std.mem.eql(u8, name, "study_pages.zig") or
            std.mem.eql(u8, name, "study_coast.geojson") or
            std.mem.eql(u8, name, "study_grid.zig") or
            std.mem.eql(u8, name, "study_earth.zig") or
            std.mem.eql(u8, name, "study_stripe.zig")) return "zig build site-studies";
        if (std.mem.eql(u8, name, "wasm_api.zig") or
            std.mem.eql(u8, name, "wasm_bridge.zig") or
            std.mem.eql(u8, name, "wasm_etch_dom.zig") or
            std.mem.eql(u8, name, "wasm_island.zig") or
            std.mem.eql(u8, name, "wasm_showcase.zig") or
            std.mem.eql(u8, name, "html.zig") or
            std.mem.eql(u8, name, "web_preview.zig") or
            std.mem.eql(u8, name, "wasm_preview_api.zig") or
            std.mem.eql(u8, name, "apps_classic.zig") or
            std.mem.eql(u8, name, "apps_etch.zig") or
            std.mem.eql(u8, name, "apps_studio.zig"))
        {
            return "zig build test-wasm";
        }
        if (std.mem.eql(u8, name, "live_workload.zig")) return "sh tests/live_refresh/native.sh linux";
        if (std.mem.eql(u8, name, "web_app.zig")) return "zig build test-web-app";
        if (std.mem.eql(u8, name, "web_workloads.zig")) return "zig build web-workloads";
        if (std.mem.eql(u8, name, "bench.zig")) {
            return "zig build bench";
        }
        if (std.mem.eql(u8, name, "root.zig") or
            std.mem.eql(u8, name, "materials.zig") or
            std.mem.eql(u8, name, "fx.zig") or
            std.mem.eql(u8, name, "grid_morph.zig") or
            std.mem.eql(u8, name, "main.zig"))
        {
            return "zig build test";
        }
        if (std.mem.eql(u8, name, "repo_audit.zig") or std.mem.eql(u8, name, "repo_allow.zig")) {
            return "zig build audit-boundaries";
        }
        return null;
    }
    if (std.mem.eql(u8, rel_path, "hosts/web/burin_mesh.mjs")) return "zig build mesh-parity";
    if (std.mem.startsWith(u8, rel_path, "hosts/web/")) return "zig build test-web";
    if (std.mem.eql(u8, rel_path, "hosts/burin_desktop_image_atlas.h")) return "zig build test-linux-wayland-image + test-win32-image + ci: macos-objc";
    if (std.mem.eql(u8, rel_path, "hosts/windows/burin_disclosure.h")) return "ci: win32-components";
    if (std.mem.eql(u8, rel_path, "hosts/linux/burin_wayland_image_test.c")) return "zig build test-linux-wayland-image";
    if (std.mem.eql(u8, rel_path, "hosts/windows/burin_win32_image_test.c")) return "zig build test-win32-image";
    if (std.mem.startsWith(u8, rel_path, "hosts/windows/") or std.mem.startsWith(u8, rel_path, "hosts/linux/")) return mapDesktopHost(rel_path);
    if (std.mem.eql(u8, rel_path, "hosts/apple_live.h") or std.mem.eql(u8, rel_path, "hosts/apple_live.m")) return "bash tests/apple_live.sh mac pilot";
    if (std.mem.eql(u8, rel_path, "hosts/apple_component_fonts.h") or
        std.mem.eql(u8, rel_path, "hosts/apple_component_snapshot.h") or std.mem.eql(u8, rel_path, "hosts/apple_component_commands.h")) return "ci: macos-objc + ios-simulator-objc";
    if (std.mem.eql(u8, rel_path, "hosts/ios/burin_ios_fb_test.c")) return "zig build audit (ios-fb-test)";
    if (std.mem.startsWith(u8, rel_path, "hosts/ios/")) return "ci: ios-simulator-objc";
    if (std.mem.startsWith(u8, rel_path, "hosts/macos/")) return "ci: macos-objc";
    if (std.mem.startsWith(u8, rel_path, "hosts/android/")) return "ci: android-jni-kotlin";
    if (std.mem.startsWith(u8, rel_path, "shaders/mesh/")) return "zig build mesh-shaders";
    if (std.mem.startsWith(u8, rel_path, "shaders/")) return "zig build shader-parity";
    if (std.mem.startsWith(u8, rel_path, "blueprints/")) return "zig build test-blueprints";
    return null;
}

/// Desktop C hosts map to the check that compiles them; a new file stays unmapped until registered.
fn mapDesktopHost(rel_path: []const u8) ?[]const u8 {
    const table = [_]struct { []const u8, []const u8 }{
        .{ "hosts/linux/burin_wayland.c", "zig build audit (linux-wayland-c11 + linux-sep-tu)" },
        .{ "hosts/linux/burin_linux_host.h", "zig build audit (linux-wayland-c11 + linux-sep-tu) + test-linux-tray" },
        .{ "hosts/linux/burin_linux_tray.c", "zig build audit (linux-sep-tu) + test-linux-tray" },
        .{ "hosts/linux/burin_linux_tray_test.c", "zig build test-linux-tray" },
        .{ "hosts/linux/burin_wayland_test.c", "zig build test-linux-wayland" },
        .{ "hosts/linux/burin_components_gtk.c", "ci: gtk-components" },
        .{ "hosts/linux/burin_gtk_fonts.h", "ci: gtk-components" },
        .{ "hosts/windows/burin_win32.c", "zig build audit (win32-c11)" },
        .{ "hosts/windows/burin_win32_host.c", "zig build audit (win32-embed + win32-sep-tu)" },
        .{ "hosts/windows/burin_win32_tray.c", "zig build audit (win32-sep-tu)" },
        .{ "hosts/windows/burin_win32_internal.h", "zig build audit (win32-embed + win32-sep-tu)" },
        .{ "hosts/windows/burin_win32_uia.c", "zig build audit (win32-sep-tu + win32-c-self-test)" },
        .{ "hosts/windows/burin_d3d12_etch_demo.c", "zig build win32-d3d12-etch-demo" },
        .{ "hosts/windows/burin_components.c", "ci: win32-components" },
        .{ "hosts/windows/burin_windows_fonts.h", "ci: win32-components" },
    };
    for (table) |entry| {
        if (std.mem.eql(u8, rel_path, entry[0])) return entry[1];
    }
    return null;
}

fn isZigTestStart(trimmed: []const u8) bool {
    if (!std.mem.startsWith(u8, trimmed, "test")) return false;
    if (trimmed.len == 4) return true;
    const next = trimmed[4];
    return next == ' ' or next == '\t' or next == '{' or next == '"';
}

fn updateBraceDepthForLine(line: []const u8, depth: *usize) bool {
    var i: usize = 0;
    var in_string = false;
    var in_char = false;
    var saw_open = false;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (!in_string and !in_char and c == '/' and i + 1 < line.len and line[i + 1] == '/') {
            break;
        }
        if (!in_string and !in_char and c == '\\' and i + 1 < line.len and line[i + 1] == '\\') {
            break;
        }
        if (in_string) {
            if (c == '\\' and i + 1 < line.len) {
                i += 1;
            } else if (c == '"') {
                in_string = false;
            }
            continue;
        }
        if (in_char) {
            if (c == '\\' and i + 1 < line.len) {
                i += 1;
            } else if (c == '\'') {
                in_char = false;
            }
            continue;
        }
        if (c == '"') {
            in_string = true;
        } else if (c == '\'') {
            in_char = true;
        } else if (c == '{') {
            depth.* += 1;
            saw_open = true;
        } else if (c == '}') {
            if (depth.* > 0) depth.* -= 1;
        }
    }
    return saw_open;
}

pub fn countLines(rel_path: []const u8, source: []const u8) LineCounts {
    const is_zig = std.mem.endsWith(u8, rel_path, ".zig");
    var counts: LineCounts = .{};
    var depth: usize = 0;
    var in_test_block = false;
    var waiting_test_brace = false;

    var it = std.mem.splitScalar(u8, source, '\n');
    while (it.next()) |raw_line| {
        if (source.len == 0) break;
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (!is_zig) {
            counts.non_test += 1;
            continue;
        }
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (!in_test_block and depth == 0 and isZigTestStart(trimmed)) {
            in_test_block = true;
            waiting_test_brace = true;
        }

        if (in_test_block) {
            counts.test_lines += 1;
        } else {
            counts.non_test += 1;
        }

        const saw_open = updateBraceDepthForLine(line, &depth);
        if (in_test_block) {
            if (waiting_test_brace and saw_open) {
                waiting_test_brace = false;
            }
            if (!waiting_test_brace and depth == 0) {
                in_test_block = false;
            }
        }
    }

    if (source.len > 0 and source[source.len - 1] == '\n') {
        if (counts.non_test > 0 and !in_test_block) {
            counts.non_test -= 1;
        } else if (counts.test_lines > 0 and in_test_block) {
            counts.test_lines -= 1;
        }
    }
    return counts;
}

fn isSluiceBoundaryFile(rel_path: []const u8) bool {
    // This separate package shows how an application wires the transport itself.
    return std.mem.startsWith(u8, rel_path, "examples/burin_sluice_smoke/") or
        std.mem.eql(u8, rel_path, "src/etch_server.zig") or
        std.mem.eql(u8, rel_path, "src/repo_audit.zig");
}

const mesh_dir = "src/mesh/";

/// Core Burin and the optional mesh module must not see each other. Module scoping
/// blocks imports by name, and this also catches imports by file path.
fn meshImportRule(rel_path: []const u8, import: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, rel_path, "src/")) return null;
    if (std.mem.startsWith(u8, rel_path, mesh_dir)) {
        if (std.mem.eql(u8, import, "std") or std.mem.eql(u8, import, "builtin")) return null;
        const sibling = std.mem.endsWith(u8, import, ".zig") and std.mem.findAny(u8, import, "/\\") == null;
        return if (sibling) null else "burin_mesh may import only std, builtin and files in src/mesh";
    }
    if (std.mem.eql(u8, import, "burin_mesh")) return "core Burin must not import burin_mesh";
    var parts = std.mem.splitAny(u8, import, "/\\");
    while (parts.next()) |part| if (std.mem.eql(u8, part, "mesh")) return "core Burin must not import burin_mesh";
    return null;
}

fn isOsBoundaryFile(rel_path: []const u8) bool {
    // The optional Wasm loader owns the platform dynamic-library calls.
    if (std.mem.eql(u8, rel_path, "src/replacement_native_engine.zig")) return true;
    return std.mem.eql(u8, rel_path, "src/etch_server.zig") or
        std.mem.eql(u8, rel_path, "src/main.zig") or
        std.mem.eql(u8, rel_path, "src/bench.zig") or
        std.mem.eql(u8, rel_path, "src/repo_audit.zig");
}

fn isExternBoundaryFile(rel_path: []const u8) bool {
    return isOsBoundaryFile(rel_path) or
        std.mem.eql(u8, rel_path, "src/replacement_mobile_engine.zig") or
        std.mem.eql(u8, rel_path, "src/c_api.zig") or
        std.mem.eql(u8, rel_path, "src/etch_preview_wasm.zig") or
        std.mem.eql(u8, rel_path, "src/wasm_api.zig");
}

fn lineNumberAt(source: []const u8, offset: usize) usize {
    var line: usize = 1;
    const limit = @min(offset, source.len);
    for (source[0..limit]) |b| {
        if (b == '\n') line += 1;
    }
    return line;
}

/// Decodes escapes, so `"m\x65sh"` is checked as `mesh`. The caller owns the result.
fn matchImportMod(alloc: std.mem.Allocator, source_z: [:0]const u8, items: []const std.zig.Token, idx: usize) error{OutOfMemory}!?[]const u8 {
    if (idx + 3 >= items.len) return null;
    if (items[idx].tag != .builtin) return null;
    if (!std.mem.eql(u8, source_z[items[idx].loc.start..items[idx].loc.end], "@import")) return null;
    if (items[idx + 1].tag != .l_paren or items[idx + 2].tag != .string_literal or items[idx + 3].tag != .r_paren) return null;
    return std.zig.string_literal.parseAlloc(alloc, source_z[items[idx + 2].loc.start..items[idx + 2].loc.end]) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        // The compiler rejects this literal, so it imports nothing.
        error.InvalidLiteral => null,
    };
}

fn isRestrictedStdAccess(source_z: [:0]const u8, items: []const std.zig.Token, dot_idx: usize) bool {
    if (dot_idx + 1 >= items.len) return false;
    if (items[dot_idx].tag != .period or items[dot_idx + 1].tag != .identifier) return false;
    const m1 = source_z[items[dot_idx + 1].loc.start..items[dot_idx + 1].loc.end];
    if (std.mem.eql(u8, m1, "posix") or
        std.mem.eql(u8, m1, "process") or
        std.mem.eql(u8, m1, "c"))
    {
        return true;
    }
    if (dot_idx + 3 < items.len and items[dot_idx + 2].tag == .period and items[dot_idx + 3].tag == .identifier) {
        const m2 = source_z[items[dot_idx + 3].loc.start..items[dot_idx + 3].loc.end];
        if (std.mem.eql(u8, m1, "os") and (std.mem.eql(u8, m2, "linux") or std.mem.eql(u8, m2, "windows"))) {
            return true;
        }
        if (std.mem.eql(u8, m1, "Io") and std.mem.eql(u8, m2, "net")) {
            return true;
        }
    }
    return false;
}

fn isPageAllocatorAccess(source_z: [:0]const u8, items: []const std.zig.Token, dot_idx: usize) bool {
    if (dot_idx + 3 >= items.len) return false;
    if (items[dot_idx].tag != .period or items[dot_idx + 1].tag != .identifier) return false;
    if (items[dot_idx + 2].tag != .period or items[dot_idx + 3].tag != .identifier) return false;
    const m1 = source_z[items[dot_idx + 1].loc.start..items[dot_idx + 1].loc.end];
    const m2 = source_z[items[dot_idx + 3].loc.start..items[dot_idx + 3].loc.end];
    return std.mem.eql(u8, m1, "heap") and std.mem.eql(u8, m2, "page_allocator");
}

/// Zero-inference token/symbol ratchet for namespace drift and external linkage.
/// Pure/zero-I/O kernel purity is enforced by the `x86_64-freestanding-none`
/// comptime declaration-walk gate in `build.zig` rather than alias inference here.
pub fn checkSourceBoundaries(
    alloc: std.mem.Allocator,
    rel_path: []const u8,
    source: []const u8,
    violations: *std.ArrayList(BoundaryViolation),
) !void {
    if (!std.mem.endsWith(u8, rel_path, ".zig")) {
        return;
    }
    const allow_sluice = isSluiceBoundaryFile(rel_path);
    const in_src = std.mem.startsWith(u8, rel_path, "src/");
    const allow_os = isOsBoundaryFile(rel_path);
    const allow_extern = isExternBoundaryFile(rel_path);

    const source_z = try alloc.allocSentinel(u8, source.len, 0);
    @memcpy(source_z, source);
    defer alloc.free(source_z);

    var tokens: std.ArrayList(std.zig.Token) = .empty;
    defer tokens.deinit(alloc);

    var tokenizer = std.zig.Tokenizer.init(source_z);
    while (true) {
        const tok = tokenizer.next();
        if (tok.tag == .eof) break;
        try tokens.append(alloc, tok);
    }

    const items = tokens.items;
    var brace_depth: usize = 0;
    var test_base_depth: ?usize = null;
    var waiting_test_brace = false;

    for (items, 0..) |tok, i| {
        if (test_base_depth == null and tok.tag == .keyword_test) {
            test_base_depth = brace_depth;
            waiting_test_brace = true;
        }
        if (tok.tag == .l_brace) {
            brace_depth += 1;
            if (test_base_depth != null and waiting_test_brace) waiting_test_brace = false;
        } else if (tok.tag == .r_brace) {
            if (brace_depth > 0) brace_depth -= 1;
            if (test_base_depth) |base| {
                if (!waiting_test_brace and brace_depth == base) test_base_depth = null;
            }
        }
        const in_test_block = test_base_depth != null;

        if (try matchImportMod(alloc, source_z, items, i)) |mod_name| {
            defer alloc.free(mod_name);
            if (meshImportRule(rel_path, mod_name)) |rule| {
                try violations.append(alloc, .{ .path = rel_path, .line = lineNumberAt(source, tok.loc.start), .rule = rule });
            }
            if (!allow_sluice and (std.mem.eql(u8, mod_name, "core_io") or std.mem.eql(u8, mod_name, "realtime"))) {
                try violations.append(alloc, .{
                    .path = rel_path,
                    .line = lineNumberAt(source, tok.loc.start),
                    .rule = "transport dependency import must stay sealed in src/etch_server.zig",
                });
            }
            if (in_src and std.mem.eql(u8, mod_name, "std")) {
                if (!allow_os and isRestrictedStdAccess(source_z, items, i + 4)) {
                    try violations.append(alloc, .{
                        .path = rel_path,
                        .line = lineNumberAt(source, tok.loc.start),
                        .rule = "raw OS/process/network API must stay sealed in boundary files",
                    });
                }
                if (!allow_extern and !in_test_block and isPageAllocatorAccess(source_z, items, i + 4)) {
                    try violations.append(alloc, .{
                        .path = rel_path,
                        .line = lineNumberAt(source, tok.loc.start),
                        .rule = "std.heap.page_allocator must stay sealed in host/FFI boundary files",
                    });
                }
            }
            continue;
        }

        if (!in_src) continue;

        if (tok.tag == .identifier and !(i > 0 and items[i - 1].tag == .period)) {
            const slice = source_z[tok.loc.start..tok.loc.end];
            if (std.mem.eql(u8, slice, "std")) {
                if (!allow_os and isRestrictedStdAccess(source_z, items, i + 1)) {
                    try violations.append(alloc, .{
                        .path = rel_path,
                        .line = lineNumberAt(source, tok.loc.start),
                        .rule = "raw OS/process/network API must stay sealed in boundary files",
                    });
                }
                if (!allow_extern and !in_test_block and isPageAllocatorAccess(source_z, items, i + 1)) {
                    try violations.append(alloc, .{
                        .path = rel_path,
                        .line = lineNumberAt(source, tok.loc.start),
                        .rule = "std.heap.page_allocator must stay sealed in host/FFI boundary files",
                    });
                }
            }
            continue;
        }

        if (!allow_extern and !in_test_block) {
            if (tok.tag == .builtin and std.mem.eql(u8, source_z[tok.loc.start..tok.loc.end], "@extern")) {
                try violations.append(alloc, .{
                    .path = rel_path,
                    .line = lineNumberAt(source, tok.loc.start),
                    .rule = "external symbol linkage (@extern/extern fn) must stay sealed in FFI boundary files",
                });
            } else if (tok.tag == .keyword_extern) {
                var next = i + 1;
                if (next < items.len and items[next].tag == .string_literal) next += 1;
                if (next < items.len and items[next].tag == .keyword_threadlocal) next += 1;
                if (next < items.len and (items[next].tag == .keyword_fn or items[next].tag == .keyword_var or items[next].tag == .keyword_const)) {
                    try violations.append(alloc, .{
                        .path = rel_path,
                        .line = lineNumberAt(source, tok.loc.start),
                        .rule = "external symbol linkage (@extern/extern fn) must stay sealed in FFI boundary files",
                    });
                }
            }
        }
    }
}

const ScanDir = struct {
    rel_path: []const u8,
    root_idx: usize,
    depth: usize,
};

fn isAnyOf(name: []const u8, names: []const []const u8) bool {
    for (names) |candidate| if (std.mem.eql(u8, name, candidate)) return true;
    return false;
}

fn isAuditedRoot(roots: []const Root, name: []const u8) bool {
    for (roots) |root| if (std.mem.eql(u8, root.path, name)) return true;
    return false;
}

fn isPathByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte >= 0x80 or std.mem.findScalar(u8, "_-./+@", byte) != null;
}

/// Finds `path` as a whole path, optionally written with a leading `./`.
fn containsPath(text: []const u8, path: []const u8) bool {
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, path)) |at| : (from = at + 1) {
        const end = at + path.len;
        if (end < text.len and isPathByte(text[end])) continue;
        const start = if (std.mem.endsWith(u8, text[0..at], "./")) at - 2 else at;
        if (start == 0 or !isPathByte(text[start - 1])) return true;
    }
    return false;
}

/// Drops a `#` comment, which YAML and shell start at a line or word boundary
/// outside quotes.
fn stripHashComment(line: []const u8) []const u8 {
    var quote: ?u8 = null;
    var escaped = false;
    for (line, 0..) |byte, i| {
        if (escaped) {
            escaped = false;
        } else if (byte == '\\' and quote != '\'') {
            // A backslash is literal only inside single quotes.
            escaped = true;
        } else if (quote) |open| {
            if (byte == open) quote = null;
        } else switch (byte) {
            // An unpaired quote is an apostrophe, not the start of a string.
            '\'', '"' => if (std.mem.findScalarPos(u8, line, i + 1, byte) != null) {
                quote = byte;
            },
            '#' => if (i == 0 or std.ascii.isWhitespace(line[i - 1])) return line[0..i],
            else => {},
        }
    }
    return line;
}

fn runnerMentions(runner: []const u8, text: [:0]const u8, path: []const u8) bool {
    if (std.mem.endsWith(u8, runner, ".zig")) {
        var tokenizer = std.zig.Tokenizer.init(text);
        var import: enum { none, builtin, argument } = .none;
        while (true) {
            const token = tokenizer.next();
            const lexeme = text[token.loc.start..token.loc.end];
            switch (token.tag) {
                .eof => return false,
                .string_literal, .multiline_string_literal_line => {
                    if (import != .argument and containsPath(lexeme, path)) return true;
                },
                else => {},
            }
            import = switch (token.tag) {
                .builtin => if (std.mem.eql(u8, lexeme, "@import")) .builtin else .none,
                .l_paren => if (import == .builtin) .argument else .none,
                else => .none,
            };
        }
    }
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| if (containsPath(stripHashComment(line), path)) return true;
    return false;
}

/// Names the build or CI file that runs `path` directly. Files reached through
/// an import or another script have no direct runner.
fn directRunner(alloc: std.mem.Allocator, repo: Io.Dir, io: Io, path: []const u8) !?[]const u8 {
    for (runner_paths) |runner| {
        const text = repo.readFileAllocOptions(io, runner, alloc, .limited(MAX_FILE_BYTES), .of(u8), 0) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer alloc.free(text);
        if (runnerMentions(runner, text, path)) return runner;
    }
    return null;
}

fn collectTopLevel(
    alloc: std.mem.Allocator,
    io: Io,
    repo: Io.Dir,
    roots: []const Root,
    top_files: *std.ArrayList([]const u8),
    violations: *std.ArrayList(BoundaryViolation),
) !void {
    var iter = repo.iterate();
    while (try iter.next(io)) |entry| {
        if (isAnyOf(entry.name, &unaudited_top_level)) continue;
        if (entry.kind == .directory and isAnyOf(entry.name, &generated_dirs)) continue;
        const name = try alloc.dupe(u8, entry.name);
        switch (entry.kind) {
            .file => try top_files.append(alloc, name),
            .directory => if (!isAuditedRoot(roots, name)) try violations.append(alloc, .{
                .path = name,
                .line = 1,
                .rule = "unknown top-level folder: add it to audited_roots in src/repo_audit.zig",
            }),
            else => try violations.append(alloc, .{
                .path = name,
                .line = 1,
                .rule = "unsupported entry kind (symlink or special file) in audited tree",
            }),
        }
    }
}

/// Returns the parsed entries, or none when the list cannot be read.
fn checkAllowList(
    alloc: std.mem.Allocator,
    io: Io,
    repo: Io.Dir,
    entries: []const FileEntry,
    top_files: []const []const u8,
    violations: *std.ArrayList(BoundaryViolation),
) ![]const allow.Entry {
    const source = repo.readFileAllocOptions(io, allow.list_path, alloc, .limited(MAX_FILE_BYTES), .of(u8), 0) catch |err| switch (err) {
        error.FileNotFound => {
            try violations.append(alloc, .{
                .path = allow.list_path,
                .line = 1,
                .rule = "required non-Zig allowance list is missing",
            });
            return &.{};
        },
        else => return err,
    };
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const list = std.zon.parse.fromSlice(allow.List, .{
        .gpa = alloc,
        .arena = alloc,
        .source = source,
        .diagnostics = &diagnostics,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            diagnostics.log(allow.list_path);
            try violations.append(alloc, .{ .path = allow.list_path, .line = 1, .rule = "allowance list is not valid ZON" });
            return &.{};
        },
    };

    const files = try alloc.alloc([]const u8, entries.len + top_files.len);
    for (entries, files[0..entries.len]) |entry, *path| path.* = entry.path;
    @memcpy(files[entries.len..], top_files);
    std.mem.sort([]const u8, files, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);

    var findings: std.ArrayList(allow.Finding) = .empty;
    try allow.check(alloc, list.entries, files, &findings);
    for (findings.items) |finding| try violations.append(alloc, .{ .path = finding.path, .line = 1, .rule = finding.rule });
    return list.entries;
}

fn collectFiles(
    alloc: std.mem.Allocator,
    io: Io,
    repo: Io.Dir,
    roots: []const Root,
    out_entries: *std.ArrayList(FileEntry),
    violations: *std.ArrayList(BoundaryViolation),
) !void {
    var queue: std.ArrayList(ScanDir) = .empty;
    defer queue.deinit(alloc);

    const root_counts = try alloc.alloc(usize, roots.len);
    defer alloc.free(root_counts);
    @memset(root_counts, 0);

    for (roots, 0..) |root, idx| {
        try queue.append(alloc, .{ .rel_path = root.path, .root_idx = idx, .depth = 0 });
    }

    var cursor: usize = 0;
    var scan_truncated = false;
    scan: while (cursor < queue.items.len) : (cursor += 1) {
        const cur = queue.items[cursor];
        var dir = repo.openDir(io, cur.rel_path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => {
                try violations.append(alloc, .{
                    .path = cur.rel_path,
                    .line = 1,
                    .rule = "required audit root directory is missing or not a real directory",
                });
                continue;
            },
            else => return err,
        };
        defer dir.close(io);

        const in_python_cache = std.mem.eql(u8, std.fs.path.basenamePosix(cur.rel_path), python_cache_dir);
        var iter = dir.iterate();
        while (try iter.next(io)) |entry| {
            if (entry.kind == .directory and isAnyOf(entry.name, &generated_dirs)) continue;
            if (in_python_cache and entry.kind == .file and std.mem.endsWith(u8, entry.name, ".pyc")) continue;
            const child_path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ cur.rel_path, entry.name });
            switch (entry.kind) {
                .directory => {
                    if (cur.depth + 1 < MAX_SCAN_DEPTH) {
                        try queue.append(alloc, .{
                            .rel_path = child_path,
                            .root_idx = cur.root_idx,
                            .depth = cur.depth + 1,
                        });
                    } else {
                        try violations.append(alloc, .{
                            .path = child_path,
                            .line = 1,
                            .rule = "scan incomplete: directory depth exceeded MAX_SCAN_DEPTH",
                        });
                    }
                },
                .file => {
                    if (out_entries.items.len >= MAX_SCAN_ENTRIES) {
                        scan_truncated = true;
                        break :scan;
                    }
                    const bytes = try dir.readFileAlloc(io, entry.name, alloc, .limited(MAX_FILE_BYTES));
                    defer alloc.free(bytes);
                    const mapped = roots[cur.root_idx].mapped;
                    const target = if (mapped) mapPathToTarget(child_path) else try directRunner(alloc, repo, io, child_path);
                    const counts = countLines(child_path, bytes);
                    try out_entries.append(alloc, .{
                        .path = child_path,
                        .target = target,
                        .counts = counts,
                    });
                    root_counts[cur.root_idx] += 1;
                    if (mapped and target == null) {
                        try violations.append(alloc, .{
                            .path = child_path,
                            .line = 1,
                            .rule = "unmapped file: register this file in src/repo_audit.zig mapPathToTarget",
                        });
                    }
                    try checkSourceBoundaries(alloc, child_path, bytes, violations);
                },
                else => {
                    try violations.append(alloc, .{
                        .path = child_path,
                        .line = 1,
                        .rule = "unsupported entry kind (symlink or special file) in audited tree",
                    });
                },
            }
        }
    }

    for (roots, 0..) |root, idx| {
        if (root_counts[idx] == 0) {
            try violations.append(alloc, .{
                .path = root.path,
                .line = 1,
                .rule = "required audit root directory yielded zero files",
            });
        }
    }

    if (scan_truncated) {
        try violations.append(alloc, .{
            .path = "src/repo_audit.zig",
            .line = 1,
            .rule = "scan incomplete: file count exceeded MAX_SCAN_ENTRIES",
        });
    }

    std.mem.sort(FileEntry, out_entries.items, {}, struct {
        fn lessThan(_: void, a: FileEntry, b: FileEntry) bool {
            return std.mem.order(u8, a.path, b.path) == .lt;
        }
    }.lessThan);
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const io = init.io;

    var mode_map = true;
    var mode_boundaries = false;

    var args_it = try init.minimal.args.iterateAllocator(alloc);
    _ = args_it.next();
    while (args_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--mode=map")) {
            mode_map = true;
            mode_boundaries = false;
        } else if (std.mem.eql(u8, arg, "--mode=boundaries")) {
            mode_map = false;
            mode_boundaries = true;
        }
    }

    var entries: std.ArrayList(FileEntry) = .empty;
    var violations: std.ArrayList(BoundaryViolation) = .empty;
    var top_files: std.ArrayList([]const u8) = .empty;
    var repo = try Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
    defer repo.close(io);
    try collectTopLevel(alloc, io, repo, &audited_roots, &top_files, &violations);
    try collectFiles(alloc, io, repo, &audited_roots, &entries, &violations);
    const allowed = try checkAllowList(alloc, io, repo, entries.items, top_files.items, &violations);

    var stdout_buf: [8192]u8 = undefined;
    var stdout_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buf);
    const out = &stdout_writer.interface;

    if (mode_map) {
        try out.print("FILE                                         | NON-TEST | TEST | TARGET\n", .{});
        try out.print("---------------------------------------------+----------+------+-------------------------------------------\n", .{});
        var total_non_test: usize = 0;
        var total_test: usize = 0;
        for (entries.items) |e| {
            total_non_test += e.counts.non_test;
            total_test += e.counts.test_lines;
            try out.print("{s:<44} | {d:>8} | {d:>4} | {s}\n", .{
                e.path,
                e.counts.non_test,
                e.counts.test_lines,
                e.target orelse "no direct runner",
            });
        }
        try out.print("---------------------------------------------+----------+------+-------------------------------------------\n", .{});
        try out.print("TOTAL ({d} files, informational only)         | {d:>8} | {d:>4} |\n", .{
            entries.items.len,
            total_non_test,
            total_test,
        });
        try out.flush();
    }

    if (mode_boundaries) {
        if (violations.items.len > 0) {
            var stderr_buf: [4096]u8 = undefined;
            var stderr_writer: Io.File.Writer = .init(.stderr(), io, &stderr_buf);
            const err_out = &stderr_writer.interface;
            for (violations.items) |v| {
                try err_out.print("BOUNDARY VIOLATION {s}:{d}: {s}\n", .{ v.path, v.line, v.rule });
            }
            try err_out.flush();
            std.process.exit(1);
        }
        try allow.writeSummary(allowed, out);
        try out.print("audit-boundaries: PASS ({d} files checked, 0 violations)\n", .{entries.items.len + top_files.items.len});
        try out.flush();
    }
}

test "a planted repository reports every scan boundary" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const roots = [_]Root{ .{ .path = "src", .mapped = true }, .{ .path = "tests" } };
    for ([_][]const u8{ "src", "tests/.zig-cache", "surprise" }) |dir| try tmp.dir.createDirPath(io, dir);
    for ([_][2][]const u8{
        .{ "build.zig", "const probe = \"tests/probe.c\";" },
        .{ "src/kernel.zig", "const a = 1;" },
        .{ "tests/probe.c", "int probe;" },
        .{ "tests/stray.py", "print()" },
        .{ "tests/stray.mjs", "1" },
        .{ "tests/.zig-cache/skipped.py", "print()" },
        .{ "root.js", "1" },
        .{ allow.list_path, ".{ .entries = .{ .{ .path = \"tests/probe.c\", .reason = \"C ABI probe\" }, .{ .path = \"tests/removed.py\", .category = .legacy_remove, .reason = \"Driver\" } } }" },
    }) |file| try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });

    var entries: std.ArrayList(FileEntry) = .empty;
    var top_files: std.ArrayList([]const u8) = .empty;
    var violations: std.ArrayList(BoundaryViolation) = .empty;
    try collectTopLevel(alloc, io, tmp.dir, &roots, &top_files, &violations);
    try collectFiles(alloc, io, tmp.dir, &roots, &entries, &violations);
    _ = try checkAllowList(alloc, io, tmp.dir, entries.items, top_files.items, &violations);

    try std.testing.expectEqual(4, entries.items.len);
    try std.testing.expectEqualStrings("build.zig", entries.items[1].target.?);
    try std.testing.expect(entries.items[2].target == null);
    const expected = [_][2][]const u8{
        .{ "surprise", "unknown top-level folder: add it to audited_roots in src/repo_audit.zig" },
        .{ "tests/removed.py", allow.rule_stale },
        .{ "root.js", allow.rule_unlisted },
        .{ "tests/stray.mjs", allow.rule_unlisted },
        .{ "tests/stray.py", allow.rule_unlisted },
    };
    try std.testing.expectEqual(expected.len, violations.items.len);
    for (expected, violations.items) |want, got| {
        try std.testing.expectEqualStrings(want[0], got.path);
        try std.testing.expectEqualStrings(want[1], got.rule);
    }
}

test "Python caches hide bytecode only" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for ([_][]const u8{ "src/__pycache__", "src/zig-out" }) |dir| try tmp.dir.createDirPath(io, dir);
    for ([_][]const u8{ "src/kernel.zig", "src/__pycache__/tool.cpython-313.pyc", "src/__pycache__/probe.c", "src/zig-out/skipped.c" }) |path| {
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "" });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = allow.list_path, .data = ".{ .entries = .{} }" });

    const roots = [_]Root{.{ .path = "src", .mapped = true }};
    var entries: std.ArrayList(FileEntry) = .empty;
    var violations: std.ArrayList(BoundaryViolation) = .empty;
    try collectFiles(alloc, io, tmp.dir, &roots, &entries, &violations);
    _ = try checkAllowList(alloc, io, tmp.dir, entries.items, &.{}, &violations);
    try std.testing.expectEqual(2, entries.items.len);
    try std.testing.expectEqual(2, violations.items.len);
    for (violations.items) |violation| try std.testing.expectEqualStrings("src/__pycache__/probe.c", violation.path);
    try std.testing.expect(std.mem.startsWith(u8, violations.items[0].rule, "unmapped file"));
    try std.testing.expectEqualStrings(allow.rule_unlisted, violations.items[1].rule);
}

test "only a file past the scan cap truncates the scan" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for ([_][]const u8{ "src/__pycache__", "src/empty", "src/zig-out" }) |dir| try tmp.dir.createDirPath(io, dir);
    for ([_][]const u8{ "src/kernel.zig", "src/__pycache__/tool.cpython-313.pyc" }) |path| {
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "" });
    }

    const roots = [_]Root{.{ .path = "src", .mapped = true }};
    const seen: FileEntry = .{ .path = "seen", .target = null, .counts = countLines("seen", "") };
    for ([_]usize{ 0, 1 }) |truncations| {
        // The second pass adds one file more than the cap allows.
        if (truncations == 1) try tmp.dir.writeFile(io, .{ .sub_path = "src/empty/root.zig", .data = "" });
        var entries: std.ArrayList(FileEntry) = .empty;
        var violations: std.ArrayList(BoundaryViolation) = .empty;
        try entries.appendNTimes(alloc, seen, MAX_SCAN_ENTRIES - 1);
        try collectFiles(alloc, io, tmp.dir, &roots, &entries, &violations);
        try std.testing.expectEqual(MAX_SCAN_ENTRIES, entries.items.len);
        var found: usize = 0;
        for (violations.items) |violation| {
            if (std.mem.endsWith(u8, violation.rule, "MAX_SCAN_ENTRIES")) found += 1;
        }
        try std.testing.expectEqual(truncations, found);
    }
}

test "runners must name the whole path outside comments" {
    const yaml =
        \\# python tests/commented.py
        \\- name: Don't run # tests/apostrophe.py
        \\- run: python tests/demo_index.py # then tests/trailing.py
        \\- run: sh ./tests/dotted.sh && echo "#1" "tests/quoted.py"
        \\- run: zig build -Dapp=examples/tests/x.zig
        \\    echo "a \" # b"; python3 tests/escaped.py
        \\    echo 'a \' # tests/single.py 'b'
        \\
    ;
    const zig =
        \\// tests/commented.py
        \\const a = b.path("tests/demo_index.py"); // tests/trailing.py
        \\const c = .{ "./tests/dotted.sh", "https://example.com", "tests/quoted.py" };
        \\const d = "examples/tests/x.zig";
        \\const e = @import("tests/single.py");
        \\const f = @embedFile("tests/escaped.py");
        \\
    ;
    for ([_]struct { []const u8, [:0]const u8 }{ .{ "ci.yml", yaml }, .{ "build.zig", zig } }) |runner| {
        for ([_][]const u8{ "tests/demo_index.py", "tests/dotted.sh", "tests/quoted.py", "tests/escaped.py", "examples/tests/x.zig" }) |path| {
            try std.testing.expect(runnerMentions(runner[0], runner[1], path));
        }
        for ([_][]const u8{ "tests/demo_index.p", "tests/x.zig", "ests/demo_index.py", "tests/commented.py", "tests/trailing.py", "tests/apostrophe.py", "tests/single.py" }) |path| {
            try std.testing.expect(!runnerMentions(runner[0], runner[1], path));
        }
    }
}

test "top-level generated names are skipped for directories only" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "zig-out");
    try tmp.dir.writeFile(io, .{ .sub_path = "zig-pkg", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".git", .data = "gitdir: elsewhere" });
    try tmp.dir.writeFile(io, .{ .sub_path = allow.list_path, .data = ".{ .entries = .{} }" });

    var top_files: std.ArrayList([]const u8) = .empty;
    var violations: std.ArrayList(BoundaryViolation) = .empty;
    try collectTopLevel(alloc, io, tmp.dir, &.{}, &top_files, &violations);
    _ = try checkAllowList(alloc, io, tmp.dir, &.{}, top_files.items, &violations);
    try std.testing.expectEqual(2, top_files.items.len);
    try std.testing.expectEqual(1, violations.items.len);
    try std.testing.expectEqualStrings("zig-pkg", violations.items[0].path);
    try std.testing.expectEqualStrings(allow.rule_unlisted, violations.items[0].rule);
}

test "countLines splits Zig non-test and test blocks accurately" {
    const sample =
        \\const std = @import("std");
        \\pub fn add(a: u32, b: u32) u32 {
        \\    return a + b;
        \\}
        \\test "adds numbers" {
        \\    const brace_in_str = "}";
        \\    _ = brace_in_str;
        \\    try std.testing.expectEqual(@as(u32, 3), add(1, 2));
        \\}
        \\
    ;
    const counts = countLines("src/example.zig", sample);
    try std.testing.expectEqual(@as(usize, 4), counts.non_test);
    try std.testing.expectEqual(@as(usize, 5), counts.test_lines);
}

test "countLines handles single-line empty test blocks" {
    const sample =
        \\pub fn a() void {}
        \\test "empty" {}
        \\pub fn b() void {}
        \\
    ;
    const counts = countLines("src/example.zig", sample);
    try std.testing.expectEqual(@as(usize, 2), counts.non_test);
    try std.testing.expectEqual(@as(usize, 1), counts.test_lines);
}

test "checkSourceBoundaries flags forbidden OS, transport, and extern linkage outside boundary files" {
    const alloc = std.testing.allocator;
    var violations: std.ArrayList(BoundaryViolation) = .empty;
    defer violations.deinit(alloc);

    const bad =
        \\const core_io = @import("core_io");
        \\// std.posix in comment is ignored
        \\pub const Wire = extern struct { id: u32 };
        \\extern "c" fn sneaky() void;
        \\extern threadlocal var tls_sym: i32;
        \\const Hidden = struct {
        \\    extern "c" fn hiddenExit(code: i32) noreturn;
        \\    test "container-nested test extern is allowed" {
        \\        extern "kernel32" fn CloseHandle(?*anyopaque) i32;
        \\        _ = CloseHandle;
        \\    }
        \\};
        \\pub fn genericLeak(comptime T: type) void {
        \\    _ = T;
        \\    _ = std.heap.page_allocator;
        \\    _ = @import("std").heap.page_allocator;
        \\}
        \\pub fn leak() void {
        \\    _ = std.posix.AF.INET;
        \\    _ = @import("std").process;
        \\    _ = @extern(*const fn () callconv(.c) void, .{ .name = "exit" });
        \\}
        \\
    ;
    try checkSourceBoundaries(alloc, "src/layout.zig", bad, &violations);
    try std.testing.expectEqual(@as(usize, 9), violations.items.len);

    var ok_violations: std.ArrayList(BoundaryViolation) = .empty;
    defer ok_violations.deinit(alloc);
    try checkSourceBoundaries(alloc, "src/etch_server.zig", bad, &ok_violations);
    try std.testing.expectEqual(@as(usize, 0), ok_violations.items.len);

    const consumer = "const core_io = @import(\"core_io\");";
    try checkSourceBoundaries(alloc, "examples/burin_sluice_smoke/src/main.zig", consumer, &ok_violations);
    try std.testing.expectEqual(@as(usize, 0), ok_violations.items.len);
    try checkSourceBoundaries(alloc, "examples/other.zig", consumer, &ok_violations);
    try std.testing.expectEqual(@as(usize, 1), ok_violations.items.len);
}

test "checkSourceBoundaries ignores multiline strings and catches spaced member access" {
    const alloc = std.testing.allocator;
    var violations: std.ArrayList(BoundaryViolation) = .empty;
    defer violations.deinit(alloc);

    const safe_multiline =
        \\pub const doc =
        \\    \\unmatched " quote inside multiline string
        \\    \\std.os.linux and @import("core_io") are inert here
        \\;
        \\
    ;
    try checkSourceBoundaries(alloc, "src/kernel.zig", safe_multiline, &violations);
    try std.testing.expectEqual(@as(usize, 0), violations.items.len);

    const spaced_bad =
        \\const io_mod = @import(
        \\    "core_io"
        \\);
        \\pub fn leak() void { _ = std . posix.AF.INET; }
        \\
    ;
    try checkSourceBoundaries(alloc, "src/layout.zig", spaced_bad, &violations);
    try std.testing.expectEqual(@as(usize, 2), violations.items.len);
}

test "Etch preview imports stay in the Wasm host bridge" {
    const alloc = std.testing.allocator;
    var violations: std.ArrayList(BoundaryViolation) = .empty;
    defer violations.deinit(alloc);
    const source = "extern \"host\" fn present(id: u32, index: u32) void;";
    try checkSourceBoundaries(alloc, "src/etch_preview_wasm.zig", source, &violations);
    try std.testing.expectEqual(0, violations.items.len);
    try checkSourceBoundaries(alloc, "src/etch_html.zig", source, &violations);
    try std.testing.expectEqual(1, violations.items.len);
    try std.testing.expect(!isOsBoundaryFile("src/etch_preview_wasm.zig"));
    try std.testing.expect(!isSluiceBoundaryFile("src/etch_preview_wasm.zig"));
    try std.testing.expectEqualStrings("zig build test-etch", mapPathToTarget("src/etch_html.zig").?);
    for ([_][]const u8{ "src/etch_preview.js", "src/etch_preview.css", "src/etch_preview.zig", "src/etch_preview_wasm.zig" }) |path|
        try std.testing.expectEqualStrings("zig build test-etch etch-preview", mapPathToTarget(path).?);
}

test "core Burin and burin_mesh cannot import each other" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { path: []const u8, import: []const u8, violations: usize }{
        .{ .path = "src/root.zig", .import = "burin_mesh", .violations = 1 },
        .{ .path = "src/root.zig", .import = "mesh/root.zig", .violations = 1 },
        .{ .path = "src/root.zig", .import = "m\\x65sh/root.zig", .violations = 1 },
        .{ .path = "src/root.zig", .import = "burin\\u{5f}mesh", .violations = 1 },
        .{ .path = "src/gpu.zig", .import = "./mesh/../mesh/packet.zig", .violations = 1 },
        .{ .path = "src/root.zig", .import = "gpu.zig", .violations = 0 },
        .{ .path = "src/mesh/root.zig", .import = "burin", .violations = 1 },
        .{ .path = "src/mesh/draw.zig", .import = "../instance.zig", .violations = 1 },
        .{ .path = "src/mesh/draw.zig", .import = "std", .violations = 0 },
        .{ .path = "src/mesh/draw.zig", .import = "packet.zig", .violations = 0 },
        .{ .path = "tests/mesh_core.zig", .import = "burin_mesh", .violations = 0 },
    };
    for (cases) |case| {
        const source = try std.fmt.allocPrint(alloc, "const x = @import(\"{s}\");", .{case.import});
        defer alloc.free(source);
        var violations: std.ArrayList(BoundaryViolation) = .empty;
        defer violations.deinit(alloc);
        try checkSourceBoundaries(alloc, case.path, source, &violations);
        try std.testing.expectEqual(case.violations, violations.items.len);
    }
}

test "mapPathToTarget covers Zig, hosts, shaders, and blueprints accurately" {
    try std.testing.expectEqualStrings("zig build test-mesh", mapPathToTarget("src/mesh/packet.zig").?);
    try std.testing.expectEqualStrings("zig build mesh-parity", mapPathToTarget("hosts/web/burin_mesh.mjs").?);
    try std.testing.expectEqualStrings("zig build mesh-shaders", mapPathToTarget("shaders/mesh/mesh.hlsl").?);
    try std.testing.expectEqualStrings("zig build test-etch", mapPathToTarget("src/etch.zig").?);
    try std.testing.expectEqualStrings("zig build test-wasm", mapPathToTarget("src/apps_classic.zig").?);
    try std.testing.expectEqualStrings("zig build bench", mapPathToTarget("src/bench.zig").?);
    try std.testing.expectEqualStrings("zig build test-web-app", mapPathToTarget("src/web_app.zig").?);
    try std.testing.expectEqualStrings("zig build test-web", mapPathToTarget("hosts/web/burin_app.mjs").?);
    try std.testing.expectEqualStrings("zig build navigation", mapPathToTarget("src/navigation.js").?);
    try std.testing.expectEqualStrings("zig build test-browser-audio -Dbrowser=true", mapPathToTarget("src/audio.js").?);
    try std.testing.expectEqualStrings("zig build test-browser-surface", mapPathToTarget("src/surface.js").?);
    try std.testing.expectEqualStrings("zig build test-browser-surface", mapPathToTarget("src/surface.css").?);
    try std.testing.expectEqualStrings("zig build test-web", mapPathToTarget("hosts/web/burin_dom.mjs").?);
    try std.testing.expectEqualStrings("zig build shader-parity", mapPathToTarget("shaders/uber.wgsl").?);
    try std.testing.expectEqualStrings("zig build test-blueprints", mapPathToTarget("blueprints/all_tests.zig").?);
    try std.testing.expectEqualStrings("ci: macos-objc + ios-simulator-objc", mapPathToTarget("hosts/apple_component_fonts.h").?);
    try std.testing.expectEqualStrings("ci: macos-objc + ios-simulator-objc", mapPathToTarget("hosts/apple_component_snapshot.h").?);
    try std.testing.expectEqualStrings("zig build audit (ios-fb-test)", mapPathToTarget("hosts/ios/burin_ios_fb_test.c").?);
    try std.testing.expectEqualStrings("ci: ios-simulator-objc", mapPathToTarget("hosts/ios/burin_ios.m").?);
    try std.testing.expectEqualStrings("ci: macos-objc", mapPathToTarget("hosts/macos/burin_macos.m").?);
    try std.testing.expectEqualStrings("zig build audit (linux-wayland-c11 + linux-sep-tu)", mapPathToTarget("hosts/linux/burin_wayland.c").?);
    try std.testing.expectEqualStrings(
        "zig build test-linux-wayland-image + test-win32-image + ci: macos-objc",
        mapPathToTarget("hosts/burin_desktop_image_atlas.h").?,
    );
    try std.testing.expectEqualStrings("zig build test-linux-wayland-image", mapPathToTarget("hosts/linux/burin_wayland_image_test.c").?);
    try std.testing.expectEqualStrings("zig build test-win32-image", mapPathToTarget("hosts/windows/burin_win32_image_test.c").?);
    try std.testing.expectEqualStrings("ci: win32-components", mapPathToTarget("hosts/windows/burin_disclosure.h").?);
    try std.testing.expectEqualStrings("ci: macos-objc", mapPathToTarget("hosts/macos/burin_macos_image_test.m").?);
    try std.testing.expect(mapPathToTarget("src/unregistered_new_file.zig") == null);
}

test "desktop component adapters map to the checks that compile them" {
    try std.testing.expectEqualStrings("ci: gtk-components", mapPathToTarget("hosts/linux/burin_components_gtk.c").?);
    try std.testing.expectEqualStrings("ci: gtk-components", mapPathToTarget("hosts/linux/burin_gtk_fonts.h").?);
    try std.testing.expectEqualStrings("ci: win32-components", mapPathToTarget("hosts/windows/burin_components.c").?);
    try std.testing.expectEqualStrings("ci: win32-components", mapPathToTarget("hosts/windows/burin_windows_fonts.h").?);
    try std.testing.expectEqualStrings("zig build audit (win32-c11)", mapPathToTarget("hosts/windows/burin_win32.c").?);
    try std.testing.expectEqualStrings("zig build test-linux-tray", mapPathToTarget("hosts/linux/burin_linux_tray_test.c").?);
    try std.testing.expect(mapPathToTarget("hosts/linux/burin_new_adapter.c") == null);
    try std.testing.expect(mapPathToTarget("hosts/windows/burin_new_adapter.c") == null);
}
