//! Decision-thread guards around the model: what it is told, and how its proposals are carried out.
//!
//!  * Injection tripwire: the desktop map of every turn is scanned (core injection.zig). On a hit the task is
//!    tainted: the model gets one security notice, the person gets a warning, and every proposal that can type,
//!    press or submit is raised to the confirmation level until the task ends.
//!  * Action ladder: every model proposal is lowered to the least intrusive rung that is semantically identical
//!    (core action_ladder.zig), with the platform's per-window capabilities.
//!  * Map delta: on a chained conversation the map is sent as a delta against the last map the model received
//!    (core map_delta.zig). The base advances only when the turn that carried it was answered, so a retried turn
//!    is diffed against what the model really holds.
//!
//! All state here is touched by the decision thread only (one writer).
const std = @import("std");
const moonwake = @import("moonwake");
const mac = @import("platform.zig");
const runtime = @import("runtime.zig");

const abi = moonwake.abi;
const injection = moonwake.injection;
const ladder = moonwake.action_ladder;
const map_delta = moonwake.map_delta;
const Runtime = runtime.Runtime;

pub const map_cap = 4096 + 256;

pub const State = struct {
    tainted: bool = false,
    /// map text the model holds (sent in the last answered turn), and the one in flight
    base: [map_cap]u8 = undefined,
    base_len: u16 = 0,
    pending: [map_cap]u8 = undefined,
    pending_len: u16 = 0,
    /// hash of the conversation head the in-flight map was sent on top of
    pending_head: u64 = 0,
    delta_buf: [map_cap]u8 = undefined,
    /// window-rung actions awaiting an outcome, and windows whose window rung failed or showed no effect this task
    lowered: [16]Lowered = @splat(.{}),
    lowered_next: u8 = 0,
    bg_denied: [8]u64 = @splat(0),
    bg_denied_next: u8 = 0,
};

const Lowered = struct { id: u64 = 0, window: u64 = 0 };

fn denied(g: *const State, window: u64) bool {
    for (g.bg_denied) |w| if (w != 0 and w == window) return true;
    return false;
}

/// Engine outcome of an agent action: a window-rung action that failed or showed no effect takes the window rung
/// away from that window for the rest of the task, so the next proposal goes to the foreground rung (which asks
/// for authorization) instead of failing the same way again.
pub fn onOutcome(rt: *Runtime, id: u64, reason: u32, detail: u32) void {
    const g = &rt.guard;
    for (&g.lowered) |*l| {
        if (l.id != id or id == 0) continue;
        if (reason == abi.RejectReason.failed or (reason == 0 and detail == abi.EffectDetail.none)) {
            if (!denied(g, l.window)) {
                g.bg_denied[g.bg_denied_next] = l.window;
                g.bg_denied_next = (g.bg_denied_next + 1) % @as(u8, g.bg_denied.len);
            }
        }
        l.* = .{};
        return;
    }
}

/// A new task (not a follow-up) starts clean: no taint, no map the model holds.
pub fn resetTask(g: *State) void {
    g.tainted = false;
    g.base_len = 0;
    g.pending_len = 0;
    g.pending_head = 0;
    g.lowered = @splat(.{});
    g.bg_denied = @splat(0);
}

/// Scans the turn's map; taints the task on the first hit.
pub fn scanContext(rt: *Runtime, map: []const u8) void {
    const g = &rt.guard;
    if (g.tainted or map.len == 0) return;
    const hit = injection.scan(map) orelse return;
    g.tainted = true;
    var pb: [96]u8 = undefined;
    rt.emitf(.warning, 0, "Possible prompt injection on screen (\"{s}\"): each further typing, press or submit step needs your confirmation.", .{injection.phraseText(hit, &pb)});
    rt.agent.addNote("", injection.model_note);
    rt.bumpStats("injection_taints", 1);
}

/// The proposal after taint: committing actions become consequential.
pub fn applyTaint(rt: *const Runtime, p: *abi.Propose) void {
    if (rt.guard.tainted) p.risk = injection.taintedRisk(p.kind, p.risk);
}

