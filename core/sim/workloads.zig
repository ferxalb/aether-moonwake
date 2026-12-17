//! Task-driven workload simulator. Independent of sim/sim.zig: its own world, host, AX fault model,
//! scripted model and ground truth. It answers a different question than sim.zig's oracles: not "did the engine
//! keep its invariants" but "did a model driven by the engine's observations see what its task needed, in time,
//! and act correctly" -- with every number measured against the simulated world (ground truth), and separately
//! against what the engine let the model see.
//!
//! Workloads (each has a background and a task the scripted model must perform):
//!   typing         type chunks into a field; each chunk is typed only after the previous one is seen on screen
//!   scrolling      scroll a list until a target row is visible, click it
//!   animation      60 fps animated banner; click "Continue" when it appears
//!   clock          1 Hz clock; click "Go" when a status label turns ready
//!   terminal       bursty terminal output; type the next command when the prompt returns
//!   compilation    progress bar + scrolling log; click Run on success, Fix on failure
//!   dialogs        click checklist items in order; modal dialogs interrupt and must be dismissed first
//!   notifications  4 s toasts carry a code that must be typed into a field
//!   focus          two overlapping windows swap focus every 0.3-3 s; click the next button of window A
//!   video          30 fps video region; click Reply when a chat message arrives
//!   unreliable_ax  copy a changing number from a label into a field, under AX faults (default --ax-fault mixed)
//!
//! The scripted model is deliberately simple and honest: it believes pixels it was shown over AX text, believes AX
//! text for anything it was not shown, keeps its belief between observations, and plans only from its belief.
//! It is not a language model; nothing here measures model accuracy.
//!
//! Usage: workloads --workload NAME [--seed N] [--minutes M] [--mode event|baseline] [--profile p1a|untrusted|v2|
//!        v2trust] [--flags N] [--interests] [--ax-fault none|drop|delay|contradict|mislead|mixed] [--ax-fault-rate R]
const std = @import("std");
const moonwake = @import("moonwake");
const abi = moonwake.abi;
const workloads_world = @import("workloads_world.zig");
const workloads_frame = @import("workloads_frame.zig");
const workloads_check = @import("workloads_check.zig");
const workloads_model = @import("workloads_model.zig");
const Engine = moonwake.engine.Engine;

pub const ms: u64 = 1_000_000;
pub const sec: u64 = 1000 * ms;
pub const step: u64 = 4 * ms;
pub const frame_period: u64 = 16 * ms;
pub const W: i32 = 1440;
pub const H: i32 = 900;
pub const TILE: i32 = 32;
pub const TX: usize = (W + TILE - 1) / TILE;
pub const TY: usize = (H + TILE - 1) / TILE;
pub const keyframe_tokens_baseline: u64 = 1550;
pub const max_els = 64;
pub const step_timeout: u64 = 30 * sec;

const Workload = enum { typing, scrolling, animation, clock, terminal, compilation, dialogs, notifications, focus, video, unreliable_ax };
pub const Fault = enum { none, drop, delay, contradict, mislead, mixed };
const Mode = enum { event, baseline };
pub const Kind = enum(u32) { button = 1, label, field, status, progress, term, toast, dialog, clock, window };

const El = struct {
    id: u64,
    kind: Kind,
    frame: abi.Rect,
    value: u64 = 0,
    alive: bool = true,
    z: u32 = 0,
    pub fn auth(el: *const El) bool {
        return switch (el.kind) {
            .label, .field, .status, .progress, .term, .toast, .clock => true,
            else => false,
        };
    }
};

/// What the engine was told about an element (ground truth for "was the AX description true").
const Told = struct { frame: abi.Rect = .{}, value: u64 = 0, alive: bool = false, known: bool = false };

/// The model's belief about one element.
pub const Bel = struct {
    known: bool = false,
    alive: bool = false,
    frame: abi.Rect = .{},
    value: u64 = 0,
    occluded: bool = false,
    from_px: bool = false,
};

