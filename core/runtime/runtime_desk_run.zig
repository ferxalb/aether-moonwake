//! Synchronous desk tools: procedures, scripted runs and verified acts (tool threads).
const std = @import("std");
const moonwake = @import("moonwake");
const sync = @import("sync.zig");
const mac = @import("platform.zig");
const net = @import("net.zig");
const press_seq = @import("press_seq.zig");
const runtime = @import("runtime.zig");

const abi = moonwake.abi;
const Engine = moonwake.engine.Engine;
const Agent = moonwake.agent.Agent;
const provider = moonwake.provider;
const openai = moonwake.openai;
const json = moonwake.json;
const intent = moonwake.intent;

const Runtime = runtime.Runtime;
const Options = runtime.Options;
const ConfirmMode = runtime.ConfirmMode;
const Event = runtime.Event;
const EventKind = runtime.EventKind;
const SubmitMode = runtime.SubmitMode;
const Stats = runtime.Stats;
const Msg = runtime.Msg;
const text_cap = runtime.text_cap;
const PendingProp = Runtime.PendingProp;
const AxJob = Runtime.AxJob;
const AxCopy = Runtime.AxCopy;
const PostJob = Runtime.PostJob;
const AuxJob = Runtime.AuxJob;
const ConfirmJob = Runtime.ConfirmJob;
const LinkJob = Runtime.LinkJob;
const LocalCmd = Runtime.LocalCmd;
const LabelTarget = Runtime.LabelTarget;
const DeskKind = Runtime.DeskKind;
const StepOutcome = Runtime.StepOutcome;

extern "c" fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
extern "c" fn fclose(f: *anyopaque) c_int;
extern "c" fn fread(p: [*]u8, sz: usize, n: usize, f: *anyopaque) usize;
extern "c" fn fwrite(p: [*]const u8, sz: usize, n: usize, f: *anyopaque) usize;

/// Tool thread: procedure management and verified replay. Replay still goes through the engine for every step.
pub fn deskProc(rt: *Runtime, rest: []const u8, out: []u8) []const u8 {
    const P = moonwake.procedure;
    const sp = std.mem.indexOfAny(u8, rest, " \t") orelse rest.len;
    const sub = rest[0..sp];
    const arg = std.mem.trim(u8, rest[sp..], " \t");
    var w = moonwake.resolve.BufWriter{ .buf = out };
    if (std.mem.eql(u8, sub, "record")) {
        _ = rt.deskRefresh(1500);
        rt.desk_mu.lock();
        defer rt.desk_mu.unlock();
        const d = rt.desk_s.desk;
        const ws: u16 = if (d.focus_win != moonwake.desk.no_win and d.wins[d.focus_win].live) d.focus_win else blk: {
            for (d.wins, 0..) |*x, i| if (x.live) break :blk @intCast(i);
            return "no window to record against";
        };
        const wn = &d.wins[ws];
        if (!rt.desk_s.rec.begin(arg, wn.app[0..wn.app_len], wn.app_hash)) return "bad procedure name (letters, digits, _ - .)";
        return "recording; act steps are learned; finish with: proc stop";
    } else if (std.mem.eql(u8, sub, "stop")) {
        rt.desk_mu.lock();
        defer rt.desk_mu.unlock();
        const idx = rt.desk_s.rec.finish(rt.desk_s.desk, &rt.desk_s.store) catch return "nothing learned (no executed steps, or store full)";
        w.print("learned {s} with {d} steps", .{ rt.desk_s.store.procs[idx].nameSlice(), rt.desk_s.store.procs[idx].n_steps });
        return out[0..w.len];
    } else if (std.mem.eql(u8, sub, "cancel")) {
        rt.desk_mu.lock();
        defer rt.desk_mu.unlock();
        rt.desk_s.rec = .{};
        return "recording discarded";
    } else if (std.mem.eql(u8, sub, "run")) {
        return rt.deskRun(arg, out);
    } else if (std.mem.eql(u8, sub, "save") or std.mem.eql(u8, sub, "load")) {
        var pb: [512]u8 = undefined;
        if (arg.len == 0 or arg.len >= pb.len) return "usage: proc save|load <path>";
        @memcpy(pb[0..arg.len], arg);
        pb[arg.len] = 0;
        const path: [*:0]const u8 = @ptrCast(&pb);
        var buf: [64 * 1024]u8 = undefined;
        if (sub[0] == 's') {
            rt.desk_mu.lock();
            const n = P.serialize(&rt.desk_s.store, &buf);
            rt.desk_mu.unlock();
            const len = n orelse return "procedures do not fit the export buffer";
            const f = fopen(path, "wb") orelse return "cannot open file";
            defer _ = fclose(f);
            if (fwrite(&buf, 1, len, f) != len) return "write failed";
            w.print("saved {d} bytes", .{len});
            return out[0..w.len];
        }
        const f = fopen(path, "rb") orelse return "cannot open file";
        defer _ = fclose(f);
        const n = fread(&buf, 1, buf.len, f);
        rt.desk_mu.lock();
        defer rt.desk_mu.unlock();
        const r = P.load(&rt.desk_s.store, buf[0..n]);
        w.print("loaded={d} rejected={d} (imported procedures are untrusted until a verified run is approved)", .{ r.loaded, r.rejected });
        return out[0..w.len];
    }
    return "usage: proc record <name> | stop | cancel | run <name> [k=v ...] | save|load <path> | list | info <name> | drop <name>";
}

