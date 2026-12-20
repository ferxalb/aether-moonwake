//! Adversarial regression tests: semantic verification must never accept an unrelated, partial or pre-existing result.
//! Each test pairs the runner's verdict with the independent application oracle (`App`).
const std = @import("std");
const abi = @import("abi.zig");
const desk_mod = @import("desk.zig");
const resolve = @import("resolve.zig");
const hub = @import("procedure.zig");
const fx = @import("procedure_fixture.zig");
const testing = std.testing;
const App = fx.App;
const Lab = fx.Lab;
const Sim = fx.Sim;
const Outcome = fx.Outcome;
const Rig = fx.Rig;
const Runner = hub.Runner;
const Recorder = hub.Recorder;
const Fail = hub.Fail;

test "value_is_param accepts the exact value and rejects prefixes and extra suffixes" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordFill();
    try testing.expectEqual(hub.ExpectKind.value_is_param, r.lab.store.procs[idx].steps[0].expect);
    var run: Runner = .{};
    var sim: Sim = .{};
    try testing.expectEqual(Outcome.verified, try r.fill(idx, "", "alice", &sim, &run));
    try testing.expectEqual(@as(u32, 1), r.a.sets);
    // the application keeps the text but appends a suffix: "alice" is a prefix of what is shown
    var s2: Sim = .{ .post_field = "alice and more" };
    try testing.expect(try r.fill(idx, "", "alice", &s2, &run) != .verified);
    // the application shows only a prefix of the requested text
    var s3: Sim = .{ .post_field = "ali" };
    try testing.expect(try r.fill(idx, "", "alice", &s3, &run) != .verified);
}

test "values beyond the storage capacity are proven by hash, never by a truncated prefix" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordFill();
    var run: Runner = .{};
    var want: [110]u8 = @splat('a');
    var sim: Sim = .{};
    try testing.expectEqual(Outcome.verified, try r.fill(idx, "", &want, &sim, &run));
    // identical for the first 96 bytes, different afterwards: the stored copy is a prefix match only
    var other: [110]u8 = want;
    other[105] = 'b';
    var s2: Sim = .{ .post_field = &other };
    try testing.expect(try r.fill(idx, "", &want, &s2, &run) != .verified);
    var longer: [111]u8 = @splat('a');
    var s3: Sim = .{ .post_field = &longer };
    try testing.expect(try r.fill(idx, "", &want, &s3, &run) != .verified);
}

test "truncated UTF-8 at the storage boundary is exact or rejected, never approximated" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordFill();
    var run: Runner = .{};
    var want: [100]u8 = @splat('a');
    @memcpy(want[94..96], "\xc3\xa9"); // a two-byte character straddling byte 96 (the store cap is 96 bytes)
    var sim: Sim = .{};
    try testing.expectEqual(Outcome.verified, try r.fill(idx, "", &want, &sim, &run));
    var other = want;
    other[99] = 'z';
    var s2: Sim = .{ .post_field = &other };
    try testing.expect(try r.fill(idx, "", &want, &s2, &run) != .verified);
}

test "a value that was already present before the action proves nothing" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordFill();
    var run: Runner = .{};
    var sim: Sim = .{};
    try testing.expectEqual(Outcome.unverified, try r.fill(idx, "alice", "alice", &sim, &run));
    try testing.expectEqual(hub.verify.Reason.preexisting_state, run.unverified_reason);
    r.lab.store.procs[idx].trusted = true;
    run.conclude(&r.lab.store, idx, true);
    try testing.expectEqual(@as(u32, 0), r.lab.store.procs[idx].successes);
    try testing.expectEqual(@as(u32, 1), r.lab.store.procs[idx].unverified);
}

test "an unchanged value with updated metadata is not a value change" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordPress(3);
    try testing.expectEqual(hub.ExpectKind.value_changed, r.lab.store.procs[idx].steps[0].expect);
    const jit = struct {
        fn f(a: *App) void {
            a.jitter += 3; // the status label moves; its text does not change
        }
    };
    var run: Runner = .{};
    var sim: Sim = .{ .apply_from = std.math.maxInt(u32), .hook = jit.f };
    try testing.expect(try r.replay(idx, &sim, &run, false) != .verified);
    try testing.expectEqual(@as(u32, 0), r.a.presses);
    // and the genuine change is verified
    r.a.jitter = 0;
    r.a.setStatus("-");
    var ok: Sim = .{};
    try testing.expectEqual(Outcome.verified, try r.replay(idx, &ok, &run, false));
    try testing.expectEqual(@as(u32, 1), r.a.presses);
}

