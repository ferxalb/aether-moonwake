//! Provider requests and response handling: direct streaming request writing, calls, completion, incomplete, failure.
const std = @import("std");
const abi = @import("abi.zig");
const provider = @import("provider.zig");
const openai = @import("openai.zig");
const json = @import("json.zig");
const keys = @import("keys.zig");
const hub_agent = @import("agent.zig");
const compile = @import("ctx_compile.zig");

const context = hub_agent.context;
const max_fn = hub_agent.max_fn;
const notes_cap = hub_agent.notes_cap;
const goal_cap = hub_agent.goal_cap;
const Agent = hub_agent.Agent;

pub const RequestOptions = struct {
    transport: openai.Transport,
    model: []const u8,
    instructions: []const u8,
    reasoning_effort: ?[]const u8 = "low",
    detail_original: bool = true,
    local_tools: bool = true,
    screenshot: openai.ImageRef,
    /// Per-turn context (e.g. the live desktop map). Sent as input, not instructions, so the cached prompt prefix
    /// (instructions and tools) stays identical across turns.
    context: []const u8 = "",
};

/// Rebuilt context + transient tail budget (matches the former 40 KiB stack buffer without allocating it).
pub const tail_cap = notes_cap + max_fn * (512 + 96) + provider.max_safety * 300 + 512;
pub const fresh_cap = 40 * 1024 - tail_cap;
comptime {
    // Protected state stored within mandatory_cap (including per-record rendering) plus fixed headers always fits.
    std.debug.assert(context.mandatory_cap + 1024 <= fresh_cap);
}

const FreshCtx = struct {
    a: *Agent,
    err: bool = false,
    fn write(raw: *anyopaque, w: *json.Writer) void {
        const self: *FreshCtx = @ptrCast(@alignCast(raw));
        const a = self.a;
        _ = compile.freshJson(&a.ctx, w, fresh_cap, a.step > 1, a.plan.hist_tokens) catch {
            self.err = true;
            return;
        };
        for (0..a.n_fn) |i| {
            w.strBody("\n\nResult of ");
            w.strBody(a.fns[i].nameSlice());
            w.strBody(": ");
            w.strBody(a.fn_out[i][0..a.fn_out_len[i]]);
        }
        if (a.n_acked > 0) {
            w.strBody("\n\nThe user approved these safety checks for the next step:");
            for (a.acked[0..a.n_acked]) |*c| {
                w.strBody(" ");
                w.strBody(c.message[0..c.message_len]);
            }
        }
        if (a.step > 1) w.strBody("\n\nThe screenshot shows the screen now, after the steps above. If the task is done, reply with a short final answer instead of acting again.");
        if (a.notes_len > 0) {
            w.strBody("\n\n");
            w.strBody(a.notes[0..a.notes_len]);
        }
        if (a.notes_dropped > 0) {
            var tmp: [80]u8 = undefined;
            if (std.fmt.bufPrint(&tmp, "\n({d} status notes were omitted for lack of space.)", .{a.notes_dropped})) |s| {
                w.strBody(s);
            } else |_| {}
        }
    }
};

fn writeDeltaStream(raw: *anyopaque, w: *json.Writer) void {
    const a: *Agent = @ptrCast(@alignCast(raw));
    _ = compile.deltaJson(&a.ctx, w);
}

