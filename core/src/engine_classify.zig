//! Change classification (own effects, recurrence, noise) and local action verification.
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

const Action = hub_engine.Action;
const Class = hub_engine.Class;
const cont_max = hub_engine.cont_max;
const periodic_max = hub_engine.periodic_max;
const Verify = hub_engine.Verify;
const Engine = hub_engine.Engine;
const isSpatial = hub_engine.isSpatial;
const noteChange = hub_engine.Engine.noteChange;
const head = hub_engine.Engine.head;
const popAction = hub_engine.Engine.popAction;
const reject = hub_engine.Engine.reject;
const pushNotice = hub_engine.Engine.pushNotice;
const intersects = hub_engine.Engine.intersects;
const containsRect = hub_engine.Engine.containsRect;

/// Classification runs only with a revision 2 strategy or an interest set; otherwise every change triggers as
/// in revision 1 and none of this code is reached.
pub fn classifying(e: *const Engine) bool {
    return e.cfg.flags & abi.ConfigFlag.sched_v2 != 0 or e.n_interest > 0;
}

pub fn noteClass(e: *Engine, c: Class) void {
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

pub fn interestFrame(e: *const Engine, it: abi.Interest) ?Rect {
    if (it.elem == 0) return it.rect;
    const el = e.store.get(it.elem) orelse return null;
    return el.frame;
}

/// Interest verdict for a change at `r` (or of element `id`): watched changes are urgent; changes wholly inside an
/// ignored region are noise. Watch wins over ignore.
pub fn interestClass(e: *const Engine, r: Rect, id: u64) ?Class {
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
pub fn isOwnEffect(e: *const Engine, r: Rect, id: u64) bool {
    if (e.verify) |v| {
        if (id != 0 and id == v.target) return true;
        if (v.has_rect and intersects(v.rect, r)) return true;
        if (!v.has_rect) return true; // no locus (typed text, a key): any change while it settles may be its effect
    }
    return e.now < e.active_until and e.last_target.w > 0 and intersects(e.last_target, r);
}

pub fn classifyRect(e: *Engine, r: Rect) ?Class {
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

pub fn classifyAx(e: *Engine, id: u64, frame: Rect, content_only: bool) Class {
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
pub fn noteForeign(e: *Engine, c: Class, own: bool) void {
    if (c != .noise) e.last_trigger = @max(e.now, 1);
    if (c != .noise and !own and e.foreign_first == 0) e.foreign_first = @max(e.now, 1);
}

/// Recurrence detector: a source is noise after its third change at a regular cadence (period within 1/8, or
/// within one idle + one active capture interval of capture jitter) or within a continuous burst. Unknown sources
/// always trigger; the table is bounded (LRU eviction), so a flood of distinct sources degrades to "trigger".
pub fn recurClass(e: *Engine, key: u64) Class {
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
pub fn burstEnds(e: *Engine, deadline: *u64) void {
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

pub fn continuousNoiseActive(e: *const Engine, deadline: *u64) bool {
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

pub fn startVerify(e: *Engine, a: *const Action) void {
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

pub fn effectNote(e: *Engine, r: Rect, id: u64, c: Class, semantic: bool) void {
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
pub fn verifyStep(e: *Engine, deadline: *u64) void {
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

pub fn finishVerify(e: *Engine, detail: u32) void {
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

