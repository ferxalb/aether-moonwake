//! Regression tests for element incarnation binding, single-window strike dedup,
//! forced keyframe effect clearing, WebSocket oversized frame skipping, and takeover clearing.
const std = @import("std");
const testing = std.testing;
const abi = @import("abi.zig");
const ws = @import("ws.zig");
const tests = @import("tests.zig");
const H = tests.H;
const ms = tests.ms;

fn authEl(id: u64, frame: abi.Rect, val: []const u8) abi.Event {
    return .{
        .kind = abi.Ev.ax_upsert,
        .u = .{ .ax = .{
            .id = id,
            .frame = frame,
            .flags = abi.AxFlag.authoritative,
            .value = .{ .ptr = val.ptr, .len = @intCast(val.len) },
        } },
    };
}

fn frameDmg(rects: []const abi.Rect) abi.Event {
    return .{ .kind = abi.Ev.frame, .u = .{ .frame = .{ .rects = rects.ptr, .n_rects = @intCast(rects.len) } } };
}

test "closure: deferred strike and audit do not apply across ax_remove and recreate with identical id and frame" {
    var cfg = tests.cfgFlags(abi.ConfigFlag.sched_absolute);
    cfg.token_budget_per_min = 60;
    cfg.token_burst = 10000;
    cfg.ax_audit_every = 1;
    var h = try H.init(cfg);
    defer h.deinit();
    try testing.expectEqual(abi.Status.ok, h.feed(.{ .kind = abi.Ev.session, .u = .{ .session = .{ .active = 1 } } }));
    const f: abi.Rect = .{ .x = 40, .y = 40, .w = 200, .h = 100 };
    try testing.expectEqual(abi.Status.ok, h.feed(authEl(77, f, "v1")));
    h.t += 400 * ms;
    _ = tests.pollAck(&h);

    // Trigger unexplained large damage inside element 77; exhaust token budget so commitEffects is deferred.
    const dmg = [_]abi.Rect{.{ .x = 50, .y = 50, .w = 80, .h = 40 }};
    h.e.tokens_milli = 0;
    h.t += 200 * ms;
    try testing.expectEqual(abi.Status.ok, h.feed(frameDmg(&dmg)));
    h.t += 400 * ms;
    _ = h.poll();
    try testing.expect(h.e.ax_fx.valid);
    try testing.expect(h.e.ax_fx.n_strikes > 0);
    const audits_before = h.e.stats.ax_audits;

    // Replace element 77 with a new incarnation at the exact same id and frame before commitAxEffects runs.
    try testing.expectEqual(abi.Status.ok, h.feed(.{ .kind = abi.Ev.ax_remove, .u = .{ .ax_id = .{ .id = 77 } } }));
    try testing.expectEqual(abi.Status.ok, h.feed(authEl(77, f, "v1")));
    h.e.commitAxEffects();
    const el = h.e.store.get(77).?;
    try testing.expectEqual(@as(u8, 0), el.strikes); // strike from old incarnation must not stick
    try testing.expectEqual(audits_before, h.e.stats.ax_audits);
}

test "closure: multiple unexplained damage rects inside one element in one window apply at most one strike" {
    const cfg = tests.cfgFlags(0);
    var h = try H.init(cfg);
    defer h.deinit();
    try testing.expectEqual(abi.Status.ok, h.feed(.{ .kind = abi.Ev.session, .u = .{ .session = .{ .active = 1 } } }));
    const f: abi.Rect = .{ .x = 10, .y = 10, .w = 400, .h = 200 };
    try testing.expectEqual(abi.Status.ok, h.feed(authEl(9, f, "steady")));
    h.t += 400 * ms;
    _ = tests.pollAck(&h);

    const rects = [_]abi.Rect{
        .{ .x = 20, .y = 20, .w = 60, .h = 40 },
        .{ .x = 100, .y = 20, .w = 60, .h = 40 },
        .{ .x = 180, .y = 20, .w = 60, .h = 40 },
    };
    h.t += 200 * ms;
    try testing.expectEqual(abi.Status.ok, h.feed(frameDmg(&rects)));
    h.t += 400 * ms;
    _ = tests.pollAck(&h);
    const el = h.e.store.get(9).?;
    try testing.expectEqual(@as(u8, 1), el.strikes);
    try testing.expectEqual(@as(u64, 0), h.e.stats.ax_strikes);
}