pub const Delivery = struct {
    t: u64,
    ev: abi.Event,
    label: [32]u8 = undefined,
    value: [32]u8 = undefined,
    text: [32]u8 = undefined,
    rect: [1]abi.Rect = undefined,
    /// The host reads the element's attributes when it handles the notification (as AX hosts do), not when the
    /// change happened: a live upsert is rebuilt from the world at delivery. Contradicting upserts are not live.
    live: bool = false,
};

const Hist = struct {
    v: std.ArrayList(u64) = .empty,
    pub fn add(h: *Hist, gpa: std.mem.Allocator, x: u64) !void {
        try h.v.append(gpa, x);
    }
    pub fn pct(h: *Hist, p: f64) u64 {
        if (h.v.items.len == 0) return 0;
        std.mem.sort(u64, h.v.items, {}, std.sort.asc(u64));
        if (p >= 1.0) return h.v.items[h.v.items.len - 1];
        const i: usize = @intFromFloat(@as(f64, @floatFromInt(h.v.items.len - 1)) * p);
        return h.v.items[i];
    }
};

const Metrics = struct {
    observations: u64 = 0,
    inferences: u64 = 0,
    tokens: u64 = 0,
    frames_fed: u64 = 0,
    proposed: u64 = 0,
    posted: u64 = 0,
    rej_stale: u64 = 0,
    rej_no_effect: u64 = 0,
    rej_other: u64 = 0,
    effects_missing: u64 = 0,
    gt_wrong_target: u64 = 0,
    false_actions: u64 = 0, // executed task responses that were wrong for the world's state
    steps: u64 = 0,
    missed: u64 = 0, // facts that expired (or timed out) before the model ever believed them
    ax_belief_mismatch: u64 = 0, // element beliefs taken from AX text that disagreed with the world (lies and lag)
    takeovers: u64 = 0,
    requests: u64 = 0, // keyframes the model asked for (nothing new 3 s after acting)
    c1: u64 = 0,
    engine_ns: u64 = 0,
    e3: Hist = .{}, // historical E3: world change of an undescribed tile -> observed in pixels (ms)
    e3_task: Hist = .{}, // same, excluding tiles of the workload's declared noise sources
    e3_ax: Hist = .{}, // world change of a described tile -> first observation after which it was described (ms)
    fact: Hist = .{}, // task fact true in the world -> model belief true, at observation (ms)
    step_lat: Hist = .{}, // task fact true -> correct response executed (ms)
    censored: u64 = 0, // tiles still unobserved at the end (their age is in e3)
};

