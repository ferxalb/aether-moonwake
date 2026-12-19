//! Level history behind the listening waveform. Input is the microphone's real RMS level, quantized to a few steps,
//! so a steady level changes nothing and costs no redraw. Pure: the AppKit bars read `levels`.
const std = @import("std");

pub const bars = 9;
/// Quantization steps of one bar, 0 (silent) through `steps`.
pub const steps: u32 = 8;
/// RMS (16-bit sample units) that fills the scale.
pub const full_scale: u32 = 4500;

pub const Wave = struct {
    levels: [bars]u8 = @splat(0),

    /// Appends the newest sample, dropping the oldest. Returns true when any bar changed.
    pub fn push(w: *Wave, rms: u32) bool {
        const lvl: u8 = @intCast(@min(rms, full_scale) * steps / full_scale);
        var next: [bars]u8 = undefined;
        @memcpy(next[0 .. bars - 1], w.levels[1..bars]);
        next[bars - 1] = lvl;
        if (std.mem.eql(u8, &next, &w.levels)) return false;
        w.levels = next;
        return true;
    }

    pub fn reset(w: *Wave) bool {
        const zero: [bars]u8 = @splat(0);
        if (std.mem.eql(u8, &w.levels, &zero)) return false;
        w.levels = zero;
        return true;
    }

    /// Bar height in points for a level: a resting dot at silence up to `max_h` at full scale.
    pub fn height(level: u8, min_h: f64, max_h: f64) f64 {
        return min_h + (max_h - min_h) * @as(f64, @floatFromInt(level)) / @as(f64, steps);
    }
};

test "wave: steady silence causes no change; speech scrolls in from the right" {
    var w: Wave = .{};
    try std.testing.expect(!w.push(0));
    try std.testing.expect(w.push(4500));
    try std.testing.expectEqual(@as(u8, steps), w.levels[bars - 1]);
    try std.testing.expect(w.push(0));
    try std.testing.expectEqual(@as(u8, steps), w.levels[bars - 2]);
    try std.testing.expect(w.push(100_000)); // clamped to full scale
    try std.testing.expectEqual(@as(u8, steps), w.levels[bars - 1]);
}

test "wave: a constant level settles and then stops reporting changes" {
    var w: Wave = .{};
    var changes: u32 = 0;
    for (0..40) |_| {
        if (w.push(2250)) changes += 1;
    }
    try std.testing.expectEqual(@as(u32, bars), changes);
    try std.testing.expect(w.reset());
    try std.testing.expect(!w.reset());
}

test "wave: heights stay within the bounds" {
    try std.testing.expectEqual(@as(f64, 4), Wave.height(0, 4, 18));
    try std.testing.expectEqual(@as(f64, 18), Wave.height(steps, 4, 18));
}
