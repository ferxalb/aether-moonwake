//! Cancellation ownership: which work a human interruption or a Stop request may cancel.
//!
//! * Owner token. Work that can be interrupted (a tracked task, or a standalone desk step) publishes its identity
//!   and reads the generation it runs under in one critical section (`publishOwner`). The input tap captures the
//!   owner and bumps the generation in the same critical section (`tapCancel`). The two are therefore ordered: a
//!   bump either precedes the new work's generation read (the new work is unaffected and the event names the old
//!   owner) or follows its publication (the event names the new work, which it legitimately cancels). Stale input
//!   for task A can never cancel task B. The section is a handful of instructions and never blocks on I/O, so an
//!   emergency interruption still halts input within one frame.
//! * Stop admission. A request whose reserved id is below the stop watermark was accepted before a Stop, so it is
//!   settled as stopped instead of starting, whenever the decision thread gets to it.
//! * Function operations. Each outstanding function call carries its own token, independent of the provider
//!   request id (which Pause advances). Its completion is accepted exactly once while the token is live; Stop and
//!   task replacement revoke every token.
const std = @import("std");
const moonwake = @import("moonwake");
const sync = @import("sync.zig");
const runtime = @import("runtime.zig");

const tl = moonwake.task_lifecycle;
const Runtime = runtime.Runtime;

pub const max_fn = moonwake.agent.max_fn;

pub const State = struct {
    mu: sync.Mutex = .{},
    task_id: u64 = 0, // guarded by mu
    desk_req: u64 = 0, // guarded by mu
    // Decision thread only.
    fn_next: u64 = 1,
    fn_ops: [max_fn]u64 = @splat(0),
};

pub const TapCancel = struct { gen: u32, task_id: u64, desk_req: u64 };

/// Decision thread: publishes the work about to run and returns the generation it runs under.
pub fn publishOwner(rt: *Runtime, task_id: u64, desk_req: u64) u32 {
    rt.own.mu.lock();
    defer rt.own.mu.unlock();
    rt.own.task_id = task_id;
    rt.own.desk_req = desk_req;
    return moonwake.moonwake_current_gen(rt.engine);
}

/// Input tap thread: bumps the generation and returns the owner it interrupted, atomically with publication.
pub fn tapCancel(rt: *Runtime) TapCancel {
    rt.own.mu.lock();
    defer rt.own.mu.unlock();
    const gen = moonwake.moonwake_cancel(rt.engine);
    // The takeover marker is part of the same step, so the safety net never sees the bump without it.
    rt.takeover_target_gen.store(@as(u64, gen) + 1, .release);
    return .{ .gen = gen, .task_id = rt.own.task_id, .desk_req = rt.own.desk_req };
}

/// Decision thread: waits out an in-progress `tapCancel`, so a generation it bumped is seen with its marker.
pub fn syncTap(rt: *Runtime) void {
    rt.own.mu.lock();
    rt.own.mu.unlock();
}

/// True when a request with this reserved id was accepted before an applied or pending Stop.
pub fn stopCovers(rt: *const Runtime, reserved_task_id: u64) bool {
    return reserved_task_id != 0 and reserved_task_id < rt.stop_watermark.load(.acquire);
}

/// Decision thread: settles a request a Stop covered under its reserved id, without starting or touching any task.
pub fn settleCovered(rt: *Runtime, reserved_task_id: u64) void {
    const gen = moonwake.moonwake_current_gen(rt.engine);
    rt.emitCorrelated(.finished, tl.TerminalOutcome.stopped.toLegacyOutcome(), reserved_task_id, 0, rt.tracker.revision, gen, @backingInt(tl.TerminalOutcome.stopped), "Stopped.");
}

/// Decision thread: a fresh token for function call `i` (replacing any older one for that slot).
pub fn beginFnOp(rt: *Runtime, i: u8) u64 {
    if (i >= max_fn) return 0;
    const t = rt.own.fn_next;
    rt.own.fn_next +%= 1;
    if (rt.own.fn_next == 0) rt.own.fn_next = 1;
    rt.own.fn_ops[i] = t;
    return t;
}

/// Decision thread: consumes the token if it is live (exactly-once completion).
pub fn takeFnOp(rt: *Runtime, i: u64, token: u64) bool {
    if (i >= max_fn or token == 0 or rt.own.fn_ops[i] != token) return false;
    rt.own.fn_ops[@intCast(i)] = 0;
    return true;
}

/// Decision thread: revokes every outstanding function operation (Stop, task replacement).
pub fn revokeFnOps(rt: *Runtime) void {
    rt.own.fn_ops = @splat(0);
}
