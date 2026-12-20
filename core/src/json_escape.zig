//! JSON string-body escaping fast path: one capacity check, table-driven bytes, clean 32-byte blocks copied whole.
const std = @import("std");

/// Escape code per byte: 0 = copy as is, 'u' = \u00XX, otherwise the character after the backslash.
const code: [256]u8 = blk: {
    var t: [256]u8 = @splat(0);
    for (0..0x20) |c| t[c] = 'u';
    t['"'] = '"';
    t['\\'] = '\\';
    t['\n'] = 'n';
    t['\r'] = 'r';
    t['\t'] = 't';
    break :blk t;
};

/// Writes the escaped `s` at `buf[len..]`; returns the new length, or null when the worst case (6 bytes per
/// input byte) might not fit (the caller then takes its exact, byte-wise path).
pub fn fast(buf: []u8, len: usize, s: []const u8) ?usize {
    if (s.len > (buf.len -| len) / 6) return null;
    const V = @Vector(32, u8);
    const V16 = @Vector(16, u8);
    var o = len;
    var i: usize = 0;
    while (i < s.len) {
        if (i + 32 <= s.len) {
            const v: V = s[i..][0..32].*;
            const bad = (v < @as(V, @splat(0x20))) | (v == @as(V, @splat('"'))) | (v == @as(V, @splat('\\')));
            if (!@reduce(.Or, bad)) {
                @memcpy(buf[o..][0..32], s[i..][0..32]);
                o += 32;
                i += 32;
                continue;
            }
        } else if (i + 16 <= s.len) {
            const v: V16 = s[i..][0..16].*;
            const bad = (v < @as(V16, @splat(0x20))) | (v == @as(V16, @splat('"'))) | (v == @as(V16, @splat('\\')));
            if (!@reduce(.Or, bad)) {
                @memcpy(buf[o..][0..16], s[i..][0..16]);
                o += 16;
                i += 16;
                continue;
            }
        }
        const c = s[i];
        i += 1;
        switch (code[c]) {
            0 => {
                buf[o] = c;
                o += 1;
            },
            'u' => {
                const hex = "0123456789abcdef";
                @memcpy(buf[o..][0..4], "\\u00");
                buf[o + 4] = hex[c >> 4];
                buf[o + 5] = hex[c & 15];
                o += 6;
            },
            else => |e| {
                buf[o] = '\\';
                buf[o + 1] = e;
                o += 2;
            },
        }
    }
    return o;
}
