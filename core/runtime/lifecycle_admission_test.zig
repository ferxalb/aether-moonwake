//! Deterministic tests for admission against Stop, takeover ownership and result recovery: the runtime runs
//! without a decision thread, so this thread decides and every ordering is chosen explicitly.
const std = @import("std");
const moonwake = @import("moonwake");
const rtm = @import("runtime.zig");
const rpc = @import("rpc.zig");
const sync = @import("sync.zig");
const race = @import("lifecycle_race_test.zig");
const results = @import("runtime_results.zig");

const tl = moonwake.task_lifecycle;
const stopped: u32 = @backingInt(tl.TerminalOutcome.stopped);

test "admission: a submission queued before Stop is settled as stopped and never starts" {
    const rt = try race.manual(null, .ui);
    defer rt.destroy();
    const b = rt.submitWithResult("click Beta", .local); // queued, not yet handled
    try std.testing.expectEqual(tl.AdmitStatus.accepted, b.status);
    _ = rt.stopWithResult();
    rt.applyStopEpoch(sync.now()); // the epoch path consumes the Stop before the queued submission runs
    race.drainCtrl(rt);
    try std.testing.expect(!rt.tracker.isActive());
    try std.testing.expect(!rt.local.active);
    const r = rt.resultOf(b.task_id).?;
    try std.testing.expectEqual(results.Kind.finished, r.kind);
    try std.testing.expectEqual(stopped, r.outcome);
}

test "admission: a submission after Stop starts normally" {
    const rt = try race.manual(null, .ui);
    defer rt.destroy();
    _ = rt.stopWithResult();
    rt.applyStopEpoch(sync.now());
    race.drainCtrl(rt);
    const b = try race.beginWaitingLocal(rt, "click Beta");
    try std.testing.expect(rt.tracker.isActive() and rt.tracker.task_id == b);
}

test "admission: a model task queued before Stop never reaches the provider" {
    const rt = try race.manual("sk-test-00000000000000000000", .ui);
    defer rt.destroy();
    const b = rt.submitWithResult("summarize the window", .task);
    _ = rt.stopWithResult();
    rt.applyStopEpoch(sync.now());
    race.drainCtrl(rt);
    try std.testing.expect(!rt.agent.active());
    try std.testing.expectEqual(stopped, rt.resultOf(b.task_id).?.outcome);
}

test "admission: Stop itself is never covered by an earlier Stop's watermark" {
    const rt = try race.manual(null, .ui);
    defer rt.destroy();
    _ = try race.beginWaitingLocal(rt, "click Alpha");
    const s1 = rt.submitWithResult("stop", .local);
    _ = rt.stopWithResult();
    rt.applyStopEpoch(sync.now());
    race.drainCtrl(rt);
    // The text Stop is acknowledged under its own id rather than settled as a stopped task.
    const r = rt.resultOf(s1.task_id).?;
    try std.testing.expectEqual(results.Kind.local_result, r.kind);
}

test "takeover: a bump targets only the task that owned input when the tap fired" {
    const rt = try race.manual(null, .ui);
    defer rt.destroy();
    const a = try race.beginWaitingLocal(rt, "click Alpha");
    const tap = rt.tapCancel();
    try std.testing.expectEqual(a, tap.task_id); // read with the bump, under the ownership lock
    try std.testing.expectEqual(@as(u64, 0), tap.desk_req);
    _ = rt.stopWithResult();
    rt.applyStopEpoch(sync.now());
    race.drainCtrl(rt);
    try std.testing.expect(!rt.tracker.isActive());
    // A replacement published afterwards is reported as the owner of the next tap, never of the earlier one.
    const b = try race.beginWaitingLocal(rt, "click Beta");
    const tap2 = rt.tapCancel();
    try std.testing.expectEqual(b, tap2.task_id);
    try std.testing.expect(tap2.gen != tap.gen);
}

test "delivery: a terminal outcome is recovered from the journal after overflow and a later admission" {
    const rt = try race.manual(null, .ui);
    defer rt.destroy();
    const a = rt.submitWithResult("help", .local);
    race.step(rt);
    const b = rt.submitWithResult("help", .local); // the snapshot now describes B, not A
    race.step(rt);
    try std.testing.expect(rt.snapshot().task_id != a.task_id);
    var i: usize = 0;
    while (i < 600) : (i += 1) rt.emit(.status, 0, "noise"); // the 256-entry ring drops A's events
    var buf: [4096]u8 = undefined;
    var w = moonwake.json.Writer.init(&buf);
    try std.testing.expect(rpc.waitFinished(rt, 3, &w, rpc.NoProgress{}, a.task_id));
    try std.testing.expect(rpc.waitFinished(rt, 3, &w, rpc.NoProgress{}, b.task_id));
}

test "delivery: a control acknowledgement is recovered from the journal after overflow" {
    const rt = try race.manual(null, .ui);
    defer rt.destroy();
    const r = rt.submitWithResult("resume", .local);
    race.drainCtrl(rt);
    var i: usize = 0;
    while (i < 600) : (i += 1) rt.emit(.status, 0, "noise");
    const rec = rt.resultOf(r.task_id).?;
    try std.testing.expectEqual(results.Kind.local_result, rec.kind);
    try std.testing.expectEqualStrings("Nothing to resume.", rec.textSlice());
}

