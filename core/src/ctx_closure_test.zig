//! Closure regressions: incomplete responses, atomic insertion, boundary arithmetic, capacity agreement,
//! steering, uncertain effects and admission against the serialized request.
const std = @import("std");
const abi = @import("abi.zig");
const provider = @import("provider.zig");
const openai = @import("openai.zig");
const json = @import("json.zig");
const budget = @import("ctx_budget.zig");
const compile = @import("ctx_compile.zig");
const agent_test = @import("agent_test.zig");
const hub_agent = @import("agent.zig");

const Agent = hub_agent.Agent;
const Context = hub_agent.context.Context;
const ctx_mod = hub_agent.context;
const testing = hub_agent.testing;
const expectCmd = agent_test.expectCmd;

var buf: [160 * 1024]u8 = undefined;
var agent_g: Agent = .{};
var scratch_g: provider.Scratch = .{};

fn drainAll(a: *Agent) void {
    while (a.nextCmd()) |_| {}
}

/// Observes, admits and writes the request of the pending step; returns its request id and body.
fn send(a: *Agent, t: u64, transport: openai.Transport) !struct { rid: u32, body: []const u8 } {
    a.observed(t, t);
    var rid: u32 = 0;
    while (a.nextCmd()) |c| if (c == .send) {
        rid = c.send;
    };
    try testing.expect(rid != 0);
    var w = json.Writer.init(&buf);
    a.writeRequest(&w, .{ .transport = transport, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/jpeg", .bytes = "J" } });
    try testing.expect(w.ok());
    a.requestSent(t);
    return .{ .rid = rid, .body = w.slice() };
}

fn started(s: *provider.Scratch, id: []const u8) void {
    provider.copyId(&s.response_id, &s.response_id_len, id);
}

fn fnCall(s: *provider.Scratch, name: []const u8) void {
    s.call = .{};
    @memcpy(s.call.name[0..name.len], name);
    s.call.name_len = @intCast(name.len);
    s.call.call_id_len = 1;
    s.call.call_id[0] = 'c';
}

fn countKind(c: *const Context, kind: ctx_mod.Kind) usize {
    var n: usize = 0;
    for (c.recs[0..c.n]) |r| n += @intFromBool(r.state == .active and r.kind == kind);
    return n;
}

test "closure: an incomplete response commits nothing, is never done and retries are bounded" {
    const a = &agent_g;
    const s = &scratch_g;
    a.* = .{};
    a.start(0, 1, "Tidy the desktop");
    var guard: u32 = 0;
    while (a.phase != .idle) : (guard += 1) {
        try testing.expect(guard < 10);
        const r = try send(a, 10 + guard, .websocket);
        started(s, "resp_x");
        a.providerEvent(11, r.rid, .started, s);
        a.providerEvent(12, r.rid, .{ .message = "All done." }, s);
        const remote = a.ctx.remote_rev;
        a.providerEvent(13, r.rid, .{ .completed = .{ .input_tokens = 50, .output_tokens = 9, .incomplete = true } }, s);
        try testing.expectEqual(@as(u8, 0), a.head_len);
        try testing.expectEqual(remote, a.ctx.remote_rev);
        try testing.expectEqual(@as(usize, 0), countKind(&a.ctx, .assistant));
        try testing.expect(a.outcome != .done);
        if (a.phase != .idle) try testing.expectEqual(hub_agent.Phase.observing, a.phase);
    }
    try testing.expectEqual(hub_agent.Outcome.failed, a.outcome);
    try testing.expectEqual(@as(u32, 4), a.step); // first attempt plus max_retries
}

test "closure: staged calls before an incomplete cut-off are discarded without dispatch or replay" {
    const a = &agent_g;
    const s = &scratch_g;
    a.* = .{};
    a.start(0, 1, "Press Save");
    const r = try send(a, 10, .websocket);
    started(s, "resp_y");
    a.providerEvent(11, r.rid, .started, s);
    fnCall(s, "press_element");
    s.call.args_len = 0;
    a.providerEvent(12, r.rid, .function_call, s);
    var early: u32 = 0;
    while (a.nextCmd()) |c| early += @intFromBool(c == .run_function or c == .propose);
    try testing.expectEqual(@as(u32, 0), early);
    a.providerEvent(14, r.rid, .{ .completed = .{ .incomplete = true } }, s);
    try testing.expectEqual(hub_agent.Phase.observing, a.phase);
    try testing.expectEqual(@as(usize, 0), countKind(&a.ctx, .tool_result));
    var sends: u32 = 0;
    while (a.nextCmd()) |c| sends += @intFromBool(c == .send or c == .propose or c == .run_function);
    try testing.expectEqual(@as(u32, 0), sends);
}

test "closure: a call with a malformed part is not executed at all; an incomplete call item is ignored" {
    const a = &agent_g;
    const s = &scratch_g;
    a.* = .{};
    a.start(0, 1, "Click");
    const r = try send(a, 10, .http);
    started(s, "resp_m");
    a.providerEvent(10, r.rid, .started, s);
    s.batch = .{};
    s.batch.n = 1;
    provider.copyId(&s.batch.call_id, &s.batch.call_id_len, "cc_m");
    s.batch.actions[0] = .{ .kind = .click, .x = 5, .y = 6 };
    s.batch.n_invalid = 1;
    a.providerEvent(11, r.rid, .computer_call, s);
    a.providerEvent(12, r.rid, .{ .completed = .{} }, s);
    while (a.nextCmd()) |c| try testing.expect(c != .propose);
    const ev = openai.decodeResponsesEvent("{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"function_call\",\"status\":\"incomplete\",\"name\":\"open_app\",\"call_id\":\"c\"}}", s);
    try testing.expect(ev == .ignored);
}

test "closure: protected insertion is atomic across quota and slot exhaustion; revisions are not reused" {
    var c: Context = .{};
    var text: [1000]u8 = @splat('p');
    while (true) _ = c.add(.instruction, .user, 1, 0, text[0..900]) catch break;
    const snap = .{ c.n, c.live, c.bytes[0], c.toks[0], c.mand, c.next_rev, c.top };
    var big: [5000]u8 = @splat('q');
    try testing.expectError(error.Capacity, c.add(.correction, .user, 1, 0, &big));
    try testing.expectEqual(snap, .{ c.n, c.live, c.bytes[0], c.toks[0], c.mand, c.next_rev, c.top });
    // exact fit and +-1 at the mandatory cap
    const room = ctx_mod.mandatory_cap - c.mand - ctx_mod.render_overhead;
    try testing.expectError(error.Capacity, c.add(.instruction, .user, 1, 0, text[0 .. room + 1]));
    try testing.expectEqual(snap, .{ c.n, c.live, c.bytes[0], c.toks[0], c.mand, c.next_rev, c.top });
    const rev = try c.add(.instruction, .user, 1, 0, text[0..room]);
    try testing.expectEqual(snap[5], rev);
    try testing.expectEqual(ctx_mod.mandatory_cap, c.mand);
    try testing.expectError(error.Capacity, c.add(.instruction, .user, 1, 0, "x"));
    // slots: many tiny records, then a multi-chunk record that needs more slots than remain
    var d: Context = .{};
    for (0..ctx_mod.max_recs - 2) |_| _ = try d.add(.decision, .user, 1, 0, "d");
    const before = .{ d.n, d.live, d.next_rev, d.mand };
    try testing.expectError(error.Capacity, d.add(.instruction, .user, 1, 0, big[0..3000]));
    try testing.expectEqual(before, .{ d.n, d.live, d.next_rev, d.mand });
    _ = try d.add(.instruction, .user, 1, 0, "fits");
}

test "closure: bytes that are not UTF-8 terminate chunking and keep exact accounting" {
    var c: Context = .{};
    const bad: [3000]u8 = @splat(0x80);
    _ = try c.add(.instruction, .user, 1, 0, &bad);
    var total: usize = 0;
    for (c.recs[0..c.n]) |r| total += r.len;
    try testing.expectEqual(@as(usize, 3000), total);
    try testing.expectEqual(@as(u32, 3000), c.bytes[0]);
}

test "closure: compile is exact at every buffer size around the mandatory and history boundaries" {
    var c: Context = .{};
    _ = try c.add(.objective, .user, 1, 0, "Goal");
    _ = try c.add(.correction, .user, 1, 0, "Use green.");
    for (0..6) |i| {
        var b: [24]u8 = undefined;
        _ = try c.add(.user, .user, 1, 0, std.fmt.bufPrint(&b, "message {d}", .{i}) catch unreachable);
    }
    _ = try c.add(.user, .screen, 1, 0, "screen words");
    var big: [4096]u8 = undefined;
    const need = (try compile.fresh(&c, &big, false, 0)).len;
    const full = (try compile.fresh(&c, &big, true, 100_000)).len;
    try testing.expect(full > need);
    var small: [4096]u8 = undefined;
    try testing.expectError(error.Capacity, compile.fresh(&c, small[0 .. need - 1], true, 100_000));
    for (need..full + 2) |n| {
        const r = try compile.fresh(&c, small[0..n], true, 100_000);
        try testing.expect(r.len <= n and r.len >= need);
        try testing.expect(std.mem.startsWith(u8, small[0..r.len], "Task: Goal"));
        try testing.expect(std.mem.indexOf(u8, small[0..r.len], "Use green.") != null);
        try testing.expect(std.unicode.utf8ValidateSlice(small[0..r.len]));
    }
}

test "closure: protected state stored up to the cap is dispatched in every transport; maximal tails fit" {
    const a = &agent_g;
    a.* = .{};
    a.start(0, 1, "Keep everything tidy");
    var text: [1000]u8 = @splat('p');
    while (true) _ = a.ctx.add(.instruction, .user, 1, 0, &text) catch break;
    a.ctx.clear();
    _ = try a.ctx.add(.objective, .user, 1, 0, "Keep everything tidy");
    while (true) _ = a.ctx.add(.correction, .user, 1, 0, text[0..997]) catch break;
    // every tail part at its maximum: notes, four function results, four acknowledged safety checks
    var filler: [400]u8 = @splat('n');
    for (0..8) |_| a.addNote("", &filler);
    for (0..4) |i| {
        a.fns[i] = .{};
        a.fns[i].name_len = 64;
        @memset(&a.fns[i].name, 'f');
        a.fn_out_len[i] = 512;
        @memset(&a.fn_out[i], 'o');
        a.fn_done[i] = true;
        a.acked[i] = .{};
        a.acked[i].message_len = 256;
        @memset(&a.acked[i].message, 'm');
    }
    a.n_fn = 4;
    a.n_acked = 4; // 4 * 64 overflowed the u8 product the admission arithmetic used
    a.step = 3;
    try testing.expectEqual(Agent.Verdict.ok, a.admit(.{ .transport = .http, .instructions = "i", .image_bytes = 1, .map_bytes = 4096 }));
    var w = json.Writer.init(&buf);
    a.writeRequest(&w, .{ .transport = .http, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/jpeg", .bytes = "J" } });
    try testing.expect(w.ok());
    try testing.expect(!a.cap_fault);
    try testing.expect(std.mem.indexOf(u8, w.slice(), "The user approved these safety checks") != null);
}

test "closure: an accepted mid-turn steer is not sent a second time" {
    const a = &agent_g;
    const s = &scratch_g;
    a.* = .{};
    a.start(0, 1, "Write the report");
    var r = try send(a, 10, .websocket);
    started(s, "resp_1");
    a.providerEvent(11, r.rid, .started, s);
    fnCall(s, "press_element");
    a.providerEvent(12, r.rid, .function_call, s);
    a.providerEvent(13, r.rid, .{ .completed = .{ .input_tokens = 100, .output_tokens = 5 } }, s);
    a.functionResult(14, 0, true, "ok");
    drainAll(a);
    r = try send(a, 20, .websocket);
    started(s, "resp_2");
    a.providerEvent(21, r.rid, .started, s);
    a.instruct(22, 2, "Use green.");
    try testing.expect((try expectCmd(a, .steer)).steer == r.rid);
    a.providerEvent(23, r.rid, .steer_accepted, s);
    fnCall(s, "press_element");
    a.providerEvent(24, r.rid, .function_call, s);
    a.providerEvent(25, r.rid, .{ .completed = .{ .input_tokens = 200, .output_tokens = 5 } }, s);
    a.functionResult(26, 0, true, "ok");
    drainAll(a);
    const next = try send(a, 30, .websocket);
    try testing.expect(std.mem.indexOf(u8, next.body, "previous_response_id") != null);
    try testing.expect(std.mem.indexOf(u8, next.body, "Use green.") == null);
    try testing.expect(a.ctx.latest(.correction) != null); // still an active constraint for any rebuild
}

test "closure: an uncertain effect is retired only by verified evidence; unresolved ones stay protected" {
    const a = &agent_g;
    const s = &scratch_g;
    a.* = .{};
    a.start(0, 1, "Click Save");
    const r = try send(a, 10, .http);
    started(s, "resp_u");
    a.providerEvent(10, r.rid, .started, s);
    s.batch = .{};
    s.batch.n = 2;
    provider.copyId(&s.batch.call_id, &s.batch.call_id_len, "cc_u");
    s.batch.actions[0] = .{ .kind = .click, .x = 5, .y = 6 };
    s.batch.actions[1] = .{ .kind = .click, .x = 7, .y = 8 };
    a.providerEvent(11, r.rid, .computer_call, s);
    a.providerEvent(11, r.rid, .{ .completed = .{} }, s);
    var ids: [2]u64 = undefined;
    var n: usize = 0;
    while (a.nextCmd()) |c| if (c == .propose and n < 2) {
        ids[n] = c.propose.action_id;
        n += 1;
    };
    try testing.expectEqual(@as(usize, 2), n);
    a.actionPosted(ids[0]);
    a.actionPosted(ids[1]);
    a.takeover(12);
    try testing.expectEqual(@as(usize, 2), countKind(&a.ctx, .uncertain));
    a.actionOutcome(13, ids[0], 0, abi.EffectDetail.seen);
    try testing.expectEqual(@as(usize, 1), countKind(&a.ctx, .uncertain)); // only the verified one is retired
    try testing.expectEqual(@as(usize, 1), countKind(&a.ctx, .superseded));
    a.actionOutcome(14, ids[0], 0, abi.EffectDetail.seen); // duplicate evidence changes nothing
    try testing.expectEqual(@as(usize, 1), countKind(&a.ctx, .uncertain));
    try testing.expect(a.ctx.latest(.objective) != null);
}

test "closure: admission states an undeclared window, verifies the serialized request and tags the bound" {
    const a = &agent_g;
    a.* = .{};
    a.start(0, 1, "Open Notes");
    const r = try send(a, 10, .http);
    _ = r;
    var noted = false;
    while (a.nextCmd()) |c| {
        if (c == .note and std.mem.indexOf(u8, c.note.text, "not configured") != null) noted = true;
    }
    try testing.expect(noted);
    try testing.expect(a.plan.guaranteed);
    var b: Agent = .{};
    b.cfg.limits = budget.forWindow(1_000_000, 0, 0);
    b.start(0, 1, "Open Notes");
    _ = try send(&b, 10, .http);
    while (b.nextCmd()) |c| try testing.expect(!(c == .note and std.mem.indexOf(u8, c.note.text, "not configured") != null));
    // a window too small for the serialized request is refused before dispatch
    var t: Agent = .{};
    t.cfg.limits = .{ .context_window = 1_500, .reserved_output = 300, .safety_margin = 100, .max_output = 0, .image_tokens = 100, .declared = true };
    t.start(0, 1, "Open Notes");
    t.observed(1, 1);
    drainAll(&t);
    var w = json.Writer.init(&buf);
    t.writeRequest(&w, .{ .transport = .http, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/jpeg", .bytes = "J" } });
    try testing.expect(!w.ok());
    try testing.expect(t.cap_fault);
    // 6x JSON escaping passes admit's raw estimate yet is caught by verifySerialized on the real serialized bytes
    var t2: Agent = .{};
    t2.cfg.limits = .{ .context_window = 3_000, .reserved_output = 300, .safety_margin = 100, .max_output = 0, .image_tokens = 100, .declared = true };
    t2.start(0, 1, "Open Notes");
    t2.observed(1, 1);
    drainAll(&t2);
    const ctrl: [600]u8 = @splat(0x01);
    try testing.expectEqual(Agent.Verdict.ok, t2.admit(.{ .transport = .http, .instructions = "i", .image_bytes = 1, .map_bytes = ctrl.len }));
    var w2 = json.Writer.init(&buf);
    t2.writeRequest(&w2, .{ .transport = .http, .model = "m", .instructions = "i", .context = &ctrl, .screenshot = .{ .mime = "image/jpeg", .bytes = "J" } });
    try testing.expect(!w2.ok());
    try testing.expect(t2.cap_fault);
}

test "closure: incomplete decode, awaiting_safety discard, malformed+safety, failure uncertainty and multi-steer" {
    const a = &agent_g;
    const s = &scratch_g;
    // response.incomplete without a response object must still be incomplete; incomplete message items ignored
    const inc_no_resp = openai.decodeResponsesEvent("{\"type\":\"response.incomplete\"}", s);
    try testing.expect(inc_no_resp == .completed and inc_no_resp.completed.incomplete);
    const inc_msg = openai.decodeResponsesEvent("{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"message\",\"status\":\"incomplete\",\"content\":[{\"type\":\"output_text\",\"text\":\"half\"}]}}", s);
    try testing.expect(inc_msg == .ignored);
    const comp_inc = openai.decodeResponsesEvent("{\"type\":\"response.completed\",\"response\":{\"id\":\"r1\",\"status\":\"incomplete\"}}", s);
    try testing.expect(comp_inc == .completed and comp_inc.completed.incomplete);

    // incomplete while awaiting_safety discards the un-dispatched batch, emits retire_safety, and clears partial final text
    a.* = .{};
    a.start(0, 1, "Click");
    var r = try send(a, 10, .websocket);
    started(s, "resp_s");
    a.providerEvent(11, r.rid, .started, s);
    a.providerEvent(12, r.rid, .{ .message = "partial text" }, s);
    s.batch = .{};
    s.batch.n = 1;
    provider.copyId(&s.batch.call_id, &s.batch.call_id_len, "cc_s");
    s.batch.actions[0] = .{ .kind = .click, .x = 1, .y = 2 };
    s.batch.n_safety = 1;
    s.batch.safety[0] = .{};
    a.providerEvent(13, r.rid, .computer_call, s);
    // MW-01: staged safety batch does not prompt before valid completion.
    try testing.expectEqual(hub_agent.Phase.requesting, a.phase);
    a.providerEvent(14, r.rid, .{ .completed = .{ .incomplete = true } }, s);
    try testing.expectEqual(@as(usize, 0), a.finalText().len);
    try testing.expectEqual(hub_agent.Phase.observing, a.phase);
    while (a.nextCmd()) |c| try testing.expect(c != .ask_safety and c != .propose);
    a.safetyAnswerFor(15, 1, true); // stale approval after incomplete must never dispatch
    while (a.nextCmd()) |c| try testing.expect(c != .propose);

    // malformed computer call with safety checks must not ask for safety approval
    a.* = .{};
    a.start(0, 1, "Click");
    r = try send(a, 10, .http);
    started(s, "resp_ms");
    a.providerEvent(10, r.rid, .started, s);
    s.batch = .{};
    s.batch.n = 1;
    provider.copyId(&s.batch.call_id, &s.batch.call_id_len, "cc_ms");
    s.batch.n_invalid = 1;
    s.batch.n_safety = 1;
    s.batch.safety[0] = .{};
    a.providerEvent(11, r.rid, .computer_call, s);
    a.providerEvent(12, r.rid, .{ .completed = .{} }, s);
    try testing.expect(a.phase != .awaiting_safety);
    while (a.nextCmd()) |c| try testing.expect(c != .ask_safety and c != .propose);

    // pre-completion .failed discards staged action without dispatching or marking uncertain
    a.* = .{};
    a.start(0, 1, "Click Save");
    r = try send(a, 10, .http);
    started(s, "resp_f1");
    a.providerEvent(10, r.rid, .started, s);
    s.batch = .{};
    s.batch.n = 1;
    provider.copyId(&s.batch.call_id, &s.batch.call_id_len, "cc_f1");
    s.batch.actions[0] = .{ .kind = .click, .x = 5, .y = 6 };
    a.providerEvent(11, r.rid, .computer_call, s);
    while (a.nextCmd()) |c| try testing.expect(c != .propose);
    s.failure = .{ .retryable = true };
    s.failure.set("server_error");
    a.providerEvent(12, r.rid, .failed, s);
    try testing.expectEqual(@as(usize, 0), countKind(&a.ctx, .uncertain));

    // genuine post-dispatch interruption after a posted action records it as uncertain
    a.* = .{};
    a.start(0, 1, "Click Save");
    r = try send(a, 10, .http);
    started(s, "resp_f2");
    a.providerEvent(10, r.rid, .started, s);
    s.batch = .{};
    s.batch.n = 1;
    provider.copyId(&s.batch.call_id, &s.batch.call_id_len, "cc_f2");
    s.batch.actions[0] = .{ .kind = .click, .x = 5, .y = 6 };
    a.providerEvent(11, r.rid, .computer_call, s);
    a.providerEvent(11, r.rid, .{ .completed = .{} }, s);
    var act_id: u64 = 0;
    while (a.nextCmd()) |c| if (c == .propose) {
        act_id = c.propose.action_id;
    };
    try testing.expect(act_id != 0);
    a.actionPosted(act_id);
    a.takeover(12);
    try testing.expectEqual(@as(usize, 1), countKind(&a.ctx, .uncertain));

    // incomplete_steered rolls back tentative claim and multiple steers never duplicate
    a.* = .{};
    a.start(0, 1, "Report");
    r = try send(a, 10, .websocket);
    started(s, "resp_1");
    a.providerEvent(11, r.rid, .started, s);
    a.providerEvent(12, r.rid, .{ .message = "tentative claim" }, s);
    a.instruct(13, 2, "Steer A");
    a.providerEvent(14, r.rid, .steer_pending, s);
    a.instruct(15, 3, "Steer B");
    a.providerEvent(16, r.rid, .steer_accepted, s);
    a.providerEvent(17, r.rid, .{ .incomplete_steered = .{} }, s);
    try testing.expectEqual(@as(usize, 0), countKind(&a.ctx, .assistant));
    try testing.expectEqual(@as(usize, 0), a.finalText().len);
    // steer_failed for a later steer must not unmark earlier accepted steers
    a.ctx.markSteered(99);
    a.ctx.unmarkSteered(100);
    var r_a = a.ctx.latest(.correction).?;
    try testing.expect(a.ctx.held(&a.ctx.recs[a.ctx.slotAtRev(r_a)]));
    // HTTP fallback after WS with head_len > 0 must not add WS remote base to HTTP verifySerialized
    a.head_len = 4;
    @memcpy(a.head[0..4], "resp");
    a.remote = .{ .tokens = 100_000, .kind = .exact };
    a.plan.base = 100_000;
    a.cfg.limits = .{ .context_window = 8_000, .reserved_output = 500, .safety_margin = 200, .max_output = 0, .image_tokens = 200, .declared = true };
    var wh = json.Writer.init(&buf);
    wh.raw("{\"x\":\"ok\"}");
    try testing.expect(a.verifySerialized(&wh, false));
    _ = &r_a;
}
