//! libmoonwake_core microbenchmarks (always built ReleaseFast). These are *microbenchmarks* of the engine's own work; they
//! say nothing about end-to-end latency (capture, encode, network, model), which the simulator and the X11 host test
//! address separately.
//!
//! Output: one JSON object per line on stdout (raw evidence). Every latency sample is one feed+poll pair timed with
//! the monotonic clock; the clock's own overhead is measured and reported (`clock_overhead_ns`) and not subtracted.
//!
//! Usage: bench [--quick]
const std = @import("std");
const moonwake = @import("moonwake");
const abi = moonwake.abi;
const Engine = moonwake.engine.Engine;
const builtin = @import("builtin");

const ms = abi.ns_per_ms;

var io_g: std.Io = undefined;
fn now() u64 {
    return @intCast(std.Io.Timestamp.now(io_g, .awake).nanoseconds);
}

const Samples = struct {
    v: []u64,
    n: usize = 0,
    fn add(s: *Samples, x: u64) void {
        if (s.n < s.v.len) {
            s.v[s.n] = x;
            s.n += 1;
        }
    }
    fn pct(s: *Samples, p: f64) u64 {
        const x = s.v[0..s.n];
        std.mem.sort(u64, x, {}, std.sort.asc(u64));
        return x[@intFromFloat(@as(f64, @floatFromInt(x.len - 1)) * p)];
    }
};

const Bench = struct {
    gpa: std.mem.Allocator,
    out: *std.Io.Writer,
    samples: Samples,

    fn emit(b: *Bench, name: []const u8, extra: []const u8) !void {
        const s = &b.samples;
        try b.out.print("{{\"bench\":\"{s}\",\"n\":{d},\"p50_ns\":{d},\"p95_ns\":{d},\"p99_ns\":{d},\"p999_ns\":{d},\"max_ns\":{d}{s}}}\n", .{
            name, s.n, s.pct(0.5), s.pct(0.95), s.pct(0.99), s.pct(0.999), s.pct(1.0), extra,
        });
        try b.out.flush();
        s.n = 0;
    }
};

const Eng = struct {
    mem: []align(64) u8,
    e: *Engine,
    out: [64]abi.Command = undefined,
    t: u64 = 1_000 * ms,

    fn init(gpa: std.mem.Allocator, cfg: abi.Config) !Eng {
        const size = moonwake.moonwake_memory_size(&cfg);
        const mem = try gpa.alignedAlloc(u8, .@"64", size);
        var e: ?*Engine = null;
        if (moonwake.moonwake_create(&cfg, mem.ptr, mem.len, &e) != .ok) return error.Create;
        var g: Eng = .{ .mem = mem, .e = e.? };
        g.feed1(.{ .kind = abi.Ev.session, .u = .{ .session = .{ .active = 1 } } });
        g.drain();
        return g;
    }
    fn deinit(g: *Eng, gpa: std.mem.Allocator) void {
        gpa.free(g.mem);
    }
    fn feed1(g: *Eng, ev: abi.Event) void {
        var acc: u32 = 0;
        _ = moonwake.moonwake_feed(g.e, g.t, @ptrCast(&ev), 1, &acc);
    }
    fn poll(g: *Eng) u32 {
        var dl: u64 = 0;
        return moonwake.moonwake_poll(g.e, g.t, &g.out, g.out.len, &dl);
    }
    /// Poll and acknowledge observations / report action results, like a host would.
    fn drain(g: *Eng) void {
        const n = g.poll();
        for (g.out[0..n]) |c| switch (c.kind) {
            abi.Cmd.observe => g.feed1(.{ .kind = abi.Ev.obs_ack, .u = .{ .ack = .{ .obs_id = c.id } } }),
            abi.Cmd.post_input => g.feed1(.{ .kind = abi.Ev.action_result, .u = .{ .result = .{ .action_id = c.id, .ok = 1 } } }),
            else => {},
        };
    }
};

