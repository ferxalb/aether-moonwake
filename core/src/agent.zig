//! Computer-use agent loop (sans-I/O, no allocation).
//!
//! Drives one task: observe → ask the model → validate and execute its proposals through the engine gates →
//! verify → repeat until the model answers without a tool call. The host supplies events (observations, provider
//! events tagged with the request they belong to, engine outcomes, user input) and executes the commands drained
//! with `nextCmd`. Nothing here blocks, reads a clock or touches the OS.
//!
//! Design points:
//! - Streaming overlap: a computer call starts executing when its output item is complete, before the response ends.
//! - Model output is a proposal: every action becomes an engine `Propose` stamped with the generation and the
//!   observation sequence it was planned against, so the engine rejects stale, cancelled, unfocused or unconfirmed
//!   actions. Rejections are reported back to the model, which re-plans from a fresh screenshot (it never "adjusts").
//! - Cancellation is a request-id bump: events of an abandoned request are ignored on arrival, so a correction or a
//!   takeover never waits for the network.
//! - Bounded context: the server keeps conversation state while it can; when it loses it, the loop restarts the
//!   chain from the goal plus a bounded local summary (context.zig) and a fresh screenshot.
const std = @import("std");
const abi = @import("abi.zig");
const provider = @import("provider.zig");
const openai = @import("openai.zig");
const json = @import("json.zig");
const keys = @import("keys.zig");
const context = @import("context.zig");

pub const Phase = enum(u8) {
    idle,
    /// waiting for the host's settled screenshot (`observed`)
    observing,
    /// waiting to (re)send after a backoff
    backoff,
    /// request in flight
    requesting,
    /// proposals with the engine and/or local function tools running
    executing,
    /// waiting for the human to acknowledge provider safety checks
    awaiting_safety,
    /// human took over; waiting for `resumeTask`
    paused,
};

pub const Outcome = enum(u8) { none, done, failed, stopped };

pub const NoteKind = enum(u8) { status, assistant, assistant_delta, action, warning, usage };

pub const Note = struct {
    kind: NoteKind,
    text: []const u8,
};

pub const Cmd = union(enum) {
    /// Wait for the screen to settle, capture it, then call `observed(seq)`.
    capture,
    /// Build the request with `writeRequest` and send it; tag its events with this id.
    send: u32,
    /// Build a mid-turn `response.steer` payload with `writeSteer` and send it on the active WebSocket.
    steer: u32,
    /// The request with this id is abandoned; the host may stop reading it.
    abandon: u32,
    /// Feed this proposal to the engine (text borrows agent storage until the next agent call).
    propose: abi.Propose,
    /// Run local function tool `index` (see `functionCall`); report with `functionResult`.
    run_function: u8,
    /// Ask the human to acknowledge the pending provider safety checks (`safetyChecks`); answer with `safetyAnswer`.
    ask_safety,
    /// Human-readable progress (borrowed until the next agent call).
    note: Note,
    finished: Outcome,
};

pub const Config = struct {
    max_steps: u32 = 60,
    max_retries: u8 = 3,
    max_malformed: u8 = 3,
    /// No provider event at all for this long after sending: retry.
    first_event_timeout_ns: u64 = 20 * std.time.ns_per_s,
    /// Whole response.
    request_timeout_ns: u64 = 180 * std.time.ns_per_s,
    retry_base_ns: u64 = 500 * std.time.ns_per_ms,
};

const max_fn = 4;
const notes_cap = 2048;
const goal_cap = 2048;
const final_cap = 4096;
const cmd_cap = 48;

const Exec = struct {
    id: u64 = 0,
    /// index into batch.actions (0xFF = function tool)
    action: u8 = 0,
    /// true once the host actually posted the input (outcome uncertain if interrupted/disconnected)
    posted: bool = false,
    resolved: bool = false,
    effect_none: bool = false,
};

