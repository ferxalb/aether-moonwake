//! Agent commands: provider requests, function tools, press sequences and proposal queueing.
const std = @import("std");
const moonwake = @import("moonwake");
const sync = @import("sync.zig");
const mac = @import("platform.zig");
const net = @import("net.zig");
const press_seq = @import("press_seq.zig");
const runtime = @import("runtime.zig");
const guard = @import("runtime_guard.zig");

const abi = moonwake.abi;
const Engine = moonwake.engine.Engine;
const Agent = moonwake.agent.Agent;
const provider = moonwake.provider;
const openai = moonwake.openai;
const json = moonwake.json;
const intent = moonwake.intent;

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
const DeskKind = Runtime.DeskKind;
const StepOutcome = Runtime.StepOutcome;

// ---------------------------------------------------------------------------------------- agent commands

pub fn agentCmd(rt: *Runtime, c: moonwake.agent.Cmd) void {
    switch (c) {
        .capture => {
            rt.requestObservation();
            rt.requestAx(); // speculative read-only refresh while the screen settles / the model thinks
        },
        .send => |req_id| rt.sendRequest(req_id),
        .steer => |req_id| rt.sendSteer(req_id),
        .abandon => |req_id| {
            rt.link_abandoned.store(req_id, .release);
            _ = rt.link_current_req.cmpxchgStrong(req_id, 0, .acq_rel, .monotonic);
            _ = rt.link_q.push(.{ .kind = .abandon, .req_id = req_id });
            rt.link_wake.wake();
        },
        .propose => |p| rt.queueProposal(p),
        .run_function => |i| rt.runFunction(i),
        .ask_safety => {
            var w = json.Writer.init(&rt.confirm_text);
            w.raw("The model's provider flagged this step:\n");
            for (rt.agent.safetyChecks()) |*s| {
                w.raw("• ");
                w.raw(if (s.message_len > 0) s.messageSlice() else s.codeSlice());
                w.raw("\n");
            }
            w.raw("Allow AETHER Moonwake to continue?");
            rt.askConfirm(.safety, 0, w.slice());
        },
        .note => |n| {
            const kind: EventKind = switch (n.kind) {
                .status => .status,
                .assistant => .assistant,
                .assistant_delta => .assistant_delta,
                .action => .action,
                .warning => .warning,
                .usage => .usage,
            };
            rt.emit(kind, 0, n.text);
        },
        .finished => |o| {
            // Bound to the task the agent worked for: a finish queued before a replacement began cannot end it.
            const owner = rt.agent_task_id;
            rt.agent_task_id = 0;
            rt.last_finish = o;
            rt.last_finish_ns = sync.now();
            if (!rt.tracker.isActive() or rt.tracker.task_id == owner) {
                rt.cancelPreflight();
                rt.obs_waiting = false;
                rt.setCapture(0);
                if (!rt.local.active) rt.tap.arm(false);
            }
            rt.bumpStats("steps", rt.agent.step);
            const text = switch (o) {
                .done => rt.agent.finalText(),
                .failed => "Task failed.",
                .stopped => "Task stopped.",
                .none => "",
            };
            const term: moonwake.task_lifecycle.TerminalOutcome = switch (o) {
                .done => .done,
                .failed => .failed,
                .stopped => .stopped,
                .none => .failed,
            };
            _ = rt.finishTracked(owner, term, text);
        },
    }
}

pub fn emitFinished(rt: *Runtime, o: moonwake.agent.Outcome, text: []const u8) void {
    const term: moonwake.task_lifecycle.TerminalOutcome = switch (o) {
        .done => .done,
        .failed => .failed,
        .stopped => .stopped,
        .none => .failed,
    };
    _ = rt.finishTracked(rt.agent_task_id, term, text);
}

