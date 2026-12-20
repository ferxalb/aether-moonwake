//! Deterministic application model and host simulator for procedure verification and recovery tests.
//!
//! The model (`App`) is the independent oracle: it counts the side effects that really happened, whatever the runner
//! believes. The simulator (`Sim`) plays the host: it dispatches the runner's actions to the model, reports the engine
//! result the test chose, and advances a monotonic clock.
const std = @import("std");
const abi = @import("abi.zig");
const desk_mod = @import("desk.zig");
const resolve = @import("resolve.zig");
const hub = @import("procedure.zig");
const testing = std.testing;
const Desk = desk_mod.Desk;
const TestDesk = desk_mod.TestDesk;
const testUp = desk_mod.testUp;
const Recorder = hub.Recorder;
const Fail = hub.Fail;
const Runner = hub.Runner;
const Procedure = hub.Procedure;
const Store = hub.Store;

pub const App = struct {
    t: TestDesk,
    w: u16,
    field: [160]u8 = undefined,
    field_len: usize = 0,
    status: [40]u8 = undefined,
    status_len: usize = 1,
    checked: bool = false,
    apply_enabled: bool = true,
    extra: bool = false,
    dup_status: bool = false,
    hide_apply: bool = false,
    hide_field: bool = false,
    main_open: bool = true,
    dup_apply: bool = false,
    dialog: bool = false,
    dialog_was_open: bool = false,
    /// A second, unrelated application window whose content changes by itself.
    other: bool = false,
    other_n: u32 = 0,
    ox: i32 = 50,
    /// Oracle: how many times each action truly took effect.
    presses: u32 = 0,
    sets: u32 = 0,
    toggles: u32 = 0,
    /// Frame jitter that changes metadata but never the value.
    jitter: i32 = 0,
    /// The platform delivers only this many bytes of the field value (and says so with `value_truncated`).
    platform_cap: ?usize = null,

    pub fn init() !App {
        const t = try TestDesk.init(.{});
        const w = t.d.updateWindow(0, .{ .window_id = 5, .pid = 4, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 50, .y = 50, .w = 300, .h = 400 } }, "Editor", "editor").?;
        var a: App = .{ .t = t, .w = w };
        a.status[0] = '-';
        return a;
    }

    pub fn deinit(a: *App) void {
        a.t.deinit();
    }

    pub fn setField(a: *App, s: []const u8) void {
        a.field_len = @min(s.len, a.field.len);
        @memcpy(a.field[0..a.field_len], s[0..a.field_len]);
    }

    pub fn setStatus(a: *App, s: []const u8) void {
        a.status_len = @min(s.len, a.status.len);
        @memcpy(a.status[0..a.status_len], s[0..a.status_len]);
    }

    /// Publish the model to the desk as the accessibility worker would.
    pub fn snap(a: *App, now: u64) void {
        if (a.main_open) a.snapMain(now);
        a.snapExtras(now);
    }

    fn snapMain(a: *App, now: u64) void {
        const d = a.t.d;
        const ox = a.ox;
        _ = d.updateWindow(now, .{ .window_id = 5, .pid = 4, .flags = abi.WindowFlag.visible, .bounds = .{ .x = ox, .y = 50, .w = 300, .h = 400 } }, "", "");
        d.beginSnapshot(a.w);
        _ = d.upsert(now, a.w, testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = ox, .y = 50, .w = 300, .h = 400 }, "Editor", ""));
        const cap = a.platform_cap orelse a.field_len;
        const shown = a.field[0..@min(cap, a.field_len)];
        const nflags: u32 = abi.AxFlag.enabled | abi.AxFlag.editable | (if (a.field_len > cap) abi.AxFlag.value_truncated else 0);
        if (!a.hide_field) _ = d.upsert(now, a.w, testUp(2, 1, 3, nflags, .{ .x = ox + 10, .y = 60, .w = 200, .h = 24 }, "Name", shown));
        if (!a.hide_apply) {
            const f: u32 = if (a.apply_enabled) abi.AxFlag.enabled else 0;
            _ = d.upsert(now, a.w, testUp(3, 1, 2, f, .{ .x = ox + 10, .y = 100, .w = 80, .h = 30 }, "Apply", ""));
        }
        _ = d.upsert(now, a.w, testUp(4, 1, 5, abi.AxFlag.enabled, .{ .x = ox + 10 + a.jitter, .y = 150, .w = 200, .h = 24 }, "Status", a.status[0..a.status_len]));
        const cf: u32 = abi.AxFlag.enabled | if (a.checked) abi.AxFlag.checked else 0;
        _ = d.upsert(now, a.w, testUp(5, 1, 6, cf, .{ .x = ox + 10, .y = 200, .w = 100, .h = 24 }, "Enable", ""));
        if (a.extra) _ = d.upsert(now, a.w, testUp(6, 1, 2, abi.AxFlag.enabled, .{ .x = ox + 10, .y = 250, .w = 80, .h = 30 }, "Extra", ""));
        if (a.dup_status) _ = d.upsert(now, a.w, testUp(7, 1, 5, abi.AxFlag.enabled, .{ .x = ox + 10, .y = 300, .w = 200, .h = 24 }, "Status", "dup"));
        if (a.dup_apply) _ = d.upsert(now, a.w, testUp(8, 1, 2, abi.AxFlag.enabled, .{ .x = ox + 10, .y = 100, .w = 80, .h = 30 }, "Apply", ""));
        d.endSnapshot(now, a.w);
    }

    fn snapExtras(a: *App, now: u64) void {
        const d = a.t.d;
        const ox = a.ox;
        if (a.dialog) {
            if (d.updateWindow(now, .{ .window_id = 6, .pid = 4, .flags = abi.WindowFlag.visible, .bounds = .{ .x = ox + 20, .y = 120, .w = 200, .h = 100 } }, "Confirm", "editor")) |ds| {
                d.beginSnapshot(ds);
                _ = d.upsert(now, ds, testUp(60, 0, 1, abi.AxFlag.enabled, .{ .x = ox + 20, .y = 120, .w = 200, .h = 100 }, "Confirm", ""));
                _ = d.upsert(now, ds, testUp(61, 60, 2, abi.AxFlag.enabled, .{ .x = ox + 30, .y = 180, .w = 60, .h = 24 }, "Dismiss", ""));
                d.endSnapshot(now, ds);
                a.dialog_was_open = true;
            }
        } else if (a.dialog_was_open) {
            _ = d.updateWindow(now, .{ .window_id = 6, .flags = abi.WindowFlag.closed }, "", "");
            a.dialog_was_open = false;
        }
        if (a.other) {
            if (d.updateWindow(now, .{ .window_id = 9, .pid = 8, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 700, .y = 50, .w = 200, .h = 100 } }, "Clock", "clock")) |os| {
                var nb: [16]u8 = undefined;
                const txt = std.fmt.bufPrint(&nb, "tick {d}", .{a.other_n}) catch "tick";
                d.beginSnapshot(os);
                _ = d.upsert(now, os, testUp(90, 0, 1, abi.AxFlag.enabled, .{ .x = 700, .y = 50, .w = 200, .h = 100 }, "Clock", ""));
                _ = d.upsert(now, os, testUp(91, 90, 5, abi.AxFlag.enabled, .{ .x = 710, .y = 60, .w = 100, .h = 24 }, "Time", txt));
                d.endSnapshot(now, os);
            }
        }
    }

    /// The model's reaction to an action (the application's own logic).
    pub fn react(a: *App, label: []const u8, kind: hub.StepKind, text: []const u8) void {
        if (kind == .set_value and std.mem.eql(u8, label, "Name")) {
            a.setField(text);
            a.sets += 1;
        } else if (std.mem.eql(u8, label, "Apply")) {
            a.presses += 1;
            var b: [32]u8 = undefined;
            a.setStatus(std.fmt.bufPrint(&b, "applied {d}", .{a.presses}) catch "applied");
        } else if (std.mem.eql(u8, label, "Enable")) {
            a.checked = !a.checked;
            a.toggles += 1;
        } else if (std.mem.eql(u8, label, "Extra")) {
            a.presses += 1;
        }
    }

    pub fn slotOf(a: *App, id: u64) u32 {
        return a.t.d.store.find(id).?;
    }
};

