//! The libmoonwake_core engine: a deterministic, sans-I/O state machine.
//!
//! Inputs : moonwake_feed(now, events)  — state updates, applied immediately (no inbound queue, no copies).
//!          moonwake_poll(now, out)     — emits commands derived from state, in strict priority order.
//!          moonwake_cancel()           — the only thread-safe entry point (atomic generation bump).
//! Outputs: commands written into a caller-provided array; borrowed pointers valid until the next call.
//!
//! Priority of emitted commands (never reordered):
//!   1. generation change + its consequences (provider_cancel, audio_stop, overlay_clear)
//!   2. rejections (bounded ring)
//!   3. capture-rate change
//!   4. action progression (confirm request / input slice / done)
//!   5. observation
//! Control commands are *state flags*, not queued messages: they cannot be lost or duplicated under saturation.
const std = @import("std");
const abi = @import("abi.zig");
const damage = @import("damage.zig");
const elements = @import("elements.zig");
const policy = @import("policy.zig");
const context = @import("context.zig");
const cursor_mod = @import("cursor.zig");
const Rect = abi.Rect;
const Command = abi.Command;
pub const Cmd = abi.Cmd;

const config = @import("config.zig");
pub const max_text = config.max_text;
const engine_feed = @import("engine_feed.zig");
const engine_classify = @import("engine_classify.zig");
const engine_actions = @import("engine_actions.zig");
const engine_poll = @import("engine_poll.zig");
const engine_observe = @import("engine_observe.zig");
const engine_ax_cover = @import("engine_ax_cover.zig");
pub const self_press = @import("engine_self_press.zig");
pub const max_frame_rects = 1024; // beyond this, a frame is treated as full-screen damage (bounded work)
pub const max_subsume = 64;
pub const max_win_rects = 64;
/// Lanes per containment chunk of the accessibility cover test.
pub const cover_chunk = 32;
comptime {
    std.debug.assert(max_win_rects % cover_chunk == 0 and max_win_rects <= 64);
}
const scratch_rects = 64;
pub const max_hash_bytes = 4096;
pub const no_deadline: u64 = std.math.maxInt(u64);

const ActState = enum(u8) { queued, awaiting_confirm, confirmed, awaiting_result };

pub const Action = struct {
    p: abi.Propose,
    text: [max_text]u8,
    text_len: u16,
    sent: u16, // text bytes already posted
    state: ActState,
    committed: bool, // first slice posted: preconditions are no longer re-checked
    deadline: u64,
    /// ax_press: target identity, generation and invalidation epoch captured at dispatch (engine_self_press.zig).
    ax_ticket: self_press.Ticket = .{},
};

const Inflight = struct { id: u64, deadline: u64 };
const PendingReject = struct { id: u64, reason: u32, detail: u32 = 0 };

// ---- revision 2 scheduler (ConfigFlag.sched_*). Every change is classified when it is fed:
//   trigger : starts (or joins) the pending observation window
//   noise   : updates local state only; rides along with the next observation, or waits at most noise_refresh_ns
//   urgent  : inside a watched interest; observed within two capture frames
pub const Class = enum(u8) { noise, trigger, urgent };

/// Recurrence detector entry for one change source (a damage rect's tile range, or an AX element's content).
const Recur = struct {
    key: u64 = 0,
    last: u64 = 0, // 0 = free
    interval: u64 = 0,
    hits: u8 = 0,
    cont: bool = false, // last interval was <= cont_max (animation, streaming output, typing)
    open: bool = false, // noise from this source was suppressed and the burst has not ended yet
};
const n_recur = 32;
/// Changes of one source closer together than this are a continuous burst.
pub const cont_max: u64 = 250 * abi.ns_per_ms;
pub const periodic_max: u64 = 2000 * abi.ns_per_ms; // slowest period treated as periodic noise
pub const max_interests = 16;

/// Local verification of the last completed action (sched_plan).
pub const Verify = struct {
    id: u64,
    target: u64,
    rect: Rect,
    has_rect: bool,
    start: u64,
    effect: u64 = 0, // first matching change (0 = none yet)
    last: u64 = 0, // latest matching change
    ax_confirmed: bool = false, // confirmed by fresh semantic AX / focus / window evidence
};