pub fn sendRequest(rt: *Runtime, req_id: u32) void {
    const bi: u8 = if (!rt.req_buf_busy[0].load(.acquire)) 0 else if (!rt.req_buf_busy[1].load(.acquire)) 1 else {
        // Both buffers in flight (cannot happen: one request at a time plus one being abandoned).
        rt.agent.transportError(sync.now(), req_id, true, false, "request buffers busy");
        return;
    };
    // The live desktop map changes every turn, so it goes in the turn's input: the instructions and tools stay a
    // byte-identical prefix that the provider can serve from its prompt cache.
    const map_head = "Current live desktop map (compact structured observation; prefer press_element/press_elements/set_text over pixel clicks):\n";
    var ctx_buf: [map_head.len + 4096]u8 = undefined;
    // Admission comes first: it may compact the session store or rotate the provider conversation, and both
    // decide how this turn's map is sent. The map is bounded by ctx_buf, which is the size admitted.
    switch (rt.agent.admit(.{
        .transport = if (rt.httpTransport()) .http else .websocket,
        .instructions = rt.instructions[0..rt.instructions_len],
        .image_bytes = rt.obs_jpeg_len,
        .map_bytes = ctx_buf.len,
    })) {
        .ok => {},
        .rotated => guard.resetBaseline(rt),
        .capacity => return rt.agent.transportError(sync.now(), req_id, false, false, "context capacity exceeded"),
    }
    @memcpy(ctx_buf[0..map_head.len], map_head);
    var ctx: []const u8 = "";
    {
        rt.desk_mu.lock();
        defer rt.desk_mu.unlock();
        var bw: moonwake.resolve.BufWriter = .{ .buf = ctx_buf[map_head.len..] };
        if (rt.desk_s.desk.seq > 0) moonwake.resolve.contextText(rt.desk_s.desk, .{}, &bw);
        if (bw.len > 0) ctx = ctx_buf[0 .. map_head.len + bw.len];
    }
    // Screen text is data: a map that tries to instruct the agent taints the task. On a chained conversation the
    // model already holds last turn's map, so only the changes go.
    if (ctx.len > 0) {
        guard.scanContext(rt, ctx[map_head.len..]);
        const chained = rt.agent.head_len > 0 and !rt.httpTransport();
        const m = guard.mapForTurn(rt, ctx[map_head.len..], chained, rt.agent.head[0..rt.agent.head_len]);
        if (m.ptr != ctx[map_head.len..].ptr) ctx = m;
    }
    var w = json.Writer.init(rt.req_bufs[bi]);
    {
        rt.cap_mutex.lock();
        defer rt.cap_mutex.unlock();
        rt.agent.writeRequest(&w, .{
            .transport = if (rt.httpTransport()) .http else .websocket,
            .model = rt.opts.model,
            .instructions = rt.instructions[0..rt.instructions_len],
            .context = ctx,
            .reasoning_effort = rt.opts.reasoning_effort,
            .screenshot = .{ .mime = mac.Capturer.default_mime, .bytes = rt.obs_jpeg[0..rt.obs_jpeg_len] },
        });
    }
    if (!w.ok()) {
        rt.agent.transportError(sync.now(), req_id, false, false, if (rt.agent.cap_fault) "context capacity exceeded" else "request too large");
        return;
    }
    if (rt.link_dead.load(.acquire)) {
        rt.agent.transportError(sync.now(), req_id, false, false, "link thread unavailable");
        return;
    }
    rt.agent.requestSent(sync.now());
    rt.req_buf_busy[bi].store(true, .release);
    rt.link_current_req.store(req_id, .release);
    rt.send_ns = sync.now();
    rt.first_action_seen = false;
    rt.setStat("last_ttfe_ns", 0);
    rt.bumpStats("requests", 1);
    if (!rt.link_q.push(.{ .kind = .send, .req_id = req_id, .buf = bi, .len = w.len })) {
        rt.req_buf_busy[bi].store(false, .release);
        rt.agent.transportError(sync.now(), req_id, true, false, "link queue full");
        return;
    }
    rt.link_wake.wake();
}

pub fn httpTransport(rt: *const Runtime) bool {
    return rt.opts.force_http or rt.http_fallback.load(.acquire);
}

