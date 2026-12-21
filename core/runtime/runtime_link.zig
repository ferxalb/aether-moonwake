//! Provider link thread: scratch pool, WebSocket/SSE connection, send, steer and failure reporting.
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

// ---------------------------------------------------------------------------------------- provider link

pub fn acquireScratch(rt: *Runtime) ?*provider.Scratch {
    var tries: u32 = 0;
    while (tries < 2000) : (tries += 1) {
        for (&rt.scratch_free, 0..) |*f, i| {
            if (f.cmpxchgStrong(true, false, .acq_rel, .monotonic) == null) return &rt.scratch_pool[i];
        }
        if (!rt.running.load(.acquire)) return null;
        sync.sleepNs(std.time.ns_per_ms); // backpressure: the decision thread is behind
    }
    return null;
}

pub fn releaseScratch(rt: *Runtime, s: *provider.Scratch) void {
    const i = (@intFromPtr(s) - @intFromPtr(&rt.scratch_pool[0])) / @sizeOf(provider.Scratch);
    rt.scratch_free[i].store(true, .release);
}

pub const Link = struct {
    rt: *Runtime,
    ws: net.WebSocket,
    mode: enum { ws, http } = .ws,
    /// req id of the default lane and of named lanes (lane name → req id)
    lanes: [32]struct { name: [8]u8, len: u8, req: u32 } = undefined,
    n_lanes: usize = 0,
    default_req: u32 = 0,
    sse: moonwake.sse.Parser = undefined,
    http_req: u32 = 0,

    fn decodeAndPost(l: *Link, data: []const u8, req_hint: u32) void {
        const rt = l.rt;
        const s = rt.acquireScratch() orelse return;
        const ev = openai.decodeResponsesEvent(data, s);
        if (ev == .ignored) {
            rt.releaseScratch(s);
            return;
        }
        var req = req_hint;
        if (json.rawStr(data, "stream_id")) |lane| {
            for (l.lanes[0..l.n_lanes]) |*e| if (std.mem.eql(u8, e.name[0..e.len], lane)) {
                req = e.req;
            };
        }
        rt.post(.{ .kind = .provider_event, .a = req, .ev = ev, .scratch = s });
    }

    fn laneOf(body: []const u8) ?[]const u8 {
        // the request carries "stream_id":"lN" near the start
        return json.rawStr(body, "stream_id");
    }

    // SSE sink
    pub fn onSse(l: *Link, e: moonwake.sse.Event) void {
        if (std.mem.eql(u8, e.data, "[DONE]")) return;
        l.decodeAndPost(e.data, l.http_req);
    }
    pub fn cancelled(l: *Link) bool {
        return l.rt.link_current_req.load(.acquire) != l.http_req or !l.rt.running.load(.acquire);
    }
    pub fn onHttpError(l: *Link, status: u16, body: []const u8) void {
        // A chained request that reached HTTP after a WebSocket fallback restarts as a fresh chain.
        const lost = std.mem.indexOf(u8, body, "previous_response_not_found") != null;
        var m: Msg = .{ .kind = .transport_error, .a = l.http_req, .flag = status == 429 or status >= 500 or lost, .b = @intFromBool(lost) };
        var b: [600]u8 = undefined;
        m.setText(std.fmt.bufPrint(&b, "HTTP {d}: {s}", .{ status, body[0..@min(body.len, 400)] }) catch "HTTP error");
        l.rt.post(m);
    }
};

