//! Bounded worker threads: monitor, capture, accessibility, input, aux and confirmation.
const std = @import("std");
const moonwake = @import("moonwake");
const sync = @import("sync.zig");
const mac = @import("platform.zig");
const app_launch = @import("app_launch.zig");
const runtime = @import("runtime.zig");
const runtime_redact = @import("runtime_redact.zig");

const abi = moonwake.abi;
const Runtime = runtime.Runtime;
const Msg = runtime.Msg;

// ============================================================================================ workers

pub fn monitorLoop(rt: *Runtime) void {
    var raw_rects: [16]mac.OdlRect = undefined;
    var wins_buf: [32]mac.OdlWinInfo = undefined;
    // Initial window list sync on startup.
    {
        var act_id: u64 = 0;
        var complete = false;
        const nw = rt.mon.listWindows(&wins_buf, &act_id, &complete);
        if (nw > 0 or complete) {
            rt.mon_mutex.lock();
            rt.mon_n_wins = nw;
            @memcpy(rt.mon_wins[0..nw], wins_buf[0..nw]);
            rt.mon_active_win = act_id;
            rt.mon_list_complete = complete;
            rt.mon_mutex.unlock();
            rt.post(.{ .kind = .window_sync });
        }
    }
    while (rt.running.load(.acquire)) {
        const ev = rt.mon.poll(100, &raw_rects);
        if (!rt.running.load(.acquire)) break;
        if (ev.n_rects > 0) {
            var m: Msg = .{ .kind = .frame };
            const cnt = @min(ev.n_rects, m.rects.len);
            for (0..cnt) |i| {
                const p = rt.display.toModel(@floatFromInt(raw_rects[i].x), @floatFromInt(raw_rects[i].y));
                const s = rt.display.toModelLen(@floatFromInt(raw_rects[i].w), @floatFromInt(raw_rects[i].h));
                m.rects[i] = .{ .x = p[0], .y = p[1], .w = @max(1, s[0]), .h = @max(1, s[1]) };
            }
            m.n_rects = @intCast(cnt);
            rt.deskDamageOnly(m.rects[0..cnt]);
            rt.post(m);
        }
        if (ev.win_changed) {
            var act_id: u64 = 0;
            var complete = false;
            const nw = rt.mon.listWindows(&wins_buf, &act_id, &complete);
            rt.mon_mutex.lock();
            rt.mon_n_wins = nw;
            @memcpy(rt.mon_wins[0..nw], wins_buf[0..nw]);
            rt.mon_active_win = act_id;
            rt.mon_list_complete = complete;
            rt.mon_mutex.unlock();
            rt.post(.{ .kind = .window_sync });
        }
    }
}

