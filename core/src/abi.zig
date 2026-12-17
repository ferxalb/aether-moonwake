//! C ABI types for libmoonwake_core. Mirrors include/moonwake_core.h exactly; `tests.zig` checks sizes and offsets.
//!
//! Rules: only extern structs and explicit-width integers. Discriminants are raw u32 (never Zig enums) so that
//! out-of-range values coming from C are representable and rejected instead of being undefined behavior.

pub const abi_version: u32 = 1;

pub const Status = enum(c_int) {
    ok = 0,
    /// Bounded storage is full; nothing was changed for this item.
    full = 1,
    /// Argument or event failed validation; nothing was changed for this item.
    invalid = 2,
    /// Caller-provided memory is too small or misaligned.
    nomem = 3,
    /// abi_version / struct_size mismatch.
    version = 4,
};

pub const Rect = extern struct {
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,
};

/// Borrowed byte range. Inbound: valid only for the duration of the call. Outbound: valid until the next call
/// into the same engine.
pub const Bytes = extern struct {
    ptr: ?[*]const u8 = null,
    len: u32 = 0,
    _pad: u32 = 0,

    pub fn slice(b: Bytes) []const u8 {
        const p = b.ptr orelse return &.{};
        return p[0..b.len];
    }
};

pub const Config = extern struct {
    abi_version: u32 = abi_version,
    struct_size: u32 = @sizeOf(Config),
    /// Capture/model coordinate space in pixels. Rects outside are clipped.
    display_w: u32 = 1440,
    display_h: u32 = 900,
    /// Damage tile edge in pixels. Power of two, 8..512.
    tile_px: u32 = 32,
    /// Provider vision patch edge in pixels for token estimates (28 Anthropic, 32 OpenAI).
    patch_px: u32 = 28,
    /// Upper bound the provider charges for one full frame (it downscales beyond this).
    keyframe_token_cap: u32 = 1568,
    /// If damaged area (after AX subsumption) exceeds this percentage of the display, send a keyframe.
    keyframe_damage_pct: u32 = 40,
    max_crops: u32 = 8,
    /// Accessibility mirror capacity (elements).
    max_elements: u32 = 4096,
    /// Removed-element ids remembered for the next AX delta; overflow forces a resync.
    max_removals: u32 = 512,
    /// Pending (not yet executed) actions.
    max_actions: u32 = 32,
    /// Max observations sent but not acknowledged by the provider.
    max_inflight_obs: u32 = 1,
    /// Vision token bucket. 0 disables budgeting.
    token_budget_per_min: u32 = 20000,
    token_burst: u32 = 4000, // <= 1_000_000
    /// Max characters per text-typing slice (cancellation granularity).
    type_chunk: u32 = 16,
    /// Risk at or above this level requires human confirmation.
    confirm_risk: u32 = 2,
    /// ConfigFlag bits. Unknown bits are rejected.
    flags: u32 = 0,
    /// Quiet period after the last change before an observation is emitted.
    settle_ns: u64 = 120 * ns_per_ms,
    /// Force an observation if a change has been pending this long (even if the screen is still changing).
    max_staleness_ns: u64 = 1000 * ns_per_ms,
    /// Host must report an action result within this time, or the action is failed.
    action_timeout_ns: u64 = 2000 * ns_per_ms,
    /// Human must answer a confirmation within this time, or the action is rejected.
    confirm_timeout_ns: u64 = 30_000 * ns_per_ms,
    /// Provider must acknowledge an observation within this time, or it is considered lost.
    obs_timeout_ns: u64 = 5000 * ns_per_ms,
    /// Capture intervals requested from the host. 0 = stop capture.
    capture_idle_ns: u64 = 100 * ns_per_ms,
    capture_active_ns: u64 = 16 * ns_per_ms,

    // ---- ABI 1, config revision 2. A caller passing struct_size == config_size_v1 (128) gets the revision 1
    // behavior exactly: these fields take their defaults and ConfigFlag.trust_ax is implied (MOONWAKE_CFG_TRUST_AX).

    /// sched_absolute: an observation is due this long after the first triggering change, never restarted.
    coalesce_ns: u64 = 120 * ns_per_ms,
    /// sched_noise: longest a change classified as periodic/continuous noise (or inside an `ignore` interest) may wait
    /// for an observation that goes out anyway.
    noise_refresh_ns: u64 = 10_000 * ns_per_ms,
    /// sched_plan: how long after an action completes the engine waits for a visible effect at its target.
    effect_timeout_ns: u64 = 1000 * ns_per_ms,
    /// Untrusted AX (no trust_ax): damage inside an authoritative element with no AX change counts as cosmetic (caret,
    /// focus ring) only if its area is at most this many pixels or it is at most 4 px thin.
    cosmetic_max_px: u32 = 1024,
    /// Untrusted AX: every Nth covered content change of an element is sent as pixels anyway (spot check;
    /// audit_never disables it).
    ax_audit_every: u32 = 8,
    // For every revision-2 field, 0 means "use the default" (zero-initialised C structs stay valid).
};

