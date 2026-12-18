//! CLI signal handling. SIGINT/SIGTERM are blocked in every thread and received by one thread with sigwait, so
//! stopping runs in normal context (it may lock and queue). First SIGINT: stop the task (generation bump first, then
//! the agent). SIGTERM or second SIGINT: exit (143 / 130).
const std = @import("std");
const rtm = @import("runtime.zig");
const sync = @import("sync.zig");

/// Guarded by `mu`: cleared (under the lock) before the runtime is destroyed, so a late signal never reaches freed
/// memory.
var target: ?*rtm.Runtime = null;
var mu: sync.Mutex = .{};
/// Signals received during the current task; the second one exits.
pub var count: std.atomic.Value(u32) = .init(0);
pub var stop_flag: std.atomic.Value(bool) = .init(false);

pub fn ignoreSigpipe() void {
    var ign: std.c.Sigaction = .{ .handler = .{ .handler = std.c.SIG.IGN }, .mask = std.mem.zeroes(std.c.sigset_t), .flags = 0 };
    _ = std.c.sigaction(std.c.SIG.PIPE, &ign, null);
}

pub fn blockSignals() std.c.sigset_t {
    var set: std.c.sigset_t = undefined;
    _ = std.c.sigemptyset(&set);
    _ = std.c.sigaddset(&set, std.c.SIG.INT);
    _ = std.c.sigaddset(&set, std.c.SIG.TERM);
    // An inherited SIG_IGN (background jobs of non-interactive shells) would discard the signal even while blocked.
    var dfl: std.c.Sigaction = .{ .handler = .{ .handler = std.c.SIG.DFL }, .mask = std.mem.zeroes(std.c.sigset_t), .flags = 0 };
    _ = std.c.sigaction(std.c.SIG.INT, &dfl, null);
    _ = std.c.sigaction(std.c.SIG.TERM, &dfl, null);
    var old: std.c.sigset_t = undefined;
    _ = std.c.pthread_sigmask(std.c.SIG.BLOCK, &set, &old);
    return set;
}

pub fn unblockSignals(set: std.c.sigset_t) void {
    var s = set;
    var old: std.c.sigset_t = undefined;
    _ = std.c.pthread_sigmask(std.c.SIG.UNBLOCK, &s, &old);
}

fn signalThread(set_in: std.c.sigset_t) void {
    var set = set_in;
    while (true) {
        var sig: c_int = 0;
        if (std.c.sigwait(&set, &sig) != 0) continue;
        if (sig == @backingInt(std.c.SIG.TERM)) {
            stop_flag.store(true, .release);
            std.c._exit(143);
        }
        if (count.fetchAdd(1, .monotonic) >= 1) {
            stop_flag.store(true, .release);
            std.c._exit(130);
        }
        mu.lock();
        defer mu.unlock();
        if (target) |rt| rt.stop();
    }
}

pub fn install(rt: *rtm.Runtime, set: std.c.sigset_t) void {
    mu.lock();
    target = rt;
    mu.unlock();
    _ = sync.spawn(signalThread, .{set}) catch {
        clear();
        unblockSignals(set);
    };
}

/// Detaches the runtime from the signal thread; call before destroying it.
pub fn clear() void {
    mu.lock();
    target = null;
    mu.unlock();
}