pub fn captureLoop(rt: *Runtime) void {
    var settle_start: u64 = 0;
    var last_change: u64 = 0;
    var obs_active: u32 = 0;
    var stable_frames: u32 = 0;
    var delivered_frames: u64 = 0;
    while (rt.running.load(.acquire)) {
        rt.cap_mutex.lock();
        var interval = rt.cap_interval;
        var want_obs = rt.cap_obs_req != rt.cap_obs_done;
        var want_pre = rt.cap_preflight_req != rt.cap_preflight_done;
        var want_shot = rt.cap_shot_req != rt.cap_shot_done;
        if (interval == 0 and !want_obs and !want_pre and !want_shot) {
            if (@hasDecl(mac.Capturer, "idle")) rt.cap.idle(); // stop the capture stream while nobody needs frames
            rt.cap_cond.wait(&rt.cap_mutex); // zero idle work: no capture without a consumer
            rt.cap_mutex.unlock();
            continue;
        }
        const period: u64 = if (want_obs or want_pre or want_shot) 30 * std.time.ns_per_ms else @max(interval, 30 * std.time.ns_per_ms);
        const next = rt.cap.last_capture_ns + period;
        if (!want_pre and !want_shot and sync.now() < next) {
            rt.cap_cond.waitUntil(&rt.cap_mutex, next);
            rt.cap_mutex.unlock();
            continue;
        }
        const obs_req = rt.cap_obs_req;
        const obs_op = rt.cap_obs_op_id;
        const pre_req = rt.cap_preflight_req;
        const shot_req = rt.cap_shot_req;
        rt.cap_mutex.unlock();
        if (!rt.running.load(.acquire)) break;

        const t0 = sync.now();
        if (rt.opts.simulate) rt.cap.synthetic(rt.sim_version.load(.acquire)) else rt.cap.capture() catch {
            // Complete pending waiters so neither observation, preflight nor screenshot hangs on capture failure.
            if (want_obs or want_pre or want_shot) {
                rt.cap_mutex.lock();
                if (want_obs) {
                    rt.obs_jpeg_len = 0;
                    rt.cap_obs_done = obs_req;
                }
                if (want_pre) rt.cap_preflight_done = pre_req;
                if (want_shot) {
                    rt.shot_jpeg_len = 0;
                    rt.cap_shot_done = shot_req;
                    rt.cap_cond.broadcast();
                }
                rt.cap_mutex.unlock();
                if (want_obs) rt.post(.{ .kind = .frame, .flag = true, .op_id = obs_op });
                // No pixel check was made: report a failed preflight (a = 3), never a completed one.
                if (want_pre) postPreflight(rt, .{ .kind = .frame, .a = 3, .op_id = pre_req });
            }
            sync.sleepNs(100 * std.time.ns_per_ms);
            continue;
        };
        var m: Msg = .{ .kind = .frame };
        const w = rt.display.model_w;
        const h = rt.display.model_h;
        if (want_pre) {
            // Pre-action pixel check: compare with the frame the model planned on (only if populated).
            if (rt.have_obs_frame) {
                const nd = moonwake.framediff.diffTiles(rt.obs_frame, rt.cap.current(), w, h, rt.cap.stride, 16, rt.dirty);
                if (nd > 0) m.n_rects = @intCast(moonwake.framediff.tilesToRects(rt.dirty, w, h, 16, &m.rects));
            }
            m.a = 2;
            m.op_id = pre_req;
            rt.cap_mutex.lock();
            rt.cap_preflight_done = pre_req;
            rt.cap_mutex.unlock();
            want_pre = false;
        } else if (rt.cap.unchanged) {
            stable_frames += 1; // the stream reported no new frame: nothing to difference
        } else if (rt.cap.have_prev) {
            const nd = moonwake.framediff.diffTiles(rt.cap.previous(), rt.cap.current(), w, h, rt.cap.stride, 16, rt.dirty);
            if (nd > 0) {
                m.n_rects = @intCast(moonwake.framediff.tilesToRects(rt.dirty, w, h, 16, &m.rects));
                last_change = t0;
                stable_frames = 0;
            } else stable_frames += 1;
        }
        if (want_obs) {
            if (obs_active != obs_req) {
                obs_active = obs_req;
                settle_start = t0;
                stable_frames = 0;
                last_change = t0;
            }
            const quiet = t0 - last_change >= rt.opts.settle_ns and stable_frames >= 2;
            const overdue = t0 - settle_start >= rt.opts.settle_max_ns;
            if (quiet or overdue) {
                rt.cap_mutex.lock();
                const jpg = runtime_redact.encodeForEgress(rt, rt.obs_jpeg);
                rt.obs_jpeg_len = if (jpg) |j| j.len else 0;
                @memcpy(rt.obs_frame, rt.cap.current());
                rt.have_obs_frame = true;
                rt.cap_obs_done = obs_req;
                rt.cap_mutex.unlock();
                m.flag = true;
                m.op_id = obs_op;
                m.b = sync.now() - settle_start;
                want_obs = false;
            }
        }
        if (want_shot) {
            rt.cap_mutex.lock();
            const jpg = runtime_redact.encodeForEgress(rt, rt.shot_jpeg);
            rt.shot_jpeg_len = if (jpg) |j| j.len else 0;
            rt.cap_shot_done = shot_req;
            rt.cap_cond.broadcast();
            rt.cap_mutex.unlock();
            want_shot = false;
        }
        if (m.n_rects > 0 and m.a != 2) rt.deskFrame(m.rects[0..m.n_rects]);
        interval = 0;
        if (m.n_rects > 0 or m.flag or m.a == 2) {
            delivered_frames += 1;
            if (m.a == 2) postPreflight(rt, m) else rt.post(m);
        }
    }
}

/// A preflight result that could not be queued is retried: the request is marked pending again (unless superseded).
fn postPreflight(rt: *Runtime, m: Msg) void {
    if (rt.tryPost(m)) return;
    rt.cap_mutex.lock();
    if (rt.cap_preflight_done == m.op_id and rt.cap_preflight_req == m.op_id) rt.cap_preflight_done -%= 1;
    rt.cap_mutex.unlock();
}