/// Record one step against the model: the model reacts after `beginStep`, as in a real recording.
pub fn recordStep(a: *App, rec: *Recorder, kind: hub.StepKind, id: u64, param: u8, text: []const u8, now: u64) !void {
    const d = a.t.d;
    const slot = a.slotOf(id);
    try rec.beginStep(d, kind, slot, param, 0, 0, null);
    const label = d.elem(slot).?.label[0..d.elem(slot).?.label_len];
    a.react(label, kind, text);
    a.snap(now);
    rec.endStep(d, true);
}

pub const Lab = struct {
    procs: [4]Procedure = undefined,
    store: Store = undefined,

    pub fn setup(l: *Lab) void {
        l.store = Store.init(&l.procs);
    }
};

pub const Outcome = enum { verified, unverified, failed, stopped };

/// Host simulator. `exec` is what the engine reports for each dispatch; `applies` whether the model really changes.
pub const Sim = struct {
    exec: hub.Exec = .done,
    /// Per-dispatch override: the first `fail_first` dispatches report `first_exec`, later ones `exec`.
    fail_first: u32 = 0,
    first_exec: hub.Exec = .retryable,
    /// The model really changes from this dispatch number on (1 = always; maxInt = never).
    apply_from: u32 = 1,
    /// The application normalizes the field to this text after a set (an app-side transformation).
    post_field: ?[]const u8 = null,
    stop_on_wait: u32 = 0,
    reveal_apply_at_wait: u32 = 0,
    enable_apply_at_wait: u32 = 0,
    /// After this many dispatches a stop lands (generation bump). 0 = never.
    stop_after: u32 = 0,
    dispatches: u32 = 0,
    waits: u32 = 0,
    now: u64 = 1_000_000,
    gen: u32 = 7,
    /// Observation refresh failures before the first success.
    obs_failures: u32 = 0,
    /// Called after every dispatch (before the refresh), for per-test world changes.
    hook: ?*const fn (*App) void = null,
    last_fail: hub.Fail = .none,

    pub fn drive(s: *Sim, a: *App, run: *Runner) Outcome {
        const d = a.t.d;
        run.bind(1, 1, s.gen);
        var guard: u32 = 0;
        while (guard < 400) : (guard += 1) {
            run.setGen(s.gen);
            if (s.obs_failures > 0) {
                s.obs_failures -= 1;
                if (run.observationFailed(s.now)) |until| s.now = until else return fin(run);
                continue;
            }
            a.snap(s.now);
            switch (run.next(d, s.now, null)) {
                .done => return .verified,
                .fail => |f| {
                    s.last_fail = f;
                    return fin(run);
                },
                .wait => |until| {
                    s.waits += 1;
                    if (s.reveal_apply_at_wait == s.waits) a.hide_apply = false;
                    if (s.enable_apply_at_wait == s.waits) a.apply_enabled = true;
                    if (s.stop_on_wait == s.waits) s.gen += 1;
                    s.now = until;
                    continue;
                },
                .act => |act| {
                    s.dispatches += 1;
                    const e = d.elem(act.slot);
                    const label: []const u8 = if (e) |x| x.label[0..x.label_len] else "";
                    const res = if (s.dispatches <= s.fail_first) s.first_exec else s.exec;
                    const ran = s.dispatches >= s.apply_from and (res == .done or res == .unverified);
                    if (ran) {
                        a.react(label, act.kind, act.text);
                        if (s.post_field) |t| if (act.kind == .set_value) a.setField(t);
                    }
                    if (s.hook) |h| h(a);
                    if (s.stop_after != 0 and s.dispatches >= s.stop_after) s.gen += 1;
                    run.setGen(s.gen);
                    if (run.executedResult(act.token, s.now, res, 1_500_000_000)) |why| {
                        s.last_fail = why;
                        return fin(run);
                    }
                    if (run.awaiting != .verify) continue; // dispatched again after a confirmed non-run
                    while (true) {
                        s.now += run.pollDelay();
                        a.snap(s.now);
                        run.setGen(s.gen);
                        switch (run.poll(d, s.now)) {
                            .ok => break,
                            .pending => continue,
                            .retry => break,
                            .failed, .unverified, .stopped => return fin(run),
                        }
                    }
                },
            }
        }
        return .failed;
    }

    fn fin(run: *Runner) Outcome {
        return switch (run.outcome) {
            .verified => .verified,
            .unverified => .unverified,
            .stopped => .stopped,
            else => .failed,
        };
    }
};

