//! C ABI types for libmoonwake_core. Mirrors include/moonwake_core.h exactly; `tests.zig` checks sizes and offsets.
//!
//! Rules: only extern structs and explicit-width integers. Discriminants are raw u32 (never Zig enums) so that
//! out-of-range values coming from C are representable and rejected instead of being undefined behavior.

const abi_events = @import("abi_events.zig");
const abi_commands = @import("abi_commands.zig");
pub const Ev = abi_events.Ev;
pub const FrameStatus = abi_events.FrameStatus;
pub const Frame = abi_events.Frame;
pub const AxFlag = abi_events.AxFlag;
pub const AxUpsert = abi_events.AxUpsert;
pub const AxId = abi_events.AxId;
pub const UserInputFlag = abi_events.UserInputFlag;
pub const UserInput = abi_events.UserInput;
pub const ActionKind = abi_events.ActionKind;
pub const Propose = abi_events.Propose;
pub const Result = abi_events.Result;
pub const Confirm = abi_events.Confirm;
pub const Ack = abi_events.Ack;
pub const ObsReq = abi_events.ObsReq;
pub const Request = abi_events.Request;
pub const Session = abi_events.Session;
pub const InterestMode = abi_events.InterestMode;
pub const Interest = abi_events.Interest;
pub const Focus = abi_events.Focus;
pub const SpeechOnset = abi_events.SpeechOnset;
pub const Correction = abi_events.Correction;
pub const ProviderCapFlag = abi_events.ProviderCapFlag;
pub const ProviderCaps = abi_events.ProviderCaps;
pub const WindowFlag = abi_events.WindowFlag;
pub const WindowState = abi_events.WindowState;
pub const ForegroundAuth = abi_events.ForegroundAuth;
pub const EventPayload = abi_events.EventPayload;
pub const Event = abi_events.Event;
pub const Cmd = abi_commands.Cmd;
pub const ObsKind = abi_commands.ObsKind;
pub const RejectReason = abi_commands.RejectReason;
pub const EffectDetail = abi_commands.EffectDetail;
pub const GenReason = abi_commands.GenReason;
pub const CursorInteraction = abi_commands.CursorInteraction;
pub const ExecLane = abi_commands.ExecLane;
pub const CursorState = abi_commands.CursorState;
pub const max_obs_rects = abi_commands.max_obs_rects;
pub const Post = abi_commands.Post;
pub const Observe = abi_commands.Observe;
pub const Reject = abi_commands.Reject;
pub const Capture = abi_commands.Capture;
pub const GenChanged = abi_commands.GenChanged;
pub const CommandPayload = abi_commands.CommandPayload;
pub const Command = abi_commands.Command;
pub const Stats = abi_commands.Stats;
pub const stats_size_v1 = abi_commands.stats_size_v1;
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


test {
    _ = abi_events;
    _ = abi_commands;
}
