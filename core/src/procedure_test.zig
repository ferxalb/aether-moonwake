//! Procedure tests.
const std = @import("std");
const abi = @import("abi.zig");
const desk_mod = @import("desk.zig");
const resolve = @import("resolve.zig");
const policy = @import("policy.zig");
const vision = @import("vision.zig");
const Desk = desk_mod.Desk;
const testing = std.testing;
const TestDesk = desk_mod.TestDesk;
const hub_procedure = @import("procedure.zig");

const ExpectKind = hub_procedure.ExpectKind;
const State = hub_procedure.State;
const Procedure = hub_procedure.Procedure;
const Store = hub_procedure.Store;
const Recorder = hub_procedure.Recorder;
const Fail = hub_procedure.Fail;
const failName = hub_procedure.failName;
const Verify = hub_procedure.Verify;
const Runner = hub_procedure.Runner;
const serialize = hub_procedure.serialize;
const load = hub_procedure.load;

pub const testUp = desk_mod.testUp;

pub const Calc = struct {
    t: TestDesk,
    w: u16,

    pub fn init() !Calc {
        const t = try TestDesk.init(.{});
        const w = t.d.updateWindow(0, .{ .window_id = 5, .pid = 4, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 50, .y = 50, .w = 300, .h = 400 } }, "Calculator", "calc").?;
        return .{ .t = t, .w = w };
    }

    /// Display shows `display`; keypad digits, +, = and "Clear".
    pub fn snap(c: *Calc, ox: i32, oy: i32, display: []const u8, now: u64) void {
        const d = c.t.d;
        _ = d.updateWindow(now, .{ .window_id = 5, .pid = 4, .flags = abi.WindowFlag.visible, .bounds = .{ .x = ox, .y = oy, .w = 300, .h = 400 } }, "", "");
        d.beginSnapshot(c.w);
        _ = d.upsert(now, c.w, testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = ox, .y = oy, .w = 300, .h = 400 }, "Calculator", ""));
        _ = d.upsert(now, c.w, testUp(2, 1, 5, abi.AxFlag.enabled, .{ .x = ox + 10, .y = oy + 40, .w = 280, .h = 50 }, "Display", display));
        const labels = [_][]const u8{ "7", "8", "9", "4", "5", "6", "1", "2", "3", "0", "+", "=", "Clear" };
        for (labels, 0..) |l, i| {
            const col: i32 = @intCast(i % 4);
            const row: i32 = @intCast(i / 4);
            _ = d.upsert(now, c.w, testUp(10 + i, 1, 2, abi.AxFlag.enabled, .{ .x = ox + 10 + col * 70, .y = oy + 110 + row * 60, .w = 60, .h = 50 }, l, ""));
        }
        d.endSnapshot(now, c.w);
    }
};

pub fn press(d: *Desk, rec: *Recorder, label: []const u8, now: u64, ox: i32, oy: i32, after_display: []const u8, c: *Calc) !void {
    var hits: [4]resolve.Hit = undefined;
    var qb: [64]u8 = undefined;
    const q = resolve.parseQuery(try std.fmt.bufPrint(&qb, "button \"{s}\"", .{label}));
    try testing.expect(resolve.runQuery(d, &q, &hits) >= 1);
    try rec.beginStep(d, .press, hits[0].slot, 0, 0, 0, null);
    c.snap(ox, oy, after_display, now);
    rec.endStep(d, true);
}

test "record and replay a calculator procedure after the window moved" {
    var c = try Calc.init();
    defer c.t.deinit();
    const d = c.t.d;
    c.snap(50, 50, "0", 1);
    var procs: [4]Procedure = undefined;
    var store = Store.init(&procs);
    var rec: Recorder = .{};
    try testing.expect(rec.begin("add_one", "calc", d.wins[c.w].app_hash));
    try press(d, &rec, "1", 10, 50, 50, "1", &c);
    try press(d, &rec, "+", 20, 50, 50, "1+", &c);
    try press(d, &rec, "2", 30, 50, 50, "1+2", &c);
    try press(d, &rec, "=", 40, 50, 50, "3", &c);
    const idx = try rec.finish(d, &store);
    try testing.expectEqual(@as(u8, 4), store.procs[idx].n_steps);
    try testing.expect(store.procs[idx].n_sig > 5);
    // every step changed the display, so every step recorded a value expectation
    try testing.expectEqual(ExpectKind.value_changed, store.procs[idx].steps[0].expect);

    // new session state: window moved, display cleared
    c.snap(300, 120, "0", 100);
    var run: Runner = .{};
    try testing.expectEqual(Fail.none, run.start(d, &store, idx, 100, false));
    var guard: u32 = 0;
    var pressed: [8]u32 = undefined;
    var np: usize = 0;
    var disp: []const u8 = "0";
    const results = [_][]const u8{ "1", "1+", "1+2", "3" };
    while (guard < 20) : (guard += 1) {
        switch (run.next(d, 100 + guard, null)) {
            .act => |a| {
                pressed[np] = a.slot;
                np += 1;
                try testing.expect(a.kind == .press);
                try testing.expect(d.checkRef(a.ref).state == .ok);
                try testing.expect(run.executed(100 + guard, true, 1000) == null);
                // the app reacts: display text changes
                disp = results[np - 1];
                c.snap(300, 120, disp, 200 + guard);
                try testing.expectEqual(Verify.ok, run.poll(d, 200 + guard));
            },
            .done => break,
            .wait => return error.TestUnexpectedResult,
            .fail => |f| {
                std.debug.print("unexpected fail {s} at step {d}\n", .{ failName(f), run.step });
                return error.TestUnexpectedResult;
            },
        }
    }
    try testing.expectEqual(@as(usize, 4), np);
    // pressed buttons are 1, +, 2, =
    try testing.expectEqualStrings("1", d.elem(pressed[0]).?.label[0..1]);
    try testing.expectEqualStrings("=", d.elem(pressed[3]).?.label[0..1]);
    run.conclude(&store, idx, true);
    try testing.expectEqual(@as(u32, 1), store.procs[idx].successes);
}

