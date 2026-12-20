//! Deterministic interleaving tests for task ownership: the runtime is created without a decision thread
//! (`manual_decision`), so this thread is the decision thread and every cross-thread ordering is chosen
//! explicitly. Worker threads still run; tests gate on their messages, never on arbitrary sleeps.
const std = @import("std");
const moonwake = @import("moonwake");
const rtm = @import("runtime.zig");
const sync = @import("sync.zig");
const jobs = @import("runtime_jobs.zig");

const Runtime = rtm.Runtime;
const Event = rtm.Event;
const tl = moonwake.task_lifecycle;

pub fn manual(api_key: ?[]const u8, confirm: rtm.ConfirmMode) !*Runtime {
    return Runtime.create(std.heap.c_allocator, .{
        .simulate = true,
        .manual_decision = true,
        .confirm = confirm,
        .takeover = false,
        .api_key = api_key,
        // Never reach a real provider: the link fails fast against a closed local port.
        .responses_ws_url = "ws://127.0.0.1:9/v1/responses",
        .responses_http_url = "http://127.0.0.1:9/v1/responses",
        .settle_ns = 1 * std.time.ns_per_ms,
        .settle_max_ns = 5 * std.time.ns_per_ms,
    });
}

pub fn step(rt: *Runtime) void {
    _ = rt.decisionTick();
}

/// Handles only queued control messages; worker results stay queued.
pub fn drainCtrl(rt: *Runtime) void {
    while (ctrlQueued(rt) > 0) rt.handle(&rt.inbox.tryPop().?);
}

pub fn dataQueued(rt: *Runtime) usize {
    rt.inbox.mutex.lock();
    defer rt.inbox.mutex.unlock();
    return rt.inbox.data_len;
}

pub fn ctrlQueued(rt: *Runtime) usize {
    rt.inbox.mutex.lock();
    defer rt.inbox.mutex.unlock();
    return rt.inbox.ctrl_len;
}

/// Gate: waits (bounded) until a worker has queued a data message for the decision thread.
pub fn waitData(rt: *Runtime) !void {
    const dl = sync.now() + 5 * std.time.ns_per_s;
    while (dataQueued(rt) == 0) {
        if (sync.now() > dl) return error.WorkerTimeout;
        sync.sleepNs(std.time.ns_per_ms);
    }
}

pub const Tally = struct {
    finished: usize = 0,
    finished_outcome: u32 = 0,
    local_results: usize = 0,
    local_text: [128]u8 = undefined,
    local_len: usize = 0,
    confirmed: usize = 0,

    pub fn localText(t: *const Tally) []const u8 {
        return t.local_text[0..t.local_len];
    }
};

/// Drains every queued event and tallies those of `task_id`.
pub fn tally(rt: *Runtime, task_id: u64) Tally {
    var t: Tally = .{};
    var ev: Event = undefined;
    while (rt.nextEvent(0, &ev)) {
        if (ev.kind == .status and std.mem.eql(u8, ev.textSlice(), "Confirmed.")) t.confirmed += 1;
        if (ev.task_id != task_id) continue;
        if (ev.kind == .finished) {
            t.finished += 1;
            t.finished_outcome = ev.outcome;
        }
        if (ev.kind == .local_result) {
            t.local_results += 1;
            t.local_len = @min(ev.len, t.local_text.len);
            @memcpy(t.local_text[0..t.local_len], ev.text[0..t.local_len]);
        }
    }
    return t;
}

/// Begins a local task that stays active until its accessibility snapshot is handled.
pub fn beginWaitingLocal(rt: *Runtime, text: []const u8) !u64 {
    const a = rt.submitWithResult(text, .local);
    try std.testing.expectEqual(tl.AdmitStatus.accepted, a.status);
    drainCtrl(rt);
    try std.testing.expect(rt.tracker.isActive() and rt.tracker.task_id == a.task_id);
    try std.testing.expect(rt.local.waiting_ax);
    return a.task_id;
}

