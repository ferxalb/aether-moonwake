//! Deterministic local mock OpenAI Responses WebSocket server + end-to-end recovery test.
//! Exercises real TCP WebSocket framing (RFC 6455), response.create, response.steer,
//! response.steer.accepted, response.incomplete (reason=steered), Ping/Pong keepalive,
//! and deliberate server-side disconnect during a prolonged pause + reconnect recovery.
const std = @import("std");
const moonwake = @import("moonwake");
const ws = moonwake.ws;
const json = moonwake.json;

const ServerState = struct {
    port: u16 = 0,
    ready: std.atomic.Value(bool) = .init(false),
    stop: std.atomic.Value(bool) = .init(false),
    creates_seen: std.atomic.Value(u32) = .init(0),
    steers_seen: std.atomic.Value(u32) = .init(0),
    pings_seen: std.atomic.Value(u32) = .init(0),
    connects_seen: std.atomic.Value(u32) = .init(0),
};

fn sendServerFrame(fd: std.c.fd_t, opcode: u4, payload: []const u8) void {
    var hdr: [10]u8 = undefined;
    hdr[0] = 0x80 | @as(u8, opcode);
    var hl: usize = 2;
    if (payload.len < 126) {
        hdr[1] = @intCast(payload.len);
    } else if (payload.len <= 0xFFFF) {
        hdr[1] = 126;
        std.mem.writeInt(u16, hdr[2..4], @intCast(payload.len), .big);
        hl = 4;
    } else {
        hdr[1] = 127;
        std.mem.writeInt(u64, hdr[2..10], payload.len, .big);
        hl = 10;
    }
    _ = std.c.write(fd, &hdr, hl);
    if (payload.len > 0) _ = std.c.write(fd, payload.ptr, payload.len);
}

fn readExact(fd: std.c.fd_t, buf: []u8) bool {
    var got: usize = 0;
    while (got < buf.len) {
        const n = std.c.read(fd, buf.ptr + got, buf.len - got);
        if (n <= 0) return false;
        got += @intCast(n);
    }
    return true;
}

fn readClientFrame(fd: std.c.fd_t, out: []u8) ?struct { op: u4, payload: []u8 } {
    var h: [2]u8 = undefined;
    if (!readExact(fd, &h)) return null;
    const op: u4 = @intCast(h[0] & 0x0F);
    const masked = (h[1] & 0x80) != 0;
    var len: u64 = h[1] & 0x7F;
    if (len == 126) {
        var b: [2]u8 = undefined;
        if (!readExact(fd, &b)) return null;
        len = std.mem.readInt(u16, &b, .big);
    } else if (len == 127) {
        var b: [8]u8 = undefined;
        if (!readExact(fd, &b)) return null;
        len = std.mem.readInt(u64, &b, .big);
    }
    var mk: [4]u8 = .{ 0, 0, 0, 0 };
    if (masked and !readExact(fd, &mk)) return null;
    if (len > out.len) return null;
    const n: usize = @intCast(len);
    if (n > 0 and !readExact(fd, out[0..n])) return null;
    if (masked) ws.mask(out[0..n], mk, 0);
    return .{ .op = op, .payload = out[0..n] };
}

