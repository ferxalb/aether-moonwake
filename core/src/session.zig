//! Bounded, deterministic session memory (sans-I/O, zero heap allocation, lives inside the caller-owned arena).
//!
//! Records live in a fixed table over one byte arena, kept in arrival order (slot order == arena order), so
//! compaction is a linear pass. Three stored classes plus a replaceable observation identity:
//!   protected  objectives, user instructions/corrections, declined decisions, pending confirmations, uncertain
//!              effects. Never evicted or truncated; superseding is explicit and one-way.
//!   working    recent exchanges and tool call/result pairs (paired records are kept or dropped together).
//!   episodic   compact closed history and retired protected records.
//!   observation   `Observation`: snapshot identity and freshness only, never pixels or screen text.
//! Provenance separates user words, model claims, untrusted screen text and engine-verified outcomes.
const std = @import("std");
const budget = @import("ctx_budget.zig");

pub const max_recs = 1024;
pub const arena_cap = 256 * 1024;
/// Protected text is stored in chunks of at most this many bytes (never split inside a UTF-8 sequence).
pub const chunk = 1024;
/// Working records are clipped to this many bytes with an explicit omission marker.
pub const max_working_text = 512;
const np_reserve = 64; // slots only protected records may use
const quota = [3]u32{ 96 * 1024, 112 * 1024, 32 * 1024 };

pub const Class = enum(u8) { protected, working, episodic };
pub const Kind = enum(u8) {
    objective,
    instruction,
    correction,
    decision,
    pending_confirm,
    uncertain,
    user,
    assistant,
    tool_call,
    tool_result,
    progress,
    outcome,
    superseded,
};
pub const Prov = enum(u8) { user, model, screen, verified, local };
pub const State = enum(u8) { active, dead };

pub fn classOf(k: Kind) Class {
    return switch (k) {
        .objective, .instruction, .correction, .decision, .pending_confirm, .uncertain => .protected,
        .user, .assistant, .tool_call, .tool_result, .progress => .working,
        .outcome, .superseded => .episodic,
    };
}

pub const Rec = struct {
    off: u32,
    len: u16,
    tok: u16,
    /// Revision: monotonic across the session; chunks of one logical record share it.
    rev: u32,
    /// Result records: the `rev` of their call.
    pair: u32,
    gen: u32,
    /// Observation sequence current when the record was made.
    seq: u64,
    class: Class,
    kind: Kind,
    prov: Prov,
    state: State,
    /// A model claim of a response that has not completed yet.
    tentative: bool,
    /// Continuation chunk of the previous record.
    cont: bool,
};

pub const Observation = struct {
    seq: u64 = 0,
    t_ns: u64 = 0,
    gen: u32 = 0,
    valid: bool = false,
};

pub const Stats = struct { reclaims: u32 = 0, evicted: u32 = 0, folded: u32 = 0, dropped: u32 = 0, compactions: u32 = 0 };

pub const Error = error{Capacity};

