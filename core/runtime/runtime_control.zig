//! Thread-safe runtime control admission, priority control posting, and coherent lifecycle snapshots.
const std = @import("std");
const moonwake = @import("moonwake");
const sync = @import("sync.zig");
const runtime = @import("runtime.zig");
const jobs = @import("runtime_jobs.zig");

const tl = moonwake.task_lifecycle;
const Runtime = runtime.Runtime;
const SubmitMode = runtime.SubmitMode;
const Msg = runtime.Msg;
const EventKind = runtime.EventKind;

pub fn snapshot(rt: *Runtime) tl.Snapshot {
    rt.snap_mu.lock();
    var s = rt.snap;
    rt.snap_mu.unlock();
    s.voice_active = rt.voice_active.load(.acquire);
    return s;
}

pub fn publishSnapshot(rt: *Runtime) void {
    const s = rt.tracker.snapshot(rt.voice_active.load(.acquire));
    rt.snap_mu.lock();
    rt.snap = s;
    rt.snap_mu.unlock();
}

pub fn setVoiceActive(rt: *Runtime, active: bool) void {
    rt.voice_active.store(active, .release);
}

pub fn busy(rt: *Runtime) bool {
    return rt.snapshot().caps.is_active;
}

pub fn postControl(rt: *Runtime, m: Msg) bool {
    var tries: u32 = 0;
    while (!rt.inbox.pushControl(m)) : (tries += 1) {
        if (tries > 200 or !rt.running.load(.acquire)) return false;
        sync.sleepNs(std.time.ns_per_ms);
    }
    return true;
}

pub const PinnedAdmit = struct { admit: tl.AdmitResult, pinned: bool = false };

pub fn submitWithResult(rt: *Runtime, text: []const u8, mode: SubmitMode) tl.AdmitResult {
    return submitWithResultOpt(rt, text, mode, false).admit;
}

/// Reserves, pins in the result journal BEFORE enqueueing (closing the submit->pin race), and enqueues.
/// Callers must call `unpinResult(res.admit.task_id)` iff `res.pinned` is true.
pub fn submitWithResultPinned(rt: *Runtime, text: []const u8, mode: SubmitMode) PinnedAdmit {
    return submitWithResultOpt(rt, text, mode, true);
}

fn submitWithResultOpt(rt: *Runtime, text: []const u8, mode: SubmitMode, want_pin: bool) PinnedAdmit {
    if (!rt.running.load(.acquire)) return .{ .admit = .{ .status = .rejected_not_running } };
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return .{ .admit = .{ .status = .rejected_empty } };
    // Admission linearization point: the id is reserved and registered as pending in one step. A full pending set
    // is explicit backpressure; a failed enqueue withdraws the registration so nothing is left dangling.
    const tid = rt.admit();
    if (tid == 0) return .{ .admit = .{ .status = .rejected_queue_full } };
    const pinned = if (want_pin) rt.pinResult(tid) else false;
    var m: Msg = .{ .kind = .submit, .a = @backingInt(mode), .task_id = tid };
    m.setText(trimmed);
    if (!rt.postControl(m)) {
        if (pinned) rt.unpinResult(tid);
        rt.settlePending(tid);
        return .{ .admit = .{ .status = .rejected_queue_full } };
    }
    const s = rt.snapshot();
    return .{
        .admit = .{
            .status = .accepted,
            .task_id = tid,
            .gen = moonwake.moonwake_current_gen(rt.engine),
            .revision = s.revision,
        },
        .pinned = pinned,
    };
}

pub fn stopWithResult(rt: *Runtime) tl.AdmitResult {
    if (!rt.running.load(.acquire)) return .{ .status = .rejected_not_running };
    const req = rt.requestStopUpto(null);
    const s = rt.snapshot();
    _ = rt.inbox.pushControl(.{ .kind = .stop, .a = req.epoch, .gen = req.gen });
    return .{ .status = .accepted, .task_id = s.task_id, .gen = req.gen, .revision = s.revision };
}

/// Pause is validated and applied atomically on the decision thread (target check, generation bump, agent pause), so
/// a Pause aimed at a finished task can never bump or pause its replacement.
pub fn pauseWithResult(rt: *Runtime) tl.AdmitResult {
    if (!rt.running.load(.acquire)) return .{ .status = .rejected_not_running };
    const s = rt.snapshot();
    if (!s.caps.can_pause) {
        return .{ .status = .rejected_invalid_state, .task_id = s.task_id, .gen = s.gen, .revision = s.revision };
    }
    if (!rt.postControl(.{ .kind = .pause, .task_id = s.task_id, .b = s.revision })) {
        return .{ .status = .rejected_queue_full, .task_id = s.task_id, .gen = s.gen, .revision = s.revision };
    }
    return .{ .status = .accepted, .task_id = s.task_id, .gen = s.gen, .revision = s.revision };
}

