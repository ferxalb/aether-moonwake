//! Desktop-map delta between two model turns (sans-I/O, no allocation).
//!
//! On a chained conversation the model already holds the map it was sent last turn, so resending every line wastes
//! input tokens and latency on information it has. `write` compares the map text sent last turn with the current
//! one (resolve.contextText format) and emits only what changed:
//!   * the header line (sequence, screen, window count), always;
//!   * per window with a change: its window line, `+ ` lines for added or changed elements (with fresh refs),
//!     `- ` lines for elements that disappeared or changed (with the old ref), and `wN closed` for windows gone.
//! Element identity is the line without its ref token: refs embed the map sequence, while an unchanged element
//! keeps role, label, value, frame and flags. Refs from earlier turns stay valid for unchanged elements because
//! the resolver checks element versions, not map sequence numbers.
//!
//! The delta is used only when it is smaller than `full_ratio_pct` percent of the full map; otherwise, or when
//! either text has more than `max_lines` lines, the full map is sent.
//! Bounds: O(lines^2) hash comparisons with lines <= `max_lines`; output bounded by the caller's buffer.
const std = @import("std");

pub const max_lines = 256;
pub const full_ratio_pct = 70;

const Kind = enum(u8) { header, window, elem };

const Line = struct {
    start: u32,
    len: u32,
    /// hash of the identity part (elements: the line without its ref token)
    hash: u64,
    /// window slot the line belongs to (its own slot for window lines)
    win: u32,
    kind: Kind,
};

const no_win = std.math.maxInt(u32);

fn parse(text: []const u8, out: *[max_lines]Line) ?usize {
    var n: usize = 0;
    var win: u32 = no_win;
    var it = std.mem.splitScalar(u8, text, '\n');
    var off: usize = 0;
    while (it.next()) |l| : (off += l.len + 1) {
        if (l.len == 0) continue;
        if (n == max_lines) return null;
        var kind: Kind = .elem;
        var ident = l;
        if (l[0] == '@') {
            kind = .header;
        } else if (l[0] == 'w') {
            kind = .window;
            const sp = std.mem.indexOfScalar(u8, l, ' ') orelse l.len;
            win = std.fmt.parseInt(u32, l[1..sp], 10) catch no_win;
        } else if (std.mem.startsWith(u8, l, "  e")) {
            const sp = std.mem.indexOfScalarPos(u8, l, 3, ' ') orelse l.len;
            ident = l[sp..];
        }
        out[n] = .{ .start = @intCast(off), .len = @intCast(l.len), .hash = std.hash.Wyhash.hash(@backingInt(kind), ident), .win = if (kind == .header) no_win else win, .kind = kind };
        n += 1;
    }
    return n;
}

fn has(lines: []const Line, l: Line) bool {
    for (lines) |o| if (o.kind == l.kind and o.win == l.win and o.hash == l.hash) return true;
    return false;
}

fn hasWin(lines: []const Line, win: u32) bool {
    for (lines) |o| if (o.kind == .window and o.win == win) return true;
    return false;
}

const Out = struct {
    buf: []u8,
    n: usize = 0,
    over: bool = false,

    fn raw(o: *Out, s: []const u8) void {
        if (o.over or o.n + s.len > o.buf.len) {
            o.over = true;
            return;
        }
        @memcpy(o.buf[o.n..][0..s.len], s);
        o.n += s.len;
    }
    fn line(o: *Out, prefix: []const u8, text: []const u8) void {
        o.raw(prefix);
        o.raw(text);
        o.raw("\n");
    }
};

pub const Result = union(enum) {
    /// send the full current map
    full,
    /// nothing but the header changed: `text` is the header-only notice
    unchanged: []const u8,
    /// `text` holds the delta
    delta: []const u8,
};

pub const unchanged_note = "Desktop map unchanged since your previous turn; its refs remain valid.\n";
pub const delta_note = "Desktop map changes since your previous turn (refs of unchanged elements remain valid):\n";

/// Delta of `cur` against `prev`, written into `out`.
pub fn write(prev: []const u8, cur: []const u8, out: []u8) Result {
    if (prev.len == 0 or cur.len == 0) return .full;
    var pl: [max_lines]Line = undefined;
    var cl: [max_lines]Line = undefined;
    const pn = parse(prev, &pl) orelse return .full;
    const cn = parse(cur, &cl) orelse return .full;
    const p = pl[0..pn];
    const c = cl[0..cn];
    var o: Out = .{ .buf = out };
    o.raw(delta_note);
    for (c) |l| if (l.kind == .header) o.line("", cur[l.start..][0..l.len]);
    const head_len = o.n;
    // Windows in current order: emit the window line when anything inside it changed.
    for (c) |wl| {
        if (wl.kind != .window) continue;
        var changed = !has(p, wl);
        if (!changed) for (c) |l| if (l.kind == .elem and l.win == wl.win and !has(p, l)) {
            changed = true;
        };
        if (!changed) for (p) |l| if (l.kind == .elem and l.win == wl.win and !has(c, l)) {
            changed = true;
        };
        if (!changed) continue;
        o.line("", cur[wl.start..][0..wl.len]);
        for (p) |l| if (l.kind == .elem and l.win == wl.win and !has(c, l)) o.line("- ", std.mem.trimStart(u8, prev[l.start..][0..l.len], " "));
        for (c) |l| if (l.kind == .elem and l.win == wl.win and !has(p, l)) o.line("+ ", std.mem.trimStart(u8, cur[l.start..][0..l.len], " "));
    }
    var nb: [24]u8 = undefined;
    for (p) |l| if (l.kind == .window and !hasWin(c, l.win)) o.line(std.fmt.bufPrint(&nb, "w{d}", .{l.win}) catch "w?", " closed");
    if (o.over) return .full;
    if (o.n == head_len) {
        var u: Out = .{ .buf = out };
        u.raw(unchanged_note);
        for (c) |l| if (l.kind == .header) u.line("", cur[l.start..][0..l.len]);
        return if (u.over) .full else .{ .unchanged = out[0..u.n] };
    }
    if (o.n * 100 >= cur.len * full_ratio_pct) return .full;
    return .{ .delta = out[0..o.n] };
}

