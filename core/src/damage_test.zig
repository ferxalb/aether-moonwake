//! Tile map tests.
const std = @import("std");
const abi = @import("abi.zig");
const hub_damage = @import("damage.zig");

const Rect = hub_damage.Rect;
const TileMap = hub_damage.TileMap;
const TRect = hub_damage.TRect;
const testing = hub_damage.testing;

pub fn mkMap(buf_d: []u64, buf_s: []u64, w: u32, h: u32, t: u32) TileMap {
    return TileMap.init(w, h, t, buf_d, buf_s);
}

test "mark matches naive reference on random and adversarial rects" {
    var d1: [4096]u64 = undefined;
    var s1: [8192]u64 = undefined;
    var d2: [4096]u64 = undefined;
    var s2: [8192]u64 = undefined;
    var prng = std.Random.DefaultPrng.init(7);
    const rnd = prng.random();
    const sizes = [_][3]u32{ .{ 1440, 900, 32 }, .{ 2880, 1800, 64 }, .{ 100, 37, 8 }, .{ 5120, 2880, 64 }, .{ 1, 1, 8 } };
    for (sizes) |sz| {
        const nt = TileMap.words((sz[0] + sz[2] - 1) / sz[2], (sz[1] + sz[2] - 1) / sz[2]);
        const nseq = ((sz[0] + sz[2] - 1) / sz[2]) * ((sz[1] + sz[2] - 1) / sz[2]);
        var a = mkMap(d1[0 .. 2 * nt], s1[0..nseq], sz[0], sz[1], sz[2]);
        var b = mkMap(d2[0 .. 2 * nt], s2[0..nseq], sz[0], sz[1], sz[2]);
        for (0..2000) |i| {
            const r: Rect = switch (i % 7) {
                0 => .{ .x = std.math.minInt(i32), .y = std.math.maxInt(i32), .w = std.math.maxInt(i32), .h = std.math.maxInt(i32) },
                1 => .{ .x = -50, .y = -50, .w = 100, .h = 100 },
                2 => .{ .x = rnd.intRangeAtMost(i32, -100, 6000), .y = rnd.intRangeAtMost(i32, -100, 3000), .w = rnd.intRangeAtMost(i32, -10, 400), .h = rnd.intRangeAtMost(i32, -10, 400) },
                3 => .{ .x = 0, .y = 0, .w = std.math.maxInt(i32), .h = std.math.maxInt(i32) },
                else => .{ .x = rnd.intRangeAtMost(i32, 0, 1500), .y = rnd.intRangeAtMost(i32, 0, 900), .w = rnd.intRangeAtMost(i32, 1, 64), .h = rnd.intRangeAtMost(i32, 1, 64) },
            };
            a.mark(r, i + 1);
            b.markNaive(r, i + 1);
            try testing.expectEqualSlices(u64, a.dirty, b.dirty);
            try testing.expectEqualSlices(u64, a.seq, b.seq);
            try testing.expectEqual(a.dirty_count, b.dirty_count);
            if (i % 97 == 0) {
                a.clearAll();
                b.clearAll();
            }
        }
    }
}

test "extract always covers every dirty tile and respects the rect limit" {
    var d: [64]u64 = undefined;
    var s: [2048]u64 = undefined;
    var scratch: [64]TRect = undefined;
    var prng = std.Random.DefaultPrng.init(11);
    const rnd = prng.random();
    for (0..500) |iter| {
        var m = TileMap.init(1440, 900, 32, d[0 .. 2 * TileMap.words(45, 29)], s[0 .. 45 * 29]);
        const k = rnd.intRangeAtMost(u32, 1, 30);
        for (0..k) |_| m.mark(.{ .x = rnd.intRangeAtMost(i32, 0, 1439), .y = rnd.intRangeAtMost(i32, 0, 899), .w = rnd.intRangeAtMost(i32, 1, 300), .h = rnd.intRangeAtMost(i32, 1, 200) }, 1);
        var out: [8]Rect = undefined;
        const lim = 1 + iter % 8;
        const n = m.extract(out[0..lim], &scratch);
        try testing.expect(n >= 1 and n <= lim);
        // every dirty tile's pixel area must be inside some output rect
        for (0..m.ty) |yy| for (0..m.tx) |xx| {
            if (!m.isDirty(@intCast(xx), @intCast(yy))) continue;
            const px: i32 = @intCast(xx * 32);
            const py: i32 = @intCast(yy * 32);
            var covered = false;
            for (out[0..n]) |r| {
                if (px >= r.x and py >= r.y and px < r.x + r.w and py < r.y + r.h) covered = true;
            }
            try testing.expect(covered);
        };
    }
}

