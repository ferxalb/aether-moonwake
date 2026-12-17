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
const Cmd = abi.Cmd;

const config = @import("config.zig");
pub const max_text = config.max_text;
pub const max_frame_rects = 1024; // beyond this, a frame is treated as full-screen damage (bounded work)
const max_subsume = 64;
const max_win_rects = 64;
const scratch_rects = 64;
const max_hash_bytes = 4096;
pub const no_deadline: u64 = std.math.maxInt(u64);

const ActState = enum(u8) { queued, awaiting_confirm, confirmed, awaiting_result };

const Action = struct {
    p: abi.Propose,
    text: [max_text]u8,
    text_len: u16,
    sent: u16, // text bytes already posted
    state: ActState,
    committed: bool, // first slice posted: preconditions are no longer re-checked
    deadline: u64,
};

const Inflight = struct { id: u64, deadline: u64 };
const PendingReject = struct { id: u64, reason: u32, detail: u32 = 0 };

// ---- revision 2 scheduler (ConfigFlag.sched_*). Every change is classified when it is fed:
//   trigger : starts (or joins) the pending observation window
//   noise   : updates local state only; rides along with the next observation, or waits at most noise_refresh_ns
//   urgent  : inside a watched interest; observed within two capture frames
const Class = enum(u8) { noise, trigger, urgent };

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
const cont_max: u64 = 250 * abi.ns_per_ms;
const periodic_max: u64 = 2000 * abi.ns_per_ms; // slowest period treated as periodic noise
const max_interests = 16;

