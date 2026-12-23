//! Latest agent cursor state, handed from the decision thread to the main-thread overlay (mac_cursor_overlay.zig).
//! One slot, newest wins: a slow consumer can never queue work. No AppKit here, so headless builds carry no UI.
const std = @import("std");
const abi = @import("moonwake").abi;
const cf = @import("cf.zig");
const sync = @import("sync.zig");

pub const Sample = struct {
    state: abi.CursorState = .{},
    /// Current and destination position in global top-left points.
    at: cf.CGPoint = .{ .x = 0, .y = 0 },
    to: cf.CGPoint = .{ .x = 0, .y = 0 },
    /// Height of the primary display in points (converts to AppKit's bottom-left origin).
    primary_h: f64 = 0,
};

/// Wakes the consumer. Called under the feed lock, so it must only schedule work and never read the feed.
pub const Notify = *const fn () void;

pub const Feed = struct {
    mu: sync.Mutex = .{},
    sample: Sample = .{},
    notify: ?Notify = null,
    /// A wake-up is outstanding; further publishes only replace the sample.
    pending: bool = false,

    pub fn publish(f: *Feed, s: Sample) void {
        f.mu.lock();
        defer f.mu.unlock();
        f.sample = s;
        const wake = f.notify orelse return;
        if (f.pending) return;
        f.pending = true;
        wake();
    }

    pub fn take(f: *Feed) Sample {
        f.mu.lock();
        defer f.mu.unlock();
        f.pending = false;
        return f.sample;
    }

    /// Installs or removes (null) the consumer. After it returns the previous callback is never called again.
    pub fn listen(f: *Feed, notify: ?Notify) void {
        f.mu.lock();
        defer f.mu.unlock();
        f.notify = notify;
        f.pending = false;
    }
};

var test_wakes: u32 = 0;
fn testWake() void {
    test_wakes += 1;
}

test "the feed keeps only the newest sample and wakes the consumer once" {
    var f: Feed = .{};
    f.publish(.{ .primary_h = 1 }); // nobody listening: stored, no wake
    test_wakes = 0;
    f.listen(testWake);
    f.publish(.{ .primary_h = 2 });
    f.publish(.{ .primary_h = 3 });
    try std.testing.expectEqual(@as(u32, 1), test_wakes);
    try std.testing.expectEqual(@as(f64, 3), f.take().primary_h);
    f.publish(.{ .primary_h = 4 });
    try std.testing.expectEqual(@as(u32, 2), test_wakes);
    f.listen(null);
    f.publish(.{ .primary_h = 5 });
    try std.testing.expectEqual(@as(u32, 2), test_wakes);
}
