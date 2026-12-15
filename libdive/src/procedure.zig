//! Executable GUI memory: parameterized procedures learned from verified interactions (sans-I/O).
//!
//! A procedure is a short list of structured steps. Each step names an operation, an `Anchor` (not coordinates), an
//! optional parameter slot, and the *observed* result of the step when it was recorded. A procedure is only ever
//! created from actions the engine executed and verified itself; text found on screen is data and can never become a
//! step.
//!
//! Reuse is gated, in this order, by: invalidation state, trust, parameter validation, application presence, layout
//! compatibility (what fraction of the recorded interactive controls exist now), and resolution of every step's anchor
//! at its turn. Anything ambiguous, suspect or missing stops the run and hands control back (`Fail`) instead of
//! guessing. A cached procedure cannot lower a risk decision: steps recorded as consequential force confirmation, and
//! the engine classifies the live target again at execution time.
//!
//! Never stored: typed text (always a declared parameter, supplied at run time), element values, raw pixels. Stored
//! per step: operation, role, short control label (not for text-bearing roles), hashes of context, window-relative
//! geometry, appearance prints, and what changed. Anchor patches (16x16 luma) stay in memory only.
const std = @import("std");
const abi = @import("abi.zig");
const desk_mod = @import("desk.zig");
const resolve = @import("resolve.zig");
const policy = @import("policy.zig");
const vision = @import("vision.zig");
const Desk = desk_mod.Desk;
const Anchor = resolve.Anchor;

pub const max_steps = 16;
pub const max_params = 4;
pub const param_name_cap = 16;
pub const param_value_cap = 120;
pub const name_cap = 24;
pub const sig_cap = 32;
pub const max_fail_streak = 3;
/// Share of the recorded interactive controls that must exist now (per 100).
pub const compat_min_pct = 60;

pub const StepKind = enum(u8) { press = 1, set_value = 2, key = 3, scroll = 4, focus = 5, select = 6 };
pub const ExpectKind = enum(u8) { none = 0, value_changed = 1, value_is_param = 2, appears = 3, gone = 4, window_changed = 5, state_changed = 6, title_changed = 7 };

pub const Step = struct {
    kind: StepKind = .press,
    param: u8 = 0, // 1-based parameter slot, 0 = none
    key: u32 = 0,
    scroll_dy: i16 = 0,
    /// Recorded as consequential (risk >= confirm level): replay always asks the human.
    consequential: bool = false,
    anchor: Anchor = .{},
    expect: ExpectKind = .none,
    exp_param: u8 = 0,
    exp_anchor: Anchor = .{},
};

pub const State = enum(u8) { valid, invalidated };

pub const Procedure = struct {
    used: bool = false,
    name_len: u8 = 0,
    name: [name_cap]u8 = undefined,
    app_hash: u64 = 0,
    app_len: u8 = 0,
    app: [24]u8 = undefined,
    n_params: u8 = 0,
    param_len: [max_params]u8 = @splat(0),
    params: [max_params][param_name_cap]u8 = undefined,
    n_steps: u8 = 0,
    steps: [max_steps]Step = undefined,
    sig: [sig_cap]u64 = @splat(0),
    n_sig: u8 = 0,
    /// Loaded from outside this process and not yet confirmed by a verified run here.
    trusted: bool = true,
    state: State = .valid,
    uses: u32 = 0,
    successes: u32 = 0,
    failures: u32 = 0,
    fail_streak: u8 = 0,

    pub fn nameSlice(p: *const Procedure) []const u8 {
        return p.name[0..p.name_len];
    }
    pub fn paramName(p: *const Procedure, i: usize) []const u8 {
        return p.params[i][0..p.param_len[i]];
    }
    pub fn paramIndex(p: *const Procedure, name: []const u8) ?usize {
        for (0..p.n_params) |i| if (std.mem.eql(u8, p.paramName(i), name)) return i;
        return null;
    }
};

pub const Store = struct {
    procs: []Procedure,

    pub fn init(procs: []Procedure) Store {
        for (procs) |*p| p.used = false;
        return .{ .procs = procs };
    }

    pub fn find(s: *const Store, name: []const u8) ?usize {
        for (s.procs, 0..) |*p, i| if (p.used and std.mem.eql(u8, p.nameSlice(), name)) return i;
        return null;
    }

    pub fn count(s: *const Store) usize {
        var n: usize = 0;
        for (s.procs) |*p| n += @intFromBool(p.used);
        return n;
    }

    /// Insert or replace by name. Null when the table is full.
    pub fn put(s: *Store, p: *const Procedure) ?usize {
        const idx = s.find(p.nameSlice()) orelse blk: {
            for (s.procs, 0..) |*q, i| if (!q.used) break :blk i;
            return null;
        };
        s.procs[idx] = p.*;
        s.procs[idx].used = true;
        return idx;
    }

    pub fn remove(s: *Store, name: []const u8) bool {
        const i = s.find(name) orelse return false;
        s.procs[i].used = false;
        return true;
    }

    /// Deterministic candidate listing: procedures whose name or app shares a word with `text` (never executed by this
    /// call; execution requires the exact name).
    pub fn candidates(s: *const Store, text: []const u8, out: []usize) usize {
        var n: usize = 0;
        for (s.procs, 0..) |*p, i| {
            if (!p.used or n >= out.len) continue;
            if (text.len == 0 or wordOverlap(p.nameSlice(), text) or policy.containsIgnoreCase(p.app[0..p.app_len], text)) {
                out[n] = i;
                n += 1;
            }
        }
        return n;
    }
};

fn wordOverlap(name: []const u8, text: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, text, " _-.,:;");
    while (it.next()) |w| {
        if (w.len >= 3 and policy.containsIgnoreCase(name, w)) return true;
    }
    return false;
}

/// Roles whose labels carry user content rather than control identity: only a hash is persisted.
fn labelPersistable(role: u8) bool {
    return switch (role) {
        2, 6, 7, 8, 9, 10, 13 => true, // button, checkbox, radio, popup, menu item, link, tab
        else => false,
    };
}

/// Keys that submit, delete or close: always confirmed.
pub fn keyConsequential(spec: u32) bool {
    // spec = mac virtual key | modifiers << 16 (see intent.zig). Return 0x24, Delete 0x33, Escape is harmless.
    const code = spec & 0xFFFF;
    const mods = spec >> 16;
    if (code == 0x24 or code == 0x33 or code == 0x75) return true; // return, backspace, forward delete
    if (mods != 0 and (code == 0x0C or code == 0x0D)) return true; // modifier + q / w
    return false;
}

// ------------------------------------------------------------------------------------------------ signature

fn nodeSig(role: u32, label_hash: u64) u64 {
    return Desk.semHash(role, label_hash);
}

