//! Simulated model and human: descriptions, decisions, interests, actions and the run loop.
const std = @import("std");
const moonwake = @import("moonwake");
const abi = moonwake.abi;
const hub_workloads = @import("workloads.zig");

const ms = hub_workloads.ms;
const sec = hub_workloads.sec;
const step = hub_workloads.step;
const frame_period = hub_workloads.frame_period;
const W = hub_workloads.W;
const H = hub_workloads.H;
const TX = hub_workloads.TX;
const TY = hub_workloads.TY;
const keyframe_tokens_baseline = hub_workloads.keyframe_tokens_baseline;
const Bel = hub_workloads.Bel;
const Delivery = hub_workloads.Delivery;
const Sim = hub_workloads.Sim;
const rnd = hub_workloads.Sim.rnd;
const add = hub_workloads.Sim.add;
const deliver = hub_workloads.Sim.deliver;
const axNotify = hub_workloads.Sim.axNotify;
const mixed = hub_workloads.Sim.mixed;
const topAt = hub_workloads.Sim.topAt;
const worldFrame = hub_workloads.Sim.worldFrame;
const prompt = hub_workloads.Sim.prompt;
const feedEv = hub_workloads.Sim.feedEv;
const feedDelivery = hub_workloads.Sim.feedDelivery;
const captureTick = hub_workloads.Sim.captureTick;
const poll = hub_workloads.Sim.poll;
const visible = hub_workloads.Sim.visible;
const center = hub_workloads.Sim.center;
const observe = hub_workloads.Sim.observe;
const sample = hub_workloads.Sim.sample;

/// A tile is described when all its pending damage came from content changes of one authoritative, unoccluded
/// element whose current state the engine was told truthfully (rect granularity, like the engine's AX cover).
pub fn describedTile(s: *Sim, i: usize) bool {
    for (s.dmg_src[i]) |src| if (!s.describedBy(src)) return false;
    return true;
}

pub fn describedBy(s: *Sim, src: u16) bool {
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

pub const Plan = struct {
    n: usize = 0,
    a: [3]struct { kind: u32, el: ?usize = null, text: u64 = 0, arg: u32 = 0, response: bool = true } = undefined,
    pub fn push(p: *Plan, kind: u32, el: ?usize, text: u64, arg: u32, response: bool) void {
        p.a[p.n] = .{ .kind = kind, .el = el, .text = text, .arg = arg, .response = response };
        p.n += 1;
    }
};

pub fn sees(b: []const Bel, i: usize) bool {
    return b[i].known and b[i].alive and !b[i].occluded;
}

/// The model's next plan from belief `b` (empty: keep watching).
pub fn decide(s: *Sim, b: []const Bel) Plan {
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

pub fn typedLast(s: *Sim) u64 {
    return s.typed;
}

/// Fact staleness: the first observation after which the model believes the task fact.
pub fn factCheck(s: *Sim) void {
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

pub fn modelTick(s: *Sim) !void {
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
pub fn declareInterests(s: *Sim) !void {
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

pub fn interest(s: *Sim, mode: u32, elem: u64, r: abi.Rect) void {
    s.feedEv(.{ .kind = abi.Ev.interest, .u = .{ .interest = .{ .mode = mode, .elem = elem, .rect = r } } });
}

pub fn act(s: *Sim, p: Plan) !void {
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

pub fn humanTick(s: *Sim) !void {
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

pub fn run(s: *Sim, duration: u64) !void {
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