fn handleConn(fd: std.c.fd_t, st: *ServerState) void {
    defer _ = std.c.close(fd);
    var req: [4096]u8 = undefined;
    var rlen: usize = 0;
    while (rlen < req.len) {
        const n = std.c.read(fd, req[rlen..].ptr, req.len - rlen);
        if (n <= 0) return;
        rlen += @intCast(n);
        if (std.mem.indexOf(u8, req[0..rlen], "\r\n\r\n") != null) break;
    }
    const hdrs = req[0..rlen];
    const key_hdr = "Sec-WebSocket-Key:";
    const kpos = std.mem.indexOf(u8, hdrs, key_hdr) orelse return;
    var kstart = kpos + key_hdr.len;
    while (kstart < hdrs.len and hdrs[kstart] == ' ') kstart += 1;
    const kend = std.mem.indexOfPos(u8, hdrs, kstart, "\r\n") orelse return;
    var accept: [28]u8 = undefined;
    ws.acceptFor(hdrs[kstart..kend], &accept);

    var resp: [256]u8 = undefined;
    const rstr = std.fmt.bufPrint(
        &resp,
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n",
        .{accept},
    ) catch return;
    _ = std.c.write(fd, rstr.ptr, rstr.len);
    const conn_num = st.connects_seen.fetchAdd(1, .acq_rel) + 1;

    var buf: [65536]u8 = undefined;
    while (!st.stop.load(.acquire)) {
        const f = readClientFrame(fd, &buf) orelse return;
        if (f.op == ws.Opcode.close) return;
        if (f.op == ws.Opcode.ping) {
            _ = st.pings_seen.fetchAdd(1, .acq_rel);
            sendServerFrame(fd, ws.Opcode.pong, f.payload);
            continue;
        }
        if (f.op != ws.Opcode.text) continue;
        const ty = json.rawStr(f.payload, "type") orelse continue;
        if (std.mem.eql(u8, ty, "response.create")) {
            const c = st.creates_seen.fetchAdd(1, .acq_rel) + 1;
            if (conn_num == 1 and c == 1) {
                sendServerFrame(fd, ws.Opcode.text, "{\"type\":\"response.created\",\"response\":{\"id\":\"resp_mock_1\"}}");
                // Wait for a steer or ping before completing
                continue;
            }
            // Reconnected session: complete cleanly
            sendServerFrame(fd, ws.Opcode.text, "{\"type\":\"response.created\",\"response\":{\"id\":\"resp_mock_3\"}}");
            sendServerFrame(fd, ws.Opcode.text, "{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"Recovered after pause.\"}]}}");
            sendServerFrame(fd, ws.Opcode.text, "{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_mock_3\",\"status\":\"completed\",\"usage\":{\"input_tokens\":100,\"output_tokens\":12}}}");
            return;
        } else if (std.mem.eql(u8, ty, "response.steer")) {
            _ = st.steers_seen.fetchAdd(1, .acq_rel);
            sendServerFrame(fd, ws.Opcode.text, "{\"type\":\"response.steer.accepted\",\"steer\":{\"id\":\"steer_1\",\"previous_response_id\":\"resp_mock_1\"}}");
            sendServerFrame(fd, ws.Opcode.text, "{\"type\":\"response.incomplete\",\"response\":{\"id\":\"resp_mock_1\",\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"steered\"}}}");
            sendServerFrame(fd, ws.Opcode.text, "{\"type\":\"response.created\",\"response\":{\"id\":\"resp_mock_2\"}}");
            sendServerFrame(fd, ws.Opcode.text, "{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"Steered cleanly.\"}]}}");
            sendServerFrame(fd, ws.Opcode.text, "{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_mock_2\",\"status\":\"completed\",\"usage\":{\"input_tokens\":80,\"output_tokens\":10}}}");
            // Deliberately drop socket afterwards to test reconnect recovery on next connection
            return;
        }
    }
}

fn serverLoop(st: *ServerState) void {
    const lfd = std.c.socket(std.c.AF.INET, std.c.SOCK.STREAM, 0);
    if (lfd < 0) return;
    defer _ = std.c.close(lfd);
    var one: c_int = 1;
    _ = std.c.setsockopt(lfd, std.c.SOL.SOCKET, std.c.SO.REUSEADDR, std.mem.asBytes(&one).ptr, @sizeOf(c_int));
    var addr: std.c.sockaddr.in = .{
        .family = std.c.AF.INET,
        .port = 0,
        .addr = std.mem.nativeToBig(u32, 0x7F000001),
    };
    if (std.c.bind(lfd, @ptrCast(&addr), @sizeOf(std.c.sockaddr.in)) != 0) return;
    var alen: std.c.socklen_t = @sizeOf(std.c.sockaddr.in);
    _ = std.c.getsockname(lfd, @ptrCast(&addr), &alen);
    st.port = std.mem.bigToNative(u16, addr.port);
    _ = std.c.listen(lfd, 4);
    st.ready.store(true, .release);

    while (!st.stop.load(.acquire)) {
        var pfd = [_]std.c.pollfd{.{ .fd = lfd, .events = std.c.POLL.IN, .revents = 0 }};
        if (std.c.poll(&pfd, 1, 50) <= 0) continue;
        const cfd = std.c.accept(lfd, null, null);
        if (cfd >= 0) handleConn(cfd, st);
    }
}

