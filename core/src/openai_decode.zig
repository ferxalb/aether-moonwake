//! Responses and realtime event decoding into provider events.
const std = @import("std");
const json = @import("json.zig");
const hub_openai = @import("openai.zig");

const provider = hub_openai.provider;

fn isObject(raw: []const u8) bool {
    return raw.len >= 2 and raw[0] == '{' and raw[raw.len - 1] == '}';
}

fn validRespId(resp: []const u8) ?[]const u8 {
    const id = json.rawStr(resp, "id") orelse return null;
    if (id.len == 0 or id.len > provider.max_id) return null;
    return id;
}

fn invalidTerminal(s: *provider.Scratch, msg: []const u8) provider.Event {
    s.failure = .{ .retryable = true };
    s.failure.set(msg);
    return .failed;
}

/// Decodes one Responses event (a WebSocket text message or an SSE `data:` payload).
pub fn decodeResponsesEvent(data: []const u8, s: *provider.Scratch) provider.Event {
    const ty = json.rawStr(data, "type") orelse return .ignored;
    if (std.mem.eql(u8, ty, "response.output_text.delta")) {
        const d = json.get(data, "delta") orelse return .ignored;
        return .{ .text_delta = json.str(d, &s.text) orelse return .ignored };
    }
    if (std.mem.eql(u8, ty, "response.created") or std.mem.eql(u8, ty, "response.in_progress")) {
        const resp = json.get(data, "response") orelse return .ignored;
        if (!isObject(resp)) return .ignored;
        const id = validRespId(resp) orelse return .ignored;
        provider.copyId(&s.response_id, &s.response_id_len, id);
        return if (std.mem.eql(u8, ty, "response.created")) .started else .ignored;
    }
    if (std.mem.eql(u8, ty, "response.output_item.done")) {
        const item = json.get(data, "item") orelse return .ignored;
        return decodeItem(item, s);
    }
    if (std.mem.eql(u8, ty, "response.completed")) {
        const resp = json.get(data, "response") orelse return invalidTerminal(s, "malformed response.completed: missing response");
        if (!isObject(resp)) return invalidTerminal(s, "malformed response.completed: response is not an object");
        const id = validRespId(resp) orelse return invalidTerminal(s, "malformed response.completed: missing or invalid id");
        const st = json.rawStr(resp, "status") orelse return invalidTerminal(s, "malformed response.completed: missing status");
        provider.copyId(&s.response_id, &s.response_id_len, id);
        if (std.mem.eql(u8, st, "failed")) {
            s.failure = .{};
            fillFailure(&s.failure, json.get(resp, "error"));
            return .failed;
        }
        if (std.mem.eql(u8, st, "incomplete")) {
            var u = decodeUsage(resp);
            u.incomplete = true;
            return .{ .completed = u };
        }
        if (!std.mem.eql(u8, st, "completed")) {
            return invalidTerminal(s, "malformed response.completed: unsupported status");
        }
        if (json.get(resp, "error")) |e| {
            if (!json.isNull(e)) return invalidTerminal(s, "malformed response.completed: contradictory error field");
        }
        if (json.get(resp, "incomplete_details")) |d| {
            if (!json.isNull(d)) return invalidTerminal(s, "malformed response.completed: contradictory incomplete_details");
        }
        return .{ .completed = decodeUsage(resp) };
    }
    if (std.mem.eql(u8, ty, "response.incomplete")) {
        // Scratch slots are reused across events: an event without an id must not inherit a stale one.
        s.response_id_len = 0;
        const resp = json.get(data, "response") orelse return .{ .completed = .{ .incomplete = true } };
        if (!isObject(resp)) return invalidTerminal(s, "malformed response.incomplete: response is not an object");
        const opt_id = validRespId(resp);
        if (opt_id) |id| provider.copyId(&s.response_id, &s.response_id_len, id);
        const st = json.rawStr(resp, "status");
        if (st) |sv| {
            if (!std.mem.eql(u8, sv, "incomplete")) return invalidTerminal(s, "malformed response.incomplete: invalid status");
        }
        if (json.path(resp, &.{ "incomplete_details", "reason" })) |r| {
            var rb: [32]u8 = undefined;
            if (json.str(r, &rb)) |rs| {
                if (std.mem.eql(u8, rs, "steered") and opt_id != null and st != null) {
                    return .{ .incomplete_steered = decodeUsage(resp) };
                }
            }
        }
        var u = decodeUsage(resp);
        u.incomplete = true;
        return .{ .completed = u };
    }
    if (std.mem.eql(u8, ty, "response.steer.accepted")) {
        s.steer_id_len = 0;
        if (json.path(data, &.{ "steer", "id" })) |v| {
            var sb: [provider.max_id]u8 = undefined;
            if (json.strExact(v, &sb)) |sid| provider.copyId(&s.steer_id, &s.steer_id_len, sid);
        }
        return .steer_accepted;
    }
    if (std.mem.eql(u8, ty, "response.steer.pending")) {
        s.steer_id_len = 0;
        if (json.path(data, &.{ "steer", "id" })) |v| {
            var sb: [provider.max_id]u8 = undefined;
            if (json.strExact(v, &sb)) |sid| provider.copyId(&s.steer_id, &s.steer_id_len, sid);
        }
        return .steer_pending;
    }
    if (std.mem.eql(u8, ty, "response.steer.failed")) {
        s.steer_id_len = 0;
        s.failure = .{};
        if (json.path(data, &.{ "steer", "id" })) |v| {
            var sb: [provider.max_id]u8 = undefined;
            if (json.strExact(v, &sb)) |sid| provider.copyId(&s.steer_id, &s.steer_id_len, sid);
        }
        fillFailure(&s.failure, json.get(data, "error"));
        return .steer_failed;
    }
    if (std.mem.eql(u8, ty, "response.failed")) {
        s.failure = .{};
        const err = json.path(data, &.{ "response", "error" });
        fillFailure(&s.failure, err);
        return .failed;
    }
    if (std.mem.eql(u8, ty, "error")) {
        s.failure = .{};
        fillFailure(&s.failure, json.get(data, "error") orelse data);
        return .failed;
    }
    return .ignored;
}

