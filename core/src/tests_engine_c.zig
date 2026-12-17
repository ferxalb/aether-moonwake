//! Engine behavior tests: lanes, confirmations, corrections and recovery.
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
const axEv = hub_tests.axEv;
const propose = hub_tests.propose;
const result = hub_tests.result;
const cfgTrusted = hub_tests.cfgTrusted;
const cfgFlags = hub_tests.cfgFlags;
const pollAck = hub_tests.pollAck;
const runFor = hub_tests.runFor;

test "sched_absolute: continuous change is observed coalesce_ns after it starts, not after max_staleness" {
    var firsts: [2]u64 = undefined;
    for ([_]u32{ 0, abi.ConfigFlag.sched_absolute }, 0..) |flags, k| {
        var h = try H.init(cfgFlags(flags));
        defer h.deinit();
        _ = try h.session();
        const start = h.t;
        var first: u64 = 0;
        for (0..100) |_| { // a 16 ms animation for 1.6 s
            _ = h.frame(&.{.{ .x = 700, .y = 400, .w = 20, .h = 20 }});
            h.adv(16 * ms);
            if (pollAck(&h) > 0 and first == 0) first = h.t - start;
        }
        firsts[k] = first;
    }
    try testing.expect(firsts[0] >= 900 * ms); // revision 1: settle never quiets, so max_staleness (1 s)
    try testing.expect(firsts[1] <= 150 * ms); // absolute: coalesce_ns (120 ms) after the first change
}

test "interests: watched changes are urgent through noise suppression; ignored regions wait like noise" {
    var h = try H.init(cfgFlags(abi.ConfigFlag.sched_noise));
    defer h.deinit();
    _ = try h.session();
    const video: abi.Rect = .{ .x = 100, .y = 100, .w = 640, .h = 360 };
    try testing.expectEqual(abi.Status.ok, h.feed(.{ .kind = abi.Ev.interest, .u = .{ .interest = .{ .mode = abi.InterestMode.ignore, .rect = video } } }));
    _ = h.frame(&.{.{ .x = 200, .y = 200, .w = 100, .h = 100 }}); // inside the ignored region, first change
    try testing.expectEqual(@as(usize, 0), runFor(&h, 2000 * ms, 20 * ms));
    try testing.expectEqual(@as(usize, 1), runFor(&h, 9000 * ms, 100 * ms)); // refreshed at noise_refresh
    // a watched element's change goes out within two active capture frames
    const status: abi.Rect = .{ .x = 800, .y = 100, .w = 300, .h = 30 };
    _ = h.feed(axEv(42, abi.AxFlag.authoritative, status, "building"));
    _ = runFor(&h, 2000 * ms, 20 * ms);
    try testing.expectEqual(abi.Status.ok, h.feed(.{ .kind = abi.Ev.interest, .u = .{ .interest = .{ .mode = abi.InterestMode.watch, .elem = 42, .rect = status } } }));
    try testing.expectEqual(@as(u32, 2), h.e.statsSnapshot().interests);
    _ = h.feed(axEv(42, abi.AxFlag.authoritative, status, "done"));
    const start = h.t;
    var seen: u64 = 0;
    while (h.t - start < 500 * ms and seen == 0) {
        h.adv(4 * ms);
        if (pollAck(&h) > 0) seen = h.t - start;
    }
    try testing.expect(seen != 0 and seen <= 2 * h.e.cfg.capture_active_ns + 4 * ms);
    // clear_all removes every entry; an empty rect without an element is invalid
    try testing.expectEqual(abi.Status.ok, h.feed(.{ .kind = abi.Ev.interest, .u = .{ .interest = .{ .mode = abi.InterestMode.clear_all } } }));
    try testing.expectEqual(@as(u32, 0), h.e.statsSnapshot().interests);
}