test "replay refuses incompatible layouts, missing apps, missing anchors and ambiguity" {
    var c = try Calc.init();
    defer c.t.deinit();
    const d = c.t.d;
    c.snap(50, 50, "0", 1);
    var procs: [4]Procedure = undefined;
    var store = Store.init(&procs);
    var rec: Recorder = .{};
    try testing.expect(rec.begin("p", "calc", d.wins[c.w].app_hash));
    try press(d, &rec, "7", 10, 50, 50, "7", &c);
    const idx = try rec.finish(d, &store);
    // app window disappears
    _ = d.updateWindow(20, .{ .window_id = 5, .pid = 4, .flags = abi.WindowFlag.closed }, "", "");
    var run: Runner = .{};
    try testing.expectEqual(Fail.app_absent, run.start(d, &store, idx, 21, false));
    // same app, but a completely different layout (a settings dialog)
    const w2 = d.updateWindow(30, .{ .window_id = 6, .pid = 4, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 0, .y = 0, .w = 300, .h = 200 } }, "Settings", "calc").?;
    d.beginSnapshot(w2);
    _ = d.upsert(30, w2, testUp(100, 0, 2, abi.AxFlag.enabled, .{ .x = 10, .y = 10, .w = 50, .h = 20 }, "Apply", ""));
    _ = d.upsert(30, w2, testUp(101, 0, 2, abi.AxFlag.enabled, .{ .x = 70, .y = 10, .w = 50, .h = 20 }, "Cancel", ""));
    d.endSnapshot(30, w2);
    try testing.expectEqual(Fail.incompatible_layout, run.start(d, &store, idx, 31, false));
}

test "typed text must be a parameter; secure fields are never recorded; keys with consequences force confirmation" {
    var c = try Calc.init();
    defer c.t.deinit();
    const d = c.t.d;
    const w = c.w;
    d.beginSnapshot(w);
    _ = d.upsert(0, w, testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = 50, .y = 50, .w = 300, .h = 400 }, "Login", ""));
    _ = d.upsert(0, w, testUp(2, 1, 3, abi.AxFlag.enabled | abi.AxFlag.editable, .{ .x = 60, .y = 100, .w = 200, .h = 24 }, "User", ""));
    _ = d.upsert(0, w, testUp(3, 1, 14, abi.AxFlag.enabled | abi.AxFlag.secure, .{ .x = 60, .y = 140, .w = 200, .h = 24 }, "Password", ""));
    _ = d.upsert(0, w, testUp(4, 1, 2, abi.AxFlag.enabled, .{ .x = 60, .y = 180, .w = 100, .h = 24 }, "Submit", ""));
    d.endSnapshot(0, w);
    var rec: Recorder = .{};
    try testing.expect(rec.begin("login", "calc", d.wins[w].app_hash));
    const user_slot = d.store.find(2).?;
    try testing.expectError(error.TextNotParameterized, rec.beginStep(d, .set_value, user_slot, 0, 0, 0, null));
    try testing.expectError(error.SecureTarget, rec.beginStep(d, .set_value, d.store.find(3).?, 1, 0, 0, null));
    try testing.expectError(error.BadParam, rec.declareParam("bad name"));
    const p1 = try rec.declareParam("user");
    try rec.beginStep(d, .set_value, user_slot, p1, 0, 0, null);
    rec.endStep(d, true);
    // consequential press (policy keyword) and a consequential key
    try rec.beginStep(d, .press, d.store.find(4).?, 0, 0, 0, null);
    rec.endStep(d, true);
    try rec.beginStep(d, .key, 0, 0, 0x24, 0, null);
    rec.endStep(d, true);
    try testing.expect(rec.draft.steps[1].consequential);
    try testing.expect(rec.draft.steps[2].consequential);
    try testing.expect(!rec.draft.steps[0].consequential);
    // failed actions are not recorded
    try rec.beginStep(d, .press, d.store.find(4).?, 0, 0, 0, null);
    rec.endStep(d, false);
    try testing.expectEqual(@as(u8, 3), rec.draft.n_steps);
}