pub fn deskRun(rt: *Runtime, arg: []const u8, out: []u8) []const u8 {
    return deskRunWithGen(rt, arg, out, moonwake.moonwake_current_gen(rt.engine));
}

pub fn deskRunWithGen(rt: *Runtime, arg: []const u8, out: []u8, expected_gen: u32) []const u8 {
    rt.desk_op_mu.lock();
    defer rt.desk_op_mu.unlock();
    const P = moonwake.procedure;
    var w = moonwake.resolve.BufWriter{ .buf = out };
    var it = std.mem.tokenizeAny(u8, arg, " \t");
    const name = it.next() orelse return "usage: proc run <name> [k=v ...]";
    if (!rt.running.load(.acquire) or moonwake.moonwake_current_gen(rt.engine) != expected_gen) return "stopped";
    _ = rt.deskRefresh(1500);
    if (!rt.running.load(.acquire) or moonwake.moonwake_current_gen(rt.engine) != expected_gen) return "stopped";
    rt.desk_mu.lock();
    const s = rt.desk_s;
    const d = s.desk;
    s.n.proc_runs += 1;
    const idx = s.store.find(name) orelse {
        rt.desk_mu.unlock();
        return "unknown procedure";
    };
    // Imported procedures stay untrusted until a human-approved run: `trusted=` is never granted implicitly.
    const f = s.run.start(d, &s.store, idx, sync.now(), false);
    if (f != .none) {
        s.n.proc_refused += 1;
        rt.desk_mu.unlock();
        w.print("refused: {s}", .{P.failName(f)});
        return out[0..w.len];
    }
    while (it.next()) |kv| {
        const eq_at = std.mem.indexOfScalar(u8, kv, '=') orelse {
            s.run.active = false;
            rt.desk_mu.unlock();
            return "parameters are k=v";
        };
        if (!s.run.setParam(kv[0..eq_at], kv[eq_at + 1 ..])) {
            s.run.active = false;
            rt.desk_mu.unlock();
            return "bad parameter";
        }
    }
    rt.desk_mu.unlock();
    var steps: u32 = 0;
    var result: ?P.Fail = null;
    var cancelled = false;
    while (true) {
        if (!rt.running.load(.acquire) or moonwake.moonwake_current_gen(rt.engine) != expected_gen) {
            cancelled = true;
            break;
        }
        _ = rt.deskRefresh(1500);
        if (!rt.running.load(.acquire) or moonwake.moonwake_current_gen(rt.engine) != expected_gen) {
            cancelled = true;
            break;
        }
        var act: P.Act = undefined;
        var id: u64 = 0;
        var lab: [64]u8 = undefined;
        var lab_len: usize = 0;
        var txt: [P.param_value_cap]u8 = undefined;
        var txt_len: usize = 0;
        {
            rt.desk_mu.lock();
            defer rt.desk_mu.unlock();
            switch (s.run.next(d, sync.now(), null)) {
                .done => break,
                .fail => |why| {
                    result = why;
                    break;
                },
                .act => |a| act = a,
            }
            if (act.kind != .key) {
                const e = d.elem(act.slot).?;
                id = e.id;
                lab_len = @min(e.label_len, lab.len);
                @memcpy(lab[0..lab_len], e.label[0..lab_len]);
            }
            txt_len = @min(act.text.len, txt.len);
            @memcpy(txt[0..txt_len], act.text[0..txt_len]);
        }
        const kind: DeskKind = switch (act.kind) {
            .press, .focus, .select => .press,
            .set_value => .set_value,
            .key => .key,
            .scroll => .scroll,
        };
        const step_arg: u32 = if (kind == .scroll) @as(u16, @bitCast(act.scroll_dy)) else act.key;
        const ok = rt.deskStepWithGen(kind, id, lab[0..lab_len], txt[0..txt_len], step_arg, act.force_confirm, expected_gen) == .done;
        if (!rt.running.load(.acquire) or moonwake.moonwake_current_gen(rt.engine) != expected_gen) {
            cancelled = true;
            break;
        }
        rt.desk_mu.lock();
        const bad = s.run.executed(sync.now(), ok, 1500 * std.time.ns_per_ms);
        rt.desk_mu.unlock();
        if (bad) |why| {
            result = why;
            break;
        }
        while (true) {
            if (!rt.running.load(.acquire) or moonwake.moonwake_current_gen(rt.engine) != expected_gen) {
                cancelled = true;
                break;
            }
            _ = rt.deskRefresh(1500);
            // A Stop during the blocking refresh must surface as `stopped`, not as an expectation failure.
            if (!rt.running.load(.acquire) or moonwake.moonwake_current_gen(rt.engine) != expected_gen) {
                cancelled = true;
                break;
            }
            rt.desk_mu.lock();
            const v = s.run.poll(d, sync.now());
            rt.desk_mu.unlock();
            if (v == .ok) break;
            if (v == .failed) {
                result = s.run.last_fail;
                break;
            }
            sync.sleepNs(20 * std.time.ns_per_ms);
        }
        if (cancelled or result != null) break;
        steps += 1;
    }
    // Commit boundary: the cancellation check runs under desk_mu, after any wait for the lock, so a Stop that landed
    // while this thread waited records no result. The check is the linearization point: a Stop after it is ordered
    // after the commit, and the verified result is kept.
    rt.desk_mu.lock();
    defer rt.desk_mu.unlock();
    if (!rt.running.load(.acquire) or moonwake.moonwake_current_gen(rt.engine) != expected_gen) cancelled = true;
    if (cancelled) {
        s.run.active = false;
        return "stopped";
    }
    const ok = result == null;
    s.run.conclude(&s.store, idx, ok);
    if (ok) s.n.proc_ok += 1 else s.n.proc_refused += 1;
    if (ok) w.print("ok steps={d}", .{steps}) else w.print("failed: {s} at step {d} (best={d} runner-up={d})", .{ P.failName(result.?), s.run.failed_step + 1, s.run.last_res.score, s.run.last_res.second });
    return out[0..w.len];
}

