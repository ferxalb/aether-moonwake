//! Echo filter for the agent's own synthetic X11 input.
//!
//! X11 cannot tag XTest events, so the takeover monitor, which samples the pointer and keymap, would see the
//! agent's own foreground moves, clicks and keys as human activity and pause the task. Each synthetic post records
//! where it put the pointer and when; the monitor then ignores only changes that land on that point within a short
//! window. A human moving elsewhere, or acting after the window, is still detected.
const std = @import("std");
const sync = @import("sync.zig");

/// How long after a synthetic post its effects may still be observed (monitor period 15 ms plus X server
/// latency; estimate).
pub const window_ns: u64 = 300 * std.time.ns_per_ms;
/// Pointer distance (Manhattan, pixels) still attributed to the synthetic target (rounding of scaled points).
pub const tolerance_px: u32 = 2;

/// One synthetic pointer post: where it leaves the pointer, when, and whether a button was involved.
const Post = struct { x: i32 = 0, y: i32 = 0, ns: u64 = 0, is_click: bool = false };

pub const Echo = struct {
    mu: sync.Mutex = .{},
    /// The newest post and the one before it. A post is recorded just before the X server applies it, so a sample
    /// taken in between still shows the previous post's position (during a drag: with the button held).
    cur: Post = .{},
    prev: Post = .{},
    key_ns: std.atomic.Value(u64) = .init(0),

    fn storePointer(e: *Echo, x: i32, y: i32, now_ns: u64, is_click: bool) void {
        e.mu.lock();
        defer e.mu.unlock();
        e.prev = e.cur;
        e.cur = .{ .x = x, .y = y, .ns = now_ns, .is_click = is_click };
    }

    /// Call before posting a synthetic pointer move or scroll that leaves the pointer at (x, y).
    pub fn notePointer(e: *Echo, x: i32, y: i32, now_ns: u64) void {
        e.storePointer(x, y, now_ns, false);
    }

    /// Call before posting a synthetic pointer click at (x, y).
    pub fn noteClick(e: *Echo, x: i32, y: i32, now_ns: u64) void {
        e.storePointer(x, y, now_ns, true);
    }

    /// Call before posting each synthetic key event.
    pub fn noteKey(e: *Echo, now_ns: u64) void {
        e.key_ns.store(now_ns, .release);
    }

    pub fn isPointerEcho(e: *Echo, x: i32, y: i32, is_click: bool, now_ns: u64) bool {
        e.mu.lock();
        const posts = [2]Post{ e.cur, e.prev };
        e.mu.unlock();
        // Each post is judged on its own: a button change matches only a post that involved the button.
        for (posts) |p| {
            if (p.ns == 0 or now_ns -| p.ns > window_ns) continue;
            if (is_click and !p.is_click) continue;
            const d = @abs(@as(i64, x) - p.x) + @abs(@as(i64, y) - p.y);
            if (d <= tolerance_px) return true;
        }
        return false;
    }

    pub fn isKeyEcho(e: *const Echo, now_ns: u64) bool {
        const t = e.key_ns.load(.acquire);
        return t != 0 and now_ns -| t <= window_ns;
    }
};

/// Shared by the input poster and the takeover monitor of this process.
pub var global: Echo = .{};

const testing = std.testing;
const ms = std.time.ns_per_ms;

test "own pointer posts are ignored briefly; human input elsewhere, later, or clicking after move is not" {
    var e: Echo = .{};
    try testing.expect(!e.isPointerEcho(0, 0, false, 1));
    e.notePointer(511, 396, 1000 * ms);
    try testing.expect(e.isPointerEcho(511, 396, false, 1015 * ms));
    try testing.expect(e.isPointerEcho(512, 397, false, 1100 * ms));
    try testing.expect(!e.isPointerEcho(511, 396, true, 1015 * ms)); // human click after agent move is NOT echoed
    try testing.expect(!e.isPointerEcho(530, 396, false, 1015 * ms)); // human moved away
    try testing.expect(!e.isPointerEcho(511, 396, false, 1000 * ms + window_ns + 1)); // too late
    e.noteClick(-20, -7, 2000 * ms); // negative coordinates and click echo
    try testing.expect(e.isPointerEcho(-20, -7, true, 2001 * ms));
    try testing.expect(e.isPointerEcho(-20, -7, false, 2001 * ms));
    try testing.expect(!e.isPointerEcho(20, 7, true, 2001 * ms));
}

test "a drag sampled before its next move is still attributed; a human click after a move is not" {
    var e: Echo = .{};
    e.noteClick(100, 100, 1000 * ms); // the press at the drag start
    e.noteClick(110, 100, 1004 * ms); // recorded just before the next move is applied
    try testing.expect(e.isPointerEcho(100, 100, true, 1005 * ms)); // sampled at the previous point, button held
    try testing.expect(e.isPointerEcho(110, 100, true, 1006 * ms));
    e.notePointer(300, 300, 2000 * ms);
    e.notePointer(310, 300, 2004 * ms);
    try testing.expect(!e.isPointerEcho(300, 300, true, 2005 * ms)); // a human click after agent moves
    try testing.expect(e.isPointerEcho(300, 300, false, 2005 * ms));
}

test "own key posts are ignored briefly" {
    var e: Echo = .{};
    try testing.expect(!e.isKeyEcho(5 * ms));
    e.noteKey(10 * ms);
    try testing.expect(e.isKeyEcho(200 * ms));
    try testing.expect(!e.isKeyEcho(10 * ms + window_ns + 1));
}
