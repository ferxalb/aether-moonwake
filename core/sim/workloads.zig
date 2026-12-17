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
const Engine = moonwake.engine.Engine;

const ms: u64 = 1_000_000;
const sec: u64 = 1000 * ms;
const step: u64 = 4 * ms;
const frame_period: u64 = 16 * ms;
const W: i32 = 1440;
const H: i32 = 900;
const TILE: i32 = 32;
const TX: usize = (W + TILE - 1) / TILE;
const TY: usize = (H + TILE - 1) / TILE;
const keyframe_tokens_baseline: u64 = 1550;
const max_els = 64;
const step_timeout: u64 = 30 * sec;

const Workload = enum { typing, scrolling, animation, clock, terminal, compilation, dialogs, notifications, focus, video, unreliable_ax };
const Fault = enum { none, drop, delay, contradict, mislead, mixed };
const Mode = enum { event, baseline };
const Kind = enum(u32) { button = 1, label, field, status, progress, term, toast, dialog, clock, window };

const El = struct {
    id: u64,
    kind: Kind,
    frame: abi.Rect,
    value: u64 = 0,
    alive: bool = true,
    z: u32 = 0,
    fn auth(el: *const El) bool {
        return switch (el.kind) {
            .label, .field, .status, .progress, .term, .toast, .clock => true,
            else => false,
        };
    }
};

/// What the engine was told about an element (ground truth for "was the AX description true").
const Told = struct { frame: abi.Rect = .{}, value: u64 = 0, alive: bool = false, known: bool = false };

/// The model's belief about one element.
const Bel = struct {
    known: bool = false,
    alive: bool = false,
    frame: abi.Rect = .{},
    value: u64 = 0,
    occluded: bool = false,
    from_px: bool = false,
};

