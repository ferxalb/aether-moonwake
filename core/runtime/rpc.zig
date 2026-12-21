//! One request dispatcher for every remote interface: MCP over stdio (tools/call) and the local Unix-socket service
//! use the same tool set and the same runtime, so behaviour cannot drift between them.
const std = @import("std");
const moonwake = @import("moonwake");
const sync = @import("sync.zig");
const rtm = @import("runtime.zig");
const mac = @import("platform.zig");
const Runtime = rtm.Runtime;
const json = moonwake.json;

pub const tools_json = stripNewlines(
    \\[{"name":"moonwake_task","description":"Perform a task on the user's desktop from a natural-language instruction (computer use). Simple local intents and trusted procedures resolve locally without a model; novel or ambiguous goals escalate to the configured model. Consequential steps ask the human for confirmation locally.","inputSchema":{"type":"object","properties":{"instruction":{"type":"string"},"wait_seconds":{"type":"number","description":"max seconds to wait for completion (default 300)"},"new_task":{"type":"boolean","description":"start a new task instead of correcting or following up the current one"}},"required":["instruction"]}},
    \\{"name":"moonwake_local","description":"Run a deterministic local desktop command without a model: open <app>, click <label or spatial query>, type <text>, press <keys> (e.g. ctrl+s, cmd+s), scroll up|down, find <label>, elements, windows, stop, resume, help.","inputSchema":{"type":"object","properties":{"command":{"type":"string"}},"required":["command"]}},
    \\{"name":"moonwake_desk","description":"Query and act on the live desktop map without a model: act press|click|set|key|scroll <ref or query> (executes through the normal safety and verification path), map, windows, find <query>, resolve <query>, ref <ref>, actions <ref>, plan, cond <condition>, proc list|start|end|run|info|drop, stats, help. Refs are snapshot-bound. Set refresh=false to skip an extra accessibility refresh.","inputSchema":{"type":"object","properties":{"command":{"type":"string"},"refresh":{"type":"boolean"}},"required":["command"]}},
    \\{"name":"moonwake_capabilities","description":"Inspect platform desktop capabilities (session type: x11/xwayland/wayland/macos/headless, XDamage, XComposite, AT-SPI 2, XDG Desktop Portals, PipeWire, and permissions).","inputSchema":{"type":"object","properties":{}}},
    \\{"name":"moonwake_screenshot","description":"Capture the main display as a compressed image (PNG on Linux, JPEG on macOS) at model resolution.","inputSchema":{"type":"object","properties":{}}},
    \\{"name":"moonwake_cancel","description":"Stop the running task immediately (pending input is discarded).","inputSchema":{"type":"object","properties":{}}},
    \\{"name":"moonwake_pause","description":"Pause the running task at once; moonwake_resume continues it with a fresh screenshot.","inputSchema":{"type":"object","properties":{}}},
    \\{"name":"moonwake_resume","description":"Resume a task paused by moonwake_pause or a human takeover.","inputSchema":{"type":"object","properties":{}}},
    \\{"name":"moonwake_status","description":"Engine and session statistics (requests, actions, tokens, latency).","inputSchema":{"type":"object","properties":{}}}]
);

/// The tool list is written over several source lines for readability; the protocol is newline-delimited.
fn stripNewlines(comptime s: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(100000);
        var out: [s.len]u8 = undefined;
        var n: usize = 0;
        for (s) |ch| {
            if (ch == '\n') continue;
            out[n] = ch;
            n += 1;
        }
        const final = out[0..n].*;
        return &final;
    }
}

pub const Result = struct {
    is_error: bool = false,
    /// MCP content array (already JSON), written into `out`
    content: []const u8,
};

