//! Engine commands, outcome routing, confirmations and human takeover.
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

pub fn focusedElement(rt: *Runtime) ?u64 {
    const c = &rt.ax_copy[rt.ax_copy_held];
    for (c.nodes[0..c.n]) |*nd| if (nd.flags & abi.AxFlag.focused != 0 and nd.role != mac.Role.window) return nd.id;
    return null;
}

// ---------------------------------------------------------------------------------------- engine commands

pub fn engineCmd(rt: *Runtime, c: *const abi.Command) void {
    switch (c.kind) {
        abi.Cmd.post_input => {
            rt.agent.actionPosted(c.id);
            var j: PostJob = .{ .gen = c.gen, .id = c.id, .post = c.u.post, .text = undefined };
            const tl = c.u.post.text.len;
            if (tl > 0) @memcpy(j.text[0..tl], c.u.post.text.slice());
            if (c.u.post.kind == abi.ActionKind.ax_press or c.u.post.kind == abi.ActionKind.set_value) {
                var job: AxJob = undefined;
                if (c.u.post.kind == abi.ActionKind.ax_press) {
                    job = .{ .press = .{ .id = rt.targetOf(c.id), .action_id = c.id, .gen = c.gen } };
                } else {
                    job = .{ .set_value = .{ .id = rt.targetOf(c.id), .action_id = c.id, .gen = c.gen, .text = undefined, .len = @intCast(tl) } };
                    @memcpy(job.set_value.text[0..tl], c.u.post.text.slice());
                }
                if (!rt.ax_q.push(job)) rt.post(.{ .kind = .input_done, .a = c.id, .flag = false });
                return;
            }
            if (!rt.input_q.push(j)) rt.post(.{ .kind = .input_done, .a = c.id, .flag = false });
            rt.bumpStats("actions_posted", 1);
        },
        abi.Cmd.cursor_update => rt.cap.updateOverlay(&c.u.cursor),
        abi.Cmd.confirm_request => {
            var buf: [480]u8 = undefined;
            const label = rt.labelOf(c.id);
            const what = describePost(c.u.post, &buf, label);
            const post = c.u.post;
            const meta = moonwake.confirm_meta.Meta.of(moonwake.confirm_meta.whatOf(post.kind), label, post.text.slice());
            rt.askConfirmMeta(.action, c.id, what, meta);
        },
        abi.Cmd.reject, abi.Cmd.action_done => {
            const reason: u32 = if (c.kind == abi.Cmd.reject) c.u.reject.reason else 0;
            const detail: u32 = if (c.kind == abi.Cmd.action_done) c.u.reject.detail else 0;
            if (reason != 0) {
                rt.bumpStats("actions_rejected", 1);
                if (reason == abi.RejectReason.stale) rt.bumpStats("actions_stale", 1);
            }
            rt.routeOutcome(c.id, reason, detail);
        },
        abi.Cmd.set_capture => rt.setCapture(c.u.capture.interval_ns),
        abi.Cmd.observe => rt.feedOne(.{ .kind = abi.Ev.obs_ack, .u = .{ .ack = .{ .obs_id = c.id } } }),
        abi.Cmd.gen_changed => {
            if (c.u.gen.reason == abi.GenReason.takeover or c.u.gen.reason == abi.GenReason.conflict) {
                const now = sync.now();
                const pr: moonwake.task_lifecycle.PauseReason = if (c.u.gen.reason == abi.GenReason.conflict) .conflict else .takeover;
                const msg = if (c.u.gen.reason == abi.GenReason.conflict) "Paused: conflicting human input on target window." else "You took over.";
                if (rt.agent.active() and rt.agent.phase != .paused) {
                    rt.ui_confirm_pending = 0;
                    rt.obs_waiting = false;
                    rt.cancelPreflight();
                    rt.agent.takeover(now);
                    _ = rt.tracker.pause(pr, msg);
                    rt.bumpStats("takeovers", 1);
                    rt.paused_gen = c.gen;
                    rt.takeover_active = true;
                    rt.setCapture(0);
                    rt.tap.armEscapeOnly(); // paused: Escape still stops it, even with the bar hidden
                    rt.publishSnapshot();
                }
                if (rt.local.active) rt.finishLocalOutcome(.stopped, "Stopped: you took over.");
                if (rt.proc_active) {
                    const ptid = rt.proc_task_id;
                    rt.proc_active = false;
                    rt.emit(.local_result, 1, "Stopped: you took over.");
                    _ = rt.finishTracked(ptid, .stopped, "Stopped: you took over.");
                }
                rt.emit(.takeover, 0, msg);
            }
        },
        abi.Cmd.ax_resync => rt.requestAx(),
        else => {},
    }
}

