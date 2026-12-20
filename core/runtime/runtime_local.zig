//! Locally resolved commands: start, propose, resolve and finish without a model.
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
const DeskKind = Runtime.DeskKind;
const StepOutcome = Runtime.StepOutcome;

pub fn startLocal(rt: *Runtime, text: []const u8, it: intent.Intent, from_task: bool, reserved_task_id: u64) void {
    const raw = text; // intent offsets are relative to `text` (trimmed input)
    const payload = if (it.arg_len > 0) raw[it.arg_off .. it.arg_off + it.arg_len] else "";
    const K = intent.IntentKind;
    const begun = rt.beginTracked(reserved_task_id, .local, text) orelse return;
    const gen = begun.gen;
    const op_id = rt.tracker.allocOp();
    rt.publishSnapshot();
    rt.local = .{
        .active = true,
        .from_task = from_task,
        .task_id = begun.task_id,
        .op_id = op_id,
        .kind = it.kind,
        .gen = gen,
    };
    const n = @min(payload.len, rt.local.query.len);
    @memcpy(rt.local.query[0..n], payload[0..n]);
    rt.local.query_len = @intCast(n);
    switch (it.kind) {
        K.help => rt.finishLocalOutcome(.done,
            \\Local commands (no model, sub-millisecond parse): open <app>, focus <app>, click <query>,
            \\double click <query>, right click <query>, set <field> to <text>, type <text>, press <keys> (e.g. ctrl+s),
            \\scroll up|down [n], find <query>, elements, windows, stop, resume. Anything else goes to the model.
        ),
        K.open_app, K.focus => {
            var j: AuxJob = .{
                .kind = .open_app,
                .local = true,
                .task_id = begun.task_id,
                .op_id = op_id,
                .gen = gen,
            };
            @memcpy(j.text[0..n], payload[0..n]);
            j.len = @intCast(n);
            if (!rt.aux_q.push(j)) rt.finishLocalOutcome(.failed, "Busy; try again.");
        },
        K.type_text => {
            const wid = rt.ax_copy[rt.lastAxIndex()].window_id;
            if (rt.needAxBeforeInput(wid)) {
                rt.local.waiting_ax = true;
                rt.requestAx();
            } else {
                const tk: u32 = if (rt.bgInputEnabled(wid)) abi.ActionKind.bg_type else abi.ActionKind.type_text;
                rt.localPropose(.{ .kind = tk, .window_id = wid, .text = .{ .ptr = rt.local.query[0..rt.local.query_len].ptr, .len = @intCast(rt.local.query_len) } });
            }
        },
        K.press_key => {
            rt.local.arg = it.arg;
            const wid = rt.ax_copy[rt.lastAxIndex()].window_id;
            if (rt.needAxBeforeInput(wid)) {
                rt.local.waiting_ax = true;
                rt.requestAx();
            } else {
                const kk: u32 = if (rt.bgInputEnabled(wid)) abi.ActionKind.bg_key else abi.ActionKind.key;
                rt.localPropose(.{ .kind = kk, .window_id = wid, .arg = it.arg });
            }
        },
        K.unsupported_key => rt.finishLocalOutcome(.failed, "Unsupported key."),
        K.scroll => {
            const sx: i16 = it.dx * 40;
            const sy: i16 = -it.dy * 40;
            rt.local.arg = (@as(u32, @as(u16, @bitCast(sx))) << 16) | @as(u16, @bitCast(sy));
            const wid = rt.ax_copy[rt.lastAxIndex()].window_id;
            if (rt.needAxBeforeInput(wid)) {
                rt.local.waiting_ax = true;
                rt.requestAx();
            } else {
                const c = rt.targetCenter();
                const skind: u32 = if (rt.bgInputEnabled(wid)) abi.ActionKind.bg_scroll else abi.ActionKind.scroll;
                rt.localPropose(.{ .kind = skind, .x = c[0], .y = c[1], .planned_at = rt.engine.seq, .window_id = wid, .arg = rt.local.arg });
            }
        },
        K.click, K.double_click, K.right_click, K.find, K.list_elements, K.list_windows, K.pick_candidate => {
            // Resolve against a fresh accessibility snapshot.
            rt.local.waiting_ax = true;
            rt.requestAx();
        },
        else => rt.finishLocalOutcome(.failed, "Not supported locally."),
    }
}