/// Writes the request for the current `send` command directly into `w` with zero intermediate stack buffer.
/// Admission runs here when the host did not run it before building the desktop map.
pub fn writeRequest(a: *Agent, w: *json.Writer, o: RequestOptions) void {
    if (!a.plan.admitted) {
        const v = a.admit(.{ .transport = o.transport, .instructions = o.instructions, .image_bytes = o.screenshot.bytes.len, .map_bytes = o.context.len, .local_tools = o.local_tools });
        if (v == .capacity) {
            w.overflow = true;
            return;
        }
    }
    var inputs: [5 + max_fn]openai.Input = undefined;
    var n: usize = 0;
    var lane_buf: [16]u8 = undefined;
    const lane: ?[]const u8 = if (a.lane == 0) null else std.fmt.bufPrint(&lane_buf, "l{d}", .{a.lane % 30}) catch null;
    // HTTP requests run with store=false: every HTTP turn is a fresh, self-contained chain.
    const chained = a.head_len > 0 and o.transport == .websocket;
    var fresh_ctx: FreshCtx = .{ .a = a };
    if (!chained) {
        inputs[n] = .{ .user_text_stream = .{ .ctx = &fresh_ctx, .write = FreshCtx.write } };
        n += 1;
        if (o.context.len > 0) {
            inputs[n] = .{ .user_text = o.context };
            n += 1;
        }
        inputs[n] = .{ .user_image = o.screenshot };
        n += 1;
    } else {
        const has_call = a.pending_call_len > 0;
        if (has_call) {
            inputs[n] = .{ .computer_output = .{ .call_id = a.pending_call[0..a.pending_call_len], .image = o.screenshot, .acknowledged = a.acked[0..a.n_acked] } };
            n += 1;
        }
        for (0..a.n_fn) |i| {
            inputs[n] = .{ .function_output = .{ .call_id = a.fns[i].callId(), .output = a.fn_out[i][0..a.fn_out_len[i]] } };
            n += 1;
        }
        if (compile.hasDelta(&a.ctx)) {
            inputs[n] = .{ .user_text_stream = .{ .ctx = a, .write = writeDeltaStream } };
            n += 1;
        } else {
            a.ctx.inflight_rev = a.ctx.next_rev - 1;
        }
        if (a.notes_len > 0) {
            inputs[n] = .{ .user_text = a.notes[0..a.notes_len] };
            n += 1;
        }
        if (o.context.len > 0) {
            inputs[n] = .{ .user_text = o.context };
            n += 1;
        }
        if (!has_call) {
            inputs[n] = .{ .user_text = "No screenshot is attached to function results. Any desktop map in this turn is current; take a screenshot action if you need to see the screen." };
            n += 1;
        }
    }
    openai.writeResponsesCreate(w, .{
        .transport = o.transport,
        .model = o.model,
        .instructions = o.instructions,
        .previous_response_id = if (chained) a.head[0..a.head_len] else null,
        .stream_id = lane,
        .reasoning_effort = o.reasoning_effort,
        .detail_original = o.detail_original,
        .local_tools = o.local_tools,
        .max_output_tokens = a.cfg.limits.reserved_output,
        .inputs = inputs[0..n],
    });
    if (fresh_ctx.err) {
        a.cap_fault = true;
        w.overflow = true;
        return;
    }
    if (w.ok() and !a.verifySerialized(w, chained)) {
        a.cap_fault = true;
        a.pushNote(.warning, "Stopped: the serialized request exceeds the model's input capacity.");
        w.overflow = true;
    }
}

/// Called by the host once the request for `send` has been handed to the transport.
pub fn requestSent(a: *Agent, now: u64) void {
    a.now = now;
    a.sent_notes = a.notes_len;
    a.sent_acked = a.n_acked > 0;
}

pub fn resetTask(a: *Agent) void {
    a.req_id +%= 1;
    a.phase = .idle;
    a.outcome = .none;
    a.resp_state = .none;
    a.deadline = std.math.maxInt(u64);
    a.first_event_deadline = std.math.maxInt(u64);
    a.retries = 0;
    a.malformed = 0;
    a.step = 0;
    a.have_batch = false;
    a.batch_started = false;
    a.n_exec = 0;
    a.n_fn = 0;
    a.notes_len = 0;
    a.sent_notes = 0;
    a.notes_dropped = 0;
    a.final_len = 0;
    a.n_acked = 0;
    a.have_obs = false;
    a.wait_requested = false;
    a.steer_active = false;
    a.steer_text_len = 0;
    a.steer_target_len = 0;
    a.steer_rev = 0;
    a.window_noted = false;
    a.unc = @splat(.{});
    a.ws_disconnected_while_paused = false;
}

