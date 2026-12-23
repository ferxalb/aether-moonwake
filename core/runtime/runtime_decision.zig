//! Decision thread: inbox loop, message dispatch, provider events and task submission.
const std = @import("std");
const moonwake = @import("moonwake");
const sync = @import("sync.zig");
const mac = @import("platform.zig");
const runtime = @import("runtime.zig");

const abi = moonwake.abi;
const provider = moonwake.provider;
const intent = moonwake.intent;
const tl = moonwake.task_lifecycle;

const Runtime = runtime.Runtime;
const SubmitMode = runtime.SubmitMode;
const Msg = runtime.Msg;

// ============================================================================================ decision loop

/// Messages handled per decision iteration before the epoch, safety net and pump run.
pub const drain_budget: u32 = 64;

pub fn decisionLoop(rt: *Runtime) void {
    var engine_deadline: u64 = std.math.maxInt(u64);
    while (rt.running.load(.acquire)) {
        const deadline = @min(engine_deadline, rt.agent.nextDeadline());
        if (rt.inbox.pop(deadline)) |m| rt.handle(&m);
        engine_deadline = decisionTick(rt);
    }
}

/// One non-blocking decision iteration: drain the inbox (control before data), apply stops, run the safety net,
/// pump engine and agent, publish. Returns the engine's next deadline.
pub fn decisionTick(rt: *Runtime) u64 {
    // Authoritative stop epoch runs before draining so a Stop is never delayed behind a full control burst.
    applyStopEpoch(rt, sync.now());
    // Bounded drain: continuous producers can never starve the Stop epoch, the safety net, the pump or the snapshot.
    // Control messages come first; whatever remains is handled on the next iteration.
    var budget: u32 = drain_budget;
    while (budget > 0) : (budget -= 1) {
        const m2 = rt.inbox.tryPop() orelse break;
        rt.handle(&m2);
    }
    if (rt.ax_ready_pending.swap(false, .acq_rel)) rt.applyAx();
    const now = sync.now();
    // Authoritative stop epoch: even if the control queue saturated, an explicit stop is never lost. The epoch
    // and the queued message name the same request, so it is applied exactly once.
    applyStopEpoch(rt, now);
    // Safety net: an external generation bump (moonwake_cancel from a signal or C API) stops active work.
    // A legacy takeover marks its generation so the user-input handler (not this net) settles that task.
    if (rt.tracker.isActive() and rt.tracker.phase != .paused and unmarkedBump(rt, rt.tracker.gen)) {
        stopActive(rt, now, null, "Stopped.");
    }
    // The same for a standalone desk step (no tracked task): settle it and clear its prompt; a replacement step
    // started at the current generation is untouched.
    if (!rt.tracker.isActive() and rt.local.active and rt.local.desk_internal and unmarkedBump(rt, rt.local.gen))
        rt.finishLocalOutcome(.stopped, "Stopped.");
    _ = rt.agent.tick(now);
    const d = rt.pump(now);
    rt.publishSnapshot();
    return d;
}

fn takeoverMarked(rt: *Runtime, gen: u32) bool {
    return rt.takeover_target_gen.load(.acquire) == @as(u64, gen) + 1;
}

/// True when the generation moved past `ref` by a bump that is not a marked takeover. A tap bump and its marker are
/// one step under the owner lock: on a mismatch, wait out any such step before judging.
fn unmarkedBump(rt: *Runtime, ref: u32) bool {
    if (moonwake.moonwake_current_gen(rt.engine) == ref) return false;
    rt.syncTap();
    const g = moonwake.moonwake_current_gen(rt.engine);
    return g != ref and !takeoverMarked(rt, g);
}

/// Applies every stop request not yet applied (decision thread). Requests are identified by epoch.
pub fn applyStopEpoch(rt: *Runtime, now: u64) void {
    const t = rt.pendingStop() orelse return;
    rt.seen_stop_epoch = t.epoch;
    stopActive(rt, now, t.watermark, "Stopped.");
}

/// Runs engine and agent to quiescence; returns the engine's next deadline.
pub fn pump(rt: *Runtime, now: u64) u64 {
    var deadline: u64 = std.math.maxInt(u64);
    var rounds: u32 = 0;
    while (rounds < 64) : (rounds += 1) {
        var progressed = false;
        while (rt.agent.nextCmd()) |c| {
            rt.agentCmd(c);
            progressed = true;
        }
        var cmds: [32]abi.Command = undefined;
        var dl: u64 = 0;
        const n = rt.engine.poll(now, &cmds, &dl);
        for (cmds[0..n]) |*c| rt.engineCmd(c);
        deadline = dl;
        if (n > 0) progressed = true;
        if (!progressed and rt.agent.cmd_len == 0) break;
    }
    if (rt.agent.cmd_len > 0) return now;
    return deadline;
}

