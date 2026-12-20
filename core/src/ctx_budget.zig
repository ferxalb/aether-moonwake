//! Context token accounting and admission arithmetic (sans-I/O, checked/saturating, no allocation).
//!
//! Token counts are tagged: `exact` (provider usage), `estimated` (conservative local bound, calibrated by usage)
//! or `unknown` (no bound; never yields a guarantee). Estimates are a hypothesis, not a tokenizer.
const std = @import("std");

pub const Accounting = enum(u8) { exact, estimated, unknown };

/// Capability hooks for providers that need more than server-chained state (none implemented here).
pub const Caps = struct {
    /// The provider reports exact input/output usage after each response.
    exact_usage: bool = true,
    /// Reasoning items must be replayed in self-contained requests; `replay_tokens` is reserved for them.
    reasoning_replay: bool = false,
    replay_tokens: u32 = 0,
    /// The provider can compact a conversation server-side (rotation may be skipped by a future provider).
    native_compaction: bool = false,
};

pub const Limits = struct {
    context_window: u32 = 128_000,
    /// Independent input cap; 0 = none declared.
    max_input: u32 = 0,
    /// Independent output cap; 0 = none declared.
    max_output: u32 = 32_000,
    /// Generation + reasoning budget held back from the window (sent as `max_output_tokens`).
    reserved_output: u32 = 16_000,
    /// Held back for estimation error.
    safety_margin: u32 = 4_096,
    /// Operational target below the hard capacity; 0 = use the hard capacity. Expansion up to the hard capacity
    /// is allowed when the mandatory context needs it.
    working_target: u32 = 0,
    /// The window comes from the operator (runtime options). False = the built-in default is assumed and a task says so.
    declared: bool = false,
    /// Conservative cost of one screenshot at the configured detail.
    image_tokens: u32 = 2_500,
    /// Fixed per-request protocol overhead.
    request_overhead: u32 = 128,
    caps: Caps = .{},
};

pub const Error = error{InvalidLimits};

/// Hard input capacity: min(max_input, window - reserved_output - safety_margin).
pub fn capacity(l: Limits) Error!u32 {
    if (l.context_window == 0 or l.reserved_output == 0) return error.InvalidLimits;
    if (l.max_output != 0 and l.reserved_output > l.max_output) return error.InvalidLimits;
    const held = std.math.add(u32, l.reserved_output, l.safety_margin) catch return error.InvalidLimits;
    if (held >= l.context_window) return error.InvalidLimits;
    const by_window = l.context_window - held;
    const cap = if (l.max_input == 0) by_window else @min(l.max_input, by_window);
    if (cap == 0) return error.InvalidLimits;
    return cap;
}

/// Reference size for occupancy percentages: the operational target when set, else the hard capacity.
pub fn reference(l: Limits, cap: u32) u32 {
    return if (l.working_target == 0) cap else @min(l.working_target, cap);
}

pub const Level = enum(u8) { none, observations, history, rebuild, rotate };

pub const Thresholds = struct {
    observations: u8 = 60,
    history: u8 = 75,
    rebuild: u8 = 85,
    rotate: u8 = 95,
    /// Occupancy aimed at after deep compaction.
    target: u8 = 55,
};

pub fn level(need: u32, ref: u32, t: Thresholds) Level {
    const n = @as(u64, need) * 100;
    const r = @as(u64, ref);
    if (n >= r * t.rotate) return .rotate;
    if (n >= r * t.rebuild) return .rebuild;
    if (n >= r * t.history) return .history;
    if (n >= r * t.observations) return .observations;
    return .none;
}

pub fn targetTokens(ref: u32, t: Thresholds) u32 {
    return @intCast(@as(u64, ref) * t.target / 100);
}

/// Token need with the weakest accounting kind of its parts.
pub const Need = struct {
    tokens: u32 = 0,
    kind: Accounting = .exact,

    pub fn add(n: Need, tokens: u32, kind: Accounting) Need {
        return .{ .tokens = n.tokens +| tokens, .kind = if (@backingInt(kind) > @backingInt(n.kind)) kind else n.kind };
    }
};

