//! Engine behavior and ABI invariants.
const std = @import("std");
const testing = std.testing;
const abi = @import("abi.zig");
const root = @import("root.zig");
const Engine = @import("engine.zig").Engine;
const no_deadline = @import("engine.zig").no_deadline;
const ms = abi.ns_per_ms;

test "ABI layout matches moonwake_core.h static asserts" {
    try testing.expectEqual(@as(usize, 160), @sizeOf(abi.Config));
    try testing.expectEqual(@as(usize, abi.config_size_v1), @offsetOf(abi.Config, "coalesce_ns")); // v1 is a prefix
    try testing.expectEqual(@as(usize, 88), @sizeOf(abi.Event));
    try testing.expectEqual(@as(usize, 184), @sizeOf(abi.Command));
    try testing.expectEqual(@as(usize, 208), @sizeOf(abi.Stats));
    try testing.expectEqual(@as(usize, abi.stats_size_v1), @offsetOf(abi.Stats, "noise_changes"));
    try testing.expectEqual(@as(usize, 16), @sizeOf(abi.Bytes));
    try testing.expectEqual(@as(usize, 72), @offsetOf(abi.Config, "settle_ns"));
    try testing.expectEqual(@as(usize, 16), @offsetOf(abi.Event, "u"));
    try testing.expectEqual(@as(usize, 24), @offsetOf(abi.Command, "u"));
    try testing.expectEqual(@as(usize, 136), @offsetOf(abi.Observe, "ax_from"));
}

pub const H = struct {
    mem: []align(64) u8,
    e: *Engine,
    t: u64 = 1000 * ms,
    out: [64]abi.Command = undefined,
    n: u32 = 0,
    deadline: u64 = 0,

    pub fn init(cfg: abi.Config) !H {
        const size = root.moonwake_memory_size(&cfg);
        if (size == 0) return error.BadConfig;
        const mem = try testing.allocator.alignedAlloc(u8, .@"64", size);
        var e: ?*Engine = null;
        try testing.expectEqual(abi.Status.ok, root.moonwake_create(&cfg, mem.ptr, mem.len, &e));
        return .{ .mem = mem, .e = e.? };
    }
    pub fn deinit(h: *H) void {
        testing.allocator.free(h.mem);
    }
    pub fn feed(h: *H, ev: abi.Event) abi.Status {
        var acc: u32 = 0;
        return root.moonwake_feed(h.e, h.t, @ptrCast(&ev), 1, &acc);
    }
    pub fn poll(h: *H) []abi.Command {
        h.n = root.moonwake_poll(h.e, h.t, &h.out, h.out.len, &h.deadline);
        return h.out[0..h.n];
    }
    pub fn adv(h: *H, d: u64) void {
        h.t += d;
    }
    pub fn count(cmds: []const abi.Command, kind: u32) usize {
        var c: usize = 0;
        for (cmds) |x| c += @intFromBool(x.kind == kind);
        return c;
    }
    pub fn find(cmds: []const abi.Command, kind: u32) ?abi.Command {
        for (cmds) |x| if (x.kind == kind) return x;
        return null;
    }
    pub fn session(h: *H) !abi.Command {
        _ = h.feed(.{ .kind = abi.Ev.session, .u = .{ .session = .{ .active = 1 } } });
        const c = h.poll();
        const o = find(c, abi.Cmd.observe) orelse return error.NoInitialObservation;
        try testing.expect(o.u.observe.what & abi.ObsKind.keyframe != 0);
        _ = h.feed(.{ .kind = abi.Ev.obs_ack, .u = .{ .ack = .{ .obs_id = o.id } } });
        return o;
    }
    pub fn frame(h: *H, rects: []const abi.Rect) abi.Status {
        return h.feed(.{ .kind = abi.Ev.frame, .u = .{ .frame = .{ .n_rects = @intCast(rects.len), .rects = rects.ptr } } });
    }
};

