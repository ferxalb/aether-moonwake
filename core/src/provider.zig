//! Provider-neutral model capabilities, proposals and events (sans-I/O, fixed size).
//!
//! Every adapter (OpenAI today; other remote or local models later) decodes its wire format into these types, and
//! the agent loop consumes only these. Model output is an untrusted proposal: nothing here is executed directly;
//! the agent turns proposals into engine actions that pass the generation, freshness, focus and policy gates.
const std = @import("std");

pub const max_actions = 16;
pub const max_safety = 4;
pub const max_points = 16;
pub const max_id = 96;
pub const arena_cap = 4096;

pub const Capabilities = packed struct(u32) {
    /// Native pixel computer-use tool (batched actions over screenshots).
    computer_tool: bool = false,
    /// Function tools (structured JSON arguments).
    function_tools: bool = false,
    /// Server keeps conversation state; requests carry only new items.
    server_state: bool = false,
    /// Image input.
    images: bool = false,
    /// Streaming audio input (transcription or speech-to-speech).
    audio_in: bool = false,
    /// Persistent bidirectional connection.
    persistent: bool = false,
    _pad: u26 = 0,
};

pub const ActionKind = enum(u8) {
    click,
    double_click,
    scroll,
    type_text,
    keypress,
    move,
    drag,
    wait,
    screenshot,
};

pub const Button = enum(u8) { left = 0, right = 1, middle = 2, back = 3, forward = 4 };

pub const Action = struct {
    kind: ActionKind,
    button: Button = .left,
    x: i32 = 0,
    y: i32 = 0,
    scroll_x: i32 = 0,
    scroll_y: i32 = 0,
    /// type: text; keypress: key names joined by '+'. Offset/len into Batch.arena.
    text_off: u16 = 0,
    text_len: u16 = 0,
    /// drag path
    n_points: u8 = 0,
    points: [max_points][2]i32 = undefined,
    /// modifier keys held during a pointer action ("keys" field), joined by '+'.
    mods_off: u16 = 0,
    mods_len: u16 = 0,
};

pub const SafetyCheck = struct {
    id: [max_id]u8 = undefined,
    id_len: u8 = 0,
    code: [64]u8 = undefined,
    code_len: u8 = 0,
    message: [256]u8 = undefined,
    message_len: u16 = 0,

    pub fn idSlice(s: *const SafetyCheck) []const u8 {
        return s.id[0..s.id_len];
    }
    pub fn codeSlice(s: *const SafetyCheck) []const u8 {
        return s.code[0..s.code_len];
    }
    pub fn messageSlice(s: *const SafetyCheck) []const u8 {
        return s.message[0..s.message_len];
    }
};

/// One computer-use tool call: an ordered batch of actions planned against one screenshot.
pub const Batch = struct {
    call_id: [max_id]u8 = undefined,
    call_id_len: u8 = 0,
    actions: [max_actions]Action = undefined,
    n: u8 = 0,
    /// actions the decoder could not understand (reported back to the model, never executed)
    n_invalid: u8 = 0,
    safety: [max_safety]SafetyCheck = undefined,
    n_safety: u8 = 0,
    /// the call carried a safety check, even one rejected as malformed
    safety_present: bool = false,
    arena: [arena_cap]u8 = undefined,
    arena_len: u16 = 0,

    pub fn callId(b: *const Batch) []const u8 {
        return b.call_id[0..b.call_id_len];
    }
    pub fn text(b: *const Batch, a: *const Action) []const u8 {
        return b.arena[a.text_off .. a.text_off + a.text_len];
    }
    pub fn mods(b: *const Batch, a: *const Action) []const u8 {
        return b.arena[a.mods_off .. a.mods_off + a.mods_len];
    }
    /// Copies into the arena; returns (off, len) or null when full.
    pub fn store(b: *Batch, s: []const u8) ?[2]u16 {
        if (b.arena_len + s.len > arena_cap) return null;
        const off = b.arena_len;
        @memcpy(b.arena[off .. off + s.len], s);
        b.arena_len += @intCast(s.len);
        return .{ off, @intCast(s.len) };
    }
};

pub const FunctionCall = struct {
    call_id: [max_id]u8 = undefined,
    call_id_len: u8 = 0,
    name: [64]u8 = undefined,
    name_len: u8 = 0,
    /// raw JSON arguments (unescaped string content)
    args: [1024]u8 = undefined,
    args_len: u16 = 0,

    pub fn callId(f: *const FunctionCall) []const u8 {
        return f.call_id[0..f.call_id_len];
    }
    pub fn nameSlice(f: *const FunctionCall) []const u8 {
        return f.name[0..f.name_len];
    }
    pub fn argsSlice(f: *const FunctionCall) []const u8 {
        return f.args[0..f.args_len];
    }
};

pub const Usage = struct {
    input_tokens: u32 = 0,
    output_tokens: u32 = 0,
    cached_tokens: u32 = 0,
    /// the response ended incomplete (for example at the output limit)
    incomplete: bool = false,
};

pub const Failure = struct {
    /// worth retrying (rate limit, server error, transport)
    retryable: bool = false,
    /// the server no longer has the conversation state referenced by the request
    lost_state: bool = false,
    message: [256]u8 = undefined,
    message_len: u16 = 0,

    pub fn messageSlice(f: *const Failure) []const u8 {
        return f.message[0..f.message_len];
    }
    pub fn set(f: *Failure, s: []const u8) void {
        const n = @min(s.len, f.message.len);
        @memcpy(f.message[0..n], s[0..n]);
        f.message_len = @intCast(n);
    }
};

/// A decoded provider event. Large payloads live in the caller-provided `Scratch`; the event refers to it.
pub const Event = union(enum) {
    ignored,
    /// response accepted; id usable as previous_response_id once completed
    started,
    text_delta: []const u8,
    computer_call,
    function_call,
    message: []const u8,
    completed: Usage,
    /// response ended incomplete because a mid-turn steer was applied; server will auto-emit successor response
    incomplete_steered: Usage,
    /// mid-turn steering was queued on the current connection
    steer_accepted,
    /// mid-turn steering is waiting for required tool/approval output via response.create
    steer_pending,
    /// mid-turn steering failed; failure holds the reason
    steer_failed,
    failed,
    transcript_delta: []const u8,
    transcript_done: []const u8,
    speech_started,
    speech_stopped,
};

pub const Scratch = struct {
    response_id: [max_id]u8 = undefined,
    response_id_len: u8 = 0,
    steer_id: [max_id]u8 = undefined,
    steer_id_len: u8 = 0,
    batch: Batch = .{},
    call: FunctionCall = .{},
    failure: Failure = .{},
    text: [4096]u8 = undefined,

    pub fn responseId(s: *const Scratch) []const u8 {
        return s.response_id[0..s.response_id_len];
    }
    pub fn steerId(s: *const Scratch) []const u8 {
        return s.steer_id[0..s.steer_id_len];
    }
};

pub fn copyId(dst: []u8, len: *u8, src: []const u8) void {
    const n = @min(src.len, dst.len);
    @memcpy(dst[0..n], src[0..n]);
    len.* = @intCast(n);
}