test "delivery: a correction is followed to its parent's outcome" {
    const rt = try race.manual("sk-test-00000000000000000000", .ui);
    defer rt.destroy();
    const a = try race.beginModel(rt, "summarize the window");
    const c = rt.submitWithResult("actually the other window", .auto);
    race.drainCtrl(rt);
    const rec = rt.resultOf(c.task_id) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(results.Kind.admitted, rec.kind);
    try std.testing.expectEqual(a, rec.parent);
    _ = rt.stopWithResult();
    rt.applyStopEpoch(sync.now());
    race.drainCtrl(rt);
    var buf: [4096]u8 = undefined;
    var w = moonwake.json.Writer.init(&buf);
    // The parent ended (stopped): the waiter on the correction's id learns it instead of timing out.
    const t0 = sync.now();
    _ = rpc.waitFinished(rt, 3, &w, rpc.NoProgress{}, c.task_id);
    try std.testing.expect(sync.now() - t0 < 2 * std.time.ns_per_s);
}

test "takeover: Escape stops a paused task through the Escape-only tap" {
    const rt = try race.manual("sk-test-00000000000000000000", .ui);
    defer rt.destroy();
    const a = try race.beginModel(rt, "summarize the window");
    rt.handle(&.{ .kind = .pause, .task_id = a });
    try std.testing.expectEqual(tl.TaskPhase.paused, rt.tracker.phase);
    try std.testing.expect(!rt.tap.isRunning() and rt.tap.isEscapeOnly());
    // The tap reports only Escape while paused; it arrives as an emergency and requests a Stop of the paused task.
    rtm.Runtime.onTapInput(rt, .{ .flags = moonwake.abi.UserInputFlag.keyboard | moonwake.abi.UserInputFlag.emergency });
    rt.applyStopEpoch(sync.now());
    race.drainCtrl(rt);
    try std.testing.expect(!rt.tracker.isActive());
    try std.testing.expect(!rt.agent.active());
    try std.testing.expect(!rt.tap.isEscapeOnly());
    try std.testing.expectEqual(stopped, rt.resultOf(a).?.outcome);
}

test "pause: a correction while paused stays resumable, repeatedly; an unrelated bump still stops" {
    const rt = try race.manual("sk-test-00000000000000000000", .ui);
    defer rt.destroy();
    const a = try race.beginModel(rt, "summarize the window");
    var round: usize = 0;
    while (round < 3) : (round += 1) {
        rt.handle(&.{ .kind = .pause, .task_id = a });
        try std.testing.expectEqual(tl.TaskPhase.paused, rt.tracker.phase);
        _ = rt.submitWithResult("actually the other window", .auto);
        race.drainCtrl(rt);
        try std.testing.expectEqual(tl.TaskPhase.paused, rt.tracker.phase);
        rt.handle(&.{ .kind = .resume_task, .task_id = a });
        try std.testing.expect(rt.tracker.isActive() and rt.tracker.phase != .paused);
        try std.testing.expect(rt.agent.active() and rt.agent.phase != .paused);
        try std.testing.expectEqual(a, rt.tracker.task_id);
    }
    // An external cancellation while paused is not adopted: Resume stops the task.
    rt.handle(&.{ .kind = .pause, .task_id = a });
    _ = moonwake.moonwake_cancel(rt.engine);
    rt.handle(&.{ .kind = .resume_task, .task_id = a });
    try std.testing.expect(!rt.tracker.isActive());
    try std.testing.expectEqual(stopped, rt.resultOf(a).?.outcome);
}

test "takeover: repeated takeover and resume keep the same task; a bump during takeover still stops it" {
    const rt = try race.manual("sk-test-00000000000000000000", .ui);
    defer rt.destroy();
    const a = try race.beginModel(rt, "summarize the window");
    const ab = moonwake.abi;
    var round: usize = 0;
    while (round < 3) : (round += 1) {
        const g = moonwake.moonwake_cancel(rt.engine); // the tap's takeover bump
        rt.engineCmd(&.{ .kind = ab.Cmd.gen_changed, .gen = g, .id = 0, .seq = 0, .u = .{ .gen = .{ .reason = ab.GenReason.takeover } } });
        try std.testing.expectEqual(tl.TaskPhase.paused, rt.tracker.phase);
        try std.testing.expect(rt.takeover_active);
        rt.handle(&.{ .kind = .resume_task, .task_id = a });
        try std.testing.expect(rt.tracker.isActive() and rt.tracker.phase != .paused);
        try std.testing.expect(!rt.takeover_active);
        try std.testing.expectEqual(a, rt.tracker.task_id);
    }
    const g = moonwake.moonwake_cancel(rt.engine);
    rt.engineCmd(&.{ .kind = ab.Cmd.gen_changed, .gen = g, .id = 0, .seq = 0, .u = .{ .gen = .{ .reason = ab.GenReason.takeover } } });
    _ = moonwake.moonwake_cancel(rt.engine); // an unrelated cancellation lands while taken over
    rt.handle(&.{ .kind = .resume_task, .task_id = a });
    try std.testing.expect(!rt.tracker.isActive());
}
