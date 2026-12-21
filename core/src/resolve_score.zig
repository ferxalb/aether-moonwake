//! Candidate scoring, anchor resolution and relocalization.
const std = @import("std");
const abi = @import("abi.zig");
const desk_mod = @import("desk.zig");
const elements = @import("elements.zig");
const policy = @import("policy.zig");
const vision = @import("vision.zig");
const Desk = desk_mod.Desk;
const testing = std.testing;
const TestDesk = desk_mod.TestDesk;
const hub_resolve = @import("resolve.zig");

const Rect = hub_resolve.Rect;
const Anchor = hub_resolve.Anchor;
const Dir = hub_resolve.Dir;
const neighbors = hub_resolve.neighbors;
const Evidence = hub_resolve.Evidence;
const Resolution = hub_resolve.Resolution;
const exact_min = hub_resolve.exact_min;
const likely_min = hub_resolve.likely_min;
const exact_margin = hub_resolve.exact_margin;
const likely_margin = hub_resolve.likely_margin;

pub fn labelScore(a_lbl: []const u8, a_hash: u64, e: *const elements.Element) u32 {
    if (a_lbl.len == 0 and e.label_len == 0) return 90;
    if (a_lbl.len == 0 or e.label_len == 0) return 0;
    if (e.label_hash == a_hash) return 300;
    const c = e.label[0..e.label_len];
    if (policy.eqlIgnoreCase(a_lbl, c)) return 285;
    // A label that grew a counter ("Inbox (3)") or lost a mnemonic still identifies the control.
    if (a_lbl.len >= 3 and c.len >= 3 and (policy.startsWithIgnoreCase(c, a_lbl) or policy.startsWithIgnoreCase(a_lbl, c))) return 200;
    return 0;
}

