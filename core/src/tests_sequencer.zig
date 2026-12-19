//! Extended sequential reference model and seeded adversarial property tests for `sequencer.Seq`.
//! Covers split stop reservation/firing, standalone desk ownership, conditional publish, release,
//! middle-id activation/stopIfOwner, pending-set exactness, and epoch/generation wraparound.
const std = @import("std");
const testing = std.testing;
const seq_mod = @import("sequencer.zig");
const Seq = seq_mod.Seq;
const Owner = seq_mod.Owner;

const TestGen = struct {
    gen: u32 = 0,
    pub fn bump(g: *TestGen) u32 {
        g.gen +%= 1;
        return g.gen;
    }
    pub fn read(g: *const TestGen) u32 {
        return g.gen;
    }
};

const max_ids = 32;
const max_hist = 256;

/// Independent history-based reference model: computes coverage and generation solely by scanning recorded steps.
const Ref = struct {
    const Entry = union(enum) { cover: u64, bump };
    hist: [max_hist]Entry = undefined,
    n: usize = 0,
    owner: Owner = .{},
    epoch: u32 = 0,
    wm: u64 = 0,
    pending: [seq_mod.pending_cap]bool = @splat(false),
    pending_ids: [seq_mod.pending_cap]u64 = @splat(0),
    pending_count: u32 = 0,

    fn add(r: *Ref, e: Entry) void {
        if (r.n == max_hist) return;
        r.hist[r.n] = e;
        r.n += 1;
    }
    fn covered(r: *const Ref, id: u64) bool {
        if (id == 0) return false;
        for (r.hist[0..r.n]) |e| switch (e) {
            .cover => |u| if (id < u) return true,
            else => {},
        };
        return false;
    }
    fn gens(r: *const Ref) u32 {
        var c: u32 = 0;
        for (r.hist[0..r.n]) |e| switch (e) {
            .bump => c +%= 1,
            else => {},
        };
        return c;
    }
    fn isPending(r: *const Ref, id: u64) bool {
        for (0..seq_mod.pending_cap) |i| if (r.pending[i] and r.pending_ids[i] == id) return true;
        return false;
    }
    fn markPending(r: *Ref, id: u64) bool {
        if (id == 0) return false;
        if (r.isPending(id)) return true;
        if (r.pending_count == seq_mod.pending_cap) return false;
        for (0..seq_mod.pending_cap) |i| if (!r.pending[i]) {
            r.pending[i] = true;
            r.pending_ids[i] = id;
            r.pending_count += 1;
            return true;
        };
        unreachable;
    }
    fn clearPending(r: *Ref, id: u64) void {
        for (0..seq_mod.pending_cap) |i| if (r.pending[i] and r.pending_ids[i] == id) {
            r.pending[i] = false;
            r.pending_ids[i] = 0;
            r.pending_count -= 1;
            return;
        };
    }
};

const Op = enum {
    reserve,
    reserve_stop,
    fire_stop,
    stop_api,
    activate_first,
    activate_mid,
    activate_last,
    publish_task,
    publish_desk,
    publish_if_gen_ok,
    publish_if_gen_stale,
    release_first,
    release_owner,
    release_desk,
    tap,
    stop_owned_mid,
    stop_owned_last,
    mark_pending,
    clear_pending,
};

