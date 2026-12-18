//! Ownership slot for an object shared with real-time producers (the embedder's audio thread pushing PCM).
//!
//! Producers never lock, allocate, log or wait: `enter` is two loads, one fetchAdd and one pointer load (plus one
//! fetchSub when it loses a race with `take`), `leave` one fetchSub. The owner side (`install`, `take`) is
//! serialized by a mutex that real-time producers never touch.
//!
//! Admission is split into two phases. A producer counts itself in `users[phase]` and then re-reads `phase`; only
//! if the phase did not change may it load the pointer. `take` unpublishes the pointer, flips the phase (closing
//! admission to the old phase) and then waits for the old phase's count to drain. A producer that read the old
//! phase before the flip fails its re-check, so it can add at most one transient count; producers arriving after
//! the flip count in the new phase. The drain therefore completes after at most one bounded step per producer
//! thread, even under continuous pushes.
//!
//! Safety (all operations sequentially consistent): a producer that passed its re-check while the phase was `p`
//! incremented `users[p]` before any later flip of `p`. The next `take` flips `p` and waits for `users[p]`, so it
//! cannot return while that producer still holds the object; later takes are serialized behind it.
const std = @import("std");
const sync = @import("sync.zig");

pub fn Slot(comptime T: type) type {
    return struct {
        const Self = @This();

        /// Proof of admission: pass it back to `leave`.
        pub const Guard = struct {
            obj: ?*T,
            phase: u1,
        };

        ptr: std.atomic.Value(?*T) = .init(null),
        phase: std.atomic.Value(u32) = .init(0),
        users: [2]std.atomic.Value(u32) = .{ .init(0), .init(0) },
        owner_mu: sync.Mutex = .{},

        /// Real-time safe and wait-free. `guard.obj` is the published object, or null when none is published or
        /// the slot is being retired; always pair with `leave(guard)`.
        pub fn enter(s: *Self) Guard {
            const p: u1 = @intCast(s.phase.load(.seq_cst) & 1);
            _ = s.users[p].fetchAdd(1, .seq_cst);
            if (@as(u1, @intCast(s.phase.load(.seq_cst) & 1)) != p) return .{ .obj = null, .phase = p };
            return .{ .obj = s.ptr.load(.seq_cst), .phase = p };
        }

        pub fn leave(s: *Self, g: Guard) void {
            _ = s.users[g.phase].fetchSub(1, .seq_cst);
        }

        pub fn lockOwner(s: *Self) void {
            s.owner_mu.lock();
        }

        pub fn unlockOwner(s: *Self) void {
            s.owner_mu.unlock();
        }

        /// Owner lock held. The currently published object (owner-side read; producers use `enter`).
        pub fn current(s: *Self) ?*T {
            return s.ptr.load(.seq_cst);
        }

        /// Owner lock held. Publishes `obj` (the slot must be empty).
        pub fn install(s: *Self, obj: *T) void {
            std.debug.assert(s.ptr.load(.seq_cst) == null);
            s.ptr.store(obj, .seq_cst);
        }

        /// Owner lock held. Unpublishes the object and returns it once no producer can still be using it. Admission
        /// to the drained phase is closed first, so producers keep running but cannot extend the wait.
        pub fn take(s: *Self) ?*T {
            const obj = s.ptr.swap(null, .seq_cst) orelse return null;
            const old: u1 = @intCast(s.phase.fetchAdd(1, .seq_cst) & 1);
            var spins: u32 = 0;
            while (s.users[old].load(.seq_cst) != 0) : (spins += 1) {
                if (spins < 64) std.atomic.spinLoopHint() else sync.sleepNs(50 * std.time.ns_per_us);
            }
            return obj;
        }
    };
}

