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
        if (rt.inbox.pop(deadline)) |m| {
            rt.handle(&m);
            // Drain everything already queued before polling (PriorityInbox delivers control before data).
            while (rt.inbox.tryPop()) |m2| rt.handle(&m2);
        }
        const now = sync.now();
        // Authoritative stop epoch: even if control queue saturated, an explicit stop is never lost.
        const se = rt.stop_epoch.load(.acquire);
        if (se != rt.seen_stop_epoch) {
            rt.seen_stop_epoch = se;
            stopActive(rt, now);
        }
        // Safety net: an external generation bump (moonwake_cancel from a signal or C API) stops active work.
        // Generation-scoped pause/takeover markers prevent false stops without ever stranding state.
        const cur_gen = moonwake.moonwake_current_gen(rt.engine);
        if (rt.tracker.isActive() and rt.tracker.phase != .paused and
            cur_gen != rt.tracker.gen and
            cur_gen != rt.pause_target_gen.load(.acquire) and
            cur_gen != rt.takeover_target_gen.load(.acquire))
        {
            stopActive(rt, now);
        }
        _ = rt.agent.tick(now);
        engine_deadline = rt.pump(now);
        rt.publishSnapshot();
    }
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

fn stopActive(rt: *Runtime, now: u64) void {
    const tid = rt.tracker.task_id;
    rt.ui_confirm_pending = 0;
    rt.obs_waiting = false;
    rt.cancelPreflight();
    if (rt.agent.active()) {
        rt.agent.stop(now);
    }
    if (rt.local.active) {
        rt.finishLocalOutcome(.stopped, "Stopped.");
    }
    if (rt.proc_active) {
        const ptid = rt.proc_task_id;
        rt.proc_active = false;
        rt.emit(.local_result, 1, "Stopped.");
        _ = rt.finishTracked(ptid, .stopped, "Stopped.");
    }
    if (tid != 0 and rt.tracker.isActive()) {
        _ = rt.finishTracked(tid, .stopped, "Stopped.");
    }
    rt.takeover_active = false;
    rt.tap.arm(false);
    rt.setCapture(0);
    rt.publishSnapshot();
}