fn cfgDefault() abi.Config {
    var c: abi.Config = .{};
    c.token_budget_per_min = 0; // budget tested separately
    return c;
}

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

fn axEv(id: u64, flags: u32, frame: abi.Rect, value: []const u8) abi.Event {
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

fn propose(h: *H, id: u64, gen: u32, planned_at: u64, kind: u32, x: i32, y: i32, target: u64, risk: u32, text: []const u8) abi.Status {
    return h.feed(.{ .kind = abi.Ev.action_propose, .u = .{ .propose = .{ .action_id = id, .gen = gen, .planned_at = planned_at, .kind = kind, .x = x, .y = y, .target = target, .risk = risk, .text = .{ .ptr = text.ptr, .len = @intCast(text.len) } } } });
}

fn result(h: *H, id: u64, ok: bool) abi.Status {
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

fn cfgTrusted() abi.Config {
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

test "C2 stress: 100k async cancels against a running engine never let an old generation through" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    const o = try h.session();
    _ = o;
    const Shared = struct {
        last_cancel: std.atomic.Value(u32) = .init(0), // gen returned by the latest completed moonwake_cancel
        max_emitted: std.atomic.Value(u32) = .init(0), // highest gen the engine thread has seen in an emitted command
        done: std.atomic.Value(bool) = .init(false),
        bad_canceller: std.atomic.Value(u32) = .init(0),
    };
    var sh: Shared = .{};
    const n_cancels = 100_000;
    const C = struct {
        fn run(e: *Engine, s: *Shared) void {
            for (0..n_cancels) |_| {
                const m = s.max_emitted.load(.acquire);
                const g = root.moonwake_cancel(e);
                // the new generation differs from (is above) every generation already emitted
                if (g <= m) _ = s.bad_canceller.fetchAdd(1, .monotonic);
                s.last_cancel.store(g, .release);
            }
            s.done.store(true, .release);
        }
    };
    const th = try std.Thread.spawn(.{}, C.run, .{ h.e, &sh });
    var id: u64 = 1;
    var polls: u64 = 0;
    var old_gen_cmds: u64 = 0;
    var posts: u64 = 0;
    while (!sh.done.load(.acquire) or polls < 1000) : (polls += 1) {
        const before = sh.last_cancel.load(.acquire); // any cancel completed before this entry must be honoured
        h.adv(1 * ms);
        _ = propose(&h, id, root.moonwake_current_gen(h.e), 1, abi.ActionKind.type_text, 0, 0, 0, 0, "abcdefghijklmnopqrstuvwxyz");
        id += 1;
        for (h.poll()) |c| {
            if (c.gen < before) old_gen_cmds += 1;
            if (c.kind == abi.Cmd.post_input) {
                posts += 1;
                _ = result(&h, c.id, true);
            }
            if (c.gen > sh.max_emitted.load(.monotonic)) sh.max_emitted.store(c.gen, .release);
        }
        if (polls > 50_000_000) break;
    }
    th.join();
    try testing.expectEqual(@as(u64, 0), old_gen_cmds);
    try testing.expectEqual(@as(u32, 0), sh.bad_canceller.load(.acquire));
    try testing.expectEqual(@as(u32, n_cancels), root.moonwake_current_gen(h.e)); // session started at gen 0; every cancel counted once
    try testing.expect(polls >= 1000);
    try testing.expect(posts > 0);
}

test "confirmation: risky action waits for approval, denial rejects, timeout rejects" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    const o = try h.session();
    _ = propose(&h, 1, o.gen, o.seq, abi.ActionKind.click, 10, 10, 0, 3, "");
    const c = h.poll();
    try testing.expect(H.find(c, abi.Cmd.confirm_request) != null);
    try testing.expectEqual(@as(usize, 0), H.count(c, abi.Cmd.post_input));
    _ = h.feed(.{ .kind = abi.Ev.confirm, .u = .{ .confirm = .{ .action_id = 1, .approved = 1 } } });
    try testing.expect(H.find(h.poll(), abi.Cmd.post_input) != null);
    _ = result(&h, 1, true);
    _ = h.poll();
    _ = propose(&h, 2, o.gen, o.seq, abi.ActionKind.click, 10, 10, 0, 3, "");
    _ = h.poll();
    _ = h.feed(.{ .kind = abi.Ev.confirm, .u = .{ .confirm = .{ .action_id = 2, .approved = 0 } } });
    try testing.expectEqual(abi.RejectReason.denied, H.find(h.poll(), abi.Cmd.reject).?.u.reject.reason);
    _ = propose(&h, 3, o.gen, o.seq, abi.ActionKind.click, 10, 10, 0, 3, "");
    _ = h.poll();
    h.adv(31_000 * ms);
    try testing.expectEqual(abi.RejectReason.denied, H.find(h.poll(), abi.Cmd.reject).?.u.reject.reason);
}

test "typing into a secure field always requires confirmation" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    _ = h.feed(axEv(4, abi.AxFlag.secure, .{ .x = 0, .y = 0, .w = 100, .h = 20 }, "x"));
    const o = try h.session();
    _ = propose(&h, 1, o.gen, o.seq, abi.ActionKind.type_text, 5, 5, 4, 0, "secret");
    try testing.expect(H.find(h.poll(), abi.Cmd.confirm_request) != null);
}