pub fn linkLoop(rt: *Runtime) void {
    defer rt.link_dead.store(true, .release); // the guards in runtime_agent see a link that can no longer take work
    var l: Link = .{ .rt = rt, .ws = net.WebSocket.init(&rt.net, rt.link_bufs[0], rt.link_bufs[1]) };
    l.sse = moonwake.sse.Parser.init(rt.link_bufs[2], rt.link_bufs[3]);
    if (rt.opts.force_http) l.mode = .http;
    while (rt.running.load(.acquire)) {
        // 1. jobs
        while (rt.link_q.tryPop()) |job| {
            switch (job.kind) {
                .quit => {
                    l.ws.close();
                    return;
                },
                .abandon => {},
                .prewarm => if (l.mode == .ws and !l.ws.open) rt.linkConnect(&l),
                .send => rt.linkSend(&l, job),
                .steer => rt.linkSteer(&l, job),
            }
        }
        // 2. socket (20s poll timeout -> RFC 6455 Ping keepalive so prolonged pauses do not drop the connection)
        if (l.mode == .ws and l.ws.open) {
            if (!l.ws.hasBuffered()) {
                var fds = [_]std.c.pollfd{
                    .{ .fd = l.ws.fd, .events = std.c.POLL.IN, .revents = 0 },
                    .{ .fd = rt.link_wake.r, .events = std.c.POLL.IN, .revents = 0 },
                };
                const rc = std.c.poll(&fds, 2, 20_000);
                if (rc == 0) {
                    l.ws.sendPing() catch |e| {
                        rt.linkFailed(&l, e);
                    };
                    continue;
                }
                if (fds[1].revents != 0) rt.link_wake.drain();
                if (fds[0].revents == 0) continue;
            }
            l.ws.pump() catch |e| {
                rt.linkFailed(&l, e);
                continue;
            };
            while (true) {
                const f = (l.ws.next() catch |e| {
                    rt.linkFailed(&l, e);
                    break;
                }) orelse break;
                l.decodeAndPost(f.payload, l.default_req);
            }
        } else {
            var fds = [_]std.c.pollfd{.{ .fd = rt.link_wake.r, .events = std.c.POLL.IN, .revents = 0 }};
            _ = std.c.poll(&fds, 1, -1);
            rt.link_wake.drain();
        }
    }
    l.ws.close();
}

pub fn linkConnect(rt: *Runtime, l: *Link) void {
    var kb: [256]u8 = undefined;
    defer std.crypto.secureZero(u8, &kb);
    const key = rt.copyApiKey(&kb);
    if (key.len == 0) return;
    l.ws.connect(rt.opts.responses_ws_url, key) catch |e| {
        if (e == error.HandshakeFailed and (l.ws.status == 404 or l.ws.status == 400 or l.ws.status == 405)) {
            // The endpoint does not offer WebSocket mode: fall back to HTTP streaming for this runtime.
            l.mode = .http;
            rt.http_fallback.store(true, .release);
            rt.setStat("transport", 2);
            rt.emitAsync(.status, 0, "WebSocket mode unavailable; using HTTP streaming.");
        }
        return;
    };
    l.n_lanes = 0;
    rt.bumpStats("ws_connects", 1);
    rt.setStat("transport", 1);
}

pub fn linkSend(rt: *Runtime, l: *Link, job: LinkJob) void {
    defer rt.req_buf_busy[job.buf].store(false, .release);
    const body = rt.req_bufs[job.buf][0..job.len];
    if (job.req_id != rt.link_current_req.load(.acquire)) return; // superseded before it left
    if (l.mode == .ws) {
        if (!l.ws.open) rt.linkConnect(l);
        if (l.mode == .ws) {
            if (!l.ws.open) {
                var m: Msg = .{ .kind = .transport_error, .a = job.req_id, .flag = l.ws.status != 401 and l.ws.status != 403 };
                var b: [400]u8 = undefined;
                m.setText(std.fmt.bufPrint(&b, "connect failed (status {d}) {s}", .{ l.ws.status, l.ws.errorText() }) catch "connect failed");
                rt.post(m);
                return;
            }
            if (Link.laneOf(body)) |lane| {
                if (l.n_lanes == l.lanes.len) l.n_lanes = 0;
                const e = &l.lanes[l.n_lanes];
                e.len = @intCast(@min(lane.len, 8));
                @memcpy(e.name[0..e.len], lane[0..e.len]);
                e.req = job.req_id;
                l.n_lanes += 1;
            } else l.default_req = job.req_id;
            l.ws.sendText(body) catch |e| {
                rt.linkFailed(l, e);
                var m: Msg = .{ .kind = .transport_error, .a = job.req_id, .flag = true };
                m.setText("send failed; reconnecting");
                rt.post(m);
            };
            return;
        }
    }
    // HTTP + SSE (blocking on this thread; abandon is observed between reads)
    rt.setStat("transport", 2);
    l.http_req = job.req_id;
    // HTTP bodies must not carry the WebSocket envelope.
    const http_body = rewriteForHttp(body);
    var kb: [256]u8 = undefined;
    defer std.crypto.secureZero(u8, &kb);
    const key = rt.copyApiKey(&kb);
    net.postSse(&rt.net, rt.opts.responses_http_url, key, http_body, &l.sse, l) catch |e| {
        if (e == error.Unauthorized or e == error.RateLimited or e == error.ServerError or e == error.HttpError) return; // reported via onHttpError
        var m: Msg = .{ .kind = .transport_error, .a = job.req_id, .flag = true };
        m.setText(@errorName(e));
        rt.post(m);
    };
}

