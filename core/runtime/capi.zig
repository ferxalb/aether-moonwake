//! C ABI of the AETHER Moonwake runtime (`odr_*`, include/moonwake.h) for embedders such as the macOS app. The runtime owns
//! its threads; the embedder submits input and pops events from its own thread (blocking with a timeout). No
//! callbacks re-enter the caller. Strings are borrowed for the duration of the call.
const std = @import("std");
const moonwake = @import("moonwake");
const rtm = @import("runtime.zig");
const mac = @import("platform.zig");
const sync = @import("sync.zig");
const rpc = @import("rpc.zig");
const Voice = @import("voice.zig").Voice;

pub const odr_abi_version: u32 = 1;

pub const Options = extern struct {
    struct_size: u32 = @sizeOf(Options),
    /// screenshot width in model space (0 = 1280)
    max_width: u32 = 0,
    /// 0 system alert, 1 the embedder answers confirm_request events, 2 deny
    confirm_mode: u32 = 0,
    /// OptFlag bits
    flags: u32 = 0,
    max_steps: u32 = 0,
    /// Model context window in units of 1024 tokens (0 = not declared: a default is assumed and each task says so).
    context_window_k: u32 = 0,
    /// NUL-terminated; null = defaults
    model: ?[*:0]const u8 = null,
    reasoning_effort: ?[*:0]const u8 = null,
    /// null = OPENAI_API_KEY, then the Keychain
    api_key: ?[*:0]const u8 = null,
};

pub const OptFlag = struct {
    pub const simulate: u32 = 1 << 0;
    pub const force_http: u32 = 1 << 1;
    pub const no_takeover: u32 = 1 << 2;
    pub const ask_every_time: u32 = 1 << 3;
};

pub const Event = extern struct {
    kind: u32,
    len: u32,
    id: u64,
    t_ns: u64,
    text: [1024]u8,
};

const Handle = struct {
    rt: *rtm.Runtime,
    model: [128]u8 = undefined,
    effort: [16]u8 = undefined,
    key: [256]u8 = undefined,
    /// Voice ownership shared with the embedder's real-time audio thread (lock-free for odr_push_audio).
    voice: VoiceSlot = .{},
};

const VoiceSlot = @import("voice_slot.zig").Slot(Voice);

const gpa = std.heap.c_allocator;

fn copyZ(dst: []u8, src: ?[*:0]const u8) error{TooLong}!?[]const u8 {
    const s = std.mem.span(src orelse return null);
    if (s.len > dst.len) return error.TooLong;
    @memcpy(dst[0..s.len], s);
    return dst[0..s.len];
}

export fn odr_abi_version_get() u32 {
    return odr_abi_version;
}

/// Releases a handle that never reached the caller. `odr_create` returns a status code, so an `errdefer` would
/// never run; every failure path goes through here. The key buffer is wiped before it is freed.
fn failCreate(h: *Handle, code: i32) i32 {
    std.crypto.secureZero(u8, &h.key);
    gpa.destroy(h);
    return code;
}

/// Returns 0 on success.
export fn odr_create(opts_in: ?*const Options, out: ?*?*Handle) i32 {
    const o = out orelse return -1;
    o.* = null;
    const opts: Options = if (opts_in) |p| (if (p.struct_size >= @sizeOf(Options)) p.* else return -2) else .{};
    const confirm: rtm.ConfirmMode = switch (opts.confirm_mode) {
        0 => .dialog,
        1 => .ui,
        2 => .deny,
        else => return -3,
    };
    const h = gpa.create(Handle) catch return -3;
    h.* = .{ .rt = undefined };
    var key: ?[]const u8 = copyZ(&h.key, opts.api_key) catch return failCreate(h, -5);
    if (key == null) {
        if (std.c.getenv("OPENAI_API_KEY")) |k| key = std.mem.span(k) else key = mac.keychainLoad("openai_api_key", &h.key);
    }
    const model = (copyZ(&h.model, opts.model) catch return failCreate(h, -5)) orelse "gpt-6.2-sol";
    const effort = (copyZ(&h.effort, opts.reasoning_effort) catch return failCreate(h, -5)) orelse "low";
    h.rt = rtm.Runtime.create(gpa, .{
        .model = model,
        .reasoning_effort = effort,
        .max_width = if (opts.max_width == 0) 1280 else opts.max_width,
        .api_key = key,
        .confirm = confirm,
        .approval = if (confirm == .deny or opts.flags & OptFlag.ask_every_time != 0) .ask else .auto,
        .max_steps = if (opts.max_steps == 0) 60 else opts.max_steps,
        .context_window = opts.context_window_k *| 1024,
        .simulate = opts.flags & OptFlag.simulate != 0,
        .force_http = opts.flags & OptFlag.force_http != 0,
        .takeover = opts.flags & OptFlag.no_takeover == 0,
    }) catch return failCreate(h, -4);
    o.* = h;
    return 0;
}

