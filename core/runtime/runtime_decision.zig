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
    while (rt.inbox.tryPop()) |m2| rt.handle(&m2);
    const now = sync.now();
    // Authoritative stop epoch: even if the control queue saturated, an explicit stop is never lost. The epoch
    // and the queued message name the same request, so it is applied exactly once.
    applyStopEpoch(rt, now);
    // Safety net: an external generation bump (moonwake_cancel from a signal or C API) stops active work.
    // A legacy takeover marks its generation so the user-input handler (not this net) settles that task.
    const cur_gen = moonwake.moonwake_current_gen(rt.engine);
    if (rt.tracker.isActive() and rt.tracker.phase != .paused and
        cur_gen != rt.tracker.gen and !takeoverMarked(rt, cur_gen))
    {
        stopActive(rt, now, null, "Stopped.");
    }
    _ = rt.agent.tick(now);
    const d = rt.pump(now);
    rt.publishSnapshot();
    return d;
}

fn takeoverMarked(rt: *Runtime, gen: u32) bool {
    return rt.takeover_target_gen.load(.acquire) == @as(u64, gen) + 1;
}

/// Applies every stop request not yet applied (decision thread). Requests are identified by epoch.
pub fn applyStopEpoch(rt: *Runtime, now: u64) void {
    const se = rt.stop_epoch.load(.acquire);
    if (se == rt.seen_stop_epoch) return;
    rt.seen_stop_epoch = se;
    stopActive(rt, now, rt.stop_watermark.load(.acquire), "Stopped.");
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
        _ = moonwake.moonwake_cancel(rt.engine);
        stopActive(rt, now, null, "Superseded.");
        _ = rt.pump(now);
    }
}

pub const Begun = struct { task_id: u64, gen: u32 };