pub fn setGoal(a: *Agent, goal: []const u8) void {
    const n = context.clipLen(goal, goal_cap);
    @memcpy(a.goal[0..n], goal[0..n]);
    a.goal_len = @intCast(n);
}

pub fn sendRequest(a: *Agent) void {
    if (a.cap_fault) {
        a.pushNote(.warning, "Stopped: the mandatory context cannot be stored within its capacity.");
        return a.finish(.failed);
    }
    a.plan.admitted = false;
    if (a.step >= a.cfg.max_steps) {
        a.pushNote(.warning, "Stopped: step limit reached.");
        return a.finish(.failed);
    }
    a.step += 1;
    a.req_id +%= 1;
    a.got_event = false;
    a.resp_state = .none;
    a.tentative_len = 0;
    a.final_len = 0;
    a.have_batch = false;
    a.batch_started = false;
    a.n_exec = 0;
    a.n_fn_next = 0;
    a.wait_requested = false;
    a.phase = .requesting;
    a.first_event_deadline = a.now +| a.cfg.first_event_timeout_ns;
    a.deadline = a.now +| a.cfg.request_timeout_ns;
    a.push(.{ .send = a.req_id });
}

pub fn abandonRequest(a: *Agent) void {
    if (a.phase == .requesting or a.phase == .executing or a.phase == .awaiting_safety) {
        if (a.resp_state != .completed) {
            a.ctx.rollback();
            a.final_len = 0;
            a.push(.{ .abandon = a.req_id });
            a.lane +%= 1;
        }
    }
    a.req_id +%= 1;
    a.first_event_deadline = std.math.maxInt(u64);
    a.deadline = std.math.maxInt(u64);
}

pub fn dropExecution(a: *Agent) void {
    const keep_batch = a.have_batch and a.resp_state == .completed;
    a.n_exec = 0;
    a.have_batch = keep_batch;
}

pub fn onComputerCall(a: *Agent, b: *const provider.Batch) void {
    if (a.have_batch) {
        a.addNote("", "Only one computer call per turn is executed; the extra call was ignored.");
        return;
    }
    a.batch = b.*;
    a.have_batch = true;
    if (a.batch.n_invalid > 0) {
        // Later actions of a plan depend on the earlier ones: a call with a malformed part is not actionable at all.
        var tmp: [160]u8 = undefined;
        a.addNote("", std.fmt.bufPrint(&tmp, "{d} action(s) in your last call were malformed or unsupported; none of that call was executed.", .{a.batch.n_invalid}) catch "");
        a.batch.n = 0;
        a.batch.n_safety = 0;
    }
    a.summarizeBatch();
    if (a.batch.n == 0) {
        a.phase = .executing;
        return;
    }
    if (a.batch.n_safety > 0) {
        a.phase = .awaiting_safety;
        a.push(.ask_safety);
        return;
    }
    a.phase = .executing;
    a.executeBatch();
}

pub fn onFunctionCall(a: *Agent, f: *const provider.FunctionCall) void {
    if (a.n_fn_next == max_fn) {
        a.addNote("", "Too many function calls in one turn; extra calls were ignored.");
        return;
    }
    const i = a.n_fn_next;
    if (i == 0) a.n_fn = 0;
    a.fns[i] = f.*;
    a.fn_done[i] = false;
    a.fn_out_len[i] = 0;
    a.n_fn_next += 1;
    a.n_fn = a.n_fn_next;
    a.fn_rev[i] = a.recordCall(f);
    a.phase = .executing;
    a.push(.{ .run_function = i });
}

