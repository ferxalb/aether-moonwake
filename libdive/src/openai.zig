//! OpenAI wire protocol (sans-I/O): Responses API with the `computer` tool (WebSocket mode or HTTP+SSE) and Realtime
//! transcription sessions. Encodes requests into fixed buffers and decodes server events into provider-neutral
//! events without allocating.
const std = @import("std");
const json = @import("json.zig");
const provider = @import("provider.zig");

pub const Transport = enum { websocket, http };

pub const capabilities: provider.Capabilities = .{
    .computer_tool = true,
    .function_tools = true,
    .server_state = true,
    .images = true,
    .persistent = true,
};

pub const host = "api.openai.com";
pub const responses_path = "/v1/responses";
pub const realtime_transcription_path = "/v1/realtime?intent=transcription";

// ------------------------------------------------------------------------------------------------ requests

pub const ImageRef = struct {
    /// "image/jpeg" or "image/png"
    mime: []const u8,
    bytes: []const u8,
};

pub const Input = union(enum) {
    user_text: []const u8,
    user_image: ImageRef,
    computer_output: struct {
        call_id: []const u8,
        image: ImageRef,
        acknowledged: []const provider.SafetyCheck = &.{},
    },
    function_output: struct { call_id: []const u8, output: []const u8 },
};

pub const Request = struct {
    transport: Transport,
    model: []const u8,
    instructions: []const u8,
    previous_response_id: ?[]const u8 = null,
    /// WebSocket lane; null = default lane
    stream_id: ?[]const u8 = null,
    /// false keeps nothing on the provider beyond the connection cache (privacy default)
    store: bool = false,
    /// "low" | "medium" | "high" | null (provider default)
    reasoning_effort: ?[]const u8 = "low",
    computer_tool: bool = true,
    /// Send `"detail":"original"` with screenshots (coordinates then map 1:1 to the image).
    detail_original: bool = true,
    /// Built-in local function tools (open_app, press_element, set_text).
    local_tools: bool = true,
    inputs: []const Input,
};

pub fn writeImageUrl(w: *json.Writer, img: ImageRef) void {
    w.byte('"');
    w.raw("data:");
    w.raw(img.mime);
    w.raw(";base64,");
    w.base64(img.bytes);
    w.byte('"');
}

const local_tools_json =
    \\{"type":"function","name":"open_app","description":"Launch or bring to front an application by name. Much faster than clicking through a dock, launcher or menu.","parameters":{"type":"object","properties":{"name":{"type":"string","description":"Application name, e.g. Safari, TextEdit, Calculator"}},"required":["name"],"additionalProperties":false},"strict":true},
    \\{"type":"function","name":"press_element","description":"Press a control in the target window by its visible label or accessibility description (e.g. 'Save', 'Increment'). Resolved locally from the accessibility tree; works even if the control is partly covered. Prefer this over a pixel click when the control has a clear label.","parameters":{"type":"object","properties":{"label":{"type":"string"}},"required":["label"],"additionalProperties":false},"strict":true},
    \\{"type":"function","name":"press_elements","description":"Press several controls in the target window in order, each by its visible label or accessibility description (e.g. [\"7\",\"+\",\"5\",\"=\"]). Every label is resolved locally from the accessibility tree before anything is pressed; nothing runs if one is missing or ambiguous. No pointer movement. Prefer this over a batch of pixel clicks on labelled controls (at most 16 labels).","parameters":{"type":"object","properties":{"labels":{"type":"array","items":{"type":"string"}}},"required":["labels"],"additionalProperties":false},"strict":true},
    \\{"type":"function","name":"set_text","description":"Replace the text of an editable field in the focused window, found by its label or placeholder. Verified by reading the value back.","parameters":{"type":"object","properties":{"label":{"type":"string"},"text":{"type":"string"}},"required":["label","text"],"additionalProperties":false},"strict":true}
;

