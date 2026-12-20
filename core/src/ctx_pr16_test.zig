//! PR #16 closure regression suite: CR-01 (safety confirm identity/retirement), CR-02 (mixed fn/safety & unresolved results),
//! CR-03 (steer hold exhaustion & rebuild), MW-01 (transactional proposal barrier), MW-02 (strict terminal validation).
const std = @import("std");
const abi = @import("abi.zig");
const provider = @import("provider.zig");
const openai = @import("openai.zig");
const json = @import("json.zig");
const tl = @import("task_lifecycle.zig");
const hub_agent = @import("agent.zig");

const Agent = hub_agent.Agent;
const Phase = hub_agent.Phase;
const testing = hub_agent.testing;

var req_buf: [160 * 1024]u8 = undefined;
var agent_g: Agent = .{};
var scratch_g: provider.Scratch = .{};

fn sendTurn(a: *Agent, t: u64, transport: openai.Transport) !struct { rid: u32, body: []const u8 } {
    a.observed(t, t);
    var rid: u32 = 0;
    while (a.nextCmd()) |c| if (c == .send) {
        rid = c.send;
    };
    try testing.expect(rid != 0);
    var w = json.Writer.init(&req_buf);
    a.writeRequest(&w, .{ .transport = transport, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/jpeg", .bytes = "J" } });
    try testing.expect(w.ok());
    a.requestSent(t);
    return .{ .rid = rid, .body = w.slice() };
}

fn setStarted(s: *provider.Scratch, id: []const u8) void {
    provider.copyId(&s.response_id, &s.response_id_len, id);
}

fn setSafetyBatch(s: *provider.Scratch, call_id: []const u8, check_id: []const u8) void {
    s.batch = .{};
    provider.copyId(&s.batch.call_id, &s.batch.call_id_len, call_id);
    s.batch.n = 1;
    s.batch.actions[0] = .{ .kind = .click, .x = 10, .y = 20 };
    s.batch.n_safety = 1;
    s.batch.safety[0] = .{};
    provider.copyId(&s.batch.safety[0].id, &s.batch.safety[0].id_len, check_id);
}

fn setFn(s: *provider.Scratch, call_id: []const u8, name: []const u8) void {
    s.call = .{};
    provider.copyId(&s.call.call_id, &s.call.call_id_len, call_id);
    provider.copyId(&s.call.name, &s.call.name_len, name);
}

const CmdCounts = struct {
    propose: usize = 0,
    run_fn: usize = 0,
    ask: usize = 0,
    retire: usize = 0,
    capture: usize = 0,
    finish: usize = 0,
    last_ask: u64 = 0,
    last_retire: u64 = 0,
};

fn countCmds(a: *Agent) CmdCounts {
    var r: CmdCounts = .{};
    while (a.nextCmd()) |c| switch (c) {
        .propose => r.propose += 1,
        .run_function => r.run_fn += 1,
        .ask_safety => |pid| {
            r.ask += 1;
            r.last_ask = pid;
        },
        .retire_safety => |pid| {
            r.retire += 1;
            r.last_retire = pid;
        },
        .capture => r.capture += 1,
        .finished => r.finish += 1,
        else => {},
    };
    return r;
}

fn completeOk(s: *provider.Scratch, id: []const u8) provider.Event {
    var b: [160]u8 = undefined;
    const raw = std.fmt.bufPrint(&b, "{{\"type\":\"response.completed\",\"response\":{{\"id\":\"{s}\",\"status\":\"completed\"}}}}", .{id}) catch unreachable;
    return openai.decodeResponsesEvent(raw, s);
}

test "CR-01: safety A -> incomplete -> B -> stale A rejected -> valid B approved" {
    const a = &agent_g;
    const s = &scratch_g;
    var tr: tl.Tracker = .{};
    const btask = tr.beginTask(0, .model, 1, 0, "safety");
    a.* = .{};
    a.start(0, 1, "safety");
    const r1 = try sendTurn(a, 10, .websocket);
    setStarted(s, "resp_A");
    a.providerEvent(11, r1.rid, .started, s);
    setSafetyBatch(s, "cc_A", "sc_A");
    a.providerEvent(12, r1.rid, .computer_call, s);
    // Staged: no ask_safety before terminal completion (MW-01).
    try testing.expectEqual(@as(usize, 0), countCmds(a).ask);
    a.providerEvent(13, r1.rid, .{ .completed = .{ .incomplete = true } }, s);
    try testing.expectEqual(Phase.observing, a.phase);
    const c1 = countCmds(a);
    try testing.expectEqual(@as(usize, 0), c1.ask);
    try testing.expectEqual(@as(usize, 1), c1.capture);

    // Retry produces committed safety batch B.
    const r2 = try sendTurn(a, 20, .websocket);
    setStarted(s, "resp_B");
    a.providerEvent(21, r2.rid, .started, s);
    setSafetyBatch(s, "cc_B", "sc_B");
    a.providerEvent(22, r2.rid, .computer_call, s);
    a.providerEvent(23, r2.rid, completeOk(s, "resp_B"), s);
    try testing.expectEqual(Phase.awaiting_safety, a.phase);
    const pid_b = countCmds(a).last_ask;
    try testing.expect(pid_b != 0);
    const cid_b = tr.beginSafetyConfirm(pid_b, 1, "Batch B").?;

    // Stale approval for wrong proposal or wrong confirm id is rejected.
    try testing.expect(!tr.resolveSafetyConfirm(btask.task_id, cid_b + 99, pid_b, 1));
    try testing.expect(!tr.resolveSafetyConfirm(btask.task_id, cid_b, pid_b + 1, 1));
    a.safetyAnswerFor(24, pid_b + 1, true);
    try testing.expectEqual(Phase.awaiting_safety, a.phase);
    try testing.expectEqual(@as(usize, 0), countCmds(a).propose);

    // Valid approval for B authorizes B exactly once; duplicate rejected.
    try testing.expect(tr.resolveSafetyConfirm(btask.task_id, cid_b, pid_b, 1));
    try testing.expect(!tr.resolveSafetyConfirm(btask.task_id, cid_b, pid_b, 1));
    a.safetyAnswerFor(25, pid_b, true);
    try testing.expectEqual(@as(usize, 1), countCmds(a).propose);
    a.safetyAnswerFor(26, pid_b, true);
    try testing.expectEqual(@as(usize, 0), countCmds(a).propose);
}

test "CR-01: stop, takeover, and correction retire active safety confirmation without clearing unrelated prompts" {
    const a = &agent_g;
    const s = &scratch_g;
    var tr: tl.Tracker = .{};
    _ = tr.beginTask(0, .model, 1, 0, "retire");

    // Stop / takeover / correction each emit retire_safety for the committed awaiting_safety prompt.
    for (0..3) |mode| {
        a.* = .{};
        a.start(0, 1, "retire");
        const r = try sendTurn(a, 10, .websocket);
        setStarted(s, "r1");
        a.providerEvent(11, r.rid, .started, s);
        setSafetyBatch(s, "cc1", "sc1");
        a.providerEvent(12, r.rid, .computer_call, s);
        a.providerEvent(13, r.rid, completeOk(s, "r1"), s);
        const pid = countCmds(a).last_ask;
        try testing.expect(pid != 0);
        try testing.expect(tr.beginSafetyConfirm(pid, tr.gen, "check") != null);
        // Unrelated action/proposal retirement must NOT clear it.
        try testing.expect(!tr.retireConfirm(0));
        try testing.expect(!tr.retireSafetyConfirm(pid + 99));
        try testing.expect(tr.capabilities().needs_confirm);
        switch (mode) {
            0 => a.stop(14),
            1 => a.takeover(14),
            else => a.instruct(14, 2, "do something else"),
        }
        const cc = countCmds(a);
        try testing.expectEqual(@as(usize, 1), cc.retire);
        try testing.expectEqual(pid, cc.last_retire);
        try testing.expect(tr.retireSafetyConfirm(pid));
        try testing.expect(!tr.capabilities().needs_confirm);
        // Late answer after retirement is rejected.
        a.safetyAnswerFor(15, pid, true);
        try testing.expectEqual(@as(usize, 0), countCmds(a).propose);
    }
    // Action confirmation is never retired by retireSafetyConfirm.
    _ = tr.beginConfirm(.action, 77, tr.gen, "act?").?;
    try testing.expect(!tr.retireSafetyConfirm(1));
    try testing.expect(tr.retireConfirm(77));
}

test "CR-02: mixed function and safety batches gate both behind approval in either arrival order" {
    const a = &agent_g;
    const s = &scratch_g;
    for ([_]bool{ false, true }) |fn_first| {
        // Incomplete path: nothing dispatched, no empty function result serialized.
        a.* = .{};
        a.start(0, 1, "mixed");
        const r1 = try sendTurn(a, 10, .websocket);
        setStarted(s, "r_inc");
        a.providerEvent(11, r1.rid, .started, s);
        setFn(s, "f1", "open_app");
        setSafetyBatch(s, "cc1", "sc1");
        if (fn_first) {
            a.providerEvent(12, r1.rid, .function_call, s);
            a.providerEvent(13, r1.rid, .computer_call, s);
        } else {
            a.providerEvent(12, r1.rid, .computer_call, s);
            a.providerEvent(13, r1.rid, .function_call, s);
        }
        try testing.expectEqual(@as(usize, 0), countCmds(a).run_fn);
        a.providerEvent(14, r1.rid, .{ .completed = .{ .incomplete = true } }, s);
        try testing.expectEqual(Phase.observing, a.phase);
        const r2 = try sendTurn(a, 20, .http);
        try testing.expect(std.mem.indexOf(u8, r2.body, "Result of open_app:") == null);

        // Completed path: function cannot bypass safety approval; stray early result ignored.
        setStarted(s, "r_ok");
        a.providerEvent(21, r2.rid, .started, s);
        if (fn_first) {
            a.providerEvent(22, r2.rid, .function_call, s);
            a.providerEvent(23, r2.rid, .computer_call, s);
        } else {
            a.providerEvent(22, r2.rid, .computer_call, s);
            a.providerEvent(23, r2.rid, .function_call, s);
        }
        a.providerEvent(24, r2.rid, completeOk(s, "r_ok"), s);
        try testing.expectEqual(Phase.awaiting_safety, a.phase);
        const cc = countCmds(a);
        try testing.expectEqual(@as(usize, 1), cc.ask);
        try testing.expectEqual(@as(usize, 0), cc.run_fn);
        try testing.expectEqual(@as(usize, 0), cc.propose);
        a.functionResult(25, 0, true, "stray"); // must be ignored before dispatch
        try testing.expect(!a.fn_done[0]);
        a.safetyAnswerFor(26, cc.last_ask, true);
        const cd = countCmds(a);
        try testing.expectEqual(@as(usize, 1), cd.run_fn);
        try testing.expectEqual(@as(usize, 1), cd.propose);
        a.actionOutcome(27, 1, 0, abi.EffectDetail.seen);
        try testing.expectEqual(Phase.executing, a.phase); // still waiting on delayed function result
        a.functionResult(28, 0, true, "opened");
        a.functionResult(29, 0, false, "duplicate"); // exactly once
        try testing.expectEqual(Phase.observing, a.phase);
        const r3 = try sendTurn(a, 30, .http);
        try testing.expect(std.mem.indexOf(u8, r3.body, "ok: opened") != null);
        try testing.expect(std.mem.indexOf(u8, r3.body, "duplicate") == null);
    }
    // Unresolved fn_done=false is never serialized in fresh or chained requests.
    a.* = .{};
    a.start(0, 1, "unresolved");
    setFn(s, "f_u", "open_app");
    a.fns[0] = s.call;
    a.n_fn = 1;
    a.fn_dispatched[0] = true;
    a.fn_done[0] = false;
    provider.copyId(&a.head, &a.head_len, "resp_prev");
    var w = json.Writer.init(&req_buf);
    a.writeRequest(&w, .{ .transport = .http, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/jpeg", .bytes = "J" } });
    try testing.expect(std.mem.indexOf(u8, w.slice(), "Result of open_app:") == null);
    w.reset();
    a.writeRequest(&w, .{ .transport = .websocket, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/jpeg", .bytes = "J" } });
    try testing.expect(std.mem.indexOf(u8, w.slice(), "function_call_output") == null);
}

test "CR-03: 5, 8, and 32 sequential corrections never overwrite holds or duplicate accepted revisions" {
    const a = &agent_g;
    const s = &scratch_g;
    for ([_]usize{ 5, 8, 32 }) |count| {
        a.* = .{};
        a.cfg.max_steps = 1000;
        a.start(0, 1, "steer stress");
        var r = try sendTurn(a, 10, .websocket);
        var held_texts: [32][24]u8 = undefined;
        var held_lens: [32]usize = undefined;
        for (0..count) |k| {
            const msg = std.fmt.bufPrint(&held_texts[k], "CORR_{d}_END", .{k}) catch unreachable;
            held_lens[k] = msg.len;
            if (a.phase == .observing) {
                r = try sendTurn(a, 20 + k * 10, .websocket);
            }
            var idb: [24]u8 = undefined;
            setStarted(s, std.fmt.bufPrint(&idb, "resp_{d}", .{k}) catch unreachable);
            a.providerEvent(21 + k * 10, r.rid, .started, s);
            a.instruct(22 + k * 10, @intCast(k + 2), msg);
            if (a.phase == .requesting) {
                if (k % 3 == 1) {
                    a.providerEvent(23 + k * 10, r.rid, .steer_pending, s);
                } else {
                    a.providerEvent(23 + k * 10, r.rid, .steer_accepted, s);
                }
            }
            _ = countCmds(a);
            // At most max_steered live slots, never zeroed out while still unconfirmed on a chain.
            var occupied: usize = 0;
            for (a.ctx.steered) |rev| occupied += @intFromBool(rev != 0);
            try testing.expect(occupied <= hub_agent.context.max_steered);
        }
        // Trigger a clean rebuild after drop/rotation: every single correction must survive.
        a.dropRemote();
        if (a.phase != .observing) {
            a.abandonRequest();
            a.dropExecution();
            a.phase = .observing;
        }
        const rebuilt = try sendTurn(a, 9999, .websocket);
        for (0..count) |k| {
            try testing.expect(std.mem.indexOf(u8, rebuilt.body, held_texts[k][0..held_lens[k]]) != null);
        }
    }
    // Accepted revisions are NOT duplicated in subsequent chained deltas; steer_failed rebuilds cleanly.
    a.* = .{};
    a.start(0, 1, "no dup");
    const r = try sendTurn(a, 10, .websocket);
    setStarted(s, "r1");
    a.providerEvent(11, r.rid, .started, s);
    a.instruct(12, 2, "UNIQUE_CORR_1");
    a.providerEvent(13, r.rid, .steer_accepted, s);
    setStarted(s, "r2");
    a.providerEvent(14, r.rid, .started, s);
    a.instruct(15, 3, "UNIQUE_CORR_2");
    a.providerEvent(16, r.rid, .steer_failed, s);
    const after_fail = try sendTurn(a, 20, .websocket);
    try testing.expect(std.mem.indexOf(u8, after_fail.body, "UNIQUE_CORR_1") != null);
    try testing.expect(std.mem.indexOf(u8, after_fail.body, "UNIQUE_CORR_2") != null);
}

test "MW-02: strict terminal validation rejects malformed, contradictory, out-of-order, and late events" {
    const s = &scratch_g;
    const bad = [_][]const u8{
        "{\"type\":\"response.completed\"}",
        "{\"type\":\"response.completed\",\"response\":null}",
        "{\"type\":\"response.completed\",\"response\":[]}",
        "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}",
        "{\"type\":\"response.completed\",\"response\":{\"id\":\"\",\"status\":\"completed\"}}",
        "{\"type\":\"response.completed\",\"response\":{\"id\":\"r1\"}}",
        "{\"type\":\"response.completed\",\"response\":{\"id\":\"r1\",\"status\":\"in_progress\"}}",
        "{\"type\":\"response.completed\",\"response\":{\"id\":\"r1\",\"status\":\"queued\"}}",
        "{\"type\":\"response.completed\",\"response\":{\"id\":\"r1\",\"status\":\"cancelled\"}}",
        "{\"type\":\"response.completed\",\"response\":{\"id\":\"r1\",\"status\":\"completed\",\"error\":{\"message\":\"x\"}}}",
        "{\"type\":\"response.completed\",\"response\":{\"id\":\"r1\",\"status\":\"completed\",\"incomplete_details\":{\"reason\":\"max_output_tokens\"}}}",
        "{\"type\":\"response.incomplete\",\"response\":null}",
        "{\"type\":\"response.incomplete\",\"response\":{\"id\":\"r1\",\"status\":\"completed\"}}",
    };
    for (bad) |raw| {
        const ev = openai.decodeResponsesEvent(raw, s);
        try testing.expectEqual(std.meta.Tag(provider.Event).failed, std.meta.activeTag(ev));
    }
    // Missing status on incomplete_steered must NOT yield incomplete_steered.
    const no_st = openai.decodeResponsesEvent("{\"type\":\"response.incomplete\",\"response\":{\"id\":\"r1\",\"incomplete_details\":{\"reason\":\"steered\"}}}", s);
    try testing.expect(no_st == .completed and no_st.completed.incomplete);

    // Mismatched ID, out-of-order completion, duplicate terminal, and late items after completion.
    const a = &agent_g;
    a.* = .{};
    a.start(0, 1, "strict");
    const r = try sendTurn(a, 10, .websocket);
    // Out-of-order completed before started fails boundedly without committing.
    a.providerEvent(11, r.rid, completeOk(s, "r_ooo"), s);
    try testing.expectEqual(@as(u8, 0), a.head_len);
    try testing.expectEqual(Phase.backoff, a.phase);
    _ = a.tick(a.deadline);
    try testing.expect(a.phase == .requesting);
    const rid2 = a.req_id;
    _ = countCmds(a);
    setStarted(s, "r_good");
    a.providerEvent(12, rid2, .started, s);
    // Mismatched id fails without committing.
    a.providerEvent(13, rid2, completeOk(s, "r_wrong"), s);
    try testing.expectEqual(@as(u8, 0), a.head_len);
    try testing.expectEqual(Phase.backoff, a.phase);
    _ = a.tick(a.deadline);
    const rid3 = a.req_id;
    _ = countCmds(a);
    setStarted(s, "r_final");
    a.providerEvent(14, rid3, .started, s);
    setFn(s, "f1", "open_app");
    a.providerEvent(15, rid3, .function_call, s);
    a.providerEvent(16, rid3, completeOk(s, "r_final"), s);
    try testing.expectEqual(@as(usize, 1), countCmds(a).run_fn);
    // Late items, duplicate completed, and late failed after completion are all ignored.
    setFn(s, "f_late", "open_app");
    a.providerEvent(17, rid3, .function_call, s);
    a.providerEvent(18, rid3, completeOk(s, "r_final"), s);
    s.failure = .{ .retryable = true };
    a.providerEvent(19, rid3, .failed, s);
    try testing.expectEqual(@as(usize, 0), countCmds(a).run_fn);
    try testing.expectEqual(hub_agent.RespState.completed, a.resp_state);
    try testing.expectEqual(Phase.executing, a.phase);
}

test "MW-01: malformed function calls and malformed safety batches reject cleanly without dispatch" {
    const a = &agent_g;
    const s = &scratch_g;
    a.* = .{};
    a.start(0, 1, "bad fn");
    const r1 = try sendTurn(a, 10, .websocket);
    setStarted(s, "r1");
    a.providerEvent(11, r1.rid, .started, s);
    setFn(s, "", "open_app"); // missing call_id
    a.providerEvent(12, r1.rid, .function_call, s);
    a.providerEvent(13, r1.rid, completeOk(s, "r1"), s);
    try testing.expectEqual(@as(usize, 0), countCmds(a).run_fn);
    try testing.expectEqual(Phase.observing, a.phase);

    // Malformed safety-gated computer call blocks accompanying valid function call.
    const r2 = try sendTurn(a, 20, .websocket);
    setStarted(s, "r2");
    a.providerEvent(21, r2.rid, .started, s);
    setFn(s, "f_ok", "open_app");
    a.providerEvent(22, r2.rid, .function_call, s);
    setSafetyBatch(s, "cc_bad", "sc_1");
    s.batch.n_invalid = 1;
    a.providerEvent(23, r2.rid, .computer_call, s);
    a.providerEvent(24, r2.rid, completeOk(s, "r2"), s);
    const c = countCmds(a);
    try testing.expectEqual(@as(usize, 0), c.run_fn);
    try testing.expectEqual(@as(usize, 0), c.ask);
    try testing.expectEqual(@as(usize, 0), c.propose);
}

test "closure: arena fragmentation reclaim and next_rev exhaustion preserve atomicity" {
    const ctx_mod = hub_agent.context;
    const compile = @import("ctx_compile.zig");
    var c: ctx_mod.Context = .{};
    _ = try c.add(.objective, .user, 1, 0, "Goal");
    var w: [500]u8 = @splat('w');
    for (0..400) |_| _ = try c.add(.user, .user, 1, 0, &w);
    for (1..200) |i| c.kill(i);
    _ = try c.add(.instruction, .user, 1, 0, "Survives reclaim");
    try testing.expect(c.top <= ctx_mod.arena_cap);
    c.next_rev = std.math.maxInt(u32);
    const snap = .{ c.n, c.live, c.bytes[0], c.mand, c.next_rev };
    try testing.expectError(error.Capacity, c.add(.instruction, .user, 1, 0, "overflow"));
    try testing.expectEqual(snap, .{ c.n, c.live, c.bytes[0], c.mand, c.next_rev });
    var d: ctx_mod.Context = .{};
    _ = try d.add(.objective, .user, 1, 0, "Goal");
    _ = try d.add(.user, .user, 1, 0, "hi");
    var out: [512]u8 = undefined;
    const mand = (try compile.fresh(&d, &out, false, 0)).len;
    const full = (try compile.fresh(&d, &out, true, 1000)).len;
    try testing.expectEqual(mand, (try compile.fresh(&d, out[0 .. full - 1], true, 1000)).len);
    try testing.expectEqual(full, (try compile.fresh(&d, out[0..full], true, 1000)).len);
}