pub fn cursorState(rt: *const Runtime) abi.CursorState {
    var cs: abi.CursorState = .{};
    _ = moonwake.moonwake_cursor_state(rt.engine, &cs);
    return cs;
}

pub fn targetOf(rt: *Runtime, action_id: u64) u64 {
    // The engine keeps the target in its queue head; read it from there (the action is the head while posting).
    if (rt.engine.act_len > 0) {
        const a = &rt.engine.actions[rt.engine.act_head];
        if (a.p.action_id == action_id) return a.p.target;
    }
    return 0;
}

pub fn labelOf(rt: *Runtime, action_id: u64) []const u8 {
    const t = rt.targetOf(action_id);
    if (t == 0) return "";
    const el = rt.engine.store.get(t) orelse return "";
    return el.label[0..el.label_len];
}

pub fn routeOutcome(rt: *Runtime, id: u64, reason: u32, detail: u32) void {
    const now = sync.now();
    if (reason != 0) retireRejectedConfirm(rt, id);
    // function-tool actions
    for (rt.fn_actions[0..rt.n_fn_actions], 0..) |fa, k| {
        if (fa.action_id != id) continue;
        rt.fn_actions[k] = rt.fn_actions[rt.n_fn_actions - 1];
        rt.n_fn_actions -= 1;
        if (!rt.agent.active() or !rt.tracker.matchesTask(fa.task_id, fa.gen)) return;
        const verified = reason == 0 and detail != abi.EffectDetail.none;
        if (fa.what == 1 and fa.fn_index < rt.press_seqs.len) {
            const seq = &rt.press_seqs[fa.fn_index];
            const done = seq.record(fa.pos, verified, if (reason != 0) rejectName(reason) else null) or
                (reason != 0 and seq.abandon());
            if (!done) return rt.proposePress(fa.fn_index, fa.pos + 1);
            var b: [256]u8 = undefined;
            return rt.fnResult(now, fa.fn_index, seq.ok(), seq.summary(&b));
        }
        const txt: []const u8 = if (reason != 0) rejectName(reason) else if (detail == abi.EffectDetail.none) "unverified: dispatched, but no observable effect confirmed" else "done";
        rt.fnResult(now, fa.fn_index, verified, txt);
        return;
    }
    if (id >= rt.agent_ids_from) {
        if (rt.local.active and id == rt.local.action_id) {
            if (reason == abi.RejectReason.cancelled or reason == abi.RejectReason.takeover) {
                rt.finishLocalOutcome(.stopped, "Stopped.");
            } else if (reason == abi.RejectReason.timeout) {
                // Action-result timeout occurs post-dispatch (after post_input): the action may have executed.
                rt.local.unverified = true;
                rt.finishLocalOutcome(.unverified, "Unverified: action result timed out; it may have executed.");
            } else if (reason != 0) {
                var b: [128]u8 = undefined;
                // Classify for desk replay: a refusal by the human is never retried; a stale or busy engine did not run it.
                rt.local.declined = reason == abi.RejectReason.denied or reason == abi.RejectReason.conflict;
                rt.local.transient = reason == abi.RejectReason.stale or reason == abi.RejectReason.focus_changed or reason == abi.RejectReason.full;
                rt.finishLocalOutcome(.failed, std.fmt.bufPrint(&b, "Not executed: {s}.", .{rejectName(reason)}) catch "rejected");
            } else if (detail == abi.EffectDetail.none) {
                rt.local.unverified = true;
                rt.finishLocalOutcome(.unverified, "Unverified: dispatched but no observable effect within timeout.");
            } else {
                rt.finishLocalOutcome(.done, "Done.");
            }
        }
        return;
    }
    @import("runtime_guard.zig").onOutcome(rt, id, reason, detail);
    rt.agent.actionOutcome(now, id, reason, detail);
}

