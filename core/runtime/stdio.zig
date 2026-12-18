//! Minimal fd I/O for the front ends (no std.Io dependency on the hot path; bounded line buffers).
const std = @import("std");
const c = std.c;

/// When nonzero on a thread, `writeAll` waits at most this long for the descriptor to accept bytes and then drops the
/// rest, so a consumer that stopped reading (a full pipe) can never block that thread, or the join waiting for it,
/// indefinitely. Set by helper threads that must stay joinable; 0 (the default) keeps ordinary blocking writes.
pub threadlocal var write_bound_ms: i32 = 0;

pub fn writeAll(fd: c.fd_t, data: []const u8) void {
    var off: usize = 0;
    while (off < data.len) {
        if (write_bound_ms > 0) {
            var fds = [_]c.pollfd{.{ .fd = fd, .events = c.POLL.OUT, .revents = 0 }};
            if (c.poll(&fds, 1, write_bound_ms) <= 0) return; // timed out (or failed): drop, never block
        }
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

    pub const poll_ms = 50;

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
                    return line;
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
                if (c.poll(&fds, 1, poll_ms) == 0) continue; // timeout: re-check the flag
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
