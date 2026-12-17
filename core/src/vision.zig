//! Local visual processing for BGRA frames (sans-I/O, no allocation, caller-provided scratch).
//!
//! Everything here works on regions, never on the whole frame:
//!   * `fingerprint`    compact appearance descriptor of a region (64-bit difference hash, 4x4 luma grid, 4x4 edge
//!                      energy, mean colour). 56 bytes. Resolution-normalised, so a resized control keeps its print.
//!   * `similarity`     0..1000 between two prints; also recognises a polarity-inverted (dark/light theme) match.
//!   * `regionDiff`     SIMD pixel difference of one region between two frames (changed pixels + summed difference).
//!   * `matchTemplate`  coarse-to-fine SAD / zero-mean SAD search of a luma template in a bounded window, with the
//!                      runner-up score so callers can refuse ambiguous matches.
//! Luma is the integer approximation (29 B + 150 G + 77 R) >> 8. Vector paths use explicit @Vector.
const std = @import("std");
const abi = @import("abi.zig");
pub const Rect = abi.Rect;

pub const Frame = struct {
    px: []const u8,
    w: u32,
    h: u32,
    /// Bytes per row.
    stride: u32,

    pub fn valid(f: Frame) bool {
        return f.w > 0 and f.h > 0 and f.stride >= f.w * 4 and f.px.len >= @as(usize, f.stride) * (f.h - 1) + @as(usize, f.w) * 4;
    }

    /// Clip a rect to the frame. Null when empty.
    pub fn clip(f: Frame, r: Rect) ?Rect {
        const x0 = std.math.clamp(@as(i64, r.x), 0, f.w);
        const y0 = std.math.clamp(@as(i64, r.y), 0, f.h);
        const x1 = std.math.clamp(@as(i64, r.x) + @max(@as(i64, r.w), 0), 0, f.w);
        const y1 = std.math.clamp(@as(i64, r.y) + @max(@as(i64, r.h), 0), 0, f.h);
        if (x1 <= x0 or y1 <= y0) return null;
        return .{ .x = @intCast(x0), .y = @intCast(y0), .w = @intCast(x1 - x0), .h = @intCast(y1 - y0) };
    }
};

inline fn lumaAt(f: Frame, x: u32, y: u32) u32 {
    const i = @as(usize, y) * f.stride + @as(usize, x) * 4;
    return (29 * @as(u32, f.px[i]) + 150 * @as(u32, f.px[i + 1]) + 77 * @as(u32, f.px[i + 2])) >> 8;
}

// ------------------------------------------------------------------------------------------------ luma rows (SIMD)

const lane = 16; // pixels per vector step
const idx_b: @Vector(lane, i32) = blk: {
    var m: [lane]i32 = undefined;
    for (&m, 0..) |*v, i| v.* = @intCast(i * 4);
    break :blk m;
};
const idx_g: @Vector(lane, i32) = blk: {
    var m: [lane]i32 = undefined;
    for (&m, 0..) |*v, i| v.* = @intCast(i * 4 + 1);
    break :blk m;
};
const idx_r: @Vector(lane, i32) = blk: {
    var m: [lane]i32 = undefined;
    for (&m, 0..) |*v, i| v.* = @intCast(i * 4 + 2);
    break :blk m;
};

/// Luma of `n` consecutive BGRA pixels starting at `src` into `dst[0..n]`.
pub fn lumaRow(src: []const u8, dst: []u8, n: usize) void {
    std.debug.assert(src.len >= n * 4 and dst.len >= n);
    var i: usize = 0;
    while (i + lane <= n) : (i += lane) {
        const v: @Vector(lane * 4, u8) = src[i * 4 ..][0 .. lane * 4].*;
        const b: @Vector(lane, u16) = @shuffle(u8, v, undefined, idx_b);
        const g: @Vector(lane, u16) = @shuffle(u8, v, undefined, idx_g);
        const r: @Vector(lane, u16) = @shuffle(u8, v, undefined, idx_r);
        const y = (b * @as(@Vector(lane, u16), @splat(29)) + g * @as(@Vector(lane, u16), @splat(150)) + r * @as(@Vector(lane, u16), @splat(77))) >> @as(@Vector(lane, u4), @splat(8));
        dst[i..][0..lane].* = @as(@Vector(lane, u8), @intCast(y));
    }
    while (i < n) : (i += 1) {
        dst[i] = @intCast((29 * @as(u32, src[i * 4]) + 150 * @as(u32, src[i * 4 + 1]) + 77 * @as(u32, src[i * 4 + 2])) >> 8);
    }
}

