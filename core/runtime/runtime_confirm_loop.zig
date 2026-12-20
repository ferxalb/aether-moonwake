//! The confirmation worker: shows a system confirmation alert for an action or safety prompt (confirm mode `dialog`)
//! and posts the answer back as a correlated control message. Split from `runtime_workers.zig` to keep both small.
const std = @import("std");
const moonwake = @import("moonwake");
const sync = @import("sync.zig");
const mac = @import("platform.zig");
const runtime = @import("runtime.zig");

const Runtime = runtime.Runtime;
const Msg = runtime.Msg;

/// GenCheck that also fails when the runtime stops or the confirmation is retired, so a blocking prompt ends promptly.
const LiveCheck = struct {
    rt: *Runtime,
    task_id: u64,
    confirm_id: u64,
    gen: u32,
    pub fn ok(g: LiveCheck) bool {
        if (!g.rt.running.load(.acquire)) return false;
        if (moonwake.moonwake_current_gen(g.rt.engine) != g.gen) return false;
        if (g.task_id == 0) {
            const dc = g.rt.deskConfirmSnapshot();
            return dc.confirm_id == g.confirm_id and dc.gen == g.gen;
        }
        const s = g.rt.snapshot();
        return s.caps.needs_confirm and s.task_id == g.task_id and s.confirm_id == g.confirm_id and s.gen == g.gen;
    }
};

pub fn confirmLoop(rt: *Runtime) void {
    while (rt.confirm_q.pop(std.math.maxInt(u64))) |job| {
        switch (job.kind) {
            .quit => return,
            .action, .safety => {
                // Withdrawn as soon as the confirmation is retired, stopped or replaced, or the runtime shuts down.
                const still: LiveCheck = .{ .rt = rt, .task_id = job.task_id, .confirm_id = job.confirm_id, .gen = job.gen };
                if (!still.ok()) continue;
                const ok = mac.confirmAlert("AETHER Moonwake needs your confirmation", job.text[0..job.len], rt.opts.confirm_timeout_s, still);
                if (!still.ok()) continue;
                const msg: Msg = if (job.kind == .safety)
                    .{ .kind = .safety_answer, .task_id = job.task_id, .confirm_id = job.confirm_id, .op_id = job.proposal_id, .gen = job.gen, .flag = ok }
                else
                    .{ .kind = .confirm, .a = job.id, .task_id = job.task_id, .confirm_id = job.confirm_id, .gen = job.gen, .flag = ok };
                while (!rt.postControl(msg)) {
                    if (!still.ok()) break;
                    sync.sleepNs(2 * std.time.ns_per_ms);
                }
            },
        }
    }
}
