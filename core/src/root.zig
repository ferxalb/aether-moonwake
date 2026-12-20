//! libmoonwake_core C ABI. See include/moonwake_core.h for the contract.
const std = @import("std");
const builtin = @import("builtin");
pub const abi = @import("abi.zig");
pub const config = @import("config.zig");
pub const engine = @import("engine.zig");
pub const damage = @import("damage.zig");
pub const elements = @import("elements.zig");
pub const press_policy = @import("press_policy.zig");
pub const policy = @import("policy.zig");
pub const intent = @import("intent.zig");
pub const app_name = @import("app_name.zig");
pub const context = @import("context.zig");
pub const cursor = @import("cursor.zig");
pub const json = @import("json.zig");
pub const sse = @import("sse.zig");
pub const ws = @import("ws.zig");
pub const keys = @import("keys.zig");
pub const framediff = @import("framediff.zig");
pub const provider = @import("provider.zig");
pub const openai = @import("openai.zig");
pub const agent = @import("agent.zig");
pub const ctx_budget = @import("ctx_budget.zig");
pub const vision = @import("vision.zig");
pub const desk = @import("desk.zig");
pub const resolve = @import("resolve.zig");
pub const procedure = @import("procedure.zig");
pub const observe = @import("observe.zig");
pub const deskapi = @import("deskapi.zig");
pub const redact = @import("redact.zig");
pub const injection = @import("injection.zig");
pub const action_ladder = @import("action_ladder.zig");
pub const map_delta = @import("map_delta.zig");
pub const task_lifecycle = @import("task_lifecycle.zig");
pub const confirm_meta = @import("confirm_meta.zig");
pub const sequencer = @import("sequencer.zig");
const Engine = engine.Engine;

/// The core never prints or touches the OS, even when a safety check fails: it traps, without formatting a message
/// (formatting needs a large stack buffer, hence compiler-rt's stack probe). Keeps the library free of libc, syscall
/// and compiler-rt dependencies in every build mode (scripts/check_symbols.sh). Tests keep readable panics.
pub const panic = if (builtin.is_test) std.debug.simple_panic else std.debug.no_panic;

const exported = !builtin.is_test;

comptime {
    if (exported) {
        @export(&moonwake_abi_version, .{ .name = "moonwake_abi_version" });
        @export(&moonwake_memory_size, .{ .name = "moonwake_memory_size" });
        @export(&moonwake_create, .{ .name = "moonwake_create" });
        @export(&moonwake_feed, .{ .name = "moonwake_feed" });
        @export(&moonwake_poll, .{ .name = "moonwake_poll" });
        @export(&moonwake_cancel, .{ .name = "moonwake_cancel" });
        @export(&moonwake_current_gen, .{ .name = "moonwake_current_gen" });
        @export(&moonwake_ax_delta, .{ .name = "moonwake_ax_delta" });
        @export(&moonwake_stats, .{ .name = "moonwake_stats" });
        @export(&moonwake_cursor_state, .{ .name = "moonwake_cursor_state" });
        @export(&moonwake_parse_intent, .{ .name = "moonwake_parse_intent" });
        @export(&moonwake_classify_risk, .{ .name = "moonwake_classify_risk" });
        @export(&moonwake_match_elements, .{ .name = "moonwake_match_elements" });
        @export(&moonwake_context_set_goal, .{ .name = "moonwake_context_set_goal" });
        @export(&moonwake_context_push, .{ .name = "moonwake_context_push" });
        @export(&moonwake_context_summary, .{ .name = "moonwake_context_summary" });
        @export(&moonwake_desk_memory_size, .{ .name = "moonwake_desk_memory_size" });
        @export(&moonwake_desk_create, .{ .name = "moonwake_desk_create" });
        @export(&moonwake_desk_window, .{ .name = "moonwake_desk_window" });
        @export(&moonwake_desk_snapshot_begin, .{ .name = "moonwake_desk_snapshot_begin" });
        @export(&moonwake_desk_upsert, .{ .name = "moonwake_desk_upsert" });
        @export(&moonwake_desk_snapshot_end, .{ .name = "moonwake_desk_snapshot_end" });
        @export(&moonwake_desk_damage, .{ .name = "moonwake_desk_damage" });
        @export(&moonwake_desk_pixels, .{ .name = "moonwake_desk_pixels" });
        @export(&moonwake_desk_exec, .{ .name = "moonwake_desk_exec" });
    }
}

