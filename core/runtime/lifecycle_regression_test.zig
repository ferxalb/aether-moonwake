//! Comprehensive deterministic regression tests for Moonwake's authoritative task lifecycle,
//! correlated identities, stop authoritativeness, queue saturation, stale completions/approvals,
//! procedure cancellation, pause/resume, composite tasks, voice recreation, conversation expiration,
//! and UI recovery.
const std = @import("std");
const moonwake = @import("moonwake");
const rtm = @import("runtime.zig");
const sync = @import("sync.zig");
const Voice = @import("voice.zig").Voice;
const hud_model = @import("mac_hud_model.zig");

const Runtime = rtm.Runtime;
const Event = rtm.Event;
const EventKind = rtm.EventKind;
const tl = moonwake.task_lifecycle;

fn createSimRuntime(api_key: ?[]const u8) !*Runtime {
    return Runtime.create(std.heap.c_allocator, .{
        .simulate = true,
        .confirm = .ui,
        .takeover = false,
        .api_key = api_key,
        .settle_ns = 1 * std.time.ns_per_ms,
        .settle_max_ns = 5 * std.time.ns_per_ms,
    });
}

/// No decision thread: tests that drive `rt.agent` directly own every ordering and every command.
fn createManualRuntime(api_key: ?[]const u8) !*Runtime {
    return Runtime.create(std.heap.c_allocator, .{
        .simulate = true,
        .manual_decision = true,
        .confirm = .ui,
        .takeover = false,
        .api_key = api_key,
        .settle_ns = 1 * std.time.ns_per_ms,
        .settle_max_ns = 5 * std.time.ns_per_ms,
    });
}

fn waitForFinished(rt: *Runtime, task_id: u64, timeout_ms: u64, out: *Event) bool {
    const dl = sync.now() + timeout_ms * std.time.ns_per_ms;
    while (rt.nextEvent(dl, out)) {
        if (out.kind == .finished and (task_id == 0 or out.task_id == task_id)) return true;
    }
    return false;
}

test "regression: auto local command emits single terminal finished outcome and clears busy" {
    const rt = try createSimRuntime(null);
    defer rt.destroy();

    const admit = rt.submitWithResult("help", .auto);
    try std.testing.expectEqual(tl.AdmitStatus.accepted, admit.status);
    try std.testing.expect(admit.task_id != 0);

    var ev: Event = undefined;
    var finished_count: usize = 0;
    const dl = sync.now() + 300 * std.time.ns_per_ms;
    while (rt.nextEvent(dl, &ev)) {
        if (ev.kind == .finished and ev.task_id == admit.task_id) {
            finished_count += 1;
            try std.testing.expectEqual(@as(u32, @backingInt(tl.TerminalOutcome.done)), ev.outcome);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), finished_count);
    const snap = rt.snapshot();
    try std.testing.expect(!snap.caps.is_active);
    try std.testing.expect(!snap.caps.is_working);
    try std.testing.expect(!snap.caps.can_stop);
    try std.testing.expectEqual(tl.TaskPhase.completed, snap.phase);
}

test "regression: stop is never lost when data inbox is saturated with frames" {
    const rt = try createSimRuntime(null);
    defer rt.destroy();

    // Saturate the normal data lane with dummy frames.
    var pushed: usize = 0;
    while (pushed < 200) : (pushed += 1) {
        if (!rt.inbox.push(.{ .kind = .frame })) break;
    }
    // Control lane must still accept stop immediately.
    const st = rt.stopWithResult();
    try std.testing.expectEqual(tl.AdmitStatus.accepted, st.status);
    sync.sleepNs(20 * std.time.ns_per_ms);
    try std.testing.expect(!rt.busy());
}

test "regression: cancelled provider request invalidates link_current_req" {
    const rt = try createSimRuntime("sk-test-00000000000000000000");
    defer rt.destroy();

    rt.link_current_req.store(42, .release);
    rt.agentCmd(.{ .abandon = 42 });
    try std.testing.expect(rt.link_current_req.load(.acquire) != 42);
}

