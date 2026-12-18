//! Deterministic tests for the linearization protocol (runtime_owner.zig): admission against Stop, owner-bound Stop,
//! correction token revocation and exact pending-admission tracking. The decision thread is this thread.
const std = @import("std");
const moonwake = @import("moonwake");
const rtm = @import("runtime.zig");
const sync = @import("sync.zig");
const race = @import("lifecycle_race_test.zig");
const results = @import("runtime_results.zig");

const tl = moonwake.task_lifecycle;
const stopped: u32 = @backingInt(tl.TerminalOutcome.stopped);

test "linearize: a text Stop covers earlier requests but not the command queued behind it" {
    const rt = try race.manual(null, .ui);
    defer rt.destroy();
    const s = rt.submitWithResult("stop", .local);
    const h = rt.submitWithResult("help", .local); // accepted before the Stop is handled
    race.drainCtrl(rt);
    try std.testing.expectEqual(results.Kind.local_result, rt.resultOf(s.task_id).?.kind);
    const r = rt.resultOf(h.task_id).?;
    try std.testing.expect(r.outcome != stopped); // help ran; it was not settled as stopped
    try std.testing.expect(std.mem.indexOf(u8, r.textSlice(), "Local commands") != null);
}

test "linearize: a request admitted after a recorded Stop is not a correction of the task that Stop ends" {
    const rt = try race.manual("sk-test-00000000000000000000", .ui);
    defer rt.destroy();
    const a = try race.beginModel(rt, "summarize the window");
    _ = rt.requestStopUpto(null); // Stop recorded, its message not yet handled
    const b = rt.submitWithResult("now summarize the other window", .auto);
    race.drainCtrl(rt);
    try std.testing.expectEqual(stopped, rt.resultOf(a).?.outcome);
    try std.testing.expect(rt.resultOf(b.task_id) == null or rt.resultOf(b.task_id).?.kind != .admitted);
    try std.testing.expect(rt.tracker.isActive() and rt.tracker.task_id == b.task_id);
}

test "linearize: a live correction revokes the abandoned request's function token" {
    const rt = try race.manual("sk-test-00000000000000000000", .ui);
    defer rt.destroy();
    const a = try race.beginModel(rt, "summarize the window");
    rt.agent.n_fn = 1;
    rt.agent.fn_done[0] = false;
    const gen = rt.agent.gen;
    const op = rt.beginFnOp(0);
    _ = rt.submitWithResult("actually the other one", .auto);
    race.drainCtrl(rt);
    try std.testing.expectEqual(a, rt.tracker.task_id); // it joined the running task
    var m: rtm.Msg = .{ .kind = .function_done, .a = 0, .b = 0, .task_id = a, .op_id = op, .gen = gen, .flag = true };
    m.setText("stale output");
    rt.handle(&m);
    try std.testing.expect(!rt.agent.fn_done[0]); // never enters the corrected turn
}

test "linearize: an owner-bound Stop acts only while its task still owns the generation" {
    const rt = try race.manual("sk-test-00000000000000000000", .ui);
    defer rt.destroy();
    const a = try race.beginModel(rt, "summarize the window");
    const g0 = moonwake.moonwake_current_gen(rt.engine);
    _ = rt.submitWithResult("summarize something else", .task); // replaces A
    race.drainCtrl(rt);
    const b = rt.tracker.task_id;
    try std.testing.expect(b != a);
    const g1 = moonwake.moonwake_current_gen(rt.engine);
    try std.testing.expect(rt.stopIfOwner(a) == null); // stale Escape aimed at A
    try std.testing.expectEqual(g1, moonwake.moonwake_current_gen(rt.engine)); // no bump
    try std.testing.expect(rt.tracker.isActive() and rt.tracker.task_id == b);
    try std.testing.expect(g1 != g0);
    try std.testing.expect(rt.stopIfOwner(b) != null);
}

