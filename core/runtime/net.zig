//! TLS transports for provider sessions over Zig's std.http.Client (TLS 1.3, system root certificates, HTTP proxy
//! environment honoured): a WebSocket client (Responses WebSocket mode, Realtime) and a streaming HTTP POST (SSE
//! fallback). Framing and parsing are the core's sans-I/O codecs; this file only moves bytes.
//!
//! A connection is used from one thread only (std's TLS client may update write keys while reading).
const std = @import("std");
const moonwake = @import("moonwake");
const sync = @import("sync.zig");
const tunnel = @import("net_tunnel.zig");
const Io = std.Io;
const http = std.http;

pub const Net = struct {
    gpa: std.mem.Allocator,
    threaded: Io.Threaded,
    client: http.Client = undefined,
    proxies_arena: std.heap.ArenaAllocator,
    /// HTTPS proxy handled by net_tunnel (the pinned client would send the request unencrypted in the tunnel).
    https_proxy: ?*const http.Client.Proxy = null,
    no_proxy: []const u8 = "",

    pub fn init(n: *Net, gpa: std.mem.Allocator, environ: std.process.Environ) void {
        n.* = .{ .gpa = gpa, .threaded = .init(gpa, .{ .environ = environ }), .proxies_arena = .init(gpa) };
        n.client = .{ .allocator = gpa, .io = n.threaded.io() };
        // A larger read buffer keeps whole provider events in one TLS read.
        n.client.read_buffer_size = 64 * 1024;
        // The pinned TLS client flushes its plaintext buffer as a single record and drops anything beyond one
        // record, so a buffer larger than a record silently truncates requests over 16 KiB (screenshots).
        n.client.write_buffer_size = max_write_buffer;
    }

    pub fn initProxies(n: *Net, env: *const std.process.Environ.Map) void {
        n.client.initDefaultProxies(n.proxies_arena.allocator(), env) catch {};
        n.https_proxy = n.client.https_proxy;
        n.client.https_proxy = null;
        const np = env.get("NO_PROXY") orelse env.get("no_proxy") orelse "";
        n.no_proxy = n.proxies_arena.allocator().dupe(u8, np) catch "";
    }

    /// Connection to use for `uri`, or null to let the client connect directly (or through HTTP_PROXY for plain
    /// http). https/wss targets go through a verified TLS session inside a CONNECT tunnel when a proxy applies.
    pub fn connectionFor(n: *Net, uri: std.Uri) tunnel.Error!?*http.Client.Connection {
        const protocol = http.Client.Protocol.fromUri(uri) orelse return null;
        var hb: [Io.net.HostName.max_len]u8 = undefined;
        const host = Io.net.HostName.fromUri(uri, &hb) catch return error.InvalidHostName;
        const port: u16 = uri.port orelse switch (protocol) {
            .tls => 443,
            .plain => 80,
        };
        const bypass = tunnel.bypassed(n.no_proxy, host.bytes);
        switch (protocol) {
            .tls => {
                const proxy = n.https_proxy orelse return null;
                if (bypass) return null;
                return try tunnel.connect(&n.client, proxy, host.bytes, port);
            },
            .plain => {
                if (!bypass or n.client.http_proxy == null) return null;
                return n.client.connectTcp(host, port, .plain) catch error.ProxyConnectFailed;
            },
        }
    }

    /// Close a connection obtained from `connectionFor` that never reached a request.
    pub fn discard(n: *Net, conn: ?*http.Client.Connection) void {
        const c = conn orelse return;
        c.closing = true;
        n.client.connection_pool.release(c, n.io());
    }

    pub fn io(n: *Net) Io {
        return n.threaded.io();
    }

    pub fn deinit(n: *Net) void {
        n.client.deinit();
        n.proxies_arena.deinit();
        n.threaded.deinit();
    }
};

/// Largest plaintext write buffer the pinned TLS client flushes without loss: one TLS record.
pub const max_write_buffer: usize = std.crypto.tls.max_ciphertext_inner_record_len;

pub const Error = error{ ConnectFailed, HandshakeFailed, Unauthorized, RateLimited, ServerError, HttpError, Closed, ProtocolError, Timeout, WriteFailed, ReadFailed, MessageTooLarge };

// ------------------------------------------------------------------------------------------------ WebSocket

