//! `moonwake doctor` and `moonwake bench`: platform readiness, capture/accessibility timings and latency percentiles.
const std = @import("std");
const builtin = @import("builtin");
const moonwake = @import("moonwake");
const rtm = @import("runtime.zig");
const mac = @import("platform.zig");
const sync = @import("sync.zig");
const io = @import("stdio.zig");
const identity = @import("mac_identity.zig");

/// Platform readiness for local (model-free) desktop work. On Linux the answers come from the capability probe
/// (an X11/XWayland display for capture and input, the AT-SPI 2 bus for accessibility); on macOS from the
/// Accessibility and Screen Recording permissions.
pub const Readiness = struct { ax: bool, screen: bool, ax_hint: []const u8, screen_hint: []const u8 };

pub fn readiness() Readiness {
    if (builtin.os.tag == .linux) {
        const c = mac.impl.probeCapabilities();
        return .{
            .ax = c.atspi_bus != 0,
            .screen = c.x11_available != 0,
            .ax_hint = "AT-SPI 2 bus not reachable: install at-spi2-core and run inside a D-Bus desktop session",
            .screen_hint = if (c.session_type == 3) "native Wayland without XWayland is not supported for capture or input" else "no X11 display: set DISPLAY (X11 or XWayland session)",
        };
    }
    return .{
        .ax = mac.Ax.trusted(),
        .screen = mac.screenRecordingGranted(),
        .ax_hint = "grant Accessibility (moonwake permissions)",
        .screen_hint = "grant Screen Recording (moonwake permissions)",
    };
}

/// Which identity macOS charges the permissions to: the AETHER Moonwake app bundle, or a bare binary (development builds),
/// and whether this process holds them itself or borrows them from the app that launched it.
fn printIdentity() void {
    var pb: [1024]u8 = undefined;
    const exe = identity.selfPath(&pb) orelse "";
    const own = std.c.getenv(identity.marker) != null;
    if (identity.bundleOf(exe)) |b| {
        io.print(1, "  permissions for:   {s}{s}\n", .{ std.fs.path.basename(b), if (own) "" else " (inherited from the launching app)" });
    } else {
        io.print(1, "  permissions for:   moonwake (bare binary{s}; macOS may ask again after each rebuild)\n", .{if (own) "" else ", inherited from the launching app"});
    }
}

pub fn doctor(gpa: std.mem.Allocator, width: u32, key: bool) u8 {
    const r = readiness();
    io.print(1, "moonwake {s} ({s}-{s}, {s})\n", .{ rtm.version, @tagName(builtin.cpu.arch), @tagName(builtin.os.tag), @tagName(builtin.mode) });
    var cap_buf: [1024]u8 = undefined;
    io.print(1, "  capabilities:      {s}\n", .{mac.formatCapabilitiesJson(&cap_buf)});
    if (builtin.os.tag == .macos) printIdentity();
    if (r.ax) io.print(1, "  accessibility:     ok\n", .{}) else io.print(1, "  accessibility:     NOT available ({s})\n", .{r.ax_hint});
    if (r.screen) io.print(1, "  screen capture:    ok\n", .{}) else io.print(1, "  screen capture:    NOT available ({s})\n", .{r.screen_hint});
    io.print(1, "  api key:           {s}\n", .{if (key) "configured (model escalation enabled)" else "not configured (optional: local commands, desk, observe, find and MCP local tools work without it)"});
    if (!r.screen) {
        io.print(1, "result: NOT READY for desktop control\n", .{});
        return 1;
    }
    const d = mac.Display.main(width);
    io.print(1, "  model space:       {d}x{d}\n", .{ d.model_w, d.model_h });
    var cap = mac.Capturer.init(gpa, d) catch {
        io.print(1, "  capture:           FAILED to initialise\nresult: NOT READY\n", .{});
        return 1;
    };
    defer cap.deinit(gpa);
    const t0 = sync.now();
    cap.capture() catch {
        io.print(1, "  capture:           FAILED\nresult: NOT READY\n", .{});
        return 1;
    };
    const t1 = sync.now();
    const jbuf = gpa.alloc(u8, 4 * 1024 * 1024) catch return 1;
    defer gpa.free(jbuf);
    const j = cap.encode(.jpeg, 0.8, jbuf);
    const t2 = sync.now();
    io.print(1, "  capture+scale:     {d:.1} ms (first frame, includes setup)\n", .{@as(f64, @floatFromInt(t1 - t0)) / 1e6});
    io.print(1, "  encode ({s}): {d:.1} ms, {d} KB\n", .{ mac.Capturer.default_mime, @as(f64, @floatFromInt(t2 - t1)) / 1e6, if (j) |x| x.len / 1024 else 0 });
    if (r.ax) {
        var a = mac.Ax.init(gpa, 1024) catch return 1;
        defer {
            if (@hasDecl(mac.Ax, "deinit")) a.deinit();
            if (@hasField(mac.Ax, "tmp")) gpa.free(a.tmp);
            gpa.free(a.nodes);
        }
        const t3 = sync.now();
        a.snapshot(400 * std.time.ns_per_ms) catch {};
        const t4 = sync.now();
        io.print(1, "  ax snapshot:       {d:.1} ms, {d} elements ({s}){s}\n", .{ @as(f64, @floatFromInt(t4 - t3)) / 1e6, a.n, a.appName(), if (a.timed_out) " [budget hit]" else "" });
    }
    var tap: mac.Tap = .{ .on_input = struct {
        fn cb(_: ?*anyopaque, _: mac.TapEvent) void {}
    }.cb, .ctx = null };
    tap.start();
    defer tap.stop();
    io.print(1, "  takeover tap:      {s}\n", .{if (tap.usingTap()) "active" else "unavailable (human takeover detection degraded)"});
    const ready = r.ax and r.screen;
    io.print(1, "result: {s}\n", .{if (ready) "ready for local desktop control" else "NOT READY (see above)"});
    return if (ready) 0 else 1;
}

