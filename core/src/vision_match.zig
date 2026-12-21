//! Fingerprint similarity, region diff and template matching.
const std = @import("std");
const abi = @import("abi.zig");
const hub_vision = @import("vision.zig");

const Rect = hub_vision.Rect;
const Frame = hub_vision.Frame;
const lumaRegion = hub_vision.lumaRegion;
const Fingerprint = hub_vision.Fingerprint;

pub const Sim = struct {
    /// 0 (unrelated) .. 1000 (identical).
    score: u16,
    /// The best match is the polarity-inverted one (dark vs light theme).
    inverted: bool,
};

/// Zero-normalised cross-correlation of two grids, fixed point in -1000..1000. Invariant to brightness and contrast;
/// strongly negative for a polarity-inverted copy. Flat grids correlate with nothing (0).
pub fn correlation(a: []const u8, b: []const u8) i32 {
    std.debug.assert(a.len == b.len and a.len > 0 and a.len <= 4096);
    const n: i64 = @intCast(a.len);
    var sa: i64 = 0;
    var sb: i64 = 0;
    var saa: i64 = 0;
    var sbb: i64 = 0;
    var sab: i64 = 0;
    for (a, b) |x, y| {
        const xa: i64 = x;
        const yb: i64 = y;
        sa += xa;
        sb += yb;
        saa += xa * xa;
        sbb += yb * yb;
        sab += xa * yb;
    }
    const va = n * saa - sa * sa;
    const vb = n * sbb - sb * sb;
    if (va < n * n * 4 or vb < n * n * 4) return 0; // mean absolute deviation below ~2 levels: flat
    const num = n * sab - sa * sb;
    const den = std.math.sqrt(@as(u64, @intCast(va)) * @as(u64, @intCast(vb)));
    if (den == 0) return 0;
    return @intCast(std.math.clamp(@divTrunc(num * 1000, @as(i64, @intCast(den))), -1000, 1000));
}

/// Similarity of two prints: grid correlation (brightness/contrast invariant), difference-hash agreement and edge
/// layout. A strong negative correlation means the same control in the opposite theme polarity. Two flat regions are
/// "similar" only weakly (700); a flat region and a textured one are not.
pub fn similarity(a: Fingerprint, b: Fingerprint) Sim {
    if (a.valid == 0 or b.valid == 0) return .{ .score = 0, .inverted = false };
    const corr = correlation(&a.grid, &b.grid);
    const flat_a = a.contrast < 8;
    const flat_b = b.contrast < 8;
    if (flat_a or flat_b) return .{ .score = if (flat_a and flat_b) 700 else 150, .inverted = false };
    var ea: u32 = 0;
    var eb: u32 = 0;
    for (a.edge, b.edge) |x, y| {
        ea += x;
        eb += y;
    }
    var el1: u32 = 0;
    const sa = @max(ea, 16);
    const sb = @max(eb, 16);
    for (a.edge, b.edge) |x, y| el1 += @abs(@as(i32, @intCast(@as(u32, x) * 256 / sa)) - @as(i32, @intCast(@as(u32, y) * 256 / sb)));
    const edge_score: i32 = @max(0, 1000 - @as(i32, @intCast(el1)) * 2); // el1 0..512
    const ham: i32 = @intCast(@popCount(a.dhash ^ b.dhash));
    const inv = corr < 0;
    const eff_ham: i32 = if (inv) 64 - ham else ham;
    const ham_score: i32 = @max(0, 1000 - eff_ham * 30);
    const corr_score: i32 = @max(0, if (inv) -corr else corr);
    var score: i32 = @divTrunc(corr_score * 6 + ham_score * 2 + edge_score * 2, 10);
    if (inv) score -= 30;
    // Aspect penalty: a 3x wider control is not the same control.
    if (a.w > 0 and a.h > 0 and b.w > 0 and b.h > 0) {
        const ra: u32 = @as(u32, a.w) * 100 / a.h;
        const rb: u32 = @as(u32, b.w) * 100 / b.h;
        const hi = @max(ra, rb);
        const lo = @max(1, @min(ra, rb));
        if (hi * 10 > lo * 20) score -= 150;
    }
    return .{ .score = @intCast(std.math.clamp(score, 0, 1000)), .inverted = inv };
}

// ------------------------------------------------------------------------------------------------ region difference

pub const RegionDiff = struct {
    /// Pixels whose summed channel difference exceeds `thresh`.
    changed: u32,
    /// Sum of absolute channel differences (alpha ignored) clamped to u32.
    sad: u64,
    total_px: u32,
};

