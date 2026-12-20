//! Capture and accessibility glue: observations, AX snapshots, window sync and desk feeds.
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

// ---------------------------------------------------------------------------------------- capture glue

pub fn setCapture(rt: *Runtime, interval: u64) void {
    rt.cap_mutex.lock();
    rt.cap_interval = interval;
    rt.cap_cond.broadcast();
    rt.cap_mutex.unlock();
}

pub fn requestObservation(rt: *Runtime) void {
    const op_id = rt.tracker.nextOpId();
    rt.obs_waiting = true;
    rt.obs_op_id = op_id;
    rt.obs_task_id = rt.tracker.task_id;
    rt.obs_gen = rt.agent.gen;
    rt.kickMonitor(); // fresh window positions for redaction and the map before the frame settles
    rt.cap_mutex.lock();
    rt.cap_obs_req +%= 1;
    rt.cap_obs_op_id = op_id;
    rt.cap_cond.broadcast();
    rt.cap_mutex.unlock();
}

pub fn onFrame(rt: *Runtime, m: *const Msg) void {
    // Damage first, so the world sequence reflects this frame before anything is planned against it.
    if (m.n_rects > 0) {
        var ev: abi.Event = .{ .kind = abi.Ev.frame, .u = .{ .frame = .{ .status = abi.FrameStatus.complete, .n_rects = m.n_rects, .rects = &m.rects } } };
        ev.u.frame.rects = &m.rects;
        rt.feedOne(ev);
    }
    rt.bumpStats("captures", 1);
    const now = sync.now();
    if (m.flag and rt.obs_waiting) { // observation frame
        if (m.op_id != 0 and m.op_id != rt.obs_op_id) return;
        if (!rt.tracker.matchesTask(rt.obs_task_id, rt.obs_gen)) {
            rt.obs_waiting = false;
            return;
        }
        rt.obs_waiting = false;
        rt.bumpStats("observations", 1);
        rt.setStat("last_obs_ns", m.b);
        rt.cap_mutex.lock();
        const jlen = rt.obs_jpeg_len;
        rt.cap_mutex.unlock();
        rt.setStat("last_obs_bytes", jlen);
        if (jlen == 0) {
            rt.emit(.error_, 0, "Screenshot failed (Screen Recording permission?)");
            rt.agent.stop(now);
            return;
        }
        rt.agent.observed(now, rt.engine.seq);
    }
    if (m.a == 2 and rt.awaiting_preflight and m.len == 0) { // pre-action pixel check frame
        if (m.op_id != 0 and m.op_id != rt.preflight_seq) return;
        if (!rt.tracker.matchesTask(rt.preflight_task_id, rt.preflight_gen)) {
            rt.cancelPreflight();
            return;
        }
        rt.flushProposals();
    }
    if (m.a == 3 and rt.awaiting_preflight) { // the capture for the pixel check failed: nothing was checked
        if (m.op_id != 0 and m.op_id != rt.preflight_seq) return;
        if (!rt.tracker.matchesTask(rt.preflight_task_id, rt.preflight_gen)) {
            rt.cancelPreflight();
            return;
        }
        rt.rejectPreflight();
    }
}

// ---------------------------------------------------------------------------------------- accessibility glue

pub fn requestAx(rt: *Runtime) void {
    if (rt.ax_pending) return;
    rt.ax_pending = true;
    if (!rt.ax_q.push(.snapshot)) rt.ax_pending = false;
}

/// The snapshot the decision thread last applied (the one the engine mirror reflects). The AX worker never writes
/// the held slot, so decision-thread readers stay valid however many newer snapshots the worker publishes meanwhile;
/// the newest published slot (`ax_copy_ready`) is not protected and may be reused after two further publications.
pub fn lastAxIndex(rt: *Runtime) usize {
    rt.ax_mutex.lock();
    defer rt.ax_mutex.unlock();
    return rt.ax_copy_held;
}