/// Local verification of the last completed action (sched_plan).
const Verify = struct {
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

    tiles: damage.TileMap,
    scratch: []damage.TRect,
    store: elements.Store,
    ax_change_ver: u64 = 0, // seq of the latest AX change
    ax_sent_ver: u64 = 0, // AX delta sent through this seq
    /// Distinct damage rects since the last observation (for rect-level AX cover). Overflow: tile-level only.
    win: [max_win_rects]Rect = undefined,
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

    fn slice(comptime T: type, p: [*]u8, n: usize) []T {
        const tp: [*]T = @ptrCast(@alignCast(p));
        return tp[0..n];
    }

    // ------------------------------------------------------------ time and generation

    fn advance(e: *Engine, now: u64) void {
        // Monotonic clamp: a clock that goes backwards never moves engine time backwards.
        if (now > e.now) e.now = now;
        // Adopt asynchronous cancels (moonwake_cancel) at the boundary of every call.
        const g = e.shared_gen.load(.acquire);
        if (g != e.gen) e.applyGen(g, abi.GenReason.cancel_async);
    }

    fn bumpGen(e: *Engine, reason: u32) void {
        const g = e.shared_gen.fetchAdd(1, .acq_rel) +% 1;
        e.applyGen(g, reason);
    }

    fn applyGen(e: *Engine, g: u32, reason: u32) void {
        e.gen = g;
        const flushed = e.act_len;
        e.act_len = 0;
        e.act_head = 0;
        e.n_inflight = 0; // provider cancel makes in-flight observations moot
        e.verify = null; // the verified action's plan was flushed
        const prev_flushed = if (e.pend_gen) |p| p.flushed else 0;
        e.pend_gen = .{ .reason = reason, .flushed = prev_flushed + flushed };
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

    pub fn feed(e: *Engine, now: u64, evs: []const abi.Event, accepted: *u32) abi.Status {
        e.advance(now);
        var status: abi.Status = .ok;
        for (evs, 0..) |*ev, i| {
            const st = e.apply(ev);
            e.stats.events += 1;
            switch (st) {
                .ok => {},
                .invalid => {
                    e.stats.events_invalid += 1;
                    status = .invalid; // keep going: one bad event must not drop the rest
                },
                else => {
                    accepted.* = @intCast(i);
                    return st;
                },
            }
        }
        accepted.* = @intCast(evs.len);
        return status;
    }

    fn noteChange(e: *Engine) void {
        if (e.pending_first == 0) e.pending_first = @max(e.now, 1);
        e.pending_last = e.now;
    }

    fn apply(e: *Engine, ev: *const abi.Event) abi.Status {
        switch (ev.kind) {
            abi.Ev.frame => {
                const f = ev.u.frame;
                if (f.status != abi.FrameStatus.complete) {
                    if (f.status == abi.FrameStatus.idle) e.stats.frames_idle += 1;
                    return if (f.status <= abi.FrameStatus.stopped) .ok else .invalid;
                }
                if (f.n_rects == 0) return .ok;
                e.seq += 1;
                const v2 = e.classifying();
                var cls: ?Class = null;
                if (f.n_rects > max_frame_rects) {
                    const full: Rect = .{ .x = 0, .y = 0, .w = @intCast(e.cfg.display_w), .h = @intCast(e.cfg.display_h) };
                    e.tiles.mark(full, e.seq);
                    e.win_overflow = true;
                    if (v2) cls = e.classifyRect(full);
                } else {
                    const rp = f.rects orelse return .invalid;
                    for (rp[0..f.n_rects]) |r| {
                        e.tiles.mark(r, e.seq);
                        e.noteRect(r);
                        if (v2) if (e.classifyRect(r)) |c| {
                            cls = if (cls) |o| @enumFromInt(@max(@intFromEnum(o), @intFromEnum(c))) else c;
                        };
                    }
                }
                if (!v2) {
                    if (e.tiles.dirty_count > 0) e.noteChange();
                } else if (cls) |c| e.noteClass(c);
                return .ok;
            },
            abi.Ev.ax_upsert => {
                const u = ev.u.ax;
                if (u.id == 0 or (u.label.len > 0 and u.label.ptr == null) or (u.value.len > 0 and u.value.ptr == null)) return .invalid;
                var bounded = u;
                if (bounded.label.len > max_hash_bytes) bounded.label.len = max_hash_bytes;
                if (bounded.value.len > max_hash_bytes) bounded.value.len = max_hash_bytes;
                const old_frame: ?Rect = if (e.store.get(u.id)) |el| el.frame else null;
                const ch = e.store.upsert(bounded, e.seq + 1);
                if (ch.full) {
                    e.stats.ax_overflow += 1;
                    e.pend_ax_resync = true; // host should prune / resend the focused subtree
                    return .full;
                }
                if (!ch.geometry and !ch.content) return .ok;
                e.seq += 1;
                e.ax_change_ver = e.seq;
                const struck = if (e.store.get(u.id)) |el| struckEl(el) and e.cfg.flags & abi.ConfigFlag.trust_ax == 0 else false;
                if (ch.content and !ch.geometry and u.flags & abi.AxFlag.authoritative != 0 and u.flags & abi.AxFlag.secure == 0) {
                    if (e.n_subsume < max_subsume) {
                        e.subsume[e.n_subsume] = u.frame;
                        e.n_subsume += 1;
                    } else e.subsume_overflow = true;
                }
                if (e.axCoverOn()) {
                    // AX-implied damage: pixels of elements AX does not describe must reach the model as pixels even
                    // if the frame damage arrived earlier and was attributed to an authoritative element below.
                    const described = u.flags & abi.AxFlag.authoritative != 0 and u.flags & abi.AxFlag.secure == 0 and !struck;
                    // A struck element's content claims are not evidence of anything: its real pixel changes arrive
                    // as frame damage, which a struck element never covers. Implying damage from its AX would let a
                    // host that keeps "changing" a large element force pixels (and stale-reject every action) forever.
                    if (!described and !(struck and ch.content and !ch.geometry)) e.impliedDamage(u.frame);
                    if (ch.geometry) if (old_frame) |f| e.impliedDamage(f); // area revealed by a move
                }
                if (e.classifying()) {
                    e.noteClass(e.classifyAx(u.id, u.frame, ch.content and !ch.geometry));
                } else e.noteChange();
                e.stats.elements = e.store.count;
                return .ok;
            },
            abi.Ev.ax_remove => {
                if (ev.u.ax_id.id == 0) return .invalid;
                const old_frame: ?Rect = if (e.store.get(ev.u.ax_id.id)) |el| el.frame else null;
                if (e.store.remove(ev.u.ax_id.id, e.seq + 1)) {
                    e.seq += 1;
                    e.ax_change_ver = e.seq;
                    if (e.axCoverOn()) e.impliedDamage(old_frame.?); // area revealed by the removal
                    if (e.classifying()) e.noteClass(e.classifyAx(ev.u.ax_id.id, old_frame.?, false)) else e.noteChange();
                    e.stats.elements = e.store.count;
                }
                return .ok;
            },
            abi.Ev.ax_reset => {
                e.seq += 1;
                e.store.clear(e.seq);
                e.ax_change_ver = e.seq;
                e.stats.elements = 0;
                e.noteChange();
                return .ok;
            },
            abi.Ev.user_input => {
                const inp = ev.u.input;
                if (!e.session or e.takeover) return .ok;
                // Emergency cancellation always wins immediately, regardless of lane or activity.
                if (inp.flags & abi.UserInputFlag.emergency != 0) {
                    e.takeover = true;
                    e.stats.takeover += 1;
                    e.bumpGen(abi.GenReason.takeover);
                    return .ok;
                }
                if (!e.agentActing()) return .ok;
                if (e.cfg.flags & abi.ConfigFlag.background_first == 0) {
                    // Legacy mode: any human input while acting triggers takeover.
                    e.takeover = true;
                    e.stats.takeover += 1;
                    e.bumpGen(abi.GenReason.takeover);
                    return .ok;
                }
                // Background-first mode: conflict-aware interruption.
                const lane = e.currentActiveLane();
                if (lane == abi.ExecLane.foreground_shared or lane == abi.ExecLane.none) {
                    // Strict human priority during shared foreground control.
                    e.takeover = true;
                    e.stats.takeover += 1;
                    e.bumpGen(abi.GenReason.takeover);
                    return .ok;
                }
                // Background lane (semantic or window-targeted): interrupt only on conflict or uncertain context.
                if (e.inputConflictsWithBackground(inp)) {
                    e.takeover = true;
                    e.stats.takeover += 1;
                    e.bumpGen(abi.GenReason.conflict);
                }
                return .ok;
            },
            abi.Ev.resume_agent => {
                if (e.takeover) {
                    e.takeover = false;
                    e.req_keyframe = true; // the model's picture is stale after a human interlude
                }
                return .ok;
            },
            abi.Ev.cancel => {
                e.bumpGen(abi.GenReason.cancel_event);
                return .ok;
            },
            abi.Ev.session => {
                const active = ev.u.session.active != 0;
                if (active == e.session) return .ok;
                e.session = active;
                e.n_interest = 0;
                e.verify = null;
                if (active) {
                    e.takeover = false;
                    e.req_keyframe = true;
                    e.req_ax_full = true;
                } else {
                    e.bumpGen(abi.GenReason.cancel_event);
                    e.active_until = 0;
                    e.recur = @splat(.{});
                    e.windows.clear();
                    e.fg_auth_until = 0;
                    e.fg_auth_window = 0;
                    e.resetPending();
                    e.req_keyframe = false;
                    e.req_ax_full = false;
                    e.req_zoom = null;
                }
                return .ok;
            },
            abi.Ev.action_propose => return e.propose(ev.u.propose),
            abi.Ev.action_result => {
                const a = e.head() orelse return .invalid;
                const r = ev.u.result;
                if (a.p.action_id != r.action_id or a.state != .awaiting_result) return .invalid;
                if (r.ok == 0) {
                    e.reject(a.p.action_id, abi.RejectReason.failed);
                    e.popAction();
                    if (e.act_len == 0) e.cursor.setIdle(e.gen);
                } else if (a.sent < a.text_len) {
                    a.state = .confirmed; // more slices to post
                } else if (e.cfg.flags & abi.ConfigFlag.sched_plan != 0) {
                    e.startVerify(a);
                    e.popAction();
                    if (e.act_len == 0) e.cursor.setIdle(e.gen);
                } else {
                    e.pushDone(a.p.action_id);
                    e.popAction();
                    e.active_until = e.now + 2 * e.cfg.settle_ns;
                    if (e.act_len == 0) e.cursor.setIdle(e.gen);
                }
                return .ok;
            },
            abi.Ev.confirm => {
                const a = e.head() orelse return .invalid;
                const c = ev.u.confirm;
                if (a.p.action_id != c.action_id or a.state != .awaiting_confirm) return .invalid;
                if (c.approved != 0) {
                    a.state = .confirmed;
                } else {
                    const rej_reason = if (e.cfg.flags & abi.ConfigFlag.background_first != 0 and
                        actionLane(a.p.kind) == abi.ExecLane.foreground_shared and !e.isForegroundAuthorized(a.p.window_id))
                        abi.RejectReason.foreground_required
                    else
                        abi.RejectReason.denied;
                    e.reject(a.p.action_id, rej_reason);
                    e.popAction();
                    if (e.act_len == 0) e.cursor.setIdle(e.gen);
                }
                return .ok;
            },
            abi.Ev.obs_ack => {
                const id = ev.u.ack.obs_id;
                for (e.inflight[0..e.n_inflight], 0..) |f, i| {
                    if (f.id == id) {
                        e.inflight[i] = e.inflight[e.n_inflight - 1];
                        e.n_inflight -= 1;
                        return .ok;
                    }
                }
                return .invalid;
            },
            abi.Ev.obs_request => {
                const r = ev.u.request;
                switch (r.what) {
                    abi.ObsReq.keyframe => e.req_keyframe = true,
                    abi.ObsReq.ax_full => e.req_ax_full = true,
                    abi.ObsReq.zoom => {
                        if (r.rect.w <= 0 or r.rect.h <= 0) return .invalid;
                        e.req_zoom = r.rect;
                    },
                    else => return .invalid,
                }
                return .ok;
            },
            abi.Ev.interest => {
                const it = ev.u.interest;
                switch (it.mode) {
                    abi.InterestMode.clear_all => e.n_interest = 0,
                    abi.InterestMode.watch, abi.InterestMode.ignore => {
                        if (it.elem == 0 and (it.rect.w <= 0 or it.rect.h <= 0)) return .invalid;
                        if (e.n_interest == max_interests) return .full;
                        e.interests[e.n_interest] = it;
                        e.n_interest += 1;
                    },
                    abi.InterestMode.remove => {
                        var i: u32 = 0;
                        while (i < e.n_interest) : (i += 1) {
                            const x = e.interests[i];
                            if (x.elem == it.elem and std.meta.eql(x.rect, it.rect)) break;
                        } else return .invalid;
                        e.interests[i] = e.interests[e.n_interest - 1];
                        e.n_interest -= 1;
                    },
                    else => return .invalid,
                }
                e.stats.interests = e.n_interest;
                return .ok;
            },
            abi.Ev.focus => {
                const f = ev.u.focus;
                if (f.pid != e.focus_pid or f.window_id != e.focus_window_id) {
                    e.seq += 1;
                    e.focus_pid = f.pid;
                    e.focus_window_id = f.window_id;
                    e.focus_ver = e.seq;
                    if (e.verify != null) e.effectNote(.{}, 0, .trigger, true);
                    if (e.session) {
                        // In background-first mode, focus changes do not force a keyframe while background actions execute.
                        if (e.cfg.flags & abi.ConfigFlag.background_first == 0 or
                            e.currentActiveLane() == abi.ExecLane.foreground_shared)
                        {
                            e.req_keyframe = true;
                            e.noteChange();
                        }
                    }
                }
                return .ok;
            },
            abi.Ev.speech_onset => {
                // Voice barge-in: stops audio playback and cancels the current model
                // response immediately, WITHOUT cancelling in-flight desktop actions or raising takeover.
                if (ev.u.speech_onset.active != 0) {
                    e.pend_audio_stop = true;
                    e.pend_provider_cancel = true;
                }
                return .ok;
            },
            abi.Ev.correction => {
                const c = ev.u.correction;
                if (c.text.len > 0 and c.text.ptr == null) return .invalid;
                e.bumpGen(abi.GenReason.correction);
                if (c.text.len > 0) {
                    e.ctx.push(e.now, e.gen, context.TurnRole.correction, c.text.slice());
                }
                if (e.session and c.mode == 0) {
                    e.takeover = false;
                    e.req_keyframe = true;
                    e.noteChange();
                }
                return .ok;
            },
            abi.Ev.provider_caps => {
                const pc = ev.u.provider_caps;
                e.provider_flags = pc.flags;
                if (pc.patch_px >= 8 and pc.patch_px <= 1024) e.cfg.patch_px = pc.patch_px;
                if (pc.keyframe_token_cap > 0) e.cfg.keyframe_token_cap = pc.keyframe_token_cap;
                if (pc.token_budget_per_min > 0) e.cfg.token_budget_per_min = pc.token_budget_per_min;
                return .ok;
            },
            abi.Ev.window_state => {
                const ws = ev.u.window_state;
                if (ws.window_id == 0) return .invalid;
                const res = e.windows.upsert(ws, e.seq + 1);
                if (res.changed) {
                    e.seq += 1;
                    if (e.verify != null) e.effectNote(ws.bounds, 0, .trigger, true);
                    // Update cursor window-relative coordinates if tracking this window.
                    if (e.cursor.state.window_id == ws.window_id) {
                        if (ws.flags & (abi.WindowFlag.closed | abi.WindowFlag.off_workspace) != 0) {
                            e.cursor.state.visible = 0;
                            e.cursor.dirty = true;
                        } else {
                            e.cursor.updateWindowCoords(ws.bounds);
                        }
                    }
                }
                return .ok;
            },
            abi.Ev.foreground_auth => {
                const fa = ev.u.foreground_auth;
                if (fa.authorized != 0) {
                    const dur = if (fa.duration_ns == 0) 30 * std.time.ns_per_s else fa.duration_ns;
                    e.fg_auth_until = e.now +| dur;
                    e.fg_auth_window = fa.window_id;
                } else {
                    e.fg_auth_until = 0;
                    e.fg_auth_window = 0;
                }
                return .ok;
            },
            else => return .invalid,
        }
    }

    // ------------------------------------------------------------ change classification

    /// Classification runs only with a revision 2 strategy or an interest set; otherwise every change triggers as
    /// in revision 1 and none of this code is reached.
    fn classifying(e: *const Engine) bool {
        return e.cfg.flags & abi.ConfigFlag.sched_v2 != 0 or e.n_interest > 0;
    }

    fn noteClass(e: *Engine, c: Class) void {
        switch (c) {
            .noise => {
                if (e.noise_first == 0) e.noise_first = @max(e.now, 1);
                e.stats.noise_changes += 1;
            },
            .trigger => e.noteChange(),
            .urgent => {
                e.noteChange();
                if (e.urgent_first == 0) e.urgent_first = @max(e.now, 1);
            },
        }
    }

    fn interestFrame(e: *const Engine, it: abi.Interest) ?Rect {
        if (it.elem == 0) return it.rect;
        const el = e.store.get(it.elem) orelse return null;
        return el.frame;
    }

    /// Interest verdict for a change at `r` (or of element `id`): watched changes are urgent; changes wholly inside an
    /// ignored region are noise. Watch wins over ignore.
    fn interestClass(e: *const Engine, r: Rect, id: u64) ?Class {
        var ignored = false;
        for (e.interests[0..e.n_interest]) |it| {
            const f = e.interestFrame(it) orelse continue;
            const hit = (id != 0 and it.elem == id) or intersects(f, r);
            if (!hit) continue;
            if (it.mode == abi.InterestMode.watch) return .urgent;
            if ((id != 0 and it.elem == id) or containsRect(f, r)) ignored = true;
        }
        return if (ignored) .noise else null;
    }

    /// The agent's own effects are never noise: changes at the target of the action being verified, or of the last
    /// action while the engine still considers the agent active.
    fn isOwnEffect(e: *const Engine, r: Rect, id: u64) bool {
        if (e.verify) |v| {
            if (id != 0 and id == v.target) return true;
            if (v.has_rect and intersects(v.rect, r)) return true;
            if (!v.has_rect) return true; // no locus (typed text, a key): any change while it settles may be its effect
        }
        return e.now < e.active_until and e.last_target.w > 0 and intersects(e.last_target, r);
    }

    fn classifyRect(e: *Engine, r: Rect) ?Class {
        const t = e.tiles.tileRange(r) orelse return null; // entirely off-display: no change
        const ic = e.interestClass(r, 0);
        const own = e.isOwnEffect(r, 0);
        const c: Class = ic orelse if (e.cfg.flags & abi.ConfigFlag.sched_noise == 0 or own) .trigger else blk: {
            const key = @as(u64, t[0]) | @as(u64, t[1]) << 16 | @as(u64, t[2]) << 32 | @as(u64, t[3]) << 48;
            break :blk e.recurClass(key);
        };
        e.noteForeign(c, own);
        e.effectNote(r, 0, c, false);
        return c;
    }

    fn classifyAx(e: *Engine, id: u64, frame: Rect, content_only: bool) Class {
        const ic = e.interestClass(frame, id);
        const own = e.isOwnEffect(frame, id);
        // Only content updates of an existing element can be periodic noise (a clock's text, a progress value);
        // creation, removal and geometry changes always trigger.
        const c: Class = ic orelse if (e.cfg.flags & abi.ConfigFlag.sched_noise == 0 or own or !content_only)
            .trigger
        else
            e.recurClass(elements.Store.hashIdPub(id) | 1 << 63);
        e.noteForeign(c, own);
        e.effectNote(frame, id, c, true);
        return c;
    }

    /// A change the agent's own plan did not cause bounds the plan hold: the hold is released max_staleness after
    /// the first such change, so the world moving under a plan is never hidden for the whole plan.
    fn noteForeign(e: *Engine, c: Class, own: bool) void {
        if (c != .noise) e.last_trigger = @max(e.now, 1);
        if (c != .noise and !own and e.foreign_first == 0) e.foreign_first = @max(e.now, 1);
    }

    /// Recurrence detector: a source is noise after its third change at a regular cadence (period within 1/8, or
    /// within one idle + one active capture interval of capture jitter) or within a continuous burst. Unknown sources
    /// always trigger; the table is bounded (LRU eviction), so a flood of distinct sources degrades to "trigger".
    fn recurClass(e: *Engine, key: u64) Class {
        const t = @max(e.now, 1);
        var slot: usize = 0;
        var oldest: u64 = std.math.maxInt(u64);
        const found = for (&e.recur, 0..) |*r, i| {
            if (r.last != 0 and r.key == key) {
                slot = i;
                break true;
            }
            if (r.last < oldest) {
                oldest = r.last;
                slot = i;
            }
        } else false;
        const r = &e.recur[slot];
        if (!found) {
            r.* = .{ .key = key, .last = t };
            return .trigger;
        }
        if (t <= r.last) return if (r.hits >= 2) .noise else .trigger; // same instant: several rects of one frame
        const dt = t - r.last;
        r.last = t;
        if (dt <= cont_max) {
            r.cont = true;
            r.hits +|= 1;
        } else {
            const tol = @max(r.interval / 8, e.cfg.capture_idle_ns +| e.cfg.capture_active_ns);
            const d = if (dt > r.interval) dt - r.interval else r.interval - dt;
            // only fast sources are periodic noise: a slow regular change (a status line the agent's own steps
            // update every few seconds) costs few observations and may be exactly what the task waits for
            if (!r.cont and r.interval != 0 and r.interval <= periodic_max and d <= tol) r.hits +|= 1 else r.hits = 0;
            r.cont = false;
            r.interval = dt;
        }
        if (r.hits >= 2) {
            r.open = r.cont;
            return .noise;
        }
        return .trigger;
    }

    /// The end of a suppressed continuous burst (a spinner stops, output stops streaming, typing pauses) is itself
    /// a change worth observing: it triggers, stamped at the burst's last change.
    fn burstEnds(e: *Engine, deadline: *u64) void {
        if (!e.session or e.cfg.flags & abi.ConfigFlag.sched_noise == 0) return;
        for (&e.recur) |*r| {
            if (!r.open) continue;
            if (!r.cont) {
                r.open = false;
                continue;
            }
            const end = r.last +| cont_max; // the same gap that makes a burst continuous ends it
            if (e.now >= end) {
                r.open = false;
                e.stats.burst_ends += 1;
                if (e.pending_first == 0) e.pending_first = r.last;
                e.pending_last = @max(e.pending_last, r.last);
            } else deadline.* = @min(deadline.*, end);
        }
    }

    fn continuousNoiseActive(e: *const Engine, deadline: *u64) bool {
        var any = false;
        for (e.recur) |r| {
            if (r.last == 0 or !r.cont or r.hits < 2) continue;
            const until = r.last +| cont_max;
            if (e.now < until) {
                any = true;
                deadline.* = @min(deadline.*, until);
            }
        }
        return any;
    }

    // ------------------------------------------------------------ local action verification

    fn startVerify(e: *Engine, a: *const Action) void {
        const p = a.p;
        var v: Verify = .{ .id = p.action_id, .target = p.target, .rect = .{}, .has_rect = false, .start = @max(e.now, 1) };
        if (p.target != 0) {
            if (e.store.get(p.target)) |el| {
                v.rect = el.frame;
                v.has_rect = true;
            }
        }
        const spatial = isSpatial(p.kind);
        if (!v.has_rect and spatial) {
            const ts: i32 = @intCast(e.cfg.tile_px);
            v.rect = .{ .x = p.x -| ts, .y = p.y -| ts, .w = 3 * ts, .h = 3 * ts };
            v.has_rect = true;
        }
        // The UI can react before the host reports the result (the result travels after the input is injected):
        // a triggering change since the post is the effect.
        if (e.last_post != 0 and e.last_trigger > e.last_post) {
            v.effect = e.last_trigger;
            v.last = e.last_trigger;
        }
        e.verify = v;
    }

    fn effectNote(e: *Engine, r: Rect, id: u64, c: Class, semantic: bool) void {
        const v = &(e.verify orelse return);
        // An action's effect is often away from its target (a click updates a status line, a list, a counter):
        // any triggering change while it settles counts; a change at the target counts even if classed noise.
        const hit = (id != 0 and id == v.target) or (v.has_rect and intersects(v.rect, r)) or c != .noise;
        if (!hit) return;
        if (v.effect == 0) v.effect = @max(e.now, 1);
        v.last = e.now;
        if (semantic) v.ax_confirmed = true;
    }

    /// Settle of an action's effect before the next action of the plan is posted: two active capture frames
    /// for pixel-only damage, or one active frame when confirmed by fresh semantic AX / focus / window evidence.
    fn verifyStep(e: *Engine, deadline: *u64) void {
        const v = e.verify orelse return;
        const settle = if (v.ax_confirmed) e.cfg.capture_active_ns else 2 * e.cfg.capture_active_ns;
        if (v.effect != 0) {
            // settled, or still changing one effect_timeout after it started (a spinner at the target): seen
            const done = @min(v.last +| settle, v.effect +| e.cfg.effect_timeout_ns);
            if (e.now >= done) return e.finishVerify(abi.EffectDetail.seen);
            deadline.* = @min(deadline.*, done);
        } else {
            if (e.now >= v.start +| e.cfg.effect_timeout_ns) return e.finishVerify(abi.EffectDetail.none);
            deadline.* = @min(deadline.*, v.start +| e.cfg.effect_timeout_ns);
        }
    }

    fn finishVerify(e: *Engine, detail: u32) void {
        const v = e.verify.?;
        e.verify = null;
        e.pushNotice(v.id, 0, detail);
        e.active_until = e.now + 2 * e.cfg.settle_ns;
        if (detail == abi.EffectDetail.seen) {
            e.stats.effects_seen += 1;
        } else {
            // The UI did not respond where the plan expected: the rest of the plan rests on a false premise.
            e.stats.effects_missing += 1;
            while (e.head()) |a| {
                e.reject(a.p.action_id, abi.RejectReason.no_effect);
                e.popAction();
            }
        }
    }

    fn agentActing(e: *const Engine) bool {
        return e.act_len > 0 or e.verify != null or e.now < e.active_until;
    }

    // ------------------------------------------------------------ actions

    fn head(e: *Engine) ?*Action {
        if (e.act_len == 0) return null;
        return &e.actions[e.act_head];
    }

    fn popAction(e: *Engine) void {
        e.act_head = @intCast((e.act_head + 1) % e.actions.len);
        e.act_len -= 1;
    }

    fn reject(e: *Engine, id: u64, reason: u32) void {
        e.pushNotice(id, reason, 0);
    }

    fn pushNotice(e: *Engine, id: u64, reason: u32, detail: u32) void {
        if (reason != 0) e.stats.actions_rejected += 1;
        if (reason == abi.RejectReason.stale) e.stats.actions_stale += 1;
        if (e.rej_len == e.rejects.len) {
            e.stats.rejects_dropped += 1; // bounded: the oldest notice is overwritten
            e.rej_head = @intCast((e.rej_head + 1) % e.rejects.len);
            e.rej_len -= 1;
        }
        const idx = (e.rej_head + e.rej_len) % e.rejects.len;
        e.rejects[idx] = .{ .id = id, .reason = reason, .detail = detail };
        e.rej_len += 1;
    }

    fn pushDone(e: *Engine, id: u64) void {
        // "done" shares the notice ring with rejections (reason 0 = done) to keep a single bounded path.
        e.pushNotice(id, 0, 0);
    }

    fn propose(e: *Engine, p: abi.Propose) abi.Status {
        if (p.action_id == 0 or p.kind == 0 or p.kind > abi.ActionKind.max or p.text.len > max_text or
            (p.text.len > 0 and p.text.ptr == null) or p.planned_at > e.seq)
        {
            e.reject(p.action_id, abi.RejectReason.invalid);
            return .invalid;
        }
        if (p.gen != e.gen) {
            e.reject(p.action_id, abi.RejectReason.cancelled);
            return .ok;
        }
        if (e.takeover or !e.session) {
            e.reject(p.action_id, abi.RejectReason.takeover);
            return .ok;
        }
        if (e.act_len == e.actions.len) {
            e.reject(p.action_id, abi.RejectReason.full);
            return .ok;
        }
        const a = &e.actions[(e.act_head + e.act_len) % e.actions.len];
        a.* = .{ .p = p, .text = undefined, .text_len = @intCast(p.text.len), .sent = 0, .state = .queued, .committed = false, .deadline = 0 };
        @memcpy(a.text[0..p.text.len], p.text.slice());
        a.p.text = .{};
        e.act_len += 1;
        return .ok;
    }

    fn actionLane(kind: u32) u32 {
        return switch (kind) {
            abi.ActionKind.ax_press, abi.ActionKind.set_value => abi.ExecLane.background_semantic,
            abi.ActionKind.bg_click, abi.ActionKind.bg_double_click, abi.ActionKind.bg_scroll, abi.ActionKind.bg_type, abi.ActionKind.bg_key => abi.ExecLane.background_window,
            abi.ActionKind.click, abi.ActionKind.double_click, abi.ActionKind.type_text, abi.ActionKind.key, abi.ActionKind.scroll, abi.ActionKind.move, abi.ActionKind.drag => abi.ExecLane.foreground_shared,
            else => abi.ExecLane.none,
        };
    }

    fn currentActiveLane(e: *const Engine) u32 {
        if (e.act_len > 0) return actionLane(e.actions[e.act_head].p.kind);
        if (e.active_lane != abi.ExecLane.none and (e.verify != null or e.now < e.active_until)) return e.active_lane;
        return abi.ExecLane.none;
    }

    fn isForegroundAuthorized(e: *const Engine, window_id: u64) bool {
        if (e.fg_auth_until == 0 or e.now >= e.fg_auth_until) return false;
        if (e.fg_auth_window != 0 and window_id != 0 and e.fg_auth_window != window_id) return false;
        return true;
    }

    /// True if human input conflicts with the currently executing background operation or its context is uncertain.
    fn inputConflictsWithBackground(e: *const Engine, inp: abi.UserInput) bool {
        const win_id = if (e.act_len > 0 and e.actions[e.act_head].p.window_id != 0)
            e.actions[e.act_head].p.window_id
        else
            e.active_window_id;
        // 1. Same window: human clicked, typed, or interacted inside the agent's target window.
        if (win_id != 0 and inp.window_id != 0) {
            if (inp.window_id == win_id) return true;
            // Explicitly attributed to a DIFFERENT window: unrelated human activity does not conflict.
            return false;
        }
        // 2. Uncertain attribution (window_id == 0): conservatively check spatial overlap or keyboard ambiguity.
        const target_rect = e.active_target_rect;
        if (inp.flags & abi.UserInputFlag.keyboard != 0) {
            // Unattributed keyboard input conflicts if the agent is currently typing/keying, or if active window is unknown.
            if (win_id == 0) return true;
            if (e.act_len > 0) {
                const k = e.actions[e.act_head].p.kind;
                if (k == abi.ActionKind.bg_type or k == abi.ActionKind.bg_key or k == abi.ActionKind.set_value) return true;
            }
            return false;
        }
        if (target_rect.w > 0 and target_rect.h > 0) {
            const m = cursor_mod.conflict_margin_px;
            const expanded: Rect = .{
                .x = target_rect.x -| m,
                .y = target_rect.y -| m,
                .w = target_rect.w +| (2 * m),
                .h = target_rect.h +| (2 * m),
            };
            if (contains(expanded, inp.x, inp.y)) return true;
        }
        // If we have no window attribution and no target rect to bound the conflict, treat clicks as conflicting.
        if (win_id == 0 and (inp.flags & abi.UserInputFlag.click != 0)) return true;
        return false;
    }

    fn cursorInteractionFor(kind: u32) u32 {
        return switch (kind) {
            abi.ActionKind.click, abi.ActionKind.double_click, abi.ActionKind.ax_press, abi.ActionKind.bg_click, abi.ActionKind.bg_double_click => abi.CursorInteraction.clicking,
            abi.ActionKind.type_text, abi.ActionKind.key, abi.ActionKind.set_value, abi.ActionKind.bg_type, abi.ActionKind.bg_key => abi.CursorInteraction.typing,
            abi.ActionKind.drag => abi.CursorInteraction.dragging,
            abi.ActionKind.scroll, abi.ActionKind.bg_scroll => abi.CursorInteraction.scrolling,
            abi.ActionKind.move => abi.CursorInteraction.moving,
            else => abi.CursorInteraction.hovering,
        };
    }

    /// Preconditions. Returns a reject reason or 0.
    fn check(e: *Engine, a: *const Action) u32 {
        const p = a.p;
        const spatial = isSpatial(p.kind);
        const lane = actionLane(p.kind);
        if (spatial and p.planned_at == 0) return abi.RejectReason.invalid;
        if ((p.kind == abi.ActionKind.ax_press or p.kind == abi.ActionKind.set_value) and p.target == 0) return abi.RejectReason.invalid;
        if (lane == abi.ExecLane.background_window and p.window_id == 0 and p.target == 0) return abi.RejectReason.invalid;

        // Tracked window validation (existence, closure, and geometry freshness).
        const win_entry: ?*const cursor_mod.WindowEntry = if (p.window_id != 0) e.windows.get(p.window_id) else null;
        if (p.window_id != 0) {
            if (win_entry) |w| {
                if (w.flags & abi.WindowFlag.closed != 0) return abi.RejectReason.stale;
                if (p.planned_at > 0 and w.geom_ver > p.planned_at) return abi.RejectReason.stale;
            }
        }

        // Snapshot-bound focus validation: required for foreground actions (and in legacy mode for all targeted actions).
        const check_focus = (e.cfg.flags & abi.ConfigFlag.background_first == 0) or (lane == abi.ExecLane.foreground_shared);
        if (check_focus and p.planned_at > 0 and e.focus_ver > p.planned_at and (spatial or p.target != 0)) {
            return abi.RejectReason.focus_changed;
        }

        if (p.target != 0) {
            const el = e.store.get(p.target) orelse return abi.RejectReason.stale;
            if (el.geom_ver > p.planned_at) return abi.RejectReason.stale;
            // Conservative handling of contradictory or invalid accessibility metadata.
            if (e.cfg.flags & abi.ConfigFlag.background_first != 0) {
                if (el.frame.w <= 0 or el.frame.h <= 0) return abi.RejectReason.ax_contradiction;
                if ((el.flags & abi.AxFlag.enabled) == 0 and
                    (p.kind == abi.ActionKind.ax_press or p.kind == abi.ActionKind.set_value))
                {
                    return abi.RejectReason.ax_contradiction;
                }
                if (win_entry) |w| {
                    if (w.bounds.w > 0 and w.bounds.h > 0 and !intersects(w.bounds, el.frame)) {
                        return abi.RejectReason.ax_contradiction;
                    }
                }
                if (e.cfg.flags & abi.ConfigFlag.trust_ax == 0 and struckEl(el) and
                    (p.kind == abi.ActionKind.ax_press or p.kind == abi.ActionKind.set_value))
                {
                    return abi.RejectReason.ax_contradiction;
                }
            }
            if (spatial and !contains(el.frame, p.x, p.y)) return abi.RejectReason.invalid;
            // Untrusted AX: AX carries no z-order, so a window or dialog raised over an unchanged target is invisible
            // to the element check. Pixels at the point changing after the plan's observation make the plan stale.
            if (spatial and lane == abi.ExecLane.foreground_shared and e.cfg.flags & abi.ConfigFlag.trust_ax == 0 and
                e.tiles.maxSeqIn(.{ .x = p.x, .y = p.y, .w = 1, .h = 1 }) > p.planned_at) return abi.RejectReason.stale;
        } else if (spatial) {
            if (lane == abi.ExecLane.foreground_shared or e.windows.get(p.window_id) == null) {
                const s = e.tiles.maxSeqIn(.{ .x = p.x, .y = p.y, .w = 1, .h = 1 });
                if (s > p.planned_at) return abi.RejectReason.stale;
            }
        }
        return 0;
    }

    fn needsConfirm(e: *Engine, a: *const Action) bool {
        var risk = a.p.risk;
        // Background-first mode: never silently switch to global/foreground input without explicit authorization.
        if (e.cfg.flags & abi.ConfigFlag.background_first != 0 and
            actionLane(a.p.kind) == abi.ExecLane.foreground_shared and
            !e.isForegroundAuthorized(a.p.window_id))
        {
            return true;
        }
        if (a.p.target != 0) {
            if (e.store.get(a.p.target)) |el| {
                const secure = (el.flags & abi.AxFlag.secure) != 0;
                if (secure and (a.p.kind == abi.ActionKind.type_text or a.p.kind == abi.ActionKind.click or
                    a.p.kind == abi.ActionKind.set_value or a.p.kind == abi.ActionKind.ax_press or
                    a.p.kind == abi.ActionKind.bg_click or a.p.kind == abi.ActionKind.bg_type))
                {
                    risk = @max(risk, e.cfg.confirm_risk);
                }
                // Model output is untrusted: always classify target element label in Zig policy.
                const policy_risk = policy.classifyRisk(el.label[0..el.label_len], a.p.kind, secure);
                risk = @max(risk, policy_risk);
            }
        }
        return risk >= e.cfg.confirm_risk;
    }

    // ------------------------------------------------------------ poll

    pub fn poll(e: *Engine, now: u64, out: []Command, next_deadline: *u64) u32 {
        e.advance(now);
        var n: u32 = 0;
        var deadline: u64 = no_deadline;
        const full = e.pollInto(out, &n, &deadline);
        // Output buffer full, or notices produced late in this poll: the host must call again immediately.
        const backlog = e.rej_len > 0 or e.pend_gen != null or e.pend_provider_cancel or e.pend_audio_stop or
            e.pend_overlay_clear or e.pend_ax_resync or e.cursor.dirty;
        next_deadline.* = if (full or backlog) e.now else deadline;
        return n;
    }

    /// Returns true if `out` filled up before all due commands were emitted.
    fn pollInto(e: *Engine, out: []Command, n: *u32, deadline: *u64) bool {
        const cap: u32 = @intCast(@min(out.len, std.math.maxInt(u32)));

        // 0. timeouts & deterministic cursor animation (pure state transitions, no output)
        e.timeouts(deadline);
        e.verifyStep(deadline);
        e.burstEnds(deadline);
        if (e.cfg.flags & abi.ConfigFlag.background_first != 0 or e.cursor.state.visible != 0) {
            const win_bounds: ?Rect = if (e.windows.get(e.cursor.state.window_id)) |w| w.bounds else null;
            const cdl = e.cursor.step(e.now, win_bounds);
            deadline.* = @min(deadline.*, cdl);
        }

        // 1. generation change and consequences
        if (e.pend_gen) |g| {
            if (n.* == cap) return true;
            out[n.*] = e.cmd(Cmd.gen_changed, 0, .{ .gen = g });
            n.* += 1;
            e.pend_gen = null;
        }
        inline for (.{ .{ "pend_provider_cancel", Cmd.provider_cancel }, .{ "pend_audio_stop", Cmd.audio_stop }, .{ "pend_overlay_clear", Cmd.overlay_clear }, .{ "pend_ax_resync", Cmd.ax_resync } }) |f| {
            if (@field(e, f[0])) {
                if (n.* == cap) return true;
                out[n.*] = e.cmd(f[1], 0, .{ .reject = .{} });
                n.* += 1;
                @field(e, f[0]) = false;
            }
        }
        // 2. rejection / completion notices
        if (e.drainNotices(out, n, cap)) return true;
        // 3. capture rate
        const want = e.wantedCapture(deadline);
        if (want != e.capture_sent) {
            if (n.* == cap) return true;
            out[n.*] = e.cmd(Cmd.set_capture, 0, .{ .capture = .{ .interval_ns = want } });
            n.* += 1;
            e.capture_sent = want;
        }
        if (e.now < e.active_until) deadline.* = @min(deadline.*, e.active_until); // capture rate drops then

        // 4. actions: sequential; at most one outstanding host operation
        while (e.head()) |a| {
            if (n.* == cap) return true;
            if (e.verify != null) break; // sched_plan: the previous action's effect is not verified yet
            switch (a.state) {
                .awaiting_confirm, .awaiting_result => {
                    deadline.* = @min(deadline.*, a.deadline);
                    break;
                },
                .queued, .confirmed => {
                    if (!a.committed) {
                        const why = e.check(a);
                        if (why != 0) {
                            e.reject(a.p.action_id, why);
                            e.popAction();
                            continue;
                        }
                        if (a.state == .queued and e.needsConfirm(a)) {
                            a.state = .awaiting_confirm;
                            a.deadline = e.now +| e.cfg.confirm_timeout_ns;
                            if (e.cfg.flags & abi.ConfigFlag.background_first != 0) e.cursor.setBlocked(e.gen);
                            out[n.*] = e.cmd(Cmd.confirm_request, a.p.action_id, .{ .post = postOf(a, 0) });
                            n.* += 1;
                            deadline.* = @min(deadline.*, a.deadline);
                            break;
                        }
                    }
                    // set_value is one atomic accessibility write: it is never sliced.
                    const slice_max: u32 = if (a.p.kind == abi.ActionKind.set_value) max_text else e.cfg.type_chunk;
                    const chunk: u16 = @intCast(@min(@as(u32, a.text_len - a.sent), slice_max));
                    out[n.*] = e.cmd(Cmd.post_input, a.p.action_id, .{ .post = postOf(a, chunk) });
                    n.* += 1;
                    a.sent += chunk;
                    a.committed = true;
                    a.state = .awaiting_result;
                    a.deadline = e.now +| e.cfg.action_timeout_ns;
                    e.stats.actions_posted += 1;
                    e.last_post = @max(e.now, 1);
                    const lane = actionLane(a.p.kind);
                    e.active_lane = lane;
                    e.active_window_id = if (a.p.window_id != 0) a.p.window_id else e.focus_window_id;
                    var target_rect: Rect = .{};
                    var cx: i32 = a.p.x;
                    var cy: i32 = a.p.y;
                    if (a.p.target != 0) {
                        if (e.store.get(a.p.target)) |el| {
                            target_rect = el.frame;
                            e.last_target = el.frame;
                            if (cx == 0 and cy == 0) {
                                cx = el.frame.x + @divTrunc(el.frame.w, 2);
                                cy = el.frame.y + @divTrunc(el.frame.h, 2);
                            }
                        }
                    } else if (a.p.kind != abi.ActionKind.type_text and a.p.kind != abi.ActionKind.key and
                        a.p.kind != abi.ActionKind.bg_type and a.p.kind != abi.ActionKind.bg_key)
                    {
                        const ts: i32 = @intCast(e.cfg.tile_px);
                        target_rect = .{ .x = a.p.x -| ts, .y = a.p.y -| ts, .w = 3 * ts, .h = 3 * ts };
                        e.last_target = target_rect;
                    }
                    e.active_target_rect = target_rect;
                    if (e.cfg.flags & abi.ConfigFlag.background_first != 0) {
                        const we = e.windows.get(e.active_window_id);
                        const wb: ?Rect = if (we) |w| w.bounds else null;
                        const pid: i32 = if (we) |w| w.pid else e.focus_pid;
                        const hidden = if (we) |w| (w.flags & abi.WindowFlag.off_workspace != 0) else false;
                        e.cursor.moveTo(
                            e.now,
                            e.gen,
                            cx,
                            cy,
                            a.p.target,
                            e.active_window_id,
                            pid,
                            target_rect,
                            cursorInteractionFor(a.p.kind),
                            lane,
                            wb,
                            hidden,
                        );
                    }
                    deadline.* = @min(deadline.*, a.deadline);
                    break;
                },
            }
        }

        // notices produced by the action stage (stale/invalid) go out in the same poll
        if (e.drainNotices(out, n, cap)) return true;

        // 4b. independent logical cursor update (optional visual overlay consumes this; headless ignores it)
        if (e.cursor.dirty) {
            if (n.* == cap) return true;
            _ = e.cursor.takeDirty();
            out[n.*] = e.cmd(Cmd.cursor_update, 0, .{ .cursor = e.cursor.state });
            n.* += 1;
        }

        // 5. observation
        if (n.* == cap) return true;
        if (e.observe(&out[n.*], deadline)) n.* += 1;
        return false;
    }

    fn drainNotices(e: *Engine, out: []Command, n: *u32, cap: u32) bool {
        while (e.rej_len > 0) {
            if (n.* == cap) return true;
            const r = e.rejects[e.rej_head];
            out[n.*] = e.cmd(if (r.reason == 0) Cmd.action_done else Cmd.reject, r.id, .{ .reject = .{ .reason = r.reason, .detail = r.detail } });
            n.* += 1;
            e.rej_head = @intCast((e.rej_head + 1) % e.rejects.len);
            e.rej_len -= 1;
        }
        return false;
    }

    fn cmd(e: *Engine, kind: u32, id: u64, u: abi.CommandPayload) Command {
        return .{ .kind = kind, .gen = e.gen, .id = id, .seq = e.seq, .u = u };
    }

    fn postOf(a: *const Action, chunk: u16) abi.Post {
        const text: abi.Bytes = if (chunk > 0) .{ .ptr = a.text[a.sent..].ptr, .len = chunk } else .{};
        return .{ .kind = a.p.kind, .arg = a.p.arg, .x = a.p.x, .y = a.p.y, .text = text, .window_id = a.p.window_id };
    }

    fn timeouts(e: *Engine, deadline: *u64) void {
        if (e.head()) |a| {
            if ((a.state == .awaiting_result or a.state == .awaiting_confirm) and e.now >= a.deadline) {
                e.reject(a.p.action_id, if (a.state == .awaiting_confirm) abi.RejectReason.denied else abi.RejectReason.timeout);
                e.popAction();
            }
        }
        var i: u32 = 0;
        while (i < e.n_inflight) {
            if (e.now >= e.inflight[i].deadline) {
                e.stats.obs_lost += 1;
                e.inflight[i] = e.inflight[e.n_inflight - 1];
                e.n_inflight -= 1;
            } else {
                deadline.* = @min(deadline.*, e.inflight[i].deadline);
                i += 1;
            }
        }
    }

    fn wantedCapture(e: *const Engine, deadline: *u64) u64 {
        if (!e.session) return 0;
        if (e.takeover) return e.cfg.capture_idle_ns;
        if (e.cfg.flags & abi.ConfigFlag.sched_adaptive_capture != 0) {
            // Fast capture whenever armed, so the first change after a quiet period is seen within one active frame
            // (the idle cadence was the largest share of revision 1 staleness). Only while nothing but suppressed
            // continuous noise is changing does capture drop to the idle cadence: those frames cannot trigger.
            if (e.act_len > 0 or e.now < e.active_until or e.pending_first != 0 or e.urgent_first != 0 or e.verify != null)
                return e.cfg.capture_active_ns;
            if (e.continuousNoiseActive(deadline)) return e.cfg.capture_idle_ns;
            return e.cfg.capture_active_ns;
        }
        if (e.act_len > 0 or e.verify != null or e.now < e.active_until or e.pending_first != 0) return e.cfg.capture_active_ns;
        return e.cfg.capture_idle_ns;
    }

    fn refill(e: *Engine) void {
        if (e.cfg.token_budget_per_min == 0) return;
        const cap = @as(i64, e.cfg.token_burst) * 1000; // <= 1e9 (validated)
        if (e.refill_t == 0 or e.now < e.refill_t) e.refill_t = e.now; // time going backwards: restart the clock
        if (e.tokens_milli >= cap) {
            e.refill_t = e.now;
            return;
        }
        const budget: u64 = e.cfg.token_budget_per_min;
        const dt = e.now - e.refill_t;
        // milli-tokens = budget/min * dt / 60e9 * 1000 = budget * dt / 60e6. u64 only (no compiler-rt u128 helpers).
        const room: u64 = @intCast(cap - e.tokens_milli);
        const prod = std.math.mul(u64, budget, dt) catch {
            e.tokens_milli = cap;
            e.refill_t = e.now;
            return;
        };
        const add = prod / 60_000_000;
        if (add >= room) {
            e.tokens_milli = cap;
            e.refill_t = e.now;
            return;
        }
        if (add == 0) return;
        e.tokens_milli += @intCast(add);
        // advance the refill clock only by the time actually converted (keeps the integer math exact);
        // add < room <= 1e9, so add * 60e6 < 6e16 fits in u64
        e.refill_t += add * 60_000_000 / budget;
    }

    fn tokensFor(e: *const Engine, r: Rect) u32 {
        const p = e.cfg.patch_px;
        const w: u32 = @intCast(@max(r.w, 0));
        const h: u32 = @intCast(@max(r.h, 0));
        return ((w + p - 1) / p) * ((h + p - 1) / p);
    }

    fn keyframeTokens(e: *const Engine) u32 {
        return @min(e.tokensFor(.{ .w = @intCast(e.cfg.display_w), .h = @intCast(e.cfg.display_h) }), e.cfg.keyframe_token_cap);
    }

    /// Decide whether to emit an observation now. Never emits when nothing changed and nothing was requested.
    fn observe(e: *Engine, out: *Command, deadline: *u64) bool {
        if (!e.session or e.takeover) return false;
        e.refill();
        if (e.n_inflight >= e.inflight.len) return false; // backpressure: wait for ack or obs timeout
        const requested = e.req_keyframe or e.req_ax_full or e.req_zoom != null;
        const has_ax = e.ax_change_ver > e.ax_sent_ver;
        const has_px = e.tiles.dirty_count > 0;
        if (!requested and !has_ax and !has_px) {
            e.pending_first = 0;
            e.noise_first = 0;
            e.urgent_first = 0;
            e.foreign_first = 0;
            return false;
        }
        if (!requested and e.classifying()) {
            if (!e.dueV2(deadline)) return false;
            if (e.now < e.budget_retry_at) {
                deadline.* = @min(deadline.*, e.budget_retry_at);
                return false;
            }
        } else if (!requested) {
            const quiet_at = e.pending_last +| e.cfg.settle_ns;
            const overdue_at = e.pending_first +| e.cfg.max_staleness_ns;
            if (e.now < quiet_at and e.now < overdue_at) {
                deadline.* = @min(deadline.*, @min(quiet_at, overdue_at));
                return false;
            }
            // Waiting for budget: do not rebuild the observation on every call (AX delta sizing and AX cover are
            // O(elements)); retry at the time the last attempt said it would be affordable.
            if (e.now < e.budget_retry_at) {
                deadline.* = @min(deadline.*, e.budget_retry_at);
                return false;
            }
        }

        var o: abi.Observe = .{};
        var tokens: u32 = 0;
        if (has_ax or e.req_ax_full) {
            const from = if (e.req_ax_full) 0 else e.ax_sent_ver;
            o.what |= abi.ObsKind.ax_delta;
            o.ax_from = from;
            o.ax_to = e.seq;
            tokens += @intCast(@min(e.store.deltaSize(from) / 4, std.math.maxInt(u32)));
        }
        // Semantic subsumption: pixels inside authoritative elements are described by AX (the delta if their content
        // changed, state the model already has otherwise).
        var subsumed: u32 = 0;
        if (!e.req_keyframe and e.tiles.dirty_count > 0) {
            if (e.cfg.flags & abi.ConfigFlag.no_ax_cover == 0) {
                subsumed = if (e.cfg.flags & abi.ConfigFlag.trust_ax != 0) e.axCover() else e.axCoverVerify();
            } else if (!e.subsume_overflow) {
                for (e.subsume[0..e.n_subsume]) |r| subsumed += e.tiles.clearInside(r);
            }
        }
        e.stats.obs_subsumed_tiles += subsumed;
        const kf_tokens = e.keyframeTokens();
        if (e.req_keyframe) {
            o.what |= abi.ObsKind.keyframe;
            tokens += kf_tokens;
        } else if (e.tiles.dirty_count > 0) {
            const pct = @as(u64, e.tiles.dirty_count) * 100 / e.tiles.tileCount();
            var crop_tokens: u32 = 0;
            var n: u32 = 0;
            if (pct <= e.cfg.keyframe_damage_pct) {
                n = e.tiles.extract(o.rects[0..e.cfg.max_crops], e.scratch);
                for (o.rects[0..n]) |r| crop_tokens += e.tokensFor(r);
            }
            if (n == 0 or crop_tokens >= kf_tokens) {
                o.what |= abi.ObsKind.keyframe;
                o.n_rects = 0;
                tokens += kf_tokens;
            } else {
                o.what |= abi.ObsKind.crops;
                o.n_rects = n;
                tokens += crop_tokens;
            }
        }
        if (e.req_zoom) |z| {
            o.what |= abi.ObsKind.zoom;
            if (o.what & abi.ObsKind.crops != 0) {
                // zoom shares the rect array; keep crops and drop zoom into the last slot if needed
                const slot = @min(o.n_rects, abi.max_obs_rects - 1);
                o.rects[slot] = z;
                o.n_rects = slot + 1;
            } else {
                o.rects[0] = z;
                o.n_rects = 1;
            }
            tokens += e.tokensFor(z);
        }
        if (o.what == 0) {
            // all damage was subsumed and AX had nothing new: nothing to tell the model
            e.stats.obs_suppressed_redundant += 1;
            e.resetPending();
            return false;
        }
        // Budget: model requests bypass it (the model is blocked waiting); unsolicited observations wait for tokens.
        // An observation larger than the burst is admitted once the bucket is full and leaves the bucket in debt
        // (otherwise it could never be sent: starvation).
        const need = @as(i64, @min(tokens, e.cfg.token_burst)) * 1000;
        if (!requested and e.cfg.token_budget_per_min != 0 and e.tokens_milli < need) {
            const missing: u64 = @intCast(need - e.tokens_milli);
            const wait = missing * 60_000_000 / e.cfg.token_budget_per_min + 1;
            e.budget_retry_at = e.now +| wait;
            deadline.* = @min(deadline.*, e.budget_retry_at);
            e.stats.obs_budget_waits += 1;
            // tiles cleared by subsumption are already accounted for; keep pending so we retry
            return false;
        }
        o.token_estimate = tokens;
        o.requested = @intFromBool(requested);
        e.tokens_milli -= @as(i64, tokens) * 1000;
        const id = e.obs_next;
        e.obs_next += 1;
        e.inflight[e.n_inflight] = .{ .id = id, .deadline = e.now +| e.cfg.obs_timeout_ns };
        e.n_inflight += 1;
        deadline.* = @min(deadline.*, e.now +| e.cfg.obs_timeout_ns);
        out.* = e.cmd(Cmd.observe, id, .{ .observe = o });
        e.stats.observations += 1;
        e.stats.obs_tokens += tokens;
        e.ax_sent_ver = e.seq;
        e.tiles.clearAll();
        e.resetPending();
        e.req_keyframe = false;
        e.req_ax_full = false;
        e.req_zoom = null;
        return true;
    }

    /// revision 2 due time of an unsolicited observation. Returns true if it is due now.
    fn dueV2(e: *Engine, deadline: *u64) bool {
        const flags = e.cfg.flags;
        // A plan is executing (or its last effect is being verified): the model is waiting for the plan's outcome,
        // so intermediate states are not observed. Watched (urgent) changes still go out.
        if (flags & abi.ConfigFlag.sched_plan != 0 and e.planExecuting() and e.urgent_first == 0) {
            const release = if (e.foreign_first != 0) e.foreign_first +| e.cfg.max_staleness_ns else no_deadline;
            if (e.now < release) {
                e.stats.plan_holds += 1;
                deadline.* = @min(deadline.*, release); // finishVerify / action progress also bring us back
                return false;
            }
        }
        var due: u64 = no_deadline;
        if (e.pending_first != 0) {
            due = if (flags & abi.ConfigFlag.sched_absolute != 0)
                e.pending_first +| e.cfg.coalesce_ns
            else
                @min(e.pending_last +| e.cfg.settle_ns, e.pending_first +| e.cfg.max_staleness_ns);
        }
        if (e.urgent_first != 0) due = @min(due, e.urgent_first +| 2 * e.cfg.capture_active_ns);
        if (e.noise_first != 0) due = @min(due, e.noise_first +| e.cfg.noise_refresh_ns);
        if (due == no_deadline) {
            // Dirty state with no recorded change (cannot happen through feed; defensive): treat it as noise.
            e.noise_first = @max(e.now, 1);
            due = e.noise_first +| e.cfg.noise_refresh_ns;
        }
        if (e.now < due) {
            deadline.* = @min(deadline.*, due);
            return false;
        }
        return true;
    }

    /// A plan is executing: an action is in flight or being verified, or queued behind one. An action waiting for a
    /// human confirmation is not executing: the model keeps observing while the human decides.
    fn planExecuting(e: *const Engine) bool {
        if (e.verify != null) return true;
        if (e.act_len == 0) return false;
        return e.actions[e.act_head].state != .awaiting_confirm;
    }

    /// Unexplained damage is sent as pixels every time; the element loses AX cover for good after `strike_limit`
    /// unexplained windows (one is often a race: pixels captured before the AX notification arrived).
    const strike_limit = 3;
    fn struckEl(el: *const elements.Element) bool {
        return el.strikes >= strike_limit;
    }

    fn describes(e: *const Engine, el: *const elements.Element) bool {
        return el.flags & abi.AxFlag.authoritative != 0 and el.flags & abi.AxFlag.secure == 0 and
            (e.cfg.flags & abi.ConfigFlag.trust_ax != 0 or !struckEl(el));
    }

    /// AX cover with untrusted AX (the revision 2 default). Rect level only; each damage rect is judged by the
    /// innermost authoritative, non-secure element that contains it, and only if that element is not struck out
    /// and no changed undescribed element overlaps it:
    ///  * the element's AX state changed in this window -> described by the AX delta (except every ax_audit_every-th
    ///    covered change of the element, which goes out as pixels: a spot check the model can compare against AX);
    ///  * otherwise the damage is cosmetic (caret, focus ring) only if it is small or thin; larger damage that AX did
    ///    not explain is sent as pixels and strikes the element; after strike_limit strikes AX cover stops for it.
    /// Damage partly outside every describing element, inside a struck element, or recorded after the rect window
    /// overflowed is never covered. Bounded: O(max_elements x 64).
    fn axCoverVerify(e: *Engine) u32 {
        if (e.win_overflow or e.n_win == 0) return 0;
        const before = e.tiles.dirty_count;
        const st = &e.store;
        var prot: [max_subsume]Rect = undefined;
        var np: usize = 0;
        for (st.elems, st.live) |*el, l| {
            if (!l or el.ver <= e.ax_sent_ver or e.describes(el)) continue;
            if (np == prot.len) return 0; // too much churn to reason about occlusion: cover nothing
            prot[np] = el.frame;
            np += 1;
        }
        // Each damage rect is judged by the innermost (smallest) authoritative element that contains it: an outer
        // element whose AX changed must not vouch for damage inside an inner element whose AX did not (a host can
        // claim a large "authoritative" container and keep its value changing).
        const Verdict = enum(u8) { none, by_change, unchanged, struck };
        var verdict: [64]Verdict = @splat(.none);
        var best_area: [64]u64 = @splat(std.math.maxInt(u64));
        var audit_el: [64]?*elements.Element = @splat(null);
        var judge: [64]?*elements.Element = @splat(null);
        // The window's rects as 64-lane vectors: one element tests containment of all of them in a few vector
        // compares (the element x rect loop is the hot path of the decision; P2).
        const V = @Vector(max_win_rects, i64);
        var ax0: [max_win_rects]i64 = @splat(0);
        var ay0: [max_win_rects]i64 = @splat(0);
        var ax1: [max_win_rects]i64 = @splat(0);
        var ay1: [max_win_rects]i64 = @splat(0);
        for (e.win[0..e.n_win], 0..) |r, i| {
            ax0[i] = r.x;
            ay0[i] = r.y;
            ax1[i] = @as(i64, r.x) + r.w;
            ay1[i] = @as(i64, r.y) + r.h;
        }
        const x0: V = ax0;
        const y0: V = ay0;
        const x1: V = ax1;
        const y1: V = ay1;
        const lanes: u64 = if (e.n_win == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(e.n_win)) - 1;
        for (st.elems, st.live) |*el, l| {
            if (!l or el.flags & abi.AxFlag.authoritative == 0 or el.flags & abi.AxFlag.secure != 0) continue;
            const area = @as(u64, @intCast(@max(el.frame.w, 0))) * @as(u64, @intCast(@max(el.frame.h, 0)));
            const fx0: V = @splat(el.frame.x);
            const fy0: V = @splat(el.frame.y);
            const fx1: V = @splat(@as(i64, el.frame.x) + el.frame.w);
            const fy1: V = @splat(@as(i64, el.frame.y) + el.frame.h);
            var m: u64 = lanes & @as(u64, @bitCast(x0 >= fx0)) & @as(u64, @bitCast(y0 >= fy0)) &
                @as(u64, @bitCast(x1 <= fx1)) & @as(u64, @bitCast(y1 <= fy1)); // bit i: containsRect(el.frame, win[i])
            var v: ?Verdict = null; // computed lazily: only for elements that contain a rect
            while (m != 0) : (m &= m - 1) {
                const i: usize = @ctz(m);
                if (area >= best_area[i]) continue;
                const vv = v orelse blk: {
                    const occluded = for (prot[0..np]) |p| {
                        if (intersects(p, el.frame)) break true;
                    } else false;
                    const x: Verdict = if (struckEl(el) or occluded) .struck else if (el.ver > e.ax_sent_ver) .by_change else .unchanged;
                    v = x;
                    break :blk x;
                };
                best_area[i] = area;
                verdict[i] = vv;
                judge[i] = el;
                audit_el[i] = if (vv == .by_change) el else null;
            }
        }
        // spot checks: every ax_audit_every-th covered change of an element goes out as pixels
        if (e.cfg.ax_audit_every != abi.audit_never) {
            for (audit_el[0..e.n_win], 0..) |a, j| {
                const el = a orelse continue;
                const seen = for (audit_el[0..j]) |b| {
                    if (b == el) break true;
                } else false;
                if (seen) continue; // once per element per window
                el.audit_ctr +|= 1;
                if (el.audit_ctr < e.cfg.ax_audit_every) continue;
                el.audit_ctr = 0;
                e.stats.ax_audits += 1;
                for (audit_el[0..e.n_win], 0..) |b, i| if (b == el) {
                    verdict[i] = .struck;
                };
            }
        }
        var by_change: u64 = 0;
        var unchanged: u64 = 0;
        var struck_in: u64 = 0;
        for (verdict[0..e.n_win], 0..) |v, i| {
            const b = @as(u64, 1) << @intCast(i);
            switch (v) {
                .none => {},
                .by_change => by_change |= b,
                .unchanged => unchanged |= b,
                .struck => struck_in |= b,
            }
        }
        var covered: u64 = 0;
        var unexplained: u64 = 0;
        for (e.win[0..e.n_win], 0..) |r, i| {
            const b = @as(u64, 1) << @intCast(i);
            if (struck_in & b != 0) continue;
            if (by_change & b != 0) {
                covered |= b;
            } else if (unchanged & b != 0) {
                if (e.isCosmetic(r)) covered |= b else unexplained |= b;
            }
        }
        // strike the element that failed to explain the damage (the innermost one), once per window
        for (0..e.n_win) |i| {
            if (unexplained & (@as(u64, 1) << @intCast(i)) == 0) continue;
            const el = judge[i] orelse continue;
            if (struckEl(el)) continue;
            el.strikes += 1;
            if (struckEl(el)) e.stats.ax_strikes += 1;
        }
        if (covered == 0) return 0;
        const all: u64 = if (e.n_win == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(e.n_win)) - 1;
        if (covered == all) e.tiles.clearAll() else e.tiles.keepOnly(e.win[0..e.n_win], covered);
        return before - e.tiles.dirty_count;
    }

    fn isCosmetic(e: *const Engine, r: Rect) bool {
        if (r.w <= 4 or r.h <= 4) return true;
        return @as(u64, @intCast(r.w)) * @as(u64, @intCast(r.h)) <= e.cfg.cosmetic_max_px;
    }

    fn axCoverOn(e: *const Engine) bool {
        return e.cfg.flags & abi.ConfigFlag.no_ax_cover == 0;
    }

    fn impliedDamage(e: *Engine, r: Rect) void {
        e.tiles.mark(r, e.seq);
        e.noteRect(r);
    }

    fn noteRect(e: *Engine, r: Rect) void {
        if (e.win_overflow or r.w <= 0 or r.h <= 0) return;
        for (e.win[0..e.n_win]) |w| if (std.meta.eql(w, r)) return;
        if (e.n_win == max_win_rects) {
            e.win_overflow = true;
            return;
        }
        e.win[e.n_win] = r;
        e.n_win += 1;
    }

    pub const intersectsPub = intersects;

    fn intersects(a: Rect, b: Rect) bool {
        const ax1 = @as(i64, a.x) + @max(@as(i64, a.w), 0);
        const ay1 = @as(i64, a.y) + @max(@as(i64, a.h), 0);
        const bx1 = @as(i64, b.x) + @max(@as(i64, b.w), 0);
        const by1 = @as(i64, b.y) + @max(@as(i64, b.h), 0);
        return a.x < bx1 and b.x < ax1 and a.y < by1 and b.y < ay1;
    }

    fn containsRect(o: Rect, r: Rect) bool {
        return r.x >= o.x and r.y >= o.y and
            @as(i64, r.x) + r.w <= @as(i64, o.x) + o.w and @as(i64, r.y) + r.h <= @as(i64, o.y) + o.h;
    }

    /// Damage described by AX: pixels inside live, authoritative, non-secure elements are described by the AX delta
    /// (content changed) or by state the model already has (content unchanged: caret blink, hover, focus ring).
    /// Rect level first (exact: a damage rect fully inside such an element is dropped and the dirty set rebuilt from
    /// the others), then tile level (tiles fully inside such an element). An authoritative element whose frame
    /// intersects a non-authoritative element that changed since the last observation is skipped: that element may be
    /// drawn on top of it (a notification, a popover). Bounded: O(max_elements x 64) per observation decision.
    fn axCover(e: *Engine) u32 {
        const before = e.tiles.dirty_count;
        const st = &e.store;
        var prot: [max_subsume]Rect = undefined;
        var np: usize = 0;
        for (st.elems, st.live) |*el, l| {
            if (!l or el.ver <= e.ax_sent_ver) continue;
            if (el.flags & abi.AxFlag.authoritative != 0 and el.flags & abi.AxFlag.secure == 0) continue;
            if (np == prot.len) return 0; // too much churn to reason about occlusion: cover nothing
            prot[np] = el.frame;
            np += 1;
        }
        var cosmetic: u64 = 0; // bit i: win[i] is inside a covering element
        const all: u64 = if (e.n_win == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(e.n_win)) - 1;
        outer: for (st.elems, st.live) |*el, l| {
            if (!l or el.flags & abi.AxFlag.authoritative == 0 or el.flags & abi.AxFlag.secure != 0) continue;
            for (prot[0..np]) |p| if (intersects(p, el.frame)) continue :outer;
            if (!e.win_overflow) {
                for (e.win[0..e.n_win], 0..) |r, i| {
                    if (containsRect(el.frame, r)) cosmetic |= @as(u64, 1) << @intCast(i);
                }
            }
            _ = e.tiles.clearInside(el.frame);
            if (e.tiles.dirty_count == 0) break;
        }
        if (!e.win_overflow and cosmetic != 0 and e.tiles.dirty_count > 0) {
            if (cosmetic == all) e.tiles.clearAll() else e.tiles.keepOnly(e.win[0..e.n_win], cosmetic);
        }
        return before - e.tiles.dirty_count;
    }

    fn resetPending(e: *Engine) void {
        e.n_win = 0;
        e.win_overflow = false;
        e.n_subsume = 0;
        e.subsume_overflow = false;
        e.pending_first = 0;
        e.pending_last = 0;
        e.noise_first = 0;
        e.urgent_first = 0;
        e.foreign_first = 0;
    }

    pub fn statsSnapshot(e: *Engine) abi.Stats {
        var s = e.stats;
        s.gen = e.gen;
        s.seq = e.seq;
        s.elements = e.store.count;
        s.takeover = @intFromBool(e.takeover);
        return s;
    }
};

/// Actions aimed at a screen point: their target pixels or window bounds must be fresh since the plan's observation.
fn isSpatial(kind: u32) bool {
    return kind == abi.ActionKind.click or kind == abi.ActionKind.double_click or kind == abi.ActionKind.scroll or
        kind == abi.ActionKind.drag or kind == abi.ActionKind.bg_click or kind == abi.ActionKind.bg_double_click or
        kind == abi.ActionKind.bg_scroll;
}

fn contains(r: Rect, x: i32, y: i32) bool {
    return @as(i64, x) >= r.x and @as(i64, y) >= r.y and @as(i64, x) < @as(i64, r.x) + r.w and @as(i64, y) < @as(i64, r.y) + r.h;
}