pub const Agent = struct {
    cfg: Config = .{},
    phase: Phase = .idle,
    outcome: Outcome = .none,
    gen: u32 = 0,
    now: u64 = 0,
    deadline: u64 = std.math.maxInt(u64),
    first_event_deadline: u64 = std.math.maxInt(u64),

    goal: [goal_cap]u8 = undefined,
    goal_len: u16 = 0,
    ctx: context.Context = .{},

    /// committed conversation head (a completed response)
    head: [provider.max_id]u8 = undefined,
    head_len: u8 = 0,
    /// response being received for the current request
    tentative: [provider.max_id]u8 = undefined,
    tentative_len: u8 = 0,
    /// the committed head's computer call that still needs an output
    pending_call: [provider.max_id]u8 = undefined,
    pending_call_len: u8 = 0,
    acked: [provider.max_safety]provider.SafetyCheck = undefined,
    n_acked: u8 = 0,

    req_id: u32 = 0,
    lane: u32 = 0,
    got_event: bool = false,
    completed: bool = false,
    retries: u8 = 0,
    malformed: u8 = 0,
    step: u32 = 0,

    obs_seq: u64 = 0,
    have_obs: bool = false,

    /// current batch (copied out of the provider scratch; proposal text borrows its arena)
    batch: provider.Batch = .{},
    have_batch: bool = false,
    batch_started: bool = false,
    exec: [provider.max_actions + max_fn]Exec = undefined,
    n_exec: u8 = 0,
    next_action_id: u64 = 1,
    wait_requested: bool = false,

    fns: [max_fn]provider.FunctionCall = undefined,
    fn_out: [max_fn][512]u8 = undefined,
    fn_out_len: [max_fn]u16 = @splat(0),
    fn_done: [max_fn]bool = @splat(false),
    n_fn: u8 = 0,

    notes: [notes_cap]u8 = undefined,
    notes_len: u16 = 0,
    final: [final_cap]u8 = undefined,
    final_len: u16 = 0,

    cmds: [cmd_cap]Cmd = undefined,
    cmd_head: u8 = 0,
    cmd_len: u8 = 0,
    note_buf: [512]u8 = undefined,

    usage_in: u64 = 0,
    usage_out: u64 = 0,
    usage_cached: u64 = 0,
    /// function calls of the response being received
    n_fn_next: u8 = 0,
    /// bytes of `notes` already written into the in-flight request (dropped once it completes)
    sent_notes: u16 = 0,
    /// the in-flight request carries `acked`
    sent_acked: bool = false,
    note_ring: [8][512]u8 = undefined,
    note_slot: u8 = 0,
    /// pending mid-turn steer payload (for WebSocket response.steer)
    steer_text: [512]u8 = undefined,
    steer_text_len: u16 = 0,
    steer_target: [provider.max_id]u8 = undefined,
    steer_target_len: u8 = 0,
    steer_active: bool = false,
    /// true if the WebSocket dropped while paused (reconnect cleanly on resume without failing)
    ws_disconnected_while_paused: bool = false,

    // -------------------------------------------------------------------------------------------- inputs

    /// Starts a new task (any previous task and its conversation are dropped).
    pub fn start(a: *Agent, now: u64, gen: u32, goal: []const u8) void {
        a.now = now;
        a.resetTask();
        a.head_len = 0;
        a.pending_call_len = 0;
        a.ctx.clear();
        a.gen = gen;
        a.setGoal(goal);
        a.ctx.setGoal(a.goal[0..a.goal_len]);
        a.ctx.push(now, gen, context.TurnRole.user_text, goal);
        a.phase = .observing;
        a.push(.capture);
    }

    /// Continues the same conversation with a new instruction (after `done`), or corrects a running task.
    pub fn instruct(a: *Agent, now: u64, gen: u32, text: []const u8) void {
        a.now = now;
        switch (a.phase) {
            .idle => {
                if (a.goal_len == 0) return a.start(now, gen, text);
                a.resetTask();
                a.gen = gen;
                a.addNote("New instruction from the user: ", text);
                a.ctx.push(now, gen, context.TurnRole.user_text, text);
                a.phase = .observing;
                a.push(.capture);
            },
            .paused => {
                a.addNote("User correction: ", text);
                a.ctx.push(now, gen, context.TurnRole.correction, text);
            },
            .requesting => {
                // If we already have a tentative response ID on a live WebSocket turn, attempt mid-turn steering.
                if (a.tentative_len > 0 and !a.completed and !a.steer_active) {
                    const n = @min(text.len, a.steer_text.len);
                    @memcpy(a.steer_text[0..n], text[0..n]);
                    a.steer_text_len = @intCast(n);
                    provider.copyId(&a.steer_target, &a.steer_target_len, a.tentative[0..a.tentative_len]);
                    a.steer_active = true;
                    a.gen = gen;
                    a.ctx.push(now, gen, context.TurnRole.correction, text);
                    a.push(.{ .steer = a.req_id });
                    return;
                }
                a.abandonRequest();
                a.dropExecution();
                a.gen = gen;
                a.addNote("User correction (takes priority over earlier instructions): ", text);
                a.ctx.push(now, gen, context.TurnRole.correction, text);
                a.phase = .observing;
                a.push(.capture);
            },
            else => {
                // Live correction: reconcile uncertain outcomes, abandon in-flight work, re-observe, and tell the model.
                a.reconcileUncertainOutcomes("interrupted by user correction");
                a.abandonRequest();
                a.dropExecution();
                a.gen = gen;
                a.addNote("User correction (takes priority over earlier instructions): ", text);
                a.ctx.push(now, gen, context.TurnRole.correction, text);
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
        a.now = now;
        if (a.phase == .idle or a.phase == .paused) return;
        a.reconcileUncertainOutcomes("interrupted by human takeover");
        a.abandonRequest();
        a.dropExecution();
        a.phase = .paused;
        a.deadline = std.math.maxInt(u64);
        a.pushNote(.warning, "Paused: you took over. Say or type \"resume\" to continue.");
    }

    pub fn resumeTask(a: *Agent, now: u64, gen: u32) void {
        a.now = now;
        if (a.phase != .paused) return;
        a.gen = gen;
        if (a.ws_disconnected_while_paused) {
            a.ws_disconnected_while_paused = false;
            a.head_len = 0;
            a.pending_call_len = 0;
            a.n_fn = 0;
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
        a.have_obs = true;
        a.sendRequest();
    }

    /// A provider event for request `req_id`. `s` holds the decoded payloads.
    pub fn providerEvent(a: *Agent, now: u64, req_id: u32, ev: provider.Event, s: *const provider.Scratch) void {
        a.now = now;
        if (req_id != a.req_id) return; // abandoned request
        if (a.phase != .requesting and a.phase != .executing and a.phase != .awaiting_safety) return;
        a.got_event = true;
        a.first_event_deadline = std.math.maxInt(u64);
        switch (ev) {
            .ignored, .transcript_delta, .transcript_done, .speech_started, .speech_stopped => {},
            .started => {
                const id = s.responseId();
                provider.copyId(&a.tentative, &a.tentative_len, id);
                // If a successor response starts after an incomplete_steered, clear steer_active.
                if (a.steer_active and a.steer_target_len > 0 and !std.mem.eql(u8, id, a.steer_target[0..a.steer_target_len])) {
                    a.steer_active = false;
                    a.steer_text_len = 0;
                    a.steer_target_len = 0;
                }
            },
            .text_delta => |t| a.pushNote(.assistant_delta, t),
            .message => |t| {
                const n = @min(t.len, final_cap - a.final_len);
                @memcpy(a.final[a.final_len .. a.final_len + n], t[0..n]);
                a.final_len += @intCast(n);
                a.ctx.push(now, a.gen, context.TurnRole.assistant_text, t);
                a.pushNote(.assistant, t);
            },
            .computer_call => a.onComputerCall(&s.batch),
            .function_call => a.onFunctionCall(&s.call),
            .completed => |u| a.onCompleted(u, s),
            .incomplete_steered => |u| {
                // Server interrupted the original response to apply our steer; keep reading for the automatic successor.
                a.usage_in += u.input_tokens;
                a.usage_out += u.output_tokens;
                a.usage_cached += u.cached_tokens;
                a.got_event = true;
                a.deadline = a.now +| a.cfg.request_timeout_ns;
                a.pushNote(.status, "Steering applied; receiving updated response.");
            },
            .steer_accepted => a.pushNote(.status, "Correction queued on live connection."),
            .steer_pending => {
                // Server needs pending tool outputs before applying steer; do not resend the steer text.
                a.steer_active = false;
                a.steer_text_len = 0;
                a.pushNote(.status, "Steering queued; completing current tool turn.");
            },
            .steer_failed => {
                // Mid-turn steer was rejected (e.g. model/transport doesn't support it): fall back cleanly to
                // abandon + fresh response.create carrying the user's correction.
                const txt = a.steer_text[0..a.steer_text_len];
                a.steer_active = false;
                a.steer_target_len = 0;
                a.abandonRequest();
                a.dropExecution();
                if (txt.len > 0) a.addNote("User correction (takes priority over earlier instructions): ", txt);
                a.steer_text_len = 0;
                a.phase = .observing;
                a.push(.capture);
            },
            .failed => a.onFailure(&s.failure),
        }
    }

    /// The transport failed for request `req_id` (connect, TLS, socket closed, HTTP status).
    pub fn transportError(a: *Agent, now: u64, req_id: u32, retryable: bool, lost_state: bool, message: []const u8) void {
        a.now = now;
        // Connection drop during a prolonged pause must never fail the paused task: mark for clean reconnect on resume.
        if (a.phase == .paused) {
            a.ws_disconnected_while_paused = true;
            a.head_len = 0;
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
        if (a.phase != .executing) return;
        for (a.exec[0..a.n_exec]) |*e| {
            if (e.id != action_id or e.resolved) continue;
            e.resolved = true;
            if (reason != 0) {
                a.noteRejection(e.action, reason);
            } else if (detail == abi.EffectDetail.none) {
                e.effect_none = true;
                a.noteNoEffect(e.action);
            }
            break;
        }
        a.maybeBatchDone();
    }

    pub fn functionResult(a: *Agent, now: u64, index: u8, ok: bool, text: []const u8) void {
        a.now = now;
        if (index >= a.n_fn or a.fn_done[index]) return;
        a.fn_done[index] = true;
        var tmp: [512]u8 = undefined;
        const out = std.fmt.bufPrint(&tmp, "{s}{s}", .{ if (ok) "ok: " else "error: ", text }) catch text;
        const n = @min(out.len, a.fn_out[index].len);
        @memcpy(a.fn_out[index][0..n], out[0..n]);
        a.fn_out_len[index] = @intCast(n);
        a.ctx.push(now, a.gen, context.TurnRole.tool_result, out[0..n]);
        if (a.phase == .executing) a.maybeBatchDone();
    }

    pub fn safetyAnswer(a: *Agent, now: u64, approved: bool) void {
        a.now = now;
        if (a.phase != .awaiting_safety) return;
        if (!approved) {
            a.pushNote(.warning, "You declined the provider safety check; the task was stopped.");
            a.abandonRequest();
            a.dropExecution();
            return a.finish(.stopped);
        }
        a.n_acked = a.batch.n_safety;
        @memcpy(a.acked[0..a.n_acked], a.batch.safety[0..a.n_acked]);
        a.phase = .executing;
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
                } else if (!a.completed and now >= a.deadline) {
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
            .requesting, .executing => if (a.completed) std.math.maxInt(u64) else @min(a.deadline, a.first_event_deadline),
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

    pub const RequestOptions = struct {
        transport: openai.Transport,
        model: []const u8,
        instructions: []const u8,
        reasoning_effort: ?[]const u8 = "low",
        detail_original: bool = true,
        local_tools: bool = true,
        screenshot: openai.ImageRef,
        /// Per-turn context (e.g. the live desktop map). Sent as input, not instructions, so the cached prompt prefix
        /// (instructions and tools) stays identical across turns.
        context: []const u8 = "",
    };

    /// Writes the request for the current `send` command into `w`.
    pub fn writeRequest(a: *Agent, w: *json.Writer, o: RequestOptions) void {
        var inputs: [4 + max_fn]openai.Input = undefined;
        var n: usize = 0;
        var lane_buf: [16]u8 = undefined;
        const lane: ?[]const u8 = if (a.lane == 0) null else std.fmt.bufPrint(&lane_buf, "l{d}", .{a.lane % 30}) catch null;
        var intro: [goal_cap + 1600 + notes_cap + max_fn * (512 + 96)]u8 = undefined;
        // HTTP requests run with store=false, so the provider keeps no response to chain from: every HTTP turn is a
        // fresh, self-contained chain. WebSocket mode chains through the connection-local cache.
        const chained = a.head_len > 0 and o.transport == .websocket;
        if (!chained) {
            // Fresh chain (first turn, HTTP, or the provider lost the conversation): goal + bounded summary + screen.
            var iw = json.Writer.init(&intro);
            iw.raw("Task: ");
            iw.raw(a.goal[0..a.goal_len]);
            if (a.step > 1) { // step counts the request being written
                iw.raw("\n\nProgress so far (local summary; the earlier conversation is no longer available):\n");
                var sb: [1200]u8 = undefined;
                const sn = a.ctx.formatSummary(-1, 0, a.obs_seq, a.gen, &sb);
                iw.raw(sb[0..@min(sn, sb.len)]);
            }
            for (0..if (a.head_len > 0) a.n_fn else 0) |i| {
                iw.raw("\n\nResult of ");
                iw.raw(a.fns[i].nameSlice());
                iw.raw(": ");
                iw.raw(a.fn_out[i][0..a.fn_out_len[i]]);
            }
            if (a.head_len > 0 and a.n_acked > 0) {
                // No computer call to acknowledge on a fresh chain: tell the model what the user approved.
                iw.raw("\n\nThe user approved these safety checks for the next step:");
                for (a.acked[0..a.n_acked]) |*c| {
                    iw.raw(" ");
                    iw.raw(c.message[0..c.message_len]);
                }
            }
            if (a.step > 1) iw.raw("\n\nThe screenshot shows the screen now, after the steps above. If the task is done, reply with a short final answer instead of acting again.");
            if (a.notes_len > 0) {
                iw.raw("\n\n");
                iw.raw(a.notes[0..a.notes_len]);
            }
            inputs[n] = .{ .user_text = iw.slice() };
            n += 1;
            if (o.context.len > 0) {
                inputs[n] = .{ .user_text = o.context };
                n += 1;
            }
            inputs[n] = .{ .user_image = o.screenshot };
            n += 1;
        } else {
            const has_call = a.pending_call_len > 0;
            if (has_call) {
                inputs[n] = .{ .computer_output = .{ .call_id = a.pending_call[0..a.pending_call_len], .image = o.screenshot, .acknowledged = a.acked[0..a.n_acked] } };
                n += 1;
            }
            for (0..a.n_fn) |i| {
                inputs[n] = .{ .function_output = .{ .call_id = a.fns[i].callId(), .output = a.fn_out[i][0..a.fn_out_len[i]] } };
                n += 1;
            }
            if (a.notes_len > 0) {
                inputs[n] = .{ .user_text = a.notes[0..a.notes_len] };
                n += 1;
            }
            if (o.context.len > 0) {
                inputs[n] = .{ .user_text = o.context };
                n += 1;
            }
            if (!has_call) {
                // A chained request may carry a screenshot only inside a computer_call_output: the provider rejects
                // a user image with previous_response_id. Point the model at the screenshot action instead.
                inputs[n] = .{ .user_text = "No screenshot is attached to function results. Any desktop map in this turn is current; take a screenshot action if you need to see the screen." };
                n += 1;
            }
        }
        openai.writeResponsesCreate(w, .{
            .transport = o.transport,
            .model = o.model,
            .instructions = o.instructions,
            .previous_response_id = if (chained) a.head[0..a.head_len] else null,
            .stream_id = lane,
            .reasoning_effort = o.reasoning_effort,
            .detail_original = o.detail_original,
            .local_tools = o.local_tools,
            .inputs = inputs[0..n],
        });
    }

    /// Called by the host once the request for `send` has been handed to the transport.
    pub fn requestSent(a: *Agent, now: u64) void {
        a.now = now;
        // The notes of this turn now live in the request. They are dropped when it completes, not now, so a
        // retry of the same turn resends them.
        a.sent_notes = a.notes_len;
        a.sent_acked = a.n_acked > 0;
    }

    // -------------------------------------------------------------------------------------------- internals

    fn resetTask(a: *Agent) void {
        a.req_id +%= 1;
        a.phase = .idle;
        a.outcome = .none;
        a.deadline = std.math.maxInt(u64);
        a.first_event_deadline = std.math.maxInt(u64);
        a.retries = 0;
        a.malformed = 0;
        a.step = 0;
        a.have_batch = false;
        a.batch_started = false;
        a.n_exec = 0;
        a.n_fn = 0;
        a.notes_len = 0;
        a.sent_notes = 0;
        a.final_len = 0;
        a.n_acked = 0;
        a.have_obs = false;
        a.wait_requested = false;
        a.steer_active = false;
        a.steer_text_len = 0;
        a.steer_target_len = 0;
        a.ws_disconnected_while_paused = false;
    }

    fn setGoal(a: *Agent, goal: []const u8) void {
        const n = @min(goal.len, goal_cap);
        @memcpy(a.goal[0..n], goal[0..n]);
        a.goal_len = @intCast(n);
    }

    fn sendRequest(a: *Agent) void {
        if (a.step >= a.cfg.max_steps) {
            a.pushNote(.warning, "Stopped: step limit reached.");
            return a.finish(.failed);
        }
        a.step += 1;
        a.req_id +%= 1;
        a.got_event = false;
        a.completed = false;
        a.tentative_len = 0;
        a.have_batch = false;
        a.batch_started = false;
        a.n_exec = 0;
        a.n_fn_next = 0;
        a.wait_requested = false;
        a.phase = .requesting;
        a.first_event_deadline = a.now +| a.cfg.first_event_timeout_ns;
        a.deadline = a.now +| a.cfg.request_timeout_ns;
        a.push(.{ .send = a.req_id });
    }

    fn abandonRequest(a: *Agent) void {
        if (a.phase == .requesting or a.phase == .executing or a.phase == .awaiting_safety) {
            if (!a.completed) {
                a.push(.{ .abandon = a.req_id });
                a.lane +%= 1; // continue on a fresh lane so the abandoned response never blocks the next one
            }
        }
        a.req_id +%= 1;
        a.first_event_deadline = std.math.maxInt(u64);
        a.deadline = std.math.maxInt(u64);
        if (a.completed and a.have_batch) {
            // The response committed: its call still needs an output in the next request.
        }
    }

    fn dropExecution(a: *Agent) void {
        // Engine-side flushing is the generation bump the host performs; here only bookkeeping.
        a.n_exec = 0;
        a.have_batch = a.have_batch and a.completed;
    }

    fn onComputerCall(a: *Agent, b: *const provider.Batch) void {
        if (a.have_batch) {
            // Two computer calls in one response: execute the first, report the second as not executed.
            a.addNote("", "Only one computer call per turn is executed; the extra call was ignored.");
            return;
        }
        a.batch = b.*;
        a.have_batch = true;
        if (a.batch.n_invalid > 0) {
            var tmp: [160]u8 = undefined;
            a.addNote("", std.fmt.bufPrint(&tmp, "{d} action(s) in your last call were malformed or unsupported and were not executed.", .{a.batch.n_invalid}) catch "");
        }
        a.summarizeBatch();
        if (a.batch.n_safety > 0) {
            a.phase = .awaiting_safety;
            a.push(.ask_safety);
            return;
        }
        a.phase = .executing;
        a.executeBatch();
    }

    fn onFunctionCall(a: *Agent, f: *const provider.FunctionCall) void {
        if (a.n_fn_next == max_fn) {
            a.addNote("", "Too many function calls in one turn; extra calls were ignored.");
            return;
        }
        const i = a.n_fn_next;
        // The previous turn's outputs were already written into the sent request; reuse the slots.
        if (i == 0) a.n_fn = 0;
        a.fns[i] = f.*;
        a.fn_done[i] = false;
        a.fn_out_len[i] = 0;
        a.n_fn_next += 1;
        a.n_fn = a.n_fn_next;
        a.ctx.push(a.now, a.gen, context.TurnRole.tool_call, f.nameSlice());
        a.phase = .executing;
        a.push(.{ .run_function = i });
    }

    fn onCompleted(a: *Agent, u: provider.Usage, s: *const provider.Scratch) void {
        a.completed = true;
        a.usage_in += u.input_tokens;
        a.usage_out += u.output_tokens;
        a.usage_cached += u.cached_tokens;
        var tmp: [128]u8 = undefined;
        a.pushNote(.usage, std.fmt.bufPrint(&tmp, "tokens in={d} (cached {d}) out={d}", .{ u.input_tokens, u.cached_tokens, u.output_tokens }) catch "");
        // Commit the conversation head.
        const id = if (s.response_id_len > 0) s.responseId() else a.tentative[0..a.tentative_len];
        provider.copyId(&a.head, &a.head_len, id);
        if (a.n_fn_next == 0) a.n_fn = 0;
        if (a.sent_acked) a.n_acked = 0;
        a.sent_acked = false;
        // Drop the notes the completed request carried; keep notes added since (e.g. rejections during streaming).
        const keep = a.notes_len - @min(a.sent_notes, a.notes_len);
        std.mem.copyForwards(u8, a.notes[0..keep], a.notes[a.notes_len - keep .. a.notes_len]);
        a.notes_len = keep;
        if (keep > 0 and a.notes[0] == '\n') {
            std.mem.copyForwards(u8, a.notes[0 .. keep - 1], a.notes[1..keep]);
            a.notes_len -= 1;
        }
        a.sent_notes = 0;
        a.retries = 0;
        if (a.have_batch) {
            provider.copyId(&a.pending_call, &a.pending_call_len, a.batch.callId());
        } else {
            a.pending_call_len = 0;
        }
        if (!a.have_batch and a.n_fn == 0) {
            // A plain answer: the task is complete (or the model needs the user).
            return a.finish(.done);
        }
        if (a.have_batch and a.batch.n == 0) {
            a.malformed += 1;
            if (a.malformed > a.cfg.max_malformed) {
                a.pushNote(.warning, "Stopped: the model repeatedly produced malformed actions.");
                return a.finish(.failed);
            }
        }
        a.maybeBatchDone();
    }

    fn onFailure(a: *Agent, f: *const provider.Failure) void {
        a.pushNote(.warning, f.messageSlice());
        if (f.lost_state or (a.have_batch and a.batch_started)) {
            // The provider no longer has (or never committed) the conversation we were extending.
            a.head_len = 0;
            a.pending_call_len = 0;
            a.n_fn = 0;
            if (f.lost_state) a.addNote("", "(The conversation was restarted after the provider lost its state.)");
        }
        a.dropExecution();
        if (!(f.retryable or f.lost_state) or a.retries >= a.cfg.max_retries) {
            a.req_id +%= 1;
            return a.finish(.failed);
        }
        a.retries += 1;
        a.req_id +%= 1;
        a.lane +%= 1;
        a.phase = .backoff;
        const shift: u6 = @intCast(@min(a.retries - 1, 5));
        a.deadline = a.now +| (a.cfg.retry_base_ns << shift);
        a.first_event_deadline = std.math.maxInt(u64);
    }

    fn executeBatch(a: *Agent) void {
        a.batch_started = true;
        const b = &a.batch;
        var i: u8 = 0;
        while (i < b.n) : (i += 1) {
            const act = &b.actions[i];
            switch (act.kind) {
                .wait => {
                    a.wait_requested = true;
                    continue;
                },
                .screenshot => continue,
                else => {},
            }
            var p: abi.Propose = .{ .planned_at = a.obs_seq, .gen = a.gen, .x = act.x, .y = act.y };
            switch (act.kind) {
                .click, .double_click => {
                    p.kind = if (act.kind == .click) abi.ActionKind.click else abi.ActionKind.double_click;
                    p.arg = @intFromEnum(act.button) | (keys.parseMods(b.mods(act)) << 16);
                },
                .move => p.kind = abi.ActionKind.move,
                .scroll => {
                    p.kind = abi.ActionKind.scroll;
                    const sx: i16 = @intCast(std.math.clamp(act.scroll_x, -32000, 32000));
                    const sy: i16 = @intCast(std.math.clamp(act.scroll_y, -32000, 32000));
                    p.arg = (@as(u32, @as(u16, @bitCast(sx))) << 16) | @as(u16, @bitCast(sy));
                },
                .drag => {
                    p.kind = abi.ActionKind.drag;
                    const end = act.points[act.n_points - 1];
                    p.arg = (@as(u32, @intCast(std.math.clamp(end[0], 0, 0xFFFF))) << 16) | @as(u32, @intCast(std.math.clamp(end[1], 0, 0xFFFF)));
                },
                .keypress => {
                    const spec = b.text(act);
                    if (keys.parse(spec)) |ks| {
                        p.kind = abi.ActionKind.key;
                        p.arg = ks;
                    } else if (spec.len > 0 and spec.len <= 4 and std.mem.findScalar(u8, spec, '+') == null) {
                        p.kind = abi.ActionKind.type_text; // a literal character key the table does not name
                        p.text = .{ .ptr = spec.ptr, .len = @intCast(spec.len) };
                    } else {
                        var tmp: [160]u8 = undefined;
                        a.addNote("", std.fmt.bufPrint(&tmp, "Key combination \"{s}\" is not supported and was not pressed.", .{spec}) catch "");
                        continue;
                    }
                },
                .type_text => {
                    // The engine accepts at most max_text bytes per proposal: split on UTF-8 boundaries.
                    var t = b.text(act);
                    while (t.len > 0) {
                        var cut = @min(t.len, @as(usize, 256));
                        while (cut < t.len and cut > 0 and (t[cut] & 0xC0) == 0x80) cut -= 1;
                        var q = p;
                        q.kind = abi.ActionKind.type_text;
                        q.text = .{ .ptr = t.ptr, .len = @intCast(cut) };
                        a.proposeAction(q, i);
                        t = t[cut..];
                    }
                    continue;
                },
                .wait, .screenshot => unreachable,
            }
            a.proposeAction(p, i);
        }
        a.maybeBatchDone();
    }

    fn proposeAction(a: *Agent, p_in: abi.Propose, index: u8) void {
        if (a.n_exec == a.exec.len) return;
        var p = p_in;
        p.action_id = a.next_action_id;
        a.next_action_id += 1;
        a.exec[a.n_exec] = .{ .id = p.action_id, .action = index };
        a.n_exec += 1;
        a.push(.{ .propose = p });
    }

    fn maybeBatchDone(a: *Agent) void {
        if (a.phase != .executing) return;
        if (!a.completed) return;
        for (a.exec[0..a.n_exec]) |e| if (!e.resolved) return;
        for (a.fn_done[0..a.n_fn]) |d| if (!d) return;
        // Every proposal is resolved and the head is committed: observe the result and report it.
        a.n_exec = 0;
        a.phase = .observing;
        a.push(.capture);
    }

    fn reconcileUncertainOutcomes(a: *Agent, cause: []const u8) void {
        if (!a.have_batch) return;
        for (a.exec[0..a.n_exec]) |e| {
            if (e.posted and !e.resolved) {
                var tmp: [320]u8 = undefined;
                const s = std.fmt.bufPrint(
                    &tmp,
                    "Action {d} ({s}) was sent to the host before {s}; its outcome is uncertain. Inspect the fresh screenshot to verify whether it already took effect before repeating it.",
                    .{ e.action + 1, actionName(&a.batch, e.action), cause },
                ) catch continue;
                a.addNote("", s);
                a.ctx.push(a.now, a.gen, context.TurnRole.local_fact, s);
            }
        }
    }

    fn noteRejection(a: *Agent, index: u8, reason: u32) void {
        const why: []const u8 = switch (reason) {
            abi.RejectReason.stale => "the screen changed at the target after your screenshot (stale); re-plan from the new screenshot",
            abi.RejectReason.focus_changed => "the focused window changed after your screenshot",
            abi.RejectReason.denied => "the user declined it; do not retry it without asking",
            abi.RejectReason.timeout => "the confirmation timed out",
            abi.RejectReason.takeover => "the user took over",
            abi.RejectReason.cancelled => "it was cancelled",
            abi.RejectReason.no_effect => "an earlier action in the batch had no visible effect, so the rest was not run",
            abi.RejectReason.failed => "the system refused the input",
            abi.RejectReason.secure => "the target is a secure field",
            abi.RejectReason.invalid => "it was invalid at the current screen state",
            abi.RejectReason.foreground_required => "foreground/global input requires explicit user authorization; prefer background semantic/window actions or ask first",
            abi.RejectReason.conflict => "the user interacted with the same target window; wait and re-plan from a fresh observation",
            abi.RejectReason.ax_contradiction => "accessibility metadata contradicted live window/element state; re-observe before acting",
            else => "it was rejected",
        };
        var tmp: [320]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, "Action {d} ({s}) was not executed: {s}.", .{ index + 1, actionName(&a.batch, index), why }) catch return;
        a.addNote("", s);
        a.pushNote(.warning, s);
    }

    fn noteNoEffect(a: *Agent, index: u8) void {
        var tmp: [200]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, "Action {d} ({s}) produced no visible change.", .{ index + 1, actionName(&a.batch, index) }) catch return;
        a.addNote("", s);
    }

    fn summarizeBatch(a: *Agent) void {
        var tmp: [context.max_turn_text]u8 = undefined;
        var w = json.Writer.init(&tmp);
        for (0..a.batch.n) |i| {
            if (i > 0) w.raw("; ");
            w.raw(actionName(&a.batch, @intCast(i)));
            const act = &a.batch.actions[i];
            switch (act.kind) {
                .click, .double_click, .move, .scroll, .drag => w.print("@{d},{d}", .{ act.x, act.y }),
                .type_text => {
                    w.raw(" \"");
                    const t = a.batch.text(act);
                    w.raw(t[0..@min(t.len, 40)]);
                    w.raw("\"");
                },
                .keypress => {
                    w.raw(" ");
                    w.raw(a.batch.text(act));
                },
                else => {},
            }
        }
        if (a.batch.n == 0) w.print("{d} invalid action(s), none executed", .{a.batch.n_invalid});
        const s = tmp[0..@min(w.len, tmp.len)];
        a.ctx.push(a.now, a.gen, context.TurnRole.tool_call, s);
        a.pushNote(.action, s);
    }

    fn addNote(a: *Agent, prefix: []const u8, text: []const u8) void {
        const need = prefix.len + text.len + 1;
        if (a.notes_len + need > notes_cap) return; // bounded: later notes are dropped, earlier ones matter more
        const base = a.notes_len;
        if (base > 0) {
            a.notes[base] = '\n';
            a.notes_len += 1;
        }
        @memcpy(a.notes[a.notes_len .. a.notes_len + prefix.len], prefix);
        a.notes_len += @intCast(prefix.len);
        @memcpy(a.notes[a.notes_len .. a.notes_len + text.len], text);
        a.notes_len += @intCast(text.len);
    }

    fn finish(a: *Agent, o: Outcome) void {
        a.phase = .idle;
        a.outcome = o;
        a.deadline = std.math.maxInt(u64);
        a.first_event_deadline = std.math.maxInt(u64);
        a.n_exec = 0;
        a.push(.{ .finished = o });
    }

    fn push(a: *Agent, c: Cmd) void {
        if (a.cmd_len == cmd_cap) {
            // Bounded: drop the oldest note first; commands that change state are never dropped silently.
            var i: u8 = 0;
            while (i < a.cmd_len) : (i += 1) {
                const idx = (a.cmd_head + i) % cmd_cap;
                if (a.cmds[idx] == .note) {
                    var j = i;
                    while (j + 1 < a.cmd_len) : (j += 1) a.cmds[(a.cmd_head + j) % cmd_cap] = a.cmds[(a.cmd_head + j + 1) % cmd_cap];
                    a.cmd_len -= 1;
                    break;
                }
            } else return; // full of state commands: impossible by construction (bounded per step)
        }
        a.cmds[(a.cmd_head + a.cmd_len) % cmd_cap] = c;
        a.cmd_len += 1;
    }

    fn pushNote(a: *Agent, kind: NoteKind, text: []const u8) void {
        // Notes borrow agent storage: copy into a rotating slot so a queued note is not overwritten by the next.
        a.push(.{ .note = .{ .kind = kind, .text = a.stashNote(text) } });
    }

    fn stashNote(a: *Agent, text: []const u8) []const u8 {
        const slot = &a.note_ring[a.note_slot];
        a.note_slot = (a.note_slot + 1) % 8;
        const n = @min(text.len, slot.len);
        @memcpy(slot[0..n], text[0..n]);
        return slot[0..n];
    }
};

fn actionName(b: *const provider.Batch, index: u8) []const u8 {
    if (index >= b.n) return "function";
    return switch (b.actions[index].kind) {
        .click => switch (b.actions[index].button) {
            .right => "right-click",
            else => "click",
        },
        .double_click => "double-click",
        .scroll => "scroll",
        .type_text => "type",
        .keypress => "keypress",
        .move => "move",
        .drag => "drag",
        .wait => "wait",
        .screenshot => "screenshot",
    };
}

// ------------------------------------------------------------------------------------------------ tests

const testing = std.testing;

fn drain(a: *Agent, out: []Cmd) usize {
    var n: usize = 0;
    while (a.nextCmd()) |c| {
        if (n < out.len) out[n] = c;
        n += 1;
    }
    return n;
}

fn expectCmd(a: *Agent, comptime tag: std.meta.Tag(Cmd)) !Cmd {
    while (a.nextCmd()) |c| {
        if (c == tag) return c;
        if (c == .note) continue;
        std.debug.print("unexpected cmd {s}\n", .{@tagName(c)});
        return error.UnexpectedCmd;
    }
    return error.MissingCmd;
}

test "agent: full turn with streaming overlap, rejection feedback and completion" {
    var a: Agent = .{};
    var s: provider.Scratch = .{};
    a.start(0, 1, "Click Increment twice");
    _ = try expectCmd(&a, .capture);
    a.observed(10, 5);
    const send = try expectCmd(&a, .send);
    const rid = send.send;

    var buf: [8192]u8 = undefined;
    var w = json.Writer.init(&buf);
    a.writeRequest(&w, .{ .transport = .websocket, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/jpeg", .bytes = "J" } });
    try testing.expect(w.ok());
    try testing.expect(json.get(w.slice(), "previous_response_id") == null); // fresh chain
    a.requestSent(11);

    _ = openai.decodeResponsesEvent("{\"type\":\"response.created\",\"response\":{\"id\":\"resp_1\"}}", &s);
    a.providerEvent(12, rid, .started, &s);
    const item = "{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"computer_call\",\"call_id\":\"call_1\",\"actions\":[{\"type\":\"click\",\"x\":10,\"y\":20},{\"type\":\"click\",\"x\":10,\"y\":20}]}}";
    try testing.expect(openai.decodeResponsesEvent(item, &s) == .computer_call);
    a.providerEvent(13, rid, .computer_call, &s);
    // Execution starts before response.completed (streaming overlap).
    const p1 = (try expectCmd(&a, .propose)).propose;
    const p2 = (try expectCmd(&a, .propose)).propose;
    try testing.expectEqual(@as(u64, 5), p1.planned_at);
    try testing.expectEqual(@as(u32, 1), p1.gen);
    try testing.expectEqual(abi.ActionKind.click, p2.kind);
    a.actionOutcome(14, p1.action_id, 0, abi.EffectDetail.seen);
    a.actionOutcome(15, p2.action_id, abi.RejectReason.stale, 0);
    try testing.expect(a.nextCmd() == null or true);
    _ = drain(&a, &.{});
    // Not observed yet: the response has not completed.
    try testing.expectEqual(Phase.executing, a.phase);
    const done = openai.decodeResponsesEvent("{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_1\",\"usage\":{\"input_tokens\":10,\"output_tokens\":2}}}", &s);
    a.providerEvent(16, rid, done, &s);
    _ = try expectCmd(&a, .capture);
    a.observed(20, 9);
    const send2 = try expectCmd(&a, .send);
    // HTTP runs with store=false: the same turn is a self-contained chain (goal, local summary, fresh screen).
    w.reset();
    a.writeRequest(&w, .{ .transport = .http, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/jpeg", .bytes = "K" } });
    try testing.expect(json.get(w.slice(), "previous_response_id") == null);
    try testing.expect(std.mem.indexOf(u8, w.slice(), "Progress so far") != null);
    try testing.expect(std.mem.indexOf(u8, w.slice(), "computer_call_output") == null);
    w.reset();
    a.writeRequest(&w, .{ .transport = .websocket, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/jpeg", .bytes = "K" } });
    try testing.expectEqualStrings("resp_1", json.rawStr(w.slice(), "previous_response_id").?);
    var it = json.ArrayIter.init(json.get(w.slice(), "input").?);
    try testing.expect(json.eqlField(it.next().?, "type", "computer_call_output"));
    const note = it.next().?; // rejection feedback
    try testing.expect(json.eqlField(note, "role", "user"));
    try testing.expect(std.mem.find(u8, w.slice(), "stale") != null);
    a.requestSent(21);

    _ = openai.decodeResponsesEvent("{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"Done: clicked twice.\"}]}}", &s);
    a.providerEvent(22, send2.send, .{ .message = "Done: clicked twice." }, &s);
    a.providerEvent(23, send2.send, .{ .completed = .{} }, &s);
    var cmds: [16]Cmd = undefined;
    const n = drain(&a, &cmds);
    try testing.expect(cmds[n - 1] == .finished and cmds[n - 1].finished == .done);
    try testing.expectEqualStrings("Done: clicked twice.", a.finalText());
}

test "agent: correction abandons the in-flight request and stale events are ignored" {
    var a: Agent = .{};
    var s: provider.Scratch = .{};
    a.start(0, 1, "Open TextEdit");
    _ = try expectCmd(&a, .capture);
    a.observed(1, 1);
    const rid = (try expectCmd(&a, .send)).send;
    a.requestSent(2);
    a.instruct(3, 2, "actually open Notes");
    _ = try expectCmd(&a, .abandon);
    _ = try expectCmd(&a, .capture);
    // late event from the abandoned request
    _ = openai.decodeResponsesEvent("{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"computer_call\",\"call_id\":\"c\",\"actions\":[{\"type\":\"click\",\"x\":1,\"y\":1}]}}", &s);
    a.providerEvent(4, rid, .computer_call, &s);
    try testing.expect(a.nextCmd() == null);
    a.observed(5, 2);
    _ = try expectCmd(&a, .send);
    var buf: [4096]u8 = undefined;
    var w = json.Writer.init(&buf);
    a.writeRequest(&w, .{ .transport = .websocket, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/png", .bytes = "P" } });
    try testing.expect(std.mem.find(u8, w.slice(), "actually open Notes") != null);
    try testing.expect(json.get(w.slice(), "stream_id") != null); // fresh lane after abandoning
}

test "agent: takeover pauses, resume re-observes; lost state restarts the chain; retries are bounded" {
    var a: Agent = .{ .cfg = .{ .max_retries = 2 } };
    var s: provider.Scratch = .{};
    a.start(0, 1, "goal");
    _ = try expectCmd(&a, .capture);
    a.observed(1, 1);
    var rid = (try expectCmd(&a, .send)).send;
    a.requestSent(1);
    a.takeover(2);
    try testing.expectEqual(Phase.paused, a.phase);
    _ = drain(&a, &.{});
    a.resumeTask(3, 2);
    _ = try expectCmd(&a, .capture);
    a.observed(4, 3);
    rid = (try expectCmd(&a, .send)).send;
    a.requestSent(4);
    _ = openai.decodeResponsesEvent("{\"type\":\"error\",\"error\":{\"type\":\"server_error\",\"message\":\"boom\"}}", &s);
    a.providerEvent(5, rid, .failed, &s);
    try testing.expectEqual(Phase.backoff, a.phase);
    _ = a.tick(a.deadline);
    rid = (try expectCmd(&a, .send)).send;
    a.transportError(6, rid, true, false, "reset");
    _ = a.tick(a.deadline);
    rid = (try expectCmd(&a, .send)).send;
    a.transportError(7, rid, true, false, "reset");
    var cmds: [8]Cmd = undefined;
    const n = drain(&a, &cmds);
    try testing.expect(cmds[n - 1] == .finished and cmds[n - 1].finished == .failed);
}

test "agent: safety checks require acknowledgement and are echoed" {
    var a: Agent = .{};
    var s: provider.Scratch = .{};
    a.start(0, 1, "goal");
    _ = try expectCmd(&a, .capture);
    a.observed(1, 1);
    const rid = (try expectCmd(&a, .send)).send;
    a.requestSent(1);
    _ = openai.decodeResponsesEvent("{\"type\":\"response.created\",\"response\":{\"id\":\"r1\"}}", &s);
    a.providerEvent(1, rid, .started, &s);
    _ = openai.decodeResponsesEvent("{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"computer_call\",\"call_id\":\"c\",\"actions\":[{\"type\":\"click\",\"x\":1,\"y\":1}],\"pending_safety_checks\":[{\"id\":\"sc\",\"code\":\"irrelevant_domain\",\"message\":\"m\"}]}}", &s);
    a.providerEvent(2, rid, .computer_call, &s);
    _ = try expectCmd(&a, .ask_safety);
    try testing.expect(a.nextCmd() == null); // nothing executes before the human answers
    a.safetyAnswer(3, true);
    const p = (try expectCmd(&a, .propose)).propose;
    a.actionOutcome(4, p.action_id, 0, abi.EffectDetail.seen);
    a.providerEvent(5, rid, .{ .completed = .{} }, &s);
    _ = try expectCmd(&a, .capture);
    a.observed(6, 2);
    _ = try expectCmd(&a, .send);
    var buf: [4096]u8 = undefined;
    var w = json.Writer.init(&buf);
    a.writeRequest(&w, .{ .transport = .http, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/png", .bytes = "P" } });
    try testing.expect(std.mem.find(u8, w.slice(), "approved these safety checks") != null);
    w.reset();
    a.writeRequest(&w, .{ .transport = .websocket, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/png", .bytes = "P" } });
    try testing.expect(std.mem.find(u8, w.slice(), "acknowledged_safety_checks") != null);
}

test "agent: function tools run locally and their outputs are returned" {
    var a: Agent = .{};
    var s: provider.Scratch = .{};
    a.start(0, 1, "open textedit");
    _ = try expectCmd(&a, .capture);
    a.observed(1, 1);
    const rid = (try expectCmd(&a, .send)).send;
    a.requestSent(1);
    _ = openai.decodeResponsesEvent("{\"type\":\"response.created\",\"response\":{\"id\":\"r1\"}}", &s);
    a.providerEvent(1, rid, .started, &s);
    _ = openai.decodeResponsesEvent("{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"function_call\",\"call_id\":\"f1\",\"name\":\"open_app\",\"arguments\":\"{\\\"name\\\":\\\"TextEdit\\\"}\"}}", &s);
    a.providerEvent(2, rid, .function_call, &s);
    const rf = (try expectCmd(&a, .run_function)).run_function;
    try testing.expectEqualStrings("open_app", a.functionCall(rf).nameSlice());
    a.providerEvent(3, rid, .{ .completed = .{} }, &s);
    try testing.expect(a.nextCmd().? == .note); // usage
    a.functionResult(4, rf, true, "TextEdit is frontmost");
    _ = try expectCmd(&a, .capture);
    a.observed(5, 2);
    _ = try expectCmd(&a, .send);
    var buf: [4096]u8 = undefined;
    var w = json.Writer.init(&buf);
    a.writeRequest(&w, .{ .transport = .websocket, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/png", .bytes = "P" } });
    try testing.expect(std.mem.find(u8, w.slice(), "function_call_output") != null);
    try testing.expect(std.mem.find(u8, w.slice(), "input_image") == null); // chained: no user image
    try testing.expect(std.mem.find(u8, w.slice(), "take a screenshot action") != null);
}

test "agent: mid-turn response.steer succeeds and handles incomplete_steered" {
    var a: Agent = .{};
    var s: provider.Scratch = .{};
    a.start(0, 1, "Draft plan");
    _ = try expectCmd(&a, .capture);
    a.observed(1, 1);
    const rid = (try expectCmd(&a, .send)).send;
    a.requestSent(1);
    _ = openai.decodeResponsesEvent("{\"type\":\"response.created\",\"response\":{\"id\":\"resp_1\"}}", &s);
    a.providerEvent(2, rid, .started, &s);

    // User sends mid-turn correction while response is streaming -> emits .steer
    a.instruct(3, 2, "Keep it under 1 page");
    const st = (try expectCmd(&a, .steer)).steer;
    try testing.expectEqual(rid, st);
    var buf: [512]u8 = undefined;
    var w = json.Writer.init(&buf);
    try testing.expect(a.writeSteer(&w));
    try testing.expect(json.eqlField(w.slice(), "type", "response.steer"));
    try testing.expectEqualStrings("resp_1", json.rawStr(w.slice(), "previous_response_id").?);

    // Server accepts steer, ends resp_1 with incomplete(reason=steered), starts resp_2, completes
    try testing.expect(openai.decodeResponsesEvent("{\"type\":\"response.steer.accepted\",\"steer\":{\"id\":\"steer_1\",\"previous_response_id\":\"resp_1\"}}", &s) == .steer_accepted);
    a.providerEvent(4, rid, .steer_accepted, &s);
    const inc = openai.decodeResponsesEvent("{\"type\":\"response.incomplete\",\"response\":{\"id\":\"resp_1\",\"incomplete_details\":{\"reason\":\"steered\"}}}", &s);
    try testing.expect(inc == .incomplete_steered);
    a.providerEvent(5, rid, inc, &s);
    _ = openai.decodeResponsesEvent("{\"type\":\"response.created\",\"response\":{\"id\":\"resp_2\"}}", &s);
    a.providerEvent(6, rid, .started, &s);
    _ = openai.decodeResponsesEvent("{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"Short plan.\"}]}}", &s);
    a.providerEvent(7, rid, .{ .message = "Short plan." }, &s);
    a.providerEvent(8, rid, .{ .completed = .{} }, &s);
    var cmds: [8]Cmd = undefined;
    const n = drain(&a, &cmds);
    try testing.expect(n > 0 and cmds[n - 1] == .finished and cmds[n - 1].finished == .done);
    try testing.expectEqualStrings("Short plan.", a.finalText());
}

test "agent: prolonged pause disconnect stays paused and reconciles uncertain posted action" {
    var a: Agent = .{};
    var s: provider.Scratch = .{};
    a.start(0, 1, "Submit form");
    _ = try expectCmd(&a, .capture);
    a.observed(1, 1);
    const rid = (try expectCmd(&a, .send)).send;
    a.requestSent(1);
    _ = openai.decodeResponsesEvent("{\"type\":\"response.created\",\"response\":{\"id\":\"resp_1\"}}", &s);
    a.providerEvent(2, rid, .started, &s);
    _ = openai.decodeResponsesEvent("{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"computer_call\",\"call_id\":\"c1\",\"actions\":[{\"type\":\"click\",\"x\":100,\"y\":200}]}}", &s);
    a.providerEvent(3, rid, .computer_call, &s);
    const prop = (try expectCmd(&a, .propose)).propose;
    // Host actually posted the click, then human took over before result arrived
    a.actionPosted(prop.action_id);
    a.takeover(4);
    try testing.expectEqual(Phase.paused, a.phase);
    _ = drain(&a, &.{});

    // WebSocket disconnects during prolonged pause -> must stay paused, NOT fail
    a.transportError(1000, rid, true, false, "connection lost (Closed)");
    try testing.expectEqual(Phase.paused, a.phase);
    try testing.expect(a.ws_disconnected_while_paused);
    _ = drain(&a, &.{});

    // Resume -> re-observes and includes uncertain-outcome reconciliation warning
    a.resumeTask(2000, 2);
    _ = try expectCmd(&a, .capture);
    a.observed(2001, 5);
    _ = try expectCmd(&a, .send);
    var buf: [4096]u8 = undefined;
    var w = json.Writer.init(&buf);
    a.writeRequest(&w, .{ .transport = .websocket, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/png", .bytes = "P" } });
    try testing.expect(std.mem.find(u8, w.slice(), "outcome is uncertain") != null);
    try testing.expect(std.mem.find(u8, w.slice(), "reconnecting with a fresh screenshot") != null);
}

test "agent: per-turn context goes in the input so the instructions stay a cacheable prefix" {
    var a: Agent = .{};
    a.start(0, 1, "press 7");
    _ = try expectCmd(&a, .capture);
    a.observed(1, 1);
    _ = try expectCmd(&a, .send);
    var buf: [4096]u8 = undefined;
    var w = json.Writer.init(&buf);
    a.writeRequest(&w, .{ .transport = .websocket, .model = "m", .instructions = "fixed", .context = "MAP button 7", .screenshot = .{ .mime = "image/png", .bytes = "P" } });
    try testing.expectEqualStrings("fixed", json.rawStr(w.slice(), "instructions").?);
    try testing.expect(std.mem.indexOf(u8, json.get(w.slice(), "input").?, "MAP button 7") != null);
}
