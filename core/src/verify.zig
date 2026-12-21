//! Pure, bounded semantic verification of one replayed step (sans-I/O, no allocation).
//!
//! A dispatched action is never proof of its intended outcome. Evidence is captured *before* the action (`capture`) and
//! compared with a fresh observation afterwards (`evaluate`). Every comparison is bound to identities the step named:
//! the window by its platform id, the control by element id plus the desk node generation (a recreated or reused id is a
//! different control). Values are compared exactly: the element store keeps a hash of the *full* raw value next to a
//! truncated copy, so a value longer than the storage capacity is still proven by hash and a matching prefix, an extra
//! suffix or a truncated copy alone is never accepted.
//!
//! Evidence strength:
//!   strong  value_is_param, value_changed, state_changed, title_changed, appears, gone (a transition on a bound identity)
//!   weak    window_changed (legacy): only in-window accessibility content changes satisfy it; pixel damage alone never does
//!   none    `ExpectKind.none` (legacy): nothing was recorded, so nothing can be verified
const std = @import("std");
const abi = @import("abi.zig");
const desk_mod = @import("desk.zig");
const resolve = @import("resolve.zig");
const hub = @import("procedure.zig");
const Desk = desk_mod.Desk;
const Step = hub.Step;

pub const Presence = enum(u8) { unknown, present, absent, ambiguous };

/// What the observation says about the step's expectation right now.
pub const Verdict = enum(u8) {
    /// The expected transition was observed on the bound identity.
    met,
    /// Nothing contradicts the expectation yet; keep observing until the deadline.
    not_yet,
    /// Only weak evidence (pixel damage or an unbound window) was seen.
    weak,
    /// The expected state already held before the action, so it proves nothing about the action.
    preexisting,
    /// Several controls match the expectation: the evidence cannot be attributed.
    ambiguous,
    /// The relevant value is a secure field: it is never read, so it is never proof.
    redacted,
    /// The control was replaced, recreated or never seen before the action: no transition on one identity.
    identity_changed,
    /// The platform delivered only a prefix of the value: consistent with the wanted text, but not provably equal to it.
    incomplete,
    /// The step recorded no expectation (legacy).
    no_expectation,
};

/// Why a step ended `unverified` (stable names for CLI and MCP text).
pub const Reason = enum(u8) {
    none,
    no_expectation,
    weak_evidence,
    preexisting_state,
    ambiguous_evidence,
    redacted_evidence,
    identity_changed,
    observation_unavailable,
    unexpected_window,
    repeat_unsafe,
    value_truncated,
};

pub fn reasonName(r: Reason) []const u8 {
    return @tagName(r);
}

pub fn reasonOf(v: Verdict) Reason {
    return switch (v) {
        .met, .not_yet => .none,
        .weak => .weak_evidence,
        .preexisting => .preexisting_state,
        .ambiguous => .ambiguous_evidence,
        .redacted => .redacted_evidence,
        .identity_changed => .identity_changed,
        .incomplete => .value_truncated,
        .no_expectation => .no_expectation,
    };
}

pub const Ident = struct { id: u64 = 0, gen: u16 = 0 };

/// Everything observed before the action that the verdict compares against.
pub const Pre = struct {
    /// Desk sequence when the action was prepared: nothing at or below it is post-action evidence.
    since_seq: u64 = 0,
    win_id: u64 = 0,
    win_title_hash: u64 = 0,
    win_nodes: u32 = 0,
    win_dmg_ctr: u64 = 0,
    exp: Ident = .{},
    exp_presence: Presence = .unknown,
    exp_win_id: u64 = 0,
    exp_value_hash: u64 = 0,
    exp_flags: u32 = 0,
};

pub const state_mask: u32 = abi.AxFlag.checked | abi.AxFlag.selected | abi.AxFlag.expanded | abi.AxFlag.enabled;

fn usesExpAnchor(k: hub.ExpectKind) bool {
    return switch (k) {
        .value_changed, .value_is_param, .appears, .gone, .state_changed => true,
        .none, .window_changed, .title_changed => false,
    };
}

/// Hash of a would-be element value exactly as `elements.Store.upsert` computes it.
pub fn valueHash(value: []const u8) u64 {
    return std.hash.Wyhash.hash(1, value);
}

/// True when two anchors describe the exact same resolution query (no padding read).
pub fn sameAnchor(a: *const resolve.Anchor, b: *const resolve.Anchor) bool {
    return a.role == b.role and
        a.label_hash == b.label_hash and
        a.label_len == b.label_len and
        std.mem.eql(u8, a.label[0..a.label_len], b.label[0..b.label_len]) and
        a.app_hash == b.app_hash and
        a.title_class == b.title_class and
        std.mem.eql(u64, &a.anc, &b.anc) and
        a.sib_ord == b.sib_ord and
        a.dup_n == b.dup_n and
        std.mem.eql(u16, &a.rel, &b.rel) and
        a.in_scroll == b.in_scroll and
        a.nbr_text == b.nbr_text and
        std.mem.eql(u64, &a.nbr, &b.nbr) and
        a.fp.valid == b.fp.valid and
        (a.fp.valid == 0 or (a.fp.dhash == b.fp.dhash and a.fp.w == b.fp.w and a.fp.h == b.fp.h and a.fp.contrast == b.fp.contrast and
            std.mem.eql(u8, &a.fp.grid, &b.fp.grid) and std.mem.eql(u8, &a.fp.edge, &b.fp.edge))) and
        a.has_patch == b.has_patch and
        (!a.has_patch or std.mem.eql(u8, &a.patch, &b.patch));
}

