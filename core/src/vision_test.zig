//! Vision tests.
const std = @import("std");
const abi = @import("abi.zig");
const hub_vision = @import("vision.zig");

const Rect = hub_vision.Rect;
const Frame = hub_vision.Frame;
const lumaRegion = hub_vision.lumaRegion;
const fingerprint = hub_vision.fingerprint;
const similarity = hub_vision.similarity;
const regionDiff = hub_vision.regionDiff;
const matchTemplate = hub_vision.matchTemplate;

pub fn testFrame(buf: []u8, w: u32, h: u32, bg: u8) Frame {
    @memset(buf, bg);
    var i: usize = 3;
    while (i < buf.len) : (i += 4) buf[i] = 255;
    return .{ .px = buf, .w = w, .h = h, .stride = w * 4 };
}

pub fn fillRect(buf: []u8, w: u32, r: Rect, v: u8) void {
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
pub fn drawControl(buf: []u8, w: u32, x: i32, y: i32, seed: u32, bg: u8, fg: u8) void {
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
pub fn lumaPatchExact(f: Frame, r: Rect, out: []u8) bool {
    return lumaRegion(f, r, out) != null;
}

test "regionDiff respects distinct strides and rejects invalid frames" {
    var a_buf: [2 * 8 * 4]u8 = @splat(0);
    var b_buf: [2 * 16 * 4]u8 = @splat(0); // padded stride
    // Paint pixel (1,1) in both frames at their own strides
    a_buf[1 * 32 + 4] = 100;
    b_buf[1 * 64 + 4] = 100;
    const fa: Frame = .{ .px = &a_buf, .w = 8, .h = 2, .stride = 32 };
    const fb: Frame = .{ .px = &b_buf, .w = 8, .h = 2, .stride = 64 };
    const rd = regionDiff(fa, fb, .{ .x = 0, .y = 0, .w = 8, .h = 2 }, 0).?;
    try std.testing.expectEqual(@as(u32, 0), rd.changed);
    try std.testing.expectEqual(@as(u64, 0), rd.sad);
    const bad: Frame = .{ .px = a_buf[0..4], .w = 8, .h = 2, .stride = 32 };
    try std.testing.expect(regionDiff(bad, fb, .{ .x = 0, .y = 0, .w = 8, .h = 2 }, 0) == null);
}

test "matchTemplate finds slightly worse runner-up after earlier global best" {
    var buf: [240 * 120 * 4]u8 = undefined;
    const f = testFrame(&buf, 240, 120, 220);
    // Exact best at top-left (visited first in raster order)
    drawControl(&buf, 240, 20, 20, 5, 200, 40);
    // Slightly perturbed duplicate at bottom-right (visited after best)
    drawControl(&buf, 240, 150, 70, 5, 198, 40);
    var tpl: [40 * 24]u8 = undefined;
    try std.testing.expect(lumaPatchExact(f, .{ .x = 20, .y = 20, .w = 40, .h = 24 }, &tpl));
    var scratch: [240 * 120]u8 = undefined;
    const m = matchTemplate(f, &tpl, 40, 24, .{ .x = 0, .y = 0, .w = 240, .h = 120 }, &scratch, .sad).?;
    try std.testing.expectEqual(@as(i32, 20), m.x);
    try std.testing.expectEqual(@as(i32, 20), m.y);
    try std.testing.expect(m.second < 100);
}
