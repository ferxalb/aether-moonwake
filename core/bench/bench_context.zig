//! Context-engine benchmark (ReleaseFast). Drives the public Agent API with a deterministic synthetic session so the
//! same file measures the baseline (pre-engine) and the candidate. Context processing only: no transport, no
//! inference, no clock reads inside the agent. Output: one JSON object per line.
//!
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
        try out.print("{{\"bench\":\"{s}\",\"n\":{d},\"p50_ns\":{d},\"p95_ns\":{d},\"p99_ns\":{d},\"max_ns\":{d}{s}}}\n", .{
            name, s.n, s.pct(0.5), s.pct(0.95), s.pct(0.99), s.pct(1.0), extra,
        });
        try out.flush();
        s.n = 0;
    }
};

var scratch: provider.Scratch = .{};
var req_buf: [256 * 1024]u8 = undefined;
var agent_g: Agent = .{};
var instr_buf: [1800]u8 = @splat('i');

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

const Session = struct {
    window: u32,
    n: usize,
    http: bool,
    seed: u64,
};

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
    var t_ph: [4]Samples = undefined; // ingestion phases: message, function call, function result, completion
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
    var ok_requests: usize = 0;
    var failed: bool = false;
    var tclock: u64 = 1;
    var prov_ctx: u32 = 0;
    var held: [8]u32 = undefined;
    var n_held: usize = 0;
    var big: [3000]u8 = undefined;
    @memset(&big, 'x');
    var i: usize = 0;
    while (i < cfg.n) : (i += 1) {
        tclock += 1_000_000;
        _ = drainCmds(a);
        if (i % 97 == 96) {
            gen += 1;
            a.instruct(tclock, gen, "Correction: also keep every file name lowercase, ignore the earlier naming rule.");
            if (has_admit) { // the user retracts the oldest constraint explicitly: at most 8 stay active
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
        t_req.add(now() - t1);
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
        const id = std.fmt.bufPrint(&idb, "resp_{d}", .{i}) catch unreachable;
        setId(id);
        a.providerEvent(tclock, rid, .started, &scratch);
        const p0 = now();
        a.providerEvent(tclock, rid, .{ .message = texts[i % texts.len] }, &scratch);
        t_ph[0].add(now() - p0);
        const f = &scratch.call;
        f.* = .{};
        const name = "press_element";
        @memcpy(f.name[0..name.len], name);
        f.name_len = name.len;
        const cid = std.fmt.bufPrint(&f.call_id, "call_{d}", .{i}) catch unreachable;
        f.call_id_len = @intCast(cid.len);
        const args = "{\"label\":\"Save\"}";
        @memcpy(f.args[0..args.len], args);
        f.args_len = args.len;
        const p1 = now();
        a.providerEvent(tclock, rid, .function_call, &scratch);
        t_ph[1].add(now() - p1);
        _ = drainCmds(a);
        const res_len: usize = if (i % 211 == 0) big.len else rnd.intRangeAtMost(usize, 8, 120);
        const p2 = now();
        a.functionResult(tclock, 0, true, big[0..res_len]);
        const p3 = now();
        t_ph[2].add(p3 - p2);
        a.providerEvent(tclock, rid, .{ .completed = .{ .input_tokens = in_tok, .output_tokens = 40 } }, &scratch);
        t_ph[3].add(now() - p3);
        t_ev.add(now() - e0);
        _ = drainCmds(a);
    }
    var ex: [320]u8 = undefined;
    const base = std.fmt.bufPrint(&ex, ",\"window\":{d},\"http\":{},\"interactions\":{d},\"ok_requests\":{d},\"failed\":{},\"req_bytes_max\":{d},\"req_bytes_mean\":{d}", .{
        cfg.window, cfg.http, i, ok_requests, failed, req_bytes_max, if (ok_requests > 0) req_bytes_sum / ok_requests else 0,
    }) catch unreachable;
    var nm: [48]u8 = undefined;
    try t_req.emit(out, std.fmt.bufPrint(&nm, "request_build_{d}k_{s}", .{ cfg.window / 1024, if (cfg.http) "http" else "ws" }) catch unreachable, base);
    try t_ev.emit(out, std.fmt.bufPrint(&nm, "event_ingest_{d}k_{s}", .{ cfg.window / 1024, if (cfg.http) "http" else "ws" }) catch unreachable, "");
    for (&t_ph, [_][]const u8{ "message", "call", "result", "completed" }) |*p, ph| try p.emit(out, std.fmt.bufPrint(&nm, "ingest_phase_{s}_{d}k_{s}", .{ ph, cfg.window / 1024, if (cfg.http) "http" else "ws" }) catch unreachable, "");
    if (has_admit) {
        const nc = t_cmp.n;
        try t_adm.emit(out, std.fmt.bufPrint(&nm, "admission_{d}k_{s}", .{ cfg.window / 1024, if (cfg.http) "http" else "ws" }) catch unreachable, "");
        var cx: [64]u8 = undefined;
        try t_cmp.emit(out, std.fmt.bufPrint(&nm, "admission_with_compaction_{d}k_{s}", .{ cfg.window / 1024, if (cfg.http) "http" else "ws" }) catch unreachable, std.fmt.bufPrint(&cx, ",\"rotations\":{d},\"compacting_admissions\":{d}", .{ a.rotations, nc }) catch unreachable);
    }
}

fn runStream(gpa: std.mem.Allocator, out: *std.Io.Writer, n: usize, rate: u32, bytes_per_event: usize, tokens_per_event: u32, label: []const u8) !void {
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
    var d: [256]u8 = undefined;
    @memset(&d, 'a');
    var sum: u64 = 0;
    for (0..n) |_| {
        const t0 = now();
        a.providerEvent(4, rid, .{ .text_delta = d[0..bytes_per_event] }, &scratch);
        _ = drainCmds(a);
        const dt = now() - t0;
        s.add(dt);
        sum += dt;
    }
    var ex: [200]u8 = undefined;
    const util_ppm = sum / @max(n, 1) * rate / 1000; // mean ns/event * events/s => ppm of one core
    const extra = std.fmt.bufPrint(&ex, ",\"events_per_s\":{d},\"nominal_tokens_per_event\":{d},\"nominal_tokens_per_s\":{d},\"core_util_ppm\":{d}", .{ rate, tokens_per_event, rate * tokens_per_event, util_ppm }) catch unreachable;
    try s.emit(out, label, extra);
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
    const sn: usize = if (quick) 50_000 else 300_000;
    try runStream(gpa, out, sn, 1000, 4, 1, "stream_1000eps_fragmented");
    try runStream(gpa, out, sn, 3000, 4, 1, "stream_3000eps_fragmented");
    try runStream(gpa, out, sn, 1000, 64, 16, "stream_1000eps_batched");
    try runStream(gpa, out, sn, 3000, 64, 16, "stream_3000eps_batched");
}