test "closing after the close frame cannot be sent cleans up exactly once" {
    var st: ServerState = .{};
    const th = try std.Thread.spawn(.{}, serverLoop, .{&st});
    while (!st.ready.load(.acquire)) std.atomic.spinLoopHint();
    defer {
        st.stop.store(true, .release);
        th.join();
    }
    const net = @import("net");
    var n: net.Net = undefined;
    n.init(std.testing.allocator, .empty);
    defer n.deinit();
    var acc: [1024]u8 = undefined;
    var msg: [1024]u8 = undefined;
    var sock = net.WebSocket.init(&n, &acc, &msg);
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1/responses", .{st.port});
    try sock.connectInsecureForTest(url, "test-key");
    // The write side is shut, so sending the close frame fails and aborts the request itself.
    try std.testing.expectEqual(@as(c_int, 0), std.c.shutdown(sock.fd, std.c.SHUT.WR));
    sock.close();
    try std.testing.expect(!sock.open);
    sock.close();
}

test "deterministic mock WebSocket: response.create, response.steer, ping keepalive, and reconnect" {
    var st: ServerState = .{};
    const th = try std.Thread.spawn(.{}, serverLoop, .{&st});
    while (!st.ready.load(.acquire)) std.atomic.spinLoopHint();
    defer {
        st.stop.store(true, .release);
        th.join();
    }

    const net = @import("net");
    var n: net.Net = undefined;
    n.init(std.testing.allocator, .empty);
    var acc: [65536]u8 = undefined;
    var msg: [65536]u8 = undefined;
    var sock = net.WebSocket.init(&n, &acc, &msg);
    defer sock.close();

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1/responses", .{st.port});
    try sock.connectInsecureForTest(url, "test-key");

    // 1. Send response.create
    var wbuf: [1024]u8 = undefined;
    var w = json.Writer.init(&wbuf);
    moonwake.openai.writeResponsesCreate(&w, .{
        .transport = .websocket,
        .model = "gpt-6.2-sol",
        .instructions = "test",
        .local_tools = false,
        .computer_tool = false,
        .inputs = &.{.{ .user_text = "start" }},
    });
    var send_copy: [1024]u8 = undefined;
    @memcpy(send_copy[0..w.len], w.slice());
    try sock.sendText(send_copy[0..w.len]);

    // Read response.created (may arrive across multiple TCP reads)
    var scratch: moonwake.provider.Scratch = .{};
    var f1: ?ws.Frame = null;
    while (f1 == null) {
        try sock.pump();
        f1 = try sock.next();
    }
    try std.testing.expect(moonwake.openai.decodeResponsesEvent(f1.?.payload, &scratch) == .started);
    try std.testing.expectEqualStrings("resp_mock_1", scratch.responseId());

    // 2. Send Ping keepalive (as during a prolonged pause)
    try sock.sendPing();

    // 3. Send mid-turn response.steer
    w.reset();
    moonwake.openai.writeResponsesSteer(&w, "resp_mock_1", "pivot now");
    @memcpy(send_copy[0..w.len], w.slice());
    try sock.sendText(send_copy[0..w.len]);

    var got_accepted = false;
    var got_incomplete_steered = false;
    var got_completed = false;
    while (!got_completed) {
        if (!sock.hasBuffered()) try sock.pump();
        while (try sock.next()) |fr| {
            const ev = moonwake.openai.decodeResponsesEvent(fr.payload, &scratch);
            switch (ev) {
                .steer_accepted => got_accepted = true,
                .incomplete_steered => got_incomplete_steered = true,
                .completed => got_completed = true,
                else => {},
            }
        }
    }
    try std.testing.expect(got_accepted and got_incomplete_steered and got_completed);
    try std.testing.expectEqual(@as(u32, 1), st.steers_seen.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), st.pings_seen.load(.acquire));

    // 4. Reconnect after server-side disconnect and complete recovery turn
    try sock.connectInsecureForTest(url, "test-key");
    w.reset();
    moonwake.openai.writeResponsesCreate(&w, .{
        .transport = .websocket,
        .model = "gpt-6.2-sol",
        .instructions = "test",
        .local_tools = false,
        .computer_tool = false,
        .inputs = &.{.{ .user_text = "resume after disconnect" }},
    });
    @memcpy(send_copy[0..w.len], w.slice());
    try sock.sendText(send_copy[0..w.len]);

    var got_recovered = false;
    while (!got_recovered) {
        if (!sock.hasBuffered()) try sock.pump();
        while (try sock.next()) |fr| {
            const ev = moonwake.openai.decodeResponsesEvent(fr.payload, &scratch);
            if (ev == .message and std.mem.eql(u8, ev.message, "Recovered after pause.")) got_recovered = true;
        }
    }
    try std.testing.expect(got_recovered);
    try std.testing.expectEqual(@as(u32, 2), st.connects_seen.load(.acquire));
}
