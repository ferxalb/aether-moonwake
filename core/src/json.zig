//! Zero-allocation JSON for provider protocols (sans-I/O).
//!
//! Reader: a document is never parsed into a tree. Accessors scan the raw text and return raw value slices that
//! borrow the input (`get`, `path`, `ArrayIter`). Scanning is iterative (no recursion, bounded by input length),
//! so hostile input can produce "not found" but never an out-of-bounds read or unbounded stack use.
//!
//! Writer: appends into a caller-provided fixed buffer and records overflow instead of failing per call, so a
//! request is built with straight-line code and checked once (`ok()`).
const std = @import("std");
const escape = @import("json_escape.zig");

fn isWs(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

fn skipWs(s: []const u8, i: usize) usize {
    var j = i;
    while (j < s.len and isWs(s[j])) j += 1;
    return j;
}

/// End index (exclusive) of the string starting at s[i] == '"', or null if unterminated.
fn skipString(s: []const u8, i: usize) ?usize {
    var j = i + 1;
    while (j < s.len) {
        // Fast path: find the next quote or backslash.
        const rest = s[j..];
        const k = std.mem.findAny(u8, rest, "\"\\") orelse return null;
        j += k;
        if (s[j] == '"') return j + 1;
        j += 2; // backslash escape: skip the escaped byte
    }
    return null;
}

/// End index (exclusive) of the value starting at the first non-whitespace byte at or after i.
pub fn skipValue(s: []const u8, start: usize) ?usize {
    var i = skipWs(s, start);
    if (i >= s.len) return null;
    switch (s[i]) {
        '"' => return skipString(s, i),
        '{', '[' => {
            var depth: usize = 0;
            while (i < s.len) {
                switch (s[i]) {
                    '"' => {
                        i = skipString(s, i) orelse return null;
                        continue;
                    },
                    '{', '[' => depth += 1,
                    '}', ']' => {
                        depth -= 1;
                        if (depth == 0) return i + 1;
                    },
                    else => {},
                }
                i += 1;
            }
            return null;
        },
        else => {
            // number, true, false, null
            while (i < s.len) : (i += 1) {
                switch (s[i]) {
                    ',', '}', ']', ' ', '\t', '\n', '\r' => break,
                    else => {},
                }
            }
            return i;
        },
    }
}

/// Raw slice of the value of `key` in the object `obj` (raw text starting with '{'). Keys are compared as raw bytes
/// (provider keys are plain ASCII).
pub fn get(obj: []const u8, key: []const u8) ?[]const u8 {
    var i = skipWs(obj, 0);
    if (i >= obj.len or obj[i] != '{') return null;
    i += 1;
    while (true) {
        i = skipWs(obj, i);
        if (i >= obj.len) return null;
        if (obj[i] == '}') return null;
        if (obj[i] == ',') {
            i += 1;
            continue;
        }
        if (obj[i] != '"') return null;
        const kend = skipString(obj, i) orelse return null;
        const k = obj[i + 1 .. kend - 1];
        i = skipWs(obj, kend);
        if (i >= obj.len or obj[i] != ':') return null;
        i = skipWs(obj, i + 1);
        const vend = skipValue(obj, i) orelse return null;
        if (std.mem.eql(u8, k, key)) return obj[i..vend];
        i = vend;
    }
}

pub fn path(obj: []const u8, keys: []const []const u8) ?[]const u8 {
    var cur = obj;
    for (keys) |k| cur = get(cur, k) orelse return null;
    return cur;
}

pub const ArrayIter = struct {
    s: []const u8,
    i: usize,

    pub fn init(arr: []const u8) ArrayIter {
        const i = skipWs(arr, 0);
        if (i >= arr.len or arr[i] != '[') return .{ .s = arr, .i = arr.len };
        return .{ .s = arr, .i = i + 1 };
    }

    pub fn next(it: *ArrayIter) ?[]const u8 {
        while (true) {
            it.i = skipWs(it.s, it.i);
            if (it.i >= it.s.len) return null;
            switch (it.s[it.i]) {
                ']' => {
                    it.i = it.s.len;
                    return null;
                },
                ',' => it.i += 1,
                else => {
                    const start = it.i;
                    const end = skipValue(it.s, start) orelse {
                        it.i = it.s.len;
                        return null;
                    };
                    it.i = end;
                    return it.s[start..end];
                },
            }
        }
    }
};

pub fn isString(raw: []const u8) bool {
    return raw.len >= 2 and raw[0] == '"' and raw[raw.len - 1] == '"';
}

/// Unescapes a raw JSON string into `out`. Returns the inner slice directly when there is nothing to unescape.
/// Output is truncated (on a UTF-8 boundary) when `out` is too small. Returns null if `raw` is not a string.
pub fn str(raw: []const u8, out: []u8) ?[]const u8 {
    if (!isString(raw)) return null;
    const inner = raw[1 .. raw.len - 1];
    if (std.mem.findScalar(u8, inner, '\\') == null) return inner;
    var o: usize = 0;
    var i: usize = 0;
    while (i < inner.len) {
        const c = inner[i];
        if (c != '\\') {
            if (o >= out.len) break;
            out[o] = c;
            o += 1;
            i += 1;
            continue;
        }
        if (i + 1 >= inner.len) break;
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
                if (i + 4 > inner.len) break;
                const hi = std.fmt.parseInt(u16, inner[i .. i + 4], 16) catch break;
                i += 4;
                if (hi >= 0xD800 and hi < 0xDC00 and i + 6 <= inner.len and inner[i] == '\\' and inner[i + 1] == 'u') {
                    const lo = std.fmt.parseInt(u16, inner[i + 2 .. i + 6], 16) catch break :blk 0xFFFD;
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
        const n = std.unicode.utf8Encode(cp, &tmp) catch 1;
        if (o + n > out.len) break;
        @memcpy(out[o .. o + n], tmp[0..n]);
        o += n;
    }
    return out[0..o];
}

pub fn int(raw: []const u8) ?i64 {
    if (raw.len == 0) return null;
    // Providers sometimes send integral floats ("12.0"); accept them, reject anything else.
    if (std.mem.findScalar(u8, raw, '.') != null or std.mem.findAny(u8, raw, "eE") != null) {
        const f = std.fmt.parseFloat(f64, raw) catch return null;
        if (!std.math.isFinite(f) or @abs(f) > 1e15) return null;
        return @intFromFloat(@round(f));
    }
    return std.fmt.parseInt(i64, raw, 10) catch null;
}

pub fn boolean(raw: []const u8) ?bool {
    if (std.mem.eql(u8, raw, "true")) return true;
    if (std.mem.eql(u8, raw, "false")) return false;
    return null;
}

pub fn isNull(raw: []const u8) bool {
    return std.mem.eql(u8, raw, "null");
}

/// Convenience: string field of an object compared without unescaping (for discriminators like "type").
pub fn eqlField(obj: []const u8, key: []const u8, want: []const u8) bool {
    const v = get(obj, key) orelse return false;
    if (!isString(v)) return false;
    return std.mem.eql(u8, v[1 .. v.len - 1], want);
}

/// Raw inner bytes of a string field without unescaping (ids, enum values). Null if missing or not a string.
pub fn rawStr(obj: []const u8, key: []const u8) ?[]const u8 {
    const v = get(obj, key) orelse return null;
    if (!isString(v)) return null;
    return v[1 .. v.len - 1];
}

// ------------------------------------------------------------------------------------------------ writer

pub const Writer = struct {
    buf: []u8,
    len: usize = 0,
    overflow: bool = false,
    /// Span of opaque payload (base64 image data) inside `buf`: not text, so token estimates skip it.
    opaque_start: usize = 0,
    opaque_len: usize = 0,
    opaque_ok: bool = true,

    pub fn init(buf: []u8) Writer {
        return .{ .buf = buf };
    }

    pub fn reset(w: *Writer) void {
        w.len = 0;
        w.overflow = false;
        w.opaque_start = 0;
        w.opaque_len = 0;
        w.opaque_ok = true;
    }

    pub fn ok(w: *const Writer) bool {
        return !w.overflow;
    }

    pub fn slice(w: *const Writer) []const u8 {
        return w.buf[0..w.len];
    }

    pub fn raw(w: *Writer, s: []const u8) void {
        if (w.overflow or w.len + s.len > w.buf.len) {
            w.overflow = true;
            return;
        }
        @memcpy(w.buf[w.len .. w.len + s.len], s);
        w.len += s.len;
    }

    pub fn byte(w: *Writer, c: u8) void {
        if (w.overflow or w.len >= w.buf.len) {
            w.overflow = true;
            return;
        }
        w.buf[w.len] = c;
        w.len += 1;
    }

    /// Escaped string content without the surrounding quotes.
    pub fn strBody(w: *Writer, s: []const u8) void {
        if (!w.overflow) {
            if (escape.fast(w.buf, w.len, s)) |n| {
                w.len = n;
                return;
            }
        }
        var start: usize = 0;
        for (s, 0..) |c, i| {
            const esc: ?[]const u8 = switch (c) {
                '"' => "\\\"",
                '\\' => "\\\\",
                '\n' => "\\n",
                '\r' => "\\r",
                '\t' => "\\t",
                else => if (c < 0x20) "" else null,
            };
            if (esc) |e| {
                w.raw(s[start..i]);
                if (e.len == 0) {
                    const hex = "0123456789abcdef";
                    w.raw("\\u00");
                    w.byte(hex[c >> 4]);
                    w.byte(hex[c & 15]);
                } else w.raw(e);
                start = i + 1;
            }
        }
        w.raw(s[start..]);
    }

    pub fn str(w: *Writer, s: []const u8) void {
        w.byte('"');
        w.strBody(s);
        w.byte('"');
    }

    pub fn int(w: *Writer, v: i64) void {
        var tmp: [24]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, "{d}", .{v}) catch unreachable;
        w.raw(s);
    }

    pub fn uint(w: *Writer, v: u64) void {
        var tmp: [24]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, "{d}", .{v}) catch unreachable;
        w.raw(s);
    }

    /// `"key":`
    pub fn key(w: *Writer, k: []const u8) void {
        w.str(k);
        w.byte(':');
    }

    /// Standard base64 of `bytes`, written in place (no intermediate buffer).
    pub fn base64(w: *Writer, bytes: []const u8) void {
        const enc = std.base64.standard.Encoder;
        const n = enc.calcSize(bytes.len);
        if (w.overflow or w.len + n > w.buf.len) {
            w.overflow = true;
            return;
        }
        if (w.opaque_len == 0) {
            w.opaque_start = w.len;
        } else if (w.opaque_start + w.opaque_len != w.len) {
            w.opaque_ok = false;
        }
        _ = enc.encode(w.buf[w.len .. w.len + n], bytes);
        w.opaque_len += n;
        w.len += n;
    }

    /// Reserve `n` bytes to be filled by the caller (e.g. an encoder writing directly into the request).
    pub fn reserve(w: *Writer, n: usize) ?[]u8 {
        if (w.overflow or w.len + n > w.buf.len) {
            w.overflow = true;
            return null;
        }
        const s = w.buf[w.len .. w.len + n];
        w.len += n;
        return s;
    }

    pub fn print(w: *Writer, comptime fmt: []const u8, args: anytype) void {
        if (w.overflow) return;
        const s = std.fmt.bufPrint(w.buf[w.len..], fmt, args) catch {
            w.overflow = true;
            return;
        };
        w.len += s.len;
    }
};

