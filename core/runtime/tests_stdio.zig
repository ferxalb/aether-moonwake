//! Line-protocol framing regression tests for the bounded fd I/O used by MCP, the service socket and the CLI.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const sync = @import("sync.zig");
const io = @import("stdio.zig");

const c = std.c;

fn socketPair() ![2]c.fd_t {
    var fds: [2]c.fd_t = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &fds) != 0) return error.SocketPair;
    return fds;
}

fn setTimeout(fd: c.fd_t, opt: u32, ms: i64) void {
    const tv: c.timeval = .{ .sec = @intCast(@divTrunc(ms, 1000)), .usec = @intCast(@mod(ms, 1000) * 1000) };
    _ = c.setsockopt(fd, c.SOL.SOCKET, opt, std.mem.asBytes(&tv).ptr, @sizeOf(c.timeval));
}

test "stdio: an oversized line is reported as soon as it ends, without waiting for another line" {
    const fds = try socketPair();
    defer for (fds) |fd| {
        _ = c.close(fd);
    };
    var stop_flag: std.atomic.Value(bool) = .init(false);
    const Stopper = struct {
        fn fire(flag: *std.atomic.Value(bool)) void {
            sync.sleepNs(2 * std.time.ns_per_s); // only reached if next() blocks: the test then fails, not hangs
            flag.store(true, .release);
        }
    };
    const th = try std.Thread.spawn(.{}, Stopper.fire, .{&stop_flag});
    defer th.join();
    var buf: [16]u8 = undefined;
    var r = io.LineReader.init(fds[0], &buf);
    r.stop = &stop_flag;
    var big: [41]u8 = @splat('x'); // longer than the buffer; the writer then stays connected and silent
    big[40] = '\n';
    _ = c.write(fds[1], &big, big.len);
    const got = r.next() orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 0), got.len);
    try testing.expectEqual(@as(u64, 1), r.dropped);
    stop_flag.store(true, .release);
}

test "stdio: a receive timeout never dispatches an unfinished line" {
    const fds = try socketPair();
    defer for (fds) |fd| {
        _ = c.close(fd);
    };
    setTimeout(fds[0], c.SO.RCVTIMEO, 50);
    var buf: [256]u8 = undefined;
    var r = io.LineReader.init(fds[0], &buf);
    const partial = "{\"id\":1,\"method\":\"ping\"";
    _ = c.write(fds[1], partial, partial.len);
    try testing.expect(r.next() == null); // the session ends; the prefix is not handed out as a request
}

test "stdio: a write cut short by a send timeout reports failure" {
    const fds = try socketPair();
    defer for (fds) |fd| {
        _ = c.close(fd);
    };
    setTimeout(fds[1], c.SO.SNDTIMEO, 50);
    const big = try testing.allocator.alloc(u8, 4 * 1024 * 1024); // nobody reads: the socket buffer fills
    defer testing.allocator.free(big);
    @memset(big, 'R');
    try testing.expect(!io.writeAllStatus(fds[1], big));
    try testing.expect(io.writeAllStatus(fds[1], "")); // nothing to write is complete
}

test "stdio: a torn record is repaired only on its own destination" {
    if (builtin.os.tag != .linux) return;
    var a: [2]c.fd_t = undefined;
    var b: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&a));
    try testing.expectEqual(@as(c_int, 0), c.pipe(&b));
    defer for ([_]c.fd_t{ a[0], a[1], b[0], b[1] }) |fd| {
        _ = c.close(fd);
    };
    const prev_bound = io.write_bound_ms;
    const prev_stop = io.write_stop;
    defer {
        io.write_bound_ms = prev_bound;
        io.write_stop = prev_stop;
    }
    io.write_stop = null;
    io.write_bound_ms = 50;
    var payload: [128 * 1024]u8 = @splat('Z');
    try testing.expect(!io.writeAllStatus(a[1], &payload)); // destination A is torn
    try testing.expect(io.writeAllStatus(b[1], "B1\n")); // B is written cleanly and does not repair A
    var got: [16]u8 = undefined;
    var n = c.read(b[0], &got, got.len);
    try testing.expectEqualStrings("B1\n", got[0..@intCast(n)]);
    var sink: [4096]u8 = undefined;
    while (true) {
        var p = [_]c.pollfd{.{ .fd = a[0], .events = c.POLL.IN, .revents = 0 }};
        if (c.poll(&p, 1, 0) <= 0) break;
        if (c.read(a[0], &sink, sink.len) <= 0) break;
    }
    try testing.expect(io.writeAllStatus(a[1], "A2\n"));
    n = c.read(a[0], &got, got.len);
    try testing.expectEqualStrings("\nA2\n", got[0..@intCast(n)]);
}

test "stdio: a torn record is repaired through any descriptor of the same destination (2>&1)" {
    if (builtin.os.tag != .linux) return;
    var a: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&a));
    const alias = c.dup(a[1]); // stderr redirected to stdout's pipe
    try testing.expect(alias >= 0);
    defer for ([_]c.fd_t{ a[0], a[1], alias }) |fd| {
        _ = c.close(fd);
    };
    const prev_bound = io.write_bound_ms;
    const prev_stop = io.write_stop;
    defer {
        io.write_bound_ms = prev_bound;
        io.write_stop = prev_stop;
    }
    io.write_stop = null;
    io.write_bound_ms = 50;
    var payload: [128 * 1024]u8 = @splat('Z');
    try testing.expect(!io.writeAllStatus(a[1], &payload)); // torn through "stdout"
    var sink: [4096]u8 = undefined;
    while (true) {
        var p = [_]c.pollfd{.{ .fd = a[0], .events = c.POLL.IN, .revents = 0 }};
        if (c.poll(&p, 1, 0) <= 0) break;
        if (c.read(a[0], &sink, sink.len) <= 0) break;
    }
    try testing.expect(io.writeAllStatus(alias, "E1\n")); // the next record, through "stderr", starts a fresh line
    var got: [16]u8 = undefined;
    const n = c.read(a[0], &got, got.len);
    try testing.expectEqualStrings("\nE1\n", got[0..@intCast(n)]);
}