pub fn decodeUsage(resp: []const u8) provider.Usage {
    const u = json.get(resp, "usage") orelse return .{};
    var r: provider.Usage = .{};
    if (json.get(u, "input_tokens")) |v| r.input_tokens = @intCast(std.math.clamp(json.int(v) orelse 0, 0, std.math.maxInt(u32)));
    if (json.get(u, "output_tokens")) |v| r.output_tokens = @intCast(std.math.clamp(json.int(v) orelse 0, 0, std.math.maxInt(u32)));
    if (json.path(u, &.{ "input_tokens_details", "cached_tokens" })) |v| r.cached_tokens = @intCast(std.math.clamp(json.int(v) orelse 0, 0, std.math.maxInt(u32)));
    return r;
}

pub fn fillFailure(f: *provider.Failure, err_obj: ?[]const u8) void {
    const e = err_obj orelse {
        f.set("unknown provider error");
        f.retryable = true;
        return;
    };
    var buf: [256]u8 = undefined;
    const msg = if (json.get(e, "message")) |m| json.str(m, &buf) orelse "" else "";
    const code = json.rawStr(e, "code") orelse "";
    const ety = json.rawStr(e, "type") orelse "";
    var tmp: [256]u8 = undefined;
    const text = std.fmt.bufPrint(&tmp, "{s}{s}{s}", .{ if (code.len > 0) code else ety, if (msg.len > 0) ": " else "", msg }) catch msg;
    f.set(text);
    f.lost_state = std.mem.eql(u8, code, "previous_response_not_found");
    f.retryable = std.mem.eql(u8, ety, "server_error") or std.mem.eql(u8, code, "rate_limit_exceeded") or
        std.mem.eql(u8, code, "server_error") or std.mem.eql(u8, ety, "rate_limit_error") or
        std.mem.eql(u8, code, "websocket_connection_limit_reached");
}

