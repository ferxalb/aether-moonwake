//! Procedure replay on a tool thread: observe, resolve, dispatch, verify and recover, all bounded and cancellable.
//!
//! The runner (core `procedure_run.zig`) decides; this file only moves data and time. Rules enforced here:
//!   * every boundary re-reads the cancellation generation and hands it to the runner (`setGen`), so a Stop, takeover or
//!     confirmation denial drops pending recovery work before anything else is dispatched;
//!   * waits are absolute monotonic deadlines slept toward in <= 5 ms cancellable slices, never fixed sleeps;
//!   * a dispatch is reported with the engine's own result (done / unverified / retryable / declined); an
//!     acknowledgement never counts as proof, the runner verifies the recorded expectation from fresh observations.
const std = @import("std");
const moonwake = @import("moonwake");
const sync = @import("sync.zig");
const runtime = @import("runtime.zig");

const Runtime = runtime.Runtime;
const DeskKind = Runtime.DeskKind;
const P = moonwake.procedure;

fn live(rt: *Runtime, gen: u32) bool {
    return rt.running.load(.acquire) and moonwake.moonwake_current_gen(rt.engine) == gen;
}

/// Sleep toward the monotonic time `until` in short slices. False when the generation changed meanwhile.
pub fn waitUntil(rt: *Runtime, until: u64, gen: u32) bool {
    while (true) {
        if (!live(rt, gen)) return false;
        const now = sync.now();
        if (now >= until) return true;
        sync.sleepNs(@min(until - now, 5 * std.time.ns_per_ms));
    }
}

const Prepared = union(enum) {
    finished,
    wait: u64,
    act: struct { act: P.Act, id: u64, lab: [64]u8, lab_len: usize, txt: [P.param_value_cap]u8, txt_len: usize },
};

/// Under the desk lock: advance the runner one step and copy what the dispatch needs.
fn prepare(rt: *Runtime, gen: u32) Prepared {
    const s = rt.desk_s;
    const d = s.desk;
    rt.desk_mu.lock();
    defer rt.desk_mu.unlock();
    s.run.setGen(moonwake.moonwake_current_gen(rt.engine));
    var p: Prepared = .{ .act = undefined };
    switch (s.run.next(d, sync.now(), null)) {
        .done, .fail => return .finished,
        .wait => |until| return .{ .wait = until },
        .act => |a| p.act.act = a,
    }
    _ = gen;
    const act = p.act.act;
    p.act.id = 0;
    p.act.lab_len = 0;
    if (act.kind != .key) {
        const e = d.elem(act.slot).?;
        p.act.id = e.id;
        p.act.lab_len = @min(e.label_len, p.act.lab.len);
        @memcpy(p.act.lab[0..p.act.lab_len], e.label[0..p.act.lab_len]);
    }
    p.act.txt_len = @min(act.text.len, p.act.txt.len);
    @memcpy(p.act.txt[0..p.act.txt_len], act.text[0..p.act.txt_len]);
    return p;
}

fn execKind(o: Runtime.StepOutcome) P.Exec {
    return switch (o) {
        .done => .done,
        .unverified => .unverified,
        .not_executed => .not_executed,
        .retryable => .retryable,
        .declined => .declined,
    };
}

/// Runs the whole procedure; returns false when the run was cancelled (Stop, takeover, shutdown).
fn replay(rt: *Runtime, expected_gen: u32, steps: *u32) bool {
    const s = rt.desk_s;
    const d = s.desk;
    const verify_timeout: u64 = 1500 * std.time.ns_per_ms;
    outer: while (true) {
        if (!live(rt, expected_gen)) return false;
        if (!rt.deskRefreshGen(1500, expected_gen)) {
            if (!live(rt, expected_gen)) return false;
            rt.desk_mu.lock();
            const until = s.run.observationFailed(sync.now());
            rt.desk_mu.unlock();
            if (until) |u| {
                if (!waitUntil(rt, u, expected_gen)) return false;
                continue :outer;
            }
            return true;
        }
        if (!live(rt, expected_gen)) return false;
        const prep = prepare(rt, expected_gen);
        switch (prep) {
            .finished => return true,
            .wait => |until| {
                if (!waitUntil(rt, until, expected_gen)) return false;
                continue :outer;
            },
            .act => |a| {
                const act = a.act;
                const kind: DeskKind = switch (act.kind) {
                    .press, .focus, .select => .press,
                    .set_value => .set_value,
                    .key => .key,
                    .scroll => .scroll,
                };
                const step_arg: u32 = if (kind == .scroll) @as(u16, @bitCast(act.scroll_dy)) else act.key;
                const outcome = rt.deskStepWithGen(kind, a.id, a.lab[0..a.lab_len], a.txt[0..a.txt_len], step_arg, act.force_confirm, expected_gen);
                if (!live(rt, expected_gen)) return false;
                rt.desk_mu.lock();
                s.run.setGen(moonwake.moonwake_current_gen(rt.engine));
                const bad = s.run.executedResult(act.token, sync.now(), execKind(outcome), verify_timeout);
                const verifying = s.run.awaiting == .verify;
                rt.desk_mu.unlock();
                if (bad != null) return true;
                if (!verifying) continue :outer; // confirmed not executed: observe and resolve again within budget
                while (true) {
                    if (!live(rt, expected_gen)) return false;
                    if (!rt.deskRefreshGen(1500, expected_gen)) {
                        if (!live(rt, expected_gen)) return false;
                        rt.desk_mu.lock();
                        const until = s.run.observationFailed(sync.now());
                        rt.desk_mu.unlock();
                        if (until) |u| {
                            if (!waitUntil(rt, u, expected_gen)) return false;
                            continue;
                        }
                        return true;
                    }
                    rt.desk_mu.lock();
                    s.run.setGen(moonwake.moonwake_current_gen(rt.engine));
                    const v = s.run.poll(d, sync.now());
                    const delay = s.run.pollDelay();
                    rt.desk_mu.unlock();
                    switch (v) {
                        .ok => {
                            steps.* += 1;
                            continue :outer;
                        },
                        .retry => continue :outer,
                        .pending => if (!waitUntil(rt, sync.now() + delay, expected_gen)) return false,
                        .failed, .unverified, .stopped => return true,
                    }
                }
            },
        }
    }
}

