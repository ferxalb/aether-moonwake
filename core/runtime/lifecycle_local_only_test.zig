//! Local-only admission: a task that needs a model is refused with an explanation and nothing is sent, even when a
//! valid-looking key is present. Local commands are unaffected. Deterministic: no decision thread, no network.
const std = @import("std");
const moonwake = @import("moonwake");
const rtm = @import("runtime.zig");
const race = @import("lifecycle_race_test.zig");
const results = @import("runtime_results.zig");
const submit = @import("runtime_submit.zig");

const tl = moonwake.task_lifecycle;
const failed: u32 = @backingInt(tl.TerminalOutcome.failed);

fn localOnly(key: ?[]const u8) !*rtm.Runtime {
    return rtm.Runtime.create(std.heap.c_allocator, .{
        .simulate = true,
        .manual_decision = true,
        .confirm = .ui,
        .takeover = false,
        .api_key = key,
        .local_only = true,
        .responses_ws_url = "ws://127.0.0.1:9/v1/responses",
        .responses_http_url = "http://127.0.0.1:9/v1/responses",
        .settle_ns = 1 * std.time.ns_per_ms,
        .settle_max_ns = 5 * std.time.ns_per_ms,
    });
}

fn sawNotice(rt: *rtm.Runtime) bool {
    var ev: rtm.Event = undefined;
    var found = false;
    while (rt.nextEvent(0, &ev)) {
        if (ev.kind == .error_ and std.mem.indexOf(u8, ev.textSlice(), "set to run locally") != null) found = true;
    }
    return found;
}

test "local-only: a task that needs a model is refused, explained, and never reaches the provider" {
    const rt = try localOnly("sk-test-00000000000000000000");
    defer rt.destroy();
    const a = rt.submitWithResult("summarize everything on my screen", .task);
    try std.testing.expectEqual(tl.AdmitStatus.accepted, a.status);
    race.step(rt);
    try std.testing.expect(!rt.agent.active());
    try std.testing.expect(!rt.tracker.isActive());
    const r = rt.resultOf(a.task_id).?;
    try std.testing.expectEqual(results.Kind.finished, r.kind);
    try std.testing.expectEqual(failed, r.outcome);
    try std.testing.expect(sawNotice(rt));
}

test "local-only: the same request is also refused automatically, without a key and with one" {
    for ([_]?[]const u8{ null, "sk-test-00000000000000000000" }) |key| {
        const rt = try localOnly(key);
        defer rt.destroy();
        const a = rt.submitWithResult("write a poem about the sea in my notes app", .auto);
        race.step(rt);
        try std.testing.expect(!rt.agent.active());
        try std.testing.expectEqual(failed, rt.resultOf(a.task_id).?.outcome);
    }
}

test "local-only: the refusal text names the way out and says nothing was sent" {
    try std.testing.expect(std.mem.indexOf(u8, submit.local_only_notice, "Nothing was sent") != null);
    try std.testing.expect(std.mem.indexOf(u8, submit.local_only_notice, "Settings") != null);
}

test "local-only: local commands still run" {
    const rt = try localOnly(null);
    defer rt.destroy();
    const b = try race.beginWaitingLocal(rt, "click Beta");
    try std.testing.expect(rt.tracker.isActive() and rt.tracker.task_id == b);
}
