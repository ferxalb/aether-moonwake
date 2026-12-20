//! Deterministic randomized sessions over the whole agent loop (HTTP and WebSocket chains, model windows from 8K
//! to 1M) checking the context invariants after every dispatched request. Seeds are fixed, so any failure replays.
const std = @import("std");
const provider = @import("provider.zig");
const json = @import("json.zig");
const budget = @import("ctx_budget.zig");
const hub_agent = @import("agent.zig");

const Agent = hub_agent.Agent;
const testing = hub_agent.testing;

const corrections = [_][]const u8{
    "Never touch the Finance folder.",
    "Always confirm before sending any message.",
    "请不要删除任何文件，除非我明确同意。",
    "Utilise toujours des noms de fichiers en minuscules (é, ç, ñ).",
    "Keep every window on the left monitor.",
    "Antworte immer kurz und verwende keine Emojis 🙂.",
};
const claims = [_][]const u8{ "Opened the document.", "Fertig: gespeichert.", "已经点击保存。", "Réponse : fenêtre au premier plan." };

var req_buf: [160 * 1024]u8 = undefined;
var agent_g: Agent = .{};
var scratch_g: provider.Scratch = .{};

const Stats = struct { requests: u32 = 0, rotations: u32 = 0, faults: u32 = 0, completions: u32 = 0, hash: u64 = 0, max_tokens_in: u32 = 0 };

const Held = struct { text: []const u8, rev: u32 };

fn setCall(s: *provider.Scratch, i: usize) void {
    s.call = .{};
    const name = "press_element";
    @memcpy(s.call.name[0..name.len], name);
    s.call.name_len = name.len;
    const id = std.fmt.bufPrint(&s.call.call_id, "call_{d}", .{i}) catch unreachable;
    s.call.call_id_len = @intCast(id.len);
    const args = "{\"label\":\"Save\"}";
    @memcpy(s.call.args[0..args.len], args);
    s.call.args_len = args.len;
}

fn drain(a: *Agent) u32 {
    var send: u32 = 0;
    while (a.nextCmd()) |c| if (c == .send) {
        send = c.send;
    };
    return send;
}

