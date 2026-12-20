//! Bounded local recovery, lost acknowledgements, duplicate side effects and cancellation at every recovery stage.
//! The application oracle (`App`) counts the side effects that really happened.
const std = @import("std");
const abi = @import("abi.zig");
const hub = @import("procedure.zig");
const fx = @import("procedure_fixture.zig");
const testing = std.testing;
const App = fx.App;
const Sim = fx.Sim;
const Rig = fx.Rig;
const Outcome = fx.Outcome;
const Runner = hub.Runner;
const Recorder = hub.Recorder;
const Fail = hub.Fail;
const never = std.math.maxInt(u32);

test "delayed accessibility updates are recovered by observing again, without a second action" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordPress(3);
    r.a.hide_apply = true;
    var run: Runner = .{};
    var sim: Sim = .{ .reveal_apply_at_wait = 2 };
    try testing.expectEqual(Outcome.verified, try r.replay(idx, &sim, &run, false));
    try testing.expectEqual(@as(u32, 2), sim.waits);
    try testing.expectEqual(@as(u32, 1), sim.dispatches);
    try testing.expectEqual(@as(u32, 1), r.a.presses);
}

test "a control that never returns fails within the bounded budget and nothing runs" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordPress(3);
    r.a.hide_apply = true;
    var run: Runner = .{};
    var sim: Sim = .{};
    try testing.expectEqual(Outcome.failed, try r.replay(idx, &sim, &run, false));
    try testing.expectEqual(Fail.anchor_missing, sim.last_fail);
    try testing.expect(sim.waits <= run.rec.budget.resolve_attempts);
    try testing.expectEqual(@as(u32, 0), r.a.presses);
}

test "a temporarily disabled control is waited for, then pressed once" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordPress(3);
    r.a.apply_enabled = false;
    var run: Runner = .{};
    var sim: Sim = .{ .enable_apply_at_wait = 1 };
    try testing.expectEqual(Outcome.verified, try r.replay(idx, &sim, &run, false));
    try testing.expectEqual(@as(u32, 1), r.a.presses);
    // never enabled: refused after the budget
    r.a.apply_enabled = false;
    r.a.setStatus("-");
    var s2: Sim = .{};
    try testing.expectEqual(Outcome.failed, try r.replay(idx, &s2, &run, false));
    try testing.expectEqual(Fail.target_disabled, s2.last_fail);
}

test "a moved window is re-resolved and a duplicate control is never guessed" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordPress(3);
    r.a.ox = 320;
    var run: Runner = .{};
    var sim: Sim = .{};
    try testing.expectEqual(Outcome.verified, try r.replay(idx, &sim, &run, false));
    r.a.setStatus("-");
    r.a.presses = 0;
    r.a.dup_apply = true;
    var s2: Sim = .{};
    try testing.expectEqual(Outcome.failed, try r.replay(idx, &s2, &run, false));
    try testing.expectEqual(Fail.anchor_ambiguous, s2.last_fail);
    try testing.expectEqual(@as(u32, 0), r.a.presses);
}

test "recoverable observation failures retry within budget and never act on stale data" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordPress(3);
    var run: Runner = .{};
    var sim: Sim = .{ .obs_failures = 2 };
    try testing.expectEqual(Outcome.verified, try r.replay(idx, &sim, &run, false));
    try testing.expectEqual(@as(u32, 1), r.a.presses);
    r.a.setStatus("-");
    r.a.presses = 0;
    var s2: Sim = .{ .obs_failures = 9 };
    try testing.expectEqual(Outcome.failed, try r.replay(idx, &s2, &run, false));
    try testing.expectEqual(Fail.observation_failed, run.last_fail);
    try testing.expectEqual(@as(u32, 0), s2.dispatches);
    try testing.expectEqual(@as(u32, 0), r.a.presses);
}

test "an observation outage after dispatch ends unverified, never failed or repeated" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordPress(3);
    var run: Runner = .{};
    r.a.snap(100);
    try testing.expectEqual(Fail.none, run.start(r.a.t.d, &r.lab.store, idx, 100, false));
    const act = run.next(r.a.t.d, 100, null).act;
    r.a.react("Apply", .press, "");
    try testing.expect(run.executedResult(act.token, 100, .done, 1_000) == null);
    var now: u64 = 100;
    var n: u32 = 0;
    while (run.observationFailed(now)) |until| : (n += 1) now = until;
    try testing.expectEqual(@as(u32, run.rec.budget.obs_retries), n);
    try testing.expectEqual(hub.RunOutcome.unverified, run.outcome);
    try testing.expectEqual(hub.verify.Reason.observation_unavailable, run.unverified_reason);
    try testing.expectEqual(@as(u32, 1), r.a.presses);
}