pub fn moonwake_abi_version() callconv(.c) u32 {
    return abi.abi_version;
}

/// Accepts config revision 2 (struct_size == sizeof(moonwake_config)) and revision 1 (struct_size == 128, revision 1
/// semantics). Only struct_size bytes of the caller's struct are read.
pub fn moonwake_memory_size(cfg: ?*const abi.Config) callconv(.c) usize {
    const c = config.readConfig(cfg orelse return 0) orelse return 0;
    const l = Engine.layout(&c) orelse return 0;
    return l.total;
}

pub fn moonwake_create(cfg: ?*const abi.Config, mem: ?*anyopaque, len: usize, out: ?*?*Engine) callconv(.c) abi.Status {
    const o = out orelse return .invalid;
    o.* = null;
    const raw = cfg orelse return .invalid;
    if (raw.abi_version != abi.abi_version or (raw.struct_size != @sizeOf(abi.Config) and raw.struct_size != abi.config_size_v1)) return .version;
    const c = config.readConfig(raw) orelse return .invalid;
    const m = mem orelse return .nomem;
    const bytes: [*]u8 = @ptrCast(m);
    o.* = Engine.create(&c, bytes[0..len]) catch |err| return switch (err) {
        error.Invalid => .invalid,
        error.NoMem => .nomem,
    };
    return .ok;
}

pub fn moonwake_feed(e: ?*Engine, now_ns: u64, evs: ?[*]const abi.Event, n: u32, accepted: ?*u32) callconv(.c) abi.Status {
    var dummy: u32 = 0;
    const acc = accepted orelse &dummy;
    acc.* = 0;
    const eng = e orelse return .invalid;
    if (n == 0) return .ok;
    const p = evs orelse return .invalid;
    return eng.feed(now_ns, p[0..n], acc);
}

pub fn moonwake_poll(e: ?*Engine, now_ns: u64, out: ?[*]abi.Command, cap: u32, next_deadline_ns: ?*u64) callconv(.c) u32 {
    var dummy: u64 = 0;
    const dl = next_deadline_ns orelse &dummy;
    const eng = e orelse {
        dl.* = engine.no_deadline;
        return 0;
    };
    const o = out orelse {
        dl.* = now_ns;
        return 0;
    };
    return eng.poll(now_ns, o[0..cap], dl);
}

/// Thread-safe and async-signal-safe: a single atomic increment. Takes effect for posting threads immediately
/// (via moonwake_current_gen) and inside the engine at its next call.
pub fn moonwake_cancel(e: ?*Engine) callconv(.c) u32 {
    const eng = e orelse return 0;
    return eng.shared_gen.fetchAdd(1, .acq_rel) +% 1;
}

/// Thread-safe. Posting threads compare a command's `gen` with this before every input slice.
pub fn moonwake_current_gen(e: ?*const Engine) callconv(.c) u32 {
    const eng = e orelse return 0;
    return eng.shared_gen.load(.acquire);
}

pub fn moonwake_ax_delta(e: ?*const Engine, from: u64, buf: ?[*]u8, cap: usize) callconv(.c) usize {
    const eng = e orelse return 0;
    const b: []u8 = if (buf) |p| p[0..cap] else &.{};
    return eng.store.delta(from, b);
}

pub fn moonwake_stats(e: ?*Engine, out: ?*abi.Stats) callconv(.c) abi.Status {
    const eng = e orelse return .invalid;
    const o = out orelse return .invalid;
    const snap = eng.statsSnapshot();
    if (o.struct_size == @sizeOf(abi.Stats)) {
        o.* = snap;
    } else if (o.struct_size == abi.stats_size_v1) {
        // revision-1 caller: write only the fields it knows
        const dst: [*]u8 = @ptrCast(o);
        @memcpy(dst[0..abi.stats_size_v1], std.mem.asBytes(&snap)[0..abi.stats_size_v1]);
        o.struct_size = abi.stats_size_v1;
    } else return .version;
    return .ok;
}

pub fn moonwake_cursor_state(e: ?*const Engine, out: ?*abi.CursorState) callconv(.c) abi.Status {
    const eng = e orelse return .invalid;
    const o = out orelse return .invalid;
    o.* = eng.cursor.state;
    return .ok;
}