pub const Engine = struct {
    cfg: abi.Config,
    mem_size: usize,
    shared_gen: std.atomic.Value(u32) align(64) = .init(0), // written by moonwake_cancel from any thread
    gen: u32 = 0,
    seq: u64 = 1, // world version; 0 is reserved for "unconditioned"
    now: u64 = 0,

    session: bool = false,
    takeover: bool = false,
    /// Categories the user's own instruction asked for (policy.intentCats); read by the automatic approval mode.
    intent_cats: u32 = 0,
    /// Verified self-induced presses (engine_self_press.zig): damage they explain is spared an AX strike.
    self_press: self_press.Ring = .{},
    /// Strikes and audit counts of the latest AX verification, applied once when its observation completes.
    ax_fx: engine_ax_cover.Effects = .{},

    tiles: damage.TileMap,
    scratch: []damage.TRect,
    store: elements.Store,
    ax_change_ver: u64 = 0, // seq of the latest AX change
    ax_sent_ver: u64 = 0, // AX delta sent through this seq
    /// Distinct damage rects since the last observation (for rect-level AX cover). Overflow: tile-level only.
    win: [max_win_rects]Rect = undefined,
    /// Edges of win[0..n_win] in structure-of-arrays form (written by axCoverVerify): the vector lanes of the AX
    /// cover test. Zeroed at create so lanes at or past n_win always hold defined values.
    win_x0: [max_win_rects]i64 = @splat(0),
    win_y0: [max_win_rects]i64 = @splat(0),
    win_x1: [max_win_rects]i64 = @splat(0),
    win_y1: [max_win_rects]i64 = @splat(0),
    /// Monotonic causal order at which each win[i] rect first arrived.
    win_order: [max_win_rects]u64 = @splat(0),
    ax_order: u64 = 0,
    n_win: u32 = 0,
    win_overflow: bool = false,
    subsume: [max_subsume]Rect = undefined,
    n_subsume: u32 = 0,
    subsume_overflow: bool = false,
    pending_first: u64 = 0, // now of the first unobserved change (0 = none)
    pending_last: u64 = 0,

    obs_next: u64 = 1,
    inflight: []Inflight,
    n_inflight: u32 = 0,
    tokens_milli: i64 = 0,
    refill_t: u64 = 0,
    budget_retry_at: u64 = 0, // earliest time a budget-blocked observation can be afforded
    req_keyframe: bool = false,
    req_ax_full: bool = false,
    req_zoom: ?Rect = null,

    // state-derived control commands
    pend_gen: ?abi.GenChanged = null,
    pend_provider_cancel: bool = false,
    pend_audio_stop: bool = false,
    pend_overlay_clear: bool = false,
    pend_ax_resync: bool = false,
    capture_sent: u64 = no_deadline, // unknown
    active_until: u64 = 0,

    // revision 2 scheduler state (untouched by the revision 1 configuration)
    noise_first: u64 = 0, // now of the first deferred noise change (0 = none)
    foreign_first: u64 = 0, // now of the first non-noise change not caused by the agent's own plan (0 = none)
    urgent_first: u64 = 0, // now of the first change in a watched region (0 = none)
    recur: [n_recur]Recur = @splat(.{}),
    interests: [max_interests]abi.Interest = undefined,
    n_interest: u32 = 0,
    verify: ?Verify = null,
    last_target: Rect = .{}, // target region of the last posted action (its effects are never noise)
    last_post: u64 = 0, // now of the last post_input
    last_trigger: u64 = 0, // now of the last non-noise classified change

    actions: []Action,
    act_head: u32 = 0,
    act_len: u32 = 0,
    rejects: []PendingReject,
    rej_head: u32 = 0,
    rej_len: u32 = 0,

    // snapshot-bound focus state, provider capability flags, and bounded task context
    focus_pid: i32 = 0,
    focus_window_id: u64 = 0,
    focus_ver: u64 = 0,
    provider_flags: u32 = abi.ProviderCapFlag.accepts_images | abi.ProviderCapFlag.supports_crops,
    ctx: context.Context = .{},

    // independent logical agent cursor, tracked window geometry, and explicit foreground authorization
    cursor: cursor_mod.Cursor = .{},
    windows: cursor_mod.WindowTable = .{},
    fg_auth_until: u64 = 0,
    fg_auth_window: u64 = 0,
    active_lane: u32 = abi.ExecLane.none,
    active_window_id: u64 = 0,
    active_target_rect: Rect = .{},

    stats: abi.Stats = .{},

    // ------------------------------------------------------------ layout

    pub const Layout = struct {
        total: usize,
        engine: usize,
        dirty: usize,
        seq: usize,
        scratch: usize,
        elems: usize,
        live: usize,
        index: usize,
        free: usize,
        removals: usize,
        actions: usize,
        rejects: usize,
        inflight: usize,
    };

    pub fn layout(c: *const abi.Config) ?Layout {
        if (!config.validate(c)) return null;
        const tx = (c.display_w + c.tile_px - 1) / c.tile_px;
        const ty = (c.display_h + c.tile_px - 1) / c.tile_px;
        var off: usize = 0;
        var l: Layout = undefined;
        inline for (.{
            .{ "engine", Engine, 1 },
            .{ "dirty", u64, 2 * damage.TileMap.words(tx, ty) },
            .{ "seq", u64, @as(usize, tx) * ty },
            .{ "scratch", damage.TRect, scratch_rects },
            .{ "elems", elements.Element, c.max_elements },
            .{ "live", bool, c.max_elements },
            .{ "index", u32, elements.Store.indexLen(c.max_elements) },
            .{ "free", u32, c.max_elements },
            .{ "removals", elements.Store.Removal, c.max_removals },
            .{ "actions", Action, c.max_actions },
            .{ "rejects", PendingReject, c.max_actions * 2 },
            .{ "inflight", Inflight, c.max_inflight_obs },
        }) |f| {
            off = std.mem.alignForward(usize, off, @alignOf(f[1]));
            @field(l, f[0]) = off;
            off += @sizeOf(f[1]) * @as(usize, f[2]);
        }
        l.total = off;
        return l;
    }

    pub fn create(c: *const abi.Config, mem: []u8) error{ Invalid, NoMem }!*Engine {
        const l = layout(c) orelse return error.Invalid;
        if (mem.len < l.total or !std.mem.isAligned(@intFromPtr(mem.ptr), 64)) return error.NoMem;
        const base = mem.ptr;
        const tx = (c.display_w + c.tile_px - 1) / c.tile_px;
        const ty = (c.display_h + c.tile_px - 1) / c.tile_px;
        const e: *Engine = @ptrCast(@alignCast(base + l.engine));
        e.* = .{
            .cfg = c.*,
            .mem_size = l.total,
            .tiles = damage.TileMap.init(c.display_w, c.display_h, c.tile_px, slice(u64, base + l.dirty, 2 * damage.TileMap.words(tx, ty)), slice(u64, base + l.seq, @as(usize, tx) * ty)),
            .scratch = slice(damage.TRect, base + l.scratch, scratch_rects),
            .store = undefined,
            .inflight = slice(Inflight, base + l.inflight, c.max_inflight_obs),
            .actions = slice(Action, base + l.actions, c.max_actions),
            .rejects = slice(PendingReject, base + l.rejects, c.max_actions * 2),
        };
        e.store.init(
            slice(elements.Element, base + l.elems, c.max_elements),
            slice(bool, base + l.live, c.max_elements),
            slice(u32, base + l.index, elements.Store.indexLen(c.max_elements)),
            slice(u32, base + l.free, c.max_elements),
            slice(elements.Store.Removal, base + l.removals, c.max_removals),
        );
        e.tokens_milli = @as(i64, c.token_burst) * 1000;
        e.stats.memory_used = l.total;
        return e;
    }

    pub fn slice(comptime T: type, p: [*]u8, n: usize) []T {
        const tp: [*]T = @ptrCast(@alignCast(p));
        return tp[0..n];
    }

    // ------------------------------------------------------------ time and generation

    pub fn advance(e: *Engine, now: u64) void {
        // Monotonic clamp: a clock that goes backwards never moves engine time backwards.
        if (now > e.now) e.now = now;
        // Adopt asynchronous cancels (moonwake_cancel) at the boundary of every call.
        const g = e.shared_gen.load(.acquire);
        if (g != e.gen) e.applyGen(g, abi.GenReason.cancel_async);
    }

    pub fn bumpGen(e: *Engine, reason: u32) void {
        const g = e.shared_gen.fetchAdd(1, .acq_rel) +% 1;
        e.applyGen(g, reason);
    }

    pub fn applyGen(e: *Engine, g: u32, reason: u32) void {
        e.gen = g;
        const flushed = e.act_len;
        e.act_len = 0;
        e.act_head = 0;
        e.n_inflight = 0; // provider cancel makes in-flight observations moot
        e.verify = null; // the verified action's plan was flushed
        const prev_flushed = if (e.pend_gen) |p| p.flushed else 0;
        const keep_reason = if (e.pend_gen) |p|
            (p.reason == abi.GenReason.takeover or p.reason == abi.GenReason.conflict) and
                (reason == abi.GenReason.cancel_async or reason == abi.GenReason.cancel_event)
        else
            false;
        e.pend_gen = .{ .reason = if (keep_reason) e.pend_gen.?.reason else reason, .flushed = prev_flushed + flushed };
        e.pend_provider_cancel = true;
        e.pend_audio_stop = true;
        e.pend_overlay_clear = true;
        e.active_lane = abi.ExecLane.none;
        e.active_window_id = 0;
        e.active_target_rect = .{};
        e.cursor.cancel(g);
        e.ctx.markObsoleteBefore(g);
        e.stats.gen = g;
    }

    // ------------------------------------------------------------ feed

    // Members implemented in part files; call sites are unchanged.
    pub const feed = engine_feed.feed;
    pub const noteChange = engine_feed.noteChange;
    pub const apply = engine_feed.apply;
    pub const classifying = engine_classify.classifying;
    pub const noteClass = engine_classify.noteClass;
    pub const interestFrame = engine_classify.interestFrame;
    pub const interestClass = engine_classify.interestClass;
    pub const isOwnEffect = engine_classify.isOwnEffect;
    pub const classifyRect = engine_classify.classifyRect;
    pub const classifyAx = engine_classify.classifyAx;
    pub const noteForeign = engine_classify.noteForeign;
    pub const recurClass = engine_classify.recurClass;
    pub const burstEnds = engine_classify.burstEnds;
    pub const continuousNoiseActive = engine_classify.continuousNoiseActive;
    pub const startVerify = engine_classify.startVerify;
    pub const effectNote = engine_classify.effectNote;
    pub const verifyStep = engine_classify.verifyStep;
    pub const finishVerify = engine_classify.finishVerify;
    pub const agentActing = engine_actions.agentActing;
    pub const head = engine_actions.head;
    pub const popAction = engine_actions.popAction;
    pub const reject = engine_actions.reject;
    pub const pushNotice = engine_actions.pushNotice;
    pub const pushDone = engine_actions.pushDone;
    pub const propose = engine_actions.propose;
    pub const actionLane = engine_actions.actionLane;
    pub const currentActiveLane = engine_actions.currentActiveLane;
    pub const isForegroundAuthorized = engine_actions.isForegroundAuthorized;
    pub const inputConflictsWithBackground = engine_actions.inputConflictsWithBackground;
    pub const cursorInteractionFor = engine_actions.cursorInteractionFor;
    pub const check = engine_actions.check;
    pub const needsConfirm = engine_actions.needsConfirm;
    pub const needsForegroundAuth = engine_actions.needsForegroundAuth;
    pub const poll = engine_poll.poll;
    pub const pollInto = engine_poll.pollInto;
    pub const drainNotices = engine_poll.drainNotices;
    pub const cmd = engine_poll.cmd;
    pub const postOf = engine_poll.postOf;
    pub const timeouts = engine_poll.timeouts;
    pub const wantedCapture = engine_poll.wantedCapture;
    pub const refill = engine_poll.refill;
    pub const tokensFor = engine_poll.tokensFor;
    pub const keyframeTokens = engine_poll.keyframeTokens;
    pub const observe = engine_observe.observe;
    pub const dueV2 = engine_observe.dueV2;
    pub const planExecuting = engine_observe.planExecuting;
    pub const strike_limit = engine_ax_cover.strike_limit;
    pub const struckEl = engine_ax_cover.struckEl;
    pub const describes = engine_ax_cover.describes;
    pub const axCoverVerify = engine_ax_cover.axCoverVerify;
    pub const commitAxEffects = engine_ax_cover.commitEffects;
    pub const isCosmetic = engine_ax_cover.isCosmetic;
    pub const axCoverOn = engine_ax_cover.axCoverOn;
    pub const impliedDamage = engine_ax_cover.impliedDamage;
    pub const noteRect = engine_ax_cover.noteRect;
    pub const intersectsPub = engine_ax_cover.intersectsPub;
    pub const intersects = engine_ax_cover.intersects;
    pub const containsRect = engine_ax_cover.containsRect;
    pub const axCover = engine_ax_cover.axCover;
    pub const resetPending = engine_ax_cover.resetPending;
    pub const statsSnapshot = engine_ax_cover.statsSnapshot;
};

/// Actions aimed at a screen point: their target pixels or window bounds must be fresh since the plan's observation.
pub fn isSpatial(kind: u32) bool {
    return kind == abi.ActionKind.click or kind == abi.ActionKind.double_click or kind == abi.ActionKind.scroll or
        kind == abi.ActionKind.drag or kind == abi.ActionKind.bg_click or kind == abi.ActionKind.bg_double_click or
        kind == abi.ActionKind.bg_scroll;
}

pub fn contains(r: Rect, x: i32, y: i32) bool {
    return @as(i64, x) >= r.x and @as(i64, y) >= r.y and @as(i64, x) < @as(i64, r.x) + r.w and @as(i64, y) < @as(i64, r.y) + r.h;
}

test {
    _ = engine_feed;
    _ = engine_classify;
    _ = engine_actions;
    _ = engine_poll;
    _ = engine_observe;
    _ = engine_ax_cover;
    _ = self_press;
}