test "a lost acknowledgement is verified from the application state and not repeated" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordPress(3);
    var run: Runner = .{};
    var sim: Sim = .{ .exec = .unverified }; // the press ran; its acknowledgement said "no effect seen"
    try testing.expectEqual(Outcome.verified, try r.replay(idx, &sim, &run, false));
    try testing.expectEqual(@as(u32, 1), sim.dispatches);
    try testing.expectEqual(@as(u32, 1), r.a.presses);
}

test "a press whose outcome is unknown is never repeated: no duplicate side effect" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordPress(3);
    var run: Runner = .{};
    var sim: Sim = .{ .exec = .unverified, .apply_from = never };
    try testing.expectEqual(Outcome.unverified, try r.replay(idx, &sim, &run, false));
    try testing.expectEqual(hub.verify.Reason.repeat_unsafe, run.unverified_reason);
    try testing.expectEqual(@as(u32, 1), sim.dispatches);
    try testing.expectEqual(@as(u32, 0), r.a.presses);
    // the engine saw an effect but the recorded expectation is not met: failed, and still not repeated
    var s2: Sim = .{ .exec = .done, .apply_from = never };
    try testing.expectEqual(Outcome.failed, try r.replay(idx, &s2, &run, false));
    try testing.expectEqual(@as(u32, 1), s2.dispatches);
}

test "setting a value is safe to repeat, within bounds, and only when not consequential" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordFill();
    var run: Runner = .{};
    var sim: Sim = .{ .exec = .unverified, .apply_from = 2 };
    try testing.expectEqual(Outcome.verified, try r.fill(idx, "", "alice", &sim, &run));
    try testing.expectEqual(@as(u32, 2), sim.dispatches);
    var s2: Sim = .{ .exec = .unverified, .apply_from = never };
    try testing.expectEqual(Outcome.unverified, try r.fill(idx, "", "alice", &s2, &run));
    try testing.expectEqual(@as(u32, 1 + run.rec.budget.act_retries), s2.dispatches);
    r.lab.store.procs[idx].steps[0].consequential = true;
    var s3: Sim = .{ .exec = .unverified, .apply_from = never };
    try testing.expectEqual(Outcome.unverified, try r.fill(idx, "", "alice", &s3, &run));
    try testing.expectEqual(@as(u32, 1), s3.dispatches);
}

test "a confirmed non-execution is retried within budget; a denial ends the run at once" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordPress(3);
    var run: Runner = .{};
    var sim: Sim = .{ .fail_first = 2, .first_exec = .retryable, .apply_from = 3 };
    try testing.expectEqual(Outcome.verified, try r.replay(idx, &sim, &run, false));
    try testing.expectEqual(@as(u32, 3), sim.dispatches);
    try testing.expectEqual(@as(u32, 1), r.a.presses);
    r.a.setStatus("-");
    r.a.presses = 0;
    var s2: Sim = .{ .fail_first = 9, .first_exec = .retryable, .apply_from = never };
    try testing.expectEqual(Outcome.failed, try r.replay(idx, &s2, &run, false));
    try testing.expectEqual(@as(u32, 1 + run.rec.budget.act_retries), s2.dispatches);
    var s3: Sim = .{ .exec = .declined, .apply_from = never };
    try testing.expectEqual(Outcome.failed, try r.replay(idx, &s3, &run, false));
    try testing.expectEqual(Fail.declined, run.last_fail);
    try testing.expectEqual(@as(u32, 1), s3.dispatches);
    run.conclude(&r.lab.store, idx, false);
    try testing.expect(r.lab.store.procs[idx].state == .valid);
    try testing.expectEqual(@as(u32, 0), r.a.presses);
}

test "a stale acknowledgement for an earlier dispatch is ignored" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordPress(3);
    var run: Runner = .{};
    r.a.snap(100);
    try testing.expectEqual(Fail.none, run.start(r.a.t.d, &r.lab.store, idx, 100, false));
    const act = run.next(r.a.t.d, 100, null).act;
    try testing.expect(run.executedResult(act.token +% 1, 100, .done, 1_000) != null);
    try testing.expect(run.awaiting == .exec); // untouched: still waiting for the right acknowledgement
    try testing.expect(run.executedResult(act.token, 100, .done, 1_000) == null);
}

