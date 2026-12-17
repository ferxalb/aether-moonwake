//! Engine behavior tests: observation, AX cover, actions and verification.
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

test "idle: no changes -> no commands, no deadline (zero wakeups)" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    _ = try h.session();
    h.adv(10 * ms);
    const c = h.poll();
    try testing.expectEqual(@as(usize, 0), c.len);
    try testing.expectEqual(no_deadline, h.deadline);
    // idle frames do not wake anything up either
    _ = h.feed(.{ .kind = abi.Ev.frame, .u = .{ .frame = .{ .status = abi.FrameStatus.idle } } });
    try testing.expectEqual(@as(usize, 0), h.poll().len);
    try testing.expectEqual(no_deadline, h.deadline);
}

test "settle: observation waits for quiet period, coalesces bursts, never redundant" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    _ = try h.session();
    for (0..10) |i| {
        try testing.expectEqual(abi.Status.ok, h.frame(&.{.{ .x = @intCast(100 + i * 10), .y = 100, .w = 8, .h = 16 }}));
        h.adv(16 * ms);
        try testing.expectEqual(@as(usize, 0), H.count(h.poll(), abi.Cmd.observe));
    }
    try testing.expect(h.deadline > h.t and h.deadline != no_deadline);
    h.t = h.deadline;
    const c = h.poll();
    const o = H.find(c, abi.Cmd.observe).?;
    try testing.expect(o.u.observe.what == abi.ObsKind.crops);
    try testing.expect(o.u.observe.n_rects >= 1);
    // all 10 rects (x 100..198) are covered by the crops
    var minx: i32 = 9999;
    var maxx: i32 = 0;
    for (o.u.observe.rects[0..o.u.observe.n_rects]) |r| {
        minx = @min(minx, r.x);
        maxx = @max(maxx, r.x + r.w);
    }
    try testing.expect(minx <= 100 and maxx >= 198);
    // nothing new -> nothing emitted, even after the ack and a long wait
    _ = h.feed(.{ .kind = abi.Ev.obs_ack, .u = .{ .ack = .{ .obs_id = o.id } } });
    h.adv(5000 * ms);
    try testing.expectEqual(@as(usize, 0), H.count(h.poll(), abi.Cmd.observe));
}

test "max staleness: continuous change still produces observations" {
    var cfg = cfgDefault();
    cfg.max_staleness_ns = 500 * ms;
    var h = try H.init(cfg);
    defer h.deinit();
    _ = try h.session();
    var observed: usize = 0;
    for (0..100) |_| { // 1.6 s of a spinner animating every frame
        _ = h.frame(&.{.{ .x = 700, .y = 400, .w = 20, .h = 20 }});
        h.adv(16 * ms);
        const c = h.poll();
        if (H.find(c, abi.Cmd.observe)) |o| {
            observed += 1;
            _ = h.feed(.{ .kind = abi.Ev.obs_ack, .u = .{ .ack = .{ .obs_id = o.id } } });
        }
    }
    try testing.expect(observed >= 3 and observed <= 4);
}

test "backpressure: no new observation until the previous is acked or times out" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    _ = try h.session();
    _ = h.frame(&.{.{ .x = 1, .y = 1, .w = 5, .h = 5 }});
    h.adv(200 * ms);
    try testing.expectEqual(@as(usize, 1), H.count(h.poll(), abi.Cmd.observe));
    _ = h.frame(&.{.{ .x = 300, .y = 1, .w = 5, .h = 5 }});
    h.adv(200 * ms);
    try testing.expectEqual(@as(usize, 0), H.count(h.poll(), abi.Cmd.observe));
    h.adv(5000 * ms); // obs_timeout
    try testing.expectEqual(@as(usize, 1), H.count(h.poll(), abi.Cmd.observe));
    try testing.expectEqual(@as(u64, 1), h.e.stats.obs_lost);
}

pub fn axEv(id: u64, flags: u32, frame: abi.Rect, value: []const u8) abi.Event {
    return .{ .kind = abi.Ev.ax_upsert, .u = .{ .ax = .{ .id = id, .role = 7, .flags = flags, .frame = frame, .label = .{ .ptr = "Body".ptr, .len = 4 }, .value = .{ .ptr = value.ptr, .len = @intCast(value.len) } } } };
}

test "semantic subsumption: typing in an authoritative field sends AX text, not pixels" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    const field: abi.Rect = .{ .x = 600, .y = 300, .w = 640, .h = 320 };
    _ = h.feed(axEv(5, abi.AxFlag.authoritative, field, "Hi"));
    _ = try h.session();
    _ = h.feed(axEv(5, abi.AxFlag.authoritative, field, "Hi there"));
    _ = h.frame(&.{.{ .x = 640, .y = 340, .w = 120, .h = 20 }}); // glyphs inside the field
    h.adv(200 * ms);
    const o = H.find(h.poll(), abi.Cmd.observe).?;
    try testing.expectEqual(abi.ObsKind.ax_delta, o.u.observe.what);
    var buf: [256]u8 = undefined;
    const n = root.moonwake_ax_delta(h.e, o.u.observe.ax_from, &buf, buf.len);
    try testing.expect(std.mem.indexOf(u8, buf[0..n], "\"Hi there\"") != null);
    try testing.expect(h.e.stats.obs_subsumed_tiles > 0);
}