pub const WebSocket = struct {
    net: *Net,
    req: http.Client.Request = undefined,
    conn: *http.Client.Connection = undefined,
    dec: moonwake.ws.Decoder,
    fd: std.c.fd_t = -1,
    open: bool = false,
    status: u16 = 0,
    /// error text from a failed handshake body (e.g. invalid key)
    err_text: [256]u8 = undefined,
    err_len: usize = 0,

    pub fn init(net: *Net, acc: []u8, msg: []u8) WebSocket {
        return .{ .net = net, .dec = moonwake.ws.Decoder.init(acc, msg) };
    }

    /// Opens wss://host/path with the given bearer token. Blocks for the TCP+TLS+HTTP handshake (bounded by socket timeouts).
    pub fn connect(w: *WebSocket, url: []const u8, bearer: []const u8) Error!void {
        return w.connectInner(url, bearer, false);
    }

    /// Test-only loopback helper allowing http:// or ws:// against 127.0.0.1 / ::1 / localhost.
    pub fn connectInsecureForTest(w: *WebSocket, url: []const u8, bearer: []const u8) Error!void {
        return w.connectInner(url, bearer, true);
    }

    fn connectInner(w: *WebSocket, url: []const u8, bearer: []const u8, allow_loopback: bool) Error!void {
        w.close();
        w.dec.reset();
        w.err_len = 0;
        w.status = 0;
        if (!validHeaderValue(bearer)) return error.ConnectFailed;
        var nonce: [16]u8 = undefined;
        w.net.io().random(&nonce);
        var key: [24]u8 = undefined;
        moonwake.ws.handshakeKey(nonce, &key);
        var auth_buf: [512]u8 = undefined;
        const auth = std.fmt.bufPrint(&auth_buf, "Bearer {s}", .{bearer}) catch return error.ConnectFailed;
        const uri = std.Uri.parse(url) catch return error.ConnectFailed;
        if (!std.ascii.eqlIgnoreCase(uri.scheme, "wss")) {
            if (!(allow_loopback and isLoopbackUri(uri) and (std.ascii.eqlIgnoreCase(uri.scheme, "ws") or std.ascii.eqlIgnoreCase(uri.scheme, "http")))) {
                return error.ConnectFailed;
            }
        }
        const conn = w.net.connectionFor(uri) catch |e| {
            const t = std.fmt.bufPrint(&w.err_text, "proxy: {s}", .{@errorName(e)}) catch "";
            w.err_len = t.len;
            return error.ConnectFailed;
        };
        const extra = [_]http.Header{
            .{ .name = "Upgrade", .value = "websocket" },
            .{ .name = "Sec-WebSocket-Version", .value = "13" },
            .{ .name = "Sec-WebSocket-Key", .value = &key },
            .{ .name = "Authorization", .value = auth },
        };
        w.req = w.net.client.request(.GET, uri, .{
            .keep_alive = false,
            .redirect_behavior = .not_allowed,
            .headers = .{ .connection = .{ .override = "Upgrade" }, .accept_encoding = .omit, .user_agent = .{ .override = "moonwake/0.4" } },
            // Zig 0.17.1's sendHead never emits privileged_headers, so the token goes in extra_headers (redirects are off).
            .extra_headers = &extra,
            .connection = conn,
        }) catch {
            w.net.discard(conn);
            return error.ConnectFailed;
        };
        errdefer w.abort();
        // Bound the HTTP upgrade handshake on direct connections too (proxied ones already timed out in net_tunnel).
        if (w.req.connection) |cn| setSocketTimeouts(cn.stream_reader.stream.socket.handle, 30, 30);
        w.req.sendBodiless() catch return error.ConnectFailed;
        var redir: [1024]u8 = undefined;
        const resp = w.req.receiveHead(&redir) catch return error.HandshakeFailed;
        w.status = @backingInt(resp.head.status);
        if (resp.head.status != .switching_protocols) {
            // Read a bounded error body for diagnostics (never logged with credentials).
            var body_buf: [256]u8 = undefined;
            var r = resp;
            const br = r.reader(&body_buf);
            const n = br.readSliceShort(&w.err_text) catch 0;
            w.err_len = n;
            return switch (w.status) {
                401, 403 => error.Unauthorized,
                429 => error.RateLimited,
                500...599 => error.ServerError,
                else => error.HandshakeFailed,
            };
        }
        var expect: [28]u8 = undefined;
        moonwake.ws.acceptFor(&key, &expect);
        var ok = false;
        var hit = resp.head.iterateHeaders();
        while (hit.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-accept") and std.mem.eql(u8, h.value, &expect)) ok = true;
        }
        if (!ok) return error.HandshakeFailed;
        w.conn = w.req.connection.?;
        w.fd = w.conn.stream_reader.stream.socket.handle;
        // Keepalive pings maintain liveness across prolonged pauses; bounded recv/send timeouts guard against dead sockets.
        setSocketTimeouts(w.fd, 120, 30);
        w.open = true;
    }

    fn abort(w: *WebSocket) void {
        if (w.req.connection) |cn| cn.closing = true;
        w.req.deinit();
        w.open = false;
        w.fd = -1;
    }

    pub fn close(w: *WebSocket) void {
        if (!w.open) return;
        // Best-effort close frame; the socket is torn down regardless.
        var payload = [_]u8{ 0x03, 0xE8 };
        w.sendFrame(moonwake.ws.Opcode.close, &payload) catch return; // a failed send already aborted
        w.abort();
    }

    /// Sends one message. `data` is masked in place (the caller's buffer is consumed).
    pub fn sendText(w: *WebSocket, data: []u8) Error!void {
        return w.sendFrame(moonwake.ws.Opcode.text, data);
    }

    /// Sends an RFC 6455 Ping keepalive frame so extended pauses do not drop idle connections.
    pub fn sendPing(w: *WebSocket) Error!void {
        var payload = [_]u8{};
        return w.sendFrame(moonwake.ws.Opcode.ping, &payload);
    }

    fn sendFrame(w: *WebSocket, op: u4, data: []u8) Error!void {
        if (!w.open) return error.Closed;
        var mk: [4]u8 = undefined;
        w.net.io().random(&mk);
        var hdr: [14]u8 = undefined;
        const hl = moonwake.ws.encodeHeader(&hdr, op, true, data.len, mk);
        moonwake.ws.mask(data, mk, 0);
        const wr = w.conn.writer();
        wr.writeAll(hdr[0..hl]) catch {
            w.abort();
            return error.WriteFailed;
        };
        wr.writeAll(data) catch {
            w.abort();
            return error.WriteFailed;
        };
        w.conn.flush() catch {
            w.abort();
            return error.WriteFailed;
        };
    }

    /// True if decrypted or raw bytes are already buffered (poll(2) on the fd would not see them).
    /// Partial frames remaining in `dec.acc` after `next()` returned null need more socket bytes, so
    /// `dec.acc_len` must not make `hasBuffered()` true or callers will spin without calling `pump()`.
    pub fn hasBuffered(w: *WebSocket) bool {
        if (!w.open) return false;
        return w.conn.reader().bufferedLen() > 0 or w.conn.stream_reader.interface.bufferedLen() > 0;
    }

    /// Reads whatever is available (blocks until at least one TLS record arrives) into the decoder.
    pub fn pump(w: *WebSocket) Error!void {
        if (!w.open) return error.Closed;
        const r = w.conn.reader();
        if (r.bufferedLen() == 0) r.fillMore() catch return error.ReadFailed;
        const avail = r.buffered();
        const space = w.dec.space();
        if (space.len == 0) {
            if (w.dec.skipping()) {
                _ = w.dec.next();
                return;
            }
            return error.MessageTooLarge;
        }
        const n = @min(avail.len, space.len);
        @memcpy(space[0..n], avail[0..n]);
        w.dec.commit(n);
        r.toss(n);
    }

    /// Next complete message (text/binary) after handling control frames. Null if more bytes are needed.
    pub fn next(w: *WebSocket) Error!?moonwake.ws.Frame {
        while (w.dec.next()) |f| {
            switch (f.opcode) {
                moonwake.ws.Opcode.ping => {
                    var pong: [125]u8 = undefined;
                    @memcpy(pong[0..f.payload.len], f.payload);
                    try w.sendFrame(moonwake.ws.Opcode.pong, pong[0..f.payload.len]);
                },
                moonwake.ws.Opcode.pong => {},
                moonwake.ws.Opcode.close => {
                    w.abort();
                    return error.Closed;
                },
                else => return f,
            }
        }
        if (w.dec.protocol_error) return error.ProtocolError;
        return null;
    }

    pub fn errorText(w: *const WebSocket) []const u8 {
        return w.err_text[0..w.err_len];
    }
};

