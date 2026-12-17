//! Tile damage map. Bounded: storage is carved from caller memory at create; no allocation afterwards.
//!
//! Two pieces of state per display:
//!   * `dirty`  : bitset of tiles changed since the last observation was emitted (what the model has not seen).
//!   * `seq`    : world sequence number of the last change per tile (used to invalidate stale actions).
const std = @import("std");
const abi = @import("abi.zig");
const damage_test = @import("damage_test.zig");
const mkMap = damage_test.mkMap;
pub const Rect = abi.Rect;

pub const TileMap = struct {
    w: u32,
    h: u32,
    tile_shift: u5,
    tx: u32, // tiles per row
    ty: u32, // tile rows
    words_per_row: u32,
    dirty: []u64, // ty * words_per_row
    aux: []u64, // same shape as dirty: scratch for keepOnly
    seq: []u64, // ty * tx
    dirty_count: u32 = 0,

    pub fn words(tx: u32, ty: u32) usize {
        return @as(usize, ty) * ((tx + 63) / 64);
    }

    /// `bits` holds 2 * words(tx, ty): the dirty set and an equally sized scratch bitmap.
    pub fn init(w: u32, h: u32, tile_px: u32, bits: []u64, seq: []u64) TileMap {
        const shift: u5 = @intCast(std.math.log2_int(u32, tile_px));
        const tx = (w + tile_px - 1) >> shift;
        const ty = (h + tile_px - 1) >> shift;
        @memset(bits, 0);
        @memset(seq, 0);
        const n = bits.len / 2;
        return .{ .w = w, .h = h, .tile_shift = shift, .tx = tx, .ty = ty, .words_per_row = (tx + 63) / 64, .dirty = bits[0..n], .aux = bits[n..][0..n], .seq = seq };
    }

    pub fn tileCount(m: *const TileMap) u32 {
        return m.tx * m.ty;
    }

    /// Clip a rect to the display and convert to an inclusive-exclusive tile range. Returns null if empty.
    pub fn tileRange(m: *const TileMap, r: Rect) ?[4]u32 {
        // Work in i64 so adversarial values (x = maxInt, w = maxInt) cannot overflow.
        const x0 = std.math.clamp(@as(i64, r.x), 0, m.w);
        const y0 = std.math.clamp(@as(i64, r.y), 0, m.h);
        const x1 = std.math.clamp(@as(i64, r.x) + @max(@as(i64, r.w), 0), 0, m.w);
        const y1 = std.math.clamp(@as(i64, r.y) + @max(@as(i64, r.h), 0), 0, m.h);
        if (x1 <= x0 or y1 <= y0) return null;
        const s = m.tile_shift;
        return .{
            @intCast(@as(u64, @intCast(x0)) >> s),
            @intCast(@as(u64, @intCast(y0)) >> s),
            @intCast((@as(u64, @intCast(x1)) + (@as(u64, 1) << s) - 1) >> s),
            @intCast((@as(u64, @intCast(y1)) + (@as(u64, 1) << s) - 1) >> s),
        };
    }

    /// Mark a rect dirty and stamp its tiles with `world_seq`. Word-masked row operation.
    pub fn mark(m: *TileMap, r: Rect, world_seq: u64) void {
        m.dirty_count += setBits(m, m.dirty, r, world_seq);
    }

    /// dirty := dirty AND tiles(union of rects[i] for i not in `drop`). Seq stamps are untouched. O(rects*rows + words).
    pub fn keepOnly(m: *TileMap, rects: []const Rect, drop: u64) void {
        @memset(m.aux, 0);
        for (rects, 0..) |r, i| {
            if (drop & (@as(u64, 1) << @intCast(i)) == 0) _ = setBits(m, m.aux, r, null);
        }
        var n: u32 = 0;
        for (m.dirty, m.aux) |*d, a| {
            d.* &= a;
            n += @popCount(d.*);
        }
        m.dirty_count = n;
    }

    /// Set the bits of `r`'s tiles in `bits` (word-masked rows); stamp seq if given. Returns bits newly set.
    inline fn setBits(m: *TileMap, bits: []u64, r: Rect, world_seq: ?u64) u32 {
        var added: u32 = 0;
        const t = m.tileRange(r) orelse return 0;
        var y = t[1];
        while (y < t[3]) : (y += 1) {
            const row = bits[y * m.words_per_row ..][0..m.words_per_row];
            var x = t[0];
            while (x < t[2]) {
                const wi = x >> 6;
                const lo: u6 = @intCast(x & 63);
                const end = @min(t[2], (wi + 1) << 6);
                const n: u7 = @intCast(end - x);
                const mask: u64 = if (n == 64) ~@as(u64, 0) else ((@as(u64, 1) << @intCast(n)) - 1) << lo;
                added += @popCount(mask & ~row[wi]);
                row[wi] |= mask;
                x = end;
            }
            if (world_seq) |ws| @memset(m.seq[y * m.tx + t[0] .. y * m.tx + t[2]], ws);
        }
        return added;
    }

    /// Simple, obviously-correct per-tile reference implementation (used by tests and benchmarks).
    pub fn markNaive(m: *TileMap, r: Rect, world_seq: u64) void {
        const t = m.tileRange(r) orelse return;
        var y = t[1];
        while (y < t[3]) : (y += 1) {
            var x = t[0];
            while (x < t[2]) : (x += 1) {
                const wi = y * m.words_per_row + (x >> 6);
                const bit = @as(u64, 1) << @intCast(x & 63);
                if (m.dirty[wi] & bit == 0) m.dirty_count += 1;
                m.dirty[wi] |= bit;
                m.seq[y * m.tx + x] = world_seq;
            }
        }
    }

    pub fn isDirty(m: *const TileMap, x: u32, y: u32) bool {
        return m.dirty[y * m.words_per_row + (x >> 6)] & (@as(u64, 1) << @intCast(x & 63)) != 0;
    }

    /// Clear tiles lying entirely inside `r` (used when a semantic delta subsumes pixels). Returns tiles cleared.
    pub fn clearInside(m: *TileMap, r: Rect) u32 {
        const t = m.insideRange(r) orelse return 0;
        if (m.dirty_count == 0) return 0;
        var cleared: u32 = 0;
        var y = t[1];
        while (y < t[3]) : (y += 1) {
            const row = m.dirty[y * m.words_per_row ..][0..m.words_per_row];
            var x = t[0];
            while (x < t[2]) {
                const wi = x >> 6;
                const lo: u6 = @intCast(x & 63);
                const end = @min(t[2], (wi + 1) << 6);
                const n: u7 = @intCast(end - x);
                const mask: u64 = if (n == 64) ~@as(u64, 0) else ((@as(u64, 1) << @intCast(n)) - 1) << lo;
                cleared += @popCount(row[wi] & mask);
                row[wi] &= ~mask;
                x = end;
            }
        }
        m.dirty_count -= cleared;
        return cleared;
    }

    /// Tiles lying entirely inside `r` (rounded inward; tiles clipped by the display edge count as covered at that
    /// edge), as [tx0, ty0, tx1, ty1), or null if none.
    pub fn insideRange(m: *const TileMap, r: Rect) ?[4]u32 {
        const x0 = std.math.clamp(@as(i64, r.x), 0, m.w);
        const y0 = std.math.clamp(@as(i64, r.y), 0, m.h);
        const x1 = std.math.clamp(@as(i64, r.x) + @max(@as(i64, r.w), 0), 0, m.w);
        const y1 = std.math.clamp(@as(i64, r.y) + @max(@as(i64, r.h), 0), 0, m.h);
        if (x1 <= x0 or y1 <= y0) return null;
        const ts: i64 = @as(i64, 1) << m.tile_shift;
        const tx0: u32 = @intCast(@divFloor(x0 + ts - 1, ts));
        const ty0: u32 = @intCast(@divFloor(y0 + ts - 1, ts));
        const tx1: u32 = @intCast(if (x1 == m.w) m.tx else @divFloor(x1, ts));
        const ty1: u32 = @intCast(if (y1 == m.h) m.ty else @divFloor(y1, ts));
        if (tx1 <= tx0 or ty1 <= ty0) return null;
        return .{ tx0, ty0, tx1, ty1 };
    }

    /// Simple per-tile reference for clearInside (tests and benchmarks).
    pub fn clearInsideNaive(m: *TileMap, r: Rect) u32 {
        const x0 = std.math.clamp(@as(i64, r.x), 0, m.w);
        const y0 = std.math.clamp(@as(i64, r.y), 0, m.h);
        const x1 = std.math.clamp(@as(i64, r.x) + @max(@as(i64, r.w), 0), 0, m.w);
        const y1 = std.math.clamp(@as(i64, r.y) + @max(@as(i64, r.h), 0), 0, m.h);
        if (x1 <= x0 or y1 <= y0) return 0;
        const ts: i64 = @as(i64, 1) << m.tile_shift;
        // Fully covered tiles: round inward. Tiles clipped by the display edge count as covered at that edge.
        const tx0: u32 = @intCast(@divFloor(x0 + ts - 1, ts));
        const ty0: u32 = @intCast(@divFloor(y0 + ts - 1, ts));
        const tx1: u32 = @intCast(if (x1 == m.w) m.tx else @divFloor(x1, ts));
        const ty1: u32 = @intCast(if (y1 == m.h) m.ty else @divFloor(y1, ts));
        var cleared: u32 = 0;
        var y = ty0;
        while (y < ty1) : (y += 1) {
            var x = tx0;
            while (x < tx1) : (x += 1) {
                const wi = y * m.words_per_row + (x >> 6);
                const bit = @as(u64, 1) << @intCast(x & 63);
                if (m.dirty[wi] & bit != 0) {
                    m.dirty[wi] &= ~bit;
                    cleared += 1;
                }
            }
        }
        m.dirty_count -= cleared;
        return cleared;
    }

    pub fn clearAll(m: *TileMap) void {
        @memset(m.dirty, 0);
        m.dirty_count = 0;
    }

    /// Latest change seq of any tile intersecting `r` (0 if none / empty).
    pub fn maxSeqIn(m: *const TileMap, r: Rect) u64 {
        const t = m.tileRange(r) orelse return 0;
        var best: u64 = 0;
        var y = t[1];
        while (y < t[3]) : (y += 1) {
            for (m.seq[y * m.tx + t[0] .. y * m.tx + t[2]]) |s| best = @max(best, s);
        }
        return best;
    }

    /// Convert dirty tiles into at most `out.len` pixel rects covering every dirty tile.
    /// Row runs are merged vertically when their x-extent matches; if more than out.len rects remain, the pair whose
    /// union adds the least area is merged repeatedly (over-covers, never under-covers).
    /// `scratch` bounds the intermediate rect count; on overflow the bounding box is returned (still a cover).
    pub fn extract(m: *const TileMap, out: []Rect, scratch: []TRect) u32 {
        std.debug.assert(out.len > 0);
        if (m.dirty_count == 0) return 0;
        var n: usize = 0;
        var overflow = false;
        var y: u32 = 0;
        outer: while (y < m.ty) : (y += 1) {
            const prev_end = n; // rects created in this row are not merge candidates for this row
            var x: u32 = 0;
            while (x < m.tx) {
                if (!m.isDirty(x, y)) {
                    x += 1;
                    continue;
                }
                var e = x + 1;
                while (e < m.tx and m.isDirty(e, y)) e += 1;
                // extend a rect ending at the previous row with identical x-extent (closed rects have y1 < y)
                var merged = false;
                for (scratch[0..prev_end]) |*r| {
                    if (r.x0 == x and r.x1 == e and r.y1 == y) {
                        r.y1 = y + 1;
                        merged = true;
                        break;
                    }
                }
                if (!merged) {
                    if (n == scratch.len) {
                        overflow = true;
                        break :outer;
                    }
                    scratch[n] = .{ .x0 = x, .y0 = y, .x1 = e, .y1 = y + 1 };
                    n += 1;
                }
                x = e;
            }
        }
        if (overflow) {
            out[0] = m.toPx(m.bbox());
            return 1;
        }
        // reduce to out.len by least-area-increase merging (O(k^3) with k <= scratch.len, bounded)
        while (n > out.len) {
            var bi: usize = 0;
            var bj: usize = 1;
            var best: u64 = std.math.maxInt(u64);
            for (0..n) |i| for (i + 1..n) |j| {
                const u = scratch[i].unite(scratch[j]);
                const cost = (u.area() + scratch[i].overlap(scratch[j])) - scratch[i].area() - scratch[j].area();
                if (cost < best) {
                    best = cost;
                    bi = i;
                    bj = j;
                }
            };
            scratch[bi] = scratch[bi].unite(scratch[bj]);
            scratch[bj] = scratch[n - 1];
            n -= 1;
        }
        for (scratch[0..n], 0..) |r, i| out[i] = m.toPx(r);
        return @intCast(n);
    }

    pub fn bbox(m: *const TileMap) TRect {
        var r = TRect{ .x0 = m.tx, .y0 = m.ty, .x1 = 0, .y1 = 0 };
        for (0..m.ty) |yy| for (0..m.tx) |xx| {
            const x: u32 = @intCast(xx);
            const y: u32 = @intCast(yy);
            if (m.isDirty(x, y)) {
                r.x0 = @min(r.x0, x);
                r.y0 = @min(r.y0, y);
                r.x1 = @max(r.x1, x + 1);
                r.y1 = @max(r.y1, y + 1);
            }
        };
        return r;
    }

    pub fn toPx(m: *const TileMap, r: TRect) Rect {
        const s = m.tile_shift;
        const x0 = r.x0 << s;
        const y0 = r.y0 << s;
        const x1 = @min(r.x1 << s, m.w);
        const y1 = @min(r.y1 << s, m.h);
        return .{ .x = @intCast(x0), .y = @intCast(y0), .w = @intCast(x1 - x0), .h = @intCast(y1 - y0) };
    }
};

/// Rect in tile units, half-open.
pub const TRect = struct {
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,
    pub fn area(r: TRect) u64 {
        return @as(u64, r.x1 - r.x0) * (r.y1 - r.y0);
    }
    pub fn unite(a: TRect, b: TRect) TRect {
        return .{ .x0 = @min(a.x0, b.x0), .y0 = @min(a.y0, b.y0), .x1 = @max(a.x1, b.x1), .y1 = @max(a.y1, b.y1) };
    }
    pub fn overlap(a: TRect, b: TRect) u64 {
        const x0 = @max(a.x0, b.x0);
        const y0 = @max(a.y0, b.y0);
        const x1 = @min(a.x1, b.x1);
        const y1 = @min(a.y1, b.y1);
        if (x1 <= x0 or y1 <= y0) return 0;
        return @as(u64, x1 - x0) * (y1 - y0);
    }
};

// ------------------------------------------------------------------ tests

pub const testing = std.testing;


test {
    _ = damage_test;
}
