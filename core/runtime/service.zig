//! On-demand local service: the same MCP dispatcher over a Unix-domain socket in the user's temporary directory
//! (mode 0600, owner only). One client session at a time (a second client waits in the listen backlog); the process
//! exits after `idle_s` without a client so it costs nothing when unused. `moonwake call` starts it on demand, so
//! repeated calls reuse one warm runtime (provider connection, AX state) instead of starting a process per call.
const std = @import("std");
const moonwake = @import("moonwake");
const rtm = @import("runtime.zig");
const mcp = @import("mcp.zig");
const io = @import("stdio.zig");
const sync = @import("sync.zig");
const c = std.c;
extern "c" fn getpeereid(fd: c.fd_t, uid: *c.uid_t, gid: *c.gid_t) c_int;
extern "c" fn chmod(path: [*:0]const u8, mode: c.mode_t) c_int;
extern "c" fn mkdir(path: [*:0]const u8, mode: c.mode_t) c_int;
extern "c" fn _NSGetExecutablePath(buf: [*]u8, bufsize: *u32) c_int;

fn isPrivateOwnedDir(path: [*:0]const u8) bool {
    if (@import("builtin").os.tag == .linux) {
        const linux = std.os.linux;
        var stx = std.mem.zeroes(linux.Statx);
        if (linux.statx(linux.AT.FDCWD, path, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .MODE = true, .UID = true }, &stx) != 0) return false;
        if (!stx.mask.TYPE or !stx.mask.MODE or !stx.mask.UID) return false;
        return (stx.mode & linux.S.IFMT) == linux.S.IFDIR and stx.uid == c.getuid() and (stx.mode & 0o077) == 0;
    }
    var st: c.Stat = undefined;
    // std binds fstatat to the 64-bit inode symbol that c.Stat describes on x86_64 macOS; a plain lstat extern does not.
    if (c.fstatat(c.AT.FDCWD, path, &st, c.AT.SYMLINK_NOFOLLOW) != 0) return false;
    return (st.mode & c.S.IFMT) == c.S.IFDIR and st.uid == c.getuid() and (st.mode & 0o077) == 0;
}

fn bufPrintZ(buf: []u8, comptime fmt: []const u8, args: anytype) ?[:0]const u8 {
    const p = std.fmt.bufPrint(buf, fmt ++ "\x00", args) catch return null;
    return p[0 .. p.len - 1 :0];
}

pub fn socketPath(buf: []u8) ?[:0]const u8 {
    return socketPathIn(buf, envNonEmpty("TMPDIR"), envNonEmpty("XDG_RUNTIME_DIR"));
}

/// An explicit TMPDIR is an isolated service namespace: it wins over the session's XDG_RUNTIME_DIR and never falls
/// back to it, so a caller with a private TMPDIR cannot reach the user's running service.
fn socketPathIn(buf: []u8, tmpdir: ?[]const u8, xdg_runtime_dir: ?[]const u8) ?[:0]const u8 {
    if (tmpdir == null and xdg_runtime_dir != null) {
        var xb: [224]u8 = undefined;
        const xdg = std.mem.trimEnd(u8, xdg_runtime_dir.?, "/");
        if (bufPrintZ(&xb, "{s}", .{xdg})) |dir_z| {
            if (isPrivateOwnedDir(dir_z.ptr)) return bufPrintZ(buf, "{s}/moonwake-{d}.sock", .{ xdg, c.getuid() });
        }
    }
    const trimmed = std.mem.trimEnd(u8, tmpdir orelse "/tmp", "/");
    var db: [224]u8 = undefined;
    const dir_z = bufPrintZ(&db, "{s}/moonwake-{d}", .{ trimmed, c.getuid() }) orelse return null;
    if (!isPrivateOwnedDir(dir_z.ptr)) {
        if (mkdir(dir_z.ptr, 0o700) != 0 and c._errno().* != @backingInt(c.E.EXIST)) return null;
        if (!isPrivateOwnedDir(dir_z.ptr)) return null;
    }
    return bufPrintZ(buf, "{s}/service.sock", .{dir_z});
}

fn envNonEmpty(name: [*:0]const u8) ?[]const u8 {
    const v = c.getenv(name) orelse return null;
    const s = std.mem.span(v);
    return if (s.len > 0) s else null;
}