pub fn sendSteer(rt: *Runtime, req_id: u32) void {
    if (rt.httpTransport()) {
        // HTTP transport does not support mid-turn steering: immediately trigger clean fallback.
        var s: provider.Scratch = .{};
        s.failure.set("steering requires WebSocket transport");
        rt.agent.providerEvent(sync.now(), req_id, .steer_failed, &s);
        return;
    }
    if (rt.link_dead.load(.acquire)) {
        var s: provider.Scratch = .{};
        s.failure.set("link thread unavailable");
        rt.agent.providerEvent(sync.now(), req_id, .steer_failed, &s);
        return;
    }
    const bi: u8 = if (!rt.req_buf_busy[0].load(.acquire)) 0 else if (!rt.req_buf_busy[1].load(.acquire)) 1 else {
        var s: provider.Scratch = .{};
        s.failure.set("request buffers busy");
        rt.agent.providerEvent(sync.now(), req_id, .steer_failed, &s);
        return;
    };
    var w = json.Writer.init(rt.req_bufs[bi]);
    if (!rt.agent.writeSteer(&w)) {
        var s: provider.Scratch = .{};
        s.failure.set("invalid steer payload");
        rt.agent.providerEvent(sync.now(), req_id, .steer_failed, &s);
        return;
    }
    rt.req_buf_busy[bi].store(true, .release);
    if (!rt.link_q.push(.{ .kind = .steer, .req_id = req_id, .buf = bi, .len = w.len })) {
        rt.req_buf_busy[bi].store(false, .release);
        var s: provider.Scratch = .{};
        s.failure.set("link queue full");
        rt.agent.providerEvent(sync.now(), req_id, .steer_failed, &s);
        return;
    }
    rt.link_wake.wake();
}

pub fn runFunction(rt: *Runtime, i: u8) void {
    const f = rt.agent.functionCall(i);
    const name = f.nameSlice();
    const args = f.argsSlice();
    var sb: [256]u8 = undefined;
    if (std.mem.eql(u8, name, "open_app")) {
        const app = json.str(json.get(args, "name") orelse "\"\"", &sb) orelse "";
        var j: AuxJob = .{
            .kind = .open_app,
            .fn_index = i,
            .task_id = rt.agent_task_id,
            .op_id = rt.beginFnOp(i), // its own token: Pause advances the provider request id, not this
            .gen = rt.agent.gen,
        };
        const n = @min(app.len, j.text.len);
        @memcpy(j.text[0..n], app[0..n]);
        j.len = @intCast(n);
        rt.emitf(.action, 0, "open_app {s}", .{app});
        if (!rt.aux_q.push(j)) rt.fnResult(sync.now(), i, false, "busy");
        return;
    }
    if (std.mem.eql(u8, name, "press_elements")) return rt.runPressSequence(i, args);
    if (std.mem.eql(u8, name, "press_element") or std.mem.eql(u8, name, "set_text")) {
        const label = json.str(json.get(args, "label") orelse "\"\"", &sb) orelse "";
        var why: [300]u8 = undefined;
        const t = switch (rt.resolveLabel(label, &why)) {
            .ok => |t| t,
            .fail => |msg| return rt.fnResult(sync.now(), i, false, msg),
        };
        var p = t.propose(rt);
        var tb: [300]u8 = undefined;
        if (std.mem.eql(u8, name, "set_text")) {
            const txt = json.str(json.get(args, "text") orelse "\"\"", &tb) orelse "";
            p.kind = abi.ActionKind.set_value;
            p.text = .{ .ptr = txt.ptr, .len = @intCast(@min(txt.len, 256)) };
        } else p.kind = abi.ActionKind.ax_press;
        guard.applyTaint(rt, &p);
        if (rt.n_fn_actions == rt.fn_actions.len) return rt.fnResult(sync.now(), i, false, "busy");
        rt.trackFnAction(p.action_id, i, 0, 0);
        rt.emitf(.action, 0, "{s} \"{s}\"", .{ name, label });
        rt.feedOne(.{ .kind = abi.Ev.action_propose, .u = .{ .propose = p } });
        return;
    }
    rt.fnResult(sync.now(), i, false, "unknown function");
}

pub const LabelTarget = struct {
    id: u64,
    frame: abi.Rect,
    win: u64,

    fn propose(t: LabelTarget, rt: *Runtime) abi.Propose {
        const id = rt.local_next_id;
        rt.local_next_id += 1;
        return .{ .action_id = id, .target = t.id, .planned_at = rt.engine.seq, .x = t.frame.x + @divTrunc(t.frame.w, 2), .y = t.frame.y + @divTrunc(t.frame.h, 2), .gen = rt.agent.gen, .window_id = t.win };
    }
};