/// AX worker: copy a newly requested window target into `rt.ax` (never held across the snapshot itself).
fn adoptAxTarget(rt: *Runtime) void {
    var title: [127]u8 = undefined;
    rt.ax_target_mu.lock();
    const t = &rt.ax_target;
    const changed = t.seq != t.applied;
    const n = t.len;
    if (changed) {
        @memcpy(title[0..n], t.title[0..n]);
        t.applied = t.seq;
    }
    rt.ax_target_mu.unlock();
    if (changed) rt.ax.setTarget(0, title[0..n]);
}

pub fn doAxSnapshot(rt: *Runtime) void {
    const req_seq = rt.ax_req_seq.load(.acquire);
    adoptAxTarget(rt);
    if (rt.opts.simulate) rt.ax.n = 0 else rt.ax.snapshot(400 * std.time.ns_per_ms) catch {};
    rt.ax_mutex.lock();
    // Pick the triple-buffer slot that is neither the latest published nor held by applyAx.
    var write_idx: usize = 0;
    while (write_idx < rt.ax_copy.len) : (write_idx += 1) {
        if (write_idx != rt.ax_copy_ready and write_idx != rt.ax_copy_held) break;
    }
    if (write_idx >= rt.ax_copy.len) write_idx = 0;
    rt.ax_mutex.unlock();
    const c = &rt.ax_copy[write_idx];
    c.req_seq = req_seq;
    c.n = 0;
    c.n_wins = 0;
    c.pid = rt.ax.pid;
    c.window_id = rt.ax.window_id;
    c.app_len = @intCast(@min(rt.ax.app_name_len, c.app.len));
    @memcpy(c.app[0..c.app_len], rt.ax.app_name[0..c.app_len]);
    c.title_len = @intCast(@min(rt.ax.window_title_len, c.title.len));
    @memcpy(c.title[0..c.title_len], rt.ax.window_title[0..c.title_len]);
    if (@hasField(@TypeOf(rt.ax), "n_wins")) {
        c.n_wins = rt.ax.n_wins;
        @memcpy(c.wins[0..c.n_wins], rt.ax.wins[0..c.n_wins]);
    }
    if (@hasField(@TypeOf(rt.ax), "focus_pid")) {
        c.focus_pid = rt.ax.focus_pid;
        c.focus_window_id = rt.ax.focus_window_id;
    } else {
        c.focus_pid = c.pid;
        c.focus_window_id = c.window_id;
    }
    for (rt.ax.nodes[0..rt.ax.n]) |*nd| {
        const p = rt.display.toModel(nd.x, nd.y);
        const s = rt.display.toModelLen(nd.w, nd.h);
        const widx: u8 = if (@hasField(@TypeOf(nd.*), "win_idx")) nd.win_idx else 0;
        c.nodes[c.n] = .{ .id = nd.id, .parent = nd.parent, .role = nd.role, .flags = nd.flags, .rect = .{ .x = p[0], .y = p[1], .w = s[0], .h = s[1] }, .label = nd.label, .label_len = nd.label_len, .value = nd.value, .value_len = nd.value_len, .win_idx = widx };
        c.n += 1;
    }
    rt.ax_mutex.lock();
    runtime_redact.publish(rt, c);
    rt.ax_copy_ready = @intCast(write_idx);
    rt.ax_ready_pending.store(true, .release);
    rt.ax_mutex.unlock();
    rt.post(.{ .kind = .ax_ready });
}

/// ODL_AX_EV_WINDOW | ODL_AX_EV_BOUNDS (linux_pal_types.h, mac_observer.Ev).
const ax_ev_window_or_bounds: u32 = (1 << 3) | (1 << 4);

