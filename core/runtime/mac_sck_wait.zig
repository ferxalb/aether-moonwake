//! Bookkeeping for asynchronous ScreenCaptureKit callbacks: a bounded pool of process-lifetime completion slots,
//! and the stream identity check for sample callbacks (`liveSample`).
//! If a caller times out it marks its slot `abandoned = true`; the slot stays occupied until the late
//! callback observes `abandoned` and resets it, so a late callback never mutates another call's result.
const std = @import("std");

pub const Id = ?*anyopaque;
pub const max_slots = 8;

pub const Result = enum { ok, failed, timeout, exhausted };

pub const Outcome = struct {
    failed: bool,
    content: Id,
};

pub const Slot = struct {
    in_use: bool = false,
    abandoned: bool = false,
    done: bool = false,
    failed: bool = false,
    content: Id = null,
};

pub const Pool = struct {
    slots: [max_slots]Slot = @splat(.{}),

    pub fn acquire(p: *Pool) ?usize {
        for (&p.slots, 0..) |*slot, i| {
            if (!slot.in_use) {
                slot.* = .{ .in_use = true };
                return i;
            }
        }
        return null;
    }

    /// Returns true if the caller still owns the result and should consume/release `content`.
    pub fn complete(p: *Pool, idx: usize, failed: bool, content: Id) bool {
        const slot = &p.slots[idx];
        if (slot.abandoned) {
            slot.* = .{};
            return false;
        }
        slot.failed = failed;
        slot.content = content;
        slot.done = true;
        return true;
    }

    pub fn finish(p: *Pool, idx: usize) Outcome {
        const slot = &p.slots[idx];
        if (!slot.done) {
            slot.abandoned = true;
            return .{ .failed = true, .content = null };
        }
        const res: Outcome = .{ .failed = slot.failed, .content = slot.content };
        slot.* = .{};
        return res;
    }
};

test "Pool isolates abandoned callbacks from subsequent callers and bounds capacity" {
    var pool: Pool = .{};
    const a = pool.acquire().?;
    const timed_out = pool.finish(a);
    try std.testing.expect(timed_out.failed and timed_out.content == null);
    const b = pool.acquire().?;
    try std.testing.expect(a != b);
    var marker: u8 = 0;
    try std.testing.expect(pool.complete(b, false, &marker));
    try std.testing.expect(!pool.complete(a, true, null));
    const b_res = pool.finish(b);
    try std.testing.expect(!b_res.failed and b_res.content == @as(Id, &marker));
    for (0..max_slots) |_| try std.testing.expect(pool.acquire() != null);
    try std.testing.expect(pool.acquire() == null);
}

/// A stream sample counts only if it comes from the stream that is running now. Stopping does not wait for the
/// stream to stop and every stream shares one sample queue, so a stopped stream can still deliver frames after a
/// restart; counting them would hand out a stale picture as a new frame.
pub fn liveSample(running: bool, current: Id, from: Id) bool {
    return running and from != null and from == current;
}

test "only samples from the running stream are accepted" {
    var a: u8 = 0;
    var b: u8 = 0;
    try std.testing.expect(liveSample(true, &a, &a));
    try std.testing.expect(!liveSample(true, &a, &b)); // an earlier stream still delivering after a restart
    try std.testing.expect(!liveSample(true, &a, null));
    try std.testing.expect(!liveSample(false, &a, &a)); // stopped: late frames are not counted
    try std.testing.expect(!liveSample(true, null, null));
}