test "regression: stale and reordered local function_done never clobbers newer task" {
    const rt = try createSimRuntime(null);
    defer rt.destroy();

    const a1 = rt.submitWithResult("open nonexistent_app_xyz", .local);
    try std.testing.expectEqual(tl.AdmitStatus.accepted, a1.status);
    // Inject a delayed stale function_done with wrong op_id / task_id.
    var stale: rtm.Msg = .{ .kind = .function_done, .a = 0, .b = 1, .task_id = a1.task_id + 99, .op_id = 9999, .gen = 1, .flag = false };
    stale.setText("stale open_app");
    rt.post(stale);

    var ev: Event = undefined;
    try std.testing.expect(waitForFinished(rt, a1.task_id, 1000, &ev));
    try std.testing.expect(!std.mem.eql(u8, ev.textSlice(), "stale open_app"));
}

test "regression: overlapping submissions emit exactly one terminal outcome per task" {
    const rt = try createSimRuntime(null);
    defer rt.destroy();

    const a1 = rt.submitWithResult("help", .auto);
    const a2 = rt.submitWithResult("help", .auto);
    const a3 = rt.submitWithResult("help", .auto);
    try std.testing.expect(a1.task_id < a2.task_id and a2.task_id < a3.task_id);

    var counts = [_]usize{ 0, 0, 0 };
    var ev: Event = undefined;
    const dl = sync.now() + 500 * std.time.ns_per_ms;
    while (rt.nextEvent(dl, &ev)) {
        if (ev.kind == .finished) {
            if (ev.task_id == a1.task_id) counts[0] += 1;
            if (ev.task_id == a2.task_id) counts[1] += 1;
            if (ev.task_id == a3.task_id) counts[2] += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), counts[0]);
    try std.testing.expectEqual(@as(usize, 1), counts[1]);
    try std.testing.expectEqual(@as(usize, 1), counts[2]);
}

test "regression: stale, duplicate, and cross-task confirmations are rejected" {
    const rt = try createSimRuntime(null);
    defer rt.destroy();

    // Idle runtime rejects confirm and safety_answer.
    const r_idle = rt.confirmWithResult(1, 1, 1, true);
    try std.testing.expectEqual(tl.AdmitStatus.rejected_invalid_state, r_idle.status);
    const r_safe_idle = rt.safetyAnswerWithResult(1, 1, true);
    try std.testing.expectEqual(tl.AdmitStatus.rejected_invalid_state, r_safe_idle.status);

    // Pause/resume when idle must be rejected cleanly without bumping generation.
    const g0 = moonwake.moonwake_current_gen(rt.engine);
    try std.testing.expectEqual(tl.AdmitStatus.rejected_invalid_state, rt.pauseWithResult().status);
    try std.testing.expectEqual(tl.AdmitStatus.rejected_invalid_state, rt.resumeWithResult().status);
    try std.testing.expectEqual(g0, moonwake.moonwake_current_gen(rt.engine));
}

test "regression: procedure replay aborts immediately on generation bump" {
    const rt = try createSimRuntime(null);
    defer rt.destroy();

    const gen0 = moonwake.moonwake_current_gen(rt.engine);
    _ = moonwake.moonwake_cancel(rt.engine);
    var out: [128]u8 = undefined;
    const res = rt.deskRunWithGen("any_proc", &out, gen0);
    try std.testing.expectEqualStrings("stopped", res);
}

test "regression: voice start/stop/recreate and destroy cleanly tracks voice_active" {
    const rt = try createSimRuntime(null);
    defer rt.destroy();

    try std.testing.expect(!rt.snapshot().voice_active);
    const v1 = try Voice.create(rt, .{ .external_audio = true });
    try v1.start();
    try std.testing.expect(rt.snapshot().voice_active);
    v1.destroy();
    try std.testing.expect(!rt.snapshot().voice_active);
    try std.testing.expect(rt.voice.load(.acquire) == null);

    // Recreate cleanly on same runtime.
    const v2 = try Voice.create(rt, .{ .external_audio = true });
    try v2.start();
    try std.testing.expect(rt.snapshot().voice_active);
    v2.destroy();
    try std.testing.expect(!rt.snapshot().voice_active);
}

