//! Linearization sequencer: the single authority that orders admission, Stop, activation and takeover.
//!
//! Sans-I/O and allocation-free. The runtime holds ONE mutex around every call (see runtime_owner.zig), so each
//! method below is one atomic step, and the order in which the mutex is acquired IS the linearization order.
//! The cancellation generation lives in the engine (a lock-free atomic that signal handlers may bump without the
//! mutex); this module only reads or bumps it through the `G` context, always inside its critical section.
//!
//! Linearization points
//!   admit      `reserve`: fixes the request's position in the total order of requests.
//!   stop       `stop`: bumps the generation and raises the watermark in one step. A request reserved before this
//!              step is covered (it can never start); a request reserved after it is unaffected.
//!   activate   `activate`: checks coverage AND reads the generation in one step. Either the Stop step precedes it
//!              (the request is covered and does not start) or it precedes the Stop step (the generation it read is
//!              older than the Stop's bump, so the Stop cancels it). There is no window between check and read.
//!   takeover   `tapCancel`: bumps the generation and reads the owner in one step, so a stale input callback can
//!              only ever name the work that owned the generation it bumped.
//!   owned stop `stopIfOwner`: a Stop that names the work its caller observed; it is a no-op once that work is gone.
//!
//! Identifier reuse: ids are u64 and never wrap in practice; `reserve` saturates instead of wrapping, so a
//! saturated sequencer rejects new admissions rather than reusing an id. The Stop epoch is a u32 compared with
//! wrapping subtraction (`epochAfter`), so wraparound cannot make an applied Stop look pending.
const std = @import("std");

/// Maximum accepted-but-unhandled admissions. A full set is explicit backpressure (`markPending` returns false).
pub const pending_cap = 128;

pub const Owner = struct { task_id: u64 = 0, desk_req: u64 = 0 };

pub const StopTicket = struct { epoch: u32, gen: u32, watermark: u64 };

pub const TapTicket = struct { gen: u32, owner: Owner };

pub const Seq = struct {
    /// Next id `reserve` hands out. Id 0 is never issued.
    next_id: u64 = 1,
    /// Requests with id < watermark were reserved before a Stop and must not start.
    watermark: u64 = 0,
    stop_epoch: u32 = 0,
    owner: Owner = .{},
    pending: [pending_cap]u64 = @splat(0),
    pending_len: u32 = 0,

    /// Admission linearization point. Returns 0 only when the id space is exhausted (never reused).
    pub fn reserve(s: *Seq) u64 {
        if (s.next_id == std.math.maxInt(u64)) return 0;
        const id = s.next_id;
        s.next_id += 1;
        return id;
    }

    /// Stop linearization point. `upto` limits coverage to ids below it (a text Stop covers the requests reserved
    /// before it, not those queued behind it); null covers every id reserved so far.
    /// An active owner outside that coverage keeps its generation; covered owners and unbounded Stops are cancelled.
    /// Precondition: `owner.task_id`, when non-zero, was issued by `reserve` so it shares `upto`'s order.
    pub fn stop(s: *Seq, g: anytype, upto: ?u64) StopTicket {
        const wm = upto orelse s.next_id;
        // A bounded Stop does not cancel a task it does not cover (one admitted behind the Stop that started first):
        // bumping the generation would stop that task through its stale generation.
        const owner_outside = upto != null and s.owner.task_id != 0 and s.owner.task_id >= wm;
        const gen = if (owner_outside) g.read() else g.bump();
        s.watermark = @max(s.watermark, wm);
        s.stop_epoch +%= 1;
        return .{ .epoch = s.stop_epoch, .gen = gen, .watermark = s.watermark };
    }

    /// Owner-bound Stop (a paused task's Escape): acts only while `task_id` still owns the generation.
    pub fn stopIfOwner(s: *Seq, g: anytype, task_id: u64) ?StopTicket {
        if (task_id == 0 or s.owner.task_id != task_id) return null;
        return s.stop(g, null);
    }

    pub fn covers(s: *const Seq, id: u64) bool {
        return id != 0 and id < s.watermark;
    }

    /// Activation linearization point: null when a Stop covers `id` (the request must settle as stopped);
    /// otherwise publishes the owner and returns the generation the work runs under.
    pub fn activate(s: *Seq, g: anytype, id: u64, owner: Owner) ?u32 {
        if (s.covers(id)) return null;
        s.owner = owner;
        return g.read();
    }

    /// Re-publishes the owner of a desk step that belongs to a running task, or of standalone work; same step.
    pub fn publish(s: *Seq, g: anytype, owner: Owner) u32 {
        s.owner = owner;
        return g.read();
    }

    /// Publishes `owner` only if the engine generation still equals `expected_gen` (no stale owner overwrite).
    pub fn publishIfGen(s: *Seq, g: anytype, expected_gen: u32, owner: Owner) ?u32 {
        const cur = g.read();
        if (cur != expected_gen) return null;
        s.owner = owner;
        return cur;
    }

    /// Terminal commit: work that no longer runs stops owning the generation (a later owner-bound Stop is a no-op).
    pub fn release(s: *Seq, task_id: u64) void {
        if (task_id != 0 and s.owner.task_id == task_id) s.owner = .{};
    }

    /// Releases a standalone desk-step owner (task_id == 0) matching `desk_req`, leaving task owners untouched.
    pub fn releaseDesk(s: *Seq, desk_req: u64) void {
        if (desk_req != 0 and s.owner.task_id == 0 and s.owner.desk_req == desk_req) s.owner = .{};
    }

    /// Takeover/emergency linearization point.
    pub fn tapCancel(s: *Seq, g: anytype) TapTicket {
        return .{ .gen = g.bump(), .owner = s.owner };
    }

    /// True when Stop epoch `e` is newer than `seen` (wrap-safe).
    pub fn epochAfter(e: u32, seen: u32) bool {
        const d: i32 = @bitCast(e -% seen);
        return d > 0;
    }

    /// Registers an accepted admission before it is queued. Idempotent; false when the set is full (backpressure).
    pub fn markPending(s: *Seq, id: u64) bool {
        if (id == 0) return false;
        if (s.isPending(id)) return true;
        if (s.pending_len == pending_cap) return false;
        s.pending[s.pending_len] = id;
        s.pending_len += 1;
        return true;
    }

    /// Clears exactly `id`; unrelated ids are untouched whatever their order. Idempotent.
    pub fn clearPending(s: *Seq, id: u64) void {
        var i: u32 = 0;
        while (i < s.pending_len) : (i += 1) {
            if (s.pending[i] == id) {
                s.pending_len -= 1;
                s.pending[i] = s.pending[s.pending_len];
                s.pending[s.pending_len] = 0;
                return;
            }
        }
    }

    pub fn isPending(s: *const Seq, id: u64) bool {
        if (id == 0) return false;
        for (s.pending[0..s.pending_len]) |p| if (p == id) return true;
        return false;
    }
};

