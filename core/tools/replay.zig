//! Replays one or more trace files and prints the canonical command-stream hash for each.
//! Usage: replay <trace>...   Prints one line per trace: hash, counts, arch, build mode, replay time.
const std = @import("std");
const trace = @import("trace");
const builtin = @import("builtin");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) {
        std.debug.print("usage: replay <trace>...\n", .{});
        std.process.exit(2);
    }
    for (args[1..]) |path| {
        const data = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 30));
        defer gpa.free(data);
        const t0 = std.Io.Timestamp.now(io, .awake).nanoseconds;
        const r = try trace.replay(gpa, data);
        const dt = std.Io.Timestamp.now(io, .awake).nanoseconds - t0;
        std.debug.print("{s}: hash={x:0>16} commands={d} feeds={d} polls={d} observations={d} posted={d} arch={s} mode={s} replay_ms={d}\n", .{
            path,                       r.hash,                 r.commands,               r.feeds, r.polls, r.stats.observations, r.stats.actions_posted,
            @tagName(builtin.cpu.arch), @tagName(builtin.mode), @divTrunc(dt, 1_000_000),
        });
    }
}
