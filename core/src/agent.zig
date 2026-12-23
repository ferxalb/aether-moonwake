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
//!   chain from the goal plus a bounded local summary (session.zig) and a fresh screenshot.
const std = @import("std");
const abi = @import("abi.zig");
const provider = @import("provider.zig");
const openai = @import("openai.zig");
const json = @import("json.zig");
const keys = @import("keys.zig");
const agent_control = @import("agent_control.zig");
const agent_request = @import("agent_request.zig");
const agent_batch = @import("agent_batch.zig");
const agent_ctx = @import("agent_ctx.zig");
const budget = @import("ctx_budget.zig");
const agent_test = @import("agent_test.zig");
const drain = agent_test.drain;
const expectCmd = agent_test.expectCmd;
pub const context = @import("session.zig");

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
pub const RespState = enum(u8) { none, completed, incomplete, failed };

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
    /// Ask the human to acknowledge the pending provider safety checks (`safetyChecks`); answer with `safetyAnswerFor`.
    ask_safety: u64,
    /// Retire the pending host safety confirmation matching this proposal id (withdraw UI, reject late answers).
    retire_safety: u64,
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
    /// Model context limits used for admission and output reservation.
    limits: budget.Limits = .{},
    thresholds: budget.Thresholds = .{},
};

pub const max_fn = 4;
pub const notes_cap = 2048;
pub const goal_cap = 2048;
pub const final_cap = 4096;
pub const cmd_cap = 48;

/// Link from an action whose outcome was uncertain to its protected record (resolved only by verified evidence).
const Unc = struct { id: u64 = 0, rev: u32 = 0 };

