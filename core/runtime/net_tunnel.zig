//! HTTPS through an HTTP proxy for std.http.Client (pinned Zig 0.17.1).
//!
//! The pinned client's `connectProxied` returns the raw CONNECT tunnel without starting TLS, so an https or wss
//! request through a proxy goes out in plaintext and the proxy drops it. This module opens the tunnel, starts TLS
//! to the target inside it (certificates verified against the client's CA bundle, SNI set to the target) and
//! hands the client a ready connection through `RequestOptions.connection`.
const std = @import("std");
const Io = std.Io;
const Client = std.http.Client;
const Connection = Client.Connection;
const HostName = Io.net.HostName;

/// Bound on the proxy's CONNECT response head.
pub const max_head_len: usize = 4096;
/// Bound on the TCP connect, CONNECT exchange and TLS handshake together (each read and write).
pub const handshake_timeout_s: i64 = 15;

pub const Error = error{ ProxyConnectFailed, ProxyRefused, ProxyProtocol, TlsHandshakeFailed, InvalidHostName, OutOfMemory, CertificateBundleLoadFailure, Canceled };

/// Mirror of the client's private `Connection.Tls`. The client reads, writes, frees and identifies a TLS
/// connection through `@fieldParentPtr("connection", ...)` on that type, so this struct must have the same fields
/// in the same order and the same allocation layout; the layout test below verifies it through the public API.
const Tls = struct {
    client: std.crypto.tls.Client,
    connection: Connection,

    fn allocLen(client: *const Client, host_len: usize) usize {
        return @sizeOf(Tls) + host_len + (client.tls_buffer_size + client.read_buffer_size) + client.tls_buffer_size +
            client.write_buffer_size + client.tls_buffer_size;
    }
};

/// Returns a TLS connection to `host:port` tunnelled through `proxy`, reusing a pooled one when available.
/// The caller passes it to `client.request(..., .{ .connection = conn })`; the client releases it as usual.
pub fn connect(client: *Client, proxy: *const Client.Proxy, host: []const u8, port: u16) Error!*Connection {
    const io = client.io;
    const host_name = HostName.init(host) catch return error.InvalidHostName;
    if (try client.connection_pool.findConnection(io, .{ .host = host_name, .port = port, .protocol = .tls })) |c| return c;
    try loadBundle(client);
    const stream = proxy.host.connect(io, proxy.port, .{ .mode = .stream }) catch |e| switch (e) {
        error.Canceled => return error.Canceled,
        else => return error.ProxyConnectFailed,
    };
    var owned = true;
    defer if (owned) stream.close(io);
    setTimeouts(stream.socket.handle, handshake_timeout_s);
    try tunnel(io, stream, host, port, proxy.authorization);
    const tls = try startTls(client, host_name, port, stream);
    owned = false;
    client.connection_pool.addUsed(io, &tls.connection) catch {
        tls.connection.destroy(io);
        return error.Canceled;
    };
    return &tls.connection;
}

/// True when `host` matches a NO_PROXY list: `*`, exact names, and `.suffix` / `*.suffix` / bare-suffix domains.
/// Ports and CIDR entries are ignored (the provider hosts are names).
pub fn bypassed(no_proxy: []const u8, host: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, no_proxy, ", ");
    while (it.next()) |raw| {
        var e = raw;
        if (std.mem.eql(u8, e, "*")) return true;
        if (std.mem.startsWith(u8, e, "*.")) e = e[1..];
        if (std.ascii.eqlIgnoreCase(e, host)) return true;
        const suffix = if (e.len > 0 and e[0] == '.') e else continue;
        if (host.len > suffix.len and std.ascii.endsWithIgnoreCase(host, suffix)) return true;
        if (std.ascii.eqlIgnoreCase(suffix[1..], host)) return true;
    }
    // Bare domains also cover their subdomains, as curl does.
    it.reset();
    while (it.next()) |e| {
        if (e.len == 0 or e[0] == '.' or e[0] == '*') continue;
        if (host.len > e.len + 1 and host[host.len - e.len - 1] == '.' and std.ascii.endsWithIgnoreCase(host, e)) return true;
    }
    return false;
}

