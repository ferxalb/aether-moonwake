//! Authoritative, platform-independent task lifecycle state machine (sans-I/O, zero heap allocations).
//!
//! Owns correlated task identities, child operation IDs, confirmation IDs, cancellation generations,
//! monotonic state revisions, capability derivation, and the single-terminal-outcome invariant.
//! Mutated exclusively on the single decision thread; published as value Snapshots to readers.
const std = @import("std");
const cm = @import("confirm_meta.zig");

pub const summary_cap = 256;
pub const confirm_text_cap = 512;

pub const TaskKind = enum(u32) {
    none = 0,
    local = 1,
    procedure = 2,
    model = 3,
    composite = 4,
};

pub const TaskPhase = enum(u32) {
    idle = 0,
    starting = 1,
    working = 2,
    awaiting_confirm = 3,
    paused = 4,
    stopping = 5,
    completed = 6,
    unverified = 7,
    failed = 8,
    stopped = 9,
};

pub const TerminalOutcome = enum(u32) {
    none = 0,
    done = 1,
    failed = 2,
    stopped = 3,
    unverified = 4,

    pub fn toLegacyOutcome(o: TerminalOutcome) u64 {
        return switch (o) {
            .none => 0,
            .done => 1,
            .failed, .unverified => 2,
            .stopped => 3,
        };
    }
};

pub const PauseReason = enum(u32) {
    none = 0,
    user = 1,
    takeover = 2,
    conflict = 3,
};

pub const ConfirmKind = enum(u32) {
    none = 0,
    action = 1,
    safety = 2,
};

pub const Capabilities = packed struct(u32) {
    can_stop: bool = false,
    can_pause: bool = false,
    can_resume: bool = false,
    needs_confirm: bool = false,
    is_active: bool = false,
    is_working: bool = false,
    is_terminal: bool = false,
    _pad: u25 = 0,
};

pub const AdmitStatus = enum(u32) {
    accepted = 0,
    rejected_empty = 1,
    rejected_queue_full = 2,
    rejected_not_running = 3,
    rejected_invalid_state = 4,
    rejected_stale = 5,
    rejected_busy = 6,
};

pub const AdmitResult = struct {
    status: AdmitStatus = .accepted,
    task_id: u64 = 0,
    gen: u32 = 0,
    revision: u64 = 0,
};

pub const Snapshot = struct {
    task_id: u64 = 0,
    revision: u64 = 0,
    gen: u32 = 0,
    kind: TaskKind = .none,
    phase: TaskPhase = .idle,
    outcome: TerminalOutcome = .none,
    pause_reason: PauseReason = .none,
    caps: Capabilities = .{},
    confirm_id: u64 = 0,
    confirm_kind: ConfirmKind = .none,
    confirm_action_id: u64 = 0,
    started_ns: u64 = 0,
    finished_ns: u64 = 0,
    voice_active: bool = false,
    summary: [summary_cap]u8 = @splat(0),
    summary_len: u16 = 0,
    confirm_text: [confirm_text_cap]u8 = @splat(0),
    confirm_text_len: u16 = 0,
    /// What the pending action does, when the engine described it; `.none` keeps the generic wording.
    confirm_meta: cm.Meta = .{},

    pub fn summarySlice(s: *const Snapshot) []const u8 {
        return s.summary[0..s.summary_len];
    }

    pub fn confirmTextSlice(s: *const Snapshot) []const u8 {
        return s.confirm_text[0..s.confirm_text_len];
    }
};

pub const Superseded = struct {
    task_id: u64,
    gen: u32,
    revision: u64,
};

pub const BeginResult = struct {
    task_id: u64,
    revision: u64,
    superseded: ?Superseded = null,
};

pub const FinishResult = struct {
    task_id: u64,
    gen: u32,
    revision: u64,
    outcome: TerminalOutcome,
};

pub fn deriveCapabilities(phase: TaskPhase, kind: TaskKind) Capabilities {
    const is_active = switch (phase) {
        .starting, .working, .awaiting_confirm, .paused, .stopping => true,
        else => false,
    };
    const is_working = phase == .starting or phase == .working;
    const is_terminal = switch (phase) {
        .completed, .unverified, .failed, .stopped => true,
        else => false,
    };
    const pausable_kind = kind == .model or kind == .composite;
    return .{
        .can_stop = is_active,
        .can_pause = (phase == .working or phase == .awaiting_confirm) and pausable_kind,
        .can_resume = phase == .paused,
        .needs_confirm = phase == .awaiting_confirm,
        .is_active = is_active,
        .is_working = is_working,
        .is_terminal = is_terminal,
    };
}

