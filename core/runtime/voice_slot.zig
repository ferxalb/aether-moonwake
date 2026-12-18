//! Ownership slot for an object shared with real-time producers (the embedder's audio thread pushing PCM).
//!
//! Producers never lock, allocate or log: `enter` is one fetchAdd plus one load, `leave` one fetchSub. The owner
//! side (`install`, `take`) is serialized by a mutex that real-time producers never touch. `take` unpublishes the
//! object and then waits until every producer that could have seen it has left, so the caller may free it at once.
//! All operations on `users` and `ptr` are sequentially consistent: a producer that loaded a non-null pointer
//! incremented `users` before the owner's swap, so the owner's later reads of `users` see that increment.
const std = @import("std");
const sync = @import("sync.zig");

pub fn Slot(comptime T: type) type {
    return struct {
        const Self = @This();

        ptr: std.atomic.Value(?*T) = .init(null),
        users: std.atomic.Value(u32) = .init(0),
        owner_mu: sync.Mutex = .{},

        /// Real-time safe. Returns the published object, or null; always pair with `leave`.
        pub fn enter(s: *Self) ?*T {
            _ = s.users.fetchAdd(1, .seq_cst);
            return s.ptr.load(.seq_cst);
        }

        pub fn leave(s: *Self) void {
            _ = s.users.fetchSub(1, .seq_cst);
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

        /// Owner lock held. Unpublishes the object and returns it once no producer can still be using it.
        /// Producers hold the slot only for one bounded copy, so the wait is bounded by that copy.
        pub fn take(s: *Self) ?*T {
            const obj = s.ptr.swap(null, .seq_cst) orelse return null;
            var spins: u32 = 0;
            while (s.users.load(.seq_cst) != 0) : (spins += 1) {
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
    const seen = s.enter().?;
    try std.testing.expectEqual(@as(u32, 7), seen.v);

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
    // The owner must have unpublished the pointer before it can finish; wait for that, then prove it is still
    // blocked on us (the producer has not left), so the object cannot have been reclaimed.
    while (s.ptr.load(.seq_cst) != null) std.atomic.spinLoopHint();
    try std.testing.expect(!taken.load(.acquire));
    try std.testing.expectEqual(@as(u32, 7), seen.v); // still valid storage
    s.leave();
    th.join();
    try std.testing.expect(taken.load(.acquire));

    try std.testing.expect(s.enter() == null);
    s.leave();
    try std.testing.expectEqual(@as(u32, 0), s.users.load(.seq_cst));
}

test "slot: concurrent producers and repeated install/take never observe a reclaimed object" {
    const Obj = struct { alive: std.atomic.Value(u32) = .init(1), hits: std.atomic.Value(u32) = .init(0) };
    const S = Slot(Obj);
    var s: S = .{};
    var stop: std.atomic.Value(bool) = .init(false);
    var bad: std.atomic.Value(u32) = .init(0);
    const Producer = struct {
        fn run(slot: *S, st: *std.atomic.Value(bool), b: *std.atomic.Value(u32)) void {
            while (!st.load(.acquire)) {
                if (slot.enter()) |o| {
                    if (o.alive.load(.acquire) != 1) _ = b.fetchAdd(1, .monotonic);
                    _ = o.hits.fetchAdd(1, .monotonic);
                }
                slot.leave();
            }
        }
    };
    var ths: [3]std.Thread = undefined;
    for (&ths) |*t| t.* = try std.Thread.spawn(.{}, Producer.run, .{ &s, &stop, &bad });
    var objs: [2]Obj = .{ .{}, .{} };
    var round: usize = 0;
    while (round < 2000) : (round += 1) {
        const o = &objs[round % 2];
        o.alive.store(1, .release);
        s.lockOwner();
        s.install(o);
        const t = s.take().?;
        s.unlockOwner();
        // "Reclaim": any producer still reading it would now see alive == 0.
        t.alive.store(0, .release);
    }
    stop.store(true, .release);
    for (ths) |t| t.join();
    try std.testing.expectEqual(@as(u32, 0), bad.load(.acquire));
}
