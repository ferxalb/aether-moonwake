//! Procedure replay with per-step semantic verification and bounded local recovery.
//!
//! A step is `verified` only when `verify.evaluate` observes its recorded expectation on the bound window and control
//! identities after the action; a dispatched action, an acknowledgement or an unrelated redraw is never proof. A step
//! that cannot be verified ends the run `unverified` and the steps after it are not executed. `recovery.zig` supplies
//! the bounded budgets for re-observing, re-resolving and (only when safe) repeating an action.
const std = @import("std");
const abi = @import("abi.zig");
const desk_mod = @import("desk.zig");
const resolve = @import("resolve.zig");
const policy = @import("policy.zig");
const vision = @import("vision.zig");
const verify = @import("verify.zig");
const recovery = @import("recovery.zig");
const Desk = desk_mod.Desk;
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
    observation_failed,
    unexpected_window,
    declined,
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
    /// Identifies this dispatch: an acknowledgement for any other token is ignored.
    token: u32 = 0,
};

/// `wait`: observe again no earlier than this monotonic time (ns), then call `next` again. Nothing was executed.
pub const Next = union(enum) { act: Act, done, fail: Fail, wait: u64 };

/// `retry`: the same step will be dispatched again (call `next`); `unverified`: the run ended without proof.
pub const Verify = enum { pending, ok, failed, unverified, stopped, retry };

/// Engine result for the dispatched action, as the host learned it.
pub const Exec = enum(u8) { done, unverified, not_executed, retryable, declined };

pub const RunOutcome = enum(u8) { running, verified, unverified, failed, stopped };

const base_cap = 16;