fn setCloexec(fd: c.fd_t) void {
    const fl = c.fcntl(fd, c.F.GETFD);
    if (fl >= 0) _ = c.fcntl(fd, c.F.SETFD, fl | c.FD_CLOEXEC);
}

fn setSockTimeouts(fd: c.fd_t, seconds: i64) void {
    const tv: c.timeval = .{ .sec = @intCast(seconds), .usec = 0 };
    _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.RCVTIMEO, std.mem.asBytes(&tv).ptr, @sizeOf(c.timeval));
    _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.SNDTIMEO, std.mem.asBytes(&tv).ptr, @sizeOf(c.timeval));
}

fn sockaddr(path: []const u8) ?c.sockaddr.un {
    var sa: c.sockaddr.un = .{ .family = c.AF.UNIX, .path = undefined };
    if (path.len >= sa.path.len) return null;
    @memset(&sa.path, 0);
    @memcpy(sa.path[0..path.len], path);
    return sa;
}

pub fn serve(gpa: std.mem.Allocator, rt: *rtm.Runtime, idle_s: u64) u8 {
    var pb: [256]u8 = undefined;
    const path = socketPath(&pb) orelse return 3;
    var sa = sockaddr(path) orelse return 3;
    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (fd < 0) return 3;
    setCloexec(fd);
    defer _ = c.close(fd);
    // A stale socket from a crashed service is replaced; a live one makes bind fail below.
    if (connectTo(path)) |live| {
        _ = c.close(live);
        io.print(2, "moonwake serve: already running\n", .{});
        return 0;
    }
    _ = c.unlink(path);
    const rc = c.bind(fd, @ptrCast(&sa), @sizeOf(c.sockaddr.un));
    if (rc != 0 or chmod(path.ptr, 0o600) != 0 or c.listen(fd, 4) != 0) {
        if (rc == 0) _ = c.unlink(path);
        io.print(2, "moonwake serve: cannot listen\n", .{});
        return 3;
    }
    defer _ = c.unlink(path);
    io.print(2, "moonwake serve: listening (idle exit after {d}s)\n", .{idle_s});
    const idle_ms: u64 = std.math.mul(u64, idle_s, 1000) catch std.math.maxInt(c_int);
    const timeout_ms: c_int = @intCast(@min(idle_ms, std.math.maxInt(c_int)));
    while (rt.running.load(.acquire)) {
        var pfd = [_]c.pollfd{.{ .fd = fd, .events = c.POLL.IN, .revents = 0 }};
        const r = c.poll(&pfd, 1, timeout_ms);
        if (r == 0) {
            if (!rt.busy()) return 0; // never exit under a running task
            sync.sleepNs(50 * std.time.ns_per_ms); // avoid busy-spinning when idle_s == 0
            continue;
        }
        if (r < 0) {
            if (c._errno().* == @backingInt(c.E.INTR)) continue;
            return 1;
        }
        if ((pfd[0].revents & (c.POLL.ERR | c.POLL.NVAL)) != 0) return 1;
        const conn = c.accept(fd, null, null);
        if (conn < 0) continue;
        setCloexec(conn);
        setSockTimeouts(conn, 10);
        // Only the owning user may connect (the directory/socket mode already restricts this; checked again here).
        if (!peerMatchesUser(conn)) {
            _ = c.close(conn);
            continue;
        }
        mcp.serveFds(gpa, rt, conn, conn) catch {};
        _ = c.close(conn);
    }
    return 0;
}

/// Stops a running service so the next call starts a fresh one (macOS: after permissions were granted, which a
/// running process does not see). The service is found through its socket and identified by LOCAL_PEERPID.
pub fn stopRunning() void {
    if (@import("builtin").os.tag != .macos) return;
    var pb: [256]u8 = undefined;
    const path = socketPath(&pb) orelse return;
    const fd = connectTo(path) orelse return;
    defer _ = c.close(fd);
    const sol_local = 0;
    const local_peerpid = 0x002;
    var pid: c.pid_t = 0;
    var len: c.socklen_t = @sizeOf(c.pid_t);
    if (c.getsockopt(fd, sol_local, local_peerpid, std.mem.asBytes(&pid).ptr, &len) != 0) return;
    if (pid <= 0 or pid == c.getpid()) return;
    _ = c.kill(pid, c.SIG.TERM);
}

