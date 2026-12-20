//! Context-engine benchmark (ReleaseFast). Drives the public Agent API with deterministic synthetic sessions.
//! Includes:
//!   1. Unpaced microbenchmark (retained for comparison against baseline 8e038fb and candidate f6cfb20).
//!   2. Equivalent-output HTTP check vs richer-context HTTP reporting latency, throughput and ns/byte.
//!   3. Time-paced synthetic streaming through sse.Parser -> openai.decodeResponsesEvent -> Agent.providerEvent
//!      at 1,000 and 3,000 events/s plus 4x bursts (NOT tokens/s, NOT live-provider measurements).
//! Usage: bench-context [--quick]
const std = @import("std");
const moonwake = @import("moonwake");
const builtin = @import("builtin");
const provider = moonwake.provider;
const json = moonwake.json;
const Agent = moonwake.agent.Agent;

var io_g: std.Io = undefined;
fn now() u64 {
    return @intCast(std.Io.Timestamp.now(io_g, .awake).nanoseconds);
}

const has_limits = @hasField(moonwake.agent.Config, "limits");
const has_admit = @hasDecl(Agent, "admit");

const Samples = struct {
    v: []u64,
    n: usize = 0,
    fn add(s: *Samples, x: u64) void {
        if (s.n < s.v.len) {
            s.v[s.n] = x;
            s.n += 1;
        }
    }
    fn pct(s: *Samples, p: f64) u64 {
        if (s.n == 0) return 0;
        const x = s.v[0..s.n];
        std.mem.sort(u64, x, {}, std.sort.asc(u64));
        return x[@intFromFloat(@as(f64, @floatFromInt(x.len - 1)) * p)];
    }
    fn emit(s: *Samples, out: *std.Io.Writer, name: []const u8, extra: []const u8) !void {
        var sum: u128 = 0;
        for (s.v[0..s.n]) |x| sum += x;
        const mean: u64 = if (s.n > 0) @intCast(sum / s.n) else 0;
        try out.print("{{\"bench\":\"{s}\",\"n\":{d},\"mean_ns\":{d},\"p50_ns\":{d},\"p95_ns\":{d},\"p99_ns\":{d},\"max_ns\":{d}{s}}}\n", .{
            name, s.n, mean, s.pct(0.5), s.pct(0.95), s.pct(0.99), s.pct(1.0), extra,
        });
        try out.flush();
        s.n = 0;
    }
};

var scratch: provider.Scratch = .{};
var req_buf: [256 * 1024]u8 = undefined;
var agent_g: Agent = .{};
var instr_buf: [1800]u8 = @splat('i');
var sse_buf: [8192]u8 = undefined;
var sse_line: [8192]u8 = undefined;

const texts = [_][]const u8{
    "Opened the document and located the Save control.",
    "Fertig: Das Formular wurde ausgefüllt und gespeichert.",
    "已经点击保存按钮，等待确认对话框出现。",
    "Next I will press the Increment button and verify the counter.",
    "Réponse : la fenêtre « Préférences » est maintenant au premier plan.",
};

fn drainCmds(a: *Agent) u32 {
    var send: u32 = 0;
    while (a.nextCmd()) |c| {
        if (c == .send) send = c.send;
    }
    return send;
}

fn setId(id: []const u8) void {
    provider.copyId(&scratch.response_id, &scratch.response_id_len, id);
}

const Session = struct { window: u32, n: usize, http: bool, seed: u64, label_suffix: []const u8 = "" };

