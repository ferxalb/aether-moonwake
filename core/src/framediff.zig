//! SIMD tile differencing of consecutive BGRA frames (sans-I/O, no allocation).
//!
//! Used by hosts that have no OS damage information (CoreGraphics capture in the headless runtime, X11 without
//! XDamage): it turns two frames into dirty rects for MOONWAKE_EV_FRAME, gives settle detection ("nothing changed for
//! N ms"), and powers the pre-action pixel check. Work is proportional to the frame (one pass, 32-byte vectors) and
//! exits a tile at its first differing row, so an unchanged screen costs one memcmp-speed pass and a changed tile
//! costs only up to its first difference.
const std = @import("std");
const abi = @import("abi.zig");

pub const Rect = abi.Rect;

/// Marks tiles whose content differs between `a` and `b` (same size, `stride` bytes per row, 4 bytes per pixel).
/// `dirty` must hold ceil(w/tile)*ceil(h/tile) bits as bytes (one byte per tile). Returns the number of dirty tiles.
pub fn diffTiles(a: []const u8, b: []const u8, w: u32, h: u32, stride: u32, tile: u32, dirty: []u8) u32 {
    if (tile == 0 or w == 0 or h == 0) return 0;
    const tw = (w + tile - 1) / tile;
    const th = (h + tile - 1) / tile;
    std.debug.assert(dirty.len >= tw * th);
    var n: u32 = 0;
    var ty: u32 = 0;
    while (ty < th) : (ty += 1) {
        const y0 = ty * tile;
        const y1 = @min(y0 + tile, h);
        var tx: u32 = 0;
        while (tx < tw) : (tx += 1) {
            const x0 = tx * tile * 4;
            const x1 = @min((tx + 1) * tile, w) * 4;
            var differs = false;
            var y = y0;
            while (y < y1) : (y += 1) {
                const off = @as(usize, y) * stride;
                if (!rowEqual(a[off + x0 .. off + x1], b[off + x0 .. off + x1])) {
                    differs = true;
                    break;
                }
            }
            dirty[ty * tw + tx] = @intFromBool(differs);
            n += @intFromBool(differs);
        }
    }
    return n;
}

inline fn rowEqual(a: []const u8, b: []const u8) bool {
    const V = @Vector(32, u8);
    var i: usize = 0;
    while (i + 32 <= a.len) : (i += 32) {
        const va: V = a[i..][0..32].*;
        const vb: V = b[i..][0..32].*;
        if (@reduce(.Or, va != vb)) return false;
    }
    return std.mem.eql(u8, a[i..], b[i..]);
}

/// Merges dirty tiles into at most `out.len` rects (row runs, then vertical merging of equal runs, then bounding
/// unions when out of space). Pixel coordinates, clipped to w×h.
pub fn tilesToRects(dirty: []const u8, w: u32, h: u32, tile: u32, out: []Rect) u32 {
    if (tile == 0 or w == 0 or h == 0 or out.len == 0) return 0;
    const tw = (w + tile - 1) / tile;
    const th = (h + tile - 1) / tile;
    var n: u32 = 0;
    var ty: u32 = 0;
    while (ty < th) : (ty += 1) {
        var tx: u32 = 0;
        while (tx < tw) {
            if (dirty[ty * tw + tx] == 0) {
                tx += 1;
                continue;
            }
            const start = tx;
            while (tx < tw and dirty[ty * tw + tx] != 0) tx += 1;
            const r: Rect = .{
                .x = @intCast(start * tile),
                .y = @intCast(ty * tile),
                .w = @intCast(@min(tx * tile, w) - start * tile),
                .h = @intCast(@min((ty + 1) * tile, h) - ty * tile),
            };
            // extend a rect from the previous row with the same horizontal span
            var merged = false;
            var k: u32 = 0;
            while (k < n) : (k += 1) {
                const o = &out[k];
                if (o.x == r.x and o.w == r.w and o.y + o.h == r.y) {
                    o.h += r.h;
                    merged = true;
                    break;
                }
            }
            if (merged) continue;
            if (n < out.len) {
                out[n] = r;
                n += 1;
            } else {
                // out of rects: grow the last one to cover (conservative: over-reports, never under-reports)
                out[n - 1] = unite(out[n - 1], r);
            }
        }
    }
    return n;
}

pub fn unite(a: Rect, b: Rect) Rect {
    const x0 = @min(@as(i64, a.x), b.x);
    const y0 = @min(@as(i64, a.y), b.y);
    const x1 = @max(@as(i64, a.x) + a.w, @as(i64, b.x) + b.w);
    const y1 = @max(@as(i64, a.y) + a.h, @as(i64, b.y) + b.h);
    return .{ .x = @intCast(x0), .y = @intCast(y0), .w = @intCast(@min(x1 - x0, std.math.maxInt(i32))), .h = @intCast(@min(y1 - y0, std.math.maxInt(i32))) };
}

