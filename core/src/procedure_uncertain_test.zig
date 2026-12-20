//! A step that may already have run is never reported as a failure of the procedure: every exit that follows a
//! possible execution ends the run `unverified` and leaves the store's failure counters and trust untouched.
const std = @import("std");
const hub = @import("procedure.zig");
const fx = @import("procedure_fixture.zig");
const testing = std.testing;
const Rig = fx.Rig;
const Sim = fx.Sim;
const Outcome = fx.Outcome;
const Runner = hub.Runner;
const verify_timeout_ns: u64 = 1_500_000_000;
const never = std.math.maxInt(u32);

/// Start a fill run, dispatch once with an unknown result and poll until the runner asks to dispatch again.
fn dispatchUnknownThenRetry(r: *Rig, idx: usize, run: *Runner, now: *u64) !void {
    r.a.setField("");
    r.a.sets = 0;
    r.a.snap(90);
    try testing.expectEqual(hub.Fail.none, run.start(r.a.t.d, &r.lab.store, idx, 100, false));
    try testing.expect(run.setParam("name", "alice"));
    run.bind(1, 1, 7);
    run.setGen(7);
    now.* = 1_000_000;
    const act = run.next(r.a.t.d, now.*, null).act;
    try testing.expectEqual(@as(?hub.Fail, null), run.executedResult(act.token, now.*, .unverified, verify_timeout_ns));
    try testing.expect(run.maybe_ran);
    while (true) {
        now.* += run.pollDelay();
        r.a.snap(now.*);
        switch (run.poll(r.a.t.d, now.*)) {
            .retry => return,
            .pending => continue,
            else => return error.TestUnexpectedResult,
        }
    }
}

fn expectUncertain(r: *Rig, idx: usize, run: *const Runner, why: hub.verify.Reason) !void {
    try testing.expectEqual(hub.RunOutcome.unverified, run.outcome);
    try testing.expectEqual(why, run.unverified_reason);
    const p = &r.lab.store.procs[idx];
    var copy = run.*;
    copy.conclude(&r.lab.store, idx, false);
    try testing.expectEqual(@as(u32, 0), p.failures);
    try testing.expectEqual(@as(u32, 0), p.fail_streak);
    try testing.expectEqual(@as(u32, 1), p.unverified);
    try testing.expect(p.state != .invalidated);
}

test "an exhausted repeat budget after a possible execution is unverified, not a failure" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordFill();
    var run: Runner = .{};
    var sim: Sim = .{ .fail_first = 1, .first_exec = .unverified, .exec = .retryable, .apply_from = never };
    try testing.expectEqual(Outcome.unverified, try r.fill(idx, "", "alice", &sim, &run));
    try testing.expectEqual(@as(u32, 1 + run.rec.budget.act_retries), sim.dispatches);
    try expectUncertain(r, idx, &run, .repeat_unsafe);
}

test "a non-execution reported after a possible execution is unverified, not a failure" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordFill();
    var run: Runner = .{};
    var sim: Sim = .{ .fail_first = 1, .first_exec = .unverified, .exec = .not_executed, .apply_from = never };
    try testing.expectEqual(Outcome.unverified, try r.fill(idx, "", "alice", &sim, &run));
    try testing.expectEqual(@as(u32, 2), sim.dispatches);
    try expectUncertain(r, idx, &run, .repeat_unsafe);
}

test "a denial after a possible execution does not count against the procedure" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordFill();
    var run: Runner = .{};
    var sim: Sim = .{ .fail_first = 1, .first_exec = .unverified, .exec = .declined, .apply_from = never };
    try testing.expectEqual(Outcome.unverified, try r.fill(idx, "", "alice", &sim, &run));
    try expectUncertain(r, idx, &run, .repeat_unsafe);
}

test "an observation outage between possible executions ends the run unverified" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordFill();
    var run: Runner = .{};
    var now: u64 = 0;
    try dispatchUnknownThenRetry(r, idx, &run, &now);
    var guard: u8 = 0;
    while (run.observationFailed(now)) |until| : (guard += 1) {
        try testing.expect(guard < 16);
        now = until;
    }
    try expectUncertain(r, idx, &run, .observation_unavailable);
}

test "resolution exhaustion after a possible execution is unverified and the control is never pressed again" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordFill();
    var run: Runner = .{};
    var now: u64 = 0;
    try dispatchUnknownThenRetry(r, idx, &run, &now);
    r.a.hide_field = true;
    var guard: u8 = 0;
    while (true) : (guard += 1) {
        try testing.expect(guard < 16);
        r.a.snap(now);
        switch (run.next(r.a.t.d, now, null)) {
            .wait => |until| now = until,
            .fail => |f| {
                try testing.expectEqual(hub.Fail.anchor_missing, f);
                break;
            },
            else => return error.TestUnexpectedResult,
        }
    }
    try testing.expectEqual(@as(u32, 0), r.a.sets);
    try expectUncertain(r, idx, &run, .identity_changed);
}

test "an untrusted anchor after a possible execution does not invalidate the procedure" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordFill();
    var run: Runner = .{};
    var now: u64 = 0;
    try dispatchUnknownThenRetry(r, idx, &run, &now);
    _ = run.fail(.anchor_suspect);
    try expectUncertain(r, idx, &run, .identity_changed);
}

test "without a possible execution the same exits are still failures" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordFill();
    var run: Runner = .{};
    var sim: Sim = .{ .exec = .retryable, .apply_from = never };
    try testing.expectEqual(Outcome.failed, try r.fill(idx, "", "alice", &sim, &run));
    try testing.expectEqual(hub.RunOutcome.failed, run.outcome);
    run.conclude(&r.lab.store, idx, false);
    try testing.expectEqual(@as(u32, 1), r.lab.store.procs[idx].failures);
    var s2: Sim = .{ .exec = .not_executed, .apply_from = never };
    try testing.expectEqual(Outcome.failed, try r.fill(idx, "", "alice", &s2, &run));
}

test "a confirmed execution whose expectation stays unmet is still a failure" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordFill();
    var run: Runner = .{};
    var sim: Sim = .{ .fail_first = 1, .first_exec = .unverified, .exec = .done, .apply_from = never };
    try testing.expectEqual(Outcome.failed, try r.fill(idx, "", "alice", &sim, &run));
    try testing.expectEqual(hub.Fail.expectation_failed, run.last_fail);
}