/// A response that stopped before it finished (output limit, provider cut-off). Claims and un-dispatched proposals
/// (including `awaiting_safety` batches) are discarded and remote state is dropped. Already-dispatched effects stand
/// and resolve through their own outcomes without replay.
fn onIncomplete(a: *Agent, u: provider.Usage) void {
    a.ctx.rollback();
    a.final_len = 0;
    a.reconcile(u); // exact usage still calibrates the estimator; remote state is dropped next
    a.usage_in += u.input_tokens;
    a.usage_out += u.output_tokens;
    a.usage_cached += u.cached_tokens;
    a.dropRemote();
    a.sent_notes = 0;
    a.sent_acked = false;
    a.pushNote(.warning, "The response ended incomplete (output limit or provider cut-off); its claims were discarded.");
    if (a.phase == .awaiting_safety) {
        // Nothing was dispatched yet: never allow approval to execute an incomplete proposal.
        a.have_batch = false;
        a.batch.n = 0;
        a.batch.n_safety = 0;
    } else if (a.n_exec > 0 or a.n_fn_next > 0) {
        return a.maybeBatchDone();
    }
    if (a.retries >= a.cfg.max_retries) {
        a.pushNote(.warning, "Stopped: the model response kept ending incomplete.");
        return a.finish(.failed);
    }
    a.retries += 1;
    a.have_batch = false;
    a.phase = .observing;
    a.push(.capture);
}

pub fn onCompleted(a: *Agent, u: provider.Usage, s: *const provider.Scratch) void {
    if (a.resp_state != .none) return; // only one terminal event per request
    if (u.incomplete) {
        a.resp_state = .incomplete;
        return onIncomplete(a, u);
    }
    a.resp_state = .completed;
    a.ctx.commit();
    a.reconcile(u);
    a.usage_in += u.input_tokens;
    a.usage_out += u.output_tokens;
    a.usage_cached += u.cached_tokens;
    var tmp: [128]u8 = undefined;
    a.pushNote(.usage, std.fmt.bufPrint(&tmp, "tokens in={d} (cached {d}) out={d}", .{ u.input_tokens, u.cached_tokens, u.output_tokens }) catch "");
    const id = if (s.response_id_len > 0) s.responseId() else a.tentative[0..a.tentative_len];
    provider.copyId(&a.head, &a.head_len, id);
    if (a.n_fn_next == 0) a.n_fn = 0;
    if (a.sent_acked) a.n_acked = 0;
    a.sent_acked = false;
    a.notes_dropped = 0;
    const keep = a.notes_len - @min(a.sent_notes, a.notes_len);
    std.mem.copyForwards(u8, a.notes[0..keep], a.notes[a.notes_len - keep .. a.notes_len]);
    a.notes_len = keep;
    if (keep > 0 and a.notes[0] == '\n') {
        std.mem.copyForwards(u8, a.notes[0 .. keep - 1], a.notes[1..keep]);
        a.notes_len -= 1;
    }
    a.sent_notes = 0;
    a.retries = 0;
    if (a.have_batch) {
        provider.copyId(&a.pending_call, &a.pending_call_len, a.batch.callId());
    } else {
        a.pending_call_len = 0;
    }
    if (!a.have_batch and a.n_fn == 0) return a.finish(.done);
    if (a.have_batch and a.batch.n == 0) {
        a.malformed += 1;
        if (a.malformed > a.cfg.max_malformed) {
            a.pushNote(.warning, "Stopped: the model repeatedly produced malformed actions.");
            return a.finish(.failed);
        }
    }
    a.maybeBatchDone();
}

pub fn onFailure(a: *Agent, f: *const provider.Failure) void {
    a.resp_state = .failed;
    a.final_len = 0;
    a.pushNote(.warning, f.messageSlice());
    a.ctx.rollback();
    if (f.lost_state or (a.have_batch and a.batch_started) or a.steer_active or a.ctx.hasSteered()) {
        a.dropRemote();
        if (f.lost_state) a.addNote("", "(The conversation was restarted after the provider lost its state.)");
    }
    a.dropExecution();
    if (!(f.retryable or f.lost_state) or a.retries >= a.cfg.max_retries) {
        a.req_id +%= 1;
        return a.finish(.failed);
    }
    a.retries += 1;
    a.req_id +%= 1;
    a.lane +%= 1;
    a.phase = .backoff;
    const shift: u6 = @intCast(@min(a.retries - 1, 5));
    a.deadline = a.now +| (a.cfg.retry_base_ns << shift);
    a.first_event_deadline = std.math.maxInt(u64);
}
