//! Engine tests: AX strikes against our own verified presses (engine_self_press.zig) versus everything else.
const std = @import("std");
const testing = std.testing;
const abi = @import("abi.zig");
const root = @import("root.zig");
const hub_tests = @import("tests.zig");

const ms = hub_tests.ms;
const H = hub_tests.H;
const cfgDefault = hub_tests.cfgDefault;
const axEv = hub_tests.axEv;
const propose = hub_tests.propose;
const result = hub_tests.result;

/// A keypad button: authoritative, large enough that its pressed-state redraw is not cosmetic damage.
const button: abi.Rect = .{ .x = 100, .y = 100, .w = 120, .h = 80 };
const highlight: abi.Rect = .{ .x = 104, .y = 104, .w = 112, .h = 72 };

fn observeAck(h: *H) !abi.Command {
    // A generation change is emitted before observations: poll until the observation comes (bounded).
    const o = for (0..8) |_| {
        h.adv(200 * ms);
        if (H.find(h.poll(), abi.Cmd.observe)) |x| break x;
    } else return error.NoObservation;
    _ = h.feed(.{ .kind = abi.Ev.obs_ack, .u = .{ .ack = .{ .obs_id = o.id } } });
    return o;
}

const After = enum { nothing, cancel };

/// One press of the button planned against observation `o`; `ok` is the host's result. Then the button redraws.
fn pressAndRedraw(h: *H, id: u64, o: abi.Command, ok: bool, after: After) !abi.Command {
    try testing.expectEqual(abi.Status.ok, propose(h, id, root.moonwake_current_gen(h.e), o.seq, abi.ActionKind.ax_press, 160, 140, 5, 0, ""));
    try testing.expect(H.find(h.poll(), abi.Cmd.reject) == null);
    try testing.expectEqual(abi.Status.ok, result(h, id, ok));
    _ = h.poll();
    if (after == .cancel) _ = root.moonwake_cancel(h.e);
    _ = h.frame(&.{highlight}); // AX of the button is unchanged: only its pixels redraw
    return observeAck(h);
}

fn bgFirst() abi.Config {
    var c = cfgDefault();
    c.flags |= abi.ConfigFlag.background_first;
    return c;
}

fn strikes(h: *H) u8 {
    return h.e.store.get(5).?.strikes;
}

fn withButton(cfg: abi.Config) !H {
    var h = try H.init(cfg);
    _ = h.feed(axEv(5, abi.AxFlag.authoritative | abi.AxFlag.enabled, button, "7"));
    return h;
}

test "self press: repeated verified presses of one control never revoke its AX cover" {
    var h = try withButton(cfgDefault());
    defer h.deinit();
    var o = try h.session();
    var id: u64 = 1;
    while (id <= 12) : (id += 1) o = try pressAndRedraw(&h, id, o, true, .nothing);
    try testing.expectEqual(@as(u8, 0), strikes(&h));
    try testing.expectEqual(@as(u64, 0), h.e.stats.ax_strikes);
    try testing.expect(h.e.self_press.attributed >= 12);
    // still pressable through AX
    try testing.expectEqual(abi.Status.ok, propose(&h, 99, root.moonwake_current_gen(h.e), o.seq, abi.ActionKind.ax_press, 160, 140, 5, 0, ""));
    try testing.expect(H.find(h.poll(), abi.Cmd.reject) == null);
}

test "self press: the redraw still reaches the model as pixels" {
    var h = try withButton(cfgDefault());
    defer h.deinit();
    const o = try h.session();
    const o2 = try pressAndRedraw(&h, 1, o, true, .nothing);
    try testing.expect(o2.u.observe.what & (abi.ObsKind.crops | abi.ObsKind.keyframe) != 0);
}

test "self press: a failed press or a cancellation keeps the strike" {
    for ([_]struct { ok: bool, after: After }{
        .{ .ok = false, .after = .nothing },
        .{ .ok = true, .after = .cancel },
    }) |case| {
        var h = try withButton(bgFirst());
        defer h.deinit();
        const o = try h.session();
        _ = try pressAndRedraw(&h, 1, o, case.ok, case.after);
        try testing.expectEqual(@as(u8, 1), strikes(&h));
    }
}

test "self press: human input clears the evidence before the next strike decision" {
    var h = try withButton(bgFirst());
    defer h.deinit();
    const o = try h.session();
    try testing.expectEqual(abi.Status.ok, propose(&h, 1, o.gen, o.seq, abi.ActionKind.ax_press, 160, 140, 5, 0, ""));
    _ = h.poll();
    try testing.expectEqual(abi.Status.ok, result(&h, 1, true));
    const el = h.e.store.get(5).?;
    try testing.expect(h.e.self_press.explains(el, highlight, h.e.gen, h.e.now));
    h.e.self_press.endWindow();
    _ = h.feed(.{ .kind = abi.Ev.user_input, .u = .{ .input = .{ .flags = abi.UserInputFlag.keyboard, .pid = 20, .window_id = 200 } } });
    try testing.expect(!h.e.self_press.explains(el, highlight, h.e.gen, h.e.now));
}

test "self press: unexplained damage without a press still strikes out the element" {
    var h = try withButton(cfgDefault());
    defer h.deinit();
    _ = try h.session();
    for (0..3) |_| {
        _ = h.frame(&.{highlight});
        _ = try observeAck(&h);
    }
    try testing.expect(strikes(&h) >= 3);
    try testing.expectEqual(@as(u64, 1), h.e.stats.ax_strikes);
}

test "self press: damage after the attribution windows are spent strikes again" {
    var h = try withButton(cfgDefault());
    defer h.deinit();
    const o = try h.session();
    _ = try pressAndRedraw(&h, 1, o, true, .nothing); // window 1 of max_windows
    var w: usize = 1;
    while (w < root.engine.self_press.max_windows) : (w += 1) {
        _ = h.frame(&.{highlight});
        _ = try observeAck(&h);
    }
    try testing.expectEqual(@as(u8, 0), strikes(&h));
    _ = h.frame(&.{highlight}); // one window more: no longer explained by the press
    _ = try observeAck(&h);
    try testing.expectEqual(@as(u8, 1), strikes(&h));
}
