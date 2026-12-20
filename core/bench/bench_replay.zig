//! Procedure replay benchmarks (P8): the verification path of one replayed step, measured on the runner's own calls.
//! Only public runner API shared by the frozen baseline and the candidate is used, so both build this file unchanged.
//! Snapshots (the accessibility worker's work) are applied outside the timed regions. No allocator is reachable from the
//! runner API; the loop therefore performs no heap allocation by construction.
const std = @import("std");
const moonwake = @import("moonwake");
const abi = moonwake.abi;
const hub_bench = @import("bench.zig");

const now = hub_bench.now;
const Bench = hub_bench.Bench;
const P = moonwake.procedure;
const testUp = moonwake.desk.testUp;

const n_rows = 200;

const World = struct {
    d: *moonwake.desk.Desk,
    w: u16,
    field: [64]u8 = undefined,
    field_len: usize = 0,
    status: [32]u8 = undefined,
    status_len: usize = 1,
    include_apply: bool = true,

    fn snap(wd: *World, t: u64) void {
        const d = wd.d;
        d.beginSnapshot(wd.w);
        _ = d.upsert(t, wd.w, testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = 0, .y = 0, .w = 1440, .h = 900 }, "Bench", ""));
        _ = d.upsert(t, wd.w, testUp(2, 1, 3, abi.AxFlag.enabled | abi.AxFlag.editable, .{ .x = 10, .y = 10, .w = 300, .h = 24 }, "Name", wd.field[0..wd.field_len]));
        if (wd.include_apply) _ = d.upsert(t, wd.w, testUp(3, 1, 2, abi.AxFlag.enabled, .{ .x = 10, .y = 50, .w = 80, .h = 30 }, "Apply", ""));
        _ = d.upsert(t, wd.w, testUp(4, 1, 5, abi.AxFlag.enabled, .{ .x = 10, .y = 100, .w = 200, .h = 24 }, "Status", wd.status[0..wd.status_len]));
        for (0..n_rows) |i| {
            const y: i32 = 150 + @as(i32, @intCast(i % 30)) * 20;
            const x: i32 = 10 + @as(i32, @intCast(i / 30)) * 200;
            var nb: [16]u8 = undefined;
            const label = std.fmt.bufPrint(&nb, "Row {d}", .{i}) catch "Row";
            _ = d.upsert(t, wd.w, testUp(100 + i * 2, 1, 5, abi.AxFlag.enabled, .{ .x = x, .y = y, .w = 120, .h = 18 }, label, ""));
            _ = d.upsert(t, wd.w, testUp(101 + i * 2, 1, 2, abi.AxFlag.enabled, .{ .x = x + 125, .y = y, .w = 60, .h = 18 }, "Open", ""));
        }
        d.endSnapshot(t, wd.w);
    }
    fn setStatus(wd: *World, i: usize) void {
        const t: []const u8 = std.fmt.bufPrint(&wd.status, "applied {d}", .{i}) catch "applied";
        wd.status_len = t.len;
    }
    fn setField(wd: *World, s: []const u8) void {
        wd.field_len = @min(s.len, wd.field.len);
        @memcpy(wd.field[0..wd.field_len], s[0..wd.field_len]);
    }
};

fn find(d: *moonwake.desk.Desk, label: []const u8) !u32 {
    var hits: [4]moonwake.resolve.Hit = undefined;
    var qb: [64]u8 = undefined;
    const q = moonwake.resolve.parseQuery(try std.fmt.bufPrint(&qb, "\"{s}\"", .{label}));
    if (moonwake.resolve.runQuery(d, &q, &hits) < 1) return error.NotFound;
    return hits[0].slot;
}