pub fn resumeWithResult(rt: *Runtime) tl.AdmitResult {
    if (!rt.running.load(.acquire)) return .{ .status = .rejected_not_running };
    const s = rt.snapshot();
    if (!s.caps.can_resume) {
        return .{ .status = .rejected_invalid_state, .task_id = s.task_id, .gen = s.gen, .revision = s.revision };
    }
    if (!rt.postControl(.{ .kind = .resume_task, .task_id = s.task_id })) {
        return .{ .status = .rejected_queue_full, .task_id = s.task_id, .gen = s.gen, .revision = s.revision };
    }
    return .{ .status = .accepted, .task_id = s.task_id, .gen = s.gen, .revision = s.revision };
}

pub fn deskConfirmSnapshot(rt: *Runtime) jobs.DeskConfirm {
    rt.snap_mu.lock();
    defer rt.snap_mu.unlock();
    return rt.desk_confirm;
}

/// Decision thread: publishes (or clears, with confirm_id 0) the standalone desk-step confirmation.
pub fn setDeskConfirm(rt: *Runtime, dc: jobs.DeskConfirm) void {
    rt.snap_mu.lock();
    rt.desk_confirm = dc;
    rt.snap_mu.unlock();
}

/// Confirms a pending action. A zero `task_id`/`confirm_id` (legacy callers) is resolved here, at admission, to the
/// exact pending confirmation published at that moment; the decision thread only ever sees exact identities.
pub fn confirmWithResult(rt: *Runtime, task_id: u64, confirm_id: u64, action_id: u64, approved: bool) tl.AdmitResult {
    if (!rt.running.load(.acquire)) return .{ .status = .rejected_not_running };
    const s = rt.snapshot();
    // An approval must name its action: action ids are unique for the runtime's lifetime, so a stale approval can
    // only ever match its own prompt. An unidentified approval is never bound to whatever prompt is current.
    if (action_id == 0) return .{ .status = .rejected_stale, .task_id = s.task_id, .gen = s.gen, .revision = s.revision };
    if (!s.caps.needs_confirm or s.confirm_kind != .action) {
        // A standalone desk step (no tracked task) awaiting confirmation.
        const dc = rt.deskConfirmSnapshot();
        if (dc.confirm_id == 0) return .{ .status = .rejected_invalid_state, .task_id = s.task_id, .gen = s.gen, .revision = s.revision };
        if (task_id != 0 or (confirm_id != 0 and confirm_id != dc.confirm_id) or action_id != dc.action_id) {
            return .{ .status = .rejected_stale, .task_id = s.task_id, .gen = dc.gen, .revision = s.revision };
        }
        if (!rt.postControl(.{ .kind = .confirm, .a = action_id, .confirm_id = dc.confirm_id, .gen = dc.gen, .flag = approved })) {
            return .{ .status = .rejected_queue_full, .gen = dc.gen, .revision = s.revision };
        }
        return .{ .status = .accepted, .gen = dc.gen, .revision = s.revision };
    }
    if ((task_id != 0 and task_id != s.task_id) or (confirm_id != 0 and confirm_id != s.confirm_id) or action_id != s.confirm_action_id) {
        return .{ .status = .rejected_stale, .task_id = s.task_id, .gen = s.gen, .revision = s.revision };
    }
    if (!rt.postControl(.{
        .kind = .confirm,
        .a = action_id,
        .task_id = s.task_id,
        .confirm_id = s.confirm_id,
        .gen = s.gen,
        .flag = approved,
    })) {
        return .{ .status = .rejected_queue_full, .task_id = s.task_id, .gen = s.gen, .revision = s.revision };
    }
    return .{ .status = .accepted, .task_id = s.task_id, .gen = s.gen, .revision = s.revision };
}