test "action timeout: missing host result fails the action and unblocks the queue" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    const o = try h.session();
    _ = propose(&h, 1, o.gen, o.seq, abi.ActionKind.click, 10, 10, 0, 0, "");
    _ = propose(&h, 2, o.gen, o.seq, abi.ActionKind.click, 900, 10, 0, 0, "");
    try testing.expectEqual(@as(u64, 1), H.find(h.poll(), abi.Cmd.post_input).?.id);
    h.adv(2001 * ms);
    var c = h.poll();
    try testing.expectEqual(abi.RejectReason.timeout, H.find(c, abi.Cmd.reject).?.u.reject.reason);
    if (H.find(c, abi.Cmd.post_input) == null) c = h.poll();
    try testing.expectEqual(@as(u64, 2), H.find(c, abi.Cmd.post_input).?.id);
}

test "saturation: action queue full -> explicit reject, notices bounded, output buffer of 1 loses nothing" {
    var cfg = cfgDefault();
    cfg.max_actions = 4;
    var h = try H.init(cfg);
    defer h.deinit();
    const o = try h.session();
    var rejected_full: usize = 0;
    for (1..20) |i| _ = propose(&h, i, o.gen, o.seq, abi.ActionKind.click, @intCast(i * 20), 10, 0, 0, "");
    // drain with a 1-slot output buffer
    var seen = std.ArrayList(abi.Command).empty;
    defer seen.deinit(testing.allocator);
    for (0..100) |_| {
        var one: [1]abi.Command = undefined;
        var dl: u64 = 0;
        const n = root.moonwake_poll(h.e, h.t, &one, 1, &dl);
        if (n == 1) try seen.append(testing.allocator, one[0]);
        if (n == 0 and dl != h.t) break;
    }
    for (seen.items) |c| {
        if (c.kind == abi.Cmd.reject and c.u.reject.reason == abi.RejectReason.full) rejected_full += 1;
    }
    // 15 rejected for full, but the notice ring holds 2*max_actions = 8: the rest are counted as dropped
    try testing.expectEqual(@as(u64, 15), h.e.stats.actions_rejected);
    try testing.expectEqual(@as(u64, 15 - rejected_full), h.e.stats.rejects_dropped);
    try testing.expectEqual(@as(usize, 1), H.count(seen.items, abi.Cmd.post_input));
}