/// Luma of a (clipped) region into `dst` (row-major, stride = region width). Returns the clipped rect.
pub fn lumaRegion(f: Frame, r: Rect, dst: []u8) ?Rect {
    const c = f.clip(r) orelse return null;
    const w: usize = @intCast(c.w);
    const h: usize = @intCast(c.h);
    if (dst.len < w * h) return null;
    var y: usize = 0;
    while (y < h) : (y += 1) {
        const off = (@as(usize, @intCast(c.y)) + y) * f.stride + @as(usize, @intCast(c.x)) * 4;
        lumaRow(f.px[off..], dst[y * w ..], w);
    }
    return c;
}

// ------------------------------------------------------------------------------------------------ fingerprints

pub const patch_n = 16;

pub const Fingerprint = extern struct {
    dhash: u64 = 0,
    /// 8x8 mean luma.
    grid: [64]u8 = @splat(0),
    /// 4x4 mean gradient energy.
    edge: [16]u8 = @splat(0),
    mean_bgr: [3]u8 = @splat(0),
    contrast: u8 = 0,
    w: u16 = 0,
    h: u16 = 0,
    /// 0 = never computed.
    valid: u32 = 0,
};

/// Area-averaged luma of region `r` resampled to ow x oh (each output cell averages at most 5x5 samples).
pub fn lumaPatch(f: Frame, r: Rect, out: []u8, ow: u32, oh: u32) bool {
    const c = f.clip(r) orelse return false;
    if (out.len < ow * oh or ow == 0 or oh == 0) return false;
    const cw: u64 = @intCast(c.w);
    const ch: u64 = @intCast(c.h);
    var oy: u32 = 0;
    while (oy < oh) : (oy += 1) {
        const y0: u32 = @intCast(@as(u64, @intCast(c.y)) + oy * ch / oh);
        const y1: u32 = @max(y0 + 1, @as(u32, @intCast(@as(u64, @intCast(c.y)) + (oy + 1) * ch / oh)));
        const sy = @max(1, (y1 - y0) / 5);
        var ox: u32 = 0;
        while (ox < ow) : (ox += 1) {
            const x0: u32 = @intCast(@as(u64, @intCast(c.x)) + ox * cw / ow);
            const x1: u32 = @max(x0 + 1, @as(u32, @intCast(@as(u64, @intCast(c.x)) + (ox + 1) * cw / ow)));
            const sx = @max(1, (x1 - x0) / 5);
            var sum: u32 = 0;
            var n: u32 = 0;
            var y = y0;
            while (y < y1 and y < f.h) : (y += sy) {
                var x = x0;
                while (x < x1 and x < f.w) : (x += sx) {
                    sum += lumaAt(f, x, y);
                    n += 1;
                }
            }
            out[oy * ow + ox] = if (n == 0) 0 else @intCast(sum / n);
        }
    }
    return true;
}