pub fn beginModel(rt: *Runtime, text: []const u8) !u64 {
    const a = rt.submitWithResult(text, .task);
    drainCtrl(rt);
    try std.testing.expect(rt.agent.active());
    try std.testing.expectEqual(a.task_id, rt.agent_task_id);
    return a.task_id;
}

const stop_ev = @backingInt(tl.TerminalOutcome.stopped);

test "race: generation 0 is checked at the AX boundary (no adoption of a newer generation)" {
    const rt = try manual(null, .ui);
    defer rt.destroy();
    try std.testing.expectEqual(@as(u32, 0), moonwake.moonwake_current_gen(rt.engine));
    const a = try beginWaitingLocal(rt, "click Save");
    try std.testing.expectEqual(@as(u32, 0), rt.local.gen);
    // Stop bumps the generation; its control message has not been handled when the AX result is.
    _ = moonwake.moonwake_cancel(rt.engine);
    rt.handle(&.{ .kind = .ax_ready });
    const t = tally(rt, a);
    try std.testing.expectEqual(@as(usize, 1), t.finished);
    try std.testing.expectEqual(@as(u32, stop_ev), t.finished_outcome);
    try std.testing.expectEqualStrings("Stopped.", t.localText());
    try std.testing.expectEqual(@as(usize, 0), rt.engine.act_len); // nothing crossed into the engine
}

test "race: explicit desk-step generation 0 is rejected after a bump; the unchecked wrapper is distinct" {
    const rt = try manual(null, .ui);
    defer rt.destroy();
    const Caller = struct {
        fn run(r: *Runtime, out: *Runtime.StepOutcome) void {
            out.* = r.deskStepWithGen(.key, 0, "", "", 36, false, 0);
        }
    };
    var out: Runtime.StepOutcome = .done;
    const th = try std.Thread.spawn(.{}, Caller.run, .{ rt, &out });
    try waitData(rt); // the step (explicit gen 0) is queued
    _ = moonwake.moonwake_cancel(rt.engine); // the tool thread now sees a mismatch and stops waiting
    th.join();
    try std.testing.expectEqual(Runtime.StepOutcome.not_executed, out);
    const queued = rt.inbox.tryPop().?;
    try std.testing.expect(queued.has_gen and queued.gen == 0);
    rt.handle(&queued);
    try std.testing.expect(!rt.local.active); // never adopted the new generation
    try std.testing.expectEqual(@as(usize, 0), rt.engine.act_len);
}

test "race: a stale desk result never settles a newer step" {
    const rt = try manual(null, .ui);
    defer rt.destroy();
    const g = moonwake.moonwake_current_gen(rt.engine);
    // A previous step's late verdict is already published when the new step starts.
    const prev = rt.desk_req_next.load(.acquire) - 1;
    rt.publishDeskResult(prev + 0, .done);
    const Caller = struct {
        fn run(r: *Runtime, gen: u32, out: *Runtime.StepOutcome) void {
            out.* = r.deskStepWithGen(.key, 0, "", "", 36, false, gen);
        }
    };
    var out: Runtime.StepOutcome = .done;
    const th = try std.Thread.spawn(.{}, Caller.run, .{ rt, g, &out });
    try waitData(rt);
    const m = rt.inbox.tryPop().?;
    try std.testing.expect(m.op_id > prev);
    // The stale result is re-published while the new step waits; then the new step is rejected.
    rt.publishDeskResult(prev, .done);
    rt.publishDeskResult(m.op_id, .not_executed);
    th.join();
    try std.testing.expectEqual(Runtime.StepOutcome.not_executed, out);
}