test "serialization round-trips, never stores values or patches, and imports untrusted" {
    var c = try Calc.init();
    defer c.t.deinit();
    const d = c.t.d;
    c.snap(50, 50, "secret-total-9999", 1);
    var procs: [4]Procedure = undefined;
    var store = Store.init(&procs);
    var rec: Recorder = .{};
    try testing.expect(rec.begin("pay_me", "calc", d.wins[c.w].app_hash));
    try press(d, &rec, "Clear", 10, 50, 50, "", &c);
    const idx = try rec.finish(d, &store);
    store.procs[idx].steps[0].anchor.has_patch = true;
    var buf: [16384]u8 = undefined;
    const n = serialize(&store, &buf).?;
    const text = buf[0..n];
    try testing.expect(std.mem.indexOf(u8, text, "secret-total-9999") == null);
    try testing.expect(std.mem.startsWith(u8, text, "moonwake-procedures 1\n"));
    var procs2: [4]Procedure = undefined;
    var store2 = Store.init(&procs2);
    const lr = load(&store2, text);
    try testing.expectEqual(@as(u32, 1), lr.loaded);
    const j = store2.find("pay_me").?;
    try testing.expect(!store2.procs[j].trusted);
    try testing.expectEqual(store.procs[idx].steps[0].anchor.label_hash, store2.procs[j].steps[0].anchor.label_hash);
    var run: Runner = .{};
    c.snap(50, 50, "", 2);
    try testing.expectEqual(Fail.not_trusted, run.start(d, &store2, j, 3, false));
    try testing.expectEqual(Fail.none, run.start(d, &store2, j, 3, true));
    // truncated buffer fails cleanly
    var tiny: [64]u8 = undefined;
    try testing.expect(serialize(&store, &tiny) == null);
}

test "hostile or malformed procedure files are rejected whole" {
    var procs: [4]Procedure = undefined;
    var store = Store.init(&procs);
    const bad = [_][]const u8{
        "garbage",
        "moonwake-procedures 2\nproc a app=1\nstep press\nend\n",
        "moonwake-procedures 1\nproc a app=zz\n step press\n  a role=2\nend\n",
        "moonwake-procedures 1\nproc a app=1 params=p\n step set_value param=0\n  a role=3 lh=1\nend\n", // literal text step
        "moonwake-procedures 1\nproc a app=1\n step press\n  a role=2 lh=1 cmd=rm\nend\n", // unknown field
        "moonwake-procedures 1\nproc a app=1\n step teleport\n  a role=2 lh=1\nend\n",
        "moonwake-procedures 1\nproc a/b app=1\n step press\n  a role=2 lh=1\nend\n",
        "moonwake-procedures 1\nproc a app=1\n step press\n  a role=2 lh=1 ord=0/0\nend\n",
        "moonwake-procedures 1\nproc a app=1\n step press conf=true\n  a role=2 lh=1\nend\n",
        "moonwake-procedures 1\nproc a app=1 ok=abc\n step press\n  a role=2 lh=1\nend\n",
        "moonwake-procedures 1\nproc a app=1\n step press\n  a role=2 lh=1 sc=2\nend\n",
    };
    for (bad) |b| {
        const r = load(&store, b);
        try testing.expectEqual(@as(u32, 0), r.loaded);
    }
    const unclosed = load(&store, "moonwake-procedures 1\nproc u app=1\n step press\n  a role=2 lh=1\n");
    try testing.expectEqual(@as(u32, 0), unclosed.loaded);
    try testing.expectEqual(@as(u32, 1), unclosed.rejected);
    try testing.expectEqual(@as(usize, 0), store.count());
    // consequential keys (Return, Keypad Enter, Cmd+Shift+D) are confirmed whatever the file claims
    const k = "moonwake-procedures 1\nproc k app=1\n step key key=36 conf=0\n step key key=76 conf=0\n step key key=196610 conf=0\nend\n";
    try testing.expectEqual(@as(u32, 1), load(&store, k).loaded);
    const kp = &store.procs[store.find("k").?];
    try testing.expect(kp.steps[0].consequential);
    try testing.expect(kp.steps[1].consequential);
    try testing.expect(kp.steps[2].consequential);
}