test "adversarial events never crash and are reported invalid" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    _ = try h.session();
    var prng = std.Random.DefaultPrng.init(99);
    const rnd = prng.random();
    var junk: [128]u8 = undefined;
    rnd.bytes(&junk);
    var rects: [2048]abi.Rect = undefined;
    for (&rects) |*r| r.* = .{ .x = rnd.int(i32), .y = rnd.int(i32), .w = rnd.int(i32), .h = rnd.int(i32) };
    for (0..200_000) |i| {
        var ev: abi.Event = .{ .kind = rnd.intRangeAtMost(u32, 0, 16), .u = undefined };
        rnd.bytes(std.mem.asBytes(&ev.u));
        // sanitize pointers: random pointers would be host UB, not engine robustness
        switch (ev.kind) {
            abi.Ev.frame => {
                ev.u.frame.rects = if (rnd.boolean()) &rects else null;
                ev.u.frame.n_rects = rnd.intRangeAtMost(u32, 0, rects.len);
                ev.u.frame.status = rnd.intRangeAtMost(u32, 0, 7);
            },
            abi.Ev.ax_upsert => {
                ev.u.ax.label = .{ .ptr = if (rnd.boolean()) &junk else null, .len = rnd.intRangeAtMost(u32, 0, junk.len) };
                ev.u.ax.value = .{ .ptr = &junk, .len = rnd.intRangeAtMost(u32, 0, junk.len) };
                ev.u.ax.id = rnd.intRangeAtMost(u64, 0, 10_000);
            },
            abi.Ev.action_propose => {
                ev.u.propose.text = .{ .ptr = &junk, .len = rnd.intRangeAtMost(u32, 0, 300) };
                if (rnd.boolean()) ev.u.propose.gen = h.e.gen;
                if (rnd.boolean()) ev.u.propose.planned_at = h.e.seq;
                if (rnd.boolean()) ev.u.propose.kind = rnd.intRangeAtMost(u32, 1, 5);
            },
            else => {},
        }
        _ = h.feed(ev);
        // time jitter including going backwards
        h.t = if (rnd.intRangeAtMost(u8, 0, 9) == 0) h.t -| rnd.intRangeAtMost(u64, 0, 100 * ms) else h.t + rnd.intRangeAtMost(u64, 0, 50 * ms);
        if (i % 3 == 0) {
            const c = h.poll();
            for (c) |cmd| {
                if (cmd.kind == abi.Cmd.post_input) {
                    try testing.expectEqual(h.e.gen, cmd.gen);
                    try testing.expect(!h.e.takeover);
                    if (rnd.boolean()) _ = result(&h, cmd.id, rnd.boolean());
                }
                if (cmd.kind == abi.Cmd.observe and rnd.boolean()) _ = h.feed(.{ .kind = abi.Ev.obs_ack, .u = .{ .ack = .{ .obs_id = cmd.id } } });
            }
        }
    }
    try testing.expect(h.e.stats.events_invalid > 0);
    try testing.expect(h.e.store.count <= h.e.cfg.max_elements);
}

test "token budget delays unsolicited observations; model requests bypass it" {
    var cfg = cfgDefault();
    cfg.token_budget_per_min = 6000; // 100 tokens/s
    cfg.token_burst = 1600;
    var h = try H.init(cfg);
    defer h.deinit();
    _ = try h.session(); // keyframe consumes ~1550 of the 1600 burst
    _ = h.frame(&.{.{ .x = 0, .y = 0, .w = 600, .h = 600 }}); // ~484 tokens
    h.adv(200 * ms);
    try testing.expectEqual(@as(usize, 0), H.count(h.poll(), abi.Cmd.observe));
    try testing.expect(h.deadline > h.t and h.deadline < h.t + 10_000 * ms);
    h.t = h.deadline;
    try testing.expectEqual(@as(usize, 1), H.count(h.poll(), abi.Cmd.observe));
    _ = h.feed(.{ .kind = abi.Ev.obs_ack, .u = .{ .ack = .{ .obs_id = h.out[0].id } } });
    _ = h.feed(.{ .kind = abi.Ev.obs_request, .u = .{ .request = .{ .what = abi.ObsReq.keyframe } } });
    const o = H.find(h.poll(), abi.Cmd.observe).?;
    try testing.expectEqual(@as(u32, 1), o.u.observe.requested);
}

