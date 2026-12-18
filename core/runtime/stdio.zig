//! Minimal fd I/O for the front ends (no std.Io dependency on the hot path; bounded line buffers).
const std = @import("std");
const builtin = @import("builtin");
const sync = @import("sync.zig");
const c = std.c;

/// When nonzero on a thread, `writeAll` waits at most this long in total (monotonic deadline) for the descriptor to
/// accept bytes and then drops the rest, so a consumer that stopped reading or trickle-reads can never block that
/// thread or join() indefinitely. Set by helper threads that must stay joinable; 0 keeps ordinary blocking writes.
pub threadlocal var write_bound_ms: i32 = 0;
/// Optional cancellation flag checked before/after every short poll slice during a bounded `writeAll`.
pub threadlocal var write_stop: ?*const std.atomic.Value(bool) = null;

const splice_f_nonblock: c_uint = 2;
const o_nonblock_linux: c_int = 0o4000;
const o_cloexec_linux: c_int = 0o2000000;
extern "c" fn splice(fd_in: c.fd_t, off_in: ?*i64, fd_out: c.fd_t, off_out: ?*i64, len: usize, flags: c_uint) isize;
extern "c" fn pipe2(fds: *[2]c.fd_t, flags: c_int) c_int;

fn stopped() bool {
    return if (write_stop) |flag| flag.load(.acquire) else false;
}

fn waitWritable(fd: c.fd_t, deadline_ns: u64) bool {
    while (true) {
        if (stopped()) return false;
        const now = sync.now();
        if (now >= deadline_ns) return false;
        const rem_ms = @as(i32, @intCast(@min(@as(u64, 25), (deadline_ns - now + std.time.ns_per_ms - 1) / std.time.ns_per_ms)));
        var fds = [_]c.pollfd{.{ .fd = fd, .events = c.POLL.OUT, .revents = 0 }};
        const rc = c.poll(&fds, 1, rem_ms);
        if (rc == 0) continue;
        if (rc < 0) {
            if (std.c._errno().* == @backingInt(c.E.INTR)) continue;
            return false;
        }
        if ((fds[0].revents & (c.POLL.ERR | c.POLL.HUP | c.POLL.NVAL)) != 0) return false;
        if ((fds[0].revents & c.POLL.OUT) != 0) return true;
    }
}

fn writePipeBounded(fd: c.fd_t, data: []const u8, deadline_ns: u64) void {
    if (builtin.os.tag != .linux) return writeChunkedBounded(fd, data, deadline_ns, 512);
    var p: [2]c.fd_t = undefined;
    if (pipe2(&p, o_nonblock_linux | o_cloexec_linux) != 0) return writeChunkedBounded(fd, data, deadline_ns, 512);
    defer {
        _ = c.close(p[0]);
        _ = c.close(p[1]);
    }
    var off: usize = 0;
    var staged: usize = 0;
    while (off < data.len or staged > 0) {
        if (!waitWritable(fd, deadline_ns)) return;
        if (staged == 0) {
            const take = @min(data.len - off, 4096);
            const wn = c.write(p[1], data.ptr + off, take);
            if (wn <= 0) return writeChunkedBounded(fd, data[off..], deadline_ns, 512);
            staged = @intCast(wn);
            off += staged;
        }
        const sn = splice(p[0], null, fd, null, staged, splice_f_nonblock);
        if (sn > 0) {
            staged -= @intCast(sn);
            continue;
        }
        if (sn < 0) {
            const err = std.c._errno().*;
            if (err == @backingInt(c.E.INTR) or err == @backingInt(c.E.AGAIN)) continue;
            if (err == @backingInt(c.E.INVAL)) {
                // Drain staged bytes and fall back to small writes for descriptors that reject splice.
                var tmp: [4096]u8 = undefined;
                if (staged > 0) {
                    const rn = c.read(p[0], &tmp, staged);
                    if (rn > 0) writeChunkedBounded(fd, tmp[0..@intCast(rn)], deadline_ns, 512);
                }
                return writeChunkedBounded(fd, data[off..], deadline_ns, 512);
            }
        }
        return;
    }
}

fn writeChunkedBounded(fd: c.fd_t, data: []const u8, deadline_ns: u64, chunk: usize) void {
    var off: usize = 0;
    while (off < data.len) {
        if (!waitWritable(fd, deadline_ns)) return;
        const n = c.write(fd, data.ptr + off, @min(data.len - off, chunk));
        if (n <= 0) {
            if (n < 0 and std.c._errno().* == @backingInt(c.E.INTR)) continue;
            return;
        }
        off += @intCast(n);
    }
}

