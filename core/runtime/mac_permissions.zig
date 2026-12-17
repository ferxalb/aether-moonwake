//! `moonwake permissions` on macOS. Asks for Accessibility, then Screen Recording, for AETHER Moonwake itself (see
//! mac_identity.zig). On a terminal it opens the matching System Settings pane and waits, bounded, until the switch
//! is on. macOS reports a new Screen Recording grant only to processes started after it, so progress is read from
//! a fresh `moonwake permissions status` probe each poll, and a running service is restarted at the end so it
//! picks the grants up. No terminal restart is needed.
//!
//! macOS may decline to show the Screen Recording prompt for an app that is not signed with an Apple Developer ID
//! (tccd logs "does not allow prompting"), and it then does not list the app either: requesting is not enough. So
//! the app is also revealed in Finder, and the user adds it to the list by dragging it there or with +.
const std = @import("std");
const c = std.c;
const mac = @import("platform.zig");
const io = @import("stdio.zig");
const sync = @import("sync.zig");
const identity = @import("mac_identity.zig");
const service = @import("service.zig");

const wait_limit_ns: u64 = 10 * 60 * std.time.ns_per_s;
const poll_ns: u64 = 1 * std.time.ns_per_s;
const probe_timeout_ns: u64 = 5 * std.time.ns_per_s;
const pane_ax = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility";
const pane_sc = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture";

pub const State = struct { ax: bool, sc: bool };

/// Exit status of `moonwake permissions status`: 0 when both are granted, bit 0 set when Accessibility is missing,
/// bit 1 set when Screen Recording is missing.
pub fn code(s: State) u8 {
    return @as(u8, if (s.ax) 0 else 1) | @as(u8, if (s.sc) 0 else 2);
}

pub fn fromCode(rc: u8) ?State {
    if (rc > 3) return null;
    return .{ .ax = rc & 1 == 0, .sc = rc & 2 == 0 };
}

fn printState(s: State) void {
    io.print(1, "accessibility: {s}\nscreen recording: {s}\n", .{ word(s.ax), word(s.sc) });
}

fn word(ok: bool) []const u8 {
    return if (ok) "granted" else "not granted";
}

/// `moonwake permissions status`: report without prompting.
pub fn status() u8 {
    const s: State = .{ .ax = mac.Ax.trusted(), .sc = mac.screenRecordingGranted() };
    printState(s);
    return code(s);
}

/// `moonwake permissions`: prompt, and when `interactive` (stdout is a terminal) guide and wait.
pub fn request(interactive: bool) u8 {
    var s: State = .{ .ax = mac.Ax.requestTrust(), .sc = mac.screenRecordingGranted() };
    if (s.ax and s.sc) {
        printState(s);
        return 0;
    }
    var pb: [1024]u8 = undefined;
    const exe = identity.selfPath(&pb) orelse "moonwake";
    const target = identity.bundleOf(exe) orelse exe; // what the user adds to the list
    const name = std.fs.path.basename(target);
    if (!interactive) {
        if (!s.sc) s.sc = mac.requestScreenRecording(); // shows the system prompt where macOS allows it
        printState(s);
        io.print(1, "turn on \"{s}\" in System Settings > Privacy & Security, then run: moonwake permissions status\n", .{name});
        if (!s.sc) io.print(1, "if it is not listed under Screen & System Audio Recording, add it with +: {s}\n", .{target});
        return code(s);
    }
    io.print(1, "AETHER Moonwake needs two macOS permissions. They belong to \"{s}\", not to your terminal.\n", .{name});
    io.print(1, "If macOS offers \"Quit & Reopen\", choose Later: AETHER Moonwake picks the change up by itself.\n\n", .{});
    var asked_sc = false;
    if (!s.ax) {
        step("Accessibility", "Accessibility", name);
        openUrl(pane_ax);
    } else {
        askScreen(target, name);
        asked_sc = true;
    }
    const deadline = sync.now() + wait_limit_ns;
    while (sync.now() < deadline) {
        sync.sleepNs(poll_ns);
        const p = probe() orelse continue;
        if (p.ax and !s.ax) io.print(1, "  accessibility:    granted\n", .{});
        if (p.sc and !s.sc) io.print(1, "  screen recording: granted\n", .{});
        s = p;
        if (s.ax and !s.sc and !asked_sc) {
            askScreen(target, name);
            asked_sc = true;
        }
        if (s.ax and s.sc) {
            service.stopRunning(); // a running service was started without them; the next call starts a new one
            io.print(1, "\nAETHER Moonwake is ready. Check with: moonwake doctor\n", .{});
            return 0;
        }
    }
    io.print(1, "\nStopped waiting after {d} minutes. Run moonwake permissions again when ready.\n", .{wait_limit_ns / (60 * std.time.ns_per_s)});
    printState(s);
    return code(s);
}