fn runSession(gpa: std.mem.Allocator, out: *std.Io.Writer, cfg: Session) !void {
    const a = &agent_g;
    a.* = .{};
    a.cfg.max_steps = std.math.maxInt(u32);
    if (has_limits) {
        a.cfg.limits = .{ .context_window = cfg.window, .max_input = cfg.window, .max_output = cfg.window / 4, .reserved_output = cfg.window / 8, .safety_margin = cfg.window / 32, .working_target = 0 };
    }
    var t_req: Samples = .{ .v = try gpa.alloc(u64, cfg.n) };
    var t_ev: Samples = .{ .v = try gpa.alloc(u64, cfg.n) };
    var t_adm: Samples = .{ .v = try gpa.alloc(u64, cfg.n) };
    var t_cmp: Samples = .{ .v = try gpa.alloc(u64, cfg.n) };
    var t_ph: [4]Samples = undefined;
    for (&t_ph) |*p| p.* = .{ .v = try gpa.alloc(u64, cfg.n) };
    defer for (&t_ph) |*p| gpa.free(p.v);
    defer gpa.free(t_cmp.v);
    defer gpa.free(t_req.v);
    defer gpa.free(t_ev.v);
    defer gpa.free(t_adm.v);
    var prng = std.Random.DefaultPrng.init(cfg.seed);
    const rnd = prng.random();

    a.start(0, 1, "Keep the project files organised and never delete anything without asking me first.");
    var gen: u32 = 1;
    var req_bytes_max: usize = 0;
    var req_bytes_sum: u64 = 0;
    var req_ns_sum: u64 = 0;
    var ok_requests: usize = 0;
    var failed: bool = false;
    var tclock: u64 = 1;
    var prov_ctx: u32 = 0;
    var held: [8]u32 = undefined;
    var n_held: usize = 0;
    var big: [3000]u8 = @splat('x');
    var i: usize = 0;
    while (i < cfg.n) : (i += 1) {
        tclock += 1_000_000;
        _ = drainCmds(a);
        if (i % 97 == 96) {
            gen += 1;
            a.instruct(tclock, gen, "Correction: also keep every file name lowercase, ignore the earlier naming rule.");
            if (has_admit) {
                held[n_held % held.len] = a.ctx.latest(.correction).?;
                n_held += 1;
                if (n_held > held.len) _ = a.ctx.supersede(held[n_held % held.len]);
            }
            _ = drainCmds(a);
        }
        if (a.phase == .backoff or a.phase == .idle) break;
        a.observed(tclock, i + 1);
        const rid = drainCmds(a);
        if (rid == 0) {
            failed = true;
            break;
        }
        var w = json.Writer.init(&req_buf);
        const t0 = now();
        if (has_admit) {
            const c0 = a.ctx.stats.compactions;
            const v = a.admit(.{ .transport = if (cfg.http) .http else .websocket, .instructions = &instr_buf, .image_bytes = 100_000, .map_bytes = 4096 });
            const dt = now() - t0;
            if (a.ctx.stats.compactions != c0) t_cmp.add(dt) else t_adm.add(dt);
            if (v == .capacity) {
                failed = true;
                break;
            }
        }
        const t1 = now();
        a.writeRequest(&w, .{ .transport = if (cfg.http) .http else .websocket, .model = "m", .instructions = "instructions", .screenshot = .{ .mime = "image/jpeg", .bytes = "J" } });
        const dt_req = now() - t1;
        t_req.add(dt_req);
        req_ns_sum += dt_req;
        if (!w.ok()) {
            failed = true;
            break;
        }
        req_bytes_max = @max(req_bytes_max, w.len);
        req_bytes_sum += w.len;
        ok_requests += 1;
        a.requestSent(tclock);

        const chained = std.mem.indexOf(u8, w.slice(), "previous_response_id") != null;
        const in_tok: u32 = @intCast(@min((if (chained) prov_ctx else 0) + w.len / 4, std.math.maxInt(u32)));
        prov_ctx = in_tok + 40;
        const e0 = now();
        var idb: [24]u8 = undefined;
        setId(std.fmt.bufPrint(&idb, "resp_{d}", .{i}) catch unreachable);
        a.providerEvent(tclock, rid, .started, &scratch);
        const p0 = now();
        a.providerEvent(tclock, rid, .{ .message = texts[i % texts.len] }, &scratch);
        t_ph[0].add(now() - p0);
        const f = &scratch.call;
        f.* = .{};
        @memcpy(f.name[0..13], "press_element");
        f.name_len = 13;
        const cid = std.fmt.bufPrint(&f.call_id, "call_{d}", .{i}) catch unreachable;
        f.call_id_len = @intCast(cid.len);
        @memcpy(f.args[0..16], "{\"label\":\"Save\"}");
        f.args_len = 16;
        const p1 = now();
        a.providerEvent(tclock, rid, .function_call, &scratch);
        t_ph[1].add(now() - p1);
        const p2 = now();
        a.providerEvent(tclock, rid, .{ .completed = .{ .input_tokens = in_tok, .output_tokens = 40 } }, &scratch);
        t_ph[3].add(now() - p2);
        _ = drainCmds(a);
        const res_len: usize = if (i % 211 == 0) big.len else rnd.intRangeAtMost(usize, 8, 120);
        const p3 = now();
        a.functionResult(tclock, 0, true, big[0..res_len]);
        t_ph[2].add(now() - p3);
        t_ev.add(now() - e0);
        _ = drainCmds(a);
    }
    const mean_bytes = if (ok_requests > 0) req_bytes_sum / ok_requests else 0;
    const ns_per_byte_milli: u64 = if (req_bytes_sum > 0) @intCast(@as(u128, req_ns_sum) * 1000 / req_bytes_sum) else 0;
    const rps: u64 = if (req_ns_sum > 0) @intCast(@as(u128, ok_requests) * std.time.ns_per_s / req_ns_sum) else 0;
    var ex: [380]u8 = undefined;
    const base = std.fmt.bufPrint(&ex, ",\"window\":{d},\"http\":{},\"interactions\":{d},\"ok_requests\":{d},\"failed\":{},\"req_bytes_max\":{d},\"req_bytes_mean\":{d},\"ns_per_byte_milli\":{d},\"req_per_s\":{d}", .{
        cfg.window, cfg.http, i, ok_requests, failed, req_bytes_max, mean_bytes, ns_per_byte_milli, rps,
    }) catch unreachable;
    var nm: [64]u8 = undefined;
    const tr = if (cfg.http) "http" else "ws";
    try t_req.emit(out, std.fmt.bufPrint(&nm, "request_build_{d}k_{s}{s}", .{ cfg.window / 1024, tr, cfg.label_suffix }) catch unreachable, base);
    try t_ev.emit(out, std.fmt.bufPrint(&nm, "event_ingest_{d}k_{s}{s}", .{ cfg.window / 1024, tr, cfg.label_suffix }) catch unreachable, "");
    for (&t_ph, [_][]const u8{ "message", "call_stage", "result", "completed_barrier" }) |*p, ph| try p.emit(out, std.fmt.bufPrint(&nm, "ingest_phase_{s}_{d}k_{s}{s}", .{ ph, cfg.window / 1024, tr, cfg.label_suffix }) catch unreachable, "");
    if (has_admit) {
        const nc = t_cmp.n;
        try t_adm.emit(out, std.fmt.bufPrint(&nm, "admission_{d}k_{s}{s}", .{ cfg.window / 1024, tr, cfg.label_suffix }) catch unreachable, "");
        var cx: [64]u8 = undefined;
        try t_cmp.emit(out, std.fmt.bufPrint(&nm, "admission_with_compaction_{d}k_{s}{s}", .{ cfg.window / 1024, tr, cfg.label_suffix }) catch unreachable, std.fmt.bufPrint(&cx, ",\"rotations\":{d},\"compacting_admissions\":{d}", .{ a.rotations, nc }) catch unreachable);
    }
}