pub const audit_never: u32 = 0xFFFF_FFFF;

pub const config_size_v1: u32 = 128;

pub const ns_per_ms: u64 = 1_000_000;

pub const ConfigFlag = struct {
    /// Disable AX cover: only subsume damage inside authoritative elements whose content changed in the same window
    /// (the revision 1 v0 rule). Kept for A/B measurement.
    pub const no_ax_cover: u32 = 1 << 0;
    /// Trust AxFlag.authoritative unconditionally (revision 1, implied by a v1-size config). Without it AX is untrusted:
    /// pixels inside an authoritative element are described by AX only when its AX content changed in the same window
    /// (or the damage is cosmetic-sized), unexplained damage strikes the element out of AX cover, and covered changes
    /// are spot-checked with pixels (ax_audit_every).
    pub const trust_ax: u32 = 1 << 1;
    /// Bounded coalescing with an absolute deadline: first triggering change + coalesce_ns, never restarted.
    pub const sched_absolute: u32 = 1 << 2;
    /// Periodic-noise suppression: changes whose source recurs at a regular or continuous cadence update local state
    /// but do not trigger an observation; continuous bursts trigger once when they end; noise_refresh_ns bounds the wait.
    pub const sched_noise: u32 = 1 << 3;
    /// Adaptive capture: fast capture whenever armed, except while only suppressed continuous noise is changing.
    pub const sched_adaptive_capture: u32 = 1 << 4;
    /// Plan-aware observation and local action verification: no observation while a plan executes; each action's
    /// visible effect at its target is verified locally before the next one is posted (action_done.detail).
    pub const sched_plan: u32 = 1 << 5;
    /// The revision 2 scheduler (all strategies). Untrusted AX is the default and is not part of this set.
    pub const sched_v2: u32 = sched_absolute | sched_noise | sched_adaptive_capture | sched_plan;
    /// Background-first execution: independent virtual cursor, conflict-aware interruption, and explicit
    /// foreground authorization before global/foreground input.
    pub const background_first: u32 = 1 << 6;
    pub const all: u32 = no_ax_cover | trust_ax | sched_v2 | background_first;
};

// ---------------------------------------------------------------- events (host -> engine)

pub const Ev = struct {
    pub const frame: u32 = 1;
    pub const ax_upsert: u32 = 2;
    pub const ax_remove: u32 = 3;
    pub const ax_reset: u32 = 4;
    pub const user_input: u32 = 5;
    pub const resume_agent: u32 = 6;
    pub const action_propose: u32 = 7;
    pub const action_result: u32 = 8;
    pub const confirm: u32 = 9;
    pub const obs_ack: u32 = 10;
    pub const obs_request: u32 = 11;
    pub const cancel: u32 = 12;
    pub const session: u32 = 13;
    /// Task-aware observation selection: the host or model marks regions/elements as watched (changes
    /// there are observed within two capture frames) or ignored (changes there wait like noise).
    pub const interest: u32 = 14;
    /// focused application/window identity (snapshot-bound focus precondition).
    pub const focus: u32 = 15;
    /// voice VAD speech onset (barge-in: stops audio & cancels model response without stopping actions).
    pub const speech_onset: u32 = 16;
    /// live conversational correction while working (bumps gen, marks obsolete turns, requests observation).
    pub const correction: u32 = 17;
    /// provider capability negotiation (adjusts patch_px, token budget, and vision mode dynamically).
    pub const provider_caps: u32 = 18;
    /// tracked window geometry/visibility/occlusion update for background targeting and coordinate transforms.
    pub const window_state: u32 = 19;
    /// explicit foreground/global-input authorization grant or revocation.
    pub const foreground_auth: u32 = 20;
};