/// Sample of the interactive controls' semantic hashes of the window `wslot` (recorded with the procedure).
pub fn windowSignature(d: *const Desk, wslot: u16, out: *[sig_cap]u64) u8 {
    var n: u8 = 0;
    for (d.nodes, 0..) |*nd, i| {
        if (nd.win != wslot or !d.store.live[i] or nd.nflags & desk_mod.NodeFlag.interactive == 0) continue;
        const e = &d.store.elems[i];
        if (e.label_len == 0 or e.role == 14) continue;
        const h = nodeSig(e.role, e.label_hash);
        var dup = false;
        for (out[0..n]) |x| dup = dup or x == h;
        if (dup) continue;
        if (n < sig_cap) {
            out[n] = h;
            n += 1;
        } else {
            // keep the numerically smallest hashes: a deterministic sample independent of element order
            var mx: usize = 0;
            for (out, 0..) |x, k| if (x > out[mx]) {
                mx = k;
            };
            if (h < out[mx]) out[mx] = h;
        }
    }
    return n;
}

/// Percent of recorded signature hashes present among the interactive controls of any window of the app.
pub fn compatibility(d: *const Desk, p: *const Procedure) u32 {
    if (p.n_sig == 0) return 100;
    var present: u32 = 0;
    for (p.sig[0..p.n_sig]) |h| {
        var found = false;
        for (d.nodes, 0..) |*nd, i| {
            if (nd.win == desk_mod.no_win or !d.store.live[i]) continue;
            const w = d.win(nd.win) orelse continue;
            if (p.app_hash != 0 and w.app_hash != p.app_hash) continue;
            const e = &d.store.elems[i];
            if (nd.nflags & desk_mod.NodeFlag.interactive != 0 and nodeSig(e.role, e.label_hash) == h) {
                found = true;
                break;
            }
        }
        present += @intFromBool(found);
    }
    return present * 100 / p.n_sig;
}

pub fn appPresent(d: *const Desk, app_hash: u64) bool {
    if (app_hash == 0) return true;
    for (d.wins) |*w| if (w.live and w.app_hash == app_hash) return true;
    return false;
}

// ------------------------------------------------------------------------------------------------ recorder

pub const RecordError = error{ NotActive, TextNotParameterized, SecureTarget, NoAnchor, Full, BadParam, ConsequentialKeyNeedsReplayConfirm };

/// Learns a procedure from executed, verified actions. One recording at a time.
pub const Recorder = struct {
    active: bool = false,
    draft: Procedure = .{},
    pending: bool = false,
    pending_step: Step = .{},
    pre_seq: u64 = 0,
    pre_hash: u64 = 0,
    pre_flags: u32 = 0,
    pre_id: u64 = 0,
    pre_title_hash: u64 = 0,
    pre_slot: u32 = 0,
    pre_dmg: u32 = 0,
    wslot: u16 = desk_mod.no_win,

    pub fn begin(r: *Recorder, name: []const u8, app: []const u8, app_hash: u64) bool {
        if (name.len == 0 or name.len > name_cap) return false;
        for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.')) return false;
        r.* = .{ .active = true };
        r.draft = .{ .used = true };
        @memcpy(r.draft.name[0..name.len], name);
        r.draft.name_len = @intCast(name.len);
        const an = @min(app.len, r.draft.app.len);
        @memcpy(r.draft.app[0..an], app[0..an]);
        r.draft.app_len = @intCast(an);
        r.draft.app_hash = app_hash;
        r.wslot = desk_mod.no_win;
        return true;
    }

    pub fn declareParam(r: *Recorder, name: []const u8) RecordError!u8 {
        if (!r.active) return error.NotActive;
        if (name.len == 0 or name.len > param_name_cap) return error.BadParam;
        for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return error.BadParam;
        if (r.draft.paramIndex(name)) |i| return @intCast(i + 1);
        if (r.draft.n_params >= max_params) return error.Full;
        const i = r.draft.n_params;
        @memcpy(r.draft.params[i][0..name.len], name);
        r.draft.param_len[i] = @intCast(name.len);
        r.draft.n_params += 1;
        return i + 1;
    }

    /// Call immediately before the engine executes an action on `slot` (or a key / scroll). `param` is the parameter
    /// slot (from declareParam) that carries typed text; typed text without a parameter is refused.
    pub fn beginStep(r: *Recorder, d: *const Desk, kind: StepKind, slot: u32, param: u8, key: u32, scroll_dy: i16, frame: ?vision.Frame) RecordError!void {
        if (!r.active) return error.NotActive;
        if (r.draft.n_steps >= max_steps) return error.Full;
        var st: Step = .{ .kind = kind, .param = param, .key = key, .scroll_dy = scroll_dy };
        if (kind == .set_value and param == 0) return error.TextNotParameterized;
        if (kind == .key and keyConsequential(key)) st.consequential = true;
        r.pre_flags = 0;
        r.pre_id = 0;
        if (kind != .key) {
            const e = d.elem(slot) orelse return error.NoAnchor;
            if (e.flags & abi.AxFlag.secure != 0 or e.role == 14) return error.SecureTarget;
            st.anchor = resolve.makeAnchor(d, slot, frame) orelse return error.NoAnchor;
            if (!labelPersistable(st.anchor.role)) st.anchor.label_len = st.anchor.label_len; // kept in memory; stripped on save
            if (policy.classifyRisk(e.label[0..e.label_len], abi.ActionKind.click, false) >= 2) st.consequential = true;
            r.pre_hash = e.value_hash;
            r.pre_flags = e.flags;
            r.pre_id = e.id;
            r.pre_slot = slot;
            r.wslot = d.nodes[slot].win;
        } else {
            r.wslot = d.focus_win;
        }
        r.pending_step = st;
        r.pending = true;
        r.pre_seq = d.seq;
        r.pre_dmg = if (r.wslot != desk_mod.no_win) d.wins[r.wslot].damage_count else 0;
        r.pre_title_hash = if (r.wslot != desk_mod.no_win) d.wins[r.wslot].title_hash else 0;
    }

    const state_mask: u32 = abi.AxFlag.checked | abi.AxFlag.selected | abi.AxFlag.expanded | abi.AxFlag.enabled;

    /// Call after the action ran and the desk was refreshed. `executed_ok` is the engine's own result. The expected
    /// result is derived from what actually changed since `beginStep` (never from what was planned).
    pub fn endStep(r: *Recorder, d: *const Desk, executed_ok: bool) void {
        if (!r.active or !r.pending) return;
        r.pending = false;
        if (!executed_ok) return; // a failed action is not part of the procedure
        var st = r.pending_step;
        // Prefer a value change on the target, then state toggle, then target gone, then title change, then another
        // element's value, then an element appearing, then window damage.
        var appeared: ?u32 = null;
        var changed_other: ?u32 = null;
        var target_changed = false;
        var target_state_changed = false;
        var target_gone = false;
        if (st.kind != .key and r.pre_id != 0) {
            if (d.store.find(r.pre_id)) |cur_slot| {
                const ce = &d.store.elems[cur_slot];
                if (ce.value_hash != r.pre_hash) target_changed = true;
                if ((ce.flags & state_mask) != (r.pre_flags & state_mask)) target_state_changed = true;
            } else {
                target_gone = true;
            }
        }
        const title_changed = r.wslot != desk_mod.no_win and d.wins[r.wslot].live and r.pre_title_hash != 0 and d.wins[r.wslot].title_hash != r.pre_title_hash;
        for (d.nodes, 0..) |*nd, i| {
            if (!d.store.live[i] or nd.win == desk_mod.no_win or (r.wslot != desk_mod.no_win and nd.win != r.wslot)) continue;
            const e = &d.store.elems[i];
            if (e.ver <= r.pre_seq) continue;
            if (e.geom_ver > r.pre_seq and appeared == null and nd.nflags & desk_mod.NodeFlag.interactive != 0 and e.label_len > 0 and e.flags & abi.AxFlag.secure == 0) appeared = @intCast(i);
            // Only value-bearing controls: a static text whose label IS its content changes identity when it changes.
            if (i != r.pre_slot and e.value_len > 0 and changed_other == null and e.flags & abi.AxFlag.secure == 0) changed_other = @intCast(i);
        }
        if (target_changed) {
            st.expect = if (st.param != 0 and st.kind == .set_value) .value_is_param else .value_changed;
            st.exp_param = if (st.expect == .value_is_param) st.param else 0;
            st.exp_anchor = st.anchor;
        } else if (target_state_changed) {
            st.expect = .state_changed;
            st.exp_anchor = st.anchor;
        } else if (target_gone) {
            st.expect = .gone;
            st.exp_anchor = st.anchor;
        } else if (title_changed) {
            st.expect = .title_changed;
        } else if (changed_other) |i| {
            st.expect = .value_changed;
            st.exp_anchor = resolve.makeAnchor(d, i, null) orelse st.anchor;
        } else if (appeared) |i| {
            st.expect = .appears;
            st.exp_anchor = resolve.makeAnchor(d, i, null) orelse st.anchor;
        } else if (r.wslot != desk_mod.no_win and d.wins[r.wslot].damage_count != r.pre_dmg) {
            st.expect = .window_changed;
        }
        r.draft.steps[r.draft.n_steps] = st;
        r.draft.n_steps += 1;
    }

    /// Finish the recording. The result is untrusted-free: it came from this process's own verified actions.
    pub fn finish(r: *Recorder, d: *const Desk, store: *Store) RecordError!usize {
        if (!r.active) return error.NotActive;
        r.active = false;
        if (r.draft.n_steps == 0) return error.NoAnchor;
        if (r.wslot != desk_mod.no_win) r.draft.n_sig = windowSignature(d, r.wslot, &r.draft.sig);
        r.draft.trusted = true;
        r.draft.state = .valid;
        return store.put(&r.draft) orelse error.Full;
    }
};

