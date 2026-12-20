//! Records passed between the decision thread and the runtime's bounded worker queues.
const std = @import("std");
const moonwake = @import("moonwake");
const mac = @import("platform.zig");

const abi = moonwake.abi;

pub const PendingProp = struct { p: abi.Propose, text: [256]u8 };

pub const AxJob = union(enum) {
    snapshot,
    press: struct { id: u64, action_id: u64, gen: u32 },
    set_value: struct { id: u64, action_id: u64, gen: u32, text: [256]u8, len: u16 },
    quit,
};

pub const AxCopy = struct {
    nodes: []Node,
    n: usize = 0,
    wins: [8]mac.OdlAxWin = @splat(.{}),
    n_wins: usize = 0,
    pid: i32 = 0,
    window_id: u64 = 0,
    app: [64]u8 = undefined,
    app_len: u8 = 0,
    title: [128]u8 = undefined,
    title_len: u8 = 0,
    /// where keyboard focus really is (the PAL reports it apart from the snapshotted target when it can)
    focus_pid: i32 = 0,
    focus_window_id: u64 = 0,
    req_seq: u64 = 0,

    pub const Node = struct { id: u64, parent: u64, role: u32, flags: u32, rect: abi.Rect, label: [64]u8, label_len: u8, value: [96]u8, value_len: u8, win_idx: u8 = 0 };
};

pub const PostJob = struct {
    gen: u32,
    id: u64,
    post: abi.Post,
    text: [256]u8,
    quit: bool = false,
};

pub const AuxJob = struct {
    kind: enum { open_app, desk_proc_run, quit },
    fn_index: u8 = 0,
    local: bool = false,
    from_task: bool = false,
    task_id: u64 = 0,
    op_id: u64 = 0,
    gen: u32 = 0, // engine generation when queued: open_app/proc launches nothing after a bump
    text: [256]u8 = undefined,
    len: u16 = 0,
};

pub const ConfirmJob = struct {
    kind: enum { action, safety, quit },
    id: u64 = 0,
    task_id: u64 = 0,
    confirm_id: u64 = 0,
    proposal_id: u64 = 0,
    gen: u32 = 0,
    text: [512]u8 = undefined,
    len: u16 = 0,
};

pub const LinkJob = struct {
    kind: enum { send, steer, abandon, prewarm, quit },
    req_id: u32 = 0,
    buf: u8 = 0,
    len: usize = 0,
};

pub const LocalCmd = struct {
    active: bool = false,
    from_task: bool = false,
    desk_internal: bool = false,
    task_id: u64 = 0,
    op_id: u64 = 0,
    kind: u32 = 0,
    arg: u32 = 0,
    query: [256]u8 = undefined,
    query_len: u16 = 0,
    waiting_ax: bool = false,
    unverified: bool = false, // set just before finishLocal when the action was dispatched but not confirmed
    transient: bool = false, // the engine rejected the action for a transient reason: it did not run
    declined: bool = false, // the human declined the confirmation
    action_id: u64 = 0,
    candidates: [9]u64 = undefined,
    n_candidates: u8 = 0,
    /// The submitted request, kept so a failed open/focus can be handed to the model (see escalateLocal).
    request: [256]u8 = undefined,
    request_len: u16 = 0, // 0: no handoff (local-only mode, or the request did not fit)
    gen: u32 = 0, // engine generation at start: a stop or takeover since then cancels the handoff
    desk_req: u64 = 0, // desk-step request this command answers (desk_internal only)
};

/// A pending confirmation for a standalone desk step (no tracked task). `confirm_id` 0 means none pending.
pub const DeskConfirm = struct {
    confirm_id: u64 = 0,
    action_id: u64 = 0,
    gen: u32 = 0,
};

/// Desk-step outcomes published through Runtime.desk_result (low three bits). `retryable`: confirmed not executed for a
/// transient reason (stale target, focus change, full queue); `declined`: the human refused the confirmation.
pub const DeskOutcome = enum(u3) { not_executed = 0, done = 1, unverified = 2, retryable = 3, declined = 4 };