pub fn axLoop(rt: *Runtime) void {
    const has_events = @hasDecl(mac.Ax, "pumpEvents") and !rt.opts.simulate;
    defer if (has_events and @hasField(mac.Ax, "observer")) rt.ax.observer.stop();
    var last_ev_snap_ns: u64 = 0;
    var pending_ax_ev = false;
    while (rt.running.load(.acquire)) {
        const deadline = if (has_events) sync.now() + 25 * std.time.ns_per_ms else std.math.maxInt(u64);
        if (rt.ax_q.pop(deadline)) |job| {
            switch (job) {
                .quit => return,
                .snapshot => rt.doAxSnapshot(),
                .press => |p| {
                    var ok = false;
                    if (p.gen == moonwake.moonwake_current_gen(rt.engine)) ok = rt.opts.simulate or rt.ax.press(p.id);
                    rt.post(.{ .kind = .input_done, .a = p.action_id, .flag = ok });
                    // Fast post-action AX refresh so semantic effects confirm verification promptly.
                    if (ok and !rt.opts.simulate) {
                        rt.kickMonitor();
                        if (has_events) _ = rt.ax.pumpEvents();
                        rt.doAxSnapshot();
                    }
                },
                .set_value => |sv| {
                    var ok = false;
                    if (sv.gen == moonwake.moonwake_current_gen(rt.engine)) ok = rt.opts.simulate or rt.ax.setValue(sv.id, sv.text[0..sv.len]);
                    rt.post(.{ .kind = .input_done, .a = sv.action_id, .flag = ok });
                    if (ok and !rt.opts.simulate) {
                        rt.kickMonitor();
                        if (has_events) _ = rt.ax.pumpEvents();
                        rt.doAxSnapshot();
                    }
                },
            }
        }
        if (has_events) {
            const ev = rt.ax.pumpEvents();
            if (ev.count > 0) pending_ax_ev = true;
            // A window opened, moved or resized: list windows now instead of at the next poll (macOS monitor).
            if (ev.flags & ax_ev_window_or_bounds != 0) rt.kickMonitor();
            if (pending_ax_ev) {
                const now = sync.now();
                if (now -| last_ev_snap_ns >= 30 * std.time.ns_per_ms) {
                    last_ev_snap_ns = now;
                    pending_ax_ev = false;
                    rt.doAxSnapshot();
                }
            }
        }
    }
}

pub const GenCheck = struct {
    rt: *Runtime,
    gen: u32,
    pub fn ok(g: GenCheck) bool {
        return moonwake.moonwake_current_gen(g.rt.engine) == g.gen;
    }
};

/// GenCheck that also fails once the runtime stops, so a blocking prompt ends at teardown.
const LiveCheck = struct {
    rt: *Runtime,
    gen: u32,
    pub fn ok(g: LiveCheck) bool {
        return g.rt.running.load(.acquire) and moonwake.moonwake_current_gen(g.rt.engine) == g.gen;
    }
};

pub fn inputLoop(rt: *Runtime) void {
    while (rt.input_q.pop(std.math.maxInt(u64))) |job| {
        if (job.quit) return;
        // Generation check immediately before posting (AGENTS.md: human always wins).
        if (job.gen != moonwake.moonwake_current_gen(rt.engine)) continue; // flushed by the engine; no result needed
        const p = job.post;
        if (rt.opts.simulate) {
            _ = rt.sim_version.fetchAdd(1, .acq_rel); // the synthetic screen changes after every action
            rt.post(.{ .kind = .input_done, .a = job.id, .flag = true });
            continue;
        }
        const tag = mac.moonwake_tag | @as(i64, job.gen);
        const pt = rt.display.toPoint(p.x, p.y);
        var ok = true;
        switch (p.kind) {
            abi.ActionKind.click => rt.input.click(pt, p.arg & 0xFF, 1, p.arg >> 16, tag),
            abi.ActionKind.double_click => rt.input.click(pt, p.arg & 0xFF, 2, p.arg >> 16, tag),
            abi.ActionKind.move => rt.input.move(pt, tag),
            abi.ActionKind.scroll => {
                const sx: i16 = @bitCast(@as(u16, @truncate(p.arg >> 16)));
                const sy: i16 = @bitCast(@as(u16, @truncate(p.arg)));
                rt.input.scroll(pt, sx, sy, tag);
            },
            abi.ActionKind.drag => {
                const to = rt.display.toPoint(@intCast(p.arg >> 16), @intCast(p.arg & 0xFFFF));
                ok = rt.input.drag(pt, to, tag, GenCheck{ .rt = rt, .gen = job.gen });
            },
            abi.ActionKind.key => rt.input.key(@intCast(p.arg & 0xFFFF), p.arg >> 16, tag),
            abi.ActionKind.type_text => ok = rt.input.typeText(job.text[0..p.text.len], tag, GenCheck{ .rt = rt, .gen = job.gen }),
            abi.ActionKind.bg_click => ok = rt.input.bgClick(p.window_id, pt, p.arg & 0xFF, 1),
            abi.ActionKind.bg_double_click => ok = rt.input.bgClick(p.window_id, pt, p.arg & 0xFF, 2),
            abi.ActionKind.bg_scroll => {
                const sx: i16 = @bitCast(@as(u16, @truncate(p.arg >> 16)));
                const sy: i16 = @bitCast(@as(u16, @truncate(p.arg)));
                ok = rt.input.bgScroll(p.window_id, pt, sx, sy);
            },
            abi.ActionKind.bg_key => ok = rt.input.bgKey(p.window_id, @intCast(p.arg & 0xFFFF), p.arg >> 16),
            abi.ActionKind.bg_type => ok = rt.input.bgTypeText(p.window_id, job.text[0..p.text.len], GenCheck{ .rt = rt, .gen = job.gen }),
            else => ok = false,
        }
        if (ok) rt.kickMonitor();
        rt.post(.{ .kind = .input_done, .a = job.id, .flag = ok });
    }
}