pub fn safetyAnswerWithResult(rt: *Runtime, task_id: u64, confirm_id: u64, approved: bool) tl.AdmitResult {
    if (!rt.running.load(.acquire)) return .{ .status = .rejected_not_running };
    const s = rt.snapshot();
    if (!s.caps.needs_confirm or s.confirm_kind != .safety) {
        return .{ .status = .rejected_invalid_state, .task_id = s.task_id, .gen = s.gen, .revision = s.revision };
    }
    // A safety check has no action id: an approval must carry the confirmation id it answers, so a stale approval
    // can never authorize a newer prompt. An unidentified denial is still honored (it grants nothing).
    if (approved and confirm_id == 0) return .{ .status = .rejected_stale, .task_id = s.task_id, .gen = s.gen, .revision = s.revision };
    if ((task_id != 0 and task_id != s.task_id) or (confirm_id != 0 and confirm_id != s.confirm_id)) {
        return .{ .status = .rejected_stale, .task_id = s.task_id, .gen = s.gen, .revision = s.revision };
    }
    if (!rt.postControl(.{
        .kind = .safety_answer,
        .task_id = s.task_id,
        .confirm_id = s.confirm_id,
        .gen = s.gen,
        .flag = approved,
    })) {
        return .{ .status = .rejected_queue_full, .task_id = s.task_id, .gen = s.gen, .revision = s.revision };
    }
    return .{ .status = .accepted, .task_id = s.task_id, .gen = s.gen, .revision = s.revision };
}

/// Decision thread: finishes the tracked task with a single guaranteed terminal `.finished` event. The terminal
/// state is published before the event, so a consumer that lost the event to ring overflow still recovers the
/// outcome from the snapshot.
pub fn finishTracked(rt: *Runtime, task_id: u64, outcome: tl.TerminalOutcome, text: []const u8) bool {
    const now = sync.now();
    const res = rt.tracker.finish(task_id, outcome, now, text) orelse return false;
    rt.releaseOwner(task_id);
    rt.publishSnapshot();
    rt.emitCorrelated(.finished, outcome.toLegacyOutcome(), res.task_id, 0, res.revision, res.gen, @backingInt(outcome), text);
    return true;
}
/// Decision thread: emits a superseded `.finished(.stopped)` event for a displaced active task.
pub fn emitSuperseded(rt: *Runtime, sup: tl.Superseded) void {
    rt.emitCorrelated(.finished, tl.TerminalOutcome.stopped.toLegacyOutcome(), sup.task_id, 0, sup.revision, sup.gen, @backingInt(tl.TerminalOutcome.stopped), "Superseded.");
}

pub fn emitCorrelated(rt: *Runtime, kind: EventKind, id: u64, task_id: u64, op_id: u64, revision: u64, gen: u32, outcome: u32, text: []const u8) void {
    const now = sync.now();
    rt.ev_mutex.lock();
    defer rt.ev_mutex.unlock();
    if (rt.ev_len == rt.events.len) {
        rt.ev_head = (rt.ev_head + 1) % rt.events.len;
        rt.ev_len -= 1;
        rt.ev_dropped += 1;
    }
    const e = &rt.events[(rt.ev_head + rt.ev_len) % rt.events.len];
    e.kind = kind;
    e.id = id;
    e.t_ns = now;
    e.task_id = task_id;
    e.op_id = op_id;
    e.revision = revision;
    e.gen = gen;
    e.outcome = outcome;
    const kept = @import("runtime_results.zig").utf8Prefix(text, e.text.len);
    if (kept.len > 0) @memcpy(e.text[0..kept.len], kept);
    e.len = @intCast(kept.len);
    rt.ev_len += 1;
    // Results a waiter needs are also retained apart from the ring (bounded; see runtime_results.zig).
    switch (kind) {
        .finished => rt.results.put(now, task_id, .finished, 0, id, outcome, text),
        .local_result => rt.results.put(now, task_id, .local_result, 0, id, outcome, text),
        .admitted => rt.results.put(now, id, .admitted, task_id, 0, 0, text),
        else => {},
    }
    rt.ev_cond.broadcast();
}

/// Thread-safe. A waiter pins `id` so its outcome survives journal overflow until it unpins. False when all pins
/// are taken: the waiter then relies on its own deadline.
pub fn pinResult(rt: *Runtime, id: u64) bool {
    rt.ev_mutex.lock();
    defer rt.ev_mutex.unlock();
    return rt.results.pin(id);
}

pub fn unpinResult(rt: *Runtime, id: u64) void {
    rt.ev_mutex.lock();
    defer rt.ev_mutex.unlock();
    rt.results.unpin(id);
}

/// Thread-safe. How the request or task `id` ended (or which task it joined), if still retained.
pub fn resultOf(rt: *Runtime, id: u64) ?@import("runtime_results.zig").Record {
    rt.ev_mutex.lock();
    defer rt.ev_mutex.unlock();
    return rt.results.get(sync.now(), id);
}

pub fn nextEvent(rt: *Runtime, deadline_ns: u64, out: *runtime.Event) bool {
    rt.ev_mutex.lock();
    defer rt.ev_mutex.unlock();
    while (rt.ev_len == 0) {
        if (!rt.running.load(.acquire)) return false;
        if (deadline_ns == std.math.maxInt(u64)) rt.ev_cond.wait(&rt.ev_mutex) else {
            if (sync.now() >= deadline_ns) return false;
            rt.ev_cond.waitUntil(&rt.ev_mutex, deadline_ns);
        }
    }
    out.* = rt.events[rt.ev_head];
    rt.ev_head = (rt.ev_head + 1) % rt.events.len;
    rt.ev_len -= 1;
    return true;
}

