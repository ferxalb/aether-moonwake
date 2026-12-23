//! Agent task control: start, stop, takeover, provider events, outcomes, tick and accessors.
const std = @import("std");
const abi = @import("abi.zig");
const provider = @import("provider.zig");
const openai = @import("openai.zig");
const json = @import("json.zig");
const keys = @import("keys.zig");
const hub_agent = @import("agent.zig");

const context = hub_agent.context;
const Cmd = hub_agent.Cmd;
const final_cap = hub_agent.final_cap;
const cmd_cap = hub_agent.cmd_cap;
const Agent = hub_agent.Agent;
const resetTask = hub_agent.Agent.resetTask;
const setGoal = hub_agent.Agent.setGoal;
const sendRequest = hub_agent.Agent.sendRequest;
const abandonRequest = hub_agent.Agent.abandonRequest;
const dropExecution = hub_agent.Agent.dropExecution;
const onComputerCall = hub_agent.Agent.onComputerCall;
const onFunctionCall = hub_agent.Agent.onFunctionCall;
const onCompleted = hub_agent.Agent.onCompleted;
const onFailure = hub_agent.Agent.onFailure;
const executeBatch = hub_agent.Agent.executeBatch;
const maybeBatchDone = hub_agent.Agent.maybeBatchDone;
const reconcileUncertainOutcomes = hub_agent.Agent.reconcileUncertainOutcomes;
const noteRejection = hub_agent.Agent.noteRejection;
const noteNoEffect = hub_agent.Agent.noteNoEffect;
const addNote = hub_agent.Agent.addNote;
const finish = hub_agent.Agent.finish;
const push = hub_agent.Agent.push;
const pushNote = hub_agent.Agent.pushNote;

/// Starts a new task (any previous task and its conversation are dropped).
pub fn start(a: *Agent, now: u64, gen: u32, goal: []const u8) void {
    a.now = now;
    a.resetTask();
    a.head_len = 0;
    a.pending_call_len = 0;
    a.ctx.clear();
    a.remote = .{};
    a.cap_fault = false;
    a.gen = gen;
    a.setGoal(goal);
    _ = a.remember(.objective, .user, goal);
    a.phase = .observing;
    a.push(.capture);
}

/// Continues the same conversation with a new instruction (after `done` or `failed`), or corrects a running task.
pub fn instruct(a: *Agent, now: u64, gen: u32, text: []const u8) void {
    a.now = now;
    switch (a.phase) {
        .idle => {
            if (a.goal_len == 0) return a.start(now, gen, text);
            if (a.outcome == .failed) {
                // The provider chain may hold a half-finished turn: keep what is uncertain and rebuild from the local store.
                a.reconcileUncertainOutcomes("the previous attempt failed");
                a.dropRemote();
            }
            a.resetTask();
            a.gen = gen;
            _ = a.remember(.instruction, .user, text);
            a.phase = .observing;
            a.push(.capture);
        },
        .paused => {
            _ = a.remember(.correction, .user, text);
        },
        .requesting => {
            // If we already have a tentative response ID on a live WebSocket turn and a free steer hold slot, attempt mid-turn steering.
            if (a.tentative_len > 0 and a.resp_state == .none and !a.steer_active and a.ctx.canMarkSteered() and text.len <= a.steer_text.len) {
                const rev = a.remember(.correction, .user, text);
                if (rev == 0) {
                    a.abandonRequest();
                    a.dropExecution();
                    a.phase = .observing;
                    a.push(.capture);
                    return;
                }
                const n = @min(text.len, a.steer_text.len);
                @memcpy(a.steer_text[0..n], text[0..n]);
                a.steer_text_len = @intCast(n);
                provider.copyId(&a.steer_target, &a.steer_target_len, a.tentative[0..a.tentative_len]);
                a.steer_active = true;
                a.gen = gen;
                a.steer_rev = rev;
                a.push(.{ .steer = a.req_id });
                return;
            }
            a.abandonRequest();
            a.dropExecution();
            a.gen = gen;
            _ = a.remember(.correction, .user, text);
            a.phase = .observing;
            a.push(.capture);
        },
        else => {
            // Live correction: reconcile uncertain outcomes, abandon in-flight work, re-observe, and tell the model.
            a.reconcileUncertainOutcomes("interrupted by user correction");
            a.abandonRequest();
            a.dropExecution();
            a.gen = gen;
            _ = a.remember(.correction, .user, text);
            a.phase = .observing;
            a.push(.capture);
        },
    }
}