/// Mirror one (or multi-window) accessibility snapshot into the local map (decision thread).
pub fn deskFeedAx(rt: *Runtime, c: *const AxCopy) void {
    if (c.n == 0) return;
    const now = sync.now();
    rt.desk_mu.lock();
    defer rt.desk_mu.unlock();
    const d = rt.desk_s.desk;
    if (c.n_wins > 0) {
        for (c.wins[0..c.n_wins], 0..) |*aw, wi| {
            if (aw.window_id == 0 or aw.node_count == 0) continue;
            const p0 = rt.display.toModel(@floatFromInt(aw.x), @floatFromInt(aw.y));
            const s0 = rt.display.toModelLen(@floatFromInt(aw.w), @floatFromInt(aw.h));
            const ws: abi.WindowState = .{
                .window_id = aw.window_id,
                .pid = aw.pid,
                .flags = abi.WindowFlag.visible,
                .bounds = .{ .x = p0[0], .y = p0[1], .w = s0[0], .h = s0[1] },
            };
            const slot = d.updateWindow(now, ws, aw.title[0..aw.title_len], aw.app[0..aw.app_len]) orelse continue;
            if (aw.active != 0) d.setFocus(aw.window_id);
            d.beginSnapshot(slot);
            if (aw.node_start < c.n) {
                const end = @min(aw.node_start +| aw.node_count, @as(u32, @intCast(c.n)));
                for (c.nodes[aw.node_start..end]) |*nd| {
                    if (nd.win_idx != wi) continue;
                    _ = d.upsert(now, slot, .{ .id = nd.id, .parent = nd.parent, .role = nd.role, .flags = nd.flags, .frame = nd.rect, .label = .{ .ptr = &nd.label, .len = nd.label_len }, .value = .{ .ptr = &nd.value, .len = nd.value_len } });
                }
            }
            d.endSnapshot(now, slot);
        }
    } else if (c.window_id != 0) {
        const ws: abi.WindowState = .{ .window_id = c.window_id, .pid = c.pid, .flags = abi.WindowFlag.visible, .bounds = c.nodes[0].rect };
        const slot = d.updateWindow(now, ws, c.title[0..c.title_len], c.app[0..c.app_len]) orelse return;
        d.beginSnapshot(slot);
        for (c.nodes[0..c.n]) |*nd| {
            _ = d.upsert(now, slot, .{ .id = nd.id, .parent = nd.parent, .role = nd.role, .flags = nd.flags, .frame = nd.rect, .label = .{ .ptr = &nd.label, .len = nd.label_len }, .value = .{ .ptr = &nd.value, .len = nd.value_len } });
        }
        d.endSnapshot(now, slot);
    }
    _ = d.expire(now, 30 * std.time.ns_per_s);
    // Drop windows whose process exited.
    for (d.wins, 0..) |*wn, i| {
        if (!wn.live or wn.pid <= 0 or wn.pid == c.pid) continue;
        if (std.c.kill(wn.pid, @as(std.c.SIG, @fromBackingInt(@intCast(0)))) != 0 and std.posix.errno(-1) == .SRCH) d.closeWindow(@intCast(i));
    }
}

/// Decision thread: apply live X11 window lifecycle, geometry, focus, and stacking updates to Engine and Desk.
pub fn applyWindowSync(rt: *Runtime) void {
    var wins: [32]mac.OdlWinInfo = undefined;
    var n_wins: usize = 0;
    var active_id: u64 = 0;
    var complete = false;
    {
        rt.mon_mutex.lock();
        n_wins = rt.mon_n_wins;
        @memcpy(wins[0..n_wins], rt.mon_wins[0..n_wins]);
        active_id = rt.mon_active_win;
        complete = rt.mon_list_complete;
        rt.mon_mutex.unlock();
    }
    const now = sync.now();
    var stack_ids: [32]u64 = undefined;
    var active_pid: i32 = 0;
    {
        rt.desk_mu.lock();
        defer rt.desk_mu.unlock();
        const d = rt.desk_s.desk;
        // Close windows absent from X11 _NET_CLIENT_LIST only when enumeration completed without truncation.
        if (complete) {
            for (d.wins, 0..) |*wn, wi| {
                if (!wn.live) continue;
                var still_alive = false;
                for (wins[0..n_wins]) |*xw| {
                    if (xw.window_id == wn.id) {
                        still_alive = true;
                        break;
                    }
                }
                if (!still_alive) {
                    const closed_id = wn.id;
                    const closed_pid = wn.pid;
                    d.closeWindow(@intCast(wi));
                    rt.feedOne(.{ .kind = abi.Ev.window_state, .u = .{ .window_state = .{
                        .window_id = closed_id,
                        .pid = closed_pid,
                        .flags = abi.WindowFlag.closed,
                    } } });
                }
            }
        }
        for (wins[0..n_wins], 0..) |*xw, i| {
            stack_ids[i] = xw.window_id;
            if (xw.window_id == active_id) active_pid = xw.pid;
            const p0 = rt.display.toModel(@floatFromInt(xw.x), @floatFromInt(xw.y));
            const s0 = rt.display.toModelLen(@floatFromInt(xw.w), @floatFromInt(xw.h));
            const ws: abi.WindowState = .{
                .window_id = xw.window_id,
                .pid = xw.pid,
                .flags = abi.WindowFlag.visible,
                .bounds = .{ .x = p0[0], .y = p0[1], .w = s0[0], .h = s0[1] },
            };
            _ = d.updateWindow(now, ws, xw.title[0..xw.title_len], xw.app[0..xw.app_len]);
            rt.feedOne(.{ .kind = abi.Ev.window_state, .u = .{ .window_state = ws } });
        }
        if (n_wins > 0) d.setStacking(stack_ids[0..n_wins]);
        if (active_id != 0) {
            d.setFocus(active_id);
            rt.mon_last_active_win = active_id;
            rt.feedOne(.{ .kind = abi.Ev.focus, .u = .{ .focus = .{ .pid = active_pid, .window_id = active_id } } });
        } else if (complete and rt.mon_last_active_win != 0) {
            rt.mon_last_active_win = 0;
            d.setFocus(0);
            rt.feedOne(.{ .kind = abi.Ev.focus, .u = .{ .focus = .{ .pid = 0, .window_id = 0 } } });
        }
    }
}

