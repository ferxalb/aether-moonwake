//! The lunar identity of the idle bar: the SF Symbol of the Moon's current phase. Pure arithmetic on a Unix time
//! given by the caller (no clock here), so it is tested identically on every platform. The phase is the mean
//! synodic cycle from a known new Moon: accurate to about a day, which is all a glyph needs. Symbols show the
//! northern-hemisphere orientation.
const std = @import("std");

const synodic_days: f64 = 29.530588853;
/// A new Moon: 2000-01-06 18:14 UTC.
const epoch_unix_s: f64 = 947182440;
const day_s: f64 = 86400;

pub const Phase = enum(u3) { new, waxing_crescent, first_quarter, waxing_gibbous, full, waning_gibbous, last_quarter, waning_crescent };

pub fn phaseAt(unix_s: i64) Phase {
    const days = (@as(f64, @floatFromInt(unix_s)) - epoch_unix_s) / day_s;
    var age = @mod(days, synodic_days);
    if (age < 0) age += synodic_days;
    const eighth = @as(usize, @intFromFloat(@round(age / synodic_days * 8.0))) % 8;
    return @fromBackingInt(@intCast(eighth));
}

pub fn symbol(p: Phase) [*:0]const u8 {
    return switch (p) {
        .new => "moonphase.new.moon",
        .waxing_crescent => "moonphase.waxing.crescent",
        .first_quarter => "moonphase.first.quarter",
        .waxing_gibbous => "moonphase.waxing.gibbous",
        .full => "moonphase.full.moon",
        .waning_gibbous => "moonphase.waning.gibbous",
        .last_quarter => "moonphase.last.quarter",
        .waning_crescent => "moonphase.waning.crescent",
    };
}

test "moon: known phases" {
    // 2000-01-06 18:14 UTC is a new Moon; a full Moon followed on 2000-01-21 (04:40 UTC).
    try std.testing.expectEqual(Phase.new, phaseAt(947182440));
    try std.testing.expectEqual(Phase.full, phaseAt(948429600));
    // The first quarter of January 2000 was on the 14th (22:34 UTC); the last quarter on the 28th (07:57 UTC).
    try std.testing.expectEqual(Phase.first_quarter, phaseAt(947889240));
    try std.testing.expectEqual(Phase.last_quarter, phaseAt(949046220));
}

test "moon: every time maps to a phase, including before the epoch" {
    var t: i64 = -1_000_000_000;
    while (t < 4_000_000_000) : (t += 86_400 * 7 + 3333) {
        const p = phaseAt(t);
        try std.testing.expect(std.mem.span(symbol(p)).len > 0);
    }
}
