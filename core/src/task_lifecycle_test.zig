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
