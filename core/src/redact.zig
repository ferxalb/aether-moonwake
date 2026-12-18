//! Pixel redaction before any frame leaves the process (sans-I/O, no allocation).
//!
//! Every screenshot that is encoded for egress (model request or MCP result) passes through `apply` with the rects
//! of secure fields (password inputs) and of user-excluded applications. Redaction is fail-closed:
//!   * rects are padded (`pad_px`) so a field that moved a few pixels since its snapshot stays covered;
//!   * secure rects are stored relative to their window and re-anchored to the window's current origin, so a
//!     window dragged after the accessibility snapshot does not uncover its password field;
//!   * when more rects arrive than `max_rects`, the overflow is merged into the bounding box of the last slot
//!     (over-redact rather than leak); `Set.merged` reports it.
//!
//! Fill is a solid opaque colour written with explicit `@Vector` stores: no blur, nothing recoverable.
//! Bounds: O(covered pixels) per frame, at most `max_rects` rects; zero heap allocations.
const std = @import("std");
const abi = @import("abi.zig");
const policy = @import("policy.zig");

pub const Rect = abi.Rect;

/// Rects kept per frame. A screen with more secure fields than this is merged (see `Set.add`).
pub const max_rects = 32;
/// Padding added on every side of a redacted rect, in model pixels.
pub const pad_px: i32 = 4;
/// Opaque BGRA fill (little-endian u32 of B, G, R, A = 0x40, 0x40, 0x40, 0xFF).
pub const fill_bgra: u32 = 0xFF40_4040;

pub const Set = struct {
    rects: [max_rects]Rect = undefined,
    n: u8 = 0,
    /// true when rects were merged because more than `max_rects` were added
    merged: bool = false,

    pub fn slice(s: *const Set) []const Rect {
        return s.rects[0..s.n];
    }

    /// Adds `r` grown by `pad` on every side. Empty rects are ignored. Saturating arithmetic: coordinates near
    /// the i32 limits clamp instead of wrapping.
    pub fn add(s: *Set, r: Rect, pad: i32) void {
        if (r.w <= 0 or r.h <= 0) return;
        const g: Rect = .{ .x = r.x -| pad, .y = r.y -| pad, .w = r.w +| (2 *| pad), .h = r.h +| (2 *| pad) };
        if (s.n < max_rects) {
            s.rects[s.n] = g;
            s.n += 1;
            return;
        }
        s.merged = true;
        s.rects[max_rects - 1] = boundingBox(s.rects[max_rects - 1], g);
    }
};

pub fn boundingBox(a: Rect, b: Rect) Rect {
    const x0 = @min(a.x, b.x);
    const y0 = @min(a.y, b.y);
    const x1 = @max(@as(i64, a.x) + a.w, @as(i64, b.x) + b.w);
    const y1 = @max(@as(i64, a.y) + a.h, @as(i64, b.y) + b.h);
    return .{ .x = x0, .y = y0, .w = clampI32(x1 - x0), .h = clampI32(y1 - y0) };
}

fn clampI32(v: i64) i32 {
    return @intCast(std.math.clamp(v, 0, std.math.maxInt(i32)));
}

/// A secure field's rect relative to the origin of the window it belongs to, as seen at snapshot time.
pub const Anchored = struct {
    rect: Rect,
    window_id: u64,
    /// window origin (model pixels) when `rect` was taken
    win_x: i32,
    win_y: i32,
};

/// Current origin of a window (model pixels).
pub const WinPos = struct { id: u64, x: i32, y: i32 };

/// Adds every anchored rect to `out`, moved by the displacement of its window since the snapshot. A window that is
/// not in `wins` keeps the snapshot position (it may have closed, or the list is stale). Both positions are covered
/// when the window moved, because a capture may still show the old frame.
pub fn addAnchored(out: *Set, secure: []const Anchored, wins: []const WinPos, pad: i32) void {
    for (secure) |a| {
        out.add(a.rect, pad);
        if (a.window_id == 0) continue;
        for (wins) |w| {
            if (w.id != a.window_id) continue;
            const dx = w.x -| a.win_x;
            const dy = w.y -| a.win_y;
            if (dx != 0 or dy != 0) out.add(.{ .x = a.rect.x +| dx, .y = a.rect.y +| dy, .w = a.rect.w, .h = a.rect.h }, pad);
            break;
        }
    }
}

