//! AETHER Moonwake runtime: the one embeddable engine instance shared by the CLI, the local service, the MCP server and the
//! macOS app (through capi.zig). It owns the sans-I/O core (engine + agent) on a single decision thread and runs
//! every blocking operation on bounded worker threads:
//!
//!   decision  engine + agent; never blocks; parks on its inbox with the earliest deadline
//!   capture   screenshots at the engine's requested rate, frame differencing, settle detection, JPEG encode
//!   ax        accessibility snapshots, AXPress / AXValue (per-element timeouts)
//!   input     synthetic input; checks the generation before every slice
//!   link      provider connection (WebSocket mode, SSE fallback); decodes events off the decision thread
//!   aux       app launching; confirm: human confirmations (system alert)
//!   tap       takeover event tap (CFRunLoop)
//!
//! Every queue is bounded; overflow policies are noted where each queue is declared.
const std = @import("std");
const moonwake = @import("moonwake");
const sync = @import("sync.zig");
const mac = @import("platform.zig");
const net = @import("net.zig");
const press_seq = @import("press_seq.zig");

const abi = moonwake.abi;
const Engine = moonwake.engine.Engine;
const Agent = moonwake.agent.Agent;
const provider = moonwake.provider;
const openai = moonwake.openai;
const json = moonwake.json;
const intent = moonwake.intent;

const types = @import("runtime_types.zig");
const jobs = @import("runtime_jobs.zig");
const lifecycle = @import("runtime_lifecycle.zig");
const decision = @import("runtime_decision.zig");
const desk_step = @import("runtime_desk_step.zig");
const desk_run = @import("runtime_desk_run.zig");
const local = @import("runtime_local.zig");
const agent_cmds = @import("runtime_agent.zig");
const engine_cmds = @import("runtime_engine.zig");
const observe = @import("runtime_observe.zig");
const workers = @import("runtime_workers.zig");
const link = @import("runtime_link.zig");
const runtime_redact = @import("runtime_redact.zig");
const runtime_guard = @import("runtime_guard.zig");
const control = @import("runtime_control.zig");
const owner = @import("runtime_owner.zig");
const results = @import("runtime_results.zig");
const submit_mod = @import("runtime_submit.zig");

pub const version = "0.0.1.rc-06";

pub const ConfirmMode = types.ConfirmMode;
pub const ApprovalPolicy = types.ApprovalPolicy;
pub const Options = types.Options;
pub const EventKind = types.EventKind;
pub const Event = types.Event;
pub const SubmitMode = types.SubmitMode;
pub const Stats = types.Stats;
pub const Msg = types.Msg;
pub const text_cap = types.text_cap;
pub const rejectName = engine_cmds.rejectName;
pub const Snapshot = moonwake.task_lifecycle.Snapshot;
pub const AdmitResult = moonwake.task_lifecycle.AdmitResult;
pub const AdmitStatus = moonwake.task_lifecycle.AdmitStatus;
pub const TerminalOutcome = moonwake.task_lifecycle.TerminalOutcome;

// ================================================================================================ runtime