pub const Target = union(enum) { slot: u32, refuse: []const u8 };

/// Resolve a snapshot ref or a query to one live element. Ambiguity, staleness and conflicting pixels all refuse.
pub fn deskTarget(d: *moonwake.desk.Desk, target: []const u8) Target {
    const as_ref = if (target.len >= 9 and target[0] == 'e') moonwake.deskapi.Session.parseRef(target) else null;
    if (as_ref) |r| {
        const c = d.checkRef(r);
        if (c.state != .ok) return .{ .refuse = switch (c.state) {
            .gone => "stale ref: element is gone; nothing executed",
            .relabeled => "stale ref: element was relabeled; nothing executed",
            .moved, .window_moved => "stale ref: element moved since the ref was issued; resolve again",
            else => "invalid ref; nothing executed",
        } };
        return .{ .slot = c.slot };
    }
    const q = moonwake.resolve.parseQuery(target);
    if (q.bad) return .{ .refuse = "bad query" };
    const a = moonwake.resolve.resolveQuery(d, &q);
    return switch (a.status) {
        .exact, .likely => .{ .slot = a.hit.slot },
        .ambiguous => .{ .refuse = "ambiguous target; refine the query or use a ref" },
        .missing => .{ .refuse = "no such element" },
        .suspect => .{ .refuse = "accessibility data conflicts with the pixels; refusing to act" },
    };
}

