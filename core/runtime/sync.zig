//! Runtime threading primitives over libc (pthreads, monotonic clock, wake pipes). The core never uses these.
const std = @import("std");
const c = std.c;

pub fn now() u64 {
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

pub fn sleepNs(ns: u64) void {
    var ts: c.timespec = .{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) };
    while (c.nanosleep(&ts, &ts) != 0) {
        if (c._errno().* != @backingInt(c.E.INTR)) return;
    }
}

pub const Mutex = struct {
    m: c.pthread_mutex_t = .{},

    pub fn lock(self: *Mutex) void {
        _ = c.pthread_mutex_lock(&self.m);
    }
    pub fn unlock(self: *Mutex) void {
        _ = c.pthread_mutex_unlock(&self.m);
    }
};

pub const Cond = struct {
    cv: c.pthread_cond_t = .{},

    pub fn signal(self: *Cond) void {
        _ = c.pthread_cond_signal(&self.cv);
    }
    pub fn broadcast(self: *Cond) void {
        _ = c.pthread_cond_broadcast(&self.cv);
    }
    pub fn wait(self: *Cond, m: *Mutex) void {
        _ = c.pthread_cond_wait(&self.cv, &m.m);
    }
    /// Waits until signalled or the monotonic deadline passes (pthread conds use the realtime clock on macOS, so
    /// the remaining time is converted at the call).
    pub fn waitUntil(self: *Cond, m: *Mutex, deadline_ns: u64) void {
        const t = now();
        if (deadline_ns <= t) return;
        const rel = @min(deadline_ns - t, 3600 * std.time.ns_per_s);
        var ts: c.timespec = undefined;
        _ = c.clock_gettime(.REALTIME, &ts);
        var ns: u64 = @as(u64, @intCast(ts.nsec)) + rel;
        var sec: u64 = @as(u64, @intCast(ts.sec)) + ns / std.time.ns_per_s;
        ns %= std.time.ns_per_s;
        if (sec > std.math.maxInt(i64)) sec = std.math.maxInt(i64);
        const abs: c.timespec = .{ .sec = @intCast(sec), .nsec = @intCast(ns) };
        _ = c.pthread_cond_timedwait(&self.cv, &m.m, &abs);
    }
};

/// Bounded multi-producer queue with a written overflow policy: `push` returns false when full and the caller
/// decides (coalesce, drop, or fail). The consumer blocks with a deadline.
pub fn Queue(comptime T: type, comptime cap: usize) type {
    return struct {
        const Self = @This();
        items: [cap]T = undefined,
        head: usize = 0,
        len: usize = 0,
        mutex: Mutex = .{},
        cond: Cond = .{},
        closed: bool = false,
        dropped: u64 = 0,

        pub fn push(q: *Self, item: T) bool {
            q.mutex.lock();
            defer q.mutex.unlock();
            if (q.closed) return false; // admission is closed before draining
            if (q.len == cap) {
                q.dropped += 1;
                return false;
            }
            q.items[(q.head + q.len) % cap] = item;
            q.len += 1;
            q.cond.signal();
            return true;
        }

        /// Pops one item, waiting until `deadline_ns` (maxInt = forever). Null on timeout or close.
        pub fn pop(q: *Self, deadline_ns: u64) ?T {
            q.mutex.lock();
            defer q.mutex.unlock();
            while (q.len == 0 and !q.closed) {
                if (deadline_ns == std.math.maxInt(u64)) {
                    q.cond.wait(&q.mutex);
                } else {
                    if (now() >= deadline_ns) return null;
                    q.cond.waitUntil(&q.mutex, deadline_ns);
                }
            }
            if (q.len == 0) return null;
            const it = q.items[q.head];
            q.head = (q.head + 1) % cap;
            q.len -= 1;
            return it;
        }

        pub fn tryPop(q: *Self) ?T {
            return q.pop(0);
        }

        pub fn close(q: *Self) void {
            q.mutex.lock();
            q.closed = true;
            q.cond.broadcast();
            q.mutex.unlock();
        }
    };
}