test "subsumption never hides damage outside the element" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    const field: abi.Rect = .{ .x = 600, .y = 300, .w = 640, .h = 320 };
    _ = h.feed(axEv(5, abi.AxFlag.authoritative, field, "a"));
    _ = try h.session();
    _ = h.feed(axEv(5, abi.AxFlag.authoritative, field, "ab"));
    _ = h.frame(&.{ .{ .x = 640, .y = 340, .w = 120, .h = 20 }, .{ .x = 10, .y = 10, .w = 30, .h = 30 } });
    h.adv(200 * ms);
    const o = H.find(h.poll(), abi.Cmd.observe).?;
    try testing.expect(o.u.observe.what & abi.ObsKind.crops != 0);
    const r = o.u.observe.rects[0];
    try testing.expect(r.x <= 10 and r.y <= 10 and r.x + r.w >= 40 and r.y + r.h >= 40);
}

test "AX cover: caret blink inside an unchanged authoritative field emits nothing (even in edge tiles)" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    const field: abi.Rect = .{ .x = 600, .y = 140, .w = 820, .h = 600 }; // y=140 is not tile-aligned
    _ = h.feed(axEv(5, abi.AxFlag.authoritative, field, "hello"));
    _ = try h.session();
    for (0..20) |_| {
        _ = h.frame(&.{.{ .x = 606, .y = 146, .w = 2, .h = 18 }}); // caret straddles a tile row boundary
        h.adv(530 * ms);
        try testing.expectEqual(@as(usize, 0), H.count(h.poll(), abi.Cmd.observe));
    }
    try testing.expectEqual(no_deadline, h.deadline);
    // A/B: the v0 rule (no AX cover) observes every blink
    var c = cfgDefault();
    c.flags = abi.ConfigFlag.no_ax_cover;
    var h0 = try H.init(c);
    defer h0.deinit();
    _ = h0.feed(axEv(5, abi.AxFlag.authoritative, field, "hello"));
    _ = try h0.session();
    _ = h0.frame(&.{.{ .x = 606, .y = 146, .w = 2, .h = 18 }});
    h0.adv(530 * ms);
    try testing.expectEqual(@as(usize, 1), H.count(h0.poll(), abi.Cmd.observe));
}

test "AX cover: a popup whose damage arrives before its AX event still reaches the model as pixels" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    const field: abi.Rect = .{ .x = 0, .y = 0, .w = 1024, .h = 800 };
    const popup: abi.Rect = .{ .x = 100, .y = 100, .w = 200, .h = 120 };
    _ = h.feed(axEv(5, abi.AxFlag.authoritative, field, "doc"));
    _ = try h.session();
    _ = h.frame(&.{popup}); // pixels first: inside the authoritative field, so attributed to it
    h.adv(200 * ms);
    const c1 = h.poll();
    if (H.find(c1, abi.Cmd.observe)) |o| _ = h.feed(.{ .kind = abi.Ev.obs_ack, .u = .{ .ack = .{ .obs_id = o.id } } });
    _ = h.feed(axEv(9, 0, popup, "Suggestions")); // AX create arrives late: non-authoritative
    h.adv(200 * ms);
    const o = H.find(h.poll(), abi.Cmd.observe).?;
    try testing.expect(o.u.observe.what & abi.ObsKind.crops != 0);
    var hit = false;
    for (o.u.observe.rects[0..o.u.observe.n_rects]) |r| {
        if (r.x <= popup.x and r.y <= popup.y and r.x + r.w >= popup.x + popup.w and r.y + r.h >= popup.y + popup.h) hit = true;
    }
    try testing.expect(hit);
}

test "AX cover: a changed non-authoritative element on top protects the field below it" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    const field: abi.Rect = .{ .x = 0, .y = 0, .w = 1024, .h = 800 };
    const popup: abi.Rect = .{ .x = 96, .y = 96, .w = 224, .h = 128 };
    _ = h.feed(axEv(5, abi.AxFlag.authoritative, field, "doc"));
    _ = try h.session();
    _ = h.feed(axEv(9, 0, popup, "Suggestions"));
    _ = h.frame(&.{popup});
    h.adv(200 * ms);
    const o = H.find(h.poll(), abi.Cmd.observe).?;
    try testing.expect(o.u.observe.what & abi.ObsKind.crops != 0);
}