/// An engine rejection (expired, declined, cancelled or replaced action) retires the matching pending action
/// confirmation, so a late answer cannot report "Confirmed." for an action that no longer exists.
fn retireRejectedConfirm(rt: *Runtime, action_id: u64) void {
    var changed = rt.tracker.retireConfirm(action_id);
    if (rt.desk_confirm.confirm_id != 0 and rt.desk_confirm.action_id == action_id) {
        rt.setDeskConfirm(.{});
        changed = true;
    }
    if (!changed) return;
    if (rt.ui_confirm_pending == action_id) rt.ui_confirm_pending = 0;
    rt.publishSnapshot();
}

pub fn askConfirm(rt: *Runtime, kind: anytype, id: u64, text: []const u8) void {
    askConfirmFull(rt, kind, id, 0, text, .{});
}

/// As `askConfirm`, with the engine's structured description of the action, published in the same snapshot.
pub fn askConfirmMeta(rt: *Runtime, kind: anytype, id: u64, text: []const u8, meta: moonwake.confirm_meta.Meta) void {
    askConfirmFull(rt, kind, id, 0, text, meta);
}

pub fn askSafety(rt: *Runtime, proposal_id: u64) void {
    var w = json.Writer.init(&rt.confirm_text);
    w.raw("The model's provider flagged this step:\n");
    for (rt.agent.safetyChecks()) |*s| {
        w.raw("• ");
        w.raw(if (s.message_len > 0) s.messageSlice() else s.codeSlice());
        w.raw("\n");
    }
    w.raw("Allow AETHER Moonwake to continue?");
    askConfirmFull(rt, .safety, 0, proposal_id, w.slice(), .{});
}

pub fn retireSafetyConfirm(rt: *Runtime, proposal_id: u64) void {
    const prev_cid = rt.tracker.confirm_id;
    if (!rt.tracker.retireSafetyConfirm(proposal_id)) return;
    rt.publishSnapshot();
    rt.emitCorrelated(.status, 0, rt.tracker.task_id, prev_cid, rt.tracker.revision, rt.tracker.gen, 0, "Pending safety confirmation withdrawn.");
}

