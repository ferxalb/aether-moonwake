const std = @import("std");

/// Linux platform shims, one cohesive unit per file (see runtime/linux_pal_types.h for the shared records).
const linux_c_sources = [_][]const u8{
    "runtime/linux_pal_x11.c",
    "runtime/linux_pal_capture.c",
    "runtime/linux_pal_png.c",
    "runtime/linux_pal_mon.c",
    "runtime/linux_pal_input.c",
    "runtime/linux_pal_ax.c",
    "runtime/linux_pal_ax_walk.c",
    "runtime/linux_pal_ax_snapshot.c",
    "runtime/linux_pal_caps.c",
    "runtime/linux_overlay.c",
};

/// macOS Objective-C adapters, compiled against the real Apple SDK with ARC (see mac_pal_sck.h / mac_pal_appkit.h).
const macos_objc_sources = [_][]const u8{
    "runtime/mac_pal_sck.m",
    "runtime/mac_pal_appkit.m",
};
const macos_objc_flags = [_][]const u8{
    "-fobjc-arc",
    "-Wall",
    "-Wextra",
    "-Werror",
    "-mmacosx-version-min=15.0",
};
const macos_runtime_frameworks = [_][]const u8{
    "CoreFoundation",
    "CoreGraphics",
    "ApplicationServices",
    "ImageIO",
    "Security",
    "AudioToolbox",
    "CoreAudio",
    "ScreenCaptureKit",
    "CoreMedia",
    "CoreVideo",
};
const macos_abi_test_frameworks = macos_runtime_frameworks ++ [_][]const u8{
    "Foundation",
    "AppKit",
    "QuartzCore",
    "ServiceManagement",
    "AVFoundation",
};