pub fn moonwake_parse_intent(ptr: ?[*]const u8, len: u32, out: ?*intent.Intent) callconv(.c) abi.Status {
    const o = out orelse return .invalid;
    if (len > 0 and ptr == null) return .invalid;
    const s: []const u8 = if (ptr) |p| p[0..len] else &.{};
    o.* = intent.parse(s);
    return .ok;
}

pub fn moonwake_classify_risk(label_ptr: ?[*]const u8, label_len: u32, action_kind: u32, is_secure: u32) callconv(.c) u32 {
    const s: []const u8 = if (label_ptr) |p| p[0..label_len] else &.{};
    return policy.classifyRisk(s, action_kind, is_secure != 0);
}

pub fn moonwake_match_elements(
    e: ?*const Engine,
    query_ptr: ?[*]const u8,
    query_len: u32,
    out: ?[*]elements.Store.Match,
    cap: u32,
) callconv(.c) u32 {
    const eng = e orelse return 0;
    const o = out orelse return 0;
    if (query_len == 0 or cap == 0) return 0;
    const qp = query_ptr orelse return 0;
    return eng.store.matchQuery(qp[0..query_len], o[0..cap]);
}

pub fn moonwake_context_set_goal(e: ?*Engine, ptr: ?[*]const u8, len: u32) callconv(.c) abi.Status {
    const eng = e orelse return .invalid;
    if (len > 0 and ptr == null) return .invalid;
    const s: []const u8 = if (ptr) |p| p[0..len] else &.{};
    eng.ctx.setGoal(s);
    return .ok;
}

pub fn moonwake_context_push(e: ?*Engine, now_ns: u64, role: u32, ptr: ?[*]const u8, len: u32) callconv(.c) abi.Status {
    const eng = e orelse return .invalid;
    if (len > 0 and ptr == null) return .invalid;
    const s: []const u8 = if (ptr) |p| p[0..len] else &.{};
    eng.ctx.push(now_ns, eng.gen, role, s);
    return .ok;
}

pub fn moonwake_context_summary(e: ?*const Engine, buf: ?[*]u8, cap: usize) callconv(.c) usize {
    const eng = e orelse return 0;
    const b: []u8 = if (buf) |p| p[0..cap] else &.{};
    return eng.ctx.formatSummary(eng.focus_pid, eng.focus_window_id, eng.seq, eng.gen, b);
}

test {
    _ = @import("sequencer.zig");
    _ = @import("damage.zig");
    _ = @import("elements.zig");
    _ = @import("press_policy.zig");
    _ = @import("policy.zig");
    _ = @import("policy_keys.zig");
    _ = @import("intent.zig");
    _ = @import("app_name.zig");
    _ = @import("context.zig");
    _ = @import("cursor.zig");
    _ = @import("json.zig");
    _ = @import("sse.zig");
    _ = @import("ws.zig");
    _ = @import("keys.zig");
    _ = @import("framediff.zig");
    _ = @import("openai.zig");
    _ = @import("agent.zig");
    _ = @import("vision.zig");
    _ = @import("desk.zig");
    _ = @import("resolve.zig");
    _ = @import("procedure.zig");
    _ = @import("observe.zig");
    _ = @import("deskapi.zig");
    _ = @import("redact.zig");
    _ = @import("injection.zig");
    _ = @import("action_ladder.zig");
    _ = @import("map_delta.zig");
    _ = @import("tests.zig");
    _ = @import("tests_sequencer.zig");
    _ = @import("tests_engine_closure.zig");
}

// ---------------------------------------------------------------------------------------------- desktop map (additive)
// A separate caller-owned block, independent of the engine: feed it window geometry, accessibility snapshots, damage
// and (optionally) pixels; query it with the deterministic text grammar. It never executes anything by itself.

const DeskSession = deskapi.Session;

pub fn moonwake_desk_memory_size(display_w: u32, display_h: u32, tile_px: u32) callconv(.c) usize {
    var c: deskapi.Config = .{};
    c.desk.display_w = display_w;
    c.desk.display_h = display_h;
    c.desk.tile_px = tile_px;
    const l = DeskSession.layout(c) orelse return 0;
    return l.total + 64; // slack for alignment of an unaligned caller block
}

