//! Cancellation ownership: which work a human interruption or a Stop request may cancel.
//!
//! One mutex (`lin_mu`) guards the sequencer (`moonwake.sequencer.Seq`): task-id reservation, the Stop epoch and
//! watermark, the published owner, and the set of accepted-but-unhandled admissions. Every operation that must be
//! ordered against another (admission vs Stop, activation vs Stop, input takeover vs replacement, paused-Escape vs
//! replacement) is one method of that sequencer, called inside one critical section that also reads or bumps the
//! engine's lock-free cancellation generation. The critical section is a handful of instructions and never blocks
//! on I/O, so an emergency interruption still halts input within one frame, and `moonwake_cancel` itself stays a
//! lock-free atomic increment that a signal handler may call without this mutex.
//!
//! * Owner token. Work that can be interrupted (a tracked task, or a standalone desk step) publishes its identity
//!   and reads the generation it runs under in one step (`activate`/`publishOwner`). The input tap bumps the
//!   generation and captures the owner in one step (`tapCancel`). Stale input for task A can never cancel task B.
//! * Stop admission. A request reserved before a Stop is covered: it settles as stopped and never starts.
//!   Coverage is decided at activation, in the same step that reads the generation, so a covered request can never
//!   launch work after Stop returned, and an uncovered one is cancelled by any later Stop through its generation.
//! * Function operations. Each outstanding function call carries its own token, independent of the provider
//!   request id (which Pause advances). Its completion is accepted exactly once while the token is live; Stop,
//!   task replacement and a live correction revoke every token.
const std = @import("std");
const moonwake = @import("moonwake");
const sync = @import("sync.zig");
const runtime = @import("runtime.zig");

const tl = moonwake.task_lifecycle;
const seqr = moonwake.sequencer;
const Runtime = runtime.Runtime;

pub const max_fn = moonwake.agent.max_fn;
pub const Owner = seqr.Owner;

/// Decision-thread-only operation tokens (the sequencer state lives in `Runtime.seq`, guarded by `lin_mu`).
pub const State = struct {
    fn_next: u64 = 1,
    fn_ops: [max_fn]u64 = @splat(0),
};

pub const TapCancel = struct { gen: u32, task_id: u64, desk_req: u64 };

/// The engine's cancellation generation as seen by the sequencer.
const EngineGen = struct {
    e: *moonwake.engine.Engine,
    pub fn bump(g: EngineGen) u32 {
        return moonwake.moonwake_cancel(g.e);
    }
    pub fn read(g: EngineGen) u32 {
        return moonwake.moonwake_current_gen(g.e);
    }
};

fn gen(rt: *Runtime) EngineGen {
    return .{ .e = rt.engine };
}

/// Any thread: admission linearization point. Reserves a request id and registers it as pending in one step.
/// Returns 0 when the id space or the pending set is exhausted (explicit backpressure, nothing was reserved).
pub fn admit(rt: *Runtime) u64 {
    rt.lin_mu.lock();
    defer rt.lin_mu.unlock();
    if (rt.seq.pending_len == seqr.pending_cap) return 0;
    const id = rt.seq.reserve();
    if (id == 0) return 0;
    _ = rt.seq.markPending(id);
    return id;
}

/// Reserves an id that is never queued (decision-thread tasks without an admission).
pub fn reserveTaskId(rt: *Runtime) u64 {
    rt.lin_mu.lock();
    defer rt.lin_mu.unlock();
    return rt.seq.reserve();
}

/// An admission that could not be queued, or whose handler finished: it is no longer pending.
pub fn settlePending(rt: *Runtime, id: u64) void {
    rt.lin_mu.lock();
    defer rt.lin_mu.unlock();
    rt.seq.clearPending(id);
}

pub fn admissionPending(rt: *Runtime, id: u64) bool {
    rt.lin_mu.lock();
    defer rt.lin_mu.unlock();
    return rt.seq.isPending(id) and rt.running.load(.acquire);
}

pub fn anyAdmissionPending(rt: *Runtime) bool {
    rt.lin_mu.lock();
    defer rt.lin_mu.unlock();
    return rt.seq.pending_len > 0 and rt.running.load(.acquire);
}

/// Stop linearization point (any thread): generation bump, coverage watermark and epoch in one step.
pub fn requestStopUpto(rt: *Runtime, upto: ?u64) seqr.StopTicket {
    rt.lin_mu.lock();
    defer rt.lin_mu.unlock();
    return rt.seq.stop(gen(rt), upto);
}

