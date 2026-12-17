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
const vision_match = @import("vision_match.zig");
const vision_test = @import("vision_test.zig");
pub const Sim = vision_match.Sim;
pub const correlation = vision_match.correlation;
pub const similarity = vision_match.similarity;
pub const RegionDiff = vision_match.RegionDiff;
pub const regionDiff = vision_match.regionDiff;
pub const Mode = vision_match.Mode;
pub const Match = vision_match.Match;
const sadRow = vision_match.sadRow;
const zsadRow = vision_match.zsadRow;
pub const matchTemplate = vision_match.matchTemplate;
const far = vision_match.far;
const costAt = vision_match.costAt;
const testFrame = vision_test.testFrame;
const fillRect = vision_test.fillRect;
const drawControl = vision_test.drawControl;
const lumaPatchExact = vision_test.lumaPatchExact;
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


test {
    _ = vision_match;
    _ = vision_test;
}