fn askConfirmFull(rt: *Runtime, kind: anytype, id: u64, proposal_id: u64, text: []const u8, meta: moonwake.confirm_meta.Meta) void {
    const ckind: moonwake.task_lifecycle.ConfirmKind = if (kind == .safety) .safety else .action;
    const is_desk_step = kind != .safety and rt.local.active and rt.local.desk_internal and rt.local.action_id == id;
    var tid: u64 = 0;
    var cid: u64 = 0;
    var gen: u32 = undefined;
    if (rt.tracker.isActive()) {
        gen = rt.tracker.gen;
        cid = if (ckind == .safety)
            rt.tracker.beginSafetyConfirm(proposal_id, gen, text) orelse {
                rt.agent.safetyAnswerFor(sync.now(), proposal_id, false);
                return;
            }
        else
            rt.tracker.beginConfirm(ckind, id, gen, text) orelse return;
        rt.tracker.confirm_meta = meta;
        tid = rt.tracker.task_id;
        rt.publishSnapshot();
        rt.emitCorrelated(.confirm_request, id, tid, cid, rt.tracker.revision, gen, 0, text);
    } else if (is_desk_step) {
        // Standalone desk step: published apart from the tracker so Runtime.confirm/odr_confirm can admit it.
        gen = rt.local.gen;
        cid = rt.tracker.reserveConfirmId();
        rt.setDeskConfirm(.{ .confirm_id = cid, .action_id = id, .gen = gen });
        rt.emitCorrelated(.confirm_request, id, 0, cid, rt.tracker.revision, gen, 0, text);
    } else {
        if (ckind == .safety) rt.agent.safetyAnswerFor(sync.now(), proposal_id, false);
        return;
    }
    const deny: Msg = if (kind == .safety)
        .{ .kind = .safety_answer, .task_id = tid, .confirm_id = cid, .op_id = proposal_id, .gen = gen, .flag = false }
    else
        .{ .kind = .confirm, .a = id, .task_id = tid, .confirm_id = cid, .gen = gen, .flag = false };
    switch (rt.opts.confirm) {
        .ui => rt.ui_confirm_pending = if (kind == .safety) 0 else id, // the attached UI answers with confirm()/safety
        // Automatic denials are applied here, on the decision thread, through the same correlated handler: they
        // never wait for space in the inbox this thread drains, so they cannot be lost.
        .deny => rt.handle(&deny),
        .dialog => {
            var j: ConfirmJob = .{ .kind = kind, .id = id, .task_id = tid, .confirm_id = cid, .proposal_id = proposal_id, .gen = gen };
            const n = @min(text.len, j.text.len);
            @memcpy(j.text[0..n], text[0..n]);
            j.len = @intCast(n);
            if (!rt.confirm_q.push(j)) rt.handle(&deny);
        },
    }
}

/// The app answers a safety-check prompt (confirm mode `ui`).
pub fn safetyAnswer(rt: *Runtime, approved: bool) void {
    _ = rt.safetyAnswerWithResult(0, 0, approved);
}

// ---------------------------------------------------------------------------------------- takeover

pub fn onTapInput(ctx: ?*anyopaque, ev: mac.TapEvent) void {
    const rt: *Runtime = @ptrCast(@alignCast(ctx.?));
    const emergency = (ev.flags & abi.UserInputFlag.emergency) != 0;
    // Escape on a paused task (reported only by an Escape-only tap) is an emergency Stop of that task.
    // The Stop is bound to the task this tap observed: if that task was replaced meanwhile, nothing is stopped.
    if (emergency) {
        const s = rt.snapshot();
        if (s.phase == .paused) {
            if (rt.stopIfOwner(s.task_id)) |t| _ = rt.inbox.pushControl(.{ .kind = .stop, .a = t.epoch, .gen = t.gen });
            return;
        }
    }
    var bumped = false;
    var bumped_gen: u32 = 0;
    // Without a bump the event names the published task; a bump captures its owner atomically with the bump
    // (runtime_owner.zig), so a delayed event can never interrupt a replacement.
    var owner = rt.snapshot().task_id;
    var owner_desk: u64 = 0;
    // Immediate atomic cancel on emergency kill-switch or in legacy (non-background-first) mode.
    // In background-first mode, non-emergency human input is evaluated by the engine's conflict detector
    // so unrelated human activity in another window never causes a false-positive takeover.
    if (emergency or !rt.opts.background_first) {
        const tc = rt.tapCancel();
        bumped_gen = tc.gen;
        owner = tc.task_id;
        owner_desk = tc.desk_req;
        bumped = true;
        rt.tap.disarmRunning(); // a delayed callback must not clear a newer Escape-only mode
    }
    if (!rt.inbox.pushControl(.{ .kind = .user_input, .tap_ev = ev, .flag = bumped, .gen = bumped_gen, .task_id = owner, .op_id = owner_desk }) and bumped) {
        _ = rt.takeover_target_gen.cmpxchgStrong(@as(u64, bumped_gen) + 1, 0, .acq_rel, .monotonic);
    }
}