pub fn handle(rt: *Runtime, m: *const Msg) void {
    const now = sync.now();
    switch (m.kind) {
        .wake, .shutdown => {},
        .submit => rt.onSubmit(m.textSlice(), @fromBackingInt(@intCast(m.a)), m.task_id),
        .desk_act => rt.onDeskAct(m),
        .cancel, .stop => {
            rt.seen_stop_epoch = rt.stop_epoch.load(.acquire);
            stopActive(rt, now);
        },
        .pause => {
            if (m.gen != 0) _ = rt.pause_target_gen.cmpxchgStrong(m.gen, 0, .acq_rel, .monotonic);
            if (rt.tracker.capabilities().can_pause and rt.agent.active() and rt.agent.phase != .paused) {
                rt.ui_confirm_pending = 0;
                rt.obs_waiting = false;
                rt.cancelPreflight();
                rt.agent.pause(now);
                _ = rt.tracker.pause(.user, "Paused.");
                rt.setCapture(0);
                rt.tap.arm(false);
                rt.publishSnapshot();
                rt.emit(.takeover, 1, "Paused.");
            } else if (rt.local.active or rt.proc_active) {
                stopActive(rt, now);
            }
        },
        .resume_task => {
            if (rt.agent.phase == .paused and rt.tracker.phase == .paused) {
                if (m.task_id != 0 and m.task_id != rt.tracker.task_id) return;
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
            const desk_ok = !rt.tracker.isActive() and rt.local.active and rt.local.desk_internal and
                rt.local.action_id == m.a and (m.gen == 0 or m.gen == rt.local.gen);
            if (!desk_ok and !rt.tracker.resolveConfirm(m.task_id, m.confirm_id, m.a, .action, m.gen)) return;
            rt.ui_confirm_pending = 0;
            rt.publishSnapshot();
            rt.feedOne(.{ .kind = abi.Ev.confirm, .u = .{ .confirm = .{ .action_id = m.a, .approved = @intFromBool(m.flag) } } });
            rt.emit(.status, m.a, if (m.flag) "Confirmed." else "Declined.");
        },
        .safety_answer => {
            if (!rt.tracker.resolveConfirm(m.task_id, m.confirm_id, 0, .safety, m.gen)) return;
            rt.ui_confirm_pending = 0;
            rt.publishSnapshot();
            rt.agent.safetyAnswer(now, m.flag);
        },
        .frame => rt.onFrame(m),
        .ax_ready => rt.applyAx(),
        .input_done => rt.feedOne(.{ .kind = abi.Ev.action_result, .u = .{ .result = .{ .action_id = m.a, .ok = @intFromBool(m.flag) } } }),
        .function_done => {
            if (m.b == 1) {
                if (!rt.local.active or rt.local.task_id != m.task_id or rt.local.op_id != m.op_id) return;
                if (!rt.tracker.matchesOp(m.task_id, m.op_id, m.gen)) return;
                if (!m.flag and rt.escalateLocal(m.textSlice())) return;
                rt.finishLocalOutcome(if (m.flag) .done else .failed, m.textSlice());
            } else if (m.b == 2) {
                if (!rt.proc_active or rt.proc_task_id != m.task_id or rt.proc_op_id != m.op_id) return;
                if (!rt.tracker.matchesOp(m.task_id, m.op_id, m.gen)) return;
                rt.proc_active = false;
                const txt = m.textSlice();
                const outcome: tl.TerminalOutcome = if (m.flag) .done else if (std.mem.eql(u8, txt, "stopped")) .stopped else .failed;
                rt.emit(.local_result, if (m.flag) 0 else 1, txt);
                _ = rt.finishTracked(m.task_id, outcome, txt);
            } else {
                if (!rt.agent.active() or !rt.tracker.matchesTask(m.task_id, m.gen)) return;
                if (m.op_id != 0 and m.op_id != rt.agent.req_id) return;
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
        .user_input => rt.onUserInput(m.tap_ev, m.gen),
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
    const now = sync.now();
    const it = intent.parse(text);
    // Control words always act locally, whatever the mode.
    switch (it.kind) {
        intent.IntentKind.stop => {
            _ = moonwake.moonwake_cancel(rt.engine);
            const was_active = rt.tracker.isActive();
            stopActive(rt, now);
            if (!was_active) {
                const beg = rt.tracker.beginTask(reserved_task_id, .local, moonwake.moonwake_current_gen(rt.engine), now, "Stop");
                rt.publishSnapshot();
                rt.emit(.local_result, 0, "Stopped.");
                _ = rt.finishTracked(beg.task_id, .stopped, "Stopped.");
            } else {
                rt.emit(.local_result, 0, "Stopped.");
            }
            return;
        },
        intent.IntentKind.resume_agent => {
            if (rt.agent.phase == .paused and rt.tracker.phase == .paused) return rt.handle(&.{ .kind = .resume_task });
            if (mode != .task) {
                const beg = rt.tracker.beginTask(reserved_task_id, .local, moonwake.moonwake_current_gen(rt.engine), now, "Resume");
                if (beg.superseded) |sup| rt.emitSuperseded(sup);
                rt.publishSnapshot();
                rt.emit(.local_result, 0, "Nothing to resume.");
                _ = rt.finishTracked(beg.task_id, .done, "Nothing to resume.");
                return;
            }
        },
        else => {},
    }
    const local = it.kind != intent.IntentKind.remote_nl and it.kind != intent.IntentKind.empty;
    if (mode == .local or (mode == .auto and local and !rt.agent.active())) {
        if (!local) {
            if (rt.tryStartLocalSpatialOrProc(text, false, reserved_task_id)) return;
            const beg = rt.tracker.beginTask(reserved_task_id, .local, moonwake.moonwake_current_gen(rt.engine), now, text);
            if (beg.superseded) |sup| rt.emitSuperseded(sup);
            rt.publishSnapshot();
            rt.emit(.local_result, 1, "Not a local command. Try: help");
            _ = rt.finishTracked(beg.task_id, .failed, "Not a local command. Try: help");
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
        const tid = if (escalated) rt.tracker.task_id else blk: {
            const beg = rt.tracker.beginTask(reserved_task_id, .model, moonwake.moonwake_current_gen(rt.engine), now, text);
            if (beg.superseded) |sup| rt.emitSuperseded(sup);
            rt.publishSnapshot();
            break :blk beg.task_id;
        };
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
        return;
    }
    if (!escalated) {
        if (rt.agent.active() or rt.local.active or rt.proc_active) {
            _ = moonwake.moonwake_cancel(rt.engine);
            stopActive(rt, now);
            _ = rt.pump(now);
        }
        const gen = moonwake.moonwake_current_gen(rt.engine);
        const beg = rt.tracker.beginTask(reserved_task_id, .model, gen, now, text);
        if (beg.superseded) |sup| rt.emitSuperseded(sup);
        rt.publishSnapshot();
    }
    rt.cancelPreflight();
    rt.bumpStats("tasks", 1);
    rt.task_start_ns = now;
    rt.takeover_active = false;
    rt.tap.arm(true);
    _ = rt.link_q.push(.{ .kind = .prewarm });
    rt.link_wake.wake();
    const gen = moonwake.moonwake_current_gen(rt.engine);
    // A follow-up after a finished task continues the conversation within 10 minutes (unless mode == task).
    const within_window = rt.last_finish_ns != 0 and now >= rt.last_finish_ns and (now - rt.last_finish_ns) < 10 * 60 * std.time.ns_per_s;
    if (!escalated and mode != .task and rt.last_finish == .done and rt.agent.goal_len > 0 and within_window) {
        rt.agent.instruct(now, gen, text);
    } else {
        @import("runtime_guard.zig").resetTask(&rt.guard);
        rt.agent.start(now, gen, text);
    }
    rt.emitf(.status, 0, "Task: {s}", .{text});
}
