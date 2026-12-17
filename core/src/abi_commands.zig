//! Outbound command records and stats (engine to host). Re-exported by abi.zig; mirrors include/moonwake_core.h.
const hub_abi = @import("abi.zig");

const Rect = hub_abi.Rect;
const Bytes = hub_abi.Bytes;

pub const Cmd = struct {
    pub const post_input: u32 = 1;
    pub const observe: u32 = 2;
    pub const confirm_request: u32 = 3;
    pub const reject: u32 = 4;
    pub const provider_cancel: u32 = 5;
    pub const audio_stop: u32 = 6;
    pub const overlay_clear: u32 = 7;
    pub const set_capture: u32 = 8;
    pub const gen_changed: u32 = 9;
    pub const ax_resync: u32 = 10;
    pub const action_done: u32 = 11;
    pub const cursor_update: u32 = 12;
};

/// Observation content flags (bitmask in Observe.what).
pub const ObsKind = struct {
    pub const ax_delta: u32 = 1 << 0; // read with moonwake_ax_delta(ax_from)
    pub const crops: u32 = 1 << 1; // capture rects[0..n_rects] at model scale
    pub const keyframe: u32 = 1 << 2; // capture the whole display at model scale
    pub const zoom: u32 = 1 << 3; // capture rects[0] at native resolution (model request)
};

pub const RejectReason = struct {
    pub const cancelled: u32 = 1; // proposal from an old generation
    pub const takeover: u32 = 2; // human has control
    pub const stale: u32 = 3; // target changed after the observation the plan was based on
    pub const full: u32 = 4; // action queue full
    pub const invalid: u32 = 5;
    pub const denied: u32 = 6; // human declined confirmation
    pub const timeout: u32 = 7;
    pub const failed: u32 = 8; // host reported failure
    pub const secure: u32 = 9; // target is a secure field
    pub const no_effect: u32 = 10; // sched_plan: an earlier action of the plan had no visible effect
    pub const focus_changed: u32 = 11; // focused app/window changed after planned_at
    pub const foreground_required: u32 = 12; // foreground/global input requires explicit authorization
    pub const conflict: u32 = 13; // human interacted with the active background target/window
    pub const ax_contradiction: u32 = 14; // accessibility metadata contradicted live geometry/state
};

/// action_done detail (sched_plan).
pub const EffectDetail = struct {
    pub const unverified: u32 = 0; // no local verification (scheduler without sched_plan)
    pub const seen: u32 = 1; // a change at the action's target (or, without a target, any triggering change) settled
    pub const none: u32 = 2; // no visible effect within effect_timeout_ns
};

pub const GenReason = struct {
    pub const takeover: u32 = 1;
    pub const cancel_event: u32 = 2;
    pub const cancel_async: u32 = 3;
    pub const correction: u32 = 4;
    pub const conflict: u32 = 5;
};

pub const CursorInteraction = struct {
    pub const idle: u32 = 0;
    pub const moving: u32 = 1;
    pub const hovering: u32 = 2;
    pub const clicking: u32 = 3;
    pub const typing: u32 = 4;
    pub const dragging: u32 = 5;
    pub const scrolling: u32 = 6;
    pub const blocked: u32 = 7;
};

pub const ExecLane = struct {
    pub const none: u32 = 0;
    pub const background_semantic: u32 = 1;
    pub const background_window: u32 = 2;
    pub const foreground_shared: u32 = 3;
};

pub const CursorState = extern struct {
    x: i32 = 0,
    y: i32 = 0,
    from_x: i32 = 0,
    from_y: i32 = 0,
    to_x: i32 = 0,
    to_y: i32 = 0,
    win_x: i32 = 0,
    win_y: i32 = 0,
    target_rect: Rect = .{},
    target_id: u64 = 0,
    window_id: u64 = 0,
    pid: i32 = 0,
    gen: u32 = 0,
    interaction: u32 = CursorInteraction.idle,
    lane: u32 = ExecLane.none,
    visible: u32 = 0,
    progress_bps: u32 = 10000,
    click_pulse: u32 = 0,
    _pad: u32 = 0,
    move_start_ns: u64 = 0,
    move_duration_ns: u64 = 0,
};

pub const max_obs_rects = 8;

pub const Post = extern struct {
    kind: u32 = 0,
    arg: u32 = 0,
    x: i32 = 0,
    y: i32 = 0,
    text: Bytes = .{},
    window_id: u64 = 0,
};

pub const Observe = extern struct {
    what: u32 = 0,
    n_rects: u32 = 0,
    rects: [max_obs_rects]Rect = @splat(.{}),
    /// AX delta covers element changes with version > ax_from (read with moonwake_ax_delta).
    ax_from: u64 = 0,
    ax_to: u64 = 0,
    token_estimate: u32 = 0,
    requested: u32 = 0,
};

pub const Reject = extern struct {
    reason: u32 = 0,
    /// action_done: EffectDetail.
    detail: u32 = 0,
};

pub const Capture = extern struct {
    interval_ns: u64 = 0,
};

pub const GenChanged = extern struct {
    reason: u32 = 0,
    /// Pending actions discarded by this generation change.
    flushed: u32 = 0,
};

pub const CommandPayload = extern union {
    post: Post,
    observe: Observe,
    reject: Reject,
    capture: Capture,
    gen: GenChanged,
    cursor: CursorState,
};

pub const Command = extern struct {
    kind: u32,
    /// Generation the command belongs to. Hosts must drop post_input whose gen != moonwake_current_gen().
    gen: u32,
    /// action_id or obs_id.
    id: u64,
    /// World sequence number at emission (observations: the seq a plan must cite in planned_at).
    seq: u64,
    u: CommandPayload,
};

pub const Stats = extern struct {
    struct_size: u32 = @sizeOf(Stats),
    gen: u32 = 0,
    seq: u64 = 0,
    events: u64 = 0,
    events_invalid: u64 = 0,
    frames_idle: u64 = 0,
    observations: u64 = 0,
    obs_tokens: u64 = 0,
    obs_subsumed_tiles: u64 = 0,
    obs_suppressed_redundant: u64 = 0,
    obs_lost: u64 = 0,
    actions_posted: u64 = 0,
    actions_rejected: u64 = 0,
    actions_stale: u64 = 0,
    rejects_dropped: u64 = 0,
    ax_overflow: u64 = 0,
    obs_budget_waits: u64 = 0, // times an unsolicited observation was postponed for token budget
    elements: u32 = 0,
    takeover: u32 = 0,
    memory_used: u64 = 0,
    // ---- revision 2; a caller passing struct_size == stats_size_v1 receives only the fields above.
    noise_changes: u64 = 0, // changes classified as noise (deferred, not triggering)
    burst_ends: u64 = 0, // observations triggered by the end of a suppressed continuous burst
    plan_holds: u64 = 0, // observation decisions deferred because a plan was executing
    effects_seen: u64 = 0,
    effects_missing: u64 = 0,
    ax_strikes: u64 = 0, // untrusted AX: damage inside an authoritative element that its AX state did not explain
    ax_audits: u64 = 0, // untrusted AX: covered changes sent as pixels anyway
    interests: u32 = 0,
    _pad: u32 = 0,
};

pub const stats_size_v1: u32 = 144;
