//! Deterministic, bounded local recovery for procedure replay (sans-I/O).
//!
//! Recovery re-observes and re-resolves; it never asks a model and never sleeps by itself. Every wait is an absolute
//! monotonic deadline the host sleeps toward in short, cancellable slices. Three budgets are kept apart:
//!   * resolution faults (anchor missing, ambiguous, target disabled): refresh, then resolve again;
//!   * observation faults (the accessibility refresh itself failed): refresh again, never act;
//!   * action repeats: only when the action is known not to have executed, or repeating it is safe by nature.
//! A fault never extends a budget: exhaustion is the answer, and a step that may already have run is never repeated
//! unless `repeatSafe` says so.
const std = @import("std");
const hub = @import("procedure.zig");

pub const Budget = struct {
    resolve_attempts: u8 = 4,
    resolve_window_ns: u64 = 1_500 * std.time.ns_per_ms,
    obs_retries: u8 = 3,
    act_retries: u8 = 2,
    backoff_base_ns: u64 = 10 * std.time.ns_per_ms,
    backoff_cap_ns: u64 = 160 * std.time.ns_per_ms,
};

/// What is known about whether the dispatched action ran.
pub const ExecState = enum(u8) {
    not_dispatched,
    /// The engine declined or rejected it for a transient reason: it did not run.
    confirmed_not_executed,
    /// Dispatched; the acknowledgement was missing or reported no observable effect. It may have run.
    maybe_executed,
    executed,
};

/// Actions whose repetition cannot change the outcome (the result is a state, not a delta).
pub fn repeatSafe(kind: hub.StepKind) bool {
    return switch (kind) {
        .set_value, .focus, .select => true,
        .press, .key, .scroll => false,
    };
}

/// Exponential backoff without jitter: `base << n`, capped. Deterministic for replay and tests.
pub fn backoff(b: Budget, n: u8) u64 {
    const shift: u6 = @intCast(@min(n, 20));
    const v = std.math.shlExact(u64, b.backoff_base_ns, shift) catch return b.backoff_cap_ns;
    return @min(v, b.backoff_cap_ns);
}

pub const Tracker = struct {
    budget: Budget = .{},
    resolve_n: u8 = 0,
    resolve_t0: u64 = 0,
    obs_n: u8 = 0,
    act_n: u8 = 0,
    poll_n: u8 = 0,

    /// A new step starts with full budgets.
    pub fn beginStep(t: *Tracker) void {
        t.resolve_n = 0;
        t.resolve_t0 = 0;
        t.obs_n = 0;
        t.act_n = 0;
        t.poll_n = 0;
    }

    /// A resolution fault: the monotonic time to wait until before observing again, or null when exhausted.
    pub fn resolveFault(t: *Tracker, now: u64) ?u64 {
        if (t.resolve_n == 0) t.resolve_t0 = now;
        if (t.resolve_n >= t.budget.resolve_attempts or now -| t.resolve_t0 >= t.budget.resolve_window_ns) return null;
        const wait = backoff(t.budget, t.resolve_n);
        t.resolve_n += 1;
        const until = now + wait;
        return @min(until, t.resolve_t0 + t.budget.resolve_window_ns);
    }

    /// An observation fault (the refresh failed). Null when exhausted.
    pub fn observationFault(t: *Tracker, now: u64) ?u64 {
        if (t.obs_n >= t.budget.obs_retries) return null;
        const wait = backoff(t.budget, t.obs_n);
        t.obs_n += 1;
        return now + wait;
    }

    /// Delay before the next verification poll (bounded exponential, replaces a fixed sleep).
    pub fn pollDelay(t: *Tracker) u64 {
        const d = backoff(t.budget, t.poll_n);
        t.poll_n +|= 1;
        return d;
    }

    /// May the same action be dispatched again? Consequential actions are repeated only after a confirmed non-run
    /// (a new confirmation is then asked); a maybe-executed action only when repetition is safe.
    pub fn mayRepeat(t: *Tracker, kind: hub.StepKind, consequential: bool, exec: ExecState) bool {
        if (t.act_n >= t.budget.act_retries) return false;
        return switch (exec) {
            .confirmed_not_executed => true,
            .maybe_executed => !consequential and repeatSafe(kind),
            .not_dispatched, .executed => false,
        };
    }

    pub fn noteRepeat(t: *Tracker) void {
        t.act_n += 1;
        t.poll_n = 0;
    }
};

test "backoff is deterministic and capped" {
    const b: Budget = .{};
    try std.testing.expectEqual(b.backoff_base_ns, backoff(b, 0));
    try std.testing.expectEqual(b.backoff_base_ns * 2, backoff(b, 1));
    try std.testing.expectEqual(b.backoff_cap_ns, backoff(b, 40));
}

test "resolution budget is bounded by attempts and by a monotonic window" {
    var t: Tracker = .{};
    var now: u64 = 1_000;
    var n: u8 = 0;
    while (t.resolveFault(now)) |until| : (n += 1) now = until;
    try std.testing.expectEqual(t.budget.resolve_attempts, n);
    var w: Tracker = .{};
    try std.testing.expect(w.resolveFault(5) != null);
    try std.testing.expect(w.resolveFault(5 + w.budget.resolve_window_ns) == null);
}

test "an action that may have run repeats only when repetition is safe" {
    var t: Tracker = .{};
    try std.testing.expect(!t.mayRepeat(.press, false, .maybe_executed));
    try std.testing.expect(!t.mayRepeat(.key, false, .maybe_executed));
    try std.testing.expect(!t.mayRepeat(.set_value, true, .maybe_executed));
    try std.testing.expect(t.mayRepeat(.set_value, false, .maybe_executed));
    try std.testing.expect(t.mayRepeat(.press, false, .confirmed_not_executed));
    try std.testing.expect(!t.mayRepeat(.set_value, false, .executed));
    t.noteRepeat();
    t.noteRepeat();
    try std.testing.expect(!t.mayRepeat(.press, false, .confirmed_not_executed));
}
