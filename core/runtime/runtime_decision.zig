//! Decision thread: inbox loop, message dispatch, provider events and task submission.
const std = @import("std");
const moonwake = @import("moonwake");
const sync = @import("sync.zig");
const mac = @import("platform.zig");
const net = @import("net.zig");
const press_seq = @import("press_seq.zig");
const runtime = @import("runtime.zig");

const abi = moonwake.abi;
const Engine = moonwake.engine.Engine;
const Agent = moonwake.agent.Agent;
const provider = moonwake.provider;
const openai = moonwake.openai;
const json = moonwake.json;
const intent = moonwake.intent;

const Runtime = runtime.Runtime;
const Options = runtime.Options;
const ConfirmMode = runtime.ConfirmMode;
const Event = runtime.Event;
const EventKind = runtime.EventKind;
const SubmitMode = runtime.SubmitMode;
const Stats = runtime.Stats;
const Msg = runtime.Msg;
const text_cap = runtime.text_cap;
const PendingProp = Runtime.PendingProp;
const AxJob = Runtime.AxJob;
const AxCopy = Runtime.AxCopy;
const PostJob = Runtime.PostJob;
const AuxJob = Runtime.AuxJob;
const ConfirmJob = Runtime.ConfirmJob;
const LinkJob = Runtime.LinkJob;
const LocalCmd = Runtime.LocalCmd;
const LabelTarget = Runtime.LabelTarget;
const DeskKind = Runtime.DeskKind;
const StepOutcome = Runtime.StepOutcome;

// ============================================================================================ decision loop

