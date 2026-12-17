//! Engine behavior tests: budgets, adversity and long runs.
const std = @import("std");
const testing = std.testing;
const abi = @import("abi.zig");
const root = @import("root.zig");
const Engine = @import("engine.zig").Engine;
const no_deadline = @import("engine.zig").no_deadline;
const hub_tests = @import("tests.zig");

const ms = hub_tests.ms;
const H = hub_tests.H;
const cfgDefault = hub_tests.cfgDefault;
const propose = hub_tests.propose;
const result = hub_tests.result;

test "sched_plan: human takeover during action verification halts immediately" {
    var cfg = cfgDefault();
    cfg.flags = abi.ConfigFlag.sched_v2;
    var h = try H.init(cfg);
    defer h.deinit();
    const o0 = try h.session();
    _ = h.feed(.{ .kind = abi.Ev.action_propose, .u = .{ .propose = .{
        .action_id = 1,
        .planned_at = o0.seq,
        .gen = o0.gen,
        .kind = abi.ActionKind.click,
        .x = 100,
        .y = 100,
    } } });
    const c1 = h.poll();
    try testing.expect(H.find(c1, abi.Cmd.post_input) != null);
    // action_result enters verify window (act_len == 0, verify != null)
    _ = h.feed(.{ .kind = abi.Ev.action_result, .u = .{ .result = .{ .action_id = 1, .ok = 1 } } });
    _ = h.poll();
    // human input during verify must trigger takeover
    _ = h.feed(.{ .kind = abi.Ev.user_input, .u = .{ .input = .{ .device = 1, .x = 200, .y = 200 } } });
    const c2 = h.poll();
    const gc = H.find(c2, abi.Cmd.gen_changed) orelse return error.MissingGenChanged;
    try testing.expectEqual(abi.GenReason.takeover, gc.u.gen.reason);
    try testing.expectEqual(@as(u32, 1), h.e.statsSnapshot().takeover);
}

test "session stop clears active_until and burst deadlines so idle returns MOONWAKE_NO_DEADLINE" {
    var cfg = cfgDefault();
    cfg.flags = abi.ConfigFlag.sched_v2;
    var h = try H.init(cfg);
    defer h.deinit();
    const o0 = try h.session();
    // create an open continuous burst in recur table
    const r = abi.Rect{ .x = 10, .y = 10, .w = 40, .h = 40 };
    for (0..4) |_| {
        h.adv(50 * ms);
        _ = h.frame(&.{r});
        _ = h.poll();
    }
    // also run an action so active_until would be set
    _ = h.feed(.{ .kind = abi.Ev.action_propose, .u = .{ .propose = .{
        .action_id = 2,
        .planned_at = o0.seq,
        .gen = o0.gen,
        .kind = abi.ActionKind.key,
        .arg = 36,
    } } });
    _ = h.poll();
    _ = h.feed(.{ .kind = abi.Ev.action_result, .u = .{ .result = .{ .action_id = 2, .ok = 1 } } });
    // end session -> must immediately emit set_capture(0) and return MOONWAKE_NO_DEADLINE
    _ = h.feed(.{ .kind = abi.Ev.session, .u = .{ .session = .{ .active = 0 } } });
    const c = h.poll();
    const sc = H.find(c, abi.Cmd.set_capture) orelse return error.MissingSetCapture;
    try testing.expectEqual(@as(u64, 0), sc.u.capture.interval_ns);
    try testing.expectEqual(no_deadline, h.deadline);
}

test "snapshot-bound focus change rejects actions planned for previous window" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    _ = h.feed(.{ .kind = abi.Ev.focus, .u = .{ .focus = .{ .pid = 100, .window_id = 1 } } });
    const o0 = try h.session();
    // Focus switches to a different window after o0.seq
    _ = h.feed(.{ .kind = abi.Ev.focus, .u = .{ .focus = .{ .pid = 200, .window_id = 2 } } });
    _ = propose(&h, 55, o0.gen, o0.seq, abi.ActionKind.click, 100, 100, 0, 0, "");
    const c = h.poll();
    const rej = H.find(c, abi.Cmd.reject) orelse return error.MissingReject;
    try testing.expectEqual(@as(u64, 55), rej.id);
    try testing.expectEqual(abi.RejectReason.focus_changed, rej.u.reject.reason);
}