/// Stops active work. With a `watermark`, a tracked task admitted at or after it (id >= watermark) is newer than the
/// stop request and is left running; only stale untracked desk steps are settled.
pub fn stopActive(rt: *Runtime, now: u64, watermark: ?u64, text: []const u8) void {
    if (watermark) |wm| {
        if (rt.tracker.isActive() and rt.tracker.task_id >= wm) {
            if (rt.local.active and rt.local.desk_internal and rt.local.gen != moonwake.moonwake_current_gen(rt.engine)) {
                rt.finishLocalOutcome(.stopped, text);
            }
            return;
        }
    }
    const tid = rt.tracker.task_id;
    rt.ui_confirm_pending = 0;
    rt.obs_waiting = false;
    rt.cancelPreflight();
    if (rt.desk_confirm.confirm_id != 0) rt.setDeskConfirm(.{});
    rt.revokeFnOps();
    if (rt.agent.active()) {
        rt.agent.stop(now);
    }
    if (rt.local.active) {
        rt.finishLocalOutcome(.stopped, text);
    }
    if (rt.proc_active) {
        const ptid = rt.proc_task_id;
        rt.proc_active = false;
        rt.emit(.local_result, 1, text);
        _ = rt.finishTracked(ptid, .stopped, text);
    }
    if (rt.tracker.isActive()) {
        _ = rt.finishTracked(tid, .stopped, text);
    }
    rt.takeover_active = false;
    rt.tap.arm(false);
    rt.setCapture(0);
    rt.publishSnapshot();
}

/// Cancels and settles everything currently running so a replacement task is admitted only after the superseded
/// model, local command or procedure can no longer act. A finished agent's queued commands settle first, so its
/// terminal outcome belongs to its own task.
fn supersede(rt: *Runtime, now: u64) void {
    if (!rt.agent.active()) {
        while (rt.agent.nextCmd()) |c| rt.agentCmd(c);
    }
    if (rt.agent.active() or rt.local.active or rt.proc_active or rt.tracker.isActive()) {
        rt.lin_mu.lock();
        _ = moonwake.moonwake_cancel(rt.engine);
        rt.lin_mu.unlock();
        stopActive(rt, now, null, "Superseded.");
        _ = rt.pump(now);
    }
}

pub const Begun = struct { task_id: u64, gen: u32 };

/// Decision thread: supersedes active work, then begins a tracked task under its admitted id (a fresh id from the
/// shared space when none was reserved). The returned generation is read after the supersession bump.
pub fn beginTracked(rt: *Runtime, reserved_task_id: u64, kind: tl.TaskKind, text: []const u8) ?Begun {
    const now = sync.now();
    // Check Stop coverage BEFORE supersede so a stale covered request never cancels a newer uncovered task.
    if (rt.stopCovers(reserved_task_id)) {
        rt.settleCovered(reserved_task_id);
        return null;
    }
    supersede(rt, now);
    const tid = if (reserved_task_id != 0) reserved_task_id else rt.reserveTaskId();
    // Activation step (runtime_owner.zig): Stop coverage, ownership and the generation read are one atomic step. A
    // request a Stop covers settles as stopped under its reserved id and never starts.
    const gen = rt.activate(reserved_task_id, tid, 0) orelse {
        rt.settleCovered(reserved_task_id);
        return null;
    };
    // Clear any latched engine takeover when genuinely starting a new task from idle/stopped.
    if (rt.engine.takeover) rt.feedOne(.{ .kind = abi.Ev.resume_agent, .u = .{ .session = .{} } });
    // Only the user's own words grant intent; a saved procedure's name does not.
    rt.engine.intent_cats = if (kind == .model or kind == .local) moonwake.policy.intentCats(text) else 0;
    const beg = rt.tracker.beginTask(tid, kind, gen, now, text);
    if (beg.superseded) |sup| rt.emitSuperseded(sup);
    rt.publishSnapshot();
    return .{ .task_id = beg.task_id, .gen = gen };
}

/// Acknowledges a control or rejected command under its own admitted id without creating or ending a task.
pub fn ackCommand(rt: *Runtime, reserved_task_id: u64, failed: bool, text: []const u8) void {
    rt.emitCorrelated(.local_result, @intFromBool(failed), reserved_task_id, 0, rt.tracker.revision, moonwake.moonwake_current_gen(rt.engine), 0, text);
}