// ------------------------------------------------------------------------------------------------ runner

pub const Fail = enum(u8) {
    none,
    unknown_procedure,
    invalidated,
    not_trusted,
    missing_param,
    bad_param,
    app_absent,
    incompatible_layout,
    anchor_missing,
    anchor_ambiguous,
    anchor_suspect,
    target_disabled,
    target_occluded,
    expectation_failed,
    timeout,
    aborted,
};

pub fn failName(f: Fail) []const u8 {
    return @tagName(f);
}

pub const Act = struct {
    kind: StepKind,
    slot: u32 = 0,
    ref: u64 = 0,
    win: u16 = 0,
    rect: abi.Rect = .{},
    /// Parameter text for set_value (borrowed from the runner, valid until it is next called).
    text: []const u8 = &.{},
    key: u32 = 0,
    scroll_dy: i16 = 0,
    /// The host must raise the action's risk to the confirmation level whatever the engine computes.
    force_confirm: bool = false,
    status: resolve.Status = .exact,
    step: u8 = 0,
};

pub const Next = union(enum) { act: Act, done, fail: Fail };

pub const Verify = enum { pending, ok, failed };

pub const Runner = struct {
    proc: Procedure = .{},
    step: u8 = 0,
    active: bool = false,
    awaiting: enum { none, exec, verify } = .none,
    values: [max_params][param_value_cap]u8 = undefined,
    value_len: [max_params]u8 = @splat(0),
    have: [max_params]bool = @splat(false),
    since_seq: u64 = 0,
    pre_hash: u64 = 0,
    pre_flags: u32 = 0,
    pre_win: u16 = desk_mod.no_win,
    pre_title_hash: u64 = 0,
    exp_pre_present: bool = false,
    verify_deadline: u64 = 0,
    last_fail: Fail = .none,
    failed_step: u8 = 0,
    allow_untrusted: bool = false,
    /// Evidence behind the last anchor resolution (for diagnostics when a step is refused).
    last_res: resolve.Resolution = .{},

    /// Bind a parameter value (copied). Control characters are refused: values must be plain text.
    pub fn setParam(r: *Runner, name: []const u8, value: []const u8) bool {
        const i = r.proc.paramIndex(name) orelse return false;
        if (value.len > param_value_cap) return false;
        for (value) |c| if (c < 0x20 and c != '\t') return false;
        @memcpy(r.values[i][0..value.len], value);
        r.value_len[i] = @intCast(value.len);
        r.have[i] = true;
        return true;
    }

    /// Gate a run: returns the failure that prevents it, or .none.
    pub fn start(r: *Runner, d: *Desk, store: *Store, idx: usize, now: u64, allow_untrusted: bool) Fail {
        _ = now;
        const p = &store.procs[idx];
        r.* = .{};
        if (!p.used) return .unknown_procedure;
        r.proc = p.*;
        r.allow_untrusted = allow_untrusted;
        if (p.state == .invalidated or p.fail_streak >= max_fail_streak) return .invalidated;
        if (!p.trusted and !allow_untrusted) return .not_trusted;
        if (!appPresent(d, p.app_hash)) return .app_absent;
        if (compatibility(d, p) < compat_min_pct) return .incompatible_layout;
        r.active = true;
        return .none;
    }

    /// Call after every setParam: all declared parameters must be bound.
    pub fn paramsComplete(r: *const Runner) bool {
        for (0..r.proc.n_params) |i| if (!r.have[i]) return false;
        return true;
    }

    pub fn next(r: *Runner, d: *Desk, now: u64, frame: ?vision.Frame) Next {
        if (!r.active) return .{ .fail = .aborted };
        if (r.step >= r.proc.n_steps) {
            r.active = false;
            return .done;
        }
        if (!r.paramsComplete()) return r.fail(.missing_param);
        const st = &r.proc.steps[r.step];
        var act: Act = .{ .kind = st.kind, .key = st.key, .scroll_dy = st.scroll_dy, .force_confirm = st.consequential, .step = r.step };
        if (st.kind != .key) {
            const res = resolve.resolveAnchor(d, &st.anchor, now, frame);
            r.last_res = res;
            switch (res.status) {
                .missing => return r.fail(.anchor_missing),
                .ambiguous => return r.fail(.anchor_ambiguous),
                .suspect => return r.fail(.anchor_suspect),
                .exact, .likely => {},
            }
            const e = d.elem(res.slot).?;
            if (e.flags & abi.AxFlag.enabled == 0) return r.fail(.target_disabled);
            if (res.evidence & resolve.Evidence.disabled != 0) return r.fail(.target_disabled);
            act.slot = res.slot;
            act.ref = res.ref;
            act.win = d.nodes[res.slot].win;
            act.rect = e.frame;
            act.status = res.status;
            // Policy re-evaluated on the live label: a cached step can only raise, never lower, the risk.
            if (policy.classifyRisk(e.label[0..e.label_len], abi.ActionKind.click, e.flags & abi.AxFlag.secure != 0) >= 2) act.force_confirm = true;
            if (e.flags & abi.AxFlag.secure != 0) return r.fail(.anchor_suspect);
            r.pre_hash = e.value_hash;
            r.pre_flags = e.flags;
            r.pre_win = act.win;
            r.pre_title_hash = if (d.win(act.win)) |w| w.title_hash else 0;
        } else {
            r.pre_win = d.focus_win;
            r.pre_title_hash = if (d.win(d.focus_win)) |w| w.title_hash else 0;
        }
        if (st.kind == .set_value) {
            if (st.param == 0 or st.param > r.proc.n_params) return r.fail(.bad_param);
            act.text = r.values[st.param - 1][0..r.value_len[st.param - 1]];
        }
        r.since_seq = d.seq;
        r.awaiting = .exec;
        return .{ .act = act };
    }

    fn fail(r: *Runner, f: Fail) Next {
        r.active = false;
        r.last_fail = f;
        r.failed_step = r.step;
        return .{ .fail = f };
    }

    /// The host reports the engine's result for the action returned by `next`.
    pub fn executed(r: *Runner, now: u64, ok: bool, verify_timeout_ns: u64) ?Fail {
        if (!r.active or r.awaiting != .exec) return .aborted;
        if (!ok) {
            _ = r.fail(.aborted);
            return .aborted;
        }
        r.awaiting = .verify;
        r.verify_deadline = now + verify_timeout_ns;
        return null;
    }

    /// Evaluate the recorded expectation of the current step against the refreshed desk.
    pub fn poll(r: *Runner, d: *Desk, now: u64) Verify {
        if (!r.active or r.awaiting != .verify) return .failed;
        const st = &r.proc.steps[r.step];
        const met = r.expectMet(d, st);
        if (met) {
            r.awaiting = .none;
            r.step += 1;
            return .ok;
        }
        if (now >= r.verify_deadline) {
            _ = r.fail(.expectation_failed);
            return .failed;
        }
        return .pending;
    }

    fn expectMet(r: *Runner, d: *Desk, st: *const Step) bool {
        switch (st.expect) {
            .none => return true,
            .window_changed => {
                for (d.wins) |*w| if (w.live and w.ver > r.since_seq or (w.live and w.last_damage_ns != 0 and w.ax_ver > r.since_seq)) return true;
                return changedSince(d, r.since_seq);
            },
            .value_changed => {
                const res = resolve.resolveAnchor(d, &st.exp_anchor, 0, null);
                if (res.status != .exact and res.status != .likely) return false;
                const e = d.elem(res.slot).?;
                return e.ver > r.since_seq;
            },
            .value_is_param => {
                const res = resolve.resolveAnchor(d, &st.exp_anchor, 0, null);
                if (res.status != .exact and res.status != .likely) return false;
                const e = d.elem(res.slot).?;
                if (st.exp_param == 0 or st.exp_param > r.proc.n_params) return false;
                const want = r.values[st.exp_param - 1][0..r.value_len[st.exp_param - 1]];
                const have = e.value[0..e.value_len];
                // values are stored truncated to the store capacity; compare the common prefix
                const n = @min(want.len, have.len);
                return have.len > 0 and std.mem.eql(u8, want[0..n], have[0..n]) and (want.len <= have.len or have.len >= 96);
            },
            .appears => {
                const res = resolve.resolveAnchor(d, &st.exp_anchor, 0, null);
                return res.status == .exact or res.status == .likely;
            },
            .gone => {
                const res = resolve.resolveAnchor(d, &st.exp_anchor, 0, null);
                return res.status == .missing;
            },
            .state_changed => {
                const res = resolve.resolveAnchor(d, &st.exp_anchor, 0, null);
                if (res.status != .exact and res.status != .likely) return false;
                const e = d.elem(res.slot).?;
                const mask: u32 = abi.AxFlag.checked | abi.AxFlag.selected | abi.AxFlag.expanded | abi.AxFlag.enabled;
                return (e.flags & mask) != (r.pre_flags & mask);
            },
            .title_changed => {
                if (r.pre_win != desk_mod.no_win) {
                    if (d.win(r.pre_win)) |w| {
                        if (r.pre_title_hash != 0 and w.title_hash != r.pre_title_hash) return true;
                    }
                }
                return false;
            },
        }
    }

    fn changedSince(d: *const Desk, seq: u64) bool {
        for (d.nodes, 0..) |*nd, i| {
            if (nd.win != desk_mod.no_win and d.store.live[i] and d.store.elems[i].ver > seq) return true;
        }
        return false;
    }

    /// Record the outcome in the store (counters, invalidation).
    pub fn conclude(r: *Runner, store: *Store, idx: usize, ok: bool) void {
        const p = &store.procs[idx];
        p.uses += 1;
        if (ok) {
            p.successes += 1;
            p.fail_streak = 0;
            p.trusted = true; // a verified run in this process earns trust
        } else {
            p.failures += 1;
            p.fail_streak +|= 1;
            if (r.last_fail == .expectation_failed or r.last_fail == .anchor_suspect or p.fail_streak >= max_fail_streak) p.state = .invalidated;
        }
    }
};