test "voice barge-in stops audio and cancels model without halting in-flight action" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    const o0 = try h.session();
    _ = propose(&h, 7, o0.gen, o0.seq, abi.ActionKind.key, 0, 0, 0, 0, "");
    const c1 = h.poll();
    try testing.expect(H.find(c1, abi.Cmd.post_input) != null);
    const gen_before = h.e.gen;
    _ = h.feed(.{ .kind = abi.Ev.speech_onset, .u = .{ .speech_onset = .{ .active = 1 } } });
    const c2 = h.poll();
    try testing.expect(H.find(c2, abi.Cmd.audio_stop) != null);
    try testing.expect(H.find(c2, abi.Cmd.provider_cancel) != null);
    try testing.expect(H.find(c2, abi.Cmd.gen_changed) == null);
    try testing.expectEqual(gen_before, h.e.gen);
}

test "untrusted model risk=0 on consequential button still triggers Zig confirmation" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    const del_rect: abi.Rect = .{ .x = 20, .y = 20, .w = 100, .h = 30 };
    _ = h.feed(.{ .kind = abi.Ev.ax_upsert, .u = .{ .ax = .{
        .id = 88,
        .role = 2,
        .flags = abi.AxFlag.enabled,
        .frame = del_rect,
        .label = .{ .ptr = "Delete All".ptr, .len = 10 },
    } } });
    const o0 = try h.session();
    // Model claims risk=0 on "Delete All"
    _ = propose(&h, 99, o0.gen, o0.seq, abi.ActionKind.click, 50, 35, 88, 0, "");
    const c = h.poll();
    const conf = H.find(c, abi.Cmd.confirm_request) orelse return error.MissingConfirm;
    try testing.expectEqual(@as(u64, 99), conf.id);
    try testing.expect(H.find(c, abi.Cmd.post_input) == null);
}

test "live correction bumps generation, marks obsolete turns, and requests keyframe" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    const o0 = try h.session();
    h.e.ctx.setGoal("Open notes");
    h.e.ctx.push(h.t, o0.gen, @import("context.zig").TurnRole.assistant_text, "Clicking wrong target");
    const corr = "No, click Save instead";
    _ = h.feed(.{ .kind = abi.Ev.correction, .u = .{ .correction = .{
        .mode = 0,
        .text = .{ .ptr = corr.ptr, .len = corr.len },
    } } });
    const c = h.poll();
    const gc = H.find(c, abi.Cmd.gen_changed) orelse return error.MissingGenChanged;
    try testing.expectEqual(abi.GenReason.correction, gc.u.gen.reason);
    try testing.expectEqual(o0.gen + 1, gc.gen);
    var buf: [512]u8 = undefined;
    const n = h.e.ctx.formatSummary(0, 0, h.e.seq, h.e.gen, &buf);
    const out = buf[0..@min(n, buf.len)];
    try testing.expect(std.mem.indexOf(u8, out, "Clicking wrong target") == null);
    try testing.expect(std.mem.indexOf(u8, out, "No, click Save instead") != null);
}

test "pure zig semantic element matcher ranks interactive exact match first" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    _ = h.feed(.{
        .kind = abi.Ev.ax_upsert,
        .u = .{
            .ax = .{
                .id = 1,
                .role = 12, // group
                .flags = abi.AxFlag.enabled,
                .frame = .{ .x = 0, .y = 0, .w = 400, .h = 300 },
                .label = .{ .ptr = "Save Panel".ptr, .len = 10 },
            },
        },
    });
    _ = h.feed(.{
        .kind = abi.Ev.ax_upsert,
        .u = .{
            .ax = .{
                .id = 2,
                .role = 2, // button
                .flags = abi.AxFlag.enabled,
                .frame = .{ .x = 20, .y = 20, .w = 80, .h = 28 },
                .label = .{ .ptr = "Save".ptr, .len = 4 },
            },
        },
    });
    var matches: [4]@import("elements.zig").Store.Match = undefined;
    const n = h.e.store.matchQuery("save", &matches);
    try testing.expectEqual(@as(u32, 2), n);
    try testing.expectEqual(@as(u64, 2), matches[0].id);
    try testing.expectEqual(@as(u32, 1), matches[0].exact);
}