/// Applications redacted even without configuration: password managers and the system keychain.
pub const default_excluded = [_][]const u8{ "Passwords", "Keychain Access", "1Password", "Bitwarden", "KeePassXC", "Dashlane", "Enpass" };

/// True if `app` (a window owner name) is excluded: a case-insensitive exact match against `default_excluded`
/// (unless `use_defaults` is false) or one entry of `user_csv` (comma-separated, spaces around entries ignored).
pub fn excludedApp(app: []const u8, user_csv: []const u8, use_defaults: bool) bool {
    if (app.len == 0) return false;
    if (use_defaults) for (default_excluded) |d| if (policy.eqlIgnoreCase(app, d)) return true;
    var it = std.mem.splitScalar(u8, user_csv, ',');
    while (it.next()) |raw| {
        const e = std.mem.trim(u8, raw, " \t");
        if (e.len > 0 and policy.eqlIgnoreCase(app, e)) return true;
    }
    return false;
}

const lanes = 8;
const V = @Vector(lanes, u32);

/// Paints every rect of `rects` (clipped to the frame) with `fill_bgra` in a BGRA frame of `w` x `h` pixels and
/// `stride` bytes per row. Returns the number of pixels painted. Rows must be 4-byte aligned (stride % 4 == 0).
pub fn apply(frame: []u8, w: u32, h: u32, stride: u32, rects: []const Rect) u64 {
    std.debug.assert(stride % 4 == 0 and stride >= w * 4);
    std.debug.assert(frame.len >= @as(usize, stride) * h);
    const fill: V = @splat(fill_bgra);
    var painted: u64 = 0;
    for (rects) |r| {
        const x0: u32 = @intCast(std.math.clamp(@as(i64, r.x), 0, w));
        const y0: u32 = @intCast(std.math.clamp(@as(i64, r.y), 0, h));
        const x1: u32 = @intCast(std.math.clamp(@as(i64, r.x) + r.w, 0, w));
        const y1: u32 = @intCast(std.math.clamp(@as(i64, r.y) + r.h, 0, h));
        if (x1 <= x0 or y1 <= y0) continue;
        var y = y0;
        while (y < y1) : (y += 1) {
            const row_bytes = frame[@as(usize, y) * stride + @as(usize, x0) * 4 ..][0 .. @as(usize, x1 - x0) * 4];
            const px: []align(1) u32 = std.mem.bytesAsSlice(u32, row_bytes);
            var i: usize = 0;
            while (i + lanes <= px.len) : (i += lanes) {
                const dst: *align(1) [lanes]u32 = @ptrCast(px[i..][0..lanes]);
                dst.* = fill;
            }
            while (i < px.len) : (i += 1) px[i] = fill_bgra;
        }
        painted += @as(u64, x1 - x0) * (y1 - y0);
    }
    return painted;
}

// ------------------------------------------------------------------------------------------------ tests

const testing = std.testing;

fn pixel(frame: []const u8, stride: u32, x: u32, y: u32) u32 {
    return std.mem.readInt(u32, frame[@as(usize, y) * stride + x * 4 ..][0..4], .little);
}

test "apply paints exactly the clipped rect and nothing else" {
    var frame: [16 * 10 * 4]u8 = @splat(0x11);
    const n = apply(&frame, 16, 10, 64, &.{.{ .x = 3, .y = 2, .w = 11, .h = 3 }});
    try testing.expectEqual(@as(u64, 33), n);
    try testing.expectEqual(fill_bgra, pixel(&frame, 64, 3, 2));
    try testing.expectEqual(fill_bgra, pixel(&frame, 64, 13, 4));
    try testing.expectEqual(@as(u32, 0x1111_1111), pixel(&frame, 64, 2, 2));
    try testing.expectEqual(@as(u32, 0x1111_1111), pixel(&frame, 64, 14, 2));
    try testing.expectEqual(@as(u32, 0x1111_1111), pixel(&frame, 64, 3, 5));
}