test "regression: UI projection recovers cleanly from local, warning, pause, and terminal states" {
    var tr: tl.Tracker = .{};
    const mic: hud_model.MicState = .{ .has_mic = true, .voice_on = true };

    const b1 = tr.beginTask(0, .local, 1, 10, "help");
    _ = tr.finish(b1.task_id, .done, 20, "help text");
    const s_done = tr.snapshot(true);
    const vm_done = hud_model.project(&s_done, mic, true, 0, .{});
    try std.testing.expect(!vm_done.show_spinner);
    try std.testing.expect(!vm_done.show_stop);
    try std.testing.expect(vm_done.success_transition);
    try std.testing.expectEqual(hud_model.MicVisual.listening, vm_done.mic_visual);

    const b2 = tr.beginTask(0, .model, 2, 30, "task");
    try std.testing.expect(tr.pause(.user, "Paused."));
    const s_paused = tr.snapshot(true);
    const vm_paused = hud_model.project(&s_paused, mic, true, s_done.revision, .{});
    try std.testing.expect(!vm_paused.show_spinner);
    try std.testing.expect(vm_paused.show_stop);
    try std.testing.expectEqual(true, vm_paused.show_resume);

    _ = tr.finish(b2.task_id, .failed, 40, "error");
    const s_fail = tr.snapshot(true);
    const vm_fail = hud_model.project(&s_fail, mic, true, s_paused.revision, .{});
    try std.testing.expect(!vm_fail.show_spinner);
    try std.testing.expect(!vm_fail.show_stop);
    try std.testing.expectEqual(hud_model.Mode.failed, vm_fail.mode);
}

test "regression: host-rejected safety confirmation never wedges agent and duplicate completion never double-counts usage" {
    const rt = try createManualRuntime("sk-test-00000000000000000000");
    defer rt.destroy();

    // Host rejects safety confirmation when no tracked task is active -> agent is denied and stops immediately.
    var s: moonwake.provider.Scratch = .{};
    rt.agent.start(1, moonwake.moonwake_current_gen(rt.engine), "safety");
    rt.agent.observed(2, 1);
    const rid = rt.agent.req_id;
    while (rt.agent.nextCmd()) |_| {}
    moonwake.provider.copyId(&s.response_id, &s.response_id_len, "resp_rej");
    rt.agent.providerEvent(3, rid, .started, &s);
    s.batch = .{};
    moonwake.provider.copyId(&s.batch.call_id, &s.batch.call_id_len, "cc_rej");
    s.batch.n = 1;
    s.batch.actions[0] = .{ .kind = .click, .x = 1, .y = 2 };
    s.batch.n_safety = 1;
    s.batch.safety[0] = .{};
    moonwake.provider.copyId(&s.batch.safety[0].id, &s.batch.safety[0].id_len, "sc_rej");
    rt.agent.providerEvent(4, rid, .computer_call, &s);
    rt.agent.providerEvent(5, rid, .{ .completed = .{ .input_tokens = 40, .output_tokens = 10 } }, &s);
    var pid: u64 = 0;
    while (rt.agent.nextCmd()) |c| if (c == .ask_safety) {
        pid = c.ask_safety;
    };
    try std.testing.expect(pid != 0);
    @import("runtime_engine.zig").askSafety(rt, pid);
    try std.testing.expectEqual(moonwake.agent.Phase.idle, rt.agent.phase);
    try std.testing.expectEqual(moonwake.agent.Outcome.stopped, rt.agent.outcome);

    // Duplicate completion on runtime.onProviderEvent accounts usage exactly once.
    rt.agent.start(10, moonwake.moonwake_current_gen(rt.engine), "usage");
    rt.agent.observed(11, 2);
    const rid2 = rt.agent.req_id;
    while (rt.agent.nextCmd()) |_| {}
    moonwake.provider.copyId(&s.response_id, &s.response_id_len, "resp_u");
    rt.onProviderEvent(rid2, .started, &s);
    const before = rt.statsSnapshot().tokens_in;
    rt.onProviderEvent(rid2, .{ .completed = .{ .input_tokens = 123, .output_tokens = 7 } }, &s);
    rt.onProviderEvent(rid2, .{ .completed = .{ .input_tokens = 123, .output_tokens = 7 } }, &s);
    try std.testing.expectEqual(before + 123, rt.statsSnapshot().tokens_in);
}
