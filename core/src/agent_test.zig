//! Agent state machine tests.
const std = @import("std");
const abi = @import("abi.zig");
const provider = @import("provider.zig");
const openai = @import("openai.zig");
const json = @import("json.zig");
const keys = @import("keys.zig");
const hub_agent = @import("agent.zig");

const context = hub_agent.context;
const Phase = hub_agent.Phase;
const Cmd = hub_agent.Cmd;
const Agent = hub_agent.Agent;
const testing = hub_agent.testing;

pub fn drain(a: *Agent, out: []Cmd) usize {
    var n: usize = 0;
    while (a.nextCmd()) |c| {
        if (n < out.len) out[n] = c;
        n += 1;
    }
    return n;
}

pub fn expectCmd(a: *Agent, comptime tag: std.meta.Tag(Cmd)) !Cmd {
    while (a.nextCmd()) |c| {
        if (c == tag) return c;
        if (c == .note) continue;
        std.debug.print("unexpected cmd {s}\n", .{@tagName(c)});
        return error.UnexpectedCmd;
    }
    return error.MissingCmd;
}

test "agent: full turn with streaming overlap, rejection feedback and completion" {
    var a: Agent = .{};
    var s: provider.Scratch = .{};
    a.start(0, 1, "Click Increment twice");
    _ = try expectCmd(&a, .capture);
    a.observed(10, 5);
    const send = try expectCmd(&a, .send);
    const rid = send.send;

    var buf: [8192]u8 = undefined;
    var w = json.Writer.init(&buf);
    a.writeRequest(&w, .{ .transport = .websocket, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/jpeg", .bytes = "J" } });
    try testing.expect(w.ok());
    try testing.expect(json.get(w.slice(), "previous_response_id") == null); // fresh chain
    a.requestSent(11);

    _ = openai.decodeResponsesEvent("{\"type\":\"response.created\",\"response\":{\"id\":\"resp_1\"}}", &s);
    a.providerEvent(12, rid, .started, &s);
    const item = "{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"computer_call\",\"call_id\":\"call_1\",\"actions\":[{\"type\":\"click\",\"x\":10,\"y\":20},{\"type\":\"click\",\"x\":10,\"y\":20}]}}";
    try testing.expect(openai.decodeResponsesEvent(item, &s) == .computer_call);
    a.providerEvent(13, rid, .computer_call, &s);
    // Proposal is staged: nothing executes before a valid terminal completion (MW-01).
    try testing.expectEqual(Phase.requesting, a.phase);
    while (a.nextCmd()) |c| try testing.expect(c == .note);
    const done = openai.decodeResponsesEvent("{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_1\",\"status\":\"completed\",\"usage\":{\"input_tokens\":10,\"output_tokens\":2}}}", &s);
    a.providerEvent(14, rid, done, &s);
    const p1 = (try expectCmd(&a, .propose)).propose;
    const p2 = (try expectCmd(&a, .propose)).propose;
    try testing.expectEqual(@as(u64, 5), p1.planned_at);
    try testing.expectEqual(@as(u32, 1), p1.gen);
    try testing.expectEqual(abi.ActionKind.click, p2.kind);
    try testing.expectEqual(Phase.executing, a.phase);
    a.actionOutcome(15, p1.action_id, 0, abi.EffectDetail.seen);
    a.actionOutcome(16, p2.action_id, abi.RejectReason.stale, 0);
    _ = try expectCmd(&a, .capture);
    a.observed(20, 9);
    const send2 = try expectCmd(&a, .send);
    // HTTP runs with store=false: the same turn is a self-contained chain (goal, local summary, fresh screen).
    w.reset();
    a.writeRequest(&w, .{ .transport = .http, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/jpeg", .bytes = "K" } });
    try testing.expect(json.get(w.slice(), "previous_response_id") == null);
    try testing.expect(std.mem.indexOf(u8, w.slice(), "Progress so far") != null);
    try testing.expect(std.mem.indexOf(u8, w.slice(), "computer_call_output") == null);
    w.reset();
    a.writeRequest(&w, .{ .transport = .websocket, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/jpeg", .bytes = "K" } });
    try testing.expectEqualStrings("resp_1", json.rawStr(w.slice(), "previous_response_id").?);
    var it = json.ArrayIter.init(json.get(w.slice(), "input").?);
    try testing.expect(json.eqlField(it.next().?, "type", "computer_call_output"));
    const note = it.next().?; // rejection feedback
    try testing.expect(json.eqlField(note, "role", "user"));
    try testing.expect(std.mem.find(u8, w.slice(), "stale") != null);
    a.requestSent(21);

    _ = openai.decodeResponsesEvent("{\"type\":\"response.created\",\"response\":{\"id\":\"resp_2\"}}", &s);
    a.providerEvent(21, send2.send, .started, &s);
    _ = openai.decodeResponsesEvent("{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"Done: clicked twice.\"}]}}", &s);
    a.providerEvent(22, send2.send, .{ .message = "Done: clicked twice." }, &s);
    const done2 = openai.decodeResponsesEvent("{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_2\",\"status\":\"completed\"}}", &s);
    a.providerEvent(23, send2.send, done2, &s);
    var cmds: [16]Cmd = undefined;
    const n = drain(&a, &cmds);
    try testing.expect(cmds[n - 1] == .finished and cmds[n - 1].finished == .done);
    try testing.expectEqualStrings("Done: clicked twice.", a.finalText());
}

test "agent: correction abandons the in-flight request and stale events are ignored" {
    var a: Agent = .{};
    var s: provider.Scratch = .{};
    a.start(0, 1, "Open TextEdit");
    _ = try expectCmd(&a, .capture);
    a.observed(1, 1);
    const rid = (try expectCmd(&a, .send)).send;
    a.requestSent(2);
    a.instruct(3, 2, "actually open Notes");
    _ = try expectCmd(&a, .abandon);
    _ = try expectCmd(&a, .capture);
    // late event from the abandoned request
    _ = openai.decodeResponsesEvent("{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"computer_call\",\"call_id\":\"c\",\"actions\":[{\"type\":\"click\",\"x\":1,\"y\":1}]}}", &s);
    a.providerEvent(4, rid, .computer_call, &s);
    try testing.expect(a.nextCmd() == null);
    a.observed(5, 2);
    _ = try expectCmd(&a, .send);
    var buf: [4096]u8 = undefined;
    var w = json.Writer.init(&buf);
    a.writeRequest(&w, .{ .transport = .websocket, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/png", .bytes = "P" } });
    try testing.expect(std.mem.find(u8, w.slice(), "actually open Notes") != null);
    try testing.expect(json.get(w.slice(), "stream_id") != null); // fresh lane after abandoning
}

test "agent: takeover pauses, resume re-observes; lost state restarts the chain; retries are bounded" {
    var a: Agent = .{ .cfg = .{ .max_retries = 2 } };
    var s: provider.Scratch = .{};
    a.start(0, 1, "goal");
    _ = try expectCmd(&a, .capture);
    a.observed(1, 1);
    var rid = (try expectCmd(&a, .send)).send;
    a.requestSent(1);
    a.takeover(2);
    try testing.expectEqual(Phase.paused, a.phase);
    _ = drain(&a, &.{});
    a.resumeTask(3, 2);
    _ = try expectCmd(&a, .capture);
    a.observed(4, 3);
    rid = (try expectCmd(&a, .send)).send;
    a.requestSent(4);
    _ = openai.decodeResponsesEvent("{\"type\":\"error\",\"error\":{\"type\":\"server_error\",\"message\":\"boom\"}}", &s);
    a.providerEvent(5, rid, .failed, &s);
    try testing.expectEqual(Phase.backoff, a.phase);
    _ = a.tick(a.deadline);
    rid = (try expectCmd(&a, .send)).send;
    a.transportError(6, rid, true, false, "reset");
    _ = a.tick(a.deadline);
    rid = (try expectCmd(&a, .send)).send;
    a.transportError(7, rid, true, false, "reset");
    var cmds: [8]Cmd = undefined;
    const n = drain(&a, &cmds);
    try testing.expect(cmds[n - 1] == .finished and cmds[n - 1].finished == .failed);
}

test "agent: safety checks require acknowledgement and are echoed" {
    var a: Agent = .{};
    var s: provider.Scratch = .{};
    a.start(0, 1, "goal");
    _ = try expectCmd(&a, .capture);
    a.observed(1, 1);
    const rid = (try expectCmd(&a, .send)).send;
    a.requestSent(1);
    _ = openai.decodeResponsesEvent("{\"type\":\"response.created\",\"response\":{\"id\":\"r1\"}}", &s);
    a.providerEvent(1, rid, .started, &s);
    _ = openai.decodeResponsesEvent("{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"computer_call\",\"call_id\":\"c\",\"actions\":[{\"type\":\"click\",\"x\":1,\"y\":1}],\"pending_safety_checks\":[{\"id\":\"sc\",\"code\":\"irrelevant_domain\",\"message\":\"m\"}]}}", &s);
    a.providerEvent(2, rid, .computer_call, &s);
    try testing.expect(a.nextCmd() == null); // nothing asks or executes before valid completion (MW-01)
    const done_s = openai.decodeResponsesEvent("{\"type\":\"response.completed\",\"response\":{\"id\":\"r1\",\"status\":\"completed\"}}", &s);
    a.providerEvent(3, rid, done_s, &s);
    const spid = (try expectCmd(&a, .ask_safety)).ask_safety;
    try testing.expect(a.nextCmd() == null); // nothing executes before the human answers
    a.safetyAnswerFor(4, spid, true);
    const p = (try expectCmd(&a, .propose)).propose;
    a.actionOutcome(5, p.action_id, 0, abi.EffectDetail.seen);
    _ = try expectCmd(&a, .capture);
    a.observed(6, 2);
    _ = try expectCmd(&a, .send);
    var buf: [4096]u8 = undefined;
    var w = json.Writer.init(&buf);
    a.writeRequest(&w, .{ .transport = .http, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/png", .bytes = "P" } });
    try testing.expect(std.mem.find(u8, w.slice(), "approved these safety checks") != null);
    w.reset();
    a.writeRequest(&w, .{ .transport = .websocket, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/png", .bytes = "P" } });
    try testing.expect(std.mem.find(u8, w.slice(), "acknowledged_safety_checks") != null);
}

test "agent: function tools run locally and their outputs are returned" {
    var a: Agent = .{};
    var s: provider.Scratch = .{};
    a.start(0, 1, "open textedit");
    _ = try expectCmd(&a, .capture);
    a.observed(1, 1);
    const rid = (try expectCmd(&a, .send)).send;
    a.requestSent(1);
    _ = openai.decodeResponsesEvent("{\"type\":\"response.created\",\"response\":{\"id\":\"r1\"}}", &s);
    a.providerEvent(1, rid, .started, &s);
    _ = openai.decodeResponsesEvent("{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"function_call\",\"call_id\":\"f1\",\"name\":\"open_app\",\"arguments\":\"{\\\"name\\\":\\\"TextEdit\\\"}\"}}", &s);
    a.providerEvent(2, rid, .function_call, &s);
    try testing.expect(a.nextCmd() == null); // staged until completion (MW-01)
    const done_f = openai.decodeResponsesEvent("{\"type\":\"response.completed\",\"response\":{\"id\":\"r1\",\"status\":\"completed\"}}", &s);
    a.providerEvent(3, rid, done_f, &s);
    const rf = (try expectCmd(&a, .run_function)).run_function;
    try testing.expectEqualStrings("open_app", a.functionCall(rf).nameSlice());
    a.functionResult(4, rf, true, "TextEdit is frontmost");
    _ = try expectCmd(&a, .capture);
    a.observed(5, 2);
    _ = try expectCmd(&a, .send);
    var buf: [4096]u8 = undefined;
    var w = json.Writer.init(&buf);
    a.writeRequest(&w, .{ .transport = .websocket, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/png", .bytes = "P" } });
    try testing.expect(std.mem.find(u8, w.slice(), "function_call_output") != null);
    try testing.expect(std.mem.find(u8, w.slice(), "input_image") == null); // chained: no user image
    try testing.expect(std.mem.find(u8, w.slice(), "take a screenshot action") != null);
}

test "agent: mid-turn response.steer succeeds and handles incomplete_steered" {
    var a: Agent = .{};
    var s: provider.Scratch = .{};
    a.start(0, 1, "Draft plan");
    _ = try expectCmd(&a, .capture);
    a.observed(1, 1);
    const rid = (try expectCmd(&a, .send)).send;
    a.requestSent(1);
    _ = openai.decodeResponsesEvent("{\"type\":\"response.created\",\"response\":{\"id\":\"resp_1\"}}", &s);
    a.providerEvent(2, rid, .started, &s);

    // User sends mid-turn correction while response is streaming -> emits .steer
    a.instruct(3, 2, "Keep it under 1 page");
    const st = (try expectCmd(&a, .steer)).steer;
    try testing.expectEqual(rid, st);
    var buf: [512]u8 = undefined;
    var w = json.Writer.init(&buf);
    try testing.expect(a.writeSteer(&w));
    try testing.expect(json.eqlField(w.slice(), "type", "response.steer"));
    try testing.expectEqualStrings("resp_1", json.rawStr(w.slice(), "previous_response_id").?);

    // Server accepts steer, ends resp_1 with incomplete(reason=steered), starts resp_2, completes
    try testing.expect(openai.decodeResponsesEvent("{\"type\":\"response.steer.accepted\",\"steer\":{\"id\":\"steer_1\",\"previous_response_id\":\"resp_1\"}}", &s) == .steer_accepted);
    a.providerEvent(4, rid, .steer_accepted, &s);
    const inc = openai.decodeResponsesEvent("{\"type\":\"response.incomplete\",\"response\":{\"id\":\"resp_1\",\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"steered\"}}}", &s);
    try testing.expect(inc == .incomplete_steered);
    a.providerEvent(5, rid, inc, &s);
    _ = openai.decodeResponsesEvent("{\"type\":\"response.created\",\"response\":{\"id\":\"resp_2\"}}", &s);
    a.providerEvent(6, rid, .started, &s);
    _ = openai.decodeResponsesEvent("{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"Short plan.\"}]}}", &s);
    a.providerEvent(7, rid, .{ .message = "Short plan." }, &s);
    const done_st = openai.decodeResponsesEvent("{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_2\",\"status\":\"completed\"}}", &s);
    a.providerEvent(8, rid, done_st, &s);
    var cmds: [8]Cmd = undefined;
    const n = drain(&a, &cmds);
    try testing.expect(n > 0 and cmds[n - 1] == .finished and cmds[n - 1].finished == .done);
    try testing.expectEqualStrings("Short plan.", a.finalText());
}

test "agent: prolonged pause disconnect stays paused and reconciles uncertain posted action" {
    var a: Agent = .{};
    var s: provider.Scratch = .{};
    a.start(0, 1, "Submit form");
    _ = try expectCmd(&a, .capture);
    a.observed(1, 1);
    const rid = (try expectCmd(&a, .send)).send;
    a.requestSent(1);
    _ = openai.decodeResponsesEvent("{\"type\":\"response.created\",\"response\":{\"id\":\"resp_1\"}}", &s);
    a.providerEvent(2, rid, .started, &s);
    _ = openai.decodeResponsesEvent("{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"computer_call\",\"call_id\":\"c1\",\"actions\":[{\"type\":\"click\",\"x\":100,\"y\":200}]}}", &s);
    a.providerEvent(3, rid, .computer_call, &s);
    const done_p = openai.decodeResponsesEvent("{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_1\",\"status\":\"completed\"}}", &s);
    a.providerEvent(4, rid, done_p, &s);
    const prop = (try expectCmd(&a, .propose)).propose;
    // Host actually posted the click, then human took over before result arrived
    a.actionPosted(prop.action_id);
    a.takeover(5);
    try testing.expectEqual(Phase.paused, a.phase);
    _ = drain(&a, &.{});

    // WebSocket disconnects during prolonged pause -> must stay paused, NOT fail
    a.transportError(1000, rid, true, false, "connection lost (Closed)");
    try testing.expectEqual(Phase.paused, a.phase);
    try testing.expect(a.ws_disconnected_while_paused);
    _ = drain(&a, &.{});

    // Resume -> re-observes and includes uncertain-outcome reconciliation warning
    a.resumeTask(2000, 2);
    _ = try expectCmd(&a, .capture);
    a.observed(2001, 5);
    _ = try expectCmd(&a, .send);
    var buf: [4096]u8 = undefined;
    var w = json.Writer.init(&buf);
    a.writeRequest(&w, .{ .transport = .websocket, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/png", .bytes = "P" } });
    try testing.expect(std.mem.find(u8, w.slice(), "outcome is uncertain") != null);
    try testing.expect(std.mem.find(u8, w.slice(), "reconnecting with a fresh screenshot") != null);
}

test "agent: per-turn context goes in the input so the instructions stay a cacheable prefix" {
    var a: Agent = .{};
    a.start(0, 1, "press 7");
    _ = try expectCmd(&a, .capture);
    a.observed(1, 1);
    _ = try expectCmd(&a, .send);
    var buf: [4096]u8 = undefined;
    var w = json.Writer.init(&buf);
    a.writeRequest(&w, .{ .transport = .websocket, .model = "m", .instructions = "fixed", .context = "MAP button 7", .screenshot = .{ .mime = "image/png", .bytes = "P" } });
    try testing.expectEqualStrings("fixed", json.rawStr(w.slice(), "instructions").?);
    try testing.expect(std.mem.indexOf(u8, json.get(w.slice(), "input").?, "MAP button 7") != null);
}

test "agent: a user pause suspends like a takeover, ignores repeats and resumes with a fresh observation" {
    var a: Agent = .{};
    a.start(0, 1, "goal");
    _ = try expectCmd(&a, .capture);
    a.observed(1, 1);
    _ = try expectCmd(&a, .send);
    a.requestSent(1);
    a.pause(2);
    try testing.expectEqual(Phase.paused, a.phase);
    try testing.expectEqual(std.math.maxInt(u64), a.deadline);
    _ = drain(&a, &.{});
    a.pause(3); // already paused: no second note, no state change
    var cmds: [4]Cmd = undefined;
    try testing.expectEqual(@as(usize, 0), drain(&a, &cmds));
    a.resumeTask(4, 2);
    try testing.expectEqual(@as(u32, 2), a.gen);
    _ = try expectCmd(&a, .capture);
}

test "agent: invalid UTF-8 type_text terminates, summarizeBatch redacts text, and unknown keypress is rejected" {
    var a: Agent = .{};
    a.start(0, 1, "goal");
    _ = try expectCmd(&a, .capture);
    a.observed(1, 1);
    const rid = (try expectCmd(&a, .send)).send;
    a.requestSent(1);
    var s: provider.Scratch = .{};
    _ = openai.decodeResponsesEvent("{\"type\":\"response.created\",\"response\":{\"id\":\"resp_u\"}}", &s);
    a.providerEvent(1, rid, .started, &s);
    // Build a 270-byte type_text payload: 'A' followed by 269 continuation bytes (0x80).
    s.batch = .{ .n = 1 };
    provider.copyId(&s.batch.call_id, &s.batch.call_id_len, "call_utf8");
    var bad: [270]u8 = undefined;
    bad[0] = 'A';
    @memset(bad[1..], 0x80);
    const r = s.batch.store(&bad).?;
    s.batch.actions[0] = .{ .kind = .type_text, .text_off = r[0], .text_len = r[1] };
    a.providerEvent(2, rid, .computer_call, &s);
    const done = openai.decodeResponsesEvent("{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_u\",\"status\":\"completed\",\"usage\":{\"input_tokens\":10,\"output_tokens\":2}}}", &s);
    a.providerEvent(3, rid, done, &s);
    var saw_propose = false;
    while (a.nextCmd()) |c| if (c == .propose) {
        saw_propose = true;
    };
    try testing.expect(saw_propose);

    // summarizeBatch must never leak typed secret bytes into .action notes.
    a.batch = .{ .n = 1 };
    const sr = a.batch.store("super-secret-pw").?;
    a.batch.actions[0] = .{ .kind = .type_text, .text_off = sr[0], .text_len = sr[1] };
    a.summarizeBatch();
    while (a.nextCmd()) |c| if (c == .note) {
        try testing.expect(std.mem.indexOf(u8, c.note.text, "super-secret-pw") == null);
    };

    // Unrecognized 1..4 byte keypress ("F13") must NOT fall back to type_text.
    a.n_exec = 0;
    a.batch = .{ .n = 1 };
    const kr = a.batch.store("F13").?;
    a.batch.actions[0] = .{ .kind = .keypress, .text_off = kr[0], .text_len = kr[1] };
    a.executeBatch();
    try testing.expectEqual(@as(u8, 0), a.n_exec);
}

test "agent: the exact proposal count skips unsupported keypresses; typed text is labelled in bytes" {
    // 2560 bytes of text take 10 of the 20 proposal slots and leave 15 keypresses: 10 supported ones still fit.
    for ([_]struct { supported: usize, want_exec: u8 }{ .{ .supported = 10, .want_exec = 20 }, .{ .supported = 11, .want_exec = 0 } }) |case| {
        var a: Agent = .{};
        a.start(0, 1, "goal");
        _ = try expectCmd(&a, .capture);
        a.have_batch = true;
        a.batch = .{ .n = provider.max_actions };
        provider.copyId(&a.batch.call_id, &a.batch.call_id_len, "call_k");
        const text: [2560]u8 = @splat('x');
        const t = a.batch.store(&text).?;
        a.batch.actions[0] = .{ .kind = .type_text, .text_off = t[0], .text_len = t[1] };
        for (a.batch.actions[1..], 0..) |*act, i| {
            const k = a.batch.store(if (i < case.supported) "Enter" else "F13").?;
            act.* = .{ .kind = .keypress, .text_off = k[0], .text_len = k[1] };
        }
        a.commitProposals();
        try testing.expectEqual(case.want_exec, a.n_exec);
        var labelled = false;
        while (a.nextCmd()) |c| if (c == .note and std.mem.indexOf(u8, c.note.text, "2560 bytes") != null) {
            labelled = true;
        };
        try testing.expect(labelled);
    }
}

test "agent: a rejected safety check still blocks the function calls sent with it" {
    const checks = [_][]const u8{ "{\"id\":\"" ++ @as([provider.max_id + 1]u8, @splat('x')) ++ "\"}", "{\"id\":\"\"}", "{\"code\":\"x\"}" };
    inline for (checks) |check| {
        var a: Agent = .{};
        var s: provider.Scratch = .{};
        a.start(0, 1, "goal");
        _ = try expectCmd(&a, .capture);
        a.observed(1, 1);
        const rid = (try expectCmd(&a, .send)).send;
        a.requestSent(1);
        const item = "{\"type\":\"response.output_item.done\",\"item\":";
        const events = [_][]const u8{
            "{\"type\":\"response.created\",\"response\":{\"id\":\"r1\"}}",
            item ++ "{\"type\":\"computer_call\",\"call_id\":\"c\",\"actions\":[{\"type\":\"click\",\"x\":1,\"y\":1}],\"pending_safety_checks\":[" ++ check ++ "]}}",
            item ++ "{\"type\":\"function_call\",\"call_id\":\"f1\",\"name\":\"open_app\",\"arguments\":\"{}\"}}",
            "{\"type\":\"response.completed\",\"response\":{\"id\":\"r1\",\"status\":\"completed\"}}",
        };
        for (events) |e| {
            const ev = openai.decodeResponsesEvent(e, &s);
            a.providerEvent(2, rid, ev, &s);
        }
        while (a.nextCmd()) |cmd| switch (cmd) {
            .run_function, .propose, .ask_safety => return error.SafetyBypass,
            else => {},
        };
    }
}
