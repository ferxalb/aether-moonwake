//! Local resolution on the desk: reusable anchors, deterministic queries, action discovery and the compact structured
//! context given to models. Everything here is deterministic string and geometry work; none of it understands
//! natural language, and none of it ever guesses between equally good candidates.
//!
//! An anchor combines independent evidence so a control can be found again after the window moved, resized,
//! scrolled or reflowed:
//!   semantic   role + label (+ app and title class of the window)
//!   hierarchy  hashes of the parent, grandparent and great-grandparent
//!   ordinal    position among siblings that share role and label (repeated controls)
//!   geometry   window-relative rectangle (weak inside scrolled containers)
//!   context    the nearest labelled neighbours to the left, right, above and below
//!   visual     appearance fingerprint (polarity-aware) and, in memory only, a 16x16 luma patch
//! Resolution scores every candidate, then requires both an absolute score and a margin over the runner-up.
const std = @import("std");
const abi = @import("abi.zig");
const desk_mod = @import("desk.zig");
const elements = @import("elements.zig");
const policy = @import("policy.zig");
const vision = @import("vision.zig");
const Desk = desk_mod.Desk;
const Rect = abi.Rect;

pub const label_cap = 48;

pub const Anchor = struct {
    role: u8 = 0,
    label_len: u8 = 0,
    label: [label_cap]u8 = undefined,
    label_hash: u64 = 0,
    app_hash: u64 = 0,
    title_class: u64 = 0,
    anc: [3]u64 = @splat(0),
    sib_ord: u16 = 0,
    dup_n: u16 = 1,
    rel: [4]u16 = @splat(0),
    /// Label hashes of the nearest labelled neighbour on the left, right, above and below (0 = none).
    nbr: [4]u64 = @splat(0),
    /// Bit i set: neighbour i is a text-bearing control (label, entry, list item): strong context.
    nbr_text: u8 = 0,
    in_scroll: bool = false,
    fp: vision.Fingerprint = .{},
    has_patch: bool = false,
    /// Memory only: never serialised.
    patch: [256]u8 = undefined,
    ok_count: u16 = 0,
    bad_count: u16 = 0,

    pub fn labelSlice(a: *const Anchor) []const u8 {
        return a.label[0..a.label_len];
    }
};

fn lowerHash(s: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (s) |c| h = (h ^ policy.toLowerAscii(c)) *% 0x100000001b3;
    return h | 1;
}

const Dir = enum(u2) { left, right, above, below };

/// Nearest labelled neighbour of `slot` in direction `dir` within its window (label hash, 0 when none). Prefers text
/// roles (labels, entries, list items) over other controls.
pub const Nbr = struct { hash: u64 = 0, text: bool = false };

fn checkNeighborHoriz(d: *const Desk, slot: u32, me: *const elements.Element, f: Rect, i: u32, out: *[4]Nbr, best_gap: *[4]i64) void {
    if (i == slot or !d.store.live[i]) return;
    const e = &d.store.elems[i];
    if (e.label_len == 0 or e.frame.w <= 0 or e.frame.h <= 0 or e.role == 1) return;
    if (e.id == me.parent or e.label_hash == me.label_hash) return;
    const g = e.frame;
    const ov_y = @min(f.y + f.h, g.y + g.h) - @max(f.y, g.y);
    if (ov_y * 2 < @min(f.h, g.h)) return;
    const text = e.role == 5 or e.role == 3 or e.role == 15 or e.role == 16;
    const gap_l: i64 = @as(i64, f.x) - (g.x + g.w);
    if (gap_l >= -2 and ((text and !out[0].text) or (text == out[0].text and gap_l < best_gap[0]))) {
        out[0] = .{ .hash = e.label_hash, .text = text };
        best_gap[0] = gap_l;
    }
    const gap_r: i64 = @as(i64, g.x) - (f.x + f.w);
    if (gap_r >= -2 and ((text and !out[1].text) or (text == out[1].text and gap_r < best_gap[1]))) {
        out[1] = .{ .hash = e.label_hash, .text = text };
        best_gap[1] = gap_r;
    }
}

fn checkNeighborVert(d: *const Desk, slot: u32, me: *const elements.Element, f: Rect, i: u32, out: *[4]Nbr, best_gap: *[4]i64) void {
    if (i == slot or !d.store.live[i]) return;
    const e = &d.store.elems[i];
    if (e.label_len == 0 or e.frame.w <= 0 or e.frame.h <= 0 or e.role == 1) return;
    if (e.id == me.parent or e.label_hash == me.label_hash) return;
    const g = e.frame;
    const ov_x = @min(f.x + f.w, g.x + g.w) - @max(f.x, g.x);
    if (ov_x * 2 < @min(f.w, g.w)) return;
    const text = e.role == 5 or e.role == 3 or e.role == 15 or e.role == 16;
    const gap_a: i64 = @as(i64, f.y) - (g.y + g.h);
    if (gap_a >= -2 and ((text and !out[2].text) or (text == out[2].text and gap_a < best_gap[2]))) {
        out[2] = .{ .hash = e.label_hash, .text = text };
        best_gap[2] = gap_a;
    }
    const gap_b: i64 = @as(i64, g.y) - (f.y + f.h);
    if (gap_b >= -2 and ((text and !out[3].text) or (text == out[3].text and gap_b < best_gap[3]))) {
        out[3] = .{ .hash = e.label_hash, .text = text };
        best_gap[3] = gap_b;
    }
}

pub fn neighbors(d: *const Desk, slot: u32) [4]Nbr {
    var out: [4]Nbr = @splat(.{});
    const me = d.elem(slot) orelse return out;
    const wi = d.nodes[slot].win;
    const f = me.frame;
    var best_gap: [4]i64 = @splat(std.math.maxInt(i64));
    if (d.win(wi)) |w| {
        if (w.spatial_valid and d.cfg.display_w >= desk_mod.spatial_bands and d.cfg.display_h >= desk_mod.spatial_bands) {
            // Exact Y-band scan for left/right neighbors + overflow band
            const y0 = Desk.bandOf(f.y, d.cfg.display_h) -| 2;
            const y1 = @min(desk_mod.spatial_bands - 1, Desk.bandOf(f.y + f.h, d.cfg.display_h) + 2);
            var yb = y0;
            while (yb <= y1) : (yb += 1) {
                var cur = w.y_head[yb];
                while (cur != desk_mod.no_slot) : (cur = d.y_next[cur]) {
                    checkNeighborHoriz(d, slot, me, f, cur, &out, &best_gap);
                }
            }
            var cur_yo = w.y_head[desk_mod.spatial_bands];
            while (cur_yo != desk_mod.no_slot) : (cur_yo = d.y_next[cur_yo]) {
                checkNeighborHoriz(d, slot, me, f, cur_yo, &out, &best_gap);
            }
            // Exact X-band scan for above/below neighbors + overflow band
            const x0 = Desk.bandOf(f.x, d.cfg.display_w) -| 2;
            const x1 = @min(desk_mod.spatial_bands - 1, Desk.bandOf(f.x + f.w, d.cfg.display_w) + 2);
            var xb = x0;
            while (xb <= x1) : (xb += 1) {
                var cur = w.x_head[xb];
                while (cur != desk_mod.no_slot) : (cur = d.x_next[cur]) {
                    checkNeighborVert(d, slot, me, f, cur, &out, &best_gap);
                }
            }
            var cur_xo = w.x_head[desk_mod.spatial_bands];
            while (cur_xo != desk_mod.no_slot) : (cur_xo = d.x_next[cur_xo]) {
                checkNeighborVert(d, slot, me, f, cur_xo, &out, &best_gap);
            }
            return out;
        }
    }
    for (d.nodes, 0..) |*n, i| {
        if (i == slot or n.win != wi or !d.store.live[i]) continue;
        checkNeighborHoriz(d, slot, me, f, @intCast(i), &out, &best_gap);
        checkNeighborVert(d, slot, me, f, @intCast(i), &out, &best_gap);
    }
    return out;
}

