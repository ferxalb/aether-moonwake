//! Desk session: the desk, learned procedures, one recorder and one runner in a single caller-provided block, plus a
//! deterministic text command interpreter shared by the CLI, MCP and the C API.
//!
//! The interpreter is NOT natural-language understanding. It accepts a fixed grammar (see `help_text`); anything else
//! is `err unrecognized`, which hosts treat as "escalate to a model".
const std = @import("std");
const abi = @import("abi.zig");
const desk_mod = @import("desk.zig");
const damage = @import("damage.zig");
const resolve = @import("resolve.zig");
const procedure = @import("procedure.zig");
const observe = @import("observe.zig");
const policy = @import("policy.zig");
const vision = @import("vision.zig");
const elements = @import("elements.zig");
const Desk = desk_mod.Desk;
const BufWriter = resolve.BufWriter;

pub const Config = struct {
    desk: desk_mod.Config = .{},
    max_procs: u32 = 16,
};

pub const Counters = struct {
    commands: u64 = 0,
    exact: u64 = 0,
    likely: u64 = 0,
    ambiguous: u64 = 0,
    missing: u64 = 0,
    suspect: u64 = 0,
    stale_refs_rejected: u64 = 0,
    proc_runs: u64 = 0,
    proc_ok: u64 = 0,
    proc_refused: u64 = 0,
    proc_unverified: u64 = 0,
};

