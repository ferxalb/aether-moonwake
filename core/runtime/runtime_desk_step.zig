//! Local desk commands: intent routing and one verified desk step.
const std = @import("std");
const moonwake = @import("moonwake");
const sync = @import("sync.zig");
const mac = @import("platform.zig");
const net = @import("net.zig");
const press_seq = @import("press_seq.zig");
const runtime = @import("runtime.zig");

const abi = moonwake.abi;
const Engine = moonwake.engine.Engine;
const Agent = moonwake.agent.Agent;
const provider = moonwake.provider;
const openai = moonwake.openai;
const json = moonwake.json;
const intent = moonwake.intent;
const jobs = @import("runtime_jobs.zig");

const Runtime = runtime.Runtime;
const Options = runtime.Options;
const ConfirmMode = runtime.ConfirmMode;
const Event = runtime.Event;
const EventKind = runtime.EventKind;
const SubmitMode = runtime.SubmitMode;
const Stats = runtime.Stats;
const Msg = runtime.Msg;
const text_cap = runtime.text_cap;
const PendingProp = Runtime.PendingProp;
const AxJob = Runtime.AxJob;
const AxCopy = Runtime.AxCopy;
const PostJob = Runtime.PostJob;
const AuxJob = Runtime.AuxJob;
const ConfirmJob = Runtime.ConfirmJob;
const LinkJob = Runtime.LinkJob;
const LocalCmd = Runtime.LocalCmd;
const LabelTarget = Runtime.LabelTarget;

pub const DeskKind = enum(u8) { press, click, set_value, key, scroll };

