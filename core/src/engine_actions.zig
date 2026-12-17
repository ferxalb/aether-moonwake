//! Action queue, lanes, preconditions and confirmation policy.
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
const Engine = hub_engine.Engine;
const isSpatial = hub_engine.isSpatial;
const contains = hub_engine.contains;
const slice = hub_engine.Engine.slice;
const poll = hub_engine.Engine.poll;
const struckEl = hub_engine.Engine.struckEl;
const intersects = hub_engine.Engine.intersects;

pub fn agentActing(e: *const Engine) bool {
    return e.act_len > 0 or e.verify != null or e.now < e.active_until;
}

// ------------------------------------------------------------ actions

pub fn head(e: *Engine) ?*Action {
    if (e.act_len == 0) return null;
    return &e.actions[e.act_head];
}

pub fn popAction(e: *Engine) void {
    e.act_head = @intCast((e.act_head + 1) % e.actions.len);
    e.act_len -= 1;
}

pub fn reject(e: *Engine, id: u64, reason: u32) void {
    e.pushNotice(id, reason, 0);
}

pub fn pushNotice(e: *Engine, id: u64, reason: u32, detail: u32) void {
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

pub fn pushDone(e: *Engine, id: u64) void {
    // "done" shares the notice ring with rejections (reason 0 = done) to keep a single bounded path.
    e.pushNotice(id, 0, 0);
}

pub fn propose(e: *Engine, p: abi.Propose) abi.Status {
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

pub fn actionLane(kind: u32) u32 {
    return switch (kind) {
        abi.ActionKind.ax_press, abi.ActionKind.set_value => abi.ExecLane.background_semantic,
        abi.ActionKind.bg_click, abi.ActionKind.bg_double_click, abi.ActionKind.bg_scroll, abi.ActionKind.bg_type, abi.ActionKind.bg_key => abi.ExecLane.background_window,
        abi.ActionKind.click, abi.ActionKind.double_click, abi.ActionKind.type_text, abi.ActionKind.key, abi.ActionKind.scroll, abi.ActionKind.move, abi.ActionKind.drag => abi.ExecLane.foreground_shared,
        else => abi.ExecLane.none,
    };
}

pub fn currentActiveLane(e: *const Engine) u32 {
    if (e.act_len > 0) return actionLane(e.actions[e.act_head].p.kind);
    if (e.active_lane != abi.ExecLane.none and (e.verify != null or e.now < e.active_until)) return e.active_lane;
    return abi.ExecLane.none;
}

pub fn isForegroundAuthorized(e: *const Engine, window_id: u64) bool {
    if (e.fg_auth_until == 0 or e.now >= e.fg_auth_until) return false;
    if (e.fg_auth_window != 0 and window_id != 0 and e.fg_auth_window != window_id) return false;
    return true;
}

/// True if human input conflicts with the currently executing background operation or its context is uncertain.
pub fn inputConflictsWithBackground(e: *const Engine, inp: abi.UserInput) bool {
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

pub fn cursorInteractionFor(kind: u32) u32 {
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
pub fn check(e: *Engine, a: *const Action) u32 {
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

pub fn needsConfirm(e: *Engine, a: *const Action) bool {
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