pub fn writeResponsesCreate(w: *json.Writer, r: Request) void {
    w.byte('{');
    if (r.transport == .websocket) {
        w.raw("\"type\":\"response.create\",");
        if (r.stream_id) |s| {
            w.key("stream_id");
            w.str(s);
            w.byte(',');
        }
    } else {
        w.raw("\"stream\":true,");
    }
    w.key("model");
    w.str(r.model);
    w.raw(",\"store\":");
    w.raw(if (r.store) "true" else "false");
    w.raw(",\"truncation\":\"auto\",\"parallel_tool_calls\":true");
    if (r.reasoning_effort) |e| {
        w.raw(",\"reasoning\":{\"effort\":");
        w.str(e);
        w.byte('}');
    }
    if (r.previous_response_id) |p| {
        w.raw(",\"previous_response_id\":");
        w.str(p);
    }
    w.raw(",\"instructions\":");
    w.str(r.instructions);
    w.raw(",\"tools\":[");
    var first = true;
    if (r.computer_tool) {
        w.raw("{\"type\":\"computer\"}");
        first = false;
    }
    if (r.local_tools) {
        if (!first) w.byte(',');
        w.raw(local_tools_json);
    }
    w.raw("],\"input\":[");
    // Consecutive user text/image inputs are merged into one user message.
    var i: usize = 0;
    var first_item = true;
    while (i < r.inputs.len) {
        if (!first_item) w.byte(',');
        first_item = false;
        switch (r.inputs[i]) {
            .user_text, .user_image => {
                w.raw("{\"role\":\"user\",\"content\":[");
                var j = i;
                while (j < r.inputs.len) : (j += 1) {
                    switch (r.inputs[j]) {
                        .user_text => |t| {
                            if (j > i) w.byte(',');
                            w.raw("{\"type\":\"input_text\",\"text\":");
                            w.str(t);
                            w.byte('}');
                        },
                        .user_image => |img| {
                            if (j > i) w.byte(',');
                            w.raw("{\"type\":\"input_image\",\"image_url\":");
                            writeImageUrl(w, img);
                            w.raw(if (r.detail_original) ",\"detail\":\"original\"}" else ",\"detail\":\"high\"}");
                        },
                        else => break,
                    }
                }
                w.raw("]}");
                i = j;
                continue;
            },
            .computer_output => |c| {
                w.raw("{\"type\":\"computer_call_output\",\"call_id\":");
                w.str(c.call_id);
                w.raw(",\"output\":{\"type\":\"computer_screenshot\",\"image_url\":");
                writeImageUrl(w, c.image);
                if (r.detail_original) w.raw(",\"detail\":\"original\"");
                w.byte('}');
                if (c.acknowledged.len > 0) {
                    w.raw(",\"acknowledged_safety_checks\":[");
                    for (c.acknowledged, 0..) |*s, k| {
                        if (k > 0) w.byte(',');
                        w.raw("{\"id\":");
                        w.str(s.idSlice());
                        if (s.code_len > 0) {
                            w.raw(",\"code\":");
                            w.str(s.codeSlice());
                        }
                        if (s.message_len > 0) {
                            w.raw(",\"message\":");
                            w.str(s.messageSlice());
                        }
                        w.byte('}');
                    }
                    w.byte(']');
                }
                w.byte('}');
            },
            .function_output => |f| {
                w.raw("{\"type\":\"function_call_output\",\"call_id\":");
                w.str(f.call_id);
                w.raw(",\"output\":");
                w.str(f.output);
                w.byte('}');
            },
        }
        i += 1;
    }
    w.raw("]}");
}

/// Mid-turn steering over a persistent Responses API WebSocket connection.
/// Accepts only type, previous_response_id, and input.
pub fn writeResponsesSteer(w: *json.Writer, previous_response_id: []const u8, input: []const u8) void {
    w.raw("{\"type\":\"response.steer\",\"previous_response_id\":");
    w.str(previous_response_id);
    w.raw(",\"input\":");
    w.str(input);
    w.byte('}');
}

/// Realtime transcription session (`?intent=transcription`). The client does VAD and commits each turn.
pub fn writeTranscriptionSession(w: *json.Writer, model: []const u8, language: ?[]const u8) void {
    w.raw("{\"type\":\"session.update\",\"session\":{\"type\":\"transcription\",\"audio\":{\"input\":{");
    w.raw("\"format\":{\"type\":\"audio/pcm\",\"rate\":24000},\"noise_reduction\":{\"type\":\"near_field\"},");
    w.raw("\"transcription\":{\"model\":");
    w.str(model);
    if (language) |l| {
        w.raw(",\"languages\":[");
        w.str(l);
        w.byte(']');
    }
    w.raw("},\"turn_detection\":null}}}}");
}