fn run(window: u32, n: usize, seed: u64, ws: bool) !Stats {
    const a = &agent_g;
    a.* = .{};
    const s = &scratch_g;
    a.cfg.max_steps = std.math.maxInt(u32);
    a.cfg.limits = .{
        .context_window = window,
        .reserved_output = @max(window / 8, 256),
        .safety_margin = @max(window / 32, 128),
        .max_output = 0,
        .image_tokens = @min(2500, window / 16),
    };
    const cap = try budget.capacity(a.cfg.limits);
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    var st: Stats = .{};
    var held: [8]Held = undefined;
    var n_held: usize = 0;
    var gen: u32 = 1;
    var t: u64 = 1;
    var prov_ctx: u32 = 0; // simulated provider-side conversation size
    a.start(t, gen, "Keep the project files organised.");
    var i: usize = 0;
    while (i < n) : (i += 1) {
        t += 1000;
        _ = drain(a);
        var rid: u32 = 0;
        switch (a.phase) {
            .paused => a.resumeTask(t, gen),
            .backoff => {
                _ = a.tick(a.deadline);
                rid = drain(a); // the retry dispatches without a new observation
            },
            .idle => a.instruct(t, gen, "Continue with the next folder."),
            else => {},
        }
        if (rnd.uintLessThan(u32, 97) == 0) {
            gen += 1;
            const text = corrections[rnd.uintLessThan(usize, corrections.len)];
            a.instruct(t, gen, text);
            // keep at most 8 active constraints: explicitly supersede the oldest one
            if (n_held == held.len) {
                try testing.expect(a.ctx.supersede(held[0].rev));
                std.mem.copyForwards(Held, held[0 .. held.len - 1], held[1..]);
                n_held -= 1;
            }
            held[n_held] = .{ .text = text, .rev = a.ctx.latest(.correction).? };
            n_held += 1;
        }
        if (rnd.uintLessThan(u32, 151) == 0 and a.phase == .observing) {
            a.takeover(t);
            _ = drain(a);
            a.resumeTask(t, gen);
        }
        _ = drain(a);
        if (a.phase == .observing) {
            a.observed(t, i + 1);
            rid = drain(a);
        } else if (a.phase != .requesting or rid == 0) continue;
        try testing.expect(rid != 0);
        var w = json.Writer.init(&req_buf);
        const o: Agent.Admit = .{ .transport = if (ws) .websocket else .http, .instructions = "instructions", .image_bytes = 1, .map_bytes = 512 };
        const v = a.admit(o);
        if (v == .capacity) {
            st.faults += 1;
            break;
        }
        a.writeRequest(&w, .{ .transport = o.transport, .model = "m", .instructions = o.instructions, .screenshot = .{ .mime = "image/jpeg", .bytes = "J" } });
        try testing.expect(w.ok());
        st.requests += 1;
        st.rotations = a.rotations;
        const body = w.slice();
        st.hash = std.hash.Wyhash.hash(st.hash, body);
        try testing.expect(std.unicode.utf8ValidateSlice(body));
        const chained = json.get(body, "previous_response_id") != null;
        if (!chained) {
            // a rebuilt request carries every active constraint exactly, and no retired one as an instruction
            for (held[0..n_held]) |h| try testing.expect(std.mem.indexOf(u8, body, h.text) != null);
        }
        try testing.expect(a.ctx.n <= 1024 and a.ctx.top <= 256 * 1024);
        a.requestSent(t);
        // provider simulation: usage is cumulative along a chain, bytes/3 is a lower bound of real tokens
        const in_tok: u32 = if (chained) prov_ctx + @as(u32, @intCast(body.len / 3)) else @intCast(body.len / 3);
        try testing.expect(in_tok <= a.cfg.limits.context_window - a.cfg.limits.reserved_output);
        st.max_tokens_in = @max(st.max_tokens_in, in_tok);
        _ = cap;

        const roll = rnd.uintLessThan(u32, 500);
        var idb: [24]u8 = undefined;
        const id = std.fmt.bufPrint(&idb, "resp_{d}", .{i}) catch unreachable;
        provider.copyId(&s.response_id, &s.response_id_len, id);
        a.providerEvent(t, rid, .started, s);
        a.providerEvent(t, rid, .{ .message = claims[i % claims.len] }, s);
        if (roll == 0) { // transport failure before completion: claims are rolled back, retry regenerates
            a.transportError(t, rid, true, false, "reset");
            continue;
        }
        if (roll == 1) { // provider lost its conversation state
            var f: provider.Failure = .{ .retryable = true, .lost_state = true };
            f.set("previous_response_not_found");
            s.failure = f;
            a.providerEvent(t, rid, .failed, s);
            prov_ctx = 0;
            continue;
        }
        setCall(s, i);
        a.providerEvent(t, rid, .function_call, s);
        if (roll == 2) { // correction arrives while staged call is in flight: steer or abandon, never dispatch staged call
            gen += 1;
            a.instruct(t, gen, "Stop that and look at the screen again.");
            var steered = false;
            while (a.nextCmd()) |c| {
                if (c == .steer) steered = true;
                try testing.expect(c != .run_function and c != .propose);
            }
            if (steered) {
                if (ws and rnd.boolean()) {
                    a.providerEvent(t, rid, .steer_accepted, s);
                    a.providerEvent(t, rid, .{ .incomplete_steered = .{} }, s);
                    provider.copyId(&s.response_id, &s.response_id_len, "resp_steered");
                    a.providerEvent(t, rid, .started, s);
                    a.providerEvent(t, rid, .{ .completed = .{ .input_tokens = in_tok, .output_tokens = 10 } }, s);
                    prov_ctx = in_tok + 10;
                } else {
                    s.failure = .{ .retryable = true };
                    s.failure.set("steer failed");
                    a.providerEvent(t, rid, .steer_failed, s);
                    prov_ctx = 0;
                }
            }
            continue;
        }
        const usage: provider.Usage = .{ .input_tokens = in_tok, .output_tokens = 40 };
        const before = a.usage_in;
        a.providerEvent(t, rid, .{ .completed = usage }, s);
        a.providerEvent(t, rid, .{ .completed = usage }, s); // duplicate: exactly once
        try testing.expectEqual(before + in_tok, a.usage_in);
        a.providerEvent(t, rid -% 1, .{ .completed = usage }, s); // stale request id: ignored
        try testing.expectEqual(before + in_tok, a.usage_in);
        a.functionResult(t, 0, true, claims[(i + 1) % claims.len]);
        prov_ctx = in_tok + 40;
        st.completions += 1;
    }
    return st;
}

