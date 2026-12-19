//! Linux capabilities, confirmations, secrets stubs, app launching and microphone.
const std = @import("std");
const moonwake = @import("moonwake");
const sync = @import("sync.zig");
const overlay_x11 = @import("linux_overlay.zig");
const pal_abi = @import("pal_abi.zig");
const OdlRect = pal_abi.OdlRect;
const OdlWinInfo = pal_abi.OdlWinInfo;
const OdlAxNode = pal_abi.OdlAxNode;
const OdlAxWin = pal_abi.OdlAxWin;
const hub_linux = @import("linux.zig");

const echo = hub_linux.echo;
const Capabilities = hub_linux.Capabilities;
const odl_encode_png_bgra = hub_linux.odl_encode_png_bgra;
const odl_probe_capabilities = hub_linux.odl_probe_capabilities;
const asciiToKeysym = hub_linux.asciiToKeysym;
const macCodeToKeysym = hub_linux.macCodeToKeysym;

pub fn probeCapabilities() Capabilities {
    var caps: Capabilities = .{};
    odl_probe_capabilities(&caps);
    return caps;
}

pub fn formatCapabilitiesJson(buf: []u8) []const u8 {
    const c = probeCapabilities();
    return std.fmt.bufPrint(buf,
        \\{{"os":"linux","session":"{s}","x11":{},"xdamage":{},"xcomposite":{},"xtest":{},"xshape":{},"atspi_bus":{},"atspi_events":{},"portal_desktop":{},"portal_screencast":{},"portal_remote_desktop":{},"portal_screenshot":{},"pipewire_runtime":{},"window_capture":"{s}","compression":"zlib-png"}}
    , .{
        c.sessionName(),
        c.x11_available != 0,
        c.xdamage != 0,
        c.xcomposite != 0,
        c.xtest != 0,
        c.xshape != 0,
        c.atspi_bus != 0,
        c.atspi_events != 0,
        c.portal_desktop != 0,
        c.portal_screencast != 0,
        c.portal_remote_desktop != 0,
        c.portal_screenshot != 0,
        c.pipewire_runtime != 0,
        if (c.xcomposite != 0) "xcomposite" else if (c.x11_available != 0) "x11-clip" else "none",
    }) catch "{}";
}

pub fn confirmAlert(_: []const u8, _: []const u8, _: f64, _: anytype) bool {
    return false; // headless Linux defaults to deny unless UI/explicit confirmation approves
}

pub fn keychainLoad(_: []const u8, _: []u8) ?[]const u8 {
    return null;
}
pub fn keychainSave(_: []const u8, _: []const u8) bool {
    return false;
}
pub fn keychainDelete(_: []const u8) bool {
    return false;
}
pub fn screenRecordingGranted() bool {
    return true;
}
pub fn requestScreenRecording() bool {
    return true;
}

pub extern "c" var environ: [*:null]?[*:0]u8;
pub extern "c" fn posix_spawnp(
    pid: *std.c.pid_t,
    file: [*:0]const u8,
    file_actions: ?*const anyopaque,
    attrp: ?*const anyopaque,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]u8,
) c_int;

pub const DesktopAppEntry = struct { alias: []const u8, prog: [*:0]const u8 };
pub const allowed_desktop_apps = [_]DesktopAppEntry{
    .{ .alias = "calculator", .prog = "galculator" },
    .{ .alias = "galculator", .prog = "galculator" },
    .{ .alias = "gnome-calculator", .prog = "gnome-calculator" },
    .{ .alias = "kcalc", .prog = "kcalc" },
    .{ .alias = "textedit", .prog = "mousepad" },
    .{ .alias = "editor", .prog = "mousepad" },
    .{ .alias = "notepad", .prog = "mousepad" },
    .{ .alias = "mousepad", .prog = "mousepad" },
    .{ .alias = "gedit", .prog = "gedit" },
    .{ .alias = "kate", .prog = "kate" },
    .{ .alias = "chrome", .prog = "google-chrome" },
    .{ .alias = "chromium", .prog = "google-chrome" },
    .{ .alias = "google-chrome", .prog = "google-chrome" },
    .{ .alias = "chromium-browser", .prog = "chromium-browser" },
    .{ .alias = "firefox", .prog = "firefox" },
    .{ .alias = "libreoffice", .prog = "libreoffice" },
    .{ .alias = "nautilus", .prog = "nautilus" },
    .{ .alias = "thunar", .prog = "thunar" },
    .{ .alias = "evince", .prog = "evince" },
    .{ .alias = "eog", .prog = "eog" },
    .{ .alias = "gimp", .prog = "gimp" },
    .{ .alias = "vlc", .prog = "vlc" },
};

pub fn resolveAllowedDesktopApp(name: []const u8) ?[*:0]const u8 {
    const trimmed = std.mem.trim(u8, name, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > 64) return null;
    for (allowed_desktop_apps) |entry| {
        if (std.ascii.eqlIgnoreCase(trimmed, entry.alias)) return entry.prog;
    }
    return null;
}