/// Executes tool `name` with JSON `args`; writes an MCP `content` array into `w`. `log` receives progress lines
/// (MCP: notifications are optional; the service streams them).
pub fn callTool(rt: *Runtime, name: []const u8, args: []const u8, w: *json.Writer, img_buf: []u8, progress: anytype) bool {
    var tb: [4096]u8 = undefined;
    if (std.mem.eql(u8, name, "moonwake_task")) {
        const raw_instr = json.get(args, "instruction") orelse "\"\"";
        const instr = json.strExact(raw_instr, &tb) orelse return textResult(w, "instruction invalid or too long (max 4096 bytes)", true);
        if (instr.len == 0) return textResult(w, "instruction is required", true);
        const wait_raw: i64 = if (json.get(args, "wait_seconds")) |v| (json.int(v) orelse 300) else 300;
        const wait_s: u64 = @intCast(std.math.clamp(wait_raw, 1, 86400));
        const new_task = if (json.get(args, "new_task")) |v| (json.boolean(v) orelse false) else false;
        drain(rt);
        // A running task is corrected (auto); otherwise the instruction always goes to the model, even when it
        // happens to parse as a local command ("type hello" is a goal here, not a keystroke request).
        const mode: rtm.SubmitMode = if (new_task or !rt.busy()) .task else .auto;
        const sub = rt.submitWithResultPinned(instr, mode);
        if (sub.admit.status != .accepted) return textResult(w, "task rejected (runtime busy or not running)", true);
        return waitFinishedPinned(rt, wait_s, w, progress, sub.admit.task_id, sub.pinned);
    }
    if (std.mem.eql(u8, name, "moonwake_local")) {
        const raw_cmd = json.get(args, "command") orelse "\"\"";
        const cmd = json.strExact(raw_cmd, &tb) orelse return textResult(w, "command invalid or too long (max 4096 bytes)", true);
        drain(rt);
        const sub = rt.submitWithResultPinned(cmd, .local);
        if (sub.admit.status != .accepted) return textResult(w, "command rejected", true);
        return waitFinishedPinned(rt, 10, w, progress, sub.admit.task_id, sub.pinned);
    }
    if (std.mem.eql(u8, name, "moonwake_desk")) {
        const raw_cmd = json.get(args, "command") orelse "\"\"";
        const cmd = json.strExact(raw_cmd, &tb) orelse return textResult(w, "command invalid or too long (max 4096 bytes)", true);
        const refresh = if (json.get(args, "refresh")) |v| (json.boolean(v) orelse true) else true;
        if (std.mem.eql(u8, cmd, "target") or std.mem.startsWith(u8, cmd, "target ") or std.mem.startsWith(u8, cmd, "target\t")) {
            const t = std.mem.trim(u8, cmd[6..], " \t");
            rt.deskSetTarget(if (std.mem.eql(u8, t, "active")) "" else t);
            return textResult(w, "target set", false);
        }
        if (std.mem.startsWith(u8, cmd, "act ")) {
            drain(rt);
            const res = rt.deskActRun(cmd[4..]);
            return textResult(w, res, !std.mem.startsWith(u8, res, "Done"));
        }
        if (std.mem.startsWith(u8, cmd, "proc ") and !std.mem.startsWith(u8, cmd, "proc list") and !std.mem.startsWith(u8, cmd, "proc info") and !std.mem.startsWith(u8, cmd, "proc drop")) {
            drain(rt);
            const res = rt.deskProc(cmd[5..], img_buf[0..@min(img_buf.len, 4096)]);
            return textResult(w, res, std.mem.startsWith(u8, res, "refused") or std.mem.startsWith(u8, res, "failed") or std.mem.startsWith(u8, res, "unverified") or std.mem.startsWith(u8, res, "usage") or std.mem.startsWith(u8, res, "unknown") or std.mem.startsWith(u8, res, "cannot") or std.mem.startsWith(u8, res, "bad") or std.mem.eql(u8, res, "stopped"));
        }
        if (refresh) _ = rt.deskRefresh(1500);
        const out = img_buf[0..@min(img_buf.len, 64 * 1024)];
        const n = rt.deskExec(cmd, out);
        return textResult(w, out[0..n], std.mem.startsWith(u8, out[0..n], "err "));
    }
    if (std.mem.eql(u8, name, "moonwake_capabilities")) {
        var cb: [1024]u8 = undefined;
        return textResult(w, mac.formatCapabilitiesJson(&cb), false);
    }
    if (std.mem.eql(u8, name, "moonwake_screenshot")) {
        const img = rt.screenshot(img_buf) orelse return textResult(w, "screenshot failed (display / screen capture unavailable?)", true);
        w.raw("[{\"type\":\"image\",\"mimeType\":\"");
        w.raw(mac.Capturer.default_mime);
        w.raw("\",\"data\":\"");
        w.base64(img);
        w.raw("\"}]");
        return true;
    }
    if (std.mem.eql(u8, name, "moonwake_cancel")) {
        const r = rt.stopWithResult();
        return textResult(w, if (r.status == .accepted) "cancelled" else "not running", r.status != .accepted);
    }
    if (std.mem.eql(u8, name, "moonwake_pause")) {
        const r = rt.pauseWithResult();
        return textResult(w, if (r.status == .accepted) "paused" else "not pausable", r.status != .accepted);
    }
    if (std.mem.eql(u8, name, "moonwake_resume")) {
        const r = rt.resumeWithResult();
        return textResult(w, if (r.status == .accepted) "resume requested" else "not paused", r.status != .accepted);
    }
    if (std.mem.eql(u8, name, "moonwake_status")) {
        var sb: [1536]u8 = undefined;
        return textResult(w, statusText(rt, &sb), false);
    }
    return textResult(w, "unknown tool", true);
}