// ======================================================================================================== tests

/// Test generation context: a plain counter standing in for the engine's atomic.
const TestGen = struct {
    gen: u32 = 0,
    pub fn bump(g: *TestGen) u32 {
        g.gen +%= 1;
        return g.gen;
    }
    pub fn read(g: *TestGen) u32 {
        return g.gen;
    }
};

/// Independent sequential reference: a history list scanned from scratch, with none of the sequencer's scalar state.
const Ref = struct {
    const Entry = union(enum) { reserved: u64, cover: u64, bump };
    hist: [64]Entry = undefined,
    n: usize = 0,
    fn add(r: *Ref, e: Entry) void {
        r.hist[r.n] = e;
        r.n += 1;
    }
    fn covered(r: *const Ref, id: u64) bool {
        for (r.hist[0..r.n]) |e| switch (e) {
            .cover => |u| if (id < u) return true,
            else => {},
        };
        return false;
    }
    fn gens(r: *const Ref) u32 {
        var c: u32 = 0;
        for (r.hist[0..r.n]) |e| switch (e) {
            .bump => c += 1,
            else => {},
        };
        return c;
    }
};

const Op = enum { reserve, stop_api, stop_text, activate_first, activate_last, tap, stop_owned };
const all_ops = std.enums.values(Op);

/// Explores every operation sequence up to `depth` and checks the sequencer against the reference at each step.
fn explore(depth: usize, prefix: *[8]Op, level: usize) !void {
    if (level == depth) return replay(prefix[0..level]);
    for (all_ops) |op| {
        prefix[level] = op;
        try explore(depth, prefix, level + 1);
    }
}

fn replay(ops: []const Op) !void {
    var s: Seq = .{};
    var g: TestGen = .{};
    var r: Ref = .{};
    var ids: [8]u64 = undefined;
    var n_ids: usize = 0;
    var act_gen: [8]?u32 = @splat(null); // generation each id captured at activation
    var last_owner: u64 = 0;
    for (ops) |op| switch (op) {
        .reserve => {
            const id = s.reserve();
            ids[n_ids] = id;
            n_ids += 1;
            r.add(.{ .reserved = id });
        },
        .stop_api => {
            const t = s.stop(&g, null);
            r.add(.{ .cover = s.next_id });
            r.add(.bump);
            try std.testing.expectEqual(r.gens(), t.gen);
        },
        .stop_text => {
            // A text Stop is itself a reserved request; it covers only what was reserved before it.
            const id = s.reserve();
            ids[n_ids] = id;
            n_ids += 1;
            const outside = last_owner != 0 and last_owner >= id; // reference rule, from the history alone
            _ = s.stop(&g, id);
            r.add(.{ .reserved = id });
            r.add(.{ .cover = id });
            if (!outside) r.add(.bump);
        },
        .activate_first, .activate_last => {
            if (n_ids == 0) continue;
            const k = if (op == .activate_first) 0 else n_ids - 1;
            const got = s.activate(&g, ids[k], .{ .task_id = ids[k] });
            try std.testing.expectEqual(!r.covered(ids[k]), got != null);
            if (got) |gen| {
                try std.testing.expectEqual(r.gens(), gen);
                act_gen[k] = gen;
                last_owner = ids[k];
            }
        },
        .tap => {
            const t = s.tapCancel(&g);
            r.add(.bump);
            try std.testing.expectEqual(r.gens(), t.gen);
        },
        .stop_owned => {
            if (n_ids == 0) continue;
            const before = g.gen;
            const t = s.stopIfOwner(&g, ids[n_ids - 1]);
            if (t != null) {
                r.add(.{ .cover = s.next_id });
                r.add(.bump);
            } else try std.testing.expectEqual(before, g.gen);
        },
    };
    // Safety: any task activated before a later Stop that covers it sees a newer generation than it captured.
    for (0..n_ids) |k| if (act_gen[k]) |ag| {
        if (r.covered(ids[k])) try std.testing.expect(g.gen != ag);
    };
}