/// Capture an anchor for element `slot`. With a frame the visual print (and a luma patch for non-sensitive roles)
/// are included.
pub fn makeAnchor(d: *const Desk, slot: u32, frame: ?vision.Frame) ?Anchor {
    const e = d.elem(slot) orelse return null;
    const n = d.nodeAt(slot).?;
    const w = d.win(n.win) orelse return null;
    var a: Anchor = .{};
    a.role = @intCast(@min(e.role, 255));
    a.label_len = @intCast(@min(e.label_len, label_cap));
    @memcpy(a.label[0..a.label_len], e.label[0..a.label_len]);
    a.label_hash = e.label_hash;
    a.app_hash = w.app_hash;
    a.title_class = w.title_class;
    a.anc = n.anc;
    a.sib_ord = n.sib_ord;
    a.dup_n = n.dup_n;
    a.rel = n.rel;
    a.in_scroll = n.nflags & desk_mod.NodeFlag.in_scroll != 0;
    const nbs = neighbors(d, slot);
    inline for (.{ Dir.left, Dir.right, Dir.above, Dir.below }, 0..) |dir, i| {
        const nb = nbs[@intFromEnum(dir)];
        a.nbr[i] = nb.hash;
        if (nb.text) a.nbr_text |= @as(u8, 1) << @intCast(i);
    }
    if (n.fp.valid != 0) a.fp = n.fp;
    if (frame) |f| {
        if (Desk.fingerprintable(e)) {
            if (vision.fingerprint(f, e.frame)) |fp| a.fp = fp;
            if (vision.lumaPatch(f, e.frame, &a.patch, 16, 16)) a.has_patch = true;
        }
    }
    return a;
}

pub const Status = enum(u8) {
    /// One candidate clearly satisfies the anchor.
    exact,
    /// Probably right; fine for routine actions with verification.
    likely,
    /// Several candidates are nearly equally good: the caller must not choose.
    ambiguous,
    /// No candidate reaches the minimum evidence.
    missing,
    /// Semantics agree but the pixels disagree (stale or misleading accessibility data).
    suspect,
};

pub const Evidence = struct {
    pub const label: u16 = 1 << 0;
    pub const path: u16 = 1 << 1;
    pub const ordinal: u16 = 1 << 2;
    pub const geometry: u16 = 1 << 3;
    pub const context: u16 = 1 << 4;
    pub const visual: u16 = 1 << 5;
    pub const visual_conflict: u16 = 1 << 6;
    pub const occluded: u16 = 1 << 7;
    pub const offscreen: u16 = 1 << 8;
    pub const disabled: u16 = 1 << 9;
};

pub const Resolution = struct {
    status: Status = .missing,
    slot: u32 = 0,
    ref: u64 = 0,
    score: u16 = 0,
    second: u16 = 0,
    evidence: u16 = 0,
    rect: Rect = .{},
    /// Second candidate when ambiguous (slot, valid when status == .ambiguous).
    alt_slot: u32 = 0,
};

pub const exact_min: u16 = 640;
pub const likely_min: u16 = 430;
pub const exact_margin: u16 = 90;
pub const likely_margin: u16 = 70;