pub const Session = struct {
    mem_size: usize,
    desk: *Desk,
    store: procedure.Store,
    rec: procedure.Recorder = .{},
    run: procedure.Runner = .{},
    run_idx: usize = 0,
    n: Counters = .{},

    pub const Layout = struct { total: usize, session: usize, desk: usize, desk_size: usize, procs: usize };

    pub fn layout(c: Config) ?Layout {
        const dl = Desk.layout(c.desk) orelse return null;
        if (c.max_procs == 0 or c.max_procs > 256) return null;
        var l: Layout = undefined;
        var off: usize = 0;
        off = std.mem.alignForward(usize, off, 64);
        l.session = off;
        off += @sizeOf(Session);
        off = std.mem.alignForward(usize, off, 64);
        l.desk = off;
        l.desk_size = dl.total;
        off += dl.total;
        off = std.mem.alignForward(usize, off, @alignOf(procedure.Procedure));
        l.procs = off;
        off += @sizeOf(procedure.Procedure) * c.max_procs;
        l.total = off;
        return l;
    }

    pub fn create(c: Config, mem: []u8, ext_tiles: ?*damage.TileMap) error{ Invalid, NoMem }!*Session {
        const l = layout(c) orelse return error.Invalid;
        if (mem.len < l.total or !std.mem.isAligned(@intFromPtr(mem.ptr), 64)) return error.NoMem;
        const s: *Session = @ptrCast(@alignCast(mem.ptr + l.session));
        const d = try Desk.create(c.desk, mem[l.desk .. l.desk + l.desk_size], ext_tiles);
        const procs: [*]procedure.Procedure = @ptrCast(@alignCast(mem.ptr + l.procs));
        s.* = .{ .mem_size = l.total, .desk = d, .store = procedure.Store.init(procs[0..c.max_procs]) };
        return s;
    }

    // ------------------------------------------------------------------------------------------------ text commands

    pub const help_text =
        \\deterministic desk commands (no natural language):
        \\  map [w<N>] [since=SEQ]       compact desk context with snapshot-bound refs
        \\  windows                      window list
        \\  find <query>                 ranked elements; query: [role] text [left of|right of|above|below|near|inside "ref"] [in "window"] [app:x] [nth:N] [enabled] [focused] [visible]
        \\  resolve <query>              one element or a refusal (exact | likely | ambiguous | missing)
        \\  ref <ref>                    is a ref still valid for this desk state?
        \\  actions <ref|query>          which operations are meaningful for the element
        \\  plan [goal=changed|read|visual|verify] [since=SEQ] [dmg=N] [ref=R]   cheapest sufficient observation
        \\  cond <condition>             exists|gone|enabled|disabled <query>, value "<t>" of <query>, stable <ms>, window <title>
        \\  proc list | info <name> | drop <name>      (record/stop/run/save/load/act/target are provided by the CLI/MCP runtime)
        \\  stats
    ;

    fn writeRect(w: *BufWriter, r: abi.Rect) void {
        w.print("{d},{d},{d},{d}", .{ r.x, r.y, r.w, r.h });
    }

    pub fn parseRef(s: []const u8) ?u64 {
        var t = std.mem.trim(u8, s, " \t");
        if (t.len > 0 and (t[0] == 'e' or t[0] == '@')) t = t[1..];
        if (t.len == 0 or t.len > 16) return null;
        return std.fmt.parseInt(u64, t, 16) catch null;
    }

    fn writeHit(s: *Session, w: *BufWriter, hit: resolve.Hit, extra: bool) void {
        const d = s.desk;
        const e = d.elem(hit.slot).?;
        w.print("ref=e{x} role={s} label=", .{ hit.ref, resolve_role(e.role) });
        w.quoted(e.label[0..e.label_len]);
        if (e.value_len > 0 and e.flags & abi.AxFlag.secure == 0) {
            w.raw(" value=");
            w.quoted(e.value[0..e.value_len]);
        }
        w.raw(" rect=");
        writeRect(w, e.frame);
        const wn = d.win(hit.win).?;
        w.print(" win={d} app={s}", .{ hit.win, wn.app[0..wn.app_len] });
        if (extra) {
            var nb: [96]u8 = undefined;
            w.print(" score={d} actions={s}", .{ hit.score, resolve.actionNames(resolve.actionsFor(d, hit.slot), &nb) });
            if (e.flags & abi.AxFlag.enabled == 0) w.raw(" disabled");
            if (e.flags & abi.AxFlag.secure != 0) w.raw(" secure");
            const risk = policy.classifyRisk(e.label[0..e.label_len], abi.ActionKind.click, e.flags & abi.AxFlag.secure != 0);
            if (risk >= 2) w.raw(" consequential");
        }
    }

    fn resolve_role(role: u32) []const u8 {
        const n = elements.Store.roleName(role);
        return if (n.len == 0) "other" else n;
    }

    /// Execute one text command; the result is written to `out` (always newline-terminated lines). Returns the length.
    /// `frame` is optional live pixels for visual evidence.
    pub fn exec(s: *Session, now: u64, line_in: []const u8, out: []u8) usize {
        s.n.commands += 1;
        var w: BufWriter = .{ .buf = out };
        const line = std.mem.trim(u8, line_in, " \t\r\n");
        const sp = std.mem.indexOfAny(u8, line, " \t") orelse line.len;
        const verb = line[0..sp];
        const rest = std.mem.trim(u8, line[sp..], " \t");
        const d = s.desk;
        if (policy.eqlIgnoreCase(verb, "help")) {
            w.raw(help_text);
            w.raw("\n");
        } else if (policy.eqlIgnoreCase(verb, "map") or policy.eqlIgnoreCase(verb, "context")) {
            var o: resolve.CtxOpts = .{ .now = now };
            var it = std.mem.tokenizeAny(u8, rest, " \t");
            while (it.next()) |t| {
                if (std.mem.startsWith(u8, t, "since=")) {
                    o.since = std.fmt.parseInt(u64, t[6..], 10) catch 0;
                } else if (t.len > 1 and t[0] == 'w') {
                    o.only_win = std.fmt.parseInt(u16, t[1..], 10) catch desk_mod.no_win;
                } else if (std.mem.eql(u8, t, "interactive")) {
                    o.text = false;
                }
            }
            resolve.contextText(d, o, &w);
        } else if (policy.eqlIgnoreCase(verb, "windows")) {
            for (d.wins, 0..) |*wn, i| {
                if (!wn.live) continue;
                w.print("w{d} id={d} pid={d} app={s} z={d} vis={d}% rect=", .{ i, wn.id, wn.pid, wn.app[0..wn.app_len], wn.z, wn.vis_pm / 10 });
                writeRect(&w, wn.bounds);
                w.raw(" title=");
                w.quoted(wn.title[0..wn.title_len]);
                if (d.focus_win == i) w.raw(" focus");
                w.print(" elements={d}\n", .{wn.n_nodes});
            }
        } else if (policy.eqlIgnoreCase(verb, "find")) {
            const q = resolve.parseQuery(rest);
            if (q.bad) {
                w.raw("err bad-query\n");
            } else {
                var hits: [12]resolve.Hit = undefined;
                const n = resolve.runQuery(d, &q, &hits);
                w.print("matches={d} seq={d}\n", .{ n, d.seq });
                for (hits[0..n]) |h| {
                    s.writeHit(&w, h, true);
                    w.raw("\n");
                }
            }
        } else if (policy.eqlIgnoreCase(verb, "resolve")) {
            const q = resolve.parseQuery(rest);
            if (q.bad) {
                w.raw("err bad-query\n");
            } else {
                const a = resolve.resolveQuery(d, &q);
                switch (a.status) {
                    .exact => s.n.exact += 1,
                    .likely => s.n.likely += 1,
                    .ambiguous => s.n.ambiguous += 1,
                    .missing => s.n.missing += 1,
                    .suspect => s.n.suspect += 1,
                }
                w.print("status={s} seq={d}", .{ @tagName(a.status), d.seq });
                if (a.status == .exact or a.status == .likely) {
                    w.raw(" ");
                    var h = a.hit;
                    h.ref = d.makeRef(h.slot);
                    s.writeHit(&w, h, true);
                } else if (a.status == .ambiguous) {
                    w.print(" candidates={d}\n", .{a.n});
                    var hits: [8]resolve.Hit = undefined;
                    const n = resolve.runQuery(d, &q, &hits);
                    for (hits[0..n], 0..) |h, i| {
                        w.print("  #{d} ", .{i + 1});
                        s.writeHit(&w, h, false);
                        w.raw("\n");
                    }
                    return w.len;
                }
                w.raw("\n");
            }
        } else if (policy.eqlIgnoreCase(verb, "ref")) {
            const r = parseRef(rest) orelse {
                w.raw("err bad-ref\n");
                return w.len;
            };
            const c = d.checkRef(r);
            if (c.state != .ok) s.n.stale_refs_rejected += 1;
            w.print("state={s}", .{@tagName(c.state)});
            if (c.state == .ok or c.state == .moved or c.state == .window_moved or c.state == .relabeled) {
                const e = d.elem(c.slot).?;
                w.raw(" rect=");
                writeRect(&w, e.frame);
                w.print(" id={d}", .{e.id});
            }
            w.raw("\n");
        } else if (policy.eqlIgnoreCase(verb, "actions")) {
            var slot: ?u32 = null;
            if (parseRef(rest)) |r| {
                const c = d.checkRef(r);
                if (c.state == .ok or c.state == .moved or c.state == .window_moved) slot = c.slot;
            }
            if (slot == null) {
                const q = resolve.parseQuery(rest);
                if (!q.bad) {
                    const a = resolve.resolveQuery(d, &q);
                    if (a.status == .exact or a.status == .likely) slot = a.hit.slot;
                }
            }
            if (slot) |sl| {
                var nb: [96]u8 = undefined;
                w.print("actions={s}\n", .{resolve.actionNames(resolve.actionsFor(d, sl), &nb)});
            } else w.raw("err no-unique-target\n");
        } else if (policy.eqlIgnoreCase(verb, "plan")) {
            var req: observe.Request = .{ .now = now, .since_seq = d.seq, .since_dmg = d.dmg_ctr };
            var it = std.mem.tokenizeAny(u8, rest, " \t");
            while (it.next()) |t| {
                if (std.mem.startsWith(u8, t, "goal=")) {
                    const g = t[5..];
                    req.goal = if (std.mem.eql(u8, g, "read")) .read_state else if (std.mem.eql(u8, g, "visual")) .visual else if (std.mem.eql(u8, g, "verify")) .verify_target else .changed;
                } else if (std.mem.startsWith(u8, t, "since=")) {
                    req.since_seq = std.fmt.parseInt(u64, t[6..], 10) catch d.seq;
                } else if (std.mem.startsWith(u8, t, "dmg=")) {
                    req.since_dmg = std.fmt.parseInt(u64, t[4..], 10) catch d.dmg_ctr;
                } else if (std.mem.startsWith(u8, t, "ref=")) {
                    if (parseRef(t[4..])) |r| {
                        const c = d.checkRef(r);
                        if (c.state != .gone and c.state != .invalid) req.target_slot = c.slot;
                    }
                }
            }
            const p = observe.plan(d, req);
            w.print("level={s} reason={s} changed={d} capture_px={d} rects={d} dmg={d} seq={d}", .{ @tagName(p.level), @tagName(p.reason), p.changed_elements, p.capture_px, p.n_rects, d.dmg_ctr, d.seq });
            for (p.rects[0..p.n_rects]) |r| {
                w.raw(" crop=");
                writeRect(&w, r);
            }
            if (p.check_rect) |r| {
                w.raw(" pixel_check=");
                writeRect(&w, r);
            }
            w.raw("\n");
        } else if (policy.eqlIgnoreCase(verb, "cond")) {
            if (observe.parseCond(rest)) |c| {
                const ev = observe.evalCond(d, &c, now);
                w.print("met={s}", .{if (ev.met) "yes" else "no"});
                if (ev.ref != 0) w.print(" ref=e{x}", .{ev.ref});
                w.raw("\n");
            } else w.raw("err bad-condition\n");
        } else if (policy.eqlIgnoreCase(verb, "proc")) {
            s.procCmd(rest, &w);
        } else if (policy.eqlIgnoreCase(verb, "stats")) {
            const st = d.stats;
            w.print("seq={d} windows={d} elements={d} ax_upserts={d} ax_unchanged={d} damage_events={d} node_damage_hits={d} fingerprints={d} refs_issued={d} refs_stale={d} cmds={d} exact={d} likely={d} ambiguous={d} missing={d} suspect={d} stale_refs_rejected={d} procs={d} proc_runs={d} proc_ok={d} proc_refused={d} proc_unverified={d} memory={d}\n", .{
                d.seq,            countWins(d),        d.store.count, st.ax_upserts, st.ax_unchanged, st.damage_events, st.node_damage_hits,     st.fp_computed,  st.refs_issued, st.refs_stale,
                s.n.commands,     s.n.exact,           s.n.likely,    s.n.ambiguous, s.n.missing,     s.n.suspect,      s.n.stale_refs_rejected, s.store.count(), s.n.proc_runs,  s.n.proc_ok,
                s.n.proc_refused, s.n.proc_unverified, s.mem_size,
            });
        } else {
            w.raw("err unrecognized (not a deterministic command; escalate to a model)\n");
        }
        if (w.overflow) {
            const msg = "\n...truncated\n";
            const at = if (out.len >= msg.len) out.len - msg.len else 0;
            @memcpy(out[at..][0..@min(msg.len, out.len)], msg[0..@min(msg.len, out.len)]);
            return out.len;
        }
        return w.len;
    }

    fn countWins(d: *const Desk) u32 {
        var n: u32 = 0;
        for (d.wins) |*w| n += @intFromBool(w.live);
        return n;
    }

    fn procCmd(s: *Session, rest: []const u8, w: *BufWriter) void {
        const sp = std.mem.indexOfAny(u8, rest, " \t") orelse rest.len;
        const sub = rest[0..sp];
        const arg = std.mem.trim(u8, rest[sp..], " \t");
        if (sub.len == 0 or std.mem.eql(u8, sub, "list")) {
            var n: u32 = 0;
            for (s.store.procs) |*p| {
                if (!p.used) continue;
                n += 1;
                w.print("{s} app={s} steps={d} params=", .{ p.nameSlice(), p.app[0..p.app_len], p.n_steps });
                for (0..p.n_params) |i| {
                    if (i > 0) w.raw(",");
                    w.raw(p.paramName(i));
                }
                w.print(" state={s} trusted={s} ok={d} fail={d} unverified={d}\n", .{ @tagName(p.state), if (p.trusted) "yes" else "no", p.successes, p.failures, p.unverified });
            }
            if (n == 0) w.raw("no procedures\n");
        } else if (std.mem.eql(u8, sub, "info")) {
            const i = s.store.find(arg) orelse {
                w.raw("err unknown-procedure\n");
                return;
            };
            const p = &s.store.procs[i];
            w.print("{s} app={s} compat={d}% state={s} steps={d}\n", .{ p.nameSlice(), p.app[0..p.app_len], procedure.compatibility(s.desk, p), @tagName(p.state), p.n_steps });
            for (p.steps[0..p.n_steps], 0..) |*st, k| {
                w.print("  {d}. {s} ", .{ k + 1, @tagName(st.kind) });
                if (st.kind == .key) w.print("key={d}", .{st.key}) else {
                    w.raw("target=");
                    w.quoted(if (labelShown(st.anchor.role)) st.anchor.label[0..st.anchor.label_len] else "<hidden>");
                    w.print(" role={d}", .{st.anchor.role});
                }
                if (st.param != 0) w.print(" param={s}", .{p.paramName(st.param - 1)});
                w.print(" expect={s}{s}\n", .{ @tagName(st.expect), if (st.consequential) " CONFIRM" else "" });
            }
        } else if (std.mem.eql(u8, sub, "drop")) {
            w.raw(if (s.store.remove(arg)) "dropped\n" else "err unknown-procedure\n");
        } else w.raw("err unknown-proc-subcommand\n");
    }

    fn labelShown(role: u8) bool {
        return switch (role) {
            2, 6, 7, 8, 9, 10, 13 => true,
            else => false,
        };
    }
};

