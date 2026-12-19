//! Native macOS floating bar tests: lifecycle projection through whole task flows, AppKit availability and the
//! pure geometry. Compiled and executed on macOS hosts via `zig build test-runtime`.
const std = @import("std");
const builtin = @import("builtin");
const moonwake = @import("moonwake");
const tl = moonwake.task_lifecycle;
const model = @import("mac_hud_model.zig");
const layout = @import("mac_hud_layout.zig");

test "mac_hud: a full task flow drives mode, controls and a single spinner" {
    var tr: tl.Tracker = .{};
    const mic_on: model.MicState = .{ .has_mic = true, .voice_on = true };

    const s0 = tr.snapshot(true);
    const v0 = model.project(&s0, mic_on, true, 0, .{});
    try std.testing.expectEqual(model.Mode.listening, v0.mode);
    try std.testing.expect(!v0.show_spinner and !v0.show_stop and !v0.esc_stops_task);

    // A local command: spinner and Stop, but no Pause (only model tasks pause).
    const b_local = tr.beginTask(0, .local, 1, 100, "click Save");
    const s1 = tr.snapshot(false);
    const v1 = model.project(&s1, mic_on, true, s0.revision, .{});
    try std.testing.expectEqual(model.Mode.working, v1.mode);
    try std.testing.expect(v1.show_spinner and v1.show_stop and !v1.show_pause and v1.esc_stops_task);
    try std.testing.expectEqual(model.MicVisual.listening, v1.mic_visual);

    _ = tr.finish(b_local.task_id, .done, 120, "Done.");
    const s2 = tr.snapshot(false);
    const v2 = model.project(&s2, mic_on, true, s1.revision, .{});
    try std.testing.expect(!v2.show_spinner and !v2.show_stop and v2.success_transition and v2.show_dismiss);
    try std.testing.expectEqualStrings("Done.", v2.announcement);

    // An escalated task: pausable, paused (Stop stays), resumed state, then stopped.
    const b_comp = tr.beginTask(0, .local, 2, 200, "open Notes");
    try std.testing.expect(tr.escalate(b_comp.task_id, 2, "asking model"));
    const s3 = tr.snapshot(true);
    const v3 = model.project(&s3, mic_on, true, s2.revision, .{});
    try std.testing.expect(v3.show_spinner and v3.show_stop and v3.show_pause);

    try std.testing.expect(tr.pause(.user, "Paused."));
    const s4 = tr.snapshot(true);
    const v4 = model.project(&s4, mic_on, true, s3.revision, .{});
    try std.testing.expectEqual(model.Mode.paused, v4.mode);
    try std.testing.expect(!v4.show_spinner and v4.show_stop and v4.show_resume and !v4.show_pause);

    _ = tr.finish(b_comp.task_id, .stopped, 250, "Stopped.");
    const s5 = tr.snapshot(true);
    const v5 = model.project(&s5, mic_on, true, s4.revision, .{});
    try std.testing.expectEqual(model.Mode.stopped, v5.mode);
    try std.testing.expect(!v5.show_spinner and !v5.show_stop and !v5.success_transition);
    try std.testing.expectEqualStrings("Stopped.", v5.announcement);

    // A stale revision never re-announces.
    try std.testing.expectEqual(@as(usize, 0), model.project(&s5, mic_on, true, s5.revision + 1, .{}).announcement.len);
}

test "mac_hud: the spinner never runs while paused, confirming, stopping or finished" {
    var tr: tl.Tracker = .{};
    const b = tr.beginTask(0, .model, 1, 10, "Send");
    _ = tr.beginConfirm(.action, 9, 1, "Send?");
    const confirming = tr.snapshot(true);
    const vc = model.project(&confirming, .{}, true, 0, .{});
    try std.testing.expect(!vc.show_spinner and vc.show_stop and vc.stop_enabled);
    _ = tr.finish(b.task_id, .failed, 20, "Failed");
    const failed = tr.snapshot(true);
    const vf = model.project(&failed, .{}, true, confirming.revision, .{});
    try std.testing.expect(!vf.show_spinner and !vf.show_stop and vf.action == .edit);
}

test "mac_hud: AppKit availability and header geometry on macOS" {
    if (builtin.os.tag != .macos) return;
    const glass = @import("mac_glass.zig");
    _ = glass.liquidAvailable();
    _ = glass.reduceMotion();
    // Stop keeps its place whatever else is on the row.
    const busy = layout.header(.{ .stop = true, .pause = true, .disclosure = true, .mic = true, .wave = true });
    try std.testing.expectEqual(layout.width - layout.inset, busy.stop.right());
    try std.testing.expect(busy.content.w >= layout.content_min);
}