pub const Runtime = struct {
    gpa: std.mem.Allocator,
    opts: Options,
    key_mu: sync.Mutex = .{},
    key_buf: [256]u8 = undefined,
    key_len: usize = 0,
    instructions: [6144]u8 = undefined,
    instructions_len: usize = 0,

    display: mac.Display,
    engine_mem: []align(64) u8,
    engine: *Engine,
    /// Local spatial/semantic map. Guarded by desk_mu: written by the decision thread (AX snapshots), the capture
    /// thread (damage, fingerprints) and read by tool calls; every critical section is short and allocation-free.
    desk_mem: []align(64) u8 = undefined,
    desk_s: *moonwake.deskapi.Session = undefined,
    desk_mu: sync.Mutex = .{},
    agent: Agent = .{},

    // Decision-thread dual-lane inbox: critical control transitions (stop/pause/resume/confirm/takeover/submit)
    // use the priority control lane and are never starved by high-frequency frames or events.
    inbox: sync.PriorityInbox(Msg, 64, 128) = .{},
    threads: [8]?std.Thread = @splat(null),
    running: std.atomic.Value(bool) = .init(true),
    /// Set by the link thread when the endpoint has no WebSocket mode; requests are then written for HTTP.
    http_fallback: std.atomic.Value(bool) = .init(false),

    // Authoritative task lifecycle (single writer: decision thread) and thread-safe published snapshot.
    tracker: moonwake.task_lifecycle.Tracker = .{},
    snap_mu: sync.Mutex = .{},
    snap: moonwake.task_lifecycle.Snapshot = .{},
    // Linearization sequencer (runtime_owner.zig): id reservation, Stop epoch/watermark, published owner and the
    // set of accepted-but-unhandled admissions, all guarded by `lin_mu`.
    lin_mu: sync.Mutex = .{},
    seq: moonwake.sequencer.Seq = .{},
    voice_active: std.atomic.Value(bool) = .init(false),
    /// Last Stop epoch the decision thread applied (decision thread only; wrap-safe comparison).
    seen_stop_epoch: u32 = 0,
    // Standalone desk-step confirmation (no tracked task), published under snap_mu for admission.
    desk_confirm: jobs.DeskConfirm = .{},

    // UI events. Overflow: the oldest event is dropped (counted).
    events: [256]Event = undefined,
    ev_head: usize = 0,
    ev_len: usize = 0,
    ev_dropped: u64 = 0,
    ev_mutex: sync.Mutex = .{},
    ev_cond: sync.Cond = .{},
    // Terminal outcomes, acknowledgements and correction mappings retained apart from the ring (under ev_mutex).
    results: results.Journal = .{},
    // Cancellation ownership token and outstanding function-operation tokens (runtime_owner.zig).
    own: owner.State = .{},

    stats: Stats = .{},
    stats_mutex: sync.Mutex = .{},

    // ---- capture worker
    cap: mac.Capturer,
    cap_mutex: sync.Mutex = .{},
    cap_cond: sync.Cond = .{},
    cap_interval: u64 = 0,
    cap_obs_req: u32 = 0, // incremented per observation request
    cap_obs_done: u32 = 0,
    cap_obs_op_id: u64 = 0,
    cap_preflight_req: u32 = 0,
    cap_preflight_done: u32 = 0,
    cap_shot_req: u32 = 0, // MCP screenshot (no settle)
    cap_shot_done: u32 = 0,
    obs_frame: []align(64) u8, // copy of the frame the model saw (pre-action pixel check baseline)
    have_obs_frame: bool = false,
    obs_jpeg: []u8,
    obs_jpeg_len: usize = 0,
    shot_jpeg: []u8 = &.{},
    shot_jpeg_len: usize = 0,
    dirty: []u8,

    // ---- X11 event-driven monitor (XDamage + window lifecycle; no-op on macOS)
    mon: mac.Monitor = .{},
    mon_wins: [32]mac.OdlWinInfo = @splat(.{}),
    mon_n_wins: usize = 0,
    mon_active_win: u64 = 0,
    mon_list_complete: bool = false,
    mon_last_active_win: u64 = 0,
    mon_mutex: sync.Mutex = .{},
    desk_op_mu: sync.Mutex = .{}, // serializes synchronous deskActRun / deskProc across concurrent callers

    // ---- egress redaction (AX worker publishes, capture worker applies) and decision-thread model guards
    redaction: runtime_redact.State = .{},
    guard: runtime_guard.State = .{},

    // ---- ax worker (triple-buffered so writers never clobber the slot held by a reader)
    ax: mac.Ax,
    ax_q: sync.Queue(AxJob, 16) = .{},
    ax_copy: [3]AxCopy,
    ax_copy_ready: u8 = 0, // 0-based index of the newest completed snapshot
    ax_copy_held: u8 = 0, // 0-based index pinned by the decision thread during applyAx
    ax_mutex: sync.Mutex = .{},
    ax_target_mu: sync.Mutex = .{},
    ax_target: types.AxTargetReq = .{}, // guarded by ax_target_mu
    ax_ready_pending: std.atomic.Value(bool) = .init(false),
    ax_applied: std.atomic.Value(u64) = .init(0),
    ax_req_seq: std.atomic.Value(u64) = .init(0),
    // Desk-step completion: each step gets a request id; the decision thread publishes `req << 2 | outcome` so a
    // stale or superseded step can never settle a newer caller (callers are serialized by desk_op_mu).
    desk_req_next: std.atomic.Value(u64) = .init(1),
    desk_result: std.atomic.Value(u64) = .init(0),
    ax_fresh_seq: u64 = 0, // engine seq when the last snapshot was applied
    ax_pending: bool = false,
    // Element ids of the last applied snapshot and the one being applied (swapped; capacity reserved at create).
    ax_ids: std.AutoHashMapUnmanaged(u64, void) = .empty,
    ax_seen: std.AutoHashMapUnmanaged(u64, void) = .empty,

    // ---- input worker. Overflow impossible by construction: the engine has at most one outstanding post.
    input: mac.Input,
    input_q: sync.Queue(PostJob, 8) = .{},

    // ---- aux + confirm workers
    aux_q: sync.Queue(AuxJob, 8) = .{},
    confirm_q: sync.Queue(ConfirmJob, 8) = .{},

    // ---- provider link
    net: net.Net = undefined,
    net_initialized: bool = false,
    link_dead: std.atomic.Value(bool) = .init(false),
    link_q: sync.Queue(LinkJob, 8) = .{},
    link_wake: sync.WakePipe = .{},
    req_bufs: [2][]u8,
    link_bufs: [4][]u8,
    req_buf_busy: [2]std.atomic.Value(bool) = .{ .init(false), .init(false) },
    scratch_pool: [6]provider.Scratch = undefined,
    scratch_free: [6]std.atomic.Value(bool) = @splat(.init(true)),
    link_current_req: std.atomic.Value(u32) = .init(0),
    link_abandoned: std.atomic.Value(u32) = .init(0),
    send_ns: u64 = 0,
    first_action_seen: bool = false,

    // ---- takeover & generation-scoped pause markers (never orphaned across generations)
    tap: mac.Tap = undefined,
    takeover_active: bool = false,
    paused_gen: u32 = 0,
    // Generation bumped by a legacy-mode takeover, stored as gen + 1 (0 = none) so generation 0 stays representable.
    takeover_target_gen: std.atomic.Value(u64) = .init(0),

    // ---- decision-thread state
    agent_ids_from: u64 = 1 << 40, // action ids >= this belong to local commands
    local_next_id: u64 = (1 << 40) + 1,
    pending_props: [64]PendingProp = undefined,
    n_pending_props: usize = 0,
    awaiting_preflight: bool = false,
    preflight_seq: u32 = 0,
    preflight_task_id: u64 = 0,
    preflight_gen: u32 = 0,
    obs_waiting: bool = false,
    obs_op_id: u64 = 0,
    obs_task_id: u64 = 0,
    obs_gen: u32 = 0,
    shot_waiting: u8 = 0,
    /// Function-tool actions awaiting an outcome. what: 0 = single press/set_text, 1 = press_elements member at pos.
    fn_actions: [24]struct { action_id: u64, fn_index: u8, what: u8, pos: u8, task_id: u64 = 0, gen: u32 = 0 } = undefined,
    press_seqs: [4]press_seq.Seq = @splat(.{}),
    press_targets: [4][press_seq.max_labels]LabelTarget = undefined,
    n_fn_actions: usize = 0,
    local: LocalCmd = .{},
    proc_active: bool = false,
    proc_task_id: u64 = 0,
    proc_op_id: u64 = 0,
    proc_gen: u32 = 0,
    confirm_text: [512]u8 = undefined,
    ui_confirm_pending: u64 = 0,
    session_on: bool = false,
    // Outcome and time of the last MODEL task (the follow-up window); local and procedure outcomes never touch it.
    last_finish: moonwake.agent.Outcome = .none,
    last_finish_ns: u64 = 0,
    // Task the agent is currently working for: binds its queued `.finished` command to that task.
    agent_task_id: u64 = 0,
    task_start_ns: u64 = 0,
    /// The running Voice, if any (written by its owner thread, read at destroy as a last-resort stop).
    voice: std.atomic.Value(?*@import("voice.zig").Voice) = .init(null),
    sim_version: std.atomic.Value(u32) = .init(0),

    // Shared records and the methods implemented in the runtime_*.zig modules (internal unless documented).
    pub const AuxJob = jobs.AuxJob;
    pub const AxCopy = jobs.AxCopy;
    pub const AxJob = jobs.AxJob;
    pub const ConfirmJob = jobs.ConfirmJob;
    pub const LinkJob = jobs.LinkJob;
    pub const LocalCmd = jobs.LocalCmd;
    pub const PendingProp = jobs.PendingProp;
    pub const PostJob = jobs.PostJob;
    pub const buildInstructions = lifecycle.buildInstructions;
    pub const create = lifecycle.create;
    pub const destroy = lifecycle.destroy;
    pub const hasApiKey = lifecycle.hasApiKey;
    pub const setApiKey = lifecycle.setApiKey;
    pub const decisionLoop = decision.decisionLoop;
    pub const decisionTick = decision.decisionTick;
    pub const handle = decision.handle;
    pub const onProviderEvent = decision.onProviderEvent;
    pub const onSubmit = submit_mod.onSubmit;
    pub const startModel = submit_mod.startModel;
    pub const pump = decision.pump;
    pub const beginTracked = decision.beginTracked;
    pub const ackCommand = decision.ackCommand;
    pub const applyStopEpoch = decision.applyStopEpoch;
    pub const publishOwner = owner.publishOwner;
    pub const releaseOwner = owner.releaseOwner;
    pub const activate = owner.activate;
    pub const admit = owner.admit;
    pub const settlePending = owner.settlePending;
    pub const admissionPending = owner.admissionPending;
    pub const anyAdmissionPending = owner.anyAdmissionPending;
    pub const publishOwnerIfGen = owner.publishOwnerIfGen;
    pub const releaseDeskOwner = owner.releaseDeskOwner;
    pub const reserveTaskId = owner.reserveTaskId;
    pub const requestStopUpto = owner.requestStopUpto;
    pub const stopIfOwner = owner.stopIfOwner;
    pub const pendingStop = owner.pendingStop;
    pub const tapCancel = owner.tapCancel;
    pub const syncTap = owner.syncTap;
    pub const stopCovers = owner.stopCovers;
    pub const settleCovered = owner.settleCovered;
    pub const beginFnOp = owner.beginFnOp;
    pub const takeFnOp = owner.takeFnOp;
    pub const revokeFnOps = owner.revokeFnOps;
    pub const resultOf = control.resultOf;
    pub const pinResult = control.pinResult;
    pub const unpinResult = control.unpinResult;
    pub const snapshot = control.snapshot;
    pub const publishSnapshot = control.publishSnapshot;
    pub const setVoiceActive = control.setVoiceActive;
    pub const busy = control.busy;
    pub const postControl = control.postControl;
    pub const submitWithResult = control.submitWithResult;
    pub const submitWithResultPinned = control.submitWithResultPinned;
    pub const tryPost = control.tryPost;
    pub const deskConfirmSnapshot = control.deskConfirmSnapshot;
    pub const setDeskConfirm = control.setDeskConfirm;
    pub const stopWithResult = control.stopWithResult;
    pub const pauseWithResult = control.pauseWithResult;
    pub const resumeWithResult = control.resumeWithResult;
    pub const confirmWithResult = control.confirmWithResult;
    pub const safetyAnswerWithResult = control.safetyAnswerWithResult;
    pub const finishTracked = control.finishTracked;
    pub const emitSuperseded = control.emitSuperseded;
    pub const emitCorrelated = control.emitCorrelated;
    pub const bgInputEnabled = desk_step.bgInputEnabled;
    pub const DeskKind = desk_step.DeskKind;
    pub const deskStep = desk_step.deskStep;
    pub const deskStepWithGen = desk_step.deskStepWithGen;
    pub const indexOfAscCI = desk_step.indexOfAscCI;
    pub const needAxBeforeInput = desk_step.needAxBeforeInput;
    pub const onDeskAct = desk_step.onDeskAct;
    pub const StepOutcome = desk_step.StepOutcome;
    pub const tryStartLocalSpatialOrProc = desk_step.tryStartLocalSpatialOrProc;
    pub const deskActRun = desk_run.deskActRun;
    pub const deskProc = desk_run.deskProc;
    pub const deskRun = desk_run.deskRun;
    pub const deskRunWithGen = desk_run.deskRunWithGen;
    pub const deskRunWithIdentity = desk_run.deskRunWithIdentity;
    pub const deskTarget = desk_run.deskTarget;
    pub const Target = desk_run.Target;
    pub const finishLocal = local.finishLocal;
    pub const finishLocalOutcome = local.finishLocalOutcome;
    pub const keepLocalRequest = local.keepLocalRequest;
    pub const escalateLocal = local.escalateLocal;
    pub const localPropose = local.localPropose;
    pub const publishDeskResult = local.publishDeskResult;
    pub const resolveLocal = local.resolveLocal;
    pub const screenCenter = local.screenCenter;
    pub const startLocal = local.startLocal;
    pub const targetCenter = local.targetCenter;
    pub const agentCmd = agent_cmds.agentCmd;
    pub const cancelPreflight = agent_cmds.cancelPreflight;
    pub const emitFinished = agent_cmds.emitFinished;
    pub const flushProposals = agent_cmds.flushProposals;
    pub const rejectPreflight = agent_cmds.rejectPreflight;
    pub const fnResult = agent_cmds.fnResult;
    pub const httpTransport = agent_cmds.httpTransport;
    pub const LabelTarget = agent_cmds.LabelTarget;
    pub const proposePress = agent_cmds.proposePress;
    pub const queueProposal = agent_cmds.queueProposal;
    pub const resolveLabel = agent_cmds.resolveLabel;
    pub const runFunction = agent_cmds.runFunction;
    pub const runPressSequence = agent_cmds.runPressSequence;
    pub const sendRequest = agent_cmds.sendRequest;
    pub const sendSteer = agent_cmds.sendSteer;
    pub const trackFnAction = agent_cmds.trackFnAction;
    pub const askConfirm = engine_cmds.askConfirm;
    pub const askConfirmMeta = engine_cmds.askConfirmMeta;
    pub const cursorState = engine_cmds.cursorState;
    pub const engineCmd = engine_cmds.engineCmd;
    pub const focusedElement = engine_cmds.focusedElement;
    pub const labelOf = engine_cmds.labelOf;
    pub const onTapInput = engine_cmds.onTapInput;
    pub const onUserInput = engine_cmds.onUserInput;
    pub const routeOutcome = engine_cmds.routeOutcome;
    pub const safetyAnswer = engine_cmds.safetyAnswer;
    pub const targetOf = engine_cmds.targetOf;
    pub const applyAx = observe.applyAx;
    pub const applyWindowSync = observe.applyWindowSync;
    pub const deskDamageOnly = observe.deskDamageOnly;
    pub const deskExec = observe.deskExec;
    pub const deskFeedAx = observe.deskFeedAx;
    pub const deskFrame = observe.deskFrame;
    pub const deskRefresh = observe.deskRefresh;
    pub const deskRefreshGen = observe.deskRefreshGen;
    pub const deskSetTarget = observe.deskSetTarget;
    pub const kickMonitor = observe.kickMonitor;
    pub const lastAxIndex = observe.lastAxIndex;
    pub const onFrame = observe.onFrame;
    pub const requestAx = observe.requestAx;
    pub const requestObservation = observe.requestObservation;
    pub const setCapture = observe.setCapture;
    pub const auxLoop = workers.auxLoop;
    pub const axLoop = workers.axLoop;
    pub const captureLoop = workers.captureLoop;
    pub const confirmLoop = workers.confirmLoop;
    pub const doAxSnapshot = workers.doAxSnapshot;
    pub const GenCheck = workers.GenCheck;
    pub const inputLoop = workers.inputLoop;
    pub const monitorLoop = workers.monitorLoop;
    pub const acquireScratch = link.acquireScratch;
    pub const Link = link.Link;
    pub const linkConnect = link.linkConnect;
    pub const linkFailed = link.linkFailed;
    pub const linkLoop = link.linkLoop;
    pub const linkSend = link.linkSend;
    pub const linkSteer = link.linkSteer;
    pub const releaseScratch = link.releaseScratch;

    // ============================================================================================ public API

    pub fn submit(rt: *Runtime, text: []const u8, mode: SubmitMode) void {
        _ = rt.submitWithResult(text, mode);
    }

    /// Thread-safe, immediate: the generation bump is visible to the input thread before this returns.
    pub fn cancel(rt: *Runtime) void {
        _ = rt.stopWithResult();
    }

    pub fn stop(rt: *Runtime) void {
        _ = rt.stopWithResult();
    }

    pub fn resumeTask(rt: *Runtime) void {
        _ = rt.resumeWithResult();
    }

    /// Thread-safe. Halts input at once (generation bump) and suspends the task so `resumeTask` can continue it.
    pub fn pause(rt: *Runtime) void {
        _ = rt.pauseWithResult();
    }

    pub fn confirm(rt: *Runtime, action_id: u64, approved: bool) void {
        _ = rt.confirmWithResult(0, 0, action_id, approved);
    }
    pub fn speechOnset(rt: *Runtime) void {
        _ = rt.postControl(.{ .kind = .speech_onset });
    }
    pub const transcript = control.transcript;
    pub const copyApiKey = lifecycle.copyApiKey;
    pub const nextEvent = control.nextEvent;
    pub const statsSnapshot = control.statsSnapshot;
    pub const engineStats = control.engineStats;
    pub const screenshot = control.screenshot;
    pub const post = control.post;
    pub const emit = control.emit;
    pub const emitAsync = control.emitAsync;
    pub const emitWarning = control.emitWarning;
    pub const emitPartial = control.emitPartial;
    pub const emitf = control.emitf;
    pub const feedOne = control.feedOne;
    pub const feedStatus = control.feedStatus;
    pub const bumpStats = control.bumpStats;
    pub const setStat = control.setStat;
};

test {
    // Run every module's tests and analyze every declaration, including ones the current target never calls.
    inline for (.{ types, jobs, lifecycle, decision, control, owner, results, submit_mod, desk_step, desk_run, local, agent_cmds, engine_cmds, observe, workers, link, @import("tests_closure.zig"), @import("tests_stdio.zig"), @import("service.zig") }) |m| {
        std.testing.refAllDecls(m);
    }
}
