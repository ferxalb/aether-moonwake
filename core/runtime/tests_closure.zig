//! Runtime fault-injection, concurrency, stalled-pipe cancellation and delivery regression tests.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const sync = @import("sync.zig");
const io = @import("stdio.zig");
const press_seq = @import("press_seq.zig");
const results = @import("runtime_results.zig");
const rtm = @import("runtime.zig");
const voice_mod = @import("voice.zig");
const mac = @import("platform.zig");
const moonwake = @import("moonwake");

const c = std.c;

test "closure: press_seq ignores duplicate record for same slot" {
    var s: press_seq.Seq = .{};
    s.begin(&.{ "A", "B" });
    try testing.expect(!s.record(0, true, null));
    try testing.expect(!s.record(0, false, "dup")); // ignored: slot 0 already recorded
    try testing.expectEqual(@as(u8, 1), s.finished);
    try testing.expectEqual(@as(u8, 1), s.verified);
    try testing.expect(s.fail_pos == null);
    try testing.expect(s.record(1, true, null));
    try testing.expect(s.ok());
}

test "closure: runtime_results concurrent pin waiters and saturation preserve outcomes" {
    var j: results.Journal = .{};
    var mu: sync.Mutex = .{};
    const Workers = struct {
        fn run(jp: *results.Journal, mp: *sync.Mutex, id: u64, ok_count: *std.atomic.Value(u32)) void {
            mp.lock();
            const got = jp.pin(id);
            mp.unlock();
            if (got) {
                _ = ok_count.fetchAdd(1, .monotonic);
                sync.sleepNs(2 * std.time.ns_per_ms);
                mp.lock();
                jp.unpin(id);
                mp.unlock();
            }
        }
    };
    var ok_count: std.atomic.Value(u32) = .init(0);
    var threads: [20]std.Thread = undefined;
    // 10 waiters share id 42 (one slot refcounted to 10), 10 waiters claim unique ids 1..10.
    for (0..10) |i| threads[i] = try std.Thread.spawn(.{}, Workers.run, .{ &j, &mu, 42, &ok_count });
    for (10..20) |i| threads[i] = try std.Thread.spawn(.{}, Workers.run, .{ &j, &mu, i, &ok_count });
    for (&threads) |*t| t.join();
    try testing.expectEqual(@as(u32, 20), ok_count.load(.acquire));
    for (j.pins) |p| try testing.expectEqual(@as(u32, 0), p.count);
}

test "closure: stdio writeAll bounds stalled full pipe and cancels promptly on write_stop" {
    if (builtin.os.tag != .linux) return;
    var fds: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&fds));
    defer {
        _ = c.close(fds[0]);
        _ = c.close(fds[1]);
    }
    // Fill the pipe past Linux default capacity (64 KiB) using non-blocking writes on an ephemeral fd check.
    var payload: [128 * 1024]u8 = @splat('Z');
    const prev_bound = io.write_bound_ms;
    const prev_stop = io.write_stop;
    defer {
        io.write_bound_ms = prev_bound;
        io.write_stop = prev_stop;
    }

    // 1. Total deadline caps stalled pipe write without mutating blocking flags.
    io.write_bound_ms = 80;
    io.write_stop = null;
    const t0 = sync.now();
    io.writeAll(fds[1], &payload);
    const elapsed_ms = (sync.now() - t0) / std.time.ns_per_ms;
    try testing.expect(elapsed_ms >= 60 and elapsed_ms < 500);

    // 2. write_stop cancels a blocked write well before write_bound_ms.
    var stop_flag: std.atomic.Value(bool) = .init(false);
    const Stopper = struct {
        fn fire(flag: *std.atomic.Value(bool)) void {
            sync.sleepNs(30 * std.time.ns_per_ms);
            flag.store(true, .release);
        }
    };
    const th = try std.Thread.spawn(.{}, Stopper.fire, .{&stop_flag});
    io.write_bound_ms = 2000;
    io.write_stop = &stop_flag;
    const t1 = sync.now();
    io.writeAll(fds[1], &payload);
    const cancel_ms = (sync.now() - t1) / std.time.ns_per_ms;
    th.join();
    try testing.expect(cancel_ms < 300);

    // 3. Trickle reader drains 1 byte every 30 ms; total deadline must still stop within bound.
    var stop_trickle: std.atomic.Value(bool) = .init(false);
    const Reader = struct {
        fn run(rfd: c.fd_t, sf: *std.atomic.Value(bool)) void {
            var b: [1]u8 = undefined;
            while (!sf.load(.acquire)) {
                sync.sleepNs(20 * std.time.ns_per_ms);
                _ = c.read(rfd, &b, 1);
            }
        }
    };
    const rth = try std.Thread.spawn(.{}, Reader.run, .{ fds[0], &stop_trickle });
    io.write_bound_ms = 120;
    io.write_stop = null;
    const t2 = sync.now();
    io.writeAll(fds[1], &payload);
    const trickle_ms = (sync.now() - t2) / std.time.ns_per_ms;
    stop_trickle.store(true, .release);
    rth.join();
    try testing.expect(trickle_ms < 500);
}

