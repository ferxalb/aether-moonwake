//! Incremental Server-Sent Events parser (sans-I/O, fixed buffer).
//!
//! Bytes arrive in arbitrary chunks (TLS records, not lines). `feed` returns events as soon as their terminating
//! blank line arrives, so a consumer can act on `response.output_item.done` while the rest of the response is still
//! streaming. An event larger than the buffer is dropped whole and counted (bounded memory, explicit overflow).
const std = @import("std");

pub const Event = struct {
    name: []const u8,
    data: []const u8,
};

pub const Parser = struct {
    /// Holds the event being assembled: [0..name_len] event name, [name_cap..name_cap+data_len] data.
    buf: []u8,
    name_len: usize = 0,
    data_len: usize = 0,
    /// Partial line carried across chunks.
    line: []u8,
    line_len: usize = 0,
    dropping: bool = false,
    line_overflow: bool = false,
    dropped: u64 = 0,
    pending: bool = false,

    const name_cap = 64;

    /// `buf` holds one event's data; `line` holds one partial line (must be at least as large as the longest line,
    /// in practice the same size as `buf` because providers send each event as one `data:` line).
    pub fn init(buf: []u8, line: []u8) Parser {
        std.debug.assert(buf.len > name_cap);
        return .{ .buf = buf, .line = line };
    }

    pub fn reset(p: *Parser) void {
        p.name_len = 0;
        p.data_len = 0;
        p.line_len = 0;
        p.dropping = false;
        p.line_overflow = false;
        p.pending = false;
    }

    /// Feed bytes; calls `on(ctx, event)` for each complete event. Event slices are valid only during the call.
    pub fn feed(p: *Parser, bytes: []const u8, ctx: anytype, comptime on: fn (@TypeOf(ctx), Event) void) void {
        var rest = bytes;
        while (rest.len > 0) {
            const nl = std.mem.findScalar(u8, rest, '\n');
            const part = if (nl) |k| rest[0..k] else rest;
            if (nl == null) {
                p.appendLine(part);
                return;
            }
            rest = rest[nl.? + 1 ..];
            if (p.line_len > 0 or p.line_overflow) {
                p.appendLine(part);
                const full = p.line[0..p.line_len];
                const over = p.line_overflow;
                p.line_len = 0;
                p.line_overflow = false;
                if (over) {
                    p.dropping = true;
                    continue;
                }
                p.handleLine(full, ctx, on);
            } else {
                p.handleLine(part, ctx, on);
            }
        }
    }

    fn appendLine(p: *Parser, part: []const u8) void {
        if (p.line_overflow) return;
        if (p.line_len + part.len > p.line.len) {
            p.line_overflow = true;
            return;
        }
        @memcpy(p.line[p.line_len .. p.line_len + part.len], part);
        p.line_len += part.len;
    }

    fn handleLine(p: *Parser, raw_line: []const u8, ctx: anytype, comptime on: fn (@TypeOf(ctx), Event) void) void {
        const line = if (raw_line.len > 0 and raw_line[raw_line.len - 1] == '\r') raw_line[0 .. raw_line.len - 1] else raw_line;
        if (line.len == 0) {
            if (p.dropping) {
                p.dropped += 1;
            } else if (p.pending) {
                on(ctx, .{ .name = p.buf[0..p.name_len], .data = p.buf[name_cap .. name_cap + p.data_len] });
            }
            p.name_len = 0;
            p.data_len = 0;
            p.dropping = false;
            p.pending = false;
            return;
        }
        if (line[0] == ':') return; // comment / keep-alive
        const colon = std.mem.findScalar(u8, line, ':') orelse line.len;
        const field = line[0..colon];
        var value = if (colon < line.len) line[colon + 1 ..] else line[line.len..];
        if (value.len > 0 and value[0] == ' ') value = value[1..];
        if (std.mem.eql(u8, field, "data")) {
            p.pending = true;
            if (p.dropping) return;
            const sep: usize = if (p.data_len > 0) 1 else 0;
            if (name_cap + p.data_len + sep + value.len > p.buf.len) {
                p.dropping = true;
                return;
            }
            if (sep == 1) {
                p.buf[name_cap + p.data_len] = '\n';
                p.data_len += 1;
            }
            @memcpy(p.buf[name_cap + p.data_len .. name_cap + p.data_len + value.len], value);
            p.data_len += value.len;
        } else if (std.mem.eql(u8, field, "event")) {
            const n = @min(value.len, name_cap);
            @memcpy(p.buf[0..n], value[0..n]);
            p.name_len = n;
        }
    }
};

test "sse parses events split across arbitrary chunks" {
    const stream = "event: a\ndata: {\"x\":1}\n\n: ping\n\ndata: line1\r\ndata: line2\n\nevent: big\ndata: 01234567890123456789012345678901234567890123456789012345678901234567890123456789\n\ndata: [DONE]\n\n";
    var buf: [128]u8 = undefined;
    var line: [128]u8 = undefined;
    const Ctx = struct {
        names: [8][16]u8 = undefined,
        datas: [8][64]u8 = undefined,
        dl: [8]usize = undefined,
        n: usize = 0,
        fn on(c: *@This(), e: Event) void {
            @memcpy(c.datas[c.n][0..e.data.len], e.data);
            c.dl[c.n] = e.data.len;
            c.n += 1;
        }
    };
    for ([_]usize{ 1, 3, 7, stream.len }) |step| {
        var p = Parser.init(&buf, &line);
        var c: Ctx = .{};
        var i: usize = 0;
        while (i < stream.len) : (i += step) p.feed(stream[i..@min(i + step, stream.len)], &c, Ctx.on);
        try std.testing.expectEqual(@as(usize, 3), c.n); // "big" (40 B > 128-64) is dropped
        try std.testing.expectEqualStrings("{\"x\":1}", c.datas[0][0..c.dl[0]]);
        try std.testing.expectEqualStrings("line1\nline2", c.datas[1][0..c.dl[1]]);
        try std.testing.expectEqualStrings("[DONE]", c.datas[2][0..c.dl[2]]);
        try std.testing.expectEqual(@as(u64, 1), p.dropped);
    }
}

test "sse ignores event line without data" {
    var buf: [128]u8 = undefined;
    var line: [128]u8 = undefined;
    var p = Parser.init(&buf, &line);
    const Ctx = struct {
        n: usize = 0,
        fn on(c: *@This(), _: Event) void {
            c.n += 1;
        }
    };
    var c: Ctx = .{};
    p.feed("event: ping\n\nevent: ok\ndata: hi\n\n", &c, Ctx.on);
    try std.testing.expectEqual(@as(usize, 1), c.n);
}
