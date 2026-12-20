//! Deterministic incremental compaction of the session store (no I/O, no clock, no randomness, no allocation).
//!
//! Levels are cumulative and every pass is a single linear scan:
//!   observations  drop redundant records: repeated assistant/progress lines and stale progress.
//!   history       fold closed working records (older than the newest `keep_history`) into compact episodic lines.
//!   rebuild       fold all but the newest `keep_rebuild`, then drop the oldest episodic units until the store
//!                 reaches `target` tokens.
//! Protected records, open tool pairs and tentative claims are never touched. Tool call/result pairs are folded
//! and dropped as units. Re-running on unchanged input changes nothing (idempotent).
const std = @import("std");
const ctx = @import("session.zig");
const budget = @import("ctx_budget.zig");

const Context = ctx.Context;

pub const keep_history = 16;
pub const keep_rebuild = 6;
const fold_bytes = 96;
const keep_progress = 4;
const keep_superseded = 8;

/// Runs the passes up to `lvl` on the store; `target` is the token goal of the deep pass. Returns true if the
/// store changed. A run that cannot make progress is remembered until a newer record arrives.
pub fn run(c: *Context, lvl: budget.Level, target: u32) bool {
    if (lvl == .none or c.stall_rev == c.next_rev) return false;
    var changed = dropRedundant(c);
    if (@backingInt(lvl) >= @backingInt(budget.Level.history)) changed = fold(c, keep_history) or changed;
    if (@backingInt(lvl) >= @backingInt(budget.Level.rebuild)) {
        changed = fold(c, keep_rebuild) or changed;
        changed = trim(c, target) or changed;
    }
    if (changed) {
        c.reclaim();
        c.stats.compactions += 1;
    } else c.stall_rev = c.next_rev;
    return changed;
}

fn dropRedundant(c: *Context) bool {
    var changed = false;
    var prev_a: ?usize = null;
    var n_progress: u32 = 0;
    var i = c.n;
    // newest-first so the newest progress lines survive
    while (i > 0) {
        i -= 1;
        const r = c.recs[i];
        if (r.state == .dead or r.class != .working or r.tentative) continue;
        if (r.kind == .progress) {
            n_progress += 1;
            if (n_progress > keep_progress) {
                c.kill(i);
                changed = true;
            }
        }
    }
    for (0..c.n) |j| {
        const r = c.recs[j];
        if (r.state == .dead or r.class != .working or r.tentative or r.kind != .assistant) continue;
        if (prev_a) |p| {
            if (std.mem.eql(u8, c.text(&c.recs[p]), c.text(&r))) {
                c.kill(p);
                changed = true;
            }
        }
        prev_a = j;
    }
    // compact provenance of superseded decisions: keep only the newest few
    var seen: u32 = 0;
    i = c.n;
    while (i > 0) {
        i -= 1;
        if (c.recs[i].state == .active and c.recs[i].kind == .superseded) {
            seen += 1;
            if (seen > keep_superseded) {
                c.kill(i);
                changed = true;
            }
        }
    }
    return changed;
}

/// Slot index before which closed working records may be folded: everything but the newest `keep` live working
/// records, moved back so a result is never separated from its call.
fn cut(c: *const Context, keep: u32) usize {
    var seen: u32 = 0;
    var i = c.n;
    while (i > 0) {
        i -= 1;
        if (c.recs[i].state == .active and c.recs[i].class == .working) {
            seen += 1;
            if (seen == keep) break;
        }
    }
    if (seen < keep) return 0;
    if (c.recs[i].kind == .tool_result) {
        var j = i;
        while (j > 0 and i - j < 64) {
            j -= 1;
            if (c.recs[j].rev == c.recs[i].pair) return j;
        }
    }
    return i;
}

