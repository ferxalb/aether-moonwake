//! Routes runtime events into the floating bar: real events go to the activity log, a live transcript goes to the
//! field, and transient diagnostics become a short notice. Nothing here changes task state: the bar renders the
//! lifecycle only from the runtime snapshot.
const std = @import("std");
const rtm = @import("runtime.zig");
const sync = @import("sync.zig");
const hud = @import("mac_float_hud.zig");
const model = @import("mac_hud_model.zig");
const a11y = @import("mac_a11y.zig");
const act = @import("mac_hud_activity.zig");

var partial_buf: [256]u8 = @splat(0);
var partial_len: u16 = 0;
var notice_until_ns: u64 = 0;

/// The live transcript of what the user is saying.
pub fn partial() []const u8 {
    return partial_buf[0..partial_len];
}

pub fn clearPartial() void {
    partial_len = 0;
}

/// Shows `text` under the field for `seconds`.
pub fn notify(text: []const u8, seconds: u64) void {
    hud.setNotice(text);
    notice_until_ns = sync.now() + seconds * std.time.ns_per_s;
}

/// Clears an expired notice. Cheap: one comparison per tick.
pub fn expire() void {
    if (notice_until_ns != 0 and sync.now() >= notice_until_ns) {
        notice_until_ns = 0;
        hud.clearNotice();
    }
}

pub fn handle(rt: *rtm.Runtime, ev: *const rtm.Event, last_rev: u64) void {
    const text = ev.textSlice();
    // Diagnostics with no lifecycle transition are announced here; transitions are announced from the snapshot.
    if ((ev.kind == .warning or ev.kind == .error_) and model.announceDiagnostic(&rt.snapshot(), last_rev, text)) {
        a11y.announce(text);
    }
    if (ev.kind == .transcript_partial) {
        const n = model.utf8Prefix(text, partial_buf.len).len;
        if (n > 0) @memcpy(partial_buf[0..n], text[0..n]);
        partial_len = @intCast(n);
        return;
    }
    if (ev.kind == .transcript) partial_len = 0;
    const kind: act.Kind = switch (ev.kind) {
        .action => .action,
        .status => .status,
        .assistant => .said,
        .warning => .warning,
        .error_ => .failure,
        .takeover => .takeover,
        .local_result, .finished => .result,
        else => return,
    };
    if (ev.task_id != 0) {
        hud.recordEvent(ev.task_id, kind, if (ev.kind == .finished) observedOutcome(ev.outcome) else .none, text);
    } else if (kind == .warning or kind == .failure) {
        notify(text, 4);
    }
}

/// The outcome a terminal event reported. Anything the runtime did not state stays `.none`.
fn observedOutcome(code: u32) act.Outcome {
    return switch (code) {
        1 => .done,
        2 => .failed,
        3 => .stopped,
        4 => .unverified,
        else => .none,
    };
}

test "events: only a reported terminal outcome becomes an outcome" {
    try std.testing.expectEqual(act.Outcome.done, observedOutcome(1));
    try std.testing.expectEqual(act.Outcome.unverified, observedOutcome(4));
    try std.testing.expectEqual(act.Outcome.none, observedOutcome(0));
    try std.testing.expectEqual(act.Outcome.none, observedOutcome(99));
}