fn labelScore(a_lbl: []const u8, a_hash: u64, e: *const elements.Element) u32 {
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
        const nb = nbs_c[@intFromEnum(dir)];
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

fn windowAllowed(d: *const Desk, a: *const Anchor, wslot: u16) bool {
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
    for (d.nodes, 0..) |*n, i| {
        if (!d.store.live[i] or n.win == desk_mod.no_win) continue;
        if (!windowAllowed(d, a, n.win)) continue;
        var ev: u16 = 0;
        var sc = scoreCandidate(d, a, @intCast(i), now, frame, &ev, second);
        if (sc == 0) continue;
        // Prefer the window whose title class matches (two windows of one app).
        const w = &d.wins[n.win];
        if (a.title_class != 0 and w.title_class == a.title_class) sc = @min(1000, sc + 25);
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

pub const Rel = enum(u8) { none, left_of, right_of, above, below, near, inside };

pub const Query = struct {
    text: [64]u8 = undefined,
    text_len: u8 = 0,
    role: u32 = 0,
    in_win: [32]u8 = undefined,
    in_len: u8 = 0,
    app: [24]u8 = undefined,
    app_len: u8 = 0,
    rel: Rel = .none,
    ref_text: [64]u8 = undefined,
    ref_len: u8 = 0,
    nth: u16 = 0,
    enabled: bool = false,
    focused: bool = false,
    visible: bool = false,
    editable: bool = false,
    interactive: bool = false,
    bad: bool = false,
};

const role_words = [_]struct { w: []const u8, role: u32 }{
    .{ .w = "button", .role = 2 },       .{ .w = "textfield", .role = 3 },    .{ .w = "field", .role = 3 },
    .{ .w = "entry", .role = 3 },        .{ .w = "textarea", .role = 4 },     .{ .w = "text", .role = 5 },
    .{ .w = "label", .role = 5 },        .{ .w = "checkbox", .role = 6 },     .{ .w = "radio", .role = 7 },
    .{ .w = "combo", .role = 8 },        .{ .w = "menuitem", .role = 9 },     .{ .w = "link", .role = 10 },
    .{ .w = "tab", .role = 13 },         .{ .w = "listitem", .role = 15 },    .{ .w = "row", .role = 15 },
    .{ .w = "cell", .role = 16 },        .{ .w = "slider", .role = 17 },      .{ .w = "spinbutton", .role = 18 },
    .{ .w = "treeitem", .role = 22 },    .{ .w = "window", .role = 1 },
};

fn isSep(c: u8) bool {
    return c == ' ' or c == '\t';
}

const Tok = struct { s: []const u8, quoted: bool };

fn nextTok(src: []const u8, pos: *usize) ?Tok {
    while (pos.* < src.len and isSep(src[pos.*])) pos.* += 1;
    if (pos.* >= src.len) return null;
    if (src[pos.*] == '"' or src[pos.*] == '\'') {
        const q = src[pos.*];
        const start = pos.* + 1;
        var i = start;
        while (i < src.len and src[i] != q) i += 1;
        pos.* = @min(src.len, i + 1);
        return .{ .s = src[start..i], .quoted = true };
    }
    const start = pos.*;
    while (pos.* < src.len and !isSep(src[pos.*])) pos.* += 1;
    return .{ .s = src[start..pos.*], .quoted = false };
}

fn setText(dst: []u8, len: *u8, s: []const u8) void {
    const n = @min(s.len, dst.len);
    @memcpy(dst[0..n], s[0..n]);
    len.* = @intCast(n);
}

fn appendText(dst: []u8, len: *u8, s: []const u8) void {
    var l: usize = len.*;
    if (l > 0 and l < dst.len) {
        dst[l] = ' ';
        l += 1;
    }
    const n = @min(s.len, dst.len - l);
    @memcpy(dst[l .. l + n], s[0..n]);
    len.* = @intCast(l + n);
}

/// Parse the deterministic query language. Never fails: unparsable input yields `bad`.
///   [role] [text...] [relation "ref"] [in "window"] [app:name] [nth:N] [enabled] [focused] [visible] [editable]
/// Relations: left of, right of, above, below, near, inside.
pub fn parseQuery(src: []const u8) Query {
    var q: Query = .{};
    var pos: usize = 0;
    var in_ref = false;
    var first = true;
    while (nextTok(src, &pos)) |t| {
        const low_buf_len = @min(t.s.len, 32);
        var lb: [32]u8 = undefined;
        for (t.s[0..low_buf_len], 0..) |c, i| lb[i] = policy.toLowerAscii(c);
        const w = lb[0..low_buf_len];
        if (!t.quoted) {
            if (std.mem.startsWith(u8, w, "role:")) {
                for (role_words) |rw| if (std.mem.eql(u8, w[5..], rw.w)) {
                    q.role = rw.role;
                };
                if (q.role == 0) q.bad = true;
                continue;
            }
            if (std.mem.startsWith(u8, w, "nth:")) {
                q.nth = std.fmt.parseInt(u16, w[4..], 10) catch 0;
                continue;
            }
            if (std.mem.startsWith(u8, w, "app:")) {
                setText(&q.app, &q.app_len, t.s[4..]);
                continue;
            }
            if (std.mem.startsWith(u8, w, "in:")) {
                setText(&q.in_win, &q.in_len, t.s[3..]);
                continue;
            }
            if (std.mem.eql(u8, w, "in") or std.mem.eql(u8, w, "inside")) {
                if (std.mem.eql(u8, w, "inside") and q.text_len > 0) {
                    q.rel = .inside;
                    in_ref = true;
                    continue;
                }
                if (nextTok(src, &pos)) |nt| setText(&q.in_win, &q.in_len, nt.s) else q.bad = true;
                continue;
            }
            if (std.mem.eql(u8, w, "enabled")) {
                q.enabled = true;
                continue;
            }
            if (std.mem.eql(u8, w, "focused")) {
                q.focused = true;
                continue;
            }
            if (std.mem.eql(u8, w, "visible")) {
                q.visible = true;
                continue;
            }
            if (std.mem.eql(u8, w, "editable")) {
                q.editable = true;
                continue;
            }
            if (std.mem.eql(u8, w, "left") or std.mem.eql(u8, w, "right")) {
                // "left of" / "right of"
                var p2 = pos;
                if (nextTok(src, &p2)) |nt| {
                    if (std.ascii.eqlIgnoreCase(nt.s, "of")) {
                        pos = p2;
                        q.rel = if (w[0] == 'l') .left_of else .right_of;
                        in_ref = true;
                        continue;
                    }
                }
            }
            if (std.mem.eql(u8, w, "above") or std.mem.eql(u8, w, "over")) {
                q.rel = .above;
                in_ref = true;
                continue;
            }
            if (std.mem.eql(u8, w, "below") or std.mem.eql(u8, w, "under")) {
                q.rel = .below;
                in_ref = true;
                continue;
            }
            if (std.mem.eql(u8, w, "near") or std.mem.eql(u8, w, "beside")) {
                q.rel = .near;
                in_ref = true;
                continue;
            }
            if (first and !in_ref) {
                for (role_words) |rw| if (std.mem.eql(u8, w, rw.w)) {
                    q.role = rw.role;
                    first = false;
                    break;
                };
                if (!first) continue;
            }
        }
        first = false;
        if (in_ref) appendText(&q.ref_text, &q.ref_len, t.s) else appendText(&q.text, &q.text_len, t.s);
    }
    if (q.rel != .none and q.ref_len == 0) q.bad = true;
    if (q.text_len == 0 and q.role == 0 and q.rel == .none and q.focused == false and q.in_len == 0 and q.app_len == 0) q.bad = true;
    return q;
}

pub const Hit = struct {
    slot: u32 = 0,
    ref: u64 = 0,
    score: u32 = 0,
    rect: Rect = .{},
    role: u32 = 0,
    win: u16 = 0,
};

fn textScore(e: *const elements.Element, text: []const u8) u32 {
    if (text.len == 0) return 10;
    const secure = e.flags & abi.AxFlag.secure != 0;
    const lbl = e.label[0..e.label_len];
    const val: []const u8 = if (secure) &.{} else e.value[0..e.value_len];
    if (lbl.len > 0 and policy.eqlIgnoreCase(lbl, text)) return 100;
    if (lbl.len > 0 and policy.startsWithIgnoreCase(lbl, text)) return 80;
    if (lbl.len > 0 and policy.containsIgnoreCase(lbl, text)) return 60;
    if (val.len > 0 and policy.eqlIgnoreCase(val, text)) return 50;
    if (val.len > 0 and policy.containsIgnoreCase(val, text)) return 35;
    return 0;
}

fn relHolds(rel: Rel, t: Rect, r: Rect) ?i64 {
    // Returns the gap (>= 0 is a clean relation) or null when the relation does not hold.
    switch (rel) {
        .left_of => {
            const ov = @min(t.y + t.h, r.y + r.h) - @max(t.y, r.y);
            if (ov * 2 < @min(t.h, r.h)) return null;
            const gap = @as(i64, r.x) - (t.x + t.w);
            return if (gap >= -2) gap else null;
        },
        .right_of => {
            const ov = @min(t.y + t.h, r.y + r.h) - @max(t.y, r.y);
            if (ov * 2 < @min(t.h, r.h)) return null;
            const gap = @as(i64, t.x) - (r.x + r.w);
            return if (gap >= -2) gap else null;
        },
        .above => {
            const ov = @min(t.x + t.w, r.x + r.w) - @max(t.x, r.x);
            if (ov * 2 < @min(t.w, r.w)) return null;
            const gap = @as(i64, r.y) - (t.y + t.h);
            return if (gap >= -2) gap else null;
        },
        .below => {
            const ov = @min(t.x + t.w, r.x + r.w) - @max(t.x, r.x);
            if (ov * 2 < @min(t.w, r.w)) return null;
            const gap = @as(i64, t.y) - (r.y + r.h);
            return if (gap >= -2) gap else null;
        },
        .near => {
            const cx = (@as(i64, t.x) + @divTrunc(t.w, 2)) - (@as(i64, r.x) + @divTrunc(r.w, 2));
            const cy = (@as(i64, t.y) + @divTrunc(t.h, 2)) - (@as(i64, r.y) + @divTrunc(r.h, 2));
            return @intCast(@min(std.math.maxInt(i32), @abs(cx) + @abs(cy)));
        },
        .inside => {
            if (t.x >= r.x and t.y >= r.y and t.x + t.w <= r.x + r.w and t.y + t.h <= r.y + r.h) return 0;
            return null;
        },
        .none => return 0,
    }
}

fn winMatches(d: *const Desk, q: *const Query, wslot: u16) bool {
    const w = d.win(wslot) orelse return false;
    if (q.in_len > 0 and !policy.containsIgnoreCase(w.title[0..w.title_len], q.in_win[0..q.in_len])) return false;
    if (q.app_len > 0 and !policy.containsIgnoreCase(w.app[0..w.app_len], q.app[0..q.app_len])) return false;
    return true;
}

/// Run a parsed query. Hits are ordered best first (score, then smaller area); at most `out.len` are returned.
/// Relative queries pick, per target, the nearest satisfying reference, so "button right of 'Name'" ranks the
/// closest button to the right of any element labelled Name.
pub fn runQuery(d: *Desk, q: *const Query, out: []Hit) u32 {
    var overflow_tied = false;
    return runQueryTracked(d, q, out, &overflow_tied);
}

fn runQueryTracked(d: *Desk, q: *const Query, out: []Hit, overflow_tied: *bool) u32 {
    overflow_tied.* = false;
    if (q.bad or out.len == 0) return 0;
    const text = q.text[0..q.text_len];
    // reference candidates for relative queries
    var refs: [8]Rect = undefined;
    var n_refs: usize = 0;
    if (q.rel != .none) {
        const rt = q.ref_text[0..q.ref_len];
        for (d.nodes, 0..) |*n, i| {
            if (!d.store.live[i] or n.win == desk_mod.no_win or !winMatches(d, q, n.win)) continue;
            const e = &d.store.elems[i];
            if (e.frame.w <= 0 or e.frame.h <= 0) continue;
            if (textScore(e, rt) >= 60 and n_refs < refs.len) {
                refs[n_refs] = e.frame;
                n_refs += 1;
            }
        }
        if (n_refs == 0) return 0;
    }
    var count: u32 = 0;
    var skipped_nth: u32 = 0;
    for (d.nodes, 0..) |*n, i| {
        if (!d.store.live[i] or n.win == desk_mod.no_win or !winMatches(d, q, n.win)) continue;
        const e = &d.store.elems[i];
        if (e.frame.w < 2 or e.frame.h < 2) continue;
        if (q.role != 0 and e.role != q.role) continue;
        if (q.enabled and e.flags & abi.AxFlag.enabled == 0) continue;
        if (q.focused and e.flags & abi.AxFlag.focused == 0) continue;
        if (q.visible and (e.flags & abi.AxFlag.offscreen != 0 or d.wins[n.win].vis_pm < 100)) continue;
        if (q.editable and e.flags & abi.AxFlag.editable == 0 and e.role != 3 and e.role != 4) continue;
        var score = textScore(e, text);
        if (score == 0) continue;
        if (q.role == 0 and text.len == 0 and q.focused == false) continue;
        if (elements.Store.isInteractive(e.role)) score += 15;
        if (e.flags & abi.AxFlag.enabled != 0) score += 5;
        if (q.rel != .none) {
            var best_gap: i64 = std.math.maxInt(i64);
            for (refs[0..n_refs]) |r| {
                if (r.x == e.frame.x and r.y == e.frame.y and r.w == e.frame.w and r.h == e.frame.h) continue;
                if (relHolds(q.rel, e.frame, r)) |g| best_gap = @min(best_gap, g);
            }
            if (best_gap == std.math.maxInt(i64)) continue;
            // nearer is better: up to +40
            score += @intCast(@max(0, 40 - @min(40, @divTrunc(best_gap, 8))));
        }
        const h: Hit = .{ .slot = @intCast(i), .score = score, .rect = e.frame, .role = e.role, .win = n.win };
        // insertion into the bounded, sorted result
        const area = @as(i64, e.frame.w) * e.frame.h;
        var at: u32 = count;
        var j: u32 = 0;
        while (j < count) : (j += 1) {
            const o = out[j];
            const oa = @as(i64, o.rect.w) * o.rect.h;
            if (h.score > o.score or (h.score == o.score and area < oa)) {
                at = j;
                break;
            }
        }
        if (at < out.len) {
            if (count == out.len and out[out.len - 1].score == out[0].score and h.score == out[0].score) {
                overflow_tied.* = true;
            } else if (count > 0 and h.score > out[0].score) {
                overflow_tied.* = false;
            }
            const limit: u32 = if (count < out.len) count else @intCast(out.len - 1);
            var k = limit;
            while (k > at) : (k -= 1) out[k] = out[k - 1];
            out[at] = h;
            if (count < out.len) count += 1;
        } else if (count > 0 and h.score == out[0].score) {
            overflow_tied.* = true;
        }
    }
    _ = &skipped_nth;
    // nth: pick the Nth hit (1-based)
    if (q.nth > 0) {
        if (q.nth > count) return 0;
        out[0] = out[q.nth - 1];
        count = 1;
    }
    var k: u32 = 0;
    while (k < count) : (k += 1) out[k].ref = d.makeRef(out[k].slot);
    return count;
}

pub const Answer = struct {
    status: Status,
    hit: Hit = .{},
    alt: Hit = .{},
    n: u32 = 0,
};

fn isDescendantOf(d: *const Desk, child_slot: u32, anc_slot: u32) bool {
    const anc = d.elem(anc_slot) orelse return false;
    var cur = (d.elem(child_slot) orelse return false).parent;
    var depth: u8 = 0;
    while (cur != 0 and depth < 8) : (depth += 1) {
        if (cur == anc.id) return true;
        const ps = d.store.find(cur) orelse return false;
        cur = d.store.elems[ps].parent;
    }
    return false;
}

fn isWrapperRole(role: u32) bool {
    return role == 0 or role == 6 or role == 10 or role == 13; // unknown, static_text, group, image
}

fn nearSameRect(a: Rect, b: Rect) bool {
    return @abs(a.x - b.x) <= 8 and @abs(a.y - b.y) <= 8 and @abs(a.w - b.w) <= 16 and @abs(a.h - b.h) <= 16;
}

/// True when two hits are a Chromium-style wrapper pair (parent interactive control + child label/wrapper node
/// with the same label inside the same visual frame), rather than two independently selectable nested controls
/// (e.g. nested treeitems or listitems).
fn isSameControlWrapper(d: *const Desk, a: Hit, b: Hit) bool {
    if (a.win != b.win) return false;
    const ea = d.elem(a.slot) orelse return false;
    const eb = d.elem(b.slot) orelse return false;
    if (ea.label_hash != eb.label_hash) return false;
    if (!desk_mod.intersects(ea.frame, eb.frame)) return false;
    const a_in_b = isDescendantOf(d, a.slot, b.slot);
    const b_in_a = !a_in_b and isDescendantOf(d, b.slot, a.slot);
    if (!a_in_b and !b_in_a) return false;
    const child = if (a_in_b) ea else eb;
    const parent = if (a_in_b) eb else ea;
    // Non-interactive child (static_text/group/image) inside an interactive control with the same label.
    if (isWrapperRole(child.role) and elements.Store.isInteractive(parent.role)) return true;
    // Direct Chromium button/link wrapper pair (same button/link role and closely matching bounding box).
    if ((parent.role == 2 or parent.role == 5) and child.role == parent.role and nearSameRect(parent.frame, child.frame)) return true;
    return false;
}

/// Resolve a text query to ONE element or refuse: exact when the best hit is clearly better than the runner-up,
/// ambiguous when two distinct hits tie, missing when there is none. Never selects between distinct equals.
pub fn resolveQuery(d: *Desk, q: *const Query) Answer {
    var hits: [8]Hit = undefined;
    var overflow_tied = false;
    const n = runQueryTracked(d, q, &hits, &overflow_tied);
    if (n == 0) return .{ .status = .missing };
    if (n > 1 and hits[0].score == hits[1].score and q.nth == 0) {
        if (overflow_tied) {
            return .{ .status = .ambiguous, .hit = hits[0], .alt = hits[1], .n = n };
        }
        // Deduplicate parent-child wrappers of the same visual control (e.g. Chromium link/button + inner text).
        var best = hits[0];
        var distinct_tie: ?Hit = null;
        var k: u32 = 1;
        while (k < n and hits[k].score == best.score) : (k += 1) {
            if (isSameControlWrapper(d, best, hits[k])) {
                // Prefer the outer interactive ancestor over its inner wrapper child.
                if (isDescendantOf(d, best.slot, hits[k].slot)) best = hits[k];
            } else {
                distinct_tie = hits[k];
                break;
            }
        }
        if (distinct_tie) |alt| {
            return .{ .status = .ambiguous, .hit = best, .alt = alt, .n = n };
        }
        return .{ .status = if (best.score >= 100) .exact else .likely, .hit = best, .n = 1 };
    }
    return .{ .status = if (hits[0].score >= 100) .exact else .likely, .hit = hits[0], .n = n };
}

// ------------------------------------------------------------------------------------------------ actions

pub const ActionBit = struct {
    pub const press: u16 = 1 << 0;
    pub const toggle: u16 = 1 << 1;
    pub const set_value: u16 = 1 << 2;
    pub const focus: u16 = 1 << 3;
    pub const select: u16 = 1 << 4;
    pub const scroll_into_view: u16 = 1 << 5;
    pub const click_at: u16 = 1 << 6;
    pub const type_text: u16 = 1 << 7;
    pub const expand: u16 = 1 << 8;
};

/// Which operations are meaningful for an element, from role, state flags and window visibility. Discovery only: the
/// engine still validates and confirms every action.
pub fn actionsFor(d: *const Desk, slot: u32) u16 {
    const e = d.elem(slot) orelse return 0;
    const n = d.nodeAt(slot).?;
    var m: u16 = 0;
    const enabled = e.flags & abi.AxFlag.enabled != 0;
    const secure = e.flags & abi.AxFlag.secure != 0;
    switch (e.role) {
        2, 9, 10, 13 => if (enabled) {
            m |= ActionBit.press;
        },
        6, 7 => if (enabled) {
            m |= ActionBit.press | ActionBit.toggle;
        },
        8 => if (enabled) {
            m |= ActionBit.press | ActionBit.expand;
        },
        3, 4, 14 => if (enabled) {
            m |= ActionBit.set_value | ActionBit.focus | ActionBit.type_text;
        },
        15, 16, 22 => {
            m |= ActionBit.select;
            if (e.flags & abi.AxFlag.has_action != 0) m |= ActionBit.press;
        },
        17, 18 => if (enabled) {
            m |= ActionBit.set_value | ActionBit.focus;
        },
        else => {},
    }
    if (e.flags & abi.AxFlag.focusable != 0 and enabled) m |= ActionBit.focus;
    if (e.flags & abi.AxFlag.editable != 0 and enabled) m |= ActionBit.set_value | ActionBit.type_text;
    if (e.flags & abi.AxFlag.has_action != 0 and enabled and e.role != 1) m |= ActionBit.press;
    if (e.flags & abi.AxFlag.expanded != 0 or e.role == 22) m |= ActionBit.expand;
    if (n.nflags & desk_mod.NodeFlag.in_scroll != 0 and (e.flags & abi.AxFlag.offscreen != 0 or e.flags & abi.AxFlag.showing == 0)) m |= ActionBit.scroll_into_view;
    if (!secure and d.win(n.win) != null and e.frame.w > 0 and e.frame.h > 0) {
        const cx = e.frame.x + @divTrunc(e.frame.w, 2);
        const cy = e.frame.y + @divTrunc(e.frame.h, 2);
        if (d.topWindowAt(cx, cy) == n.win and enabled) m |= ActionBit.click_at;
    }
    return m;
}

pub fn actionNames(m: u16, buf: []u8) []const u8 {
    const names = [_]struct { b: u16, n: []const u8 }{
        .{ .b = ActionBit.press, .n = "press" },
        .{ .b = ActionBit.toggle, .n = "toggle" },
        .{ .b = ActionBit.set_value, .n = "set_value" },
        .{ .b = ActionBit.type_text, .n = "type" },
        .{ .b = ActionBit.focus, .n = "focus" },
        .{ .b = ActionBit.select, .n = "select" },
        .{ .b = ActionBit.expand, .n = "expand" },
        .{ .b = ActionBit.scroll_into_view, .n = "scroll_into_view" },
        .{ .b = ActionBit.click_at, .n = "click_at" },
    };
    var n: usize = 0;
    for (names) |x| {
        if (m & x.b == 0) continue;
        if (n > 0 and n < buf.len) {
            buf[n] = ',';
            n += 1;
        }
        const c = @min(x.n.len, buf.len - n);
        @memcpy(buf[n .. n + c], x.n[0..c]);
        n += c;
    }
    return buf[0..n];
}

// ------------------------------------------------------------------------------------------------ text rendering

pub const BufWriter = struct {
    buf: []u8,
    len: usize = 0,
    overflow: bool = false,

    pub fn raw(w: *BufWriter, s: []const u8) void {
        if (w.len + s.len > w.buf.len) {
            w.overflow = true;
            return;
        }
        @memcpy(w.buf[w.len..][0..s.len], s);
        w.len += s.len;
    }

    pub fn print(w: *BufWriter, comptime fmt: []const u8, args: anytype) void {
        const r = std.fmt.bufPrint(w.buf[w.len..], fmt, args) catch {
            w.overflow = true;
            return;
        };
        w.len += r.len;
    }

    /// Text with quotes and control bytes made safe for a single line.
    pub fn quoted(w: *BufWriter, s: []const u8) void {
        w.raw("\"");
        for (s) |c| {
            if (c == '"' or c == '\\') {
                w.raw("\\");
                w.raw(&[_]u8{c});
            } else if (c < 0x20) w.raw(" ") else w.raw(&[_]u8{c});
        }
        w.raw("\"");
    }

    pub fn slice(w: *const BufWriter) []const u8 {
        return w.buf[0..w.len];
    }
};

fn roleShort(role: u32) []const u8 {
    const n = elements.Store.roleName(role);
    return if (n.len == 0) "other" else n;
}

pub const CtxOpts = struct {
    /// Only elements changed after this desk seq (0 = all).
    since: u64 = 0,
    /// Cap per window.
    per_window: u32 = 80,
    /// Include non-interactive labelled text.
    text: bool = true,
    /// Only this window slot (0xFFFF = all).
    only_win: u16 = desk_mod.no_win,
    now: u64 = 0,
};

/// Compact model-facing description of the desk: one line per window, one per element, snapshot-bound refs.
/// Roughly 12 tokens per element; fully-occluded windows are summarised in one line.
pub fn contextText(d: *Desk, o: CtxOpts, w: *BufWriter) void {
    w.print("@{d} screen {d}x{d} windows {d}\n", .{ d.seq, d.cfg.display_w, d.cfg.display_h, countWins(d) });
    for (d.wins, 0..) |*wn, wi| {
        if (!wn.live) continue;
        if (o.only_win != desk_mod.no_win and o.only_win != wi) continue;
        w.print("w{d} ", .{wi});
        w.quoted(wn.title[0..wn.title_len]);
        w.print(" app={s} {d},{d},{d},{d} z{d} vis{d}%{s} stable{d}ms\n", .{
            wn.app[0..wn.app_len], wn.bounds.x, wn.bounds.y, wn.bounds.w, wn.bounds.h, wn.z,
            wn.vis_pm / 10,        if (d.focus_win == wi) " focus" else "",
            if (o.now > 0) @min(99999, d.windowStableMs(@intCast(wi), o.now)) else 0,
        });
        if (wn.vis_pm == 0 and o.only_win == desk_mod.no_win) {
            w.raw("  (fully covered; ask for it explicitly)\n");
            continue;
        }
        var shown: u32 = 0;
        for (d.nodes, 0..) |*n, i| {
            if (n.win != wi or !d.store.live[i]) continue;
            const e = &d.store.elems[i];
            if (o.since != 0 and e.ver <= o.since) continue;
            const inter = n.nflags & desk_mod.NodeFlag.interactive != 0;
            if (!inter and !(o.text and e.role == 5 and e.label_len > 0)) continue;
            if (e.frame.w <= 0 or e.frame.h <= 0) continue;
            // Hidden controls (closed menus report a sentinel position far off screen) cannot be acted on by
            // position and would crowd the bounded map out of the visible ones.
            if (e.flags & abi.AxFlag.offscreen != 0) continue;
            if (wn.bounds.w > 0 and wn.bounds.h > 0 and !desk_mod.intersects(e.frame, wn.bounds)) continue;
            if (shown >= o.per_window) {
                w.raw("  ...\n");
                break;
            }
            shown += 1;
            w.print("  e{x} {s} ", .{ d.makeRef(@intCast(i)), roleShort(e.role) });
            w.quoted(e.label[0..e.label_len]);
            if (e.value_len > 0 and e.flags & abi.AxFlag.secure == 0) {
                w.raw(" =");
                w.quoted(e.value[0..e.value_len]);
            }
            w.print(" {d},{d},{d},{d}", .{ e.frame.x, e.frame.y, e.frame.w, e.frame.h });
            if (e.flags & abi.AxFlag.enabled == 0) w.raw(" disabled");
            if (e.flags & abi.AxFlag.focused != 0) w.raw(" focused");
            if (e.flags & abi.AxFlag.checked != 0) w.raw(" checked");
            if (e.flags & abi.AxFlag.secure != 0) w.raw(" secure");
            if (n.dup_n > 1) w.print(" #{d}/{d}", .{ n.sib_ord + 1, n.dup_n });
            w.raw("\n");
        }
    }
}

fn countWins(d: *const Desk) u32 {
    var n: u32 = 0;
    for (d.wins) |*w| n += @intFromBool(w.live);
    return n;
}

// ------------------------------------------------------------------------------------------------ tests

const testing = std.testing;
const TestDesk = desk_mod.TestDesk;
const testUp = desk_mod.testUp;

const Fixture = struct {
    t: TestDesk,
    w: u16,

    fn init() !Fixture {
        const t = try TestDesk.init(.{});
        const d = t.d;
        const w = d.updateWindow(0, .{ .window_id = 1, .pid = 9, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 100, .y = 50, .w = 600, .h = 400 } }, "Contacts", "contacts").?;
        return .{ .t = t, .w = w };
    }

    /// Rows "alice", "bob", "carol": a label and a Delete button each (repeated controls). `shift` moves the window,
    /// `order` permutes the rows.
    fn rows(f: *Fixture, ox: i32, oy: i32, order: [3]u8, now: u64) void {
        const d = f.t.d;
        const names = [_][]const u8{ "alice", "bob", "carol" };
        _ = d.updateWindow(now, .{ .window_id = 1, .pid = 9, .flags = abi.WindowFlag.visible, .bounds = .{ .x = ox, .y = oy, .w = 600, .h = 400 } }, "", "");
        d.beginSnapshot(f.w);
        _ = d.upsert(now, f.w, testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = ox, .y = oy, .w = 600, .h = 400 }, "Contacts", ""));
        _ = d.upsert(now, f.w, testUp(2, 1, 12, abi.AxFlag.enabled, .{ .x = ox + 10, .y = oy + 40, .w = 580, .h = 300 }, "", ""));
        for (order, 0..) |who, i| {
            const y = oy + 50 + @as(i32, @intCast(i)) * 40;
            const id: u64 = 100 + @as(u64, who);
            _ = d.upsert(now, f.w, testUp(id * 10, 2, 5, abi.AxFlag.enabled, .{ .x = ox + 20, .y = y, .w = 120, .h = 24 }, names[who], ""));
            _ = d.upsert(now, f.w, testUp(id * 10 + 1, 2, 2, abi.AxFlag.enabled, .{ .x = ox + 400, .y = y, .w = 80, .h = 24 }, "Delete", ""));
            _ = d.upsert(now, f.w, testUp(id * 10 + 2, 2, 2, abi.AxFlag.enabled, .{ .x = ox + 490, .y = y, .w = 80, .h = 24 }, "Edit", ""));
        }
        d.endSnapshot(now, f.w);
    }

    fn slotOf(f: *Fixture, id: u64) u32 {
        return f.t.d.store.find(id).?;
    }
};