test "slot: take waits for an in-flight producer and later producers see null" {
    const Obj = struct { v: u32 };
    const S = Slot(Obj);
    var obj: Obj = .{ .v = 7 };
    var s: S = .{};
    s.lockOwner();
    s.install(&obj);
    s.unlockOwner();

    // Controlled interleaving: a producer is inside the slot while the owner takes the object.
    const g = s.enter();
    try std.testing.expectEqual(@as(u32, 7), g.obj.?.v);

    const Owner = struct {
        fn run(slot: *S, taken: *std.atomic.Value(bool)) void {
            slot.lockOwner();
            defer slot.unlockOwner();
            _ = slot.take();
            taken.store(true, .release);
        }
    };
    var taken: std.atomic.Value(bool) = .init(false);
    const th = try std.Thread.spawn(.{}, Owner.run, .{ &s, &taken });
    // The owner must have closed admission before it can finish; wait for that, then prove it is still blocked on
    // us (the producer has not left), so the object cannot have been reclaimed.
    while (s.phase.load(.seq_cst) == 0) std.atomic.spinLoopHint();
    try std.testing.expect(!taken.load(.acquire));
    try std.testing.expectEqual(@as(u32, 7), g.obj.?.v); // still valid storage
    s.leave(g);
    th.join();
    try std.testing.expect(taken.load(.acquire));

    const g2 = s.enter();
    try std.testing.expect(g2.obj == null);
    s.leave(g2);
    try std.testing.expectEqual(@as(u32, 0), s.users[0].load(.seq_cst) + s.users[1].load(.seq_cst));
}

test "slot: a producer that read the old phase before the flip cannot extend the drain or see the object" {
    const Obj = struct { v: u32 };
    const S = Slot(Obj);
    var obj: Obj = .{ .v = 1 };
    var s: S = .{};
    s.install(&obj);
    // Holder A admitted in phase 0 keeps the drain open.
    const a = s.enter();
    try std.testing.expect(a.obj != null);
    // Simulate producer B having read phase 0 just before the owner's flip: emulate its steps around the flip.
    _ = s.ptr.swap(null, .seq_cst);
    _ = s.phase.fetchAdd(1, .seq_cst); // the owner's flip (take's first two steps)
    _ = s.users[0].fetchAdd(1, .seq_cst); // B's increment with its stale phase
    // B's re-check fails, so it backs out without loading the pointer.
    try std.testing.expect(@as(u1, @intCast(s.phase.load(.seq_cst) & 1)) != 0);
    s.leave(.{ .obj = null, .phase = 0 });
    // New producers count in phase 1 and do not hold the drain.
    const c = s.enter();
    try std.testing.expectEqual(@as(u1, 1), c.phase);
    try std.testing.expect(c.obj == null);
    try std.testing.expectEqual(@as(u32, 1), s.users[0].load(.seq_cst)); // only A remains
    s.leave(a);
    try std.testing.expectEqual(@as(u32, 0), s.users[0].load(.seq_cst));
    s.leave(c);
}

const StressObj = struct { alive: std.atomic.Value(u32) = .init(1), hits: std.atomic.Value(u32) = .init(0) };
const StressSlot = Slot(StressObj);

const Producers = struct {
    ths: [4]std.Thread = undefined,
    started: usize = 0,
    stop: std.atomic.Value(bool) = .init(false),
    bad: std.atomic.Value(u32) = .init(0),

    fn run(slot: *StressSlot, p: *Producers) void {
        while (!p.stop.load(.acquire)) {
            const g = slot.enter();
            if (g.obj) |o| {
                if (o.alive.load(.acquire) != 1) _ = p.bad.fetchAdd(1, .monotonic);
                _ = o.hits.fetchAdd(1, .monotonic);
            }
            slot.leave(g);
        }
    }

    /// Joins only the producers that started, so a failed spawn never leaves one running on freed stack state.
    fn finish(p: *Producers) void {
        p.stop.store(true, .release);
        for (p.ths[0..p.started]) |t| t.join();
    }
};

test "slot: continuous producers never observe a reclaimed object and never starve take" {
    var s: StressSlot = .{};
    var p: Producers = .{};
    defer p.finish();
    for (&p.ths) |*t| {
        t.* = try std.Thread.spawn(.{}, Producers.run, .{ &s, &p });
        p.started += 1;
    }
    var objs: [2]StressObj = .{ .{}, .{} };
    var round: usize = 0;
    // Producers never pause between pushes; every take must still complete (liveness) and no producer may touch
    // an object after its take returned (safety).
    while (round < 4000) : (round += 1) {
        const o = &objs[round % 2];
        o.alive.store(1, .release);
        s.lockOwner();
        s.install(o);
        const t = s.take().?;
        s.unlockOwner();
        t.alive.store(0, .release); // "reclaim": a producer still reading it would now see alive == 0
    }
    p.finish();
    p.started = 0;
    try std.testing.expectEqual(@as(u32, 0), p.bad.load(.acquire));
}