/// Compare region `r` of `a` and `b` (same geometry). SIMD over rows: 16 pixels per step.
pub fn regionDiff(a: Frame, b: Frame, r: Rect, thresh: u32) ?RegionDiff {
    if (!a.valid() or !b.valid() or a.w != b.w or a.h != b.h) return null;
    const c = a.clip(r) orelse return null;
    const w: usize = @intCast(c.w);
    var out: RegionDiff = .{ .changed = 0, .sad = 0, .total_px = @intCast(@as(u64, @intCast(c.w)) * @as(u64, @intCast(c.h))) };
    const V = @Vector(64, u8);
    const mask_a: @Vector(64, u8) = comptime blk: {
        var m: [64]u8 = undefined;
        for (&m, 0..) |*v, i| v.* = if (i % 4 == 3) 0 else 255;
        break :blk m;
    };
    var y: usize = 0;
    while (y < @as(usize, @intCast(c.h))) : (y += 1) {
        const off_a = (@as(usize, @intCast(c.y)) + y) * a.stride + @as(usize, @intCast(c.x)) * 4;
        const off_b = (@as(usize, @intCast(c.y)) + y) * b.stride + @as(usize, @intCast(c.x)) * 4;
        var i: usize = 0;
        while (i + 16 <= w) : (i += 16) {
            const va: V = a.px[off_a + i * 4 ..][0..64].*;
            const vb: V = b.px[off_b + i * 4 ..][0..64].*;
            // Wrapping subtraction: max >= min lane by lane, so it never wraps and equals the scalar @abs below. A
            // checked vector subtraction here makes ReleaseSafe aarch64 builds report a false overflow whenever d != 0.
            const d = (@max(va, vb) -% @min(va, vb)) & mask_a;
            out.sad += @reduce(.Add, @as(@Vector(64, u16), d));
            if (@reduce(.Or, d) != 0) {
                // Per-pixel channel sum for the threshold test (rare path: only rows that differ).
                const da: [64]u8 = d;
                var k: usize = 0;
                while (k < 16) : (k += 1) {
                    const s: u32 = @as(u32, da[k * 4]) + da[k * 4 + 1] + da[k * 4 + 2];
                    out.changed += @intFromBool(s > thresh);
                }
            }
        }
        while (i < w) : (i += 1) {
            const oa = off_a + i * 4;
            const ob = off_b + i * 4;
            const s: u32 = @as(u32, @intCast(@abs(@as(i32, a.px[oa]) - b.px[ob]))) + @abs(@as(i32, a.px[oa + 1]) - b.px[ob + 1]) + @abs(@as(i32, a.px[oa + 2]) - b.px[ob + 2]);
            out.sad += s;
            out.changed += @intFromBool(s > thresh);
        }
    }
    return out;
}

// ------------------------------------------------------------------------------------------------ template matching

pub const Mode = enum { sad, zsad };

pub const Match = struct {
    x: i32,
    y: i32,
    /// Mean absolute luma difference per template pixel x 16 (lower is better; 0 = identical).
    cost: u32,
    /// Best cost at a location at least half a template away from `x,y` (maxInt when none).
    second: u32,
    /// Positions whose full cost was evaluated (work counter).
    evaluated: u32,
};

pub inline fn sadRow(a: []const u8, b: []const u8, n: usize, bound: u32) u32 {
    var acc: u32 = 0;
    var i: usize = 0;
    const V = @Vector(16, u8);
    while (i + 16 <= n) : (i += 16) {
        const va: V = a[i..][0..16].*;
        const vb: V = b[i..][0..16].*;
        // max -% min never wraps (max >= min per lane); see regionDiff for why the subtraction is not checked.
        acc += @reduce(.Add, @as(@Vector(16, u16), @max(va, vb) -% @min(va, vb)));
        if (acc > bound) return acc;
    }
    while (i < n) : (i += 1) acc += @abs(@as(i32, a[i]) - @as(i32, b[i]));
    return acc;
}

pub inline fn zsadRow(a: []const u8, b: []const u8, n: usize, delta: i16) u32 {
    var acc: u32 = 0;
    var i: usize = 0;
    const V = @Vector(16, i16);
    const dv: V = @splat(delta);
    while (i + 16 <= n) : (i += 16) {
        const va: V = @as(@Vector(16, u8), a[i..][0..16].*);
        const vb: V = @as(@Vector(16, u8), b[i..][0..16].*);
        const d = va - vb - dv;
        acc += @reduce(.Add, @as(@Vector(16, u16), @bitCast(@abs(d))));
    }
    while (i < n) : (i += 1) acc += @abs(@as(i32, a[i]) - @as(i32, b[i]) - delta);
    return acc;
}