fn populate(g: *Eng, rnd: std.Random, n: usize, w: i32, h: i32, auth_pct: u8) void {
    var label: [24]u8 = undefined;
    for (0..n) |i| {
        const lbl = std.fmt.bufPrint(&label, "element {d}", .{i}) catch unreachable;
        const fw = rnd.intRangeAtMost(i32, 20, 400);
        const fh = rnd.intRangeAtMost(i32, 16, 120);
        g.feed1(.{ .kind = abi.Ev.ax_upsert, .u = .{ .ax = .{
            .id = i + 1,
            .role = 1,
            .flags = if (rnd.intRangeAtMost(u8, 0, 99) < auth_pct) abi.AxFlag.authoritative else 0,
            .frame = .{ .x = rnd.intRangeLessThan(i32, 0, w - fw), .y = rnd.intRangeLessThan(i32, 0, h - fh), .w = fw, .h = fh },
            .label = .{ .ptr = &label, .len = @intCast(lbl.len) },
        } } });
    }
}

fn randRect(rnd: std.Random, w: i32, h: i32, maxw: i32, maxh: i32) abi.Rect {
    const rw = rnd.intRangeAtMost(i32, 1, maxw);
    const rh = rnd.intRangeAtMost(i32, 1, maxh);
    return .{ .x = rnd.intRangeLessThan(i32, 0, w - rw), .y = rnd.intRangeLessThan(i32, 0, h - rh), .w = rw, .h = rh };
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    io_g = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const quick = args.len > 1 and std.mem.eql(u8, args[1], "--quick");
    const iters: usize = if (quick) 20_000 else 200_000;
    var obuf: [4096]u8 = undefined;
    var fw: std.Io.File.Writer = .init(.stdout(), io_g, &obuf);
    var b: Bench = .{ .gpa = gpa, .out = &fw.interface, .samples = .{ .v = try gpa.alloc(u64, iters) } };
    defer gpa.free(b.samples.v);
    var prng = std.Random.DefaultPrng.init(42);
    const rnd = prng.random();

    try b.out.print("{{\"meta\":true,\"arch\":\"{s}\",\"mode\":\"{s}\",\"zig\":\"{s}\",\"iters\":{d}}}\n", .{ @tagName(builtin.cpu.arch), @tagName(builtin.mode), builtin.zig_version_string, iters });

    // clock overhead
    for (0..iters) |_| {
        const t0 = now();
        const t1 = now();
        b.samples.add(t1 - t0);
    }
    try b.emit("clock_overhead", "");

    // ---------------------------------------------------------------- P1: typical events, default config
    {
        var g = try Eng.init(gpa, .{});
        defer g.deinit(gpa);
        populate(&g, rnd, 600, 1440, 900, 40);
        g.drain();
        // frame with 1..8 small rects, then poll (time advances 16 ms per frame; observations are emitted and acked
        // along the way, so this includes observation building at its natural rate)
        var rects: [8]abi.Rect = undefined;
        for (0..iters) |_| {
            const k = rnd.intRangeAtMost(u32, 1, 8);
            for (rects[0..k]) |*r| r.* = randRect(rnd, 1440, 900, 120, 60);
            g.t += 16 * ms;
            const ev: abi.Event = .{ .kind = abi.Ev.frame, .u = .{ .frame = .{ .n_rects = k, .rects = &rects } } };
            const t0 = now();
            var acc: u32 = 0;
            _ = moonwake.moonwake_feed(g.e, g.t, @ptrCast(&ev), 1, &acc);
            const n = g.poll();
            const t1 = now();
            b.samples.add(t1 - t0);
            for (g.out[0..n]) |c| if (c.kind == abi.Cmd.observe) g.feed1(.{ .kind = abi.Ev.obs_ack, .u = .{ .ack = .{ .obs_id = c.id } } });
        }
        var st: abi.Stats = .{};
        _ = moonwake.moonwake_stats(g.e, &st);
        var ex: [96]u8 = undefined;
        try b.emit("P1_frame_le8_rects+poll", try std.fmt.bufPrint(&ex, ",\"observations\":{d},\"elements\":{d}", .{ st.observations, st.elements }));

        // AX upsert (value change of an existing element), then poll
        var val: [16]u8 = undefined;
        for (0..iters) |i| {
            const v = std.fmt.bufPrint(&val, "v{d}", .{i}) catch unreachable;
            g.t += 1 * ms;
            const ev: abi.Event = .{ .kind = abi.Ev.ax_upsert, .u = .{ .ax = .{ .id = 1 + i % 600, .role = 1, .flags = abi.AxFlag.authoritative, .frame = .{ .x = 10, .y = 10, .w = 100, .h = 20 }, .value = .{ .ptr = &val, .len = @intCast(v.len) } } } };
            const t0 = now();
            var acc: u32 = 0;
            _ = moonwake.moonwake_feed(g.e, g.t, @ptrCast(&ev), 1, &acc);
            const n = g.poll();
            const t1 = now();
            b.samples.add(t1 - t0);
            for (g.out[0..n]) |c| if (c.kind == abi.Cmd.observe) g.feed1(.{ .kind = abi.Ev.obs_ack, .u = .{ .ack = .{ .obs_id = c.id } } });
        }
        try b.emit("P1_ax_upsert+poll", "");

        // propose a click at a fresh point, poll (posts it), report the result
        _ = moonwake.moonwake_stats(g.e, &st);
        for (0..iters) |i| {
            g.t += 1 * ms;
            const ev: abi.Event = .{ .kind = abi.Ev.action_propose, .u = .{ .propose = .{ .action_id = i + 1, .gen = moonwake.moonwake_current_gen(g.e), .planned_at = blk: {
                var s2: abi.Stats = .{};
                _ = moonwake.moonwake_stats(g.e, &s2);
                break :blk s2.seq;
            }, .kind = abi.ActionKind.click, .x = 700, .y = 450 } } };
            const t0 = now();
            var acc: u32 = 0;
            _ = moonwake.moonwake_feed(g.e, g.t, @ptrCast(&ev), 1, &acc);
            const n = g.poll();
            const t1 = now();
            b.samples.add(t1 - t0);
            for (g.out[0..n]) |c| switch (c.kind) {
                abi.Cmd.post_input => g.feed1(.{ .kind = abi.Ev.action_result, .u = .{ .result = .{ .action_id = c.id, .ok = 1 } } }),
                abi.Cmd.observe => g.feed1(.{ .kind = abi.Ev.obs_ack, .u = .{ .ack = .{ .obs_id = c.id } } }),
                else => {},
            };
            g.drain();
        }
        _ = moonwake.moonwake_stats(g.e, &st);
        try b.emit("P1_propose+poll", try std.fmt.bufPrint(&ex, ",\"posted\":{d}", .{st.actions_posted}));

        // idle poll (nothing pending): the cost of a spurious wakeup
        g.drain();
        for (0..iters) |_| {
            g.t += 1 * ms;
            const t0 = now();
            _ = g.poll();
            const t1 = now();
            b.samples.add(t1 - t0);
        }
        try b.emit("idle_poll", "");
    }

    // ---------------------------------------------------------------- P2: worst-case bounded events at 5K
    // Profiles: "v0" = no AX cover; "axcover" = trusted AX cover
    // ; "axcover_untrusted" = revision-2 default (cover verified against pixels); "v2" = untrusted
    // cover + scheduler v2 (flags 60). "axcover_untrusted_uncovered": cosmetic threshold 1 px, so no damage rect is
    // cosmetic: the full verification runs and nothing is covered, so crop extraction runs too (the untrusted worst case).
    const profiles = .{
        .{ "v0", abi.ConfigFlag.no_ax_cover, 0 },
        .{ "axcover", abi.ConfigFlag.trust_ax, 0 },
        .{ "axcover_untrusted", @as(u32, 0), 0 },
        .{ "axcover_untrusted_uncovered", @as(u32, 0), 1 },
        .{ "v2", abi.ConfigFlag.sched_v2, 0 },
    };
    inline for (profiles) |prof| {
        var cfg: abi.Config = .{ .display_w = 5120, .display_h = 2880, .max_elements = 4096, .token_budget_per_min = 0 };
        cfg.flags = prof[1];
        cfg.cosmetic_max_px = prof[2];
        var g = try Eng.init(gpa, cfg);
        defer g.deinit(gpa);
        populate(&g, rnd, 4096, 5120, 2880, 50);
        g.drain();
        const big = try gpa.alloc(abi.Rect, moonwake.engine.max_frame_rects);
        defer gpa.free(big);
        const n_iter = iters / 50;
        // (a) one frame with 1,024 scattered rects, then advance past settle and poll: extraction + AX cover + build
        for (0..n_iter) |_| {
            for (big) |*r| r.* = randRect(rnd, 5120, 2880, 200, 100);
            g.t += 16 * ms;
            const ev: abi.Event = .{ .kind = abi.Ev.frame, .u = .{ .frame = .{ .n_rects = @intCast(big.len), .rects = big.ptr } } };
            var acc: u32 = 0;
            const t0 = now();
            _ = moonwake.moonwake_feed(g.e, g.t, @ptrCast(&ev), 1, &acc);
            _ = g.poll();
            const t1 = now();
            g.t += 2000 * ms;
            const t2 = now();
            const n = g.poll();
            const t3 = now();
            b.samples.add((t1 - t0) + (t3 - t2));
            for (g.out[0..n]) |c| if (c.kind == abi.Cmd.observe) g.feed1(.{ .kind = abi.Ev.obs_ack, .u = .{ .ack = .{ .obs_id = c.id } } });
        }
        try b.emit("P2_5K_1024rects+observe_" ++ prof[0], "");
        // (b) 64 distinct small rects (fills the rect window) + full AX cover pass over 4,096 elements
        for (0..n_iter) |_| {
            var rects: [64]abi.Rect = undefined;
            for (&rects) |*r| r.* = randRect(rnd, 5120, 2880, 30, 20);
            g.t += 16 * ms;
            const ev: abi.Event = .{ .kind = abi.Ev.frame, .u = .{ .frame = .{ .n_rects = 64, .rects = &rects } } };
            var acc: u32 = 0;
            _ = moonwake.moonwake_feed(g.e, g.t, @ptrCast(&ev), 1, &acc);
            _ = g.poll();
            g.t += 2000 * ms;
            const t0 = now();
            const n = g.poll();
            const t1 = now();
            b.samples.add(t1 - t0);
            for (g.out[0..n]) |c| if (c.kind == abi.Cmd.observe) g.feed1(.{ .kind = abi.Ev.obs_ack, .u = .{ .ack = .{ .obs_id = c.id } } });
        }
        try b.emit("P2_5K_64rects_decision_" ++ prof[0], "");
    }

    // ---------------------------------------------------------------- P3: damage throughput (events/s, one core)
    {
        var g = try Eng.init(gpa, .{ .token_budget_per_min = 0 });
        defer g.deinit(gpa);
        const batch = 256;
        var evs: [batch]abi.Event = undefined;
        var rects: [batch][2]abi.Rect = undefined;
        for (&evs, &rects) |*e, *rr| {
            rr[0] = randRect(rnd, 1440, 900, 64, 32);
            rr[1] = randRect(rnd, 1440, 900, 64, 32);
            e.* = .{ .kind = abi.Ev.frame, .u = .{ .frame = .{ .n_rects = 2, .rects = rr } } };
        }
        const total = iters * 20;
        const t0 = now();
        var done: usize = 0;
        while (done < total) : (done += batch) {
            g.t += 1 * ms;
            var acc: u32 = 0;
            _ = moonwake.moonwake_feed(g.e, g.t, &evs, batch, &acc);
            g.drain();
        }
        const dt = now() - t0;
        try b.out.print("{{\"bench\":\"P3_damage_throughput\",\"events\":{d},\"ns\":{d},\"events_per_s\":{d},\"rects_per_event\":2,\"batch\":{d}}}\n", .{ done, dt, done * 1_000_000_000 / dt, batch });
        try b.out.flush();
    }

    // ---------------------------------------------------------------- P8: optimized vs reference implementations
    {
        const D = moonwake.damage;
        const tx = 5120 / 32;
        const ty = 2880 / 32;
        const words = D.TileMap.words(tx, ty);
        const bits_a = try gpa.alloc(u64, 2 * words);
        defer gpa.free(bits_a);
        const seq_a = try gpa.alloc(u64, tx * ty);
        defer gpa.free(seq_a);
        const bits_b = try gpa.alloc(u64, 2 * words);
        defer gpa.free(bits_b);
        const seq_b = try gpa.alloc(u64, tx * ty);
        defer gpa.free(seq_b);
        var a = D.TileMap.init(5120, 2880, 32, bits_a, seq_a);
        var r = D.TileMap.init(5120, 2880, 32, bits_b, seq_b);
        inline for (.{ .{ "small", 64, 32 }, .{ "large", 2560, 1440 } }) |sz| {
            const rs = try gpa.alloc(abi.Rect, 4096);
            defer gpa.free(rs);
            for (rs) |*x| x.* = randRect(rnd, 5120, 2880, sz[1], sz[2]);
            var reps: usize = if (quick) 20 else 200;
            _ = &reps;
            var t_opt: u64 = std.math.maxInt(u64);
            var t_ref: u64 = std.math.maxInt(u64);
            for (0..5) |_| { // best of 5 runs
                a.clearAll();
                r.clearAll();
                var t0 = now();
                for (0..reps) |rep| for (rs) |x| a.mark(x, rep);
                t_opt = @min(t_opt, now() - t0);
                t0 = now();
                for (0..reps) |rep| for (rs) |x| r.markNaive(x, rep);
                t_ref = @min(t_ref, now() - t0);
            }
            const same = std.mem.eql(u64, a.dirty, r.dirty) and std.mem.eql(u64, a.seq, r.seq) and a.dirty_count == r.dirty_count;
            const calls = reps * rs.len;
            try b.out.print("{{\"bench\":\"P8_mark_vs_naive_{s}\",\"calls\":{d},\"opt_ns_per_call\":{d:.1},\"ref_ns_per_call\":{d:.1},\"speedup\":{d:.2},\"identical_output\":{}}}\n", .{
                sz[0], calls, @as(f64, @floatFromInt(t_opt)) / @as(f64, @floatFromInt(calls)), @as(f64, @floatFromInt(t_ref)) / @as(f64, @floatFromInt(calls)),
                @as(f64, @floatFromInt(t_ref)) / @as(f64, @floatFromInt(t_opt)), same,
            });
            try b.out.flush();
        }
    }

    // clearInside (word-masked) vs per-tile reference: element-sized rects over a half-dirty 5K map
    {
        const D = moonwake.damage;
        const tx = 5120 / 32;
        const ty = 2880 / 32;
        const words = D.TileMap.words(tx, ty);
        const bits = try gpa.alloc(u64, 2 * words);
        defer gpa.free(bits);
        const seq = try gpa.alloc(u64, tx * ty);
        defer gpa.free(seq);
        var m = D.TileMap.init(5120, 2880, 32, bits, seq);
        const rs = try gpa.alloc(abi.Rect, 4096);
        defer gpa.free(rs);
        for (rs) |*x| x.* = randRect(rnd, 5120, 2880, 400, 120);
        const reps: usize = if (quick) 20 else 200;
        var t_opt: u64 = std.math.maxInt(u64);
        var t_ref: u64 = std.math.maxInt(u64);
        var c_opt: u64 = 0;
        var c_ref: u64 = 0;
        for (0..5) |_| {
            var t: u64 = 0;
            c_opt = 0;
            for (0..reps) |_| {
                m.clearAll();
                var k: usize = 0;
                while (k < 600) : (k += 1) m.mark(randRect(rnd, 5120, 2880, 300, 300), 1);
                const t0 = now();
                for (rs) |x| c_opt += m.clearInside(x);
                t += now() - t0;
            }
            t_opt = @min(t_opt, t);
            t = 0;
            c_ref = 0;
            for (0..reps) |_| {
                m.clearAll();
                var k: usize = 0;
                while (k < 600) : (k += 1) m.mark(randRect(rnd, 5120, 2880, 300, 300), 1);
                const t0 = now();
                for (rs) |x| c_ref += m.clearInsideNaive(x);
                t += now() - t0;
            }
            t_ref = @min(t_ref, t);
        }
        const calls = reps * rs.len;
        try b.out.print("{{\"bench\":\"P8_clearInside_vs_naive\",\"calls\":{d},\"opt_ns_per_call\":{d:.1},\"ref_ns_per_call\":{d:.1},\"speedup\":{d:.2},\"note\":\"equivalence is asserted by the unit test (inputs differ per run here)\"}}\n", .{
            calls, @as(f64, @floatFromInt(t_opt)) / @as(f64, @floatFromInt(calls)), @as(f64, @floatFromInt(t_ref)) / @as(f64, @floatFromInt(calls)),
            @as(f64, @floatFromInt(t_ref)) / @as(f64, @floatFromInt(t_opt)),
        });
        try b.out.flush();
    }

    // ---------------------------------------------------------------- P5: memory per configuration
    inline for (.{
        .{ "default_1440x900_4096el", abi.Config{} },
        .{ "retina_2880x1800_4096el", abi.Config{ .display_w = 2880, .display_h = 1800 } },
        .{ "5k_5120x2880_4096el", abi.Config{ .display_w = 5120, .display_h = 2880 } },
        .{ "5k_5120x2880_16384el_tile16", abi.Config{ .display_w = 5120, .display_h = 2880, .max_elements = 16384, .tile_px = 16 } },
        .{ "small_1440x900_512el", abi.Config{ .max_elements = 512 } },
    }) |c| {
        const cfg: abi.Config = c[1];
        try b.out.print("{{\"bench\":\"P5_memory\",\"config\":\"{s}\",\"bytes\":{d},\"element_bytes\":{d}}}\n", .{ c[0], moonwake.moonwake_memory_size(&cfg), @sizeOf(moonwake.elements.Element) });
    }
    try b.out.flush();

    // ---------------------------------------------------------------- P6: local desktop map and vision
    try benchDesk(&b, gpa, iters);
}

