//! CLI helper threads with a joinable lifetime. Both threads hold the runtime, so the owner must call `join`
//! before `Runtime.destroy` frees it: raising `stop` ends the stdin reader within one poll interval and the event
//! printer within one wait interval, neither of which can otherwise be cancelled while blocked.
const std = @import("std");
const rtm = @import("runtime.zig");
const sync = @import("sync.zig");
const io = @import("stdio.zig");

pub const Pump = struct {
    stop: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    /// Forwards stdin lines to the runtime until EOF or `join`.
    pub fn startStdin(p: *Pump, rt: *rtm.Runtime, on_line: *const fn (*rtm.Runtime, []const u8) void) void {
        p.thread = sync.spawn(stdinLoop, .{ p, rt, on_line }) catch null;
    }

    /// Streams runtime events to `print` until `join`.
    pub fn startPrinter(p: *Pump, rt: *rtm.Runtime, ctx: anytype, comptime print: anytype) !void {
        const Ctx = @TypeOf(ctx);
        const run = struct {
            fn run(pp: *Pump, r: *rtm.Runtime, c: Ctx) void {
                io.write_bound_ms = 250; // a stalled output pipe must not hold up join()
                io.write_stop = &pp.stop;
                defer io.write_stop = null;
                const t0 = sync.now();
                var ev: rtm.Event = undefined;
                while (!pp.stop.load(.acquire)) {
                    // Bounded wait so the stop flag is observed even when no event ever arrives.
                    if (r.nextEvent(sync.now() +| 50 * std.time.ns_per_ms, &ev)) {
                        if (pp.stop.load(.acquire)) break;
                        print(&ev, c, t0);
                    }
                    if (!r.running.load(.acquire)) break;
                }
            }
        }.run;
        p.thread = try sync.spawn(run, .{ p, rt, ctx });
    }

    /// Idempotent. After it returns the thread no longer touches the runtime.
    pub fn join(p: *Pump) void {
        p.stop.store(true, .release);
        if (p.thread) |t| t.join();
        p.thread = null;
    }
};

fn stdinLoop(p: *Pump, rt: *rtm.Runtime, on_line: *const fn (*rtm.Runtime, []const u8) void) void {
    var line_buf: [4096]u8 = undefined;
    var reader = io.LineReader.init(0, &line_buf);
    reader.stop = &p.stop;
    while (reader.next()) |line| {
        if (p.stop.load(.acquire)) break;
        const t = std.mem.trim(u8, line, " \t");
        if (t.len == 0) continue;
        on_line(rt, t);
    }
}
