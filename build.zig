const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const is_freestanding = target.result.os.tag == .freestanding or target.result.cpu.arch.isWasm();
    const enable_sluice = b.option(
        bool,
        "sluice",
        "Enable Sluice transport/server integration (default: true on native targets, false on wasm/freestanding; pass -Dsluice=false or -Dtarget=wasm32-freestanding for standalone web builds)",
    ) orelse !is_freestanding;

    const build_options = b.addOptions();
    build_options.addOption(bool, "enable_sluice", enable_sluice);

    const mod = b.addModule("burin", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
    });
    mod.addOptions("burin_build_options", build_options);

    if (enable_sluice) {
        if (b.lazyDependency("sluice", .{
            .target = target,
            .optimize = optimize,
            .profile = .core,
        })) |sluice_dep| {
            mod.addImport("core_io", sluice_dep.module("core_io"));
            mod.addImport("realtime", sluice_dep.module("realtime"));
        }
    }

    // Optional 3D packets. Never add this import to `mod`: core Burin stays 2D.
    const mesh = b.addModule("burin_mesh", .{
        .root_source_file = b.path("src/mesh/root.zig"),
        .target = target,
    });

    const web_files = b.addNamedWriteFiles("burin-web");
    _ = web_files.addCopyFile(b.path("hosts/web/burin_dom.mjs"), "burin_dom.mjs");
    _ = web_files.addCopyFile(b.path("hosts/web/burin_dom.d.mts"), "burin_dom.d.mts");
    _ = web_files.addCopyFile(b.path("hosts/web/burin_app.mjs"), "burin_app.mjs");
    _ = web_files.addCopyFile(b.path("hosts/web/burin_app.d.mts"), "burin_app.d.mts");
    _ = web_files.addCopyFile(b.path("hosts/web/burin_mesh.mjs"), "burin_mesh.mjs");
    _ = web_files.addCopyFile(b.path("hosts/web/etch_v2_bridge.mjs"), "etch_v2_bridge.mjs");
    _ = web_files.addCopyFile(b.path("hosts/web/etch_v2_bridge.d.mts"), "etch_v2_bridge.d.mts");

    inline for (.{ "replacement.mjs", "replacement.d.mts", "etch_replacement.mjs", "etch_replacement.d.mts" }) |file| {
        _ = web_files.addCopyFile(b.path("hosts/web/" ++ file), file);
    }

    const header_files = b.addNamedWriteFiles("burin-headers");
    _ = header_files.addCopyFile(b.path("include/burin_components.h"), "burin_components.h");
    _ = header_files.addCopyFile(b.path("include/burin.h"), "burin.h");
    _ = header_files.addCopyFile(b.path("include/burin_instance.h"), "burin_instance.h");

    const install_web_mjs = b.addInstallFileWithDir(
        b.path("hosts/web/burin_dom.mjs"),
        .{ .custom = "web" },
        "burin_dom.mjs",
    );
    const install_web_dmts = b.addInstallFileWithDir(
        b.path("hosts/web/burin_dom.d.mts"),
        .{ .custom = "web" },
        "burin_dom.d.mts",
    );
    // The app host imports burin_dom.mjs, so the two always install together.
    inline for (.{ "burin_app.mjs", "burin_app.d.mts" }) |file| {
        install_web_mjs.step.dependOn(&b.addInstallFileWithDir(b.path("hosts/web/" ++ file), .{ .custom = "web" }, file).step);
    }
    b.getInstallStep().dependOn(&install_web_mjs.step);
    b.getInstallStep().dependOn(&install_web_dmts.step);

    const web_host_step = b.step(
        "web-host",
        "Install the browser hosts and their types to zig-out/web/ (pass -Dtarget=wasm32-freestanding or -Dsluice=false to skip Sluice fetch)",
    );
    web_host_step.dependOn(&install_web_mjs.step);
    web_host_step.dependOn(&install_web_dmts.step);
    inline for (.{ "etch_v2_bridge.mjs", "etch_v2_bridge.d.mts" }) |file| {
        const bridge = b.addInstallFileWithDir(b.path("hosts/web/" ++ file), .{ .custom = "web" }, file);
        web_host_step.dependOn(&bridge.step);
    }

    const lib = addCAbiLibrary(b, "burin", target, optimize);
    lib.installHeader(b.path("include/burin.h"), "burin.h");
    lib.installHeader(b.path("include/burin_instance.h"), "burin_instance.h");
    b.installArtifact(lib);
    const lib_step = b.step("lib", "Build only the C-ABI static library (libburin.a) for native or mobile cross-compilation");
    lib_step.dependOn(&b.addInstallArtifact(lib, .{}).step);

    const exe = b.addExecutable(.{
        .name = "burin-demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "burin", .module = mod },
            },
        }),
    });
    b.installArtifact(exe);

    const showcase = b.addExecutable(.{
        .name = "burin-showcase",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/showcase.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "burin", .module = mod },
            },
        }),
    });
    b.installArtifact(showcase);

    const desktop_idioms = b.addExecutable(.{
        .name = "burin-desktop-idioms",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/desktop_idioms_demo.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "burin", .module = mod },
            },
        }),
    });
    b.installArtifact(desktop_idioms);

    const console = b.addExecutable(.{
        .name = "burin-console",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/telemetry_console.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "burin", .module = mod },
            },
        }),
    });
    b.installArtifact(console);

    const deck = b.addExecutable(.{
        .name = "burin-deck",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/command_deck.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "burin", .module = mod },
            },
        }),
    });
    b.installArtifact(deck);

    const graph = b.addExecutable(.{
        .name = "burin-graph",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/node_graph_studio.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "burin", .module = mod },
            },
        }),
    });
    b.installArtifact(graph);

    const dock_exe = b.addExecutable(.{
        .name = "burin-dock",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/dock_particle_studio.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "burin", .module = mod },
            },
        }),
    });
    b.installArtifact(dock_exe);

    const grid_exe = b.addExecutable(.{
        .name = "burin-grid",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/datagrid_toast_studio.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "burin", .module = mod },
            },
        }),
    });
    b.installArtifact(grid_exe);

    const flame_exe = b.addExecutable(.{
        .name = "burin-flame",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/flamegraph_popover_studio.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "burin", .module = mod },
            },
        }),
    });
    b.installArtifact(flame_exe);

    const diff_exe = b.addExecutable(.{
        .name = "burin-diff",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/diff_minimap_studio.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "burin", .module = mod },
            },
        }),
    });
    b.installArtifact(diff_exe);

    const synth_exe = b.addExecutable(.{
        .name = "burin-synth",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/synth_cockpit.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "burin", .module = mod }},
        }),
    });
    b.installArtifact(synth_exe);

    const orbital_exe = b.addExecutable(.{
        .name = "burin-orbital",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/orbital_mission.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "burin", .module = mod }},
        }),
    });
    b.installArtifact(orbital_exe);

    const cosmic_exe = b.addExecutable(.{
        .name = "burin-spring-net",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/spring_net_57k.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "burin", .module = mod }},
        }),
    });
    b.installArtifact(cosmic_exe);

    const physics_exe = b.addExecutable(.{
        .name = "burin-physics",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/fluid_physics_lab.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "burin", .module = mod }},
        }),
    });
    b.installArtifact(physics_exe);

    const font_exe = b.addExecutable(.{
        .name = "burin-font",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/vector_font_drag_studio.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "burin", .module = mod },
            },
        }),
    });
    b.installArtifact(font_exe);

    const replay = b.addExecutable(.{
        .name = "burin-replay",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/recorder_replay.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "burin", .module = mod },
            },
        }),
    });
    b.installArtifact(replay);

    const etch_demo = b.addExecutable(.{
        .name = "burin-etch",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/etch_compositor_demo.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "burin", .module = mod },
            },
        }),
    });
    b.installArtifact(etch_demo);

    const ssr_demo = b.addExecutable(.{
        .name = "burin-ssr-demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/etch_ssr_demo.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "burin", .module = mod },
            },
        }),
    });
    b.installArtifact(ssr_demo);

    const shader_parity_exe = b.addExecutable(.{
        .name = "burin-shader-parity",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/shader_parity_demo.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "burin", .module = mod },
            },
        }),
    });
    b.installArtifact(shader_parity_exe);

    const bench = b.addExecutable(.{
        .name = "burin-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bench.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "burin", .module = mod },
            },
        }),
    });
    b.installArtifact(bench);

    const mobile_demo = b.addExecutable(.{
        .name = "burin-mobile-demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/mobile_abi_demo.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "burin", .module = mod },
            },
        }),
    });
    b.installArtifact(mobile_demo);

    const glass_scroll_demo = b.addExecutable(.{
        .name = "burin-glass-scroll-demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/glass_scroll_demo.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "burin", .module = mod },
            },
        }),
    });
    b.installArtifact(glass_scroll_demo);

    const store_studio_demo = b.addExecutable(.{
        .name = "burin-store-studio-demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/store_studio_demo.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "burin", .module = mod },
            },
        }),
    });
    b.installArtifact(store_studio_demo);

    const shard_burst_demo = b.addExecutable(.{
        .name = "burin-shard-burst-demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/shard_burst_demo.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "burin", .module = mod },
            },
        }),
    });
    b.installArtifact(shard_burst_demo);

    const audio_cockpit_demo = b.addExecutable(.{
        .name = "burin-audio-cockpit-demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/audio_cockpit_demo.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "burin", .module = mod },
            },
        }),
    });
    b.installArtifact(audio_cockpit_demo);

    const refraction_postfx_demo = b.addExecutable(.{
        .name = "burin-refraction-postfx-demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/refraction_postfx_demo.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "burin", .module = mod },
            },
        }),
    });
    b.installArtifact(refraction_postfx_demo);

    const floating_dock_demo = b.addExecutable(.{
        .name = "burin-floating-dock-demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/floating_dock_demo.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "burin", .module = mod },
            },
        }),
    });
    b.installArtifact(floating_dock_demo);

    const mosaic_camera_demo = b.addExecutable(.{
        .name = "burin-mosaic-camera-demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/mosaic_camera_demo.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "burin", .module = mod },
            },
        }),
    });
    b.installArtifact(mosaic_camera_demo);

    // Freestanding WebAssembly module for browser hosts (ReleaseFast + SIMD128).
    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
        .cpu_features_add = std.Target.wasm.featureSet(&.{.simd128}),
    });
    const wasm = b.addExecutable(.{
        .name = "burin",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wasm_api.zig"),
            .target = wasm_target,
            .optimize = .ReleaseFast,
            .strip = true,
        }),
    });
    wasm.entry = .disabled;
    wasm.rdynamic = true;
    const install_wasm = b.addInstallArtifact(wasm, .{});
    const wasm_step = b.step(
        "wasm",
        "Build freestanding wasm32 module (zig-out/bin/burin.wasm; pass -Dtarget=wasm32-freestanding or -Dsluice=false to skip Sluice fetch)",
    );
    wasm_step.dependOn(&install_wasm.step);
    wasm_step.dependOn(&install_web_mjs.step);
    wasm_step.dependOn(&install_web_dmts.step);

    // Isolated policy per mounted region. Keep ordinary static HTML independent.
    const replacement = b.addExecutable(.{
        .name = "replacement",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/replacement_wasm.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }),
            .optimize = .ReleaseSmall,
        }),
    });
    replacement.entry = .disabled;
    replacement.rdynamic = true;
    _ = web_files.addCopyFile(replacement.getEmittedBin(), "replacement.wasm");
    const replacement_step = b.step("replacement", "Build the isolated Wasm replacement host and policy");
    replacement_step.dependOn(&b.addInstallFileWithDir(replacement.getEmittedBin(), .{ .custom = "web" }, "replacement.wasm").step);
    inline for (.{ "etch_v2_bridge.mjs", "etch_v2_bridge.d.mts" }) |file| {
        replacement_step.dependOn(&b.addInstallFileWithDir(b.path("hosts/web/" ++ file), .{ .custom = "web" }, file).step);
    }
    inline for (.{ "replacement.mjs", "replacement.d.mts", "etch_replacement.mjs", "etch_replacement.d.mts" }) |file| {
        replacement_step.dependOn(&b.addInstallFileWithDir(b.path("hosts/web/" ++ file), .{ .custom = "web" }, file).step);
    }
    web_host_step.dependOn(replacement_step);

    const workloads = b.addExecutable(.{
        .name = "web_workloads",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/web_workloads.zig"),
            .target = wasm_target,
            .optimize = optimize,
            .strip = optimize != .debug,
        }),
    });
    workloads.entry = .disabled;
    workloads.root_module.export_symbol_names = &.{
        "init", "html_ptr", "html_len", "frame", "instances_ptr", "patches_ptr", "patches_len",
    };
    const workloads_step = b.step("web-workloads", "Build standalone web benchmark fixtures");
    workloads_step.dependOn(&b.addInstallArtifact(workloads, .{}).step);

    const wasm_preview = b.addExecutable(.{
        .name = "burin-preview",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wasm_preview_api.zig"),
            .target = wasm_target,
            .optimize = .ReleaseSmall,
            .strip = true,
        }),
    });
    wasm_preview.entry = .disabled;
    wasm_preview.rdynamic = true;
    const install_wasm_preview = b.addInstallArtifact(wasm_preview, .{});
    const wasm_preview_step = b.step(
        "wasm-preview",
        "Build freestanding wasm32 preview module (zig-out/bin/burin-preview.wasm)",
    );
    wasm_preview_step.dependOn(&install_wasm_preview.step);

    const native_forms = b.addExecutable(.{
        .name = "burin-native-forms",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/native_forms.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "burin", .module = mod }},
        }),
    });
    b.step("native-forms", "Serve the native HTML POST demo on loopback").dependOn(&b.addRunArtifact(native_forms).step);
    b.step("check-native-forms", "Compile the native HTML POST demo").dependOn(&native_forms.step);

    // Generate ordinary HTML and compile the very same view code for the browser.
    const navigation_step = b.step("navigation", "Install a static HTML + client Wasm mail demo in zig-out/mail");
    const output = b.option([]const u8, "out-dir", "Component directory under the install prefix") orelse "mail";
    if (output.len == 0 or std.fs.path.isAbsolute(output) or std.mem.find(u8, output, "..") != null or std.mem.findAny(u8, output, ":\\") != null) @panic("Expected an install-relative output directory");
    const mail_dir: std.Build.InstallDir = .{ .custom = output };
    const base = b.option([]const u8, "base-path", "Component site base (/ or ./)") orelse "/";
    const widths = b.option([]const u8, "widths", "Preview widths, comma-separated") orelse "1280,390";
    // test-screens renders an explicitly selected app instead of its sample matrix.
    const component_app = b.option([]const u8, "component-app", "Zig source exporting a ui.App");
    const app_source = b.path(component_app orelse "examples/navigation.zig");
    const views = b.addExecutable(.{ .name = "views", .root_module = componentModule(b, app_source, "src/component_wasm.zig", b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }), .ReleaseSmall) });
    views.entry = .disabled;
    views.rdynamic = true;
    views.stack_size = 512 * 1024;
    const page_gen = b.addExecutable(.{ .name = "mail-pages", .root_module = componentModule(b, app_source, "scripts/component_site.zig", b.graph.host, optimize) });
    const gen = b.addRunArtifact(page_gen);
    const site = gen.addOutputDirectoryArg("site");
    gen.addArg(base);
    gen.addFileArg(views.getEmittedBin());
    navigation_step.dependOn(&b.addInstallDirectory(.{ .source_dir = site, .install_dir = mail_dir, .install_subdir = "" }).step);
    navigation_step.dependOn(&b.addInstallFileWithDir(views.getEmittedBin(), mail_dir, "_burin/views.wasm").step);
    navigation_step.dependOn(&b.addInstallFileWithDir(b.path("src/navigation.js"), mail_dir, "_burin/navigation-v1.js").step);
    // Preview targets consume the exact generated site rather than a possibly stale install tree.
    const portable = b.addRunArtifact(page_gen);
    const portable_site = portable.addOutputDirectoryArg("portable");
    portable.addArg("./");
    portable.addFileArg(views.getEmittedBin());
    const smoke = b.addSystemCommand(&.{"node"});
    smoke.addFileArg(b.path("scripts/verify_views.mjs"));
    smoke.addDirectoryArg(portable_site);
    smoke.addFileArg(views.getEmittedBin());
    b.step("verify-wasm", "Render and compare every static component route in Wasm").dependOn(&smoke.step);
    // Development-only HTML tester. The generated tree is served by a separate loopback host.
    const etch_tester = b.addExecutable(.{ .name = "etch-preview", .root_module = b.createModule(.{
        .root_source_file = b.path("src/etch_preview_wasm.zig"),
        .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }),
        .optimize = .ReleaseSmall,
    }) });
    etch_tester.entry = .disabled;
    etch_tester.rdynamic = true;
    etch_tester.stack_size = 2 * 1024 * 1024;
    const etch_host = b.addExecutable(.{ .name = "etch-preview-gen", .root_module = componentModule(b, app_source, "scripts/etch_preview_gen.zig", b.graph.host, optimize) });
    const etch_gen = b.addRunArtifact(etch_host);
    const etch_site = etch_gen.addOutputDirectoryArg("etch-preview");
    etch_gen.addArtifactArg(etch_tester);
    b.step("etch-preview", "Generate the Etch HTML tester and a script-free -Dcomponent-app in zig-out/etch-preview")
        .dependOn(&b.addInstallDirectory(.{ .source_dir = etch_site, .install_dir = .{ .custom = "etch-preview" }, .install_subdir = "" }).step);
    const etch_serve = b.addRunArtifact(etch_host);
    etch_serve.stdio = .inherit;
    etch_serve.addArg("--serve");
    etch_serve.addDirectoryArg(etch_site);
    etch_serve.addArg(b.fmt("{d}", .{b.option(u16, "etch-port", "Loopback preview port (0 selects a free port)") orelse 8080}));
    b.step("etch-preview-serve", "Serve the Etch HTML tester on loopback").dependOn(&etch_serve.step);
    // A plain build never fetches the harness, and neither does a package that depends on this one.
    const loupe = if (b.option(bool, "browser", "Fetch the Chromium harness that test-browser and preview-screenshots need (default: false)") orelse false)
        b.lazyDependency("loupe", .{ .target = b.graph.host, .optimize = optimize })
    else
        null;
    addBrowserSteps(b, loupe, etch_tester, optimize);
    const preview_dir: std.Build.InstallDir = .{ .custom = "preview" };
    const preview_files = b.addWriteFiles();
    _ = preview_files.addCopyDirectory(portable_site, "", .{});
    _ = preview_files.addCopyFile(views.getEmittedBin(), "_burin/views.wasm");
    _ = preview_files.addCopyFile(b.path("src/navigation.js"), "_burin/navigation-v1.js");
    b.step("preview-bundle", "Package a relocatable HTML/Wasm component site")
        .dependOn(&b.addInstallFileWithDir(previewArchive(b, preview_files.getDirectory(), app_source, optimize), preview_dir, "preview.zip").step);
    const screenshots_step = b.step("preview-screenshots", "Capture all routes at -Dwidths using Chromium (needs -Dbrowser=true)");
    if (loupe) |harness| {
        const screens = previewScreenshots(b, harness, preview_files.getDirectory(), widths, optimize);
        screenshots_step.dependOn(&b.addInstallDirectory(.{ .source_dir = screens, .install_dir = preview_dir, .install_subdir = "screenshots" }).step);
    } else screenshots_step.dependOn(&b.addFail(needs_browser).step);
    const native_components = b.addLibrary(.{ .name = "burin-components", .linkage = .static, .root_module = componentModule(b, app_source, "src/component_abi.zig", target, optimize) });
    native_components.root_module.pic = true;
    native_components.bundle_compiler_rt = true;
    native_components.installHeader(b.path("include/burin_components.h"), "burin_components.h");
    b.step("components", "Install the native Zig component library").dependOn(&b.addInstallArtifact(native_components, .{}).step);
    const tests_ui = b.step("test-components", "Exercise cross-platform component rendering and input");
    for ([_]*std.Build.Module{
        b.createModule(.{ .root_source_file = b.path("src/components.zig"), .target = b.graph.host, .optimize = optimize }),
        componentModule(b, b.path("examples/navigation.zig"), "src/component_abi.zig", b.graph.host, optimize),
        componentModule(b, b.path("examples/navigation.zig"), "src/component_wasm.zig", b.graph.host, optimize),
        componentModule(b, b.path("examples/tasks.zig"), "tests/task_session.zig", b.graph.host, optimize),
        componentModule(b, b.path("examples/tasks.zig"), "tests/components_session_draw.zig", b.graph.host, optimize),
        componentModule(b, b.path("examples/tasks.zig"), "tests/components_session_etch.zig", b.graph.host, optimize),
        componentModule(b, b.path("examples/tasks.zig"), "tests/filtered_rows.zig", b.graph.host, optimize),
        componentModule(b, b.path("tests/components_empty_select.zig"), "tests/empty_select.zig", b.graph.host, optimize),
    }) |m| {
        tests_ui.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = m })).step);
    }

    const html_preview_gen = b.addExecutable(.{
        .name = "burin-html-preview-gen",
        .root_module = b.createModule(.{
            .root_source_file = b.path("scripts/html_preview_gen.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseFast,
        }),
    });
    const run_html_preview_gen = b.addRunArtifact(html_preview_gen);
    run_html_preview_gen.addArg("--wasm");
    run_html_preview_gen.addArtifactArg(wasm_preview);
    run_html_preview_gen.addArg("--out");
    const generated_preview_html = run_html_preview_gen.addOutputFileArg("burin-preview.html");
    const install_html_preview = b.addInstallFileWithDir(
        generated_preview_html,
        .{ .custom = "web" },
        "burin-preview.html",
    );
    const html_preview_step = b.step(
        "html-preview",
        "Build self-contained single-file interactive HTML/WASM preview (zig-out/web/burin-preview.html)",
    );
    html_preview_step.dependOn(&install_html_preview.step);

    const studies = b.addExecutable(.{
        .name = "burin-site-studies",
        .root_module = b.createModule(.{
            .root_source_file = b.path("scripts/site_studies.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    studies.root_module.addImport("pages", b.createModule(.{
        .root_source_file = b.path("src/study_pages.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    }));
    const generate_studies = b.addRunArtifact(studies);
    const study_step = b.step("site-studies", "Generate script-free HTML site studies in zig-out/web/studies");
    for ([_][]const u8{ "earth.html", "stripe.html", "grid.html", "index.html" }) |name| {
        const page = generate_studies.addOutputFileArg(name);
        const install_page = b.addInstallFileWithDir(page, .{ .custom = "web/studies" }, name);
        study_step.dependOn(&install_page.step);
    }

    const run_step = b.step("run", "Run the headless Burin demo");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const showcase_step = b.step("showcase", "Render all 3 animated Burin visual showcases to demo/");
    const run_showcase = b.addRunArtifact(showcase);
    showcase_step.dependOn(&run_showcase.step);
    run_showcase.step.dependOn(b.getInstallStep());

    const console_step = b.step("console", "Render the animated Telemetry Console showcase to demo/");
    const run_console = b.addRunArtifact(console);
    console_step.dependOn(&run_console.step);
    run_console.step.dependOn(b.getInstallStep());

    const deck_step = b.step("deck", "Render the animated Command Deck showcase to demo/");
    const run_deck = b.addRunArtifact(deck);
    deck_step.dependOn(&run_deck.step);
    run_deck.step.dependOn(b.getInstallStep());

    const graph_step = b.step("graph", "Render the animated Node Graph + Syntax Studio showcase to demo/");
    const run_graph = b.addRunArtifact(graph);
    graph_step.dependOn(&run_graph.step);
    run_graph.step.dependOn(b.getInstallStep());

    const dock_step = b.step("dock", "Render the animated Docking Split-Pane + Particle Studio showcase to demo/");
    const run_dock = b.addRunArtifact(dock_exe);
    dock_step.dependOn(&run_dock.step);
    run_dock.step.dependOn(b.getInstallStep());

    const grid_step = b.step("grid", "Render the animated Sortable DataGrid + Spring Toast Studio showcase to demo/");
    const run_grid = b.addRunArtifact(grid_exe);
    grid_step.dependOn(&run_grid.step);
    run_grid.step.dependOn(b.getInstallStep());

    const flame_step = b.step("flame", "Render the animated Flamegraph Waterfall + Anchor Popover Studio showcase to demo/");
    const run_flame = b.addRunArtifact(flame_exe);
    flame_step.dependOn(&run_flame.step);
    run_flame.step.dependOn(b.getInstallStep());

    const diff_step = b.step("diff", "Render the animated Code Diff LCS + Spatial Minimap Studio showcase to demo/");
    const run_diff = b.addRunArtifact(diff_exe);
    diff_step.dependOn(&run_diff.step);
    run_diff.step.dependOn(b.getInstallStep());

    const synth_step = b.step("synth", "Render Modular Synthesizer + Lissajous Oscilloscope showcase");
    const run_synth = b.addRunArtifact(synth_exe);
    synth_step.dependOn(&run_synth.step);
    run_synth.step.dependOn(b.getInstallStep());

    const orbital_step = b.step("orbital", "Render 3D Orbital Telemetry + Aerospace HUD showcase");
    const run_orbital = b.addRunArtifact(orbital_exe);
    orbital_step.dependOn(&run_orbital.step);
    run_orbital.step.dependOn(b.getInstallStep());

    const cosmic_step = b.step("spring-net", "Render Powers-of-10 Cosmic Cloth Zoom (84 to 1B+ nodes)");
    const run_cosmic = b.addRunArtifact(cosmic_exe);
    cosmic_step.dependOn(&run_cosmic.step);
    run_cosmic.step.dependOn(b.getInstallStep());

    const physics_step = b.step("physics", "Render 2D Spring-Cloth + Gravity Physics Lab showcase");
    const run_physics = b.addRunArtifact(physics_exe);
    physics_step.dependOn(&run_physics.step);
    run_physics.step.dependOn(b.getInstallStep());

    const font_step = b.step("font", "Render the animated TrueType Bezier Font + Drag & Drop Studio showcase to demo/");
    const run_font = b.addRunArtifact(font_exe);
    font_step.dependOn(&run_font.step);
    run_font.step.dependOn(b.getInstallStep());

    const replay_step = b.step("replay", "Record and replay a binary wire stream and verify 0-pixel-diff parity");
    const run_replay = b.addRunArtifact(replay);
    replay_step.dependOn(&run_replay.step);
    run_replay.step.dependOn(b.getInstallStep());

    const etch_v2_demo = b.addExecutable(.{
        .name = "burin-etch-v2-demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/etch_dual_track_demo.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "burin", .module = mod },
            },
        }),
    });
    b.installArtifact(etch_v2_demo);
    const etch_v2_demo_step = b.step("etch-v2-demo", "Run the Etch Dual-Track v2 capability, frame identity, and scrolling acceptance demo");
    const run_etch_v2_demo = b.addRunArtifact(etch_v2_demo);
    etch_v2_demo_step.dependOn(&run_etch_v2_demo.step);

    const etch_windows = b.addExecutable(.{
        .name = "burin-etch-windows",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/etch_windows.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "burin", .module = mod }},
        }),
    });
    b.step("etch-windows", "Run the native Etch frame and input roundtrip").dependOn(&b.addRunArtifact(etch_windows).step);
    b.step("etch-windows-compile", "Compile the native Etch roundtrip for the selected target").dependOn(&etch_windows.step);

    const mobile_demo_step = b.step("mobile-demo", "Run the mobile C-ABI safe-area, keyboard, and deterministic replay demo");
    const run_mobile_demo = b.addRunArtifact(mobile_demo);
    mobile_demo_step.dependOn(&run_mobile_demo.step);

    const screen_module = b.createModule(.{
        .root_source_file = b.path("examples/screen_matrix.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "burin", .module = mod }},
    });
    const screens = b.addExecutable(.{ .name = "burin-screens", .root_module = screen_module });
    const run_screens = b.addRunArtifact(screens);
    run_screens.setCwd(b.path("."));
    run_screens.addPassthruArgs();
    const screen_tests = b.addRunArtifact(b.addTest(.{ .root_module = screen_module }));
    const screen_step = b.step("test-screens", "Check responsive layouts, or -Dcomponent-app screens, and optionally export native-size PNGs (-- --out NEW_DIR)");
    if (component_app) |source| {
        // Only the selected app is drawn. The sample matrix runs without -Dcomponent-app.
        const run_app = b.addRunArtifact(componentScreens(b, b.path(source), source, optimize));
        run_app.setCwd(b.path("."));
        run_app.addPassthruArgs();
        screen_step.dependOn(&run_app.step);
    } else {
        screen_step.dependOn(&screen_tests.step);
        screen_step.dependOn(&run_screens.step);
    }
    // Two different apps through the same tool: a capture must match itself
    // in a fresh process, and must not match another app, route or digest.
    const control_step = b.step("test-screens-control", "Check app screen references with positive and negative controls");
    const control_a = componentScreens(b, b.path("examples/visibility.zig"), "examples/visibility.zig", optimize);
    const control_b = componentScreens(b, b.path("examples/departures.zig"), "examples/departures.zig", optimize);
    control_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = control_a.root_module })).step);
    const capture = b.addRunArtifact(control_a);
    capture.addArgs(&.{ "--profile", "12", "--capture" });
    const captured = capture.addOutputFileArg("visibility.png");
    capture.addCheck(.{ .expect_stderr_match = "capture only, no references" });
    capture.expectExitCode(0);
    for ([_]struct { *std.Build.Step.Compile, []const []const u8, u8, []const u8 }{
        .{ control_a, &.{}, 0, "\"image\":\"match\"" },
        .{ control_b, &.{}, 1, "\"image\":\"mismatch\"" },
        .{ control_a, &.{ "--route", "/missing" }, 1, "has no route /missing" },
        .{ control_a, &.{ "--expect-semantics", "0000000000000000000000000000000000000000000000000000000000000000" }, 1, "\"semantics\":\"mismatch\"" },
    }) |c| {
        const run = b.addRunArtifact(c[0]);
        run.addArgs(&.{ "--profile", "12", "--expect" });
        run.addFileArg(captured);
        run.addArgs(c[1]);
        run.addCheck(.{ .expect_stderr_match = c[3] });
        run.expectExitCode(c[2]);
        control_step.dependOn(&run.step);
    }
    // The reference is read before outputs are claimed, so it cannot be its own capture.
    const alias = b.addRunArtifact(control_a);
    alias.addArgs(&.{ "--profile", "12", "--capture" });
    alias.addFileArg(captured);
    alias.addArg("--expect");
    alias.addFileArg(captured);
    alias.addCheck(.{ .expect_stderr_match = "already exists" });
    alias.expectExitCode(1);
    control_step.dependOn(&alias.step);
    // examples/visibility.zig shows its sidebar from 600 dp, so --width must cross it.
    for ([_][3][]const u8{ .{ "599", "\"width_px\":599,\"height_px\":320,", "\"actions\":3," }, .{ "600", "\"width_px\":600,\"height_px\":320,", "\"actions\":5," } }) |c| {
        const run = b.addRunArtifact(control_a);
        run.addArgs(&.{ "--profile", "12", "--width", c[0] });
        run.addCheck(.{ .expect_stderr_match = c[1] });
        run.addCheck(.{ .expect_stderr_match = c[2] });
        run.expectExitCode(0);
        control_step.dependOn(&run.step);
    }

    const glass_scroll_demo_step = b.step("glass-scroll-demo", "Run the rubber-band scroll, snap projection, and glass header verification demo");
    const run_glass_scroll_demo = b.addRunArtifact(glass_scroll_demo);
    glass_scroll_demo_step.dependOn(&run_glass_scroll_demo.step);

    const store_studio_demo_step = b.step("store-studio-demo", "Run the declarative store screenshot studio (1290x2796 + 1024x500 + raw crop + QA falsification)");
    const run_store_studio_demo = b.addRunArtifact(store_studio_demo);
    run_store_studio_demo.addPassthruArgs();
    store_studio_demo_step.dependOn(&run_store_studio_demo.step);

    const shard_burst_demo_step = b.step("shard-burst-demo", "Run the deterministic Kind.shard polygonal shatter burst demo");
    const run_shard_burst_demo = b.addRunArtifact(shard_burst_demo);
    shard_burst_demo_step.dependOn(&run_shard_burst_demo.step);

    const audio_cockpit_demo_step = b.step("audio-cockpit-demo", "Run the 7-module audio telemetry cockpit demo with Kind.shard spectrum and waterfall");
    const run_audio_cockpit_demo = b.addRunArtifact(audio_cockpit_demo);
    audio_cockpit_demo_step.dependOn(&run_audio_cockpit_demo.step);

    const refraction_postfx_demo_step = b.step("refraction-postfx-demo", "Run the bounded z-order EffectPass refraction and post-FX verification demo");
    const run_refraction_postfx_demo = b.addRunArtifact(refraction_postfx_demo);
    run_refraction_postfx_demo.addPassthruArgs();
    refraction_postfx_demo_step.dependOn(&run_refraction_postfx_demo.step);

    const floating_dock_demo_step = b.step("floating-dock-demo", "Run the squircle floating dock magnification, glass capsule, and tooltip verification demo");
    const run_floating_dock_demo = b.addRunArtifact(floating_dock_demo);
    floating_dock_demo_step.dependOn(&run_floating_dock_demo.step);

    const mosaic_camera_demo_step = b.step("mosaic-camera-demo", "Run the ViewportCamera & GridMorph layout choreography verification demo");
    const run_mosaic_camera_demo = b.addRunArtifact(mosaic_camera_demo);
    mosaic_camera_demo_step.dependOn(&run_mosaic_camera_demo.step);

    const etch_step = b.step("etch", "Run the Etch v1 semantic compositor, remote stream, external surface, and replay demo");
    const run_etch = b.addRunArtifact(etch_demo);
    etch_step.dependOn(&run_etch.step);
    run_etch.step.dependOn(b.getInstallStep());

    const bench_step = b.step("bench", "Run deterministic performance benchmarks");
    const run_bench = b.addRunArtifact(bench);
    bench_step.dependOn(&run_bench.step);
    run_bench.step.dependOn(b.getInstallStep());

    const shader_parity_step = b.step("shader-parity", "Verify single-source shaders and run CPU WGSL pixel parity demo");
    const run_shader_parity = b.addRunArtifact(shader_parity_exe);
    run_shader_parity.setCwd(b.path("."));
    shader_parity_step.dependOn(&run_shader_parity.step);
    run_shader_parity.addPassthruArgs();

    const mod_tests = b.addTest(.{
        .root_module = mod,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });
    const run_exe_tests = b.addRunArtifact(exe_tests);

    const wasm_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wasm_api.zig"),
            .target = target,
        }),
    });
    const run_wasm_tests = b.addRunArtifact(wasm_tests);

    const blueprint_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("blueprints/all_tests.zig"),
            .target = target,
            .imports = &.{
                .{ .name = "burin", .module = mod },
            },
        }),
    });
    const run_blueprint_tests = b.addRunArtifact(blueprint_tests);
    const blueprint_step = b.step("test-blueprints", "Compile and ui_verifier-check all copyable UI blueprints");
    blueprint_step.dependOn(&run_blueprint_tests.step);

    const author_module = b.createModule(.{
        .root_source_file = b.path("examples/authoring/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "burin", .module = mod }},
    });
    const author = b.addExecutable(.{ .name = "burin-author", .root_module = author_module });
    const install_author = b.addInstallArtifact(author, .{});
    b.step("author", "Install the optional Zig authoring CLI").dependOn(&install_author.step);
    const author_tests = b.addTest(.{ .root_module = author_module });
    const run_author_tests = b.addRunArtifact(author_tests);
    const author_check = b.step("test-author", "Check discovery, repairs, contact sheets and benchmark scoring");
    author_check.dependOn(&run_author_tests.step);

    // Compile the copy-out example with exactly the files its instructions list.
    const copies = b.addNamedWriteFiles("author-blueprint-example");
    inline for (.{ "buttons_and_pills.zig", "icons_studio.zig" }) |file| {
        _ = copies.addCopyFile(b.path("blueprints/" ++ file), file);
    }
    const copied_test = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = copies.addCopyFile(b.path("examples/authoring/discover/blueprints.zig"), "example.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "burin", .module = mod }},
    }) });
    author_check.dependOn(&b.addRunArtifact(copied_test).step);

    const image_abi = b.addExecutable(.{
        .name = "burin-image-atlas-abi",
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    image_abi.root_module.addIncludePath(b.path("include"));
    image_abi.root_module.addCSourceFile(.{
        .file = b.path("tests/image_atlas_abi.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" },
    });
    image_abi.root_module.linkLibrary(lib);
    const run_image_abi = b.addRunArtifact(image_abi);

    const win32_c_self_test_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    win32_c_self_test_mod.addIncludePath(b.path("include"));
    win32_c_self_test_mod.addIncludePath(b.path("hosts/windows"));
    win32_c_self_test_mod.addCSourceFile(.{
        .file = b.path("tests/win32_c_api_self_test.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", "-DBURIN_TRAY_HEADLESS", "-DBURIN_WIN32_USE_ZIG_C_API" },
    });
    win32_c_self_test_mod.addCSourceFile(.{
        .file = b.path("hosts/windows/burin_win32_uia.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", "-DBURIN_TRAY_HEADLESS", "-DBURIN_WIN32_USE_ZIG_C_API" },
    });
    const win32_c_self_test = b.addExecutable(.{
        .name = "burin-win32-c-self-test",
        .root_module = win32_c_self_test_mod,
    });
    win32_c_self_test.root_module.linkLibrary(lib);
    const run_win32_c_self_test = b.addRunArtifact(win32_c_self_test);

    const ios_fb_test_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    ios_fb_test_mod.addIncludePath(b.path("include"));
    ios_fb_test_mod.addIncludePath(b.path("hosts/ios"));
    ios_fb_test_mod.addCSourceFile(.{
        .file = b.path("hosts/ios/burin_ios_fb_test.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" },
    });
    const ios_fb_test = b.addExecutable(.{
        .name = "burin-ios-fb-test",
        .root_module = ios_fb_test_mod,
    });
    ios_fb_test.root_module.linkLibrary(lib);
    const run_ios_fb_test = b.addRunArtifact(ios_fb_test);

    const android_host_test_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    android_host_test_mod.addIncludePath(b.path("include"));
    android_host_test_mod.addIncludePath(b.path("hosts/android"));
    android_host_test_mod.addCSourceFile(.{
        .file = b.path("hosts/android/burin_android_host_test.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" },
    });
    const android_host_test = b.addExecutable(.{
        .name = "burin-android-host-test",
        .root_module = android_host_test_mod,
    });
    android_host_test.root_module.linkLibrary(lib);
    const run_android_host_test = b.addRunArtifact(android_host_test);

    const test_mobile_hosts_step = b.step("test-mobile-hosts", "Run native iOS and Android C11 mobile host GPU/TTF contract tests");
    if (!is_freestanding) {
        test_mobile_hosts_step.dependOn(&run_ios_fb_test.step);
        test_mobile_hosts_step.dependOn(&run_android_host_test.step);
    }

    const test_step = b.step("test", "Run all unit, C-ABI, parity, and deterministic simulation tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);
    test_step.dependOn(&run_wasm_tests.step);
    if (!is_freestanding) {
        test_step.dependOn(&run_image_abi.step);
        test_step.dependOn(&run_win32_c_self_test.step);
        test_step.dependOn(&run_ios_fb_test.step);
        test_step.dependOn(&run_android_host_test.step);
    }

    // Pre-push audit step: runs full test suite (including EtchCompositor + EtchPumpServer chaos oracles)
    // and cross-checks the Win32 C11 host shim against include/burin.h with -Wall -Wextra -Werror.
    const win32_target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .windows,
        .abi = .gnu,
    });
    const win32_host_mod = b.createModule(.{
        .target = win32_target,
        .optimize = optimize,
        .link_libc = true,
    });
    win32_host_mod.addIncludePath(b.path("include"));
    win32_host_mod.addCSourceFile(.{
        .file = b.path("hosts/windows/burin_win32.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" },
    });
    const win32_host_check = b.addObject(.{
        .name = "burin-win32-host-audit",
        .root_module = win32_host_mod,
    });

    // Cross-compile check for Linux Wayland C11 host shim targeting x86_64-linux-gnu.
    const linux_target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .linux,
        .abi = .gnu,
    });
    const linux_host_mod = b.createModule(.{
        .target = linux_target,
        .optimize = optimize,
        .link_libc = true,
    });
    linux_host_mod.addIncludePath(b.path("include"));
    linux_host_mod.addIncludePath(b.path("hosts/linux"));
    linux_host_mod.addCSourceFile(.{
        .file = b.path("hosts/linux/burin_wayland.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" },
    });
    const linux_host_check = b.addObject(.{
        .name = "burin-linux-host-audit",
        .root_module = linux_host_mod,
    });

    // Separate-translation-unit Linux compile/archive check (-DBURIN_LINUX_SEPARATE_TUS).
    const linux_sep_tu_mod = b.createModule(.{
        .target = linux_target,
        .optimize = optimize,
        .link_libc = true,
    });
    linux_sep_tu_mod.addIncludePath(b.path("include"));
    linux_sep_tu_mod.addIncludePath(b.path("hosts/linux"));
    linux_sep_tu_mod.addCSourceFiles(.{
        .files = &.{
            "hosts/linux/burin_wayland.c",
            "hosts/linux/burin_linux_tray.c",
        },
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", "-DBURIN_LINUX_SEPARATE_TUS", "-DBURIN_LINUX_HOST_NO_MAIN" },
    });
    const linux_sep_tu_check = b.addLibrary(.{
        .linkage = .static,
        .name = "burin-linux-sep-tu-audit",
        .root_module = linux_sep_tu_mod,
    });

    // Linux tray contract & live D-Bus StatusNotifierItem/DBusMenu integration test/demo.
    const linux_tray_test_mod = b.createModule(.{
        .target = if (target.result.os.tag == .linux and !is_freestanding) target else linux_target,
        .optimize = optimize,
        .link_libc = true,
    });
    linux_tray_test_mod.addIncludePath(b.path("include"));
    linux_tray_test_mod.addIncludePath(b.path("hosts/linux"));
    linux_tray_test_mod.addCSourceFiles(.{
        .files = &.{
            "hosts/linux/burin_linux_tray.c",
            "hosts/linux/burin_linux_tray_test.c",
        },
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" },
    });
    const linux_tray_test_exe = b.addExecutable(.{
        .name = "burin-linux-tray-test",
        .root_module = linux_tray_test_mod,
    });
    const test_linux_tray_step = b.step(
        "test-linux-tray",
        "Run Linux desktop tray contract, watcher-less, and (when session bus is present) live D-Bus SNI tests",
    );
    const test_linux_tray_dbus_step = b.step(
        "test-linux-tray-dbus",
        "Run Linux desktop tray test under dbus-run-session with a live StatusNotifierWatcher peer",
    );
    const can_run_linux_tray = b.graph.host.result.os.tag == .linux and
        target.result.os.tag == .linux and
        target.result.cpu.arch == b.graph.host.result.cpu.arch and
        target.result.abi == b.graph.host.result.abi and
        !is_freestanding;
    // Linux Wayland clipboard nonblocking & shm allocation hardening contract tests.
    const linux_wayland_test_mod = b.createModule(.{
        .target = if (target.result.os.tag == .linux and !is_freestanding) target else linux_target,
        .optimize = optimize,
        .link_libc = true,
    });
    linux_wayland_test_mod.addIncludePath(b.path("include"));
    linux_wayland_test_mod.addIncludePath(b.path("hosts/linux"));
    linux_wayland_test_mod.addCSourceFiles(.{
        .files = &.{
            "hosts/linux/burin_wayland_test.c",
            "hosts/linux/burin_linux_tray.c",
        },
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" },
    });
    const linux_wayland_test_exe = b.addExecutable(.{
        .name = "burin-linux-wayland-test",
        .root_module = linux_wayland_test_mod,
    });
    const test_linux_wayland_step = b.step(
        "test-linux-wayland",
        "Run Linux Wayland nonblocking clipboard and hardened shm allocation contract tests",
    );
    const run_linux_wayland_test: ?*std.Build.Step.Run = if (can_run_linux_tray) blk: {
        const run_w = b.addRunArtifact(linux_wayland_test_exe);
        test_linux_wayland_step.dependOn(&run_w.step);
        break :blk run_w;
    } else blk: {
        test_linux_wayland_step.dependOn(&linux_wayland_test_exe.step);
        break :blk null;
    };

    // Linux Wayland per-surface image atlas binding pixel tests against the real libburin rasterizer.
    const linux_image_native = target.result.os.tag == .linux and !is_freestanding;
    const linux_wayland_image_test_mod = b.createModule(.{
        .target = if (linux_image_native) target else linux_target,
        .optimize = optimize,
        .link_libc = true,
    });
    linux_wayland_image_test_mod.addIncludePath(b.path("include"));
    linux_wayland_image_test_mod.addIncludePath(b.path("hosts/linux"));
    linux_wayland_image_test_mod.addCSourceFiles(.{
        .files = &.{
            "hosts/linux/burin_wayland_image_test.c",
            "hosts/linux/burin_linux_tray.c",
        },
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" },
    });
    linux_wayland_image_test_mod.linkLibrary(if (linux_image_native) lib else addCAbiLibrary(b, "burin-linux-image-c-lib", linux_target, optimize));
    linux_wayland_image_test_mod.linkSystemLibrary("dl", .{});
    linux_wayland_image_test_mod.linkSystemLibrary("m", .{});
    linux_wayland_image_test_mod.linkSystemLibrary("pthread", .{});
    const linux_wayland_image_test_exe = b.addExecutable(.{
        .name = "burin-wayland-image-test",
        .root_module = linux_wayland_image_test_mod,
    });
    const test_linux_wayland_image_step = b.step(
        "test-linux-wayland-image",
        "Run Linux Wayland per-surface image atlas binding pixel tests against libburin",
    );
    const run_linux_wayland_image_test: ?*std.Build.Step.Run = if (can_run_linux_tray) blk: {
        const run_wi = b.addRunArtifact(linux_wayland_image_test_exe);
        test_linux_wayland_image_step.dependOn(&run_wi.step);
        break :blk run_wi;
    } else blk: {
        test_linux_wayland_image_step.dependOn(&linux_wayland_image_test_exe.step);
        break :blk null;
    };

    const run_linux_tray_test: ?*std.Build.Step.Run = if (can_run_linux_tray) blk: {
        const run_t = b.addRunArtifact(linux_tray_test_exe);
        test_linux_tray_step.dependOn(&run_t.step);

        const run_dbus = b.addSystemCommand(&.{ "dbus-run-session", "--" });
        run_dbus.addArtifactArg(linux_tray_test_exe);
        run_dbus.addArg("--require-dbus");
        test_linux_tray_dbus_step.dependOn(&run_dbus.step);
        break :blk run_t;
    } else blk: {
        test_linux_tray_step.dependOn(&linux_tray_test_exe.step);
        test_linux_tray_dbus_step.dependOn(&b.addFail("test-linux-tray-dbus requires a native Linux host matching the target architecture with dbus-run-session").step);
        break :blk null;
    };

    const win32_embed_mod = b.createModule(.{
        .target = win32_target,
        .optimize = optimize,
        .link_libc = true,
    });
    win32_embed_mod.addIncludePath(b.path("include"));
    win32_embed_mod.addCSourceFile(.{
        .file = b.path("hosts/windows/burin_win32_host.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" },
    });
    const win32_embed_check = b.addObject(.{
        .name = "burin-win32-embed-audit",
        .root_module = win32_embed_mod,
    });

    // Separate-translation-unit Win32 compile & link check (-DBURIN_WIN32_SEPARATE_TUS).
    const win32_sep_tu_mod = b.createModule(.{
        .target = win32_target,
        .optimize = optimize,
        .link_libc = true,
    });
    win32_sep_tu_mod.addIncludePath(b.path("include"));
    win32_sep_tu_mod.addIncludePath(b.path("hosts/windows"));
    win32_sep_tu_mod.addCSourceFiles(.{
        .files = &.{
            "hosts/windows/burin_win32_host.c",
            "hosts/windows/burin_win32_tray.c",
            "hosts/windows/burin_win32_uia.c",
        },
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", "-DBURIN_WIN32_SEPARATE_TUS", "-DBURIN_WIN32_USE_ZIG_C_API" },
    });
    const win32_sep_tu_check = b.addLibrary(.{
        .linkage = .static,
        .name = "burin-win32-sep-tu-audit",
        .root_module = win32_sep_tu_mod,
    });

    // Cross-compile check for burin-win32-c-self-test targeting x86_64-windows-gnu.
    const win32_c_self_test_cross_mod = b.createModule(.{
        .target = win32_target,
        .optimize = optimize,
        .link_libc = true,
    });
    win32_c_self_test_cross_mod.addIncludePath(b.path("include"));
    win32_c_self_test_cross_mod.addIncludePath(b.path("hosts/windows"));
    win32_c_self_test_cross_mod.addCSourceFiles(.{
        .files = &.{
            "tests/win32_c_api_self_test.c",
            "hosts/windows/burin_win32_uia.c",
        },
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", "-DBURIN_TRAY_HEADLESS", "-DBURIN_WIN32_USE_ZIG_C_API" },
    });
    const win32_c_self_test_cross_check = b.addLibrary(.{
        .linkage = .static,
        .name = "burin-win32-c-self-test-cross-audit",
        .root_module = win32_c_self_test_cross_mod,
    });

    // Native Win32 D3D12 Etch external-texture producer/consumer proof (cross-compiled & linked on all OSes, executed on Windows).
    const win32_d3d12_target = if (target.result.os.tag == .windows) target else win32_target;
    const win32_d3d12_c_lib = if (target.result.os.tag == .windows) lib else addCAbiLibrary(b, "burin-win32-d3d12-c-lib", win32_d3d12_target, optimize);
    const win32_d3d12_etch_mod = b.createModule(.{
        .target = win32_d3d12_target,
        .optimize = optimize,
        .link_libc = true,
    });
    win32_d3d12_etch_mod.addIncludePath(b.path("include"));
    win32_d3d12_etch_mod.addCSourceFile(.{
        .file = b.path("hosts/windows/burin_d3d12_etch_demo.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" },
    });
    win32_d3d12_etch_mod.linkLibrary(win32_d3d12_c_lib);
    win32_d3d12_etch_mod.linkSystemLibrary("d3d12", .{});
    win32_d3d12_etch_mod.linkSystemLibrary("dxgi", .{});
    win32_d3d12_etch_mod.linkSystemLibrary("user32", .{});
    win32_d3d12_etch_mod.linkSystemLibrary("gdi32", .{});
    win32_d3d12_etch_mod.linkSystemLibrary("uuid", .{});
    const win32_d3d12_etch_demo = b.addExecutable(.{
        .name = "burin-win32-d3d12-etch-demo",
        .root_module = win32_d3d12_etch_mod,
    });
    const win32_d3d12_step = b.step("win32-d3d12-etch-demo", "Build (and run on Windows) the native Win32 D3D12 Etch shared-texture producer/consumer proof");
    const run_win32_d3d12_test: ?*std.Build.Step.Run = if (target.result.os.tag == .windows and b.graph.host.result.os.tag == .windows and target.result.cpu.arch == b.graph.host.result.cpu.arch) blk: {
        const run_win32_d3d12_demo = b.addRunArtifact(win32_d3d12_etch_demo);
        run_win32_d3d12_demo.addPassthruArgs();
        win32_d3d12_step.dependOn(&run_win32_d3d12_demo.step);
        const run_test = b.addRunArtifact(win32_d3d12_etch_demo);
        test_step.dependOn(&run_test.step);
        break :blk run_test;
    } else blk: {
        win32_d3d12_step.dependOn(&win32_d3d12_etch_demo.step);
        break :blk null;
    };

    // Win32 per-surface image atlas binding pixel/state tests (cross-compiled & linked on all OSes, executed on Windows).
    const win32_image_test_mod = b.createModule(.{
        .target = win32_d3d12_target,
        .optimize = optimize,
        .link_libc = true,
    });
    win32_image_test_mod.addIncludePath(b.path("include"));
    win32_image_test_mod.addIncludePath(b.path("hosts/windows"));
    win32_image_test_mod.addCSourceFile(.{
        .file = b.path("hosts/windows/burin_win32_image_test.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" },
    });
    win32_image_test_mod.linkLibrary(win32_d3d12_c_lib);
    win32_image_test_mod.linkSystemLibrary("user32", .{});
    win32_image_test_mod.linkSystemLibrary("gdi32", .{});
    win32_image_test_mod.linkSystemLibrary("dwmapi", .{});
    const win32_image_test = b.addExecutable(.{
        .name = "burin-win32-image-test",
        .root_module = win32_image_test_mod,
    });
    // Without a Run consumer the cross build would stop at -fno-emit-bin; force a real link.
    _ = win32_image_test.getEmittedBin();
    const test_win32_image_step = b.step("test-win32-image", "Build (and run on Windows) the Win32 per-surface image atlas binding tests");
    const run_win32_image_test: ?*std.Build.Step.Run = if (target.result.os.tag == .windows and b.graph.host.result.os.tag == .windows and target.result.cpu.arch == b.graph.host.result.cpu.arch) blk: {
        const run_wimg = b.addRunArtifact(win32_image_test);
        test_win32_image_step.dependOn(&run_wimg.step);
        break :blk run_wimg;
    } else blk: {
        test_win32_image_step.dependOn(&win32_image_test.step);
        break :blk null;
    };

    // 32-bit Windows (x86-windows-gnu) C-ABI static library compile check.
    const win32_x86_target = b.resolveTargetQuery(.{
        .cpu_arch = .x86,
        .os_tag = .windows,
        .abi = .gnu,
    });
    const win32_x86_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "burin-x86-win32-audit",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/c_api.zig"),
            .target = win32_x86_target,
            .optimize = optimize,
        }),
    });
    const win32_x86_etch_v2_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "burin-x86-win32-etch-v2-audit",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/etch_v2.zig"),
            .target = win32_x86_target,
            .optimize = optimize,
        }),
    });

    // Android (aarch64-linux-android) PIC static-lib & C-ABI symbol export audit.
    const android_aarch64_target = b.resolveTargetQuery(.{
        .cpu_arch = .aarch64,
        .os_tag = .linux,
        .abi = .android,
    });
    const android_aarch64_c_lib = addCAbiLibrary(b, "burin-android-aarch64-audit", android_aarch64_target, optimize);
    const c_abi_archive_audit_exe = b.addExecutable(.{
        .name = "burin-c-abi-archive-audit",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/c_abi_archive_audit.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const c_abi_archive_audit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/c_abi_archive_audit.zig"),
            .target = b.graph.host,
        }),
    });
    const run_c_abi_archive_audit_tests = b.addRunArtifact(c_abi_archive_audit_tests);
    const run_android_c_abi_audit = b.addRunArtifact(c_abi_archive_audit_exe);
    run_android_c_abi_audit.addArtifactArg(android_aarch64_c_lib);
    run_android_c_abi_audit.addArg(b.graph.zig_exe);

    // Per-package focused test targets (`zig build test-<pkg>`) for fast, scoped verification.
    _ = addPackageTestStep(b, target, "test-kernel", "Run kernel, protocol, spring, sim, event_inbox, and transport tests", &.{
        "src/kernel.zig",
        "src/protocol.zig",
        "src/spring.zig",
        "src/sim.zig",
        "src/ui_explorer.zig",
        "src/screen_test.zig",
        "src/event_inbox.zig",
        "src/transport.zig",
        "src/etch_fanout.zig",
        "src/keyframe_timeline.zig",
    });
    _ = addPackageTestStep(b, target, "test-layout", "Run layout, grid, dock, hit_test, spatial_grid, scroll, drag_drop, a11y, and mobile tests", &.{
        "src/layout.zig",
        "src/viewport.zig",
        "src/grid.zig",
        "src/dock.zig",
        "src/hit_test.zig",
        "src/spatial_grid.zig",
        "src/scroll.zig",
        "src/drag_drop.zig",
        "src/a11y.zig",
        "src/mobile.zig",
        "src/mobile_trace.zig",
        "src/text_measure.zig",
    });
    const test_etch_step = addPackageTestStep(b, target, "test-etch", "Run Etch compositor, DOM patch, and v2 tests", &.{
        "src/etch.zig",
        "src/etch_html.zig",
        "src/etch_preview.zig",
        "src/etch_dom_patch.zig",
        "src/etch_v2.zig",
        "src/etch_v2_bridge.zig",
        "src/etch_h264.zig",
        "src/reflect.zig",
    });
    const preview_tests = b.addTest(.{
        .root_module = componentModule(b, b.path("tests/etch_preview_media.zig"), "scripts/etch_preview_gen.zig", b.graph.host, optimize),
    });
    test_etch_step.dependOn(&b.addRunArtifact(preview_tests).step);
    if (enable_sluice) {
        if (b.lazyDependency("sluice", .{
            .target = target,
            .optimize = optimize,
            .profile = .core,
        })) |sluice_dep| {
            const etch_server_mod = b.createModule(.{
                .root_source_file = b.path("src/etch_server.zig"),
                .target = target,
            });
            const host_smoke = b.addTest(.{
                .root_module = etch_server_mod,
                .filters = &.{"EtchV2Host native push"},
            });
            b.step("test-etch-v2-host", "Exercise native sans-IO Etch v2 WebSocket delivery").dependOn(&b.addRunArtifact(host_smoke).step);
            etch_server_mod.addImport("core_io", sluice_dep.module("core_io"));
            etch_server_mod.addImport("realtime", sluice_dep.module("realtime"));
            test_etch_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = etch_server_mod })).step);
        }
    }
    _ = addPackageTestStep(b, target, "test-raster", "Run CPU rasterizer, instance, damage, GPU, parity, image_atlas, SVG, verifier, and shader tests", &.{
        "src/cpu_raster.zig",
        "src/instance.zig",
        "src/damage.zig",
        "src/gpu.zig",
        "src/parity.zig",
        "src/image_atlas.zig",
        "src/svg_export.zig",
        "src/ui_verifier.zig",
        "src/motion_verifier.zig",
        "src/shader_gen.zig",
        "src/wgsl_eval.zig",
    });
    const test_effect_ir_step = addPackageTestStep(b, target, "test-effect-ir", "Run bounded Effect IR shader emitter and CPU oracle tests", &.{
        "src/effect_ir.zig",
        "src/store_studio.zig",
    });
    _ = addPackageTestStep(b, target, "test-text", "Run glyph atlas, TTF, vector font, text layout, input, virtual list, syntax, diff, and fuzzy tests", &.{
        "src/atlas.zig",
        "src/ttf.zig",
        "src/vector_font.zig",
        "src/text_layout.zig",
        "src/input.zig",
        "src/keymap.zig",
        "src/virtual_list.zig",
        "src/syntax.zig",
        "src/diff_view.zig",
        "src/fuzzy.zig",
    });
    _ = addPackageTestStep(b, target, "test-kit", "Run widget kit, theme, charts, data grid, flamegraph, minimap, node graph, particles, and overlays tests", &.{
        "src/kit.zig",
        "src/theme.zig",
        "src/chart.zig",
        "src/shatter.zig",
        "src/data_grid.zig",
        "src/flamegraph.zig",
        "src/minimap.zig",
        "src/node_graph.zig",
        "src/particles.zig",
        "src/popover.zig",
        "src/toast.zig",
        "src/anim_timeline.zig",
        "src/contracts.zig",
        "src/games3d.zig",
        "src/profiler.zig",
    });
    const test_c_api = addPackageTestStep(b, target, "test-c-api", "Run C-ABI, shell, and platform tests", &.{
        "src/c_api.zig",
        "src/shell.zig",
        "src/platform.zig",
    });
    if (!is_freestanding) test_c_api.dependOn(&run_image_abi.step);
    _ = addPackageTestStep(b, target, "test-wasm", "Run WASM API and WASM bridge tests", &.{
        "src/wasm_api.zig",
        "src/wasm_bridge.zig",
        "src/wasm_etch_dom.zig",
        "src/wasm_island.zig",
        "src/replacement.zig",
        "src/wasm_showcase.zig",
        "src/html.zig",
        "src/web_preview.zig",
        "src/wasm_preview_api.zig",
        "scripts/html_preview_gen.zig",
    });
    _ = addPackageTestStep(b, target, "test-web-app", "Run browser app page, stylesheet and host contract tests", &.{
        "src/web_app.zig",
    });

    // Live file-to-test map and real-invariant boundary audit (pure Zig, zero external deps).
    const repo_audit_mod = b.createModule(.{
        .root_source_file = b.path("src/repo_audit.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const repo_audit_exe = b.addExecutable(.{
        .name = "burin-repo-audit",
        .root_module = repo_audit_mod,
    });
    const repo_audit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/repo_audit.zig"),
            .target = b.graph.host,
        }),
    });
    const run_repo_audit_tests = b.addRunArtifact(repo_audit_tests);

    const run_audit_map = b.addRunArtifact(repo_audit_exe);
    run_audit_map.setCwd(b.path("."));
    run_audit_map.addArg("--mode=map");
    const audit_map_step = b.step("audit-map", "Print live file-to-test-target map for every audited folder (informational line counts)");
    audit_map_step.dependOn(&run_audit_map.step);

    // Every first-party Zig/ZON file, including new files and nested packages, without needing git.
    // `zig fmt` skips dot-directories, so CI also checks the git-listed paths; build outputs and
    // fetched packages are excluded.
    const fmt_check = b.addFmt(.{
        .paths = &.{b.path(".")},
        .exclude_paths = &.{
            b.path("zig-out"),
            b.path("zig-pkg"),
            b.path("out"),
            b.path("examples/consumer_smoke/zig-out"),
            b.path("examples/consumer_smoke/zig-pkg"),
            b.path("examples/burin_sluice_smoke/zig-out"),
            b.path("examples/burin_sluice_smoke/zig-pkg"),
        },
        .check = true,
    });

    // Non-WASM freestanding kernel purity gate (`x86_64-freestanding-none`):
    // enforces zero-OS-API, zero-C-import, and zero-page_allocator purity via
    // comptime declaration walk + module scoping (no sluice or libc attached).
    const purity_target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .freestanding,
        .abi = .none,
    });
    const purity_build_options = b.addOptions();
    purity_build_options.addOption(bool, "enable_sluice", false);
    const purity_burin_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = purity_target,
        .optimize = .Debug,
    });
    purity_burin_mod.addOptions("burin_build_options", purity_build_options);
    const freestanding_purity_exe = b.addExecutable(.{
        .name = "burin-freestanding-purity",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/freestanding_purity.zig"),
            .target = purity_target,
            .optimize = .Debug,
            .imports = &.{
                .{ .name = "burin", .module = purity_burin_mod },
            },
        }),
    });

    const run_audit_boundaries = b.addRunArtifact(repo_audit_exe);
    run_audit_boundaries.setCwd(b.path("."));
    run_audit_boundaries.addArg("--mode=boundaries");
    const audit_boundaries_step = b.step("audit-boundaries", "Enforce real safety/layer boundaries, freestanding purity, mapping completeness, the reviewed non-Zig list, and zig fmt --check");
    audit_boundaries_step.dependOn(&fmt_check.step);
    audit_boundaries_step.dependOn(&freestanding_purity_exe.step);
    audit_boundaries_step.dependOn(&run_repo_audit_tests.step);
    audit_boundaries_step.dependOn(&run_audit_boundaries.step);

    // The POSIX hooks run against throwaway repositories with the building compiler's formatter.
    const host_is_windows = b.graph.host.result.os.tag == .windows;
    if (!host_is_windows) {
        const run_githooks = b.addSystemCommand(&.{"sh"});
        run_githooks.addFileArg(b.path("tests/githooks.sh"));
        run_githooks.setEnvironmentVariable("ZIG_BIN", b.graph.zig_exe);
        // Model a caller passing git -c core.hooksPath=.githooks through the build.
        // The throwaway repositories must still exercise their own installed hooks.
        run_githooks.setEnvironmentVariable("GIT_CONFIG_COUNT", "1");
        run_githooks.setEnvironmentVariable("GIT_CONFIG_KEY_0", "core.hooksPath");
        run_githooks.setEnvironmentVariable("GIT_CONFIG_VALUE_0", ".githooks");
        run_githooks.setCwd(b.path("."));
        audit_boundaries_step.dependOn(&run_githooks.step);
    }

    // One-source component contract: no platform UI forks, optional tokens and styles.
    const component_contract = b.addExecutable(.{ .name = "component-contract", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/component_contract.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    }) });
    const run_component_contract = b.addRunArtifact(component_contract);
    // It reads the source tree.
    run_component_contract.has_side_effects = true;
    run_component_contract.setCwd(b.path("."));

    // The public consumer package: hostile inputs on a 1 MiB stack, headers, formatting, and Wasm.
    const run_consumer_smoke = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "audit", "run", "--summary", "none" });
    run_consumer_smoke.setCwd(b.path("examples/consumer_smoke"));

    // Web host Node test step (resolves `node` lazily at run time; never poisons build config cache).
    const enable_web_tests = b.option(
        bool,
        "web-tests",
        "Run Node web host parity and DOM bounds tests during audit (default: true)",
    ) orelse true;
    const test_web_step = b.step("test-web", "Build wasm32 module and run Node web host parity, DOM bounds and app host tests");
    test_web_step.dependOn(wasm_step);

    const run_replacement = b.addSystemCommand(&.{"node"});
    run_replacement.addFileArg(b.path("tests/web_replacement.mjs"));
    run_replacement.addArtifactArg(replacement);
    const native_step = b.step("test-replacement-native", "Exercise the native Wasm engine with -Dwasmtime-lib=<absolute path>");
    const etch_replacement_step = b.step("test-etch-replacement", "Check reliable replacement framing and optional native TCP loopback");
    const wire_module = b.createModule(.{
        .root_source_file = b.path("src/etch_replacement.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    const wire_tests = b.addRunArtifact(b.addTest(.{ .root_module = wire_module }));
    etch_replacement_step.dependOn(&wire_tests.step);
    const peer = b.addExecutable(.{
        .name = "etch-replacement-peer",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/etch_replacement_peer.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    peer.root_module.addImport("etch_replacement", wire_module);
    etch_replacement_step.dependOn(&peer.step);
    const peer_step = b.step("etch-replacement-peer", "Install the Etch replacement packet utility");
    peer_step.dependOn(&b.addInstallArtifact(peer, .{}).step);
    const wasmtime_lib = b.option([]const u8, "wasmtime-lib", "Absolute path to the native Wasmtime shared library");
    const loopback_runner: ?*std.Build.Step.Run = if (wasmtime_lib) |engine_path| blk: {
        const loopback = b.addExecutable(.{
            .name = "etch-replacement-loopback",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/etch_replacement_loopback.zig"),
                .target = b.graph.host,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        const host_lib = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        });
        host_lib.addOptions("burin_build_options", purity_build_options);
        loopback.root_module.addImport("burin", host_lib);
        const run = b.addRunArtifact(loopback);
        run.addArg(engine_path);
        etch_replacement_step.dependOn(&run.step);
        break :blk run;
    } else null;
    const native_runner: ?*std.Build.Step.Run = if (wasmtime_lib) |engine_path| blk: {
        const harness = b.addExecutable(.{
            .name = "test-replacement-native",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/replacement_native.zig"),
                .target = b.graph.host,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        harness.root_module.addImport("replacement_native", b.createModule(.{
            .root_source_file = b.path("src/replacement_native.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }));
        const run = b.addRunArtifact(harness);
        run.addArg(engine_path);
        native_step.dependOn(&run.step);
        break :blk run;
    } else blk: {
        native_step.dependOn(&b.addFail("Provide -Dwasmtime-lib=<absolute path to Wasmtime shared library>").step);
        break :blk null;
    };
    inline for (0..5) |index| {
        const settings = b.addOptions();
        settings.addOption(u32, "variant", index);
        const fixture = b.addExecutable(.{
            .name = b.fmt("replacement-{d}", .{index}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/replacement_fixture.zig"),
                .target = wasm_target,
                .optimize = .ReleaseSmall,
            }),
        });
        fixture.root_module.addOptions("settings", settings);
        fixture.root_module.addImport("replacement", b.createModule(.{ .root_source_file = b.path("src/replacement.zig"), .target = wasm_target, .optimize = .ReleaseSmall }));
        fixture.entry = .disabled;
        fixture.rdynamic = true;
        run_replacement.addArtifactArg(fixture);
        if (native_runner) |run| run.addArtifactArg(fixture);
        if (loopback_runner) |run| run.addArtifactArg(fixture);
    }
    const test_replacement = b.step("test-replacement", "Exercise live Wasm module replacement");
    test_replacement.dependOn(&run_replacement.step);
    const policy_tests = b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/replacement_wasm.zig"), .target = b.graph.host }) }));
    test_replacement.dependOn(&policy_tests.step);
    test_web_step.dependOn(test_replacement);

    const run_web_parity = b.addSystemCommand(&.{"node"});
    run_web_parity.addFileArg(b.path("tests/web_parity.mjs"));
    run_web_parity.addArtifactArg(wasm);
    run_web_parity.setCwd(b.path("."));
    if (b.option(bool, "web-parity", "Include the Node parity script in test-web (default: true)") orelse true) {
        test_web_step.dependOn(&run_web_parity.step);
    }

    const run_dom_bounds = b.addSystemCommand(&.{"node"});
    run_dom_bounds.addFileArg(b.path("tests/web_dom_bounds.mjs"));
    run_dom_bounds.setCwd(b.path("."));
    test_web_step.dependOn(&run_dom_bounds.step);

    const run_web_app = b.addSystemCommand(&.{"node"});
    run_web_app.addFileArg(b.path("tests/web_app.mjs"));
    run_web_app.setCwd(b.path("."));
    test_web_step.dependOn(&run_web_app.step);

    const run_etch_v2_bridge = b.addSystemCommand(&.{"node"});
    run_etch_v2_bridge.addFileArg(b.path("tests/web_etch_v2_bridge.mjs"));
    run_etch_v2_bridge.setCwd(b.path("."));
    test_web_step.dependOn(&run_etch_v2_bridge.step);

    const mesh_steps = addMeshSteps(b, mod, mesh, target);

    const audit_step = b.step("audit", "Run all unit/DST/chaos-oracle tests + Win32 C11 host cross-compile audit");
    audit_step.dependOn(mesh_steps.tests);
    audit_step.dependOn(mesh_steps.shaders);
    audit_step.dependOn(&run_mod_tests.step);
    audit_step.dependOn(&run_exe_tests.step);
    audit_step.dependOn(&run_wasm_tests.step);
    audit_step.dependOn(&install_html_preview.step);
    audit_step.dependOn(&run_blueprint_tests.step);
    audit_step.dependOn(&win32_host_check.step);
    audit_step.dependOn(&linux_host_check.step);
    audit_step.dependOn(&linux_sep_tu_check.step);
    audit_step.dependOn(&linux_tray_test_exe.step);
    if (run_linux_tray_test) |rlt| {
        audit_step.dependOn(&rlt.step);
    }
    audit_step.dependOn(&linux_wayland_test_exe.step);
    if (run_linux_wayland_test) |rlw| {
        audit_step.dependOn(&rlw.step);
    }
    audit_step.dependOn(&linux_wayland_image_test_exe.step);
    if (run_linux_wayland_image_test) |rlwi| {
        audit_step.dependOn(&rlwi.step);
    }
    audit_step.dependOn(&run_mobile_demo.step);
    audit_step.dependOn(&screen_tests.step);
    audit_step.dependOn(&b.addRunArtifact(screens).step);
    audit_step.dependOn(&run_glass_scroll_demo.step);
    audit_step.dependOn(&run_shard_burst_demo.step);
    audit_step.dependOn(&run_audio_cockpit_demo.step);
    const run_refraction_postfx_demo_audit = b.addRunArtifact(refraction_postfx_demo);
    audit_step.dependOn(&run_refraction_postfx_demo_audit.step);
    const run_floating_dock_demo_audit = b.addRunArtifact(floating_dock_demo);
    audit_step.dependOn(&run_floating_dock_demo_audit.step);
    const run_mosaic_camera_demo_audit = b.addRunArtifact(mosaic_camera_demo);
    audit_step.dependOn(&run_mosaic_camera_demo_audit.step);
    audit_step.dependOn(test_effect_ir_step);
    audit_step.dependOn(&run_etch_v2_demo.step);
    audit_step.dependOn(&win32_embed_check.step);
    audit_step.dependOn(&win32_sep_tu_check.step);
    audit_step.dependOn(&win32_c_self_test_cross_check.step);
    audit_step.dependOn(&win32_d3d12_etch_demo.step);
    if (run_win32_d3d12_test) |r| audit_step.dependOn(&r.step);
    audit_step.dependOn(&win32_image_test.step);
    if (run_win32_image_test) |r| audit_step.dependOn(&r.step);
    audit_step.dependOn(&win32_x86_lib.step);
    audit_step.dependOn(&win32_x86_etch_v2_lib.step);
    audit_step.dependOn(&run_c_abi_archive_audit_tests.step);
    audit_step.dependOn(&run_android_c_abi_audit.step);
    if (!is_freestanding) {
        audit_step.dependOn(&run_image_abi.step);
        audit_step.dependOn(&run_win32_c_self_test.step);
        audit_step.dependOn(&run_ios_fb_test.step);
        audit_step.dependOn(&run_android_host_test.step);
    }
    const run_shader_parity_audit = b.addRunArtifact(shader_parity_exe);
    run_shader_parity_audit.setCwd(b.path("."));
    audit_step.dependOn(&run_shader_parity_audit.step);
    const enable_audit = b.option(
        bool,
        "enable-audit",
        "Enable opt-in Sinebar verification oracle matrix across Debug/ReleaseSafe/ReleaseFast (default: false; omitting keeps builds zero-fetch offline)",
    ) orelse false;
    const audit_sinebar_step = b.step(
        "audit-sinebar",
        "Run Sinebar verification oracles for EtchHub, DualTrackSurface, and cpu_raster (requires -Denable-audit=true)",
    );
    if (enable_audit) {
        if (b.lazyImport(@This(), "sinebar")) |sinebar_build| {
            if (b.lazyDependency("sinebar", .{})) |sinebar_dep| {
                const oracle_build_options = b.addOptions();
                oracle_build_options.addOption(bool, "enable_sluice", false);

                const burin_oracle_mod = b.createModule(.{
                    .root_source_file = b.path("src/root.zig"),
                });
                burin_oracle_mod.addOptions("burin_build_options", oracle_build_options);

                sinebar_build.addAuditMatrix(b, audit_sinebar_step, .{
                    .name = "burin-sinebar-oracles",
                    .root_source_file = b.path("tests/sinebar_oracles.zig"),
                    .target = target,
                    .imports = &.{
                        .{ .name = "burin", .module = burin_oracle_mod },
                        .{ .name = "sinebar", .module = sinebar_dep.module("sinebar") },
                    },
                    .fmt_paths = &.{
                        b.path("tests/sinebar_oracles.zig"),
                    },
                });
                sinebar_build.addAuditMatrix(b, audit_sinebar_step, .{
                    .name = "burin-sinebar-contracts",
                    .root_source_file = b.path("tests/sinebar_contracts.zig"),
                    .target = target,
                    .imports = &.{
                        .{ .name = "burin", .module = burin_oracle_mod },
                        .{ .name = "sinebar", .module = sinebar_dep.module("sinebar") },
                    },
                    .fmt_paths = &.{
                        b.path("tests/sinebar_contracts.zig"),
                    },
                });
                sinebar_build.addAuditMatrix(b, audit_sinebar_step, .{
                    .name = "burin-sinebar-adversarial-replay",
                    .root_source_file = b.path("tests/sinebar_adversarial_replay.zig"),
                    .target = target,
                    .imports = &.{
                        .{ .name = "burin", .module = burin_oracle_mod },
                        .{ .name = "sinebar", .module = sinebar_dep.module("sinebar") },
                    },
                    .fmt_paths = &.{
                        b.path("tests/sinebar_adversarial_replay.zig"),
                    },
                });
            }
        }
        audit_step.dependOn(audit_sinebar_step);
    } else {
        audit_sinebar_step.dependOn(&b.addFail("audit-sinebar requires -Denable-audit=true (Sinebar is a lazy, test-only dependency)").step);
    }

    audit_step.dependOn(audit_boundaries_step);
    audit_step.dependOn(&run_component_contract.step);
    audit_step.dependOn(&run_consumer_smoke.step);
    if (enable_web_tests) {
        audit_step.dependOn(test_web_step);
    }
}

/// Steps for the optional `burin_mesh` module. The browser and package checks
/// stay out of `audit` because they need Chrome and a second package cache.
fn addMeshSteps(b: *std.Build, burin: *std.Build.Module, mesh: *std.Build.Module, target: std.Build.ResolvedTarget) struct { tests: *std.Build.Step, shaders: *std.Build.Step } {
    const test_step = b.step("test-mesh", "Test burin_mesh in Debug and ReleaseFast, and link it for bare-metal targets");
    for ([_]std.builtin.OptimizeMode{ .debug, .fast }) |mode| {
        const tests = b.addTest(.{ .name = b.fmt("mesh-{t}", .{mode}), .root_module = b.createModule(.{
            .root_source_file = b.path("src/mesh/root.zig"),
            .target = target,
            .optimize = mode,
        }) });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }
    const core_tests = b.addTest(.{ .name = "mesh-core", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/mesh_core.zig"),
        .target = target,
        .imports = &.{ .{ .name = "burin", .module = burin }, .{ .name = "burin_mesh", .module = mesh } },
    }) });
    test_step.dependOn(&b.addRunArtifact(core_tests).step);
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const bare = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .freestanding, .abi = .none });
        const linked = b.addExecutable(.{
            .name = b.fmt("mesh-{t}-freestanding", .{arch}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/mesh_freestanding.zig"),
                .target = bare,
                .imports = &.{.{ .name = "burin_mesh", .module = meshModule(b, bare, .debug) }},
            }),
        });
        // Without a consumer the build would stop at -fno-emit-bin; force a real link.
        _ = linked.getEmittedBin();
        test_step.dependOn(&linked.step);
    }

    const host_mesh = meshModule(b, b.graph.host, .debug);
    const run_shaders = b.addRunArtifact(b.addExecutable(.{ .name = "mesh-shaders", .root_module = b.createModule(.{
        .root_source_file = b.path("scripts/mesh_shaders.zig"),
        .target = b.graph.host,
        .imports = &.{.{ .name = "burin_mesh", .module = host_mesh }},
    }) }));
    run_shaders.setCwd(b.path("."));
    run_shaders.addPassthruArgs();
    run_shaders.has_side_effects = true;
    const shaders_step = b.step("mesh-shaders", "Check shaders/mesh against its Zig source (-- --sync rewrites it) and compile it on Windows");
    shaders_step.dependOn(&run_shaders.step);
    if (b.graph.host.result.os.tag == .windows) {
        const native = b.addTest(.{ .name = "mesh-native-shaders", .root_module = b.createModule(.{
            .root_source_file = b.path("tests/mesh_native_shaders.zig"),
            .target = b.graph.host,
            .imports = &.{.{ .name = "burin_mesh", .module = host_mesh }},
        }) });
        shaders_step.dependOn(&b.addRunArtifact(native).step);
    }

    const wasm = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });
    const fixture = b.addExecutable(.{ .name = "mesh-fixture", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/mesh_fixture.zig"),
        .target = wasm,
        .optimize = .fast,
        .imports = &.{.{ .name = "burin_mesh", .module = meshModule(b, wasm, .fast) }},
    }) });
    fixture.entry = .disabled;
    fixture.rdynamic = true;
    const parity = b.addSystemCommand(&.{"node"});
    parity.addFileArg(b.path("tests/mesh_parity.mjs"));
    parity.addArtifactArg(fixture);
    parity.addFileArg(b.path("hosts/web/burin_mesh.mjs"));
    parity.has_side_effects = true;
    const parity_step = b.step("mesh-parity", "Compare WebGL2 mesh silhouettes and depth with the CPU raster in headless Chrome");
    parity_step.dependOn(&parity.step);
    parity_step.dependOn(shaders_step);

    const package = b.addRunArtifact(b.addExecutable(.{ .name = "package-smoke", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/package_smoke.zig"),
        .target = b.graph.host,
    }) }));
    package.setCwd(b.path("."));
    package.addArgs(&.{ b.graph.zig_exe, ".zig-cache/package-smoke", "examples/consumer_smoke" });
    package.has_side_effects = true;
    b.step("test-package", "Fetch this repository as a package and build the consumer example against it").dependOn(&package.step);

    return .{ .tests = test_step, .shaders = shaders_step };
}