/// Appearance descriptor of `r`. Null when the region is empty or smaller than 2x2 pixels.
pub fn fingerprint(f: Frame, r: Rect) ?Fingerprint {
    const c = f.clip(r) orelse return null;
    if (c.w < 2 or c.h < 2) return null;
    var p: [patch_n * patch_n]u8 = undefined;
    if (!lumaPatch(f, c, &p, patch_n, patch_n)) return null;
    var fp: Fingerprint = .{ .w = @intCast(@min(c.w, 65535)), .h = @intCast(@min(c.h, 65535)), .valid = 1 };

    // 8x8 grid of 2x2 block means; 4x4 grid of edge energy.
    var gsum: u32 = 0;
    var by: usize = 0;
    while (by < 8) : (by += 1) {
        var bx: usize = 0;
        while (bx < 8) : (bx += 1) {
            const pi0 = (by * 2) * patch_n + bx * 2;
            const s: u32 = @as(u32, p[pi0]) + p[pi0 + 1] + p[pi0 + patch_n] + p[pi0 + patch_n + 1];
            fp.grid[by * 8 + bx] = @intCast(s / 4);
            gsum += s / 4;
        }
    }
    by = 0;
    while (by < 4) : (by += 1) {
        var bx: usize = 0;
        while (bx < 4) : (bx += 1) {
            var e: u32 = 0;
            var yy: usize = 0;
            while (yy < 4) : (yy += 1) {
                var xx: usize = 0;
                while (xx < 4) : (xx += 1) {
                    const x = bx * 4 + xx;
                    const y = by * 4 + yy;
                    const v: i32 = p[y * patch_n + x];
                    const gx: i32 = if (x + 1 < patch_n) @as(i32, p[y * patch_n + x + 1]) - v else 0;
                    const gy: i32 = if (y + 1 < patch_n) @as(i32, p[(y + 1) * patch_n + x]) - v else 0;
                    e += @abs(gx) + @abs(gy);
                }
            }
            fp.edge[by * 4 + bx] = @intCast(@min(255, e / 4));
        }
    }
    const gmean = gsum / 64;
    var dev: u32 = 0;
    for (fp.grid) |g| dev += @abs(@as(i32, g) - @as(i32, @intCast(gmean)));
    fp.contrast = @intCast(@min(255, dev / 64 * 4));

    // 9x8 difference hash.
    var d: [9 * 8]u8 = undefined;
    if (!lumaPatch(f, c, &d, 9, 8)) return null;
    var h: u64 = 0;
    var bit: u6 = 0;
    var y: usize = 0;
    while (y < 8) : (y += 1) {
        var x: usize = 0;
        while (x < 8) : (x += 1) {
            if (d[y * 9 + x] < d[y * 9 + x + 1]) h |= @as(u64, 1) << bit;
            bit +%= 1;
        }
    }
    fp.dhash = h;

    // Mean colour on a sparse sample grid.
    var sb: u32 = 0;
    var sg: u32 = 0;
    var sr: u32 = 0;
    var n: u32 = 0;
    var sy: u32 = 0;
    while (sy < 6) : (sy += 1) {
        var sx: u32 = 0;
        while (sx < 6) : (sx += 1) {
            const px: u32 = @intCast(@as(i64, c.x) + @divTrunc((@as(i64, c.w) * (2 * sx + 1)), 12));
            const py: u32 = @intCast(@as(i64, c.y) + @divTrunc((@as(i64, c.h) * (2 * sy + 1)), 12));
            const i = @as(usize, py) * f.stride + @as(usize, px) * 4;
            sb += f.px[i];
            sg += f.px[i + 1];
            sr += f.px[i + 2];
            n += 1;
        }
    }
    fp.mean_bgr = .{ @intCast(sb / n), @intCast(sg / n), @intCast(sr / n) };
    return fp;
}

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
    if (a.w != b.w or a.h != b.h) return null;
    const c = a.clip(r) orelse return null;
    const w: usize = @intCast(c.w);
    var out: RegionDiff = .{ .changed = 0, .sad = 0, .total_px = @intCast(c.w * c.h) };
    const V = @Vector(64, u8);
    const mask_a: @Vector(64, u8) = comptime blk: {
        var m: [64]u8 = undefined;
        for (&m, 0..) |*v, i| v.* = if (i % 4 == 3) 0 else 255;
        break :blk m;
    };
    var y: usize = 0;
    while (y < @as(usize, @intCast(c.h))) : (y += 1) {
        const off = (@as(usize, @intCast(c.y)) + y) * a.stride + @as(usize, @intCast(c.x)) * 4;
        var i: usize = 0;
        while (i + 16 <= w) : (i += 16) {
            const va: V = a.px[off + i * 4 ..][0..64].*;
            const vb: V = b.px[off + i * 4 ..][0..64].*;
            const d = (@max(va, vb) - @min(va, vb)) & mask_a;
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
            const o = off + i * 4;
            const s: u32 = @as(u32, @intCast(@abs(@as(i32, a.px[o]) - b.px[o]))) + @abs(@as(i32, a.px[o + 1]) - b.px[o + 1]) + @abs(@as(i32, a.px[o + 2]) - b.px[o + 2]);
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

inline fn sadRow(a: []const u8, b: []const u8, n: usize, bound: u32) u32 {
    var acc: u32 = 0;
    var i: usize = 0;
    const V = @Vector(16, u8);
    while (i + 16 <= n) : (i += 16) {
        const va: V = a[i..][0..16].*;
        const vb: V = b[i..][0..16].*;
        acc += @reduce(.Add, @as(@Vector(16, u16), @max(va, vb) - @min(va, vb)));
        if (acc > bound) return acc;
    }
    while (i < n) : (i += 1) acc += @abs(@as(i32, a[i]) - @as(i32, b[i]));
    return acc;
}

inline fn zsadRow(a: []const u8, b: []const u8, n: usize, delta: i16) u32 {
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
            const cost = costAt(lum, sw, tpl, tw, th, x, y, 2, mode, tmean, @min(best, second) +| 0);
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

inline fn far(ax: u32, ay: u32, bx: u32, by: u32, tw: u32, th: u32) bool {
    const dx = if (ax > bx) ax - bx else bx - ax;
    const dy = if (ay > by) ay - by else by - ay;
    return dx >= tw / 2 or dy >= th / 2;
}

/// Mean absolute difference x 16 of the template at (x, y). `row_step` 2 samples every other row (coarse pass).
/// `bound` lets the caller abandon positions that cannot win (in the same x16 units).
fn costAt(lum: []const u8, sw: u32, tpl: []const u8, tw: u32, th: u32, x: u32, y: u32, row_step: u32, mode: Mode, tmean: i32, bound: u32) u32 {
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

fn testFrame(buf: []u8, w: u32, h: u32, bg: u8) Frame {
    @memset(buf, bg);
    var i: usize = 3;
    while (i < buf.len) : (i += 4) buf[i] = 255;
    return .{ .px = buf, .w = w, .h = h, .stride = w * 4 };
}

fn fillRect(buf: []u8, w: u32, r: Rect, v: u8) void {
    var y: i32 = r.y;
    while (y < r.y + r.h) : (y += 1) {
        var x: i32 = r.x;
        while (x < r.x + r.w) : (x += 1) {
            const i = (@as(usize, @intCast(y)) * w + @as(usize, @intCast(x))) * 4;
            buf[i] = v;
            buf[i + 1] = v;
            buf[i + 2] = v;
        }
    }
}

/// Deterministic textured "button": border, a glyph-like bar pattern and a stroke.
fn drawControl(buf: []u8, w: u32, x: i32, y: i32, seed: u32, bg: u8, fg: u8) void {
    fillRect(buf, w, .{ .x = x, .y = y, .w = 40, .h = 24 }, bg);
    fillRect(buf, w, .{ .x = x, .y = y, .w = 40, .h = 1 }, fg);
    fillRect(buf, w, .{ .x = x, .y = y + 23, .w = 40, .h = 1 }, fg);
    fillRect(buf, w, .{ .x = x, .y = y, .w = 1, .h = 24 }, fg);
    fillRect(buf, w, .{ .x = x + 39, .y = y, .w = 1, .h = 24 }, fg);
    var s = seed *% 2654435761 +% 12345;
    var k: i32 = 0;
    while (k < 5) : (k += 1) {
        s = s *% 1103515245 +% 12345;
        const bx: i32 = 4 + @as(i32, @intCast((s >> 16) % 24));
        const by: i32 = 4 + @as(i32, @intCast((s >> 8) % 14));
        fillRect(buf, w, .{ .x = x + bx, .y = y + by, .w = 3 + @as(i32, @intCast(s % 6)), .h = 2 }, fg);
    }
}

test "fingerprint: same control matches, different controls differ, brightness shift tolerated" {
    var buf: [200 * 100 * 4]u8 = undefined;
    const f = testFrame(&buf, 200, 100, 220);
    drawControl(&buf, 200, 10, 10, 1, 200, 40);
    drawControl(&buf, 200, 100, 50, 1, 200, 40); // same control elsewhere
    drawControl(&buf, 200, 100, 10, 2, 200, 40); // different control
    const a = fingerprint(f, .{ .x = 10, .y = 10, .w = 40, .h = 24 }).?;
    const b = fingerprint(f, .{ .x = 100, .y = 50, .w = 40, .h = 24 }).?;
    const c = fingerprint(f, .{ .x = 100, .y = 10, .w = 40, .h = 24 }).?;
    try std.testing.expect(similarity(a, b).score > 950);
    try std.testing.expect(similarity(a, c).score < 800);
    // Brighter theme of the same control still matches well.
    var buf2: [200 * 100 * 4]u8 = undefined;
    const f2 = testFrame(&buf2, 200, 100, 235);
    drawControl(&buf2, 200, 10, 10, 1, 225, 70);
    const d = fingerprint(f2, .{ .x = 10, .y = 10, .w = 40, .h = 24 }).?;
    try std.testing.expect(similarity(a, d).score > 800);
}

test "fingerprint: inverted theme recognised, unrelated flat region is not" {
    var buf: [200 * 100 * 4]u8 = undefined;
    const f = testFrame(&buf, 200, 100, 220);
    drawControl(&buf, 200, 10, 10, 7, 210, 30);
    var buf2: [200 * 100 * 4]u8 = undefined;
    const f2 = testFrame(&buf2, 200, 100, 35);
    drawControl(&buf2, 200, 10, 10, 7, 45, 225); // inverted polarity
    const a = fingerprint(f, .{ .x = 10, .y = 10, .w = 40, .h = 24 }).?;
    const b = fingerprint(f2, .{ .x = 10, .y = 10, .w = 40, .h = 24 }).?;
    const s = similarity(a, b);
    try std.testing.expect(s.inverted);
    try std.testing.expect(s.score > 700);
    const flat = fingerprint(f, .{ .x = 150, .y = 70, .w = 40, .h = 24 }).?;
    try std.testing.expect(similarity(a, flat).score < 700);
}

test "regionDiff counts changed pixels exactly (SIMD vs scalar)" {
    var a_buf: [64 * 40 * 4]u8 = undefined;
    var b_buf: [64 * 40 * 4]u8 = undefined;
    const fa = testFrame(&a_buf, 64, 40, 100);
    const fb = testFrame(&b_buf, 64, 40, 100);
    const none = regionDiff(fa, fb, .{ .x = 0, .y = 0, .w = 64, .h = 40 }, 0).?;
    try std.testing.expectEqual(@as(u32, 0), none.changed);
    fillRect(&b_buf, 64, .{ .x = 5, .y = 7, .w = 21, .h = 9 }, 180);
    const d = regionDiff(fa, fb, .{ .x = 0, .y = 0, .w = 64, .h = 40 }, 30).?;
    try std.testing.expectEqual(@as(u32, 21 * 9), d.changed);
    // region that excludes the change sees nothing
    const e = regionDiff(fa, fb, .{ .x = 30, .y = 0, .w = 34, .h = 40 }, 30).?;
    try std.testing.expectEqual(@as(u32, 0), e.changed);
    // odd width exercises the scalar tail
    const t = regionDiff(fa, fb, .{ .x = 3, .y = 5, .w = 23, .h = 11 }, 30).?;
    try std.testing.expectEqual(@as(u32, 21 * 9), t.changed);
}

test "matchTemplate finds a moved control and reports ambiguity for repeated ones" {
    var buf: [240 * 120 * 4]u8 = undefined;
    const f = testFrame(&buf, 240, 120, 220);
    drawControl(&buf, 240, 150, 60, 3, 200, 40);
    var tpl: [40 * 24]u8 = undefined;
    // template taken from a render of the same control at a different position
    var tbuf: [60 * 40 * 4]u8 = undefined;
    const tf = testFrame(&tbuf, 60, 40, 220);
    drawControl(&tbuf, 60, 5, 5, 3, 200, 40);
    try std.testing.expect(lumaPatchExact(tf, .{ .x = 5, .y = 5, .w = 40, .h = 24 }, &tpl));
    var scratch: [240 * 120]u8 = undefined;
    const m = matchTemplate(f, &tpl, 40, 24, .{ .x = 100, .y = 30, .w = 140, .h = 90 }, &scratch, .sad).?;
    try std.testing.expectEqual(@as(i32, 150), m.x);
    try std.testing.expectEqual(@as(i32, 60), m.y);
    try std.testing.expect(m.cost < 4);
    try std.testing.expect(m.second > m.cost * 4 + 16);
    // A second identical control makes the match ambiguous: runner-up cost is as low as the winner's.
    drawControl(&buf, 240, 110, 35, 3, 200, 40);
    const amb = matchTemplate(f, &tpl, 40, 24, .{ .x = 100, .y = 30, .w = 140, .h = 90 }, &scratch, .sad).?;
    try std.testing.expect(amb.second <= amb.cost + 8);
}

test "matchTemplate zsad tolerates a brightness shift that defeats plain sad" {
    var buf: [240 * 120 * 4]u8 = undefined;
    const f = testFrame(&buf, 240, 120, 235);
    drawControl(&buf, 240, 140, 50, 9, 225, 90);
    drawControl(&buf, 240, 30, 20, 4, 225, 90); // decoy
    var tpl: [40 * 24]u8 = undefined;
    var tbuf: [60 * 40 * 4]u8 = undefined;
    const tf = testFrame(&tbuf, 60, 40, 200);
    drawControl(&tbuf, 60, 5, 5, 9, 190, 55);
    try std.testing.expect(lumaPatchExact(tf, .{ .x = 5, .y = 5, .w = 40, .h = 24 }, &tpl));
    var scratch: [240 * 120]u8 = undefined;
    const z = matchTemplate(f, &tpl, 40, 24, .{ .x = 0, .y = 0, .w = 240, .h = 120 }, &scratch, .zsad).?;
    try std.testing.expectEqual(@as(i32, 140), z.x);
    try std.testing.expectEqual(@as(i32, 50), z.y);
}

test "matchTemplate bounds and rejects" {
    var buf: [32 * 32 * 4]u8 = undefined;
    const f = testFrame(&buf, 32, 32, 10);
    var tpl: [40 * 40]u8 = @splat(0);
    var scratch: [32 * 32]u8 = undefined;
    try std.testing.expect(matchTemplate(f, &tpl, 40, 40, .{ .x = 0, .y = 0, .w = 32, .h = 32 }, &scratch, .sad) == null);
    var small: [4]u8 = undefined;
    try std.testing.expect(matchTemplate(f, tpl[0..16], 4, 4, .{ .x = 0, .y = 0, .w = 32, .h = 32 }, &small, .sad) == null);
    try std.testing.expect(fingerprint(f, .{ .x = 100, .y = 100, .w = 5, .h = 5 }) == null);
}

/// Test helper: exact (unscaled) luma of a region.
fn lumaPatchExact(f: Frame, r: Rect, out: []u8) bool {
    return lumaRegion(f, r, out) != null;
}