/// Find the luma template `tpl` (tw x th) inside `search` (clipped to the frame). `scratch` must hold the luma of the
/// clipped search region (w*h bytes). Coarse pass at stride 2 on every other template row, then a +-2 refinement.
/// Returns null when the region is smaller than the template or the buffers are too small.
pub fn matchTemplate(f: Frame, tpl: []const u8, tw: u32, th: u32, search: Rect, scratch: []u8, mode: Mode) ?Match {
    if (tw == 0 or th == 0 or tpl.len < tw * th) return null;
    const c = lumaRegion(f, search, scratch) orelse return null;
    const sw: u32 = @intCast(c.w);
    const sh: u32 = @intCast(c.h);
    if (sw < tw or sh < th) return null;
    const lum = scratch[0 .. sw * sh];
    const maxx = sw - tw;
    const maxy = sh - th;
    const npx: u32 = tw * th;

    var tmean: i32 = 0;
    if (mode == .zsad) {
        var s: u32 = 0;
        for (tpl[0..npx]) |v| s += v;
        tmean = @intCast(s / npx);
    }

    var best: u32 = std.math.maxInt(u32);
    var bx: u32 = 0;
    var by: u32 = 0;
    var second: u32 = std.math.maxInt(u32);
    var sx2: u32 = 0;
    var sy2: u32 = 0;
    var evaluated: u32 = 0;

    // Coarse: every second position, every second template row; cost scaled to a full-template estimate.
    var y: u32 = 0;
    while (y <= maxy) : (y += 2) {
        var x: u32 = 0;
        while (x <= maxx) : (x += 2) {
            const cost = costAt(lum, sw, tpl, tw, th, x, y, 2, mode, tmean, second);
            evaluated += 1;
            if (cost < best) {
                // The old best becomes the runner-up when it is far enough from the new best.
                if (best != std.math.maxInt(u32) and far(bx, by, x, y, tw, th)) {
                    second = best;
                    sx2 = bx;
                    sy2 = by;
                }
                best = cost;
                bx = x;
                by = y;
            } else if (cost < second and far(bx, by, x, y, tw, th)) {
                second = cost;
                sx2 = x;
                sy2 = y;
            }
        }
    }
    if (best == std.math.maxInt(u32)) return null;

    // Refine the winner at full resolution.
    var rb: u32 = std.math.maxInt(u32);
    var rx = bx;
    var ry = by;
    const ylo = by -| 2;
    const xlo = bx -| 2;
    var yy = ylo;
    while (yy <= @min(maxy, by + 2)) : (yy += 1) {
        var xx = xlo;
        while (xx <= @min(maxx, bx + 2)) : (xx += 1) {
            const cost = costAt(lum, sw, tpl, tw, th, xx, yy, 1, mode, tmean, rb);
            evaluated += 1;
            if (cost < rb) {
                rb = cost;
                rx = xx;
                ry = yy;
            }
        }
    }
    // Refine the runner-up too (so the ratio compares like with like).
    var rs: u32 = std.math.maxInt(u32);
    if (second != std.math.maxInt(u32)) {
        const ylo2 = sy2 -| 2;
        const xlo2 = sx2 -| 2;
        var y3 = ylo2;
        while (y3 <= @min(maxy, sy2 + 2)) : (y3 += 1) {
            var x3 = xlo2;
            while (x3 <= @min(maxx, sx2 + 2)) : (x3 += 1) {
                const cost = costAt(lum, sw, tpl, tw, th, x3, y3, 1, mode, tmean, rs);
                evaluated += 1;
                if (cost < rs) rs = cost;
            }
        }
    }
    return .{
        .x = c.x + @as(i32, @intCast(rx)),
        .y = c.y + @as(i32, @intCast(ry)),
        .cost = rb,
        .second = rs,
        .evaluated = evaluated,
    };
}

pub inline fn far(ax: u32, ay: u32, bx: u32, by: u32, tw: u32, th: u32) bool {
    const dx = if (ax > bx) ax - bx else bx - ax;
    const dy = if (ay > by) ay - by else by - ay;
    return dx >= tw / 2 or dy >= th / 2;
}

/// Mean absolute difference x 16 of the template at (x, y). `row_step` 2 samples every other row (coarse pass).
/// `bound` lets the caller abandon positions that cannot win (in the same x16 units).
pub fn costAt(lum: []const u8, sw: u32, tpl: []const u8, tw: u32, th: u32, x: u32, y: u32, row_step: u32, mode: Mode, tmean: i32, bound: u32) u32 {
    var total: u32 = 0;
    var rows: u32 = 0;
    // Bound in raw-sum units.
    const rows_total = (th + row_step - 1) / row_step;
    const bound_raw: u32 = if (bound == std.math.maxInt(u32)) std.math.maxInt(u32) else @as(u32, @intCast(@min(@as(u64, bound) * tw * rows_total / 16 + 1, std.math.maxInt(u32))));
    var delta: i16 = 0;
    if (mode == .zsad) {
        // Window mean over the sampled rows.
        var s: u32 = 0;
        var r: u32 = 0;
        while (r < th) : (r += row_step) {
            const o = (y + r) * sw + x;
            for (lum[o .. o + tw]) |v| s += v;
        }
        const wmean: i32 = @intCast(s / (tw * rows_total));
        delta = @intCast(wmean - tmean);
    }
    var r: u32 = 0;
    while (r < th) : (r += row_step) {
        const o = (y + r) * sw + x;
        const to = r * tw;
        total += switch (mode) {
            .sad => sadRow(lum[o .. o + tw], tpl[to .. to + tw], tw, bound_raw -| total),
            .zsad => zsadRow(lum[o .. o + tw], tpl[to .. to + tw], tw, delta),
        };
        rows += 1;
        if (total > bound_raw) return std.math.maxInt(u32) - 1;
    }
    return @intCast(@min(@as(u64, total) * 16 / (@as(u64, tw) * rows), std.math.maxInt(u32) - 2));
}

// ------------------------------------------------------------------------------------------------ tests