pub fn screenCenter(rt: *const Runtime) [2]i32 {
    return .{ @intCast(rt.display.model_w / 2), @intCast(rt.display.model_h / 2) };
}

pub fn targetCenter(rt: *Runtime) [2]i32 {
    const c = &rt.ax_copy[rt.lastAxIndex()];
    if (c.n_wins > 0 and c.wins[0].w > 0 and c.wins[0].h > 0) {
        return .{
            c.wins[0].x + @divTrunc(c.wins[0].w, 2),
            c.wins[0].y + @divTrunc(c.wins[0].h, 2),
        };
    }
    return rt.screenCenter();
}

pub fn localPropose(rt: *Runtime, p_in: abi.Propose) void {
    // Never let cancelled local work adopt a newer generation.
    const cur_gen = moonwake.moonwake_current_gen(rt.engine);
    if (rt.local.gen != cur_gen) {
        rt.finishLocalOutcome(.stopped, "Stopped.");
        return;
    }
    var p = p_in;
    p.action_id = rt.local_next_id;
    rt.local_next_id += 1;
    p.gen = rt.local.gen;
    rt.local.action_id = p.action_id;
    rt.tap.arm(true);
    rt.feedOne(.{ .kind = abi.Ev.action_propose, .u = .{ .propose = p } });
}

pub fn finishLocal(rt: *Runtime, ok: bool, text: []const u8) void {
    const outcome: moonwake.task_lifecycle.TerminalOutcome = if (ok) .done else if (rt.local.unverified) .unverified else .failed;
    finishLocalOutcome(rt, outcome, text);
}

pub fn finishLocalOutcome(rt: *Runtime, outcome: moonwake.task_lifecycle.TerminalOutcome, text: []const u8) void {
    if (!rt.local.active) return;
    const tid = rt.local.task_id;
    const desk_internal = rt.local.desk_internal;
    const desk_req = rt.local.desk_req;
    const ok = outcome == .done;
    const unverified = outcome == .unverified or rt.local.unverified;
    const transient = rt.local.transient;
    const declined = rt.local.declined;
    rt.local.transient = false;
    rt.local.declined = false;
    rt.local.active = false;
    rt.local.from_task = false;
    rt.local.desk_internal = false;
    rt.local.waiting_ax = false;
    rt.local.unverified = false;
    rt.local.desk_req = 0;
    if (desk_internal) {
        if (rt.desk_confirm.confirm_id != 0) rt.setDeskConfirm(.{});
        rt.releaseDeskOwner(desk_req);
        publishDeskResult(rt, desk_req, if (ok) .done else if (unverified) .unverified else if (declined) .declined else if (transient) .retryable else .not_executed);
    } else {
        rt.emit(.local_result, if (ok) 0 else 1, text);
        _ = rt.finishTracked(tid, outcome, text);
    }
    if (!rt.agent.active() and !rt.proc_active) rt.tap.arm(false);
}

/// Keeps the submitted request for escalateLocal. Called right after startLocal, before its result comes back.
pub fn keepLocalRequest(rt: *Runtime, text: []const u8) void {
    if (!rt.local.active or text.len > rt.local.request.len) return;
    @memcpy(rt.local.request[0..text.len], text);
    rt.local.request_len = @intCast(text.len);
}

