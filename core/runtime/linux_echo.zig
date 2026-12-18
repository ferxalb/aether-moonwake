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

pub const Echo = struct {
    mu: sync.Mutex = .{},
    pointer_x: i32 = 0,
    pointer_y: i32 = 0,
    pointer_ns: u64 = 0,
    pointer_is_click: bool = false,
    key_ns: std.atomic.Value(u64) = .init(0),

    fn storePointer(e: *Echo, x: i32, y: i32, now_ns: u64, is_click: bool) void {
        e.mu.lock();
        defer e.mu.unlock();
        e.pointer_x = x;
        e.pointer_y = y;
        e.pointer_ns = now_ns;
        e.pointer_is_click = is_click;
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
        const px = e.pointer_x;
        const py = e.pointer_y;
        const t = e.pointer_ns;
        const was_click = e.pointer_is_click;
        e.mu.unlock();
        if (t == 0 or now_ns -| t > window_ns) return false;
        if (is_click and !was_click) return false;
        const d = @abs(@as(i64, x) - px) + @abs(@as(i64, y) - py);
        return d <= tolerance_px;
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

test "own key posts are ignored briefly" {
    var e: Echo = .{};
    try testing.expect(!e.isKeyEcho(5 * ms));
    e.noteKey(10 * ms);
    try testing.expect(e.isKeyEcho(200 * ms));
    try testing.expect(!e.isKeyEcho(10 * ms + window_ns + 1));
}