/// Offers the launch allowlist's names to `best`, so "calculater" or "editr" still finds an allowed application.
/// Only programs installed on PATH are offered: a missing galculator must not hide an installed gnome-calculator.
pub fn listApps(best: *moonwake.app_name.Best) void {
    const path = std.mem.sliceTo(std.c.getenv("PATH") orelse return, 0);
    for (allowed_desktop_apps) |entry| {
        if (onPath(path, std.mem.span(entry.prog))) best.consider(entry.alias);
    }
}

/// PATH directories checked per program, so an absurd PATH cannot stall the aux worker.
const max_path_dirs = 64;

/// Whether `prog` is an executable file in one of `path`'s directories (relative entries are skipped).
fn onPath(path: []const u8, prog: []const u8) bool {
    var buf: [512]u8 = undefined;
    var it = std.mem.tokenizeScalar(u8, path, ':');
    var n: usize = 0;
    while (it.next()) |dir| : (n += 1) {
        if (n == max_path_dirs) return false;
        if (dir[0] != '/') continue;
        const full = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ dir, prog }, 0) catch continue;
        if (std.c.access(full, std.c.X_OK) == 0) return true;
    }
    return false;
}

test "onPath finds executables and skips relative or missing entries" {
    try std.testing.expect(onPath("relative:/nonexistent-dir:/bin", "sh"));
    try std.testing.expect(!onPath("/nonexistent-dir", "sh"));
    try std.testing.expect(!onPath("bin", "sh"));
    try std.testing.expect(!onPath("/bin", "moonwake-no-such-program"));
    try std.testing.expect(!onPath("", "sh"));
}

/// Applications launched by openApp, reaped with WNOHANG so exited ones never linger as zombies in a long-lived
/// service. Only these PIDs are waited on (an embedder's own children are never touched). Bounded: when every slot
/// holds a live application, further launches are refused rather than leaking untracked children.
pub const max_launched = 64;
pub var launched: [max_launched]std.c.pid_t = @splat(0);
pub var launched_mu: sync.Mutex = .{};

extern "c" fn posix_spawn_file_actions_init(fa: *anyopaque) c_int;
extern "c" fn posix_spawn_file_actions_destroy(fa: *anyopaque) c_int;
extern "c" fn posix_spawn_file_actions_addopen(fa: *anyopaque, fd: c_int, path: [*:0]const u8, oflag: c_int, mode: c_uint) c_int;

pub fn reapLaunchedLocked() ?usize {
    var free: ?usize = null;
    for (&launched, 0..) |*p, i| {
        if (p.* > 0) {
            var status: c_int = 0;
            while (true) {
                const r = std.c.waitpid(p.*, &status, std.c.W.NOHANG);
                if (r < 0 and std.c._errno().* == @backingInt(std.c.E.INTR)) continue;
                if (r == p.* or r < 0) p.* = 0;
                break;
            }
        }
        if (p.* == 0 and free == null) free = i;
    }
    return free;
}

/// Reap exited applications started by openApp (called on every launch; cheap and non-blocking).
pub fn reapLaunched() void {
    launched_mu.lock();
    defer launched_mu.unlock();
    _ = reapLaunchedLocked();
}

/// Launch a registered Linux desktop GUI application from the explicit allowlist (never arbitrary PATH commands).
pub fn openApp(name: []const u8, _: u64) bool {
    const prog = resolveAllowedDesktopApp(name) orelse return false;
    launched_mu.lock();
    defer launched_mu.unlock();
    const slot = reapLaunchedLocked() orelse return false;
    // The app never inherits our stdio (MCP speaks on stdout): without all three redirections, nothing is launched.
    var fa: [256]u8 align(16) = undefined;
    if (posix_spawn_file_actions_init(&fa) != 0) return false;
    defer _ = posix_spawn_file_actions_destroy(&fa);
    if (!addNullStdio(&fa, posix_spawn_file_actions_addopen)) return false;
    const fa_ptr: ?*const anyopaque = &fa;
    const argv = [_:null]?[*:0]const u8{ prog, null };
    var pid: std.c.pid_t = 0;
    if (posix_spawnp(&pid, prog, fa_ptr, null, &argv, environ) != 0) return false;
    launched[slot] = pid;
    return true;
}

/// Redirect stdin, stdout and stderr to /dev/null; false when any redirection could not be recorded.
fn addNullStdio(fa: *[256]u8, comptime addopen: anytype) bool {
    const fds = [_]c_int{ 0, 1, 2 };
    const flags = [_]c_int{ 0, 1, 1 }; // O_RDONLY, O_WRONLY
    for (fds, flags) |fd, fl| if (addopen(fa, fd, "/dev/null", fl, 0) != 0) return false;
    return true;
}