/// Resolve a control by label: spatial query over the desktop map first, then the label matcher.
pub fn resolveLabel(rt: *Runtime, label: []const u8, why: *[300]u8) union(enum) { ok: LabelTarget, fail: []const u8 } {
    var t: LabelTarget = .{ .id = 0, .frame = .{}, .win = rt.ax_copy[rt.ax_copy_held].window_id };
    {
        rt.desk_mu.lock();
        defer rt.desk_mu.unlock();
        const dq = moonwake.resolve.parseQuery(label);
        const ans = if (!dq.bad) moonwake.resolve.resolveQuery(rt.desk_s.desk, &dq) else moonwake.resolve.Answer{ .status = .missing };
        if (ans.status == .ambiguous) return .{ .fail = "ambiguous control; refine with a spatial relation (e.g. 'button Open right of Delta') or use a pixel action" };
        if (ans.status == .exact or ans.status == .likely) {
            if (rt.desk_s.desk.elem(ans.hit.slot)) |el| {
                t.id = el.id;
                t.frame = el.frame;
            }
            if (rt.desk_s.desk.win(ans.hit.win)) |wn| t.win = wn.id;
        }
    }
    if (t.id != 0) return .{ .ok = t };
    var matches: [4]moonwake.elements.Store.Match = undefined;
    const nm = rt.engine.store.matchQuery(label, &matches);
    if (nm == 0) return .{ .fail = std.fmt.bufPrint(why, "no element labelled \"{s}\" in the tracked windows; use a pixel action", .{label}) catch "not found" };
    if (nm > 1 and matches[0].exact == 0 and matches[1].score == matches[0].score) return .{ .fail = "ambiguous label; use a pixel action or a more specific label" };
    t.id = matches[0].id;
    t.frame = matches[0].frame;
    return .{ .ok = t };
}

/// Hand a function-tool result to the agent and log it, so a run can be audited from the event stream.
pub fn fnResult(rt: *Runtime, now: u64, i: u8, ok: bool, text: []const u8) void {
    rt.emitf(.status, 0, "result {s}: {s}", .{ if (ok) "ok" else "error", text });
    rt.agent.functionResult(now, i, ok, text);
}

pub fn trackFnAction(rt: *Runtime, action_id: u64, fn_index: u8, what: u8, pos: u8) void {
    if (rt.n_fn_actions == rt.fn_actions.len) return;
    rt.fn_actions[rt.n_fn_actions] = .{
        .action_id = action_id,
        .fn_index = fn_index,
        .what = what,
        .pos = pos,
        .task_id = rt.agent_task_id,
        .gen = rt.agent.gen,
    };
    rt.n_fn_actions += 1;
}

/// press_elements: every label is resolved before anything runs (all or nothing), then the presses run one at a
/// time and are reported as one function result once the last has an outcome or one is rejected.
pub fn runPressSequence(rt: *Runtime, i: u8, args: []const u8) void {
    if (i >= rt.press_seqs.len) return rt.fnResult(sync.now(), i, false, "too many function calls in one turn");
    var bufs: [press_seq.max_labels][press_seq.max_label_len]u8 = undefined;
    var labels: [press_seq.max_labels][]const u8 = undefined;
    var targets: [press_seq.max_labels]LabelTarget = undefined;
    var n: u8 = 0;
    var it = json.ArrayIter.init(json.get(args, "labels") orelse "[]");
    while (it.next()) |raw| {
        if (n == press_seq.max_labels) return rt.fnResult(sync.now(), i, false, "at most 16 labels per call");
        labels[n] = json.str(raw, &bufs[n]) orelse return rt.fnResult(sync.now(), i, false, "labels must be strings");
        var why: [300]u8 = undefined;
        targets[n] = switch (rt.resolveLabel(labels[n], &why)) {
            .ok => |t| t,
            .fail => |msg| {
                var b: [400]u8 = undefined;
                return rt.fnResult(sync.now(), i, false, std.fmt.bufPrint(&b, "nothing pressed: \"{s}\": {s}", .{ labels[n], msg }) catch "nothing pressed");
            },
        };
        n += 1;
    }
    if (n == 0) return rt.fnResult(sync.now(), i, false, "no labels");
    if (rt.n_fn_actions == rt.fn_actions.len) return rt.fnResult(sync.now(), i, false, "busy");
    rt.press_seqs[i].begin(labels[0..n]);
    @memcpy(rt.press_targets[i][0..n], targets[0..n]);
    rt.proposePress(i, 0);
}