fn peerMatchesUser(conn: c.fd_t) bool {
    const builtin = @import("builtin");
    if (builtin.os.tag == .linux) {
        const Ucred = extern struct { pid: c.pid_t, uid: c.uid_t, gid: c.gid_t };
        var cred: Ucred = .{ .pid = 0, .uid = 0, .gid = 0 };
        var len: c.socklen_t = @sizeOf(Ucred);
        if (c.getsockopt(conn, c.SOL.SOCKET, c.SO.PEERCRED, std.mem.asBytes(&cred).ptr, &len) != 0) return false;
        return len == @sizeOf(Ucred) and cred.uid == c.getuid();
    } else {
        var uid: c.uid_t = 0;
        var gid: c.gid_t = 0;
        return getpeereid(conn, &uid, &gid) == 0 and uid == c.getuid();
    }
}

fn connectTo(path: []const u8) ?c.fd_t {
    var sa = sockaddr(path) orelse return null;
    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (fd < 0) return null;
    setCloexec(fd);
    if (c.connect(fd, @ptrCast(&sa), @sizeOf(c.sockaddr.un)) != 0) {
        _ = c.close(fd);
        return null;
    }
    if (!peerMatchesUser(fd)) {
        _ = c.close(fd);
        return null;
    }
    return fd;
}

extern "c" var environ: [*:null]?[*:0]u8;
extern "c" fn posix_spawn(
    pid: *c.pid_t,
    path: [*:0]const u8,
    file_actions: ?*const anyopaque,
    attrp: ?*const anyopaque,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]u8,
) c_int;
extern "c" fn posix_spawn_file_actions_init(fa: *anyopaque) c_int;
extern "c" fn posix_spawn_file_actions_destroy(fa: *anyopaque) c_int;
extern "c" fn posix_spawn_file_actions_addopen(fa: *anyopaque, fd: c_int, path: [*:0]const u8, oflag: c_int, mode: c_uint) c_int;

