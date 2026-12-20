//! OpenAI request writer and decoder tests.
const std = @import("std");
const json = @import("json.zig");
const hub_openai = @import("openai.zig");

const provider = hub_openai.provider;
const Input = hub_openai.Input;
const writeResponsesCreate = hub_openai.writeResponsesCreate;
const decodeResponsesEvent = hub_openai.decodeResponsesEvent;
const decodeRealtimeEvent = hub_openai.decodeRealtimeEvent;
const testing = hub_openai.testing;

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
    const done = "{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_1\",\"status\":\"completed\",\"usage\":{\"input_tokens\":1500,\"output_tokens\":42,\"input_tokens_details\":{\"cached_tokens\":1024}}}}";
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
