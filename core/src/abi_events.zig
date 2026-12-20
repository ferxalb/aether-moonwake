//! Inbound event records (host to engine). Re-exported by abi.zig; mirrors include/moonwake_core.h.
const hub_abi = @import("abi.zig");

const Rect = hub_abi.Rect;
const Bytes = hub_abi.Bytes;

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
    /// The platform delivered only a prefix of the value: its hash covers that prefix, never the whole value.
    pub const value_truncated: u32 = 1 << 13;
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