test "anchor survives window move, resize and row reordering by context, not by position" {
    var f = try Fixture.init();
    defer f.t.deinit();
    const d = f.t.d;
    f.rows(100, 50, .{ 0, 1, 2 }, 10);
    const bob_delete_id: u64 = 1010 + 1;
    const a = makeAnchor(d, f.slotOf(bob_delete_id), null).?;
    // identical state resolves exactly to the same control
    const r0 = resolveAnchor(d, &a, 20, null);
    try testing.expectEqual(Status.exact, r0.status);
    try testing.expectEqual(f.slotOf(bob_delete_id), r0.slot);
    // window moved: still exact
    f.rows(400, 200, .{ 0, 1, 2 }, 30);
    const r1 = resolveAnchor(d, &a, 40, null);
    try testing.expectEqual(Status.exact, r1.status);
    try testing.expectEqual(f.slotOf(bob_delete_id), r1.slot);
    // rows reordered: bob's Delete is now the first row. Position and ordinal both point at the wrong row; the
    // neighbouring label must win.
    f.rows(400, 200, .{ 1, 0, 2 }, 50);
    const r2 = resolveAnchor(d, &a, 60, null);
    try testing.expect(r2.status == .exact or r2.status == .likely);
    try testing.expectEqual(f.slotOf(bob_delete_id), r2.slot);
    // bob removed: must not fall back to another row's Delete button
    d.beginSnapshot(f.w);
    _ = d.upsert(70, f.w, testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = 400, .y = 200, .w = 600, .h = 400 }, "Contacts", ""));
    _ = d.upsert(70, f.w, testUp(2, 1, 12, abi.AxFlag.enabled, .{ .x = 410, .y = 240, .w = 580, .h = 300 }, "", ""));
    _ = d.upsert(70, f.w, testUp(1000, 2, 5, abi.AxFlag.enabled, .{ .x = 420, .y = 250, .w = 120, .h = 24 }, "alice", ""));
    _ = d.upsert(70, f.w, testUp(1001, 2, 2, abi.AxFlag.enabled, .{ .x = 800, .y = 250, .w = 80, .h = 24 }, "Delete", ""));
    _ = d.upsert(70, f.w, testUp(1020, 2, 5, abi.AxFlag.enabled, .{ .x = 420, .y = 290, .w = 120, .h = 24 }, "carol", ""));
    _ = d.upsert(70, f.w, testUp(1021, 2, 2, abi.AxFlag.enabled, .{ .x = 800, .y = 290, .w = 80, .h = 24 }, "Delete", ""));
    d.endSnapshot(70, f.w);
    const r3 = resolveAnchor(d, &a, 80, null);
    try testing.expect(r3.status != .exact);
}