fn runStreamMicro(gpa: std.mem.Allocator, out: *std.Io.Writer, n: usize, rate: u32, bytes_per_event: usize, tokens_per_event: u32, label: []const u8) !void {
    const a = &agent_g;
    a.* = .{};
    a.cfg.max_steps = std.math.maxInt(u32);
    var s: Samples = .{ .v = try gpa.alloc(u64, n) };
    defer gpa.free(s.v);
    a.start(0, 1, "stream");
    _ = drainCmds(a);
    a.observed(1, 1);
    const rid = drainCmds(a);
    var w = json.Writer.init(&req_buf);
    a.writeRequest(&w, .{ .transport = .http, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/jpeg", .bytes = "J" } });
    a.requestSent(2);
    setId("resp_stream");
    a.providerEvent(3, rid, .started, &scratch);
    var d: [256]u8 = @splat('a');
    var sum: u64 = 0;
    for (0..n) |_| {
        const t0 = now();
        a.providerEvent(4, rid, .{ .text_delta = d[0..bytes_per_event] }, &scratch);
        _ = drainCmds(a);
        const dt = now() - t0;
        s.add(dt);
        sum += dt;
    }
    var ex: [240]u8 = undefined;
    const util_ppm = sum / @max(n, 1) * rate / 1000;
    const extra = std.fmt.bufPrint(&ex, ",\"microbenchmark_unpaced\":true,\"events_per_s\":{d},\"nominal_tokens_per_event\":{d},\"core_util_ppm\":{d}", .{ rate, tokens_per_event, util_ppm }) catch unreachable;
    try s.emit(out, label, extra);
}

const PacedCtx = struct {
    a: *Agent,
    rid: u32,
    s: *provider.Scratch,
    delivered: u64 = 0,
    cancelled: bool = false,
    fn onSse(ctx: *PacedCtx, ev: moonwake.sse.Event) void {
        if (ctx.cancelled) return;
        const decoded = moonwake.openai.decodeResponsesEvent(ev.data, ctx.s);
        ctx.a.providerEvent(now(), ctx.rid, decoded, ctx.s);
        _ = drainCmds(ctx.a);
        ctx.delivered += 1;
    }
};

fn sleepUntil(due_ns: u64) bool {
    while (true) {
        const t = now();
        if (t >= due_ns) return true;
        const rem = due_ns - t;
        if (rem > 50_000) {
            std.Io.sleep(io_g, std.Io.Duration.fromNanoseconds(@intCast(rem)), .awake) catch return false;
        } else std.atomic.spinLoopHint();
    }
}

fn cpuNowNs() ?u64 {
    const res = std.Io.Clock.cpu_process.resolution(io_g) catch return null;
    if (res.nanoseconds == 0) return null;
    const ns = std.Io.Clock.cpu_process.now(io_g).nanoseconds;
    if (ns < 0) return null;
    return @intCast(ns);
}

/// Time-paced synthetic SSE streaming through sse.Parser -> openai.decodeResponsesEvent -> Agent.providerEvent.
/// Events are scheduled against an independent wall clock (`start + k * interval`), with optional 4x bursts.
fn runPacedStream(gpa: std.mem.Allocator, out: *std.Io.Writer, label: []const u8, base_eps: u32, duration_ms: u64, burst_4x: bool) !void {
    const a = &agent_g;
    a.* = .{};
    a.cfg.max_steps = std.math.maxInt(u32);
    a.start(0, 1, "paced-stream");
    _ = drainCmds(a);
    a.observed(1, 1);
    const rid = drainCmds(a);
    var w = json.Writer.init(&req_buf);
    a.writeRequest(&w, .{ .transport = .http, .model = "m", .instructions = "i", .screenshot = .{ .mime = "image/jpeg", .bytes = "J" } });
    a.requestSent(2);
    setId("resp_paced");
    a.providerEvent(3, rid, .started, &scratch);

    const sse_ev = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"tok_\"}\n\n";
    var parser = moonwake.sse.Parser.init(&sse_buf, &sse_line);
    var pctx: PacedCtx = .{ .a = a, .rid = rid, .s = &scratch };
    const total_events: usize = @intCast(duration_ms * base_eps / 1000 * (if (burst_4x) @as(u64, 2) else 1));
    var q_lat: Samples = .{ .v = try gpa.alloc(u64, total_events) };
    defer gpa.free(q_lat.v);

    const start = now();
    const cpu0 = cpuNowNs();
    var cursor_ns: u64 = 0;
    var max_est_backlog: u32 = 0;
    var drops: u64 = 0;
    const queue_cap: u32 = 256;
    var scheduled: usize = 0;
    var sleep_cancelled = false;
    while (scheduled < total_events) : (scheduled += 1) {
        const in_burst = burst_4x and ((scheduled % 400) < 200);
        const eff_eps = if (in_burst) base_eps * 4 else base_eps;
        cursor_ns += std.time.ns_per_s / eff_eps;
        const due = start + cursor_ns;
        if (!sleepUntil(due)) {
            sleep_cancelled = true;
            break;
        }
        const t_now = now();
        const est_backlog: u32 = @intCast(@min((t_now -| due) / (std.time.ns_per_s / eff_eps) + 1, std.math.maxInt(u32)));
        if (est_backlog > max_est_backlog) max_est_backlog = est_backlog;
        if (est_backlog > queue_cap) {
            drops += 1;
            continue;
        }
        parser.feed(sse_ev, &pctx, PacedCtx.onSse);
        q_lat.add(now() -| due);
    }
    const wall_ns = now() -| start;
    const cpu1 = cpuNowNs();
    const cpu_us: ?u64 = if (cpu0 != null and cpu1 != null) (cpu1.? -| cpu0.?) / 1000 else null;
    const t_c0 = now();
    pctx.cancelled = true;
    a.stop(t_c0);
    _ = drainCmds(a);
    const cancel_ns = now() -| t_c0;
    const delivered_eps: u64 = if (wall_ns > 0) @intCast(@as(u128, pctx.delivered) * std.time.ns_per_s / wall_ns) else 0;
    var ex: [384]u8 = undefined;
    var cpu_buf: [24]u8 = undefined;
    const cpu_str = if (cpu_us) |cu| std.fmt.bufPrint(&cpu_buf, "{d}", .{cu}) catch "null" else "null";
    const extra = std.fmt.bufPrint(&ex, ",\"paced_sse\":true,\"live_provider\":false,\"target_eps\":{d},\"burst_4x\":{},\"delivered_eps\":{d},\"delivered\":{d},\"drops\":{d},\"max_est_backlog\":{d},\"queue_measured\":false,\"sleep_cancelled\":{},\"cancel_ns\":{d},\"wall_ms\":{d},\"cpu_us\":{s},\"cpu_time_available\":{},\"sse_dropped\":{d}", .{
        base_eps, burst_4x, delivered_eps, pctx.delivered, drops, max_est_backlog, sleep_cancelled, cancel_ns, wall_ns / std.time.ns_per_ms, cpu_str, cpu_us != null, parser.dropped,
    }) catch unreachable;
    try q_lat.emit(out, label, extra);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    io_g = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const quick = args.len > 1 and std.mem.eql(u8, args[1], "--quick");
    var obuf: [4096]u8 = undefined;
    var fw: std.Io.File.Writer = .init(.stdout(), io_g, &obuf);
    const out = &fw.interface;
    try out.print("{{\"meta\":true,\"os\":\"{s}\",\"arch\":\"{s}\",\"mode\":\"{s}\",\"zig\":\"{s}\",\"engine\":{},\"agent_bytes\":{d},\"context_bytes\":{d}}}\n", .{
        @tagName(builtin.os.tag), @tagName(builtin.cpu.arch), @tagName(builtin.mode), builtin.zig_version_string, has_limits, @sizeOf(Agent), @sizeOf(@TypeOf(agent_g.ctx)),
    });
    const n: usize = if (quick) 2_000 else 10_000;
    for ([_]u32{ 8 * 1024, 32 * 1024, 128 * 1024, 1024 * 1024 }) |win| {
        try runSession(gpa, out, .{ .window = win, .n = n, .http = true, .seed = 7 });
    }
    try runSession(gpa, out, .{ .window = 128 * 1024, .n = n, .http = false, .seed = 7 });
    // Unpaced microbenchmarks (kept separate from paced SSE streaming below).
    const sn: usize = if (quick) 50_000 else 300_000;
    try runStreamMicro(gpa, out, sn, 1000, 4, 1, "stream_micro_1000eps_fragmented");
    try runStreamMicro(gpa, out, sn, 3000, 4, 1, "stream_micro_3000eps_fragmented");
    // Time-paced synthetic SSE streaming through sse.Parser -> openai.decodeResponsesEvent -> Agent.providerEvent.
    const dur_ms: u64 = if (quick) 250 else 500;
    try runPacedStream(gpa, out, "paced_sse_1000eps", 1000, dur_ms, false);
    try runPacedStream(gpa, out, "paced_sse_3000eps", 3000, dur_ms, false);
    try runPacedStream(gpa, out, "paced_sse_1000eps_burst4x", 1000, dur_ms, true);
    try runPacedStream(gpa, out, "paced_sse_3000eps_burst4x", 3000, dur_ms, true);
}