/// Load the system CA bundle once, exactly as `Client.request` does before a direct TLS connection.
fn loadBundle(client: *Client) Error!void {
    const io = client.io;
    {
        client.ca_bundle_lock.lockShared(io) catch return error.Canceled;
        defer client.ca_bundle_lock.unlockShared(io);
        if (client.now != null) return;
    }
    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(client.allocator);
    const now = Io.Clock.real.now(io);
    bundle.rescan(client.allocator, io, now) catch |e| switch (e) {
        error.Canceled => return error.Canceled,
        else => return error.CertificateBundleLoadFailure,
    };
    client.ca_bundle_lock.lock(io) catch return error.Canceled;
    defer client.ca_bundle_lock.unlock(io);
    if (client.now != null) return;
    client.now = now;
    std.mem.swap(std.crypto.Certificate.Bundle, &client.ca_bundle, &bundle);
}

/// Send CONNECT and require a 2xx head with nothing after it (the target speaks only after our ClientHello).
fn tunnel(io: Io, stream: Io.net.Stream, host: []const u8, port: u16, authorization: ?[]const u8) Error!void {
    const start_ns = Io.Clock.awake.now(io).nanoseconds;
    const deadline_ns = start_ns + @as(i96, handshake_timeout_s) * std.time.ns_per_s;
    var wbuf: [1024]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    const w = &sw.interface;
    const is_v6 = std.mem.indexOfScalar(u8, host, ':') != null;
    if (is_v6) {
        w.print("CONNECT [{s}]:{d} HTTP/1.1\r\nHost: [{s}]:{d}\r\n", .{ host, port, host, port }) catch return error.ProxyConnectFailed;
    } else {
        w.print("CONNECT {s}:{d} HTTP/1.1\r\nHost: {s}:{d}\r\n", .{ host, port, host, port }) catch return error.ProxyConnectFailed;
    }
    if (authorization) |a| {
        for (a) |ch| if (ch < 0x20 or ch == 0x7F) return error.ProxyProtocol;
        w.print("Proxy-Authorization: {s}\r\n", .{a}) catch return error.ProxyConnectFailed;
    }
    w.writeAll("\r\n") catch return error.ProxyConnectFailed;
    w.flush() catch return error.ProxyConnectFailed;

    var rbuf: [max_head_len]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    const r = &sr.interface;
    while (true) {
        if (Io.Clock.awake.now(io).nanoseconds >= deadline_ns) return error.ProxyConnectFailed;
        const got = r.buffered();
        if (std.mem.find(u8, got, "\r\n\r\n")) |end| {
            if (got.len != end + 4) return error.ProxyProtocol;
            return parseConnectStatus(got[0 .. end + 4]);
        }
        if (got.len == rbuf.len) return error.ProxyProtocol;
        r.fillMore() catch return error.ProxyConnectFailed;
    }
}

fn parseConnectStatus(head: []const u8) Error!void {
    if (head.len < 12 or !std.mem.startsWith(u8, head, "HTTP/1.")) return error.ProxyProtocol;
    if (head[8] != ' ') return error.ProxyProtocol;
    if (head.len > 12 and head[12] != ' ' and head[12] != '\r') return error.ProxyProtocol;
    const code = std.fmt.parseInt(u16, head[9..12], 10) catch return error.ProxyProtocol;
    if (code < 200 or code > 299) return error.ProxyRefused;
}