fn fold(c: *Context, keep: u32) bool {
    const end = cut(c, keep);
    var changed = false;
    for (0..end) |i| {
        const r = &c.recs[i];
        if (r.state == .dead or r.class != .working or c.pinned(i)) continue;
        const old_len = r.len;
        const old_tok = r.tok;
        var n = ctx.clipLen(c.arena[r.off .. r.off + r.len], fold_bytes);
        if (n < r.len and n + 3 <= r.len) {
            @memcpy(c.arena[r.off + n ..][0..3], "…");
            n += 3;
        }
        r.len = @intCast(n);
        r.tok = @intCast(@min(budget.estimate(c.arena[r.off .. r.off + n]) + 4, old_tok));
        r.class = .episodic;
        c.bytes[1] -= old_len;
        c.toks[1] -= old_tok;
        c.bytes[2] += r.len;
        c.toks[2] += r.tok;
        c.stats.folded += 1;
        changed = true;
    }
    return changed;
}

fn trim(c: *Context, target: u32) bool {
    var changed = false;
    var i: usize = 0;
    while (i < c.n and c.tokens() > target) : (i += 1) {
        const r = c.recs[i];
        if (r.state == .dead or r.class != .episodic or c.pinned(i)) continue;
        c.killUnit(i);
        changed = true;
    }
    return changed;
}

fn fill(c: *Context, n: usize) !void {
    const pad = "0123456789" ++ "0123456789" ++ "0123456789" ++ "0123456789" ++ "0123456789" ++ "0123456789" ++ "0123456789" ++ "0123456789" ++ "0123456789" ++ "0123456789";
    var buf: [320]u8 = undefined;
    for (0..n) |i| {
        const t = std.fmt.bufPrint(&buf, "step {d} result with some descriptive text to take up room in the store {s}", .{ i, pad }) catch unreachable;
        const call = try c.add(.tool_call, .local, 1, 0, "press_element Save");
        _ = try c.add(.tool_result, .local, 1, call, t);
        _ = try c.add(.assistant, .model, 1, 0, t);
        c.commit();
    }
}

test "history fold keeps protected state and the newest records; deterministic and idempotent" {
    const t = std.testing;
    var a: Context = .{};
    var b: Context = .{};
    _ = try a.add(.correction, .user, 1, 0, "Never delete files.");
    _ = try b.add(.correction, .user, 1, 0, "Never delete files.");
    try fill(&a, 100);
    try fill(&b, 100);
    const before = a.tokens();
    try t.expect(run(&a, .history, 0));
    try t.expect(run(&b, .history, 0));
    try t.expect(a.tokens() < before);
    try t.expectEqual(a.n, b.n);
    try t.expectEqualSlices(u8, a.arena[0..a.top], b.arena[0..b.top]);
    try t.expect(!run(&a, .history, 0)); // idempotent
    try t.expectEqualStrings("Never delete files.", a.text(&a.recs[0]));
    const last = a.recs[a.n - 1];
    try t.expectEqual(ctx.Class.working, last.class);
}

test "rebuild reaches the target, never splits a pair, never drops protected records" {
    const t = std.testing;
    var c: Context = .{};
    _ = try c.add(.instruction, .user, 1, 0, "Keep names lowercase.");
    try fill(&c, 300);
    const target = c.tokens() / 4;
    _ = run(&c, .rebuild, target);
    try t.expect(c.tokens() <= target + 400);
    var calls: u32 = 0;
    var results: u32 = 0;
    for (c.recs[0..c.n]) |r| {
        if (r.kind == .tool_call) calls += 1;
        if (r.kind == .tool_result) results += 1;
        try t.expect(std.unicode.utf8ValidateSlice(c.text(&r)));
    }
    try t.expectEqual(calls, results);
    try t.expectEqual(ctx.Kind.instruction, c.recs[0].kind);
}

test "a run that cannot progress is not repeated until new records arrive" {
    const t = std.testing;
    var c: Context = .{};
    _ = try c.add(.objective, .user, 1, 0, "Task");
    try t.expect(!run(&c, .rebuild, 0));
    try t.expectEqual(c.next_rev, c.stall_rev);
    _ = try c.add(.user, .user, 1, 0, "more");
    try t.expect(c.stall_rev != c.next_rev);
}