test "sched_plan: an action with no visible effect rejects the rest of its plan (no_effect)" {
    var h = try H.init(cfgFlags(abi.ConfigFlag.sched_plan));
    defer h.deinit();
    const btn: abi.Rect = .{ .x = 100, .y = 100, .w = 80, .h = 30 };
    _ = h.feed(axEv(9, 0, btn, "Open"));
    const o = try h.session();
    _ = propose(&h, 1, o.gen, o.seq, abi.ActionKind.click, 120, 110, 9, 0, "");
    _ = propose(&h, 2, o.gen, o.seq, abi.ActionKind.type_text, 0, 0, 0, 0, "abc");
    var c = h.poll();
    try testing.expectEqual(@as(usize, 1), H.count(c, abi.Cmd.post_input)); // the second waits for the first's effect
    _ = result(&h, 1, true);
    h.adv(100 * ms);
    try testing.expectEqual(@as(usize, 0), H.count(h.poll(), abi.Cmd.post_input));
    h.adv(1000 * ms); // effect_timeout: nothing changed anywhere
    c = h.poll();
    const done = H.find(c, abi.Cmd.action_done).?;
    try testing.expectEqual(abi.EffectDetail.none, done.u.reject.detail);
    const rej = H.find(c, abi.Cmd.reject).?;
    try testing.expectEqual(@as(u64, 2), rej.id);
    try testing.expectEqual(abi.RejectReason.no_effect, rej.u.reject.reason);
    try testing.expectEqual(@as(u64, 1), h.e.stats.effects_missing);
}

test "sched_plan: a visible effect (even before the host's result arrives) lets the plan continue" {
    var h = try H.init(cfgFlags(abi.ConfigFlag.sched_plan));
    defer h.deinit();
    const btn: abi.Rect = .{ .x = 100, .y = 100, .w = 80, .h = 30 };
    _ = h.feed(axEv(9, 0, btn, "Open"));
    const o = try h.session();
    _ = propose(&h, 1, o.gen, o.seq, abi.ActionKind.click, 120, 110, 9, 0, "");
    _ = propose(&h, 2, o.gen, o.seq, abi.ActionKind.type_text, 0, 0, 0, 0, "abc");
    try testing.expectEqual(@as(usize, 1), H.count(h.poll(), abi.Cmd.post_input));
    h.adv(4 * ms);
    _ = h.frame(&.{.{ .x = 300, .y = 300, .w = 200, .h = 100 }}); // the app reacts (elsewhere) before the result
    h.adv(4 * ms);
    _ = result(&h, 1, true);
    var posted2 = false;
    var detail: u32 = 0;
    for (0..50) |_| {
        h.adv(10 * ms);
        for (h.poll()) |x| {
            if (x.kind == abi.Cmd.action_done and x.id == 1) detail = x.u.reject.detail;
            if (x.kind == abi.Cmd.post_input and x.id == 2) posted2 = true;
            if (x.kind == abi.Cmd.observe) _ = h.feed(.{ .kind = abi.Ev.obs_ack, .u = .{ .ack = .{ .obs_id = x.id } } });
        }
    }
    try testing.expectEqual(abi.EffectDetail.seen, detail);
    try testing.expect(posted2);
}

test "sched_plan: observations wait for a running plan, but a foreign change is not held past max_staleness" {
    var h = try H.init(cfgFlags(abi.ConfigFlag.sched_plan));
    defer h.deinit();
    const o = try h.session();
    _ = propose(&h, 1, o.gen, o.seq, abi.ActionKind.type_text, 0, 0, 0, 0, "a long sentence typed in slices");
    try testing.expectEqual(@as(usize, 1), H.count(h.poll(), abi.Cmd.post_input));
    // the action is in flight (no result yet); something unrelated happens far away
    _ = h.frame(&.{.{ .x = 1200, .y = 50, .w = 200, .h = 80 }});
    try testing.expectEqual(@as(usize, 0), runFor(&h, 500 * ms, 10 * ms));
    try testing.expect(h.e.stats.plan_holds > 0);
    try testing.expectEqual(@as(usize, 1), runFor(&h, h.e.cfg.max_staleness_ns, 10 * ms));
}

test "sched_adaptive_capture: capture stays at the active cadence while armed and idle" {
    for ([_]u32{ 0, abi.ConfigFlag.sched_adaptive_capture }) |flags| {
        var h = try H.init(cfgFlags(flags));
        defer h.deinit();
        _ = h.feed(.{ .kind = abi.Ev.session, .u = .{ .session = .{ .active = 1 } } });
        var last: u64 = 0;
        for (0..100) |_| {
            for (h.poll()) |x| {
                if (x.kind == abi.Cmd.set_capture) last = x.u.capture.interval_ns;
                if (x.kind == abi.Cmd.observe) _ = h.feed(.{ .kind = abi.Ev.obs_ack, .u = .{ .ack = .{ .obs_id = x.id } } });
            }
            h.adv(50 * ms);
        }
        const want = if (flags == 0) h.e.cfg.capture_idle_ns else h.e.cfg.capture_active_ns;
        try testing.expectEqual(want, last);
    }
}