test "launch is refused when any stdio redirection cannot be recorded" {
    const Fake = struct {
        var fail_fd: c_int = -1;
        fn addopen(_: *anyopaque, fd: c_int, _: [*:0]const u8, _: c_int, _: c_uint) callconv(.c) c_int {
            return if (fd == fail_fd) @backingInt(std.c.E.NOMEM) else 0;
        }
    };
    var fa: [256]u8 align(16) = undefined;
    Fake.fail_fd = -1;
    try std.testing.expect(addNullStdio(&fa, Fake.addopen));
    for ([_]c_int{ 0, 1, 2 }) |fd| {
        Fake.fail_fd = fd;
        try std.testing.expect(!addNullStdio(&fa, Fake.addopen));
    }
}

test "launch allowlist resolves aliases and refuses arbitrary commands" {
    try std.testing.expectEqualStrings("galculator", std.mem.span(resolveAllowedDesktopApp(" Calculator ").?));
    try std.testing.expectEqualStrings("mousepad", std.mem.span(resolveAllowedDesktopApp("editor").?));
    try std.testing.expect(resolveAllowedDesktopApp("sh") == null);
    try std.testing.expect(resolveAllowedDesktopApp("/usr/bin/galculator") == null);
    try std.testing.expect(resolveAllowedDesktopApp("galculator --help") == null);
    try std.testing.expect(resolveAllowedDesktopApp("") == null);
}

pub const Mic = struct {
    level: std.atomic.Value(u32) = .init(0),
    pub fn init(_: std.mem.Allocator, _: u32) !Mic {
        return .{};
    }
    pub fn start(_: *Mic) !void {
        return error.Unsupported;
    }
    pub fn stop(_: *Mic) void {}
    pub fn write(_: *Mic, _: []const u8) void {}
    pub fn read(_: *Mic, _: []u8) usize {
        return 0;
    }
};

// ------------------------------------------------------------------------------------------------ unit tests

test "linux keymap covers all portable key codes" {
    const testing = std.testing;
    try testing.expectEqual(@as(u32, 'a'), macCodeToKeysym(0x00));
    try testing.expectEqual(@as(u32, 's'), macCodeToKeysym(0x01));
    try testing.expectEqual(@as(u32, 'c'), macCodeToKeysym(0x08));
    try testing.expectEqual(@as(u32, 'v'), macCodeToKeysym(0x09));
    try testing.expectEqual(@as(u32, 'z'), macCodeToKeysym(0x06));
    try testing.expectEqual(@as(u32, '0'), macCodeToKeysym(0x1D));
    try testing.expectEqual(@as(u32, '9'), macCodeToKeysym(0x19));
    try testing.expectEqual(@as(u32, 0xFF0D), macCodeToKeysym(0x24)); // Return
    try testing.expectEqual(@as(u32, 0xFF50), macCodeToKeysym(0x73)); // Home
    try testing.expectEqual(@as(u32, 0xFF57), macCodeToKeysym(0x77)); // End
    try testing.expectEqual(@as(u32, 0xFF55), macCodeToKeysym(0x74)); // PageUp
    try testing.expectEqual(@as(u32, 0xFF56), macCodeToKeysym(0x79)); // PageDown
    try testing.expectEqual(@as(u32, 0xFFFF), macCodeToKeysym(0x75)); // ForwardDelete
    try testing.expectEqual(@as(u32, 0xFFBE), macCodeToKeysym(0x7A)); // F1
    try testing.expectEqual(@as(u32, 0xFFC9), macCodeToKeysym(0x6F)); // F12
    try testing.expectEqual(@as(u32, '!'), asciiToKeysym('!'));
    try testing.expectEqual(@as(u32, '@'), asciiToKeysym('@'));
}

test "zlib PNG encoder compresses UI frame far smaller than raw pixels" {
    const testing = std.testing;
    const w: u32 = 320;
    const h: u32 = 240;
    const bgra = try testing.allocator.alloc(u8, w * h * 4);
    defer testing.allocator.free(bgra);
    @memset(bgra, 0xE8);
    // Draw a dark button box in the center
    var y: u32 = 80;
    while (y < 140) : (y += 1) {
        @memset(bgra[(y * w + 100) * 4 .. (y * w + 220) * 4], 0x30);
    }
    const scratch = try testing.allocator.alloc(u8, (1 + w * 3) * h);
    defer testing.allocator.free(scratch);
    const out = try testing.allocator.alloc(u8, 256 * 1024);
    defer testing.allocator.free(out);
    const n = odl_encode_png_bgra(bgra.ptr, w * 4, w, h, scratch.ptr, scratch.len, out.ptr, out.len);
    try testing.expect(n > 64);
    try testing.expect(n < 4096); // >50x compression vs 230 KB uncompressed RGB!
    try testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", out[0..8]);
}

test {
    _ = overlay_x11;
    _ = echo;
}