fn stopSeen(rt: *const Runtime, epoch: u32) bool {
    return !moonwake.sequencer.Seq.epochAfter(epoch, rt.seen_stop_epoch);
}

pub fn handle(rt: *Runtime, m: *const Msg) void {
    const now = sync.now();
    const cur_gen = moonwake.moonwake_current_gen(rt.engine);
    switch (m.kind) {
        .wake, .shutdown => {},
        .submit => rt.onSubmit(m.textSlice(), @fromBackingInt(@intCast(m.a)), m.task_id),
        .desk_act => rt.onDeskAct(m),
        .cancel, .stop => {
            // A queued Stop whose request the epoch path already applied is ignored (exactly once).
            if (stopSeen(rt, @intCast(m.a))) return;
            applyStopEpoch(rt, now);
        },
        .pause => {
            // Validated against the task and revision the caller saw; the generation bump happens under lin_mu.
            if (!rt.tracker.isActive() or m.task_id != rt.tracker.task_id) return;
            if (m.b != 0 and m.b != rt.tracker.revision) return;
            if (rt.tracker.capabilities().can_pause and rt.agent.active() and rt.agent.phase != .paused) {
                rt.lin_mu.lock();
                const pg = moonwake.moonwake_cancel(rt.engine);
                rt.lin_mu.unlock();
                rt.paused_gen = pg;
                rt.ui_confirm_pending = 0;
                rt.obs_waiting = false;
                rt.cancelPreflight();
                rt.agent.pause(now);
                _ = rt.tracker.pause(.user, "Paused.");
                rt.setCapture(0);
                rt.tap.armEscapeOnly(); // paused: Escape still stops it, even with the bar hidden
                rt.publishSnapshot();
                rt.emit(.takeover, 1, "Paused.");
            }
        },
        .resume_task => {
            applyStopEpoch(rt, now);
            if (rt.agent.phase == .paused and rt.tracker.phase == .paused) {
                if (m.task_id != rt.tracker.task_id) return;
                // Do not adopt an external cancel bump that happened while paused.
                const now_gen = moonwake.moonwake_current_gen(rt.engine);
                if (now_gen != rt.paused_gen) {
                    stopActive(rt, now, null, "Stopped.");
                    return;
                }
                rt.takeover_active = false;
                rt.feedOne(.{ .kind = abi.Ev.resume_agent, .u = .{ .session = .{} } });
                const gen = moonwake.moonwake_current_gen(rt.engine);
                rt.agent.resumeTask(now, gen);
                _ = rt.tracker.resumeTask(gen, "Resumed.");
                rt.publishSnapshot();
                rt.tap.arm(true);
                rt.emit(.status, 0, "Resumed.");
            }
        },
        .confirm => {
            // Every answer carries exact identities (admission resolves legacy zeros) and the generation it was
            // asked under; an answer from before a stop, pause or correction is dropped.
            if (m.gen != cur_gen) return;
            if (m.task_id == 0) {
                const dc = rt.desk_confirm;
                const ok = dc.confirm_id != 0 and dc.confirm_id == m.confirm_id and dc.action_id == m.a and dc.gen == m.gen and
                    !rt.tracker.isActive() and rt.local.active and rt.local.desk_internal and
                    rt.local.action_id == m.a and rt.local.gen == m.gen;
                if (!ok) return;
                rt.setDeskConfirm(.{});
            } else if (!rt.tracker.resolveConfirm(m.task_id, m.confirm_id, m.a, .action, m.gen)) return;
            rt.ui_confirm_pending = 0;
            rt.publishSnapshot();
            // An approval is reported only once the engine applied it (the action may have been cancelled meanwhile);
            // a denial is reported either way, since the action does not run in both cases.
            const st = rt.feedStatus(.{ .kind = abi.Ev.confirm, .u = .{ .confirm = .{ .action_id = m.a, .approved = @intFromBool(m.flag) } } });
            if (!m.flag) rt.emit(.status, m.a, "Declined.") else if (st == .ok) rt.emit(.status, m.a, "Confirmed.") else rt.emit(.warning, m.a, "That confirmation no longer applies; nothing was approved.");
        },
        .safety_answer => {
            if (m.gen != cur_gen) return;
            const pid = rt.tracker.confirm_proposal_id;
            if (m.op_id != 0 and m.op_id != pid) return;
            if (!rt.tracker.resolveSafetyConfirm(m.task_id, m.confirm_id, pid, m.gen)) return;
            rt.ui_confirm_pending = 0;
            rt.publishSnapshot();
            rt.agent.safetyAnswerFor(now, pid, m.flag);
        },
        .frame => rt.onFrame(m),
        .ax_ready => rt.applyAx(),
        .input_done => rt.feedOne(.{ .kind = abi.Ev.action_result, .u = .{ .result = .{ .action_id = m.a, .ok = @intFromBool(m.flag) } } }),
        .function_done => {
            // Correlated results must match the task, the operation, the task generation AND the current engine
            // generation: a result queued before a Stop is handled cannot settle the task as done.
            if (m.b == 1) {
                if (!rt.local.active or rt.local.task_id != m.task_id or rt.local.op_id != m.op_id) return;
                if (m.gen != cur_gen or !rt.tracker.matchesOp(m.task_id, m.op_id, m.gen)) return;
                if (!m.flag and rt.escalateLocal(m.textSlice())) return;
                rt.finishLocalOutcome(if (m.flag) .done else .failed, m.textSlice());
            } else if (m.b == 2) {
                if (!rt.proc_active or rt.proc_task_id != m.task_id or rt.proc_op_id != m.op_id) return;
                if (m.gen != cur_gen or !rt.tracker.matchesOp(m.task_id, m.op_id, m.gen)) return;
                rt.proc_active = false;
                const txt = m.textSlice();
                const outcome: tl.TerminalOutcome = if (m.flag) .done else if (std.mem.eql(u8, txt, "stopped")) .stopped else if (std.mem.startsWith(u8, txt, "unverified")) .unverified else .failed;
                rt.emit(.local_result, if (m.flag) 0 else 1, txt);
                _ = rt.finishTracked(m.task_id, outcome, txt);
            } else {
                // Bound to its own operation token, not the provider request id (Pause advances that): accepted once
                // while live, including during and after a Pause (recorded, never executed while paused). Stop and
                // task replacement revoke the token. An unsettled external bump means the task is being stopped.
                if (!rt.agent.active() or !rt.tracker.isActive() or rt.tracker.task_id != m.task_id) return;
                if (rt.tracker.phase != .paused and cur_gen != rt.tracker.gen) return;
                if (!rt.takeFnOp(m.a, m.op_id)) return;
                rt.fnResult(now, @intCast(m.a), m.flag, m.textSlice());
            }
        },
        .provider_event => {
            const s = m.scratch.?;
            rt.onProviderEvent(@intCast(m.a), m.ev, s);
            rt.releaseScratch(s);
        },
        .transport_error => {
            rt.agent.transportError(now, @intCast(m.a), m.flag, m.b == 1, m.textSlice());
        },
        .user_input => rt.onUserInput(m.tap_ev, m.flag, m.gen, m.task_id, m.op_id),
        .speech_onset => {
            rt.feedOne(.{ .kind = abi.Ev.speech_onset, .u = .{ .speech_onset = .{} } });
            rt.emit(.speech, 0, "listening");
        },
        .transcript => {
            rt.emit(.transcript, 0, m.textSlice());
            rt.onSubmit(m.textSlice(), .auto, m.task_id);
        },
        .window_sync => rt.applyWindowSync(),
    }
}