test "linearize: pending admissions are exact, independent of handling order, and bounded" {
    const rt = try race.manual(null, .ui);
    defer rt.destroy();
    const a = rt.submitWithResult("help", .local);
    const b = rt.submitWithResult("help", .local);
    try std.testing.expect(rt.admissionPending(a.task_id) and rt.admissionPending(b.task_id));
    race.drainCtrl(rt);
    try std.testing.expect(!rt.admissionPending(a.task_id) and !rt.admissionPending(b.task_id));
    // Saturate the control lane: the first rejected admission leaves nothing registered behind.
    var last: tl.AdmitResult = .{};
    var n: usize = 0;
    while (n < 80) : (n += 1) {
        last = rt.submitWithResult("help", .local);
        if (last.status != .accepted) break;
    }
    try std.testing.expectEqual(tl.AdmitStatus.rejected_queue_full, last.status);
    rt.lin_mu.lock();
    const pending = rt.seq.pending_len;
    rt.lin_mu.unlock();
    try std.testing.expectEqual(@as(usize, n), pending);
    race.drainCtrl(rt);
    rt.lin_mu.lock();
    defer rt.lin_mu.unlock();
    try std.testing.expectEqual(@as(u32, 0), rt.seq.pending_len);
}

test "linearize: a waiter's pinned outcome survives journal overflow" {
    const rt = try race.manual(null, .ui);
    defer rt.destroy();
    const a = rt.submitWithResult("help", .local);
    try std.testing.expect(rt.pinResult(a.task_id));
    race.drainCtrl(rt);
    var i: usize = 0;
    while (i < 3 * results.cap) : (i += 1) {
        const x = rt.submitWithResult("help", .local);
        race.drainCtrl(rt);
        _ = x;
    }
    try std.testing.expect(rt.resultOf(a.task_id) != null);
    rt.unpinResult(a.task_id);
}

const Stress = struct {
    rt: *rtm.Runtime,
    accepted: std.atomic.Value(u32) = .init(0),
    producers_done: std.atomic.Value(u32) = .init(0),
    ids: [4][64]u64 = @splat(@splat(0)),

    fn produce(s: *Stress, k: usize) void {
        for (&s.ids[k]) |*slot| {
            const r = s.rt.submitWithResult("help", .local);
            if (r.status == .accepted) {
                slot.* = r.task_id;
                _ = s.accepted.fetchAdd(1, .monotonic);
            }
            std.Thread.yield() catch {};
        }
        _ = s.producers_done.fetchAdd(1, .release);
    }

    fn stopper(s: *Stress) void {
        while (s.producers_done.load(.acquire) < 4) {
            _ = s.rt.stopWithResult();
            std.Thread.yield() catch {};
        }
    }
};

test "linearize: concurrent admission against Stop leaves nothing pending and no task running (bounded stress)" {
    const rt = try race.manual(null, .ui);
    defer rt.destroy();
    var s: Stress = .{ .rt = rt };
    var ts: [4]std.Thread = undefined;
    var started: usize = 0;
    // A failed spawn must not leave a started producer running against freed state: join what started, then fail.
    errdefer {
        s.producers_done.store(4, .release); // releases the stopper loop as well
        for (ts[0..started]) |t| t.join();
    }
    for (&ts, 0..) |*t, k| {
        t.* = try std.Thread.spawn(.{}, Stress.produce, .{ &s, k });
        started += 1;
    }
    const st = try std.Thread.spawn(.{}, Stress.stopper, .{&s});
    // This thread is the decision thread: it drains until every producer finished and the lane is empty.
    const dl = sync.now() + 20 * std.time.ns_per_s;
    while ((s.producers_done.load(.acquire) < 4 or race.ctrlQueued(rt) > 0) and sync.now() < dl) {
        race.step(rt);
        std.Thread.yield() catch {};
    }
    for (ts) |t| t.join();
    st.join();
    race.drainCtrl(rt);
    race.step(rt);
    try std.testing.expect(s.accepted.load(.monotonic) > 0);
    try std.testing.expect(!rt.tracker.isActive());
    for (s.ids) |row| for (row) |id| if (id != 0) try std.testing.expect(!rt.admissionPending(id));
    rt.lin_mu.lock();
    defer rt.lin_mu.unlock();
    try std.testing.expectEqual(@as(u32, 0), rt.seq.pending_len);
}