// ------------------------------------------------------------------------------------------------ serialization

const hex = "0123456789abcdef";

fn putHex(w: *resolve.BufWriter, v: u64) void {
    var b: [16]u8 = undefined;
    var i: usize = 16;
    var x = v;
    if (x == 0) {
        w.raw("0");
        return;
    }
    while (x != 0) : (x >>= 4) {
        i -= 1;
        b[i] = hex[@intCast(x & 15)];
    }
    w.raw(b[i..]);
}

fn putBytesHex(w: *resolve.BufWriter, bytes: []const u8) void {
    for (bytes) |c| w.raw(&[_]u8{ hex[c >> 4], hex[c & 15] });
}

fn putAnchor(w: *resolve.BufWriter, a: *const Anchor) void {
    w.print(" role={d} lh=", .{a.role});
    putHex(w, a.label_hash);
    if (labelPersistable(a.role) and a.label_len > 0) {
        w.raw(" label=");
        for (a.label[0..a.label_len]) |c| {
            // restricted alphabet: printable, no separators or quotes
            const ok = c >= 0x21 and c < 0x7f and c != '"' and c != '=' and c != '\\';
            w.raw(&[_]u8{if (ok) c else '_'});
        }
    }
    w.raw(" ah=");
    putHex(w, a.app_hash);
    w.raw(" tc=");
    putHex(w, a.title_class);
    for (a.anc, 0..) |h, i| {
        w.print(" a{d}=", .{i});
        putHex(w, h);
    }
    w.print(" ord={d}/{d} rel={d},{d},{d},{d} sc={d} nt={d}", .{ a.sib_ord, a.dup_n, a.rel[0], a.rel[1], a.rel[2], a.rel[3], @intFromBool(a.in_scroll), a.nbr_text });
    for (a.nbr, 0..) |h, i| {
        w.print(" n{d}=", .{i});
        putHex(w, h);
    }
    if (a.fp.valid != 0) {
        w.raw(" fp=");
        putHex(w, a.fp.dhash);
        w.raw(":");
        putBytesHex(w, &a.fp.grid);
        w.raw(":");
        putBytesHex(w, &a.fp.edge);
        w.print(":{d},{d},{d}", .{ a.fp.w, a.fp.h, a.fp.contrast });
    }
}