/// Cost in thirds of a token per byte: letters/digits/space cost 1, everything else (punctuation, control and every
/// non-ASCII byte) a whole token. Over-counts CJK and symbol-heavy text on purpose.
const weight: [256]u8 = blk: {
    var t: [256]u8 = @splat(3);
    for ('a'..'z' + 1) |c| t[c] = 1;
    for ('A'..'Z' + 1) |c| t[c] = 1;
    for ('0'..'9' + 1) |c| t[c] = 1;
    t[' '] = 1;
    break :blk t;
};

/// Conservative token estimate for `s` (hypothesis; reconciled against provider usage by `Calib`). Explicit
/// `@Vector` classification: 32 bytes per step, identical result to `estimateScalar`.
pub fn estimate(s: []const u8) u32 {
    const V = @Vector(32, u8);
    var non: u64 = 0; // bytes that cost three thirds
    var i: usize = 0;
    while (i + 32 <= s.len) {
        var acc: V = @splat(0);
        var j: usize = 0;
        while (j < 255 and i + 32 <= s.len) : ({
            j += 1;
            i += 32;
        }) {
            const v: V = s[i..][0..32].*;
            const lower = v | @as(V, @splat(0x20));
            const alpha = (lower >= @as(V, @splat('a'))) & (lower <= @as(V, @splat('z')));
            const digit = (v >= @as(V, @splat('0'))) & (v <= @as(V, @splat('9')));
            const cheap = alpha | digit | (v == @as(V, @splat(' ')));
            acc += @select(u8, cheap, @as(V, @splat(0)), @as(V, @splat(1)));
        }
        non += @reduce(.Add, @as(@Vector(32, u16), acc));
    }
    var thirds: u64 = 0;
    for (s[i..]) |c| thirds += weight[c];
    thirds += @as(u64, i) + 2 * non;
    return @intCast(@min((thirds + 2) / 3, std.math.maxInt(u32)));
}

/// Byte-at-a-time reference of `estimate` (used by tests and the comptime estimate).
pub fn estimateScalar(s: []const u8) u32 {
    var thirds: u64 = 0;
    for (s) |c| thirds += weight[c];
    return @intCast(@min((thirds + 2) / 3, std.math.maxInt(u32)));
}

/// Fixed cost of the built-in tool schemas (comptime estimate of their JSON text).
pub fn estimateComptime(comptime s: []const u8) u32 {
    @setEvalBranchQuota(100_000);
    return comptime estimateScalar(s);
}

/// Multiplicative correction of the estimate in permille, learned from provider usage. Rises at once when the
/// estimate was too low and decays slowly (1/8 of the gap) when it was too high; clamped to [500, 4000].
pub const Calib = struct {
    permille: u32 = 1000,

    pub fn apply(c: Calib, est: u32) u32 {
        return @intCast(@min(@as(u64, est) * c.permille / 1000, std.math.maxInt(u32)));
    }

    pub fn observe(c: *Calib, estimated: u32, actual: u32) void {
        if (estimated == 0 or actual == 0) return;
        const r: u32 = @intCast(std.math.clamp(@as(u64, actual) * 1000 / estimated, 500, 4000));
        c.permille = if (r > c.permille) r else c.permille - (c.permille - r) / 8;
    }
};

test "capacity: min of input cap and window minus reservations; invalid configs rejected" {
    const t = std.testing;
    try t.expectEqual(@as(u32, 100_000), try capacity(.{ .context_window = 128_000, .reserved_output = 24_000, .safety_margin = 4_000 }));
    try t.expectEqual(@as(u32, 50_000), try capacity(.{ .context_window = 128_000, .max_input = 50_000, .reserved_output = 24_000, .safety_margin = 4_000 }));
    try t.expectError(error.InvalidLimits, capacity(.{ .context_window = 8_000, .reserved_output = 8_000, .safety_margin = 0 }));
    try t.expectError(error.InvalidLimits, capacity(.{ .context_window = 100, .reserved_output = std.math.maxInt(u32), .safety_margin = 5, .max_output = 0 }));
    try t.expectError(error.InvalidLimits, capacity(.{ .context_window = 0 }));
    try t.expectError(error.InvalidLimits, capacity(.{ .max_output = 10, .reserved_output = 11 }));
}