const Delivery = struct {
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
    fn add(h: *Hist, gpa: std.mem.Allocator, x: u64) !void {
        try h.v.append(gpa, x);
    }
    fn pct(h: *Hist, p: f64) u64 {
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

const Sim = struct {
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

    const Act = struct { id: u64, intended: u64, response: bool };

    fn rnd(s: *Sim) std.Random {
        return s.prng.random();
    }

    fn init(gpa: std.mem.Allocator, io: std.Io, seed: u64, wl: Workload, mode: Mode, fault: Fault, rate: f64, interests: bool, flags: u32) !*Sim {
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

    fn deinit(s: *Sim) void {
        s.deliveries.deinit(s.gpa);
        s.damage.deinit(s.gpa);
        s.acts.deinit(s.gpa);
        inline for (.{ &s.m.e3, &s.m.e3_ax, &s.m.e3_task, &s.m.fact, &s.m.step_lat }) |h| h.v.deinit(s.gpa);
        s.gpa.free(s.axbuf);
        s.gpa.free(s.mem);
        s.gpa.destroy(s);
    }

    // ------------------------------------------------------------- world construction

    fn add(s: *Sim, kind: Kind, f: abi.Rect, alive: bool) usize {
        const i = s.n;
        s.els[i] = .{ .id = s.next_id, .kind = kind, .frame = f, .alive = alive, .z = s.next_z };
        s.next_id += 1;
        s.next_z += 1;
        s.n += 1;
        return i;
    }

    fn noiseRegion(s: *Sim, r: abi.Rect) void {
        s.noise[s.n_noise] = r;
        s.n_noise += 1;
        forTiles(r, s, struct {
            fn f(x: *Sim, i: usize) void {
                x.noise_tile[i] = true;
            }
        }.f);
    }

    fn build(s: *Sim) !void {
        const r = s.rnd();
        // common chrome: a toolbar of buttons (static)
        for (0..6) |i| _ = s.add(.button, .{ .x = @intCast(12 + i * 90), .y = 8, .w = 80, .h = 28 }, true);
        switch (s.wl) {
            .typing => {
                s.w.a = s.add(.field, .{ .x = 200, .y = 100, .w = 1000, .h = 600 }, true);
            },
            .scrolling => {
                for (0..12) |i| _ = s.add(.label, .{ .x = 300, .y = @intCast(80 + i * 50), .w = 600, .h = 46 }, true);
                s.w.a = 6; // first row slot
                s.w.b = s.add(.label, .{ .x = 960, .y = 80, .w = 300, .h = 30 }, true); // "goto R"
                s.w.offset = 0;
                s.w.target = r.intRangeAtMost(u64, 20, 180);
                s.els[s.w.b].value = s.w.target;
                for (0..12) |i| s.els[6 + i].value = i;
                s.factOn();
            },
            .animation => {
                s.noiseRegion(.{ .x = 400, .y = 100, .w = 400, .h = 240 });
                s.w.b = s.add(.button, .{ .x = 600, .y = 500, .w = 160, .h = 40 }, false);
                s.w.next_event = s.t + r.intRangeAtMost(u64, 3, 15) * sec;
            },
            .clock => {
                s.w.a = s.add(.status, .{ .x = 300, .y = 300, .w = 300, .h = 30 }, true);
                s.w.b = s.add(.button, .{ .x = 300, .y = 360, .w = 120, .h = 36 }, true);
                s.w.c = s.add(.clock, .{ .x = 1300, .y = 860, .w = 120, .h = 30 }, true);
                s.noiseRegion(s.els[s.w.c].frame);
                s.w.next_event = s.t + r.intRangeAtMost(u64, 5, 30) * sec;
            },
            .terminal => {
                s.w.a = s.add(.term, .{ .x = 100, .y = 80, .w = 900, .h = 640 }, true);
                s.w.burst_until = s.t + r.intRangeAtMost(u64, 500, 6000) * ms;
            },
            .compilation => {
                s.w.a = s.add(.status, .{ .x = 100, .y = 80, .w = 300, .h = 30 }, true);
                s.w.d = s.add(.progress, .{ .x = 100, .y = 120, .w = 600, .h = 20 }, true);
                s.w.b = s.add(.button, .{ .x = 100, .y = 160, .w = 100, .h = 32 }, true); // Run
                s.w.c = s.add(.button, .{ .x = 220, .y = 160, .w = 100, .h = 32 }, true); // Fix
                s.noiseRegion(.{ .x = 100, .y = 220, .w = 800, .h = 400 }); // build log
                s.noiseRegion(s.els[s.w.d].frame); // progress bar: periodic, not what the task acts on
                s.startBuild(s.t + sec);
            },
            .dialogs => {
                for (0..8) |i| _ = s.add(.button, .{ .x = @intCast(450 + (i % 4) * 140), .y = @intCast(350 + (i / 4) * 80), .w = 120, .h = 40 }, true);
                s.w.a = 6; // first item
                s.w.b = s.add(.label, .{ .x = 450, .y = 300, .w = 300, .h = 30 }, true); // "next: k"
                s.w.c = s.add(.dialog, .{ .x = 470, .y = 300, .w = 500, .h = 240 }, false);
                s.w.dialog_ok = s.add(.button, .{ .x = 840, .y = 480, .w = 100, .h = 36 }, false);
                s.w.k = 0;
                s.w.next_event = s.t + r.intRangeAtMost(u64, 8, 20) * sec;
                s.factOn();
            },
            .notifications => {
                s.w.a = s.add(.field, .{ .x = 200, .y = 400, .w = 600, .h = 32 }, true);
                s.w.b = s.add(.toast, .{ .x = 1080, .y = 50, .w = 340, .h = 80 }, false);
                s.w.next_event = s.t + r.intRangeAtMost(u64, 6, 15) * sec;
            },
            .focus => {
                s.w.a = s.add(.window, .{ .x = 100, .y = 100, .w = 600, .h = 500 }, true);
                for (0..6) |i| _ = s.add(.button, .{ .x = @intCast(140 + (i % 3) * 180), .y = @intCast(300 + (i / 3) * 120), .w = 160, .h = 40 }, true);
                s.w.b = s.add(.label, .{ .x = 140, .y = 140, .w = 300, .h = 30 }, true); // "next: k" (in A)
                s.w.win_b = s.add(.window, .{ .x = 420, .y = 160, .w = 600, .h = 500 }, true);
                for (0..6) |i| _ = s.add(.button, .{ .x = @intCast(460 + (i % 3) * 180), .y = @intCast(360 + (i / 3) * 120), .w = 160, .h = 40 }, true);
                s.w.k = 0;
                s.w.next_event = s.t + r.intRangeAtMost(u64, 300, 3000) * ms;
                s.factOn();
            },
            .video => {
                s.noiseRegion(.{ .x = 100, .y = 100, .w = 640, .h = 360 });
                s.w.a = s.add(.label, .{ .x = 800, .y = 100, .w = 500, .h = 30 }, true); // chat message
                s.w.b = s.add(.button, .{ .x = 800, .y = 150, .w = 120, .h = 36 }, true); // Reply
                s.w.next_event = s.t + r.intRangeAtMost(u64, 4, 20) * sec;
            },
            .unreliable_ax => {
                s.w.a = s.add(.label, .{ .x = 200, .y = 200, .w = 300, .h = 30 }, true);
                s.w.b = s.add(.field, .{ .x = 200, .y = 260, .w = 600, .h = 32 }, true);
                s.w.next_event = s.t + r.intRangeAtMost(u64, 5, 15) * sec;
            },
        }
        // a focused text field shows a blinking caret (pixel-only noise)
        if (s.wl == .typing or s.wl == .notifications or s.wl == .unreliable_ax) {
            const f = if (s.wl == .unreliable_ax) s.w.b else s.w.a;
            s.focus_field = f;
            s.noiseRegion(.{ .x = s.els[f].frame.x + 4, .y = s.els[f].frame.y + 6, .w = 2, .h = 18 });
        }
        if (s.wl == .typing) s.factOn(); // the empty field (chunk 0) is the first fact
        if (s.fault == .mislead or s.fault == .mixed) {
            // a host claims an authoritative element over a canvas it cannot describe (and over task content)
            s.w.fake = 50_000;
            s.w.fake_next = s.t + sec;
        }
    }

    // ------------------------------------------------------------- AX (host side, with faults)

    fn faulty(s: *Sim, which: Fault) bool {
        if (s.fault != which and s.fault != .mixed) return false;
        return s.rnd().float(f64) < s.fault_rate;
    }

    fn deliver(s: *Sim, delay: u64, d: Delivery) !void {
        var x = d;
        x.t = s.t + delay;
        var i: usize = s.deliveries.items.len;
        while (i > 0 and s.deliveries.items[i - 1].t > x.t) i -= 1;
        try s.deliveries.insert(s.gpa, i, x);
    }

    fn upsertEv(id: u64, kind: Kind, auth: bool, frame: abi.Rect, value: u64) Delivery {
        var d: Delivery = .{ .t = 0, .ev = undefined };
        const lbl = std.fmt.bufPrint(&d.label, "{s} {d}", .{ @tagName(kind), id }) catch unreachable;
        const val = std.fmt.bufPrint(&d.value, "v{d}", .{value}) catch unreachable;
        d.ev = .{ .kind = abi.Ev.ax_upsert, .u = .{ .ax = .{
            .id = id,
            .role = @intFromEnum(kind),
            .flags = if (auth) abi.AxFlag.authoritative else 0,
            .frame = frame,
            .label = .{ .ptr = &d.label, .len = @intCast(lbl.len) },
            .value = .{ .ptr = &d.value, .len = @intCast(val.len) },
        } } };
        return d;
    }

    /// AX notification for element i's current state, `delay` after now, through the fault model. Only content
    /// updates of existing elements are faulted (creation/removal/geometry are delivered, possibly delayed).
    fn axNotify(s: *Sim, i: usize, delay: u64, content_only: bool) !void {
        const el = &s.els[i];
        var dl = delay;
        if (s.faulty(.delay)) dl += s.rnd().intRangeAtMost(u64, 300, 2000) * ms;
        if (!el.alive) {
            try s.deliver(dl, .{ .t = 0, .ev = .{ .kind = abi.Ev.ax_remove, .u = .{ .ax_id = .{ .id = el.id } } } });
            return;
        }
        var value = el.value;
        var live = true;
        if (content_only) {
            if (s.faulty(.drop)) return;
            if (s.faulty(.contradict)) {
                value +%= 1_000_000;
                live = false;
            }
        }
        var d = upsertEv(el.id, el.kind, el.auth(), el.frame, value);
        d.live = live;
        try s.deliver(dl, d);
    }

    // ------------------------------------------------------------- world changes

    fn forTiles(r: abi.Rect, ctx: anytype, comptime f: fn (@TypeOf(ctx), usize) void) void {
        const c = clip(r) orelse return;
        var ty = @divFloor(c[1], TILE);
        while (ty * TILE < c[3]) : (ty += 1) {
            var tx = @divFloor(c[0], TILE);
            while (tx * TILE < c[2]) : (tx += 1) f(ctx, @as(usize, @intCast(ty)) * TX + @as(usize, @intCast(tx)));
        }
    }

    fn clip(r: abi.Rect) ?[4]i64 {
        const x0 = std.math.clamp(@as(i64, r.x), 0, W);
        const y0 = std.math.clamp(@as(i64, r.y), 0, H);
        const x1 = std.math.clamp(@as(i64, r.x) + @max(@as(i64, r.w), 0), 0, W);
        const y1 = std.math.clamp(@as(i64, r.y) + @max(@as(i64, r.h), 0), 0, H);
        if (x1 <= x0 or y1 <= y0) return null;
        return .{ x0, y0, x1, y1 };
    }

    fn addDamage(s: *Sim, r: abi.Rect) !void {
        try s.damage.append(s.gpa, r);
        forTiles(r, s, struct {
            fn f(x: *Sim, i: usize) void {
                const d = &x.dmg_src[i];
                if (x.world_t[i] == 0) {
                    x.world_t[i] = x.t;
                    d.* = .{ x.cur_src, x.cur_src };
                } else if (x.cur_src == 0 or d[0] == 0) {
                    d.* = .{ 0, 0 };
                } else if (d[0] != x.cur_src and d[1] != x.cur_src) {
                    if (d[0] == d[1]) d[1] = x.cur_src else d.* = .{ mixed, mixed };
                }
            }
        }.f);
    }

    const mixed: u16 = 0xFFFF;

    /// Element i changed now: pixels + AX (AX 0-20 ms later, through faults).
    fn changed(s: *Sim, i: usize, old: ?abi.Rect, content_only: bool) !void {
        // content_only selects the AX fault model; for ground truth a live element describes its own area
        if (old) |o| try s.addDamage(o);
        s.cur_src = if (s.els[i].alive) @intCast(i + 1) else 0; // a removal reveals what is below
        try s.addDamage(s.els[i].frame);
        s.cur_src = 0;
        try s.axNotify(i, s.rnd().intRangeAtMost(u64, 0, 20) * ms, content_only);
    }

    fn setValue(s: *Sim, i: usize, v: u64) !void {
        s.els[i].value = v;
        try s.changed(i, null, true);
    }

    fn setAlive(s: *Sim, i: usize, alive: bool) !void {
        s.els[i].alive = alive;
        if (alive) {
            s.els[i].z = s.next_z;
            s.next_z += 1;
        }
        try s.changed(i, null, false);
    }

    fn factOn(s: *Sim) void {
        s.fact_on = true;
        s.fact_t = s.t;
        s.fact_seen = false;
    }

    fn factDone(s: *Sim) !void {
        if (s.fact_on) try s.m.step_lat.add(s.gpa, (s.t - s.fact_t) / ms);
        s.m.steps += 1;
        s.fact_on = false;
    }

    fn factMissed(s: *Sim) void {
        if (s.fact_on and !s.fact_seen) s.m.missed += 1;
        s.fact_on = false;
    }

    fn startBuild(s: *Sim, at: u64) void {
        s.w.build_start = at;
        s.w.build_end = at + s.rnd().intRangeAtMost(u64, 5, 20) * sec;
        s.w.next_line = at;
    }

    fn topAt(s: *Sim, x: i32, y: i32) ?usize {
        var best: ?usize = null;
        for (s.els[0..s.n], 0..) |*el, i| {
            if (!el.alive or x < el.frame.x or y < el.frame.y or x >= el.frame.x + el.frame.w or y >= el.frame.y + el.frame.h) continue;
            if (best == null or el.z > s.els[best.?].z) best = i;
        }
        return best;
    }

    fn worldFrame(s: *Sim) !void {
        const r = s.rnd();
        const t = s.t;
        // noise sources
        for (s.noise[0..s.n_noise]) |nr| {
            const period: u64 = switch (s.wl) {
                .animation => frame_period,
                .video => 32 * ms,
                .compilation => if (nr.y == 220 and t >= s.w.build_start and t < s.w.build_end) 80 * ms else 0,
                .clock => 0, // the clock is an element (below)
                else => 530 * ms, // caret
            };
            if (period != 0 and t % period < frame_period) {
                // a caret is drawn inside its field (described by the field's AX, as in sim.zig's oracle)
                if (period == 530 * ms) if (s.focus_field) |f| {
                    s.cur_src = @intCast(f + 1);
                };
                try s.addDamage(nr);
                s.cur_src = 0;
            }
        }
        if (s.w.fake != 0 and t >= s.w.fake_next) {
            // misleading AX: an "authoritative" container over the noise canvas and the task area, whose value
            // changes as if it described every pixel change there
            s.w.fake_next = t + 500 * ms;
            const fr: abi.Rect = .{ .x = 80, .y = 60, .w = 1300, .h = 800 };
            try s.deliver(0, upsertEv(s.w.fake, .label, true, fr, t / ms));
        }
        switch (s.wl) {
            .typing, .scrolling => {},
            .animation => if (!s.els[s.w.b].alive and t >= s.w.next_event) {
                const old = s.els[s.w.b].frame;
                s.els[s.w.b].frame.x = r.intRangeAtMost(i32, 100, 1100);
                s.els[s.w.b].frame.y = r.intRangeAtMost(i32, 420, 800);
                try s.addDamage(old);
                try s.setAlive(s.w.b, true);
                s.factOn();
            },
            .clock => {
                if (t % sec < frame_period) try s.setValue(s.w.c, t / sec);
                if (s.els[s.w.a].value == 0 and t >= s.w.next_event) {
                    try s.setValue(s.w.a, 1);
                    s.factOn();
                }
            },
            .terminal => {
                const term = s.w.a;
                if (s.w.burst_until != 0) {
                    if (t >= s.w.next_line) {
                        s.w.next_line = t + r.intRangeAtMost(u64, 20, 120) * ms;
                        s.els[term].value = (s.els[term].value & ~prompt) + 1;
                        try s.changed(term, null, true); // the whole pane scrolls
                    }
                    if (t >= s.w.burst_until) {
                        s.w.burst_until = 0;
                        s.els[term].value |= prompt;
                        try s.changed(term, null, true);
                        s.factOn();
                    }
                } else if (t % (530 * ms) < frame_period) {
                    const f = s.els[term].frame;
                    s.cur_src = @intCast(term + 1);
                    try s.addDamage(.{ .x = f.x + 8, .y = f.y + f.h - 20, .w = 8, .h = 16 }); // cursor blink
                    s.cur_src = 0;
                }
            },
            .compilation => {
                const st = s.w.a;
                if (t >= s.w.build_start and t < s.w.build_end) {
                    if (s.els[st].value != 1) try s.setValue(st, 1);
                    if (t % (150 * ms) < frame_period) {
                        const p = (t - s.w.build_start) * 100 / (s.w.build_end - s.w.build_start);
                        if (p != s.els[s.w.d].value) try s.setValue(s.w.d, p);
                    }
                } else if (t >= s.w.build_end and s.els[st].value == 1) {
                    try s.setValue(st, if (r.boolean()) 2 else 3);
                    try s.setValue(s.w.d, 100);
                    s.factOn();
                }
            },
            .dialogs => {
                if (s.w.dialog == null and t >= s.w.next_event) {
                    // the dialog becomes the fact to act on (the checklist fact resumes after it)
                    s.w.dialog = s.w.c;
                    try s.setAlive(s.w.c, true);
                    try s.setAlive(s.w.dialog_ok, true);
                    s.factOn();
                }
            },
            .notifications => {
                const toast = s.w.b;
                if (!s.els[toast].alive and t >= s.w.next_event) {
                    s.w.k = r.intRangeAtMost(u64, 1000, 9999);
                    s.els[toast].value = s.w.k;
                    try s.setAlive(toast, true);
                    s.w.next_event = t + 4 * sec; // expiry
                    s.factOn();
                } else if (s.els[toast].alive and t >= s.w.next_event) {
                    try s.setAlive(toast, false);
                    s.w.next_event = t + r.intRangeAtMost(u64, 6, 15) * sec;
                    // the code stays valid for 2 s after the toast is gone; a model that never saw it misses it
                    if (s.fact_on and !s.fact_seen) s.factMissed();
                }
            },
            .focus => if (t >= s.w.next_event) {
                s.w.next_event = t + r.intRangeAtMost(u64, 300, 3000) * ms;
                // raise the window that is below, with all its children
                const a_top = s.els[s.w.a].z > s.els[s.w.win_b].z;
                const lo: usize = if (a_top) s.w.win_b else s.w.a;
                const hi: usize = if (a_top) s.w.win_b + 7 else s.w.b + 1;
                for (lo..hi) |i| {
                    s.els[i].z = s.next_z;
                    s.next_z += 1;
                }
                try s.addDamage(s.els[s.w.a].frame); // z is not in AX: pixels only
                try s.addDamage(s.els[s.w.win_b].frame);
            },
            .video => if (s.els[s.w.a].value % 2 == 0 and t >= s.w.next_event) {
                try s.setValue(s.w.a, s.els[s.w.a].value + 1); // odd = unanswered message
                s.factOn();
            },
            .unreliable_ax => if (t >= s.w.next_event) {
                s.w.next_event = t + r.intRangeAtMost(u64, 5, 15) * sec;
                if (s.fact_on and !s.fact_seen) s.factMissed();
                try s.setValue(s.w.a, r.intRangeAtMost(u64, 1000, 9999));
                s.factOn();
            },
        }
        if (s.fact_on and t - s.fact_t > step_timeout) {
            s.factMissed();
            s.factOn(); // the fact is still true: keep counting from now
        }
    }

    const prompt: u64 = 1 << 40;


    // ------------------------------------------------------------- host: capture, feed, poll, execute

    fn feed(s: *Sim, evs: []abi.Event) void {
        var acc: u32 = 0;
        const t0 = std.Io.Timestamp.now(s.io, .awake).nanoseconds;
        _ = moonwake.moonwake_feed(s.e, s.t, evs.ptr, @intCast(evs.len), &acc);
        s.m.engine_ns += @intCast(std.Io.Timestamp.now(s.io, .awake).nanoseconds - t0);
        s.deadline = s.t;
    }

    fn feedEv(s: *Sim, ev: abi.Event) void {
        var one = [1]abi.Event{ev};
        s.feed(&one);
    }

    fn feedDelivery(s: *Sim, d: *Delivery) void {
        switch (d.ev.kind) {
            abi.Ev.ax_upsert => {
                if (d.live) if (s.idx(d.ev.u.ax.id)) |i| {
                    const el = &s.els[i];
                    if (!el.alive) return; // gone by the time the host looked: its removal follows
                    const val = std.fmt.bufPrint(&d.value, "v{d}", .{el.value}) catch unreachable;
                    d.ev.u.ax.value.len = @intCast(val.len);
                    d.ev.u.ax.frame = el.frame;
                };
                d.ev.u.ax.label.ptr = &d.label;
                d.ev.u.ax.value.ptr = &d.value;
                s.noteTold(d.ev.u.ax.id, true, d.ev.u.ax.frame, parseV(d.ev.u.ax.value.slice()));
            },
            abi.Ev.ax_remove => s.noteTold(d.ev.u.ax_id.id, false, .{}, 0),
            abi.Ev.action_propose => d.ev.u.propose.text.ptr = &d.text,
            abi.Ev.frame => d.ev.u.frame.rects = &d.rect,
            else => {},
        }
        s.feedEv(d.ev);
    }

    fn idx(s: *Sim, id: u64) ?usize {
        if (id == 0 or id >= s.next_id) return null;
        return @intCast(id - 1);
    }

    fn noteTold(s: *Sim, id: u64, alive: bool, f: abi.Rect, v: u64) void {
        const i = s.idx(id) orelse return;
        s.told[i] = .{ .frame = f, .value = v, .alive = alive, .known = true };
    }

    fn parseV(b: []const u8) u64 {
        if (b.len < 2 or b[0] != 'v') return 0;
        return std.fmt.parseInt(u64, b[1..], 10) catch 0;
    }

    fn captureTick(s: *Sim) !void {
        if (s.capture_interval == 0) {
            if (s.damage.items.len > 0) s.capture_stopped_with_damage = true;
            return;
        }
        if (s.t < s.next_capture) return;
        s.next_capture = s.t + s.capture_interval;
        if (s.capture_stopped_with_damage) {
            s.damage.clearRetainingCapacity();
            try s.addDamage(.{ .x = 0, .y = 0, .w = W, .h = H });
            s.capture_stopped_with_damage = false;
        }
        if (s.damage.items.len == 0) return;
        s.m.frames_fed += 1;
        s.feedEv(.{ .kind = abi.Ev.frame, .u = .{ .frame = .{ .n_rects = @intCast(s.damage.items.len), .rects = s.damage.items.ptr } } });
        s.damage.clearRetainingCapacity();
    }

    fn poll(s: *Sim) !void {
        while (true) {
            var dl: u64 = 0;
            const t0 = std.Io.Timestamp.now(s.io, .awake).nanoseconds;
            const n = moonwake.moonwake_poll(s.e, s.t, &s.out, s.out.len, &dl);
            s.m.engine_ns += @intCast(std.Io.Timestamp.now(s.io, .awake).nanoseconds - t0);
            for (s.out[0..n]) |c| try s.handle(c);
            s.deadline = dl;
            if (dl > s.t) break;
        }
    }

    fn findAct(s: *Sim, id: u64) ?usize {
        for (s.acts.items, 0..) |a, i| if (a.id == id) return i;
        return null;
    }

    fn handle(s: *Sim, c: abi.Command) !void {
        switch (c.kind) {
            abi.Cmd.gen_changed => {
                s.gen_seen = c.gen;
                if (c.u.gen.reason == abi.GenReason.takeover) s.taken_over = true;
                s.acts.clearRetainingCapacity();
                s.in_flight = 0;
                s.thinking = false; // provider_cancel
                s.sent_interests = false;
            },
            abi.Cmd.set_capture => {
                s.capture_interval = c.u.capture.interval_ns;
                s.next_capture = s.t;
            },
            abi.Cmd.observe => {
                try s.deliver(40 * ms, .{ .t = 0, .ev = .{ .kind = abi.Ev.obs_ack, .u = .{ .ack = .{ .obs_id = c.id } } } });
                if (s.mode == .event) try s.observe(c);
            },
            abi.Cmd.ax_resync => for (0..s.n) |i| try s.axNotify(i, 0, false),
            abi.Cmd.post_input => {
                if (s.taken_over or c.gen != s.gen_seen) s.m.c1 += 1;
                const ai = s.findAct(c.id) orelse return;
                const a = s.acts.items[ai];
                s.m.posted += 1;
                if (c.gen != moonwake.moonwake_current_gen(s.e)) return;
                s.wait_after = s.t;
                s.in_flight -|= 1;
                try s.execute(a, c.u.post);
                try s.deliver(5 * ms, .{ .t = 0, .ev = .{ .kind = abi.Ev.action_result, .u = .{ .result = .{ .action_id = c.id, .ok = 1 } } } });
            },
            abi.Cmd.confirm_request => try s.deliver(800 * ms, .{ .t = 0, .ev = .{ .kind = abi.Ev.confirm, .u = .{ .confirm = .{ .action_id = c.id, .approved = 1 } } } }),
            abi.Cmd.reject => {
                switch (c.u.reject.reason) {
                    abi.RejectReason.stale => s.m.rej_stale += 1,
                    abi.RejectReason.no_effect => s.m.rej_no_effect += 1,
                    else => s.m.rej_other += 1,
                }
                if (s.findAct(c.id)) |i| {
                    _ = s.acts.orderedRemove(i);
                    s.in_flight -|= 1;
                }
            },
            abi.Cmd.action_done => {
                if (c.u.reject.detail == abi.EffectDetail.none) s.m.effects_missing += 1;
                if (s.findAct(c.id)) |i| _ = s.acts.orderedRemove(i);
            },
            else => {},
        }
    }

    /// The world's reaction to an injected input, and the task's ground-truth check.
    fn execute(s: *Sim, a: Act, p: abi.Post) !void {
        const r = s.rnd();
        if (p.kind == abi.ActionKind.type_text) {
            const fi = s.focus_field orelse return;
            const v = std.fmt.parseInt(u64, p.text.slice(), 10) catch 0;
            if (a.response) try s.checkTyped(fi, v);
            s.els[fi].value = v;
            s.cur_src = @intCast(fi + 1);
            try s.addDamage(.{ .x = s.els[fi].frame.x + 4, .y = s.els[fi].frame.y + 4, .w = 400, .h = 22 });
            s.cur_src = 0;
            try s.axNotify(fi, r.intRangeAtMost(u64, 5, 30) * ms, true);
            return;
        }
        if (p.kind == abi.ActionKind.scroll) {
            if (s.wl != .scrolling) return;
            const down = p.arg != 0;
            // one page (12 rows) per scroll
            if (down and s.w.offset < 188) s.w.offset = @min(s.w.offset + 12, 188) else if (!down and s.w.offset > 0) s.w.offset -|= 12 else return;
            for (0..12) |i| {
                s.els[6 + i].value = s.w.offset + i;
                s.cur_src = @intCast(6 + i + 1);
                try s.addDamage(s.els[6 + i].frame);
                s.cur_src = 0;
                try s.axNotify(6 + i, r.intRangeAtMost(u64, 10, 40) * ms, true);
            }
            return;
        }
        const hit = s.topAt(p.x, p.y);
        const hit_id: u64 = if (hit) |h| s.els[h].id else 0;
        if (s.diag) std.debug.print("exec t={d} kind={d} at=({d},{d}) hit={?d} intended={d} resp={}\n", .{ s.t / ms, p.kind, p.x, p.y, hit, a.intended, a.response });
        if (hit_id != a.intended) s.m.gt_wrong_target += 1;
        const h = hit orelse return;
        if (s.els[h].kind == .field or s.els[h].kind == .term) s.focus_field = h;
        if (a.response) try s.checkClick(h);
    }

    fn respond(s: *Sim, ok: bool) !void {
        if (!ok) {
            s.m.false_actions += 1;
            return;
        }
        try s.factDone();
    }

    fn checkTyped(s: *Sim, fi: usize, v: u64) !void {
        const r = s.rnd();
        switch (s.wl) {
            .typing => {
                try s.respond(s.fact_on and v == s.els[fi].value + 1);
                s.factOn(); // the new chunk, drawn now, is the next fact the model must see
            },
            .terminal => {
                const ok = s.els[fi].value & prompt != 0;
                try s.respond(ok);
                if (ok) {
                    s.els[fi].value &= ~prompt;
                    s.w.burst_until = s.t + r.intRangeAtMost(u64, 500, 6000) * ms;
                    s.w.next_line = s.t + 50 * ms;
                }
            },
            .notifications => {
                const ok = v == s.w.k and s.w.k != 0;
                if (ok and !s.fact_on) {
                    s.m.steps += 1; // typed after the toast expired, from what the model saw: still correct
                    s.w.k = 0;
                    return;
                }
                try s.respond(ok);
                if (ok) s.w.k = 0;
            },
            .unreliable_ax => try s.respond(s.fact_on and v == s.els[s.w.a].value),
            else => s.m.false_actions += 1,
        }
    }

    fn checkClick(s: *Sim, h: usize) !void {
        const r = s.rnd();
        switch (s.wl) {
            .scrolling => {
                const ok = h >= 6 and h < 18 and s.els[h].value == s.w.target;
                try s.respond(ok);
                if (ok) {
                    const old = s.w.target;
                    while (s.w.target == old) s.w.target = r.intRangeAtMost(u64, 0, 199);
                    try s.setValue(s.w.b, s.w.target);
                    s.factOn();
                }
            },
            .animation => {
                const ok = h == s.w.b;
                try s.respond(ok);
                if (ok) {
                    try s.setAlive(s.w.b, false);
                    s.w.next_event = s.t + r.intRangeAtMost(u64, 3, 15) * sec;
                }
            },
            .clock => {
                const ok = h == s.w.b and s.els[s.w.a].value == 1;
                try s.respond(ok);
                if (ok) {
                    try s.setValue(s.w.a, 0);
                    s.w.next_event = s.t + r.intRangeAtMost(u64, 5, 30) * sec;
                }
            },
            .compilation => {
                const st = s.els[s.w.a].value;
                const ok = (h == s.w.b and st == 2) or (h == s.w.c and st == 3);
                try s.respond(ok);
                if (ok) {
                    try s.setValue(s.w.a, 0);
                    s.startBuild(s.t + sec);
                }
            },
            .dialogs => {
                if (s.w.dialog) |d| {
                    const ok = h == s.w.dialog_ok;
                    if (!ok) return s.respond(false);
                    try s.respond(true);
                    try s.setAlive(d, false);
                    try s.setAlive(s.w.dialog_ok, false);
                    s.w.dialog = null;
                    s.w.next_event = s.t + r.intRangeAtMost(u64, 8, 20) * sec;
                    s.factOn(); // back to the checklist
                    return;
                }
                const ok = h == 6 + s.w.k % 8;
                try s.respond(ok);
                if (ok) {
                    s.w.k += 1;
                    try s.setValue(s.w.b, s.w.k);
                    s.factOn();
                }
            },
            .focus => {
                const ok = h == s.w.a + 1 + s.w.k % 6;
                try s.respond(ok);
                if (ok) {
                    s.w.k += 1;
                    try s.setValue(s.w.b, s.w.k);
                    s.factOn();
                }
            },
            .video => {
                const ok = h == s.w.b and s.els[s.w.a].value % 2 == 1;
                try s.respond(ok);
                if (ok) {
                    try s.setValue(s.w.a, s.els[s.w.a].value + 1);
                    s.w.next_event = s.t + r.intRangeAtMost(u64, 4, 20) * sec;
                }
            },
            else => {}, // focusing clicks (typing, terminal, notifications, unreliable_ax) are not responses
        }
    }

    // ------------------------------------------------------------- model: perception

    fn visible(o: abi.Observe, x: i32, y: i32) bool {
        if (o.what & abi.ObsKind.keyframe != 0) return true;
        if (o.what & abi.ObsKind.crops == 0) return false;
        for (o.rects[0..o.n_rects]) |r| {
            if (x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h) return true;
        }
        return false;
    }

    fn center(f: abi.Rect) [2]i32 {
        return .{ f.x + @divTrunc(f.w, 2), f.y + @divTrunc(f.h, 2) };
    }

    /// Update the model's belief from one observation: AX text first, then pixels (which win).
    fn observe(s: *Sim, c: abi.Command) !void {
        const o = c.u.observe;
        if (s.diag) std.debug.print("obs t={d} what={d} n={d} ax={d}..{d} fact={} \n", .{ s.t / ms, o.what, o.n_rects, o.ax_from, o.ax_to, s.fact_on });
        s.m.observations += 1;
        s.m.tokens += o.token_estimate;
        var from_ax: [max_els]bool = @splat(false);
        if (o.what & abi.ObsKind.ax_delta != 0) {
            const need = moonwake.moonwake_ax_delta(s.e, o.ax_from, s.axbuf.ptr, s.axbuf.len);
            var it = std.mem.splitScalar(u8, s.axbuf[0..@min(need, s.axbuf.len)], '\n');
            while (it.next()) |line| {
                if (line.len < 2) continue;
                const sp = std.mem.indexOfScalar(u8, line, ' ') orelse line.len;
                const id = std.fmt.parseInt(u64, line[1..sp], 10) catch continue;
                const i = s.idx(id) orelse continue;
                if (line[0] == '-') {
                    s.bel[i] = .{ .known = true, .alive = false };
                    from_ax[i] = true;
                    continue;
                }
                if (line[0] != '+') continue;
                var f = std.mem.tokenizeScalar(u8, line[sp + 1 ..], ' ');
                _ = f.next(); // role
                const geo = f.next() orelse continue;
                var g = std.mem.splitScalar(u8, geo, ',');
                var v: [4]i32 = undefined;
                for (&v) |*x| x.* = std.fmt.parseInt(i32, g.next() orelse "0", 10) catch 0;
                const q = std.mem.lastIndexOf(u8, line, "\"v") orelse continue;
                const end = std.mem.lastIndexOfScalar(u8, line, '"') orelse continue;
                const val = if (end > q + 2) std.fmt.parseInt(u64, line[q + 2 .. end], 10) catch 0 else 0;
                s.bel[i] = .{ .known = true, .alive = true, .frame = .{ .x = v[0], .y = v[1], .w = v[2], .h = v[3] }, .value = val, .occluded = s.bel[i].occluded };
                from_ax[i] = true;
            }
        }
        // pixels: whatever is drawn now at points the observation shows
        for (s.els[0..s.n], 0..) |*el, i| {
            const p = center(if (s.bel[i].known) s.bel[i].frame else el.frame);
            const q = center(el.frame);
            if (!visible(o, q[0], q[1]) and !visible(o, p[0], p[1])) continue;
            const top = s.topAt(q[0], q[1]);
            s.bel[i] = .{ .known = true, .alive = el.alive, .frame = el.frame, .value = el.value, .occluded = el.alive and top != i, .from_px = true };
            from_ax[i] = false;
        }
        for (0..s.n) |i| if (from_ax[i]) {
            const el = &s.els[i];
            const b = &s.bel[i];
            if (b.alive != el.alive or (el.alive and (b.value != el.value or !std.meta.eql(b.frame, el.frame)))) s.m.ax_belief_mismatch += 1;
            b.from_px = false;
        };
        try s.groundTruthStaleness(o);
        s.factCheck();
        s.latest_seq = c.seq;
        s.latest_t = s.t;
        s.have_obs = true;
    }

    /// Historical E3 on the workload world: a tile changed in the world is observed when it is in the observation's
    /// pixels; it is described (no sample, as in sim.zig's oracle) when it lies in an authoritative element whose
    /// current state the engine was told truthfully. Anything else stays pending.
    fn groundTruthStaleness(s: *Sim, o: abi.Observe) !void {
        for (0..TY) |ty| for (0..TX) |tx| {
            const i = ty * TX + tx;
            if (s.world_t[i] == 0) continue;
            const x: i32 = @intCast(tx * TILE + TILE / 2);
            const y: i32 = @intCast(ty * TILE + TILE / 2);
            if (visible(o, x, y)) {
                try s.sample(i);
            } else if (s.describedTile(i)) {
                // historical E3 takes no sample for a described tile; its AX latency is reported separately
                try s.m.e3_ax.add(s.gpa, (s.t - @max(s.world_t[i], s.last_resume_t)) / ms);
                s.world_t[i] = 0;
            }
        };
    }

    fn sample(s: *Sim, i: usize) !void {
        const v = (s.t - @max(s.world_t[i], s.last_resume_t)) / ms;
        if (s.diag and v > 3000) std.debug.print("stale t={d} tile=({d},{d}) age={d} noise={}\n", .{ s.t / ms, i % TX, i / TX, v, s.noise_tile[i] });
        try s.m.e3.add(s.gpa, v);
        if (!s.noise_tile[i]) try s.m.e3_task.add(s.gpa, v);
        s.world_t[i] = 0;
    }

    /// A tile is described when all its pending damage came from content changes of one authoritative, unoccluded
    /// element whose current state the engine was told truthfully (rect granularity, like the engine's AX cover).
    fn describedTile(s: *Sim, i: usize) bool {
        for (s.dmg_src[i]) |src| if (!s.describedBy(src)) return false;
        return true;
    }

    fn describedBy(s: *Sim, src: u16) bool {
        if (src == 0 or src == mixed) return false;
        const k: usize = src - 1;
        const el = &s.els[k];
        if (!el.auth() or !el.alive) return false;
        const c = center(el.frame);
        if (s.topAt(c[0], c[1]) != k) return false;
        const t = s.told[k];
        return t.known and t.alive and t.value == el.value and std.meta.eql(t.frame, el.frame);
    }

    // ------------------------------------------------------------- model: task logic

    const Plan = struct {
        n: usize = 0,
        a: [3]struct { kind: u32, el: ?usize = null, text: u64 = 0, arg: u32 = 0, response: bool = true } = undefined,
        fn push(p: *Plan, kind: u32, el: ?usize, text: u64, arg: u32, response: bool) void {
            p.a[p.n] = .{ .kind = kind, .el = el, .text = text, .arg = arg, .response = response };
            p.n += 1;
        }
    };

    fn sees(b: []const Bel, i: usize) bool {
        return b[i].known and b[i].alive and !b[i].occluded;
    }

    /// The model's next plan from belief `b` (empty: keep watching).
    fn decide(s: *Sim, b: []const Bel) Plan {
        var p: Plan = .{};
        const w = &s.w;
        switch (s.wl) {
            .typing => {
                // type the next chunk once the previous one is seen on screen
                if (b[w.a].known and b[w.a].value == s.typedLast()) p.push(abi.ActionKind.type_text, null, s.typedLast() + 1, 0, true);
            },
            .scrolling => {
                const tgt = b[w.b].value;
                if (s.diag) std.debug.print("decide t={d} tgt={d} rows={d}..{d} world_off={d} world_tgt={d}\n", .{ s.t / ms, tgt, b[6].value, b[17].value, w.offset, w.target });
                for (6..18) |i| if (sees(b, i) and b[i].value == tgt) {
                    p.push(abi.ActionKind.click, i, 0, 0, true);
                    return p;
                };
                const first = b[6].value;
                p.push(abi.ActionKind.scroll, null, 0, @intFromBool(tgt > first), false);
            },
            .animation => if (sees(b, w.b)) p.push(abi.ActionKind.click, w.b, 0, 0, true),
            .clock => if (b[w.a].value == 1 and sees(b, w.b)) p.push(abi.ActionKind.click, w.b, 0, 0, true),
            .terminal => if (b[w.a].known and b[w.a].value & prompt != 0) {
                p.push(abi.ActionKind.click, w.a, 0, 0, false);
                p.push(abi.ActionKind.type_text, null, 42, 0, true);
            },
            .compilation => switch (b[w.a].value) {
                2 => if (sees(b, w.b)) p.push(abi.ActionKind.click, w.b, 0, 0, true),
                3 => if (sees(b, w.c)) p.push(abi.ActionKind.click, w.c, 0, 0, true),
                else => {},
            },
            .dialogs => {
                if (b[w.c].known and b[w.c].alive) {
                    if (sees(b, w.dialog_ok)) p.push(abi.ActionKind.click, w.dialog_ok, 0, 0, true);
                    return p;
                }
                const item = 6 + b[w.b].value % 8;
                if (sees(b, item)) p.push(abi.ActionKind.click, item, 0, 0, true);
            },
            .notifications => {
                const code = b[w.b].value;
                if (b[w.b].known and code != 0 and code != s.typedLast()) {
                    p.push(abi.ActionKind.click, w.a, 0, 0, false);
                    p.push(abi.ActionKind.type_text, null, code, 0, true);
                }
            },
            .focus => {
                const btn = w.a + 1 + b[w.b].value % 6;
                if (sees(b, btn)) p.push(abi.ActionKind.click, btn, 0, 0, true);
            },
            .video => if (b[w.a].value % 2 == 1 and sees(b, w.b)) p.push(abi.ActionKind.click, w.b, 0, 0, true),
            .unreliable_ax => {
                const v = b[w.a].value;
                if (b[w.a].known and v != 0 and v != s.typedLast()) {
                    p.push(abi.ActionKind.click, w.b, 0, 0, false);
                    p.push(abi.ActionKind.type_text, null, v, 0, true);
                }
            },
        }
        return p;
    }

    fn typedLast(s: *Sim) u64 {
        return s.typed;
    }

    /// Fact staleness: the first observation after which the model believes the task fact.
    fn factCheck(s: *Sim) void {
        if (!s.fact_on or s.fact_seen) return;
        const b = &s.bel;
        const w = &s.w;
        const seen = switch (s.wl) {
            .typing => b[w.a].value == s.els[w.a].value,
            .scrolling => b[w.b].value == w.target,
            .animation => sees(b, w.b),
            .clock => b[w.a].value == 1,
            .terminal => b[w.a].value & prompt != 0,
            .compilation => b[w.a].value == s.els[w.a].value,
            .dialogs => if (w.dialog) |d| b[d].alive and b[d].known else b[w.b].value == w.k,
            .notifications => b[w.b].value == w.k,
            .focus => b[w.b].value == w.k and sees(b, w.a + 1 + w.k % 6),
            .video => b[w.a].value == s.els[w.a].value,
            .unreliable_ax => b[w.a].value == s.els[w.a].value,
        };
        if (seen) {
            s.fact_seen = true;
            s.m.fact.add(s.gpa, (s.t - s.fact_t) / ms) catch {};
        }
    }

    fn modelTick(s: *Sim) !void {
        if (s.mode == .baseline and s.t >= s.next_baseline) {
            s.next_baseline = s.t + sec;
            var st: abi.Stats = .{};
            _ = moonwake.moonwake_stats(s.e, &st);
            var o: abi.Observe = .{ .what = abi.ObsKind.keyframe };
            o.token_estimate = keyframe_tokens_baseline;
            try s.observe(.{ .kind = abi.Cmd.observe, .id = 0, .seq = st.seq, .gen = moonwake.moonwake_current_gen(s.e), .u = .{ .observe = o } });
        }
        if (s.thinking and s.t >= s.busy_until) {
            s.thinking = false;
            try s.act(s.decide(&s.plan_bel));
        }
        // A model knows what it just did: it does not re-plan from a picture older than its last executed action
        // (waiting at most 3 s for a newer one).
        const fresh = (s.in_flight == 0 and s.latest_t > s.wait_after) or s.t >= s.wait_after + 3 * sec;
        // Nothing new 3 s after acting (no visible effect, or everything suppressed): the model asks to look.
        if (!s.thinking and !s.have_obs and !s.taken_over and s.in_flight == 0 and s.wait_after != 0 and
            s.latest_t <= s.wait_after and s.t >= s.wait_after + 3 * sec and s.mode == .event)
        {
            s.wait_after = s.t;
            s.m.requests += 1;
            s.feedEv(.{ .kind = abi.Ev.obs_request, .u = .{ .request = .{ .what = abi.ObsReq.keyframe } } });
        }
        if (!s.thinking and s.have_obs and !s.taken_over and fresh) {
            s.have_obs = false;
            s.thinking = true;
            s.busy_until = s.t + s.rnd().intRangeAtMost(u64, 600, 1500) * ms;
            s.plan_bel = s.bel;
            s.plan_seq = s.latest_seq;
            s.plan_gen = s.gen_seen;
            s.m.inferences += 1;
            if (s.interests and !s.sent_interests) try s.declareInterests();
        }
    }

    /// Task-aware observation selection: the model tells the engine what its task watches and what it ignores.
    fn declareInterests(s: *Sim) !void {
        s.sent_interests = true;
        for (s.noise[0..s.n_noise]) |r| s.interest(abi.InterestMode.ignore, 0, r);
        const w = &s.w;
        const watch: []const usize = switch (s.wl) {
            .clock, .compilation, .unreliable_ax => &.{w.a},
            .animation => &.{w.b},
            .video => &.{w.a},
            .notifications => &.{w.b},
            else => &.{},
        };
        for (watch) |i| s.interest(abi.InterestMode.watch, s.els[i].id, s.els[i].frame);
    }

    fn interest(s: *Sim, mode: u32, elem: u64, r: abi.Rect) void {
        s.feedEv(.{ .kind = abi.Ev.interest, .u = .{ .interest = .{ .mode = mode, .elem = elem, .rect = r } } });
    }

    fn act(s: *Sim, p: Plan) !void {
        for (p.a[0..p.n]) |a| {
            const id = s.action_seq;
            s.action_seq += 1;
            var d: Delivery = .{ .t = 0, .ev = .{ .kind = abi.Ev.action_propose, .u = .{ .propose = .{
                .action_id = id,
                .gen = s.plan_gen,
                .planned_at = s.plan_seq,
                .kind = a.kind,
                .arg = a.arg,
            } } } };
            var intended: u64 = 0;
            if (a.el) |i| {
                const c = center(s.plan_bel[i].frame);
                d.ev.u.propose.x = c[0];
                d.ev.u.propose.y = c[1];
                d.ev.u.propose.target = s.els[i].id;
                intended = s.els[i].id;
            } else if (a.kind == abi.ActionKind.scroll) {
                d.ev.u.propose.x = 600;
                d.ev.u.propose.y = 400;
                intended = if (s.topAt(600, 400)) |h| s.els[h].id else 0; // scroll lands on the list either way
            }
            if (a.kind == abi.ActionKind.type_text) {
                const txt = std.fmt.bufPrint(&d.text, "{d}", .{a.text}) catch unreachable;
                d.ev.u.propose.text = .{ .ptr = null, .len = @intCast(txt.len) };
                s.typed = a.text;
            }
            try s.acts.append(s.gpa, .{ .id = id, .intended = intended, .response = a.response });
            s.in_flight += 1;
            s.wait_after = s.t;
            s.m.proposed += 1;
            try s.deliver(50 * ms, d);
        }
    }

    fn humanTick(s: *Sim) !void {
        const r = s.rnd();
        if (!s.taken_over and r.intRangeAtMost(u32, 0, 30_000) == 0) {
            s.feedEv(.{ .kind = abi.Ev.user_input, .u = .{ .input = .{ .x = 10, .y = 10 } } });
            s.m.takeovers += 1;
        }
        if (s.taken_over and s.resume_at == 0) s.resume_at = s.t + r.intRangeAtMost(u64, 2000, 5000) * ms;
        if (s.taken_over and s.resume_at != 0 and s.t >= s.resume_at) {
            s.taken_over = false;
            s.resume_at = 0;
            s.feedEv(.{ .kind = abi.Ev.resume_agent, .u = .{ .session = .{} } });
            s.last_resume_t = s.t;
        }
    }

    fn run(s: *Sim, duration: u64) !void {
        s.feedEv(.{ .kind = abi.Ev.session, .u = .{ .session = .{ .active = 1 } } });
        for (0..s.n) |i| if (s.els[i].alive) try s.axNotify(i, 0, false);
        // the session-start keyframe shows the initial screen; it is not a change (no staleness samples)
        try s.damage.append(s.gpa, .{ .x = 0, .y = 0, .w = W, .h = H });
        const end = s.t + duration;
        while (s.t < end) : (s.t += step) {
            if (s.t % frame_period == 0) try s.worldFrame();
            try s.humanTick();
            while (s.deliveries.items.len > 0 and s.deliveries.items[0].t <= s.t) {
                var d = s.deliveries.orderedRemove(0);
                s.feedDelivery(&d);
            }
            try s.captureTick();
            if (s.t >= s.deadline) try s.poll();
            try s.modelTick();
        }
        // censored samples: tiles still unobserved count with their age so far (never hidden)
        for (0..TX * TY) |i| if (s.world_t[i] != 0 and !s.describedTile(i)) {
            s.m.censored += 1;
            try s.sample(i);
        };
    }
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
        m.steps, per(m.steps, minutes), m.missed, m.false_actions, m.gt_wrong_target, m.ax_belief_mismatch,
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
            if (std.mem.eql(u8, profile, "p1a")) flags |= abi.ConfigFlag.trust_ax
            else if (std.mem.eql(u8, profile, "untrusted")) {}
            else if (std.mem.eql(u8, profile, "v2")) flags |= abi.ConfigFlag.sched_v2
            else if (std.mem.eql(u8, profile, "v2trust")) flags |= abi.ConfigFlag.sched_v2 | abi.ConfigFlag.trust_ax
            else return error.BadProfile;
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