/// Decision thread: attempt to match a natural-language or structured request against the local desktop map
/// (spatial queries like "set Name to alice", "click Open right of Delta") or a trusted learned procedure.
/// Returns true if handled locally (0 model requests); false to escalate to the configured model.
pub fn tryStartLocalSpatialOrProc(rt: *Runtime, text: []const u8, from_task: bool, reserved_task_id: u64) bool {
    // Reject compound multi-step natural language so the model plans it properly.
    if (moonwake.policy.containsIgnoreCase(text, " and ") or moonwake.policy.containsIgnoreCase(text, " then ")) return false;

    // 1. Check trusted, valid, compatible learned procedure by exact name or "run <name> [k=v...]"
    {
        const trimmed = if (moonwake.policy.startsWithIgnoreCase(text, "run ")) std.mem.trim(u8, text[4..], " \t") else text;
        const sp = std.mem.indexOfAny(u8, trimmed, " \t") orelse trimmed.len;
        const pname = trimmed[0..sp];
        rt.desk_mu.lock();
        const pidx = rt.desk_s.store.find(pname);
        const can_run = if (pidx) |idx| blk: {
            const p = &rt.desk_s.store.procs[idx];
            break :blk p.used and p.trusted and p.state == .valid and
                moonwake.procedure.appPresent(rt.desk_s.desk, p.app_hash) and
                moonwake.procedure.compatibility(rt.desk_s.desk, p) >= moonwake.procedure.compat_min_pct;
        } else false;
        rt.desk_mu.unlock();
        if (can_run) {
            // beginTracked cancels a replay already running (generation bump) before this one is admitted.
            const beg = rt.beginTracked(reserved_task_id, .procedure, trimmed) orelse return true;
            const gen = beg.gen;
            const op_id = rt.tracker.allocOp();
            rt.proc_active = true;
            rt.proc_task_id = beg.task_id;
            rt.proc_op_id = op_id;
            rt.proc_gen = gen;
            rt.tap.arm(true);
            rt.publishSnapshot();
            // Run blocking procedure replay off the decision thread on auxLoop so decision thread stays responsive.
            var j: AuxJob = .{
                .kind = .desk_proc_run,
                .from_task = from_task,
                .task_id = beg.task_id,
                .op_id = op_id,
                .gen = gen,
            };
            const n = @min(trimmed.len, j.text.len);
            @memcpy(j.text[0..n], trimmed[0..n]);
            j.len = @intCast(n);
            if (rt.aux_q.push(j)) return true;
            rt.proc_active = false;
            rt.emit(.local_result, 1, "Busy; try again.");
            _ = rt.finishTracked(beg.task_id, .failed, "Busy; try again.");
            return true;
        }
    }

    // 2. Check structured "set <target> to <val>" / "set <target> = <val>" / "type <val> into <target>"
    var target_q: []const u8 = "";
    var set_val: []const u8 = "";
    var is_set = false;
    if (moonwake.policy.startsWithIgnoreCase(text, "set ")) {
        const rest = std.mem.trim(u8, text[4..], " \t");
        if (std.mem.indexOf(u8, rest, " = ")) |at| {
            target_q = std.mem.trim(u8, rest[0..at], " \t\"'");
            set_val = std.mem.trim(u8, rest[at + 3 ..], " \t\"'");
            is_set = target_q.len > 0;
        } else if (indexOfAscCI(rest, " to ")) |at| {
            target_q = std.mem.trim(u8, rest[0..at], " \t\"'");
            set_val = std.mem.trim(u8, rest[at + 4 ..], " \t\"'");
            is_set = target_q.len > 0;
        }
    } else if (moonwake.policy.startsWithIgnoreCase(text, "type ")) {
        const rest = std.mem.trim(u8, text[5..], " \t");
        if (indexOfAscCI(rest, " into ")) |at| {
            set_val = std.mem.trim(u8, rest[0..at], " \t\"'");
            target_q = std.mem.trim(u8, rest[at + 6 ..], " \t\"'");
            is_set = target_q.len > 0;
        } else if (indexOfAscCI(rest, " in ")) |at| {
            set_val = std.mem.trim(u8, rest[0..at], " \t\"'");
            target_q = std.mem.trim(u8, rest[at + 4 ..], " \t\"'");
            is_set = target_q.len > 0;
        }
    }
    if (is_set) {
        rt.desk_mu.lock();
        const q = moonwake.resolve.parseQuery(target_q);
        const ans = if (!q.bad) moonwake.resolve.resolveQuery(rt.desk_s.desk, &q) else moonwake.resolve.Answer{ .status = .missing };
        var elem_id: u64 = 0;
        var rect: abi.Rect = .{};
        var win_id: u64 = 0;
        var secure = false;
        if (ans.status == .exact or ans.status == .likely) {
            if (rt.desk_s.desk.elem(ans.hit.slot)) |el| {
                elem_id = el.id;
                rect = el.frame;
                secure = (el.flags & abi.AxFlag.secure) != 0;
            }
            if (rt.desk_s.desk.win(ans.hit.win)) |wn| win_id = wn.id;
        }
        rt.desk_mu.unlock();
        if (elem_id != 0 and !secure) {
            const beg = rt.beginTracked(reserved_task_id, .local, text) orelse return true;
            const gen = beg.gen;
            const op_id = rt.tracker.allocOp();
            rt.publishSnapshot();
            rt.local = .{
                .active = true,
                .from_task = from_task,
                .task_id = beg.task_id,
                .op_id = op_id,
                .kind = intent.IntentKind.type_text,
                .gen = gen,
            };
            rt.localPropose(.{
                .kind = abi.ActionKind.set_value,
                .target = elem_id,
                .planned_at = rt.engine.seq,
                .x = rect.x + @divTrunc(rect.w, 2),
                .y = rect.y + @divTrunc(rect.h, 2),
                .window_id = win_id,
                .text = .{ .ptr = set_val.ptr, .len = @intCast(@min(set_val.len, 256)) },
            });
            return true;
        }
    }
    return false;
}

pub fn indexOfAscCI(hay: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0 or hay.len < needle.len) return null;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return i;
    }
    return null;
}

pub fn bgInputEnabled(rt: *const Runtime, win_id: u64) bool {
    // Linux: window-targeted X11 events. macOS: key events posted to the owning process (the PAL refuses a
    // window that is not its process's front window, and pointer input).
    return rt.opts.background_first and win_id != 0;
}

/// Linux: input planned before the first accessibility snapshot has no target window or focus binding, so a
/// focus event that arrives a moment later would (correctly) invalidate it. Wait for the snapshot in both the
/// background-first and legacy modes instead of racing it.
pub fn needAxBeforeInput(_: *const Runtime, win_id: u64) bool {
    return @import("builtin").os.tag == .linux and win_id == 0;
}