pub const Tracker = struct {
    next_task_id: u64 = 1,
    next_op_id: u64 = 1,
    next_confirm_id: u64 = 1,
    revision: u64 = 0,

    task_id: u64 = 0,
    kind: TaskKind = .none,
    phase: TaskPhase = .idle,
    gen: u32 = 0,
    outcome: TerminalOutcome = .none,
    pause_reason: PauseReason = .none,
    terminal_emitted: bool = true,

    active_op_id: u64 = 0,
    confirm_id: u64 = 0,
    confirm_kind: ConfirmKind = .none,
    confirm_action_id: u64 = 0,
    confirm_gen: u32 = 0,

    started_ns: u64 = 0,
    finished_ns: u64 = 0,
    summary: [summary_cap]u8 = @splat(0),
    summary_len: u16 = 0,
    confirm_text: [confirm_text_cap]u8 = @splat(0),
    confirm_text_len: u16 = 0,
    confirm_meta: cm.Meta = .{},

    pub fn isActive(t: *const Tracker) bool {
        return !t.terminal_emitted and deriveCapabilities(t.phase, t.kind).is_active;
    }

    pub fn capabilities(t: *const Tracker) Capabilities {
        return deriveCapabilities(t.phase, t.kind);
    }

    /// Starts a new task with a fresh task_id (or uses a caller-reserved `reserved_task_id` if non-zero).
    /// If a prior task is still active, marks it superseded and returns its details so the caller emits
    /// its single `.stopped` terminal outcome before proceeding.
    pub fn beginTask(t: *Tracker, reserved_task_id: u64, kind: TaskKind, gen: u32, now: u64, summary: []const u8) BeginResult {
        var sup: ?Superseded = null;
        if (t.isActive()) {
            const old_id = t.task_id;
            const old_gen = t.gen;
            t.terminal_emitted = true;
            t.outcome = .stopped;
            t.phase = .stopped;
            t.finished_ns = now;
            t.clearPending();
            t.revision += 1;
            sup = .{ .task_id = old_id, .gen = old_gen, .revision = t.revision };
        }
        const tid = if (reserved_task_id != 0) blk: {
            if (reserved_task_id >= t.next_task_id) t.next_task_id = reserved_task_id +| 1;
            break :blk reserved_task_id;
        } else blk: {
            const id = t.next_task_id;
            t.next_task_id +|= 1;
            break :blk id;
        };
        t.task_id = tid;
        t.kind = kind;
        t.phase = .working;
        t.gen = gen;
        t.outcome = .none;
        t.pause_reason = .none;
        t.terminal_emitted = false;
        t.clearPending();
        t.started_ns = now;
        t.finished_ns = 0;
        t.setSummary(summary);
        t.revision += 1;
        return .{ .task_id = tid, .revision = t.revision, .superseded = sup };
    }

    /// Escalates an active local task into a composite/model task without completing the parent task.
    pub fn escalate(t: *Tracker, task_id: u64, gen: u32, summary: []const u8) bool {
        if (!t.isActive() or t.task_id != task_id or t.kind != .local or t.phase != .working) return false;
        t.kind = .composite;
        t.phase = .working;
        t.gen = gen;
        t.pause_reason = .none;
        t.clearPending();
        t.setSummary(summary);
        t.revision += 1;
        return true;
    }

    pub fn allocOp(t: *Tracker) u64 {
        const id = t.next_op_id;
        t.next_op_id += 1;
        t.active_op_id = id;
        return id;
    }

    pub fn nextOpId(t: *Tracker) u64 {
        const id = t.next_op_id;
        t.next_op_id += 1;
        return id;
    }

    /// Exact correlation: every identity must match. Task id 0 is never a valid task, and generation 0 is a real
    /// engine generation, so no field acts as a wildcard.
    pub fn matchesOp(t: *const Tracker, task_id: u64, op_id: u64, gen: u32) bool {
        if (!t.isActive()) return false;
        if (t.phase == .paused or t.phase == .stopping) return false;
        return task_id == t.task_id and op_id == t.active_op_id and op_id != 0 and gen == t.gen;
    }

    /// Exact correlation of a task-scoped result (no wildcards; generation 0 is valid).
    pub fn matchesTask(t: *const Tracker, task_id: u64, gen: u32) bool {
        if (!t.isActive()) return false;
        return task_id == t.task_id and gen == t.gen;
    }

    pub fn setStatus(t: *Tracker, summary: []const u8) void {
        if (!t.isActive()) return;
        t.setSummary(summary);
        t.revision += 1;
    }

    pub fn beginConfirm(t: *Tracker, kind: ConfirmKind, action_id: u64, gen: u32, text: []const u8) ?u64 {
        if (!t.isActive() or t.phase == .paused or t.phase == .stopping or t.phase == .awaiting_confirm) return null;
        if (kind == .none or (kind == .action and action_id == 0) or gen != t.gen) return null;
        const cid = t.reserveConfirmId();
        t.phase = .awaiting_confirm;
        t.confirm_id = cid;
        t.confirm_kind = kind;
        t.confirm_action_id = action_id;
        t.confirm_gen = t.gen;
        t.setConfirmText(text);
        t.revision += 1;
        return cid;
    }

    /// Reserves a confirmation id without changing task state (standalone desk confirmations share the id space).
    pub fn reserveConfirmId(t: *Tracker) u64 {
        const cid = t.next_confirm_id;
        t.next_confirm_id += 1;
        return cid;
    }

    /// Retires a pending action confirmation whose action the engine rejected (expired, cancelled or replaced).
    /// Only the matching action confirmation is cleared; a newer confirmation or a safety prompt is kept.
    pub fn retireConfirm(t: *Tracker, action_id: u64) bool {
        if (!t.isActive() or t.phase != .awaiting_confirm) return false;
        if (t.confirm_kind != .action or t.confirm_action_id != action_id) return false;
        t.phase = .working;
        t.clearConfirm();
        t.revision += 1;
        return true;
    }

    /// Validates a confirmation answer before any mutation or engine dispatch.
    /// Rejects stale, duplicate, wrong-kind, wrong-task, or wrong-generation answers.
    pub fn resolveConfirm(t: *Tracker, task_id: u64, confirm_id: u64, action_id: u64, kind: ConfirmKind, gen: u32) bool {
        if (!t.isActive() or t.phase != .awaiting_confirm) return false;
        if (t.confirm_kind != kind) return false;
        if (task_id != t.task_id or confirm_id != t.confirm_id or confirm_id == 0) return false;
        if (kind == .action and action_id != t.confirm_action_id) return false;
        if (gen != t.confirm_gen) return false;
        if (t.gen != t.confirm_gen) return false;
        t.phase = .working;
        t.clearConfirm();
        t.revision += 1;
        return true;
    }

    pub fn pause(t: *Tracker, reason: PauseReason, summary: []const u8) bool {
        if (!t.isActive()) return false;
        if (!t.capabilities().can_pause) return false;
        t.phase = .paused;
        t.pause_reason = reason;
        t.clearPending();
        t.setSummary(summary);
        t.revision += 1;
        return true;
    }

    pub fn resumeTask(t: *Tracker, new_gen: u32, summary: []const u8) bool {
        if (!t.isActive() or t.phase != .paused) return false;
        t.gen = new_gen;
        t.phase = .working;
        t.pause_reason = .none;
        t.clearPending();
        t.setSummary(summary);
        t.revision += 1;
        return true;
    }

    pub fn noteCorrection(t: *Tracker, new_gen: u32, summary: []const u8) bool {
        if (!t.isActive() or t.phase == .stopping) return false;
        t.gen = new_gen;
        if (t.phase != .paused) t.phase = .working;
        t.clearPending();
        t.setSummary(summary);
        t.revision += 1;
        return true;
    }

    /// Transitions the active task to its single terminal outcome. Returns null if already terminal
    /// or if `task_id` does not match the active task exactly.
    pub fn finish(t: *Tracker, task_id: u64, outcome: TerminalOutcome, now: u64, summary: []const u8) ?FinishResult {
        if (t.terminal_emitted or t.task_id == 0) return null;
        if (task_id != t.task_id) return null;
        if (outcome == .none) return null;
        t.terminal_emitted = true;
        t.outcome = outcome;
        t.phase = switch (outcome) {
            .done => .completed,
            .unverified => .unverified,
            .failed => .failed,
            .stopped => .stopped,
            .none => .idle,
        };
        t.pause_reason = .none;
        t.finished_ns = now;
        t.clearPending();
        t.setSummary(summary);
        t.revision += 1;
        return .{
            .task_id = t.task_id,
            .gen = t.gen,
            .revision = t.revision,
            .outcome = outcome,
        };
    }

    pub fn snapshot(t: *const Tracker, voice_active: bool) Snapshot {
        return .{
            .task_id = t.task_id,
            .revision = t.revision,
            .gen = t.gen,
            .kind = t.kind,
            .phase = t.phase,
            .outcome = t.outcome,
            .pause_reason = t.pause_reason,
            .caps = t.capabilities(),
            .confirm_id = t.confirm_id,
            .confirm_kind = t.confirm_kind,
            .confirm_action_id = t.confirm_action_id,
            .started_ns = t.started_ns,
            .finished_ns = t.finished_ns,
            .voice_active = voice_active,
            .summary = t.summary,
            .summary_len = t.summary_len,
            .confirm_text = t.confirm_text,
            .confirm_text_len = t.confirm_text_len,
            .confirm_meta = t.confirm_meta,
        };
    }

    fn clearPending(t: *Tracker) void {
        t.active_op_id = 0;
        t.clearConfirm();
    }

    fn clearConfirm(t: *Tracker) void {
        t.confirm_id = 0;
        t.confirm_kind = .none;
        t.confirm_action_id = 0;
        t.confirm_gen = 0;
        t.confirm_text_len = 0;
        t.confirm_meta = .{};
    }

    fn utf8Len(s: []const u8, cap: usize) usize {
        if (s.len <= cap) return s.len;
        var n = cap;
        while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1;
        return n;
    }

    fn setSummary(t: *Tracker, s: []const u8) void {
        const n = utf8Len(s, summary_cap);
        if (n > 0) @memcpy(t.summary[0..n], s[0..n]);
        t.summary_len = @intCast(n);
    }

    fn setConfirmText(t: *Tracker, s: []const u8) void {
        const n = utf8Len(s, confirm_text_cap);
        if (n > 0) @memcpy(t.confirm_text[0..n], s[0..n]);
        t.confirm_text_len = @intCast(n);
    }
};