// ------------------------------------------------------------------------------------------------ tests

const testing = std.testing;

test {
    _ = @import("json_escape_test.zig");
}

test "json get, path, arrays and unescape" {
    const doc =
        \\{"type":"response.output_item.done","n": 12, "f": 3.0, "item":{"type":"computer_call","call_id":"c_1",
        \\ "actions":[{"type":"click","x":10,"y":20,"button":"left"},{"type":"type","text":"a\"b\\n\u00e9\ud83d\ude00"}]}, "z":null}
    ;
    try testing.expect(eqlField(doc, "type", "response.output_item.done"));
    try testing.expectEqual(@as(i64, 12), int(get(doc, "n").?).?);
    try testing.expectEqual(@as(i64, 3), int(get(doc, "f").?).?);
    try testing.expect(isNull(get(doc, "z").?));
    const item = get(doc, "item").?;
    try testing.expectEqualStrings("c_1", rawStr(item, "call_id").?);
    var it = ArrayIter.init(get(item, "actions").?);
    const a0 = it.next().?;
    try testing.expectEqual(@as(i64, 20), int(get(a0, "y").?).?);
    const a1 = it.next().?;
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("a\"b\\n\xc3\xa9\xf0\x9f\x98\x80", str(get(a1, "text").?, &buf).?);
    try testing.expect(it.next() == null);
    try testing.expectEqualStrings("12", path(doc, &.{"n"}).?);
}

test "json reader is safe on malformed input" {
    const bad = [_][]const u8{ "", "{", "{\"a\"", "{\"a\":", "{\"a\":\"x", "[1,2", "{\"a\":[}", "\"\\", "{\"a\":{\"b\":[[[[" };
    for (bad) |b| {
        _ = get(b, "a");
        _ = skipValue(b, 0);
        var it = ArrayIter.init(b);
        while (it.next()) |_| {}
    }
    var buf: [4]u8 = undefined;
    try testing.expect(str("\"\\u12\"", &buf) != null);
    try testing.expectEqual(@as(?i64, null), int("1e400"));
}

test "json writer escapes and records overflow" {
    var buf: [64]u8 = undefined;
    var w = Writer.init(&buf);
    w.byte('{');
    w.key("t");
    w.str("a\"\n\x01");
    w.byte(',');
    w.key("b");
    w.base64("hi");
    w.byte('}');
    try testing.expect(w.ok());
    try testing.expectEqualStrings("{\"t\":\"a\\\"\\n\\u0001\",\"b\":aGk=}", w.slice());
    var small: [4]u8 = undefined;
    var w2 = Writer.init(&small);
    w2.str("toolong");
    try testing.expect(!w2.ok());
}
