//! Deterministic confirmation and delivery tests on a runtime without a decision thread (see lifecycle_race_test).
const std = @import("std");
const moonwake = @import("moonwake");
const rtm = @import("runtime.zig");
const rpc = @import("rpc.zig");
const race = @import("lifecycle_race_test.zig");

const Runtime = rtm.Runtime;
const Event = rtm.Event;
const tl = moonwake.task_lifecycle;

const drainCtrl = race.drainCtrl;

/// Starts a tracked local task that stays active (waiting for its accessibility snapshot).
fn beginTask(rt: *Runtime, text: []const u8) !u64 {
    const a = rt.submitWithResult(text, .local);
    try std.testing.expectEqual(tl.AdmitStatus.accepted, a.status);
    drainCtrl(rt);
    try std.testing.expect(rt.tracker.isActive() and rt.tracker.task_id == a.task_id);
    return a.task_id;
}

/// Makes the runtime look like a standalone desk step that reached its confirmation (no tracked task).
fn deskStepAwaiting(rt: *Runtime, action_id: u64) void {
    rt.local = .{ .active = true, .desk_internal = true, .action_id = action_id, .gen = moonwake.moonwake_current_gen(rt.engine) };
}

fn countStatus(rt: *Runtime, text: []const u8) usize {
    var n: usize = 0;
    var ev: Event = undefined;
    while (rt.nextEvent(0, &ev)) {
        if (ev.kind == .status and std.mem.eql(u8, ev.textSlice(), text)) n += 1;
    }
    return n;
}

const Kinds = struct { status: usize = 0, warning: usize = 0 };

fn countKinds(rt: *Runtime, status: []const u8, warning: []const u8) Kinds {
    var k: Kinds = .{};
    var ev: Event = undefined;
    while (rt.nextEvent(0, &ev)) {
        if (ev.kind == .status and std.mem.eql(u8, ev.textSlice(), status)) k.status += 1;
        if (ev.kind == .warning and std.mem.eql(u8, ev.textSlice(), warning)) k.warning += 1;
    }
    return k;
}

test "confirm: an approval admitted for task A never approves task B's prompt" {
    const rt = try race.manual(null, .ui);
    defer rt.destroy();
    _ = try beginTask(rt, "click Alpha");
    rt.askConfirm(.action, 7, "Send the message?");
    try std.testing.expectEqual(tl.TaskPhase.awaiting_confirm, rt.tracker.phase);
    const r = rt.confirmWithResult(0, 0, 7, true); // legacy zeros resolve to A's exact identity at admission
    try std.testing.expectEqual(tl.AdmitStatus.accepted, r.status);
    const approval = rt.inbox.tryPop().?;
    try std.testing.expect(approval.task_id != 0 and approval.confirm_id != 0);

    rt.stop(); // A is stopped and B asks the same action id before the approval is handled
    drainCtrl(rt);
    const b = try beginTask(rt, "click Beta");
    rt.askConfirm(.action, 7, "Send the message?");
    const cid_b = rt.tracker.confirm_id;
    rt.handle(&approval);
    try std.testing.expectEqual(tl.TaskPhase.awaiting_confirm, rt.tracker.phase);
    try std.testing.expectEqual(b, rt.tracker.task_id);
    try std.testing.expectEqual(cid_b, rt.tracker.confirm_id);
    try std.testing.expectEqual(@as(usize, 0), countStatus(rt, "Confirmed."));
}

test "confirm: a delayed approval after Stop is dropped by the generation check" {
    const rt = try race.manual(null, .ui);
    defer rt.destroy();
    _ = try beginTask(rt, "click Alpha");
    rt.askConfirm(.action, 9, "Delete the file?");
    _ = rt.confirmWithResult(0, 0, 9, true);
    const approval = rt.inbox.tryPop().?;
    _ = moonwake.moonwake_cancel(rt.engine); // the Stop's bump lands first
    rt.handle(&approval);
    try std.testing.expectEqual(@as(usize, 0), countStatus(rt, "Confirmed."));
}

test "confirm: a standalone desk step's confirmation is admitted and answered exactly once" {
    const rt = try race.manual(null, .ui);
    defer rt.destroy();
    deskStepAwaiting(rt, 11);
    rt.askConfirm(.action, 11, "Press Delete?");
    const dc = rt.deskConfirmSnapshot();
    try std.testing.expect(dc.confirm_id != 0 and dc.action_id == 11);
    // Wrong action or a task id is stale; the right action is accepted with the exact identity.
    try std.testing.expectEqual(tl.AdmitStatus.rejected_stale, rt.confirmWithResult(0, 0, 12, true).status);
    try std.testing.expectEqual(tl.AdmitStatus.rejected_stale, rt.confirmWithResult(5, 0, 11, true).status);
    try std.testing.expectEqual(tl.AdmitStatus.accepted, rt.confirmWithResult(0, 0, 11, true).status);
    const m = rt.inbox.tryPop().?;
    try std.testing.expectEqual(dc.confirm_id, m.confirm_id);
    rt.handle(&m);
    try std.testing.expectEqual(@as(u64, 0), rt.deskConfirmSnapshot().confirm_id);
    rt.handle(&m); // duplicate delivery
    // Answered exactly once; the engine holds no such pending action here, so the approval is not reported as done.
    const t = countKinds(rt, "Confirmed.", "That confirmation no longer applies; nothing was approved.");
    try std.testing.expectEqual(@as(usize, 0), t.status);
    try std.testing.expectEqual(@as(usize, 1), t.warning);
    try std.testing.expectEqual(tl.AdmitStatus.rejected_invalid_state, rt.confirmWithResult(0, 0, 11, true).status);
}