pub const FrameStatus = struct {
    pub const complete: u32 = 0;
    pub const idle: u32 = 1;
    pub const blank: u32 = 2;
    pub const started: u32 = 3;
    pub const suspended: u32 = 4;
    pub const stopped: u32 = 5;
};

pub const Frame = extern struct {
    status: u32 = FrameStatus.complete,
    n_rects: u32 = 0,
    rects: ?[*]const Rect = null,
};

pub const AxFlag = struct {
    /// The element's label/value fully describe its pixels (text fields, labels). Damage inside its frame is
    /// subsumed by the semantic delta.
    pub const authoritative: u32 = 1 << 0;
    pub const secure: u32 = 1 << 1;
    pub const focused: u32 = 1 << 2;
    pub const enabled: u32 = 1 << 3;
    // Additive state bits (ignored by revision-1 consumers).
    pub const showing: u32 = 1 << 4;
    pub const checked: u32 = 1 << 5;
    pub const selected: u32 = 1 << 6;
    pub const expanded: u32 = 1 << 7;
    pub const editable: u32 = 1 << 8;
    pub const has_action: u32 = 1 << 9;
    pub const focusable: u32 = 1 << 10;
    pub const modal: u32 = 1 << 11;
    pub const offscreen: u32 = 1 << 12;
};

pub const AxUpsert = extern struct {
    id: u64 = 0,
    parent: u64 = 0,
    role: u32 = 0,
    flags: u32 = 0,
    frame: Rect = .{},
    label: Bytes = .{},
    value: Bytes = .{},
};

pub const AxId = extern struct {
    id: u64 = 0,
};

pub const UserInputFlag = struct {
    /// Emergency cancellation (e.g. kill-switch / double Escape): always preempts all lanes.
    pub const emergency: u32 = 1 << 0;
    pub const keyboard: u32 = 1 << 1;
    pub const pointer: u32 = 1 << 2;
    pub const click: u32 = 1 << 3;
};

pub const UserInput = extern struct {
    device: u32 = 0,
    flags: u32 = 0,
    x: i32 = 0,
    y: i32 = 0,
    pid: i32 = 0,
    _pad2: u32 = 0,
    window_id: u64 = 0,
};

pub const ActionKind = struct {
    pub const click: u32 = 1;
    pub const double_click: u32 = 2;
    pub const type_text: u32 = 3;
    pub const key: u32 = 4;
    pub const scroll: u32 = 5;
    /// move: pointer only (not spatially validated, never confirmed).
    pub const move: u32 = 6;
    /// drag from (x, y) to arg = (u32(x2) << 16) | u32(y2), model pixels (16 bits each).
    pub const drag: u32 = 7;
    /// press the accessibility element `target` (AXPress); x, y = its center for verification and overlay.
    pub const ax_press: u32 = 8;
    /// replace the value of the accessibility element `target` with `text` (posted whole, not sliced).
    pub const set_value: u32 = 9;
    /// window-targeted background click (no physical cursor movement, no focus theft).
    pub const bg_click: u32 = 10;
    /// window-targeted background double click.
    pub const bg_double_click: u32 = 11;
    /// window-targeted background scroll.
    pub const bg_scroll: u32 = 12;
    /// window-targeted background text input.
    pub const bg_type: u32 = 13;
    /// window-targeted background key event.
    pub const bg_key: u32 = 14;
    pub const max: u32 = 14;
};