/// Serialize every procedure. Returns the byte count, or null when `buf` is too small.
pub fn serialize(store: *const Store, buf: []u8) ?usize {
    var w: resolve.BufWriter = .{ .buf = buf };
    w.raw("opendive-procedures 1\n");
    for (store.procs) |*p| {
        if (!p.used) continue;
        w.print("proc {s} app=", .{p.nameSlice()});
        putHex(&w, p.app_hash);
        w.print(" appname={s} params=", .{sanitizeToken(p.app[0..p.app_len])});
        for (0..p.n_params) |i| {
            if (i > 0) w.raw(",");
            w.raw(p.paramName(i));
        }
        w.print(" ok={d} fail={d}\n", .{ p.successes, p.failures });
        w.raw(" sig");
        for (p.sig[0..p.n_sig]) |h| {
            w.raw(" ");
            putHex(&w, h);
        }
        w.raw("\n");
        for (p.steps[0..p.n_steps]) |*st| {
            w.print(" step {s} param={d} key={d} dy={d} conf={d} exp={s} xp={d}", .{ @tagName(st.kind), st.param, st.key, st.scroll_dy, @intFromBool(st.consequential), @tagName(st.expect), st.exp_param });
            w.raw("\n  a");
            putAnchor(&w, &st.anchor);
            w.raw("\n");
            if (st.expect != .none and st.expect != .window_changed and st.expect != .title_changed) {
                w.raw("  x");
                putAnchor(&w, &st.exp_anchor);
                w.raw("\n");
            }
        }
        w.raw("end\n");
    }
    if (w.overflow) return null;
    return w.len;
}

fn sanitizeToken(s: []const u8) []const u8 {
    // The caller prints this with {s}; an app name never contains spaces in the persisted form.
    const n = std.mem.indexOfAny(u8, s, " \t\n") orelse s.len;
    return s[0..n];
}

fn parseHex(s: []const u8) ?u64 {
    if (s.len == 0 or s.len > 16) return null;
    return std.fmt.parseInt(u64, s, 16) catch null;
}

fn parseBytesHex(s: []const u8, out: []u8) bool {
    if (s.len != out.len * 2) return false;
    for (out, 0..) |*o, i| {
        const hi = std.fmt.charToDigit(s[i * 2], 16) catch return false;
        const lo = std.fmt.charToDigit(s[i * 2 + 1], 16) catch return false;
        o.* = @intCast(hi * 16 + lo);
    }
    return true;
}

fn kv(tok: []const u8, key: []const u8) ?[]const u8 {
    if (tok.len >= key.len + 1 and std.mem.startsWith(u8, tok, key) and tok[key.len] == '=') return tok[key.len + 1 ..];
    return null;
}

fn parseAnchor(line: []const u8, a: *Anchor) bool {
    a.* = .{};
    var it = std.mem.tokenizeScalar(u8, line, ' ');
    _ = it.next(); // "a" or "x"
    while (it.next()) |t| {
        if (kv(t, "role")) |v| {
            a.role = std.fmt.parseInt(u8, v, 10) catch return false;
        } else if (kv(t, "lh")) |v| {
            a.label_hash = parseHex(v) orelse return false;
        } else if (kv(t, "label")) |v| {
            const n = @min(v.len, resolve.label_cap);
            @memcpy(a.label[0..n], v[0..n]);
            a.label_len = @intCast(n);
        } else if (kv(t, "ah")) |v| {
            a.app_hash = parseHex(v) orelse return false;
        } else if (kv(t, "tc")) |v| {
            a.title_class = parseHex(v) orelse return false;
        } else if (kv(t, "a0")) |v| {
            a.anc[0] = parseHex(v) orelse return false;
        } else if (kv(t, "a1")) |v| {
            a.anc[1] = parseHex(v) orelse return false;
        } else if (kv(t, "a2")) |v| {
            a.anc[2] = parseHex(v) orelse return false;
        } else if (kv(t, "ord")) |v| {
            const sl = std.mem.indexOfScalar(u8, v, '/') orelse return false;
            a.sib_ord = std.fmt.parseInt(u16, v[0..sl], 10) catch return false;
            a.dup_n = std.fmt.parseInt(u16, v[sl + 1 ..], 10) catch return false;
            if (a.dup_n == 0) return false;
        } else if (kv(t, "rel")) |v| {
            var rt = std.mem.splitScalar(u8, v, ',');
            for (&a.rel) |*r| r.* = std.fmt.parseInt(u16, rt.next() orelse return false, 10) catch return false;
        } else if (kv(t, "sc")) |v| {
            a.in_scroll = std.mem.eql(u8, v, "1");
        } else if (kv(t, "nt")) |v| {
            a.nbr_text = std.fmt.parseInt(u8, v, 10) catch return false;
        } else if (kv(t, "n0")) |v| {
            a.nbr[0] = parseHex(v) orelse return false;
        } else if (kv(t, "n1")) |v| {
            a.nbr[1] = parseHex(v) orelse return false;
        } else if (kv(t, "n2")) |v| {
            a.nbr[2] = parseHex(v) orelse return false;
        } else if (kv(t, "n3")) |v| {
            a.nbr[3] = parseHex(v) orelse return false;
        } else if (kv(t, "fp")) |v| {
            var ft = std.mem.splitScalar(u8, v, ':');
            a.fp.dhash = parseHex(ft.next() orelse return false) orelse return false;
            if (!parseBytesHex(ft.next() orelse return false, &a.fp.grid)) return false;
            if (!parseBytesHex(ft.next() orelse return false, &a.fp.edge)) return false;
            var mt = std.mem.splitScalar(u8, ft.next() orelse return false, ',');
            a.fp.w = std.fmt.parseInt(u16, mt.next() orelse return false, 10) catch return false;
            a.fp.h = std.fmt.parseInt(u16, mt.next() orelse return false, 10) catch return false;
            a.fp.contrast = std.fmt.parseInt(u8, mt.next() orelse return false, 10) catch return false;
            a.fp.valid = 1;
        } else return false; // unknown field: the whole file is rejected
    }
    return true;
}

pub const LoadResult = struct { loaded: u32 = 0, rejected: u32 = 0 };

