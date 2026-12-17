//! Deterministic, platform-independent simulator for libmoonwake_core.
//!
//! A simulated desktop (elements, animations, notifications, layout shifts, caret blink, spinners), a simulated
//! host (capture at the engine-requested interval, AX notifications with latency, input execution with latency,
//! generation checks), a simulated model (inference latency, plans against what it was shown) and a simulated human
//! (takeovers, confirmations, async cancels) drive the real engine through its C ABI functions.
//!
//! Independent oracles check acceptance criteria C1, C3, C6, C7 on every command. Everything is seeded: the same
//! arguments produce the same command-stream hash, and `--trace` writes a trace that `replay` must reproduce.
//!
//! Usage: sim [--seed N] [--minutes M] [--mode event|baseline] [--adversarial] [--trace FILE] [--json FILE]
const std = @import("std");
const moonwake = @import("moonwake");
const trace = @import("trace");
const abi = moonwake.abi;
const Engine = moonwake.engine.Engine;

const ms: u64 = 1_000_000;
const sec: u64 = 1000 * ms;
const step: u64 = 4 * ms; // simulation clock resolution
const frame_period: u64 = 16 * ms; // world/display refresh
const W: i32 = 1440;
const H: i32 = 900;
const TILE: i32 = 32;
const TX: usize = (W + TILE - 1) / TILE;
const TY: usize = (H + TILE - 1) / TILE;
const keyframe_tokens_baseline: u64 = 1550; // 1440x900 under a 1568-token cap (BENCHMARKS B0-4)

const Kind = enum { button, field, label, clock, notification };

const El = struct {
    id: u64,
    kind: Kind,
    frame: abi.Rect,
    value: u32 = 0,
    alive: bool = true,
    text: [64]u8 = undefined,
    text_len: u8 = 0,
    changed_t: u64 = 0, // world time of the last visible change (oracle ground truth)
};

const Mode = enum { event, baseline };
/// When the host acks an observation: when the provider received it, or when the model started consuming it.
const Ack = enum { received, consumed };

const Delivery = struct {
    t: u64,
    ev: abi.Event,
    // owned payload storage for pointers inside ev
    rects: [2]abi.Rect = undefined,
    label: [64]u8 = undefined,
    value: [80]u8 = undefined,
    text: [64]u8 = undefined,
};

const Belief = struct { seq: u64, gen: u32, feed_mark: u64, t: u64, els: [max_els]El, n: usize };
const max_els = 96;

const PendingAct = struct {
    id: u64,
    target: u64, // element the model intended (0 if point-only)
    intended: u64, // element the model believed was at the point
    planned_at: u64,
    posted: bool = false,
};

/// Percentile sketch: exact up to `cap` samples, then uniform reservoir sampling (own PRNG, so it never perturbs the
/// simulated world). Max is always exact.
const Hist = struct {
    v: std.ArrayList(u64) = .empty,
    seen: u64 = 0,
    max: u64 = 0,
    prng: std.Random.DefaultPrng = .init(0x5eed),
    const cap = 1 << 21;
    fn add(h: *Hist, gpa: std.mem.Allocator, x: u64) !void {
        h.seen += 1;
        h.max = @max(h.max, x);
        if (h.v.items.len < cap) return h.v.append(gpa, x);
        const j = h.prng.random().uintLessThan(u64, h.seen);
        if (j < cap) h.v.items[@intCast(j)] = x;
    }
    fn pct(h: *Hist, p: f64) u64 {
        if (h.v.items.len == 0) return 0;
        if (p >= 1.0) return h.max;
        std.mem.sort(u64, h.v.items, {}, std.sort.asc(u64));
        const i: usize = @intFromFloat(@as(f64, @floatFromInt(h.v.items.len - 1)) * p);
        return h.v.items[i];
    }
};

const Metrics = struct {
    observations_delivered: u64 = 0,
    superseded: u64 = 0, // observations replaced by a newer one before the model started an inference
    inferences: u64 = 0,
    vision_tokens: u64 = 0,
    proposed: u64 = 0,
    posted_actions: u64 = 0,
    rejected_stale: u64 = 0,
    rejected_other: u64 = 0,
    gt_wrong_target: u64 = 0,
    host_dropped_old_gen: u64 = 0,
    polls: u64 = 0,
    polls_empty: u64 = 0,
    feeds: u64 = 0,
    events: u64 = 0,
    takeovers: u64 = 0,
    async_cancels: u64 = 0,
    violations_c1: u64 = 0,
    violations_c3: u64 = 0,
    violations_c6: u64 = 0,
    violations_c7: u64 = 0,
    staleness: Hist = .{}, // world change -> observed (ms), excluding time under human takeover
    staleness_engine: Hist = .{}, // damage fed to the engine -> observed (ms): excludes capture cadence
    action_age: Hist = .{}, // plan observation captured -> action posted (ms)
};

