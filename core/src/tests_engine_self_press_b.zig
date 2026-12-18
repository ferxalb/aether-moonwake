//! Engine tests: attribution evidence is invalidated by input, mirror reset and target replacement, and AX
//! verification effects are idempotent across observation budget retries.
const std = @import("std");
const testing = std.testing;
const abi = @import("abi.zig");
const root = @import("root.zig");
const elements = @import("elements.zig");
const self_press = @import("engine_self_press.zig");
const hub_tests = @import("tests.zig");

const ms = hub_tests.ms;
const H = hub_tests.H;
const cfgDefault = hub_tests.cfgDefault;
const axEv = hub_tests.axEv;
const propose = hub_tests.propose;
const result = hub_tests.result;

const button: abi.Rect = .{ .x = 100, .y = 100, .w = 120, .h = 80 };
const highlight: abi.Rect = .{ .x = 104, .y = 104, .w = 112, .h = 72 };
const auth = abi.AxFlag.authoritative | abi.AxFlag.enabled;

fn withButton() !H {
    var h = try H.init(cfgDefault());
    _ = h.feed(axEv(5, auth, button, "7"));
    return h;
}

fn dispatchPress(h: *H, id: u64, o: abi.Command) !void {
    try testing.expectEqual(abi.Status.ok, propose(h, id, root.moonwake_current_gen(h.e), o.seq, abi.ActionKind.ax_press, 160, 140, 5, 0, ""));
    try testing.expect(H.find(h.poll(), abi.Cmd.reject) == null);
}

/// Redraw of the button, then run observations until one is emitted (bounded) and acknowledge it.
fn redrawObserved(h: *H) !void {
    _ = h.frame(&.{highlight});
    for (0..8) |_| {
        h.adv(200 * ms);
        if (H.find(h.poll(), abi.Cmd.observe)) |x| {
            _ = h.feed(.{ .kind = abi.Ev.obs_ack, .u = .{ .ack = .{ .obs_id = x.id } } });
            return;
        }
    }
    return error.NoObservation;
}

fn strikes(h: *H) u8 {
    return h.e.store.get(5).?.strikes;
}

test "self press: a result after an ax_reset that reuses the element id records no evidence" {
    var h = try withButton();
    defer h.deinit();
    const o = try h.session();
    try dispatchPress(&h, 1, o);
    _ = h.feed(.{ .kind = abi.Ev.ax_reset, .u = .{ .session = .{ .active = 1 } } });
    _ = h.feed(axEv(5, auth, button, "7")); // a new mirror: same id, same frame
    try testing.expectEqual(abi.Status.ok, result(&h, 1, true));
    try testing.expectEqual(@as(u64, 0), h.e.self_press.accepted);
    try redrawObserved(&h); // first the re-created element's own AX delta
    try redrawObserved(&h);
    try testing.expectEqual(@as(u8, 1), strikes(&h)); // not attributed to the old press
}

test "self press: a result after human input records no evidence" {
    var h = try withButton();
    defer h.deinit();
    const o = try h.session();
    try dispatchPress(&h, 1, o);
    _ = h.feed(.{ .kind = abi.Ev.user_input, .u = .{ .input = .{ .flags = abi.UserInputFlag.keyboard, .pid = 20, .window_id = 200 } } });
    _ = result(&h, 1, true); // may be refused once the human took over; either way nothing is attributed
    try testing.expectEqual(@as(u64, 0), h.e.self_press.accepted);
    try testing.expectEqual(@as(u64, 0), h.e.self_press.attributed);
}