pub fn statusText(rt: *Runtime, buf: []u8) []const u8 {
    const s = rt.statsSnapshot();
    const e = rt.engineStats();
    const snap = rt.snapshot();
    var w = json.Writer.init(buf);
    w.print(
        \\{{"tasks":{d},"requests":{d},"steps":{d},"actions_posted":{d},"actions_rejected":{d},"actions_stale":{d},"takeovers":{d},"observations":{d},"tokens_in":{d},"tokens_cached":{d},"tokens_out":{d},"last_first_event_ms":{d:.1},"last_first_action_ms":{d:.1},"last_settle_ms":{d:.1},"last_screenshot_bytes":{d},"transport":"{s}","ws_connects":{d},"engine_gen":{d},"engine_elements":{d},"busy":{},
    , .{
        s.tasks,                                       s.requests,                                   s.steps,          s.actions_posted,
        s.actions_rejected,                            s.actions_stale,                              s.takeovers,      s.observations,
        s.tokens_in,                                   s.tokens_cached,                              s.tokens_out,     @as(f64, @floatFromInt(s.last_ttfe_ns)) / 1e6,
        @as(f64, @floatFromInt(s.last_ttfa_ns)) / 1e6, @as(f64, @floatFromInt(s.last_obs_ns)) / 1e6, s.last_obs_bytes,
        switch (s.transport) {
            1 => "websocket",
            2 => "http",
            else => "none",
        },
        s.ws_connects,                                 e.gen,                                        e.elements,       snap.caps.is_active,
    });
    w.print(
        \\"task_id":{d},"task_phase":"{s}","task_revision":{d},"can_stop":{},"can_pause":{},"can_resume":{},"needs_confirm":{},"capture":"{s}","frames_redacted":{d},"injection_taints":{d},"map_deltas":{d},"map_bytes_saved":{d},"rungs":{{"accessibility":{d},"window":{d},"foreground":{d}}}}}
    , .{
        snap.task_id,        @tagName(snap.phase), snap.revision,           snap.caps.can_stop,
        snap.caps.can_pause, snap.caps.can_resume, snap.caps.needs_confirm, rt.cap.backendName(),
        s.frames_redacted,   s.injection_taints,   s.map_deltas,            s.map_bytes_saved,
        s.rung_ax,           s.rung_window,        s.rung_foreground,
    });
    return if (w.ok()) w.slice() else "{}";
}

fn drain(rt: *Runtime) void {
    var ev: rtm.Event = undefined;
    var n: usize = 0;
    while (n < 256 and rt.nextEvent(0, &ev)) : (n += 1) {}
}

fn textResult(w: *json.Writer, text: []const u8, is_error: bool) bool {
    w.raw("[{\"type\":\"text\",\"text\":");
    w.str(text);
    w.raw("}]");
    return !is_error;
}

/// Collects events until the admitted task (or local command) finishes or `wait_s` elapses. Only events of the
/// expected task end the wait (no wildcard): an `admitted` event for the request rebinds the wait to the parent task
/// it corrected. Every 250 ms, even while unrelated events keep arriving, the bounded result journal is consulted as
/// well, so a terminal outcome, acknowledgement or correction mapping lost to ring overflow still settles the wait.
pub fn waitFinished(rt: *Runtime, wait_s: u64, w: *json.Writer, progress: anytype, admitted_task_id: u64) bool {
    const pinned = rt.pinResult(admitted_task_id);
    return waitFinishedPinned(rt, wait_s, w, progress, admitted_task_id, pinned);
}