/// Propose press `k` of sequence `i`, planned against the current screen.
pub fn proposePress(rt: *Runtime, i: u8, k: u8) void {
    const seq = &rt.press_seqs[i];
    var p = rt.press_targets[i][k].propose(rt);
    p.kind = abi.ActionKind.ax_press;
    guard.applyTaint(rt, &p);
    rt.trackFnAction(p.action_id, i, 1, k);
    rt.emitf(.action, 0, "press_elements[{d}] \"{s}\"", .{ k, seq.labels[k][0..seq.label_lens[k]] });
    rt.feedOne(.{ .kind = abi.Ev.action_propose, .u = .{ .propose = p } });
}

pub fn queueProposal(rt: *Runtime, p: abi.Propose) void {
    // Batch proposals until the pre-action pixel check has been fed to the engine.
    if (rt.n_pending_props == rt.pending_props.len) {
        rt.agent.actionOutcome(sync.now(), p.action_id, abi.RejectReason.full, 0);
        return;
    }
    const slot = &rt.pending_props[rt.n_pending_props];
    slot.p = p;
    const tl = p.text.len;
    if (tl > 0) @memcpy(slot.text[0..tl], p.text.slice());
    slot.p.text = .{ .ptr = if (tl > 0) &slot.text else null, .len = tl };
    rt.n_pending_props += 1;
    if (!rt.awaiting_preflight) {
        rt.awaiting_preflight = true;
        rt.preflight_task_id = rt.agent_task_id;
        rt.preflight_gen = rt.agent.gen;
        rt.cap_mutex.lock();
        rt.cap_preflight_req +%= 1;
        rt.preflight_seq = rt.cap_preflight_req;
        rt.cap_cond.broadcast();
        rt.cap_mutex.unlock();
    }
}

pub fn cancelPreflight(rt: *Runtime) void {
    rt.awaiting_preflight = false;
    rt.n_pending_props = 0;
    rt.n_fn_actions = 0;
}

/// The pre-action pixel check could not be made: every queued proposal is rejected as failed, none is dispatched.
pub fn rejectPreflight(rt: *Runtime) void {
    rt.awaiting_preflight = false;
    var ids: [@typeInfo(@TypeOf(rt.pending_props)).array.len]u64 = undefined;
    const n = rt.n_pending_props;
    for (rt.pending_props[0..n], 0..) |*slot, k| ids[k] = slot.p.action_id;
    rt.n_pending_props = 0;
    for (ids[0..n]) |id| rt.routeOutcome(id, abi.RejectReason.failed, 0);
}

pub fn flushProposals(rt: *Runtime) void {
    rt.awaiting_preflight = false;
    for (rt.pending_props[0..rt.n_pending_props]) |*slot| {
        var p = slot.p;
        p.text.ptr = if (p.text.len > 0) &slot.text else null;
        // Bind pixel actions to the accessibility element under the point (policy, secure fields, geometry).
        if (p.target == 0 and (p.kind == abi.ActionKind.click or p.kind == abi.ActionKind.double_click)) {
            if (rt.engine.store.hitTest(p.x, p.y)) |id| {
                if (rt.engine.store.get(id)) |el| {
                    // only bind to elements that are not older than the plan's observation (fresh snapshot)
                    if (el.geom_ver <= p.planned_at) p.target = id;
                }
            }
        }
        if (p.kind == abi.ActionKind.type_text and p.target == 0) {
            // Typing goes to the focused element: bind it so secure fields are protected.
            if (rt.focusedElement()) |id| {
                if (rt.engine.store.get(id)) |el| {
                    if (el.flags & abi.AxFlag.secure != 0) p.target = id;
                }
            }
        }
        // Background-first: the least intrusive rung that does the same thing (a click on a pressable control is
        // its accessibility press, typing into an empty focused field is setting its value, keys go to the
        // window), then the injection taint.
        guard.lower(rt, &p);
        guard.applyTaint(rt, &p);
        rt.feedOne(.{ .kind = abi.Ev.action_propose, .u = .{ .propose = p } });
    }
    rt.n_pending_props = 0;
}
