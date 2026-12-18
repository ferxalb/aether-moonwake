//! Unit tests for the sans-I/O authoritative task lifecycle state machine (`task_lifecycle.zig`).
const std = @import("std");
const tl = @import("task_lifecycle.zig");

test "task_lifecycle: single terminal outcome, escalation, stale op and cross-task confirm rejection" {
    var tr: tl.Tracker = .{};
    // 1. Begin local task and escalate to composite without completing parent.
    const b1 = tr.beginTask(0, .local, 1, 100, "open calc");
    try std.testing.expectEqual(@as(u64, 1), b1.task_id);
    try std.testing.expect(b1.superseded == null);
    try std.testing.expect(tr.capabilities().can_stop);
    try std.testing.expect(!tr.capabilities().can_pause); // local is not pausable
    const op1 = tr.allocOp();
    try std.testing.expect(tr.matchesOp(b1.task_id, op1, 1));
    try std.testing.expect(!tr.matchesOp(b1.task_id, op1, 2)); // stale gen rejected

    try std.testing.expect(tr.escalate(b1.task_id, 1, "asking model"));
    try std.testing.expectEqual(tl.TaskKind.composite, tr.kind);
    try std.testing.expect(tr.capabilities().can_pause);
    try std.testing.expect(!tr.matchesOp(b1.task_id, op1, 1)); // old local op invalidated

    // 2. Confirm correlation: cross-task and duplicate approvals rejected.
    const cid1 = tr.beginConfirm(.safety, 0, 1, "allow?").?;
    try std.testing.expect(tr.capabilities().needs_confirm);
    try std.testing.expect(tr.capabilities().can_stop);
    try std.testing.expect(!tr.capabilities().is_working); // no spinner while awaiting confirm
    try std.testing.expect(!tr.resolveConfirm(999, cid1, 0, .safety, 1)); // wrong task
    try std.testing.expect(!tr.resolveConfirm(b1.task_id, cid1 + 1, 0, .safety, 1)); // wrong confirm_id
    try std.testing.expect(tr.resolveConfirm(b1.task_id, cid1, 0, .safety, 1));
    try std.testing.expect(!tr.resolveConfirm(b1.task_id, cid1, 0, .safety, 1)); // duplicate rejected

    // 3. Pause & resume keep stop available and suppress spinner while paused.
    try std.testing.expect(tr.pause(.user, "Paused."));
    try std.testing.expect(tr.capabilities().can_stop);
    try std.testing.expect(tr.capabilities().can_resume);
    try std.testing.expect(!tr.capabilities().is_working);
    try std.testing.expect(tr.resumeTask(2, "Resumed."));
    try std.testing.expect(tr.capabilities().is_working);

    // 4. Exactly one terminal outcome per task.
    const f1 = tr.finish(b1.task_id, .done, 200, "Done.").?;
    try std.testing.expectEqual(tl.TerminalOutcome.done, f1.outcome);
    try std.testing.expect(tr.finish(b1.task_id, .failed, 201, "dup") == null);
    try std.testing.expect(!tr.capabilities().is_working);
    try std.testing.expect(!tr.capabilities().can_stop);
    try std.testing.expect(tr.capabilities().is_terminal);

    // 5. Supersession emits superseded info for prior active task.
    const b2 = tr.beginTask(0, .model, 3, 300, "task 2");
    const b3 = tr.beginTask(0, .model, 4, 310, "task 3");
    try std.testing.expect(b3.superseded != null);
    try std.testing.expectEqual(b2.task_id, b3.superseded.?.task_id);
    try std.testing.expect(tr.revision > b3.superseded.?.revision);
}

test "task_lifecycle: generation zero is a real generation, never a wildcard" {
    var tr: tl.Tracker = .{};
    const b = tr.beginTask(7, .local, 0, 10, "type hi");
    const op = tr.allocOp();
    try std.testing.expect(tr.matchesOp(b.task_id, op, 0));
    try std.testing.expect(!tr.matchesOp(b.task_id, op, 1)); // a bump away from 0 is stale
    try std.testing.expect(!tr.matchesOp(0, op, 0)); // missing task identity is rejected
    try std.testing.expect(!tr.matchesOp(b.task_id, 0, 0)); // missing op identity is rejected
    try std.testing.expect(tr.matchesTask(b.task_id, 0));
    try std.testing.expect(!tr.matchesTask(0, 0));
    try std.testing.expect(!tr.matchesTask(b.task_id, 3));
    try std.testing.expect(tr.beginConfirm(.action, 5, 1, "x") == null); // stale gen cannot open a prompt
    const cid = tr.beginConfirm(.action, 5, 0, "x").?;
    try std.testing.expect(!tr.resolveConfirm(0, cid, 5, .action, 0)); // legacy zero task id is not a wildcard
    try std.testing.expect(!tr.resolveConfirm(b.task_id, 0, 5, .action, 0)); // zero confirm id is not a wildcard
    try std.testing.expect(!tr.resolveConfirm(b.task_id, cid, 5, .action, 9));
    try std.testing.expect(tr.resolveConfirm(b.task_id, cid, 5, .action, 0));
    try std.testing.expect(tr.finish(0, .done, 20, "x") == null); // finish needs the exact task
    try std.testing.expect(tr.finish(b.task_id, .done, 20, "x") != null);
}

test "task_lifecycle: retiring a rejected action keeps newer and safety prompts" {
    var tr: tl.Tracker = .{};
    const b = tr.beginTask(3, .model, 4, 10, "send");
    _ = tr.beginConfirm(.action, 11, 4, "send?").?;
    try std.testing.expect(!tr.retireConfirm(12)); // a different (older) action does not clear the prompt
    try std.testing.expect(tr.capabilities().needs_confirm);
    try std.testing.expect(tr.retireConfirm(11));
    try std.testing.expect(!tr.capabilities().needs_confirm);
    try std.testing.expectEqual(tl.TaskPhase.working, tr.phase);
    const scid = tr.beginConfirm(.safety, 0, 4, "allow?").?;
    try std.testing.expect(!tr.retireConfirm(0)); // safety prompts are never retired by an action rejection
    try std.testing.expect(tr.resolveConfirm(b.task_id, scid, 0, .safety, 4));
    const r = tr.reserveConfirmId();
    try std.testing.expect(r > scid);
    try std.testing.expect(!tr.capabilities().needs_confirm); // reserving changes no state
}
