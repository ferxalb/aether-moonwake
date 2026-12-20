//! Confirmation state transitions for `task_lifecycle.Tracker`.
const tl = @import("task_lifecycle.zig");

const Tracker = tl.Tracker;
const ConfirmKind = tl.ConfirmKind;

pub fn beginConfirm(t: *Tracker, kind: ConfirmKind, action_id: u64, gen: u32, text: []const u8) ?u64 {
    if (!t.isActive() or t.phase == .paused or t.phase == .stopping or t.phase == .awaiting_confirm) return null;
    if (kind == .none or (kind == .action and action_id == 0) or gen != t.gen) return null;
    const cid = t.reserveConfirmId();
    t.phase = .awaiting_confirm;
    t.confirm_id = cid;
    t.confirm_kind = kind;
    t.confirm_action_id = action_id;
    t.confirm_proposal_id = 0;
    t.confirm_gen = t.gen;
    t.setConfirmText(text);
    t.revision += 1;
    return cid;
}

/// Opens a provider safety confirmation bound to one live `proposal_id` (keeps `confirm_action_id = 0` for ABI).
pub fn beginSafetyConfirm(t: *Tracker, proposal_id: u64, gen: u32, text: []const u8) ?u64 {
    if (proposal_id == 0) return null;
    const cid = beginConfirm(t, .safety, 0, gen, text) orelse return null;
    t.confirm_proposal_id = proposal_id;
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

/// Retires a pending safety confirmation whose proposal was discarded or invalidated.
/// Only the matching safety confirmation is cleared; a newer, unrelated or action prompt is kept.
pub fn retireSafetyConfirm(t: *Tracker, proposal_id: u64) bool {
    if (!t.isActive() or t.phase != .awaiting_confirm) return false;
    if (t.confirm_kind != .safety or proposal_id == 0 or t.confirm_proposal_id != proposal_id) return false;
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

/// Validates a provider safety confirmation answer against task, confirmation, proposal and generation identities.
pub fn resolveSafetyConfirm(t: *Tracker, task_id: u64, confirm_id: u64, proposal_id: u64, gen: u32) bool {
    if (proposal_id == 0 or t.confirm_proposal_id != proposal_id) return false;
    return resolveConfirm(t, task_id, confirm_id, 0, .safety, gen);
}