pub fn decodeItem(item: []const u8, s: *provider.Scratch) provider.Event {
    const ity = json.rawStr(item, "type") orelse return .ignored;
    // Items that did not finish (status other than "completed") are truncated proposals or partial claims.
    if (json.rawStr(item, "status")) |st| {
        if (!std.mem.eql(u8, st, "completed") and (std.mem.eql(u8, ity, "computer_call") or std.mem.eql(u8, ity, "function_call") or std.mem.eql(u8, ity, "message"))) return .ignored;
    }
    if (std.mem.eql(u8, ity, "computer_call")) {
        decodeComputerCall(item, &s.batch);
        return .computer_call;
    }
    if (std.mem.eql(u8, ity, "function_call")) {
        const c = &s.call;
        c.* = .{};
        provider.copyId(&c.call_id, &c.call_id_len, json.rawStr(item, "call_id") orelse "");
        provider.copyId(&c.name, &c.name_len, json.rawStr(item, "name") orelse "");
        if (json.get(item, "arguments")) |a| {
            const args = json.strExact(a, &c.args) orelse {
                c.name_len = 0; // mark malformed so the call is refused instead of forwarding truncated JSON
                c.args_len = 0;
                return .function_call;
            };
            if (args.ptr != &c.args) {
                @memcpy(c.args[0..args.len], args);
            }
            c.args_len = @intCast(args.len);
        }
        return .function_call;
    }
    if (std.mem.eql(u8, ity, "message")) {
        const content = json.get(item, "content") orelse return .ignored;
        var it = json.ArrayIter.init(content);
        var o: usize = 0;
        while (it.next()) |part| {
            const pt = json.rawStr(part, "type") orelse continue;
            const field = if (std.mem.eql(u8, pt, "output_text")) "text" else if (std.mem.eql(u8, pt, "refusal")) "refusal" else continue;
            const t = json.get(part, field) orelse continue;
            var tmp: [4096]u8 = undefined;
            const txt = json.str(t, &tmp) orelse continue;
            const n = @min(txt.len, s.text.len - o);
            @memcpy(s.text[o .. o + n], txt[0..n]);
            o += n;
        }
        return .{ .message = s.text[0..o] };
    }
    return .ignored;
}

pub fn decodeComputerCall(item: []const u8, b: *provider.Batch) void {
    b.n = 0;
    b.n_invalid = 0;
    b.n_safety = 0;
    b.safety_present = false;
    b.arena_len = 0;
    provider.copyId(&b.call_id, &b.call_id_len, json.rawStr(item, "call_id") orelse "");
    if (json.get(item, "actions")) |arr| {
        var it = json.ArrayIter.init(arr);
        while (it.next()) |a| addAction(b, a);
    } else if (json.get(item, "action")) |a| {
        addAction(b, a);
    }
    if (json.get(item, "pending_safety_checks")) |arr| {
        if (!json.isNull(arr)) {
            var it = json.ArrayIter.init(arr);
            while (it.next()) |c| {
                b.safety_present = true;
                if (b.n_safety == provider.max_safety) {
                    invalid(b);
                    break;
                }
                const sid = json.rawStr(c, "id") orelse {
                    invalid(b);
                    continue;
                };
                if (sid.len == 0 or sid.len > provider.max_id) {
                    invalid(b);
                    continue;
                }
                const sc = &b.safety[b.n_safety];
                sc.* = .{};
                provider.copyId(&sc.id, &sc.id_len, sid);
                if (json.rawStr(c, "code")) |code| provider.copyId(&sc.code, &sc.code_len, code);
                if (json.get(c, "message")) |m| {
                    const t = json.str(m, &sc.message) orelse "";
                    if (t.ptr != &sc.message) {
                        const n = @min(t.len, sc.message.len);
                        @memcpy(sc.message[0..n], t[0..n]);
                        sc.message_len = @intCast(n);
                    } else sc.message_len = @intCast(t.len);
                }
                b.n_safety += 1;
            }
        }
    }
}

pub fn coord(obj: []const u8, key: []const u8) ?i32 {
    const v = json.get(obj, key) orelse return null;
    const n = json.int(v) orelse return null;
    if (n < -100_000 or n > 100_000) return null;
    return @intCast(n);
}

pub fn joinKeys(b: *provider.Batch, arr: ?[]const u8) ?[2]u16 {
    const a = arr orelse return null;
    if (json.isNull(a)) return null;
    var tmp: [256]u8 = undefined;
    var n: usize = 0;
    var it = json.ArrayIter.init(a);
    while (it.next()) |k| {
        var kb: [32]u8 = undefined;
        const ks = json.strExact(k, &kb) orelse return null;
        if (n + ks.len + 1 > tmp.len) return null;
        if (n > 0) {
            tmp[n] = '+';
            n += 1;
        }
        @memcpy(tmp[n .. n + ks.len], ks);
        n += ks.len;
    }
    if (n == 0) return null;
    return b.store(tmp[0..n]);
}