test "window_changed is bound to the step's window and ignores redraws" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordPress(3);
    r.lab.store.procs[idx].steps[0].expect = .window_changed;
    r.a.other = true;
    const unrelated = struct {
        fn f(a: *App) void {
            a.other_n += 1; // a different application's window changes by itself
        }
    };
    var run: Runner = .{};
    var sim: Sim = .{ .apply_from = std.math.maxInt(u32), .hook = unrelated.f };
    try testing.expect(try r.replay(idx, &sim, &run, false) != .verified);
    // damage in the step's own window without any accessibility change is a redraw, not confirmation
    const redraw = struct {
        fn f(a: *App) void {
            a.t.d.damageRects(1, &.{.{ .x = 60, .y = 60, .w = 20, .h = 20 }});
        }
    };
    r.a.other = false;
    var s2: Sim = .{ .apply_from = std.math.maxInt(u32), .hook = redraw.f };
    try testing.expectEqual(Outcome.unverified, try r.replay(idx, &s2, &run, false));
    try testing.expectEqual(hub.verify.Reason.weak_evidence, run.unverified_reason);
    // a real accessibility content change inside the window still satisfies the legacy expectation
    var ok: Sim = .{};
    try testing.expectEqual(Outcome.verified, try r.replay(idx, &ok, &run, false));
    try testing.expectEqual(@as(u8, 1), run.weak_steps);
}

test "a step without a recorded expectation is unverified and its dependents do not run" {
    const r = try Rig.init();
    defer r.deinit();
    var rec: Recorder = .{};
    try r.begin(&rec, "two");
    try fx.recordStep(&r.a, &rec, .press, 3, 0, "", 10);
    try fx.recordStep(&r.a, &rec, .press, 5, 0, "", 20);
    const idx = try r.finish(&rec);
    r.lab.store.procs[idx].steps[0].expect = .none;
    r.a.setStatus("-");
    r.a.checked = false;
    r.a.presses = 0;
    r.a.toggles = 0;
    var run: Runner = .{};
    var sim: Sim = .{};
    try testing.expectEqual(Outcome.unverified, try r.replay(idx, &sim, &run, false));
    try testing.expectEqual(hub.verify.Reason.no_expectation, run.unverified_reason);
    try testing.expectEqual(@as(u32, 1), r.a.presses);
    try testing.expectEqual(@as(u32, 0), r.a.toggles); // the dependent step never ran
    try testing.expectEqual(@as(u8, 0), run.unverified_step);
}

test "title_changed does not follow a reused window slot" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordPress(3);
    r.lab.store.procs[idx].steps[0].expect = .title_changed;
    const swap = struct {
        fn f(a: *App) void {
            const d = a.t.d;
            a.main_open = false;
            _ = d.updateWindow(2, .{ .window_id = 5, .flags = abi.WindowFlag.closed }, "", "");
            // the freed slot is reused by another document of the same application
            _ = d.updateWindow(3, .{ .window_id = 6, .pid = 4, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 400, .y = 50, .w = 300, .h = 400 } }, "Other document", "editor");
        }
    };
    var run: Runner = .{};
    var sim: Sim = .{ .hook = swap.f };
    try testing.expect(try r.replay(idx, &sim, &run, false) != .verified);
}

test "title_changed on the same window is verified" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordPress(3);
    r.lab.store.procs[idx].steps[0].expect = .title_changed;
    const retitle = struct {
        fn f(a: *App) void {
            _ = a.t.d.updateWindow(2, .{ .window_id = 5, .pid = 4, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 50, .y = 50, .w = 300, .h = 400 } }, "Editor*", "");
        }
    };
    var run: Runner = .{};
    var sim: Sim = .{ .hook = retitle.f };
    try testing.expectEqual(Outcome.verified, try r.replay(idx, &sim, &run, false));
}