// Pinned toolchain: Zig 0.17.1 (see AGENTS.md). Steps:
//   zig build                 static libmoonwake_core.a + include/moonwake_core.h into zig-out/
//   zig build test            unit, adversarial and ABI tests
//   zig build c-test          C consumer compiled against include/moonwake_core.h, linked to libmoonwake_core.a
//   zig build sim -- [args]   deterministic simulator (invariants, baseline comparison, traces)
//   zig build workloads -- [args]   task-driven workload simulator (revision 2 scheduler evaluation)
//   zig build replay -- f     replay a trace and print the command-stream hash
//   zig build bench -- [args] latency/throughput benchmarks (always ReleaseFast)
//   zig build test-pal        Linux PAL record layouts (C vs Zig) and PNG encoder, on any host
//   zig build check-linux     type-check the Linux runtime's Zig code from any host (no C headers needed)
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Stack protection needs libc for the guard symbols. Freestanding hosts can opt out.
    const ssp = b.option(bool, "stack-protector", "Build libmoonwake_core with stack protection (default: true)") orelse true;
    // Release archives strip debug information: it embeds absolute build paths and is not needed at run time.
    const strip: ?bool = b.option(bool, "strip", "Strip debug information from installed artifacts (default: false)");
    const core = b.addModule("moonwake", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        // Position-independent: hosts link it into PIE executables (the default of most Linux toolchains) and dylibs.
        .pic = true,
        .stack_protector = ssp,
        .link_libc = if (ssp) true else null,
    });

    // Zig's self-hosted x86_64 backend (the Debug default) cannot emit stack protection: SSP builds use LLVM.
    const use_llvm: ?bool = if (ssp) true else null;
    const lib = b.addLibrary(.{ .name = "moonwake_core", .root_module = core, .linkage = .static, .use_llvm = use_llvm });
    b.installArtifact(lib);
    b.installFile("include/moonwake_core.h", "include/moonwake_core.h");

    const unit = b.addTest(.{ .root_module = core, .use_llvm = use_llvm });
    const test_step = b.step("test", "Run core tests");
    test_step.dependOn(&b.addRunArtifact(unit).step);
    // The unit-test executable itself, for loops that must record every exit status.
    const test_bin = b.step("test-bin", "Install the unit-test executable as bin/unit_tests");
    test_bin.dependOn(&b.addInstallArtifact(unit, .{ .dest_sub_path = "unit_tests" }).step);

    // C consumer: proves the header and the library agree, from C.
    const c_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    c_mod.addCSourceFile(.{ .file = b.path("tests/c_abi_test.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    c_mod.addIncludePath(b.path("include"));
    c_mod.linkLibrary(lib);
    const c_exe = b.addExecutable(.{ .name = "c_abi_test", .root_module = c_mod });
    const c_step = b.step("c-test", "Build and run the C ABI consumer test");
    c_step.dependOn(&b.addRunArtifact(c_exe).step);
    test_step.dependOn(&b.addRunArtifact(c_exe).step);

    // Linux PAL seam on every host: C/Zig record layouts and the zlib PNG encoder (no X11 needed).
    const pal_mod = b.createModule(.{
        .root_source_file = b.path("tests/pal_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "pal_abi", .module = b.createModule(.{ .root_source_file = b.path("runtime/pal_abi.zig") }) }},
    });
    for ([_][]const u8{ "tests/c_pal_layout.c", "runtime/linux_pal_png.c" }) |src| {
        pal_mod.addCSourceFile(.{ .file = b.path(src), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    }
    pal_mod.linkSystemLibrary("z", .{});
    const pal_test = b.addTest(.{ .root_module = pal_mod, .use_llvm = true });
    const pal_step = b.step("test-pal", "Run Linux PAL layout and PNG encoder tests (any host)");
    pal_step.dependOn(&b.addRunArtifact(pal_test).step);
    test_step.dependOn(&b.addRunArtifact(pal_test).step);

    // Type-checks the Linux runtime's Zig code from any host: Linux-only branches are otherwise never analyzed off
    // Linux. Compiles Zig only (no C shims, no linking), so no X11, AT-SPI or D-Bus headers are needed.
    const linux_target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .gnu });
    const check_linux = b.addObject(.{
        .name = "check_linux",
        .root_module = b.createModule(.{
            .root_source_file = b.path("runtime/main.zig"),
            .target = linux_target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "moonwake", .module = b.createModule(.{
                .root_source_file = b.path("src/root.zig"),
                .target = linux_target,
                .optimize = optimize,
            }) }},
        }),
    });
    b.step("check-linux", "Type-check the Linux runtime's Zig code from any host (Zig only, no C headers)").dependOn(&check_linux.step);
    addMacosCheck(b, "check-macos-arm64", .aarch64, optimize, "Type-check macOS ARM64 Zig code from any host (Zig only, no Apple SDK)");
    addMacosCheck(b, "check-macos-x86_64", .x86_64, optimize, "Type-check macOS x86_64 Zig code from any host (Zig only, no Apple SDK)");

    // runtime (I/O allowed; never part of libmoonwake_core.a): the `moonwake` executable and libmoonwake.a for embedders.
    // Built on macOS (CoreGraphics/Accessibility/ImageIO/Security/AudioToolbox) and Linux (X11/XTest/XDamage/XShape/AT-SPI2).
    if (target.result.os.tag == .macos or target.result.os.tag == .linux) {
        const rt_mod = b.createModule(.{
            .root_source_file = b.path("runtime/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .link_libc = true,
            .imports = &.{.{ .name = "moonwake", .module = core }},
        });
        const capi_mod = b.createModule(.{
            .root_source_file = b.path("runtime/capi.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .link_libc = true,
            .pic = true,
            .imports = &.{.{ .name = "moonwake", .module = core }},
        });
        if (target.result.os.tag == .macos) {
            const sdk = std.zig.system.darwin.getSdk(b.allocator, b.graph.io, &target.result);
            for ([_]*std.Build.Module{ rt_mod, capi_mod }) |m| {
                m.linkSystemLibrary("objc", .{});
                for (macos_objc_sources) |src| {
                    m.addCSourceFile(.{ .file = b.path(src), .flags = &macos_objc_flags });
                }
                for (macos_runtime_frameworks) |fw| m.linkFramework(fw, .{});
                if (sdk) |root| {
                    m.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ root, "usr/include" }) });
                    m.addSystemFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ root, "System/Library/Frameworks" }) });
                    m.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ root, "usr/lib" }) });
                }
            }
        } else if (target.result.os.tag == .linux) {
            for ([_]*std.Build.Module{ rt_mod, capi_mod }) |m| {
                for (linux_c_sources) |src| {
                    m.addCSourceFile(.{ .file = b.path(src), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
                }
                for ([_][]const u8{ "x11", "xtst", "xdamage", "xfixes", "xext", "xcomposite", "atspi-2", "dbus-1", "gobject-2.0", "glib-2.0", "z" }) |syslib| {
                    m.linkSystemLibrary(syslib, .{});
                }
            }
        }
        const exe = b.addExecutable(.{ .name = "moonwake", .root_module = rt_mod, .use_llvm = true });
        b.installArtifact(exe);
        const run = b.addRunArtifact(exe);
        run.addPassthruArgs();
        b.step("run", "Run the moonwake CLI").dependOn(&run.step);
        const rt_lib = b.addLibrary(.{ .name = "moonwake", .root_module = capi_mod, .linkage = .static, .use_llvm = true });
        rt_lib.bundle_compiler_rt = true;
        b.installArtifact(rt_lib);
        b.installFile("include/moonwake.h", "include/moonwake.h");
        const rt_test = b.addTest(.{ .root_module = rt_mod, .use_llvm = true });
        const rt_step = b.step("test-runtime", "Run runtime tests");
        rt_step.dependOn(&b.addRunArtifact(rt_test).step);

        // Runtime C ABI consumer: proves include/moonwake.h and libmoonwake.a agree from C11.
        const rt_c_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
        rt_c_mod.addCSourceFile(.{ .file = b.path("tests/c_runtime_abi_test.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
        rt_c_mod.addIncludePath(b.path("include"));
        rt_c_mod.linkLibrary(rt_lib);
        const rt_c_exe = b.addExecutable(.{ .name = "c_runtime_abi_test", .root_module = rt_c_mod, .use_llvm = true });
        rt_step.dependOn(&b.addRunArtifact(rt_c_exe).step);

        // Native Apple SDK ABI conformance test (requires macOS SDK): verifies struct layouts, constants,
        // callback signatures, selector arity, BOOL encodings and ARC block copy/dispose behavior.
        if (target.result.os.tag == .macos) {
            const abi_exe = addMacosAbiTest(b, "macos_abi_test", target, optimize);
            const abi_step = b.step("test-macos-abi", "Build and run native Apple SDK ABI conformance tests");
            abi_step.dependOn(&b.addRunArtifact(abi_exe).step);
            rt_step.dependOn(&b.addRunArtifact(abi_exe).step);

            inline for (.{
                .{ "check-macos-abi-arm64", std.Target.Cpu.Arch.aarch64, "Compile Apple SDK ABI conformance test for ARM64 (no execution)" },
                .{ "check-macos-abi-x86_64", std.Target.Cpu.Arch.x86_64, "Compile Apple SDK ABI conformance test for x86_64 (no execution)" },
            }) |cfg| {
                const cross = b.resolveTargetQuery(.{ .cpu_arch = cfg[1], .os_tag = .macos });
                const cross_exe = addMacosAbiTest(b, cfg[0], cross, optimize);
                b.step(cfg[0], cfg[2]).dependOn(&cross_exe.step);
            }
        }

        const net_mod = b.createModule(.{
            .root_source_file = b.path("runtime/net.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "moonwake", .module = core }},
        });
        const ws_mod = b.createModule(.{
            .root_source_file = b.path("tests/ws_recovery_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{ .{ .name = "moonwake", .module = core }, .{ .name = "net", .module = net_mod } },
        });
        const ws_test = b.addTest(.{ .root_module = ws_mod, .use_llvm = true });
        const ws_step = b.step("test-ws", "Run deterministic mock WebSocket steering & recovery tests");
        ws_step.dependOn(&b.addRunArtifact(ws_test).step);
    }

    addTool(b, "sim", "sim/sim.zig", target, optimize, core, use_llvm, "Run the deterministic simulator");
    addTool(b, "workloads", "sim/workloads.zig", target, optimize, core, use_llvm, "Run the task-driven workload simulator");
    addTool(b, "replay", "tools/replay.zig", target, optimize, core, use_llvm, "Replay a trace and hash the command stream");
    const fast = b.addModule("moonwake_fast", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .stack_protector = ssp, // benchmark what ships
        .link_libc = if (ssp) true else null,
    });
    addTool(b, "bench", "bench/bench.zig", target, .ReleaseFast, fast, use_llvm, "Run benchmarks (ReleaseFast)");
    addTool(b, "bench-context", "bench/bench_context.zig", target, .ReleaseFast, fast, use_llvm, "Run context-engine benchmarks (ReleaseFast)");
}

fn addTool(b: *std.Build, name: []const u8, src: []const u8, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, core: *std.Build.Module, use_llvm: ?bool, desc: []const u8) void {
    const trace = b.createModule(.{ .root_source_file = b.path("tools/trace.zig"), .target = target, .optimize = optimize, .strip = core.strip });
    trace.addImport("moonwake", core);
    const exe = b.addExecutable(.{
        .name = name,
        .use_llvm = use_llvm,
        .root_module = b.createModule(.{
            .root_source_file = b.path(src),
            .target = target,
            .optimize = optimize,
            .strip = core.strip, // mixed strip settings across one executable crash the 0.17.1 compiler
            .imports = &.{ .{ .name = "moonwake", .module = core }, .{ .name = "trace", .module = trace } },
        }),
    });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step(name, desc).dependOn(&run.step);
}

fn addMacosAbiTest(b: *std.Build, name: []const u8, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    mod.addCSourceFile(.{ .file = b.path("tests/macos_abi_test.m"), .flags = &macos_objc_flags });
    for (macos_objc_sources) |src| {
        mod.addCSourceFile(.{ .file = b.path(src), .flags = &macos_objc_flags });
    }
    for (macos_abi_test_frameworks) |fw| mod.linkFramework(fw, .{});
    if (std.zig.system.darwin.getSdk(b.allocator, b.graph.io, &target.result)) |root| {
        mod.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ root, "usr/include" }) });
        mod.addSystemFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ root, "System/Library/Frameworks" }) });
        mod.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ root, "usr/lib" }) });
    }
    return b.addExecutable(.{ .name = name, .root_module = mod, .use_llvm = true });
}

