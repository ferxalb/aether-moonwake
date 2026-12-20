const std = @import("std");
const ctx = @import("session.zig");
const Context = ctx.Context;
const quota = ctx.quota;
const max_working_text = ctx.max_working_text;
const max_recs = ctx.max_recs;
const arena_cap = ctx.arena_cap;
const clipLen = ctx.clipLen;

test "protected text is exact and chunked; working text is clipped with a marker on a char boundary" {
    const t = std.testing;
    var c: Context = .{};
    var long: [3000]u8 = undefined;
    for (&long, 0..) |*b, i| b.* = @intCast('a' + i % 26);
    long[1023] = 0xC3; // chunk boundary falls inside a two-byte character
    long[1024] = 0xA9;
    const rev = try c.add(.correction, .user, 1, 0, &long);
    var total: usize = 0;
    var chunks: u32 = 0;
    for (c.recs[0..c.n]) |r| {
        try t.expectEqual(rev, r.rev);
        total += r.len;
        chunks += 1;
    }
    try t.expectEqual(@as(usize, 3000), total);
    try t.expect(chunks >= 3);
    var e: [800]u8 = undefined;
    for (0..400) |i| @memcpy(e[2 * i ..][0..2], "é");
    _ = try c.add(.assistant, .model, 1, 0, &e);
    const w = c.recs[c.n - 1];
    try t.expect(w.len <= max_working_text and std.unicode.utf8ValidateSlice(c.text(&w)));
    try t.expect(std.mem.endsWith(u8, c.text(&w), "bytes omitted]"));
}

test "supersede retires explicitly and keeps counters consistent; reclaim preserves order" {
    const t = std.testing;
    var c: Context = .{};
    const a = try c.add(.instruction, .user, 1, 0, "Use blue.");
    _ = try c.add(.user, .user, 1, 0, "hello");
    const b = try c.add(.correction, .user, 1, 0, "Use green instead of blue.");
    try t.expect(c.supersede(a));
    try t.expect(!c.supersede(9999));
    try t.expectEqual(b, c.latest(.correction).?);
    try t.expect(c.latest(.instruction) == null);
    const before = c.tokens();
    c.kill(1);
    c.reclaim();
    try t.expect(c.tokens() < before);
    try t.expectEqual(@as(u32, 2), c.n);
    try t.expectEqualStrings("Use blue.", c.text(&c.recs[0]));
    try t.expectEqualStrings("Use green instead of blue.", c.text(&c.recs[1]));
}

test "tool pairs die together; open pairs are pinned; rollback drops only tentative claims" {
    const t = std.testing;
    var c: Context = .{};
    c.observe(1, 0, 1);
    const call = try c.add(.tool_call, .local, 1, 0, "press_element Save");
    try t.expect(c.pinned(0));
    _ = try c.add(.tool_result, .local, 1, call, "ok");
    try t.expect(!c.pinned(0));
    c.killUnit(0);
    try t.expectEqual(@as(u32, 0), c.live);
    _ = try c.add(.assistant, .model, 1, 0, "claim");
    _ = try c.add(.user, .user, 1, 0, "keep");
    c.rollback();
    try t.expectEqual(@as(u32, 1), c.live);
}

test "capacity: protected overflow is a typed error; working overflow evicts oldest and stays bounded" {
    const t = std.testing;
    var c: Context = .{};
    var big: [1024]u8 = @splat('p');
    var err = false;
    for (0..200) |_| _ = c.add(.instruction, .user, 1, 0, &big) catch {
        err = true;
        break;
    };
    try t.expect(err);
    try t.expect(c.bytes[0] <= quota[0]);
    var d: Context = .{};
    var w: [500]u8 = @splat('w');
    for (0..5000) |i| _ = try d.add(.user, .user, 1, 0, w[0 .. 100 + i % 400]);
    try t.expect(d.bytes[1] <= quota[1] and d.n <= max_recs and d.top <= arena_cap);
    try t.expect(d.stats.evicted > 0);
}