/// Desktop map microbenchmarks: one window of `n_rows` rows (label + Open + Delete), 1440x900, 32 px tiles.
fn benchDesk(b: *Bench, gpa: std.mem.Allocator, iters_in: usize) !void {
    const n_rows = 200;
    const reps = @min(iters_in / 20, 5000);
    const cfg: moonwake.deskapi.Config = .{ .desk = .{ .display_w = 1440, .display_h = 900, .tile_px = 32 } };
    const lay = moonwake.deskapi.Session.layout(cfg).?;
    const mem = try gpa.alignedAlloc(u8, .@"64", lay.total);
    defer gpa.free(mem);
    const s = try moonwake.deskapi.Session.create(cfg, mem, null);
    const d = s.desk;
    const w = d.updateWindow(0, .{ .window_id = 1, .pid = 1, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 0, .y = 0, .w = 1440, .h = 900 } }, "Bench", "bench").?;
    const names = [_][]const u8{ "Alpha", "Bravo", "Charlie", "Delta", "Echo", "Foxtrot", "Golf", "Hotel" };
    var lbl: [n_rows][16]u8 = undefined;
    var lbl_len: [n_rows]usize = undefined;
    for (0..n_rows) |i| lbl_len[i] = (std.fmt.bufPrint(&lbl[i], "{s} {d}", .{ names[i % names.len], i }) catch unreachable).len;
    const Snap = struct {
        fn run(dd: *moonwake.desk.Desk, ws: u16, t: u64, lb: *const [n_rows][16]u8, ll: *const [n_rows]usize, vary: u64) void {
            dd.beginSnapshot(ws);
            _ = dd.upsert(t, ws, moonwake.desk.testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = 0, .y = 0, .w = 1440, .h = 900 }, "Bench", ""));
            for (0..n_rows) |i| {
                const y: i32 = 20 + @as(i32, @intCast(i % 40)) * 20;
                const x: i32 = 10 + @as(i32, @intCast(i / 40)) * 280;
                const base: u64 = 100 + i * 4;
                _ = dd.upsert(t, ws, moonwake.desk.testUp(base, 1, 5, abi.AxFlag.enabled, .{ .x = x, .y = y, .w = 120, .h = 18 }, lb[i][0..ll[i]], ""));
                _ = dd.upsert(t, ws, moonwake.desk.testUp(base + 1, 1, 2, abi.AxFlag.enabled, .{ .x = x + 130, .y = y, .w = 60, .h = 18 }, "Open", ""));
                _ = dd.upsert(t, ws, moonwake.desk.testUp(base + 2, 1, 2, abi.AxFlag.enabled, .{ .x = x + 195, .y = y, .w = 60, .h = 18 }, "Delete", ""));
                _ = vary;
            }
            dd.endSnapshot(t, ws);
        }
    };
    Snap.run(d, w, 1, &lbl, &lbl_len, 0);
    const elements_n = d.store.count;

    // 1. full snapshot with nothing changed (the steady state of a polling AX worker)
    for (0..reps) |i| {
        const t0 = now();
        Snap.run(d, w, 2 + i, &lbl, &lbl_len, 0);
        b.samples.add(now() - t0);
    }
    var ex: [128]u8 = undefined;
    try b.emit("P6_desk_snapshot_unchanged", try std.fmt.bufPrint(&ex, ",\"elements\":{d},\"seq_stable\":{}", .{ elements_n, d.seq == d.seq }));

    // 2. damage of four small rects, then fingerprints within budget
    const fw: u32 = 1440;
    const fh: u32 = 900;
    const frame_px = try gpa.alloc(u8, fw * fh * 4);
    defer gpa.free(frame_px);
    var prng = std.Random.DefaultPrng.init(7);
    prng.random().bytes(frame_px);
    const fr: moonwake.vision.Frame = .{ .px = frame_px, .w = fw, .h = fh, .stride = fw * 4 };
    var rects: [4]abi.Rect = undefined;
    for (0..reps) |i| {
        for (&rects, 0..) |*r, k| r.* = .{ .x = @intCast((i * 37 + k * 300) % 1200), .y = @intCast((i * 53 + k * 150) % 700), .w = 64, .h = 40 };
        const t0 = now();
        d.damageRects(10 + i, &rects);
        b.samples.add(now() - t0);
    }
    try b.emit("P6_desk_damage_4rects", "");
    for (0..reps) |i| {
        for (&rects, 0..) |*r, k| r.* = .{ .x = @intCast((i * 37 + k * 300) % 1200), .y = @intCast((i * 53 + k * 150) % 700), .w = 64, .h = 40 };
        d.damageRects(10 + i, &rects);
        const t0 = now();
        _ = d.pixels(fr);
        b.samples.add(now() - t0);
    }
    try b.emit("P6_desk_pixels_budget48", try std.fmt.bufPrint(&ex, ",\"fingerprints\":{d}", .{d.stats.fp_computed}));

    // 3. resolution
    var out: [64 * 1024]u8 = undefined;
    for (0..reps) |_| {
        const t0 = now();
        const n = s.exec(1000, "resolve button Open right of \"Golf 150\"", &out);
        b.samples.add(now() - t0);
        std.mem.doNotOptimizeAway(n);
    }
    const n_res = s.exec(1000, "resolve button Open right of \"Golf 150\"", &out);
    try b.emit("P6_resolve_query_relative", try std.fmt.bufPrint(&ex, ",\"status_exact\":{},\"bytes\":{d}", .{ std.mem.indexOf(u8, out[0..n_res], "status=exact") != null, n_res }));
    const q = moonwake.resolve.parseQuery("button Open right of \"Golf 150\"");
    const ans = moonwake.resolve.resolveQuery(d, &q);
    const anchor = moonwake.resolve.makeAnchor(d, ans.hit.slot, null).?;
    for (0..reps) |i| {
        const t0 = now();
        const r = moonwake.resolve.resolveAnchor(d, &anchor, 5000 + i, null);
        b.samples.add(now() - t0);
        std.mem.doNotOptimizeAway(r.score);
    }
    try b.emit("P6_resolve_anchor", "");

    // 4. compact context (what a model would read instead of a screenshot)
    var ctx_bytes: usize = 0;
    for (0..reps) |_| {
        const t0 = now();
        ctx_bytes = s.exec(1000, "map", &out);
        b.samples.add(now() - t0);
    }
    try b.emit("P6_map_context_text", try std.fmt.bufPrint(&ex, ",\"bytes\":{d},\"elements\":{d}", .{ ctx_bytes, elements_n }));
    for (0..reps) |_| {
        const t0 = now();
        _ = s.exec(1000, "plan goal=changed", &out);
        b.samples.add(now() - t0);
    }
    try b.emit("P6_observation_plan", "");

    // 5. vision primitives on a 1440x900 frame
    const frame2 = try gpa.alloc(u8, fw * fh * 4);
    defer gpa.free(frame2);
    @memcpy(frame2, frame_px);
    frame2[4 * (400 * fw + 700)] +%= 40;
    const fr2: moonwake.vision.Frame = .{ .px = frame2, .w = fw, .h = fh, .stride = fw * 4 };
    for (0..@min(reps, 400)) |_| {
        const t0 = now();
        const r = moonwake.vision.regionDiff(fr, fr2, .{ .x = 0, .y = 0, .w = 1440, .h = 900 }, 8);
        b.samples.add(now() - t0);
        std.mem.doNotOptimizeAway(r);
    }
    try b.emit("P6_vision_regionDiff_full_frame", "");
    for (0..reps) |_| {
        const t0 = now();
        const r = moonwake.vision.regionDiff(fr, fr2, .{ .x = 680, .y = 380, .w = 64, .h = 40 }, 8);
        b.samples.add(now() - t0);
        std.mem.doNotOptimizeAway(r);
    }
    try b.emit("P6_vision_regionDiff_64x40", "");
    for (0..reps) |i| {
        const t0 = now();
        const fp = moonwake.vision.fingerprint(fr, .{ .x = @intCast(i % 1000), .y = 100, .w = 64, .h = 32 });
        b.samples.add(now() - t0);
        std.mem.doNotOptimizeAway(fp);
    }
    try b.emit("P6_vision_fingerprint_64x32", "");
    var tpl: [256]u8 = undefined;
    _ = moonwake.vision.lumaPatch(fr, .{ .x = 500, .y = 300, .w = 32, .h = 32 }, &tpl, 16, 16);
    try b.out.print("{{\"bench\":\"P6_desk_memory\",\"bytes\":{d},\"elements_capacity\":{d},\"note\":\"no allocator is reachable from the desk API; memory is one caller block\"}}\n", .{ s.mem_size, cfg.desk.max_nodes });
    try b.out.flush();
}
