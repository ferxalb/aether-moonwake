//! OpenAI wire protocol (sans-I/O): Responses API with the `computer` tool (WebSocket mode or HTTP+SSE) and Realtime
//! transcription sessions. Encodes requests into fixed buffers and decodes server events into provider-neutral
//! events without allocating.
const std = @import("std");
const json = @import("json.zig");
const openai_decode = @import("openai_decode.zig");
const openai_test = @import("openai_test.zig");
pub const decodeResponsesEvent = openai_decode.decodeResponsesEvent;
const decodeUsage = openai_decode.decodeUsage;
const fillFailure = openai_decode.fillFailure;
const decodeItem = openai_decode.decodeItem;
pub const decodeComputerCall = openai_decode.decodeComputerCall;
const coord = openai_decode.coord;
const joinKeys = openai_decode.joinKeys;
const addAction = openai_decode.addAction;
const invalid = openai_decode.invalid;
pub const decodeRealtimeEvent = openai_decode.decodeRealtimeEvent;
pub const provider = @import("provider.zig");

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

pub const TextStream = struct {
    ctx: *anyopaque,
    write: *const fn (*anyopaque, *json.Writer) void,
};

pub const Input = union(enum) {
    user_text: []const u8,
    user_text_stream: TextStream,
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
    /// Hard cap on generated tokens (reasoning included): the reservation admission held back from the window.
    max_output_tokens: ?u32 = null,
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

pub const local_tools_json =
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
    w.raw(",\"truncation\":\"disabled\",\"parallel_tool_calls\":true");
    if (r.max_output_tokens) |m| w.print(",\"max_output_tokens\":{d}", .{m});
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
            .user_text, .user_text_stream, .user_image => {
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
                        .user_text_stream => |ts| {
                            if (j > i) w.byte(',');
                            w.raw("{\"type\":\"input_text\",\"text\":\"");
                            ts.write(ts.ctx, w);
                            w.raw("\"}");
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

pub const testing = std.testing;

test {
    _ = openai_decode;
    _ = openai_test;
}
