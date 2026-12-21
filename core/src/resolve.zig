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
pub const Rect = abi.Rect;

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

pub const Dir = enum(u2) { left, right, above, below };

/// Nearest labelled neighbour of `slot` in direction `dir` within its window (label hash, 0 when none). Prefers text
/// roles (labels, entries, list items) over other controls.
pub const Nbr = struct { hash: u64 = 0, text: bool = false };

fn checkNeighborHoriz(d: *const Desk, slot: u32, me: *const elements.Element, f: Rect, i: u32, out: *[4]Nbr, best_gap: *[4]i64) void {
    if (i == slot or !d.store.live[i]) return;
    const e = &d.store.elems[i];
    if (e.label_len == 0 or e.frame.w <= 0 or e.frame.h <= 0 or e.role == 1) return;
    if (e.id == me.parent or e.label_hash == me.label_hash) return;
    const g = e.frame;
    const ov_y: i64 = @min(@as(i64, f.y) + f.h, @as(i64, g.y) + g.h) - @max(@as(i64, f.y), g.y);
    if (ov_y * 2 < @min(@as(i64, f.h), g.h)) return;
    const text = e.role == 5 or e.role == 3 or e.role == 15 or e.role == 16;
    const gap_l: i64 = @as(i64, f.x) - (@as(i64, g.x) + g.w);
    if (gap_l >= -2 and ((text and !out[0].text) or (text == out[0].text and gap_l < best_gap[0]))) {
        out[0] = .{ .hash = e.label_hash, .text = text };
        best_gap[0] = gap_l;
    }
    const gap_r: i64 = @as(i64, g.x) - (@as(i64, f.x) + f.w);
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
    const ov_x: i64 = @min(@as(i64, f.x) + f.w, @as(i64, g.x) + g.w) - @max(@as(i64, f.x), g.x);
    if (ov_x * 2 < @min(@as(i64, f.w), g.w)) return;
    const text = e.role == 5 or e.role == 3 or e.role == 15 or e.role == 16;
    const gap_a: i64 = @as(i64, f.y) - (@as(i64, g.y) + g.h);
    if (gap_a >= -2 and ((text and !out[2].text) or (text == out[2].text and gap_a < best_gap[2]))) {
        out[2] = .{ .hash = e.label_hash, .text = text };
        best_gap[2] = gap_a;
    }
    const gap_b: i64 = @as(i64, g.y) - (@as(i64, f.y) + f.h);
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
            const y1 = @min(desk_mod.spatial_bands - 1, Desk.bandOf(f.y +| f.h, d.cfg.display_h) + 2);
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
            const x1 = @min(desk_mod.spatial_bands - 1, Desk.bandOf(f.x +| f.w, d.cfg.display_w) + 2);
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
        const nb = nbs[@backingInt(dir)];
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

const testing = std.testing;
const TestDesk = desk_mod.TestDesk;
const resolve_score = @import("resolve_score.zig");
const resolve_query = @import("resolve_query.zig");
const resolve_answer = @import("resolve_answer.zig");
const resolve_test = @import("resolve_test.zig");
const labelScore = resolve_score.labelScore;
pub const scoreCandidate = resolve_score.scoreCandidate;
const windowAllowed = resolve_score.windowAllowed;
pub const resolveAnchor = resolve_score.resolveAnchor;
pub const relocalize = resolve_score.relocalize;
pub const Rel = resolve_query.Rel;
pub const Query = resolve_query.Query;
const role_words = resolve_query.role_words;
const isSep = resolve_query.isSep;
const Tok = resolve_query.Tok;
const nextTok = resolve_query.nextTok;
const setText = resolve_query.setText;
const appendText = resolve_query.appendText;
pub const parseQuery = resolve_query.parseQuery;
pub const Hit = resolve_query.Hit;
const textScore = resolve_query.textScore;
const relHolds = resolve_query.relHolds;
const winMatches = resolve_query.winMatches;
pub const runQuery = resolve_query.runQuery;
pub const runQueryTracked = resolve_query.runQueryTracked;
pub const Answer = resolve_answer.Answer;
const isDescendantOf = resolve_answer.isDescendantOf;
const isWrapperRole = resolve_answer.isWrapperRole;
const nearSameRect = resolve_answer.nearSameRect;
const isSameControlWrapper = resolve_answer.isSameControlWrapper;
pub const resolveQuery = resolve_answer.resolveQuery;
pub const ActionBit = resolve_answer.ActionBit;
pub const actionsFor = resolve_answer.actionsFor;
pub const actionNames = resolve_answer.actionNames;
pub const BufWriter = resolve_answer.BufWriter;
const roleShort = resolve_answer.roleShort;
pub const CtxOpts = resolve_answer.CtxOpts;
pub const contextText = resolve_answer.contextText;
const countWins = resolve_answer.countWins;
const testUp = resolve_test.testUp;
const Fixture = resolve_test.Fixture;
const drawGlyphs = resolve_test.drawGlyphs;

test {
    _ = resolve_score;
    _ = resolve_query;
    _ = resolve_answer;
    _ = resolve_test;
}
