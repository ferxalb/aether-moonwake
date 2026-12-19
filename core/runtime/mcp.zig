//! MCP server over stdio (newline-delimited JSON-RPC 2.0). Stdout carries protocol messages only; diagnostics go to
//! stderr. Tool calls run on this thread and block until the task finishes (bounded by wait_seconds); the
//! runtime's own threads keep the desktop responsive and the human in control meanwhile.
const std = @import("std");
const moonwake = @import("moonwake");
const rpc = @import("rpc.zig");
const rtm = @import("runtime.zig");
const io = @import("stdio.zig");
const json = moonwake.json;

pub const protocol_version = "2025-06-18";
const too_large = "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"request too large\"}}\n";

pub fn serve(gpa: std.mem.Allocator, rt: *rtm.Runtime) !void {
    return serveFds(gpa, rt, 0, 1);
}

/// Serves one MCP session on a pair of descriptors (stdio, or an accepted service connection).
pub fn serveFds(gpa: std.mem.Allocator, rt: *rtm.Runtime, in_fd: std.c.fd_t, out_fd: std.c.fd_t) !void {
    const line = try gpa.alloc(u8, 1024 * 1024);
    defer gpa.free(line);
    const out = try gpa.alloc(u8, 8 * 1024 * 1024);
    defer gpa.free(out);
    const img = try gpa.alloc(u8, 4 * 1024 * 1024);
    defer gpa.free(img);
    var reader = io.LineReader.init(in_fd, line);
    var last_dropped: u64 = 0;
    while (reader.next()) |msg| {
        if (reader.dropped > last_dropped) {
            last_dropped = reader.dropped;
            if (!io.writeAllStatus(out_fd, too_large)) return; // incomplete reply: end the session
        }
        if (msg.len == 0) continue;
        var w = json.Writer.init(out);
        handle(rt, msg, &w, img);
        if (w.len > 0) {
            if (!w.ok()) {
                const req_id = json.get(msg, "id") orelse "null";
                w.reset();
                w.raw("{\"jsonrpc\":\"2.0\",\"id\":");
                w.raw(if (req_id.len <= 128) req_id else "null");
                w.raw(",\"error\":{\"code\":-32603,\"message\":\"response too large\"}}");
            }
            w.raw("\n");
            // A partly written reply cannot be repaired; writing another would join it on the same line.
            if (!io.writeAllStatus(out_fd, w.slice())) return;
        }
    }
    if (reader.dropped > last_dropped) _ = io.writeAllStatus(out_fd, too_large);
}

pub fn handle(rt: *rtm.Runtime, msg: []const u8, w: *json.Writer, img: []u8) void {
    const method_raw = json.get(msg, "method") orelse return; // responses from the client are ignored
    var mb: [64]u8 = undefined;
    const method = json.str(method_raw, &mb) orelse return;
    const id = json.get(msg, "id") orelse return; // notification: no response
    const params = json.get(msg, "params") orelse "{}";
    w.raw("{\"jsonrpc\":\"2.0\",\"id\":");
    w.raw(id);
    if (std.mem.eql(u8, method, "initialize")) {
        var vb: [32]u8 = undefined;
        const want = json.str(json.get(params, "protocolVersion") orelse "\"\"", &vb) orelse "";
        w.raw(",\"result\":{\"protocolVersion\":");
        w.str(if (want.len > 0) want else protocol_version);
        w.raw(",\"capabilities\":{\"tools\":{\"listChanged\":false}},\"serverInfo\":{\"name\":\"moonwake\",\"version\":\"");
        w.raw(rtm.version);
        w.raw("\"},\"instructions\":\"AETHER Moonwake operates the user's desktop (Linux and macOS). Use moonwake_desk for live spatial map queries and verified local actions, moonwake_local for deterministic commands, moonwake_capabilities to inspect display/AT-SPI/portal support, and moonwake_task for natural-language goals. The human can take over at any time by moving the mouse or typing; consequential steps are confirmed locally.\"}}");
        return;
    }
    if (std.mem.eql(u8, method, "ping")) {
        w.raw(",\"result\":{}}");
        return;
    }
    if (std.mem.eql(u8, method, "tools/list")) {
        w.raw(",\"result\":{\"tools\":");
        w.raw(rpc.tools_json);
        w.raw("}}");
        return;
    }
    if (std.mem.eql(u8, method, "tools/call")) {
        var nb: [64]u8 = undefined;
        const name = json.str(json.get(params, "name") orelse "\"\"", &nb) orelse "";
        const args = json.get(params, "arguments") orelse "{}";
        w.raw(",\"result\":{\"content\":");
        const ok = rpc.callTool(rt, name, args, w, img, rpc.NoProgress{});
        w.raw(",\"isError\":");
        w.raw(if (ok) "false" else "true");
        w.raw("}}");
        return;
    }
    w.raw(",\"error\":{\"code\":-32601,\"message\":\"method not found\"}}");
}