pub fn decisionLoop(rt: *Runtime) void {
    var engine_deadline: u64 = std.math.maxInt(u64);
    while (rt.running.load(.acquire)) {
        const deadline = @min(engine_deadline, rt.agent.nextDeadline());
        if (rt.inbox.pop(deadline)) |m| {
            rt.handle(&m);
            // drain everything already queued before polling (batching amortizes engine polls)
            while (rt.inbox.tryPop()) |m2| rt.handle(&m2);
        }
        const now = sync.now();
        // Safety net: a generation bump the agent did not take part in (moonwake_cancel from a signal, the C API
        // or any thread) stops the task. Corrections and takeovers update the agent's generation themselves.
        if (rt.agent.active() and rt.agent.phase != .paused and !rt.takeover_pending.load(.acquire) and
            !rt.pause_pending.load(.acquire) and
            moonwake.moonwake_current_gen(rt.engine) != rt.agent.gen)
        {
            rt.agent.stop(now);
            rt.cancelPreflight();
        }
        _ = rt.agent.tick(now);
        engine_deadline = rt.pump(now);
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

pub fn handle(rt: *Runtime, m: *const Msg) void {
    const now = sync.now();
    switch (m.kind) {
        .wake, .shutdown => {},
        .submit => rt.onSubmit(m.textSlice(), @fromBackingInt(@intCast(m.a))),
        .desk_act => rt.onDeskAct(m),
        .cancel, .stop => {
            if (rt.agent.active()) {
                rt.agent.stop(now);
            }
            rt.cancelPreflight();
            if (rt.local.active) rt.finishLocal(false, "Stopped.");
            rt.takeover_active = false;
            rt.tap.arm(false);
            rt.setCapture(0);
        },
        .pause => {
            defer rt.pause_pending.store(false, .release);
            if (rt.local.active) rt.finishLocal(false, "Stopped.");
            if (rt.agent.active() and rt.agent.phase != .paused) {
                rt.agent.pause(now);
                rt.setCapture(0);
                rt.tap.arm(false);
                rt.emit(.takeover, 1, "Paused.");
            }
        },
        .resume_task => {
            if (rt.agent.phase == .paused) {
                rt.takeover_active = false;
                rt.feedOne(.{ .kind = abi.Ev.resume_agent, .u = .{ .session = .{} } });
                rt.agent.resumeTask(now, moonwake.moonwake_current_gen(rt.engine));
                rt.tap.arm(true);
                rt.emit(.status, 0, "Resumed.");
            }
        },
        .confirm => {
            rt.ui_confirm_pending = 0;
            rt.feedOne(.{ .kind = abi.Ev.confirm, .u = .{ .confirm = .{ .action_id = m.a, .approved = @intFromBool(m.flag) } } });
            rt.emit(.status, m.a, if (m.flag) "Confirmed." else "Declined.");
        },
        .safety_answer => rt.agent.safetyAnswer(now, m.flag),
        .frame => rt.onFrame(m),
        .ax_ready => rt.applyAx(),
        .input_done => rt.feedOne(.{ .kind = abi.Ev.action_result, .u = .{ .result = .{ .action_id = m.a, .ok = @intFromBool(m.flag) } } }),
        .function_done => {
            if (m.b == 1) {
                if (!m.flag and rt.escalateLocal(m.textSlice())) return;
                rt.finishLocal(m.flag, m.textSlice());
            } else if (m.b == 2) {
                rt.emit(.local_result, if (m.flag) 0 else 1, m.textSlice());
                if (m.a != 0) rt.emitFinished(if (m.flag) .done else .failed, m.textSlice());
            } else rt.fnResult(now, @intCast(m.a), m.flag, m.textSlice());
        },
        .provider_event => {
            const s = m.scratch.?;
            rt.onProviderEvent(@intCast(m.a), m.ev, s);
            rt.releaseScratch(s);
        },
        .transport_error => {
            rt.agent.transportError(now, @intCast(m.a), m.flag, m.b == 1, m.textSlice());
        },
        .user_input => rt.onUserInput(m.tap_ev),
        .speech_onset => {
            rt.feedOne(.{ .kind = abi.Ev.speech_onset, .u = .{ .speech_onset = .{} } });
            rt.emit(.speech, 0, "listening");
        },
        .transcript => {
            rt.emit(.transcript, 0, m.textSlice());
            rt.onSubmit(m.textSlice(), .auto);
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

pub fn onSubmit(rt: *Runtime, text_in: []const u8, mode: SubmitMode) void {
    const text = std.mem.trim(u8, text_in, " \t\r\n");
    if (text.len == 0) return;
    const it = intent.parse(text);
    // Control words always act locally, whatever the mode.
    switch (it.kind) {
        intent.IntentKind.stop => {
            _ = moonwake.moonwake_cancel(rt.engine);
            rt.handle(&.{ .kind = .stop });
            rt.emit(.local_result, 0, "Stopped.");
            return;
        },
        intent.IntentKind.resume_agent => {
            if (rt.agent.phase == .paused) return rt.handle(&.{ .kind = .resume_task });
            if (mode != .task) {
                rt.emit(.local_result, 0, "Nothing to resume.");
                return;
            }
        },
        else => {},
    }
    const local = it.kind != intent.IntentKind.remote_nl and it.kind != intent.IntentKind.empty;
    if (mode == .local or (mode == .auto and local and !rt.agent.active())) {
        if (!local) {
            if (rt.tryStartLocalSpatialOrProc(text, false)) return;
            rt.emit(.local_result, 1, "Not a local command. Try: help");
            return;
        }
        rt.startLocal(text, it, false);
        if (mode != .local) rt.keepLocalRequest(text);
        return;
    }
    // Production agent loop integration: before escalating to the remote model, attempt unambiguous
    // local resolution (spatial desk query, deterministic command, or compatible trusted procedure).
    if (!rt.agent.active() and !rt.opts.simulate) {
        if (local) {
            rt.startLocal(text, it, true);
            rt.keepLocalRequest(text);
            return;
        }
        if (rt.tryStartLocalSpatialOrProc(text, true)) return;
    }
    rt.startModel(text, mode);
}

/// The model path of onSubmit: a new task, a follow-up, or a correction of the running task.
pub fn startModel(rt: *Runtime, text: []const u8, mode: SubmitMode) void {
    const now = sync.now();
    if (!rt.hasApiKey()) {
        rt.emit(.error_, 0, if (@import("builtin").os.tag == .linux) "This task needs a model and no API key is configured (set OPENAI_API_KEY). Nothing was sent. Local commands still work; type help." else "This task needs a model and no API key is configured (set OPENAI_API_KEY or run: moonwake key set). Nothing was sent. Local commands still work; type help.");
        rt.emitFinished(.failed, "no API key");
        return;
    }
    if (!rt.opts.simulate and !mac.screenRecordingGranted()) {
        rt.emit(.warning, 0, "Screen Recording permission is not granted: screenshots will not show app windows. Run: moonwake doctor");
    }
    if (!rt.opts.simulate and !mac.Ax.trusted()) {
        rt.emit(.warning, 0, "Accessibility permission is not granted: input and accessibility will fail. Run: moonwake doctor");
    }
    if (rt.agent.active() and mode != .task) {
        // Live correction: flush queued actions with a generation bump, keep the conversation.
        var ev: abi.Event = .{ .kind = abi.Ev.correction, .u = .{ .correction = .{ .mode = 0, .text = .{ .ptr = text.ptr, .len = @intCast(@min(text.len, 256)) } } } };
        ev.u.correction.text.len = @intCast(@min(text.len, 256));
        rt.feedOne(ev);
        rt.cancelPreflight();
        rt.agent.instruct(now, moonwake.moonwake_current_gen(rt.engine), text);
        rt.emitf(.status, 0, "Correction: {s}", .{text});
        return;
    }
    if (rt.agent.active()) {
        _ = moonwake.moonwake_cancel(rt.engine);
        rt.agent.stop(now);
        _ = rt.pump(now);
    }
    rt.cancelPreflight();
    rt.bumpStats("tasks", 1);
    rt.task_start_ns = now;
    rt.takeover_active = false;
    rt.tap.arm(true);
    // Speculative, side-effect-free preparation: warm the provider connection while the first screenshot
    // settles.
    _ = rt.link_q.push(.{ .kind = .prewarm });
    rt.link_wake.wake();
    const gen = moonwake.moonwake_current_gen(rt.engine);
    // A follow-up after a finished task continues the conversation (unless mode == task).
    if (mode != .task and rt.last_finish == .done and rt.agent.goal_len > 0 and now - rt.task_start_ns < 10 * 60 * std.time.ns_per_s) {
        rt.agent.instruct(now, gen, text);
    } else {
        @import("runtime_guard.zig").resetTask(&rt.guard);
        rt.agent.start(now, gen, text);
    }
    rt.emitf(.status, 0, "Task: {s}", .{text});
}
