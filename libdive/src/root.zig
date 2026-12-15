//! libdive C ABI. See include/dive.h for the contract.
const std = @import("std");
const builtin = @import("builtin");
pub const abi = @import("abi.zig");
pub const config = @import("config.zig");
pub const engine = @import("engine.zig");
pub const damage = @import("damage.zig");
pub const elements = @import("elements.zig");
pub const policy = @import("policy.zig");
pub const intent = @import("intent.zig");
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
const Engine = engine.Engine;

/// The core never prints or touches the OS, even when a safety check fails: it traps, without formatting a message
/// (formatting needs a large stack buffer, hence compiler-rt's stack probe). Keeps the library free of libc, syscall
/// and compiler-rt dependencies in every build mode (scripts/check_symbols.sh). Tests keep readable panics.
pub const panic = if (builtin.is_test) std.debug.simple_panic else std.debug.no_panic;

const exported = !builtin.is_test;

comptime {
    if (exported) {
        @export(&dive_abi_version, .{ .name = "dive_abi_version" });
        @export(&dive_memory_size, .{ .name = "dive_memory_size" });
        @export(&dive_create, .{ .name = "dive_create" });
        @export(&dive_feed, .{ .name = "dive_feed" });
        @export(&dive_poll, .{ .name = "dive_poll" });
        @export(&dive_cancel, .{ .name = "dive_cancel" });
        @export(&dive_current_gen, .{ .name = "dive_current_gen" });
        @export(&dive_ax_delta, .{ .name = "dive_ax_delta" });
        @export(&dive_stats, .{ .name = "dive_stats" });
        @export(&dive_cursor_state, .{ .name = "dive_cursor_state" });
        @export(&dive_parse_intent, .{ .name = "dive_parse_intent" });
        @export(&dive_classify_risk, .{ .name = "dive_classify_risk" });
        @export(&dive_match_elements, .{ .name = "dive_match_elements" });
        @export(&dive_context_set_goal, .{ .name = "dive_context_set_goal" });
        @export(&dive_context_push, .{ .name = "dive_context_push" });
        @export(&dive_context_summary, .{ .name = "dive_context_summary" });
    }
}

pub fn dive_abi_version() callconv(.c) u32 {
    return abi.abi_version;
}

/// Accepts config revision 2 (struct_size == sizeof(dive_config)) and revision 1 (struct_size == 128, revision 1
/// semantics). Only struct_size bytes of the caller's struct are read.
pub fn dive_memory_size(cfg: ?*const abi.Config) callconv(.c) usize {
    const c = config.readConfig(cfg orelse return 0) orelse return 0;
    const l = Engine.layout(&c) orelse return 0;
    return l.total;
}

pub fn dive_create(cfg: ?*const abi.Config, mem: ?*anyopaque, len: usize, out: ?*?*Engine) callconv(.c) abi.Status {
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

pub fn dive_feed(e: ?*Engine, now_ns: u64, evs: ?[*]const abi.Event, n: u32, accepted: ?*u32) callconv(.c) abi.Status {
    var dummy: u32 = 0;
    const acc = accepted orelse &dummy;
    acc.* = 0;
    const eng = e orelse return .invalid;
    if (n == 0) return .ok;
    const p = evs orelse return .invalid;
    return eng.feed(now_ns, p[0..n], acc);
}

pub fn dive_poll(e: ?*Engine, now_ns: u64, out: ?[*]abi.Command, cap: u32, next_deadline_ns: ?*u64) callconv(.c) u32 {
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
/// (via dive_current_gen) and inside the engine at its next call.
pub fn dive_cancel(e: ?*Engine) callconv(.c) u32 {
    const eng = e orelse return 0;
    return eng.shared_gen.fetchAdd(1, .acq_rel) +% 1;
}

/// Thread-safe. Posting threads compare a command's `gen` with this before every input slice.
pub fn dive_current_gen(e: ?*const Engine) callconv(.c) u32 {
    const eng = e orelse return 0;
    return eng.shared_gen.load(.acquire);
}

pub fn dive_ax_delta(e: ?*const Engine, from: u64, buf: ?[*]u8, cap: usize) callconv(.c) usize {
    const eng = e orelse return 0;
    const b: []u8 = if (buf) |p| p[0..cap] else &.{};
    return eng.store.delta(from, b);
}

pub fn dive_stats(e: ?*Engine, out: ?*abi.Stats) callconv(.c) abi.Status {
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

pub fn dive_cursor_state(e: ?*const Engine, out: ?*abi.CursorState) callconv(.c) abi.Status {
    const eng = e orelse return .invalid;
    const o = out orelse return .invalid;
    o.* = eng.cursor.state;
    return .ok;
}

pub fn dive_parse_intent(ptr: ?[*]const u8, len: u32, out: ?*intent.Intent) callconv(.c) abi.Status {
    const o = out orelse return .invalid;
    if (len > 0 and ptr == null) return .invalid;
    const s: []const u8 = if (ptr) |p| p[0..len] else &.{};
    o.* = intent.parse(s);
    return .ok;
}

pub fn dive_classify_risk(label_ptr: ?[*]const u8, label_len: u32, action_kind: u32, is_secure: u32) callconv(.c) u32 {
    const s: []const u8 = if (label_ptr) |p| p[0..label_len] else &.{};
    return policy.classifyRisk(s, action_kind, is_secure != 0);
}

pub fn dive_match_elements(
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

pub fn dive_context_set_goal(e: ?*Engine, ptr: ?[*]const u8, len: u32) callconv(.c) abi.Status {
    const eng = e orelse return .invalid;
    if (len > 0 and ptr == null) return .invalid;
    const s: []const u8 = if (ptr) |p| p[0..len] else &.{};
    eng.ctx.setGoal(s);
    return .ok;
}

pub fn dive_context_push(e: ?*Engine, now_ns: u64, role: u32, ptr: ?[*]const u8, len: u32) callconv(.c) abi.Status {
    const eng = e orelse return .invalid;
    if (len > 0 and ptr == null) return .invalid;
    const s: []const u8 = if (ptr) |p| p[0..len] else &.{};
    eng.ctx.push(now_ns, eng.gen, role, s);
    return .ok;
}

pub fn dive_context_summary(e: ?*const Engine, buf: ?[*]u8, cap: usize) callconv(.c) usize {
    const eng = e orelse return 0;
    const b: []u8 = if (buf) |p| p[0..cap] else &.{};
    return eng.ctx.formatSummary(eng.focus_pid, eng.focus_window_id, eng.seq, eng.gen, b);
}

test {
    _ = @import("damage.zig");
    _ = @import("elements.zig");
    _ = @import("policy.zig");
    _ = @import("intent.zig");
    _ = @import("context.zig");
    _ = @import("cursor.zig");
    _ = @import("json.zig");
    _ = @import("sse.zig");
    _ = @import("ws.zig");
    _ = @import("keys.zig");
    _ = @import("framediff.zig");
    _ = @import("openai.zig");
    _ = @import("agent.zig");
    _ = @import("tests.zig");
}