/// Connects to the service, spawning `moonwake serve` (this executable) if it is not running.
fn connectOrSpawn(args: std.process.Args) ?c.fd_t {
    var pb: [256]u8 = undefined;
    const path = socketPath(&pb) orelse return null;
    if (connectTo(path)) |fd| return fd;
    const self: [*:0]const u8 = args.vector[0];
    const argv = [_:null]?[*:0]const u8{ self, "serve", null };
    var pid: c.pid_t = 0;
    // The service must not inherit the caller's stdio: a caller that captures our output (`$(moonwake call ...)`) would
    // otherwise wait for the service to exit.
    var fa: [256]u8 align(16) = undefined;
    const have_fa = posix_spawn_file_actions_init(&fa) == 0;
    defer if (have_fa) {
        _ = posix_spawn_file_actions_destroy(&fa);
    };
    if (have_fa) {
        if (posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", 0, 0) != 0 or
            posix_spawn_file_actions_addopen(&fa, 1, "/dev/null", 1, 0) != 0 or
            posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", 1, 0) != 0)
        {
            return null;
        }
    } else return null;
    // Spawn exactly this executable (never search PATH via argv[0]).
    const fa_ptr: ?*const anyopaque = &fa;
    const rc = if (@import("builtin").os.tag == .linux)
        posix_spawn(&pid, "/proc/self/exe", fa_ptr, null, &argv, environ)
    else if (@import("builtin").os.tag == .macos) blk: {
        var exe_buf: [1024]u8 = undefined;
        var exe_len: u32 = exe_buf.len;
        if (_NSGetExecutablePath(&exe_buf, &exe_len) != 0) break :blk @as(c_int, -1);
        break :blk posix_spawn(&pid, @ptrCast(&exe_buf), fa_ptr, null, &argv, environ);
    } else return null;
    if (rc != 0) return null;
    const deadline = sync.now() + 5 * std.time.ns_per_s;
    while (sync.now() < deadline) {
        sync.sleepNs(20 * std.time.ns_per_ms);
        if (connectTo(path)) |fd| return fd;
    }
    return null;
}

/// `moonwake call <tool> ['<json args>']`: one MCP tools/call over the service socket; prints the text content.
pub fn callCmd(gpa: std.mem.Allocator, pos: []const []const u8, args: std.process.Args) u8 {
    if (pos.len == 0) {
        io.print(2, "usage: moonwake call <moonwake_task|moonwake_local|moonwake_status|moonwake_cancel|moonwake_screenshot> ['<json>']\n", .{});
        return 3;
    }
    const fd = connectOrSpawn(args) orelse {
        io.print(2, "moonwake call: service unavailable\n", .{});
        return 3;
    };
    defer _ = c.close(fd);
    var mb: [8192]u8 = undefined;
    var w = moonwake.json.Writer.init(&mb);
    w.raw("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":");
    w.str(pos[0]);
    w.raw(",\"arguments\":");
    w.raw(if (pos.len > 1) pos[1] else "{}");
    w.raw("}}\n");
    if (!w.ok()) return 3;
    io.writeAll(fd, w.slice());
    const buf = gpa.alloc(u8, 8 * 1024 * 1024) catch return 3;
    defer gpa.free(buf);
    var r = io.LineReader.init(fd, buf);
    const line = r.next() orelse return 1;
    const result = moonwake.json.get(line, "result") orelse {
        io.writeAll(2, line);
        io.writeAll(2, "\n");
        return 1;
    };
    var it = moonwake.json.ArrayIter.init(moonwake.json.get(result, "content") orelse "[]");
    const tb = gpa.alloc(u8, 64 * 1024) catch return 3;
    defer gpa.free(tb);
    while (it.next()) |item| {
        if (moonwake.json.get(item, "text")) |t| {
            io.writeAll(1, moonwake.json.str(t, tb) orelse "");
            io.writeAll(1, "\n");
        } else io.writeAll(1, "[image]\n");
    }
    const is_err = moonwake.json.boolean(moonwake.json.get(result, "isError") orelse "false") orelse false;
    return if (is_err) 1 else 0;
}

/// `moonwake desk "<command>"`: a deterministic desktop-map query through the service (state persists between calls).
pub fn deskCmd(gpa: std.mem.Allocator, pos: []const []const u8, args: std.process.Args) u8 {
    var cb: [1024]u8 = undefined;
    var n: usize = 0;
    for (pos, 0..) |p, i| {
        if (i > 0 and n < cb.len) {
            cb[n] = ' ';
            n += 1;
        }
        const m = @min(p.len, cb.len - n);
        @memcpy(cb[n..][0..m], p[0..m]);
        n += m;
    }
    var jb: [2300]u8 = undefined;
    var w = moonwake.json.Writer.init(&jb);
    w.raw("{\"command\":");
    w.str(cb[0..n]);
    w.raw("}");
    if (!w.ok()) return 3;
    const call_pos = [_][]const u8{ "moonwake_desk", w.slice() };
    return callCmd(gpa, &call_pos, args);
}

test "an explicit TMPDIR is a private service namespace; XDG_RUNTIME_DIR applies only without one" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var rb: [128]u8 = undefined;
    const root = bufPrintZ(&rb, ".zig-cache/tmp/{s}", .{tmp.sub_path}).?;
    var xb: [160]u8 = undefined;
    const xdg = bufPrintZ(&xb, "{s}/xdg", .{root}).?;
    try testing.expectEqual(@as(c_int, 0), mkdir(xdg.ptr, 0o700));

    var pb: [256]u8 = undefined;
    var eb: [256]u8 = undefined;
    const private = bufPrintZ(&eb, "{s}/moonwake-{d}/service.sock", .{ root, c.getuid() }).?;
    try testing.expectEqualStrings(private, socketPathIn(&pb, root, xdg).?);
    // A namespace directory open to others is refused; the session's directory is not used instead.
    const dir = bufPrintZ(&eb, "{s}/moonwake-{d}", .{ root, c.getuid() }).?;
    try testing.expectEqual(@as(c_int, 0), chmod(dir.ptr, 0o755));
    try testing.expect(socketPathIn(&pb, root, xdg) == null);
    const shared = bufPrintZ(&eb, "{s}/moonwake-{d}.sock", .{ xdg, c.getuid() }).?;
    try testing.expectEqualStrings(shared, socketPathIn(&pb, null, xdg).?);
}