fn rolesNeverUsed() void {}

// ------------------------------------------------------------------------------------------------ tests

const testing = std.testing;

fn testSession() !struct { mem: []align(64) u8, s: *Session } {
    const cfg: Config = .{};
    const l = Session.layout(cfg).?;
    const mem = try testing.allocator.alignedAlloc(u8, .@"64", l.total);
    return .{ .mem = mem, .s = try Session.create(cfg, mem, null) };
}

test "session memory is bounded and the command interpreter is deterministic" {
    const t = try testSession();
    defer testing.allocator.free(t.mem);
    const s = t.s;
    const d = s.desk;
    const w = d.updateWindow(0, .{ .window_id = 3, .pid = 2, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 0, .y = 0, .w = 400, .h = 300 } }, "Notes", "notes").?;
    d.beginSnapshot(w);
    _ = d.upsert(0, w, desk_mod.testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = 0, .y = 0, .w = 400, .h = 300 }, "Notes", ""));
    _ = d.upsert(0, w, desk_mod.testUp(2, 1, 2, abi.AxFlag.enabled, .{ .x = 10, .y = 10, .w = 60, .h = 24 }, "Save", ""));
    _ = d.upsert(0, w, desk_mod.testUp(3, 1, 2, abi.AxFlag.enabled, .{ .x = 80, .y = 10, .w = 60, .h = 24 }, "Delete all", ""));
    _ = d.upsert(0, w, desk_mod.testUp(4, 1, 4, abi.AxFlag.enabled | abi.AxFlag.editable, .{ .x = 10, .y = 50, .w = 380, .h = 200 }, "Body", "hello"));
    d.endSnapshot(0, w);
    var out: [2048]u8 = undefined;
    var n = s.exec(1000, "resolve button Save", &out);
    try testing.expect(std.mem.indexOf(u8, out[0..n], "status=exact") != null);
    try testing.expect(std.mem.indexOf(u8, out[0..n], "actions=press,click_at") != null);
    // consequential labels are flagged
    n = s.exec(1000, "find Delete", &out);
    try testing.expect(std.mem.indexOf(u8, out[0..n], "consequential") != null);
    // refs from `resolve` are valid until the desk changes
    n = s.exec(1000, "resolve button Save", &out);
    const at = std.mem.indexOf(u8, out[0..n], "ref=e").? + 5;
    const end = std.mem.indexOfScalarPos(u8, out[0..n], at, ' ').?;
    var cmd: [64]u8 = undefined;
    const rc = std.fmt.bufPrint(&cmd, "ref {s}", .{out[at..end]}) catch unreachable;
    n = s.exec(1000, rc, &out);
    try testing.expect(std.mem.indexOf(u8, out[0..n], "state=ok") != null);
    d.beginSnapshot(w);
    _ = d.upsert(2000, w, desk_mod.testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = 0, .y = 0, .w = 400, .h = 300 }, "Notes", ""));
    _ = d.upsert(2000, w, desk_mod.testUp(2, 1, 2, abi.AxFlag.enabled, .{ .x = 30, .y = 10, .w = 60, .h = 24 }, "Save", ""));
    d.endSnapshot(2000, w);
    n = s.exec(2000, rc, &out);
    try testing.expect(std.mem.indexOf(u8, out[0..n], "state=moved") != null);
    // natural language is not deterministic grammar
    n = s.exec(2000, "please save my document and then close", &out);
    try testing.expect(std.mem.indexOf(u8, out[0..n], "err unrecognized") != null);
    n = s.exec(2000, "map", &out);
    try testing.expect(std.mem.indexOf(u8, out[0..n], "\"Notes\"") != null);
    // tiny output buffer is safe
    var tiny: [16]u8 = undefined;
    _ = s.exec(2000, "map", &tiny);
    n = s.exec(2000, "stats", &out);
    try testing.expect(std.mem.indexOf(u8, out[0..n], "stale_refs_rejected=") != null);
}
