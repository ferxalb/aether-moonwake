//! Eviction, slot packing, arena reclamation, tool-pair helpers and mid-turn steer tracking for `session.Context`.
const std = @import("std");
const s = @import("session.zig");

const Context = s.Context;
const Class = s.Class;
const Rec = s.Rec;

pub fn countEvictableSlots(c: *const Context, limit: u32) u32 {
    var avail: u32 = 0;
    for (0..c.n) |i| {
        const r = &c.recs[i];
        if (r.state == .dead or (r.class != .working and r.class != .episodic) or c.pinned(i)) continue;
        avail += 1;
        if (avail >= limit) return avail;
    }
    return avail;
}

pub fn evict(c: *Context, class: Class, free_bytes: u32, free_slots: u32) void {
    const ci = @backingInt(class);
    var fb: u32 = 0;
    var fs: u32 = 0;
    var i: usize = @min(c.evict_hint[ci], c.n);
    var first_kept: ?usize = null;
    while (i < c.n and (fb < free_bytes or fs < free_slots)) : (i += 1) {
        const r = c.recs[i];
        if (r.state == .dead or r.class != class) continue;
        if (c.pinned(i)) {
            if (first_kept == null) first_kept = i;
            continue;
        }
        fb += r.len;
        fs += 1;
        c.killUnit(i);
        c.stats.evicted += 1;
    }
    c.evict_hint[ci] = @intCast(first_kept orelse i);
}

pub fn pinned(c: *const Context, i: usize) bool {
    const r = c.recs[i];
    if (r.kind == .tool_result) return false;
    if (r.kind != .tool_call) return r.tentative;
    return c.resultOf(i) == null and r.gen == c.obs.gen;
}

pub fn resultOf(c: *const Context, i: usize) ?usize {
    const rev = c.recs[i].rev;
    var j = i + 1;
    while (j < c.n and j < i + 64) : (j += 1) {
        if (c.recs[j].kind == .tool_result and c.recs[j].pair == rev and c.recs[j].state == .active) return j;
    }
    return null;
}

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

pub fn packSlots(c: *Context) void {
    var w: u32 = 0;
    for (0..c.n) |i| {
        if (c.recs[i].state == .dead) continue;
        c.recs[w] = c.recs[i];
        w += 1;
    }
    c.n = w;
    c.evict_hint = @splat(0);
}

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
    c.evict_hint = @splat(0);
    c.stats.reclaims += 1;
}

pub fn canMarkSteered(c: *const Context) bool {
    for (c.steered) |x| if (x == 0) return true;
    return false;
}

pub fn tryMarkSteered(c: *Context, rev: u32) bool {
    if (rev == 0 or rev <= c.remote_rev) return true;
    for (c.steered) |x| if (x == rev) return true;
    for (&c.steered) |*x| if (x.* == 0) {
        x.* = rev;
        return true;
    };
    return false;
}

pub fn markSteered(c: *Context, rev: u32) void {
    _ = tryMarkSteered(c, rev);
}

pub fn unmarkSteered(c: *Context, rev: u32) void {
    for (&c.steered) |*x| if (x.* == rev) {
        x.* = 0;
    };
}

pub fn pruneSteered(c: *Context) void {
    for (&c.steered) |*x| if (x.* <= c.remote_rev) {
        x.* = 0;
    };
}

pub fn hasSteered(c: *const Context) bool {
    for (c.steered) |x| if (x != 0) return true;
    return false;
}

pub fn held(c: *const Context, r: *const Rec) bool {
    if (r.rev <= c.remote_rev) return true;
    for (c.steered) |x| if (x != 0 and x == r.rev) return true;
    return false;
}