test "closure: forced keyframe after budget wait clears stale deferred ax_fx candidates" {
    var cfg = tests.cfgFlags(0);
    cfg.token_budget_per_min = 60;
    cfg.token_burst = 10000;
    var h = try H.init(cfg);
    defer h.deinit();
    try testing.expectEqual(abi.Status.ok, h.feed(.{ .kind = abi.Ev.session, .u = .{ .session = .{ .active = 1 } } }));
    const f: abi.Rect = .{ .x = 20, .y = 20, .w = 200, .h = 100 };
    try testing.expectEqual(abi.Status.ok, h.feed(authEl(12, f, "v1")));
    h.t += 400 * ms;
    _ = tests.pollAck(&h);

    const dmg = [_]abi.Rect{.{ .x = 30, .y = 30, .w = 80, .h = 40 }};
    h.e.tokens_milli = 0;
    h.t += 200 * ms;
    try testing.expectEqual(abi.Status.ok, h.feed(frameDmg(&dmg)));
    h.t += 400 * ms;
    _ = h.poll();
    try testing.expect(h.e.ax_fx.valid);

    // Forced keyframe bypasses axCoverVerify and must clear the stale ax_fx.
    h.e.req_keyframe = true;
    h.e.tokens_milli = 100_000_000;
    h.e.budget_retry_at = 0;
    _ = tests.pollAck(&h);
    try testing.expect(!h.e.ax_fx.valid);
    try testing.expectEqual(@as(u8, 0), h.e.store.get(12).?.strikes);
}

test "closure: takeover flag clears on fresh resume_agent after Stop" {
    var h = try H.init(tests.cfgFlags(0));
    defer h.deinit();
    try testing.expectEqual(abi.Status.ok, h.feed(.{ .kind = abi.Ev.session, .u = .{ .session = .{ .active = 1 } } }));
    try testing.expectEqual(abi.Status.ok, h.feed(.{ .kind = abi.Ev.user_input, .u = .{ .input = .{ .flags = abi.UserInputFlag.emergency } } }));
    try testing.expect(h.e.takeover);
    try testing.expectEqual(abi.Status.ok, h.feed(.{ .kind = abi.Ev.resume_agent, .u = .{ .session = .{} } }));
    try testing.expect(!h.e.takeover);
}

test "closure: ws decoder skips oversized frame and decodes following normal frame cleanly" {
    var acc: [16]u8 = undefined;
    var msg: [32]u8 = undefined;
    var d = ws.Decoder.init(&acc, &msg);
    // FIN+text, len=20 (larger than acc=16), followed by FIN+text "ok".
    var stream: [2 + 20 + 4]u8 = undefined;
    stream[0] = 0x81;
    stream[1] = 20;
    @memset(stream[2..22], 'X');
    stream[22] = 0x81;
    stream[23] = 2;
    stream[24] = 'o';
    stream[25] = 'k';
    var got_ok = false;
    var pos: usize = 0;
    while (pos < stream.len) {
        const sp = d.space();
        const take = @min(sp.len, stream.len - pos);
        if (take == 0) break;
        @memcpy(sp[0..take], stream[pos .. pos + take]);
        d.commit(take);
        pos += take;
        while (d.next()) |frame| {
            try testing.expectEqualStrings("ok", frame.payload);
            got_ok = true;
        }
    }
    try testing.expect(got_ok);
    try testing.expectEqual(@as(u64, 1), d.dropped);
    try testing.expect(!d.protocol_error);
}