test "Stop at every recovery stage invalidates pending work and runs nothing more" {
    // stage 1: while waiting to observe again
    {
        const r = try Rig.init();
        defer r.deinit();
        const idx = try r.recordPress(3);
        r.a.hide_apply = true;
        var run: Runner = .{};
        var sim: Sim = .{ .stop_on_wait = 1, .reveal_apply_at_wait = 1 };
        try testing.expectEqual(Outcome.stopped, try r.replay(idx, &sim, &run, false));
        try testing.expectEqual(@as(u32, 0), r.a.presses);
    }
    // stage 2: right after the first dispatch, while verification is pending
    {
        const r = try Rig.init();
        defer r.deinit();
        const idx = try r.recordPress(3);
        var run: Runner = .{};
        var sim: Sim = .{ .stop_after = 1, .apply_from = never };
        try testing.expectEqual(Outcome.stopped, try r.replay(idx, &sim, &run, false));
        try testing.expectEqual(@as(u32, 1), sim.dispatches);
        run.conclude(&r.lab.store, idx, false);
        try testing.expectEqual(@as(u32, 0), r.lab.store.procs[idx].uses); // a stopped run says nothing about the procedure
    }
    // stage 3: between a confirmed non-run and its retry
    {
        const r = try Rig.init();
        defer r.deinit();
        const idx = try r.recordPress(3);
        var run: Runner = .{};
        var sim: Sim = .{ .stop_after = 1, .fail_first = 5, .first_exec = .retryable, .apply_from = never };
        try testing.expectEqual(Outcome.stopped, try r.replay(idx, &sim, &run, false));
        try testing.expectEqual(@as(u32, 1), sim.dispatches);
    }
    // stage 4: before a safe repeat of a maybe-executed set
    {
        const r = try Rig.init();
        defer r.deinit();
        const idx = try r.recordFill();
        var run: Runner = .{};
        var sim: Sim = .{ .stop_after = 1, .exec = .unverified, .apply_from = never };
        try testing.expectEqual(Outcome.stopped, try r.fill(idx, "", "alice", &sim, &run));
        try testing.expectEqual(@as(u32, 1), sim.dispatches);
    }
    // stage 5: while retrying a failed observation
    {
        const r = try Rig.init();
        defer r.deinit();
        const idx = try r.recordPress(3);
        var run: Runner = .{};
        r.a.snap(100);
        try testing.expectEqual(Fail.none, run.start(r.a.t.d, &r.lab.store, idx, 100, false));
        run.bind(1, 1, 7);
        run.setGen(8);
        try testing.expect(run.observationFailed(100) == null);
        try testing.expectEqual(hub.RunOutcome.stopped, run.outcome);
        try testing.expect(run.next(r.a.t.d, 100, null) == .fail);
        try testing.expectEqual(@as(u32, 0), r.a.presses);
    }
}

test "a stale generation never lets an old run act" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordPress(3);
    var run: Runner = .{};
    r.a.snap(100);
    try testing.expectEqual(Fail.none, run.start(r.a.t.d, &r.lab.store, idx, 100, false));
    run.bind(1, 1, 3);
    run.setGen(4); // takeover or Stop landed before the first action
    try testing.expect(run.next(r.a.t.d, 100, null) == .fail);
    try testing.expectEqual(hub.RunOutcome.stopped, run.outcome);
    try testing.expectEqual(@as(u32, 0), r.a.presses);
}

test "an unexpected dialog stops the run at once instead of waiting or guessing" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordPress(3);
    var run: Runner = .{};
    r.a.snap(100);
    try testing.expectEqual(Fail.none, run.start(r.a.t.d, &r.lab.store, idx, 100, false));
    r.a.hide_apply = true; // a dialog opens after the run began and blocks the target
    r.a.dialog = true;
    var sim: Sim = .{};
    try testing.expectEqual(Outcome.failed, sim.drive(&r.a, &run));
    try testing.expectEqual(Fail.unexpected_window, sim.last_fail);
    try testing.expectEqual(@as(u32, 0), sim.waits);
    try testing.expectEqual(@as(u32, 0), r.a.presses);
    // interference is not a defect of the procedure
    run.conclude(&r.lab.store, idx, false);
    try testing.expectEqual(@as(u32, 0), r.lab.store.procs[idx].failures);
    try testing.expect(r.lab.store.procs[idx].state == .valid);
}

