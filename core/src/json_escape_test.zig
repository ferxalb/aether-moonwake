const std = @import("std");
const json = @import("json.zig");

fn reference(out: []u8, s: []const u8) usize {
    var n: usize = 0;
    for (s) |c| {
        const e: []const u8 = switch (c) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            else => &.{},
        };
        if (e.len > 0) {
            @memcpy(out[n..][0..e.len], e);
            n += e.len;
        } else if (c < 0x20) {
            n += (std.fmt.bufPrint(out[n..], "\\u00{x:0>2}", .{c}) catch unreachable).len;
        } else {
            out[n] = c;
            n += 1;
        }
    }
    return n;
}

test "vector string escaping matches the byte-wise reference at every length and escape position" {
    var prng = std.Random.DefaultPrng.init(7);
    const r = prng.random();
    var src: [200]u8 = undefined;
    var want: [1200]u8 = undefined;
    var got: [1200]u8 = undefined;
    for (0..3000) |round| {
        for (&src) |*b| b.* = if (round % 4 == 0) r.int(u8) else if (r.uintLessThan(u8, 40) == 0) "\"\\\n\t\x01\x1f"[r.uintLessThan(usize, 6)] else 'a' + r.uintLessThan(u8, 26);
        const n = r.uintAtMost(usize, src.len);
        const wn = reference(&want, src[0..n]);
        var w = json.Writer.init(&got);
        w.strBody(src[0..n]);
        try std.testing.expect(w.ok());
        try std.testing.expectEqualSlices(u8, want[0..wn], w.slice());
    }
}