export fn odr_destroy(h: ?*Handle) void {
    const x = h orelse return;
    odr_voice_stop(x);
    x.rt.destroy(); // joins every worker (a system confirmation alert is withdrawn) and frees the runtime
    std.crypto.secureZero(u8, &x.key);
    gpa.destroy(x);
}

/// mode: 0 auto (local command, correction or task), 1 new model task, 2 local command only; -3 unknown mode; -4 rejected.
export fn odr_submit(h: ?*Handle, text: ?[*]const u8, len: usize, mode: u32) i32 {
    const x = h orelse return -1;
    const p = text orelse return -1;
    const r = x.rt.submitWithResult(p[0..len], submitMode(mode) orelse return -3);
    return if (r.status == .accepted) 0 else -4;
}

/// Immediate: the generation bump is visible to the input thread when this returns.
export fn odr_cancel(h: ?*Handle) void {
    if (h) |x| x.rt.stop();
}

export fn odr_resume(h: ?*Handle) void {
    if (h) |x| x.rt.resumeTask();
}

export fn odr_confirm(h: ?*Handle, action_id: u64, approved: u32) void {
    if (h) |x| x.rt.confirm(action_id, approved != 0);
}

export fn odr_safety_answer(h: ?*Handle, approved: u32) void {
    if (h) |x| x.rt.safetyAnswer(approved != 0);
}

/// Pops one event. Returns 1 if `out` was filled, 0 on timeout or shutdown. timeout_ms < 0 waits forever.
export fn odr_next_event(h: ?*Handle, timeout_ms: i32, out: ?*Event) i32 {
    const x = h orelse return 0;
    const o = out orelse return 0;
    const deadline: u64 = if (timeout_ms < 0) std.math.maxInt(u64) else sync.now() +| @as(u64, @intCast(timeout_ms)) *| std.time.ns_per_ms;
    var ev: rtm.Event = undefined;
    if (!x.rt.nextEvent(deadline, &ev)) return 0;
    o.kind = @backingInt(ev.kind);
    o.id = ev.id;
    o.t_ns = ev.t_ns;
    o.len = ev.len;
    @memcpy(o.text[0..ev.len], ev.text[0..ev.len]);
    return 1;
}

export fn odr_set_api_key(h: ?*Handle, key: ?[*]const u8, len: usize) void {
    const x = h orelse return;
    x.rt.setApiKey(if (key) |k| k[0..len] else "");
}

export fn odr_has_api_key(h: ?*Handle) u32 {
    const x = h orelse return 0;
    return @intFromBool(x.rt.hasApiKey());
}

/// Writes the session statistics as JSON; returns the length (0 if `cap` is too small).
export fn odr_status_json(h: ?*Handle, buf: ?[*]u8, cap: usize) usize {
    const x = h orelse return 0;
    const b = buf orelse return 0;
    var tmp: [1536]u8 = undefined;
    const s = rpc.statusText(x.rt, &tmp);
    if (s.len > cap) return 0;
    @memcpy(b[0..s.len], s);
    return s.len;
}

/// Writes platform desktop capabilities as JSON; returns the length (0 if `cap` is too small).
export fn odr_capabilities_json(buf: ?[*]u8, cap: usize) usize {
    const b = buf orelse return 0;
    var tmp: [1024]u8 = undefined;
    const s = mac.formatCapabilitiesJson(&tmp);
    if (s.len > cap) return 0;
    @memcpy(b[0..s.len], s);
    return s.len;
}