test "race: retryable and declined desk results stay distinct and settle only their own step" {
    const rt = try manual(null, .ui);
    defer rt.destroy();
    const g = moonwake.moonwake_current_gen(rt.engine);
    const Caller = struct {
        fn run(r: *Runtime, gen: u32, out: *Runtime.StepOutcome) void {
            out.* = r.deskStepWithGen(.key, 0, "", "", 36, false, gen);
        }
    };
    const expect = [_]struct { posted: jobs.DeskOutcome, want: Runtime.StepOutcome }{
        .{ .posted = .retryable, .want = .retryable },
        .{ .posted = .declined, .want = .declined },
        .{ .posted = .unverified, .want = .unverified },
    };
    for (expect) |c| {
        var out: Runtime.StepOutcome = .done;
        const th = try std.Thread.spawn(.{}, Caller.run, .{ rt, g, &out });
        try waitData(rt);
        const m = rt.inbox.tryPop().?;
        rt.publishDeskResult(m.op_id, c.posted);
        th.join();
        try std.testing.expectEqual(c.want, out);
    }
}

test "race: a stop whose message was lost stops only tasks admitted before it" {
    const rt = try manual(null, .ui);
    defer rt.destroy();
    const a = try beginWaitingLocal(rt, "click Alpha");
    _ = rt.requestStopUpto(null); // epoch + watermark only: the queued message was lost to saturation
    const b = rt.submitWithResult("click Beta", .local);
    drainCtrl(rt); // B is admitted before the epoch is seen
    rt.applyStopEpoch(sync.now());
    try std.testing.expect(rt.tracker.isActive());
    try std.testing.expectEqual(b.task_id, rt.tracker.task_id);
    const ta = tally(rt, a);
    try std.testing.expectEqual(@as(usize, 1), ta.finished);
    try std.testing.expectEqual(@as(u32, stop_ev), ta.finished_outcome);
}

test "race: a queued Stop already applied by the epoch is not applied again to a replacement" {
    const rt = try manual(null, .ui);
    defer rt.destroy();
    const a = try beginWaitingLocal(rt, "click Alpha");
    const st = rt.stopWithResult();
    try std.testing.expectEqual(tl.AdmitStatus.accepted, st.status);
    rt.applyStopEpoch(sync.now()); // the epoch path consumes the request first
    try std.testing.expect(!rt.tracker.isActive());
    const stop_msg = rt.inbox.tryPop().?; // still queued
    try std.testing.expectEqual(.stop, stop_msg.kind);
    const b = rt.submitWithResult("click Beta", .local);
    drainCtrl(rt);
    rt.handle(&stop_msg); // delayed delivery after B began
    try std.testing.expect(rt.tracker.isActive() and rt.tracker.task_id == b.task_id);
    try std.testing.expectEqual(@as(usize, 1), tally(rt, a).finished);
}

test "race: a late successful completion after Stop never reports done" {
    const rt = try manual(null, .ui);
    defer rt.destroy();
    const a = rt.submitWithResult("open calc", .local);
    drainCtrl(rt);
    try waitData(rt); // the aux worker's successful result is queued
    _ = moonwake.moonwake_cancel(rt.engine); // Stop bumped the generation; its message is not handled yet
    step(rt);
    const t = tally(rt, a.task_id);
    try std.testing.expectEqual(@as(usize, 1), t.finished);
    try std.testing.expectEqual(@as(u32, stop_ev), t.finished_outcome);
}

test "race: a stale Pause aimed at a finished task neither bumps nor pauses its replacement" {
    const rt = try manual("sk-test-00000000000000000000", .ui);
    defer rt.destroy();
    const a = try beginModel(rt, "summarize the window");
    const g0 = moonwake.moonwake_current_gen(rt.engine);
    const p = rt.pauseWithResult();
    try std.testing.expectEqual(tl.AdmitStatus.accepted, p.status);
    try std.testing.expectEqual(a, p.task_id);
    try std.testing.expectEqual(g0, moonwake.moonwake_current_gen(rt.engine)); // admission never bumps
    const pause_msg = rt.inbox.tryPop().?;
    const b = try beginModel(rt, "write a haiku"); // A is replaced before the Pause is handled
    const g1 = moonwake.moonwake_current_gen(rt.engine);
    rt.handle(&pause_msg);
    try std.testing.expect(rt.tracker.phase != .paused);
    try std.testing.expectEqual(b, rt.tracker.task_id);
    try std.testing.expectEqual(g1, moonwake.moonwake_current_gen(rt.engine));
    // A matching Pause still works and bumps on the decision thread.
    rt.handle(&.{ .kind = .pause, .task_id = b });
    try std.testing.expectEqual(tl.TaskPhase.paused, rt.tracker.phase);
    try std.testing.expect(moonwake.moonwake_current_gen(rt.engine) != g1);
}