fn meshModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    return b.createModule(.{ .root_source_file = b.path("src/mesh/root.zig"), .target = target, .optimize = optimize });
}

fn addCAbiLibrary(
    b: *std.Build,
    name: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Step.Compile {
    const lib = b.addLibrary(.{
        .linkage = .static,
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/c_api.zig"),
            .target = target,
            .optimize = optimize,
            .pic = true,
        }),
    });
    // The x86_64 Android NDK linker cannot supply Zig's stack probe for safe builds.
    if (target.result.isBionicLibC() and target.result.cpu.arch == .x86_64) {
        lib.bundle_compiler_rt = true;
    }
    return lib;
}

fn addPackageTestStep(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    step_name: []const u8,
    description: []const u8,
    files: []const []const u8,
) *std.Build.Step {
    const step = b.step(step_name, description);
    for (files) |file_path| {
        const t = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(file_path),
                .target = target,
            }),
        });
        step.dependOn(&b.addRunArtifact(t).step);
    }
    return step;
}

pub const AppOptions = struct {
    /// Base artifact name used for the native executable and optional wasm32 module.
    name: []const u8,
    /// Native executable and unit-test entry point.
    root_source_file: std.Build.LazyPath,
    /// Optional freestanding `wasm32` entry point. When set, wires a `wasm` step and installs
    /// `burin_dom.mjs`, `burin_app.mjs` and their types to `zig-out/web/`.
    wasm_source_file: ?std.Build.LazyPath = null,
    /// Target override (defaults to `b.standardTargetOptions(.{})`).
    /// Callers invoking `addApp` multiple times or calling `standardTargetOptions` themselves must pass this explicitly.
    target: ?std.Build.ResolvedTarget = null,
    /// Optimization override (defaults to `b.standardOptimizeOption(.{})`).
    /// Callers invoking `addApp` multiple times or calling `standardOptimizeOption` themselves must pass this explicitly.
    optimize: ?std.builtin.OptimizeMode = null,
    /// Optimization mode for the freestanding `wasm32` artifact.
    wasm_optimize: std.builtin.OptimizeMode = .fast,
    /// Whether to enable Burin's optional Sluice transport dependency on native targets.
    enable_sluice: bool = false,
    /// Dependency name in the consumer's `build.zig.zon`.
    burin_dep_name: []const u8 = "burin",
    /// Optional explicit stack size applied to both native `exe` and `unit_tests`.
    stack_size: ?u64 = null,
    /// Additional Zig module imports attached to `root_module`.
    imports: []const std.Build.Module.Import = &.{},
    /// Optional paths checked with `zig fmt --check` during `zig build audit`.
    fmt_paths: []const std.Build.LazyPath = &.{},
    /// Whether to install `burin_dom.mjs`, `burin_app.mjs` and their types alongside `wasm_source_file`.
    install_web_host: bool = true,
    /// Whether to register standard `run`, `test`, `wasm`, and `audit` top-level steps on `b`.
    wire_default_steps: bool = true,
};