test "confirm: Stop clears a standalone desk confirmation" {
    const rt = try race.manual(null, .ui);
    defer rt.destroy();
    deskStepAwaiting(rt, 13);
    rt.askConfirm(.action, 13, "Press Delete?");
    const dc = rt.deskConfirmSnapshot();
    rt.stop();
    drainCtrl(rt);
    try std.testing.expectEqual(@as(u64, 0), rt.deskConfirmSnapshot().confirm_id);
    // An answer to the expired prompt cannot reach the engine.
    rt.handle(&.{ .kind = .confirm, .a = 13, .confirm_id = dc.confirm_id, .gen = dc.gen, .flag = true });
    try std.testing.expectEqual(@as(usize, 0), countStatus(rt, "Confirmed."));
}

test "confirm: automatic denial never waits on the decision thread's own saturated inbox" {
    const rt = try race.manual(null, .deny);
    defer rt.destroy();
    _ = try beginTask(rt, "click Alpha");
    var filled: usize = 0;
    while (rt.inbox.pushControl(.{ .kind = .resume_task })) filled += 1;
    try std.testing.expect(filled > 0);
    rt.askConfirm(.action, 21, "Send the message?");
    try std.testing.expect(rt.tracker.phase != .awaiting_confirm); // resolved synchronously
    try std.testing.expectEqual(@as(usize, 1), countStatus(rt, "Declined."));
}

const NoProgress = struct {
    pub fn onEvent(_: *NoProgress, _: *const Event) void {}
};

test "delivery: a terminal outcome whose event overflowed is recovered from the snapshot" {
    const rt = try race.manual(null, .ui);
    defer rt.destroy();
    const a = rt.submitWithResult("help", .local);
    race.step(rt); // finishes; its events are queued
    var i: usize = 0;
    while (i < 600) : (i += 1) rt.emit(.status, 0, "noise"); // the 256-entry ring drops the terminal events
    var buf: [4096]u8 = undefined;
    var w = moonwake.json.Writer.init(&buf);
    var p: NoProgress = .{};
    try std.testing.expect(rpc.waitFinished(rt, 3, &w, &p, a.task_id));
}

test "destroy joins every worker and releases every allocation" {
    // The leak-checking test allocator fails this test if anything `create` allocated outlives `destroy`.
    const rt = try Runtime.create(std.testing.allocator, .{
        .simulate = true,
        .manual_decision = true,
        .confirm = .dialog,
        .takeover = false,
        .api_key = null,
        .responses_ws_url = "ws://127.0.0.1:9/v1/responses",
        .responses_http_url = "http://127.0.0.1:9/v1/responses",
    });
    _ = rt.submitWithResult("help", .local);
    race.step(rt);
    rt.destroy();
}

test "confirm: concurrent answers to one prompt are applied exactly once" {
    const rt = try race.manual(null, .ui);
    defer rt.destroy();
    _ = try beginTask(rt, "click Alpha");
    rt.askConfirm(.action, 7, "Send the message?");
    _ = countStatus(rt, ""); // discard the events so far
    const Answer = struct {
        fn run(r: *Runtime, approve: bool) void {
            _ = r.confirmWithResult(0, 0, 7, approve);
        }
    };
    var threads: [8]std.Thread = undefined;
    for (&threads, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, Answer.run, .{ rt, i % 2 == 0 });
    for (&threads) |*t| t.join();
    drainCtrl(rt);
    var answered: usize = 0;
    var ev: Event = undefined;
    while (rt.nextEvent(0, &ev)) {
        const t = ev.textSlice();
        // Approved (and applied, or no longer applicable since action 7 is not queued) or declined: one each time.
        if (ev.kind == .status and (std.mem.eql(u8, t, "Confirmed.") or std.mem.eql(u8, t, "Declined."))) answered += 1;
        if (ev.kind == .warning and std.mem.startsWith(u8, t, "That confirmation no longer applies")) answered += 1;
    }
    // Approvals and denials raced; the prompt is resolved once, by exactly one of them.
    try std.testing.expect(rt.tracker.phase != .awaiting_confirm);
    try std.testing.expectEqual(@as(usize, 1), answered);
}