// --- untrusted AX (default in config revision 2): incomplete, delayed, contradictory and misleading AX ----------

test "untrusted AX (incomplete): large damage AX did not explain is sent as pixels; three strikes revoke cover" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    const field: abi.Rect = .{ .x = 0, .y = 0, .w = 1024, .h = 800 };
    _ = h.feed(axEv(5, abi.AxFlag.authoritative, field, "doc"));
    _ = try h.session();
    for (0..3) |i| {
        _ = h.frame(&.{.{ .x = 100, .y = @intCast(100 + i * 100), .w = 300, .h = 60 }}); // no AX change
        h.adv(200 * ms);
        const c = h.poll();
        const o = H.find(c, abi.Cmd.observe).?;
        try testing.expect(o.u.observe.what & abi.ObsKind.crops != 0);
        _ = h.feed(.{ .kind = abi.Ev.obs_ack, .u = .{ .ack = .{ .obs_id = o.id } } });
    }
    try testing.expectEqual(@as(u64, 1), h.e.stats.ax_strikes);
    // struck: even a matching AX content change no longer covers its damage
    _ = h.feed(axEv(5, abi.AxFlag.authoritative, field, "doc v2"));
    _ = h.frame(&.{.{ .x = 10, .y = 700, .w = 300, .h = 30 }});
    h.adv(200 * ms);
    const o = H.find(h.poll(), abi.Cmd.observe).?;
    // pixels (the struck element's AX change implies damage over its whole frame: here a keyframe is cheaper)
    try testing.expect(o.u.observe.what & (abi.ObsKind.crops | abi.ObsKind.keyframe) != 0);
    // trusted AX (revision 1) would have covered all of it
    var t = try H.init(cfgTrusted());
    defer t.deinit();
    _ = t.feed(axEv(5, abi.AxFlag.authoritative, field, "doc"));
    _ = try t.session();
    _ = t.feed(axEv(5, abi.AxFlag.authoritative, field, "doc v2"));
    _ = t.frame(&.{.{ .x = 10, .y = 700, .w = 300, .h = 30 }});
    t.adv(200 * ms);
    const ot = H.find(t.poll(), abi.Cmd.observe).?;
    try testing.expectEqual(abi.ObsKind.ax_delta, ot.u.observe.what);
}

test "untrusted AX (delayed): pixels that arrive before their AX event go out as pixels without revoking cover" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    const label: abi.Rect = .{ .x = 200, .y = 200, .w = 300, .h = 30 };
    _ = h.feed(axEv(5, abi.AxFlag.authoritative, label, "1234"));
    _ = try h.session();
    _ = h.frame(&.{label});
    h.adv(200 * ms);
    var o = H.find(h.poll(), abi.Cmd.observe).?;
    try testing.expect(o.u.observe.what & abi.ObsKind.crops != 0);
    _ = h.feed(.{ .kind = abi.Ev.obs_ack, .u = .{ .ack = .{ .obs_id = o.id } } });
    _ = h.feed(axEv(5, abi.AxFlag.authoritative, label, "5678")); // the late AX event
    h.adv(200 * ms);
    o = H.find(h.poll(), abi.Cmd.observe).?;
    try testing.expectEqual(abi.ObsKind.ax_delta, o.u.observe.what);
    _ = h.feed(.{ .kind = abi.Ev.obs_ack, .u = .{ .ack = .{ .obs_id = o.id } } });
    // one strike is not a revocation: the next AX-explained change is covered
    try testing.expectEqual(@as(u64, 0), h.e.stats.ax_strikes);
    _ = h.feed(axEv(5, abi.AxFlag.authoritative, label, "9012"));
    _ = h.frame(&.{label});
    h.adv(200 * ms);
    o = H.find(h.poll(), abi.Cmd.observe).?;
    try testing.expectEqual(abi.ObsKind.ax_delta, o.u.observe.what);
}