pub const AppArtifacts = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    burin_dep: *std.Build.Dependency,
    burin_mod: *std.Build.Module,
    root_module: *std.Build.Module,
    exe: *std.Build.Step.Compile,
    unit_tests: *std.Build.Step.Compile,
    run_exe: *std.Build.Step.Run,
    run_tests: *std.Build.Step.Run,
    wasm: ?*std.Build.Step.Compile = null,
    wasm_module: ?*std.Build.Module = null,
    install_wasm: ?*std.Build.Step.InstallArtifact = null,
    install_web_mjs: ?*std.Build.Step.InstallFile = null,
    install_web_dmts: ?*std.Build.Step.InstallFile = null,
    run_step: ?*std.Build.Step = null,
    test_step: ?*std.Build.Step = null,
    wasm_step: ?*std.Build.Step = null,
    audit_step: ?*std.Build.Step = null,
};

/// Composable build-graph helper for downstream Burin applications.
/// Wires native executable, unit tests, optional `wasm32-freestanding` + web host assets,
/// and an `audit` step while returning all standard `std.Build` handles so callers can
/// attach custom C/Zig libraries without ejecting.
pub fn addApp(b: *std.Build, opts: AppOptions) AppArtifacts {
    const target = opts.target orelse b.standardTargetOptions(.{});
    const optimize = opts.optimize orelse b.standardOptimizeOption(.{});

    const is_freestanding = target.result.os.tag == .freestanding or target.result.cpu.arch.isWasm();
    const burin_dep = b.dependency(opts.burin_dep_name, .{
        .target = target,
        .optimize = optimize,
        .sluice = opts.enable_sluice and !is_freestanding,
    });
    const burin_mod = burin_dep.module("burin");

    const root_module = b.createModule(.{
        .root_source_file = opts.root_source_file,
        .target = target,
        .optimize = optimize,
    });
    root_module.addImport("burin", burin_mod);
    for (opts.imports) |imp| {
        root_module.addImport(imp.name, imp.module);
    }

    const exe = b.addExecutable(.{
        .name = opts.name,
        .root_module = root_module,
    });
    if (opts.stack_size) |sz| exe.stack_size = sz;
    b.installArtifact(exe);

    const run_exe = b.addRunArtifact(exe);
    run_exe.addPassthruArgs();

    const unit_tests = b.addTest(.{
        .root_module = root_module,
    });
    if (opts.stack_size) |sz| unit_tests.stack_size = sz;
    const run_tests = b.addRunArtifact(unit_tests);

    var out: AppArtifacts = .{
        .target = target,
        .optimize = optimize,
        .burin_dep = burin_dep,
        .burin_mod = burin_mod,
        .root_module = root_module,
        .exe = exe,
        .unit_tests = unit_tests,
        .run_exe = run_exe,
        .run_tests = run_tests,
    };

    var install_wasm: ?*std.Build.Step.InstallArtifact = null;
    var install_web_mjs: ?*std.Build.Step.InstallFile = null;
    var install_web_dmts: ?*std.Build.Step.InstallFile = null;

    if (opts.wasm_source_file) |wasm_src| {
        const wasm_target = b.resolveTargetQuery(.{
            .cpu_arch = .wasm32,
            .os_tag = .freestanding,
        });
        const burin_wasm_dep = b.dependency(opts.burin_dep_name, .{
            .target = wasm_target,
            .optimize = opts.wasm_optimize,
            .sluice = false,
        });
        const wasm_mod = b.createModule(.{
            .root_source_file = wasm_src,
            .target = wasm_target,
            .optimize = opts.wasm_optimize,
            .strip = opts.wasm_optimize != .debug,
        });
        wasm_mod.addImport("burin", burin_wasm_dep.module("burin"));

        const wasm_exe = b.addExecutable(.{
            .name = opts.name,
            .root_module = wasm_mod,
        });
        wasm_exe.entry = .disabled;
        wasm_exe.rdynamic = true;

        install_wasm = b.addInstallArtifact(wasm_exe, .{});
        if (opts.install_web_host) {
            install_web_mjs = b.addInstallFileWithDir(
                burin_wasm_dep.path("hosts/web/burin_dom.mjs"),
                .{ .custom = "web" },
                "burin_dom.mjs",
            );
            install_web_dmts = b.addInstallFileWithDir(
                burin_wasm_dep.path("hosts/web/burin_dom.d.mts"),
                .{ .custom = "web" },
                "burin_dom.d.mts",
            );
            inline for (.{ "burin_app.mjs", "burin_app.d.mts" }) |file| {
                const app_host = b.addInstallFileWithDir(burin_wasm_dep.path("hosts/web/" ++ file), .{ .custom = "web" }, file);
                install_web_mjs.?.step.dependOn(&app_host.step);
            }
        }
        out.wasm = wasm_exe;
        out.wasm_module = wasm_mod;
        out.install_wasm = install_wasm;
        out.install_web_mjs = install_web_mjs;
        out.install_web_dmts = install_web_dmts;
    }

    if (opts.wire_default_steps) {
        const run_step = b.step("run", "Run the Burin application");
        run_step.dependOn(&run_exe.step);
        out.run_step = run_step;

        const test_step = b.step("test", "Run the Burin application test suite");
        test_step.dependOn(&run_tests.step);
        out.test_step = test_step;

        if (install_wasm) |iw| {
            const wasm_step = b.step("wasm", "Build the freestanding wasm32 module and web host assets");
            wasm_step.dependOn(&iw.step);
            if (install_web_mjs) |mjs| wasm_step.dependOn(&mjs.step);
            if (install_web_dmts) |dmts| wasm_step.dependOn(&dmts.step);
            out.wasm_step = wasm_step;
        }

        const audit_step = b.step("audit", "Run application tests, compile targets, and verify formatting");
        audit_step.dependOn(&run_tests.step);
        audit_step.dependOn(&exe.step);
        if (out.wasm) |w| audit_step.dependOn(&w.step);
        if (opts.fmt_paths.len > 0) {
            const fmt_check = b.addFmt(.{
                .paths = opts.fmt_paths,
                .check = true,
            });
            audit_step.dependOn(&fmt_check.step);
        }
        out.audit_step = audit_step;
    }

    return out;
}