pub fn stop(a: *Agent, now: u64) void {
    a.now = now;
    if (a.phase == .idle) return;
    a.abandonRequest();
    a.dropExecution();
    a.finish(.stopped);
}

/// The human took over (untagged input or kill switch). Everything in flight is abandoned.
pub fn takeover(a: *Agent, now: u64) void {
    suspendTask(a, now, "interrupted by human takeover", "Paused: you took over. Say or type \"resume\" to continue.");
}

/// The user paused the task from the interface. Same state as a takeover, so `resumeTask` continues it.
pub fn pause(a: *Agent, now: u64) void {
    suspendTask(a, now, "interrupted by user pause", "Paused. Say or type \"resume\", or press play, to continue.");
}

fn suspendTask(a: *Agent, now: u64, reason: []const u8, note: []const u8) void {
    a.now = now;
    if (a.phase == .idle or a.phase == .paused) return;
    a.reconcileUncertainOutcomes(reason);
    a.abandonRequest();
    a.dropExecution();
    a.phase = .paused;
    a.deadline = std.math.maxInt(u64);
    a.pushNote(.warning, note);
}

pub fn resumeTask(a: *Agent, now: u64, gen: u32) void {
    a.now = now;
    if (a.phase != .paused) return;
    a.gen = gen;
    if (a.ws_disconnected_while_paused) {
        a.ws_disconnected_while_paused = false;
        a.dropRemote();
        a.addNote("", "The connection closed while paused; reconnecting with a fresh screenshot. Verify whether any earlier action already completed before repeating it.");
    } else {
        a.addNote("", "The user took over control for a moment and may have changed the screen. Re-plan from this screenshot.");
    }
    a.phase = .observing;
    a.push(.capture);
}

/// Notify the agent that a proposed action was actually posted to the host (so if interrupted before
/// completion, its outcome is recorded as uncertain rather than assumed unexecuted).
pub fn actionPosted(a: *Agent, action_id: u64) void {
    for (a.exec[0..a.n_exec]) |*e| {
        if (e.id == action_id) {
            e.posted = true;
            break;
        }
    }
}

/// Writes the `response.steer` JSON payload for a `steer` command.
pub fn writeSteer(a: *const Agent, w: *json.Writer) bool {
    if (a.steer_target_len == 0 or a.steer_text_len == 0) return false;
    openai.writeResponsesSteer(w, a.steer_target[0..a.steer_target_len], a.steer_text[0..a.steer_text_len]);
    return w.ok();
}

/// The settled screenshot is ready in the host; `seq` is the engine world sequence it reflects.
pub fn observed(a: *Agent, now: u64, seq: u64) void {
    a.now = now;
    if (a.phase != .observing) return;
    a.obs_seq = seq;
    a.ctx.observe(seq, now, a.gen);
    a.have_obs = true;
    a.sendRequest();
}