test "sequencer matches the sequential reference for every operation sequence up to depth 6" {
    var prefix: [8]Op = undefined;
    var d: usize = 0;
    while (d <= 6) : (d += 1) try explore(d, &prefix, 0);
}

test "check and read are one step: a Stop after activation cancels the task, a Stop before it covers the request" {
    var s: Seq = .{};
    var g: TestGen = .{};
    const a = s.reserve();
    const b = s.reserve();
    const cap_a = s.activate(&g, a, .{ .task_id = a }).?;
    _ = s.stop(&g, null);
    try std.testing.expect(g.read() != cap_a); // A was running: the Stop cancels it
    try std.testing.expect(s.activate(&g, b, .{ .task_id = b }) == null); // B was admitted before the Stop
    const c = s.reserve();
    try std.testing.expect(s.activate(&g, c, .{ .task_id = c }) != null); // admitted after: unaffected
}

test "text Stop covers only earlier requests, not those queued behind it" {
    var s: Seq = .{};
    var g: TestGen = .{};
    const early = s.reserve();
    const stop_id = s.reserve();
    const late = s.reserve();
    _ = s.stop(&g, stop_id);
    try std.testing.expect(s.covers(early));
    try std.testing.expect(!s.covers(stop_id));
    try std.testing.expect(!s.covers(late));
}

test "stale takeover names the work that owned the generation it bumped" {
    var s: Seq = .{};
    var g: TestGen = .{};
    _ = s.activate(&g, 0, .{ .task_id = 7 });
    const t1 = s.tapCancel(&g);
    try std.testing.expectEqual(@as(u64, 7), t1.owner.task_id);
    _ = s.activate(&g, 0, .{ .task_id = 9 });
    // A paused-Escape captured task 7 earlier; it must not stop task 9.
    try std.testing.expect(s.stopIfOwner(&g, 7) == null);
    try std.testing.expect(s.stopIfOwner(&g, 9) != null);
}

test "pending admissions are exact, order-independent, bounded and idempotent" {
    var s: Seq = .{};
    try std.testing.expect(s.markPending(1));
    try std.testing.expect(s.markPending(2));
    s.clearPending(2); // 2 finishes first
    try std.testing.expect(s.isPending(1));
    try std.testing.expect(!s.isPending(2));
    s.clearPending(2);
    s.clearPending(1);
    try std.testing.expectEqual(@as(u32, 0), s.pending_len);
    var i: u64 = 1;
    while (i <= pending_cap) : (i += 1) try std.testing.expect(s.markPending(i));
    try std.testing.expect(!s.markPending(pending_cap + 1)); // backpressure, not eviction
    try std.testing.expect(s.isPending(1));
}

test "id space never wraps and the stop epoch survives wraparound" {
    var s: Seq = .{ .next_id = std.math.maxInt(u64) - 1 };
    try std.testing.expect(s.reserve() != 0);
    try std.testing.expectEqual(@as(u64, 0), s.reserve()); // exhausted: rejected, never reused
    try std.testing.expect(Seq.epochAfter(1, std.math.maxInt(u32)));
    try std.testing.expect(!Seq.epochAfter(std.math.maxInt(u32), 1));
    var g: TestGen = .{ .gen = std.math.maxInt(u32) };
    var s2: Seq = .{ .stop_epoch = std.math.maxInt(u32) };
    const t = s2.stop(&g, null);
    try std.testing.expectEqual(@as(u32, 0), t.gen); // generation zero is a real generation
    try std.testing.expectEqual(@as(u32, 0), t.epoch);
}

test "a bounded Stop keeps the generation of an active owner it does not cover" {
    var s: Seq = .{};
    var g: TestGen = .{};
    const stop_id = s.reserve();
    const behind = s.reserve();
    const cap_gen = s.activate(&g, behind, .{ .task_id = behind }).?; // started before the Stop was handled
    _ = s.stop(&g, stop_id);
    try std.testing.expectEqual(cap_gen, g.read()); // not cancelled through a stale generation
    const covered_owner = s.reserve();
    _ = covered_owner;
    var s2: Seq = .{};
    var g2: TestGen = .{};
    const early = s2.reserve();
    const sid = s2.reserve();
    const gen2 = s2.activate(&g2, early, .{ .task_id = early }).?;
    _ = s2.stop(&g2, sid);
    try std.testing.expect(g2.read() != gen2); // a covered owner is still cancelled at once
}