const ModelState = struct {
    s: Seq = .{},
    g: TestGen = .{},
    r: Ref = .{},
    ids: [max_ids]u64 = @splat(0),
    n_ids: usize = 0,
    act_gen: [max_ids]?u32 = @splat(null),
    pending_stops: [max_ids]u64 = @splat(0),
    n_stops: usize = 0,
    desk_seq: u64 = 10_000,
    active_desk: u64 = 0,

    fn step(m: *ModelState, op: Op, pick: usize) !void {
        switch (op) {
            .reserve => {
                if (m.n_ids >= max_ids) return;
                const id = m.s.reserve();
                try testing.expect(id != 0);
                m.ids[m.n_ids] = id;
                m.n_ids += 1;
            },
            .reserve_stop => {
                if (m.n_ids >= max_ids or m.n_stops >= max_ids) return;
                const id = m.s.reserve();
                m.ids[m.n_ids] = id;
                m.n_ids += 1;
                m.pending_stops[m.n_stops] = id;
                m.n_stops += 1;
            },
            .fire_stop => {
                if (m.n_stops == 0) return;
                const k = pick % m.n_stops;
                const stop_id = m.pending_stops[k];
                m.pending_stops[k] = m.pending_stops[m.n_stops - 1];
                m.n_stops -= 1;
                const outside = m.r.owner.task_id != 0 and m.r.owner.task_id >= stop_id;
                const t = m.s.stop(&m.g, stop_id);
                m.r.add(.{ .cover = stop_id });
                if (!outside) m.r.add(.bump);
                m.r.wm = @max(m.r.wm, stop_id);
                m.r.epoch +%= 1;
                try testing.expectEqual(m.r.gens(), t.gen);
                try testing.expectEqual(m.r.epoch, t.epoch);
                try testing.expectEqual(m.r.wm, t.watermark);
            },
            .stop_api => {
                const next = m.s.next_id;
                const t = m.s.stop(&m.g, null);
                m.r.add(.{ .cover = next });
                m.r.add(.bump);
                m.r.wm = @max(m.r.wm, next);
                m.r.epoch +%= 1;
                try testing.expectEqual(m.r.gens(), t.gen);
                try testing.expectEqual(m.r.epoch, t.epoch);
                try testing.expectEqual(m.r.wm, t.watermark);
            },
            .activate_first, .activate_mid, .activate_last => {
                if (m.n_ids == 0) return;
                const k = switch (op) {
                    .activate_first => 0,
                    .activate_mid => pick % m.n_ids,
                    .activate_last => m.n_ids - 1,
                    else => unreachable,
                };
                const id = m.ids[k];
                const got = m.s.activate(&m.g, id, .{ .task_id = id });
                try testing.expectEqual(!m.r.covered(id), got != null);
                if (got) |gen| {
                    try testing.expectEqual(m.r.gens(), gen);
                    m.act_gen[k] = gen;
                    m.r.owner = .{ .task_id = id };
                }
            },
            .publish_task => {
                if (m.n_ids == 0) return;
                const id = m.ids[pick % m.n_ids];
                const d = m.desk_seq;
                m.desk_seq += 1;
                const gen = m.s.publish(&m.g, .{ .task_id = id, .desk_req = d });
                try testing.expectEqual(m.r.gens(), gen);
                m.r.owner = .{ .task_id = id, .desk_req = d };
                m.active_desk = d;
            },
            .publish_desk => {
                const d = m.desk_seq;
                m.desk_seq += 1;
                const gen = m.s.publish(&m.g, .{ .task_id = 0, .desk_req = d });
                try testing.expectEqual(m.r.gens(), gen);
                m.r.owner = .{ .task_id = 0, .desk_req = d };
                m.active_desk = d;
            },
            .publish_if_gen_ok => {
                const d = m.desk_seq;
                m.desk_seq += 1;
                const got = m.s.publishIfGen(&m.g, m.g.read(), .{ .task_id = 0, .desk_req = d });
                try testing.expectEqual(@as(?u32, m.r.gens()), got);
                m.r.owner = .{ .task_id = 0, .desk_req = d };
                m.active_desk = d;
            },
            .publish_if_gen_stale => {
                const before = m.s.owner;
                const got = m.s.publishIfGen(&m.g, m.g.read() -% 1, .{ .task_id = 999_999, .desk_req = 999_999 });
                try testing.expect(got == null);
                try testing.expectEqual(before, m.s.owner);
            },
            .release_first => {
                if (m.n_ids == 0) return;
                const id = m.ids[0];
                m.s.release(id);
                if (m.r.owner.task_id == id) m.r.owner = .{};
            },
            .release_owner => {
                const id = m.r.owner.task_id;
                m.s.release(id);
                if (id != 0) m.r.owner = .{};
            },
            .release_desk => {
                const d = if (m.active_desk != 0) m.active_desk else m.desk_seq;
                m.s.releaseDesk(d);
                if (d != 0 and m.r.owner.task_id == 0 and m.r.owner.desk_req == d) m.r.owner = .{};
            },
            .tap => {
                const t = m.s.tapCancel(&m.g);
                m.r.add(.bump);
                try testing.expectEqual(m.r.gens(), t.gen);
                try testing.expectEqual(m.r.owner, t.owner);
            },
            .stop_owned_mid, .stop_owned_last => {
                if (m.n_ids == 0) return;
                const k = if (op == .stop_owned_mid) pick % m.n_ids else m.n_ids - 1;
                const id = m.ids[k];
                const before = m.g.read();
                const t = m.s.stopIfOwner(&m.g, id);
                if (m.r.owner.task_id == id and id != 0) {
                    try testing.expect(t != null);
                    m.r.add(.{ .cover = m.s.next_id });
                    m.r.add(.bump);
                    m.r.wm = @max(m.r.wm, m.s.next_id);
                    m.r.epoch +%= 1;
                    try testing.expectEqual(m.r.gens(), t.?.gen);
                } else {
                    try testing.expect(t == null);
                    try testing.expectEqual(before, m.g.read());
                }
            },
            .mark_pending => {
                if (m.n_ids == 0) return;
                const id = m.ids[pick % m.n_ids];
                try testing.expectEqual(m.r.markPending(id), m.s.markPending(id));
            },
            .clear_pending => {
                if (m.n_ids == 0) return;
                const id = m.ids[pick % m.n_ids];
                m.r.clearPending(id);
                m.s.clearPending(id);
            },
        }
        try testing.expectEqual(m.r.owner, m.s.owner);
        try testing.expectEqual(m.r.epoch, m.s.stop_epoch);
        try testing.expectEqual(m.r.wm, m.s.watermark);
        try testing.expectEqual(m.r.pending_count, m.s.pending_len);
        for (0..m.n_ids) |i| {
            try testing.expectEqual(m.r.isPending(m.ids[i]), m.s.isPending(m.ids[i]));
        }
    }

    fn checkSafety(m: *const ModelState) !void {
        for (0..m.n_ids) |k| if (m.act_gen[k]) |ag| {
            if (m.r.covered(m.ids[k])) try testing.expect(m.g.read() != ag);
        };
    }
};