test "race: a finished agent's queued completion cannot end the next task" {
    const rt = try manual("sk-test-00000000000000000000", .ui);
    defer rt.destroy();
    const a = try beginModel(rt, "summarize the window");
    rt.agent.stop(sync.now()); // agent idle; its `.finished` is still queued
    try std.testing.expect(!rt.agent.active() and rt.agent.cmd_len > 0);
    const b = try beginWaitingLocal(rt, "click Save");
    _ = rt.pump(sync.now()); // only agent commands and engine output: B's own AX result stays queued
    try std.testing.expect(rt.tracker.isActive() and rt.tracker.task_id == b);
    var ev: Event = undefined;
    var fin_a: usize = 0;
    var fin_b: usize = 0;
    while (rt.nextEvent(0, &ev)) {
        if (ev.kind == .finished and ev.task_id == a) fin_a += 1;
        if (ev.kind == .finished and ev.task_id == b) fin_b += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), fin_a);
    try std.testing.expectEqual(@as(usize, 0), fin_b);
}

test "race: a local submission stops the running model before superseding it" {
    const rt = try manual("sk-test-00000000000000000000", .ui);
    defer rt.destroy();
    const a = try beginModel(rt, "summarize the window");
    const g = moonwake.moonwake_current_gen(rt.engine);
    const b = try beginWaitingLocal(rt, "click Save");
    try std.testing.expect(!rt.agent.active());
    try std.testing.expect(moonwake.moonwake_current_gen(rt.engine) != g);
    try std.testing.expectEqual(b, rt.tracker.task_id);
    const ta = tally(rt, a);
    try std.testing.expectEqual(@as(usize, 1), ta.finished);
    try std.testing.expectEqual(@as(u32, stop_ev), ta.finished_outcome);
}

test "race: Pause keeps a valid outstanding function result without executing" {
    const rt = try manual("sk-test-00000000000000000000", .ui);
    defer rt.destroy();
    const a = try beginModel(rt, "summarize the window");
    rt.agent.n_fn = 1;
    rt.agent.fn_dispatched[0] = true;
    rt.agent.fn_done[0] = false;
    // Captured before the pause, as the worker does when it starts the operation.
    const gen = rt.agent.gen;
    const op = rt.beginFnOp(0);
    rt.handle(&.{ .kind = .pause, .task_id = a });
    try std.testing.expectEqual(tl.TaskPhase.paused, rt.tracker.phase);
    var m: rtm.Msg = .{ .kind = .function_done, .a = 0, .b = 0, .task_id = a, .op_id = op, .gen = gen, .flag = true };
    m.setText("Calculator opened");
    rt.handle(&m);
    try std.testing.expect(rt.agent.fn_done[0]);
    try std.testing.expect(std.mem.startsWith(u8, rt.agent.fn_out[0][0..rt.agent.fn_out_len[0]], "ok: Calculator opened"));
    try std.testing.expect(rt.agent.phase == .paused);
    // The same result again (duplicate delivery) is not applied twice.
    rt.agent.fn_done[0] = false;
    rt.handle(&m);
    try std.testing.expect(!rt.agent.fn_done[0]);
}

