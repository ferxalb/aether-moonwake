//! Engine behavior and ABI invariants.
const std = @import("std");
const testing = std.testing;
const abi = @import("abi.zig");
const root = @import("root.zig");
const Engine = @import("engine.zig").Engine;
const no_deadline = @import("engine.zig").no_deadline;
const tests_engine_a = @import("tests_engine_a.zig");
const tests_engine_b = @import("tests_engine_b.zig");
const tests_engine_c = @import("tests_engine_c.zig");
const tests_engine_d = @import("tests_engine_d.zig");
const tests_engine_risk = @import("tests_engine_risk.zig");
const tests_engine_self_press = @import("tests_engine_self_press.zig");
pub const axEv = tests_engine_a.axEv;
pub const propose = tests_engine_a.propose;
pub const result = tests_engine_a.result;
pub const cfgTrusted = tests_engine_a.cfgTrusted;
pub const cfgFlags = tests_engine_b.cfgFlags;
pub const pollAck = tests_engine_b.pollAck;
pub const runFor = tests_engine_b.runFor;
pub const ms = abi.ns_per_ms;

test "ABI layout matches moonwake_core.h static asserts" {
    try testing.expectEqual(@as(usize, 160), @sizeOf(abi.Config));
    try testing.expectEqual(@as(usize, abi.config_size_v1), @offsetOf(abi.Config, "coalesce_ns")); // v1 is a prefix
    try testing.expectEqual(@as(usize, 88), @sizeOf(abi.Event));
    try testing.expectEqual(@as(usize, 184), @sizeOf(abi.Command));
    try testing.expectEqual(@as(usize, 208), @sizeOf(abi.Stats));
    try testing.expectEqual(@as(usize, abi.stats_size_v1), @offsetOf(abi.Stats, "noise_changes"));
    try testing.expectEqual(@as(usize, 16), @sizeOf(abi.Bytes));
    try testing.expectEqual(@as(usize, 72), @offsetOf(abi.Config, "settle_ns"));
    try testing.expectEqual(@as(usize, 16), @offsetOf(abi.Event, "u"));
    try testing.expectEqual(@as(usize, 24), @offsetOf(abi.Command, "u"));
    try testing.expectEqual(@as(usize, 136), @offsetOf(abi.Observe, "ax_from"));
}

pub const H = struct {
    mem: []align(64) u8,
    e: *Engine,
    t: u64 = 1000 * ms,
    out: [64]abi.Command = undefined,
    n: u32 = 0,
    deadline: u64 = 0,

    pub fn init(cfg: abi.Config) !H {
        const size = root.moonwake_memory_size(&cfg);
        if (size == 0) return error.BadConfig;
        const mem = try testing.allocator.alignedAlloc(u8, .@"64", size);
        var e: ?*Engine = null;
        try testing.expectEqual(abi.Status.ok, root.moonwake_create(&cfg, mem.ptr, mem.len, &e));
        return .{ .mem = mem, .e = e.? };
    }
    pub fn deinit(h: *H) void {
        testing.allocator.free(h.mem);
    }
    pub fn feed(h: *H, ev: abi.Event) abi.Status {
        var acc: u32 = 0;
        return root.moonwake_feed(h.e, h.t, @ptrCast(&ev), 1, &acc);
    }
    pub fn poll(h: *H) []abi.Command {
        h.n = root.moonwake_poll(h.e, h.t, &h.out, h.out.len, &h.deadline);
        return h.out[0..h.n];
    }
    pub fn adv(h: *H, d: u64) void {
        h.t += d;
    }
    pub fn count(cmds: []const abi.Command, kind: u32) usize {
        var c: usize = 0;
        for (cmds) |x| c += @intFromBool(x.kind == kind);
        return c;
    }
    pub fn find(cmds: []const abi.Command, kind: u32) ?abi.Command {
        for (cmds) |x| if (x.kind == kind) return x;
        return null;
    }
    pub fn session(h: *H) !abi.Command {
        _ = h.feed(.{ .kind = abi.Ev.session, .u = .{ .session = .{ .active = 1 } } });
        const c = h.poll();
        const o = find(c, abi.Cmd.observe) orelse return error.NoInitialObservation;
        try testing.expect(o.u.observe.what & abi.ObsKind.keyframe != 0);
        _ = h.feed(.{ .kind = abi.Ev.obs_ack, .u = .{ .ack = .{ .obs_id = o.id } } });
        return o;
    }
    pub fn frame(h: *H, rects: []const abi.Rect) abi.Status {
        return h.feed(.{ .kind = abi.Ev.frame, .u = .{ .frame = .{ .n_rects = @intCast(rects.len), .rects = rects.ptr } } });
    }
};

pub fn cfgDefault() abi.Config {
    var c: abi.Config = .{};
    c.token_budget_per_min = 0; // budget tested separately
    return c;
}

test {
    _ = tests_engine_a;
    _ = tests_engine_risk;
    _ = tests_engine_b;
    _ = tests_engine_c;
    _ = tests_engine_d;
    _ = tests_engine_self_press;
    _ = @import("tests_engine_self_press_b.zig");
    _ = @import("task_lifecycle_test.zig");
    _ = @import("confirm_meta.zig");
}
