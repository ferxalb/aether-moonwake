//! Command emission: poll, notices, timeouts, capture rate and token budget.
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
const Action = hub_engine.Action;
const Engine = hub_engine.Engine;
const advance = hub_engine.Engine.advance;
const burstEnds = hub_engine.Engine.burstEnds;
const continuousNoiseActive = hub_engine.Engine.continuousNoiseActive;
const verifyStep = hub_engine.Engine.verifyStep;
const head = hub_engine.Engine.head;
const popAction = hub_engine.Engine.popAction;
const reject = hub_engine.Engine.reject;
const actionLane = hub_engine.Engine.actionLane;
const cursorInteractionFor = hub_engine.Engine.cursorInteractionFor;
const check = hub_engine.Engine.check;
const needsConfirm = hub_engine.Engine.needsConfirm;
const observe = hub_engine.Engine.observe;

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
pub fn pollInto(e: *Engine, out: []Command, n: *u32, deadline: *u64) bool {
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
                if (a.p.kind == abi.ActionKind.ax_press) {
                    e.ax_order +%= 1;
                    if (e.ax_order == 0) e.ax_order = 1;
                    a.ax_ticket = e.self_press.ticketAt(e.store.get(a.p.target), e.gen, e.ax_order);
                }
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

pub fn drainNotices(e: *Engine, out: []Command, n: *u32, cap: u32) bool {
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

pub fn cmd(e: *Engine, kind: u32, id: u64, u: abi.CommandPayload) Command {
    return .{ .kind = kind, .gen = e.gen, .id = id, .seq = e.seq, .u = u };
}

pub fn postOf(a: *const Action, chunk: u16) abi.Post {
    const text: abi.Bytes = if (chunk > 0) .{ .ptr = a.text[a.sent..].ptr, .len = chunk } else .{};
    return .{ .kind = a.p.kind, .arg = a.p.arg, .x = a.p.x, .y = a.p.y, .text = text, .window_id = a.p.window_id };
}

pub fn timeouts(e: *Engine, deadline: *u64) void {
    if (e.head()) |a| {
        if ((a.state == .awaiting_result or a.state == .awaiting_confirm) and e.now >= a.deadline) {
            e.reject(a.p.action_id, if (a.state == .awaiting_confirm) abi.RejectReason.denied else abi.RejectReason.timeout);
            e.popAction();
            if (e.act_len == 0) e.cursor.setIdle(e.gen);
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

pub fn wantedCapture(e: *const Engine, deadline: *u64) u64 {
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

pub fn refill(e: *Engine) void {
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

pub fn tokensFor(e: *const Engine, r: Rect) u32 {
    const p: u64 = e.cfg.patch_px;
    const w: u64 = @intCast(@max(r.w, 0));
    const h: u64 = @intCast(@max(r.h, 0));
    const tw = (w +| (p - 1)) / p;
    const th = (h +| (p - 1)) / p;
    return @intCast(@min(tw *| th, std.math.maxInt(u32)));
}

pub fn keyframeTokens(e: *const Engine) u32 {
    return @min(e.tokensFor(.{ .w = @intCast(e.cfg.display_w), .h = @intCast(e.cfg.display_h) }), e.cfg.keyframe_token_cap);
}
