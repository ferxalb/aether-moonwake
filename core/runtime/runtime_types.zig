//! Public runtime types (options, events, stats) and the decision-thread inbox message.
const std = @import("std");
const moonwake = @import("moonwake");
const mac = @import("platform.zig");

const abi = moonwake.abi;
const provider = moonwake.provider;

// ================================================================================================ public types

pub const ConfirmMode = enum {
    /// system alert (works headless; default)
    dialog,
    /// an attached UI answers via `confirm` (the app)
    ui,
    /// deny every confirmation (unattended runs that must never act consequentially)
    deny,
};

pub const ApprovalPolicy = enum {
    /// only severe or unrequested effects are asked (default)
    auto,
    /// every consequential step and every foreground action is asked
    ask,
};

pub const Options = struct {
    model: []const u8 = "gpt-6.2-sol",
    reasoning_effort: ?[]const u8 = "low",
    /// screenshot / model space width (aspect follows the display)
    max_width: u32 = 1280,
    jpeg_quality: f32 = 0.8,
    api_key: ?[]const u8 = null,
    /// Local-only admission: nothing is ever sent to a model provider. A task that needs one is refused with an
    /// explanation instead of escalating, whatever key is available. Changing it means creating a new runtime.
    local_only: bool = false,
    responses_ws_url: []const u8 = "wss://api.openai.com/v1/responses",
    responses_http_url: []const u8 = "https://api.openai.com/v1/responses",
    realtime_url: []const u8 = "wss://api.openai.com/v1/realtime?intent=transcription",
    transcribe_model: []const u8 = "gpt-live-transcribe",
    force_http: bool = false,
    confirm: ConfirmMode = .dialog,
    approval: ApprovalPolicy = .auto,
    confirm_timeout_s: f64 = 120,
    max_steps: u32 = 60,
    /// Model limits in tokens (0 = not declared: a built-in default is assumed and each task says so).
    context_window: u32 = 0,
    max_input_tokens: u32 = 0,
    max_output_tokens: u32 = 0,
    /// minimum quiet time before an observation is taken
    settle_ns: u64 = 150 * std.time.ns_per_ms,
    /// upper bound on waiting for the screen to settle
    settle_max_ns: u64 = 3 * std.time.ns_per_s,
    /// instructions appended to the built-in system prompt
    extra_instructions: []const u8 = "",
    takeover: bool = true,
    /// Prefer background semantic/window execution with conflict-aware interruption and explicit foreground auth.
    background_first: bool = true,
    /// Optional target process id or window title substring for background targeting.
    target_pid: i32 = 0,
    target_title: []const u8 = "",
    /// Test mode: synthetic screen, no input posted, no accessibility, apps "open" instantly. Exercises the provider
    /// link, agent and engine end to end without permissions (malformed-response and connection-failure tests).
    simulate: bool = false,
    /// Tests only: no decision thread is spawned; the caller owns decision-thread state and drives it with
    /// `decisionTick`, which makes cross-thread interleavings deterministic.
    manual_decision: bool = false,
    environ: std.process.Environ = .empty,
    env_map: ?*const std.process.Environ.Map = null,
};

pub const EventKind = enum(u32) {
    status = 1,
    assistant = 2,
    assistant_delta = 3,
    action = 4,
    warning = 5,
    usage = 6,
    confirm_request = 7,
    finished = 8,
    transcript = 9,
    local_result = 10,
    takeover = 11,
    error_ = 12,
    transcript_partial = 13,
    speech = 14,
    /// Admission acknowledgement: `id` is the admitted request id, `task_id` the task it was bound to (differs
    /// when a live correction joined its parent task).
    admitted = 15,
};

pub const Event = struct {
    kind: EventKind,
    /// confirm_request: action id; finished: legacy outcome (1 done, 2 failed, 3 stopped); takeover: 1 for a user pause
    id: u64 = 0,
    t_ns: u64 = 0,
    task_id: u64 = 0,
    op_id: u64 = 0,
    revision: u64 = 0,
    gen: u32 = 0,
    /// terminal outcome for finished events (1 done, 2 failed, 3 stopped, 4 unverified)
    outcome: u32 = 0,
    text: [1024]u8 = undefined,
    len: u16 = 0,

    pub fn textSlice(e: *const Event) []const u8 {
        return e.text[0..e.len];
    }
};

pub const SubmitMode = enum(u8) {
    /// local command if it parses as one, else a model task (or a correction of the running task)
    auto,
    /// always a new model task
    task,
    /// deterministic local command only
    local,
};

pub const Stats = struct {
    tasks: u64 = 0,
    requests: u64 = 0,
    steps: u64 = 0,
    actions_posted: u64 = 0,
    actions_rejected: u64 = 0,
    actions_stale: u64 = 0,
    takeovers: u64 = 0,
    captures: u64 = 0,
    observations: u64 = 0,
    tokens_in: u64 = 0,
    tokens_out: u64 = 0,
    tokens_cached: u64 = 0,
    /// last request: send → first provider event, and → first action proposal (ns)
    last_ttfe_ns: u64 = 0,
    last_ttfa_ns: u64 = 0,
    last_obs_ns: u64 = 0,
    last_obs_bytes: u64 = 0,
    ws_connects: u64 = 0,
    /// egress redaction and model guards (runtime_redact.zig, runtime_guard.zig)
    frames_redacted: u64 = 0,
    injection_taints: u64 = 0,
    map_deltas: u64 = 0,
    map_bytes_saved: u64 = 0,
    rung_ax: u64 = 0,
    rung_window: u64 = 0,
    rung_foreground: u64 = 0,
    transport: u8 = 0, // 0 none, 1 websocket, 2 http
};

// ================================================================================================ inbox

pub const text_cap = 2048;

/// Window target requested by the decision thread (guarded by `ax_target_mu`). The AX worker copies it into its `Ax`
/// before a snapshot, so only the worker reads or writes the `Ax` target fields while it runs.
pub const AxTargetReq = struct {
    title: [127]u8 = undefined,
    len: u8 = 0,
    seq: u32 = 0,
    /// Last `seq` the AX worker adopted.
    applied: u32 = 0,
};

pub const Msg = struct {
    kind: Kind,
    a: u64 = 0,
    b: u64 = 0,
    task_id: u64 = 0,
    op_id: u64 = 0,
    confirm_id: u64 = 0,
    gen: u32 = 0,
    /// desk_act: `gen` is an explicit expected generation (0 included); false = unchecked wrapper (adopt current)
    has_gen: bool = false,
    flag: bool = false,
    n_rects: u8 = 0,
    rects: [16]abi.Rect = undefined,
    ev: provider.Event = .ignored,
    scratch: ?*provider.Scratch = null,
    tap_ev: mac.TapEvent = .{},
    text: [text_cap]u8 = undefined,
    len: u16 = 0,

    const Kind = enum {
        submit,
        desk_act,
        cancel,
        resume_task,
        pause,
        stop,
        confirm,
        safety_answer,
        frame,
        ax_ready,
        input_done,
        function_done,
        provider_event,
        transport_error,
        user_input,
        speech_onset,
        transcript,
        window_sync,
        shutdown,
        wake,
    };

    pub fn setText(m: *Msg, s: []const u8) void {
        const kept = @import("runtime_results.zig").utf8Prefix(s, text_cap);
        @memcpy(m.text[0..kept.len], kept);
        m.len = @intCast(kept.len);
    }
    pub fn textSlice(m: *const Msg) []const u8 {
        return m.text[0..m.len];
    }
};