/// A local open/focus that found no application hands the original request to the model, keeping the
/// SAME parent task_id so no premature terminal outcome is emitted.
pub fn escalateLocal(rt: *Runtime, reason: []const u8) bool {
    const K = intent.IntentKind;
    if (!rt.local.active or rt.local.request_len == 0) return false;
    if (rt.local.kind != K.open_app and rt.local.kind != K.focus) return false;
    if (rt.opts.simulate or !rt.hasApiKey()) return false;
    const cur_gen = moonwake.moonwake_current_gen(rt.engine);
    if (cur_gen != rt.local.gen) return false; // the person stopped or took over
    const tid = rt.local.task_id;
    var buf: [256]u8 = undefined;
    const n = rt.local.request_len;
    @memcpy(buf[0..n], rt.local.request[0..n]);
    if (!rt.tracker.escalate(tid, cur_gen, buf[0..n])) return false;
    rt.local.active = false;
    rt.local.from_task = false;
    rt.local.waiting_ax = false;
    rt.publishSnapshot();
    rt.emitf(.status, 0, "{s}; asking the model", .{reason});
    rt.startModel(buf[0..n], .task, tid, true);
    return true;
}

pub fn resolveLocal(rt: *Runtime) void {
    const K = intent.IntentKind;
    rt.local.waiting_ax = false;
    const q = rt.local.query[0..rt.local.query_len];
    var buf: [1024]u8 = undefined;
    var w = json.Writer.init(&buf);
    switch (rt.local.kind) {
        K.type_text => {
            const wid = rt.ax_copy[rt.lastAxIndex()].window_id;
            const tk: u32 = if (rt.bgInputEnabled(wid)) abi.ActionKind.bg_type else abi.ActionKind.type_text;
            return rt.localPropose(.{ .kind = tk, .window_id = wid, .text = .{ .ptr = q.ptr, .len = @intCast(q.len) } });
        },
        K.press_key => {
            const wid = rt.ax_copy[rt.lastAxIndex()].window_id;
            const kk: u32 = if (rt.bgInputEnabled(wid)) abi.ActionKind.bg_key else abi.ActionKind.key;
            return rt.localPropose(.{ .kind = kk, .window_id = wid, .arg = rt.local.arg });
        },
        K.scroll => {
            const wid = rt.ax_copy[rt.lastAxIndex()].window_id;
            const c = rt.targetCenter();
            const sk: u32 = if (rt.bgInputEnabled(wid)) abi.ActionKind.bg_scroll else abi.ActionKind.scroll;
            return rt.localPropose(.{ .kind = sk, .x = c[0], .y = c[1], .planned_at = rt.engine.seq, .window_id = wid, .arg = rt.local.arg });
        },
        K.list_windows => {
            const c = &rt.ax_copy[rt.lastAxIndex()];
            w.print("Focused: {s} — \"{s}\" ({d} elements)", .{ c.app[0..c.app_len], c.title[0..c.title_len], c.n });
            return rt.finishLocal(true, w.slice());
        },
        K.list_elements => {
            const c = &rt.ax_copy[rt.lastAxIndex()];
            var shown: usize = 0;
            for (c.nodes[0..c.n]) |*nd| {
                if (!moonwake.elements.Store.isInteractive(nd.role) or nd.label_len == 0) continue;
                w.print("{s}[{s}] ", .{ if (shown > 0) "· " else "", nd.label[0..nd.label_len] });
                shown += 1;
                if (shown == 30) break;
            }
            if (shown == 0) w.raw("No labelled controls in the focused window.");
            return rt.finishLocal(true, w.slice());
        },
        K.pick_candidate => {
            return rt.finishLocal(false, "No candidates pending.");
        },
        else => {},
    }
    // Spatial resolver first: supports relations ("Open right of Delta"), roles, and ambiguity refusal.
    if (rt.local.kind != K.find) {
        rt.desk_mu.lock();
        const dq = moonwake.resolve.parseQuery(q);
        const ans = if (!dq.bad) moonwake.resolve.resolveQuery(rt.desk_s.desk, &dq) else moonwake.resolve.Answer{ .status = .missing };
        var desk_id: u64 = 0;
        var desk_rect: abi.Rect = .{};
        var desk_win: u64 = 0;
        if (ans.status == .exact or ans.status == .likely) {
            if (rt.desk_s.desk.elem(ans.hit.slot)) |el| {
                desk_id = el.id;
                desk_rect = el.frame;
            }
            if (rt.desk_s.desk.win(ans.hit.win)) |wn| desk_win = wn.id;
        }
        rt.desk_mu.unlock();
        if (ans.status == .ambiguous) {
            w.print("Ambiguous \"{s}\" ({d} candidates) — be more specific.", .{ q, ans.n });
            return rt.finishLocal(false, w.slice());
        }
        if (desk_id != 0) {
            if (rt.engine.store.get(desk_id)) |el| {
                const cx = desk_rect.x + @divTrunc(desk_rect.w, 2);
                const cy = desk_rect.y + @divTrunc(desk_rect.h, 2);
                const actionable = moonwake.elements.Store.isInteractive(el.role) and el.role != mac.Role.text_field and el.role != mac.Role.text_area;
                var p: abi.Propose = .{ .target = desk_id, .planned_at = rt.engine.seq, .x = cx, .y = cy, .window_id = if (desk_win != 0) desk_win else rt.ax_copy[rt.lastAxIndex()].window_id };
                if (rt.local.kind == K.click and actionable) {
                    p.kind = abi.ActionKind.ax_press;
                } else {
                    p.kind = if (rt.local.kind == K.double_click) abi.ActionKind.double_click else abi.ActionKind.click;
                    p.arg = if (rt.local.kind == K.right_click) 1 else 0;
                }
                return rt.localPropose(p);
            }
        }
    }
    var matches: [9]moonwake.elements.Store.Match = undefined;
    const nm = rt.engine.store.matchQuery(q, &matches);
    if (nm == 0) {
        w.print("No element matches \"{s}\".", .{q});
        return rt.finishLocal(false, w.slice());
    }
    if (rt.local.kind == K.find) {
        w.print("{d} match(es):", .{nm});
        for (matches[0..nm], 0..) |mt, i| {
            const el = rt.engine.store.get(mt.id) orelse continue;
            w.print(" #{d} \"{s}\" at {d},{d}", .{ i + 1, el.label[0..el.label_len], mt.frame.x + @divTrunc(mt.frame.w, 2), mt.frame.y + @divTrunc(mt.frame.h, 2) });
        }
        return rt.finishLocal(true, w.slice());
    }
    // Ambiguity: two non-exact candidates with the same score → list them instead of guessing.
    if (nm > 1 and matches[0].exact == 0 and matches[1].score == matches[0].score) {
        w.print("Ambiguous \"{s}\":", .{q});
        for (matches[0..nm], 0..) |mt, i| {
            const el = rt.engine.store.get(mt.id) orelse continue;
            w.print(" #{d} \"{s}\"", .{ i + 1, el.label[0..el.label_len] });
        }
        w.raw(" — be more specific.");
        return rt.finishLocal(false, w.slice());
    }
    const m = matches[0];
    const cx = m.frame.x + @divTrunc(m.frame.w, 2);
    const cy = m.frame.y + @divTrunc(m.frame.h, 2);
    const el = rt.engine.store.get(m.id).?;
    const actionable = moonwake.elements.Store.isInteractive(el.role) and el.role != mac.Role.text_field and el.role != mac.Role.text_area;
    var p: abi.Propose = .{ .target = m.id, .planned_at = rt.engine.seq, .x = cx, .y = cy, .window_id = rt.ax_copy[rt.lastAxIndex()].window_id };
    if (rt.local.kind == K.click and actionable) {
        p.kind = abi.ActionKind.ax_press; // background-safe, verifiable; no pointer movement
    } else {
        p.kind = if (rt.local.kind == K.double_click) abi.ActionKind.double_click else abi.ActionKind.click;
        p.arg = if (rt.local.kind == K.right_click) 1 else 0;
    }
    rt.localPropose(p);
}

/// Decision thread: settles exactly the desk-step request `req` (0 = none). Waiters match on the request id, so a
/// stale or superseded step can never settle a newer call.
pub fn publishDeskResult(rt: *Runtime, req: u64, outcome: jobs.DeskOutcome) void {
    if (req == 0) return;
    rt.desk_result.store((req << 3) | @as(u64, @backingInt(outcome)), .release);
}