// ------------------------------------------------------------------------------------------------ HTTP + SSE

/// One streaming POST; events are fed to `sink.onSse(event)` as they arrive. `cancelled()` is polled between reads
/// so an abandoned request stops consuming (the connection is then closed, not reused).
pub fn postSse(net: *Net, url: []const u8, bearer: []const u8, body: []u8, parser: *moonwake.sse.Parser, sink: anytype) Error!void {
    if (!validHeaderValue(bearer)) return error.ConnectFailed;
    var auth_buf: [512]u8 = undefined;
    defer std.crypto.secureZero(u8, &auth_buf);
    const auth = std.fmt.bufPrint(&auth_buf, "Bearer {s}", .{bearer}) catch return error.ConnectFailed;
    const uri = std.Uri.parse(url) catch return error.ConnectFailed;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https")) return error.ConnectFailed;
    const conn = net.connectionFor(uri) catch return error.ConnectFailed;
    var req = net.client.request(.POST, uri, .{
        .connection = conn,
        .redirect_behavior = .not_allowed,
        .headers = .{ .content_type = .{ .override = "application/json" }, .accept_encoding = .omit, .user_agent = .{ .override = "moonwake/0.4" } },
        // Zig 0.17.1's sendHead never emits privileged_headers, so the token goes in extra_headers (redirects are off).
        .extra_headers = &.{ .{ .name = "Accept", .value = "text/event-stream" }, .{ .name = "Authorization", .value = auth } },
    }) catch {
        net.discard(conn);
        return error.ConnectFailed;
    };
    defer req.deinit();
    req.transfer_encoding = .{ .content_length = body.len };
    // A stalled stream must not block the link thread forever: reads/writes time out (the agent retries).
    if (req.connection) |cn| setSocketTimeouts(cn.stream_reader.stream.socket.handle, 60, 30);
    req.sendBodyComplete(body) catch return error.WriteFailed;
    var redir: [1024]u8 = undefined;
    var resp = req.receiveHead(&redir) catch return error.HandshakeFailed;
    const st: u16 = @backingInt(resp.head.status);
    var tbuf: [16 * 1024]u8 = undefined;
    const br = resp.reader(&tbuf);
    if (st != 200) {
        var eb: [512]u8 = undefined;
        const n = br.readSliceShort(&eb) catch 0;
        sink.onHttpError(st, eb[0..n]);
        return switch (st) {
            401, 403 => error.Unauthorized,
            429 => error.RateLimited,
            500...599 => error.ServerError,
            else => error.HttpError,
        };
    }
    parser.reset();
    var chunk: [16 * 1024]u8 = undefined;
    while (true) {
        if (sink.cancelled()) {
            if (req.connection) |cn| cn.closing = true;
            return;
        }
        const n = br.readSliceShort(&chunk) catch return error.ReadFailed;
        if (n == 0) return;
        parser.feed(chunk[0..n], sink, @TypeOf(sink.*).onSse);
    }
}