// The recoverable population, fixed before any measurement: every scenario below is a transient fault the budgets are
// meant to absorb. Success means the run verified AND the oracle saw exactly one real side effect. The denominator is the
// literal length of the generated list; nothing is dropped or reweighted after the fact.
const Scenario = enum { delayed_ax, disabled_then_enabled, window_moved, refresh_failures, transient_rejects, lost_ack_idempotent, lost_ack_applied };

fn runScenario(kind: Scenario, k: u32) !bool {
    const r = try Rig.init();
    defer r.deinit();
    var run: Runner = .{};
    switch (kind) {
        .delayed_ax => {
            const idx = try r.recordPress(3);
            r.a.hide_apply = true;
            var sim: Sim = .{ .reveal_apply_at_wait = k };
            const o = try r.replay(idx, &sim, &run, false);
            return o == .verified and r.a.presses == 1 and sim.dispatches == 1;
        },
        .disabled_then_enabled => {
            const idx = try r.recordPress(3);
            r.a.apply_enabled = false;
            var sim: Sim = .{ .enable_apply_at_wait = k };
            const o = try r.replay(idx, &sim, &run, false);
            return o == .verified and r.a.presses == 1 and sim.dispatches == 1;
        },
        .window_moved => {
            const idx = try r.recordPress(3);
            r.a.ox = 50 + @as(i32, @intCast(k)) * 37;
            var sim: Sim = .{};
            const o = try r.replay(idx, &sim, &run, false);
            return o == .verified and r.a.presses == 1;
        },
        .refresh_failures => {
            const idx = try r.recordPress(3);
            var sim: Sim = .{ .obs_failures = k };
            const o = try r.replay(idx, &sim, &run, false);
            return o == .verified and r.a.presses == 1 and sim.dispatches == 1;
        },
        .transient_rejects => {
            const idx = try r.recordPress(3);
            var sim: Sim = .{ .fail_first = k, .first_exec = .retryable, .apply_from = k + 1 };
            const o = try r.replay(idx, &sim, &run, false);
            return o == .verified and r.a.presses == 1;
        },
        .lost_ack_idempotent => {
            const idx = try r.recordFill();
            var sim: Sim = .{ .exec = .unverified, .apply_from = k };
            const o = try r.fill(idx, "", "alice", &sim, &run);
            return o == .verified and r.a.field_len == 5;
        },
        .lost_ack_applied => {
            const idx = try r.recordPress(3);
            var sim: Sim = .{ .exec = .unverified };
            const o = try r.replay(idx, &sim, &run, false);
            return o == .verified and r.a.presses == 1 and sim.dispatches == 1;
        },
    }
}

test "recoverable transient fixtures: at least 95 percent recover, with no duplicate side effects" {
    // (scenario, parameter values): delays of 1..3 observations (within the 4-attempt budget), 0..3 refresh failures,
    // 1..2 confirmed non-runs, a lost acknowledgement on a safe set that applied on dispatch 1 or 2, window offsets.
    const plan = [_]struct { s: Scenario, ks: []const u32 }{
        .{ .s = .delayed_ax, .ks = &.{ 1, 2, 3 } },
        .{ .s = .disabled_then_enabled, .ks = &.{ 1, 2, 3 } },
        .{ .s = .window_moved, .ks = &.{ 1, 2, 3, 4, 5, 6 } },
        .{ .s = .refresh_failures, .ks = &.{ 1, 2, 3 } },
        .{ .s = .transient_rejects, .ks = &.{ 1, 2 } },
        .{ .s = .lost_ack_idempotent, .ks = &.{ 1, 2 } },
        .{ .s = .lost_ack_applied, .ks = &.{0} },
    };
    var total: u32 = 0;
    var recovered: u32 = 0;
    for (plan) |p| for (p.ks) |k| {
        total += 1;
        if (try runScenario(p.s, k)) recovered += 1;
    };
    try testing.expectEqual(@as(u32, 20), total);
    try testing.expect(recovered * 100 >= total * 95);
    std.debug.print("recoverable fixtures: {d}/{d} recovered\n", .{ recovered, total });
}
