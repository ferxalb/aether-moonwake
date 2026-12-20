//! Bounded, deterministic session memory (sans-I/O, zero heap allocation, caller-owned arena).
//! Records stay in arrival order (slot order == arena order) so compaction is linear:
//!   protected  objectives, user instructions/corrections, declined decisions, pending confirmations, uncertain
//!              effects. Never evicted or truncated; superseding is explicit and one-way.
//!   working    recent exchanges and tool call/result pairs (paired records are kept or dropped together).
//!   episodic   compact closed history and retired protected records.
//!   obs        `Observation`: snapshot identity and freshness only, never pixels or screen text.
const std = @import("std");
const budget = @import("ctx_budget.zig");
const ops = @import("session_ops.zig");

pub const max_recs = 1024;
/// Protected text is stored in chunks of at most this many bytes (never split inside a UTF-8 sequence).
pub const chunk = 1024;
/// Working records are clipped to this many bytes with an explicit omission marker.
pub const max_working_text = 512;
/// Larger slack amortizes eviction and lazy slot packing so steady-state ingestion avoids p99 spikes.
const evict_slack_bytes = 2048;
const evict_slack_slots = 32;
const np_reserve = 64; // slots only protected records may use
/// Rendered bytes one protected record adds on top of its text (list marker, correction/decision tag).
pub const render_overhead = 24;
/// Protected state is bounded by what a rebuilt request can actually carry: text plus `render_overhead` per logical
/// record. `agent_request.zig` asserts at comptime that its rebuild cap holds this much plus fixed headers.
pub const mandatory_cap = 32 * 1024;
pub const quota = [3]u32{ mandatory_cap, 112 * 1024, 32 * 1024 };
/// Live bytes never exceed the sum of the class quotas, so one reclaim always makes room in the arena.
pub const arena_cap = 192 * 1024;
pub const max_steered = 4;
comptime {
    std.debug.assert(quota[0] + quota[1] + quota[2] <= arena_cap);
}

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
    seq: u64,
    off: u32,
    rev: u32,
    pair: u32,
    gen: u32,
    len: u16,
    tok: u16,
    class: Class,
    kind: Kind,
    prov: Prov,
    state: State,
    tentative: bool,
    cont: bool,
};

pub const Observation = struct { seq: u64 = 0, t_ns: u64 = 0, gen: u32 = 0, valid: bool = false };
pub const Stats = struct { reclaims: u32 = 0, evicted: u32 = 0, folded: u32 = 0, dropped: u32 = 0, compactions: u32 = 0 };
pub const Error = error{Capacity};