/// Capture the pre-action evidence for `st`, reusing `known_exp` when the caller already resolved the identical
/// expectation anchor without a vision frame (bit-for-bit identical to resolving again).
pub fn captureWithKnown(d: *Desk, st: *const Step, win_slot: u16, known_exp: ?resolve.Resolution) Pre {
    var p: Pre = .{ .since_seq = d.seq };
    if (d.win(win_slot)) |w| {
        p.win_id = w.id;
        p.win_title_hash = w.title_hash;
        p.win_nodes = w.n_nodes;
        p.win_dmg_ctr = w.dmg_ctr;
    }
    if (!usesExpAnchor(st.expect)) return p;
    const res = known_exp orelse resolve.resolveAnchor(d, &st.exp_anchor, 0, null);
    switch (res.status) {
        .exact, .likely => {
            const e = d.elem(res.slot).?;
            p.exp_presence = .present;
            p.exp = .{ .id = e.id, .gen = d.nodes[res.slot].gen };
            p.exp_value_hash = e.value_hash;
            p.exp_flags = e.flags;
            if (d.win(d.nodes[res.slot].win)) |w| p.exp_win_id = w.id;
        },
        .missing => p.exp_presence = .absent,
        .ambiguous => p.exp_presence = .ambiguous,
        .suspect => p.exp_presence = .unknown,
    }
    return p;
}

/// Capture the pre-action evidence for `st`. `win_slot` is the window of the step's target (or the focused window for
/// a key step); `no_win` binds nothing.
pub fn capture(d: *Desk, st: *const Step, win_slot: u16) Pre {
    return captureWithKnown(d, st, win_slot, null);
}

const Found = union(enum) { slot: u32, verdict: Verdict };

/// Resolve the expectation's control again and check that it is the same control as before the action.
fn sameControl(d: *Desk, st: *const Step, p: *const Pre) Found {
    const res = resolve.resolveAnchor(d, &st.exp_anchor, 0, null);
    switch (res.status) {
        .missing, .suspect => return .{ .verdict = .not_yet },
        .ambiguous => return .{ .verdict = .ambiguous },
        .exact, .likely => {},
    }
    const e = d.elem(res.slot).?;
    if (e.flags & abi.AxFlag.secure != 0 or e.role == 14) return .{ .verdict = .redacted };
    if (p.exp_presence != .present or e.id != p.exp.id or d.nodes[res.slot].gen != p.exp.gen) return .{ .verdict = .identity_changed };
    return .{ .slot = res.slot };
}

/// Compare the fresh desk with the pre-action evidence. `want` is the bound parameter value for `value_is_param`.
pub fn evaluate(d: *Desk, st: *const Step, p: *const Pre, want: []const u8) Verdict {
    switch (st.expect) {
        .none => return .no_expectation,
        .window_changed => return windowChanged(d, p),
        .title_changed => {
            if (p.win_id == 0 or p.win_title_hash == 0) return .identity_changed;
            const ws = d.findWin(p.win_id) orelse return .identity_changed;
            const w = &d.wins[ws];
            if (!w.live) return .identity_changed;
            if (w.title_hash != p.win_title_hash and w.ver > p.since_seq) return .met;
            return .not_yet;
        },
        .value_changed => {
            const slot = switch (sameControl(d, st, p)) {
                .slot => |s| s,
                .verdict => |v| return v,
            };
            return if (d.elem(slot).?.value_hash != p.exp_value_hash) .met else .not_yet;
        },
        .state_changed => {
            const slot = switch (sameControl(d, st, p)) {
                .slot => |s| s,
                .verdict => |v| return v,
            };
            return if ((d.elem(slot).?.flags & state_mask) != (p.exp_flags & state_mask)) .met else .not_yet;
        },
        .value_is_param => {
            if (st.exp_param == 0) return .no_expectation;
            const slot = switch (sameControl(d, st, p)) {
                .slot => |s| s,
                .verdict => |v| return v,
            };
            const e = d.elem(slot).?;
            const want_hash = valueHash(want);
            switch (matchValueWithHash(e, want, want_hash)) {
                .differs => return .not_yet,
                .incomplete => return .incomplete,
                .exact => {},
            }
            // Already showing the wanted value before the action: the action is not what produced it.
            // Platform-truncated pre-action evidence hashes only a prefix, so it cannot prove prior equality.
            if (p.exp_flags & abi.AxFlag.value_truncated == 0 and p.exp_value_hash == want_hash) return .preexisting;
            return .met;
        },
        .appears => {
            if (p.exp_presence == .present) return .preexisting;
            if (p.exp_presence != .absent) return .ambiguous;
            const res = resolve.resolveAnchor(d, &st.exp_anchor, 0, null);
            return switch (res.status) {
                .exact, .likely => if (d.elem(res.slot).?.geom_ver > p.since_seq) .met else .preexisting,
                .ambiguous => .ambiguous,
                .missing, .suspect => .not_yet,
            };
        },
        .gone => {
            if (p.exp_presence == .absent) return .preexisting;
            if (p.exp_presence != .present) return .ambiguous;
            const res = resolve.resolveAnchor(d, &st.exp_anchor, 0, null);
            switch (res.status) {
                .exact, .likely => return .not_yet,
                .ambiguous => return .ambiguous,
                .suspect => return .not_yet,
                .missing => {},
            }
            // Missing is only evidence when the window it lived in was observed again (or closed) after the action.
            const ws = d.findWin(p.exp_win_id) orelse return .met;
            const w = &d.wins[ws];
            return if (!w.live or w.ax_ver > p.since_seq) .met else .not_yet;
        },
    }
}