/// A provider event for request `req_id`. `s` holds the decoded payloads.
pub fn providerEvent(a: *Agent, now: u64, req_id: u32, ev: provider.Event, s: *const provider.Scratch) void {
    a.now = now;
    if (req_id != a.req_id) return; // abandoned request
    if (a.phase != .requesting and a.phase != .executing and a.phase != .awaiting_safety) return;
    if (a.resp_state != .none) return; // no late/duplicate provider events after a terminal event
    a.got_event = true;
    a.first_event_deadline = std.math.maxInt(u64);
    switch (ev) {
        .ignored, .transcript_delta, .transcript_done, .speech_started, .speech_stopped => {},
        .started => {
            const id = s.responseId();
            provider.copyId(&a.tentative, &a.tentative_len, id);
            // If a successor response starts after an incomplete_steered, clear active steer state.
            if (a.steer_active and a.steer_target_len > 0 and !std.mem.eql(u8, id, a.steer_target[0..a.steer_target_len])) {
                a.steer_active = false;
                a.steer_rev = 0;
                a.steer_text_len = 0;
                a.steer_target_len = 0;
            }
        },
        .text_delta => |t| a.pushNote(.assistant_delta, t),
        .message => |t| {
            const n = @min(t.len, final_cap - a.final_len);
            @memcpy(a.final[a.final_len .. a.final_len + n], t[0..n]);
            a.final_len += @intCast(n);
            _ = a.ctx.add(.assistant, .model, a.gen, 0, t) catch 0;
            a.pushNote(.assistant, t);
        },
        .computer_call => a.onComputerCall(&s.batch),
        .function_call => a.onFunctionCall(&s.call),
        .completed => |u| a.onCompleted(u, s),
        .incomplete_steered => |u| {
            if (a.tentative_len > 0 and s.response_id_len > 0 and !std.mem.eql(u8, s.responseId(), a.tentative[0..a.tentative_len])) return;
            a.ctx.rollback();
            a.final_len = 0;
            a.clearStaged();
            if (a.steer_rev != 0) a.ctx.markSteered(a.steer_rev);
            // Server interrupted the original response to apply our steer; keep reading for the automatic successor.
            a.usage_in += u.input_tokens;
            a.usage_out += u.output_tokens;
            a.usage_cached += u.cached_tokens;
            a.got_event = true;
            a.deadline = a.now +| a.cfg.request_timeout_ns;
            a.pushNote(.status, "Steering applied; receiving updated response.");
        },
        .steer_accepted => {
            if (a.steer_rev != 0) a.ctx.markSteered(a.steer_rev); // remote conversation holds this correction: later delta skips it
            a.pushNote(.status, "Correction queued on live connection.");
        },
        .steer_pending => {
            if (a.steer_rev != 0) a.ctx.markSteered(a.steer_rev);
            // Server needs pending tool outputs before applying steer; do not resend the steer text.
            a.steer_active = false;
            a.steer_rev = 0;
            a.steer_text_len = 0;
            a.pushNote(.status, "Steering queued; completing current tool turn.");
        },
        .steer_failed => {
            a.reconcileUncertainOutcomes("steering failed");
            if (a.steer_rev != 0) a.ctx.unmarkSteered(a.steer_rev);
            a.steer_rev = 0;
            a.steer_active = false;
            a.steer_target_len = 0;
            a.steer_text_len = 0;
            a.abandonRequest();
            a.dropExecution();
            a.phase = .observing;
            a.push(.capture);
        },
        .failed => {
            a.reconcileUncertainOutcomes("provider response failed");
            a.onFailure(&s.failure);
        },
    }
}

/// The transport failed for request `req_id` (connect, TLS, socket closed, HTTP status).
pub fn transportError(a: *Agent, now: u64, req_id: u32, retryable: bool, lost_state: bool, message: []const u8) void {
    a.now = now;
    // Connection drop during a prolonged pause must never fail the paused task: mark for clean reconnect on resume.
    if (a.phase == .paused) {
        a.ws_disconnected_while_paused = true;
        a.dropRemote();
        a.pushNote(.status, "Connection closed while paused; will reconnect on resume.");
        return;
    }
    if (req_id != a.req_id) return;
    a.reconcileUncertainOutcomes("connection lost before completion");
    var f: provider.Failure = .{ .retryable = retryable, .lost_state = lost_state };
    f.set(message);
    a.onFailure(&f);
}

/// Engine outcome for an action this agent proposed: MOONWAKE_CMD_ACTION_DONE (reason 0, detail = effect) or
/// MOONWAKE_CMD_REJECT (reason != 0).
pub fn actionOutcome(a: *Agent, now: u64, action_id: u64, reason: u32, detail: u32) void {
    a.now = now;
    a.resolveUncertain(action_id, reason, detail);
    if (a.phase != .executing) return;
    for (a.exec[0..a.n_exec]) |*e| {
        if (e.id != action_id or e.resolved) continue;
        e.resolved = true;
        if (reason != 0) {
            a.noteRejection(e.action, reason, e.rev);
        } else if (detail == abi.EffectDetail.none) {
            e.effect_none = true;
            a.noteNoEffect(e.action, e.rev);
        } else {
            _ = a.ctx.add(.tool_result, .verified, a.gen, e.rev, "took effect (engine-verified)") catch 0;
        }
        break;
    }
    a.maybeBatchDone();
}

