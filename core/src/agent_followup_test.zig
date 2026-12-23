//! A follow-up instruction after a failed task.
const std = @import("std");
const provider = @import("provider.zig");
const openai = @import("openai.zig");
const json = @import("json.zig");
const hub_agent = @import("agent.zig");
const expectCmd = @import("agent_test.zig").expectCmd;

const Agent = hub_agent.Agent;
const testing = hub_agent.testing;

test "agent: a follow-up after a failed task keeps the thread on a fresh provider chain" {
    var a: Agent = .{};
    var s: provider.Scratch = .{};
    a.start(0, 1, "Add 7 and 5 in Calculator");
    _ = try expectCmd(&a, .capture);
    a.observed(1, 1);
    const rid = (try expectCmd(&a, .send)).send;
    a.requestSent(2);
    // A completed turn leaves a provider response with an unanswered computer call.
    _ = openai.decodeResponsesEvent("{\"type\":\"response.created\",\"response\":{\"id\":\"resp_1\"}}", &s);
    a.providerEvent(2, rid, .started, &s);
    const item = "{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"computer_call\",\"call_id\":\"c\",\"actions\":[{\"type\":\"click\",\"x\":1,\"y\":1}]}}";
    try testing.expect(openai.decodeResponsesEvent(item, &s) == .computer_call);
    a.providerEvent(2, rid, .computer_call, &s);
    const done = openai.decodeResponsesEvent("{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_1\",\"status\":\"completed\"}}", &s);
    a.providerEvent(2, rid, done, &s);
    a.finish(.failed);
    while (a.nextCmd()) |_| {}

    a.instruct(3, 2, "try again");
    _ = try expectCmd(&a, .capture);
    a.observed(4, 2);
    _ = try expectCmd(&a, .send);
    var buf: [8192]u8 = undefined;
    var w = json.Writer.init(&buf);
    a.writeRequest(&w, .{ .transport = .websocket, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/png", .bytes = "P" } });
    try testing.expect(w.ok());
    try testing.expect(json.get(w.slice(), "previous_response_id") == null);
    try testing.expect(std.mem.find(u8, w.slice(), "Add 7 and 5 in Calculator") != null);
    try testing.expect(std.mem.find(u8, w.slice(), "try again") != null);
}
