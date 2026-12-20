//! Regression tests for procedure replay: safe-repeat identity binding, preserved pre-state across uncertain retries,
//! truncated pre-action evidence, outcome persistence, unexpected-window capacity boundaries, and Chromium replay.
const std = @import("std");
const abi = @import("abi.zig");
const desk_mod = @import("desk.zig");
const resolve = @import("resolve.zig");
const hub = @import("procedure.zig");
const fx = @import("procedure_fixture.zig");
const testing = std.testing;
const testUp = desk_mod.testUp;
const App = fx.App;
const Rig = fx.Rig;
const Sim = fx.Sim;
const Runner = hub.Runner;
const Fail = hub.Fail;

fn replaceName(a: *App, now: u64, new_id: u64, win_id: u64, value: []const u8) void {
    const d = a.t.d;
    const ws = d.updateWindow(now, .{ .window_id = win_id, .pid = 4, .flags = abi.WindowFlag.visible, .bounds = .{ .x = a.ox, .y = 50, .w = 300, .h = 400 } }, "Editor", "editor").?;
    d.beginSnapshot(ws);
    _ = d.upsert(now, ws, testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = a.ox, .y = 50, .w = 300, .h = 400 }, "Editor", ""));
    _ = d.upsert(now, ws, testUp(new_id, 1, 3, abi.AxFlag.enabled | abi.AxFlag.editable, .{ .x = a.ox + 10, .y = 60, .w = 200, .h = 24 }, "Name", value));
    _ = d.upsert(now, ws, testUp(3, 1, 2, abi.AxFlag.enabled, .{ .x = a.ox + 10, .y = 100, .w = 80, .h = 30 }, "Apply", ""));
    _ = d.upsert(now, ws, testUp(4, 1, 5, abi.AxFlag.enabled, .{ .x = a.ox + 10, .y = 150, .w = 200, .h = 24 }, "Status", a.status[0..a.status_len]));
    _ = d.upsert(now, ws, testUp(5, 1, 6, abi.AxFlag.enabled, .{ .x = a.ox + 10, .y = 200, .w = 100, .h = 24 }, "Enable", ""));
    d.endSnapshot(now, ws);
}

fn prepareSetRetry(r: *Rig, idx: usize, run: *Runner, want: []const u8) !u64 {
    r.a.setField("");
    r.a.snap(100);
    try testing.expectEqual(Fail.none, run.start(r.a.t.d, &r.lab.store, idx, 100, false));
    try testing.expect(run.setParam("name", want));
    run.bind(1, 1, 7);
    const nx1 = run.next(r.a.t.d, 100, null);
    try testing.expect(nx1 == .act);
    const tok1 = nx1.act.token;
    try testing.expectEqual(@as(?Fail, null), run.executedResult(tok1, 110, .unverified, 1000));
    try testing.expectEqual(hub.Verify.pending, run.poll(r.a.t.d, 500));
    try testing.expectEqual(hub.Verify.retry, run.poll(r.a.t.d, 1200));
    return r.a.t.d.elem(nx1.act.slot).?.id;
}

test "safe repeat binds to original element id, node generation and window id" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordFill();

    // 1. Replacement element with same label, role and layout (id 2 -> 102): refuse before dispatch.
    {
        var run: Runner = .{};
        _ = try prepareSetRetry(r, idx, &run, "alice");
        replaceName(&r.a, 1250, 102, 5, "");
        const nx2 = run.next(r.a.t.d, 1250, null);
        try testing.expect(nx2 == .fail);
        try testing.expectEqual(hub.RunOutcome.unverified, run.outcome);
        try testing.expectEqual(hub.verify.Reason.identity_changed, run.unverified_reason);
    }

    // 2. Recreated control (same element id 2, bumped node generation): refuse before dispatch.
    {
        var run: Runner = .{};
        _ = try prepareSetRetry(r, idx, &run, "alice");
        _ = r.a.t.d.removeIncremental(1220, 2);
        r.a.snap(1250);
        const nx2 = run.next(r.a.t.d, 1250, null);
        try testing.expect(nx2 == .fail);
        try testing.expectEqual(hub.RunOutcome.unverified, run.outcome);
        try testing.expectEqual(hub.verify.Reason.identity_changed, run.unverified_reason);
    }

    // 3. Different window id (5 -> 42) with same element id 2: refuse before dispatch.
    {
        var run: Runner = .{};
        _ = try prepareSetRetry(r, idx, &run, "alice");
        _ = r.a.t.d.updateWindow(1220, .{ .window_id = 5, .flags = abi.WindowFlag.closed }, "", "");
        replaceName(&r.a, 1250, 2, 42, "");
        const nx2 = run.next(r.a.t.d, 1250, null);
        try testing.expect(nx2 == .fail);
        try testing.expectEqual(hub.RunOutcome.unverified, run.outcome);
        try testing.expectEqual(hub.verify.Reason.identity_changed, run.unverified_reason);
    }

    // 4. Exact same identity (id 2, same gen, win_id 5): safe repeat proceeds.
    {
        var run: Runner = .{};
        const orig_id = try prepareSetRetry(r, idx, &run, "alice");
        r.a.snap(1250);
        const nx2 = run.next(r.a.t.d, 1250, null);
        try testing.expect(nx2 == .act);
        try testing.expectEqual(orig_id, r.a.t.d.elem(nx2.act.slot).?.id);
    }
}