test "level thresholds and target" {
    const t = std.testing;
    const th: Thresholds = .{};
    try t.expectEqual(Level.none, level(5_900, 10_000, th));
    try t.expectEqual(Level.observations, level(6_000, 10_000, th));
    try t.expectEqual(Level.history, level(7_500, 10_000, th));
    try t.expectEqual(Level.rebuild, level(8_500, 10_000, th));
    try t.expectEqual(Level.rotate, level(9_500, 10_000, th));
    try t.expectEqual(Level.rotate, level(std.math.maxInt(u32), 10_000, th));
    try t.expectEqual(@as(u32, 5_500), targetTokens(10_000, th));
}

test "estimate is conservative for non-ASCII and monotone; calibration rises fast and decays slowly" {
    const t = std.testing;
    try t.expectEqual(@as(u32, 0), estimate(""));
    try t.expect(estimate("你好世界") >= 12);
    try t.expect(estimate("{\"a\":1}") >= estimate("aaaaaaa"));
    var c: Calib = .{};
    c.observe(100, 250);
    try t.expectEqual(@as(u32, 2500), c.permille);
    c.observe(100, 100);
    try t.expect(c.permille < 2500 and c.permille > 2000);
    try t.expectEqual(@as(u32, std.math.maxInt(u32)), (Calib{ .permille = 4000 }).apply(std.math.maxInt(u32)));
    var n: Need = .{};
    n = n.add(10, .estimated).add(std.math.maxInt(u32), .exact);
    try t.expectEqual(Accounting.estimated, n.kind);
    try t.expectEqual(@as(u32, std.math.maxInt(u32)), n.tokens);
}

test "vector estimate equals the scalar reference for every length and byte class" {
    const t = std.testing;
    var prng = std.Random.DefaultPrng.init(42);
    const r = prng.random();
    var buf: [300]u8 = undefined;
    for (0..400) |round| {
        r.bytes(&buf);
        if (round % 3 == 0) for (&buf) |*b| {
            b.* = "aZ09 .,é你\n@[`{"[r.uintLessThan(usize, 17)];
        };
        for ([_]usize{ 0, 1, 31, 32, 33, 63, 64, 65, 299, 300 }) |n| try t.expectEqual(estimateScalar(buf[0..n]), estimate(buf[0..n]));
    }
    for (0..256) |b| {
        var one: [64]u8 = @splat(@intCast(b));
        try t.expectEqual(estimateScalar(&one), estimate(&one));
    }
}

/// Limits for a model the operator described. Reservations scale down for small windows (output reserve at most
/// a quarter of the window, safety margin at most a sixteenth) and never exceed the declared output cap.
/// `window` 0 keeps the built-in default and leaves `declared` false, so a task states the assumption.
pub fn forWindow(window: u32, max_input: u32, max_output: u32) Limits {
    var l: Limits = .{};
    if (window == 0) return l;
    l.declared = true;
    l.context_window = window;
    l.max_input = max_input;
    l.max_output = max_output;
    l.reserved_output = @max(@min(l.reserved_output, window / 4), 1);
    if (max_output != 0) l.reserved_output = @min(l.reserved_output, max_output);
    l.safety_margin = @min(l.safety_margin, window / 16);
    l.image_tokens = @min(l.image_tokens, window / 16);
    return l;
}

test "forWindow scales reservations to the declared model and defaults stay explicit" {
    const t = std.testing;
    try t.expect(!forWindow(0, 0, 0).declared);
    const small = forWindow(8_192, 0, 0);
    try t.expect(small.declared);
    try t.expect((try capacity(small)) > 4_000);
    const capped = forWindow(1_000_000, 200_000, 8_000);
    try t.expectEqual(@as(u32, 8_000), capped.reserved_output);
    try t.expectEqual(@as(u32, 200_000), try capacity(capped));
    try t.expect((try capacity(forWindow(100, 0, 0))) < 100);
}