pub fn propose(h: *H, id: u64, gen: u32, planned_at: u64, kind: u32, x: i32, y: i32, target: u64, risk: u32, text: []const u8) abi.Status {
    return h.feed(.{ .kind = abi.Ev.action_propose, .u = .{ .propose = .{ .action_id = id, .gen = gen, .planned_at = planned_at, .kind = kind, .x = x, .y = y, .target = target, .risk = risk, .text = .{ .ptr = text.ptr, .len = @intCast(text.len) } } } });
}

pub fn result(h: *H, id: u64, ok: bool) abi.Status {
    return h.feed(.{ .kind = abi.Ev.action_result, .u = .{ .result = .{ .action_id = id, .ok = @intFromBool(ok) } } });
}

test "action executes when fresh; stale when its target region changed after planning" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    const o = try h.session();
    try testing.expectEqual(abi.Status.ok, propose(&h, 1, o.gen, o.seq, abi.ActionKind.click, 50, 50, 0, 0, ""));
    var c = h.poll();
    const p = H.find(c, abi.Cmd.post_input).?;
    try testing.expectEqual(@as(u64, 1), p.id);
    try testing.expectEqual(abi.Status.ok, result(&h, 1, true));
    c = h.poll();
    try testing.expect(H.find(c, abi.Cmd.action_done) != null);
    // a change at the click point after the observation makes a click planned on that observation stale
    _ = h.frame(&.{.{ .x = 40, .y = 40, .w = 30, .h = 30 }});
    try testing.expectEqual(abi.Status.ok, propose(&h, 2, o.gen, o.seq, abi.ActionKind.click, 50, 50, 0, 0, ""));
    c = h.poll();
    try testing.expectEqual(@as(usize, 0), H.count(c, abi.Cmd.post_input));
    const r = H.find(c, abi.Cmd.reject).?;
    try testing.expectEqual(abi.RejectReason.stale, r.u.reject.reason);
    // elsewhere is still fine
    try testing.expectEqual(abi.Status.ok, propose(&h, 3, o.gen, o.seq, abi.ActionKind.click, 900, 700, 0, 0, ""));
    try testing.expect(H.find(h.poll(), abi.Cmd.post_input) != null);
}

pub fn cfgTrusted() abi.Config {
    var c = cfgDefault();
    c.flags |= abi.ConfigFlag.trust_ax;
    return c;
}

test "element-targeted action: geometry change -> stale, value change -> still valid" {
    // revision 1 semantics (trusted AX)
    var h = try H.init(cfgTrusted());
    defer h.deinit();
    const btn: abi.Rect = .{ .x = 100, .y = 100, .w = 80, .h = 30 };
    _ = h.feed(axEv(9, 0, btn, ""));
    const o = try h.session();
    _ = h.feed(axEv(9, 0, btn, "pressed")); // content change only
    _ = propose(&h, 1, o.gen, o.seq, abi.ActionKind.click, 120, 110, 9, 0, "");
    try testing.expect(H.find(h.poll(), abi.Cmd.post_input) != null);
    _ = result(&h, 1, true);
    _ = h.poll();
    _ = h.feed(axEv(9, 0, .{ .x = 300, .y = 100, .w = 80, .h = 30 }, "pressed")); // moved
    _ = propose(&h, 2, o.gen, o.seq, abi.ActionKind.click, 120, 110, 9, 0, "");
    const r = H.find(h.poll(), abi.Cmd.reject).?;
    try testing.expectEqual(abi.RejectReason.stale, r.u.reject.reason);
    _ = h.feed(.{ .kind = abi.Ev.ax_remove, .u = .{ .ax_id = .{ .id = 9 } } });
    _ = propose(&h, 3, o.gen, h.e.seq, abi.ActionKind.click, 320, 110, 9, 0, "");
    try testing.expectEqual(abi.RejectReason.stale, H.find(h.poll(), abi.Cmd.reject).?.u.reject.reason);
}

