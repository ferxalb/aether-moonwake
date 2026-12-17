//! Command handling, execution checks, observation and staleness sampling.
const std = @import("std");
const moonwake = @import("moonwake");
const abi = moonwake.abi;
const hub_workloads = @import("workloads.zig");

const ms = hub_workloads.ms;
const sec = hub_workloads.sec;
const TILE = hub_workloads.TILE;
const TX = hub_workloads.TX;
const TY = hub_workloads.TY;
const max_els = hub_workloads.max_els;
const Sim = hub_workloads.Sim;
const Act = hub_workloads.Sim.Act;
const rnd = hub_workloads.Sim.rnd;
const add = hub_workloads.Sim.add;
const deliver = hub_workloads.Sim.deliver;
const axNotify = hub_workloads.Sim.axNotify;
const addDamage = hub_workloads.Sim.addDamage;
const changed = hub_workloads.Sim.changed;
const setValue = hub_workloads.Sim.setValue;
const setAlive = hub_workloads.Sim.setAlive;
const factOn = hub_workloads.Sim.factOn;
const factDone = hub_workloads.Sim.factDone;
const startBuild = hub_workloads.Sim.startBuild;
const topAt = hub_workloads.Sim.topAt;
const prompt = hub_workloads.Sim.prompt;
const idx = hub_workloads.Sim.idx;
const describedTile = hub_workloads.Sim.describedTile;
const factCheck = hub_workloads.Sim.factCheck;

pub fn findAct(s: *Sim, id: u64) ?usize {
    for (s.acts.items, 0..) |a, i| if (a.id == id) return i;
    return null;
}

pub fn handle(s: *Sim, c: abi.Command) !void {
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
pub fn execute(s: *Sim, a: Act, p: abi.Post) !void {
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

pub fn respond(s: *Sim, ok: bool) !void {
    if (!ok) {
        s.m.false_actions += 1;
        return;
    }
    try s.factDone();
}

pub fn checkTyped(s: *Sim, fi: usize, v: u64) !void {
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

pub fn checkClick(s: *Sim, h: usize) !void {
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

pub fn visible(o: abi.Observe, x: i32, y: i32) bool {
    if (o.what & abi.ObsKind.keyframe != 0) return true;
    if (o.what & abi.ObsKind.crops == 0) return false;
    for (o.rects[0..o.n_rects]) |r| {
        if (x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h) return true;
    }
    return false;
}

pub fn center(f: abi.Rect) [2]i32 {
    return .{ f.x + @divTrunc(f.w, 2), f.y + @divTrunc(f.h, 2) };
}

/// Update the model's belief from one observation: AX text first, then pixels (which win).
pub fn observe(s: *Sim, c: abi.Command) !void {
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
pub fn groundTruthStaleness(s: *Sim, o: abi.Observe) !void {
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

pub fn sample(s: *Sim, i: usize) !void {
    const v = (s.t - @max(s.world_t[i], s.last_resume_t)) / ms;
    if (s.diag and v > 3000) std.debug.print("stale t={d} tile=({d},{d}) age={d} noise={}\n", .{ s.t / ms, i % TX, i / TX, v, s.noise_tile[i] });
    try s.m.e3.add(s.gpa, v);
    if (!s.noise_tile[i]) try s.m.e3_task.add(s.gpa, v);
    s.world_t[i] = 0;
}