test "ambiguity is reported, never guessed" {
    var f = try Fixture.init();
    defer f.t.deinit();
    const d = f.t.d;
    // two "Delete" buttons with no distinguishing context
    d.beginSnapshot(f.w);
    _ = d.upsert(1, f.w, testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = 100, .y = 50, .w = 600, .h = 400 }, "Contacts", ""));
    _ = d.upsert(1, f.w, testUp(2, 1, 2, abi.AxFlag.enabled, .{ .x = 120, .y = 100, .w = 80, .h = 24 }, "Delete", ""));
    _ = d.upsert(1, f.w, testUp(3, 1, 2, abi.AxFlag.enabled, .{ .x = 120, .y = 104, .w = 80, .h = 24 }, "Delete", ""));
    d.endSnapshot(1, f.w);
    var a = makeAnchor(d, d.store.find(2).?, null).?;
    a.dup_n = 1; // an anchor recorded before the duplicate appeared
    a.sib_ord = 0;
    const r = resolveAnchor(d, &a, 2, null);
    try testing.expect(r.status == .ambiguous or r.status == .likely);
    if (r.status == .likely) try testing.expect(r.score - r.second >= likely_margin);
    // query level: "Delete" without disambiguation is ambiguous
    const q = parseQuery("button Delete");
    const ans = resolveQuery(d, &q);
    try testing.expectEqual(Status.ambiguous, ans.status);
    // nth picks deterministically
    const q2 = parseQuery("button Delete nth:2");
    const a2 = resolveQuery(d, &q2);
    try testing.expect(a2.status != .ambiguous and a2.status != .missing);
}

