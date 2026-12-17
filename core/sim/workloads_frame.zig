//! Workload frames, feeding, capture and engine polling.
const std = @import("std");
const moonwake = @import("moonwake");
const abi = moonwake.abi;
const hub_workloads = @import("workloads.zig");

const ms = hub_workloads.ms;
const sec = hub_workloads.sec;
const frame_period = hub_workloads.frame_period;
const W = hub_workloads.W;
const H = hub_workloads.H;
const step_timeout = hub_workloads.step_timeout;
const Delivery = hub_workloads.Delivery;
const Sim = hub_workloads.Sim;
const rnd = hub_workloads.Sim.rnd;
const deliver = hub_workloads.Sim.deliver;
const upsertEv = hub_workloads.Sim.upsertEv;
const addDamage = hub_workloads.Sim.addDamage;
const changed = hub_workloads.Sim.changed;
const setValue = hub_workloads.Sim.setValue;
const setAlive = hub_workloads.Sim.setAlive;
const factOn = hub_workloads.Sim.factOn;
const factMissed = hub_workloads.Sim.factMissed;
const handle = hub_workloads.Sim.handle;
const execute = hub_workloads.Sim.execute;
const act = hub_workloads.Sim.act;

pub fn topAt(s: *Sim, x: i32, y: i32) ?usize {
    var best: ?usize = null;
    for (s.els[0..s.n], 0..) |*el, i| {
        if (!el.alive or x < el.frame.x or y < el.frame.y or x >= el.frame.x + el.frame.w or y >= el.frame.y + el.frame.h) continue;
        if (best == null or el.z > s.els[best.?].z) best = i;
    }
    return best;
}

pub fn worldFrame(s: *Sim) !void {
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

pub const prompt: u64 = 1 << 40;


// ------------------------------------------------------------- host: capture, feed, poll, execute

pub fn feed(s: *Sim, evs: []abi.Event) void {
    var acc: u32 = 0;
    const t0 = std.Io.Timestamp.now(s.io, .awake).nanoseconds;
    _ = moonwake.moonwake_feed(s.e, s.t, evs.ptr, @intCast(evs.len), &acc);
    s.m.engine_ns += @intCast(std.Io.Timestamp.now(s.io, .awake).nanoseconds - t0);
    s.deadline = s.t;
}

pub fn feedEv(s: *Sim, ev: abi.Event) void {
    var one = [1]abi.Event{ev};
    s.feed(&one);
}

pub fn feedDelivery(s: *Sim, d: *Delivery) void {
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

pub fn idx(s: *Sim, id: u64) ?usize {
    if (id == 0 or id >= s.next_id) return null;
    return @intCast(id - 1);
}

pub fn noteTold(s: *Sim, id: u64, alive: bool, f: abi.Rect, v: u64) void {
    const i = s.idx(id) orelse return;
    s.told[i] = .{ .frame = f, .value = v, .alive = alive, .known = true };
}

pub fn parseV(b: []const u8) u64 {
    if (b.len < 2 or b[0] != 'v') return 0;
    return std.fmt.parseInt(u64, b[1..], 10) catch 0;
}

pub fn captureTick(s: *Sim) !void {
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

pub fn poll(s: *Sim) !void {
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