pub fn onProviderEvent(rt: *Runtime, req_id: u32, ev: provider.Event, s: *const provider.Scratch) void {
    const now = sync.now();
    if (req_id == rt.agent.req_id and rt.agent.resp_state == .none) {
        if (rt.stats.last_ttfe_ns == 0 and ev != .ignored) rt.setStat("last_ttfe_ns", now - rt.send_ns);
        if (ev == .computer_call or ev == .function_call) {
            if (!rt.first_action_seen) {
                rt.first_action_seen = true;
                rt.setStat("last_ttfa_ns", now - rt.send_ns);
            }
        }
    }
    const prev_in = rt.agent.usage_in;
    const prev_out = rt.agent.usage_out;
    const prev_cached = rt.agent.usage_cached;
    rt.agent.providerEvent(now, req_id, ev, s);
    if (rt.agent.usage_in != prev_in or rt.agent.usage_out != prev_out or rt.agent.usage_cached != prev_cached) {
        rt.stats_mutex.lock();
        rt.stats.tokens_in += rt.agent.usage_in - prev_in;
        rt.stats.tokens_out += rt.agent.usage_out - prev_out;
        rt.stats.tokens_cached += rt.agent.usage_cached - prev_cached;
        rt.stats_mutex.unlock();
    }
}