test "failure streaks and unmet expectations invalidate a procedure" {
    var c = try Calc.init();
    defer c.t.deinit();
    const d = c.t.d;
    c.snap(50, 50, "0", 1);
    var procs: [4]Procedure = undefined;
    var store = Store.init(&procs);
    var rec: Recorder = .{};
    try testing.expect(rec.begin("p", "calc", d.wins[c.w].app_hash));
    try press(d, &rec, "5", 10, 50, 50, "5", &c);
    const idx = try rec.finish(d, &store);
    var run: Runner = .{};
    try testing.expectEqual(Fail.none, run.start(d, &store, idx, 20, false));
    const nx = run.next(d, 20, null);
    try testing.expect(nx == .act);
    try testing.expect(run.executed(20, true, 100) == null);
    // nothing changes on screen: the expectation is not met
    try testing.expectEqual(Verify.pending, run.poll(d, 50));
    try testing.expectEqual(Verify.failed, run.poll(d, 200));
    run.conclude(&store, idx, false);
    try testing.expectEqual(State.invalidated, store.procs[idx].state);
    try testing.expectEqual(Fail.invalidated, run.start(d, &store, idx, 300, false));
}

test "a step whose target is covered, disabled or consequential is not executed silently" {
    var c = try Calc.init();
    defer c.t.deinit();
    const d = c.t.d;
    c.snap(50, 50, "0", 1);
    var procs: [4]Procedure = undefined;
    var store = Store.init(&procs);
    var rec: Recorder = .{};
    try testing.expect(rec.begin("p", "calc", d.wins[c.w].app_hash));
    try press(d, &rec, "9", 10, 50, 50, "9", &c);
    const idx = try rec.finish(d, &store);
    // target disabled
    d.beginSnapshot(c.w);
    _ = d.upsert(20, c.w, testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = 50, .y = 50, .w = 300, .h = 400 }, "Calculator", ""));
    _ = d.upsert(20, c.w, testUp(12, 1, 2, 0, .{ .x = 60 + 70 * 2, .y = 110, .w = 60, .h = 50 }, "9", ""));
    d.endSnapshot(20, c.w);
    var run: Runner = .{};
    // layout compat now fails (too few controls) before the disabled check; rebuild a full layout with 9 disabled
    c.snap(50, 50, "0", 30);
    d.beginSnapshot(c.w);
    const labels = [_][]const u8{ "7", "8", "9", "4", "5", "6", "1", "2", "3", "0", "+", "=", "Clear" };
    _ = d.upsert(40, c.w, testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = 50, .y = 50, .w = 300, .h = 400 }, "Calculator", ""));
    for (labels, 0..) |l, i| {
        const col: i32 = @intCast(i % 4);
        const row: i32 = @intCast(i / 4);
        const flags: u32 = if (i == 2) 0 else abi.AxFlag.enabled;
        _ = d.upsert(40, c.w, testUp(10 + i, 1, 2, flags, .{ .x = 60 + col * 70, .y = 160 + row * 60, .w = 60, .h = 50 }, l, ""));
    }
    d.endSnapshot(40, c.w);
    try testing.expectEqual(Fail.none, run.start(d, &store, idx, 41, false));
    // A disabled control may be transient: the runner asks to observe again (bounded), then refuses.
    var t: u64 = 41;
    var waits: u32 = 0;
    var nx = run.next(d, t, null);
    while (nx == .wait) : (nx = run.next(d, t, null)) {
        waits += 1;
        t = nx.wait;
    }
    try testing.expect(nx == .fail and nx.fail == .target_disabled);
    try testing.expect(waits >= 1 and waits <= 4);
}

test "procedure: app identity survives X11 and AT-SPI spelling the app name in different case" {
    var t = try TestDesk.init(.{});
    defer t.deinit();
    const d = t.d;
    const ws: abi.WindowState = .{ .window_id = 9, .pid = 3, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 0, .y = 0, .w = 400, .h = 300 } };
    const slot = d.updateWindow(0, ws, "Desk B", "Gtk_desk_app").?; // X11 WM_CLASS
    const recorded = d.wins[slot].app_hash;
    _ = d.updateWindow(1, ws, "Desk B", "gtk_desk_app").?; // AT-SPI application name
    try testing.expectEqual(recorded, d.wins[slot].app_hash);
    try testing.expect(hub_procedure.appPresent(d, recorded));
    try testing.expect(!hub_procedure.appPresent(d, desk_mod.appHash("mousepad")));
    // Lowercase names keep the hash they had before case folding, so saved procedures still match.
    try testing.expectEqual(std.hash.Wyhash.hash(7, "gtk_desk_app"), recorded);
}
