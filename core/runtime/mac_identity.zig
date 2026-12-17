//! macOS process identity. macOS charges privacy permissions (Accessibility, Screen Recording) to the *responsible*
//! process, which for a command-line tool is the terminal or client application that started it. At start-up the
//! CLI re-executes itself once with responsibility disclaimed, so macOS attributes the permissions to AETHER Moonwake (the
//! `Moonwake.app` bundle when installed from a release) instead of to whichever app launched it. The parent stays as
//! a thin waiter: it shares the terminal, forwards signals that did not come from the terminal and returns the
//! child's exit status. Every failure falls back to running in-process, which is the old behaviour.
const std = @import("std");
const c = std.c;

/// Set in the child's environment; its presence means this process already owns its permissions.
pub const marker = "MOONWAKE_RESPONSIBLE";
const marker_entry = marker ++ "=1";
/// Upper bound on environment entries copied to the child (a larger environment runs in-process instead).
const max_env = 4096;
const path_max = 1024;

extern "c" fn _NSGetExecutablePath(buf: [*]u8, size: *u32) c_int;
extern "c" fn realpath(path: [*:0]const u8, resolved: [*]u8) ?[*:0]u8;
extern "c" fn posix_spawnattr_init(attr: *?*anyopaque) c_int;
extern "c" fn posix_spawnattr_destroy(attr: *?*anyopaque) c_int;
extern "c" fn posix_spawn(
    pid: *c.pid_t,
    path: [*:0]const u8,
    actions: ?*const anyopaque,
    attr: ?*const ?*anyopaque,
    argv: [*:null]const ?[*:0]const u8,
    env: [*:null]const ?[*:0]const u8,
) c_int;
extern "c" var environ: [*:null]?[*:0]u8;

/// Real path of the running executable (symlinks such as `<prefix>/bin/moonwake` resolved).
pub fn selfPath(buf: *[path_max]u8) ?[:0]const u8 {
    var raw: [path_max]u8 = undefined;
    var size: u32 = raw.len;
    if (_NSGetExecutablePath(&raw, &size) != 0) return null;
    const p = realpath(@ptrCast(&raw), buf) orelse return null;
    return std.mem.span(p);
}

/// The `.app` bundle that contains `exe` (`X.app/Contents/MacOS/<name>`), or null for a bare binary.
pub fn bundleOf(exe: []const u8) ?[]const u8 {
    const macos_dir = std.fs.path.dirname(exe) orelse return null;
    if (!std.mem.eql(u8, std.fs.path.basename(macos_dir), "MacOS")) return null;
    const contents = std.fs.path.dirname(macos_dir) orelse return null;
    if (!std.mem.eql(u8, std.fs.path.basename(contents), "Contents")) return null;
    const bundle = std.fs.path.dirname(contents) orelse return null;
    const name = std.fs.path.basename(bundle);
    if (!std.mem.endsWith(u8, name, ".app") or name.len <= ".app".len) return null;
    return bundle;
}

var child_pid: std.atomic.Value(c.pid_t) = .init(0);

/// Forwards signals sent by another process (an MCP client stopping us, `kill`) to the child. Terminal-generated
/// signals (Ctrl+C, Ctrl+\, hang-up of the tty: si_pid 0) already reach the child through the shared process group,
/// so they are not sent twice; the waiter itself ignores them and exits when the child does.
fn forward(sig: c.SIG, info: *const c.siginfo_t, _: ?*anyopaque) callconv(.c) void {
    const pid = child_pid.load(.monotonic);
    if (pid > 0 and info.pid != 0) _ = c.kill(pid, sig);
}

const forwarded = [_]c.SIG{ c.SIG.INT, c.SIG.TERM, c.SIG.HUP, c.SIG.QUIT };

