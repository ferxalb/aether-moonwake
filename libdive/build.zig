const std = @import("std");

// Pinned toolchain: Zig 0.17.1 (see AGENTS.md). Steps:
//   zig build                 static libdive.a + include/dive.h into zig-out/
//   zig build test            unit, adversarial and ABI tests
//   zig build c-test          C consumer compiled against include/dive.h, linked to libdive.a
//   zig build sim -- [args]   deterministic simulator (invariants, baseline comparison, traces)
//   zig build workloads -- [args]   task-driven workload simulator (revision 2 scheduler evaluation)
//   zig build replay -- f     replay a trace and print the command-stream hash
//   zig build bench -- [args] latency/throughput benchmarks (always ReleaseFast)
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Stack protection needs libc for the guard symbols. Freestanding hosts can opt out.
    const ssp = b.option(bool, "stack-protector", "Build libdive with stack protection (default: true)") orelse true;
    const core = b.addModule("dive", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        // Position-independent: hosts link it into PIE executables (the default of most Linux toolchains) and dylibs.
        .pic = true,
        .stack_protector = ssp,
        .link_libc = if (ssp) true else null,
    });

    // Zig's self-hosted x86_64 backend (the Debug default) cannot emit stack protection: SSP builds use LLVM.
    const use_llvm: ?bool = if (ssp) true else null;
    const lib = b.addLibrary(.{ .name = "dive", .root_module = core, .linkage = .static, .use_llvm = use_llvm });
    b.installArtifact(lib);
    b.installFile("include/dive.h", "include/dive.h");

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

    // runtime (I/O allowed; never part of libdive.a): the `opendive` executable and libopendive.a for the
    // app. macOS only: it calls CoreGraphics, Accessibility, ImageIO, Security and AudioToolbox directly.
    if (target.result.os.tag == .macos) {
        const rt_mod = b.createModule(.{
            .root_source_file = b.path("runtime/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "dive", .module = core }},
        });
        // Explicit -Dtarget (release and universal builds) disables native SDK detection: add the SDK paths.
        const sdk = std.zig.system.darwin.getSdk(b.allocator, b.graph.io, &target.result);
        for ([_][]const u8{ "CoreFoundation", "CoreGraphics", "ApplicationServices", "ImageIO", "Security", "AudioToolbox" }) |fw| rt_mod.linkFramework(fw, .{});
        if (sdk) |root| {
            rt_mod.addSystemFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ root, "System/Library/Frameworks" }) });
            rt_mod.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ root, "usr/lib" }) });
        }
        const exe = b.addExecutable(.{ .name = "opendive", .root_module = rt_mod, .use_llvm = true });
        b.installArtifact(exe);
        const run = b.addRunArtifact(exe);
        run.addPassthruArgs();
        b.step("run", "Run the opendive CLI").dependOn(&run.step);
        // libopendive.a: the whole runtime (and the core's dive_* ABI) for embedders such as the macOS app.
        const capi_mod = b.createModule(.{
            .root_source_file = b.path("runtime/capi.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .pic = true,
            .imports = &.{.{ .name = "dive", .module = core }},
        });
        const rt_lib = b.addLibrary(.{ .name = "opendive", .root_module = capi_mod, .linkage = .static, .use_llvm = true });
        rt_lib.bundle_compiler_rt = true;
        b.installArtifact(rt_lib);
        b.installFile("include/opendive.h", "include/opendive.h");
        const rt_test = b.addTest(.{ .root_module = rt_mod, .use_llvm = true });
        const rt_step = b.step("test-runtime", "Run runtime tests (macOS)");
        rt_step.dependOn(&b.addRunArtifact(rt_test).step);
    }

    addTool(b, "sim", "sim/sim.zig", target, optimize, core, use_llvm, "Run the deterministic simulator");
    addTool(b, "workloads", "sim/workloads.zig", target, optimize, core, use_llvm, "Run the task-driven workload simulator");
    addTool(b, "replay", "tools/replay.zig", target, optimize, core, use_llvm, "Replay a trace and hash the command stream");
    addTool(b, "bench", "bench/bench.zig", target, .ReleaseFast, b.addModule("dive_fast", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .stack_protector = ssp, // benchmark what ships
        .link_libc = if (ssp) true else null,
    }), use_llvm, "Run benchmarks (ReleaseFast)");
}

fn addTool(b: *std.Build, name: []const u8, src: []const u8, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, core: *std.Build.Module, use_llvm: ?bool, desc: []const u8) void {
    const trace = b.createModule(.{ .root_source_file = b.path("tools/trace.zig"), .target = target, .optimize = optimize });
    trace.addImport("dive", core);
    const exe = b.addExecutable(.{ .name = name, .use_llvm = use_llvm, .root_module = b.createModule(.{
        .root_source_file = b.path(src),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "dive", .module = core }, .{ .name = "trace", .module = trace } },
    }) });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step(name, desc).dependOn(&run.step);
}