test "self press: a replaced target (moved, reparented or new id) never inherits evidence" {
    var r: self_press.Ring = .{};
    var el: elements.Element = std.mem.zeroes(elements.Element);
    el.id = 7;
    el.parent = 1;
    el.geom_ver = 1;
    el.flags = auth;
    el.frame = button;
    const t = r.ticket(&el, 3);
    var moved = el;
    moved.frame.x += 1;
    var reparented = el;
    reparented.parent = 2;
    var other = el;
    other.id = 8;
    r.accept(t, &moved, 3, 100);
    r.accept(t, &reparented, 3, 100);
    r.accept(t, &other, 3, 100);
    r.accept(t, null, 3, 100);
    r.accept(t, &el, 4, 100); // generation moved on
    try testing.expectEqual(@as(u64, 0), r.accepted);
    r.clear(); // human input or reset after dispatch
    r.accept(t, &el, 3, 100);
    try testing.expectEqual(@as(u64, 0), r.accepted);
    const fresh = r.ticket(&el, 3);
    r.accept(fresh, &el, 3, 100);
    try testing.expectEqual(@as(u64, 1), r.accepted);
    r.accept(r.ticket(null, 3), &el, 3, 100); // no target at dispatch
    try testing.expectEqual(@as(u64, 1), r.accepted);
}

test "self press: acceptance, observed change and verified effect are separate stages" {
    var h = try withButton();
    defer h.deinit();
    const o = try h.session();
    try dispatchPress(&h, 1, o);
    try testing.expectEqual(abi.Status.ok, result(&h, 1, true));
    try testing.expectEqual(@as(u64, 1), h.e.self_press.accepted);
    try testing.expectEqual(@as(u64, 0), h.e.self_press.observed); // accepted by the host, nothing seen yet
    try redrawObserved(&h);
    try testing.expectEqual(@as(u64, 1), h.e.self_press.observed);
    try testing.expectEqual(@as(u8, 0), strikes(&h)); // the existing improvement is kept
    try testing.expectEqual(@as(u64, 0), h.e.stats.ax_strikes);
}

test "self press: re-evaluating pending damage neither strikes nor spends windows until the observation completes" {
    var h = try withButton();
    defer h.deinit();
    _ = try h.session();
    _ = h.frame(&.{highlight});
    for (0..5) |_| _ = h.e.axCoverVerify();
    try testing.expectEqual(@as(u8, 0), strikes(&h));
    h.e.commitAxEffects();
    try testing.expectEqual(@as(u8, 1), strikes(&h));
    h.e.commitAxEffects(); // applied once only
    try testing.expectEqual(@as(u8, 1), strikes(&h));
}

test "self press: budget-wait retries give one strike and keep the attribution windows" {
    var cfg = cfgDefault();
    cfg.token_budget_per_min = 600;
    var h = try H.init(cfg);
    defer h.deinit();
    _ = h.feed(axEv(5, auth, button, "7"));
    const o = try h.session();
    try dispatchPress(&h, 1, o);
    try testing.expectEqual(abi.Status.ok, result(&h, 1, true));
    h.e.tokens_milli = 0; // the unsolicited observation must wait for tokens
    _ = h.frame(&.{highlight});
    for (0..12) |_| {
        h.adv(50 * ms);
        if (H.find(h.poll(), abi.Cmd.observe) != null) break;
    }
    try testing.expect(h.e.stats.obs_budget_waits >= 1);
    try testing.expectEqual(@as(u8, 0), strikes(&h));
    try testing.expectEqual(@as(u8, self_press.max_windows), h.e.self_press.recs[0].windows_left);
    try testing.expectEqual(@as(u64, 0), h.e.stats.ax_strikes);
}

test "self press: audit counters advance once per completed observation, not per evaluation" {
    var cfg = cfgDefault();
    cfg.ax_audit_every = 2;
    var h = try H.init(cfg);
    defer h.deinit();
    const label: abi.Rect = .{ .x = 200, .y = 200, .w = 300, .h = 30 };
    _ = h.feed(axEv(5, abi.AxFlag.authoritative, label, "v0"));
    _ = try h.session();
    _ = h.feed(axEv(5, abi.AxFlag.authoritative, label, "v1"));
    _ = h.frame(&.{label});
    for (0..4) |_| _ = h.e.axCoverVerify();
    try testing.expectEqual(@as(u32, 0), h.e.store.get(5).?.audit_ctr);
    try testing.expectEqual(@as(u64, 0), h.e.stats.ax_audits);
    h.e.commitAxEffects();
    try testing.expectEqual(@as(u32, 1), h.e.store.get(5).?.audit_ctr);
    try testing.expectEqual(@as(u64, 0), h.e.stats.ax_audits);
}