pub fn deskRunWithGen(rt: *Runtime, arg: []const u8, out: []u8, expected_gen: u32) []const u8 {
    return deskRunWithIdentity(rt, arg, out, expected_gen, 0, 0);
}

pub fn deskRunWithIdentity(rt: *Runtime, arg: []const u8, out: []u8, expected_gen: u32, task_id: u64, op_id: u64) []const u8 {
    rt.desk_op_mu.lock();
    defer rt.desk_op_mu.unlock();
    var w = moonwake.resolve.BufWriter{ .buf = out };
    var it = std.mem.tokenizeAny(u8, arg, " \t");
    const name = it.next() orelse return "usage: proc run <name> [k=v ...]";
    if (!live(rt, expected_gen)) return "stopped";
    _ = rt.deskRefreshGen(1500, expected_gen);
    if (!live(rt, expected_gen)) return "stopped";
    rt.desk_mu.lock();
    const s = rt.desk_s;
    const d = s.desk;
    s.n.proc_runs += 1;
    const idx = s.store.find(name) orelse {
        rt.desk_mu.unlock();
        return "unknown procedure";
    };
    // Imported procedures stay untrusted until a human-approved run: `trusted=` is never granted implicitly.
    const f = s.run.start(d, &s.store, idx, sync.now(), false);
    if (f != .none) {
        s.n.proc_refused += 1;
        rt.desk_mu.unlock();
        w.print("refused: {s}", .{P.failName(f)});
        return out[0..w.len];
    }
    s.run.bind(task_id, op_id, expected_gen);
    while (it.next()) |kv| {
        const eq_at = std.mem.indexOfScalar(u8, kv, '=') orelse {
            s.run.active = false;
            rt.desk_mu.unlock();
            return "parameters are k=v";
        };
        if (!s.run.setParam(kv[0..eq_at], kv[eq_at + 1 ..])) {
            s.run.active = false;
            rt.desk_mu.unlock();
            return "bad parameter";
        }
    }
    rt.desk_mu.unlock();
    var steps: u32 = 0;
    const ran = replay(rt, expected_gen, &steps);
    // Commit boundary: the cancellation check runs under desk_mu, after any wait for the lock, so a Stop that landed
    // while this thread waited records no result. The check is the linearization point: a Stop after it is ordered
    // after the commit, and the verified result is kept.
    rt.desk_mu.lock();
    defer rt.desk_mu.unlock();
    if (!ran or !live(rt, expected_gen)) {
        s.run.cancel();
        return "stopped";
    }
    const r = &s.run;
    const ok = r.outcome == .verified;
    r.conclude(&s.store, idx, ok);
    switch (r.outcome) {
        .verified => {
            s.n.proc_ok += 1;
            w.print("ok steps={d}", .{steps});
        },
        .unverified => {
            s.n.proc_unverified += 1;
            w.print("unverified: {s} at step {d}; {d} step(s) verified, later steps were not run", .{ P.verify.reasonName(r.unverified_reason), r.unverified_step + 1, steps });
        },
        else => {
            s.n.proc_refused += 1;
            w.print("failed: {s} at step {d} (best={d} runner-up={d})", .{ P.failName(r.last_fail), r.failed_step + 1, r.last_res.score, r.last_res.second });
        },
    }
    return out[0..w.len];
}