test "state_changed requires the same control; a recreated control is not a transition" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordPress(5);
    try testing.expectEqual(hub.ExpectKind.state_changed, r.lab.store.procs[idx].steps[0].expect);
    var run: Runner = .{};
    var ok: Sim = .{};
    try testing.expectEqual(Outcome.verified, try r.replay(idx, &ok, &run, false));
    r.a.checked = false;
    r.a.toggles = 0;
    const recreate = struct {
        fn f(a: *App) void {
            a.checked = true; // changed by something else, and the control was rebuilt under the same id
            _ = a.t.d.removeIncremental(2, 5);
        }
    };
    var sim: Sim = .{ .apply_from = std.math.maxInt(u32), .hook = recreate.f };
    try testing.expectEqual(Outcome.unverified, try r.replay(idx, &sim, &run, false));
    try testing.expectEqual(hub.verify.Reason.identity_changed, run.unverified_reason);
}

test "appears and gone: pre-existing states and stale snapshots are not evidence" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordPress(3);
    var st = &r.lab.store.procs[idx].steps[0];
    r.a.extra = true;
    r.a.snap(60);
    st.exp_anchor = resolve.makeAnchor(r.a.t.d, r.a.slotOf(6), null).?;
    r.a.extra = false;
    st.expect = .appears;
    const open = struct {
        fn f(a: *App) void {
            a.extra = true;
        }
    };
    var run: Runner = .{};
    var sim: Sim = .{ .hook = open.f };
    try testing.expectEqual(Outcome.verified, try r.replay(idx, &sim, &run, false));
    // the control is already there before the action
    r.a.extra = true;
    var s2: Sim = .{};
    try testing.expectEqual(Outcome.unverified, try r.replay(idx, &s2, &run, false));
    try testing.expectEqual(hub.verify.Reason.preexisting_state, run.unverified_reason);
    // gone: absent before the action is not evidence; removed from a stale (unrefreshed) mirror is not either
    st.expect = .gone;
    r.a.extra = false;
    var s3: Sim = .{};
    try testing.expectEqual(Outcome.unverified, try r.replay(idx, &s3, &run, false));
    try testing.expectEqual(hub.verify.Reason.preexisting_state, run.unverified_reason);
}

test "imported procedures earn trust only from fully verified strong evidence" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordPress(3);
    const p = &r.lab.store.procs[idx];
    var run: Runner = .{};
    p.trusted = false;
    var weak: Sim = .{};
    p.steps[0].expect = .window_changed;
    try testing.expectEqual(Outcome.verified, try r.replay(idx, &weak, &run, true));
    run.conclude(&r.lab.store, idx, true);
    try testing.expect(!p.trusted); // legacy weak evidence never promotes
    try testing.expectEqual(@as(u32, 1), p.successes);
    p.steps[0].expect = .none;
    r.a.setStatus("-");
    var none: Sim = .{};
    try testing.expectEqual(Outcome.unverified, try r.replay(idx, &none, &run, true));
    run.conclude(&r.lab.store, idx, true);
    try testing.expect(!p.trusted);
    try testing.expectEqual(@as(u32, 1), p.successes); // an uncertain run is not a success
    p.steps[0].expect = .value_changed;
    r.a.setStatus("-");
    var strong: Sim = .{};
    try testing.expectEqual(Outcome.verified, try r.replay(idx, &strong, &run, true));
    run.conclude(&r.lab.store, idx, true);
    try testing.expect(p.trusted);
}

test "a platform that delivers only a prefix can never prove a longer value" {
    const r = try Rig.init();
    defer r.deinit();
    const idx = try r.recordFill();
    var run: Runner = .{};
    var want: [110]u8 = @splat('a');
    // the value really is the wanted text, but only its first 95 bytes are observable: unverified, never ok
    r.a.platform_cap = 95;
    var sim: Sim = .{};
    try testing.expectEqual(Outcome.unverified, try r.fill(idx, "", &want, &sim, &run));
    try testing.expectEqual(hub.verify.Reason.value_truncated, run.unverified_reason);
    try testing.expectEqual(@as(u32, 1), r.a.sets);
    // a different value that shares no prefix with the request is simply not the requested one
    var other: [110]u8 = @splat('b');
    var s2: Sim = .{ .post_field = &other };
    try testing.expectEqual(Outcome.failed, try r.fill(idx, "", &want, &s2, &run));
    // short values are unaffected by the platform capacity
    r.a.platform_cap = 95;
    var s3: Sim = .{};
    try testing.expectEqual(Outcome.verified, try r.fill(idx, "", "alice", &s3, &run));
}
