//! Procedure replay with per-step verification.
const std = @import("std");
const abi = @import("abi.zig");
const desk_mod = @import("desk.zig");
const resolve = @import("resolve.zig");
const policy = @import("policy.zig");
const vision = @import("vision.zig");
const Desk = desk_mod.Desk;
const testing = std.testing;
const TestDesk = desk_mod.TestDesk;
const hub_procedure = @import("procedure.zig");

const max_params = hub_procedure.max_params;
const param_value_cap = hub_procedure.param_value_cap;
const max_fail_streak = hub_procedure.max_fail_streak;
const compat_min_pct = hub_procedure.compat_min_pct;
const StepKind = hub_procedure.StepKind;
const Step = hub_procedure.Step;
const Procedure = hub_procedure.Procedure;
const Store = hub_procedure.Store;
const compatibility = hub_procedure.compatibility;
const appPresent = hub_procedure.appPresent;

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

    pub fn fail(r: *Runner, f: Fail) Next {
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

    pub fn expectMet(r: *Runner, d: *Desk, st: *const Step) bool {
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