test "closure: stdio writeAll returns promptly on closed reader (POLLHUP) without crashing" {
    if (builtin.os.tag != .linux) return;
    var fds: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&fds));
    _ = c.close(fds[0]);
    defer _ = c.close(fds[1]);
    var payload: [4096]u8 = @splat('Q');
    const prev_bound = io.write_bound_ms;
    defer io.write_bound_ms = prev_bound;
    io.write_bound_ms = 200;
    const t0 = sync.now();
    io.writeAll(fds[1], &payload);
    try testing.expect((sync.now() - t0) / std.time.ns_per_ms < 200);
}

test "closure: LineReader stop wins over buffered input and wakes blocked reader" {
    var fds: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&fds));
    defer {
        _ = c.close(fds[0]);
        _ = c.close(fds[1]);
    }
    var stop_flag: std.atomic.Value(bool) = .init(false);
    var buf: [256]u8 = undefined;
    var r = io.LineReader.init(fds[0], &buf);
    r.stop = &stop_flag;
    _ = c.write(fds[1], "first\nsecond\n", 13);
    try testing.expectEqualStrings("first", r.next().?);
    stop_flag.store(true, .release);
    try testing.expect(r.next() == null); // stop wins over buffered "second\n"

    stop_flag.store(false, .release);
    try testing.expectEqualStrings("second", r.next().?); // held back while stopped, then delivered
    const Stopper = struct {
        fn fire(flag: *std.atomic.Value(bool)) void {
            sync.sleepNs(25 * std.time.ns_per_ms);
            flag.store(true, .release);
        }
    };
    const th = try std.Thread.spawn(.{}, Stopper.fire, .{&stop_flag});
    const t0 = sync.now();
    try testing.expect(r.next() == null);
    th.join();
    try testing.expect((sync.now() - t0) / std.time.ns_per_ms < 250);
}

test "closure: linux_echo concurrent reader and writer never tear pointer tuple" {
    if (builtin.os.tag != .linux) return;
    const echo_mod = @import("linux_echo.zig");
    var e: echo_mod.Echo = .{};
    var done: std.atomic.Value(bool) = .init(false);
    const Writer = struct {
        fn run(ep: *echo_mod.Echo, d: *std.atomic.Value(bool)) void {
            var i: u32 = 0;
            while (i < 40_000) : (i += 1) {
                const ns = sync.now();
                if (i & 1 == 0) ep.notePointer(100, 100, ns) else ep.noteClick(500, 500, ns);
            }
            d.store(true, .release);
        }
    };
    const th = try std.Thread.spawn(.{}, Writer.run, .{ &e, &done });
    var checks: usize = 0;
    while (!done.load(.acquire)) : (checks += 1) {
        // Click at (100, 100) must NEVER match notePointer(100, 100) or torn (100, 100, is_click=true).
        try testing.expect(!e.isPointerEcho(100, 100, true, sync.now()));
    }
    th.join();
}