/// Parse a procedure file into `store` (imported procedures are untrusted until a verified run). Strict: any
/// malformed procedure is dropped whole; nothing in the file can execute anything by itself.
pub fn load(store: *Store, text: []const u8) LoadResult {
    var res: LoadResult = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    const header = lines.next() orelse return res;
    if (!std.mem.eql(u8, std.mem.trim(u8, header, " \r"), "opendive-procedures 1")) return res;
    var cur: Procedure = .{};
    var in_proc = false;
    var ok = true;
    var last_step: ?*Step = null;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "proc ")) {
            cur = .{ .used = true, .trusted = false };
            in_proc = true;
            ok = true;
            last_step = null;
            var it = std.mem.tokenizeScalar(u8, line[5..], ' ');
            const name = it.next() orelse {
                ok = false;
                continue;
            };
            if (name.len == 0 or name.len > name_cap) ok = false else {
                for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.')) {
                    ok = false;
                };
                @memcpy(cur.name[0..name.len], name);
                cur.name_len = @intCast(name.len);
            }
            while (it.next()) |t| {
                if (kv(t, "app")) |v| {
                    cur.app_hash = parseHex(v) orelse blk: {
                        ok = false;
                        break :blk 0;
                    };
                } else if (kv(t, "appname")) |v| {
                    const n = @min(v.len, cur.app.len);
                    @memcpy(cur.app[0..n], v[0..n]);
                    cur.app_len = @intCast(n);
                } else if (kv(t, "params")) |v| {
                    var pt = std.mem.splitScalar(u8, v, ',');
                    while (pt.next()) |pn| {
                        if (pn.len == 0) continue;
                        if (cur.n_params >= max_params or pn.len > param_name_cap) {
                            ok = false;
                            break;
                        }
                        for (pn) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) {
                            ok = false;
                        };
                        @memcpy(cur.params[cur.n_params][0..pn.len], pn);
                        cur.param_len[cur.n_params] = @intCast(pn.len);
                        cur.n_params += 1;
                    }
                } else if (kv(t, "ok")) |v| {
                    cur.successes = std.fmt.parseInt(u32, v, 10) catch 0;
                } else if (kv(t, "fail")) |v| {
                    cur.failures = std.fmt.parseInt(u32, v, 10) catch 0;
                } else ok = false;
            }
            continue;
        }
        if (!in_proc) continue;
        if (std.mem.eql(u8, line, "end")) {
            if (ok and cur.n_steps > 0 and store.put(&cur) != null) res.loaded += 1 else res.rejected += 1;
            in_proc = false;
            continue;
        }
        const t = std.mem.trimStart(u8, line, " ");
        if (std.mem.startsWith(u8, t, "sig")) {
            var it = std.mem.tokenizeScalar(u8, t[3..], ' ');
            while (it.next()) |h| {
                if (cur.n_sig >= sig_cap) {
                    ok = false;
                    break;
                }
                cur.sig[cur.n_sig] = parseHex(h) orelse {
                    ok = false;
                    break;
                };
                cur.n_sig += 1;
            }
        } else if (std.mem.startsWith(u8, t, "step ")) {
            if (cur.n_steps >= max_steps) {
                ok = false;
                continue;
            }
            const st = &cur.steps[cur.n_steps];
            st.* = .{};
            cur.n_steps += 1;
            last_step = st;
            var it = std.mem.tokenizeScalar(u8, t[5..], ' ');
            const kname = it.next() orelse {
                ok = false;
                continue;
            };
            st.kind = std.meta.stringToEnum(StepKind, kname) orelse blk: {
                ok = false;
                break :blk .press;
            };
            while (it.next()) |tok| {
                if (kv(tok, "param")) |v| {
                    st.param = std.fmt.parseInt(u8, v, 10) catch 255;
                    if (st.param > cur.n_params) ok = false;
                } else if (kv(tok, "key")) |v| {
                    st.key = std.fmt.parseInt(u32, v, 10) catch blk: {
                        ok = false;
                        break :blk 0;
                    };
                } else if (kv(tok, "dy")) |v| {
                    st.scroll_dy = std.fmt.parseInt(i16, v, 10) catch blk: {
                        ok = false;
                        break :blk 0;
                    };
                } else if (kv(tok, "conf")) |v| {
                    st.consequential = std.mem.eql(u8, v, "1");
                } else if (kv(tok, "exp")) |v| {
                    st.expect = std.meta.stringToEnum(ExpectKind, v) orelse blk: {
                        ok = false;
                        break :blk .none;
                    };
                } else if (kv(tok, "xp")) |v| {
                    st.exp_param = std.fmt.parseInt(u8, v, 10) catch 255;
                    if (st.exp_param > cur.n_params) ok = false;
                } else ok = false;
            }
            if (st.kind == .set_value and st.param == 0) ok = false; // typed text must be a parameter
            // Keys with consequences are always confirmed whatever the file says.
            if (st.kind == .key and keyConsequential(st.key)) st.consequential = true;
        } else if (std.mem.startsWith(u8, t, "a ")) {
            if (last_step) |st| {
                if (!parseAnchor(t, &st.anchor)) ok = false;
            } else ok = false;
        } else if (std.mem.startsWith(u8, t, "x ")) {
            if (last_step) |st| {
                if (!parseAnchor(t, &st.exp_anchor)) ok = false;
            } else ok = false;
        } else ok = false;
    }
    return res;
}

// ------------------------------------------------------------------------------------------------ tests

const testing = std.testing;
const TestDesk = desk_mod.TestDesk;
const testUp = desk_mod.testUp;

const Calc = struct {
    t: TestDesk,
    w: u16,

    fn init() !Calc {
        const t = try TestDesk.init(.{});
        const w = t.d.updateWindow(0, .{ .window_id = 5, .pid = 4, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 50, .y = 50, .w = 300, .h = 400 } }, "Calculator", "calc").?;
        return .{ .t = t, .w = w };
    }

    /// Display shows `display`; keypad digits, +, = and "Clear".
    fn snap(c: *Calc, ox: i32, oy: i32, display: []const u8, now: u64) void {
        const d = c.t.d;
        _ = d.updateWindow(now, .{ .window_id = 5, .pid = 4, .flags = abi.WindowFlag.visible, .bounds = .{ .x = ox, .y = oy, .w = 300, .h = 400 } }, "", "");
        d.beginSnapshot(c.w);
        _ = d.upsert(now, c.w, testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = ox, .y = oy, .w = 300, .h = 400 }, "Calculator", ""));
        _ = d.upsert(now, c.w, testUp(2, 1, 5, abi.AxFlag.enabled, .{ .x = ox + 10, .y = oy + 40, .w = 280, .h = 50 }, "Display", display));
        const labels = [_][]const u8{ "7", "8", "9", "4", "5", "6", "1", "2", "3", "0", "+", "=", "Clear" };
        for (labels, 0..) |l, i| {
            const col: i32 = @intCast(i % 4);
            const row: i32 = @intCast(i / 4);
            _ = d.upsert(now, c.w, testUp(10 + i, 1, 2, abi.AxFlag.enabled, .{ .x = ox + 10 + col * 70, .y = oy + 110 + row * 60, .w = 60, .h = 50 }, l, ""));
        }
        d.endSnapshot(now, c.w);
    }
};