pub const Sim = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    prng: std.Random.DefaultPrng,
    wl: Workload,
    mode: Mode,
    fault: Fault,
    fault_rate: f64,
    interests: bool,
    cfg: abi.Config,
    mem: []align(64) u8,
    e: *Engine,
    t: u64 = 10 * sec,
    m: Metrics = .{},

    els: [max_els]El = undefined,
    told: [max_els]Told = @splat(.{}),
    n: usize = 0,
    next_id: u64 = 1,
    next_z: u32 = 1,
    focus_field: ?usize = null,

    // workload state
    w: struct {
        a: usize = 0, // primary task element (field / list origin / status / terminal / ...)
        b: usize = 0, // response element(s)
        c: usize = 0,
        d: usize = 0,
        k: u64 = 0, // counter (chunk, row, item, code)
        target: u64 = 0,
        offset: u64 = 0,
        burst_until: u64 = 0,
        next_line: u64 = 0,
        next_event: u64 = 0,
        build_end: u64 = 0,
        build_start: u64 = 0,
        dialog: ?usize = null,
        dialog_ok: usize = 0,
        win_b: usize = 0,
        fake: u64 = 0, // misleading AX container id (not a world element)
        fake_next: u64 = 0,
    } = .{},
    noise: [4]abi.Rect = @splat(.{}),
    n_noise: usize = 0,

    // the task fact currently true in the world
    fact_on: bool = false,
    fact_t: u64 = 0,
    fact_seen: bool = false,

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
    last_resume_t: u64 = 0,
    acts: std.ArrayList(Act) = .empty,
    action_seq: u64 = 1,
    axbuf: []u8 = &.{},

    // model
    bel: [max_els]Bel = @splat(.{}),
    latest_seq: u64 = 0,
    have_obs: bool = false,
    busy_until: u64 = 0,
    thinking: bool = false,
    plan_seq: u64 = 0,
    plan_gen: u32 = 0,
    plan_bel: [max_els]Bel = @splat(.{}),
    next_baseline: u64 = 0,
    sent_interests: bool = false,
    typed: u64 = 0, // what the model last typed (its own memory, not perception)
    latest_t: u64 = 0, // when the latest observation was emitted
    wait_after: u64 = 0, // the model does not plan from observations emitted before this (its last action executed)
    in_flight: u32 = 0, // actions the model proposed that have not executed or been rejected yet
    diag: bool = false,

    // ground truth staleness
    world_t: [TX * TY]u64 = @splat(0),
    noise_tile: [TX * TY]bool = @splat(false),
    // sources of a tile's pending damage (up to two): element index + 1; 0 = not an element's own drawing
    // (canvas, a removal revealing what is below); mixed = more than two sources
    dmg_src: [TX * TY][2]u16 = @splat(.{ 0, 0 }),

    cur_src: u16 = 0,

    pub const Act = struct { id: u64, intended: u64, response: bool };

    pub fn rnd(s: *Sim) std.Random {
        return s.prng.random();
    }

    pub fn init(gpa: std.mem.Allocator, io: std.Io, seed: u64, wl: Workload, mode: Mode, fault: Fault, rate: f64, interests: bool, flags: u32) !*Sim {
        const s = try gpa.create(Sim);
        var cfg: abi.Config = .{};
        cfg.max_elements = 256;
        cfg.flags = flags;
        const size = moonwake.moonwake_memory_size(&cfg);
        if (size == 0) return error.Config;
        const mem = try gpa.alignedAlloc(u8, .@"64", size);
        var eng: ?*Engine = null;
        if (moonwake.moonwake_create(&cfg, mem.ptr, mem.len, &eng) != .ok) return error.Create;
        s.* = .{ .gpa = gpa, .io = io, .prng = .init(seed ^ 0x9e3779b97f4a7c15), .wl = wl, .mode = mode, .fault = fault, .fault_rate = rate, .interests = interests, .cfg = cfg, .mem = mem, .e = eng.? };
        s.axbuf = try gpa.alloc(u8, 1 << 16);
        try s.build();
        return s;
    }

    pub fn deinit(s: *Sim) void {
        s.deliveries.deinit(s.gpa);
        s.damage.deinit(s.gpa);
        s.acts.deinit(s.gpa);
        inline for (.{ &s.m.e3, &s.m.e3_ax, &s.m.e3_task, &s.m.fact, &s.m.step_lat }) |h| h.v.deinit(s.gpa);
        s.gpa.free(s.axbuf);
        s.gpa.free(s.mem);
        s.gpa.destroy(s);
    }

    // ------------------------------------------------------------- world construction

    // Members implemented in part files; call sites are unchanged.
    pub const add = workloads_world.add;
    pub const noiseRegion = workloads_world.noiseRegion;
    pub const build = workloads_world.build;
    pub const faulty = workloads_world.faulty;
    pub const deliver = workloads_world.deliver;
    pub const upsertEv = workloads_world.upsertEv;
    pub const axNotify = workloads_world.axNotify;
    pub const forTiles = workloads_world.forTiles;
    pub const clip = workloads_world.clip;
    pub const addDamage = workloads_world.addDamage;
    pub const mixed = workloads_world.mixed;
    pub const changed = workloads_world.changed;
    pub const setValue = workloads_world.setValue;
    pub const setAlive = workloads_world.setAlive;
    pub const factOn = workloads_world.factOn;
    pub const factDone = workloads_world.factDone;
    pub const factMissed = workloads_world.factMissed;
    pub const startBuild = workloads_world.startBuild;
    pub const topAt = workloads_frame.topAt;
    pub const worldFrame = workloads_frame.worldFrame;
    pub const prompt = workloads_frame.prompt;
    pub const feed = workloads_frame.feed;
    pub const feedEv = workloads_frame.feedEv;
    pub const feedDelivery = workloads_frame.feedDelivery;
    pub const idx = workloads_frame.idx;
    pub const noteTold = workloads_frame.noteTold;
    pub const parseV = workloads_frame.parseV;
    pub const captureTick = workloads_frame.captureTick;
    pub const poll = workloads_frame.poll;
    pub const findAct = workloads_check.findAct;
    pub const handle = workloads_check.handle;
    pub const execute = workloads_check.execute;
    pub const respond = workloads_check.respond;
    pub const checkTyped = workloads_check.checkTyped;
    pub const checkClick = workloads_check.checkClick;
    pub const visible = workloads_check.visible;
    pub const center = workloads_check.center;
    pub const observe = workloads_check.observe;
    pub const groundTruthStaleness = workloads_check.groundTruthStaleness;
    pub const sample = workloads_check.sample;
    pub const describedTile = workloads_model.describedTile;
    pub const describedBy = workloads_model.describedBy;
    pub const Plan = workloads_model.Plan;
    pub const sees = workloads_model.sees;
    pub const decide = workloads_model.decide;
    pub const typedLast = workloads_model.typedLast;
    pub const factCheck = workloads_model.factCheck;
    pub const modelTick = workloads_model.modelTick;
    pub const declareInterests = workloads_model.declareInterests;
    pub const interest = workloads_model.interest;
    pub const act = workloads_model.act;
    pub const humanTick = workloads_model.humanTick;
    pub const run = workloads_model.run;
};