pub const Context = struct {
    recs: [max_recs]Rec = undefined,
    arena: [arena_cap]u8 = undefined,
    n: u32 = 0,
    live: u32 = 0,
    top: u32 = 0,
    /// Live bytes and active tokens per stored class.
    bytes: [3]u32 = @splat(0),
    toks: [3]u32 = @splat(0),
    next_rev: u32 = 1,
    /// Highest protected revision the confirmed remote conversation already holds / the in-flight request carries.
    remote_rev: u32 = 0,
    inflight_rev: u32 = 0,
    /// Compaction is skipped until a record newer than this arrives (it could not make progress).
    stall_rev: u32 = 0,
    obs: Observation = .{},
    stats: Stats = .{},

    /// New session or task: forgets everything without touching the (large) storage arrays.
    pub fn clear(c: *Context) void {
        c.n = 0;
        c.live = 0;
        c.top = 0;
        c.bytes = @splat(0);
        c.toks = @splat(0);
        c.next_rev = 1;
        c.remote_rev = 0;
        c.inflight_rev = 0;
        c.stall_rev = 0;
        c.obs = .{};
        c.stats = .{};
    }

    pub fn text(c: *const Context, r: *const Rec) []const u8 {
        return c.arena[r.off .. r.off + r.len];
    }

    pub fn tokens(c: *const Context) u32 {
        return c.toks[0] + c.toks[1] + c.toks[2];
    }

    pub fn observe(c: *Context, seq: u64, t_ns: u64, gen: u32) void {
        c.obs = .{ .seq = seq, .t_ns = t_ns, .gen = gen, .valid = true };
    }

    /// Desktop references are actionable only for the current snapshot and while it is fresh.
    pub fn actionable(c: *const Context, seq: u64, now_ns: u64, max_age_ns: u64) bool {
        return c.obs.valid and c.obs.seq == seq and now_ns -| c.obs.t_ns <= max_age_ns;
    }

    /// Appends one logical record; returns its revision. Protected text is exact (chunked), never clipped;
    /// working text is clipped with an explicit marker. `error.Capacity` means mandatory state cannot fit.
    pub fn add(c: *Context, kind: Kind, prov: Prov, gen: u32, pair: u32, src: []const u8) Error!u32 {
        const class = classOf(kind);
        const rev = c.next_rev;
        var tmp: [max_working_text]u8 = undefined;
        var s = src;
        if (class != .protected and s.len > max_working_text) s = tmp[0..clipInto(&tmp, src)];
        var rest = s;
        var cont = false;
        while (true) {
            const n = clipLen(rest, chunk);
            try c.put(.{
                .off = 0,
                .len = @intCast(n),
                .tok = @intCast(@min(budget.estimate(rest[0..n]) + 4, std.math.maxInt(u16))),
                .rev = rev,
                .pair = pair,
                .gen = gen,
                .seq = c.obs.seq,
                .class = class,
                .kind = kind,
                .prov = prov,
                .state = .active,
                .tentative = kind == .assistant and prov == .model,
                .cont = cont,
            }, rest[0..n]);
            rest = rest[n..];
            cont = true;
            if (rest.len == 0) break;
        }
        c.next_rev += 1;
        return rev;
    }

    fn put(c: *Context, r0: Rec, t: []const u8) Error!void {
        var r = r0;
        const ci = @backingInt(r.class);
        if (c.bytes[ci] + t.len > quota[ci]) {
            if (r.class == .protected) return error.Capacity;
            c.evict(r.class, c.bytes[ci] + @as(u32, @intCast(t.len)) - quota[ci] + quota[ci] / 8, 0);
            if (c.bytes[ci] + t.len > quota[ci]) return error.Capacity;
        }
        const limit: u32 = if (r.class == .protected) max_recs else max_recs - np_reserve;
        if (c.n >= max_recs or c.live >= limit) {
            if (c.n > c.live) c.reclaim();
            if (c.live >= limit) {
                c.evict(.working, 0, max_recs / 8);
                if (c.live >= limit) c.evict(.episodic, 0, max_recs / 8);
                if (c.live >= limit) return error.Capacity;
            }
            if (c.n >= max_recs) c.reclaim();
        }
        if (c.top + t.len > arena_cap) c.reclaim();
        r.off = c.top;
        @memcpy(c.arena[c.top..][0..t.len], t);
        c.top += @intCast(t.len);
        c.recs[c.n] = r;
        c.n += 1;
        c.live += 1;
        c.bytes[ci] += @intCast(t.len);
        c.toks[ci] += r.tok;
    }

    /// Marks record `i` dead (its pair partner with it) and releases its accounting.
    pub fn kill(c: *Context, i: usize) void {
        const r = &c.recs[i];
        if (r.state == .dead) return;
        r.state = .dead;
        const ci = @backingInt(r.class);
        c.bytes[ci] -= r.len;
        c.toks[ci] -= r.tok;
        c.live -= 1;
        c.stats.dropped += 1;
    }

    /// Drops the oldest non-pinned records of `class` until `free_bytes` and `free_slots` are released.
    fn evict(c: *Context, class: Class, free_bytes: u32, free_slots: u32) void {
        var fb: u32 = 0;
        var fs: u32 = 0;
        var i: usize = 0;
        while (i < c.n and (fb < free_bytes or fs < free_slots)) : (i += 1) {
            const r = c.recs[i];
            if (r.state == .dead or r.class != class or c.pinned(i)) continue;
            fb += r.len;
            fs += 1;
            c.killUnit(i);
            c.stats.evicted += 1;
        }
        c.reclaim();
    }

    /// A call whose result has not arrived yet in its own generation is part of an open protocol pair.
    pub fn pinned(c: *const Context, i: usize) bool {
        const r = c.recs[i];
        if (r.kind == .tool_result) return false;
        if (r.kind != .tool_call) return r.tentative;
        return c.resultOf(i) == null and r.gen == c.obs.gen;
    }

    /// Slot of the result of the call at slot `i`, if it arrived.
    pub fn resultOf(c: *const Context, i: usize) ?usize {
        const rev = c.recs[i].rev;
        var j = i + 1;
        while (j < c.n and j < i + 64) : (j += 1) {
            if (c.recs[j].kind == .tool_result and c.recs[j].pair == rev and c.recs[j].state == .active) return j;
        }
        return null;
    }

    /// Call at `i` (or result whose call is found) and its partner die together.
    pub fn killUnit(c: *Context, i: usize) void {
        const r = c.recs[i];
        c.kill(i);
        if (r.kind == .tool_call) {
            if (c.resultOf(i)) |j| c.kill(j);
        } else if (r.kind == .tool_result) {
            var j = i;
            while (j > 0 and j + 64 > i) {
                j -= 1;
                if (c.recs[j].rev == r.pair and c.recs[j].state == .active) {
                    c.kill(j);
                    break;
                }
            }
        }
    }

    /// Packs live records and arena bytes; order is preserved.
    pub fn reclaim(c: *Context) void {
        var w: u32 = 0;
        var top: u32 = 0;
        for (0..c.n) |i| {
            var r = c.recs[i];
            if (r.state == .dead) continue;
            std.mem.copyForwards(u8, c.arena[top..][0..r.len], c.arena[r.off..][0..r.len]);
            r.off = top;
            c.recs[w] = r;
            w += 1;
            top += r.len;
        }
        c.n = w;
        c.top = top;
        c.stats.reclaims += 1;
    }

    /// Retires an active protected record (all chunks) into a compact episodic record. Explicit and one-way:
    /// compile never lists it as an instruction again.
    pub fn retire(c: *Context, rev: u32, as: Kind, keep_bytes: usize) bool {
        var found = false;
        for (0..c.n) |i| {
            const r = &c.recs[i];
            if (r.rev != rev or r.state == .dead or r.class != .protected) continue;
            found = true;
            const ci = @backingInt(Class.protected);
            c.bytes[ci] -= r.len;
            c.toks[ci] -= r.tok;
            if (r.cont) {
                r.len = 0;
                r.tok = 0;
                r.state = .dead;
                c.live -= 1;
                continue;
            }
            r.len = @intCast(clipLen(c.arena[r.off .. r.off + r.len], keep_bytes));
            r.tok = @intCast(@min(budget.estimate(c.arena[r.off .. r.off + r.len]) + 4, std.math.maxInt(u16)));
            r.class = .episodic;
            r.kind = as;
            c.bytes[2] += r.len;
            c.toks[2] += r.tok;
        }
        return found;
    }

    pub fn supersede(c: *Context, rev: u32) bool {
        return c.retire(rev, .superseded, 96);
    }

    /// Latest active protected record of `kind`, if any.
    pub fn latest(c: *const Context, kind: Kind) ?u32 {
        var i = c.n;
        while (i > 0) {
            i -= 1;
            const r = c.recs[i];
            if (r.state == .active and r.kind == kind) return r.rev;
        }
        return null;
    }

    pub fn commit(c: *Context) void {
        for (c.recs[0..c.n]) |*r| r.tentative = false;
        c.remote_rev = c.inflight_rev;
    }

    /// Drops the model claims of a response that did not complete (a retry regenerates them).
    pub fn rollback(c: *Context) void {
        for (0..c.n) |i| {
            if (c.recs[i].state == .active and c.recs[i].tentative) c.kill(i);
        }
    }

    /// Tokens of protected records the remote conversation does not hold yet.
    pub fn unsentTokens(c: *const Context) u32 {
        var t: u32 = 0;
        for (c.recs[0..c.n]) |r| {
            if (r.state == .active and r.class == .protected and r.rev > c.remote_rev) t +|= r.tok;
        }
        return t;
    }
};

/// Length of the longest prefix of `s` that is at most `cap` bytes and ends on a UTF-8 boundary.
pub fn clipLen(s: []const u8, cap: usize) usize {
    if (s.len <= cap) return s.len;
    var n = cap;
    while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1;
    return n;
}

/// Copies `src` into `dst`; when it does not fit, ends with an explicit "[+N bytes omitted]" marker and never
/// splits a UTF-8 sequence. Returns the bytes written.
pub fn clipInto(dst: []u8, src: []const u8) usize {
    if (src.len <= dst.len) {
        @memcpy(dst[0..src.len], src);
        return src.len;
    }
    if (dst.len < 40) {
        const n = clipLen(src, dst.len);
        @memcpy(dst[0..n], src[0..n]);
        return n;
    }
    const n = clipLen(src, dst.len - 30);
    @memcpy(dst[0..n], src[0..n]);
    const m = std.fmt.bufPrint(dst[n..], "[+{d} bytes omitted]", .{src.len - n}) catch return n;
    return n + m.len;
}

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