test "sequencer extended model: split reserve/fire stop preserves newer owner and clears exact pending/desk state" {
    var m: ModelState = .{};
    try m.step(.reserve, 0); // id 1
    try m.step(.reserve_stop, 0); // id 2 (stop reserved, not yet fired)
    try m.step(.reserve, 0); // id 3 (queued behind stop)
    // Task 3 starts BEFORE stop 2 fires.
    try m.step(.activate_last, 0);
    const gen3 = m.g.read();
    // Firing stop 2 covers id 1, does NOT bump gen or kill id 3.
    try m.step(.fire_stop, 0);
    try testing.expectEqual(gen3, m.g.read());
    try testing.expect(m.s.covers(1));
    try testing.expect(!m.s.covers(3));
    // Standalone desk release must not touch task 3's owner.
    try m.step(.publish_task, 2);
    const d = m.active_desk;
    m.s.releaseDesk(d);
    try testing.expectEqual(@as(u64, 3), m.s.owner.task_id);
    // Standalone desk publish + releaseDesk clears cleanly.
    try m.step(.publish_desk, 0);
    try m.step(.release_desk, 0);
    try testing.expectEqual(@as(u64, 0), m.s.owner.desk_req);
}

test "sequencer extended model: exhaustive depth 4 across split stop, desk, publishIfGen, release, pending" {
    const core_ops = [_]Op{
        .reserve,
        .reserve_stop,
        .fire_stop,
        .stop_api,
        .activate_mid,
        .publish_if_gen_ok,
        .publish_if_gen_stale,
        .release_owner,
        .release_desk,
        .tap,
        .stop_owned_mid,
    };
    const Rec = struct {
        fn go(depth: usize, prefix: *[4]Op, lvl: usize) !void {
            if (lvl == depth) {
                var m: ModelState = .{};
                for (prefix[0..lvl], 0..) |op, i| try m.step(op, i);
                try m.checkSafety();
                return;
            }
            for (core_ops) |op| {
                prefix[lvl] = op;
                try go(depth, prefix, lvl + 1);
            }
        }
    };
    var buf: [4]Op = undefined;
    try Rec.go(4, &buf, 0);
}

test "sequencer extended model: multi-seed adversarial randomized sequences" {
    const all = std.enums.values(Op);
    const seeds = [_]u64{ 0x1, 0xA11CE, 0xC0FFEE, 0xDEADBEEF, 0x5EED2026 };
    for (seeds) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const r = prng.random();
        var batch: usize = 0;
        while (batch < 200) : (batch += 1) {
            var m: ModelState = .{};
            if (batch % 2 == 1) {
                m.s.stop_epoch = std.math.maxInt(u32) - 3;
                m.r.epoch = m.s.stop_epoch;
            }
            var step_i: usize = 0;
            while (step_i < 60) : (step_i += 1) {
                const op = all[r.uintLessThan(usize, all.len)];
                try m.step(op, r.uintLessThan(usize, 64));
                if (m.r.n >= max_hist - 8) break;
            }
            try m.checkSafety();
        }
        // Explicitly test u32 generation and epoch wraparound with a bounded Stop.
        var s: Seq = .{ .stop_epoch = std.math.maxInt(u32) - 1 };
        var g: TestGen = .{ .gen = std.math.maxInt(u32) - 1 };
        const a = s.reserve();
        const b = s.reserve();
        const ga = s.activate(&g, a, .{ .task_id = a }).?;
        const t1 = s.stop(&g, null);
        try testing.expectEqual(std.math.maxInt(u32), t1.gen);
        try testing.expectEqual(std.math.maxInt(u32), t1.epoch);
        try testing.expect(g.read() != ga);
        const t2 = s.stop(&g, null);
        try testing.expectEqual(@as(u32, 0), t2.gen);
        try testing.expectEqual(@as(u32, 0), t2.epoch);
        try testing.expect(Seq.epochAfter(t2.epoch, t1.epoch));
        try testing.expect(s.activate(&g, b, .{ .task_id = b }) == null);
    }
}