test "query language: roles, relations, windows, text search" {
    var f = try Fixture.init();
    defer f.t.deinit();
    const d = f.t.d;
    f.rows(100, 50, .{ 0, 1, 2 }, 10);
    var hits: [8]Hit = undefined;
    // button right of bob
    const q1 = parseQuery("button right of \"bob\"");
    try testing.expect(!q1.bad);
    const n1 = runQuery(d, &q1, &hits);
    try testing.expect(n1 >= 1);
    // the nearest button to the right of bob's label is bob's Delete (1011) in a clean row
    try testing.expectEqual(f.slotOf(1011), hits[0].slot);
    // role + window filter
    const q2 = parseQuery("link Edit in Contacts");
    try testing.expectEqual(@as(u32, 0), runQuery(d, &q2, &hits));
    const q3 = parseQuery("role:button Edit in \"Contacts\"");
    try testing.expectEqual(@as(u32, 3), runQuery(d, &q3, &hits));
    const q4 = parseQuery("Edit below \"alice\"");
    // buttons below alice's label in the same column: none (label column), relation requires horizontal overlap
    _ = runQuery(d, &q4, &hits);
    // text search finds labels case-insensitively
    const q5 = parseQuery("CAROL");
    const n5 = runQuery(d, &q5, &hits);
    try testing.expect(n5 >= 1);
    try testing.expectEqual(f.slotOf(1020), hits[0].slot);
    // garbage and empty input are rejected, not guessed
    try testing.expect(parseQuery("").bad);
    try testing.expect(parseQuery("right of").bad);
    try testing.expectEqual(@as(u32, 0), runQuery(d, &parseQuery("   "), &hits));
    // bounded output
    var small: [2]Hit = undefined;
    try testing.expectEqual(@as(u32, 2), runQuery(d, &parseQuery("button"), &small));
}