test "background_first: unrelated human input does not interrupt background semantic action; same-window input does" {
    var cfg = cfgDefault();
    cfg.flags = abi.ConfigFlag.background_first;
    var h = try H.init(cfg);
    defer h.deinit();

    // Window A (agent target) and Window B (human workspace)
    _ = h.feed(.{ .kind = abi.Ev.window_state, .u = .{ .window_state = .{
        .window_id = 100,
        .pid = 10,
        .flags = abi.WindowFlag.visible,
        .bounds = .{ .x = 0, .y = 0, .w = 600, .h = 500 },
    } } });
    _ = h.feed(.{ .kind = abi.Ev.window_state, .u = .{ .window_state = .{
        .window_id = 200,
        .pid = 20,
        .flags = abi.WindowFlag.visible,
        .bounds = .{ .x = 700, .y = 0, .w = 600, .h = 500 },
    } } });
    _ = h.feed(.{
        .kind = abi.Ev.ax_upsert,
        .u = .{
            .ax = .{
                .id = 55,
                .role = 2, // button
                .flags = abi.AxFlag.enabled | abi.AxFlag.authoritative,
                .frame = .{ .x = 50, .y = 60, .w = 100, .h = 30 },
                .label = .{ .ptr = "Increment".ptr, .len = 9 },
            },
        },
    });
    const o0 = try h.session();

    // Propose background semantic action on Window A
    _ = h.feed(.{ .kind = abi.Ev.action_propose, .u = .{ .propose = .{
        .action_id = 1,
        .planned_at = o0.seq,
        .target = 55,
        .gen = o0.gen,
        .kind = abi.ActionKind.ax_press,
        .x = 100,
        .y = 75,
        .window_id = 100,
    } } });
    const c1 = h.poll();
    try testing.expect(H.find(c1, abi.Cmd.post_input) != null);
    const cu = H.find(c1, abi.Cmd.cursor_update) orelse return error.MissingCursorUpdate;
    try testing.expectEqual(@as(u32, 1), cu.u.cursor.visible);
    try testing.expectEqual(abi.ExecLane.background_semantic, cu.u.cursor.lane);
    try testing.expectEqual(@as(i32, 100), cu.u.cursor.x);
    try testing.expectEqual(@as(i32, 75), cu.u.cursor.y);
    try testing.expectEqual(@as(u64, 100), cu.u.cursor.window_id);

    // Human moves mouse, clicks, and types in Window B -> must NOT cause takeover or cancel
    _ = h.feed(.{ .kind = abi.Ev.user_input, .u = .{ .input = .{
        .flags = abi.UserInputFlag.pointer | abi.UserInputFlag.click,
        .x = 900,
        .y = 200,
        .pid = 20,
        .window_id = 200,
    } } });
    _ = h.feed(.{ .kind = abi.Ev.user_input, .u = .{ .input = .{
        .flags = abi.UserInputFlag.keyboard,
        .pid = 20,
        .window_id = 200,
    } } });
    try testing.expectEqual(o0.gen, root.moonwake_current_gen(h.e));
    var st: abi.Stats = .{};
    _ = root.moonwake_stats(h.e, &st);
    try testing.expectEqual(@as(u32, 0), st.takeover);

    // Complete action 1
    _ = h.feed(.{ .kind = abi.Ev.action_result, .u = .{ .result = .{ .action_id = 1, .ok = 1 } } });
    const c2 = h.poll();
    try testing.expect(H.find(c2, abi.Cmd.action_done) != null);

    // Propose second background action on Window A, then human clicks INSIDE Window A -> CONFLICT!
    _ = h.feed(.{ .kind = abi.Ev.action_propose, .u = .{ .propose = .{
        .action_id = 2,
        .planned_at = o0.seq,
        .target = 55,
        .gen = o0.gen,
        .kind = abi.ActionKind.ax_press,
        .x = 100,
        .y = 75,
        .window_id = 100,
    } } });
    _ = h.poll();
    _ = h.feed(.{ .kind = abi.Ev.user_input, .u = .{ .input = .{
        .flags = abi.UserInputFlag.pointer | abi.UserInputFlag.click,
        .x = 120,
        .y = 80,
        .pid = 10,
        .window_id = 100,
    } } });
    const c3 = h.poll();
    const gc = H.find(c3, abi.Cmd.gen_changed) orelse return error.MissingConflictGen;
    try testing.expectEqual(abi.GenReason.conflict, gc.u.gen.reason);
    var cs: abi.CursorState = .{};
    try testing.expectEqual(abi.Status.ok, root.moonwake_cursor_state(h.e, &cs));
    try testing.expectEqual(@as(u32, 0), cs.visible);
}