/// Re-executes this binary with responsibility disclaimed and waits for it. Returns the exit status to use, or null
/// when the caller should continue in-process (already responsible, opted out, or the re-exec is unavailable).
pub fn becomeResponsible(gpa: std.mem.Allocator, argv_in: []const [*:0]const u8) ?u8 {
    if (c.getenv(marker) != null) return null;
    if (argv_in.len == 0) return null;
    var pbuf: [path_max]u8 = undefined;
    const exe = selfPath(&pbuf) orelse return null;
    // Private but long-stable libsystem entry point (macOS 10.14+), resolved at run time so a missing symbol only
    // disables the re-exec.
    const sym = c.dlsym(@ptrFromInt(@as(usize, @bitCast(@as(isize, -2)))), "responsibility_spawnattrs_setdisclaim") orelse return null;
    const setDisclaim: *const fn (*?*anyopaque, c_int) callconv(.c) c_int = @ptrCast(@alignCast(sym));

    var n_env: usize = 0;
    while (environ[n_env] != null) : (n_env += 1) if (n_env >= max_env) return null;
    const envp = gpa.alloc(?[*:0]const u8, n_env + 2) catch return null;
    defer gpa.free(envp);
    for (0..n_env) |k| envp[k] = environ[k];
    envp[n_env] = marker_entry;
    envp[n_env + 1] = null;

    const argv = gpa.alloc(?[*:0]const u8, argv_in.len + 1) catch return null;
    defer gpa.free(argv);
    argv[0] = exe.ptr; // the real path, so later self-spawns (the service) find the same binary
    for (argv_in[1..], 1..) |a, k| argv[k] = a;
    argv[argv_in.len] = null;

    var attr: ?*anyopaque = null;
    if (posix_spawnattr_init(&attr) != 0) return null;
    defer _ = posix_spawnattr_destroy(&attr);
    if (setDisclaim(&attr, 1) != 0) return null;

    var act: c.Sigaction = .{ .handler = .{ .sigaction = forward }, .mask = std.mem.zeroes(c.sigset_t), .flags = c.SA.SIGINFO | c.SA.RESTART };
    for (forwarded) |s| _ = c.sigaction(s, &act, null);
    var pid: c.pid_t = 0;
    if (posix_spawn(&pid, exe.ptr, null, &attr, @ptrCast(argv.ptr), @ptrCast(envp.ptr)) != 0) {
        var dfl: c.Sigaction = .{ .handler = .{ .handler = c.SIG.DFL }, .mask = std.mem.zeroes(c.sigset_t), .flags = 0 };
        for (forwarded) |s| _ = c.sigaction(s, &dfl, null);
        return null;
    }
    child_pid.store(pid, .monotonic);
    return waitChild(pid);
}

fn waitChild(pid: c.pid_t) u8 {
    var status: c_int = 0;
    while (c.waitpid(pid, &status, 0) != pid) {
        if (c._errno().* != @intFromEnum(c.E.INTR)) return 3;
    }
    const st: u32 = @bitCast(status);
    const sig: u32 = st & 0x7f;
    if (sig == 0) return @intCast((st >> 8) & 0xff); // exited
    // Killed by a signal: die the same way so the shell reports it faithfully.
    var dfl: c.Sigaction = .{ .handler = .{ .handler = c.SIG.DFL }, .mask = std.mem.zeroes(c.sigset_t), .flags = 0 };
    const s = std.enums.fromInt(c.SIG, sig) orelse return @as(u8, 128) | @as(u8, @intCast(sig));
    _ = c.sigaction(s, &dfl, null);
    _ = c.raise(s);
    return @as(u8, 128) | @as(u8, @intCast(sig));
}

test "bundleOf finds the enclosing app bundle" {
    const t = std.testing;
    try t.expectEqualStrings("/u/lib/moonwake/Moonwake.app", bundleOf("/u/lib/moonwake/Moonwake.app/Contents/MacOS/moonwake").?);
    try t.expect(bundleOf("/u/.local/bin/moonwake") == null);
    try t.expect(bundleOf("/u/X/Contents/MacOS/moonwake") == null);
    try t.expect(bundleOf("/.app/Contents/MacOS/moonwake") == null);
    try t.expect(bundleOf("moonwake") == null);
}