/// Mean absolute difference over a region, per channel byte, scaled 0..255 (pixel change score for the pre-action
/// check and post-action verification).
pub fn regionChange(a: []const u8, b: []const u8, stride: u32, r: Rect) u32 {
    if (r.w <= 0 or r.h <= 0 or stride == 0) return 0;
    const stride_u: usize = stride;
    const frame_len = @min(a.len, b.len);
    const max_w: i64 = @intCast(stride_u / 4);
    const cx0 = std.math.clamp(@as(i64, r.x), 0, max_w);
    const cx1 = std.math.clamp(@as(i64, r.x) + r.w, 0, max_w);
    if (cx1 <= cx0) return 0;
    // Rows that hold every requested byte: the last row may lack its stride padding (as in vision.Frame.valid).
    const row_end: usize = @intCast(cx1 * 4);
    const max_h: i64 = if (frame_len < row_end) 0 else @intCast((frame_len - row_end) / stride_u + 1);
    const cy0 = std.math.clamp(@as(i64, r.y), 0, max_h);
    const cy1 = std.math.clamp(@as(i64, r.y) + r.h, 0, max_h);
    if (cy1 <= cy0) return 0;
    var sum: u64 = 0;
    const x0: usize = @intCast(cx0 * 4);
    const x1 = row_end;
    var y: usize = @intCast(cy0);
    const y_end: usize = @intCast(cy1);
    const V = @Vector(32, u8);
    while (y < y_end) : (y += 1) {
        const off = y * stride_u;
        const ra = a[off + x0 .. off + x1];
        const rb = b[off + x0 .. off + x1];
        var i: usize = 0;
        while (i + 32 <= ra.len) : (i += 32) {
            const va: V = ra[i..][0..32].*;
            const vb: V = rb[i..][0..32].*;
            // max -% min never wraps (max >= min per lane); a checked vector subtraction here is falsely reported as
            // overflow by ReleaseSafe aarch64 builds (see vision_match.regionDiff).
            const d = @max(va, vb) -% @min(va, vb);
            sum += @reduce(.Add, @as(@Vector(32, u16), d));
        }
        while (i < ra.len) : (i += 1) sum += @max(ra[i], rb[i]) - @min(ra[i], rb[i]);
    }
    const n: u64 = @as(u64, @intCast(cx1 - cx0)) * @as(u64, @intCast(cy1 - cy0)) * 4;
    return @intCast(sum / n);
}

test "diffTiles and tilesToRects find exactly the changed region" {
    const w = 100;
    const h = 70;
    const stride = w * 4;
    var a: [w * h * 4]u8 = @splat(0);
    var b: [w * h * 4]u8 = @splat(0);
    // change one pixel at (40, 33) and a block at (0..10, 60..70)
    b[33 * stride + 40 * 4] = 9;
    for (60..70) |y| for (0..10) |x| {
        b[y * stride + x * 4 + 1] = 200;
    };
    var dirty: [7 * 5]u8 = undefined;
    const n = diffTiles(&a, &b, w, h, stride, 16, &dirty);
    try std.testing.expectEqual(@as(u32, 3), n); // the block straddles two tile rows
    var rects: [4]Rect = undefined;
    const nr = tilesToRects(&dirty, w, h, 16, &rects);
    try std.testing.expectEqual(@as(u32, 2), nr);
    try std.testing.expectEqual(Rect{ .x = 32, .y = 32, .w = 16, .h = 16 }, rects[0]);
    try std.testing.expectEqual(Rect{ .x = 0, .y = 48, .w = 16, .h = 22 }, rects[1]);
    try std.testing.expect(regionChange(&a, &b, stride, .{ .x = 0, .y = 60, .w = 10, .h = 10 }) == 50);
    try std.testing.expectEqual(@as(u32, 0), diffTiles(&a, &a, w, h, stride, 16, &dirty));
}

test "framediff handles zero tile, empty output slice, and out-of-bounds rects" {
    var a: [16 * 16 * 4]u8 = @splat(0);
    var b: [16 * 16 * 4]u8 = @splat(255);
    var dirty: [1]u8 = .{1};
    var empty: [0]Rect = .{};
    try std.testing.expectEqual(@as(u32, 0), diffTiles(&a, &b, 16, 16, 64, 0, &dirty));
    try std.testing.expectEqual(@as(u32, 0), tilesToRects(&dirty, 16, 16, 16, &empty));
    try std.testing.expectEqual(@as(u32, 0), tilesToRects(&dirty, 16, 16, 0, &empty));
    try std.testing.expectEqual(@as(u32, 255), regionChange(&a, &b, 64, .{ .x = -10, .y = -10, .w = 100, .h = 100 }));
    try std.testing.expectEqual(@as(u32, 0), regionChange(&a, &b, 64, .{ .x = 1_500_000_000, .y = 0, .w = 1_500_000_000, .h = 10 }));
    try std.testing.expectEqual(@as(u32, 0), regionChange(&a, &b, 0, .{ .x = 0, .y = 0, .w = 1, .h = 1 }));
}

test "regionChange keeps a final row without stride padding and skips rows with missing pixels" {
    // 4 px wide, 24-byte stride, 2 rows; the last row ends after its 16 pixel bytes.
    const a: [24 + 16]u8 = @splat(0);
    var b = a;
    @memset(b[24..], 80);
    const last: Rect = .{ .x = 0, .y = 1, .w = 4, .h = 1 };
    try std.testing.expectEqual(@as(u32, 80), regionChange(&a, &b, 24, last));
    try std.testing.expectEqual(@as(u32, 40), regionChange(&a, &b, 24, .{ .x = 0, .y = 0, .w = 4, .h = 2 }));
    try std.testing.expectEqual(@as(u32, 0), regionChange(a[0..39], b[0..39], 24, last));
    try std.testing.expectEqual(@as(u32, 0), regionChange(a[0..8], b[0..8], 24, .{ .x = 0, .y = 0, .w = 4, .h = 1 }));
}
