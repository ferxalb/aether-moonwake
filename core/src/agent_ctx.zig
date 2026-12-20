//! Agent glue for the context engine: typed ingestion, admission before dispatch, conversation rotation and
//! reconciliation of estimates with provider usage. Policy lives here; storage and compaction live in
//! session.zig / ctx_compact.zig; provider serialization stays in openai.zig.
const std = @import("std");
const provider = @import("provider.zig");
const openai = @import("openai.zig");
const json = @import("json.zig");
const budget = @import("ctx_budget.zig");
const compact = @import("ctx_compact.zig");
const hub_agent = @import("agent.zig");

const context = hub_agent.context;
const Agent = hub_agent.Agent;

/// Confirmed size of the provider-side conversation (last completed response: input + output; cached input
/// still occupies context). Never summed across responses: usage is cumulative along a chain.
pub const Remote = struct { tokens: u32 = 0, kind: budget.Accounting = .exact };

/// What the last admission decided, used to reconcile estimates when the response completes.
pub const Plan = struct {
    admitted: bool = false,
    /// Token budget for the history part of a rebuilt request.
    hist_tokens: u32 = std.math.maxInt(u32),
    /// Uncalibrated estimate of the text this request adds, the confirmed remote size it extends and its images.
    raw: u32 = 0,
    base: u32 = 0,
    img: u32 = 0,
    /// The last serialized request is within capacity even by the byte bound (see `verifySerialized`).
    guaranteed: bool = false,
};

pub const Verdict = enum(u8) { ok, rotated, capacity };

pub const Admit = struct {
    transport: openai.Transport,
    instructions: []const u8,
    image_bytes: usize,
    /// Upper bound of the live desktop map the request will carry.
    map_bytes: usize,
    local_tools: bool = true,
};

const tools_tokens = budget.estimateComptime(openai.local_tools_json) + 24;

/// Records one typed event; mandatory state that cannot be stored stops the task before the next dispatch.
pub fn remember(a: *Agent, kind: context.Kind, prov: context.Prov, text: []const u8) u32 {
    return a.ctx.add(kind, prov, a.gen, 0, text) catch {
        a.cap_fault = true;
        return 0;
    };
}

/// Forgets the provider-side conversation (rotation, lost state, reconnect). The portable session state stays.
pub fn dropRemote(a: *Agent) void {
    a.head_len = 0;
    a.pending_call_len = 0;
    a.remote = .{};
    a.ctx.forgetRemote();
}

fn fault(a: *Agent, msg: []const u8) Verdict {
    a.cap_fault = true;
    a.pushNote(.warning, msg);
    return .capacity;
}

/// Admission before dispatch: sizes the request, compacts the store by pressure level, rotates a chained
/// conversation that is near capacity (only at a request boundary, never mid-execution) and refuses to send
/// when the mandatory context cannot fit. Cost is O(notes + instructions) plus an occasional linear compaction.
pub fn admit(a: *Agent, o: Admit) Verdict {
    const l = a.cfg.limits;
    const th = a.cfg.thresholds;
    if (!l.declared and !a.window_noted) {
        a.window_noted = true;
        var nb: [128]u8 = undefined;
        a.pushNote(.status, std.fmt.bufPrint(&nb, "Model context window not configured; assuming {d} tokens.", .{l.context_window}) catch "");
    }
    const cap = budget.capacity(l) catch return fault(a, "Stopped: the context limits are invalid.");
    const ref = budget.reference(l, cap);
    const target = budget.targetTokens(ref, th);
    const cal = a.calib;
    const map_est: u32 = @intCast(@min((o.map_bytes +| 1) / 2, std.math.maxInt(u32)));
    var raw_tr = budget.estimate(a.notes[0..a.notes_len]);
    for (a.acked[0..a.n_acked]) |*c| {
        raw_tr +|= budget.estimate(c.idSlice()) +| budget.estimate(c.codeSlice()) +| budget.estimate(c.messageSlice()) +| 16;
    }
    for (0..a.n_fn) |i| {
        if (!a.fn_done[i]) continue;
        raw_tr +|= budget.estimate(a.fn_out[i][0..a.fn_out_len[i]]) + 16;
    }
    const raw_fixed = budget.estimate(o.instructions) +| (if (o.local_tools) tools_tokens else 0) +| map_est;
    const img: u32 = if (o.image_bytes > 0) l.image_tokens else 0;
    const over = l.request_overhead +| l.caps.replay_tokens;
    const fixed = cal.apply(raw_fixed) +| img +| over;
    const transient = cal.apply(raw_tr);
    const mandatory = fixed +| transient +| a.ctx.toks[0] +| 16;
    if (mandatory > cap) return fault(a, "Stopped: the mandatory context exceeds the model's input capacity.");

    _ = compact.run(&a.ctx, budget.level(fixed +| transient +| a.ctx.tokens(), ref, th), target -| (fixed +| transient));
    const hist_budget = target -| (fixed +| transient +| a.ctx.toks[0] +| 16);
    const hist_used = if (a.step > 1) @min(a.ctx.toks[1] +| a.ctx.toks[2], hist_budget) else 0;
    const fresh_need = fixed +| transient +| a.ctx.toks[0] +| 16 +| hist_used;
    a.plan = .{ .admitted = true, .hist_tokens = hist_budget, .img = img };
    var verdict: Verdict = .ok;
    if (a.head_len > 0 and o.transport == .websocket) {
        // a chained request still resends the instructions, tool schemas and the map: they are new input on every turn
        const delta = a.ctx.unsentTokens() +| transient +| fixed;
        const remote_need: u32 = switch (a.remote.kind) {
            .exact => a.remote.tokens +| delta,
            .estimated => cal.apply(a.remote.tokens) +| delta,
            .unknown => std.math.maxInt(u32),
        };
        if (remote_need > cap or budget.level(remote_need, ref, th) == .rotate) {
            if (fresh_need > cap) return fault(a, "Stopped: the rebuilt context exceeds the model's input capacity.");
            if (fresh_need < remote_need) {
                dropRemote(a);
                a.rotations += 1;
                verdict = .rotated;
            }
        }
        if (verdict == .ok) {
            a.plan.base = a.remote.tokens;
            a.plan.raw = raw_tr +| raw_fixed +| a.ctx.unsentTokens();
            return .ok;
        }
    }
    a.plan.raw = raw_fixed +| raw_tr +| a.ctx.toks[0] +| hist_used;
    return verdict;
}

