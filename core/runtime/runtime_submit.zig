//! Task admission on the decision thread: text submission (controls, local commands, procedures, model tasks) and
//! the model path (new task, follow-up, escalation or live correction). Every request carries the id reserved when
//! it was accepted; a request a Stop covered (id below the stop watermark) is settled as stopped instead of starting.
const std = @import("std");
const moonwake = @import("moonwake");
const sync = @import("sync.zig");
const mac = @import("platform.zig");
const runtime = @import("runtime.zig");
const decision = @import("runtime_decision.zig");

const abi = moonwake.abi;
const intent = moonwake.intent;

const Runtime = runtime.Runtime;
const SubmitMode = runtime.SubmitMode;
const applyStopEpoch = decision.applyStopEpoch;

pub fn onSubmit(rt: *Runtime, text_in: []const u8, mode: SubmitMode, reserved_task_id: u64) void {
    // Settled after the handler, once any task it started is visible in the snapshot; exact id, any order.
    defer rt.settlePending(reserved_task_id);
    const text = std.mem.trim(u8, text_in, " \t\r\n");
    if (text.len == 0) return;
    // Apply any Stop that is already recorded before choosing what this request joins: a request admitted after a
    // Stop must not become a correction of a task that Stop is about to end.
    applyStopEpoch(rt, sync.now());
    const it = intent.parse(text);
    // Accepted before a Stop (applied or still pending): settle it under its reserved id; it never starts work,
    // resumes a task or joins one as a correction. Requests reserved after the Stop, and a text stop, are unaffected.
    if (it.kind != intent.IntentKind.stop and rt.stopCovers(reserved_task_id)) return rt.settleCovered(reserved_task_id);
    // Control words always act locally, whatever the mode. They are acknowledged under their own admitted id and
    // never create, supersede or end an unrelated task.
    switch (it.kind) {
        intent.IntentKind.stop => {
            // The Stop covers requests admitted before it; requests queued behind it still run.
            _ = rt.requestStopUpto(if (reserved_task_id == 0) null else reserved_task_id);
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

/// Shown when a local-only session meets an instruction it cannot run locally. Nothing was sent anywhere.
pub const local_only_notice = "This needs an AI model, and Moonwake is set to run locally. Nothing was sent. Switch to AI-assisted in Settings to allow it, or try a local command (type help).";

/// The model path of onSubmit: a new task, a follow-up, an escalation, or a correction of the running task.
pub fn startModel(rt: *Runtime, text: []const u8, mode: SubmitMode, reserved_task_id: u64, escalated: bool) void {
    const now = sync.now();
    if (rt.opts.local_only) {
        const tid = if (escalated) rt.tracker.task_id else (rt.beginTracked(reserved_task_id, .model, text) orelse return).task_id;
        rt.emit(.error_, 0, local_only_notice);
        if (rt.finishTracked(tid, .failed, "local only")) {
            // The agent never ran this request: close the follow-up window instead of reopening an older task.
            rt.last_finish = .none;
            rt.last_finish_ns = now;
        }
        return;
    }
    if (!rt.hasApiKey()) {
        const msg = if (@import("builtin").os.tag == .linux) "This task needs a model and no API key is configured (set OPENAI_API_KEY). Nothing was sent. Local commands still work; type help." else "This task needs a model and no API key is configured (set OPENAI_API_KEY or run: moonwake key set). Nothing was sent. Local commands still work; type help.";
        const tid = if (escalated) rt.tracker.task_id else (rt.beginTracked(reserved_task_id, .model, text) orelse return).task_id;
        rt.emit(.error_, 0, msg);
        // A failed MODEL task closes the follow-up window: a later request must not continue an earlier task.
        if (rt.finishTracked(tid, .failed, "no API key")) {
            rt.last_finish = .none;
            rt.last_finish_ns = now;
        }
        return;
    }
    if (!rt.opts.simulate and !mac.screenRecordingGranted()) {
        rt.emit(.warning, 0, "Screen Recording permission is not granted: screenshots will not show app windows. Run: moonwake doctor");
    }
    if (!rt.opts.simulate and !mac.Ax.trusted()) {
        rt.emit(.warning, 0, "Accessibility permission is not granted: input and accessibility will fail. Run: moonwake doctor");
    }
    if (!escalated and rt.agent.active() and mode != .task) {
        // Re-apply any Stop recorded after onSubmit entered so a late correction never joins a stopped task.
        applyStopEpoch(rt, now);
        if (rt.stopCovers(reserved_task_id)) return rt.settleCovered(reserved_task_id);
        if (!rt.agent.active()) return rt.startModel(text, mode, reserved_task_id, false);
        const kept = @import("runtime_results.zig").utf8Prefix(text, 256);
        const corr_mode: u32 = if (rt.tracker.phase == .paused) 1 else 0;
        const ev: abi.Event = .{ .kind = abi.Ev.correction, .u = .{ .correction = .{ .mode = corr_mode, .text = .{ .ptr = kept.ptr, .len = @intCast(kept.len) } } } };
        rt.feedOne(ev);
        // A correction while paused is an authorized bump: the pause baseline follows it, so Resume keeps the task.
        // The engine applied its own fetch-and-add result; adopt it only if nothing else bumped since the pause.
        if (corr_mode == 1 and rt.engine.gen -% 1 == rt.paused_gen) rt.paused_gen = rt.engine.gen;
        rt.ui_confirm_pending = 0;
        rt.cancelPreflight();
        // The abandoned provider request owned any outstanding function operation: its late result must never
        // enter the corrected turn.
        rt.revokeFnOps();
        const gen = moonwake.moonwake_current_gen(rt.engine);
        rt.agent.instruct(now, gen, text);
        _ = rt.tracker.noteCorrection(gen, text);
        rt.publishSnapshot();
        rt.emitf(.status, 0, "Correction: {s}", .{text});
        // The admitted request joined its parent task: say so, so a waiter on the request id can follow it.
        rt.emitCorrelated(.admitted, reserved_task_id, rt.tracker.task_id, 0, rt.tracker.revision, gen, 0, "correction");
        return;
    }
    // The generation the task was admitted under (read with its ownership token), never a later re-read: a
    // cancellation that landed in between must still cancel this task.
    const gen = if (escalated) rt.tracker.gen else (rt.beginTracked(reserved_task_id, .model, text) orelse return).gen;
    rt.cancelPreflight();
    rt.bumpStats("tasks", 1);
    rt.task_start_ns = now;
    rt.takeover_active = false;
    rt.tap.arm(true);
    _ = rt.link_q.push(.{ .kind = .prewarm });
    rt.link_wake.wake();
    // A follow-up after a done or failed MODEL task continues the conversation within 10 minutes (unless mode == task).
    // A stopped task does not: Stop ends the thread.
    const within_window = rt.last_finish_ns != 0 and now >= rt.last_finish_ns and (now - rt.last_finish_ns) < 10 * 60 * std.time.ns_per_s;
    const continues = rt.last_finish == .done or rt.last_finish == .failed;
    if (!escalated and mode != .task and continues and rt.agent.goal_len > 0 and within_window) {
        // A retry must not inherit the loop and step limits that may have ended the failed attempt.
        if (rt.last_finish == .failed) @import("runtime_guard.zig").resetTask(&rt.guard);
        rt.agent.instruct(now, gen, text);
    } else {
        @import("runtime_guard.zig").resetTask(&rt.guard);
        rt.agent.start(now, gen, text);
    }
    rt.agent_task_id = rt.tracker.task_id;
    rt.emitf(.status, 0, "Task: {s}", .{text});
}