test "confirmed non-run allows fresh target resolution on replacement control" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordFill();
    var run: Runner = .{};
    r.a.setField("");
    r.a.snap(100);
    try testing.expectEqual(Fail.none, run.start(r.a.t.d, &r.lab.store, idx, 100, false));
    try testing.expect(run.setParam("name", "alice"));
    run.bind(1, 1, 7);
    const nx1 = run.next(r.a.t.d, 100, null);
    try testing.expect(nx1 == .act);
    try testing.expectEqual(@as(?Fail, null), run.executedResult(nx1.act.token, 110, .retryable, 1000));
    replaceName(&r.a, 120, 102, 5, "");
    const nx2 = run.next(r.a.t.d, 120, null);
    try testing.expect(nx2 == .act);
    try testing.expectEqual(@as(u64, 102), r.a.t.d.elem(nx2.act.slot).?.id);
}

test "pre-state is preserved when .unverified is followed by .retryable and a delayed write" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordFill();
    var run: Runner = .{};
    _ = try prepareSetRetry(r, idx, &run, "alice");

    // Dispatch 2 runs against the same element and reports .retryable (confirmed dispatch 2 did not run).
    r.a.snap(1250);
    const nx2 = run.next(r.a.t.d, 1250, null);
    try testing.expect(nx2 == .act);
    try testing.expectEqual(@as(?Fail, null), run.executedResult(nx2.act.token, 1260, .retryable, 1000));

    // Dispatch 1's delayed write lands before dispatch 3 is prepared.
    r.a.setField("alice");
    r.a.snap(1270);
    const nx3 = run.next(r.a.t.d, 1270, null);
    try testing.expect(nx3 == .act);
    try testing.expectEqual(@as(?Fail, null), run.executedResult(nx3.act.token, 1280, .done, 1000));
    // Must verify against the ORIGINAL empty pre-state, never falsely report preexisting_state.
    try testing.expectEqual(hub.Verify.ok, run.poll(r.a.t.d, 1290));
    try testing.expect(run.next(r.a.t.d, 1300, null) == .done);
    try testing.expectEqual(hub.RunOutcome.verified, run.outcome);
}

test "truncated pre-action evidence does not cause false preexisting verdict" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordFill();
    const want = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    var longer: [105]u8 = @splat('a');
    longer[100] = 'b';
    // Pre-action value is longer than platform_cap (95): prefix equals `want` (95 'a's), so its hash matches valueHash(want),
    // but value_truncated is set. Replacing it with the complete 95-byte `want` must verify, not return preexisting.
    r.a.platform_cap = 95;
    var run: Runner = .{};
    var sim: Sim = .{};
    try testing.expectEqual(fx.Outcome.verified, try r.fill(idx, &longer, want, &sim, &run));

    // Complete pre-action evidence equal to `want` still returns preexisting_state.
    r.a.platform_cap = null;
    var s2: Sim = .{};
    try testing.expectEqual(fx.Outcome.unverified, try r.fill(idx, want, want, &s2, &run));
    try testing.expectEqual(hub.verify.Reason.preexisting_state, run.unverified_reason);
}