test "untrusted AX (contradictory): every ax_audit_every-th covered change of an element is spot-checked in pixels" {
    var cfg = cfgDefault();
    cfg.ax_audit_every = 3;
    var h = try H.init(cfg);
    defer h.deinit();
    const label: abi.Rect = .{ .x = 200, .y = 200, .w = 300, .h = 30 };
    _ = h.feed(axEv(5, abi.AxFlag.authoritative, label, "v0"));
    _ = try h.session();
    var px: usize = 0;
    const vals = [_][]const u8{ "v1", "v2", "v3", "v4", "v5", "v6" };
    for (vals) |v| {
        _ = h.feed(axEv(5, abi.AxFlag.authoritative, label, v));
        _ = h.frame(&.{label});
        h.adv(200 * ms);
        const o = H.find(h.poll(), abi.Cmd.observe).?;
        if (o.u.observe.what & abi.ObsKind.crops != 0) px += 1;
        try testing.expect(o.u.observe.what & abi.ObsKind.ax_delta != 0);
        _ = h.feed(.{ .kind = abi.Ev.obs_ack, .u = .{ .ack = .{ .obs_id = o.id } } });
    }
    try testing.expectEqual(@as(usize, 2), px);
    try testing.expectEqual(@as(u64, 2), h.e.stats.ax_audits);
}

test "untrusted AX (misleading): a changing outer 'authoritative' container cannot vouch for an unchanged inner element" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    const container: abi.Rect = .{ .x = 80, .y = 60, .w = 1300, .h = 800 };
    const label: abi.Rect = .{ .x = 200, .y = 200, .w = 300, .h = 30 };
    _ = h.feed(axEv(50, abi.AxFlag.authoritative, container, "t0"));
    _ = h.feed(axEv(5, abi.AxFlag.authoritative, label, "1234"));
    _ = try h.session();
    _ = h.feed(axEv(50, abi.AxFlag.authoritative, container, "t1")); // the container "changes" every time
    _ = h.frame(&.{label}); // ...but the label's pixels changed without its AX changing
    h.adv(200 * ms);
    const o = H.find(h.poll(), abi.Cmd.observe).?;
    try testing.expect(o.u.observe.what & abi.ObsKind.crops != 0);
    // damage only the container's own area (outside the label) is covered by its change
    _ = h.feed(.{ .kind = abi.Ev.obs_ack, .u = .{ .ack = .{ .obs_id = o.id } } });
    _ = h.feed(axEv(50, abi.AxFlag.authoritative, container, "t2"));
    _ = h.frame(&.{.{ .x = 900, .y = 500, .w = 100, .h = 100 }});
    h.adv(200 * ms);
    const o2 = H.find(h.poll(), abi.Cmd.observe).?;
    try testing.expectEqual(abi.ObsKind.ax_delta, o2.u.observe.what);
}

test "untrusted AX (misleading): a struck element's content claims force no pixels (no denial of service)" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    const container: abi.Rect = .{ .x = 0, .y = 0, .w = 1300, .h = 800 };
    _ = h.feed(axEv(50, abi.AxFlag.authoritative, container, "t0"));
    const o0 = try h.session();
    for (0..3) |i| { // three unexplained changes strike it
        _ = h.frame(&.{.{ .x = 100, .y = @intCast(100 + i * 100), .w = 300, .h = 60 }});
        h.adv(200 * ms);
        try testing.expectEqual(@as(usize, 1), pollAck(&h));
    }
    try testing.expectEqual(@as(u64, 1), h.e.stats.ax_strikes);
    const btn: abi.Rect = .{ .x = 1000, .y = 700, .w = 80, .h = 30 };
    _ = h.feed(axEv(9, 0, btn, "Run"));
    h.adv(200 * ms);
    _ = pollAck(&h);
    const plan_seq = h.e.seq;
    // the liar keeps "changing": AX delta only, and actions planned before stay valid
    for (0..5) |i| {
        var buf: [8]u8 = undefined;
        _ = h.feed(axEv(50, abi.AxFlag.authoritative, container, std.fmt.bufPrint(&buf, "t{d}", .{i + 1}) catch unreachable));
        h.adv(200 * ms);
        for (h.poll()) |c| if (c.kind == abi.Cmd.observe) {
            try testing.expectEqual(abi.ObsKind.ax_delta, c.u.observe.what);
            _ = h.feed(.{ .kind = abi.Ev.obs_ack, .u = .{ .ack = .{ .obs_id = c.id } } });
        };
    }
    _ = propose(&h, 1, o0.gen, plan_seq, abi.ActionKind.click, 1040, 715, 9, 0, "");
    try testing.expect(H.find(h.poll(), abi.Cmd.post_input) != null);
}

