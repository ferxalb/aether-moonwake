//! Simulation drivers: engine polling, command handling, model and human ticks, main loop.
const std = @import("std");
const moonwake = @import("moonwake");
const trace = @import("trace");
const abi = moonwake.abi;
const hub_sim = @import("sim.zig");

const ms = hub_sim.ms;
const sec = hub_sim.sec;
const step = hub_sim.step;
const frame_period = hub_sim.frame_period;
const W = hub_sim.W;
const H = hub_sim.H;
const TX = hub_sim.TX;
const TY = hub_sim.TY;
const keyframe_tokens_baseline = hub_sim.keyframe_tokens_baseline;
const Delivery = hub_sim.Delivery;
const Belief = hub_sim.Belief;
const max_els = hub_sim.max_els;
const PendingAct = hub_sim.PendingAct;
const Sim = hub_sim.Sim;
const main = hub_sim.main;
const rnd = hub_sim.Sim.rnd;
const addEl = hub_sim.Sim.addEl;
const deliver = hub_sim.Sim.deliver;
const axUpsertEv = hub_sim.Sim.axUpsertEv;
const elChanged = hub_sim.Sim.elChanged;
const addDamage = hub_sim.Sim.addDamage;
const feedOne = hub_sim.Sim.feedOne;
const feedEv = hub_sim.Sim.feedEv;
const captureTick = hub_sim.Sim.captureTick;
const oracleObserve = hub_sim.Sim.oracleObserve;
const oracleStale = hub_sim.Sim.oracleStale;

pub fn pollEngine(s: *Sim) !void {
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

pub fn findAct(s: *Sim, id: u64) ?*PendingAct {
    for (s.acts.items) |*a| if (a.id == id) return a;
    return null;
}

pub fn handle(s: *Sim, c: abi.Command) !void {
    switch (c.kind) {
        abi.Cmd.gen_changed => {
            s.gen_seen = c.gen;
            if (c.u.gen.reason == abi.GenReason.takeover or c.u.gen.reason == abi.GenReason.conflict) s.taken_over = true;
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

pub fn removeAct(s: *Sim, id: u64) void {
    for (s.acts.items, 0..) |a, i| if (a.id == id) {
        _ = s.acts.orderedRemove(i);
        return;
    };
}

pub fn elAt(s: *Sim, x: i32, y: i32) ?usize {
    var i = s.n_els;
    while (i > 0) { // topmost = last added
        i -= 1;
        const el = &s.els[i];
        if (el.alive and x >= el.frame.x and y >= el.frame.y and x < el.frame.x + el.frame.w and y < el.frame.y + el.frame.h) return i;
    }
    return null;
}

pub fn execute(s: *Sim, a: *PendingAct, p: abi.Post) !void {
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

pub fn snapshot(s: *Sim, seq: u64, gen: u32) Belief {
    var b: Belief = .{ .seq = seq, .gen = gen, .feed_mark = s.feed_counter, .t = s.t, .els = undefined, .n = s.n_els };
    @memcpy(b.els[0..s.n_els], s.els[0..s.n_els]);
    return b;
}

// ------------------------------------------------------------- model

pub fn modelTick(s: *Sim) !void {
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

pub fn propose(s: *Sim, b: *const Belief, kind: u32, x: i32, y: i32, target: u64, intended: u64, risk: u32, text: []const u8) !void {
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

pub fn decide(s: *Sim, b: *const Belief) !void {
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

pub fn elAtBelief(_: *Sim, b: *const Belief, x: i32, y: i32) u64 {
    var i = b.n;
    while (i > 0) {
        i -= 1;
        const el = b.els[i];
        if (el.alive and x >= el.frame.x and y >= el.frame.y and x < el.frame.x + el.frame.w and y < el.frame.y + el.frame.h) return el.id;
    }
    return 0;
}

// ------------------------------------------------------------- world + human

pub fn worldFrame(s: *Sim) !void {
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

pub fn humanTick(s: *Sim) !void {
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
            // Random bytes would form a dangling borrowed pointer, which no host may pass (the contract is
            // a valid buffer or null); adversity here is the event's ordering and fields, not memory safety.
            abi.Ev.correction => junk.u.correction.text = .{},
            abi.Ev.user_input, abi.Ev.resume_agent, abi.Ev.session, abi.Ev.cancel, abi.Ev.ax_reset => junk.kind = abi.Ev.obs_ack,
            else => {},
        }
        try s.feedEv(junk);
    }
}

// ------------------------------------------------------------- main loop

pub fn run(s: *Sim, duration: u64) !void {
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