test "budget: an observation larger than the burst is not starved, and waiting does not rebuild it per call" {
    var c: abi.Config = .{};
    c.token_budget_per_min = 6000; // 100 tokens/s
    c.token_burst = 100;
    var h = try H.init(c);
    defer h.deinit();
    _ = try h.session(); // keyframe (requested: bypasses budget, leaves the bucket in debt)
    // a crop set worth far more than the burst
    _ = h.frame(&.{.{ .x = 0, .y = 0, .w = 500, .h = 300 }});
    var emitted = false;
    var polls: usize = 0;
    while (polls < 10_000 and !emitted) : (polls += 1) {
        h.adv(16 * ms); // a host that polls every frame regardless of the deadline
        const cmds = h.poll();
        if (H.find(cmds, abi.Cmd.observe) != null) emitted = true;
    }
    try testing.expect(emitted);
    // the expensive build ran only when the bucket could afford it, not on each of the ~polls calls
    try testing.expect(polls > 50);
    try testing.expect(h.e.stats.obs_budget_waits <= 3);
}

test "invalid config and memory are refused without side effects" {
    var cfg = cfgDefault();
    cfg.tile_px = 33;
    try testing.expectEqual(@as(usize, 0), root.moonwake_memory_size(&cfg));
    cfg = cfgDefault();
    cfg.struct_size = 8;
    var e: ?*Engine = null;
    var buf: [64]u8 align(64) = undefined;
    try testing.expectEqual(abi.Status.version, root.moonwake_create(&cfg, &buf, buf.len, &e));
    cfg = cfgDefault();
    try testing.expectEqual(abi.Status.nomem, root.moonwake_create(&cfg, &buf, buf.len, &e));
    try testing.expect(e == null);
    const size = root.moonwake_memory_size(&cfg);
    const mem = try testing.allocator.alignedAlloc(u8, .@"64", size + 1);
    defer testing.allocator.free(mem);
    try testing.expectEqual(abi.Status.nomem, root.moonwake_create(&cfg, mem.ptr + 1, size, &e)); // misaligned
}

test "default configuration fits the 4 MiB engine budget" {
    const cfg: abi.Config = .{};
    const size = root.moonwake_memory_size(&cfg);
    try testing.expect(size > 0 and size < 4 << 20);
}

// ---------------------------------------------------------------------------------------------------------------
// revision 2: scheduler strategies (config revision 2 flags) and untrusted AX. Each strategy is tested on its own
// flag; the legacy behaviour is asserted alongside where it differs.

fn cfgFlags(flags: u32) abi.Config {
    var c = cfgDefault();
    c.flags = flags;
    return c;
}

/// Poll, ack every observation, return how many there were.
fn pollAck(h: *H) usize {
    var n: usize = 0;
    for (h.poll()) |c| if (c.kind == abi.Cmd.observe) {
        n += 1;
        _ = h.feed(.{ .kind = abi.Ev.obs_ack, .u = .{ .ack = .{ .obs_id = c.id } } });
    };
    return n;
}

/// Advance in `step` increments up to `d`, polling (and acking) at every step; returns observations seen.
fn runFor(h: *H, d: u64, step: u64) usize {
    var n: usize = 0;
    var t: u64 = 0;
    while (t < d) : (t += step) {
        h.adv(step);
        n += pollAck(h);
    }
    return n;
}