pub const Rig = struct {
    a: App,
    lab: Lab = .{},

    pub fn init() !*Rig {
        const r = try testing.allocator.create(Rig);
        r.* = .{ .a = try App.init() };
        r.lab.setup();
        return r;
    }
    pub fn deinit(r: *Rig) void {
        r.a.deinit();
        testing.allocator.destroy(r);
    }
    pub fn begin(r: *Rig, rec: *Recorder, name: []const u8) !void {
        r.a.snap(1);
        try testing.expect(rec.begin(name, "editor", r.a.t.d.wins[r.a.w].app_hash));
    }
    pub fn finish(r: *Rig, rec: *Recorder) !usize {
        return try rec.finish(r.a.t.d, &r.lab.store);
    }
    /// Record `set Name = {name}` (typed "alice").
    pub fn recordFill(r: *Rig) !usize {
        var rec: Recorder = .{};
        try r.begin(&rec, "fill");
        const p = try rec.declareParam("name");
        try recordStep(&r.a, &rec, .set_value, 2, p, "alice", 10);
        return try r.finish(&rec);
    }
    /// Record a press of the given control (ids: 3 Apply, 5 Enable) and return the procedure index.
    pub fn recordPress(r: *Rig, id: u64) !usize {
        var rec: Recorder = .{};
        try r.begin(&rec, "press");
        try recordStep(&r.a, &rec, .press, id, 0, "", 10);
        const idx = try r.finish(&rec);
        // back to the start state
        r.a.setStatus("-");
        r.a.presses = 0;
        r.a.checked = false;
        r.a.snap(50);
        return idx;
    }
    pub fn replay(r: *Rig, idx: usize, sim: *Sim, run: *Runner, allow: bool) !Outcome {
        r.a.snap(100);
        try testing.expectEqual(Fail.none, run.start(r.a.t.d, &r.lab.store, idx, 100, allow));
        return sim.drive(&r.a, run);
    }
    pub fn fill(r: *Rig, idx: usize, initial: []const u8, want: []const u8, sim: *Sim, run: *Runner) !Outcome {
        r.a.setField(initial);
        r.a.sets = 0;
        r.a.snap(90);
        try testing.expectEqual(Fail.none, run.start(r.a.t.d, &r.lab.store, idx, 100, false));
        try testing.expect(run.setParam("name", want));
        return sim.drive(&r.a, run);
    }
};