/// Returns the `burin-headers` directory containing `burin.h` and `burin_instance.h`
/// so downstream `build.zig` files do not hardcode internal `include/` paths.
pub fn headersDir(burin_dep: *std.Build.Dependency) std.Build.LazyPath {
    return burin_dep.namedWriteFiles("burin-headers").getDirectory();
}

/// Adds Burin's exported C11/C++11 headers (`burin.h`, `burin_instance.h`) to `mod`'s include path.
pub fn addHeaders(mod: *std.Build.Module, burin_dep: *std.Build.Dependency) void {
    mod.addIncludePath(headersDir(burin_dep));
}

/// Installs both `burin.h` and `burin_instance.h` alongside a downstream compile artifact.
pub fn installHeaders(artifact: *std.Build.Step.Compile, burin_dep: *std.Build.Dependency) void {
    artifact.installHeadersDirectory(headersDir(burin_dep), "", .{});
}

/// Installs only the standalone `burin_instance.h` wire-record header alongside a downstream artifact.
pub fn installInstanceHeader(artifact: *std.Build.Step.Compile, burin_dep: *std.Build.Dependency) void {
    artifact.installHeader(burin_dep.path("include/burin_instance.h"), "burin_instance.h");
}

fn componentScreens(b: *std.Build, source: std.Build.LazyPath, name: []const u8, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const m = componentModule(b, source, "examples/component_screens.zig", b.graph.host, optimize);
    const opts = b.addOptions();
    opts.addOption([]const u8, "source", name);
    m.addOptions("screen_app", opts);
    return b.addExecutable(.{ .name = "burin-component-screens", .root_module = m });
}