pub fn waitFinishedPinned(rt: *Runtime, wait_s: u64, w: *json.Writer, progress: anytype, admitted_task_id: u64, pre_pinned: bool) bool {
    const clamped_s = std.math.clamp(wait_s, 1, 86400);
    const deadline = sync.now() +| (clamped_s *| std.time.ns_per_s);
    var expected = admitted_task_id;
    // Only unpin if we actually acquired a refcounted pin (never clobber another waiter's slot on saturation).
    defer if (pre_pinned) rt.unpinResult(admitted_task_id);
    // If `pre_pinned` is true, transitive pinning already protects the correction parent inside the journal.
    // If `pre_pinned` was false (pin table saturated at submit time), try once when rebinding to a parent.
    var pinned_parent: u64 = 0;
    defer if (pinned_parent != 0) rt.unpinResult(pinned_parent);
    var log_buf: [16 * 1024]u8 = undefined;
    var log = json.Writer.init(&log_buf);
    var log_truncated = false;
    var ok = true;
    var final: [rtm.text_cap]u8 = undefined;
    var final_len: usize = 0;
    var finished = false;
    var ev: rtm.Event = undefined;
    var next_check = sync.now();
    while (!finished) {
        if (!pre_pinned and expected != admitted_task_id and pinned_parent != expected) {
            if (pinned_parent != 0) {
                rt.unpinResult(pinned_parent);
                pinned_parent = 0;
            }
            if (rt.pinResult(expected)) pinned_parent = expected;
        }
        const now = sync.now();
        if (now >= next_check) {
            next_check = now +| 250 * std.time.ns_per_ms;
            if (recoverResult(rt, admitted_task_id, &expected, &final, &final_len)) |rok| {
                ok = rok;
                finished = true;
                break;
            }
        }
        // Check deadline unconditionally so continuous unrelated events cannot livelock past `wait_s`.
        if (!rt.running.load(.acquire) or now >= deadline) {
            if (recoverResult(rt, admitted_task_id, &expected, &final, &final_len)) |rok| {
                ok = rok;
                finished = true;
            }
            break;
        }
        if (!rt.nextEvent(@min(deadline, next_check), &ev)) {
            if (!rt.running.load(.acquire) or sync.now() >= deadline) {
                if (recoverResult(rt, admitted_task_id, &expected, &final, &final_len)) |rok| {
                    ok = rok;
                    finished = true;
                }
                break;
            }
            continue;
        }
        const t = ev.textSlice();
        progress.onEvent(&ev);
        switch (ev.kind) {
            .action, .warning, .confirm_request, .takeover, .error_, .status => {
                if (log.len + t.len + 16 < log_buf.len) {
                    log.raw(@tagName(ev.kind));
                    log.raw(": ");
                    log.raw(t);
                    log.raw("\n");
                } else {
                    log_truncated = true;
                }
            },
            else => {},
        }
        if (ev.kind == .admitted and ev.id == admitted_task_id and ev.task_id != 0) {
            expected = ev.task_id;
            next_check = 0; // check immediately in case the parent already settled
        }
        // A local result under the expected id is final too: controls (stop, resume) are acknowledged that way.
        if (ev.task_id == expected and (ev.kind == .finished or ev.kind == .local_result)) {
            final_len = @min(t.len, final.len);
            @memcpy(final[0..final_len], t[0..final_len]);
            ok = if (ev.kind == .finished) ev.id == @backingInt(moonwake.agent.Outcome.done) else ev.id == 0;
            finished = true;
            break;
        }
        if (ev.kind == .error_ and ev.task_id == expected and !rt.busy()) {
            ok = false;
        }
    }
    var out_buf: [20 * 1024]u8 = undefined;
    var o = json.Writer.init(&out_buf);
    if (!finished) {
        o.raw("Still running after the wait elapsed (use moonwake_status, or moonwake_cancel to stop).\n");
    } else {
        o.raw(final[0..final_len]);
        o.raw("\n");
    }
    if (log.len > 0) {
        o.raw("\n--- log ---\n");
        o.raw(log.slice());
        if (log_truncated) o.raw("...(log truncated)\n");
    }
    return textResult(w, o.slice(), !(ok and finished));
}

/// The retained result for the request (following a correction to its parent), else the parent's terminal snapshot.
/// Returns whether it succeeded, or null while unsettled.
fn recoverResult(rt: *Runtime, request_id: u64, expected: *u64, final: *[rtm.text_cap]u8, final_len: *usize) ?bool {
    if (rt.resultOf(request_id)) |r| {
        if (r.kind == .admitted and r.parent != 0) expected.* = r.parent;
    }
    if (rt.resultOf(expected.*)) |r| switch (r.kind) {
        .admitted => {},
        .finished, .local_result => {
            const t = r.textSlice();
            final_len.* = @min(t.len, final.len);
            @memcpy(final[0..final_len.*], t[0..final_len.*]);
            return if (r.kind == .finished) r.legacy == @backingInt(moonwake.agent.Outcome.done) else r.legacy == 0;
        },
    };
    const s = rt.snapshot();
    if (s.task_id == expected.* and s.caps.is_terminal) {
        final_len.* = @min(s.summary_len, final.len);
        @memcpy(final[0..final_len.*], s.summary[0..final_len.*]);
        return s.outcome == .done;
    }
    return null;
}

/// A progress sink that ignores events.
pub const NoProgress = struct {
    pub fn onEvent(_: NoProgress, _: *const rtm.Event) void {}
};