const Sim = struct {
    gpa: std.mem.Allocator,
    prng: std.Random.DefaultPrng,
    mode: Mode,
    adversarial: bool,
    ack: Ack = .received,
    diag: bool = false,
    lying_ax: bool = false,
    cfg: abi.Config,
    mem: []align(64) u8,
    e: *Engine,
    rec: ?trace.Recorder,
    hasher: *trace.Hasher,
    t: u64 = 10 * sec,
    m: Metrics = .{},

    els: [max_els]El = undefined,
    n_els: usize = 0,
    next_id: u64 = 1,
    focused_field: ?usize = null,
    clock_idx: usize = 0,
    clock_period: u64 = sec, // on-screen clock update period (0 = static)
    caret_on: bool = false,
    spinner_until: u64 = 0,
    notif_until: u64 = 0,
    notif_idx: ?usize = null,

    // host
    deliveries: std.ArrayList(Delivery) = .empty,
    damage: std.ArrayList(abi.Rect) = .empty,
    capture_interval: u64 = 100 * ms,
    capture_stopped_with_damage: bool = false,
    next_capture: u64 = 0,
    deadline: u64 = 0,
    out: [64]abi.Command = undefined,
    gen_seen: u32 = 0,
    taken_over: bool = false,
    resume_at: u64 = 0,
    acts: std.ArrayList(PendingAct) = .empty,
    action_seq: u64 = 1,
    confirm_queue: std.ArrayList(struct { id: u64, t: u64 }) = .empty,

    // model
    latest_obs: ?Belief = null,
    latest_obs_id: u64 = 0,
    model_busy_until: u64 = 0,
    model_belief: ?Belief = null,
    next_baseline: u64 = 0,

    // oracles
    feed_counter: u64 = 0,
    obs_mark: std.AutoHashMap(u64, u64), // engine seq -> feed_counter at emission
    tile_fed: [TX * TY]u64 = @splat(0), // feed_counter of last fed damage
    tile_first_t: [TX * TY]u64 = @splat(0), // sim time of first unobserved damage (0 = none)
    tile_fed_t: [TX * TY]u64 = @splat(0), // sim time the engine first learned of that damage
    last_resume_t: u64 = 0,
    world_t: [TX * TY]u64 = @splat(0), // sim time of the oldest not-yet-captured world change per tile
    shadow: std.AutoHashMap(u64, Shadow),
    change_since_obs: bool = false,
    subsumable: std.ArrayList(abi.Rect) = .empty,
    win_rects: std.ArrayList(abi.Rect) = .empty, // damage rects since the last observation (oracle)
    need: [TX * TY]bool = @splat(false),
    last_obs_t: u64 = 0,

    const Shadow = struct { frame: abi.Rect, hash: u64, geom_mark: u64, removed_mark: u64 = 0, fed_t: u64 = 0 };

    fn rnd(s: *Sim) std.Random {
        return s.prng.random();
    }

    fn init(gpa: std.mem.Allocator, seed: u64, mode: Mode, adversarial: bool, record: bool, flags: u32) !*Sim {
        const s = try gpa.create(Sim);
        var cfg: abi.Config = .{};
        cfg.max_elements = 512;
        cfg.flags = flags;
        const size = moonwake.moonwake_memory_size(&cfg);
        const mem = try gpa.alignedAlloc(u8, .@"64", size);
        var eng: ?*Engine = null;
        if (moonwake.moonwake_create(&cfg, mem.ptr, mem.len, &eng) != .ok) return error.Create;
        const hasher = try gpa.create(trace.Hasher);
        hasher.* = .{};
        s.* = .{
            .gpa = gpa,
            .prng = .init(seed),
            .mode = mode,
            .adversarial = adversarial,
            .cfg = cfg,
            .mem = mem,
            .e = eng.?,
            .rec = if (record) try trace.Recorder.init(gpa, cfg) else null,
            .hasher = hasher,
            .obs_mark = .init(gpa),
            .shadow = .init(gpa),
        };
        s.buildWorld();
        return s;
    }

    fn deinit(s: *Sim) void {
        if (s.rec) |*r| r.deinit();
        s.deliveries.deinit(s.gpa);
        s.damage.deinit(s.gpa);
        s.acts.deinit(s.gpa);
        s.confirm_queue.deinit(s.gpa);
        s.obs_mark.deinit();
        s.shadow.deinit();
        s.subsumable.deinit(s.gpa);
        s.win_rects.deinit(s.gpa);
        s.m.staleness.v.deinit(s.gpa);
        s.m.action_age.v.deinit(s.gpa);
        s.m.staleness_engine.v.deinit(s.gpa);
        s.gpa.destroy(s.hasher);
        s.gpa.free(s.mem);
        s.gpa.destroy(s);
    }

    fn addEl(s: *Sim, kind: Kind, f: abi.Rect) usize {
        const i = s.n_els;
        s.els[i] = .{ .id = s.next_id, .kind = kind, .frame = f };
        s.next_id += 1;
        s.n_els += 1;
        return i;
    }

    fn buildWorld(s: *Sim) void {
        // toolbar buttons, sidebar items, list rows, 3 text fields, status labels, clock
        for (0..8) |i| _ = s.addEl(.button, .{ .x = @intCast(12 + i * 90), .y = 12, .w = 80, .h = 28 });
        for (0..12) |i| _ = s.addEl(.button, .{ .x = 8, .y = @intCast(60 + i * 30), .w = 200, .h = 26 });
        for (0..20) |i| _ = s.addEl(.label, .{ .x = 220, .y = @intCast(60 + i * 40), .w = 360, .h = 38 });
        _ = s.addEl(.field, .{ .x = 600, .y = 60, .w = 820, .h = 30 });
        _ = s.addEl(.field, .{ .x = 600, .y = 100, .w = 820, .h = 30 });
        s.focused_field = s.addEl(.field, .{ .x = 600, .y = 140, .w = 820, .h = 600 });
        for (0..6) |i| _ = s.addEl(.button, .{ .x = @intCast(600 + i * 110), .y = 760, .w = 100, .h = 30 });
        s.clock_idx = s.addEl(.clock, .{ .x = 1340, .y = 870, .w = 90, .h = 24 });
    }

    // ------------------------------------------------------------- host -> engine

    fn deliver(s: *Sim, delay: u64, d: Delivery) !void {
        var x = d;
        x.t = s.t + delay;
        // keep sorted by time (stable): insert after equal times
        var i: usize = s.deliveries.items.len;
        while (i > 0 and s.deliveries.items[i - 1].t > x.t) i -= 1;
        try s.deliveries.insert(s.gpa, i, x);
    }

    fn axUpsertEv(s: *Sim, el: *const El) Delivery {
        _ = s;
        var d: Delivery = .{ .t = 0, .ev = undefined };
        const flags: u32 = switch (el.kind) {
            .field, .label, .clock => abi.AxFlag.authoritative,
            else => 0,
        };
        const lbl = std.fmt.bufPrint(&d.label, "{s} {d}", .{ @tagName(el.kind), el.id }) catch unreachable;
        const val = std.fmt.bufPrint(&d.value, "v{d}:{s}", .{ el.value, el.text[0..el.text_len] }) catch d.value[0..0];
        d.ev = .{ .kind = abi.Ev.ax_upsert, .u = .{ .ax = .{
            .id = el.id,
            .role = @intFromEnum(el.kind),
            .flags = flags,
            .frame = el.frame,
            .label = .{ .ptr = &d.label, .len = @intCast(lbl.len) },
            .value = .{ .ptr = &d.value, .len = @intCast(val.len) },
        } } };
        return d;
    }

    /// Damage + AX notification for an element change. AX arrives with 0-20 ms latency (reordering vs frames).
    fn elChanged(s: *Sim, i: usize, old_frame: ?abi.Rect) !void {
        const el = &s.els[i];
        el.changed_t = s.t;
        if (old_frame) |f| try s.addDamage(f);
        try s.addDamage(el.frame);
        try s.deliver(s.rnd().intRangeAtMost(u64, 0, 20) * ms, s.axUpsertEv(el));
    }

    fn addDamage(s: *Sim, r: abi.Rect) !void {
        try s.damage.append(s.gpa, r);
        const c = clip(r) orelse return;
        var ty = @divFloor(c[1], TILE);
        while (ty * TILE < c[3]) : (ty += 1) {
            var tx = @divFloor(c[0], TILE);
            while (tx * TILE < c[2]) : (tx += 1) {
                const i = @as(usize, @intCast(ty)) * TX + @as(usize, @intCast(tx));
                if (s.world_t[i] == 0) s.world_t[i] = s.t;
            }
        }
    }

    fn feedOne(s: *Sim, d: *Delivery) !void {
        // fix up pointers into the delivery's own storage (deliveries may have moved in the list)
        switch (d.ev.kind) {
            abi.Ev.ax_upsert => {
                d.ev.u.ax.label.ptr = &d.label;
                d.ev.u.ax.value.ptr = &d.value;
            },
            abi.Ev.action_propose => d.ev.u.propose.text.ptr = &d.text,
            abi.Ev.frame => if (d.ev.u.frame.n_rects <= 2) {
                d.ev.u.frame.rects = &d.rects;
            },
            else => {},
        }
        var batch: [2]abi.Event = .{ d.ev, d.ev };
        var n: u32 = 1;
        if (s.adversarial and s.rnd().intRangeAtMost(u8, 0, 19) == 0) n = 2; // duplicate delivery
        try s.feedRaw(batch[0..n]);
    }

    fn feedRaw(s: *Sim, evs: []abi.Event) !void {
        var now = s.t;
        if (s.adversarial and s.rnd().intRangeAtMost(u8, 0, 99) == 0) now -|= s.rnd().intRangeAtMost(u64, 1, 200) * ms; // clock skew
        s.feed_counter += 1;
        for (evs) |*ev| s.oracleFeed(ev);
        if (s.rec) |*r| try r.feed(now, evs);
        var acc: u32 = 0;
        _ = moonwake.moonwake_feed(s.e, now, evs.ptr, @intCast(evs.len), &acc);
        s.m.feeds += 1;
        s.m.events += evs.len;
        s.deadline = s.t; // new input: poll now
    }

    fn feedEv(s: *Sim, ev: abi.Event) !void {
        var one = [1]abi.Event{ev};
        try s.feedRaw(&one);
    }

    fn captureTick(s: *Sim) !void {
        if (s.capture_interval == 0) {
            if (s.damage.items.len > 0) s.capture_stopped_with_damage = true;
            return;
        }
        if (s.t < s.next_capture) return;
        s.next_capture = s.t + s.capture_interval;
        if (s.capture_stopped_with_damage) {
            // capture restarted after a stop: damage while stopped is unknown -> full display
            s.damage.clearRetainingCapacity();
            try s.addDamage(.{ .x = 0, .y = 0, .w = W, .h = H });
            s.capture_stopped_with_damage = false;
        }
        if (s.damage.items.len == 0) {
            if (s.rnd().intRangeAtMost(u8, 0, 9) == 0) try s.feedEv(.{ .kind = abi.Ev.frame, .u = .{ .frame = .{ .status = abi.FrameStatus.idle } } });
            return;
        }
        if (s.adversarial and s.rnd().intRangeAtMost(u8, 0, 199) == 0) {
            // pathological frame: more rects than the engine will iterate
            const big = try s.gpa.alloc(abi.Rect, 2000);
            defer s.gpa.free(big);
            for (big) |*r| r.* = s.damage.items[0];
            var ev: abi.Event = .{ .kind = abi.Ev.frame, .u = .{ .frame = .{ .n_rects = @intCast(big.len), .rects = big.ptr } } };
            try s.feedRaw(@as(*[1]abi.Event, &ev));
        } else {
            var ev: abi.Event = .{ .kind = abi.Ev.frame, .u = .{ .frame = .{ .n_rects = @intCast(s.damage.items.len), .rects = s.damage.items.ptr } } };
            try s.feedRaw(@as(*[1]abi.Event, &ev));
        }
        s.damage.clearRetainingCapacity();
    }

    // ------------------------------------------------------------- oracles (independent of engine internals)

    fn tileOf(x: i64, y: i64) usize {
        return @as(usize, @intCast(@divFloor(y, TILE))) * TX + @as(usize, @intCast(@divFloor(x, TILE)));
    }

    fn clip(r: abi.Rect) ?[4]i64 {
        const x0 = std.math.clamp(@as(i64, r.x), 0, W);
        const y0 = std.math.clamp(@as(i64, r.y), 0, H);
        const x1 = std.math.clamp(@as(i64, r.x) + @max(@as(i64, r.w), 0), 0, W);
        const y1 = std.math.clamp(@as(i64, r.y) + @max(@as(i64, r.h), 0), 0, H);
        if (x1 <= x0 or y1 <= y0) return null;
        return .{ x0, y0, x1, y1 };
    }

    fn oracleDamage(s: *Sim, r: abi.Rect) void {
        const c = clip(r) orelse return;
        s.win_rects.append(s.gpa, r) catch unreachable;
        var ty = @divFloor(c[1], TILE);
        while (ty * TILE < c[3]) : (ty += 1) {
            var tx = @divFloor(c[0], TILE);
            while (tx * TILE < c[2]) : (tx += 1) {
                const i = @as(usize, @intCast(ty)) * TX + @as(usize, @intCast(tx));
                s.tile_fed[i] = s.feed_counter;
                if (s.tile_fed_t[i] == 0) s.tile_fed_t[i] = s.t;
                if (s.tile_first_t[i] == 0) s.tile_first_t[i] = if (s.world_t[i] != 0) s.world_t[i] else s.t;
                s.world_t[i] = 0;
            }
        }
        s.change_since_obs = true;
    }

    fn oracleFeed(s: *Sim, ev: *const abi.Event) void {
        switch (ev.kind) {
            abi.Ev.frame => {
                const f = ev.u.frame;
                if (f.status != abi.FrameStatus.complete or f.n_rects == 0) return;
                if (f.n_rects > moonwake.engine.max_frame_rects) {
                    s.oracleDamage(.{ .x = 0, .y = 0, .w = W, .h = H });
                    return;
                }
                const rp = f.rects orelse return; // engine rejects as invalid
                for (rp[0..f.n_rects]) |r| s.oracleDamage(r);
            },
            abi.Ev.ax_upsert => {
                const u = ev.u.ax;
                const h = std.hash.Wyhash.hash(u.role, u.label.slice()) ^ std.hash.Wyhash.hash(u.flags, u.value.slice());
                const gop = s.shadow.getOrPut(u.id) catch unreachable;
                const created = !gop.found_existing or gop.value_ptr.removed_mark != 0;
                const geom = created or !std.meta.eql(gop.value_ptr.frame, u.frame);
                const content = created or gop.value_ptr.hash != h;
                if (!geom and !content) return;
                if (created) gop.value_ptr.* = .{ .frame = u.frame, .hash = h, .geom_mark = s.feed_counter };
                if (geom) gop.value_ptr.geom_mark = s.feed_counter;
                gop.value_ptr.fed_t = s.t;
                gop.value_ptr.frame = u.frame;
                gop.value_ptr.hash = h;
                s.change_since_obs = true;
                if (content and !geom and u.flags & abi.AxFlag.authoritative != 0) s.subsumable.append(s.gpa, u.frame) catch unreachable;
            },
            abi.Ev.ax_remove => {
                if (s.shadow.getPtr(ev.u.ax_id.id)) |sh| {
                    if (sh.removed_mark == 0) {
                        sh.removed_mark = s.feed_counter;
                        s.change_since_obs = true;
                    }
                }
            },
            else => {},
        }
    }

    fn covered(rects: []const abi.Rect, tx: usize, ty: usize) bool {
        const x0: i64 = @intCast(tx * TILE);
        const y0: i64 = @intCast(ty * TILE);
        const x1: i64 = @min(x0 + TILE, W);
        const y1: i64 = @min(y0 + TILE, H);
        for (rects) |r| {
            if (r.x <= x0 and r.y <= y0 and @as(i64, r.x) + r.w >= x1 and @as(i64, r.y) + r.h >= y1) return true;
        }
        return false;
    }

    fn oracleObserve(s: *Sim, c: abi.Command) !void {
        const o = c.u.observe;
        if (s.diag) std.debug.print("obs t={d} what={d} n={d} tok={d} r0={any}\n", .{ s.t / ms, o.what, o.n_rects, o.token_estimate, o.rects[0] });
        // C6: no redundant observation
        if (o.requested == 0 and !s.change_since_obs) s.m.violations_c6 += 1;
        s.change_since_obs = false;
        // C7: every unobserved damaged tile is covered by pixels or subsumed by a reported AX change
        const kf = o.what & abi.ObsKind.keyframe != 0;
        const crops: []const abi.Rect = if (o.what & abi.ObsKind.crops != 0) o.rects[0..o.n_rects] else &.{};
        const ax = o.what & abi.ObsKind.ax_delta != 0;
        // tiles that hold at least one damage rect not described by AX must be covered by pixels
        @memset(&s.need, false);
        for (s.win_rects.items) |r| {
            const k = clip(r) orelse continue;
            var ty = @divFloor(k[1], TILE);
            while (ty * TILE < k[3]) : (ty += 1) {
                var tx = @divFloor(k[0], TILE);
                while (tx * TILE < k[2]) : (tx += 1) {
                    const i = @as(usize, @intCast(ty)) * TX + @as(usize, @intCast(tx));
                    if (s.need[i]) continue;
                    const px0 = @max(k[0], tx * TILE);
                    const py0 = @max(k[1], ty * TILE);
                    const piece: abi.Rect = .{ .x = @intCast(px0), .y = @intCast(py0), .w = @intCast(@min(k[2], (tx + 1) * TILE) - px0), .h = @intCast(@min(k[3], (ty + 1) * TILE) - py0) };
                    if (!s.pieceDescribed(piece)) {
                        s.need[i] = true;
                        if (s.diag) std.debug.print("need tile=({d},{d}) from rect {any}\n", .{ tx, ty, r });
                    }
                }
            }
        }
        s.win_rects.clearRetainingCapacity();
        s.last_obs_t = s.t;
        for (0..TY) |ty| for (0..TX) |tx| {
            const i = ty * TX + tx;
            if (s.tile_first_t[i] == 0) continue;
            const ok = !s.need[i] or kf or covered(crops, tx, ty) or (ax and covered(s.subsumable.items, tx, ty));
            if (!ok) {
                if (s.diag and s.m.violations_c7 < 5) {
                    std.debug.print("C7 t={d} tile=({d},{d}) what={d} rects={any} last_obs_t={d}\n", .{ s.t / ms, tx, ty, o.what, o.rects[0..o.n_rects], s.last_obs_t / ms });
                    const tr: abi.Rect = .{ .x = @intCast(tx * TILE), .y = @intCast(ty * TILE), .w = TILE, .h = TILE };
                    for (s.els[0..s.n_els], 0..) |el, k| if (Engine.intersectsPub(el.frame, tr)) {
                        const ee = s.e.store.get(el.id);
                        std.debug.print("  el#{d} id={d} {s} alive={} frame={any} changed_t={d} engine={?any} ver={d} sent={d}\n", .{ k, el.id, @tagName(el.kind), el.alive, el.frame, el.changed_t / ms, if (ee) |x| x.frame else null, if (ee) |x| x.ver else 0, s.e.ax_sent_ver });
                    };
                }
                s.m.violations_c7 += 1;
            } else if (s.need[i]) { // tiles described by AX carry no pixel staleness
                try s.m.staleness.add(s.gpa, (s.t - @max(s.tile_first_t[i], s.last_resume_t)) / ms);
                try s.m.staleness_engine.add(s.gpa, (s.t - @max(s.tile_fed_t[i], s.last_resume_t)) / ms);
            }
            s.tile_first_t[i] = 0;
            s.tile_fed_t[i] = 0;
        };
        s.subsumable.clearRetainingCapacity();
        try s.obs_mark.put(c.seq, s.feed_counter);
    }

    /// Ground truth (sim world, true z-order) for one piece of damage (a damage rect clipped to one tile): walking
    /// down from the topmost element, every element over the piece that changed since the last observation makes it
    /// undescribed; the first authoritative element that contains the piece, and whose current state the engine has
    /// been told, describes it (contract of AxFlag.authoritative). Unchanged elements drawn above it did not change
    /// pixels, so damage under them is not a visible change.
    fn pieceDescribed(s: *Sim, r: abi.Rect) bool {
        if (s.cfg.flags & abi.ConfigFlag.no_ax_cover != 0) return false;
        var i = s.n_els;
        while (i > 0) {
            i -= 1; // topmost first
            const el = &s.els[i];
            if (!Engine.intersectsPub(el.frame, r)) continue;
            if (!el.alive) {
                if (el.changed_t > s.last_obs_t) {} // removed: its area now shows what is below
                continue;
            }
            const auth = el.kind == .field or el.kind == .label or el.kind == .clock;
            const inside = r.x >= el.frame.x and r.y >= el.frame.y and r.x + r.w <= el.frame.x + el.frame.w and r.y + r.h <= el.frame.y + el.frame.h;
            if (auth and inside) {
                const sh = s.shadow.get(el.id) orelse return false;
                return std.meta.eql(sh.frame, el.frame) and sh.removed_mark == 0;
            }
            // visibly changed in this window, and the engine was told (its AX change arrived): C7 is judged on what
            // the engine knew, like C3; a change it has not heard of yet reaches a later observation (its own damage,
            // or AX-implied damage when the AX event arrives)
            if (el.changed_t > s.last_obs_t and el.changed_t <= s.t) {
                const sh = s.shadow.get(el.id) orelse continue;
                if (sh.fed_t >= el.changed_t) return false;
            }
        }
        return false;
    }

    /// C3 (engine knowledge): the engine was told the target changed after the plan's observation -> must not post.
    fn oracleStale(s: *Sim, a: *const PendingAct, p: abi.Post) void {
        const plan_mark = s.obs_mark.get(a.planned_at) orelse return;
        const spatial = p.kind == abi.ActionKind.click or p.kind == abi.ActionKind.double_click or p.kind == abi.ActionKind.scroll;
        if (a.target != 0) {
            if (s.shadow.get(a.target)) |sh| {
                if (sh.geom_mark > plan_mark or (sh.removed_mark != 0 and sh.removed_mark > plan_mark)) s.m.violations_c3 += 1;
            }
        } else if (spatial and p.x >= 0 and p.y >= 0 and p.x < W and p.y < H) {
            if (s.tile_fed[tileOf(p.x, p.y)] > plan_mark) s.m.violations_c3 += 1;
        }
    }

    // ------------------------------------------------------------- engine poll + host execution

    fn pollEngine(s: *Sim) !void {
        var cap: u32 = s.out.len;
        if (s.adversarial) cap = s.rnd().intRangeAtMost(u32, 1, 4);
        while (true) {
            if (s.rec) |*r| try r.poll(s.t, cap);
            var dl: u64 = 0;
            const n = moonwake.moonwake_poll(s.e, s.t, &s.out, cap, &dl);
            s.m.polls += 1;
            if (n == 0) s.m.polls_empty += 1;
            for (s.out[0..n]) |c| {
                s.hasher.add(s.e, c);
                try s.handle(c);
            }
            s.deadline = dl;
            if (dl > s.t) break;
        }
    }

    fn findAct(s: *Sim, id: u64) ?*PendingAct {
        for (s.acts.items) |*a| if (a.id == id) return a;
        return null;
    }

    fn handle(s: *Sim, c: abi.Command) !void {
        switch (c.kind) {
            abi.Cmd.gen_changed => {
                s.gen_seen = c.gen;
                if (c.u.gen.reason == abi.GenReason.takeover) s.taken_over = true;
                s.acts.clearRetainingCapacity();
                s.confirm_queue.clearRetainingCapacity();
                s.model_belief = null; // provider_cancel: the in-progress inference is discarded
            },
            abi.Cmd.set_capture => {
                s.capture_interval = c.u.capture.interval_ns;
                s.next_capture = s.t;
            },
            abi.Cmd.observe => {
                try s.oracleObserve(c);
                // provider receives it after 40 ms network latency; ack then, or when the model starts on it
                if (s.ack == .received or s.mode == .baseline)
                    try s.deliver(40 * ms, .{ .t = 0, .ev = .{ .kind = abi.Ev.obs_ack, .u = .{ .ack = .{ .obs_id = c.id } } } });
                if (s.mode == .event) {
                    if (s.latest_obs != null) s.m.superseded += 1;
                    s.latest_obs_id = c.id;
                    s.m.observations_delivered += 1;
                    s.m.vision_tokens += c.u.observe.token_estimate;
                    s.latest_obs = s.snapshot(c.seq, c.gen);
                }
            },
            abi.Cmd.post_input => {
                // C1 oracle: never after takeover, never with a generation other than the latest announced
                if (s.taken_over or c.gen != s.gen_seen) s.m.violations_c1 += 1;
                const a = s.findAct(c.id) orelse return;
                if (!a.posted) {
                    a.posted = true;
                    s.oracleStale(a, c.u.post);
                    s.m.posted_actions += 1;
                    if (s.obs_mark.get(a.planned_at) != null) {} // age recorded at plan time below
                }
                // host: re-check generation right before injecting (the posting-thread rule)
                if (c.gen != moonwake.moonwake_current_gen(s.e)) {
                    s.m.host_dropped_old_gen += 1;
                    return;
                }
                try s.execute(a, c.u.post);
                try s.deliver(5 * ms, .{ .t = 0, .ev = .{ .kind = abi.Ev.action_result, .u = .{ .result = .{ .action_id = c.id, .ok = 1 } } } });
            },
            abi.Cmd.confirm_request => try s.confirm_queue.append(s.gpa, .{ .id = c.id, .t = s.t + 800 * ms }),
            abi.Cmd.reject => {
                if (c.u.reject.reason == abi.RejectReason.stale) s.m.rejected_stale += 1 else s.m.rejected_other += 1;
                s.removeAct(c.id);
            },
            abi.Cmd.action_done => s.removeAct(c.id),
            else => {},
        }
    }

    fn removeAct(s: *Sim, id: u64) void {
        for (s.acts.items, 0..) |a, i| if (a.id == id) {
            _ = s.acts.orderedRemove(i);
            return;
        };
    }

    fn elAt(s: *Sim, x: i32, y: i32) ?usize {
        var i = s.n_els;
        while (i > 0) { // topmost = last added
            i -= 1;
            const el = &s.els[i];
            if (el.alive and x >= el.frame.x and y >= el.frame.y and x < el.frame.x + el.frame.w and y < el.frame.y + el.frame.h) return i;
        }
        return null;
    }

    fn execute(s: *Sim, a: *PendingAct, p: abi.Post) !void {
        if (p.kind == abi.ActionKind.type_text) {
            const fi = s.focused_field orelse return;
            const el = &s.els[fi];
            const add = p.text.slice();
            const room = el.text.len - el.text_len;
            const k = @min(add.len, room);
            @memcpy(el.text[el.text_len..][0..k], add[0..k]);
            el.text_len += @intCast(k);
            el.changed_t = s.t;
            if (el.text_len > 48) el.text_len = 0;
            try s.addDamage(.{ .x = el.frame.x + 4, .y = el.frame.y + 4, .w = 400, .h = 20 });
            try s.deliver(s.rnd().intRangeAtMost(u64, 5, 30) * ms, s.axUpsertEv(el));
            return;
        }
        const hit = s.elAt(p.x, p.y);
        // ground truth: did the input land on the element the model meant?
        const hit_id: u64 = if (hit) |h| s.els[h].id else 0;
        if (hit_id != a.intended) s.m.gt_wrong_target += 1;
        if (hit) |h| {
            const el = &s.els[h];
            if (p.kind == abi.ActionKind.scroll) {
                try s.addDamage(.{ .x = 220, .y = 60, .w = 360, .h = 800 });
                for (s.els[0..s.n_els], 0..) |*x, i| if (x.kind == .label and x.alive) {
                    x.value +%= 1;
                    x.changed_t = s.t;
                    try s.deliver(s.rnd().intRangeAtMost(u64, 10, 40) * ms, s.axUpsertEv(&s.els[i]));
                };
                return;
            }
            el.value +%= 1;
            if (el.kind == .field) s.focused_field = h;
            // app reacts after 50-150 ms: that is when the change becomes visible (pixels and AX)
            const d = s.rnd().intRangeAtMost(u64, 50, 150) * ms;
            el.changed_t = s.t + d;
            try s.deliver(d, s.axUpsertEv(el));
            var dmg: Delivery = .{ .t = 0, .ev = .{ .kind = abi.Ev.frame, .u = .{ .frame = .{ .n_rects = 1 } } } };
            dmg.rects[0] = el.frame;
            try s.deliver(d, dmg);
        }
    }

    fn snapshot(s: *Sim, seq: u64, gen: u32) Belief {
        var b: Belief = .{ .seq = seq, .gen = gen, .feed_mark = s.feed_counter, .t = s.t, .els = undefined, .n = s.n_els };
        @memcpy(b.els[0..s.n_els], s.els[0..s.n_els]);
        return b;
    }

    // ------------------------------------------------------------- model

    fn modelTick(s: *Sim) !void {
        if (s.mode == .baseline and s.t >= s.next_baseline) {
            // baseline: a keyframe every second, regardless of change
            s.next_baseline = s.t + sec;
            var st: abi.Stats = .{};
            _ = moonwake.moonwake_stats(s.e, &st);
            try s.obs_mark.put(st.seq, s.feed_counter);
            s.latest_obs = s.snapshot(st.seq, moonwake.moonwake_current_gen(s.e));
            s.m.observations_delivered += 1;
            s.m.vision_tokens += keyframe_tokens_baseline;
            // the keyframe shows everything: clear the staleness oracle accounting
            for (0..TX * TY) |i| if (s.tile_first_t[i] != 0) {
                try s.m.staleness.add(s.gpa, (s.t - @max(s.tile_first_t[i], s.last_resume_t)) / ms);
                try s.m.staleness_engine.add(s.gpa, (s.t - @max(s.tile_fed_t[i], s.last_resume_t)) / ms);
                s.tile_first_t[i] = 0;
                s.tile_fed_t[i] = 0;
            };
        }
        if (s.model_belief) |b| {
            if (s.t < s.model_busy_until) return;
            s.model_belief = null;
            try s.decide(&b);
        }
        if (s.model_belief == null and s.t >= s.model_busy_until) {
            if (s.latest_obs) |o| {
                s.latest_obs = null;
                if (s.ack == .consumed and s.mode == .event)
                    try s.deliver(40 * ms, .{ .t = 0, .ev = .{ .kind = abi.Ev.obs_ack, .u = .{ .ack = .{ .obs_id = s.latest_obs_id } } } });
                s.model_belief = o;
                s.model_busy_until = s.t + s.rnd().intRangeAtMost(u64, 600, 1500) * ms;
                s.m.inferences += 1;
            }
        }
    }

    fn propose(s: *Sim, b: *const Belief, kind: u32, x: i32, y: i32, target: u64, intended: u64, risk: u32, text: []const u8) !void {
        const id = s.action_seq;
        s.action_seq += 1;
        var d: Delivery = .{ .t = 0, .ev = .{ .kind = abi.Ev.action_propose, .u = .{ .propose = .{
            .action_id = id,
            .gen = b.gen,
            .planned_at = b.seq,
            .kind = kind,
            .x = x,
            .y = y,
            .target = target,
            .risk = risk,
            .text = .{ .ptr = null, .len = @intCast(text.len) },
        } } } };
        @memcpy(d.text[0..text.len], text);
        try s.acts.append(s.gpa, .{ .id = id, .target = target, .intended = intended, .planned_at = b.seq });
        s.m.proposed += 1;
        try s.m.action_age.add(s.gpa, (s.t + 50 * ms - b.t) / ms);
        try s.deliver(50 * ms, d);
    }

    fn decide(s: *Sim, b: *const Belief) !void {
        if (s.rnd().intRangeAtMost(u8, 0, 9) >= 6) return; // 40%: just watch
        var buttons: [max_els]usize = undefined;
        var nb: usize = 0;
        for (b.els[0..b.n], 0..) |el, i| if (el.alive and el.kind == .button) {
            buttons[nb] = i;
            nb += 1;
        };
        if (nb == 0) return;
        const pick = b.els[buttons[s.rnd().uintLessThan(usize, nb)]];
        const cx = pick.frame.x + @divTrunc(pick.frame.w, 2);
        const cy = pick.frame.y + @divTrunc(pick.frame.h, 2);
        const use_ax = s.rnd().boolean();
        switch (s.rnd().intRangeAtMost(u8, 0, 9)) {
            // `intended` is what the model's own picture shows at the point (an occluded pick is a model error,
            // not staleness, and is not counted against the engine)
            0...4 => try s.propose(b, abi.ActionKind.click, cx, cy, if (use_ax) pick.id else 0, s.elAtBelief(b, cx, cy), 0, ""),
            5...7 => {
                const f = b.els[s.focused_field.?];
                try s.propose(b, abi.ActionKind.click, f.frame.x + 20, f.frame.y + 10, if (use_ax) f.id else 0, s.elAtBelief(b, f.frame.x + 20, f.frame.y + 10), 0, "");
                try s.propose(b, abi.ActionKind.type_text, 0, 0, 0, 0, 0, "hello from the simulated model, again");
            },
            8 => try s.propose(b, abi.ActionKind.click, cx, cy, pick.id, s.elAtBelief(b, cx, cy), 3, ""),
            else => try s.propose(b, abi.ActionKind.scroll, 400, 400, 0, s.elAtBelief(b, 400, 400), 0, ""),
        }
    }

    fn elAtBelief(_: *Sim, b: *const Belief, x: i32, y: i32) u64 {
        var i = b.n;
        while (i > 0) {
            i -= 1;
            const el = b.els[i];
            if (el.alive and x >= el.frame.x and y >= el.frame.y and x < el.frame.x + el.frame.w and y < el.frame.y + el.frame.h) return el.id;
        }
        return 0;
    }

    // ------------------------------------------------------------- world + human

    fn worldFrame(s: *Sim) !void {
        const r = s.rnd();
        // clock: once per second
        if (s.clock_period != 0 and s.t % s.clock_period < frame_period) {
            const ci = s.clock_idx;
            s.els[ci].value +%= 1;
            try s.elChanged(ci, null);
        }
        // caret blink in the focused field (pixel-only change)
        if (s.focused_field) |fi| if (s.t % (530 * ms) < frame_period) {
            const f = s.els[fi].frame;
            try s.addDamage(.{ .x = f.x + 6 + @as(i32, s.els[fi].text_len) * 8, .y = f.y + 6, .w = 2, .h = 18 });
        };
        // spinner (loading)
        if (s.spinner_until == 0 and r.intRangeAtMost(u32, 0, 3000) == 0) s.spinner_until = s.t + r.intRangeAtMost(u64, 500, 3000) * ms;
        if (s.spinner_until != 0) {
            try s.addDamage(.{ .x = 700, .y = 420, .w = 24, .h = 24 });
            if (s.t >= s.spinner_until) s.spinner_until = 0;
        }
        // notifications: appear, then disappear after 4 s
        if (s.notif_idx == null and s.n_els < max_els and r.intRangeAtMost(u32, 0, 2800) == 0) {
            const i = s.addEl(.notification, .{ .x = 1080, .y = 50, .w = 340, .h = 80 });
            s.notif_idx = i;
            s.notif_until = s.t + 4 * sec;
            try s.elChanged(i, null);
        }
        if (s.notif_idx) |i| if (s.t >= s.notif_until) {
            s.els[i].alive = false;
            s.els[i].changed_t = s.t;
            try s.addDamage(s.els[i].frame);
            try s.deliver(r.intRangeAtMost(u64, 0, 20) * ms, .{ .t = 0, .ev = .{ .kind = abi.Ev.ax_remove, .u = .{ .ax_id = .{ .id = s.els[i].id } } } });
            s.notif_idx = null;
            if (i == s.n_els - 1 and s.els[s.n_els - 1].kind == .notification) {} // keep slot (ids are unique)
        };
        // layout shift: a random button moves
        if (r.intRangeAtMost(u32, 0, 1875) == 0) {
            var tries: usize = 0;
            while (tries < 10) : (tries += 1) {
                const i = r.uintLessThan(usize, s.n_els);
                if (s.els[i].kind != .button or !s.els[i].alive) continue;
                const old = s.els[i].frame;
                s.els[i].frame.x = std.math.clamp(old.x + r.intRangeAtMost(i32, -60, 60), 0, W - old.w);
                s.els[i].frame.y = std.math.clamp(old.y + r.intRangeAtMost(i32, -20, 20), 0, H - old.h);
                try s.elChanged(i, old);
                break;
            }
        }
    }

    fn humanTick(s: *Sim) !void {
        const r = s.rnd();
        // takeover attempts: mean every 90 s
        if (!s.taken_over and r.intRangeAtMost(u32, 0, 22_500) == 0) {
            try s.feedEv(.{ .kind = abi.Ev.user_input, .u = .{ .input = .{ .x = 10, .y = 10 } } });
            s.m.takeovers += 1;
        }
        if (s.taken_over and s.resume_at == 0) s.resume_at = s.t + r.intRangeAtMost(u64, 2000, 5000) * ms;
        if (s.taken_over and s.resume_at != 0 and s.t >= s.resume_at) {
            s.taken_over = false;
            s.resume_at = 0;
            try s.feedEv(.{ .kind = abi.Ev.resume_agent, .u = .{ .session = .{} } });
            s.last_resume_t = s.t;
        }
        // async cancel from "another thread": mean every 120 s
        if (r.intRangeAtMost(u32, 0, 30_000) == 0) {
            if (s.rec) |*rc| try rc.cancel();
            _ = moonwake.moonwake_cancel(s.e);
            s.m.async_cancels += 1;
            s.deadline = s.t;
        }
        // confirmations: 80% approve after 800 ms
        var i: usize = 0;
        while (i < s.confirm_queue.items.len) {
            const q = s.confirm_queue.items[i];
            if (s.t >= q.t) {
                _ = s.confirm_queue.orderedRemove(i);
                try s.feedEv(.{ .kind = abi.Ev.confirm, .u = .{ .confirm = .{ .action_id = q.id, .approved = @intFromBool(r.intRangeAtMost(u8, 0, 9) < 8) } } });
            } else i += 1;
        }
        // adversarial noise: junk events, unknown acks/results
        if (s.adversarial and r.intRangeAtMost(u8, 0, 49) == 0) {
            var junk: abi.Event = .{ .kind = r.intRangeAtMost(u32, 0, 20), .u = undefined };
            r.bytes(std.mem.asBytes(&junk.u));
            switch (junk.kind) {
                abi.Ev.frame => junk.u.frame.rects = null,
                abi.Ev.ax_upsert => {
                    junk.u.ax.label = .{};
                    junk.u.ax.value = .{};
                    junk.u.ax.id = r.intRangeAtMost(u64, 10_000, 20_000); // never collides with sim ids
                    // A host that falsely claims `authoritative` defeats AX cover by contract; that case is measured
                    // separately (--lying-ax) instead of being mixed into ordering/malformation adversity.
                    if (!s.lying_ax) junk.u.ax.flags &= ~abi.AxFlag.authoritative;
                },
                abi.Ev.ax_remove => junk.u.ax_id.id = r.intRangeAtMost(u64, 10_000, 20_000),
                abi.Ev.action_propose => junk.u.propose.text = .{},
                abi.Ev.user_input, abi.Ev.resume_agent, abi.Ev.session, abi.Ev.cancel, abi.Ev.ax_reset => junk.kind = abi.Ev.obs_ack,
                else => {},
            }
            try s.feedEv(junk);
        }
    }

    // ------------------------------------------------------------- main loop

    fn run(s: *Sim, duration: u64) !void {
        try s.feedEv(.{ .kind = abi.Ev.session, .u = .{ .session = .{ .active = 1 } } });
        for (0..s.n_els) |i| try s.deliver(0, s.axUpsertEv(&s.els[i]));
        const end = s.t + duration;
        while (s.t < end) : (s.t += step) {
            if (s.t % frame_period == 0) try s.worldFrame();
            try s.humanTick();
            // due deliveries (AX notifications, results, acks, proposals)
            while (s.deliveries.items.len > 0 and s.deliveries.items[0].t <= s.t) {
                var d = s.deliveries.orderedRemove(0);
                try s.feedOne(&d);
            }
            try s.captureTick();
            if (s.t >= s.deadline) try s.pollEngine();
            try s.modelTick();
        }
    }
};