test "untrusted AX: pixels changing at a targeted click point after the plan make it stale" {
    // AX carries no z-order: a dialog raised over an unchanged target is visible only in pixels
    var h = try H.init(cfgDefault());
    defer h.deinit();
    const btn: abi.Rect = .{ .x = 100, .y = 100, .w = 80, .h = 30 };
    _ = h.feed(axEv(9, 0, btn, ""));
    const o = try h.session();
    // unrelated damage elsewhere: the plan stays valid
    var far = [1]abi.Rect{.{ .x = 900, .y = 600, .w = 50, .h = 50 }};
    _ = h.feed(.{ .kind = abi.Ev.frame, .u = .{ .frame = .{ .n_rects = 1, .rects = &far } } });
    _ = propose(&h, 1, o.gen, o.seq, abi.ActionKind.click, 120, 110, 9, 0, "");
    try testing.expect(H.find(h.poll(), abi.Cmd.post_input) != null);
    _ = result(&h, 1, true);
    _ = h.poll();
    // something drawn over the button (no AX event for the button at all)
    var over = [1]abi.Rect{.{ .x = 60, .y = 80, .w = 300, .h = 200 }};
    _ = h.feed(.{ .kind = abi.Ev.frame, .u = .{ .frame = .{ .n_rects = 1, .rects = &over } } });
    _ = propose(&h, 2, o.gen, o.seq, abi.ActionKind.click, 120, 110, 9, 0, "");
    try testing.expectEqual(abi.RejectReason.stale, H.find(h.poll(), abi.Cmd.reject).?.u.reject.reason);
    // the same with trusted AX posts (revision 1 behaviour, kept for revision-1 configs)
    var t = try H.init(cfgTrusted());
    defer t.deinit();
    _ = t.feed(axEv(9, 0, btn, ""));
    const ot = try t.session();
    _ = t.feed(.{ .kind = abi.Ev.frame, .u = .{ .frame = .{ .n_rects = 1, .rects = &over } } });
    _ = propose(&t, 1, ot.gen, ot.seq, abi.ActionKind.click, 120, 110, 9, 0, "");
    try testing.expect(H.find(t.poll(), abi.Cmd.post_input) != null);
}

test "takeover: human input while acting flushes actions and bumps generation in the same poll" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    const o = try h.session();
    _ = propose(&h, 1, o.gen, 0, abi.ActionKind.type_text, 0, 0, 0, 0, "hello world, this is a long sentence");
    _ = propose(&h, 2, o.gen, o.seq, abi.ActionKind.click, 10, 10, 0, 0, "");
    var c = h.poll();
    const p = H.find(c, abi.Cmd.post_input).?;
    try testing.expectEqual(@as(u32, 16), p.u.post.text.len);
    _ = h.feed(.{ .kind = abi.Ev.user_input, .u = .{ .input = .{ .x = 5, .y = 5 } } });
    c = h.poll();
    const g = H.find(c, abi.Cmd.gen_changed).?;
    try testing.expectEqual(abi.GenReason.takeover, g.u.gen.reason);
    try testing.expectEqual(@as(u32, 2), g.u.gen.flushed);
    try testing.expect(H.find(c, abi.Cmd.provider_cancel) != null and H.find(c, abi.Cmd.audio_stop) != null);
    try testing.expectEqual(@as(usize, 0), H.count(c, abi.Cmd.post_input));
    try testing.expect(root.moonwake_current_gen(h.e) != p.gen); // the posting thread will drop the stale slice
    // late result of the flushed action is ignored; proposals from the old plan are rejected
    try testing.expectEqual(abi.Status.invalid, result(&h, 1, true));
    _ = propose(&h, 3, o.gen, o.seq, abi.ActionKind.click, 10, 10, 0, 0, "");
    try testing.expectEqual(abi.RejectReason.cancelled, H.find(h.poll(), abi.Cmd.reject).?.u.reject.reason);
    // even with the current generation, nothing runs until the human resumes
    _ = propose(&h, 4, h.e.gen, h.e.seq, abi.ActionKind.click, 10, 10, 0, 0, "");
    try testing.expectEqual(abi.RejectReason.takeover, H.find(h.poll(), abi.Cmd.reject).?.u.reject.reason);
    _ = h.feed(.{ .kind = abi.Ev.resume_agent, .u = .{ .session = .{} } });
    c = h.poll();
    try testing.expect(H.find(c, abi.Cmd.observe).?.u.observe.what & abi.ObsKind.keyframe != 0);
}

test "human input while the agent is idle is ordinary use, not takeover" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    _ = try h.session();
    _ = h.feed(.{ .kind = abi.Ev.user_input, .u = .{ .input = .{} } });
    try testing.expectEqual(@as(usize, 0), H.count(h.poll(), abi.Cmd.gen_changed));
}

test "async cancel from another thread takes effect at the next call" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    const o = try h.session();
    _ = propose(&h, 1, o.gen, 0, abi.ActionKind.type_text, 0, 0, 0, 0, "abcdefghijklmnopqrstuvwxyz0123456789");
    _ = h.poll();
    const T = struct {
        fn run(e: *Engine) void {
            _ = root.moonwake_cancel(e);
        }
    };
    const th = try std.Thread.spawn(.{}, T.run, .{h.e});
    th.join();
    _ = result(&h, 1, true); // engine adopts the cancel at entry; the result is now for a flushed action
    const c = h.poll();
    try testing.expectEqual(abi.GenReason.cancel_async, H.find(c, abi.Cmd.gen_changed).?.u.gen.reason);
    try testing.expectEqual(@as(usize, 0), H.count(c, abi.Cmd.post_input));
}