test "apply clips rects outside the frame, negative and huge coordinates" {
    var frame: [8 * 8 * 4]u8 = @splat(0);
    const max = std.math.maxInt(i32);
    const min = std.math.minInt(i32);
    try testing.expectEqual(@as(u64, 4), apply(&frame, 8, 8, 32, &.{.{ .x = -3, .y = -3, .w = 5, .h = 5 }}));
    try testing.expectEqual(@as(u64, 0), apply(&frame, 8, 8, 32, &.{.{ .x = 8, .y = 0, .w = 4, .h = 4 }}));
    try testing.expectEqual(@as(u64, 0), apply(&frame, 8, 8, 32, &.{.{ .x = min, .y = min, .w = max, .h = max }})); // ends at -1
    try testing.expectEqual(@as(u64, 64), apply(&frame, 8, 8, 32, &.{.{ .x = -100, .y = -100, .w = max, .h = max }}));
    try testing.expectEqual(@as(u64, 0), apply(&frame, 8, 8, 32, &.{.{ .x = max, .y = max, .w = max, .h = max }}));
}

test "apply honours a stride wider than the row" {
    var frame: [4 * 20 * 2]u8 = @splat(0);
    _ = apply(&frame, 4, 2, 80, &.{.{ .x = 0, .y = 1, .w = 4, .h = 1 }});
    try testing.expectEqual(@as(u32, 0), pixel(&frame, 80, 0, 0));
    try testing.expectEqual(fill_bgra, pixel(&frame, 80, 3, 1));
    try testing.expectEqual(@as(u32, 0), pixel(&frame, 80, 4, 1)); // padding bytes past the row are untouched
}

test "set pads, ignores empty rects and merges overflow into a bounding box" {
    var s: Set = .{};
    s.add(.{ .x = 10, .y = 10, .w = 0, .h = 5 }, pad_px);
    try testing.expectEqual(@as(u8, 0), s.n);
    s.add(.{ .x = 10, .y = 10, .w = 5, .h = 5 }, 2);
    try testing.expectEqual(Rect{ .x = 8, .y = 8, .w = 9, .h = 9 }, s.rects[0]);
    var i: i32 = 1;
    while (i < max_rects + 3) : (i += 1) s.add(.{ .x = i * 10, .y = 0, .w = 1, .h = 1 }, 0);
    try testing.expectEqual(@as(u8, max_rects), s.n);
    try testing.expect(s.merged);
    const last = s.rects[max_rects - 1];
    try testing.expectEqual(@as(i32, (max_rects - 1) * 10), last.x);
    try testing.expectEqual(@as(i32, (max_rects + 2) * 10 + 1), last.x + last.w);
}

test "set saturates instead of wrapping near the i32 limits" {
    var s: Set = .{};
    s.add(.{ .x = std.math.minInt(i32), .y = 0, .w = std.math.maxInt(i32), .h = 1 }, pad_px);
    try testing.expectEqual(std.math.minInt(i32), s.rects[0].x);
    try testing.expectEqual(std.math.maxInt(i32), s.rects[0].w);
}

test "anchored rects follow their window and keep the old position covered" {
    var s: Set = .{};
    const sec = [_]Anchored{
        .{ .rect = .{ .x = 110, .y = 220, .w = 50, .h = 10 }, .window_id = 7, .win_x = 100, .win_y = 200 },
        .{ .rect = .{ .x = 5, .y = 5, .w = 5, .h = 5 }, .window_id = 9, .win_x = 0, .win_y = 0 },
    };
    addAnchored(&s, &sec, &.{.{ .id = 7, .x = 130, .y = 190 }}, 0);
    try testing.expectEqual(@as(u8, 3), s.n);
    try testing.expectEqual(Rect{ .x = 110, .y = 220, .w = 50, .h = 10 }, s.rects[0]);
    try testing.expectEqual(Rect{ .x = 140, .y = 210, .w = 50, .h = 10 }, s.rects[1]);
    try testing.expectEqual(Rect{ .x = 5, .y = 5, .w = 5, .h = 5 }, s.rects[2]); // window 9 unknown: snapshot spot
}

test "excluded apps: defaults, user list, case and spacing" {
    try testing.expect(excludedApp("1password", "", true));
    try testing.expect(!excludedApp("1password", "", false));
    try testing.expect(excludedApp("Signal", "Mail, signal ,Notes", false));
    try testing.expect(!excludedApp("Signal Desktop", "Signal", false)); // exact names only
    try testing.expect(!excludedApp("", "", true));
    try testing.expect(!excludedApp("Mail", ",,", true));
}