/// Dual-lane bounded inbox: critical control transitions (`pushControl`) are prioritized over high-frequency data
/// messages (`push`), while periodic fairness yields 1 data item after 16 consecutive control pops so sustained
/// control traffic cannot permanently starve worker completions.
pub fn PriorityInbox(comptime T: type, comptime ctrl_cap: usize, comptime data_cap: usize) type {
    return struct {
        const Self = @This();
        const max_ctrl_streak: u8 = 16;
        ctrl: [ctrl_cap]T = undefined,
        ctrl_head: usize = 0,
        ctrl_len: usize = 0,
        data: [data_cap]T = undefined,
        data_head: usize = 0,
        data_len: usize = 0,
        ctrl_streak: u8 = 0,
        mutex: Mutex = .{},
        cond: Cond = .{},
        closed: bool = false,
        ctrl_dropped: u64 = 0,
        data_dropped: u64 = 0,

        pub fn pushControl(q: *Self, item: T) bool {
            q.mutex.lock();
            defer q.mutex.unlock();
            if (q.closed) return false;
            if (q.ctrl_len == ctrl_cap) {
                q.ctrl_dropped += 1;
                return false;
            }
            q.ctrl[(q.ctrl_head + q.ctrl_len) % ctrl_cap] = item;
            q.ctrl_len += 1;
            q.cond.signal();
            return true;
        }

        pub fn push(q: *Self, item: T) bool {
            q.mutex.lock();
            defer q.mutex.unlock();
            if (q.closed) return false;
            if (q.data_len == data_cap) {
                q.data_dropped += 1;
                return false;
            }
            q.data[(q.data_head + q.data_len) % data_cap] = item;
            q.data_len += 1;
            q.cond.signal();
            return true;
        }

        pub fn pop(q: *Self, deadline_ns: u64) ?T {
            q.mutex.lock();
            defer q.mutex.unlock();
            while (q.ctrl_len == 0 and q.data_len == 0 and !q.closed) {
                if (deadline_ns == std.math.maxInt(u64)) {
                    q.cond.wait(&q.mutex);
                } else {
                    if (now() >= deadline_ns) return null;
                    q.cond.waitUntil(&q.mutex, deadline_ns);
                }
            }
            const take_data = q.data_len > 0 and (q.ctrl_len == 0 or q.ctrl_streak >= max_ctrl_streak);
            if (!take_data and q.ctrl_len > 0) {
                const it = q.ctrl[q.ctrl_head];
                q.ctrl_head = (q.ctrl_head + 1) % ctrl_cap;
                q.ctrl_len -= 1;
                q.ctrl_streak +|= 1;
                return it;
            }
            if (q.data_len > 0) {
                const it = q.data[q.data_head];
                q.data_head = (q.data_head + 1) % data_cap;
                q.data_len -= 1;
                q.ctrl_streak = 0;
                return it;
            }
            return null;
        }

        pub fn tryPop(q: *Self) ?T {
            return q.pop(0);
        }

        pub fn close(q: *Self) void {
            q.mutex.lock();
            q.closed = true;
            q.cond.broadcast();
            q.mutex.unlock();
        }
    };
}

/// Self-pipe used to wake a thread blocked in poll(2).
pub const WakePipe = struct {
    r: c.fd_t = -1,
    w: c.fd_t = -1,

    pub fn init() !WakePipe {
        var fds: [2]c.fd_t = undefined;
        if (c.pipe(&fds) != 0) return error.PipeFailed;
        for (fds) |fd| {
            const fl = c.fcntl(fd, c.F.GETFL);
            if (fl >= 0) _ = c.fcntl(fd, c.F.SETFL, fl | @as(c_int, @bitCast(c.O{ .NONBLOCK = true })));
            const fdf = c.fcntl(fd, c.F.GETFD);
            if (fdf >= 0) _ = c.fcntl(fd, c.F.SETFD, fdf | c.FD_CLOEXEC);
        }
        return .{ .r = fds[0], .w = fds[1] };
    }

    pub fn wake(p: *const WakePipe) void {
        if (p.w < 0) return;
        const b = [1]u8{1};
        _ = c.write(p.w, &b, 1);
    }

    pub fn drain(p: *const WakePipe) void {
        if (p.r < 0) return;
        var buf: [64]u8 = undefined;
        while (c.read(p.r, &buf, buf.len) > 0) {}
    }

    pub fn close(p: *WakePipe) void {
        if (p.r >= 0) _ = c.close(p.r);
        if (p.w >= 0) _ = c.close(p.w);
        p.r = -1;
        p.w = -1;
    }
};

pub fn spawn(comptime f: anytype, args: anytype) !std.Thread {
    return std.Thread.spawn(.{ .stack_size = 8 * 1024 * 1024 }, f, args);
}
