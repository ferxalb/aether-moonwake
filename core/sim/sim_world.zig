//! Simulated world: elements, delivery, damage, capture and the oracle.
const std = @import("std");
const moonwake = @import("moonwake");
const trace = @import("trace");
const abi = moonwake.abi;
const hub_sim = @import("sim.zig");

const Engine = hub_sim.Engine;
const ms = hub_sim.ms;
const W = hub_sim.W;
const H = hub_sim.H;
const TILE = hub_sim.TILE;
const TX = hub_sim.TX;
const TY = hub_sim.TY;
const Kind = hub_sim.Kind;
const El = hub_sim.El;
const Delivery = hub_sim.Delivery;
const PendingAct = hub_sim.PendingAct;
const Sim = hub_sim.Sim;
const rnd = hub_sim.Sim.rnd;
const propose = hub_sim.Sim.propose;

pub fn addEl(s: *Sim, kind: Kind, f: abi.Rect) usize {
    const i = s.n_els;
    s.els[i] = .{ .id = s.next_id, .kind = kind, .frame = f };
    s.next_id += 1;
    s.n_els += 1;
    return i;
}

pub fn buildWorld(s: *Sim) void {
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

pub fn deliver(s: *Sim, delay: u64, d: Delivery) !void {
    var x = d;
    x.t = s.t + delay;
    // keep sorted by time (stable): insert after equal times
    var i: usize = s.deliveries.items.len;
    while (i > 0 and s.deliveries.items[i - 1].t > x.t) i -= 1;
    try s.deliveries.insert(s.gpa, i, x);
}

pub fn axUpsertEv(s: *Sim, el: *const El) Delivery {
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
pub fn elChanged(s: *Sim, i: usize, old_frame: ?abi.Rect) !void {
    const el = &s.els[i];
    el.changed_t = s.t;
    if (old_frame) |f| try s.addDamage(f);
    try s.addDamage(el.frame);
    try s.deliver(s.rnd().intRangeAtMost(u64, 0, 20) * ms, s.axUpsertEv(el));
}

pub fn addDamage(s: *Sim, r: abi.Rect) !void {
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

pub fn feedOne(s: *Sim, d: *Delivery) !void {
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

pub fn feedRaw(s: *Sim, evs: []abi.Event) !void {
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

pub fn feedEv(s: *Sim, ev: abi.Event) !void {
    var one = [1]abi.Event{ev};
    try s.feedRaw(&one);
}

pub fn captureTick(s: *Sim) !void {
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

pub fn tileOf(x: i64, y: i64) usize {
    return @as(usize, @intCast(@divFloor(y, TILE))) * TX + @as(usize, @intCast(@divFloor(x, TILE)));
}

pub fn clip(r: abi.Rect) ?[4]i64 {
    const x0 = std.math.clamp(@as(i64, r.x), 0, W);
    const y0 = std.math.clamp(@as(i64, r.y), 0, H);
    const x1 = std.math.clamp(@as(i64, r.x) + @max(@as(i64, r.w), 0), 0, W);
    const y1 = std.math.clamp(@as(i64, r.y) + @max(@as(i64, r.h), 0), 0, H);
    if (x1 <= x0 or y1 <= y0) return null;
    return .{ x0, y0, x1, y1 };
}

pub fn oracleDamage(s: *Sim, r: abi.Rect) void {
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

pub fn oracleFeed(s: *Sim, ev: *const abi.Event) void {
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

pub fn covered(rects: []const abi.Rect, tx: usize, ty: usize) bool {
    const x0: i64 = @intCast(tx * TILE);
    const y0: i64 = @intCast(ty * TILE);
    const x1: i64 = @min(x0 + TILE, W);
    const y1: i64 = @min(y0 + TILE, H);
    for (rects) |r| {
        if (r.x <= x0 and r.y <= y0 and @as(i64, r.x) + r.w >= x1 and @as(i64, r.y) + r.h >= y1) return true;
    }
    return false;
}

pub fn oracleObserve(s: *Sim, c: abi.Command) !void {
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
pub fn pieceDescribed(s: *Sim, r: abi.Rect) bool {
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
pub fn oracleStale(s: *Sim, a: *const PendingAct, p: abi.Post) void {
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