/// Decision thread: execute a desk-resolved step through the normal engine action path, so policy, confirmation,
/// staleness and disabled-target checks all still apply. The desk only chooses the target; it never decides risk.
pub fn onDeskAct(rt: *Runtime, m: *const Msg) void {
    const cur_gen = moonwake.moonwake_current_gen(rt.engine);
    // An explicit generation (0 included) must still be current; only the unchecked wrapper adopts the current one.
    if (m.has_gen and m.gen != cur_gen) return rt.publishDeskResult(m.op_id, .not_executed);
    // A desk step never displaces a tracked task: the step reports not executed and the task keeps running.
    if (rt.local.active and !rt.local.desk_internal) return rt.publishDeskResult(m.op_id, .not_executed);
    if (rt.local.active) rt.finishLocalOutcome(.stopped, "Superseded.");
    // Ownership: a replay of the running procedure keeps its task as owner (with this desk request); standalone work
    // is owned by the desk request alone. A tracked model or local task is never displaced or re-owned by a desk step.
    const own_task: u64 = if (rt.tracker.isActive()) blk: {
        if (!rt.proc_active or rt.proc_task_id != rt.tracker.task_id) return rt.publishDeskResult(m.op_id, .not_executed);
        break :blk rt.tracker.task_id;
    } else 0;
    // Ownership and generation together (see runtime_owner.zig): reject stale gen before overwriting owner.
    const gen = if (m.has_gen)
        (rt.publishOwnerIfGen(m.gen, own_task, m.op_id) orelse return rt.publishDeskResult(m.op_id, .not_executed))
    else
        rt.publishOwner(own_task, m.op_id);
    if (own_task == 0 and rt.engine.takeover) rt.feedOne(.{ .kind = abi.Ev.resume_agent, .u = .{ .session = .{} } });
    rt.local = .{
        .active = true,
        .from_task = false,
        .desk_internal = true,
        .kind = intent.IntentKind.click,
        .gen = gen,
        .desk_req = m.op_id,
    };
    const kb: u8 = @truncate(m.b);
    if (kb > @backingInt(DeskKind.scroll)) return rt.finishLocal(false, "Bad step.");
    const kind: DeskKind = @fromBackingInt(@intCast(kb));
    const risk: u32 = if (m.b & 0x100 != 0) 100 else 0; // a cached step can only raise the risk
    if (kind == .key) return rt.localPropose(.{ .kind = abi.ActionKind.key, .arg = @intCast(m.a), .risk = risk });
    if (kind == .scroll) {
        var sx: i32 = 0;
        var sy: i32 = 0;
        var win_id: u64 = rt.ax_copy[rt.lastAxIndex()].window_id;
        if (m.a != 0) {
            const el = rt.engine.store.get(m.a) orelse return rt.finishLocal(false, "Scroll anchor is not in live accessibility state; nothing executed.");
            sx = el.frame.x + @divTrunc(el.frame.w, 2);
            sy = el.frame.y + @divTrunc(el.frame.h, 2);
            rt.desk_mu.lock();
            if (rt.desk_s.desk.store.find(m.a)) |slot| {
                if (rt.desk_s.desk.nodeAt(slot)) |nd| {
                    if (rt.desk_s.desk.win(nd.win)) |wn| win_id = wn.id;
                }
            }
            rt.desk_mu.unlock();
        } else {
            const c = rt.targetCenter();
            sx = c[0];
            sy = c[1];
        }
        const scroll_arg: u32 = @intCast((m.b >> 16) & 0xFFFF_FFFF);
        const act_kind: u32 = if (rt.bgInputEnabled(win_id)) abi.ActionKind.bg_scroll else abi.ActionKind.scroll;
        return rt.localPropose(.{ .kind = act_kind, .x = sx, .y = sy, .planned_at = rt.engine.seq, .arg = scroll_arg, .risk = risk, .window_id = win_id });
    }
    const ll: usize = m.text[0];
    if (1 + ll > m.len) return rt.finishLocal(false, "Bad step.");
    const label = m.text[1 .. 1 + ll];
    const value = m.text[1 + ll .. m.len];
    rt.local.transient = true; // the engine mirror may lag the desk: nothing ran, so observing again is safe
    const el = rt.engine.store.get(m.a) orelse return rt.finishLocal(false, "Target is not in the live accessibility state; nothing executed.");
    if (!std.mem.eql(u8, el.label[0..el.label_len], label)) return rt.finishLocal(false, "Target label changed; nothing executed.");
    rt.local.transient = false;
    var win_id: u64 = rt.ax_copy[rt.lastAxIndex()].window_id;
    {
        rt.desk_mu.lock();
        if (rt.desk_s.desk.store.find(m.a)) |sl| {
            if (rt.desk_s.desk.win(rt.desk_s.desk.nodes[sl].win)) |wn| win_id = wn.id;
        }
        rt.desk_mu.unlock();
    }
    var p: abi.Propose = .{ .target = m.a, .planned_at = rt.engine.seq, .x = el.frame.x + @divTrunc(el.frame.w, 2), .y = el.frame.y + @divTrunc(el.frame.h, 2), .risk = risk, .window_id = win_id };
    switch (kind) {
        .press => p.kind = abi.ActionKind.ax_press,
        .click => p.kind = abi.ActionKind.click,
        .set_value => {
            p.kind = abi.ActionKind.set_value;
            p.text = .{ .ptr = value.ptr, .len = @intCast(value.len) };
        },
        .key, .scroll => unreachable,
    }
    rt.localPropose(p);
}