test "occluded windows are flagged and pixel actions are not offered" {
    var f = try Fixture.init();
    defer f.t.deinit();
    const d = f.t.d;
    f.rows(100, 50, .{ 0, 1, 2 }, 10);
    const a = makeAnchor(d, f.slotOf(1011), null).?;
    try testing.expectEqual(@as(u16, 0), resolveAnchor(d, &a, 11, null).evidence & Evidence.occluded);
    const slot_before = actionsFor(d, f.slotOf(1011));
    try testing.expect(slot_before & ActionBit.click_at != 0 and slot_before & ActionBit.press != 0);
    // a second window raised over the first
    _ = d.updateWindow(12, .{ .window_id = 2, .pid = 3, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 0, .y = 0, .w = 1280, .h = 720 } }, "Cover", "cover");
    const r = resolveAnchor(d, &a, 13, null);
    try testing.expect(r.evidence & Evidence.occluded != 0);
    const act = actionsFor(d, f.slotOf(1011));
    try testing.expect(act & ActionBit.click_at == 0);
    try testing.expect(act & ActionBit.press != 0); // semantic action does not need pixels
}

test "visual conflict flags misleading accessibility data" {
    var f = try Fixture.init();
    defer f.t.deinit();
    const d = f.t.d;
    f.rows(100, 50, .{ 0, 1, 2 }, 10);
    // frame with a distinctive control at bob's Delete rect
    var buf: [1280 * 720 * 4]u8 = undefined;
    @memset(&buf, 230);
    const fr: vision.Frame = .{ .px = &buf, .w = 1280, .h = 720, .stride = 1280 * 4 };
    const e = d.elem(f.slotOf(1011)).?;
    drawGlyphs(&buf, e.frame, 3);
    _ = d.pixels(fr);
    const a = makeAnchor(d, f.slotOf(1011), fr).?;
    try testing.expect(a.fp.valid != 0);
    // pixels at that rect change completely (the control is not what the label claims)
    @memset(&buf, 230);
    drawGlyphs(&buf, e.frame, 11);
    d.nodes[f.slotOf(1011)].nflags |= desk_mod.NodeFlag.fp_dirty;
    _ = d.pixels(fr);
    const r = resolveAnchor(d, &a, 20, fr);
    try testing.expectEqual(Status.suspect, r.status);
    try testing.expect(r.evidence & Evidence.visual_conflict != 0);
}

