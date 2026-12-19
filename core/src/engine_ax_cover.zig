//! Accessibility cover: AX-explained damage, strikes, rect geometry, pending reset and stats.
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

const max_subsume = hub_engine.max_subsume;
const max_win_rects = hub_engine.max_win_rects;
const cover_chunk = hub_engine.cover_chunk;
const Engine = hub_engine.Engine;
const contains = hub_engine.contains;
const check = hub_engine.Engine.check;

/// Unexplained damage is sent as pixels every time; the element loses AX cover for good after `strike_limit`
/// unexplained windows (one is often a race: pixels captured before the AX notification arrived).
pub const strike_limit = 3;
pub fn struckEl(el: *const elements.Element) bool {
    return el.strikes >= strike_limit;
}

pub fn describes(e: *const Engine, el: *const elements.Element) bool {
    return el.flags & abi.AxFlag.authoritative != 0 and el.flags & abi.AxFlag.secure == 0 and
        (e.cfg.flags & abi.ConfigFlag.trust_ax != 0 or !struckEl(el));
}

/// Side effects of one verification (element strikes, audit counters, attribution windows). Evaluation is pure:
/// it only records them here, `commitEffects` applies them once when the observation completes (emitted or
/// suppressed), so re-evaluating the same pending damage (budget waits) never double counts.
pub const Effects = struct {
    const Strike = struct { id: u64, ver: u64, frame: Rect, damage: Rect, damage_order: u64 };
    const Audit = struct { id: u64, ver: u64, frame: Rect };
    valid: bool = false,
    gen: u32 = 0,
    /// `self_press.seq` when the damage was evaluated: later presses cannot explain it at commit.
    ring_seq: u64 = 0,
    now: u64 = 0,
    n_strikes: u8 = 0,
    n_audits: u8 = 0,
    strikes: [max_win_rects]Strike = undefined,
    audits: [max_win_rects]Audit = undefined,
};

