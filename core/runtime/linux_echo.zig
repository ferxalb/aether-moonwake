//! Echo filter for the agent's own synthetic X11 input.
//!
//! X11 cannot tag XTest events, so the takeover monitor, which samples the pointer and keymap, would see the
//! agent's own foreground moves, clicks and keys as human activity and pause the task. Each synthetic post records
//! where it put the pointer and when; the monitor then ignores only changes that land on that point within a short
//! window. A human moving elsewhere, or acting after the window, is still detected.
const std = @import("std");

/// How long after a synthetic post its effects may still be observed (monitor period 15 ms plus X server
/// latency; estimate).
pub const window_ns: u64 = 300 * std.time.ns_per_ms;
/// Pointer distance (Manhattan, pixels) still attributed to the synthetic target (rounding of scaled points).
pub const tolerance_px: u32 = 2;

pub const Echo = struct {
    /// x in the high 32 bits, y in the low 32 bits (two's complement), so position updates are one atomic store.
    pointer_pos: std.atomic.Value(u64) = .init(0),
    pointer_ns: std.atomic.Value(u64) = .init(0),
    key_ns: std.atomic.Value(u64) = .init(0),

    /// Call before posting a synthetic pointer event that leaves the pointer at (x, y).
    pub fn notePointer(e: *Echo, x: i32, y: i32, now_ns: u64) void {
        e.pointer_pos.store(pack(x, y), .release);
        e.pointer_ns.store(now_ns, .release);
    }

    /// Call before posting each synthetic key event.
    pub fn noteKey(e: *Echo, now_ns: u64) void {
        e.key_ns.store(now_ns, .release);
    }

    pub fn isPointerEcho(e: *const Echo, x: i32, y: i32, now_ns: u64) bool {
        const t = e.pointer_ns.load(.acquire);
        if (t == 0 or now_ns -| t > window_ns) return false;
        const p = unpack(e.pointer_pos.load(.acquire));
        const d = @abs(@as(i64, x) - p[0]) + @abs(@as(i64, y) - p[1]);
        return d <= tolerance_px;
    }

    pub fn isKeyEcho(e: *const Echo, now_ns: u64) bool {
        const t = e.key_ns.load(.acquire);
        return t != 0 and now_ns -| t <= window_ns;
    }
};

fn pack(x: i32, y: i32) u64 {
    return (@as(u64, @as(u32, @bitCast(x))) << 32) | @as(u32, @bitCast(y));
}

fn unpack(v: u64) [2]i64 {
    return .{ @as(i32, @bitCast(@as(u32, @truncate(v >> 32)))), @as(i32, @bitCast(@as(u32, @truncate(v)))) };
}

/// Shared by the input poster and the takeover monitor of this process.
pub var global: Echo = .{};

const testing = std.testing;
const ms = std.time.ns_per_ms;

test "own pointer posts are ignored briefly; human input elsewhere or later is not" {
    var e: Echo = .{};
    try testing.expect(!e.isPointerEcho(0, 0, 1));
    e.notePointer(511, 396, 1000 * ms);
    try testing.expect(e.isPointerEcho(511, 396, 1015 * ms));
    try testing.expect(e.isPointerEcho(512, 397, 1100 * ms));
    try testing.expect(!e.isPointerEcho(530, 396, 1015 * ms)); // human moved away
    try testing.expect(!e.isPointerEcho(511, 396, 1000 * ms + window_ns + 1)); // too late
    e.notePointer(-20, -7, 2000 * ms); // multi-monitor negative coordinates survive packing
    try testing.expect(e.isPointerEcho(-20, -7, 2001 * ms));
    try testing.expect(!e.isPointerEcho(20, 7, 2001 * ms));
}

test "own key posts are ignored briefly" {
    var e: Echo = .{};
    try testing.expect(!e.isKeyEcho(5 * ms));
    e.noteKey(10 * ms);
    try testing.expect(e.isKeyEcho(200 * ms));
    try testing.expect(!e.isKeyEcho(10 * ms + window_ns + 1));
}
