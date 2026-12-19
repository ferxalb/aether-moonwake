//! Observation scheduling: when and what the engine asks the host to capture.
const std = @import("std");
const abi = @import("abi.zig");
const damage = @import("damage.zig");
const elements = @import("elements.zig");
const policy = @import("policy.zig");
const context = @import("context.zig");
const cursor_mod = @import("cursor.zig");
const Rect = abi.Rect;
const Command = abi.Command;
const config = @import("config.zig");
const max_text = config.max_text;
const hub_engine = @import("engine.zig");

const Cmd = hub_engine.Cmd;
const no_deadline = hub_engine.no_deadline;
const Engine = hub_engine.Engine;
const feed = hub_engine.Engine.feed;
const classifying = hub_engine.Engine.classifying;
const finishVerify = hub_engine.Engine.finishVerify;
const cmd = hub_engine.Engine.cmd;
const refill = hub_engine.Engine.refill;
const tokensFor = hub_engine.Engine.tokensFor;
const keyframeTokens = hub_engine.Engine.keyframeTokens;
const axCoverVerify = hub_engine.Engine.axCoverVerify;
const axCover = hub_engine.Engine.axCover;
const resetPending = hub_engine.Engine.resetPending;

/// Decide whether to emit an observation now. Never emits when nothing changed and nothing was requested.
pub fn observe(e: *Engine, out: *Command, deadline: *u64) bool {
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
    if (e.req_keyframe) {
        // A forced keyframe bypasses verification; never commit candidates from an earlier budget-waited pass.
        e.ax_fx.valid = false;
    } else if (e.tiles.dirty_count > 0) {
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
        tokens +|= kf_tokens;
    } else if (e.tiles.dirty_count > 0) {
        const pct = @as(u64, e.tiles.dirty_count) * 100 / e.tiles.tileCount();
        var crop_tokens: u32 = 0;
        var n: u32 = 0;
        if (pct <= e.cfg.keyframe_damage_pct) {
            n = e.tiles.extract(o.rects[0..e.cfg.max_crops], e.scratch);
            for (o.rects[0..n]) |r| crop_tokens +|= e.tokensFor(r);
        }
        if (n == 0 or crop_tokens >= kf_tokens) {
            o.what |= abi.ObsKind.keyframe;
            o.n_rects = 0;
            tokens +|= kf_tokens;
        } else {
            o.what |= abi.ObsKind.crops;
            o.n_rects = n;
            tokens +|= crop_tokens;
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
        tokens +|= e.tokensFor(z);
    }
    if (o.what == 0) {
        // all damage was subsumed and AX had nothing new: nothing to tell the model
        e.stats.obs_suppressed_redundant += 1;
        e.commitAxEffects();
        e.resetPending();
        return false;
    }
    // Budget: model requests bypass it (the model is blocked waiting); unsolicited observations wait for tokens.
    // An observation larger than the burst is admitted once the bucket is full and leaves the bucket in debt
    // (otherwise it could never be sent: starvation).
    const need = @as(i64, @min(tokens, e.cfg.token_burst)) * 1000;
    if (!requested and e.cfg.token_budget_per_min != 0 and e.tokens_milli < need) {
        const missing: u64 = @intCast(need - e.tokens_milli);
        const wait = (std.math.mul(u64, missing, 60_000_000) catch std.math.maxInt(u64)) / e.cfg.token_budget_per_min +| 1;
        e.budget_retry_at = e.now +| wait;
        deadline.* = @min(deadline.*, e.budget_retry_at);
        e.stats.obs_budget_waits += 1;
        // tiles cleared by subsumption are already accounted for; keep pending so we retry
        return false;
    }
    o.token_estimate = tokens;
    o.requested = @intFromBool(requested);
    const cost_milli = @as(i64, tokens) *| 1000;
    e.tokens_milli = @max(e.tokens_milli -| cost_milli, -@as(i64, @max(e.cfg.keyframe_token_cap, e.cfg.token_burst)) * 1000);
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
    e.commitAxEffects();
    e.resetPending();
    e.req_keyframe = false;
    e.req_ax_full = false;
    e.req_zoom = null;
    return true;
}

/// revision 2 due time of an unsolicited observation. Returns true if it is due now.
pub fn dueV2(e: *Engine, deadline: *u64) bool {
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
pub fn planExecuting(e: *const Engine) bool {
    if (e.verify != null) return true;
    if (e.act_len == 0) return false;
    return e.actions[e.act_head].state != .awaiting_confirm;
}