test "clearInside only clears fully covered tiles" {
    var d: [64]u64 = undefined;
    var s: [2048]u64 = undefined;
    var m = TileMap.init(1440, 900, 32, d[0 .. 2 * TileMap.words(45, 29)], s[0 .. 45 * 29]);
    m.mark(.{ .x = 0, .y = 0, .w = 128, .h = 64 }, 1); // tiles x0..3, y0..1 => 8 tiles
    try testing.expectEqual(@as(u32, 8), m.dirty_count);
    // covers x in [10, 100) -> fully covers tiles 1,2 (32..96); y in [0,64) fully covers rows 0,1
    try testing.expectEqual(@as(u32, 4), m.clearInside(.{ .x = 10, .y = 0, .w = 90, .h = 64 }));
    try testing.expectEqual(@as(u32, 4), m.dirty_count);
    try testing.expect(m.isDirty(0, 0) and m.isDirty(3, 1) and !m.isDirty(1, 0));
}

test "keepOnly equals the intersection with a naive re-mark of the kept rects" {
    var d: [128]u64 = undefined;
    var s: [2048]u64 = undefined;
    var d2: [128]u64 = undefined;
    var s2: [2048]u64 = undefined;
    var prng = std.Random.DefaultPrng.init(13);
    const rnd = prng.random();
    for (0..500) |_| {
        var m = TileMap.init(1440, 900, 32, d[0 .. 2 * TileMap.words(45, 29)], s[0 .. 45 * 29]);
        var ref = TileMap.init(1440, 900, 32, d2[0 .. 2 * TileMap.words(45, 29)], s2[0 .. 45 * 29]);
        var rects: [64]Rect = undefined;
        const k = rnd.intRangeAtMost(usize, 1, 64);
        for (rects[0..k]) |*r| {
            r.* = .{ .x = rnd.intRangeAtMost(i32, -40, 1439), .y = rnd.intRangeAtMost(i32, -40, 899), .w = rnd.intRangeAtMost(i32, 1, 300), .h = rnd.intRangeAtMost(i32, 1, 200) };
            m.mark(r.*, 1);
        }
        // tile-level clears happen before keepOnly in the engine; emulate some
        _ = m.clearInside(.{ .x = rnd.intRangeAtMost(i32, 0, 1400), .y = rnd.intRangeAtMost(i32, 0, 880), .w = 200, .h = 200 });
        const drop = rnd.int(u64);
        for (rects[0..k], 0..) |r, i| if (drop & (@as(u64, 1) << @intCast(i)) == 0) ref.markNaive(r, 1);
        var expect: [64]u64 = undefined;
        var cnt: u32 = 0;
        for (m.dirty, ref.dirty, 0..) |a, b, i| {
            expect[i] = a & b;
            cnt += @popCount(a & b);
        }
        m.keepOnly(rects[0..k], drop);
        try testing.expectEqualSlices(u64, expect[0..m.dirty.len], m.dirty);
        try testing.expectEqual(cnt, m.dirty_count);
    }
}

test "clearInside matches the per-tile reference" {
    var d1: [512]u64 = undefined;
    var s1: [16384]u64 = undefined;
    var d2: [512]u64 = undefined;
    var s2: [16384]u64 = undefined;
    var prng = std.Random.DefaultPrng.init(17);
    const rnd = prng.random();
    const sizes = [_][3]u32{ .{ 1440, 900, 32 }, .{ 5120, 2880, 64 }, .{ 100, 37, 8 }, .{ 1, 1, 8 } };
    for (sizes) |sz| {
        const tx = (sz[0] + sz[2] - 1) / sz[2];
        const ty = (sz[1] + sz[2] - 1) / sz[2];
        const nt = TileMap.words(tx, ty);
        var a = mkMap(d1[0 .. 2 * nt], s1[0 .. tx * ty], sz[0], sz[1], sz[2]);
        var b = mkMap(d2[0 .. 2 * nt], s2[0 .. tx * ty], sz[0], sz[1], sz[2]);
        for (0..3000) |i| {
            const r: Rect = .{ .x = rnd.intRangeAtMost(i32, -100, 5200), .y = rnd.intRangeAtMost(i32, -100, 3000), .w = rnd.intRangeAtMost(i32, -5, 2000), .h = rnd.intRangeAtMost(i32, -5, 1200) };
            if (i % 3 == 0) {
                a.mark(r, 1);
                b.mark(r, 1);
            } else {
                try testing.expectEqual(b.clearInsideNaive(r), a.clearInside(r));
            }
            try testing.expectEqualSlices(u64, b.dirty, a.dirty);
            try testing.expectEqual(b.dirty_count, a.dirty_count);
        }
        const all: Rect = .{ .x = std.math.minInt(i32), .y = std.math.minInt(i32), .w = std.math.maxInt(i32), .h = std.math.maxInt(i32) };
        try testing.expectEqual(b.clearInsideNaive(all), a.clearInside(all));
    }
}