const Exec = struct {
    id: u64 = 0,
    /// index into batch.actions (0xFF = function tool)
    action: u8 = 0,
    /// true once the host actually posted the input (outcome uncertain if interrupted/disconnected)
    posted: bool = false,
    resolved: bool = false,
    effect_none: bool = false,
    /// store revision of this action's call record
    rev: u32 = 0,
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
    /// Confirmed provider-side conversation size and the last admission plan (see agent_ctx.zig).
    remote: agent_ctx.Remote = .{},
    plan: agent_ctx.Plan = .{},
    calib: budget.Calib = .{},
    rotations: u32 = 0,
    /// Mandatory context could not be stored or sent: the task stops before the next dispatch.
    cap_fault: bool = false,
    /// the "window not configured" notice was shown for this task
    window_noted: bool = false,
    /// Store revision of each pending function call (its result pairs with it).
    fn_rev: [max_fn]u32 = @splat(0),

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
    resp_state: RespState = .none,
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
    staged_fns: [max_fn]provider.FunctionCall = undefined,
    fn_out: [max_fn][512]u8 = undefined,
    fn_out_len: [max_fn]u16 = @splat(0),
    fn_done: [max_fn]bool = @splat(false),
    fn_dispatched: [max_fn]bool = @splat(false),
    n_fn: u8 = 0,
    proposal_extra_batch: bool = false,
    proposal_extra_fn: bool = false,
    safety_proposal_id: u64 = 0,
    next_safety_id: u64 = 1,

    notes: [notes_cap]u8 = undefined,
    notes_len: u16 = 0,
    final: [final_cap]u8 = undefined,
    final_len: u16 = 0,
    /// status notes dropped because the note buffer was full (reported in the next request)
    notes_dropped: u16 = 0,

    cmds: [cmd_cap]Cmd = undefined,
    cmd_head: u8 = 0,
    cmd_len: u8 = 0,
    note_buf: [512]u8 = undefined,

    usage_in: u64 = 0,
    usage_out: u64 = 0,
    usage_cached: u64 = 0,
    /// function calls staged for the response being received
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
    /// store revision of the correction a mid-turn steer carries (skipped by the next delta once the steer is accepted)
    steer_rev: u32 = 0,
    /// uncertain effects awaiting engine evidence: action id and the revision of their protected record
    unc: [16]Unc = @splat(.{}),
    unc_next: u8 = 0,
    /// true if the WebSocket dropped while paused (reconnect cleanly on resume without failing)
    ws_disconnected_while_paused: bool = false,

    // -------------------------------------------------------------------------------------------- inputs

    // Members implemented in part files; call sites are unchanged.
    pub const start = agent_control.start;
    pub const instruct = agent_control.instruct;
    pub const stop = agent_control.stop;
    pub const takeover = agent_control.takeover;
    pub const pause = agent_control.pause;
    pub const resumeTask = agent_control.resumeTask;
    pub const actionPosted = agent_control.actionPosted;
    pub const writeSteer = agent_control.writeSteer;
    pub const observed = agent_control.observed;
    pub const providerEvent = agent_control.providerEvent;
    pub const transportError = agent_control.transportError;
    pub const actionOutcome = agent_control.actionOutcome;
    pub const functionResult = agent_control.functionResult;
    pub const safetyAnswerFor = agent_control.safetyAnswerFor;
    pub const tick = agent_control.tick;
    pub const nextDeadline = agent_control.nextDeadline;
    pub const nextCmd = agent_control.nextCmd;
    pub const active = agent_control.active;
    pub const functionCall = agent_control.functionCall;
    pub const safetyChecks = agent_control.safetyChecks;
    pub const finalText = agent_control.finalText;
    pub const goalText = agent_control.goalText;
    pub const RequestOptions = agent_request.RequestOptions;
    pub const writeRequest = agent_request.writeRequest;
    pub const requestSent = agent_request.requestSent;
    pub const resetTask = agent_request.resetTask;
    pub const setGoal = agent_request.setGoal;
    pub const sendRequest = agent_request.sendRequest;
    pub const abandonRequest = agent_request.abandonRequest;
    pub const dropExecution = agent_request.dropExecution;
    pub const clearStaged = agent_request.clearStaged;
    pub const retireSafety = agent_request.retireSafety;
    pub const hasPendingFn = agent_request.hasPendingFn;
    pub const onComputerCall = agent_request.onComputerCall;
    pub const onFunctionCall = agent_request.onFunctionCall;
    pub const onCompleted = agent_request.onCompleted;
    pub const onFailure = agent_request.onFailure;
    pub const commitProposals = agent_batch.commitProposals;
    pub const executeBatch = agent_batch.executeBatch;
    pub const dispatchFunctions = agent_batch.dispatchFunctions;
    pub const clearDispatchedFns = agent_batch.clearDispatchedFns;
    pub const proposeAction = agent_batch.proposeAction;
    pub const maybeBatchDone = agent_batch.maybeBatchDone;
    pub const reconcileUncertainOutcomes = agent_batch.reconcileUncertainOutcomes;
    pub const resolveUncertain = agent_batch.resolveUncertain;
    pub const noteRejection = agent_batch.noteRejection;
    pub const noteNoEffect = agent_batch.noteNoEffect;
    pub const summarizeBatch = agent_batch.summarizeBatch;
    pub const addNote = agent_batch.addNote;
    pub const finish = agent_batch.finish;
    pub const push = agent_batch.push;
    pub const pushNote = agent_batch.pushNote;
    pub const stashNote = agent_batch.stashNote;
    pub const Admit = agent_ctx.Admit;
    pub const Verdict = agent_ctx.Verdict;
    pub const admit = agent_ctx.admit;
    pub const remember = agent_ctx.remember;
    pub const dropRemote = agent_ctx.dropRemote;
    pub const recordCall = agent_ctx.recordCall;
    pub const reconcile = agent_ctx.reconcile;
    pub const verifySerialized = agent_ctx.verifySerialized;
};

pub fn actionName(b: *const provider.Batch, index: u8) []const u8 {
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

pub const testing = std.testing;

test {
    _ = @import("ctx_regress_test.zig");
    _ = @import("ctx_closure_test.zig");
    _ = @import("ctx_pr16_test.zig");
    _ = @import("ctx_terminal_test.zig");
    _ = @import("ctx_sim_test.zig");
    _ = @import("agent_followup_test.zig");
    _ = agent_ctx;
    _ = @import("ctx_budget.zig");
    _ = @import("ctx_compact.zig");
    _ = @import("ctx_compile.zig");
    _ = context;
    _ = @import("session.zig");
    _ = agent_control;
    _ = agent_request;
    _ = agent_batch;
    _ = agent_test;
}