fn componentModule(b: *std.Build, source: std.Build.LazyPath, entry: []const u8, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const opts = b.addOptions();
    opts.addOption(bool, "enable_sluice", false);
    const lib = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    lib.addOptions("burin_build_options", opts);
    const app = b.createModule(.{ .root_source_file = source, .target = target, .optimize = optimize });
    app.addImport("burin", lib);
    const m = b.createModule(.{ .root_source_file = b.path(entry), .target = target, .optimize = optimize });
    m.addImport("burin", lib);
    m.addImport("application", app);
    return m;
}

/// Pages, styles, router and Wasm of an app in one directory, as `navigation` installs them.
fn componentSite(b: *std.Build, source: []const u8, base: []const u8, optimize: std.builtin.OptimizeMode) std.Build.LazyPath {
    const app = b.path(source);
    const views = b.addExecutable(.{ .name = "views", .root_module = componentModule(b, app, "src/component_wasm.zig", b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }), .ReleaseSmall) });
    views.entry = .disabled;
    views.rdynamic = true;
    views.stack_size = 512 * 1024;
    const pages = b.addRunArtifact(b.addExecutable(.{ .name = "component-pages", .root_module = componentModule(b, app, "scripts/component_site.zig", b.graph.host, optimize) }));
    const site = b.addWriteFiles();
    _ = site.addCopyDirectory(pages.addOutputDirectoryArg("site"), "", .{});
    pages.addArg(base);
    pages.addFileArg(views.getEmittedBin());
    _ = site.addCopyFile(views.getEmittedBin(), "_burin/views.wasm");
    _ = site.addCopyFile(b.path("src/navigation.js"), "_burin/navigation-v1.js");
    return site.getDirectory();
}