pub const Runner = struct {
    proc: Procedure = .{},
    step: u8 = 0,
    active: bool = false,
    awaiting: enum { none, exec, verify } = .none,
    values: [max_params][param_value_cap]u8 = undefined,
    value_len: [max_params]u8 = @splat(0),
    have: [max_params]bool = @splat(false),
    pre: verify.Pre = .{},
    verify_deadline: u64 = 0,
    last_fail: Fail = .none,
    failed_step: u8 = 0,
    allow_untrusted: bool = false,
    /// Evidence behind the last anchor resolution (for diagnostics when a step is refused).
    last_res: resolve.Resolution = .{},
    outcome: RunOutcome = .running,
    unverified_reason: verify.Reason = .none,
    unverified_step: u8 = 0,
    strong_steps: u8 = 0,
    weak_steps: u8 = 0,
    // Identity of the work this run belongs to; a generation change invalidates everything pending.
    task_id: u64 = 0,
    op_id: u64 = 0,
    bound: bool = false,
    bound_gen: u32 = 0,
    cur_gen: u32 = 0,
    token: u32 = 0,
    exec_state: recovery.ExecState = .not_dispatched,
    /// True once any dispatch of the current step may have executed (preserved across later `.retryable` results).
    maybe_ran: bool = false,
    repeat_bound: bool = false,
    repeat_gen: u16 = 0,
    repeat_id: u64 = 0,
    repeat_win_id: u64 = 0,
    rec: recovery.Tracker = .{},
    base_ids: [base_cap]u64 = @splat(0),
    n_base: u8 = 0,
    base_ok: bool = false,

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
        if (!p.used) {
            r.active = false;
            return .unknown_procedure;
        }
        // Avoid zeroing the large `proc` and `values` buffers (`proc` is overwritten here; `values` entries require `have[i]`).
        r.* = .{ .proc = p.*, .values = undefined, .allow_untrusted = allow_untrusted };
        if (p.state == .invalidated or p.fail_streak >= max_fail_streak) return .invalidated;
        if (!p.trusted and !allow_untrusted) return .not_trusted;
        if (!appPresent(d, p.app_hash)) return .app_absent;
        if (compatibility(d, p) < compat_min_pct) return .incompatible_layout;
        r.active = true;
        r.captureBaseline(d);
        return .none;
    }

    /// Bind the run to its task, operation and cancellation generation. Every later boundary compares `setGen`.
    pub fn bind(r: *Runner, task_id: u64, op_id: u64, gen: u32) void {
        r.task_id = task_id;
        r.op_id = op_id;
        r.bound = true;
        r.bound_gen = gen;
        r.cur_gen = gen;
    }

    /// Report the current cancellation generation (host, at every boundary, before calling the runner).
    pub fn setGen(r: *Runner, gen: u32) void {
        r.cur_gen = gen;
    }

    /// Stop, takeover, denial or a generation change: drop all pending work. A stopped run says nothing about the procedure.
    pub fn cancel(r: *Runner) void {
        if (r.outcome == .running) r.outcome = .stopped;
        r.active = false;
        r.awaiting = .none;
        r.maybe_ran = false;
        r.repeat_bound = false;
    }

    fn cancelled(r: *Runner) bool {
        if (r.bound and r.cur_gen != r.bound_gen) r.cancel();
        return r.outcome == .stopped;
    }

    /// Call after every setParam: all declared parameters must be bound.
    pub fn paramsComplete(r: *const Runner) bool {
        for (0..r.proc.n_params) |i| if (!r.have[i]) return false;
        return true;
    }

    pub fn next(r: *Runner, d: *Desk, now: u64, frame: ?vision.Frame) Next {
        if (!r.active or r.cancelled() or r.awaiting != .none) return .{ .fail = .aborted };
        if (r.step >= r.proc.n_steps) {
            r.active = false;
            r.outcome = .verified;
            return .done;
        }
        if (!r.paramsComplete()) return r.fail(.missing_param);
        const st = &r.proc.steps[r.step];
        var act: Act = .{ .kind = st.kind, .key = st.key, .scroll_dy = st.scroll_dy, .force_confirm = st.consequential, .step = r.step };
        var win_slot: u16 = d.focus_win;
        var win_id: u64 = 0;
        var elem_id: u64 = 0;
        var node_gen: u16 = 0;
        var target_res: ?resolve.Resolution = null;
        if (st.kind != .key) {
            const res = resolve.resolveAnchor(d, &st.anchor, now, frame);
            r.last_res = res;
            target_res = res;
            switch (res.status) {
                .missing => return r.recoverResolve(d, now, .anchor_missing),
                .ambiguous => return r.recoverResolve(d, now, .anchor_ambiguous),
                .suspect => return r.fail(.anchor_suspect),
                .exact, .likely => {},
            }
            const e = d.elem(res.slot).?;
            if (e.flags & abi.AxFlag.enabled == 0 or res.evidence & resolve.Evidence.disabled != 0) return r.recoverResolve(d, now, .target_disabled);
            act.slot = res.slot;
            act.ref = res.ref;
            act.win = d.nodes[res.slot].win;
            act.rect = e.frame;
            act.status = res.status;
            win_slot = act.win;
            elem_id = e.id;
            node_gen = d.nodes[res.slot].gen;
            if (d.win(win_slot)) |w| win_id = w.id;
            // Policy re-evaluated on the live label: a cached step can only raise, never lower, the risk.
            if (policy.classifyRisk(e.label[0..e.label_len], abi.ActionKind.click, e.flags & abi.AxFlag.secure != 0) >= 2) act.force_confirm = true;
            if (e.flags & abi.AxFlag.secure != 0) return r.fail(.anchor_suspect);
        } else if (d.win(win_slot)) |w| {
            win_id = w.id;
        }
        // Never repeat a possibly executed step against a replacement control, recreated node or different window.
        if (r.maybe_ran and r.repeat_bound) {
            if (elem_id != r.repeat_id or node_gen != r.repeat_gen or win_id != r.repeat_win_id) {
                _ = r.unverifiedStep(.identity_changed);
                return .{ .fail = .aborted };
            }
        }
        if (st.kind == .set_value) {
            if (st.param == 0 or st.param > r.proc.n_params) return r.fail(.bad_param);
            act.text = r.values[st.param - 1][0..r.value_len[st.param - 1]];
        }
        if (!r.maybe_ran) {
            // Reuse the target resolution when it already matches `exp_anchor` (same query, no vision frame).
            const known_exp: ?resolve.Resolution = if (frame == null and target_res != null and verify.sameAnchor(&st.anchor, &st.exp_anchor)) target_res else null;
            r.pre = verify.captureWithKnown(d, st, win_slot, known_exp);
            r.repeat_bound = st.kind != .key;
            r.repeat_id = elem_id;
            r.repeat_gen = node_gen;
            r.repeat_win_id = win_id;
        }
        r.token +%= 1;
        act.token = r.token;
        r.exec_state = .not_dispatched;
        r.awaiting = .exec;
        return .{ .act = act };
    }

    /// A resolution fault before dispatch: nothing ran, so observe again within the bounded budget, never guess.
    fn recoverResolve(r: *Runner, d: *const Desk, now: u64, f: Fail) Next {
        if (r.unexpectedWindow(d)) return r.fail(.unexpected_window);
        if (r.rec.resolveFault(now)) |until| return .{ .wait = until };
        return r.fail(f);
    }

    /// Refuse or abandon the run. When an earlier dispatch of this step may have run, nothing is proven either way:
    /// the run ends `unverified` and the procedure's counters and trust are left alone. Only `expectation_failed`
    /// (the engine confirmed the action ran and the expectation stayed unmet) is a failure of the procedure then.
    pub fn fail(r: *Runner, f: Fail) Next {
        if (r.outcome == .stopped) return .{ .fail = .aborted };
        if (r.maybe_ran and f != .expectation_failed) {
            _ = r.unverifiedStep(uncertainReason(f));
            r.last_fail = f;
            return .{ .fail = f };
        }
        r.active = false;
        r.awaiting = .none;
        r.outcome = .failed;
        r.last_fail = f;
        r.failed_step = r.step;
        return .{ .fail = f };
    }

    fn uncertainReason(f: Fail) verify.Reason {
        return switch (f) {
            .observation_failed => .observation_unavailable,
            .unexpected_window => .unexpected_window,
            .anchor_missing, .anchor_ambiguous, .anchor_suspect, .target_disabled, .target_occluded, .bad_param, .missing_param => .identity_changed,
            else => .repeat_unsafe,
        };
    }

    fn unverifiedStep(r: *Runner, why: verify.Reason) Verify {
        if (r.outcome == .stopped) return .stopped;
        r.active = false;
        r.awaiting = .none;
        r.outcome = .unverified;
        r.unverified_reason = why;
        r.unverified_step = r.step;
        return .unverified;
    }

    /// The refresh itself failed. Returns the monotonic time to retry at, or null when the budget is spent: the run is
    /// then `unverified` (an action was dispatched) or failed (nothing ran). Never acts on stale observations.
    pub fn observationFailed(r: *Runner, now: u64) ?u64 {
        if (!r.active or r.cancelled()) return null;
        if (r.rec.observationFault(now)) |until| return until;
        if (r.awaiting == .verify) _ = r.unverifiedStep(.observation_unavailable) else _ = r.fail(.observation_failed);
        return null;
    }

    /// Delay (ns) before the next verification poll: bounded exponential backoff, not a fixed sleep.
    pub fn pollDelay(r: *Runner) u64 {
        return r.rec.pollDelay();
    }

    /// The host reports the engine's result for the dispatch identified by `token`. Null: verify (`awaiting == .verify`)
    /// or, after a confirmed non-run within budget, call `next` to resolve and dispatch again.
    pub fn executedResult(r: *Runner, token: u32, now: u64, res: Exec, verify_timeout_ns: u64) ?Fail {
        if (!r.active or r.awaiting != .exec or token != r.token) return .aborted;
        if (r.cancelled()) return .aborted;
        const st = &r.proc.steps[r.step];
        switch (res) {
            .done, .unverified => {
                r.exec_state = if (res == .done) .executed else .maybe_executed;
                if (res == .unverified) r.maybe_ran = true;
                r.awaiting = .verify;
                r.verify_deadline = now + verify_timeout_ns;
                return null;
            },
            .retryable => {
                const exec: recovery.ExecState = if (r.maybe_ran) .maybe_executed else .confirmed_not_executed;
                if (r.rec.mayRepeat(st.kind, st.consequential, exec)) {
                    r.rec.noteRepeat();
                    r.awaiting = .none;
                    return null;
                }
                _ = r.fail(.aborted);
                return .aborted;
            },
            .declined => {
                _ = r.fail(.declined);
                return .declined;
            },
            .not_executed => {
                _ = r.fail(.aborted);
                return .aborted;
            },
        }
    }

    /// Compatibility wrapper: `ok` is `Exec.done`, otherwise the action did not run.
    pub fn executed(r: *Runner, now: u64, ok: bool, verify_timeout_ns: u64) ?Fail {
        return r.executedResult(r.token, now, if (ok) .done else .not_executed, verify_timeout_ns);
    }

    /// Evaluate the recorded expectation of the current step against the refreshed desk.
    pub fn poll(r: *Runner, d: *Desk, now: u64) Verify {
        if (!r.active or r.awaiting != .verify) return .failed;
        if (r.cancelled()) return .stopped;
        const st = &r.proc.steps[r.step];
        const v = verify.evaluate(d, st, &r.pre, r.wantParam(st));
        switch (v) {
            .met => {
                if (st.expect == .window_changed) r.weak_steps +|= 1 else r.strong_steps +|= 1;
                r.awaiting = .none;
                r.maybe_ran = false;
                r.repeat_bound = false;
                r.step += 1;
                r.rec.beginStep();
                r.captureBaseline(d);
                return .ok;
            },
            .no_expectation => return r.unverifiedStep(.no_expectation),
            else => {},
        }
        if (now < r.verify_deadline) return .pending;
        if (v == .not_yet) {
            if (r.exec_state == .executed) {
                if (r.unexpectedWindow(d)) return r.unverifiedStep(.unexpected_window);
                _ = r.fail(.expectation_failed);
                return .failed;
            }
            // The acknowledgement was lost or reported no effect: the action may have run.
            if (r.rec.mayRepeat(st.kind, st.consequential, .maybe_executed)) {
                r.rec.noteRepeat();
                r.awaiting = .none;
                return .retry;
            }
            return r.unverifiedStep(if (r.unexpectedWindow(d)) .unexpected_window else .repeat_unsafe);
        }
        return r.unverifiedStep(verify.reasonOf(v));
    }

    fn wantParam(r: *const Runner, st: *const Step) []const u8 {
        if (st.exp_param == 0 or st.exp_param > r.proc.n_params) return &.{};
        return r.values[st.exp_param - 1][0..r.value_len[st.exp_param - 1]];
    }

    /// Windows of the procedure's application that existed when the last step was verified.
    fn captureBaseline(r: *Runner, d: *const Desk) void {
        r.n_base = 0;
        r.base_ok = r.proc.app_hash != 0;
        if (!r.base_ok) return;
        for (d.wins) |*w| {
            if (!w.live or w.app_hash != r.proc.app_hash) continue;
            if (r.n_base == base_cap) {
                r.base_ok = false; // too many to track: the unexpected-window guard is off, anchor checks still apply
                return;
            }
            r.base_ids[r.n_base] = w.id;
            r.n_base += 1;
        }
    }

    /// A visible window of the application that was not there when the last step verified (a dialog, for example).
    fn unexpectedWindow(r: *const Runner, d: *const Desk) bool {
        if (!r.base_ok) return false;
        for (d.wins) |*w| {
            if (!w.live or w.app_hash != r.proc.app_hash or w.flags & abi.WindowFlag.visible == 0) continue;
            if (std.mem.indexOfScalar(u64, r.base_ids[0..r.n_base], w.id) == null) return true;
        }
        return false;
    }

    /// Record the outcome in the store. `ok` is the host's claim; only a run this runner verified counts as success.
    /// An unverified run is neither a success nor a failure of the procedure, and never promotes trust.
    pub fn conclude(r: *Runner, store: *Store, idx: usize, ok: bool) void {
        const p = &store.procs[idx];
        if (r.outcome == .stopped) return;
        p.uses += 1;
        if (ok and r.outcome == .verified) {
            p.successes += 1;
            p.fail_streak = 0;
            // Only a human-approved run whose every step had strong evidence earns trust.
            if (r.allow_untrusted and r.weak_steps == 0 and r.strong_steps == r.proc.n_steps) p.trusted = true;
        } else if (ok or r.outcome == .unverified or r.interference()) {
            p.unverified +|= 1;
        } else {
            p.failures += 1;
            p.fail_streak +|= 1;
            if (r.last_fail == .expectation_failed or r.last_fail == .anchor_suspect or p.fail_streak >= max_fail_streak) p.state = .invalidated;
        }
    }

    /// Failures caused by the environment or the human, not by the procedure.
    fn interference(r: *const Runner) bool {
        return r.last_fail == .unexpected_window or r.last_fail == .observation_failed or r.last_fail == .declined;
    }
};
