//! Terminal-event and proposal-barrier regressions: zero-action computer calls count toward `max_malformed`,
//! and `response.incomplete` without an id never inherits a stale id from a reused scratch slot.
const std = @import("std");
const provider = @import("provider.zig");
const openai = @import("openai.zig");
const json = @import("json.zig");
const hub_agent = @import("agent.zig");

const Agent = hub_agent.Agent;
const Phase = hub_agent.Phase;
const testing = hub_agent.testing;

var req_buf: [160 * 1024]u8 = undefined;
var agent_g: Agent = .{};
var scratch_g: provider.Scratch = .{};

fn sendTurn(a: *Agent, t: u64) !u32 {
    a.observed(t, t);
    var rid: u32 = 0;
    while (a.nextCmd()) |c| if (c == .send) {
        rid = c.send;
    };
    try testing.expect(rid != 0);
    var w = json.Writer.init(&req_buf);
    a.writeRequest(&w, .{ .transport = .websocket, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/jpeg", .bytes = "J" } });
    try testing.expect(w.ok());
    a.requestSent(t);
    return rid;
}

fn completeOk(s: *provider.Scratch, id: []const u8) provider.Event {
    var b: [160]u8 = undefined;
    const raw = std.fmt.bufPrint(&b, "{{\"type\":\"response.completed\",\"response\":{{\"id\":\"{s}\",\"status\":\"completed\"}}}}", .{id}) catch unreachable;
    return openai.decodeResponsesEvent(raw, s);
}

test "zero-action computer calls count as malformed and stop at max_malformed" {
    const a = &agent_g;
    const s = &scratch_g;
    a.* = .{};
    a.start(0, 1, "empty calls");
    const limit: u32 = a.cfg.max_malformed;
    var turn: u32 = 0;
    while (turn <= limit) : (turn += 1) {
        const t: u64 = 10 + @as(u64, turn) * 10;
        const rid = try sendTurn(a, t);
        provider.copyId(&s.response_id, &s.response_id_len, "r_empty");
        a.providerEvent(t + 1, rid, .started, s);
        s.batch = .{};
        provider.copyId(&s.batch.call_id, &s.batch.call_id_len, "cc_empty");
        a.providerEvent(t + 2, rid, .computer_call, s);
        a.providerEvent(t + 3, rid, completeOk(s, "r_empty"), s);
        try testing.expectEqual(@as(u32, turn + 1), a.malformed);
        if (turn < limit) try testing.expect(a.phase != .idle);
    }
    try testing.expectEqual(Phase.idle, a.phase);
    try testing.expectEqual(hub_agent.Outcome.failed, a.outcome);
}

test "response.incomplete without an id clears a stale id left in reused scratch" {
    const s = &scratch_g;
    s.* = .{};
    provider.copyId(&s.response_id, &s.response_id_len, "resp_previous_request");
    const ev = openai.decodeResponsesEvent("{\"type\":\"response.incomplete\",\"response\":{\"status\":\"incomplete\"}}", s);
    try testing.expect(ev == .completed and ev.completed.incomplete);
    try testing.expectEqual(@as(u8, 0), s.response_id_len);

    provider.copyId(&s.response_id, &s.response_id_len, "resp_previous_request");
    const bare = openai.decodeResponsesEvent("{\"type\":\"response.incomplete\"}", s);
    try testing.expect(bare == .completed and bare.completed.incomplete);
    try testing.expectEqual(@as(u8, 0), s.response_id_len);

    const with_id = openai.decodeResponsesEvent("{\"type\":\"response.incomplete\",\"response\":{\"id\":\"resp_new\",\"status\":\"incomplete\"}}", s);
    try testing.expect(with_id == .completed and with_id.completed.incomplete);
    try testing.expectEqualStrings("resp_new", s.responseId());
}