/// Prints the controls that an app has through the native C ABI.
fn componentProbe(b: *std.Build, source: []const u8, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const lib = b.addLibrary(.{ .name = "component-probe-app", .linkage = .static, .root_module = componentModule(b, b.path(source), "src/component_abi.zig", b.graph.host, optimize) });
    lib.root_module.pic = true;
    const probe = b.addExecutable(.{ .name = "component-probe", .root_module = b.createModule(.{ .target = b.graph.host, .optimize = optimize, .link_libc = true }) });
    probe.root_module.addCSourceFile(.{ .file = b.path("tests/components_probe.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    probe.root_module.addIncludePath(b.path("include"));
    probe.root_module.linkLibrary(lib);
    return probe;
}

/// Tests of generated pages in a real Chromium. Each suite builds the sites it needs.
fn addBrowserSteps(b: *std.Build, loupe: ?*std.Build.Dependency, etch_tester: *std.Build.Step.Compile, optimize: std.builtin.OptimizeMode) void {
    const Suite = struct { name: []const u8, about: []const u8, sites: []const [2][]const u8 };
    const suites = [_]Suite{
        .{ .name = "audio", .about = "audio decks, LUFS gain matching, hotkeys and crossfades", .sites = &.{ .{ "tests/audio_site.zig", "/" }, .{ "tests/audio_site.zig", "./" } } },
        .{ .name = "commands", .about = "the command palette, popovers and toasts", .sites = &.{
            .{ "examples/commands.zig", "./" },
            .{ "tests/components_empty_select.zig", "./" },
            .{ "tests/components_disclosures.zig", "./" },
            .{ "tests/components_headerless.zig", "./" },
            .{ "tests/components_high_ids.zig", "./" },
            .{ "tests/components_command_free.zig", "./" },
        } },
        .{ .name = "etch_preview", .about = "the Etch HTML tester", .sites = &.{} },
        .{ .name = "fragments", .about = "server-rendered fragments and their fallback", .sites = &.{} },
        .{ .name = "images", .about = "scroll offsets that late images and fonts clamp", .sites = &.{.{ "tests/navigation_images.zig", "/" }} },
        .{ .name = "layout", .about = "tracks, scroll regions and portable links", .sites = &.{ .{ "examples/tracks.zig", "./" }, .{ "tests/scroll_regions.zig", "./" } } },
        .{ .name = "media", .about = "pictures, sprites and fonts", .sites = &.{ .{ "examples/authoring/media.zig", "/" }, .{ "examples/authoring/media.zig", "./" } } },
        .{ .name = "navigation", .about = "routes, forms and their HTML fallback", .sites = &.{.{ "examples/navigation.zig", "/" }} },
        .{ .name = "preview", .about = "the preview archive and screenshots", .sites = &.{} },
        .{ .name = "session", .about = "sessions that stay in the browser", .sites = &.{ .{ "examples/tasks.zig", "/" }, .{ "tests/session_disclosures.zig", "/" } } },
        .{ .name = "slides", .about = "slides with and without scripts", .sites = &.{.{ "examples/slides.zig", "./" }} },
        .{ .name = "surface", .about = "embedded pages, fullscreen and pointer lock", .sites = &.{.{ "examples/surface.zig", "/" }} },
        .{ .name = "visibility", .about = "controls that show at some widths", .sites = &.{.{ "examples/visibility.zig", "/" }} },
    };
    const all = b.step("test-browser", "Run every browser suite in Chromium (needs -Dbrowser=true)");
    for (suites) |suite| {
        const step = b.step(b.fmt("test-browser-{s}", .{suite.name}), b.fmt("Check {s} in Chromium (needs -Dbrowser=true)", .{suite.about}));
        all.dependOn(step);
        const harness = loupe orelse {
            step.dependOn(&b.addFail(needs_browser).step);
            continue;
        };
        const run = b.addRunArtifact(b.addExecutable(.{ .name = b.fmt("test-browser-{s}", .{suite.name}), .root_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("tests/browser/{s}.zig", .{suite.name})),
            .target = b.graph.host,
            .optimize = optimize,
            .imports = &.{.{ .name = "loupe", .module = harness.module("loupe") }},
        }) }));
        run.setCwd(b.path("."));
        run.has_side_effects = true;
        for (suite.sites) |site| run.addDirectoryArg(componentSite(b, site[0], site[1], optimize));
        if (std.mem.eql(u8, suite.name, "navigation")) run.addArtifactArg(componentProbe(b, suite.sites[0][0], optimize));
        if (std.mem.eql(u8, suite.name, "etch_preview")) {
            const gen = b.addRunArtifact(b.addExecutable(.{ .name = "etch-preview-gen", .root_module = componentModule(b, b.path("tests/etch_preview_fixture.zig"), "scripts/etch_preview_gen.zig", b.graph.host, optimize) }));
            run.addDirectoryArg(gen.addOutputDirectoryArg("etch-preview"));
            gen.addArtifactArg(etch_tester);
        }
        if (std.mem.eql(u8, suite.name, "preview")) {
            const site = componentSite(b, "examples/navigation.zig", "./", optimize);
            run.addFileArg(previewArchive(b, site, b.path("examples/navigation.zig"), optimize));
            run.addDirectoryArg(previewScreenshots(b, harness, site, "1280,390", optimize));
            _ = run.addOutputDirectoryArg("mounted");
        }
        if (std.mem.eql(u8, suite.name, "fragments")) {
            const html = b.createModule(.{ .root_source_file = b.path("src/html.zig"), .target = b.graph.host, .optimize = optimize });
            const page = b.addRunArtifact(b.addExecutable(.{ .name = "response-blocks", .root_module = b.createModule(.{
                .root_source_file = b.path("examples/response_blocks.zig"),
                .target = b.graph.host,
                .optimize = optimize,
                .imports = &.{.{ .name = "html", .module = html }},
            }) }));
            run.addFileArg(page.captureStdOut(.{}));
        }
        step.dependOn(&run.step);
    }
}