pub fn functionResult(a: *Agent, now: u64, index: u8, ok: bool, text: []const u8) void {
    a.now = now;
    if (a.phase == .idle) return;
    if (index >= a.n_fn or !a.fn_dispatched[index] or a.fn_done[index]) return;
    a.fn_done[index] = true;
    const prefix = if (ok) "ok: " else "error: ";
    @memcpy(a.fn_out[index][0..prefix.len], prefix);
    const n = prefix.len + context.clipInto(a.fn_out[index][prefix.len..], text);
    a.fn_out_len[index] = @intCast(n);
    // Typed text may be a secret: the context keeps only the outcome of set_text.
    const secret = std.mem.eql(u8, a.fns[index].nameSlice(), "set_text");
    _ = a.ctx.add(.tool_result, .local, a.gen, a.fn_rev[index], if (secret) prefix[0 .. prefix.len - 2] else a.fn_out[index][0..n]) catch 0;
    if (a.phase == .executing) a.maybeBatchDone();
}

pub fn safetyAnswerFor(a: *Agent, now: u64, proposal_id: u64, approved: bool) void {
    a.now = now;
    if (a.phase != .awaiting_safety) return;
    if (proposal_id == 0 or proposal_id != a.safety_proposal_id) return;
    a.safety_proposal_id = 0;
    if (!approved) {
        a.pushNote(.warning, "You declined the provider safety check; the task was stopped.");
        a.clearDispatchedFns();
        a.abandonRequest();
        a.dropExecution();
        return a.finish(.stopped);
    }
    a.n_acked = a.batch.n_safety;
    @memcpy(a.acked[0..a.n_acked], a.batch.safety[0..a.n_acked]);
    a.phase = .executing;
    if (a.n_fn > 0) a.dispatchFunctions();
    a.executeBatch();
}

/// Timeouts and backoff. Returns the next deadline (absolute ns) the host should call `tick` at.
pub fn tick(a: *Agent, now: u64) u64 {
    a.now = now;
    switch (a.phase) {
        .backoff => if (now >= a.deadline) {
            a.phase = .observing;
            a.sendRequest();
        },
        .requesting, .executing => {
            if (!a.got_event and now >= a.first_event_deadline) {
                a.transportError(now, a.req_id, true, false, "no response from the provider (first-event timeout)");
            } else if (a.resp_state == .none and now >= a.deadline) {
                a.transportError(now, a.req_id, true, false, "provider response timed out");
            }
        },
        else => {},
    }
    return a.nextDeadline();
}

pub fn nextDeadline(a: *const Agent) u64 {
    return switch (a.phase) {
        .backoff => a.deadline,
        .requesting, .executing => if (a.resp_state != .none) std.math.maxInt(u64) else @min(a.deadline, a.first_event_deadline),
        else => std.math.maxInt(u64),
    };
}

pub fn nextCmd(a: *Agent) ?Cmd {
    if (a.cmd_len == 0) return null;
    const c = a.cmds[a.cmd_head];
    a.cmd_head = @intCast((a.cmd_head + 1) % cmd_cap);
    a.cmd_len -= 1;
    return c;
}

pub fn active(a: *const Agent) bool {
    return a.phase != .idle;
}

pub fn functionCall(a: *const Agent, index: u8) *const provider.FunctionCall {
    return &a.fns[index];
}

pub fn safetyChecks(a: *const Agent) []const provider.SafetyCheck {
    return a.batch.safety[0..a.batch.n_safety];
}

pub fn finalText(a: *const Agent) []const u8 {
    return a.final[0..a.final_len];
}

pub fn goalText(a: *const Agent) []const u8 {
    return a.goal[0..a.goal_len];
}

// -------------------------------------------------------------------------------------------- request