/// Polling window monitors (macOS) list windows now and return to their fastest interval: the map is about to
/// be used, or an action may have changed the windows. Thread-safe and O(1); event-driven monitors lack it.
pub fn kickMonitor(rt: *Runtime) void {
    if (@hasDecl(mac.Monitor, "kick")) rt.mon.kick();
}

/// Ask the AX worker for a fresh snapshot and wait (bounded) until the map has absorbed it.
pub fn deskRefresh(rt: *Runtime, timeout_ms: u32) bool {
    return deskRefreshGen(rt, timeout_ms, null);
}

/// Like `deskRefresh`, but returns false at once when the cancellation generation is no longer `expected_gen`, so a Stop
/// or takeover is never delayed by a pending refresh.
pub fn deskRefreshGen(rt: *Runtime, timeout_ms: u32, expected_gen: ?u32) bool {
    rt.kickMonitor();
    const want = rt.ax_req_seq.fetchAdd(1, .acq_rel) + 1;
    if (!rt.ax_q.push(.snapshot)) return false;
    const t0 = sync.now();
    while (rt.ax_applied.load(.acquire) < want) {
        if (!rt.running.load(.acquire)) return false;
        if (expected_gen) |g| if (moonwake.moonwake_current_gen(rt.engine) != g) return false;
        if (sync.now() -| t0 > @as(u64, timeout_ms) *| std.time.ns_per_ms) return false;
        sync.sleepNs(2 * std.time.ns_per_ms);
    }
    return true;
}

/// Select which window the accessibility worker snapshots next (title substring; empty = the active window).
pub fn deskSetTarget(rt: *Runtime, title: []const u8) void {
    rt.desk_mu.lock();
    rt.desk_s.desk.dropAll();
    rt.desk_mu.unlock();
    rt.ax_target_mu.lock();
    const t = &rt.ax_target;
    const n = @min(title.len, t.title.len);
    @memcpy(t.title[0..n], title[0..n]);
    t.len = @intCast(n);
    t.seq +%= 1;
    rt.ax_target_mu.unlock();
}

/// Run one deterministic desk command (thread-safe). Returns bytes written to `out`.
pub fn deskExec(rt: *Runtime, line: []const u8, out: []u8) usize {
    rt.desk_mu.lock();
    defer rt.desk_mu.unlock();
    return rt.desk_s.exec(sync.now(), line, out);
}

/// Capture thread: apply damage to the map and refresh a bounded number of fingerprints from the fresh frame.
pub fn deskFrame(rt: *Runtime, rects: []const abi.Rect) void {
    rt.desk_mu.lock();
    defer rt.desk_mu.unlock();
    const d = rt.desk_s.desk;
    d.damageRects(sync.now(), rects);
    if (rt.cap.frames > 0) {
        const fr: moonwake.vision.Frame = .{ .px = rt.cap.current(), .w = rt.display.model_w, .h = rt.display.model_h, .stride = rt.cap.stride };
        _ = d.pixels(fr);
    }
}

/// Monitor thread: mark damage rectangles only without reading the capture worker's frame buffers.
pub fn deskDamageOnly(rt: *Runtime, rects: []const abi.Rect) void {
    rt.desk_mu.lock();
    defer rt.desk_mu.unlock();
    rt.desk_s.desk.damageRects(sync.now(), rects);
}