pub fn bench(gpa: std.mem.Allocator, width: u32, runs: u32) u8 {
    const d = mac.Display.main(width);
    var cap = mac.Capturer.init(gpa, d) catch return 1;
    defer cap.deinit(gpa);
    const jbuf = gpa.alloc(u8, 4 * 1024 * 1024) catch return 1;
    defer gpa.free(jbuf);
    const tiles = ((d.model_w + 15) / 16) * ((d.model_h + 15) / 16);
    const dirty = gpa.alloc(u8, tiles) catch return 1;
    defer gpa.free(dirty);
    const n = @max(runs, 3);
    const cap_ns = gpa.alloc(u64, n) catch return 1;
    defer gpa.free(cap_ns);
    const diff_ns = gpa.alloc(u64, n) catch return 1;
    defer gpa.free(diff_ns);
    const enc_ns = gpa.alloc(u64, n) catch return 1;
    defer gpa.free(enc_ns);
    const ax_ns = gpa.alloc(u64, n) catch return 1;
    defer gpa.free(ax_ns);
    var bytes: u64 = 0;
    cap.capture() catch return 1; // warm-up
    var a = mac.Ax.init(gpa, 1024) catch return 1;
    defer {
        if (@hasDecl(mac.Ax, "deinit")) a.deinit();
        if (@hasField(mac.Ax, "tmp")) gpa.free(a.tmp);
        gpa.free(a.nodes);
    }
    const ax_ok = mac.Ax.trusted();
    var ax_elems: usize = 0;
    for (0..n) |k| {
        const t0 = sync.now();
        cap.capture() catch return 1;
        const t1 = sync.now();
        _ = moonwake.framediff.diffTiles(cap.previous(), cap.current(), d.model_w, d.model_h, cap.stride, 16, dirty);
        const t2 = sync.now();
        const j = cap.encode(.jpeg, 0.8, jbuf);
        const t3 = sync.now();
        bytes += if (j) |x| x.len else 0;
        cap_ns[k] = t1 - t0;
        diff_ns[k] = t2 - t1;
        enc_ns[k] = t3 - t2;
        if (ax_ok) {
            const t4 = sync.now();
            a.snapshot(400 * std.time.ns_per_ms) catch {};
            ax_ns[k] = sync.now() - t4;
            ax_elems = a.n;
        } else ax_ns[k] = 0;
    }
    io.print(1, "moonwake bench — {d} runs, model space {d}x{d}, {s}\n", .{ n, d.model_w, d.model_h, @tagName(@import("builtin").mode) });
    report("capture+scale", cap_ns);
    report("tile diff (SIMD)", diff_ns);
    report(mac.Capturer.default_mime, enc_ns);
    if (ax_ok) report("ax snapshot", ax_ns);
    if (builtin.os.tag == .macos) {
        // Window-server list: what the macOS window monitor pays per poll.
        var wl_ns = gpa.alloc(u64, n) catch return 1;
        var wins: usize = 0;
        for (0..n) |k| {
            const t0 = sync.now();
            wins = mac.impl.windowCount();
            wl_ns[k] = sync.now() - t0;
        }
        report("window list", wl_ns);
        io.print(1, "  application windows listed: {d}\n", .{wins});
    }
    io.print(1, "  mean encoded size ({s}): {d} KB; ax elements: {d}\n", .{ mac.Capturer.default_mime, bytes / n / 1024, ax_elems });
    return 0;
}

fn report(name: []const u8, xs: []u64) void {
    std.mem.sort(u64, xs, {}, std.sort.asc(u64));
    const p = struct {
        fn at(v: []const u64, q: f64) f64 {
            const idx: usize = @min(v.len - 1, @as(usize, @intFromFloat(@ceil(q * @as(f64, @floatFromInt(v.len))))) -| 1);
            return @as(f64, @floatFromInt(v[idx])) / 1e6;
        }
    };
    io.print(1, "  {s:<18} p50 {d:7.2} ms  p95 {d:7.2} ms  max {d:7.2} ms\n", .{ name, p.at(xs, 0.5), p.at(xs, 0.95), @as(f64, @floatFromInt(xs[xs.len - 1])) / 1e6 });
}