test "sched_noise: a periodic source is suppressed after three changes and refreshed every noise_refresh" {
    const clock: abi.Rect = .{ .x = 1300, .y = 860, .w = 90, .h = 24 };
    var counts: [2]usize = undefined;
    for ([_]u32{ 0, abi.ConfigFlag.sched_noise }, 0..) |flags, k| {
        var h = try H.init(cfgFlags(flags));
        defer h.deinit();
        _ = try h.session();
        var n: usize = 0;
        for (0..30) |_| { // a 1 Hz clock for 30 s
            _ = h.frame(&.{clock});
            n += runFor(&h, 1000 * ms, 20 * ms);
        }
        counts[k] = n;
        if (flags != 0) try testing.expect(h.e.stats.noise_changes >= 25);
    }
    try testing.expectEqual(@as(usize, 30), counts[0]); // revision 1: every tick is observed
    try testing.expect(counts[1] >= 4 and counts[1] <= 6); // 3 learning ticks + a refresh every 10 s
}

test "sched_noise: a non-periodic change is observed promptly while a periodic source is suppressed" {
    var h = try H.init(cfgFlags(abi.ConfigFlag.sched_noise));
    defer h.deinit();
    _ = try h.session();
    const clock: abi.Rect = .{ .x = 1300, .y = 860, .w = 90, .h = 24 };
    for (0..6) |_| {
        _ = h.frame(&.{clock});
        _ = runFor(&h, 1000 * ms, 20 * ms);
    }
    _ = h.frame(&.{clock}); // noise
    _ = h.frame(&.{.{ .x = 400, .y = 300, .w = 200, .h = 40 }}); // a dialog button appears
    try testing.expectEqual(@as(usize, 1), runFor(&h, 300 * ms, 20 * ms));
}

test "sched_noise: the end of a suppressed continuous burst triggers an observation" {
    var h = try H.init(cfgFlags(abi.ConfigFlag.sched_noise));
    defer h.deinit();
    _ = try h.session();
    const spinner: abi.Rect = .{ .x = 700, .y = 420, .w = 24, .h = 24 };
    var during: usize = 0;
    for (0..60) |_| { // 3 s of output every 50 ms
        _ = h.frame(&.{spinner});
        during += runFor(&h, 50 * ms, 10 * ms);
    }
    try testing.expect(during <= 3); // learning only; then suppressed
    try testing.expectEqual(@as(usize, 1), runFor(&h, 600 * ms, 10 * ms)); // burst end: within cont_max + settle
    try testing.expect(h.e.stats.burst_ends >= 1);
}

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
    _ = h.feed(.{ .kind = abi.Ev.ax_upsert, .u = .{ .ax = .{
        .id = 1,
        .role = 12, // group
        .flags = abi.AxFlag.enabled,
        .frame = .{ .x = 0, .y = 0, .w = 400, .h = 300 },
        .label = .{ .ptr = "Save Panel".ptr, .len = 10 },
    } } });
    _ = h.feed(.{ .kind = abi.Ev.ax_upsert, .u = .{ .ax = .{
        .id = 2,
        .role = 2, // button
        .flags = abi.AxFlag.enabled,
        .frame = .{ .x = 20, .y = 20, .w = 80, .h = 28 },
        .label = .{ .ptr = "Save".ptr, .len = 4 },
    } } });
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
    _ = h.feed(.{ .kind = abi.Ev.ax_upsert, .u = .{ .ax = .{
        .id = 55,
        .role = 2, // button
        .flags = abi.AxFlag.enabled | abi.AxFlag.authoritative,
        .frame = .{ .x = 50, .y = 60, .w = 100, .h = 30 },
        .label = .{ .ptr = "Increment".ptr, .len = 9 },
    } } });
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
    _ = h.feed(.{ .kind = abi.Ev.ax_upsert, .u = .{ .ax = .{
        .id = 78,
        .role = 2,
        .flags = 0, // disabled
        .frame = .{ .x = 50, .y = 50, .w = 80, .h = 28 },
        .label = .{ .ptr = "Disabled".ptr, .len = 8 },
    } } });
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