test "race: a function result is matched by its operation token, not the provider request id" {
    const rt = try manual("sk-test-00000000000000000000", .ui);
    defer rt.destroy();
    const a = try beginModel(rt, "summarize the window");
    rt.agent.n_fn = 1;
    rt.agent.fn_dispatched[0] = true;
    rt.agent.fn_done[0] = false;
    const gen = rt.agent.gen;
    const op = rt.beginFnOp(0);
    var m: rtm.Msg = .{ .kind = .function_done, .a = 0, .b = 0, .task_id = a, .op_id = op +% 1, .gen = gen, .flag = true };
    m.setText("forged");
    rt.handle(&m); // unknown token: ignored
    try std.testing.expect(!rt.agent.fn_done[0]);
    m.op_id = rt.agent.req_id; // a provider request id is not an operation token
    if (m.op_id != op) {
        rt.handle(&m);
        try std.testing.expect(!rt.agent.fn_done[0]);
    }
    m.op_id = op;
    m.setText("Calculator opened");
    rt.handle(&m);
    try std.testing.expect(rt.agent.fn_done[0]);
}

test "race: Stop revokes outstanding function operations" {
    const rt = try manual("sk-test-00000000000000000000", .ui);
    defer rt.destroy();
    const a = try beginModel(rt, "summarize the window");
    rt.agent.n_fn = 1;
    rt.agent.fn_dispatched[0] = true;
    rt.agent.fn_done[0] = false;
    const gen = rt.agent.gen;
    const op = rt.beginFnOp(0);
    _ = rt.stopWithResult();
    drainCtrl(rt);
    var m: rtm.Msg = .{ .kind = .function_done, .a = 0, .b = 0, .task_id = a, .op_id = op, .gen = gen, .flag = true };
    m.setText("late");
    rt.handle(&m);
    try std.testing.expect(!rt.agent.fn_done[0]);
}

test "race: text controls are acknowledged under their own id without superseding work" {
    const rt = try manual(null, .ui);
    defer rt.destroy();
    const a = try beginWaitingLocal(rt, "click Save");
    const r = rt.submitWithResult("resume", .local);
    drainCtrl(rt); // controls only: A's own AX result stays queued
    try std.testing.expect(rt.tracker.isActive() and rt.tracker.task_id == a); // live work untouched
    const tr = tally(rt, r.task_id);
    try std.testing.expectEqualStrings("Nothing to resume.", tr.localText());
    try std.testing.expectEqual(@as(usize, 0), tr.finished);

    const s = rt.submitWithResult("stop", .local);
    drainCtrl(rt);
    try std.testing.expect(!rt.tracker.isActive());
    var ev: Event = undefined;
    var a_finished: usize = 0;
    var s_ack: usize = 0;
    var s_finished: usize = 0;
    while (rt.nextEvent(0, &ev)) {
        if (ev.kind == .finished and ev.task_id == a) a_finished += 1;
        if (ev.kind == .finished and ev.task_id == s.task_id) s_finished += 1;
        if (ev.kind == .local_result and ev.task_id == s.task_id and std.mem.eql(u8, ev.textSlice(), "Stopped.")) s_ack += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), a_finished);
    try std.testing.expectEqual(@as(usize, 1), s_ack);
    try std.testing.expectEqual(@as(usize, 0), s_finished);
}

test "race: local outcomes never reopen the model follow-up window" {
    const rt = try manual(null, .ui);
    defer rt.destroy();
    rt.last_finish = .failed;
    rt.last_finish_ns = 1;
    _ = rt.submitWithResult("help", .local);
    step(rt);
    try std.testing.expectEqual(moonwake.agent.Outcome.failed, rt.last_finish);
    try std.testing.expectEqual(@as(u64, 1), rt.last_finish_ns);
}

test "race: repeated runtime recreation is clean" {
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        const rt = try manual(null, .ui);
        _ = rt.submitWithResult("help", .local);
        step(rt);
        rt.destroy();
    }
}
