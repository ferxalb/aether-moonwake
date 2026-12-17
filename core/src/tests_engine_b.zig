//! Engine behavior tests: scheduling, interests, focus and takeover.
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

pub fn cfgFlags(flags: u32) abi.Config {
    var c = cfgDefault();
    c.flags = flags;
    return c;
}

/// Poll, ack every observation, return how many there were.
pub fn pollAck(h: *H) usize {
    var n: usize = 0;
    for (h.poll()) |c| if (c.kind == abi.Cmd.observe) {
        n += 1;
        _ = h.feed(.{ .kind = abi.Ev.obs_ack, .u = .{ .ack = .{ .obs_id = c.id } } });
    };
    return n;
}

/// Advance in `step` increments up to `d`, polling (and acking) at every step; returns observations seen.
pub fn runFor(h: *H, d: u64, step: u64) usize {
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