fn validHeaderValue(s: []const u8) bool {
    for (s) |ch| if (ch < 0x20 or ch == 0x7F) return false;
    return true;
}

fn isLoopbackUri(uri: std.Uri) bool {
    var hb: [Io.net.HostName.max_len]u8 = undefined;
    const host = Io.net.HostName.fromUri(uri, &hb) catch return false;
    return std.mem.eql(u8, host.bytes, "127.0.0.1") or
        std.mem.eql(u8, host.bytes, "::1") or
        std.ascii.eqlIgnoreCase(host.bytes, "localhost");
}

fn setSocketTimeouts(fd: std.c.fd_t, recv_s: i64, send_s: i64) void {
    const rtv: std.c.timeval = .{ .sec = @intCast(recv_s), .usec = 0 };
    _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.RCVTIMEO, std.mem.asBytes(&rtv).ptr, @sizeOf(std.c.timeval));
    const stv: std.c.timeval = .{ .sec = @intCast(send_s), .usec = 0 };
    _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.SNDTIMEO, std.mem.asBytes(&stv).ptr, @sizeOf(std.c.timeval));
}

test "TLS write buffer never exceeds one record" {
    try std.testing.expect(max_write_buffer <= std.crypto.tls.max_ciphertext_inner_record_len);
}

test {
    _ = tunnel;
}