pub fn applyAx(rt: *Runtime) void {
    rt.ax_pending = false;
    rt.ax_mutex.lock();
    const idx = rt.ax_copy_ready;
    rt.ax_copy_held = idx;
    rt.ax_mutex.unlock();
    const c = &rt.ax_copy[idx];
    var evs: [64]abi.Event = undefined;
    var n: usize = 0;
    // Focus binding: when the monitor knows the active window (X11), it is the authoritative focus source, so a
    // background title-filtered AX snapshot does not clobber real focus. Otherwise (macOS, no monitor) focus
    // comes from the PAL's focus report, which is independent of the snapshotted target.
    if (!(rt.mon.active() and rt.mon.ownsFocus())) {
        evs[n] = .{ .kind = abi.Ev.focus, .u = .{ .focus = .{ .pid = c.focus_pid, .window_id = c.focus_window_id } } };
        n += 1;
    }
    // Track window geometry in the core for window-relative cursor transforms & contradictory-AX validation.
    if (c.n_wins > 0) {
        for (c.wins[0..c.n_wins]) |*aw| {
            if (aw.window_id == 0) continue;
            const p0 = rt.display.toModel(@floatFromInt(aw.x), @floatFromInt(aw.y));
            const s0 = rt.display.toModelLen(@floatFromInt(aw.w), @floatFromInt(aw.h));
            evs[n] = .{ .kind = abi.Ev.window_state, .u = .{ .window_state = .{
                .window_id = aw.window_id,
                .pid = aw.pid,
                .flags = abi.WindowFlag.visible,
                .bounds = .{ .x = p0[0], .y = p0[1], .w = s0[0], .h = s0[1] },
            } } };
            n += 1;
            if (n == evs.len) {
                var acc: u32 = 0;
                _ = rt.engine.feed(sync.now(), evs[0..n], &acc);
                n = 0;
            }
        }
    } else if (c.window_id != 0 and c.n > 0) {
        evs[n] = .{ .kind = abi.Ev.window_state, .u = .{ .window_state = .{
            .window_id = c.window_id,
            .pid = c.pid,
            .flags = abi.WindowFlag.visible,
            .bounds = c.nodes[0].rect,
        } } };
        n += 1;
    }
    var seen = &rt.ax_seen;
    seen.clearRetainingCapacity();
    for (c.nodes[0..c.n]) |*nd| {
        seen.putAssumeCapacity(nd.id, {});
        evs[n] = .{ .kind = abi.Ev.ax_upsert, .u = .{ .ax = .{
            .id = nd.id,
            .parent = nd.parent,
            .role = nd.role,
            .flags = nd.flags,
            .frame = nd.rect,
            .label = .{ .ptr = &nd.label, .len = nd.label_len },
            .value = .{ .ptr = &nd.value, .len = nd.value_len },
        } } };
        n += 1;
        if (n == evs.len) {
            var acc: u32 = 0;
            _ = rt.engine.feed(sync.now(), evs[0..n], &acc);
            n = 0;
        }
    }
    // Remove elements that disappeared since the last snapshot.
    var it = rt.ax_ids.keyIterator();
    while (it.next()) |id| {
        if (seen.contains(id.*)) continue;
        evs[n] = .{ .kind = abi.Ev.ax_remove, .u = .{ .ax_id = .{ .id = id.* } } };
        n += 1;
        if (n == evs.len) {
            var acc: u32 = 0;
            _ = rt.engine.feed(sync.now(), evs[0..n], &acc);
            n = 0;
        }
    }
    if (n > 0) {
        var acc: u32 = 0;
        _ = rt.engine.feed(sync.now(), evs[0..n], &acc);
    }
    rt.deskFeedAx(c);
    var cur = rt.ax_applied.load(.acquire);
    while (c.req_seq > cur) {
        cur = rt.ax_applied.cmpxchgWeak(cur, c.req_seq, .acq_rel, .acquire) orelse break;
    }
    std.mem.swap(std.AutoHashMapUnmanaged(u64, void), &rt.ax_ids, &rt.ax_seen);
    rt.ax_fresh_seq = rt.engine.seq;
    if (rt.local.active and rt.local.waiting_ax) {
        if (rt.local.gen != moonwake.moonwake_current_gen(rt.engine)) {
            rt.finishLocalOutcome(.stopped, "Stopped.");
        } else {
            rt.resolveLocal();
        }
    }
}