test "closure: fault injection on Runtime.create and Voice.create rolls back with zero leaks" {
    if (builtin.os.tag != .linux) return;
    // One FailingAllocator drives both Runtime.create and Voice.create sequentially with zero rt.gpa mutation.
    var fail_at: usize = 0;
    var reached_both = false;
    while (fail_at < 60) : (fail_at += 1) {
        var fa = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_at });
        const rt = rtm.Runtime.create(fa.allocator(), .{
            .simulate = true,
            .manual_decision = true,
            .takeover = false,
            .max_width = 320,
        }) catch {
            try testing.expectEqual(fa.allocated_bytes, fa.freed_bytes);
            continue;
        };
        const v = voice_mod.Voice.create(rt, .{ .external_audio = true }) catch {
            rt.destroy();
            try testing.expectEqual(fa.allocated_bytes, fa.freed_bytes);
            continue;
        };
        v.destroy();
        rt.destroy();
        try testing.expectEqual(fa.allocated_bytes, fa.freed_bytes);
        reached_both = true;
        break;
    }
    try testing.expect(reached_both);
    // Also exercise Ax.init failure injection if applicable on Linux.
    if (@hasDecl(mac.Ax, "init")) {
        var afail: usize = 0;
        var a_ok = false;
        while (afail < 6) : (afail += 1) {
            var afa = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = afail });
            var ax = mac.Ax.init(afa.allocator(), 64) catch {
                try testing.expectEqual(afa.allocated_bytes, afa.freed_bytes);
                continue;
            };
            a_ok = true;
            ax.deinit();
            afa.allocator().free(ax.tmp);
            afa.allocator().free(ax.nodes);
            try testing.expectEqual(afa.allocated_bytes, afa.freed_bytes);
            break;
        }
        try testing.expect(a_ok);
    }
}

test "closure: a bounded write that dropped part of a record starts the next record on a fresh line" {
    if (builtin.os.tag != .linux) return;
    var fds: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&fds));
    defer {
        _ = c.close(fds[0]);
        _ = c.close(fds[1]);
    }
    const prev_bound = io.write_bound_ms;
    const prev_stop = io.write_stop;
    defer {
        io.write_bound_ms = prev_bound;
        io.write_stop = prev_stop;
    }
    io.write_stop = null;
    io.write_bound_ms = 50;
    var payload: [128 * 1024]u8 = @splat('Z');
    io.writeAll(fds[1], &payload); // stalls, then drops the rest of the record
    // Drain everything that was accepted.
    var sink: [4096]u8 = undefined;
    while (true) {
        var p = [_]c.pollfd{.{ .fd = fds[0], .events = c.POLL.IN, .revents = 0 }};
        if (c.poll(&p, 1, 0) <= 0) break;
        if (c.read(fds[0], &sink, sink.len) <= 0) break;
    }
    io.writeAll(fds[1], "REC\n");
    var got: [16]u8 = undefined;
    const n = c.read(fds[0], &got, got.len);
    try testing.expect(n > 0);
    try testing.expectEqualStrings("\nREC\n", got[0..@intCast(n)]);
    // The torn mark is cleared: the following record carries no extra newline.
    io.writeAll(fds[1], "NEXT\n");
    const m = c.read(fds[0], &got, got.len);
    try testing.expectEqualStrings("NEXT\n", got[0..@intCast(m)]);
}