pub const ValueMatch = enum { exact, differs, incomplete };

/// Compare the wanted text with the element's value. Exact: byte-for-byte when the whole value is stored; when the core
/// clamped a longer value, a matching stored prefix plus equality of the hash of the full raw value. A platform that
/// delivered only a prefix (`value_truncated`) cannot prove equality: the hash then covers the prefix alone, so a wanted
/// text that continues that prefix is `incomplete`, never exact, and anything else differs.
fn matchValueWithHash(e: *const @import("elements.zig").Element, want: []const u8, want_hash: u64) ValueMatch {
    if (e.flags & abi.AxFlag.secure != 0) return .differs;
    const have = e.value[0..e.value_len];
    if (e.flags & abi.AxFlag.value_truncated != 0) {
        return if (want.len >= have.len and std.mem.eql(u8, want[0..have.len], have)) .incomplete else .differs;
    }
    if (e.value_hash != want_hash) return .differs;
    if (!e.truncated) return if (std.mem.eql(u8, have, want)) .exact else .differs;
    return if (have.len <= want.len and std.mem.eql(u8, want[0..have.len], have)) .exact else .differs;
}

pub fn matchValue(e: *const @import("elements.zig").Element, want: []const u8) ValueMatch {
    return matchValueWithHash(e, want, valueHash(want));
}

pub fn exactValue(e: *const @import("elements.zig").Element, want: []const u8) bool {
    return matchValue(e, want) == .exact;
}

/// Legacy weak expectation: bound to the step's window; only an accessibility content, geometry or membership change
/// observed after the action counts. Pixel damage alone is a redraw, not semantic confirmation.
fn windowChanged(d: *Desk, p: *const Pre) Verdict {
    if (p.win_id == 0) return .ambiguous;
    const ws = d.findWin(p.win_id) orelse return .weak; // the window closed: a change, but not an attributable one
    const w = &d.wins[ws];
    if (!w.live) return .weak;
    if (w.n_nodes != p.win_nodes) return .met;
    for (d.nodes, 0..) |*nd, i| {
        if (nd.win == ws and d.store.live[i] and d.store.elems[i].ver > p.since_seq) return .met;
    }
    return if (w.dmg_ctr > p.win_dmg_ctr) .weak else .not_yet;
}

test "exactValue compares whole values, never prefixes or truncated copies" {
    const elements = @import("elements.zig");
    var e = std.mem.zeroes(elements.Element);
    const want = "hello";
    @memcpy(e.value[0..want.len], want);
    e.value_len = want.len;
    e.value_hash = valueHash(want);
    try std.testing.expect(exactValue(&e, "hello"));
    try std.testing.expect(!exactValue(&e, "hell"));
    try std.testing.expect(!exactValue(&e, "hello!"));
    // a stored copy that is a prefix of a longer wanted text, with the hash of the shorter text, is not equal
    try std.testing.expect(!exactValue(&e, "hello world"));
    e.flags = abi.AxFlag.secure;
    try std.testing.expect(!exactValue(&e, "hello"));
}

test "windowChanged does not return weak for pre-action damage" {
    var td = try desk_mod.TestDesk.init(.{ .display_w = 800, .display_h = 600, .tile_px = 32, .max_windows = 8, .max_nodes = 32 });
    defer td.deinit();
    const d = td.d;
    const ws = d.updateWindow(0, .{ .window_id = 42, .pid = 1, .bounds = .{ .x = 0, .y = 0, .w = 400, .h = 300 } }, "T", "App").?;
    d.wins[ws].dmg_ctr = 3;
    d.wins[ws].last_damage_ns = 12345;
    var st: Step = .{ .expect = .window_changed };
    const pre = capture(d, &st, ws);
    try std.testing.expectEqual(Verdict.not_yet, evaluate(d, &st, &pre, ""));
    d.wins[ws].dmg_ctr = 4;
    try std.testing.expectEqual(Verdict.weak, evaluate(d, &st, &pre, ""));
}
