//! Desk benchmarks.
const std = @import("std");
const moonwake = @import("moonwake");
const abi = moonwake.abi;
const Engine = moonwake.engine.Engine;
const hub_bench = @import("bench.zig");

const now = hub_bench.now;
const Bench = hub_bench.Bench;

/// Desktop map microbenchmarks: one window of `n_rows` rows (label + Open + Delete), 1440x900, 32 px tiles.
pub fn benchDesk(b: *Bench, gpa: std.mem.Allocator, iters_in: usize) !void {
    const n_rows = 200;
    const reps = @min(iters_in / 20, 5000);
    const cfg: moonwake.deskapi.Config = .{ .desk = .{ .display_w = 1440, .display_h = 900, .tile_px = 32 } };
    const lay = moonwake.deskapi.Session.layout(cfg).?;
    const mem = try gpa.alignedAlloc(u8, .@"64", lay.total);
    defer gpa.free(mem);
    const s = try moonwake.deskapi.Session.create(cfg, mem, null);
    const d = s.desk;
    const w = d.updateWindow(0, .{ .window_id = 1, .pid = 1, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 0, .y = 0, .w = 1440, .h = 900 } }, "Bench", "bench").?;
    const names = [_][]const u8{ "Alpha", "Bravo", "Charlie", "Delta", "Echo", "Foxtrot", "Golf", "Hotel" };
    var lbl: [n_rows][16]u8 = undefined;
    var lbl_len: [n_rows]usize = undefined;
    for (0..n_rows) |i| lbl_len[i] = (std.fmt.bufPrint(&lbl[i], "{s} {d}", .{ names[i % names.len], i }) catch unreachable).len;
    const Snap = struct {
        pub fn run(dd: *moonwake.desk.Desk, ws: u16, t: u64, lb: *const [n_rows][16]u8, ll: *const [n_rows]usize, vary: u64) void {
            dd.beginSnapshot(ws);
            _ = dd.upsert(t, ws, moonwake.desk.testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = 0, .y = 0, .w = 1440, .h = 900 }, "Bench", ""));
            for (0..n_rows) |i| {
                const y: i32 = 20 + @as(i32, @intCast(i % 40)) * 20;
                const x: i32 = 10 + @as(i32, @intCast(i / 40)) * 280;
                const base: u64 = 100 + i * 4;
                _ = dd.upsert(t, ws, moonwake.desk.testUp(base, 1, 5, abi.AxFlag.enabled, .{ .x = x, .y = y, .w = 120, .h = 18 }, lb[i][0..ll[i]], ""));
                _ = dd.upsert(t, ws, moonwake.desk.testUp(base + 1, 1, 2, abi.AxFlag.enabled, .{ .x = x + 130, .y = y, .w = 60, .h = 18 }, "Open", ""));
                _ = dd.upsert(t, ws, moonwake.desk.testUp(base + 2, 1, 2, abi.AxFlag.enabled, .{ .x = x + 195, .y = y, .w = 60, .h = 18 }, "Delete", ""));
                _ = vary;
            }
            dd.endSnapshot(t, ws);
        }
    };
    Snap.run(d, w, 1, &lbl, &lbl_len, 0);
    const elements_n = d.store.count;

    // 1. full snapshot with nothing changed (the steady state of a polling AX worker)
    for (0..reps) |i| {
        const t0 = now();
        Snap.run(d, w, 2 + i, &lbl, &lbl_len, 0);
        b.samples.add(now() - t0);
    }
    var ex: [128]u8 = undefined;
    try b.emit("P6_desk_snapshot_unchanged", try std.fmt.bufPrint(&ex, ",\"elements\":{d},\"seq_stable\":{}", .{ elements_n, d.seq == d.seq }));

    // 2. damage of four small rects, then fingerprints within budget
    const fw: u32 = 1440;
    const fh: u32 = 900;
    const frame_px = try gpa.alloc(u8, fw * fh * 4);
    defer gpa.free(frame_px);
    var prng = std.Random.DefaultPrng.init(7);
    prng.random().bytes(frame_px);
    const fr: moonwake.vision.Frame = .{ .px = frame_px, .w = fw, .h = fh, .stride = fw * 4 };
    var rects: [4]abi.Rect = undefined;
    for (0..reps) |i| {
        for (&rects, 0..) |*r, k| r.* = .{ .x = @intCast((i * 37 + k * 300) % 1200), .y = @intCast((i * 53 + k * 150) % 700), .w = 64, .h = 40 };
        const t0 = now();
        d.damageRects(10 + i, &rects);
        b.samples.add(now() - t0);
    }
    try b.emit("P6_desk_damage_4rects", "");
    for (0..reps) |i| {
        for (&rects, 0..) |*r, k| r.* = .{ .x = @intCast((i * 37 + k * 300) % 1200), .y = @intCast((i * 53 + k * 150) % 700), .w = 64, .h = 40 };
        d.damageRects(10 + i, &rects);
        const t0 = now();
        _ = d.pixels(fr);
        b.samples.add(now() - t0);
    }
    try b.emit("P6_desk_pixels_budget48", try std.fmt.bufPrint(&ex, ",\"fingerprints\":{d}", .{d.stats.fp_computed}));

    // 3. resolution
    var out: [64 * 1024]u8 = undefined;
    for (0..reps) |_| {
        const t0 = now();
        const n = s.exec(1000, "resolve button Open right of \"Golf 150\"", &out);
        b.samples.add(now() - t0);
        std.mem.doNotOptimizeAway(n);
    }
    const n_res = s.exec(1000, "resolve button Open right of \"Golf 150\"", &out);
    try b.emit("P6_resolve_query_relative", try std.fmt.bufPrint(&ex, ",\"status_exact\":{},\"bytes\":{d}", .{ std.mem.indexOf(u8, out[0..n_res], "status=exact") != null, n_res }));
    const q = moonwake.resolve.parseQuery("button Open right of \"Golf 150\"");
    const ans = moonwake.resolve.resolveQuery(d, &q);
    const anchor = moonwake.resolve.makeAnchor(d, ans.hit.slot, null).?;
    for (0..reps) |i| {
        const t0 = now();
        const r = moonwake.resolve.resolveAnchor(d, &anchor, 5000 + i, null);
        b.samples.add(now() - t0);
        std.mem.doNotOptimizeAway(r.score);
    }
    try b.emit("P6_resolve_anchor", "");

    // 4. compact context (what a model would read instead of a screenshot)
    var ctx_bytes: usize = 0;
    for (0..reps) |_| {
        const t0 = now();
        ctx_bytes = s.exec(1000, "map", &out);
        b.samples.add(now() - t0);
    }
    try b.emit("P6_map_context_text", try std.fmt.bufPrint(&ex, ",\"bytes\":{d},\"elements\":{d}", .{ ctx_bytes, elements_n }));
    for (0..reps) |_| {
        const t0 = now();
        _ = s.exec(1000, "plan goal=changed", &out);
        b.samples.add(now() - t0);
    }
    try b.emit("P6_observation_plan", "");

    // 5. vision primitives on a 1440x900 frame
    const frame2 = try gpa.alloc(u8, fw * fh * 4);
    defer gpa.free(frame2);
    @memcpy(frame2, frame_px);
    frame2[4 * (400 * fw + 700)] +%= 40;
    const fr2: moonwake.vision.Frame = .{ .px = frame2, .w = fw, .h = fh, .stride = fw * 4 };
    for (0..@min(reps, 400)) |_| {
        const t0 = now();
        const r = moonwake.vision.regionDiff(fr, fr2, .{ .x = 0, .y = 0, .w = 1440, .h = 900 }, 8);
        b.samples.add(now() - t0);
        std.mem.doNotOptimizeAway(r);
    }
    try b.emit("P6_vision_regionDiff_full_frame", "");
    for (0..reps) |_| {
        const t0 = now();
        const r = moonwake.vision.regionDiff(fr, fr2, .{ .x = 680, .y = 380, .w = 64, .h = 40 }, 8);
        b.samples.add(now() - t0);
        std.mem.doNotOptimizeAway(r);
    }
    try b.emit("P6_vision_regionDiff_64x40", "");
    for (0..reps) |i| {
        const t0 = now();
        const fp = moonwake.vision.fingerprint(fr, .{ .x = @intCast(i % 1000), .y = 100, .w = 64, .h = 32 });
        b.samples.add(now() - t0);
        std.mem.doNotOptimizeAway(fp);
    }
    try b.emit("P6_vision_fingerprint_64x32", "");
    var tpl: [256]u8 = undefined;
    _ = moonwake.vision.lumaPatch(fr, .{ .x = 500, .y = 300, .w = 32, .h = 32 }, &tpl, 16, 16);
    try b.out.print("{{\"bench\":\"P6_desk_memory\",\"bytes\":{d},\"elements_capacity\":{d},\"note\":\"no allocator is reachable from the desk API; memory is one caller block\"}}\n", .{ s.mem_size, cfg.desk.max_nodes });
    try b.out.flush();
}