/// Applies a completed response's usage: exact remote size, estimate calibration. Called once per response.
pub fn reconcile(a: *Agent, u: provider.Usage) void {
    const p = a.plan;
    if (u.input_tokens > 0) {
        a.calib.observe(p.raw, u.input_tokens -| p.base -| p.img);
        a.remote = .{ .tokens = u.input_tokens +| u.output_tokens, .kind = .exact };
    } else {
        const kind: budget.Accounting = if (a.cfg.limits.caps.exact_usage) .estimated else .unknown;
        a.remote = .{ .tokens = p.base +| p.raw +| p.img +| u.output_tokens, .kind = kind };
    }
}

test "admit rejects invalid limits and mandatory overflow before dispatch; accepts normal requests" {
    const t = std.testing;
    var a: Agent = .{};
    a.start(0, 1, "Open Notes");
    const o: Admit = .{ .transport = .http, .instructions = "be careful", .image_bytes = 1000, .map_bytes = 100 };
    try t.expectEqual(Verdict.ok, a.admit(o));
    a.cfg.limits = .{ .context_window = 1000, .reserved_output = 2000 };
    try t.expectEqual(Verdict.capacity, a.admit(o));
    try t.expect(a.cap_fault);
    var b: Agent = .{};
    b.start(0, 1, "Open Notes");
    b.cfg.limits = .{ .context_window = 8000, .reserved_output = 1000, .safety_margin = 500, .max_output = 0 };
    const big: [20000]u8 = @splat('x');
    try t.expectEqual(Verdict.capacity, b.admit(.{ .transport = .http, .instructions = &big, .image_bytes = 1, .map_bytes = 0 }));
}

test "a chained conversation near capacity rotates once, keeps protected state and resets the remote chain" {
    const t = std.testing;
    var a: Agent = .{};
    a.cfg.limits = .{ .context_window = 20_000, .reserved_output = 2_000, .safety_margin = 1_000, .max_output = 0, .image_tokens = 500 };
    a.start(0, 1, "Keep notes tidy");
    a.instruct(1, 2, "Never delete anything.");
    a.step = 3;
    a.head_len = 4;
    @memcpy(a.head[0..4], "resp");
    a.remote = .{ .tokens = 17_000, .kind = .exact };
    const o: Admit = .{ .transport = .websocket, .instructions = "i", .image_bytes = 1, .map_bytes = 0 };
    try t.expectEqual(Verdict.rotated, a.admit(o));
    try t.expectEqual(@as(u8, 0), a.head_len);
    try t.expectEqual(@as(u32, 1), a.rotations);
    try t.expectEqual(@as(u32, 0), a.ctx.remote_rev);
    try t.expect(a.ctx.latest(.correction) != null or a.ctx.latest(.instruction) != null);
    try t.expectEqual(Verdict.ok, a.admit(o));
}

/// Records a function call (name + arguments; set_text arguments are secrets and are never retained).
pub fn recordCall(a: *Agent, f: *const provider.FunctionCall) u32 {
    var buf: [64 + 1 + 1024]u8 = undefined;
    const name = f.nameSlice();
    @memcpy(buf[0..name.len], name);
    var n = name.len;
    if (!std.mem.eql(u8, name, "set_text") and f.args_len > 0) {
        buf[n] = ' ';
        @memcpy(buf[n + 1 ..][0..f.args_len], f.argsSlice());
        n += 1 + f.args_len;
    }
    return a.ctx.add(.tool_call, .local, a.gen, 0, buf[0..n]) catch 0;
}

/// Checks the request `writeRequest` actually serialized (map, tools, images, overhead and the chained remote
/// size included) against the input capacity. Returns false when it does not fit; the caller must not send it.
/// Two bounds, kept apart: the calibrated estimate decides, and `plan.guaranteed` records whether even the byte
/// bound (hypothesis: at most one token per serialized byte, exact usage for the remote) fits.
pub fn verifySerialized(a: *Agent, w: *const json.Writer, chained: bool) bool {
    const l = a.cfg.limits;
    const cap = budget.capacity(l) catch return false;
    const over = l.request_overhead +| l.caps.replay_tokens;
    const base_raw = if (chained) a.plan.base else 0;
    const base_est = if (chained and a.remote.kind == .estimated) a.calib.apply(base_raw) else base_raw;
    const exact_base = !chained or a.remote.kind == .exact;
    const est_text: u32, const bound_text: usize = if (w.opaque_len > 0 and w.opaque_ok) blk: {
        const text = w.buf[0..w.opaque_start];
        const tail = w.buf[w.opaque_start + w.opaque_len .. w.len];
        break :blk .{ budget.estimate(text) +| budget.estimate(tail), text.len + tail.len };
    } else .{ budget.estimate(w.buf[0..w.len]), w.len };
    const est = base_est +| a.calib.apply(est_text) +| a.plan.img +| over;
    const bound = base_est +| @as(u32, @intCast(@min(bound_text, std.math.maxInt(u32)))) +| a.plan.img +| over;
    a.plan.guaranteed = exact_base and bound <= cap;
    return est <= cap;
}
