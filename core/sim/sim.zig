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
const sim_world = @import("sim_world.zig");
const sim_drive = @import("sim_drive.zig");
pub const Engine = moonwake.engine.Engine;

pub const ms: u64 = 1_000_000;
pub const sec: u64 = 1000 * ms;
pub const step: u64 = 4 * ms; // simulation clock resolution
pub const frame_period: u64 = 16 * ms; // world/display refresh
pub const W: i32 = 1440;
pub const H: i32 = 900;
pub const TILE: i32 = 32;
pub const TX: usize = (W + TILE - 1) / TILE;
pub const TY: usize = (H + TILE - 1) / TILE;
pub const keyframe_tokens_baseline: u64 = 1550; // 1440x900 under a 1568-token cap (BENCHMARKS B0-4)

pub const Kind = enum { button, field, label, clock, notification };

pub const El = struct {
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

pub const Delivery = struct {
    t: u64,
    ev: abi.Event,
    // owned payload storage for pointers inside ev
    rects: [2]abi.Rect = undefined,
    label: [64]u8 = undefined,
    value: [80]u8 = undefined,
    text: [64]u8 = undefined,
};

pub const Belief = struct { seq: u64, gen: u32, feed_mark: u64, t: u64, els: [max_els]El, n: usize };
pub const max_els = 96;

pub const PendingAct = struct {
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
    pub fn add(h: *Hist, gpa: std.mem.Allocator, x: u64) !void {
        h.seen += 1;
        h.max = @max(h.max, x);
        if (h.v.items.len < cap) return h.v.append(gpa, x);
        const j = h.prng.random().uintLessThan(u64, h.seen);
        if (j < cap) h.v.items[@intCast(j)] = x;
    }
    pub fn pct(h: *Hist, p: f64) u64 {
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

pub const Sim = struct {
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

    pub fn rnd(s: *Sim) std.Random {
        return s.prng.random();
    }

    pub fn init(gpa: std.mem.Allocator, seed: u64, mode: Mode, adversarial: bool, record: bool, flags: u32) !*Sim {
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

    pub fn deinit(s: *Sim) void {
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

    // Members implemented in part files; call sites are unchanged.
    pub const addEl = sim_world.addEl;
    pub const buildWorld = sim_world.buildWorld;
    pub const deliver = sim_world.deliver;
    pub const axUpsertEv = sim_world.axUpsertEv;
    pub const elChanged = sim_world.elChanged;
    pub const addDamage = sim_world.addDamage;
    pub const feedOne = sim_world.feedOne;
    pub const feedRaw = sim_world.feedRaw;
    pub const feedEv = sim_world.feedEv;
    pub const captureTick = sim_world.captureTick;
    pub const tileOf = sim_world.tileOf;
    pub const clip = sim_world.clip;
    pub const oracleDamage = sim_world.oracleDamage;
    pub const oracleFeed = sim_world.oracleFeed;
    pub const covered = sim_world.covered;
    pub const oracleObserve = sim_world.oracleObserve;
    pub const pieceDescribed = sim_world.pieceDescribed;
    pub const oracleStale = sim_world.oracleStale;
    pub const pollEngine = sim_drive.pollEngine;
    pub const findAct = sim_drive.findAct;
    pub const handle = sim_drive.handle;
    pub const removeAct = sim_drive.removeAct;
    pub const elAt = sim_drive.elAt;
    pub const execute = sim_drive.execute;
    pub const snapshot = sim_drive.snapshot;
    pub const modelTick = sim_drive.modelTick;
    pub const propose = sim_drive.propose;
    pub const decide = sim_drive.decide;
    pub const elAtBelief = sim_drive.elAtBelief;
    pub const worldFrame = sim_drive.worldFrame;
    pub const humanTick = sim_drive.humanTick;
    pub const run = sim_drive.run;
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
        label,                    @tagName(s.mode), @tagName(s.ack), s.cfg.flags,     s.cfg.flags & abi.ConfigFlag.no_ax_cover == 0,      s.clock_period / ms, s.adversarial,    s.lying_ax,       minutes,          m.events,          m.feeds,                m.polls, m.polls_empty,
        m.observations_delivered, m.superseded,     m.inferences,    m.vision_tokens, @as(f64, @floatFromInt(m.vision_tokens)) / minutes, m.proposed,          m.posted_actions, m.rejected_stale, m.rejected_other, m.gt_wrong_target, m.host_dropped_old_gen,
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
        m.takeovers,                  m.async_cancels,
        m.staleness.pct(0.5),         m.staleness.pct(0.95),
        m.staleness.pct(0.99),        m.staleness.pct(1.0),
        m.staleness_engine.pct(0.5),  m.staleness_engine.pct(0.95),
        m.staleness_engine.pct(0.99), m.action_age.pct(0.5),
        m.action_age.pct(0.95),       m.violations_c1,
        m.violations_c3,              m.violations_c6,
        m.violations_c7,              st.memory_used,
        st.events_invalid,            st.obs_subsumed_tiles,
        st.observations,              st.obs_lost,
        st.actions_stale,             st.rejects_dropped,
        st.ax_overflow,               s.hasher.final(),
        s.hasher.count,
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
            if (std.mem.eql(u8, pr, "p1a")) flags |= abi.ConfigFlag.trust_ax else if (std.mem.eql(u8, pr, "untrusted")) {} else if (std.mem.eql(u8, pr, "v2")) flags |= abi.ConfigFlag.sched_v2 else if (std.mem.eql(u8, pr, "v2trust")) flags |= abi.ConfigFlag.sched_v2 | abi.ConfigFlag.trust_ax else return error.BadProfile;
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

test {
    _ = sim_world;
    _ = sim_drive;
}