test "procedure codec persists unverified counter and defaults missing field to zero" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordPress(3);
    r.lab.store.procs[idx].successes = 2;
    r.lab.store.procs[idx].failures = 1;
    r.lab.store.procs[idx].unverified = 4;

    var buf: [8192]u8 = undefined;
    const n = hub.serialize(&r.lab.store, &buf).?;
    try testing.expect(std.mem.indexOf(u8, buf[0..n], "unverified=4") != null);

    var procs2: [4]hub.Procedure = undefined;
    var store2 = hub.Store.init(&procs2);
    const res = hub.load(&store2, buf[0..n]);
    try testing.expectEqual(@as(u32, 1), res.loaded);
    const loaded = &store2.procs[store2.find("press").?];
    try testing.expectEqual(@as(u32, 2), loaded.successes);
    try testing.expectEqual(@as(u32, 1), loaded.failures);
    try testing.expectEqual(@as(u32, 4), loaded.unverified);

    // Legacy file without `unverified=` loads with unverified == 0.
    var legacy_buf: [8192]u8 = undefined;
    const needle = " unverified=4";
    const at = std.mem.indexOf(u8, buf[0..n], needle).?;
    @memcpy(legacy_buf[0..at], buf[0..at]);
    const tail = buf[at + needle.len .. n];
    @memcpy(legacy_buf[at..][0..tail.len], tail);
    var procs3: [4]hub.Procedure = undefined;
    var store3 = hub.Store.init(&procs3);
    const res3 = hub.load(&store3, legacy_buf[0 .. at + tail.len]);
    try testing.expectEqual(@as(u32, 1), res3.loaded);
    try testing.expectEqual(@as(u32, 0), store3.procs[store3.find("press").?].unverified);
}

test "unexpected-window capacity boundary: 16 tracked vs 17 disabled, met refreshes baseline" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordPress(3);
    const d = r.a.t.d;

    // Open 15 extra windows of the same app (total 16 including window 5) -> guard stays active.
    for (0..15) |i| {
        const wid: u64 = 200 + i;
        _ = d.updateWindow(10, .{ .window_id = wid, .pid = 4, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 0, .y = 0, .w = 40, .h = 40 } }, "Aux", "editor").?;
    }
    r.a.snap(20);
    var run: Runner = .{};
    try testing.expectEqual(Fail.none, run.start(d, &r.lab.store, idx, 20, false));
    try testing.expect(run.base_ok);
    try testing.expectEqual(@as(u8, 16), run.n_base);
    // 17th visible window triggers unexpected_window on resolution fault.
    r.a.hide_apply = true;
    r.a.dialog = true;
    r.a.snap(30);
    try testing.expectEqual(Fail.unexpected_window, run.next(d, 30, null).fail);

    // Close dialog, keep 17 windows at start -> guard disables cleanly (base_ok == false).
    r.a.hide_apply = false;
    r.a.dialog = false;
    _ = d.updateWindow(35, .{ .window_id = 300, .pid = 4, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 0, .y = 0, .w = 40, .h = 40 } }, "Extra17", "editor").?;
    r.a.snap(40);
    try testing.expectEqual(Fail.none, run.start(d, &r.lab.store, idx, 40, false));
    try testing.expect(!run.base_ok);
    // Anchor missing now falls through to bounded wait instead of unexpected_window.
    r.a.hide_apply = true;
    r.a.dialog = true;
    r.a.snap(50);
    try testing.expect(run.next(d, 50, null) == .wait);

    // Verify met expectation refreshes baseline without checking for an unexpected dialog opened before poll().
    r.a.hide_apply = false;
    r.a.dialog = false;
    for (0..16) |i| {
        const wid: u64 = 200 + i;
        _ = d.updateWindow(55, .{ .window_id = wid, .flags = abi.WindowFlag.closed }, "", "");
    }
    _ = d.updateWindow(55, .{ .window_id = 300, .flags = abi.WindowFlag.closed }, "", "");
    r.a.setStatus("-");
    r.a.snap(60);
    try testing.expectEqual(Fail.none, run.start(d, &r.lab.store, idx, 60, false));
    try testing.expect(run.base_ok);
    try testing.expectEqual(@as(u8, 1), run.n_base);
    const nx = run.next(d, 60, null);
    try testing.expect(nx == .act);
    try testing.expectEqual(@as(?Fail, null), run.executedResult(nx.act.token, 65, .done, 1000));
    r.a.setStatus("applied 1");
    r.a.dialog = true; // opens alongside the met expectation
    r.a.snap(70);
    try testing.expectEqual(hub.Verify.ok, run.poll(d, 70));
    try testing.expectEqual(@as(u8, 2), run.n_base); // baseline now includes dialog window 6
}