const needs_browser = "this step needs -Dbrowser=true, which fetches the Chromium harness";

/// Packs a portable site and the entry point of its app into a ZIP file.
fn previewArchive(b: *std.Build, site: std.Build.LazyPath, source: std.Build.LazyPath, optimize: std.builtin.OptimizeMode) std.Build.LazyPath {
    const tool = b.addRunArtifact(b.addExecutable(.{ .name = "component-preview", .root_module = b.createModule(.{
        .root_source_file = b.path("scripts/component_preview.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    }) }));
    tool.addDirectoryArg(site);
    tool.addFileArg(source);
    return tool.addOutputFileArg("preview.zip");
}

/// Captures every page of a portable site at each width.
fn previewScreenshots(b: *std.Build, loupe: *std.Build.Dependency, site: std.Build.LazyPath, widths: []const u8, optimize: std.builtin.OptimizeMode) std.Build.LazyPath {
    const tool = b.addRunArtifact(b.addExecutable(.{ .name = "component-screenshots", .root_module = b.createModule(.{
        .root_source_file = b.path("scripts/component_screenshots.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .imports = &.{.{ .name = "loupe", .module = loupe.module("loupe") }},
    }) }));
    tool.addDirectoryArg(site);
    tool.addArg(widths);
    return tool.addOutputDirectoryArg("screenshots");
}