/// Evidence score of candidate `slot` for `a`: 0..~1000, plus evidence bits.
/// `floor`: a candidate that cannot score above it even with every optional piece of evidence is rejected early (0)
/// without the O(n) neighbour search; callers that only need the best two pass the current runner-up.
pub fn scoreCandidate(d: *const Desk, a: *const Anchor, slot: u32, now: u64, frame: ?vision.Frame, ev: *u16, floor: u16) u16 {
    _ = now;
    const e = &d.store.elems[slot];
    const n = &d.nodes[slot];
    ev.* = 0;
    if (e.role != a.role) return 0;
    var s: u32 = 0;
    const dup = a.dup_n > 1;

    const ls = labelScore(a.label[0..a.label_len], a.label_hash, e);
    if (a.label_len > 0 and ls == 0) return 0; // a labelled control is never matched by position alone
    s += ls;
    if (ls > 0) ev.* |= Evidence.label;

    // hierarchy
    var path: u32 = 0;
    if (a.anc[0] != 0 and n.anc[0] == a.anc[0]) path += 80;
    if (a.anc[1] != 0 and n.anc[1] == a.anc[1]) path += 50;
    if (a.anc[2] != 0 and n.anc[2] == a.anc[2]) path += 20;
    if (path > 0) ev.* |= Evidence.path;
    s += path;

    // sibling ordinal (repeated controls)
    if (dup) {
        if (n.sib_ord == a.sib_ord and n.dup_n == a.dup_n) {
            s += 25;
            ev.* |= Evidence.ordinal;
        } else if (n.sib_ord == a.sib_ord) s += 10;
    } else if (n.dup_n == 1) {
        s += 40;
        ev.* |= Evidence.ordinal;
    }

    // geometry: window-relative centre distance and size, in 1/65535 units
    const cx_a: i32 = (@as(i32, a.rel[0]) + a.rel[2]) >> 1;
    const cy_a: i32 = (@as(i32, a.rel[1]) + a.rel[3]) >> 1;
    const cx_c: i32 = (@as(i32, n.rel[0]) + n.rel[2]) >> 1;
    const cy_c: i32 = (@as(i32, n.rel[1]) + n.rel[3]) >> 1;
    const dist: u32 = @abs(cx_a - cx_c) + @abs(cy_a - cy_c);
    const geo_full: u32 = if (dup) 60 else 120;
    const reach: u32 = if (a.in_scroll or n.nflags & desk_mod.NodeFlag.in_scroll != 0) 20000 else 6500; // ~10% of the window
    if (dist < reach) {
        const g = geo_full * (reach - dist) / reach;
        s += g;
        if (g * 2 >= geo_full) ev.* |= Evidence.geometry;
    }

    // Upper bound of what context, visual evidence and history can still add.
    if (floor > 0) {
        var max_ctx: u32 = 0;
        for (0..4) |i| {
            if (a.nbr[i] == 0) continue;
            const strong = a.nbr_text & (@as(u8, 1) << @intCast(i)) != 0;
            max_ctx += if (dup) (if (strong) (if (i < 2) @as(u32, 170) else 110) else 20) else (if (strong) 40 else 15);
        }
        if (s + max_ctx + 120 + 20 <= floor) return 0;
    }

    // context: nearest labelled neighbours. Among repeated controls a text neighbour (the row's name) is the one
    // piece of evidence that survives reordering, so it outweighs position; a different text neighbour is a
    // contradiction.
    var ctx: i32 = 0;
    const nbs_c = neighbors(d, slot);
    const dirs = [_]Dir{ .left, .right, .above, .below };
    for (dirs, 0..) |dir, i| {
        if (a.nbr[i] == 0) continue;
        const strong = a.nbr_text & (@as(u8, 1) << @intCast(i)) != 0;
        const horiz = i < 2;
        const w_match: i32 = if (dup) (if (strong) (if (horiz) 170 else 110) else 20) else (if (strong) 40 else 15);
        const w_miss: i32 = if (dup and strong) (if (horiz) 110 else 60) else if (strong) 20 else 0;
        const nb = nbs_c[@backingInt(dir)];
        if (nb.hash == a.nbr[i]) {
            ctx += w_match;
            ev.* |= Evidence.context;
        } else if (nb.text) ctx -= w_miss;
    }
    s = @intCast(@max(0, @as(i32, @intCast(s)) + ctx));

    // visual. With the live frame and a stored patch the candidate's current pixels are compared with the control's
    // remembered appearance (zero-normalised correlation: brightness, contrast and polarity invariant). Textured
    // controls whose pixels no longer resemble the anchor are flagged: stale or misleading accessibility data.
    // Without a frame, cached prints give soft supporting evidence only.
    if (frame != null and a.has_patch and Desk.fingerprintable(e) and a.fp.contrast >= 12) {
        var cp: [256]u8 = undefined;
        if (vision.lumaPatch(frame.?, e.frame, &cp, 16, 16)) {
            const corr = vision.correlation(&a.patch, &cp);
            const mag: i32 = @intCast(@abs(corr));
            if (mag >= 750) {
                s += if (corr > 0) 120 else 100;
                ev.* |= Evidence.visual;
            } else if (mag < 450) ev.* |= Evidence.visual_conflict;
        }
    } else if (a.fp.valid != 0 and n.fp.valid != 0) {
        const sim = vision.similarity(a.fp, n.fp);
        if (sim.score >= 700) {
            s += @as(u32, sim.score) * 80 / 1000;
            ev.* |= Evidence.visual;
        }
    }

    s += @min(n.hits, 5) * 4;

    if (e.flags & abi.AxFlag.enabled == 0) ev.* |= Evidence.disabled;
    if (e.flags & abi.AxFlag.offscreen != 0) ev.* |= Evidence.offscreen;
    return @intCast(@min(s, 1000));
}

pub fn windowAllowed(d: *const Desk, a: *const Anchor, wslot: u16) bool {
    const w = d.win(wslot) orelse return false;
    if (a.app_hash != 0 and w.app_hash != a.app_hash) return false;
    return true;
}