pub fn writeAll(fd: c.fd_t, data: []const u8) void {
    if (data.len == 0) return;
    if (write_bound_ms > 0) {
        const deadline_ns = sync.now() +| @as(u64, @intCast(write_bound_ms)) *| std.time.ns_per_ms;
        if (builtin.os.tag == .linux) {
            const linux = std.os.linux;
            var stx = std.mem.zeroes(linux.Statx);
            if (linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &stx) == 0 and stx.mask.TYPE) {
                const kind = stx.mode & linux.S.IFMT;
                if (kind == linux.S.IFIFO) return writePipeBounded(fd, data, deadline_ns);
                if (kind == linux.S.IFSOCK) {
                    var off: usize = 0;
                    const flags: u32 = @intCast(c.MSG.DONTWAIT | c.MSG.NOSIGNAL);
                    while (off < data.len) {
                        if (!waitWritable(fd, deadline_ns)) return;
                        const n = c.send(fd, data.ptr + off, data.len - off, flags);
                        if (n <= 0) {
                            if (n < 0) {
                                const err = std.c._errno().*;
                                if (err == @backingInt(c.E.INTR) or err == @backingInt(c.E.AGAIN)) continue;
                            }
                            return;
                        }
                        off += @intCast(n);
                    }
                    return;
                }
            }
        }
        return writeChunkedBounded(fd, data, deadline_ns, 512);
    }
    var off: usize = 0;
    while (off < data.len) {
        const n = c.write(fd, data.ptr + off, data.len - off);
        if (n <= 0) {
            if (n < 0 and std.c._errno().* == @backingInt(c.E.INTR)) continue;
            return;
        }
        off += @intCast(n);
    }
}

pub fn print(fd: c.fd_t, comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch blk: {
        @memcpy(buf[buf.len - 4 ..], "...\n");
        break :blk buf[0..];
    };
    writeAll(fd, s);
}

/// Reads newline-terminated lines from a file descriptor. Lines longer than the buffer are dropped whole (with the
/// overflow counted) rather than split, so a JSON message is never parsed half.
pub const LineReader = struct {
    fd: c.fd_t,
    buf: []u8,
    start: usize = 0,
    end: usize = 0,
    dropping: bool = false,
    dropped: u64 = 0,
    eof: bool = false,
    /// When set, a blocked read is abandoned (end of input) within `poll_ms` of the flag being raised, so the
    /// owning thread can be joined instead of left blocked on a descriptor it cannot cancel.
    stop: ?*const std.atomic.Value(bool) = null,

    pub const poll_ms = 25;

    pub fn init(fd: c.fd_t, buf: []u8) LineReader {
        return .{ .fd = fd, .buf = buf };
    }

    pub fn next(r: *LineReader) ?[]const u8 {
        while (true) {
            // Cancellation wins over buffered input: nothing queued is delivered after the owner asked to stop.
            if (r.stop) |flag| if (flag.load(.acquire)) return null;
            if (std.mem.indexOfScalar(u8, r.buf[r.start..r.end], '\n')) |i| {
                const line = r.buf[r.start .. r.start + i];
                r.start += i + 1;
                if (r.dropping) {
                    r.dropping = false;
                    continue;
                }
                return std.mem.trimEnd(u8, line, "\r");
            }
            if (r.eof) {
                if (r.start < r.end and !r.dropping) {
                    const line = r.buf[r.start..r.end];
                    r.start = r.end;
                    return std.mem.trimEnd(u8, line, "\r");
                }
                return null;
            }
            // compact
            if (r.start > 0) {
                std.mem.copyForwards(u8, r.buf[0 .. r.end - r.start], r.buf[r.start..r.end]);
                r.end -= r.start;
                r.start = 0;
            }
            if (r.end == r.buf.len) {
                r.dropping = true;
                r.dropped += 1;
                r.end = 0;
            }
            if (r.stop != null) {
                var fds = [_]c.pollfd{.{ .fd = r.fd, .events = c.POLL.IN, .revents = 0 }};
                const prc = c.poll(&fds, 1, poll_ms);
                if (prc == 0) continue; // timeout: re-check the flag
                if (prc < 0) {
                    if (std.c._errno().* == @backingInt(c.E.INTR)) continue;
                    r.eof = true;
                    continue;
                }
                if ((fds[0].revents & c.POLL.NVAL) != 0) {
                    r.eof = true;
                    continue;
                }
            }
            const n = c.read(r.fd, r.buf.ptr + r.end, r.buf.len - r.end);
            if (n < 0 and std.c._errno().* == @backingInt(c.E.INTR)) continue;
            if (n <= 0) {
                r.eof = true;
                continue;
            }
            r.end += @intCast(n);
        }
    }
};
