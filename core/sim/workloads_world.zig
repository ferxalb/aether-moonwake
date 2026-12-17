//! Workload world construction, delivery, damage and fact bookkeeping.
const std = @import("std");
const moonwake = @import("moonwake");
const abi = moonwake.abi;
const hub_workloads = @import("workloads.zig");

const ms = hub_workloads.ms;
const sec = hub_workloads.sec;
const W = hub_workloads.W;
const H = hub_workloads.H;
const TILE = hub_workloads.TILE;
const TX = hub_workloads.TX;
const Fault = hub_workloads.Fault;
const Kind = hub_workloads.Kind;
const Delivery = hub_workloads.Delivery;
const Sim = hub_workloads.Sim;
const rnd = hub_workloads.Sim.rnd;

pub fn add(s: *Sim, kind: Kind, f: abi.Rect, alive: bool) usize {
    const i = s.n;
    s.els[i] = .{ .id = s.next_id, .kind = kind, .frame = f, .alive = alive, .z = s.next_z };
    s.next_id += 1;
    s.next_z += 1;
    s.n += 1;
    return i;
}

pub fn noiseRegion(s: *Sim, r: abi.Rect) void {
    s.noise[s.n_noise] = r;
    s.n_noise += 1;
    forTiles(r, s, struct {
        fn f(x: *Sim, i: usize) void {
            x.noise_tile[i] = true;
        }
    }.f);
}

pub fn build(s: *Sim) !void {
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

pub fn faulty(s: *Sim, which: Fault) bool {
    if (s.fault != which and s.fault != .mixed) return false;
    return s.rnd().float(f64) < s.fault_rate;
}

pub fn deliver(s: *Sim, delay: u64, d: Delivery) !void {
    var x = d;
    x.t = s.t + delay;
    var i: usize = s.deliveries.items.len;
    while (i > 0 and s.deliveries.items[i - 1].t > x.t) i -= 1;
    try s.deliveries.insert(s.gpa, i, x);
}

pub fn upsertEv(id: u64, kind: Kind, auth: bool, frame: abi.Rect, value: u64) Delivery {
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
pub fn axNotify(s: *Sim, i: usize, delay: u64, content_only: bool) !void {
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

pub fn forTiles(r: abi.Rect, ctx: anytype, comptime f: fn (@TypeOf(ctx), usize) void) void {
    const c = clip(r) orelse return;
    var ty = @divFloor(c[1], TILE);
    while (ty * TILE < c[3]) : (ty += 1) {
        var tx = @divFloor(c[0], TILE);
        while (tx * TILE < c[2]) : (tx += 1) f(ctx, @as(usize, @intCast(ty)) * TX + @as(usize, @intCast(tx)));
    }
}

pub fn clip(r: abi.Rect) ?[4]i64 {
    const x0 = std.math.clamp(@as(i64, r.x), 0, W);
    const y0 = std.math.clamp(@as(i64, r.y), 0, H);
    const x1 = std.math.clamp(@as(i64, r.x) + @max(@as(i64, r.w), 0), 0, W);
    const y1 = std.math.clamp(@as(i64, r.y) + @max(@as(i64, r.h), 0), 0, H);
    if (x1 <= x0 or y1 <= y0) return null;
    return .{ x0, y0, x1, y1 };
}

pub fn addDamage(s: *Sim, r: abi.Rect) !void {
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

pub const mixed: u16 = 0xFFFF;

/// Element i changed now: pixels + AX (AX 0-20 ms later, through faults).
pub fn changed(s: *Sim, i: usize, old: ?abi.Rect, content_only: bool) !void {
    // content_only selects the AX fault model; for ground truth a live element describes its own area
    if (old) |o| try s.addDamage(o);
    s.cur_src = if (s.els[i].alive) @intCast(i + 1) else 0; // a removal reveals what is below
    try s.addDamage(s.els[i].frame);
    s.cur_src = 0;
    try s.axNotify(i, s.rnd().intRangeAtMost(u64, 0, 20) * ms, content_only);
}

pub fn setValue(s: *Sim, i: usize, v: u64) !void {
    s.els[i].value = v;
    try s.changed(i, null, true);
}

pub fn setAlive(s: *Sim, i: usize, alive: bool) !void {
    s.els[i].alive = alive;
    if (alive) {
        s.els[i].z = s.next_z;
        s.next_z += 1;
    }
    try s.changed(i, null, false);
}

pub fn factOn(s: *Sim) void {
    s.fact_on = true;
    s.fact_t = s.t;
    s.fact_seen = false;
}

pub fn factDone(s: *Sim) !void {
    if (s.fact_on) try s.m.step_lat.add(s.gpa, (s.t - s.fact_t) / ms);
    s.m.steps += 1;
    s.fact_on = false;
}

pub fn factMissed(s: *Sim) void {
    if (s.fact_on and !s.fact_seen) s.m.missed += 1;
    s.fact_on = false;
}

pub fn startBuild(s: *Sim, at: u64) void {
    s.w.build_start = at;
    s.w.build_end = at + s.rnd().intRangeAtMost(u64, 5, 20) * sec;
    s.w.next_line = at;
}