fn report(s: *Sim, w: *std.Io.Writer, minutes: f64, profile: []const u8, seed: u64) !void {
    var st: abi.Stats = .{};
    _ = moonwake.moonwake_stats(s.e, &st);
    const m = &s.m;
    const per = struct {
        fn f(x: u64, mn: f64) f64 {
            return @as(f64, @floatFromInt(x)) / mn;
        }
    }.f;
    try w.print("{{\"workload\":\"{s}\",\"profile\":\"{s}\",\"mode\":\"{s}\",\"seed\":{d},\"flags\":{d},\"interests\":{},\"ax_fault\":\"{s}\",\"ax_fault_rate\":{d:.2},\"minutes\":{d:.1},", .{
        @tagName(s.wl), profile, @tagName(s.mode), seed, s.cfg.flags, s.interests, @tagName(s.fault), s.fault_rate, minutes,
    });
    try w.print("\"obs_per_min\":{d:.1},\"inferences_per_min\":{d:.1},\"tokens_per_min\":{d:.0},\"frames_per_min\":{d:.0},\"steps\":{d},\"steps_per_min\":{d:.2},\"missed_facts\":{d},\"false_actions\":{d},\"gt_wrong_target\":{d},\"ax_belief_mismatch\":{d},", .{
        per(m.observations, minutes), per(m.inferences, minutes), per(m.tokens, minutes), per(m.frames_fed, minutes),
        m.steps,                      per(m.steps, minutes),      m.missed,               m.false_actions,
        m.gt_wrong_target,            m.ax_belief_mismatch,
    });
    try w.print("\"proposed\":{d},\"posted\":{d},\"rej_stale\":{d},\"rej_no_effect\":{d},\"rej_other\":{d},\"effects_missing\":{d},\"c1\":{d},\"takeovers\":{d},\"model_requests\":{d},", .{
        m.proposed, m.posted, m.rej_stale, m.rej_no_effect, m.rej_other, m.effects_missing, m.c1, m.takeovers, m.requests,
    });
    try w.print("\"e3_p50\":{d},\"e3_p95\":{d},\"e3_p99\":{d},\"e3_max\":{d},\"e3_task_p95\":{d},\"e3_task_p99\":{d},\"e3_task_max\":{d},\"e3_censored\":{d},\"e3_n\":{d},\"fact_n\":{d},\"e3_ax_p95\":{d},\"e3_ax_max\":{d},", .{
        m.e3.pct(0.5), m.e3.pct(0.95), m.e3.pct(0.99), m.e3.pct(1.0), m.e3_task.pct(0.95), m.e3_task.pct(0.99), m.e3_task.pct(1.0), m.censored, m.e3.v.items.len, m.fact.v.items.len, m.e3_ax.pct(0.95), m.e3_ax.pct(1.0),
    });
    try w.print("\"fact_p50\":{d},\"fact_p95\":{d},\"fact_max\":{d},\"step_p50\":{d},\"step_p95\":{d},\"step_max\":{d},", .{
        m.fact.pct(0.5), m.fact.pct(0.95), m.fact.pct(1.0), m.step_lat.pct(0.5), m.step_lat.pct(0.95), m.step_lat.pct(1.0),
    });
    try w.print("\"engine_us_per_sim_s\":{d:.1},\"engine_memory\":{d},\"noise_changes\":{d},\"plan_holds\":{d},\"ax_strikes\":{d},\"ax_audits\":{d}}}\n", .{
        @as(f64, @floatFromInt(m.engine_ns)) / 1000.0 / (minutes * 60.0), st.memory_used, st.noise_changes, st.plan_holds, st.ax_strikes, st.ax_audits,
    });
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var seed: u64 = 1;
    var minutes: f64 = 10;
    var mode: Mode = .event;
    var wl: ?Workload = null;
    var flags: u32 = 0;
    var profile: []const u8 = "untrusted";
    var fault: ?Fault = null;
    var rate: f64 = 0.3;
    var interests = false;
    var diag = false;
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
        } else if (std.mem.eql(u8, a, "--workload")) {
            i += 1;
            wl = std.meta.stringToEnum(Workload, args[i]) orelse return error.BadWorkload;
        } else if (std.mem.eql(u8, a, "--ax-fault")) {
            i += 1;
            fault = std.meta.stringToEnum(Fault, args[i]) orelse return error.BadFault;
        } else if (std.mem.eql(u8, a, "--ax-fault-rate")) {
            i += 1;
            rate = try std.fmt.parseFloat(f64, args[i]);
        } else if (std.mem.eql(u8, a, "--diag")) {
            diag = true;
        } else if (std.mem.eql(u8, a, "--interests")) {
            interests = true;
        } else if (std.mem.eql(u8, a, "--profile")) {
            i += 1;
            profile = args[i];
            if (std.mem.eql(u8, profile, "p1a")) flags |= abi.ConfigFlag.trust_ax else if (std.mem.eql(u8, profile, "untrusted")) {} else if (std.mem.eql(u8, profile, "v2")) flags |= abi.ConfigFlag.sched_v2 else if (std.mem.eql(u8, profile, "v2trust")) flags |= abi.ConfigFlag.sched_v2 | abi.ConfigFlag.trust_ax else return error.BadProfile;
        } else if (std.mem.eql(u8, a, "--flags")) {
            i += 1;
            flags |= try std.fmt.parseInt(u32, args[i], 0);
        } else return error.UnknownArg;
    }
    const workload = wl orelse return error.MissingWorkload;
    const f = fault orelse if (workload == .unreliable_ax) Fault.mixed else Fault.none;
    if (workload == .unreliable_ax and fault == null) rate = 0.5;
    const s = try Sim.init(gpa, io, seed, workload, mode, f, rate, interests, flags);
    defer s.deinit();
    s.diag = diag;
    try s.run(@intFromFloat(minutes * 60 * @as(f64, @floatFromInt(sec))));
    var buf: [4096]u8 = undefined;
    var fw: std.Io.File.Writer = .init(.stdout(), io, &buf);
    if (diag) {
        var st: abi.Stats = .{};
        _ = moonwake.moonwake_stats(s.e, &st);
        std.debug.print("{any}\n", .{st});
        std.debug.print("verify={any} act_len={d} inflight={d} pending_first={d} foreign={d} urgent={d} noise={d} dirty={d} axv={d}/{d} now={d}\n", .{ s.e.verify, s.e.act_len, s.e.n_inflight, s.e.pending_first / ms, s.e.foreign_first / ms, s.e.urgent_first / ms, s.e.noise_first / ms, s.e.tiles.dirty_count, s.e.ax_change_ver, s.e.ax_sent_ver, s.t / ms });
    }
    try report(s, &fw.interface, minutes, if (mode == .baseline) "baseline_1fps" else profile, seed);
    try fw.interface.flush();
    if (s.m.c1 != 0) std.process.exit(1);
}

test {
    _ = workloads_world;
    _ = workloads_frame;
    _ = workloads_check;
    _ = workloads_model;
}