/// Apply the recorded effects of the latest verification exactly once and spend the attribution windows.
pub fn commitEffects(e: *Engine) void {
    const fx = &e.ax_fx;
    if (!fx.valid) return;
    fx.valid = false;
    for (fx.audits[0..fx.n_audits]) |a| {
        const slot = e.store.find(a.id) orelse continue;
        const el = &e.store.elems[slot];
        if (el.ver != a.ver or !std.meta.eql(el.frame, a.frame)) continue;
        if (el.flags & abi.AxFlag.authoritative == 0 or el.flags & abi.AxFlag.secure != 0) continue;
        el.audit_ctr +|= 1;
        if (el.audit_ctr < e.cfg.ax_audit_every) continue;
        el.audit_ctr = 0;
        e.stats.ax_audits += 1;
    }
    for (fx.strikes[0..fx.n_strikes]) |s| {
        const slot = e.store.find(s.id) orelse continue;
        const el = &e.store.elems[slot];
        if (el.ver != s.ver or !std.meta.eql(el.frame, s.frame) or struckEl(el)) continue;
        if (el.flags & abi.AxFlag.authoritative == 0 or el.flags & abi.AxFlag.secure != 0) continue;
        // The visible effect of our own verified press of this element is not evidence against its AX.
        if (e.self_press.explainsAsOf(el, s.damage, fx.gen, fx.now, fx.ring_seq, s.damage_order)) continue;
        el.strikes += 1;
        if (struckEl(el)) e.stats.ax_strikes += 1;
    }
    e.self_press.endWindow();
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
pub fn axCoverVerify(e: *Engine) u32 {
    e.ax_fx.valid = false;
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
    var judge: [64]?*elements.Element = @splat(null);
    // The window's rects are tested against one element a 32-lane chunk at a time: a few vector compares per chunk
    // (the element x rect loop is the hot path of the decision; P2). Their edges go to structure-of-arrays form in
    // the engine, so chunks load straight from there: nothing is spilled, the frame stays under one page (no stack
    // probe), and chunks wholly at or past n_win are skipped. Lanes past n_win inside the last chunk hold defined,
    // stale edges and are masked out by `lanes`.
    for (e.win[0..e.n_win], 0..) |r, i| {
        e.win_x0[i] = r.x;
        e.win_y0[i] = r.y;
        e.win_x1[i] = @as(i64, r.x) + r.w;
        e.win_y1[i] = @as(i64, r.y) + r.h;
    }
    const VC = @Vector(cover_chunk, i64);
    const MC = @Int(.unsigned, cover_chunk);
    const n_chunks = (e.n_win + cover_chunk - 1) / cover_chunk;
    const lanes: u64 = if (e.n_win == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(e.n_win)) - 1;
    for (st.elems, st.live) |*el, l| {
        if (!l or el.flags & abi.AxFlag.authoritative == 0 or el.flags & abi.AxFlag.secure != 0) continue;
        const area = @as(u64, @intCast(@max(el.frame.w, 0))) * @as(u64, @intCast(@max(el.frame.h, 0)));
        const fx0: VC = @splat(el.frame.x);
        const fy0: VC = @splat(el.frame.y);
        const fx1: VC = @splat(@as(i64, el.frame.x) + el.frame.w);
        const fy1: VC = @splat(@as(i64, el.frame.y) + el.frame.h);
        var m: u64 = 0; // bit i: containsRect(el.frame, win[i])
        inline for (0..max_win_rects / cover_chunk) |c| {
            if (c < n_chunks) {
                const o = c * cover_chunk;
                const x0: VC = e.win_x0[o..][0..cover_chunk].*;
                const y0: VC = e.win_y0[o..][0..cover_chunk].*;
                const x1: VC = e.win_x1[o..][0..cover_chunk].*;
                const y1: VC = e.win_y1[o..][0..cover_chunk].*;
                const bits = @as(MC, @bitCast(x0 >= fx0)) & @as(MC, @bitCast(y0 >= fy0)) &
                    @as(MC, @bitCast(x1 <= fx1)) & @as(MC, @bitCast(y1 <= fy1));
                m |= @as(u64, bits) << o;
            }
        }
        m &= lanes;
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
        }
    }
    e.ax_fx.n_strikes = 0;
    e.ax_fx.n_audits = 0;
    // spot checks: every ax_audit_every-th covered change of an element goes out as pixels. The element audited
    // for rect i is judge[i] when verdict[i] is by_change (both are always assigned together).
    if (e.cfg.ax_audit_every != abi.audit_never) {
        for (0..e.n_win) |j| {
            if (verdict[j] != .by_change) continue;
            const el = judge[j] orelse continue;
            const seen = for (0..j) |k| {
                if (verdict[k] == .by_change and judge[k] == el) break true;
            } else false;
            if (seen) continue; // once per element per window
            e.ax_fx.audits[e.ax_fx.n_audits] = .{ .id = el.id, .ver = el.ver, .frame = el.frame };
            e.ax_fx.n_audits += 1;
            if (el.audit_ctr +| 1 < e.cfg.ax_audit_every) continue;
            for (0..e.n_win) |i| if (verdict[i] == .by_change and judge[i] == el) {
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
    // Strike each element that failed to explain damage at most once per window (prevents instant 3-strike lockout).
    for (0..e.n_win) |i| {
        if (unexplained & (@as(u64, 1) << @intCast(i)) == 0) continue;
        const el = judge[i] orelse continue;
        if (struckEl(el)) continue;
        const seen = for (e.ax_fx.strikes[0..e.ax_fx.n_strikes]) |prev| {
            if (prev.id == el.id) break true;
        } else false;
        if (seen) continue;
        e.ax_fx.strikes[e.ax_fx.n_strikes] = .{ .id = el.id, .ver = el.ver, .frame = el.frame, .damage = e.win[i], .damage_order = e.win_order[i] };
        e.ax_fx.n_strikes += 1;
    }
    e.ax_fx.valid = true;
    e.ax_fx.gen = e.gen;
    e.ax_fx.ring_seq = e.self_press.seq;
    e.ax_fx.now = e.now;
    if (covered == 0) return 0;
    const all: u64 = if (e.n_win == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(e.n_win)) - 1;
    if (covered == all) e.tiles.clearAll() else e.tiles.keepOnly(e.win[0..e.n_win], covered);
    return before - e.tiles.dirty_count;
}

pub fn isCosmetic(e: *const Engine, r: Rect) bool {
    if (r.w <= 4 or r.h <= 4) return true;
    return @as(u64, @intCast(r.w)) * @as(u64, @intCast(r.h)) <= e.cfg.cosmetic_max_px;
}

pub fn axCoverOn(e: *const Engine) bool {
    return e.cfg.flags & abi.ConfigFlag.no_ax_cover == 0;
}

pub fn impliedDamage(e: *Engine, r: Rect) void {
    e.tiles.mark(r, e.seq);
    e.noteRect(r);
}

pub fn noteRect(e: *Engine, r: Rect) void {
    if (e.win_overflow or r.w <= 0 or r.h <= 0) return;
    for (e.win[0..e.n_win]) |w| if (std.meta.eql(w, r)) return;
    if (e.n_win == max_win_rects) {
        e.win_overflow = true;
        return;
    }
    e.ax_order +%= 1;
    if (e.ax_order == 0) e.ax_order = 1;
    e.win[e.n_win] = r;
    e.win_order[e.n_win] = e.ax_order;
    e.n_win += 1;
}

pub const intersectsPub = intersects;

pub fn intersects(a: Rect, b: Rect) bool {
    const ax1 = @as(i64, a.x) + @max(@as(i64, a.w), 0);
    const ay1 = @as(i64, a.y) + @max(@as(i64, a.h), 0);
    const bx1 = @as(i64, b.x) + @max(@as(i64, b.w), 0);
    const by1 = @as(i64, b.y) + @max(@as(i64, b.h), 0);
    return a.x < bx1 and b.x < ax1 and a.y < by1 and b.y < ay1;
}

pub fn containsRect(o: Rect, r: Rect) bool {
    return r.x >= o.x and r.y >= o.y and
        @as(i64, r.x) + r.w <= @as(i64, o.x) + o.w and @as(i64, r.y) + r.h <= @as(i64, o.y) + o.h;
}

/// Damage described by AX: pixels inside live, authoritative, non-secure elements are described by the AX delta
/// (content changed) or by state the model already has (content unchanged: caret blink, hover, focus ring).
/// Rect level first (exact: a damage rect fully inside such an element is dropped and the dirty set rebuilt from
/// the others), then tile level (tiles fully inside such an element). An authoritative element whose frame
/// intersects a non-authoritative element that changed since the last observation is skipped: that element may be
/// drawn on top of it (a notification, a popover). Bounded: O(max_elements x 64) per observation decision.
pub fn axCover(e: *Engine) u32 {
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

pub fn resetPending(e: *Engine) void {
    e.ax_fx.valid = false; // a dropped window's effects are never applied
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