// ------------------------------------------------------------------------------------------------ tests

const testing = std.testing;

const map_a =
    \\@10 screen 1280x800 windows 2
    \\w0 "Mail" app=Mail 0,0,800,600 z0 vis100% focus stable0ms
    \\  e1a btn "Send" 10,10,40,20
    \\  e1b txt "To" ="" 10,40,200,20 focused
    \\  e1c btn "Attach" 60,10,40,20
    \\  e1d btn "Format" 110,10,40,20
    \\  e1e btn "Signature" 160,10,40,20
    \\w1 "Notes" app=Notes 800,0,480,600 z1 vis100% stable0ms
    \\  e2a btn "New Note" 810,10,60,20
    \\  e2b btn "Share" 880,10,60,20
    \\
;

test "identical maps except refs and sequence are reported unchanged" {
    const b =
        \\@11 screen 1280x800 windows 2
        \\w0 "Mail" app=Mail 0,0,800,600 z0 vis100% focus stable0ms
        \\  e9a btn "Send" 10,10,40,20
        \\  e9b txt "To" ="" 10,40,200,20 focused
        \\  e9c btn "Attach" 60,10,40,20
        \\  e9d btn "Format" 110,10,40,20
        \\  e9e btn "Signature" 160,10,40,20
        \\w1 "Notes" app=Notes 800,0,480,600 z1 vis100% stable0ms
        \\  e3a btn "New Note" 810,10,60,20
        \\  e3b btn "Share" 880,10,60,20
        \\
    ;
    var out: [512]u8 = undefined;
    const r = write(map_a, b, &out);
    try testing.expect(r == .unchanged);
    try testing.expect(std.mem.indexOf(u8, r.unchanged, "@11 screen") != null);
}

test "a changed value yields one minus and one plus line under its window only" {
    const b =
        \\@12 screen 1280x800 windows 2
        \\w0 "Mail" app=Mail 0,0,800,600 z0 vis100% focus stable0ms
        \\  e5a btn "Send" 10,10,40,20
        \\  e5b txt "To" ="ana@example.com" 10,40,200,20 focused
        \\  e5c btn "Attach" 60,10,40,20
        \\  e5d btn "Format" 110,10,40,20
        \\  e5e btn "Signature" 160,10,40,20
        \\w1 "Notes" app=Notes 800,0,480,600 z1 vis100% stable0ms
        \\  e6a btn "New Note" 810,10,60,20
        \\  e6b btn "Share" 880,10,60,20
        \\
    ;
    var out: [1024]u8 = undefined;
    const r = write(map_a, b, &out);
    try testing.expect(r == .delta);
    const d = r.delta;
    try testing.expect(std.mem.indexOf(u8, d, "- e1b txt \"To\" =\"\"") != null);
    try testing.expect(std.mem.indexOf(u8, d, "+ e5b txt \"To\" =\"ana@example.com\"") != null);
    try testing.expect(std.mem.indexOf(u8, d, "w0 \"Mail\"") != null);
    try testing.expect(std.mem.indexOf(u8, d, "Notes") == null);
}

test "closed windows are reported and large changes fall back to the full map" {
    const closed =
        \\@13 screen 1280x800 windows 1
        \\w0 "Mail" app=Mail 0,0,800,600 z0 vis100% focus stable0ms
        \\  e7a btn "Send" 10,10,40,20
        \\  e7b txt "To" ="" 10,40,200,20 focused
        \\  e7c btn "Attach" 60,10,40,20
        \\  e7d btn "Format" 110,10,40,20
        \\  e7e btn "Signature" 160,10,40,20
        \\
    ;
    var out: [1024]u8 = undefined;
    const r = write(map_a, closed, &out);
    try testing.expect(r == .delta);
    try testing.expect(std.mem.indexOf(u8, r.delta, "w1 closed") != null);
    const other = "@14 screen 1280x800 windows 1\nw0 \"Finder\" app=Finder 0,0,800,600 z0 vis100% focus stable0ms\n  e8a btn \"Go\" 1,1,2,2\n";
    try testing.expect(write(map_a, other, &out) == .full);
}

test "empty inputs, overflowing output and too many lines send the full map" {
    var out: [16]u8 = undefined;
    try testing.expect(write("", map_a, &out) == .full);
    try testing.expect(write(map_a, "", &out) == .full);
    try testing.expect(write(map_a, map_a, &out) == .full); // even the unchanged note does not fit
    var big: [max_lines * 4 + 8]u8 = undefined;
    var i: usize = 0;
    while (i + 4 <= big.len) : (i += 4) @memcpy(big[i..][0..4], "  x\n");
    var out2: [64]u8 = undefined;
    try testing.expect(write(big[0..i], map_a, &out2) == .full);
}