/// Executes a local desktop map query or action (`map`, `find <q>`, `act press <q>`, `proc ...`).
export fn odr_desk_exec(h: ?*Handle, cmd: ?[*]const u8, cmd_len: usize, refresh: u32, out_buf: ?[*]u8, out_cap: usize) usize {
    const x = h orelse return 0;
    const c = cmd orelse return 0;
    const b = out_buf orelse return 0;
    const s = c[0..cmd_len];
    if (std.mem.startsWith(u8, s, "act ")) {
        const res = x.rt.deskActRun(s[4..]);
        const n = @min(res.len, out_cap);
        @memcpy(b[0..n], res[0..n]);
        return n;
    }
    if (std.mem.startsWith(u8, s, "proc ") and !std.mem.startsWith(u8, s, "proc list") and !std.mem.startsWith(u8, s, "proc info") and !std.mem.startsWith(u8, s, "proc drop")) {
        const res = x.rt.deskProc(s[5..], b[0..out_cap]);
        const n = @min(res.len, out_cap);
        const b_addr = @intFromPtr(b);
        const r_addr = @intFromPtr(res.ptr);
        const in_buf = r_addr >= b_addr and r_addr < b_addr + out_cap;
        if (!in_buf and n > 0) @memcpy(b[0..n], res[0..n]);
        return n;
    }
    if (refresh != 0) _ = x.rt.deskRefresh(1500);
    return x.rt.deskExec(s, b[0..out_cap]);
}

export fn odr_cursor_state(h: ?*Handle, out: ?*moonwake.abi.CursorState) i32 {
    const x = h orelse return -1;
    const o = out orelse return -1;
    o.* = x.rt.cursorState();
    return 0;
}

/// external != 0: the embedder pushes PCM16 mono 24 kHz with odr_push_audio; otherwise the runtime captures the
/// default microphone. Returns 0 on success.
export fn odr_voice_start(h: ?*Handle, external: u32) i32 {
    const x = h orelse return -1;
    x.voice.lockOwner();
    defer x.voice.unlockOwner();
    if (x.voice.current() != null) return 0;
    const v = Voice.create(x.rt, .{ .external_audio = external != 0 }) catch return -2;
    v.start() catch {
        v.destroy();
        return -3;
    };
    x.voice.install(v);
    return 0;
}

/// Unpublishes the voice, waits for in-flight odr_push_audio calls to leave, then frees it.
export fn odr_voice_stop(h: ?*Handle) void {
    const x = h orelse return;
    x.voice.lockOwner();
    defer x.voice.unlockOwner();
    if (x.voice.take()) |v| v.destroy();
}

/// Real-time safe: no lock, allocation or logging (copies into a lock-free ring under the voice slot).
export fn odr_push_audio(h: ?*Handle, pcm: ?[*]const u8, len: usize) void {
    const x = h orelse return;
    const p = pcm orelse return;
    const g = x.voice.enter();
    if (g.obj) |v| v.push(p[0..len]);
    x.voice.leave(g);
}

/// Bit 0 Accessibility, bit 1 Screen Recording.
export fn odr_permissions() u32 {
    return @as(u32, @intFromBool(mac.Ax.trusted())) | (@as(u32, @intFromBool(mac.screenRecordingGranted())) << 1);
}

/// Shows the system prompts for the missing permissions in `bits`.
export fn odr_request_permissions(bits: u32) void {
    if (bits & 1 != 0) _ = mac.Ax.requestTrust();
    if (bits & 2 != 0) _ = mac.requestScreenRecording();
}

/// Keychain (service dev.moonwake.credentials, account openai_api_key), shared with the CLI.
export fn odr_key_save(key: ?[*]const u8, len: usize) i32 {
    const k = key orelse return -1;
    return if (mac.keychainSave("openai_api_key", k[0..len])) 0 else -2;
}

export fn odr_key_delete() void {
    _ = mac.keychainDelete("openai_api_key");
}