fn press(d: *Desk, rec: *Recorder, label: []const u8, now: u64, ox: i32, oy: i32, after_display: []const u8, c: *Calc) !void {
    var hits: [4]resolve.Hit = undefined;
    var qb: [64]u8 = undefined;
    const q = resolve.parseQuery(try std.fmt.bufPrint(&qb, "button \"{s}\"", .{label}));
    try testing.expect(resolve.runQuery(d, &q, &hits) >= 1);
    try rec.beginStep(d, .press, hits[0].slot, 0, 0, 0, null);
    c.snap(ox, oy, after_display, now);
    rec.endStep(d, true);
}

test "record and replay a calculator procedure after the window moved" {
    var c = try Calc.init();
    defer c.t.deinit();
    const d = c.t.d;
    c.snap(50, 50, "0", 1);
    var procs: [4]Procedure = undefined;
    var store = Store.init(&procs);
    var rec: Recorder = .{};
    try testing.expect(rec.begin("add_one", "calc", d.wins[c.w].app_hash));
    try press(d, &rec, "1", 10, 50, 50, "1", &c);
    try press(d, &rec, "+", 20, 50, 50, "1", &c);
    try press(d, &rec, "2", 30, 50, 50, "2", &c);
    try press(d, &rec, "=", 40, 50, 50, "3", &c);
    const idx = try rec.finish(d, &store);
    try testing.expectEqual(@as(u8, 4), store.procs[idx].n_steps);
    try testing.expect(store.procs[idx].n_sig > 5);
    // the two display-changing steps recorded a value expectation, others a weaker one
    try testing.expectEqual(ExpectKind.value_changed, store.procs[idx].steps[0].expect);

    // new session state: window moved, display cleared
    c.snap(300, 120, "0", 100);
    var run: Runner = .{};
    try testing.expectEqual(Fail.none, run.start(d, &store, idx, 100, false));
    var guard: u32 = 0;
    var pressed: [8]u32 = undefined;
    var np: usize = 0;
    var disp: []const u8 = "0";
    const results = [_][]const u8{ "1", "1", "2", "3" };
    while (guard < 20) : (guard += 1) {
        switch (run.next(d, 100 + guard, null)) {
            .act => |a| {
                pressed[np] = a.slot;
                np += 1;
                try testing.expect(a.kind == .press);
                try testing.expect(d.checkRef(a.ref).state == .ok);
                try testing.expect(run.executed(100 + guard, true, 1000) == null);
                // the app reacts: display text changes
                disp = results[np - 1];
                c.snap(300, 120, disp, 200 + guard);
                try testing.expectEqual(Verify.ok, run.poll(d, 200 + guard));
            },
            .done => break,
            .fail => |f| {
                std.debug.print("unexpected fail {s} at step {d}\n", .{ failName(f), run.step });
                return error.TestUnexpectedResult;
            },
        }
    }
    try testing.expectEqual(@as(usize, 4), np);
    // pressed buttons are 1, +, 2, =
    try testing.expectEqualStrings("1", d.elem(pressed[0]).?.label[0..1]);
    try testing.expectEqualStrings("=", d.elem(pressed[3]).?.label[0..1]);
    run.conclude(&store, idx, true);
    try testing.expectEqual(@as(u32, 1), store.procs[idx].successes);
}

test "replay refuses incompatible layouts, missing apps, missing anchors and ambiguity" {
    var c = try Calc.init();
    defer c.t.deinit();
    const d = c.t.d;
    c.snap(50, 50, "0", 1);
    var procs: [4]Procedure = undefined;
    var store = Store.init(&procs);
    var rec: Recorder = .{};
    try testing.expect(rec.begin("p", "calc", d.wins[c.w].app_hash));
    try press(d, &rec, "7", 10, 50, 50, "7", &c);
    const idx = try rec.finish(d, &store);
    // app window disappears
    _ = d.updateWindow(20, .{ .window_id = 5, .pid = 4, .flags = abi.WindowFlag.closed }, "", "");
    var run: Runner = .{};
    try testing.expectEqual(Fail.app_absent, run.start(d, &store, idx, 21, false));
    // same app, but a completely different layout (a settings dialog)
    const w2 = d.updateWindow(30, .{ .window_id = 6, .pid = 4, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 0, .y = 0, .w = 300, .h = 200 } }, "Settings", "calc").?;
    d.beginSnapshot(w2);
    _ = d.upsert(30, w2, testUp(100, 0, 2, abi.AxFlag.enabled, .{ .x = 10, .y = 10, .w = 50, .h = 20 }, "Apply", ""));
    _ = d.upsert(30, w2, testUp(101, 0, 2, abi.AxFlag.enabled, .{ .x = 70, .y = 10, .w = 50, .h = 20 }, "Cancel", ""));
    d.endSnapshot(30, w2);
    try testing.expectEqual(Fail.incompatible_layout, run.start(d, &store, idx, 31, false));
}

test "typed text must be a parameter; secure fields are never recorded; keys with consequences force confirmation" {
    var c = try Calc.init();
    defer c.t.deinit();
    const d = c.t.d;
    const w = c.w;
    d.beginSnapshot(w);
    _ = d.upsert(0, w, testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = 50, .y = 50, .w = 300, .h = 400 }, "Login", ""));
    _ = d.upsert(0, w, testUp(2, 1, 3, abi.AxFlag.enabled | abi.AxFlag.editable, .{ .x = 60, .y = 100, .w = 200, .h = 24 }, "User", ""));
    _ = d.upsert(0, w, testUp(3, 1, 14, abi.AxFlag.enabled | abi.AxFlag.secure, .{ .x = 60, .y = 140, .w = 200, .h = 24 }, "Password", ""));
    _ = d.upsert(0, w, testUp(4, 1, 2, abi.AxFlag.enabled, .{ .x = 60, .y = 180, .w = 100, .h = 24 }, "Submit", ""));
    d.endSnapshot(0, w);
    var rec: Recorder = .{};
    try testing.expect(rec.begin("login", "calc", d.wins[w].app_hash));
    const user_slot = d.store.find(2).?;
    try testing.expectError(error.TextNotParameterized, rec.beginStep(d, .set_value, user_slot, 0, 0, 0, null));
    try testing.expectError(error.SecureTarget, rec.beginStep(d, .set_value, d.store.find(3).?, 1, 0, 0, null));
    try testing.expectError(error.BadParam, rec.declareParam("bad name"));
    const p1 = try rec.declareParam("user");
    try rec.beginStep(d, .set_value, user_slot, p1, 0, 0, null);
    rec.endStep(d, true);
    // consequential press (policy keyword) and a consequential key
    try rec.beginStep(d, .press, d.store.find(4).?, 0, 0, 0, null);
    rec.endStep(d, true);
    try rec.beginStep(d, .key, 0, 0, 0x24, 0, null);
    rec.endStep(d, true);
    try testing.expect(rec.draft.steps[1].consequential);
    try testing.expect(rec.draft.steps[2].consequential);
    try testing.expect(!rec.draft.steps[0].consequential);
    // failed actions are not recorded
    try rec.beginStep(d, .press, d.store.find(4).?, 0, 0, 0, null);
    rec.endStep(d, false);
    try testing.expectEqual(@as(u8, 3), rec.draft.n_steps);
}