pub fn benchReplay(b: *Bench, gpa: std.mem.Allocator, iters_in: usize) !void {
    const reps: usize = @min(iters_in / 50, 4000);
    const cfg: moonwake.deskapi.Config = .{ .desk = .{ .display_w = 1440, .display_h = 900, .tile_px = 32 } };
    const lay = moonwake.deskapi.Session.layout(cfg).?;
    const mem = try gpa.alignedAlloc(u8, .@"64", lay.total);
    defer gpa.free(mem);
    const s = try moonwake.deskapi.Session.create(cfg, mem, null);
    const d = s.desk;
    const w = d.updateWindow(0, .{ .window_id = 1, .pid = 1, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 0, .y = 0, .w = 1440, .h = 900 } }, "Bench", "bench").?;
    var wd: World = .{ .d = d, .w = w };
    wd.snap(1);
    const app_hash = d.wins[w].app_hash;

    // Record one press step (expectation: Status value changes) and one set_value step (value equals the parameter).
    try std.testing.expect(s.rec.begin("press", "bench", app_hash));
    try s.rec.beginStep(d, .press, try find(d, "Apply"), 0, 0, 0, null);
    wd.setStatus(0);
    wd.snap(2);
    s.rec.endStep(d, true);
    const press_idx = try s.rec.finish(d, &s.store);
    try std.testing.expect(s.rec.begin("fill", "bench", app_hash));
    const p1 = try s.rec.declareParam("name");
    try s.rec.beginStep(d, .set_value, try find(d, "Name"), p1, 0, 0, null);
    wd.setField("example");
    wd.snap(3);
    s.rec.endStep(d, true);
    const fill_idx = try s.rec.finish(d, &s.store);

    var ex: [160]u8 = undefined;
    inline for (.{ .{ "P8_replay_press_verified", false }, .{ "P8_replay_set_value_verified", true } }) |c| {
        var verified: usize = 0;
        var total_ns: u64 = 0;
        for (0..reps) |i| {
            wd.setField("");
            wd.setStatus(0);
            wd.snap(10 + i * 4);
            const idx = if (c[1]) fill_idx else press_idx;
            const t0 = now();
            _ = s.run.start(d, &s.store, idx, 1, false);
            if (c[1]) _ = s.run.setParam("name", "alice-bob");
            const nx = s.run.next(d, 5, null);
            const t1 = now();
            if (nx != .act) continue;
            _ = s.run.executed(6, true, 1_500_000_000);
            // the application reacts (outside the timed region)
            if (c[1]) wd.setField("alice-bob") else wd.setStatus(i + 1);
            wd.snap(11 + i * 4);
            const t2 = now();
            const v = s.run.poll(d, 7);
            const fin = s.run.next(d, 8, null);
            s.run.conclude(&s.store, idx, true);
            const t3 = now();
            if (v == .ok and fin == .done) verified += 1;
            b.samples.add((t1 - t0) + (t3 - t2));
            total_ns += (t1 - t0) + (t3 - t2);
        }
        const per_s: u64 = if (total_ns > 0) @intCast(@as(u128, reps) * std.time.ns_per_s / total_ns) else 0;
        try b.emit(c[0], try std.fmt.bufPrint(&ex, ",\"verified\":{d},\"runs\":{d},\"replays_per_s\":{d},\"runner_bytes\":{d}", .{ verified, reps, per_s, @sizeOf(P.Runner) }));
    }

    // Candidate-only paths (compiled out for the baseline, which has no recovery or cancellation API).
    if (comptime @hasDecl(P.Runner, "setGen")) {
        // Recovery: the target is missing for two observations, then appears; the run resolves again, never acts early.
        var waits: usize = 0;
        var recovered: usize = 0;
        for (0..reps) |i| {
            wd.setField("");
            wd.setStatus(0);
            wd.include_apply = true;
            wd.snap(10 + i * 4);
            try std.testing.expectEqual(P.Fail.none, s.run.start(d, &s.store, press_idx, 1, false));
            wd.include_apply = false;
            wd.snap(11 + i * 4);
            const t0 = now();
            const n1 = s.run.next(d, 100, null);
            try std.testing.expect(n1 == .wait);
            const n2 = s.run.next(d, n1.wait, null);
            try std.testing.expect(n2 == .wait);
            const d_wait = now() - t0;
            wd.include_apply = true;
            wd.snap(12 + i * 4);
            const t1 = now();
            const n3 = s.run.next(d, n2.wait, null);
            const d_act = now() - t1;
            try std.testing.expect(n3 == .act);
            b.samples.add(d_wait + d_act);
            waits += 2;
            recovered += 1;
        }
        try std.testing.expectEqual(reps * 2, waits);
        try std.testing.expectEqual(reps, recovered);
        try b.emit("P8_recovery_resolve_cycle", try std.fmt.bufPrint(&ex, ",\"runs\":{d},\"waits\":{d},\"recovered\":{d}", .{ reps, waits, recovered }));
        // Cancellation: generation bump to the runner refusing further work.
        for (0..reps) |i| {
            wd.setStatus(0);
            wd.snap(10 + i * 4);
            _ = s.run.start(d, &s.store, press_idx, 1, false);
            s.run.bind(1, 1, 7);
            _ = s.run.next(d, 5, null);
            _ = s.run.executedResult(s.run.token, 6, .done, 1_500_000_000);
            const t0 = now();
            s.run.setGen(8);
            const v = s.run.poll(d, 7);
            b.samples.add(now() - t0);
            std.mem.doNotOptimizeAway(v);
        }
        try b.emit("P8_cancel_to_stopped", try std.fmt.bufPrint(&ex, ",\"runs\":{d}", .{reps}));
    }
}