pub const Context = struct {
    recs: [max_recs]Rec = undefined,
    arena: [arena_cap]u8 = undefined,
    n: u32 = 0,
    live: u32 = 0,
    top: u32 = 0,
    bytes: [3]u32 = @splat(0),
    toks: [3]u32 = @splat(0),
    /// Active logical protected records per protected Kind (indices 0..6).
    prot_cnt: [6]u16 = @splat(0),
    /// Hint for oldest potentially live record per evictable class (1 = working, 2 = episodic).
    evict_hint: [3]u32 = @splat(0),
    next_rev: u32 = 1,
    remote_rev: u32 = 0,
    inflight_rev: u32 = 0,
    /// Protected revisions already carried by accepted/pending mid-turn steers (never resent in delta).
    steered: [max_steered]u32 = @splat(0),
    mand: u32 = 0,
    tent_rev: u32 = std.math.maxInt(u32),
    stall_rev: u32 = 0,
    obs: Observation = .{},
    stats: Stats = .{},

    pub const countEvictableSlots = ops.countEvictableSlots;
    pub const evict = ops.evict;
    pub const pinned = ops.pinned;
    pub const resultOf = ops.resultOf;
    pub const killUnit = ops.killUnit;
    pub const packSlots = ops.packSlots;
    pub const reclaim = ops.reclaim;
    pub const canMarkSteered = ops.canMarkSteered;
    pub const tryMarkSteered = ops.tryMarkSteered;
    pub const markSteered = ops.markSteered;
    pub const unmarkSteered = ops.unmarkSteered;
    pub const pruneSteered = ops.pruneSteered;
    pub const hasSteered = ops.hasSteered;
    pub const held = ops.held;

    pub fn clear(c: *Context) void {
        c.n = 0;
        c.live = 0;
        c.top = 0;
        c.bytes = @splat(0);
        c.toks = @splat(0);
        c.prot_cnt = @splat(0);
        c.evict_hint = @splat(0);
        c.next_rev = 1;
        c.remote_rev = 0;
        c.inflight_rev = 0;
        c.steered = @splat(0);
        c.mand = 0;
        c.tent_rev = std.math.maxInt(u32);
        c.stall_rev = 0;
        c.obs = .{};
        c.stats = .{};
    }

    pub fn text(c: *const Context, r: *const Rec) []const u8 {
        return c.arena[r.off .. r.off + r.len];
    }
    pub fn tokens(c: *const Context) u32 {
        return c.toks[0] +| c.toks[1] +| c.toks[2];
    }
    pub fn observe(c: *Context, seq: u64, t_ns: u64, gen: u32) void {
        c.obs = .{ .seq = seq, .t_ns = t_ns, .gen = gen, .valid = true };
    }
    pub fn actionable(c: *const Context, seq: u64, now_ns: u64, max_age_ns: u64) bool {
        return c.obs.valid and c.obs.seq == seq and now_ns -| c.obs.t_ns <= max_age_ns;
    }

    pub fn protCount(c: *const Context, kind: Kind) u16 {
        const ki = @backingInt(kind);
        return if (ki < 6) c.prot_cnt[ki] else 0;
    }

    /// Appends one logical record atomically; returns its revision. On `error.Capacity` nothing is stored,
    /// no working/episodic records are evicted, and no revision is consumed.
    pub fn add(c: *Context, kind: Kind, prov: Prov, gen: u32, pair: u32, src: []const u8) Error!u32 {
        const class = classOf(kind);
        if (c.next_rev == std.math.maxInt(u32)) return error.Capacity;
        const rev = c.next_rev;
        if (class == .protected and (src.len > mandatory_cap or c.mand +| src.len +| render_overhead > mandatory_cap)) {
            return error.Capacity;
        }
        var tmp: [max_working_text]u8 = undefined;
        var s = src;
        if (class != .protected and s.len > max_working_text) s = tmp[0..clipInto(&tmp, src)];
        var n_chunks: u32 = 0;
        var rest = s;
        while (true) {
            n_chunks += 1;
            rest = rest[clipLen(rest, chunk)..];
            if (rest.len == 0) break;
        }
        try c.reserve(class, n_chunks, s.len);
        rest = s;
        var cont = false;
        while (true) {
            const n = clipLen(rest, chunk);
            c.append(.{
                .seq = c.obs.seq,
                .off = 0,
                .rev = rev,
                .pair = pair,
                .gen = gen,
                .len = @intCast(n),
                .tok = @intCast(@min(budget.estimate(rest[0..n]) + 4, std.math.maxInt(u16))),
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

    fn reserve(c: *Context, class: Class, n_chunks: u32, bytes: usize) Error!void {
        const ci = @backingInt(class);
        if (class == .protected) {
            if (bytes > mandatory_cap or c.mand +| bytes +| render_overhead > mandatory_cap) return error.Capacity;
        } else if (bytes > quota[ci]) {
            return error.Capacity;
        } else if (c.bytes[ci] +| bytes > quota[ci]) {
            const need_b: u32 = @intCast(@min(@as(u64, c.bytes[ci]) + bytes - quota[ci] + evict_slack_bytes, std.math.maxInt(u32)));
            c.evict(class, need_b, 0);
            if (c.bytes[ci] +| bytes > quota[ci]) return error.Capacity;
        }
        const limit: u32 = if (class == .protected) max_recs else max_recs - np_reserve;
        if (n_chunks > limit) return error.Capacity;
        if (c.live +| n_chunks > limit) {
            const deficit = c.live + n_chunks - limit;
            // Prove enough slots can be reclaimed before evicting anything (strict atomicity on Capacity error).
            if (c.countEvictableSlots(deficit) < deficit) return error.Capacity;
            const over = deficit +| evict_slack_slots;
            c.evict(.working, 0, over);
            if (c.live +| n_chunks > limit) c.evict(.episodic, 0, c.live + n_chunks - limit +| evict_slack_slots);
            if (c.live +| n_chunks > limit) return error.Capacity;
        }
        if (c.n + n_chunks > max_recs) c.packSlots();
        if (c.top + bytes > arena_cap) c.reclaim();
        std.debug.assert(c.n + n_chunks <= max_recs and c.top + bytes <= arena_cap);
    }

    fn append(c: *Context, r0: Rec, t: []const u8) void {
        var r = r0;
        const ci = @backingInt(r.class);
        r.off = c.top;
        @memcpy(c.arena[c.top..][0..t.len], t);
        c.top += @intCast(t.len);
        c.recs[c.n] = r;
        c.n += 1;
        c.live += 1;
        c.bytes[ci] += @intCast(t.len);
        c.toks[ci] += r.tok;
        if (r.class == .protected) {
            c.mand += mandCost(&r);
            if (!r.cont) c.prot_cnt[@backingInt(r.kind)] += 1;
        }
        if (r.tentative) c.tent_rev = @min(c.tent_rev, r.rev);
    }

    pub fn kill(c: *Context, i: usize) void {
        const r = &c.recs[i];
        if (r.state == .dead) return;
        r.state = .dead;
        const ci = @backingInt(r.class);
        c.bytes[ci] -= r.len;
        c.toks[ci] -= r.tok;
        if (r.class == .protected) {
            c.mand -= mandCost(r);
            if (!r.cont) c.prot_cnt[@backingInt(r.kind)] -= 1;
        }
        c.live -= 1;
        c.stats.dropped += 1;
    }

    fn mandCost(r: *const Rec) u32 {
        return r.len + if (r.cont) @as(u32, 0) else render_overhead;
    }

    pub fn slotAtRev(c: *const Context, rev: u32) usize {
        var lo: usize = 0;
        var hi: usize = c.n;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (c.recs[mid].rev < rev) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    pub fn retire(c: *Context, rev: u32, as: Kind, keep_bytes: usize) bool {
        var found = false;
        var i = c.slotAtRev(rev);
        while (i < c.n and c.recs[i].rev == rev) : (i += 1) {
            const r = &c.recs[i];
            if (r.state == .dead or r.class != .protected) continue;
            found = true;
            c.bytes[0] -= r.len;
            c.toks[0] -= r.tok;
            c.mand -= mandCost(r);
            if (!r.cont) c.prot_cnt[@backingInt(r.kind)] -= 1;
            if (r.cont) {
                r.len = 0;
                r.tok = 0;
                r.state = .dead;
                c.live -= 1;
                c.stats.dropped += 1;
                continue;
            }
            r.len = @intCast(clipLen(c.arena[r.off .. r.off + r.len], keep_bytes));
            r.tok = @intCast(@min(budget.estimate(c.arena[r.off .. r.off + r.len]) + 4, std.math.maxInt(u16)));
            r.class = .episodic;
            r.kind = as;
            c.bytes[2] += r.len;
            c.toks[2] += r.tok;
            c.evict_hint[2] = @min(c.evict_hint[2], @as(u32, @intCast(i)));
        }
        if (c.bytes[2] > quota[2]) c.evict(.episodic, c.bytes[2] - quota[2], 0);
        return found;
    }

    pub fn supersede(c: *Context, rev: u32) bool {
        return c.retire(rev, .superseded, 96);
    }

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
        if (c.tent_rev != std.math.maxInt(u32)) {
            for (c.recs[c.slotAtRev(c.tent_rev)..c.n]) |*r| r.tentative = false;
            c.tent_rev = std.math.maxInt(u32);
        }
        c.remote_rev = c.inflight_rev;
        c.pruneSteered();
    }

    pub fn rollback(c: *Context) void {
        if (c.tent_rev == std.math.maxInt(u32)) return;
        var i = c.slotAtRev(c.tent_rev);
        while (i < c.n) : (i += 1) {
            if (c.recs[i].state == .active and c.recs[i].tentative) c.kill(i);
        }
        c.tent_rev = std.math.maxInt(u32);
    }

    pub fn forgetRemote(c: *Context) void {
        c.remote_rev = 0;
        c.steered = @splat(0);
    }

    pub fn unsentTokens(c: *const Context) u32 {
        var t: u32 = 0;
        for (c.recs[c.slotAtRev(c.remote_rev +| 1)..c.n]) |*r| {
            if (r.state == .active and r.class == .protected and !c.held(r)) t +|= r.tok;
        }
        return t;
    }
};

/// Longest prefix of `s` at most `cap` bytes ending on a UTF-8 boundary (invalid runs advance by `cap`).
pub fn clipLen(s: []const u8, cap: usize) usize {
    if (s.len <= cap) return s.len;
    var n = cap;
    while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1;
    return if (n == 0) cap else n;
}

/// Copies `src` into `dst` with an explicit "[+N bytes omitted]" marker on truncation.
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

test {
    _ = @import("session_test.zig");
}