/// Tool thread: `press|click <ref or query>`, `set <ref or query> = <text or {param}>`, `key <keys>`, `scroll up|down|left|right [n]`.
/// Returns the result text. While a recording is active, each executed step is learned.
pub fn deskActRun(rt: *Runtime, args: []const u8) []const u8 {
    rt.desk_op_mu.lock();
    defer rt.desk_op_mu.unlock();
    const usage = "usage: act press|click <target> | act set <target> = <text> | act key <keys> | act scroll up|down|left|right [n]";
    const t = std.mem.trim(u8, args, " \t");
    const sp = std.mem.indexOfAny(u8, t, " \t") orelse return usage;
    const verb = t[0..sp];
    var rest = std.mem.trim(u8, t[sp..], " \t");
    var kind: DeskKind = .press;
    var key: u32 = 0;
    var value: []const u8 = "";
    if (std.mem.eql(u8, verb, "click")) kind = .click else if (std.mem.eql(u8, verb, "set")) {
        kind = .set_value;
        const eq_at = std.mem.indexOf(u8, rest, " = ") orelse return usage;
        value = std.mem.trim(u8, rest[eq_at + 3 ..], " \t");
        rest = std.mem.trim(u8, rest[0..eq_at], " \t");
    } else if (std.mem.eql(u8, verb, "key")) {
        kind = .key;
        var kb: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&kb, "press {s}", .{rest}) catch return usage;
        const it = intent.parse(line);
        if (it.kind != intent.IntentKind.press_key) return "unsupported key";
        key = it.arg;
    } else if (std.mem.eql(u8, verb, "scroll")) {
        kind = .scroll;
        var sb: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&sb, "scroll {s}", .{rest}) catch return usage;
        const it = intent.parse(line);
        if (it.kind != intent.IntentKind.scroll) return usage;
        const sx: i16 = it.dx * 40;
        const sy: i16 = -it.dy * 40;
        key = (@as(u32, @as(u16, @bitCast(sx))) << 16) | @as(u16, @bitCast(sy));
        rest = "";
    } else if (!std.mem.eql(u8, verb, "press")) return usage;
    if (kind != .key and kind != .scroll and !rt.deskRefresh(1500)) return "accessibility refresh failed; nothing executed";

    var id: u64 = 0;
    var lab: [64]u8 = undefined;
    var lab_len: usize = 0;
    var force = false;
    {
        rt.desk_mu.lock();
        defer rt.desk_mu.unlock();
        const d = rt.desk_s.desk;
        const rec = &rt.desk_s.rec;
        var param: u8 = 0;
        if (kind == .set_value and rec.active) {
            // Recorded text must be a declared parameter: `{name}`. The literal is never stored.
            // Recorded text must be a declared parameter: `{name}=example`. Only the name is stored, never the example.
            if (value.len < 4 or value[0] != '{') return "recording: typed text must be a declared parameter, e.g. {text}=example";
            const close = std.mem.indexOfScalar(u8, value, '}') orelse return "recording: bad parameter";
            if (close + 1 >= value.len or value[close + 1] != '=') return "recording: give an example value, e.g. {text}=example";
            param = rec.declareParam(value[1..close]) catch return "bad parameter name";
            value = value[close + 2 ..];
        }
        if (kind != .key and kind != .scroll) {
            const tg = deskTarget(d, rest);
            const slot = switch (tg) {
                .slot => |s| s,
                .refuse => |why| return why,
            };
            const e = d.elem(slot) orelse return "element vanished";
            const nd = d.nodeAt(slot) orelse return "element vanished";
            if (e.flags & abi.AxFlag.enabled == 0) return "target is disabled; nothing executed";
            if (kind == .click) {
                const top = d.topWindowAt(e.frame.x + @divTrunc(e.frame.w, 2), e.frame.y + @divTrunc(e.frame.h, 2)) orelse return "target point is not on any window";
                if (top != nd.win) return "target is covered by another window; use press";
            }
            if (kind == .set_value and e.flags & abi.AxFlag.secure != 0) return "secure fields are never filled by cached or desk-resolved steps";
            id = e.id;
            lab_len = @min(e.label_len, lab.len);
            @memcpy(lab[0..lab_len], e.label[0..lab_len]);
            if (rec.active) {
                const sk: moonwake.procedure.StepKind = if (kind == .set_value) .set_value else .press;
                rec.beginStep(d, sk, slot, param, 0, 0, null) catch |err| return switch (err) {
                    error.SecureTarget => "recording: secure targets are never recorded",
                    error.TextNotParameterized => "recording: typed text must be a parameter",
                    error.Full => "recording: procedure is full",
                    else => "recording: this target cannot be anchored",
                };
                force = rec.pending_step.consequential;
            }
        } else if (kind == .key and rec.active) {
            rec.beginStep(d, .key, 0, 0, key, 0, null) catch return "recording: key step refused";
            force = rec.pending_step.consequential;
        } else if (kind == .scroll and rec.active) {
            return "recording: scroll steps cannot be recorded yet; finish with proc stop before scrolling";
        }
    }
    const outcome = rt.deskStep(kind, id, lab[0..lab_len], value, key, force);
    const ok = outcome == .done;
    const recording = blk: {
        rt.desk_mu.lock();
        defer rt.desk_mu.unlock();
        break :blk rt.desk_s.rec.active;
    };
    if (recording) {
        _ = rt.deskRefresh(1500);
        rt.desk_mu.lock();
        defer rt.desk_mu.unlock();
        rt.desk_s.rec.endStep(rt.desk_s.desk, ok);
    }
    return switch (outcome) {
        .done => "Done.",
        .unverified => "Unverified: dispatched, but no observable effect was confirmed (not counted as done).",
        .not_executed => "Not executed (declined, stale, disabled or rejected by the engine).",
    };
}
