//! Minimal fd I/O for the front ends (no std.Io dependency on the hot path; bounded line buffers).
const std = @import("std");
const c = std.c;

pub fn writeAll(fd: c.fd_t, data: []const u8) void {
    var off: usize = 0;
    while (off < data.len) {
        const n = c.write(fd, data.ptr + off, data.len - off);
        if (n <= 0) {
            if (n < 0 and std.c._errno().* == @intFromEnum(c.E.INTR)) continue;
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

    pub fn init(fd: c.fd_t, buf: []u8) LineReader {
        return .{ .fd = fd, .buf = buf };
    }

    pub fn next(r: *LineReader) ?[]const u8 {
        while (true) {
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
            const n = c.read(r.fd, r.buf.ptr + r.end, r.buf.len - r.end);
            if (n < 0 and std.c._errno().* == @intFromEnum(c.E.INTR)) continue;
            if (n <= 0) {
                r.eof = true;
                continue;
            }
            r.end += @intCast(n);
        }
    }
};