pub fn addAction(b: *provider.Batch, a: []const u8) void {
    if (b.n == provider.max_actions) {
        b.n_invalid +|= 1;
        return;
    }
    const ty = json.rawStr(a, "type") orelse {
        b.n_invalid +|= 1;
        return;
    };
    var act: provider.Action = .{ .kind = .wait };
    const Map = struct { name: []const u8, kind: provider.ActionKind };
    const kinds = [_]Map{
        .{ .name = "click", .kind = .click },           .{ .name = "double_click", .kind = .double_click },
        .{ .name = "scroll", .kind = .scroll },         .{ .name = "type", .kind = .type_text },
        .{ .name = "keypress", .kind = .keypress },     .{ .name = "move", .kind = .move },
        .{ .name = "drag", .kind = .drag },             .{ .name = "wait", .kind = .wait },
        .{ .name = "screenshot", .kind = .screenshot },
    };
    var found = false;
    for (kinds) |k| if (std.mem.eql(u8, ty, k.name)) {
        act.kind = k.kind;
        found = true;
    };
    if (!found) {
        b.n_invalid +|= 1;
        return;
    }
    switch (act.kind) {
        .click, .double_click, .move, .scroll => {
            act.x = coord(a, "x") orelse return invalid(b);
            act.y = coord(a, "y") orelse return invalid(b);
            if (act.kind == .click) {
                const btn = json.rawStr(a, "button") orelse "left";
                act.button = if (std.mem.eql(u8, btn, "right")) .right else if (std.mem.eql(u8, btn, "wheel") or std.mem.eql(u8, btn, "middle")) .middle else if (std.mem.eql(u8, btn, "back")) .back else if (std.mem.eql(u8, btn, "forward")) .forward else .left;
            }
            if (act.kind == .scroll) {
                act.scroll_x = coord(a, "scroll_x") orelse 0;
                act.scroll_y = coord(a, "scroll_y") orelse 0;
            }
            if (json.get(a, "keys")) |kv| {
                if (!json.isNull(kv)) {
                    var check_it = json.ArrayIter.init(kv);
                    if (check_it.next() != null) {
                        const r = joinKeys(b, kv) orelse return invalid(b);
                        act.mods_off = r[0];
                        act.mods_len = r[1];
                    }
                }
            }
        },
        .type_text => {
            const t = json.get(a, "text") orelse return invalid(b);
            var tmp: [provider.arena_cap]u8 = undefined;
            const s = json.strExact(t, &tmp) orelse return invalid(b);
            const r = b.store(s) orelse return invalid(b);
            act.text_off = r[0];
            act.text_len = r[1];
        },
        .keypress => {
            const r = joinKeys(b, json.get(a, "keys")) orelse return invalid(b);
            act.text_off = r[0];
            act.text_len = r[1];
        },
        .drag => {
            const p = json.get(a, "path") orelse return invalid(b);
            var it = json.ArrayIter.init(p);
            while (it.next()) |pt| {
                if (act.n_points == provider.max_points) break;
                act.points[act.n_points] = .{ coord(pt, "x") orelse return invalid(b), coord(pt, "y") orelse return invalid(b) };
                act.n_points += 1;
            }
            if (act.n_points < 2) return invalid(b);
            act.x = act.points[0][0];
            act.y = act.points[0][1];
        },
        .wait, .screenshot => {},
    }
    b.actions[b.n] = act;
    b.n += 1;
}

pub fn invalid(b: *provider.Batch) void {
    b.n_invalid +|= 1;
}

/// Decodes one Realtime transcription-session server event.
pub fn decodeRealtimeEvent(data: []const u8, s: *provider.Scratch) provider.Event {
    const ty = json.rawStr(data, "type") orelse return .ignored;
    if (std.mem.eql(u8, ty, "conversation.item.input_audio_transcription.delta")) {
        const d = json.get(data, "delta") orelse return .ignored;
        return .{ .transcript_delta = json.str(d, &s.text) orelse return .ignored };
    }
    if (std.mem.eql(u8, ty, "conversation.item.input_audio_transcription.completed")) {
        const d = json.get(data, "transcript") orelse return .ignored;
        return .{ .transcript_done = json.str(d, &s.text) orelse return .ignored };
    }
    if (std.mem.eql(u8, ty, "input_audio_buffer.speech_started")) return .speech_started;
    if (std.mem.eql(u8, ty, "input_audio_buffer.speech_stopped")) return .speech_stopped;
    if (std.mem.eql(u8, ty, "error") or std.mem.eql(u8, ty, "conversation.item.input_audio_transcription.failed")) {
        s.failure = .{};
        fillFailure(&s.failure, json.get(data, "error") orelse data);
        return .failed;
    }
    return .ignored;
}

// ------------------------------------------------------------------------------------------------ tests