/// Decision thread: supersedes active work, then begins a tracked task under its admitted id (a fresh id from the
/// shared space when none was reserved). The returned generation is read after the supersession bump.
pub fn beginTracked(rt: *Runtime, reserved_task_id: u64, kind: tl.TaskKind, text: []const u8) Begun {
    const now = sync.now();
    supersede(rt, now);
    const tid = if (reserved_task_id != 0) reserved_task_id else rt.reserveTaskId();
    const gen = moonwake.moonwake_current_gen(rt.engine);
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
    const d: i32 = @bitCast(epoch -% rt.seen_stop_epoch);
    return d <= 0;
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
            // Validated against the task the caller saw; the generation bump happens here, atomically with it.
            if (!rt.tracker.isActive() or m.task_id != rt.tracker.task_id) return;
            if (rt.tracker.capabilities().can_pause and rt.agent.active() and rt.agent.phase != .paused) {
                _ = moonwake.moonwake_cancel(rt.engine);
                rt.ui_confirm_pending = 0;
                rt.obs_waiting = false;
                rt.cancelPreflight();
                rt.agent.pause(now);
                _ = rt.tracker.pause(.user, "Paused.");
                rt.setCapture(0);
                rt.tap.arm(false);
                rt.publishSnapshot();
                rt.emit(.takeover, 1, "Paused.");
            }
        },
        .resume_task => {
            if (rt.agent.phase == .paused and rt.tracker.phase == .paused) {
                if (m.task_id != rt.tracker.task_id) return;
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
            rt.feedOne(.{ .kind = abi.Ev.confirm, .u = .{ .confirm = .{ .action_id = m.a, .approved = @intFromBool(m.flag) } } });
            rt.emit(.status, m.a, if (m.flag) "Confirmed." else "Declined.");
        },
        .safety_answer => {
            if (m.gen != cur_gen) return;
            if (!rt.tracker.resolveConfirm(m.task_id, m.confirm_id, 0, .safety, m.gen)) return;
            rt.ui_confirm_pending = 0;
            rt.publishSnapshot();
            rt.agent.safetyAnswer(now, m.flag);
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
                const outcome: tl.TerminalOutcome = if (m.flag) .done else if (std.mem.eql(u8, txt, "stopped")) .stopped else .failed;
                rt.emit(.local_result, if (m.flag) 0 else 1, txt);
                _ = rt.finishTracked(m.task_id, outcome, txt);
            } else {
                if (!rt.agent.active() or !rt.tracker.matchesTask(m.task_id, m.gen)) return;
                if (m.op_id != rt.agent.req_id) return;
                // While paused the result is recorded (the agent does not execute); otherwise it must be current.
                const paused = rt.agent.phase == .paused and rt.tracker.phase == .paused;
                if (m.gen != cur_gen and !paused) return;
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
        .user_input => rt.onUserInput(m.tap_ev, m.flag, m.gen, m.task_id),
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
    if (req_id == rt.agent.req_id) {
        if (rt.stats.last_ttfe_ns == 0 and ev != .ignored) rt.setStat("last_ttfe_ns", now - rt.send_ns);
        if (ev == .computer_call or ev == .function_call) {
            if (!rt.first_action_seen) {
                rt.first_action_seen = true;
                rt.setStat("last_ttfa_ns", now - rt.send_ns);
            }
        }
        if (ev == .completed) {
            const u = ev.completed;
            rt.stats_mutex.lock();
            rt.stats.tokens_in += u.input_tokens;
            rt.stats.tokens_out += u.output_tokens;
            rt.stats.tokens_cached += u.cached_tokens;
            rt.stats_mutex.unlock();
        }
    }
    rt.agent.providerEvent(now, req_id, ev, s);
}

// ---------------------------------------------------------------------------------------- submit / local

pub fn onSubmit(rt: *Runtime, text_in: []const u8, mode: SubmitMode, reserved_task_id: u64) void {
    const text = std.mem.trim(u8, text_in, " \t\r\n");
    if (text.len == 0) return;
    const it = intent.parse(text);
    // Control words always act locally, whatever the mode. They are acknowledged under their own admitted id and
    // never create, supersede or end an unrelated task.
    switch (it.kind) {
        intent.IntentKind.stop => {
            _ = rt.requestStop();
            applyStopEpoch(rt, sync.now());
            rt.ackCommand(reserved_task_id, false, "Stopped.");
            return;
        },
        intent.IntentKind.resume_agent => {
            if (rt.agent.phase == .paused and rt.tracker.phase == .paused) {
                rt.handle(&.{ .kind = .resume_task, .task_id = rt.tracker.task_id });
                rt.ackCommand(reserved_task_id, false, "Resumed.");
                return;
            }
            if (mode != .task) {
                rt.ackCommand(reserved_task_id, false, "Nothing to resume.");
                return;
            }
        },
        else => {},
    }
    const local = it.kind != intent.IntentKind.remote_nl and it.kind != intent.IntentKind.empty;
    if (mode == .local or (mode == .auto and local and !rt.agent.active())) {
        if (!local) {
            if (rt.tryStartLocalSpatialOrProc(text, false, reserved_task_id)) return;
            rt.ackCommand(reserved_task_id, true, "Not a local command. Try: help");
            return;
        }
        rt.startLocal(text, it, false, reserved_task_id);
        if (mode != .local) rt.keepLocalRequest(text);
        return;
    }
    // Production agent loop integration: before escalating to the remote model, attempt unambiguous
    // local resolution (spatial desk query, deterministic command, or compatible trusted procedure).
    if (!rt.agent.active() and !rt.opts.simulate) {
        if (local) {
            rt.startLocal(text, it, true, reserved_task_id);
            rt.keepLocalRequest(text);
            return;
        }
        if (rt.tryStartLocalSpatialOrProc(text, true, reserved_task_id)) return;
    }
    rt.startModel(text, mode, reserved_task_id, false);
}

/// The model path of onSubmit: a new task, a follow-up, an escalation, or a correction of the running task.
pub fn startModel(rt: *Runtime, text: []const u8, mode: SubmitMode, reserved_task_id: u64, escalated: bool) void {
    const now = sync.now();
    if (!rt.hasApiKey()) {
        const msg = if (@import("builtin").os.tag == .linux) "This task needs a model and no API key is configured (set OPENAI_API_KEY). Nothing was sent. Local commands still work; type help." else "This task needs a model and no API key is configured (set OPENAI_API_KEY or run: moonwake key set). Nothing was sent. Local commands still work; type help.";
        const tid = if (escalated) rt.tracker.task_id else rt.beginTracked(reserved_task_id, .model, text).task_id;
        rt.emit(.error_, 0, msg);
        _ = rt.finishTracked(tid, .failed, "no API key");
        return;
    }
    if (!rt.opts.simulate and !mac.screenRecordingGranted()) {
        rt.emit(.warning, 0, "Screen Recording permission is not granted: screenshots will not show app windows. Run: moonwake doctor");
    }
    if (!rt.opts.simulate and !mac.Ax.trusted()) {
        rt.emit(.warning, 0, "Accessibility permission is not granted: input and accessibility will fail. Run: moonwake doctor");
    }
    if (!escalated and rt.agent.active() and mode != .task) {
        // Live correction: flush queued actions with a generation bump, keep the task and conversation.
        const ev: abi.Event = .{ .kind = abi.Ev.correction, .u = .{ .correction = .{ .mode = 0, .text = .{ .ptr = text.ptr, .len = @intCast(@min(text.len, 256)) } } } };
        rt.feedOne(ev);
        rt.cancelPreflight();
        const gen = moonwake.moonwake_current_gen(rt.engine);
        rt.agent.instruct(now, gen, text);
        _ = rt.tracker.noteCorrection(gen, text);
        rt.publishSnapshot();
        rt.emitf(.status, 0, "Correction: {s}", .{text});
        // The admitted request joined its parent task: say so, so a waiter on the request id can follow it.
        rt.emitCorrelated(.admitted, reserved_task_id, rt.tracker.task_id, 0, rt.tracker.revision, gen, 0, "correction");
        return;
    }
    if (!escalated) _ = rt.beginTracked(reserved_task_id, .model, text);
    rt.cancelPreflight();
    rt.bumpStats("tasks", 1);
    rt.task_start_ns = now;
    rt.takeover_active = false;
    rt.tap.arm(true);
    _ = rt.link_q.push(.{ .kind = .prewarm });
    rt.link_wake.wake();
    const gen = moonwake.moonwake_current_gen(rt.engine);
    // A follow-up after a finished MODEL task continues the conversation within 10 minutes (unless mode == task).
    const within_window = rt.last_finish_ns != 0 and now >= rt.last_finish_ns and (now - rt.last_finish_ns) < 10 * 60 * std.time.ns_per_s;
    if (!escalated and mode != .task and rt.last_finish == .done and rt.agent.goal_len > 0 and within_window) {
        rt.agent.instruct(now, gen, text);
    } else {
        @import("runtime_guard.zig").resetTask(&rt.guard);
        rt.agent.start(now, gen, text);
    }
    rt.agent_task_id = rt.tracker.task_id;
    rt.emitf(.status, 0, "Task: {s}", .{text});
}