/// 1 if a key is stored in the Keychain.
export fn odr_key_stored() u32 {
    var b: [256]u8 = undefined;
    return @intFromBool(mac.keychainLoad("openai_api_key", &b) != null);
}

// ============================================================================================ additive ABI v1 lifecycle

pub const AdmitResultC = extern struct {
    struct_size: u32 = @sizeOf(AdmitResultC),
    abi_version: u32 = odr_abi_version,
    status: u32 = 0,
    gen: u32 = 0,
    task_id: u64 = 0,
    revision: u64 = 0,
};

pub const LifecycleSnapshotC = extern struct {
    struct_size: u32 = @sizeOf(LifecycleSnapshotC),
    abi_version: u32 = odr_abi_version,
    task_id: u64 = 0,
    revision: u64 = 0,
    gen: u32 = 0,
    kind: u32 = 0,
    phase: u32 = 0,
    outcome: u32 = 0,
    pause_reason: u32 = 0,
    capabilities: u32 = 0,
    confirm_id: u64 = 0,
    confirm_kind: u32 = 0,
    voice_active: u32 = 0,
    confirm_action_id: u64 = 0,
    started_ns: u64 = 0,
    finished_ns: u64 = 0,
    summary_len: u32 = 0,
    confirm_text_len: u32 = 0,
    summary: [256]u8 = @splat(0),
    confirm_text: [512]u8 = @splat(0),
};

pub const EventV2 = extern struct {
    struct_size: u32 = @sizeOf(EventV2),
    abi_version: u32 = odr_abi_version,
    kind: u32 = 0,
    len: u32 = 0,
    id: u64 = 0,
    t_ns: u64 = 0,
    task_id: u64 = 0,
    op_id: u64 = 0,
    revision: u64 = 0,
    gen: u32 = 0,
    outcome: u32 = 0,
    text: [1024]u8 = @splat(0),
};

fn writeAdmit(out: ?*AdmitResultC, r: rtm.AdmitResult) i32 {
    const o = out orelse return 0;
    if (o.struct_size < @sizeOf(AdmitResultC) or o.abi_version != odr_abi_version) return -2;
    o.status = @backingInt(r.status);
    o.gen = r.gen;
    o.task_id = r.task_id;
    o.revision = r.revision;
    return 0;
}

export fn odr_snapshot(h: ?*Handle, out: ?*LifecycleSnapshotC) i32 {
    const x = h orelse return -1;
    const o = out orelse return -1;
    if (o.struct_size < @sizeOf(LifecycleSnapshotC) or o.abi_version != odr_abi_version) return -2;
    const s = x.rt.snapshot();
    o.task_id = s.task_id;
    o.revision = s.revision;
    o.gen = s.gen;
    o.kind = @backingInt(s.kind);
    o.phase = @backingInt(s.phase);
    o.outcome = @backingInt(s.outcome);
    o.pause_reason = @backingInt(s.pause_reason);
    o.capabilities = @bitCast(s.caps);
    o.confirm_id = s.confirm_id;
    o.confirm_kind = @backingInt(s.confirm_kind);
    o.voice_active = @intFromBool(s.voice_active);
    o.confirm_action_id = s.confirm_action_id;
    o.started_ns = s.started_ns;
    o.finished_ns = s.finished_ns;
    o.summary_len = s.summary_len;
    o.confirm_text_len = s.confirm_text_len;
    @memcpy(o.summary[0..s.summary_len], s.summary[0..s.summary_len]);
    @memcpy(o.confirm_text[0..s.confirm_text_len], s.confirm_text[0..s.confirm_text_len]);
    return 0;
}

/// Validates an optional output header before any side effect (null is allowed).
fn admitHeaderOk(out: ?*AdmitResultC) bool {
    const o = out orelse return true;
    return o.struct_size >= @sizeOf(AdmitResultC) and o.abi_version == odr_abi_version;
}

/// Raw inbound discriminant: 0 auto, 1 task, 2 local; anything else is rejected, never coerced.
fn submitMode(mode: u32) ?rtm.SubmitMode {
    return switch (mode) {
        0 => .auto,
        1 => .task,
        2 => .local,
        else => null,
    };
}