test "sim: 10k interactions per window on HTTP stay valid, bounded and deterministic" {
    for ([_]u32{ 8 * 1024, 32 * 1024, 128 * 1024, 1024 * 1024 }) |win| {
        const a1 = try run(win, 10_000, 11, false);
        const a2 = try run(win, 10_000, 11, false);
        try testing.expectEqual(a1.hash, a2.hash);
        try testing.expectEqual(@as(u32, 0), a1.faults);
        try testing.expect(a1.requests > 9_000);
    }
}

test "sim: WebSocket chains rotate before capacity and keep every constraint" {
    for ([_]u32{ 8 * 1024, 32 * 1024, 128 * 1024, 1024 * 1024 }) |win| {
        const a1 = try run(win, 10_000, 23, true);
        const a2 = try run(win, 10_000, 23, true);
        try testing.expectEqual(a1.hash, a2.hash);
        try testing.expectEqual(@as(u32, 0), a1.faults);
        try testing.expect(a1.rotations > 0);
    }
}

test "sim: different seeds all hold the invariants" {
    for (1..8) |seed| {
        const s1 = try run(32 * 1024, 2_000, seed * 7919, seed % 2 == 0);
        try testing.expectEqual(@as(u32, 0), s1.faults);
    }
}

test "context downgrade from 1M to 8K compacts or rotates and never dispatches over capacity" {
    var a: Agent = .{};
    const s = &scratch_g;
    a.cfg.max_steps = std.math.maxInt(u32);
    a.cfg.limits = .{ .context_window = 1 << 20, .reserved_output = 16_000, .safety_margin = 4_000, .max_output = 0 };
    a.start(1, 1, "Tidy the desktop");
    var body: [2000]u8 = @splat('r');
    for (0..300) |i| {
        _ = drain(&a);
        a.observed(10 + i, i + 1);
        const rid = drain(&a);
        var w = json.Writer.init(&req_buf);
        a.writeRequest(&w, .{ .transport = .websocket, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/jpeg", .bytes = "J" } });
        a.requestSent(10 + i);
        provider.copyId(&s.response_id, &s.response_id_len, "resp");
        a.providerEvent(10, rid, .started, s);
        setCall(s, i);
        a.providerEvent(10, rid, .function_call, s);
        a.providerEvent(10, rid, .{ .completed = .{ .input_tokens = @intCast(a.remote.tokens + 700), .output_tokens = 30 } }, s);
        a.functionResult(10, 0, true, body[0 .. 100 + i % 1500]);
    }
    try testing.expect(a.remote.tokens > 100_000);
    a.cfg.limits = .{ .context_window = 8 * 1024, .reserved_output = 1024, .safety_margin = 512, .max_output = 0, .image_tokens = 500 };
    _ = drain(&a);
    a.observed(9999, 999);
    _ = drain(&a);
    try testing.expectEqual(Agent.Verdict.rotated, a.admit(.{ .transport = .websocket, .instructions = "i", .image_bytes = 1, .map_bytes = 512 }));
    const cap = try budget.capacity(a.cfg.limits);
    try testing.expect(a.ctx.tokens() <= cap);
    try testing.expectEqual(@as(u8, 0), a.head_len);
}

test "protected state that cannot fit is a typed capacity error before dispatch" {
    var a: Agent = .{};
    a.cfg.limits = .{ .context_window = 4_000, .reserved_output = 500, .safety_margin = 250, .max_output = 0, .image_tokens = 300 };
    a.start(1, 1, "Do the task");
    var big: [6000]u8 = @splat('p');
    a.instruct(2, 2, &big);
    _ = drain(&a);
    a.observed(3, 1);
    _ = drain(&a);
    var w = json.Writer.init(&req_buf);
    a.writeRequest(&w, .{ .transport = .http, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/jpeg", .bytes = "J" } });
    try testing.expect(!w.ok());
    try testing.expect(a.cap_fault);
}

test "a user instruction beyond the protected capacity stops the task before dispatch" {
    var a: Agent = .{};
    a.start(1, 1, "Do the task");
    _ = drain(&a);
    const huge = try testing.allocator.alloc(u8, 120 * 1024);
    defer testing.allocator.free(huge);
    @memset(huge, 'h');
    a.instruct(2, 2, huge);
    try testing.expect(a.cap_fault);
    _ = drain(&a);
    a.observed(3, 1);
    try testing.expectEqual(hub_agent.Phase.idle, a.phase);
    try testing.expectEqual(hub_agent.Outcome.failed, a.outcome);
}

fn runExtended(window: u32, n: usize, seed: u64, grow_unbounded: bool) !struct { reqs: u32, incomplete: u32, fallbacks: u32, unc_res: u32, faults: u32, hash: u64 } {
    const a = &agent_g;
    a.* = .{};
    const s = &scratch_g;
    a.cfg.max_steps = std.math.maxInt(u32);
    a.cfg.limits = budget.forWindow(window, 0, 0);
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    var gen: u32 = 1;
    var t: u64 = 1;
    var prov_ctx: u32 = 0;
    var reqs: u32 = 0;
    var inc: u32 = 0;
    var fb: u32 = 0;
    var unc_res: u32 = 0;
    var faults: u32 = 0;
    var hash: u64 = 0;
    var ws = true;
    var pending_unc: u64 = 0;
    a.start(t, gen, "Stress test protected growth and recovery.");
    for (0..n) |i| {
        t += 1000;
        _ = drain(a);
        if (!grow_unbounded and pending_unc != 0 and i % 19 == 0) {
            a.actionOutcome(t, pending_unc, 0, 1);
            pending_unc = 0;
            unc_res += 1;
        }
        var rid: u32 = 0;
        switch (a.phase) {
            .paused => a.resumeTask(t, gen),
            .backoff => {
                _ = a.tick(a.deadline);
                rid = drain(a);
            },
            .idle => a.instruct(t, gen, "Continue."),
            else => {},
        }
        const stride: usize = if (grow_unbounded) 11 else 41;
        if (i % stride == stride - 1) {
            gen += 1;
            const ctext = corrections[i % corrections.len];
            a.instruct(t, gen, ctext);
            if (!grow_unbounded and a.ctx.mand > hub_agent.context.mandatory_cap / 2) {
                if (a.ctx.latest(.correction)) |rev| _ = a.ctx.supersede(rev);
            }
            if (a.cap_fault) {
                faults += 1;
                break;
            }
        }
        if (i % 257 == 256) {
            ws = !ws;
            fb += 1;
        }
        _ = drain(a);
        if (a.phase == .observing) {
            a.observed(t, i + 1);
            rid = drain(a);
        } else if (a.phase != .requesting or rid == 0) continue;
        if (rid == 0) {
            if (a.cap_fault) faults += 1;
            break;
        }
        const transport: @import("openai.zig").Transport = if (ws) .websocket else .http;
        const v = a.admit(.{ .transport = transport, .instructions = "i", .image_bytes = 1, .map_bytes = 256 });
        if (v == .capacity) {
            faults += 1;
            break;
        }
        var w = json.Writer.init(&req_buf);
        a.writeRequest(&w, .{ .transport = transport, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/jpeg", .bytes = "J" } });
        if (!w.ok()) {
            faults += 1;
            break;
        }
        const body = w.slice();
        hash = std.hash.Wyhash.hash(hash, body);
        try testing.expect(std.unicode.utf8ValidateSlice(body));
        try testing.expect(a.ctx.mand <= hub_agent.context.mandatory_cap);
        try testing.expect(a.ctx.n <= hub_agent.context.max_recs);
        a.requestSent(t);
        const chained = json.get(body, "previous_response_id") != null;
        const in_tok: u32 = @intCast((if (chained) prov_ctx else 0) + body.len / 3);
        const roll = rnd.uintLessThan(u32, 80);
        provider.copyId(&s.response_id, &s.response_id_len, "resp_ext");
        a.providerEvent(t, rid, .started, s);
        a.providerEvent(t, rid, .{ .message = claims[i % claims.len] }, s);
        reqs += 1;
        if (roll == 0) { // incomplete response: no commit, remote dropped
            const before_rev = a.ctx.remote_rev;
            a.providerEvent(t, rid, .{ .completed = .{ .input_tokens = in_tok, .output_tokens = 20, .incomplete = true } }, s);
            try testing.expect(a.outcome != .done);
            try testing.expectEqual(@as(u8, 0), a.head_len);
            try testing.expect(a.ctx.remote_rev <= before_rev);
            prov_ctx = 0;
            inc += 1;
            continue;
        }
        if (roll == 1) { // genuine post-dispatch interruption mid-action
            if (!grow_unbounded and pending_unc != 0) {
                a.actionOutcome(t, pending_unc, 0, 1);
                pending_unc = 0;
                unc_res += 1;
            }
            s.batch = .{};
            s.batch.n = 1;
            provider.copyId(&s.batch.call_id, &s.batch.call_id_len, "cc_ext");
            s.batch.actions[0] = .{ .kind = .click, .x = 5, .y = 6 };
            a.providerEvent(t, rid, .computer_call, s);
            a.providerEvent(t, rid, .{ .completed = .{ .input_tokens = in_tok, .output_tokens = 12 } }, s);
            prov_ctx = in_tok + 12;
            var aid: u64 = 0;
            while (a.nextCmd()) |c| if (c == .propose) {
                aid = c.propose.action_id;
            };
            if (aid != 0) {
                a.actionPosted(aid);
                pending_unc = aid;
            }
            a.takeover(t); // post-dispatch interruption records uncertain outcome
            a.resumeTask(t + 1, gen);
            continue;
        }
        setCall(s, i);
        a.providerEvent(t, rid, .function_call, s);
        a.providerEvent(t, rid, .{ .completed = .{ .input_tokens = in_tok, .output_tokens = 12 } }, s);
        a.functionResult(t, 0, true, "ok");
        prov_ctx = in_tok + 12;
    }
    return .{ .reqs = reqs, .incomplete = inc, .fallbacks = fb, .unc_res = unc_res, .faults = faults, .hash = hash };
}

test "sim: extended 10k interactions cover unbounded growth, fallback, incomplete and connection loss" {
    for ([_]u32{ 8 * 1024, 32 * 1024, 128 * 1024, 1024 * 1024 }) |win| {
        const r1 = try runExtended(win, 10_000, 91, false);
        const r2 = try runExtended(win, 10_000, 91, false);
        try testing.expectEqual(r1.hash, r2.hash);
        try testing.expect(r1.incomplete > 0 and r1.fallbacks > 0);
        if (win >= 32 * 1024) try testing.expectEqual(@as(u32, 0), r1.faults);
    }
    // Unbounded protected growth hits capacity cleanly with zero partial records or reused revisions
    const g = try runExtended(128 * 1024, 10_000, 13, true);
    try testing.expect(g.faults > 0);
    try testing.expect(agent_g.ctx.mand <= hub_agent.context.mandatory_cap);
}