pub const Propose = extern struct {
    action_id: u64 = 0,
    planned_at: u64 = 0,
    target: u64 = 0,
    gen: u32 = 0,
    kind: u32 = 0,
    x: i32 = 0,
    y: i32 = 0,
    risk: u32 = 0,
    arg: u32 = 0,
    text: Bytes = .{},
    /// Target window id for background-window delivery or snapshot-bound window validation (0 = unspecified).
    window_id: u64 = 0,
};

pub const Result = extern struct {
    action_id: u64 = 0,
    ok: u32 = 0,
    _pad: u32 = 0,
};

pub const Confirm = extern struct {
    action_id: u64 = 0,
    approved: u32 = 0,
    _pad: u32 = 0,
};

pub const Ack = extern struct {
    obs_id: u64 = 0,
};

pub const ObsReq = struct {
    pub const keyframe: u32 = 1;
    pub const zoom: u32 = 2;
    pub const ax_full: u32 = 3;
};

pub const Request = extern struct {
    what: u32 = 0,
    _pad: u32 = 0,
    rect: Rect = .{},
};

pub const Session = extern struct {
    active: u32 = 0,
    _pad: u32 = 0,
};

pub const InterestMode = struct {
    pub const clear_all: u32 = 0;
    pub const watch: u32 = 1;
    pub const ignore: u32 = 2;
    pub const remove: u32 = 3; // the entry with the same elem and rect
};

/// elem != 0: the element's current frame (looked up at each change); otherwise `rect`.
pub const Interest = extern struct {
    mode: u32 = 0,
    _pad: u32 = 0,
    elem: u64 = 0,
    rect: Rect = .{},
};

pub const Focus = extern struct {
    pid: i32 = 0,
    _pad: u32 = 0,
    window_id: u64 = 0,
};

pub const SpeechOnset = extern struct {
    active: u32 = 1,
    _pad: u32 = 0,
};

pub const Correction = extern struct {
    mode: u32 = 0, // 0 = conversational pivot/correction, 1 = urgent stop
    _pad: u32 = 0,
    text: Bytes = .{},
};

pub const ProviderCapFlag = struct {
    pub const accepts_images: u32 = 1 << 0;
    pub const accepts_audio: u32 = 1 << 1;
    pub const supports_crops: u32 = 1 << 2;
};

pub const ProviderCaps = extern struct {
    flags: u32 = 0,
    patch_px: u32 = 0,
    keyframe_token_cap: u32 = 0,
    token_budget_per_min: u32 = 0,
};

pub const WindowFlag = struct {
    pub const visible: u32 = 1 << 0;
    pub const occluded: u32 = 1 << 1;
    pub const off_workspace: u32 = 1 << 2;
    pub const closed: u32 = 1 << 3;
};

pub const WindowState = extern struct {
    window_id: u64 = 0,
    pid: i32 = 0,
    flags: u32 = 0,
    bounds: Rect = .{},
};

pub const ForegroundAuth = extern struct {
    authorized: u32 = 0,
    _pad: u32 = 0,
    window_id: u64 = 0,
    duration_ns: u64 = 0,
};

pub const EventPayload = extern union {
    frame: Frame,
    ax: AxUpsert,
    ax_id: AxId,
    input: UserInput,
    propose: Propose,
    result: Result,
    confirm: Confirm,
    ack: Ack,
    request: Request,
    session: Session,
    interest: Interest,
    focus: Focus,
    speech_onset: SpeechOnset,
    correction: Correction,
    provider_caps: ProviderCaps,
    window_state: WindowState,
    foreground_auth: ForegroundAuth,
};

pub const Event = extern struct {
    kind: u32,
    _pad: u32 = 0,
    /// Host timestamp (monotonic ns). Informational; the engine's clock is the `now_ns` given to moonwake_poll.
    t_ns: u64 = 0,
    u: EventPayload,
};

// ---------------------------------------------------------------- commands (engine -> host)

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