pub fn moonwake_desk_create(display_w: u32, display_h: u32, tile_px: u32, mem: ?[*]u8, len: usize, out: ?*?*DeskSession) callconv(.c) abi.Status {
    const o = out orelse return .invalid;
    o.* = null;
    const m = mem orelse return .invalid;
    var c: deskapi.Config = .{};
    c.desk.display_w = display_w;
    c.desk.display_h = display_h;
    c.desk.tile_px = tile_px;
    const start = std.mem.alignForward(usize, @intFromPtr(m), 64) - @intFromPtr(m);
    if (start >= len) return .nomem;
    o.* = DeskSession.create(c, m[start..len], null) catch |e| return if (e == error.NoMem) .nomem else .invalid;
    return .ok;
}

/// Returns the window slot, or -1.
pub fn moonwake_desk_window(s: ?*DeskSession, now_ns: u64, wstate: ?*const abi.WindowState, title: ?[*]const u8, title_len: u32, app: ?[*]const u8, app_len: u32) callconv(.c) i32 {
    const d = (s orelse return -1).desk;
    const w = wstate orelse return -1;
    const t: []const u8 = if (title) |p| p[0..@min(title_len, 256)] else "";
    const a: []const u8 = if (app) |p| p[0..@min(app_len, 64)] else "";
    const slot = d.updateWindow(now_ns, w.*, t, a) orelse return -1;
    return slot;
}

pub fn moonwake_desk_snapshot_begin(s: ?*DeskSession, slot: u32) callconv(.c) void {
    const d = (s orelse return).desk;
    if (slot < d.wins.len and d.wins[slot].live) d.beginSnapshot(@intCast(slot));
}

/// Parents before children. Returns 1 when stored.
pub fn moonwake_desk_upsert(s: ?*DeskSession, now_ns: u64, slot: u32, ax: ?*const abi.AxUpsert) callconv(.c) u32 {
    const d = (s orelse return 0).desk;
    const u = ax orelse return 0;
    if (slot >= d.wins.len or u.id == 0) return 0;
    if ((u.label.len > 0 and u.label.ptr == null) or (u.value.len > 0 and u.value.ptr == null)) return 0;
    return @intFromBool(d.upsert(now_ns, @intCast(slot), u.*));
}

pub fn moonwake_desk_snapshot_end(s: ?*DeskSession, now_ns: u64, slot: u32) callconv(.c) void {
    const d = (s orelse return).desk;
    if (slot < d.wins.len and d.wins[slot].live) d.endSnapshot(now_ns, @intCast(slot));
}

pub fn moonwake_desk_damage(s: ?*DeskSession, now_ns: u64, rects: ?[*]const abi.Rect, n: u32) callconv(.c) void {
    const d = (s orelse return).desk;
    const r = rects orelse return;
    d.damageRects(now_ns, r[0..@min(n, 1024)]);
}

/// Refresh bounded fingerprints from a BGRA frame (borrowed for the call). Returns how many were computed.
pub fn moonwake_desk_pixels(s: ?*DeskSession, px: ?[*]const u8, w: u32, h: u32, stride: u32) callconv(.c) u32 {
    const d = (s orelse return 0).desk;
    const p = px orelse return 0;
    const row = std.math.mul(u32, w, 4) catch return 0;
    if (w == 0 or h == 0 or stride < row) return 0;
    const rows = std.math.mul(usize, @as(usize, stride), @as(usize, h - 1)) catch return 0;
    const total = std.math.add(usize, rows, @as(usize, row)) catch return 0;
    const f: vision.Frame = .{ .px = p[0..total], .w = w, .h = h, .stride = stride };
    return d.pixels(f);
}

/// Run one deterministic query/command (see "help"). Writes at most `cap` bytes; returns the bytes written.
pub fn moonwake_desk_exec(s: ?*DeskSession, now_ns: u64, cmd: ?[*]const u8, cmd_len: u32, out: ?[*]u8, cap: usize) callconv(.c) usize {
    const sess = s orelse return 0;
    const o = out orelse return 0;
    const c: []const u8 = if (cmd) |p| p[0..@min(cmd_len, 1024)] else "";
    return sess.exec(now_ns, c, o[0..cap]);
}