pub fn onUserInput(rt: *Runtime, ev: mac.TapEvent, bumped: bool, bumped_gen: u32, owner: u64, owner_desk: u64) void {
    defer if (bumped) {
        _ = rt.takeover_target_gen.cmpxchgStrong(@as(u64, bumped_gen) + 1, 0, .acq_rel, .monotonic);
    };
    // A bumped event that arrives after its task was replaced is not fed: the replacement (which may already run
    // at the bumped generation) is not paused or stopped by input aimed at its predecessor.
    // A standalone desk step it interrupted is settled (and its prompt cleared) only if it is that same request.
    if (bumped and !rt.tracker.isActive() and owner == 0 and owner_desk != 0 and rt.local.active and
        rt.local.desk_internal and rt.local.desk_req == owner_desk) return rt.finishLocalOutcome(.stopped, "Stopped: you took over.");
    if (bumped and (!rt.tracker.isActive() or rt.tracker.task_id != owner)) return;
    const before_gen = moonwake.moonwake_current_gen(rt.engine);
    rt.feedOne(.{ .kind = abi.Ev.user_input, .u = .{ .input = .{
        .flags = ev.flags,
        .x = ev.x,
        .y = ev.y,
        .pid = ev.pid,
        .window_id = ev.window_id,
    } } });
    const after_gen = moonwake.moonwake_current_gen(rt.engine);
    // Only cancel preflight / pause if the engine's conflict detector actually triggered a takeover/conflict.
    if (!rt.opts.background_first or after_gen != before_gen or bumped) {
        rt.cancelPreflight();
        if (!rt.opts.background_first and rt.agent.active() and rt.agent.phase != .paused) {
            rt.agent.takeover(sync.now());
            _ = rt.tracker.pause(.takeover, "You took over.");
            rt.bumpStats("takeovers", 1);
            rt.paused_gen = moonwake.moonwake_current_gen(rt.engine);
            rt.takeover_active = true;
            rt.setCapture(0);
            rt.tap.armEscapeOnly();
            rt.publishSnapshot();
        }
        if (!rt.opts.background_first and rt.local.active) rt.finishLocalOutcome(.stopped, "Stopped: you took over.");
    }
}
pub fn rejectName(reason: u32) []const u8 {
    return switch (reason) {
        abi.RejectReason.cancelled => "cancelled",
        abi.RejectReason.takeover => "you took over",
        abi.RejectReason.stale => "the screen changed (stale)",
        abi.RejectReason.full => "queue full",
        abi.RejectReason.invalid => "invalid",
        abi.RejectReason.denied => "declined",
        abi.RejectReason.timeout => "timed out",
        abi.RejectReason.failed => "input failed",
        abi.RejectReason.secure => "secure field",
        abi.RejectReason.no_effect => "previous action had no effect",
        abi.RejectReason.focus_changed => "focus changed",
        abi.RejectReason.foreground_required => "foreground authorization required",
        abi.RejectReason.conflict => "conflicting human input on target window",
        abi.RejectReason.ax_contradiction => "accessibility contradiction",
        else => "rejected",
    };
}

fn describePost(p: abi.Post, buf: []u8, label: []const u8) []const u8 {
    const what: []const u8 = switch (p.kind) {
        abi.ActionKind.click => "click",
        abi.ActionKind.double_click => "double-click",
        abi.ActionKind.type_text => "type",
        abi.ActionKind.key => "press a key",
        abi.ActionKind.scroll => "scroll",
        abi.ActionKind.drag => "drag",
        abi.ActionKind.ax_press => "press",
        abi.ActionKind.set_value => "set text",
        else => "act",
    };
    if (label.len > 0) return std.fmt.bufPrint(buf, "AETHER Moonwake wants to {s} \"{s}\". This may be consequential (send, delete, purchase, credentials or settings).", .{ what, label }) catch what;
    if (p.text.len > 0) return std.fmt.bufPrint(buf, "AETHER Moonwake wants to {s}: \"{s}\"", .{ what, p.text.slice()[0..@min(p.text.len, 120)] }) catch what;
    return std.fmt.bufPrint(buf, "AETHER Moonwake wants to {s} at {d},{d}.", .{ what, p.x, p.y }) catch what;
}