fn drawGlyphs(buf: []u8, r: Rect, seed: u32) void {
    var s = seed *% 2654435761 +% 99;
    var k: u32 = 0;
    while (k < 7) : (k += 1) {
        s = s *% 1103515245 +% 12345;
        const bx: i32 = r.x + 3 + @as(i32, @intCast((s >> 16) % @as(u32, @intCast(@max(1, r.w - 12)))));
        const by: i32 = r.y + 2 + @as(i32, @intCast((s >> 8) % @as(u32, @intCast(@max(1, r.h - 8)))));
        var y: i32 = by;
        while (y < by + 3) : (y += 1) {
            var x: i32 = bx;
            while (x < bx + 8) : (x += 1) {
                const i = (@as(usize, @intCast(y)) * 1280 + @as(usize, @intCast(x))) * 4;
                buf[i] = 20;
                buf[i + 1] = 20;
                buf[i + 2] = 20;
            }
        }
    }
}

test "context text is compact, bounded, snapshot-bound and hides secure values" {
    var f = try Fixture.init();
    defer f.t.deinit();
    const d = f.t.d;
    f.rows(100, 50, .{ 0, 1, 2 }, 10);
    d.beginSnapshot(f.w);
    _ = d.upsert(11, f.w, testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = 100, .y = 50, .w = 600, .h = 400 }, "Contacts", ""));
    _ = d.upsert(11, f.w, testUp(9000, 1, 14, abi.AxFlag.enabled | abi.AxFlag.secure, .{ .x = 120, .y = 300, .w = 200, .h = 24 }, "Password", "hunter2"));
    // Closed-menu items: AT-SPI reports a sentinel position far off screen, or the offscreen state.
    _ = d.upsert(11, f.w, testUp(9001, 1, 9, abi.AxFlag.enabled | abi.AxFlag.has_action, .{ .x = -2147483171, .y = -2147483453, .w = 1, .h = 1 }, "Quit", ""));
    _ = d.upsert(11, f.w, testUp(9002, 1, 9, abi.AxFlag.enabled | abi.AxFlag.offscreen, .{ .x = 120, .y = 340, .w = 80, .h = 20 }, "Preferences", ""));
    d.endSnapshot(11, f.w);
    var buf: [4096]u8 = undefined;
    var w: BufWriter = .{ .buf = &buf };
    contextText(d, .{ .now = 1000 }, &w);
    try testing.expect(!w.overflow);
    try testing.expect(std.mem.indexOf(u8, w.slice(), "hunter2") == null);
    try testing.expect(std.mem.indexOf(u8, w.slice(), "\"Password\"") != null);
    try testing.expect(std.mem.indexOf(u8, w.slice(), " secure") != null);
    try testing.expect(std.mem.indexOf(u8, w.slice(), "Quit") == null);
    try testing.expect(std.mem.indexOf(u8, w.slice(), "Preferences") == null);
    // a tiny buffer overflows safely
    var tiny: [64]u8 = undefined;
    var tw: BufWriter = .{ .buf = &tiny };
    contextText(d, .{}, &tw);
    try testing.expect(tw.overflow);
    // delta since the last change lists only what changed
    var dbuf: [2048]u8 = undefined;
    var dw: BufWriter = .{ .buf = &dbuf };
    contextText(d, .{ .since = d.seq - 1 }, &dw);
    try testing.expect(std.mem.indexOf(u8, dw.slice(), "Delete") == null);
}

test "repeated rows in separate row containers resolve by their row label" {
    var f = try Fixture.init();
    defer f.t.deinit();
    const d = f.t.d;
    const names = [_][]const u8{ "Alpha", "Bravo", "Charlie", "Delta", "Echo", "Foxtrot", "Golf", "Hotel" };
    d.beginSnapshot(f.w);
    _ = d.upsert(1, f.w, testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = 100, .y = 50, .w = 600, .h = 500 }, "Rows", ""));
    _ = d.upsert(1, f.w, testUp(2, 1, 12, abi.AxFlag.enabled, .{ .x = 110, .y = 90, .w = 400, .h = 400 }, "", ""));
    for (names, 0..) |n, i| {
        const y: i32 = 100 + @as(i32, @intCast(i)) * 36;
        const base: u64 = 100 + i * 10;
        _ = d.upsert(1, f.w, testUp(base, 2, 12, abi.AxFlag.enabled, .{ .x = 110, .y = y, .w = 400, .h = 34 }, "", ""));
        _ = d.upsert(1, f.w, testUp(base + 1, base, 5, abi.AxFlag.enabled, .{ .x = 120, .y = y, .w = 120, .h = 34 }, n, ""));
        _ = d.upsert(1, f.w, testUp(base + 2, base, 2, abi.AxFlag.enabled, .{ .x = 246, .y = y, .w = 68, .h = 34 }, "Open", ""));
        _ = d.upsert(1, f.w, testUp(base + 3, base, 2, abi.AxFlag.enabled, .{ .x = 320, .y = y, .w = 75, .h = 34 }, "Delete", ""));
    }
    d.endSnapshot(1, f.w);
    const golf_open: u64 = 100 + 6 * 10 + 2;
    const a = makeAnchor(d, d.store.find(golf_open).?, null).?;
    const r = resolveAnchor(d, &a, 5, null);
    try testing.expectEqual(Status.exact, r.status);
    try testing.expectEqual(d.store.find(golf_open).?, r.slot);
}