pub fn writeAudioAppend(w: *json.Writer, pcm16: []const u8) void {
    w.raw("{\"type\":\"input_audio_buffer.append\",\"audio\":\"");
    w.base64(pcm16);
    w.raw("\"}");
}

pub const audio_commit = "{\"type\":\"input_audio_buffer.commit\"}";
pub const audio_clear = "{\"type\":\"input_audio_buffer.clear\"}";

// ------------------------------------------------------------------------------------------------ decoding

/// Decodes one Responses event (a WebSocket text message or an SSE `data:` payload).
pub fn decodeResponsesEvent(data: []const u8, s: *provider.Scratch) provider.Event {
    const ty = json.rawStr(data, "type") orelse return .ignored;
    if (std.mem.eql(u8, ty, "response.output_text.delta")) {
        const d = json.get(data, "delta") orelse return .ignored;
        return .{ .text_delta = json.str(d, &s.text) orelse return .ignored };
    }
    if (std.mem.eql(u8, ty, "response.created") or std.mem.eql(u8, ty, "response.in_progress")) {
        const resp = json.get(data, "response") orelse return .ignored;
        const id = json.rawStr(resp, "id") orelse return .ignored;
        provider.copyId(&s.response_id, &s.response_id_len, id);
        return if (std.mem.eql(u8, ty, "response.created")) .started else .ignored;
    }
    if (std.mem.eql(u8, ty, "response.output_item.done")) {
        const item = json.get(data, "item") orelse return .ignored;
        return decodeItem(item, s);
    }
    if (std.mem.eql(u8, ty, "response.completed")) {
        const resp = json.get(data, "response") orelse return .{ .completed = .{} };
        if (json.rawStr(resp, "id")) |id| provider.copyId(&s.response_id, &s.response_id_len, id);
        return .{ .completed = decodeUsage(resp) };
    }
    if (std.mem.eql(u8, ty, "response.incomplete")) {
        const resp = json.get(data, "response") orelse return .{ .completed = .{} };
        if (json.rawStr(resp, "id")) |id| provider.copyId(&s.response_id, &s.response_id_len, id);
        if (json.path(resp, &.{ "incomplete_details", "reason" })) |r| {
            var rb: [32]u8 = undefined;
            if (json.str(r, &rb)) |rs| {
                if (std.mem.eql(u8, rs, "steered")) return .{ .incomplete_steered = decodeUsage(resp) };
            }
        }
        return .{ .completed = decodeUsage(resp) };
    }
    if (std.mem.eql(u8, ty, "response.steer.accepted")) {
        if (json.path(data, &.{ "steer", "id" })) |v| {
            var sb: [provider.max_id]u8 = undefined;
            if (json.str(v, &sb)) |sid| provider.copyId(&s.steer_id, &s.steer_id_len, sid);
        }
        return .steer_accepted;
    }
    if (std.mem.eql(u8, ty, "response.steer.pending")) {
        if (json.path(data, &.{ "steer", "id" })) |v| {
            var sb: [provider.max_id]u8 = undefined;
            if (json.str(v, &sb)) |sid| provider.copyId(&s.steer_id, &s.steer_id_len, sid);
        }
        return .steer_pending;
    }
    if (std.mem.eql(u8, ty, "response.steer.failed")) {
        s.failure = .{};
        if (json.path(data, &.{ "steer", "id" })) |v| {
            var sb: [provider.max_id]u8 = undefined;
            if (json.str(v, &sb)) |sid| provider.copyId(&s.steer_id, &s.steer_id_len, sid);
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

fn decodeUsage(resp: []const u8) provider.Usage {
    const u = json.get(resp, "usage") orelse return .{};
    var r: provider.Usage = .{};
    if (json.get(u, "input_tokens")) |v| r.input_tokens = @intCast(std.math.clamp(json.int(v) orelse 0, 0, std.math.maxInt(u32)));
    if (json.get(u, "output_tokens")) |v| r.output_tokens = @intCast(std.math.clamp(json.int(v) orelse 0, 0, std.math.maxInt(u32)));
    if (json.path(u, &.{ "input_tokens_details", "cached_tokens" })) |v| r.cached_tokens = @intCast(std.math.clamp(json.int(v) orelse 0, 0, std.math.maxInt(u32)));
    return r;
}

fn fillFailure(f: *provider.Failure, err_obj: ?[]const u8) void {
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

fn decodeItem(item: []const u8, s: *provider.Scratch) provider.Event {
    const ity = json.rawStr(item, "type") orelse return .ignored;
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
            const args = json.str(a, &c.args) orelse "";
            if (args.ptr != &c.args) {
                const n = @min(args.len, c.args.len);
                @memcpy(c.args[0..n], args[0..n]);
                c.args_len = @intCast(n);
            } else c.args_len = @intCast(args.len);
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
    b.arena_len = 0;
    provider.copyId(&b.call_id, &b.call_id_len, json.rawStr(item, "call_id") orelse "");
    if (json.get(item, "actions")) |arr| {
        var it = json.ArrayIter.init(arr);
        while (it.next()) |a| addAction(b, a);
    } else if (json.get(item, "action")) |a| {
        addAction(b, a);
    }
    if (json.get(item, "pending_safety_checks")) |arr| {
        var it = json.ArrayIter.init(arr);
        while (it.next()) |c| {
            if (b.n_safety == provider.max_safety) break;
            const sc = &b.safety[b.n_safety];
            sc.* = .{};
            provider.copyId(&sc.id, &sc.id_len, json.rawStr(c, "id") orelse continue);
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

fn coord(obj: []const u8, key: []const u8) ?i32 {
    const v = json.get(obj, key) orelse return null;
    const n = json.int(v) orelse return null;
    if (n < -100_000 or n > 100_000) return null;
    return @intCast(n);
}

fn joinKeys(b: *provider.Batch, arr: ?[]const u8) ?[2]u16 {
    const a = arr orelse return null;
    if (json.isNull(a)) return null;
    var tmp: [256]u8 = undefined;
    var n: usize = 0;
    var it = json.ArrayIter.init(a);
    while (it.next()) |k| {
        var kb: [32]u8 = undefined;
        const ks = json.str(k, &kb) orelse return null;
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

fn addAction(b: *provider.Batch, a: []const u8) void {
    if (b.n == provider.max_actions) {
        b.n_invalid += 1;
        return;
    }
    const ty = json.rawStr(a, "type") orelse {
        b.n_invalid += 1;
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
        b.n_invalid += 1;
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
            if (joinKeys(b, json.get(a, "keys"))) |r| {
                act.mods_off = r[0];
                act.mods_len = r[1];
            }
        },
        .type_text => {
            const t = json.get(a, "text") orelse return invalid(b);
            var tmp: [provider.arena_cap]u8 = undefined;
            const s = json.str(t, &tmp) orelse return invalid(b);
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

fn invalid(b: *provider.Batch) void {
    b.n_invalid += 1;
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

const testing = std.testing;

test "decode computer_call with batched actions and safety checks" {
    var s: provider.Scratch = .{};
    const ev =
        \\{"type":"response.output_item.done","output_index":0,"item":{"type":"computer_call","id":"cu_1","call_id":"call_9",
        \\"status":"completed","actions":[{"type":"click","button":"left","x":100,"y":200},{"type":"type","text":"hello\nworld"},
        \\{"type":"keypress","keys":["CMD","S"]},{"type":"scroll","x":5,"y":6,"scroll_x":0,"scroll_y":-400},
        \\{"type":"drag","path":[{"x":1,"y":2},{"x":30,"y":40}]},{"type":"teleport"},{"type":"click","x":"nope","y":1}],
        \\"pending_safety_checks":[{"id":"sc_1","code":"malicious_instructions","message":"Possible injection"}]}}
    ;
    try testing.expect(decodeResponsesEvent(ev, &s) == .computer_call);
    const b = &s.batch;
    try testing.expectEqualStrings("call_9", b.callId());
    try testing.expectEqual(@as(u8, 5), b.n);
    try testing.expectEqual(@as(u8, 2), b.n_invalid);
    try testing.expectEqual(provider.ActionKind.click, b.actions[0].kind);
    try testing.expectEqual(@as(i32, 200), b.actions[0].y);
    try testing.expectEqualStrings("hello\nworld", b.text(&b.actions[1]));
    try testing.expectEqualStrings("CMD+S", b.text(&b.actions[2]));
    try testing.expectEqual(@as(i32, -400), b.actions[3].scroll_y);
    try testing.expectEqual(@as(u8, 2), b.actions[4].n_points);
    try testing.expectEqual(@as(u8, 1), b.n_safety);
    try testing.expectEqualStrings("malicious_instructions", b.safety[0].codeSlice());
}

test "decode lifecycle, function call, message and errors" {
    var s: provider.Scratch = .{};
    try testing.expect(decodeResponsesEvent("{\"type\":\"response.created\",\"response\":{\"id\":\"resp_1\",\"status\":\"in_progress\"}}", &s) == .started);
    try testing.expectEqualStrings("resp_1", s.responseId());
    const fc = "{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"function_call\",\"call_id\":\"c2\",\"name\":\"open_app\",\"arguments\":\"{\\\"name\\\":\\\"TextEdit\\\"}\"}}";
    try testing.expect(decodeResponsesEvent(fc, &s) == .function_call);
    try testing.expectEqualStrings("open_app", s.call.nameSlice());
    try testing.expectEqualStrings("{\"name\":\"TextEdit\"}", s.call.argsSlice());
    const msg = "{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"Done.\"}]}}";
    try testing.expectEqualStrings("Done.", decodeResponsesEvent(msg, &s).message);
    const done = "{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_1\",\"usage\":{\"input_tokens\":1500,\"output_tokens\":42,\"input_tokens_details\":{\"cached_tokens\":1024}}}}";
    const u = decodeResponsesEvent(done, &s).completed;
    try testing.expectEqual(@as(u32, 1500), u.input_tokens);
    try testing.expectEqual(@as(u32, 1024), u.cached_tokens);
    const err = "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"code\":\"previous_response_not_found\",\"message\":\"Previous response not found\"}}";
    try testing.expect(decodeResponsesEvent(err, &s) == .failed);
    try testing.expect(s.failure.lost_state and !s.failure.retryable);
    try testing.expect(decodeResponsesEvent("{garbage", &s) == .ignored);
    try testing.expect(decodeResponsesEvent("{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"computer_call\"}}", &s) == .computer_call);
    try testing.expectEqual(@as(u8, 0), s.batch.n);
}

test "encode response.create with computer output and safety acks" {
    var buf: [4096]u8 = undefined;
    var w = json.Writer.init(&buf);
    var sc: provider.SafetyCheck = .{};
    provider.copyId(&sc.id, &sc.id_len, "sc_1");
    const inputs = [_]Input{
        .{ .computer_output = .{ .call_id = "call_9", .image = .{ .mime = "image/jpeg", .bytes = "xyz" }, .acknowledged = &.{sc} } },
        .{ .user_text = "Note: action 2 was rejected (stale)." },
    };
    writeResponsesCreate(&w, .{ .transport = .websocket, .model = "m", .instructions = "be \"fast\"", .previous_response_id = "resp_1", .inputs = &inputs, .local_tools = false });
    try testing.expect(w.ok());
    const out = w.slice();
    try testing.expect(json.eqlField(out, "type", "response.create"));
    try testing.expectEqualStrings("resp_1", json.rawStr(out, "previous_response_id").?);
    var it = json.ArrayIter.init(json.get(out, "input").?);
    const first = it.next().?;
    try testing.expect(json.eqlField(first, "type", "computer_call_output"));
    try testing.expectEqualStrings("data:image/jpeg;base64,eHl6", json.rawStr(json.get(first, "output").?, "image_url").?);
    try testing.expect(json.get(first, "acknowledged_safety_checks") != null);
    const second = it.next().?;
    try testing.expect(json.eqlField(second, "role", "user"));
    var be: [64]u8 = undefined;
    try testing.expectEqualStrings("be \"fast\"", json.str(json.get(out, "instructions").?, &be).?);
}

test "decode realtime transcription events" {
    var s: provider.Scratch = .{};
    try testing.expectEqualStrings("Hello,", decodeRealtimeEvent("{\"type\":\"conversation.item.input_audio_transcription.delta\",\"item_id\":\"i\",\"content_index\":0,\"delta\":\"Hello,\"}", &s).transcript_delta);
    try testing.expectEqualStrings("stop", decodeRealtimeEvent("{\"type\":\"conversation.item.input_audio_transcription.completed\",\"item_id\":\"i\",\"transcript\":\"stop\"}", &s).transcript_done);
    try testing.expect(decodeRealtimeEvent("{\"type\":\"input_audio_buffer.speech_started\",\"audio_start_ms\":10}", &s) == .speech_started);
}
