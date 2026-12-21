//! JSON string unescaping and escape-aware key matching helpers (zero allocation).
const std = @import("std");

pub fn isString(raw: []const u8) bool {
    return raw.len >= 2 and raw[0] == '"' and raw[raw.len - 1] == '"';
}

pub fn trimUtf8Tail(buf: []const u8) usize {
    if (buf.len == 0) return 0;
    // Walk back over trailing continuation bytes (10xxxxxx).
    var k: usize = 0;
    while (k < buf.len and k < 4 and (buf[buf.len - 1 - k] & 0xC0) == 0x80) k += 1;
    if (k == 0 or k >= buf.len) return buf.len;
    const lead_pos = buf.len - 1 - k;
    const need = std.unicode.utf8ByteSequenceLength(buf[lead_pos]) catch return buf.len;
    // `k` continuation bytes + 1 lead byte = `k + 1` bytes present.
    return if (k + 1 < need) lead_pos else buf.len;
}

/// Four hex digits exactly (`parseInt` alone also takes a sign or underscores).
fn hex4(s: []const u8) ?u16 {
    for (s) |c| if (!std.ascii.isHex(c)) return null;
    return std.fmt.parseInt(u16, s, 16) catch null;
}

/// Decodes the inside of a JSON string into `out`. `truncated` is set when the result is only a prefix: `out` is full
/// or an escape is malformed.
pub fn unescape(inner: []const u8, out: []u8, truncated: *bool) []const u8 {
    var o: usize = 0;
    var i: usize = 0;
    truncated.* = false;
    while (i < inner.len) {
        const c = inner[i];
        if (c != '\\') {
            if (o >= out.len) {
                truncated.* = true;
                o = trimUtf8Tail(out[0..o]);
                break;
            }
            out[o] = c;
            o += 1;
            i += 1;
            continue;
        }
        if (i + 1 >= inner.len) {
            truncated.* = true;
            break;
        }
        const e = inner[i + 1];
        i += 2;
        var cp: u21 = switch (e) {
            'n' => '\n',
            't' => '\t',
            'r' => '\r',
            'b' => 8,
            'f' => 12,
            '/' => '/',
            '\\' => '\\',
            '"' => '"',
            'u' => blk: {
                const hi = (if (i + 4 <= inner.len) hex4(inner[i .. i + 4]) else null) orelse {
                    truncated.* = true;
                    break;
                };
                i += 4;
                if (hi >= 0xD800 and hi < 0xDC00 and i + 6 <= inner.len and inner[i] == '\\' and inner[i + 1] == 'u') {
                    const lo = hex4(inner[i + 2 .. i + 6]) orelse break :blk 0xFFFD;
                    if (lo >= 0xDC00 and lo < 0xE000) {
                        i += 6;
                        break :blk @intCast(0x10000 + ((@as(u32, hi) - 0xD800) << 10) + (lo - 0xDC00));
                    }
                }
                break :blk if (hi >= 0xD800 and hi < 0xE000) 0xFFFD else hi;
            },
            else => e,
        };
        if (cp > 0x10FFFF) cp = 0xFFFD;
        var tmp: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &tmp) catch unreachable;
        if (o + n > out.len) {
            truncated.* = true;
            break;
        }
        @memcpy(out[o .. o + n], tmp[0..n]);
        o += n;
    }
    return out[0..o];
}

pub fn rawKeyMatches(raw_inner: []const u8, want: []const u8) bool {
    if (std.mem.findScalar(u8, raw_inner, '\\') == null) return std.mem.eql(u8, raw_inner, want);
    if (want.len > 128) return false;
    var buf: [128]u8 = undefined;
    var trunc = false;
    const got = unescape(raw_inner, &buf, &trunc);
    return !trunc and std.mem.eql(u8, got, want);
}
