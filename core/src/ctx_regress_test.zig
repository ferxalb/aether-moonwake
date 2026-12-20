//! Regression tests for the context lifecycle defects confirmed against the pre-engine implementation.
//! Each test states the required behavior; every one of them failed on the audited reference.
const std = @import("std");
const provider = @import("provider.zig");
const openai = @import("openai.zig");
const json = @import("json.zig");
const agent_test = @import("agent_test.zig");
const hub_agent = @import("agent.zig");

const Agent = hub_agent.Agent;
const testing = hub_agent.testing;
const expectCmd = agent_test.expectCmd;

var buf: [64 * 1024]u8 = undefined;

fn fnCall(s: *provider.Scratch, i: usize, name: []const u8, args: []const u8) void {
    s.call = .{};
    @memcpy(s.call.name[0..name.len], name);
    s.call.name_len = @intCast(name.len);
    const id = std.fmt.bufPrint(&s.call.call_id, "call_{d}", .{i}) catch unreachable;
    s.call.call_id_len = @intCast(id.len);
    @memcpy(s.call.args[0..args.len], args);
    s.call.args_len = @intCast(args.len);
}

/// One full model turn: observe, send, one function call with `result`, completion. Returns the request JSON.
fn turn(a: *Agent, s: *provider.Scratch, i: usize, transport: openai.Transport, result: []const u8) ![]const u8 {
    _ = drainAll(a);
    try testing.expectEqual(hub_agent.Phase.observing, a.phase);
    a.observed(10 * i + 1, i + 1);
    const rid = (try expectCmd(a, .send)).send;
    var w = json.Writer.init(&buf);
    a.writeRequest(&w, .{ .transport = transport, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/jpeg", .bytes = "J" } });
    try testing.expect(w.ok());
    a.requestSent(10 * i + 2);
    var idb: [16]u8 = undefined;
    const id = std.fmt.bufPrint(&idb, "resp_{d}", .{i}) catch unreachable;
    provider.copyId(&s.response_id, &s.response_id_len, id);
    a.providerEvent(10 * i + 3, rid, .started, s);
    fnCall(s, i, "press_element", "{\"label\":\"Save\"}");
    a.providerEvent(10 * i + 4, rid, .function_call, s);
    a.providerEvent(10 * i + 5, rid, .{ .completed = .{ .input_tokens = 100, .output_tokens = 10 } }, s);
    a.functionResult(10 * i + 6, 0, true, result);
    return w.slice();
}

fn newAgent() Agent {
    return .{ .cfg = .{ .max_steps = 100_000 } };
}

test "regress: a late correction survives long history in a rebuilt request" {
    var a = newAgent();
    var s: provider.Scratch = .{};
    a.start(0, 1, "Organise the project files");
    _ = try turn(&a, &s, 1, .http, "ok: first");
    a.instruct(50, 2, "Never use the red button.");
    for (2..60) |i| _ = try turn(&a, &s, i, .http, "ok: step done");
    _ = drainAll(&a);
    a.observed(9000, 70);
    _ = try expectCmd(&a, .send);
    var w = json.Writer.init(&buf);
    a.writeRequest(&w, .{ .transport = .http, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/jpeg", .bytes = "J" } });
    try testing.expect(std.mem.indexOf(u8, w.slice(), "Never use the red button.") != null);
}

fn drainAll(a: *Agent) usize {
    var n: usize = 0;
    while (a.nextCmd()) |_| n += 1;
    return n;
}

test "regress: the newest results are kept when history exceeds the summary capacity" {
    var a = newAgent();
    var s: provider.Scratch = .{};
    var goal: [220]u8 = @splat('g');
    @memcpy(goal[0..22], "Count things carefully");
    a.start(0, 1, &goal);
    for (1..40) |i| _ = try turn(&a, &s, i, .http, "ok: result with a fairly long descriptive payload text to fill the summary - padding padding padding padding padding padding padding padding padding");
    _ = try turn(&a, &s, 41, .http, "ok: LATEST-MARKER detail");
    _ = try turn(&a, &s, 42, .http, "ok: padding padding padding padding padding padding padding padding padding padding padding padding padding padding");
    _ = drainAll(&a);
    a.observed(9000, 70);
    _ = try expectCmd(&a, .send);
    var w = json.Writer.init(&buf);
    a.writeRequest(&w, .{ .transport = .http, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/jpeg", .bytes = "J" } });
    try testing.expect(std.mem.indexOf(u8, w.slice(), "LATEST-MARKER") != null);
}

test "regress: a long user correction is kept exactly even when status notes filled the note buffer" {
    var a = newAgent();
    a.start(0, 1, "Write the report");
    _ = drainAll(&a);
    a.observed(1, 1);
    _ = drainAll(&a);
    a.requestSent(2);
    var filler: [400]u8 = undefined;
    @memset(&filler, 'n');
    for (0..8) |_| a.addNote("", &filler);
    var corr: [600]u8 = undefined;
    @memset(&corr, 'c');
    @memcpy(corr[corr.len - 12 ..], "TAIL-END-MRK");
    a.instruct(5, 2, &corr);
    _ = try expectCmd(&a, .abandon);
    _ = try expectCmd(&a, .capture);
    a.observed(6, 2);
    _ = try expectCmd(&a, .send);
    var w = json.Writer.init(&buf);
    a.writeRequest(&w, .{ .transport = .http, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/jpeg", .bytes = "J" } });
    try testing.expect(std.mem.indexOf(u8, w.slice(), "TAIL-END-MRK") != null);
}

test "regress: requests are valid UTF-8 after bounded copies of multibyte text" {
    var a = newAgent();
    var s: provider.Scratch = .{};
    a.start(0, 1, "多语言任务");
    var res: [601]u8 = undefined;
    res[0] = 'a';
    var k: usize = 1;
    while (k + 1 < res.len) : (k += 2) @memcpy(res[k .. k + 2], "é");
    for (1..30) |i| _ = try turn(&a, &s, i, .http, &res);
    _ = drainAll(&a);
    a.observed(9000, 70);
    _ = try expectCmd(&a, .send);
    var w = json.Writer.init(&buf);
    a.writeRequest(&w, .{ .transport = .http, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/jpeg", .bytes = "J" } });
    try testing.expect(std.unicode.utf8ValidateSlice(w.slice()));
}

test "regress: a retried response does not duplicate its text in the context" {
    var a = newAgent();
    var s: provider.Scratch = .{};
    a.start(0, 1, "Say hello");
    _ = try expectCmd(&a, .capture);
    a.observed(1, 1);
    var rid = (try expectCmd(&a, .send)).send;
    a.requestSent(2);
    a.providerEvent(3, rid, .{ .message = "UNIQUE-ASSISTANT-LINE" }, &s);
    a.transportError(4, rid, true, false, "reset");
    _ = a.tick(a.deadline);
    rid = (try expectCmd(&a, .send)).send;
    a.providerEvent(5, rid, .{ .message = "UNIQUE-ASSISTANT-LINE" }, &s);
    var w = json.Writer.init(&buf);
    a.writeRequest(&w, .{ .transport = .http, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/jpeg", .bytes = "J" } });
    var count: usize = 0;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, w.slice(), from, "UNIQUE-ASSISTANT-LINE")) |p| : (from = p + 1) count += 1;
    try testing.expect(count <= 1);
}

test "regress: a duplicate completion event is applied exactly once" {
    var a = newAgent();
    var s: provider.Scratch = .{};
    a.start(0, 1, "Press Save");
    _ = try expectCmd(&a, .capture);
    a.observed(1, 1);
    const rid = (try expectCmd(&a, .send)).send;
    a.requestSent(2);
    provider.copyId(&s.response_id, &s.response_id_len, "resp_1");
    a.providerEvent(3, rid, .started, &s);
    fnCall(&s, 1, "open_app", "{\"name\":\"Notes\"}");
    a.providerEvent(4, rid, .function_call, &s);
    a.providerEvent(5, rid, .{ .completed = .{ .input_tokens = 10, .output_tokens = 2 } }, &s);
    a.providerEvent(6, rid, .{ .completed = .{ .input_tokens = 10, .output_tokens = 2 } }, &s);
    try testing.expectEqual(@as(u64, 10), a.usage_in);
}

test "regress: requests never ask the provider to truncate silently" {
    var a = newAgent();
    a.start(0, 1, "goal");
    _ = drainAll(&a);
    var w = json.Writer.init(&buf);
    a.writeRequest(&w, .{ .transport = .http, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/jpeg", .bytes = "J" } });
    try testing.expect(std.mem.indexOf(u8, w.slice(), "\"truncation\":\"auto\"") == null);
}

test "regress: typed text is not retained in the progress summary" {
    var a = newAgent();
    var s: provider.Scratch = .{};
    a.start(0, 1, "Log in");
    _ = try expectCmd(&a, .capture);
    a.observed(1, 1);
    const rid = (try expectCmd(&a, .send)).send;
    a.requestSent(2);
    provider.copyId(&s.response_id, &s.response_id_len, "resp_type");
    a.providerEvent(2, rid, .started, &s);
    const item = "{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"computer_call\",\"call_id\":\"c1\",\"actions\":[{\"type\":\"type\",\"text\":\"hunter2-secret\"}]}}";
    try testing.expect(openai.decodeResponsesEvent(item, &s) == .computer_call);
    a.providerEvent(3, rid, .computer_call, &s);
    a.providerEvent(4, rid, .{ .completed = .{} }, &s);
    a.actionOutcome(5, 1, 0, 1);
    _ = drainAll(&a);
    a.observed(6, 2);
    _ = drainAll(&a);
    var w = json.Writer.init(&buf);
    a.writeRequest(&w, .{ .transport = .http, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/jpeg", .bytes = "J" } });
    try testing.expect(std.mem.indexOf(u8, w.slice(), "hunter2-secret") == null);
}

test "regress: an oversized live correction is never sent truncated through steering" {
    var a = newAgent();
    var s: provider.Scratch = .{};
    a.start(0, 1, "goal");
    _ = try expectCmd(&a, .capture);
    a.observed(1, 1);
    const rid = (try expectCmd(&a, .send)).send;
    a.requestSent(2);
    provider.copyId(&s.response_id, &s.response_id_len, "resp_1");
    a.providerEvent(3, rid, .started, &s);
    var corr: [700]u8 = undefined;
    @memset(&corr, 'k');
    @memcpy(corr[corr.len - 8 ..], "STEERTAL");
    a.instruct(4, 2, &corr);
    var steered = false;
    while (a.nextCmd()) |c| if (c == .steer) {
        steered = true;
    };
    if (steered) {
        var w = json.Writer.init(&buf);
        try testing.expect(a.writeSteer(&w));
        try testing.expect(std.mem.indexOf(u8, w.slice(), "STEERTAL") != null);
    }
}