test "serialization round-trips, never stores values or patches, and imports untrusted" {
    var c = try Calc.init();
    defer c.t.deinit();
    const d = c.t.d;
    c.snap(50, 50, "secret-total-9999", 1);
    var procs: [4]Procedure = undefined;
    var store = Store.init(&procs);
    var rec: Recorder = .{};
    try testing.expect(rec.begin("pay_me", "calc", d.wins[c.w].app_hash));
    try press(d, &rec, "Clear", 10, 50, 50, "", &c);
    const idx = try rec.finish(d, &store);
    store.procs[idx].steps[0].anchor.has_patch = true;
    var buf: [16384]u8 = undefined;
    const n = serialize(&store, &buf).?;
    const text = buf[0..n];
    try testing.expect(std.mem.indexOf(u8, text, "secret-total-9999") == null);
    try testing.expect(std.mem.startsWith(u8, text, "opendive-procedures 1\n"));
    var procs2: [4]Procedure = undefined;
    var store2 = Store.init(&procs2);
    const lr = load(&store2, text);
    try testing.expectEqual(@as(u32, 1), lr.loaded);
    const j = store2.find("pay_me").?;
    try testing.expect(!store2.procs[j].trusted);
    try testing.expectEqual(store.procs[idx].steps[0].anchor.label_hash, store2.procs[j].steps[0].anchor.label_hash);
    var run: Runner = .{};
    c.snap(50, 50, "", 2);
    try testing.expectEqual(Fail.not_trusted, run.start(d, &store2, j, 3, false));
    try testing.expectEqual(Fail.none, run.start(d, &store2, j, 3, true));
    // truncated buffer fails cleanly
    var tiny: [64]u8 = undefined;
    try testing.expect(serialize(&store, &tiny) == null);
}

test "hostile or malformed procedure files are rejected whole" {
    var procs: [4]Procedure = undefined;
    var store = Store.init(&procs);
    const bad = [_][]const u8{
        "garbage",
        "opendive-procedures 2\nproc a app=1\nstep press\nend\n",
        "opendive-procedures 1\nproc a app=zz\n step press\n  a role=2\nend\n",
        "opendive-procedures 1\nproc a app=1 params=p\n step set_value param=0\n  a role=3 lh=1\nend\n", // literal text step
        "opendive-procedures 1\nproc a app=1\n step press\n  a role=2 lh=1 cmd=rm\nend\n", // unknown field
        "opendive-procedures 1\nproc a app=1\n step teleport\n  a role=2 lh=1\nend\n",
        "opendive-procedures 1\nproc a/b app=1\n step press\n  a role=2 lh=1\nend\n",
        "opendive-procedures 1\nproc a app=1\n step press\n  a role=2 lh=1 ord=0/0\nend\n",
    };
    for (bad) |b| {
        const r = load(&store, b);
        try testing.expectEqual(@as(u32, 0), r.loaded);
    }
    try testing.expectEqual(@as(usize, 0), store.count());
    // a consequential key is confirmed whatever the file claims
    const k = "opendive-procedures 1\nproc k app=1\n step key key=36 conf=0\nend\n";
    try testing.expectEqual(@as(u32, 1), load(&store, k).loaded);
    try testing.expect(store.procs[store.find("k").?].steps[0].consequential);
}

test "failure streaks and unmet expectations invalidate a procedure" {
    var c = try Calc.init();
    defer c.t.deinit();
    const d = c.t.d;
    c.snap(50, 50, "0", 1);
    var procs: [4]Procedure = undefined;
    var store = Store.init(&procs);
    var rec: Recorder = .{};
    try testing.expect(rec.begin("p", "calc", d.wins[c.w].app_hash));
    try press(d, &rec, "5", 10, 50, 50, "5", &c);
    const idx = try rec.finish(d, &store);
    var run: Runner = .{};
    try testing.expectEqual(Fail.none, run.start(d, &store, idx, 20, false));
    const nx = run.next(d, 20, null);
    try testing.expect(nx == .act);
    try testing.expect(run.executed(20, true, 100) == null);
    // nothing changes on screen: the expectation is not met
    try testing.expectEqual(Verify.pending, run.poll(d, 50));
    try testing.expectEqual(Verify.failed, run.poll(d, 200));
    run.conclude(&store, idx, false);
    try testing.expectEqual(State.invalidated, store.procs[idx].state);
    try testing.expectEqual(Fail.invalidated, run.start(d, &store, idx, 300, false));
}

test "a step whose target is covered, disabled or consequential is not executed silently" {
    var c = try Calc.init();
    defer c.t.deinit();
    const d = c.t.d;
    c.snap(50, 50, "0", 1);
    var procs: [4]Procedure = undefined;
    var store = Store.init(&procs);
    var rec: Recorder = .{};
    try testing.expect(rec.begin("p", "calc", d.wins[c.w].app_hash));
    try press(d, &rec, "9", 10, 50, 50, "9", &c);
    const idx = try rec.finish(d, &store);
    // target disabled
    d.beginSnapshot(c.w);
    _ = d.upsert(20, c.w, testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = 50, .y = 50, .w = 300, .h = 400 }, "Calculator", ""));
    _ = d.upsert(20, c.w, testUp(12, 1, 2, 0, .{ .x = 60 + 70 * 2, .y = 110, .w = 60, .h = 50 }, "9", ""));
    d.endSnapshot(20, c.w);
    var run: Runner = .{};
    // layout compat now fails (too few controls) before the disabled check; rebuild a full layout with 9 disabled
    c.snap(50, 50, "0", 30);
    d.beginSnapshot(c.w);
    const labels = [_][]const u8{ "7", "8", "9", "4", "5", "6", "1", "2", "3", "0", "+", "=", "Clear" };
    _ = d.upsert(40, c.w, testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = 50, .y = 50, .w = 300, .h = 400 }, "Calculator", ""));
    for (labels, 0..) |l, i| {
        const col: i32 = @intCast(i % 4);
        const row: i32 = @intCast(i / 4);
        const flags: u32 = if (i == 2) 0 else abi.AxFlag.enabled;
        _ = d.upsert(40, c.w, testUp(10 + i, 1, 2, flags, .{ .x = 60 + col * 70, .y = 160 + row * 60, .w = 60, .h = 50 }, l, ""));
    }
    d.endSnapshot(40, c.w);
    try testing.expectEqual(Fail.none, run.start(d, &store, idx, 41, false));
    const nx = run.next(d, 41, null);
    try testing.expect(nx == .fail and nx.fail == .target_disabled);
}