/// Same buffer layout and TLS options as the client's own direct TLS connections.
fn startTls(client: *Client, host: HostName, port: u16, stream: Io.net.Stream) Error!*Tls {
    const io = client.io;
    const gpa = client.allocator;
    const alloc_len = Tls.allocLen(client, host.bytes.len);
    const base = try gpa.alignedAlloc(u8, .of(Tls), alloc_len);
    errdefer gpa.free(base);
    const host_buffer = base[@sizeOf(Tls)..][0..host.bytes.len];
    const tls_read_buffer = host_buffer.ptr[host_buffer.len..][0 .. client.tls_buffer_size + client.read_buffer_size];
    const tls_write_buffer = tls_read_buffer.ptr[tls_read_buffer.len..][0..client.tls_buffer_size];
    const socket_write_buffer = tls_write_buffer.ptr[tls_write_buffer.len..][0..client.write_buffer_size];
    const socket_read_buffer = socket_write_buffer.ptr[socket_write_buffer.len..][0..client.tls_buffer_size];
    std.debug.assert(base.ptr + alloc_len == socket_read_buffer.ptr + socket_read_buffer.len);
    @memcpy(host_buffer, host.bytes);
    const tls: *Tls = @ptrCast(base);
    tls.connection = .{
        .client = client,
        .stream_writer = stream.writer(io, tls_write_buffer),
        .stream_reader = stream.reader(io, socket_read_buffer),
        .pool_node = .{},
        .port = port,
        .host_len = @intCast(host.bytes.len),
        .proxied = false,
        .closing = false,
        .protocol = .tls,
    };
    var entropy: [std.crypto.tls.Client.Options.entropy_len]u8 = undefined;
    io.random(&entropy);
    client.ca_bundle_lock.lockShared(io) catch return error.Canceled;
    defer client.ca_bundle_lock.unlockShared(io);
    tls.client = std.crypto.tls.Client.init(&tls.connection.stream_reader.interface, &tls.connection.stream_writer.interface, .{
        .host = .{ .explicit = host_buffer },
        .ca = .{ .bundle = .{ .gpa = gpa, .io = io, .lock = &client.ca_bundle_lock, .bundle = &client.ca_bundle } },
        .ssl_key_log = client.ssl_key_log,
        .read_buffer = tls_read_buffer,
        .write_buffer = socket_write_buffer,
        .entropy = &entropy,
        .realtime_now = client.now.?,
        // As in the client: HTTP framing (content length, chunking, WebSocket frames) detects truncation.
        .allow_truncation_attacks = true,
    }) catch return error.TlsHandshakeFailed;
    return tls;
}

fn setTimeouts(fd: std.c.fd_t, seconds: i64) void {
    const tv: std.c.timeval = .{ .sec = @intCast(seconds), .usec = 0 };
    _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.RCVTIMEO, std.mem.asBytes(&tv).ptr, @sizeOf(std.c.timeval));
    _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.SNDTIMEO, std.mem.asBytes(&tv).ptr, @sizeOf(std.c.timeval));
}

const testing = std.testing;

test "mirrored TLS connection layout matches the client's private type" {
    // Connection.host() locates the host bytes through the client's own Tls type (@fieldParentPtr + @sizeOf);
    // it returns our bytes only if both the field offset and the struct size agree.
    var client: Client = .{ .allocator = testing.allocator, .io = testing.io };
    const host = "api.example.test";
    const base = try testing.allocator.alignedAlloc(u8, .of(Tls), Tls.allocLen(&client, host.len));
    defer testing.allocator.free(base);
    @memcpy(base[@sizeOf(Tls)..][0..host.len], host);
    const tls: *Tls = @ptrCast(base);
    tls.connection.protocol = .tls;
    tls.connection.host_len = host.len;
    try testing.expectEqualStrings(host, tls.connection.host().bytes);
}

test "CONNECT status parsing" {
    try parseConnectStatus("HTTP/1.1 200 Connection Established\r\n\r\n");
    try parseConnectStatus("HTTP/1.0 200 OK\r\n\r\n");
    try testing.expectError(error.ProxyRefused, parseConnectStatus("HTTP/1.1 403 Forbidden\r\n\r\n"));
    try testing.expectError(error.ProxyRefused, parseConnectStatus("HTTP/1.1 407 Proxy Authentication Required\r\n\r\n"));
    try testing.expectError(error.ProxyProtocol, parseConnectStatus("SSH-2.0-x\r\n\r\n"));
    try testing.expectError(error.ProxyProtocol, parseConnectStatus("HTTP/1.1 2x0 ?\r\n\r\n"));
}

test "NO_PROXY matching" {
    const list = "localhost,127.0.0.1, .internal.example,*.svc.local,example.org";
    try testing.expect(bypassed(list, "localhost"));
    try testing.expect(bypassed(list, "a.internal.example"));
    try testing.expect(bypassed(list, "internal.example"));
    try testing.expect(bypassed(list, "x.svc.local"));
    try testing.expect(bypassed(list, "api.example.org"));
    try testing.expect(bypassed(list, "EXAMPLE.org"));
    try testing.expect(!bypassed(list, "api.openai.com"));
    try testing.expect(!bypassed(list, "notexample.org"));
    try testing.expect(bypassed("*", "api.openai.com"));
    try testing.expect(!bypassed("", "api.openai.com"));
}
