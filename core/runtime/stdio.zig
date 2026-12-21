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

fn writePipeBounded(fd: c.fd_t, data: []const u8, deadline_ns: u64) bool {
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
        if (!waitWritable(fd, deadline_ns)) return false;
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
            if (err == @backingInt(c.E.INTR)) continue;
            if (err == @backingInt(c.E.AGAIN)) {
                // Another writer took the space: retry until the deadline or stop flag. A plain write could block here.
                sync.sleepNs(std.time.ns_per_ms);
                continue;
            }
            if (err == @backingInt(c.E.INVAL)) {
                // Drain staged bytes completely and fall back to small writes for descriptors that reject splice.
                var tmp: [4096]u8 = undefined;
                var got: usize = 0;
                while (got < staged) {
                    const rn = c.read(p[0], tmp[got..].ptr, staged - got);
                    if (rn > 0) {
                        got += @intCast(rn);
                        continue;
                    }
                    if (rn < 0 and std.c._errno().* == @backingInt(c.E.INTR)) continue;
                    return false;
                }
                if (got > 0 and !writeChunkedBounded(fd, tmp[0..got], deadline_ns, 512)) return false;
                return writeChunkedBounded(fd, data[off..], deadline_ns, 512);
            }
        }
        return false;
    }
    return true;
}

fn writeChunkedBounded(fd: c.fd_t, data: []const u8, deadline_ns: u64, chunk: usize) bool {
    var off: usize = 0;
    while (off < data.len) {
        if (!waitWritable(fd, deadline_ns)) return false;
        const n = c.write(fd, data.ptr + off, @min(data.len - off, chunk));
        if (n <= 0) {
            if (n < 0 and std.c._errno().* == @backingInt(c.E.INTR)) continue;
            return false;
        }
        off += @intCast(n);
    }
    return true;
}

/// Destinations on this thread whose last bounded write dropped part of its data: the next bounded write to the same
/// destination starts with a newline, so a torn line can never merge with that destination's following record
/// (line-delimited consumers see one bad line, not two). A destination is the open file a descriptor refers to
/// (device and inode), so stdout and stderr redirected to one pipe (`2>&1`) share their repair state while separate
/// outputs keep their own. Bounded at `torn_cap` entries; when full, the oldest is replaced (it loses one repair).
const torn_cap = 4;
const Dest = struct { dev: u64, ino: u64 };
const no_dest: Dest = .{ .dev = std.math.maxInt(u64), .ino = std.math.maxInt(u64) };
threadlocal var torn_dests: [torn_cap]Dest = @splat(no_dest);
threadlocal var torn_next: usize = 0;

/// The file `fd` refers to; a descriptor that cannot be inspected stands for itself.
fn destOf(fd: c.fd_t) Dest {
    const self: Dest = .{ .dev = std.math.maxInt(u64) - 1, .ino = @as(u32, @bitCast(fd)) };
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var stx = std.mem.zeroes(linux.Statx);
        if (linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &stx) != 0 or !stx.mask.INO) return self;
        return .{ .dev = (@as(u64, stx.dev_major) << 32) | stx.dev_minor, .ino = stx.ino };
    }
    var st: c.Stat = undefined;
    if (c.fstat(fd, &st) != 0) return self;
    return .{ .dev = @as(u32, @bitCast(st.dev)), .ino = st.ino };
}

fn tornIndex(d: Dest) ?usize {
    for (torn_dests, 0..) |t, i| if (t.dev == d.dev and t.ino == d.ino) return i;
    return null;
}

fn markTorn(d: Dest) void {
    if (tornIndex(d) != null) return;
    const free = tornIndex(no_dest) orelse blk: {
        const i = torn_next;
        torn_next = (torn_next + 1) % torn_cap;
        break :blk i;
    };
    torn_dests[free] = d;
}

/// One bounded attempt: true when every byte was accepted before the deadline.
fn writeBounded(fd: c.fd_t, data: []const u8, deadline_ns: u64) bool {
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
                    if (!waitWritable(fd, deadline_ns)) return false;
                    const n = c.send(fd, data.ptr + off, data.len - off, flags);
                    if (n <= 0) {
                        if (n < 0) {
                            const err = std.c._errno().*;
                            if (err == @backingInt(c.E.INTR) or err == @backingInt(c.E.AGAIN)) continue;
                        }
                        return false;
                    }
                    off += @intCast(n);
                }
                return true;
            }
        }
    }
    return writeChunkedBounded(fd, data, deadline_ns, 512);
}

pub fn writeAll(fd: c.fd_t, data: []const u8) void {
    _ = writeAllStatus(fd, data);
}

/// As `writeAll`, but reports whether every byte was written. False means the record may be incomplete on `fd`
/// (an error, a send timeout or a bounded-write deadline): a line protocol must not write another record after it.
pub fn writeAllStatus(fd: c.fd_t, data: []const u8) bool {
    if (data.len == 0) return true;
    if (write_bound_ms > 0) {
        const deadline_ns = sync.now() +| @as(u64, @intCast(write_bound_ms)) *| std.time.ns_per_ms;
        const dest = destOf(fd);
        if (tornIndex(dest)) |i| {
            if (!writeBounded(fd, "\n", deadline_ns)) return false; // still stalled: stay torn, drop this record too
            torn_dests[i] = no_dest;
        }
        if (writeBounded(fd, data, deadline_ns)) return true;
        markTorn(dest);
        return false;
    }
    var off: usize = 0;
    while (off < data.len) {
        const n = c.write(fd, data.ptr + off, data.len - off);
        if (n <= 0) {
            if (n < 0 and std.c._errno().* == @backingInt(c.E.INTR)) continue;
            return false;
        }
        off += @intCast(n);
    }
    return true;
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
                    // The oversized line ended: return at once (empty), so the caller can report the drop now
                    // instead of after the next request or end of input.
                    r.dropping = false;
                    return "";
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
                if (!r.dropping) r.dropped += 1; // counts dropped lines, not buffer refills
                r.dropping = true;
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
            if (n < 0 and std.c._errno().* == @backingInt(c.E.AGAIN)) {
                // A receive timeout ended the session: the unfinished line is discarded, never dispatched as if
                // end of input had terminated it. (No complete line is buffered here: those are returned first.)
                r.start = r.end;
                r.eof = true;
                continue;
            }
            if (n <= 0) {
                r.eof = true;
                continue;
            }
            r.end += @intCast(n);
        }
    }
};