pub fn screenshot(rt: *Runtime, out: []u8) ?[]const u8 {
    rt.cap_mutex.lock();
    defer rt.cap_mutex.unlock();
    if (!rt.running.load(.acquire)) return null;
    const want = rt.cap_shot_req +% 1;
    rt.cap_shot_req = want;
    rt.cap_cond.broadcast();
    const deadline = sync.now() +| 2 * std.time.ns_per_s;
    while (@as(i32, @bitCast(rt.cap_shot_done -% want)) < 0 and rt.running.load(.acquire) and sync.now() < deadline) {
        rt.cap_cond.waitUntil(&rt.cap_mutex, deadline);
    }
    if (@as(i32, @bitCast(rt.cap_shot_done -% want)) < 0 or rt.shot_jpeg_len == 0) return null;
    const n = @min(rt.shot_jpeg_len, out.len);
    @memcpy(out[0..n], rt.shot_jpeg[0..n]);
    return out[0..n];
}

/// Data-lane post with bounded backpressure. Returns whether the message was queued; on failure any provider
/// scratch buffer it carried is returned to the pool here, so a failed enqueue can never leak pool capacity.
pub fn tryPost(rt: *Runtime, m: Msg) bool {
    var tries: u32 = 0;
    while (!rt.inbox.push(m)) : (tries += 1) {
        if (tries > 200 or !rt.running.load(.acquire)) {
            if (m.scratch) |s| rt.releaseScratch(s);
            return false;
        }
        sync.sleepNs(std.time.ns_per_ms);
    }
    return true;
}

pub fn post(rt: *Runtime, m: Msg) void {
    _ = tryPost(rt, m);
}

/// Decision thread only: stamps the event with the live (possibly not yet published) tracker identity.
pub fn emit(rt: *Runtime, kind: EventKind, id: u64, text: []const u8) void {
    rt.emitCorrelated(kind, id, rt.tracker.task_id, 0, rt.tracker.revision, rt.tracker.gen, 0, text);
}

/// Any other thread (voice, link, tools): stamps the event from the published snapshot, never the live tracker.
pub fn emitAsync(rt: *Runtime, kind: EventKind, id: u64, text: []const u8) void {
    const s = rt.snapshot();
    rt.emitCorrelated(kind, id, s.task_id, 0, s.revision, s.gen, 0, text);
}

pub fn emitWarning(rt: *Runtime, text: []const u8) void {
    rt.emitAsync(.warning, 0, text);
}

pub fn emitPartial(rt: *Runtime, text: []const u8) void {
    rt.emitAsync(.transcript_partial, 0, text);
}

pub fn emitf(rt: *Runtime, kind: EventKind, id: u64, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    w.print(fmt, args) catch {};
    rt.emit(kind, id, w.buffered());
}

pub fn feedOne(rt: *Runtime, ev: moonwake.abi.Event) void {
    var acc: u32 = 0;
    _ = rt.engine.feed(sync.now(), &.{ev}, &acc);
}

/// Decision thread: feeds one event and returns whether the engine applied it.
pub fn feedStatus(rt: *Runtime, ev: moonwake.abi.Event) moonwake.abi.Status {
    var acc: u32 = 0;
    return rt.engine.feed(sync.now(), &.{ev}, &acc);
}

pub fn statsSnapshot(rt: *Runtime) runtime.Stats {
    rt.stats_mutex.lock();
    defer rt.stats_mutex.unlock();
    return rt.stats;
}

pub fn engineStats(rt: *Runtime) moonwake.abi.Stats {
    return rt.engine.statsSnapshot();
}

pub fn bumpStats(rt: *Runtime, comptime field: []const u8, v: u64) void {
    rt.stats_mutex.lock();
    @field(rt.stats, field) += v;
    rt.stats_mutex.unlock();
}

pub fn setStat(rt: *Runtime, comptime field: []const u8, v: anytype) void {
    rt.stats_mutex.lock();
    @field(rt.stats, field) = v;
    rt.stats_mutex.unlock();
}

pub fn transcript(rt: *Runtime, text: []const u8) void {
    const tid = rt.admit();
    if (tid == 0) return;
    var m: Msg = .{ .kind = .transcript, .task_id = tid };
    m.setText(text);
    if (!rt.postControl(m)) rt.settlePending(tid);
}