pub fn linkSteer(rt: *Runtime, l: *Link, job: LinkJob) void {
    defer rt.req_buf_busy[job.buf].store(false, .release);
    if (job.req_id != rt.link_current_req.load(.acquire)) return; // abandoned before send
    const body = rt.req_bufs[job.buf][0..job.len];
    if (l.mode == .ws and l.ws.open) {
        l.ws.sendText(body) catch {
            const s = rt.acquireScratch() orelse return;
            s.failure = .{};
            s.failure.set("steer send failed");
            rt.post(.{ .kind = .provider_event, .a = job.req_id, .ev = .steer_failed, .scratch = s });
            return;
        };
        return;
    }
    const s = rt.acquireScratch() orelse return;
    s.failure = .{};
    s.failure.set("WebSocket not open for steering");
    rt.post(.{ .kind = .provider_event, .a = job.req_id, .ev = .steer_failed, .scratch = s });
}

pub fn linkFailed(rt: *Runtime, l: *Link, e: anyerror) void {
    l.ws.close();
    // The current request (if any) is reported failed; the agent retries (and restarts the chain if the
    // provider lost its connection-scoped state).
    var m: Msg = .{ .kind = .transport_error, .a = rt.link_current_req.load(.acquire), .flag = true };
    var b: [128]u8 = undefined;
    m.setText(std.fmt.bufPrint(&b, "connection lost ({s})", .{@errorName(e)}) catch "connection lost");
    rt.post(m);
}

/// The agent writes WebSocket-mode bodies (`"type":"response.create"`, optional stream_id) unless told otherwise;
/// when the runtime falls back to HTTP mid-session, strip that envelope in place and add `"stream":true`.
fn rewriteForHttp(body: []u8) []u8 {
    const prefix = "{\"type\":\"response.create\",";
    if (!std.mem.startsWith(u8, body, prefix)) return body;
    var rest_start: usize = prefix.len;
    if (std.mem.startsWith(u8, body[rest_start..], "\"stream_id\":")) {
        const end = json.skipValue(body, rest_start + "\"stream_id\":".len) orelse return body;
        if (end >= body.len) return body;
        rest_start = end + 1; // skip the comma
    }
    if (rest_start > body.len) return body;
    const ins = "{\"stream\":true,";
    // body[rest_start..] fits after `ins` because the removed prefix is longer than `ins`.
    const out_len = ins.len + (body.len - rest_start);
    if (out_len > body.len) return body;
    std.mem.copyForwards(u8, body[ins.len..out_len], body[rest_start..]);
    @memcpy(body[0..ins.len], ins);
    return body[0..out_len];
}

test "rewriteForHttp strips the WebSocket envelope" {
    var b1 = "{\"type\":\"response.create\",\"stream_id\":\"l3\",\"model\":\"m\"}".*;
    try std.testing.expectEqualStrings("{\"stream\":true,\"model\":\"m\"}", rewriteForHttp(&b1));
    var b2 = "{\"type\":\"response.create\",\"model\":\"m\"}".*;
    try std.testing.expectEqualStrings("{\"stream\":true,\"model\":\"m\"}", rewriteForHttp(&b2));
}