/// Owner-bound Stop: null (and no bump) once `task_id` no longer owns the generation.
pub fn stopIfOwner(rt: *Runtime, task_id: u64) ?seqr.StopTicket {
    rt.lin_mu.lock();
    defer rt.lin_mu.unlock();
    return rt.seq.stopIfOwner(gen(rt), task_id);
}

/// Decision thread: the newest Stop not yet applied, or null.
pub fn pendingStop(rt: *Runtime) ?seqr.StopTicket {
    rt.lin_mu.lock();
    defer rt.lin_mu.unlock();
    if (!seqr.Seq.epochAfter(rt.seq.stop_epoch, rt.seen_stop_epoch)) return null;
    return .{ .epoch = rt.seq.stop_epoch, .gen = gen(rt).read(), .watermark = rt.seq.watermark };
}

/// Decision thread: activation step. Null when a Stop covers `reserved_id` (settle it as stopped); otherwise the
/// owner is published and the generation the work runs under is returned.
pub fn activate(rt: *Runtime, reserved_id: u64, task_id: u64, desk_req: u64) ?u32 {
    rt.lin_mu.lock();
    defer rt.lin_mu.unlock();
    return rt.seq.activate(gen(rt), reserved_id, .{ .task_id = task_id, .desk_req = desk_req });
}

/// Decision thread: terminal commit of `task_id`; it no longer owns the generation.
pub fn releaseOwner(rt: *Runtime, task_id: u64) void {
    rt.lin_mu.lock();
    defer rt.lin_mu.unlock();
    rt.seq.release(task_id);
}

/// Decision thread: releases a standalone desk-step owner (task_id == 0).
pub fn releaseDeskOwner(rt: *Runtime, desk_req: u64) void {
    rt.lin_mu.lock();
    defer rt.lin_mu.unlock();
    rt.seq.releaseDesk(desk_req);
}

/// Decision thread: publishes the work about to run and returns the generation it runs under.
pub fn publishOwner(rt: *Runtime, task_id: u64, desk_req: u64) u32 {
    rt.lin_mu.lock();
    defer rt.lin_mu.unlock();
    return rt.seq.publish(gen(rt), .{ .task_id = task_id, .desk_req = desk_req });
}

/// Decision thread: publishes owner only if the engine generation still equals `expected_gen`.
pub fn publishOwnerIfGen(rt: *Runtime, expected_gen: u32, task_id: u64, desk_req: u64) ?u32 {
    rt.lin_mu.lock();
    defer rt.lin_mu.unlock();
    return rt.seq.publishIfGen(gen(rt), expected_gen, .{ .task_id = task_id, .desk_req = desk_req });
}

/// Input tap thread: bumps the generation and returns the owner it interrupted, in one step.
pub fn tapCancel(rt: *Runtime) TapCancel {
    rt.lin_mu.lock();
    defer rt.lin_mu.unlock();
    const t = rt.seq.tapCancel(gen(rt));
    // The takeover marker is part of the same step, so the safety net never sees the bump without it.
    rt.takeover_target_gen.store(@as(u64, t.gen) + 1, .release);
    return .{ .gen = t.gen, .task_id = t.owner.task_id, .desk_req = t.owner.desk_req };
}

/// Decision thread: waits out an in-progress step, so a generation it bumped is seen with its marker.
pub fn syncTap(rt: *Runtime) void {
    rt.lin_mu.lock();
    rt.lin_mu.unlock();
}

/// True when a request with this reserved id was accepted before an applied or pending Stop.
pub fn stopCovers(rt: *Runtime, reserved_task_id: u64) bool {
    rt.lin_mu.lock();
    defer rt.lin_mu.unlock();
    return rt.seq.covers(reserved_task_id);
}

/// Decision thread: settles a request a Stop covered under its reserved id, without starting or touching any task.
pub fn settleCovered(rt: *Runtime, reserved_task_id: u64) void {
    const g = moonwake.moonwake_current_gen(rt.engine);
    rt.emitCorrelated(.finished, tl.TerminalOutcome.stopped.toLegacyOutcome(), reserved_task_id, 0, rt.tracker.revision, g, @backingInt(tl.TerminalOutcome.stopped), "Stopped.");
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