/// Lowers `p` on the action ladder. Only in background-first mode; the foreground rung is left to the engine's
/// authorization and confirmation policy.
pub fn lower(rt: *Runtime, p: *abi.Propose) void {
    if (!rt.opts.background_first) return;
    var t: ladder.Target = .{};
    const target_id = if (p.target != 0) p.target else if (p.kind == abi.ActionKind.type_text) rt.focusedElement() orelse 0 else 0;
    if (target_id != 0) {
        if (rt.engine.store.get(target_id)) |el| {
            if (el.geom_ver <= p.planned_at) t = .{ .present = true, .role = el.role, .flags = el.flags, .value_len = el.value_len };
        }
    }
    // Real window ids only: X11 XIDs and CGWindowIDs fit 32 bits; unmatched macOS AX windows have bit 63 set.
    const win = if (p.window_id != 0) p.window_id else inferWindow(rt, p, target_id);
    const window_known = win != 0 and win <= std.math.maxInt(u32);
    const caps: ladder.Caps = if (window_known and !denied(&rt.guard, win)) rt.input.backgroundCaps(win) else .{};
    const c = ladder.choose(p.kind, p.arg, p.text.slice(), t, window_known, caps);
    if (c.kind != p.kind) {
        rt.emitf(.status, 0, "ladder: {s} -> {s} rung", .{ kindName(p.kind), ladder.rungName(c.rung) });
        if (c.kind == abi.ActionKind.set_value and p.target == 0) p.target = target_id;
        p.kind = c.kind;
    }
    if (c.rung == .window) {
        // The window rung addresses one window; the engine validates it against the plan (closed, moved: stale).
        p.window_id = win;
        rt.guard.lowered[rt.guard.lowered_next] = .{ .id = p.action_id, .window = win };
        rt.guard.lowered_next = (rt.guard.lowered_next + 1) % @as(u8, rt.guard.lowered.len);
    }
    switch (c.rung) {
        .ax => rt.bumpStats("rung_ax", 1),
        .window => rt.bumpStats("rung_window", 1),
        .foreground => rt.bumpStats("rung_foreground", 1),
        .none => {},
    }
}

/// The window a model proposal acts on, when it names none: the bound element's window; for keys and typing the
/// window that really has keyboard focus; for pointer actions the topmost live window under the point. 0 when
/// unknown (the proposal then stays off the window rung).
fn inferWindow(rt: *Runtime, p: *const abi.Propose, target_id: u64) u64 {
    const K = abi.ActionKind;
    const c = &rt.ax_copy[rt.lastAxIndex()];
    if (target_id != 0) {
        for (c.nodes[0..c.n]) |*nd| if (nd.id == target_id) {
            if (nd.win_idx < c.n_wins) return c.wins[nd.win_idx].window_id;
            break;
        };
    }
    if (p.kind == K.key or p.kind == K.type_text) return c.focus_window_id;
    if (p.kind != K.click and p.kind != K.double_click and p.kind != K.scroll) return 0;
    rt.desk_mu.lock();
    defer rt.desk_mu.unlock();
    var best: u64 = 0;
    var best_z: i32 = -1;
    for (rt.desk_s.desk.wins) |*w| {
        if (!w.live or w.bounds.w <= 0 or w.bounds.h <= 0) continue;
        const b = w.bounds;
        if (p.x < b.x or p.y < b.y or p.x >= b.x +| b.w or p.y >= b.y +| b.h) continue;
        if (@as(i32, w.z) > best_z) {
            best_z = w.z;
            best = w.id;
        }
    }
    return best;
}

fn kindName(kind: u32) []const u8 {
    const K = abi.ActionKind;
    return switch (kind) {
        K.click => "click",
        K.double_click => "double_click",
        K.type_text => "type",
        K.key => "key",
        K.scroll => "scroll",
        else => "action",
    };
}

/// The map text to send this turn: full, a delta or an unchanged notice. `chained` tells whether the model still
/// holds the previous turn's input; `head` is the committed conversation head the request chains from.
pub fn mapForTurn(rt: *Runtime, full: []const u8, chained: bool, head: []const u8) []const u8 {
    const g = &rt.guard;
    const head_hash = std.hash.Wyhash.hash(0, head);
    // The in-flight map was answered once a newer response committed on top of it: it becomes the base. A retry
    // or an abandoned turn leaves the head unchanged, so the base stays what the model really holds.
    if (g.pending_len > 0 and head_hash != g.pending_head) {
        @memcpy(g.base[0..g.pending_len], g.pending[0..g.pending_len]);
        g.base_len = g.pending_len;
    }
    const n = @min(full.len, g.pending.len);
    @memcpy(g.pending[0..n], full[0..n]);
    g.pending_len = @intCast(n);
    g.pending_head = head_hash;
    if (!chained or g.base_len == 0) return full;
    const r = map_delta.write(g.base[0..g.base_len], full, &g.delta_buf);
    const out: []const u8 = switch (r) {
        .full => return full,
        .unchanged => |t| t,
        .delta => |t| t,
    };
    rt.bumpStats("map_deltas", 1);
    rt.bumpStats("map_bytes_saved", full.len -| out.len);
    return out;
}

/// The provider conversation was rotated: it holds no map, so the next map goes out in full and the delta
/// baseline restarts from it. The taint of the task is unaffected.
pub fn resetBaseline(rt: *Runtime) void {
    const g = &rt.guard;
    g.base_len = 0;
    g.pending_len = 0;
    g.pending_head = 0;
}