/// What open_app reports: the app opened, and the request when it named the app differently.
fn openedText(b: []u8, opened: ?[]const u8, name: []const u8) []const u8 {
    const o = opened orelse return std.fmt.bufPrint(b, "no application named \"{s}\"", .{name}) catch "not found";
    if (std.mem.eql(u8, o, name)) return std.fmt.bufPrint(b, "{s} opened", .{o}) catch "opened";
    return std.fmt.bufPrint(b, "{s} opened (for \"{s}\")", .{ o, name }) catch "opened";
}

pub fn auxLoop(rt: *Runtime) void {
    while (rt.aux_q.pop(std.math.maxInt(u64))) |job| {
        switch (job.kind) {
            .quit => return,
            .open_app => {
                const name = job.text[0..job.len];
                var rb: [moonwake.app_name.max_name]u8 = undefined;
                // Fuzzy matching only for what a person typed: the model names apps itself and gets its exact request.
                const still: GenCheck = .{ .rt = rt, .gen = job.gen };
                if (!still.ok()) continue;
                const opened: ?[]const u8 = if (rt.opts.simulate) name else app_launch.open(name, 3 * std.time.ns_per_s, &rb, job.local, still);
                const ok = opened != null;
                // Give the app a moment to take focus before the next observation.
                if (ok and still.ok()) sync.sleepNs(250 * std.time.ns_per_ms);
                var m: Msg = .{
                    .kind = .function_done,
                    .a = job.fn_index,
                    .b = @intFromBool(job.local),
                    .task_id = job.task_id,
                    .op_id = job.op_id,
                    .gen = job.gen,
                    .flag = ok,
                };
                var b: [300]u8 = undefined;
                m.setText(if (opened == null and !still.ok()) "cancelled" else openedText(&b, opened, name));
                rt.post(m);
            },
            .desk_proc_run => {
                var out: [512]u8 = undefined;
                const res = rt.deskRunWithGen(job.text[0..job.len], &out, job.gen);
                const ok = std.mem.startsWith(u8, res, "ok ");
                var m: Msg = .{
                    .kind = .function_done,
                    .a = @intFromBool(job.from_task),
                    .b = 2,
                    .task_id = job.task_id,
                    .op_id = job.op_id,
                    .gen = job.gen,
                    .flag = ok,
                };
                m.setText(res);
                rt.post(m);
            },
        }
    }
}

pub fn confirmLoop(rt: *Runtime) void {
    while (rt.confirm_q.pop(std.math.maxInt(u64))) |job| {
        switch (job.kind) {
            .quit => return,
            .action, .safety => {
                // Never show a confirmation dialog for an already-cancelled or superseded generation.
                if (job.gen != moonwake.moonwake_current_gen(rt.engine)) continue;
                // Withdrawn as soon as the task is stopped or replaced, or the runtime shuts down (bounded teardown).
                const still: LiveCheck = .{ .rt = rt, .gen = job.gen };
                const ok = mac.confirmAlert("AETHER Moonwake needs your confirmation", job.text[0..job.len], rt.opts.confirm_timeout_s, still);
                if (job.gen != moonwake.moonwake_current_gen(rt.engine)) continue;
                const msg: Msg = if (job.kind == .safety)
                    .{ .kind = .safety_answer, .task_id = job.task_id, .confirm_id = job.confirm_id, .gen = job.gen, .flag = ok }
                else
                    .{ .kind = .confirm, .a = job.id, .task_id = job.task_id, .confirm_id = job.confirm_id, .gen = job.gen, .flag = ok };
                while (!rt.postControl(msg)) {
                    if (!rt.running.load(.acquire) or job.gen != moonwake.moonwake_current_gen(rt.engine)) break;
                    sync.sleepNs(2 * std.time.ns_per_ms);
                }
            },
        }
    }
}