test "chromium-style procedure replay deduplicates wrapper labels and verifies value" {
    var t = try desk_mod.TestDesk.init(.{});
    defer t.deinit();
    const d = t.d;
    const w = d.updateWindow(0, .{ .window_id = 77, .pid = 9, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 0, .y = 0, .w = 800, .h = 600 } }, "WebApp - Chromium", "chromium").?;
    const snapWeb = struct {
        fn f(dk: *desk_mod.Desk, ws: u16, now: u64, val: []const u8, show_btn: bool) void {
            dk.beginSnapshot(ws);
            _ = dk.upsert(now, ws, testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = 0, .y = 0, .w = 800, .h = 600 }, "WebApp", ""));
            _ = dk.upsert(now, ws, testUp(2, 1, 2, abi.AxFlag.enabled, .{ .x = 10, .y = 8, .w = 32, .h = 24 }, "Back", ""));
            _ = dk.upsert(now, ws, testUp(3, 1, 2, abi.AxFlag.enabled, .{ .x = 46, .y = 8, .w = 32, .h = 24 }, "Forward", ""));
            _ = dk.upsert(now, ws, testUp(4, 1, 2, abi.AxFlag.enabled, .{ .x = 82, .y = 8, .w = 32, .h = 24 }, "Reload", ""));
            // Chromium emits nested group wrappers sharing the same accessible name as their inner controls.
            _ = dk.upsert(now, ws, testUp(10, 1, 12, abi.AxFlag.enabled, .{ .x = 20, .y = 40, .w = 240, .h = 28 }, "Search", ""));
            _ = dk.upsert(now, ws, testUp(11, 10, 3, abi.AxFlag.enabled | abi.AxFlag.editable, .{ .x = 20, .y = 40, .w = 240, .h = 28 }, "Search", val));
            if (show_btn) {
                _ = dk.upsert(now, ws, testUp(20, 1, 12, abi.AxFlag.enabled, .{ .x = 270, .y = 40, .w = 80, .h = 28 }, "Go", ""));
                _ = dk.upsert(now, ws, testUp(21, 20, 2, abi.AxFlag.enabled, .{ .x = 270, .y = 40, .w = 80, .h = 28 }, "Go", ""));
            }
            dk.endSnapshot(now, ws);
        }
    }.f;

    snapWeb(d, w, 1, "", true);
    var lab: fx.Lab = .{};
    lab.setup();
    var rec: hub.Recorder = .{};
    try testing.expect(rec.begin("web_search", "chromium", d.wins[w].app_hash));
    const p1 = try rec.declareParam("query");
    try rec.beginStep(d, .set_value, d.store.find(11).?, p1, 0, 0, null);
    snapWeb(d, w, 2, "moonwake", true);
    rec.endStep(d, true);
    const idx = try rec.finish(d, &lab.store);

    // Reset and replay with delayed render of Go wrapper (should not interfere with Search field) and value verification.
    snapWeb(d, w, 10, "", false);
    var run: Runner = .{};
    try testing.expectEqual(Fail.none, run.start(d, &lab.store, idx, 10, false));
    try testing.expect(run.setParam("query", "widgets"));
    run.bind(1, 1, 3);
    const nx = run.next(d, 10, null);
    try testing.expect(nx == .act);
    try testing.expectEqual(@as(u64, 11), d.elem(nx.act.slot).?.id);
    try testing.expectEqual(@as(?Fail, null), run.executedResult(nx.act.token, 15, .done, 1000));
    snapWeb(d, w, 20, "widgets", true);
    try testing.expectEqual(hub.Verify.ok, run.poll(d, 20));
    try testing.expect(run.next(d, 25, null) == .done);
    run.conclude(&lab.store, idx, true);
    try testing.expectEqual(@as(u32, 1), lab.store.procs[idx].successes);
}