test "background_first: foreground input never executes silently; requires explicit auth or confirmation" {
    var cfg = cfgDefault();
    cfg.flags = abi.ConfigFlag.background_first;
    var h = try H.init(cfg);
    defer h.deinit();
    const o0 = try h.session();

    // Unauthorized foreground click -> confirm_request, not post_input
    _ = propose(&h, 10, o0.gen, o0.seq, abi.ActionKind.click, 300, 300, 0, 0, "");
    const c1 = h.poll();
    try testing.expect(H.find(c1, abi.Cmd.confirm_request) != null);
    try testing.expect(H.find(c1, abi.Cmd.post_input) == null);

    // Decline -> rejected with foreground_required
    _ = h.feed(.{ .kind = abi.Ev.confirm, .u = .{ .confirm = .{ .action_id = 10, .approved = 0 } } });
    const c2 = h.poll();
    const r = H.find(c2, abi.Cmd.reject) orelse return error.MissingReject;
    try testing.expectEqual(abi.RejectReason.foreground_required, r.u.reject.reason);

    // Explicit foreground authorization allows foreground click, and human input strictly preempts it
    _ = h.feed(.{ .kind = abi.Ev.foreground_auth, .u = .{ .foreground_auth = .{
        .authorized = 1,
        .window_id = 0,
        .duration_ns = 5000 * ms,
    } } });
    _ = propose(&h, 11, o0.gen, o0.seq, abi.ActionKind.click, 300, 300, 0, 0, "");
    const c3 = h.poll();
    try testing.expect(H.find(c3, abi.Cmd.post_input) != null);

    // Any human input during shared foreground execution triggers immediate takeover
    _ = h.feed(.{ .kind = abi.Ev.user_input, .u = .{ .input = .{
        .flags = abi.UserInputFlag.pointer,
        .x = 10,
        .y = 10,
        .pid = 20,
        .window_id = 200,
    } } });
    const c4 = h.poll();
    const gc = H.find(c4, abi.Cmd.gen_changed) orelse return error.MissingTakeover;
    try testing.expectEqual(abi.GenReason.takeover, gc.u.gen.reason);
}

test "background_first: contradictory AX metadata is rejected conservatively" {
    var cfg = cfgDefault();
    cfg.flags = abi.ConfigFlag.background_first;
    var h = try H.init(cfg);
    defer h.deinit();
    _ = h.feed(.{ .kind = abi.Ev.window_state, .u = .{ .window_state = .{
        .window_id = 100,
        .pid = 10,
        .flags = abi.WindowFlag.visible,
        .bounds = .{ .x = 0, .y = 0, .w = 400, .h = 300 },
    } } });
    // Element claims to be outside window bounds (contradictory AX)
    _ = h.feed(.{ .kind = abi.Ev.ax_upsert, .u = .{ .ax = .{
        .id = 77,
        .role = 2,
        .flags = abi.AxFlag.enabled,
        .frame = .{ .x = 900, .y = 800, .w = 80, .h = 28 },
        .label = .{ .ptr = "Ghost".ptr, .len = 5 },
    } } });
    // Disabled element
    _ = h.feed(.{
        .kind = abi.Ev.ax_upsert,
        .u = .{
            .ax = .{
                .id = 78,
                .role = 2,
                .flags = 0, // disabled
                .frame = .{ .x = 50, .y = 50, .w = 80, .h = 28 },
                .label = .{ .ptr = "Disabled".ptr, .len = 8 },
            },
        },
    });
    const o0 = try h.session();

    _ = h.feed(.{ .kind = abi.Ev.action_propose, .u = .{ .propose = .{
        .action_id = 1,
        .planned_at = o0.seq,
        .target = 77,
        .gen = o0.gen,
        .kind = abi.ActionKind.ax_press,
        .window_id = 100,
    } } });
    const c1 = h.poll();
    const r1 = H.find(c1, abi.Cmd.reject) orelse return error.MissingReject;
    try testing.expectEqual(abi.RejectReason.ax_contradiction, r1.u.reject.reason);

    _ = h.feed(.{ .kind = abi.Ev.action_propose, .u = .{ .propose = .{
        .action_id = 2,
        .planned_at = o0.seq,
        .target = 78,
        .gen = o0.gen,
        .kind = abi.ActionKind.ax_press,
        .window_id = 100,
    } } });
    const c2 = h.poll();
    const r2 = H.find(c2, abi.Cmd.reject) orelse return error.MissingReject;
    try testing.expectEqual(abi.RejectReason.ax_contradiction, r2.u.reject.reason);
}