/// Tool thread: run one step and wait for the engine's verdict (up to a human-confirmation timeout when forced).
/// `retryable`: confirmed not executed for a transient reason. `declined`: the human refused. Neither ran.
pub const StepOutcome = enum { done, unverified, not_executed, retryable, declined };

/// Binds the step to the generation current when it is issued: a Stop or takeover that lands before the decision
/// thread executes it cancels it (it never adopts a later generation).
pub fn deskStep(rt: *Runtime, kind: DeskKind, id: u64, label: []const u8, value: []const u8, key: u32, force: bool) StepOutcome {
    return deskStepWithGen(rt, kind, id, label, value, key, force, moonwake.moonwake_current_gen(rt.engine));
}

/// `expected_gen` (0 included) is checked before posting, on the decision thread before execution, and while
/// waiting. Each step waits for its own request id, never a shared sequence.
pub fn deskStepWithGen(rt: *Runtime, kind: DeskKind, id: u64, label: []const u8, value: []const u8, key: u32, force: bool, expected_gen: ?u32) StepOutcome {
    if (label.len > 255 or 1 + label.len + value.len > text_cap) return .not_executed;
    if (expected_gen) |g| if (moonwake.moonwake_current_gen(rt.engine) != g) return .not_executed;
    const extra: u64 = if (kind == .scroll) (@as(u64, key) << 16) else 0;
    const req = rt.desk_req_next.fetchAdd(1, .acq_rel);
    var m: Msg = .{
        .kind = .desk_act,
        .a = if (kind == .key) key else id,
        .b = @as(u64, @backingInt(kind)) | (if (force) @as(u64, 0x100) else 0) | extra,
        .op_id = req,
        .gen = expected_gen orelse 0,
        .has_gen = expected_gen != null,
    };
    m.text[0] = @intCast(label.len);
    @memcpy(m.text[1..][0..label.len], label);
    @memcpy(m.text[1 + label.len ..][0..value.len], value);
    m.len = @intCast(1 + label.len + value.len);
    if (!rt.tryPost(m)) return .not_executed;
    const wait: u64 = if (force) 90 * std.time.ns_per_s else 15 * std.time.ns_per_s;
    const deadline = sync.now() + wait;
    while (true) {
        const r = rt.desk_result.load(.acquire);
        if (r >> 3 == req) return switch (@as(jobs.DeskOutcome, @fromBackingInt(@intCast(@as(u3, @truncate(r)))))) {
            .done => .done,
            .unverified => .unverified,
            .not_executed => .not_executed,
            .retryable => .retryable,
            .declined => .declined,
        };
        if (!rt.running.load(.acquire)) return .not_executed;
        if (expected_gen) |g| if (moonwake.moonwake_current_gen(rt.engine) != g) return .not_executed;
        if (sync.now() > deadline) return .unverified; // no result in time: the step may still be in flight
        sync.sleepNs(2 * std.time.ns_per_ms);
    }
}
