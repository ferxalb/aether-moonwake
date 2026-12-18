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

pub const version = "0.0.1.rc-04";

pub const ConfirmMode = types.ConfirmMode;
pub const Options = types.Options;
pub const EventKind = types.EventKind;
pub const Event = types.Event;
pub const SubmitMode = types.SubmitMode;
pub const Stats = types.Stats;
pub const Msg = types.Msg;
pub const text_cap = types.text_cap;
pub const rejectName = engine_cmds.rejectName;

// ================================================================================================ runtime

pub const Runtime = struct {
    gpa: std.mem.Allocator,
    opts: Options,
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

    // Decision-thread inbox. Overflow: producers retry briefly (workers) or drop with a counter (tap/frames:
    // the next frame carries the union of damage because capture keeps diffing against the last *delivered*
    // frame).
    inbox: sync.Queue(Msg, 128) = .{},
    threads: [8]?std.Thread = @splat(null),
    running: std.atomic.Value(bool) = .init(true),
    /// Set by the link thread when the endpoint has no WebSocket mode; requests are then written for HTTP.
    http_fallback: std.atomic.Value(bool) = .init(false),

    // UI events. Overflow: the oldest event is dropped (counted).
    events: [256]Event = undefined,
    ev_head: usize = 0,
    ev_len: usize = 0,
    ev_dropped: u64 = 0,
    ev_mutex: sync.Mutex = .{},
    ev_cond: sync.Cond = .{},

    stats: Stats = .{},
    stats_mutex: sync.Mutex = .{},

    // ---- capture worker
    cap: mac.Capturer,
    cap_mutex: sync.Mutex = .{},
    cap_cond: sync.Cond = .{},
    cap_interval: u64 = 0,
    cap_obs_req: u32 = 0, // incremented per observation request
    cap_obs_done: u32 = 0,
    cap_preflight_req: u32 = 0,
    cap_preflight_done: u32 = 0,
    cap_shot_req: u32 = 0, // MCP screenshot (no settle)
    cap_shot_done: u32 = 0,
    obs_frame: []align(64) u8, // copy of the frame the model saw (pre-action pixel check baseline)
    obs_jpeg: []u8,
    obs_jpeg_len: usize = 0,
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

    // ---- ax worker
    ax: mac.Ax,
    ax_q: sync.Queue(AxJob, 16) = .{},
    ax_copy: [2]AxCopy,
    ax_copy_ready: u8 = 0, // index+1 of the copy the decision thread should read
    ax_mutex: sync.Mutex = .{},
    ax_applied: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    local_seq: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    local_ok: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    local_unverified: std.atomic.Value(bool) = std.atomic.Value(bool).init(false), // last local step: dispatched, effect not confirmed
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
    link_q: sync.Queue(LinkJob, 8) = .{},
    link_wake: sync.WakePipe = .{},
    req_bufs: [2][]u8,
    req_buf_busy: [2]std.atomic.Value(bool) = .{ .init(false), .init(false) },
    scratch_pool: [6]provider.Scratch = undefined,
    scratch_free: [6]std.atomic.Value(bool) = @splat(.init(true)),
    link_current_req: std.atomic.Value(u32) = .init(0),
    link_abandoned: std.atomic.Value(u32) = .init(0),
    send_ns: u64 = 0,
    first_action_seen: bool = false,

    // ---- takeover
    tap: mac.Tap = undefined,
    takeover_active: bool = false,
    takeover_pending: std.atomic.Value(bool) = .init(false),
    /// A user pause bumped the generation and its message is still queued; the decision loop must not stop the task.
    pause_pending: std.atomic.Value(bool) = .init(false),

    // ---- decision-thread state
    agent_ids_from: u64 = 1 << 40, // action ids >= this belong to local commands
    local_next_id: u64 = (1 << 40) + 1,
    pending_props: [64]PendingProp = undefined,
    n_pending_props: usize = 0,
    awaiting_preflight: bool = false,
    preflight_seq: u32 = 0,
    obs_waiting: bool = false,
    shot_waiting: u8 = 0,
    /// Function-tool actions awaiting an outcome. what: 0 = single press/set_text, 1 = press_elements member at pos.
    fn_actions: [24]struct { action_id: u64, fn_index: u8, what: u8, pos: u8 } = undefined,
    press_seqs: [4]press_seq.Seq = @splat(.{}),
    press_targets: [4][press_seq.max_labels]LabelTarget = undefined,
    n_fn_actions: usize = 0,
    local: LocalCmd = .{},
    confirm_text: [512]u8 = undefined,
    ui_confirm_pending: u64 = 0,
    session_on: bool = false,
    last_finish: moonwake.agent.Outcome = .none,
    task_start_ns: u64 = 0,
    voice: ?*@import("voice.zig").Voice = null,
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
    pub const handle = decision.handle;
    pub const onProviderEvent = decision.onProviderEvent;
    pub const onSubmit = decision.onSubmit;
    pub const startModel = decision.startModel;
    pub const pump = decision.pump;
    pub const bgInputEnabled = desk_step.bgInputEnabled;
    pub const DeskKind = desk_step.DeskKind;
    pub const deskStep = desk_step.deskStep;
    pub const indexOfAscCI = desk_step.indexOfAscCI;
    pub const needAxBeforeInput = desk_step.needAxBeforeInput;
    pub const onDeskAct = desk_step.onDeskAct;
    pub const StepOutcome = desk_step.StepOutcome;
    pub const tryStartLocalSpatialOrProc = desk_step.tryStartLocalSpatialOrProc;
    pub const deskActRun = desk_run.deskActRun;
    pub const deskProc = desk_run.deskProc;
    pub const deskRun = desk_run.deskRun;
    pub const deskTarget = desk_run.deskTarget;
    pub const Target = desk_run.Target;
    pub const finishLocal = local.finishLocal;
    pub const keepLocalRequest = local.keepLocalRequest;
    pub const escalateLocal = local.escalateLocal;
    pub const localPropose = local.localPropose;
    pub const resolveLocal = local.resolveLocal;
    pub const screenCenter = local.screenCenter;
    pub const startLocal = local.startLocal;
    pub const targetCenter = local.targetCenter;
    pub const agentCmd = agent_cmds.agentCmd;
    pub const cancelPreflight = agent_cmds.cancelPreflight;
    pub const emitFinished = agent_cmds.emitFinished;
    pub const flushProposals = agent_cmds.flushProposals;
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
        var m: Msg = .{ .kind = .submit, .a = @backingInt(mode) };
        m.setText(text);
        rt.post(m);
    }

    /// Thread-safe, immediate: the generation bump is visible to the input thread before this returns.
    pub fn cancel(rt: *Runtime) void {
        _ = moonwake.moonwake_cancel(rt.engine);
        rt.post(.{ .kind = .cancel });
    }

    pub fn stop(rt: *Runtime) void {
        _ = moonwake.moonwake_cancel(rt.engine);
        rt.post(.{ .kind = .stop });
    }

    pub fn resumeTask(rt: *Runtime) void {
        rt.post(.{ .kind = .resume_task });
    }

    /// Thread-safe. Halts input at once (generation bump) and suspends the task so `resumeTask` can continue it.
    pub fn pause(rt: *Runtime) void {
        rt.pause_pending.store(true, .release);
        _ = moonwake.moonwake_cancel(rt.engine);
        rt.post(.{ .kind = .pause });
    }

    pub fn confirm(rt: *Runtime, action_id: u64, approved: bool) void {
        rt.post(.{ .kind = .confirm, .a = action_id, .flag = approved });
    }

    pub fn speechOnset(rt: *Runtime) void {
        rt.post(.{ .kind = .speech_onset });
    }

    pub fn transcript(rt: *Runtime, text: []const u8) void {
        var m: Msg = .{ .kind = .transcript };
        m.setText(text);
        rt.post(m);
    }

    /// Pops the next UI event, waiting until `deadline_ns` (maxInt = forever). Null on timeout or shutdown.
    pub fn nextEvent(rt: *Runtime, deadline_ns: u64, out: *Event) bool {
        rt.ev_mutex.lock();
        defer rt.ev_mutex.unlock();
        while (rt.ev_len == 0) {
            if (!rt.running.load(.acquire)) return false;
            if (deadline_ns == std.math.maxInt(u64)) rt.ev_cond.wait(&rt.ev_mutex) else {
                if (sync.now() >= deadline_ns) return false;
                rt.ev_cond.waitUntil(&rt.ev_mutex, deadline_ns);
            }
        }
        out.* = rt.events[rt.ev_head];
        rt.ev_head = (rt.ev_head + 1) % rt.events.len;
        rt.ev_len -= 1;
        return true;
    }

    pub fn statsSnapshot(rt: *Runtime) Stats {
        rt.stats_mutex.lock();
        defer rt.stats_mutex.unlock();
        return rt.stats;
    }

    pub fn engineStats(rt: *Runtime) abi.Stats {
        return rt.engine.statsSnapshot();
    }

    pub fn busy(rt: *const Runtime) bool {
        return rt.agent.active() or rt.local.active;
    }

    /// Captures and encodes the current screen (no settle), for MCP/inspection. Blocks the caller up to 2 s.
    pub fn screenshot(rt: *Runtime, out: []u8) ?[]const u8 {
        rt.cap_mutex.lock();
        const want = rt.cap_shot_req +% 1;
        rt.cap_shot_req = want;
        rt.cap_cond.signal();
        const deadline = sync.now() + 2 * std.time.ns_per_s;
        while (rt.cap_shot_done != want and sync.now() < deadline) rt.cap_cond.waitUntil(&rt.cap_mutex, deadline);
        defer rt.cap_mutex.unlock();
        if (rt.cap_shot_done != want) return null;
        const n = @min(rt.obs_jpeg_len, out.len);
        @memcpy(out[0..n], rt.obs_jpeg[0..n]);
        return out[0..n];
    }

    // ============================================================================================ internals

    pub fn post(rt: *Runtime, m: Msg) void {
        var tries: u32 = 0;
        while (!rt.inbox.push(m)) : (tries += 1) {
            if (tries > 200 or !rt.running.load(.acquire)) return; // drop after 200 ms (counted by the queue)
            sync.sleepNs(std.time.ns_per_ms);
        }
    }

    pub fn emit(rt: *Runtime, kind: EventKind, id: u64, text: []const u8) void {
        rt.ev_mutex.lock();
        defer rt.ev_mutex.unlock();
        if (rt.ev_len == rt.events.len) {
            rt.ev_head = (rt.ev_head + 1) % rt.events.len;
            rt.ev_len -= 1;
            rt.ev_dropped += 1;
        }
        const e = &rt.events[(rt.ev_head + rt.ev_len) % rt.events.len];
        e.kind = kind;
        e.id = id;
        e.t_ns = sync.now();
        const n = @min(text.len, e.text.len);
        @memcpy(e.text[0..n], text[0..n]);
        e.len = @intCast(n);
        rt.ev_len += 1;
        rt.ev_cond.broadcast();
    }

    pub fn emitWarning(rt: *Runtime, text: []const u8) void {
        rt.emit(.warning, 0, text);
    }

    pub fn emitPartial(rt: *Runtime, text: []const u8) void {
        rt.emit(.transcript_partial, 0, text);
    }

    pub fn emitf(rt: *Runtime, kind: EventKind, id: u64, comptime fmt: []const u8, args: anytype) void {
        var buf: [1024]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
        rt.emit(kind, id, s);
    }

    pub fn feedOne(rt: *Runtime, ev: abi.Event) void {
        var acc: u32 = 0;
        _ = rt.engine.feed(sync.now(), &.{ev}, &acc);
    }

    pub fn bumpStats(rt: *Runtime, comptime field: []const u8, v: u64) void {
        rt.stats_mutex.lock();
        @field(rt.stats, field) += v;
        rt.stats_mutex.unlock();
    }

    pub fn setStat(rt: *Runtime, comptime field: []const u8, v: anytype) void {
        rt.stats_mutex.lock();
        @field(rt.stats, field) = v;
        rt.stats_mutex.unlock();
    }
};

test {
    // Run every module's tests and analyze every declaration, including ones the current target never calls.
    inline for (.{ types, jobs, lifecycle, decision, desk_step, desk_run, local, agent_cmds, engine_cmds, observe, workers, link }) |m| {
        std.testing.refAllDecls(m);
    }
}