fn addMacosCheck(b: *std.Build, step_name: []const u8, arch: std.Target.Cpu.Arch, optimize: std.builtin.OptimizeMode, desc: []const u8) void {
    const mac_target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .macos });
    const step = b.step(step_name, desc);
    const mac_core = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = mac_target,
        .optimize = optimize,
    });
    const targets = [_]struct { suffix: []const u8, src: []const u8, libc: bool }{
        .{ .suffix = "core", .src = "src/root.zig", .libc = false },
        .{ .suffix = "exe", .src = "runtime/main.zig", .libc = true },
        .{ .suffix = "lib", .src = "runtime/capi.zig", .libc = true },
    };
    for (targets) |t| {
        const mod = b.createModule(.{
            .root_source_file = b.path(t.src),
            .target = mac_target,
            .optimize = optimize,
            .link_libc = if (t.libc) true else null,
            .imports = if (t.libc) &.{.{ .name = "moonwake", .module = mac_core }} else &.{},
        });
        const obj = b.addObject(.{ .name = b.fmt("{s}_{s}", .{ step_name, t.suffix }), .root_module = mod });
        step.dependOn(&obj.step);
    }
    const core_test_obj = b.addTest(.{
        .name = b.fmt("{s}_core_tests", .{step_name}),
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = mac_target,
            .optimize = optimize,
        }),
        .emit_object = true,
    });
    const rt_test_obj = b.addTest(.{
        .name = b.fmt("{s}_rt_tests", .{step_name}),
        .root_module = b.createModule(.{
            .root_source_file = b.path("runtime/main.zig"),
            .target = mac_target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "moonwake", .module = mac_core }},
        }),
        .emit_object = true,
    });
    step.dependOn(&core_test_obj.step);
    step.dependOn(&rt_test_obj.step);
}
