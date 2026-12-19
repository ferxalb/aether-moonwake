//! The confirmation worker: shows a system confirmation alert for an action or safety prompt (confirm mode `dialog`)
//! and posts the answer back as a correlated control message. Split from `runtime_workers.zig` to keep both small.
const std = @import("std");
const moonwake = @import("moonwake");
const sync = @import("sync.zig");
const mac = @import("platform.zig");
const runtime = @import("runtime.zig");

const Runtime = runtime.Runtime;
const Msg = runtime.Msg;

/// GenCheck that also fails once the runtime stops, so a blocking prompt ends at teardown.
const LiveCheck = struct {
    rt: *Runtime,
    gen: u32,
    pub fn ok(g: LiveCheck) bool {
        return g.rt.running.load(.acquire) and moonwake.moonwake_current_gen(g.rt.engine) == g.gen;
    }
};

pub fn confirmLoop(rt: *Runtime) void {
    while (rt.confirm_q.pop(std.math.maxInt(u64))) |job| {
        switch (job.kind) {
            .quit => return,
            .action, .safety => {
                // Never show a confirmation dialog for an already-cancelled or superseded generation.
                if (job.gen != moonwake.moonwake_current_gen(rt.engine)) continue;
                // Withdrawn as soon as the task is stopped or replaced, or the runtime shuts down (bounded teardown).
                const still: LiveCheck = .{ .rt = rt, .gen = job.gen };
                const ok = mac.confirmAlert("AETHER Moonwake needs your confirmation", job.text[0..job.len], rt.opts.confirm_timeout_s, still);
                if (job.gen != moonwake.moonwake_current_gen(rt.engine)) continue;
                const msg: Msg = if (job.kind == .safety)
                    .{ .kind = .safety_answer, .task_id = job.task_id, .confirm_id = job.confirm_id, .gen = job.gen, .flag = ok }
                else
                    .{ .kind = .confirm, .a = job.id, .task_id = job.task_id, .confirm_id = job.confirm_id, .gen = job.gen, .flag = ok };
                while (!rt.postControl(msg)) {
                    if (!rt.running.load(.acquire) or job.gen != moonwake.moonwake_current_gen(rt.engine)) break;
                    sync.sleepNs(2 * std.time.ns_per_ms);
                }
            },
        }
    }
}