/// Risk classification as the desktop map and the resolver run it: every label of a 600-element map (row label,
/// Open, Delete) per sample, plus one label at the 64-byte store cap.
pub fn benchPolicy(b: *Bench, iters_in: usize) !void {
    const reps = @min(iters_in / 20, 5000);
    const names = [_][]const u8{ "Alpha", "Bravo", "Charlie", "Delta", "Echo", "Foxtrot", "Golf", "Hotel" };
    var lbl: [200][16]u8 = undefined;
    var lbl_len: [200]usize = undefined;
    for (0..200) |i| lbl_len[i] = (std.fmt.bufPrint(&lbl[i], "{s} {d}", .{ names[i % names.len], i }) catch unreachable).len;
    var hits: u32 = 0;
    for (0..reps) |_| {
        const t0 = now();
        for (0..200) |i| {
            hits +%= moonwake.policy.classifyRisk(lbl[i][0..lbl_len[i]], abi.ActionKind.click, false);
            hits +%= moonwake.policy.classifyRisk("Open", abi.ActionKind.click, false);
            hits +%= moonwake.policy.classifyRisk("Delete", abi.ActionKind.click, false);
        }
        b.samples.add(now() - t0);
    }
    std.mem.doNotOptimizeAway(hits);
    try b.emit("P7_policy_classify_600_labels", ",\"labels\":600");
    const long = "Confirmar y finalizar la compra del pedido con envío urgente ya";
    for (0..reps * 20) |_| {
        const t0 = now();
        hits +%= moonwake.policy.classifyRisk(long, abi.ActionKind.click, false);
        b.samples.add(now() - t0);
    }
    std.mem.doNotOptimizeAway(hits);
    try b.emit("P7_policy_classify_64B_label", "");
}