/// Resolve `a` against the current desk. `frame` (optional) enables on-demand visual comparison.
pub fn resolveAnchor(d: *Desk, a: *const Anchor, now: u64, frame: ?vision.Frame) Resolution {
    var best: u16 = 0;
    var best_slot: u32 = 0;
    var best_ev: u16 = 0;
    var second: u16 = 0;
    var second_slot: u32 = 0;
    // Incremental updates leave the band index invalid: rebuild once here, not a full node scan per candidate.
    for (d.wins, 0..) |*w, wi| {
        if (w.live and !w.spatial_valid and windowAllowed(d, a, @intCast(wi))) d.rebuildSpatial(@intCast(wi));
    }
    for (d.nodes, 0..) |*n, i| {
        if (!d.store.live[i] or n.win == desk_mod.no_win) continue;
        if (!windowAllowed(d, a, n.win)) continue;
        var ev: u16 = 0;
        const tc_match = a.title_class != 0 and d.wins[n.win].title_class == a.title_class;
        const floor = if (tc_match) second -| 25 else second;
        var sc = scoreCandidate(d, a, @intCast(i), now, frame, &ev, floor);
        if (sc == 0) continue;
        // Prefer the window whose title class matches (two windows of one app).
        if (tc_match) sc = @min(1000, sc + 25);
        if (sc > best) {
            second = best;
            second_slot = best_slot;
            best = sc;
            best_slot = @intCast(i);
            best_ev = ev;
        } else if (sc > second) {
            second = sc;
            second_slot = @intCast(i);
        }
    }
    var r: Resolution = .{ .score = best, .second = second, .evidence = best_ev, .slot = best_slot };
    if (best < likely_min) {
        r.status = .missing;
        return r;
    }
    const e = &d.store.elems[best_slot];
    r.rect = e.frame;
    r.ref = d.makeRef(best_slot);
    // occlusion: a pixel action at the centre would land on another window
    const n = &d.nodes[best_slot];
    const cx = e.frame.x + @divTrunc(e.frame.w, 2);
    const cy = e.frame.y + @divTrunc(e.frame.h, 2);
    if (d.topWindowAt(cx, cy)) |top| {
        if (top != n.win) r.evidence |= Evidence.occluded;
    }
    const margin = best - second;
    if (second >= likely_min and margin < likely_margin) {
        r.status = .ambiguous;
        r.alt_slot = second_slot;
        return r;
    }
    if (best_ev & Evidence.visual_conflict != 0 and best_ev & Evidence.label != 0) {
        r.status = .suspect;
        return r;
    }
    r.status = if (best >= exact_min and margin >= exact_margin) .exact else .likely;
    if (r.status == .likely and second >= likely_min and margin < exact_margin) {
        r.status = .ambiguous;
        r.alt_slot = second_slot;
    }
    return r;
}

/// Visual relocalization of an anchor that has a patch: searches the window (or `hint` area) for the patch and
/// returns the matched rectangle. This is evidence for apps without accessibility data and a cross-check for the
/// accessibility result. `scratch` holds the luma of the search area.
pub fn relocalize(d: *const Desk, a: *const Anchor, frame: vision.Frame, wslot: u16, scratch: []u8) ?struct { rect: Rect, cost: u32, second: u32 } {
    if (!a.has_patch) return null;
    const w = d.win(wslot) orelse return null;
    const search = frame.clip(w.bounds) orelse return null;
    // The patch is 16x16 luma of the control; match at the control's expected scale using the stored size when known.
    const m = vision.matchTemplate(frame, &a.patch, 16, 16, search, scratch, .zsad) orelse return null;
    return .{ .rect = .{ .x = m.x, .y = m.y, .w = a.fp.w, .h = a.fp.h }, .cost = m.cost, .second = m.second };
}

// ------------------------------------------------------------------------------------------------ queries