test "closure: a failed preflight capture rejects queued proposals and dispatches none" {
    const race = @import("lifecycle_race_test.zig");
    const rt = try race.manual("sk-test-00000000000000000000", .dialog);
    defer rt.destroy();
    _ = try race.beginModel(rt, "summarize the window"); // a live task, so the rejection branch runs
    rt.agent.n_fn = 1;
    rt.agent.fn_dispatched[0] = true;
    rt.agent.fn_done[0] = false;
    const id: u64 = 7; // an agent action id (below the local-command range)
    rt.trackFnAction(id, 0, 0, 0);
    rt.queueProposal(.{ .action_id = id, .kind = moonwake.abi.ActionKind.click, .x = 5, .y = 5 });
    try testing.expect(rt.awaiting_preflight);
    try testing.expectEqual(@as(usize, 1), rt.n_pending_props);
    const fail: rtm.Msg = .{ .kind = .frame, .a = 3, .op_id = rt.preflight_seq };
    rt.onFrame(&fail);
    try testing.expect(!rt.awaiting_preflight);
    try testing.expectEqual(@as(usize, 0), rt.n_pending_props);
    try testing.expectEqual(@as(usize, 0), rt.n_fn_actions); // routed as a rejection
    try testing.expectEqual(@as(usize, 0), rt.engine.act_len); // nothing reached the engine
    // The function call that owned the action received a failed outcome (not a silent cancellation).
    try testing.expect(rt.agent.fn_done[0]);
    try testing.expect(std.mem.startsWith(u8, rt.agent.fn_out[0][0..rt.agent.fn_out_len[0]], "error: "));
}

test "closure: a Linux drag is attributed as a held-button echo and cancels before pressing" {
    if (builtin.os.tag == .linux) try linuxDragEcho();
}

fn linuxDragEcho() !void {
    const echo = @import("linux_echo.zig");
    const Alive = struct {
        left: u32,
        calls: u32 = 0,
        pub fn ok(s: *@This()) bool {
            s.calls += 1;
            if (s.left == 0) return false;
            s.left -= 1;
            return true;
        }
    };
    const in: mac.Input = .{ .x11 = null }; // no display: posts are no-ops, echo bookkeeping still runs
    var full: Alive = .{ .left = 100 };
    try testing.expect(in.drag(.{ .x = 10, .y = 10 }, .{ .x = 90, .y = 50 }, 0, &full));
    // The monitor samples Button1 held at the end point: that is the agent's click echo, not a human press.
    try testing.expect(echo.global.isPointerEcho(90, 50, true, sync.now()));
    var cancelled: Alive = .{ .left = 0 };
    try testing.expect(!in.drag(.{ .x = 200, .y = 120 }, .{ .x = 260, .y = 140 }, 0, &cancelled));
    try testing.expectEqual(@as(u32, 1), cancelled.calls); // checked once, before any button input
    try testing.expect(echo.global.isPointerEcho(200, 120, false, sync.now()));
}

test "closure: the stored confirmation timeout is the normalized one the engine uses" {
    inline for (.{ .{ 7200.0, 3600.0 }, .{ 0.0, 1.0 }, .{ std.math.inf(f64), 120.0 }, .{ std.math.nan(f64), 120.0 } }) |case| {
        const rt = try rtm.Runtime.create(std.heap.c_allocator, .{
            .simulate = true,
            .manual_decision = true,
            .takeover = false,
            .confirm_timeout_s = case[0],
            .responses_ws_url = "ws://127.0.0.1:9/v1/responses",
            .responses_http_url = "http://127.0.0.1:9/v1/responses",
        });
        defer rt.destroy();
        try testing.expectEqual(@as(f64, case[1]), rt.opts.confirm_timeout_s);
        // The engine keeps its 5 s allowance beyond the dialog deadline.
        try testing.expectEqual(@as(u64, @intFromFloat((case[1] + 5.0) * std.time.ns_per_s)), rt.engine.cfg.confirm_timeout_ns);
    }
}

test "closure: decision-thread AX reads use the held slot; the target reaches the worker by copy" {
    const race = @import("lifecycle_race_test.zig");
    const workers = @import("runtime_workers.zig");
    const rt = try race.manual(null, .dialog);
    defer rt.destroy();
    rt.ax_mutex.lock();
    rt.ax_copy_held = 1;
    rt.ax_copy_ready = 1;
    rt.ax_mutex.unlock();
    var k: usize = 0;
    while (k < 4) : (k += 1) { // more publications than slots: the held slot is never reused
        workers.doAxSnapshot(rt);
        try testing.expectEqual(@as(usize, 1), rt.lastAxIndex());
        rt.ax_mutex.lock();
        const ready = rt.ax_copy_ready;
        rt.ax_mutex.unlock();
        try testing.expect(ready != 1);
    }
    rt.deskSetTarget("Calculator");
    workers.doAxSnapshot(rt); // the worker adopts the requested target before snapshotting
    try testing.expectEqualStrings("Calculator", std.mem.sliceTo(&rt.ax.target_title, 0));
}