export fn odr_submit_v2(h: ?*Handle, text: ?[*]const u8, len: usize, mode: u32, out: ?*AdmitResultC) i32 {
    const x = h orelse return -1;
    const p = text orelse return -1;
    if (!admitHeaderOk(out)) return -2;
    const m = submitMode(mode) orelse return -3;
    return writeAdmit(out, x.rt.submitWithResult(p[0..len], m));
}

export fn odr_pause(h: ?*Handle, out: ?*AdmitResultC) i32 {
    const x = h orelse return -1;
    if (!admitHeaderOk(out)) return -2;
    return writeAdmit(out, x.rt.pauseWithResult());
}

export fn odr_resume_v2(h: ?*Handle, out: ?*AdmitResultC) i32 {
    const x = h orelse return -1;
    if (!admitHeaderOk(out)) return -2;
    return writeAdmit(out, x.rt.resumeWithResult());
}

export fn odr_stop_v2(h: ?*Handle, out: ?*AdmitResultC) i32 {
    const x = h orelse return -1;
    if (!admitHeaderOk(out)) return -2;
    return writeAdmit(out, x.rt.stopWithResult());
}

export fn odr_confirm_v2(h: ?*Handle, task_id: u64, confirm_id: u64, action_id: u64, approved: u32, out: ?*AdmitResultC) i32 {
    const x = h orelse return -1;
    if (!admitHeaderOk(out)) return -2;
    return writeAdmit(out, x.rt.confirmWithResult(task_id, confirm_id, action_id, approved != 0));
}

export fn odr_safety_answer_v2(h: ?*Handle, task_id: u64, confirm_id: u64, approved: u32, out: ?*AdmitResultC) i32 {
    const x = h orelse return -1;
    if (!admitHeaderOk(out)) return -2;
    return writeAdmit(out, x.rt.safetyAnswerWithResult(task_id, confirm_id, approved != 0));
}

export fn odr_next_event_v2(h: ?*Handle, timeout_ms: i32, out: ?*EventV2) i32 {
    const x = h orelse return 0;
    const o = out orelse return 0;
    if (o.struct_size < @sizeOf(EventV2) or o.abi_version != odr_abi_version) return -2;
    const deadline: u64 = if (timeout_ms < 0) std.math.maxInt(u64) else sync.now() +| @as(u64, @intCast(timeout_ms)) *| std.time.ns_per_ms;
    var ev: rtm.Event = undefined;
    if (!x.rt.nextEvent(deadline, &ev)) return 0;
    o.* = .{ .kind = @backingInt(ev.kind), .len = ev.len, .id = ev.id, .t_ns = ev.t_ns, .task_id = ev.task_id, .op_id = ev.op_id, .revision = ev.revision, .gen = ev.gen, .outcome = ev.outcome };
    @memcpy(o.text[0..ev.len], ev.text[0..ev.len]);
    return 1;
}

comptime {
    const assert = std.debug.assert;
    assert(@sizeOf(Options) == 48 and @offsetOf(Options, "model") == 24 and @offsetOf(Options, "api_key") == 40);
    assert(@sizeOf(Event) == 1048 and @offsetOf(Event, "id") == 8 and @offsetOf(Event, "text") == 24);
    assert(@sizeOf(AdmitResultC) == 32 and @offsetOf(AdmitResultC, "task_id") == 16 and @offsetOf(AdmitResultC, "revision") == 24);
    assert(@sizeOf(LifecycleSnapshotC) == 864 and @offsetOf(LifecycleSnapshotC, "task_id") == 8 and @offsetOf(LifecycleSnapshotC, "capabilities") == 44 and @offsetOf(LifecycleSnapshotC, "confirm_id") == 48 and @offsetOf(LifecycleSnapshotC, "summary") == 96 and @offsetOf(LifecycleSnapshotC, "confirm_text") == 352);
    assert(@sizeOf(EventV2) == 1088 and @offsetOf(EventV2, "task_id") == 32 and @offsetOf(EventV2, "gen") == 56 and @offsetOf(EventV2, "outcome") == 60 and @offsetOf(EventV2, "text") == 64);
    _ = moonwake;
}