fn report(s: *Sim, w: *std.Io.Writer, minutes: f64, label: []const u8) !void {
    var st: abi.Stats = .{};
    _ = moonwake.moonwake_stats(s.e, &st);
    const m = &s.m;
    try w.print(
        \\{{"run":"{s}","mode":"{s}","ack":"{s}","flags":{d},"ax_cover":{},"clock_ms":{d},"adversarial":{},"lying_ax":{},"sim_minutes":{d:.1},"events":{d},"feeds":{d},"polls":{d},"polls_empty":{d},
        \\"observations":{d},"superseded":{d},"inferences":{d},"vision_tokens":{d},"vision_tokens_per_min":{d:.0},
        \\"proposed":{d},"posted":{d},"rejected_stale":{d},"rejected_other":{d},"gt_wrong_target":{d},"host_dropped_old_gen":{d},
    , .{
        label,                    @tagName(s.mode),     @tagName(s.ack), s.cfg.flags, s.cfg.flags & abi.ConfigFlag.no_ax_cover == 0, s.clock_period / ms, s.adversarial, s.lying_ax,     minutes,           m.events,          m.feeds,    m.polls, m.polls_empty,
        m.observations_delivered, m.superseded, m.inferences,         m.vision_tokens,   @as(f64, @floatFromInt(m.vision_tokens)) / minutes,
        m.proposed,               m.posted_actions,     m.rejected_stale,  m.rejected_other,  m.gt_wrong_target, m.host_dropped_old_gen,
    });
    try w.print(
        \\"takeovers":{d},"async_cancels":{d},
        \\"staleness_ms_p50":{d},"staleness_ms_p95":{d},"staleness_ms_p99":{d},"staleness_ms_max":{d},
        \\"engine_staleness_ms_p50":{d},"engine_staleness_ms_p95":{d},"engine_staleness_ms_p99":{d},
        \\"plan_age_ms_p50":{d},"plan_age_ms_p95":{d},
        \\"violations":{{"C1":{d},"C3":{d},"C6":{d},"C7":{d}}},"engine_memory":{d},"engine_events_invalid":{d},"subsumed_tiles":{d},
        \\"engine_observations":{d},"obs_lost":{d},"actions_stale":{d},"rejects_dropped":{d},"ax_overflow":{d},
        \\"hash":"{x:0>16}","commands":{d}}}
        \\
    , .{
        m.takeovers,           m.async_cancels,
        m.staleness.pct(0.5),  m.staleness.pct(0.95), m.staleness.pct(0.99), m.staleness.pct(1.0),
        m.staleness_engine.pct(0.5), m.staleness_engine.pct(0.95), m.staleness_engine.pct(0.99),
        m.action_age.pct(0.5), m.action_age.pct(0.95),
        m.violations_c1,       m.violations_c3,       m.violations_c6,       m.violations_c7, st.memory_used, st.events_invalid, st.obs_subsumed_tiles,
        st.observations,       st.obs_lost,           st.actions_stale,      st.rejects_dropped, st.ax_overflow,
        s.hasher.final(),      s.hasher.count,
    });
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var seed: u64 = 1;
    var minutes: f64 = 10;
    var mode: Mode = .event;
    var adversarial = false;
    var ack: Ack = .received;
    var flags: u32 = 0;
    var diag = false;
    var clock_ms: u64 = 1000;
    var lying = false;
    var trace_path: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--seed")) {
            i += 1;
            seed = try std.fmt.parseInt(u64, args[i], 10);
        } else if (std.mem.eql(u8, a, "--minutes")) {
            i += 1;
            minutes = try std.fmt.parseFloat(f64, args[i]);
        } else if (std.mem.eql(u8, a, "--mode")) {
            i += 1;
            mode = std.meta.stringToEnum(Mode, args[i]) orelse return error.BadMode;
        } else if (std.mem.eql(u8, a, "--ack")) {
            i += 1;
            ack = std.meta.stringToEnum(Ack, args[i]) orelse return error.BadAck;
        } else if (std.mem.eql(u8, a, "--clock-ms")) {
            i += 1;
            clock_ms = try std.fmt.parseInt(u64, args[i], 10);
        } else if (std.mem.eql(u8, a, "--lying-ax")) {
            lying = true;
        } else if (std.mem.eql(u8, a, "--diag")) {
            diag = true;
        } else if (std.mem.eql(u8, a, "--no-ax-cover")) {
            flags |= abi.ConfigFlag.no_ax_cover;
        } else if (std.mem.eql(u8, a, "--profile")) {
            // p1a: the revision 1 engine configuration (trusted AX, revision 1 scheduler): must reproduce the frozen
            // baseline's command-stream hashes. untrusted: revision 1 scheduler, untrusted AX (revision-2 default).
            // v2: revision 2 scheduler + untrusted AX. v2trust: revision 2 scheduler + trusted AX.
            i += 1;
            const pr = args[i];
            if (std.mem.eql(u8, pr, "p1a")) flags |= abi.ConfigFlag.trust_ax
            else if (std.mem.eql(u8, pr, "untrusted")) {}
            else if (std.mem.eql(u8, pr, "v2")) flags |= abi.ConfigFlag.sched_v2
            else if (std.mem.eql(u8, pr, "v2trust")) flags |= abi.ConfigFlag.sched_v2 | abi.ConfigFlag.trust_ax
            else return error.BadProfile;
        } else if (std.mem.eql(u8, a, "--flags")) {
            i += 1; // raw ConfigFlag bits (ablation)
            flags |= try std.fmt.parseInt(u32, args[i], 0);
        } else if (std.mem.eql(u8, a, "--adversarial")) {
            adversarial = true;
        } else if (std.mem.eql(u8, a, "--trace")) {
            i += 1;
            trace_path = args[i];
        } else return error.UnknownArg;
    }
    const s = try Sim.init(gpa, seed, mode, adversarial, trace_path != null, flags);
    defer s.deinit();
    s.ack = ack;
    s.diag = diag;
    s.lying_ax = lying;
    s.clock_period = clock_ms * ms;
    const t0 = std.Io.Timestamp.now(io, .awake).nanoseconds;
    try s.run(@intFromFloat(minutes * 60 * @as(f64, @floatFromInt(sec))));
    const wall_ms = @divTrunc(std.Io.Timestamp.now(io, .awake).nanoseconds - t0, 1_000_000);
    var buf: [4096]u8 = undefined;
    var fw: std.Io.File.Writer = .init(.stdout(), io, &buf);
    var label_buf: [64]u8 = undefined;
    const label = try std.fmt.bufPrint(&label_buf, "seed{d}_wall{d}ms", .{ seed, wall_ms });
    try report(s, &fw.interface, minutes, label);
    try fw.interface.flush();
    if (trace_path) |p| {
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = s.rec.?.buf.items });
    }
    const v = s.m.violations_c1 + s.m.violations_c3 + s.m.violations_c6 + s.m.violations_c7;
    if (v != 0) std.process.exit(1);
}