test "closure: post-dispatch timeout reports unverified, confirmation denial reports declined" {
    const race = @import("lifecycle_race_test.zig");
    const jobs = @import("runtime_jobs.zig");
    const rt = try race.manual(null, .ui);
    defer rt.destroy();
    const abi = moonwake.abi;

    // 1. RejectReason.timeout comes from .awaiting_result (post-dispatch): must report .unverified, not .declined.
    rt.agent_ids_from = 100;
    rt.local = .{ .active = true, .desk_internal = true, .desk_req = 41, .action_id = 150, .gen = 0 };
    rt.routeOutcome(150, abi.RejectReason.timeout, abi.EffectDetail.none);
    const r_to = rt.desk_result.load(.acquire);
    try testing.expectEqual(@as(u64, 41), r_to >> 3);
    try testing.expectEqual(jobs.DeskOutcome.unverified, @as(jobs.DeskOutcome, @fromBackingInt(@intCast(@as(u3, @truncate(r_to))))));

    // 2. RejectReason.denied comes from confirmation denial/expiry: must stay .declined.
    rt.local = .{ .active = true, .desk_internal = true, .desk_req = 42, .action_id = 151, .gen = 0 };
    rt.routeOutcome(151, abi.RejectReason.denied, abi.EffectDetail.none);
    const r_dn = rt.desk_result.load(.acquire);
    try testing.expectEqual(@as(u64, 42), r_dn >> 3);
    try testing.expectEqual(jobs.DeskOutcome.declined, @as(jobs.DeskOutcome, @fromBackingInt(@intCast(@as(u3, @truncate(r_dn))))));
}

test "closure: set_value verification requires present element with exact value" {
    const desk_run = @import("runtime_desk_run.zig");
    const elements = moonwake.elements;
    // Missing element must never verify.
    try testing.expect(!desk_run.verifySetValueElem(null, "hello"));
    var e = std.mem.zeroes(elements.Element);
    const want = "hello";
    @memcpy(e.value[0..want.len], want);
    e.value_len = want.len;
    e.value_hash = moonwake.procedure.verify.valueHash(want);
    try testing.expect(desk_run.verifySetValueElem(&e, "hello"));
    try testing.expect(!desk_run.verifySetValueElem(&e, "hello!"));
}

test "closure: end-to-end replay waitUntil cancellation stops promptly" {
    const race = @import("lifecycle_race_test.zig");
    const replay = @import("runtime_desk_replay.zig");
    const rt = try race.manual(null, .ui);
    defer rt.destroy();
    const gen = moonwake.moonwake_current_gen(rt.engine);
    const until = sync.now() + 2 * std.time.ns_per_s;
    const Stopper = struct {
        fn run(r: *rtm.Runtime, t_fired: *std.atomic.Value(u64)) void {
            sync.sleepNs(3 * std.time.ns_per_ms);
            t_fired.store(sync.now(), .release);
            _ = moonwake.moonwake_cancel(r.engine);
        }
    };
    var t_fired = std.atomic.Value(u64).init(0);
    const th = try std.Thread.spawn(.{}, Stopper.run, .{ rt, &t_fired });
    const ok = replay.waitUntil(rt, until, gen);
    const t_done = sync.now();
    th.join();
    const stop_t = t_fired.load(.acquire);
    const elapsed_ns = if (stop_t != 0) t_done -| stop_t else 0;
    try testing.expect(!ok);
    // Sleep slices are <= 5 ms; cancellation must wake and exit within one slice plus scheduling margin.
    try testing.expect(elapsed_ns < 50 * std.time.ns_per_ms);
    std.debug.print("e2e_cancel_waitUntil_ns={d}\n", .{elapsed_ns});
}