fn askScreen(target: []const u8, name: []const u8) void {
    if (mac.requestScreenRecording()) return; // shows the system prompt where macOS allows it
    step("Screen Recording", "Screen & System Audio Recording", name);
    io.print(1, "   If \"{s}\" is not in the list, drag it there from the Finder window that opens, or press + and choose\n", .{name});
    io.print(1, "   {s}\n", .{target});
    openUrl(pane_sc);
    reveal(target); // after the pane, so the Finder window is in front of it
}

/// Selects `path` in a Finder window.
fn reveal(path: []const u8) void {
    var buf: [1024:0]u8 = undefined;
    if (path.len >= buf.len) return;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const argv = [_:null]?[*:0]const u8{ "/usr/bin/open", "-R", buf[0..path.len :0], null };
    const pid = spawn("/usr/bin/open", &argv, true) orelse return;
    _ = reap(pid, probe_timeout_ns);
}

fn step(what: []const u8, pane: []const u8, name: []const u8) void {
    io.print(1, "-> {s}: turn on \"{s}\" in System Settings > Privacy & Security > {s}.\n", .{ what, name, pane });
    io.print(1, "   Opening System Settings... waiting (Ctrl+C to stop)\n", .{});
}

extern "c" var environ: [*:null]?[*:0]u8;

fn spawn(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, quiet: bool) ?c.pid_t {
    var fa: c.posix_spawn_file_actions_t = undefined;
    if (c.posix_spawn_file_actions_init(&fa) != 0) return null;
    defer _ = c.posix_spawn_file_actions_destroy(&fa);
    _ = c.posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", 0, 0);
    if (quiet) {
        _ = c.posix_spawn_file_actions_addopen(&fa, 1, "/dev/null", 1, 0);
        _ = c.posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", 1, 0);
    }
    var pid: c.pid_t = 0;
    if (c.posix_spawn(&pid, path, &fa, null, argv, @ptrCast(environ)) != 0) return null;
    return pid;
}

/// Waits up to `timeout_ns` for `pid`; kills it when late. Returns its exit status, or null.
fn reap(pid: c.pid_t, timeout_ns: u64) ?u8 {
    const deadline = sync.now() + timeout_ns;
    while (true) {
        var st: c_int = 0;
        const r = c.waitpid(pid, &st, 1); // WNOHANG
        if (r == pid) {
            const u: u32 = @bitCast(st);
            return if (u & 0x7f == 0) @intCast((u >> 8) & 0xff) else null;
        }
        if (r < 0) return null;
        if (sync.now() > deadline) {
            _ = c.kill(pid, c.SIG.KILL);
            _ = c.waitpid(pid, &st, 0);
            return null;
        }
        sync.sleepNs(10 * std.time.ns_per_ms);
    }
}

fn openUrl(url: [*:0]const u8) void {
    const argv = [_:null]?[*:0]const u8{ "/usr/bin/open", url, null };
    const pid = spawn("/usr/bin/open", &argv, true) orelse return;
    _ = reap(pid, probe_timeout_ns);
}

/// Current grants as a process started now sees them.
fn probe() ?State {
    var pb: [1024]u8 = undefined;
    const exe = identity.selfPath(&pb) orelse return null;
    const argv = [_:null]?[*:0]const u8{ exe.ptr, "permissions", "status", null };
    const pid = spawn(exe.ptr, &argv, true) orelse return null;
    return fromCode(reap(pid, probe_timeout_ns) orelse return null);
}

test "permission status codes round-trip" {
    const t = std.testing;
    for ([_]State{ .{ .ax = true, .sc = true }, .{ .ax = false, .sc = true }, .{ .ax = true, .sc = false }, .{ .ax = false, .sc = false } }) |s| {
        try t.expectEqual(s, fromCode(code(s)).?);
    }
    try t.expectEqual(@as(u8, 0), code(.{ .ax = true, .sc = true }));
    try t.expect(fromCode(4) == null);
}
