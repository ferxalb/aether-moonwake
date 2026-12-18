//! Native macOS HUD lifecycle, capability, layout, hit-testing, and Reduce Motion tests.
//! Compiled and executed on macOS hosts via `zig build test-runtime`.
const std = @import("std");
const builtin = @import("builtin");
const moonwake = @import("moonwake");
const tl = moonwake.task_lifecycle;
const model = @import("mac_hud_model.zig");

test "mac_hud: lifecycle transitions drive spinner, stop, pause/resume and terminal feedback" {
    var tr: tl.Tracker = .{};
    const mic_on: model.MicState = .{ .has_mic = true, .voice_on = true };
    const mic_off: model.MicState = .{ .has_mic = true, .voice_on = false };

    // Idle with voice on: no spinner, no stop, mic listening.
    const s0 = tr.snapshot(true);
    const v0 = model.project(&s0, mic_on, true, 0);
    try std.testing.expect(!v0.show_spinner);
    try std.testing.expect(!v0.show_stop);
    try std.testing.expectEqual(model.CornerKind.hidden, v0.corner);
    try std.testing.expectEqual(model.MicVisual.listening, v0.mic_visual);
    try std.testing.expect(!v0.esc_stops_task);

    // Local command: spinner on, stop on, NOT pausable.
    const b_local = tr.beginTask(0, .local, 1, 100, "click Save");
    const s1 = tr.snapshot(false);
    const v1 = model.project(&s1, mic_off, true, s0.revision);
    try std.testing.expect(v1.show_spinner);
    try std.testing.expect(v1.show_stop);
    try std.testing.expectEqual(model.CornerKind.hidden, v1.corner);
    try std.testing.expect(v1.esc_stops_task);

    // Local command finishes done: spinner OFF, stop OFF, green flash once.
    _ = tr.finish(b_local.task_id, .done, 120, "Done.");
    const s2 = tr.snapshot(false);
    const v2 = model.project(&s2, mic_off, true, s1.revision);
    try std.testing.expect(!v2.show_spinner);
    try std.testing.expect(!v2.show_stop);
    try std.testing.expect(v2.flash_success);
    try std.testing.expectEqualStrings("Done.", v2.announcement);

    // Escalated composite task: pausable -> paused -> resumed -> stopped.
    const b_comp = tr.beginTask(0, .local, 2, 200, "open notas");
    try std.testing.expect(tr.escalate(b_comp.task_id, 2, "asking model"));
    const s3 = tr.snapshot(true);
    const v3 = model.project(&s3, mic_on, true, s2.revision);
    try std.testing.expect(v3.show_spinner);
    try std.testing.expect(v3.show_stop);
    try std.testing.expectEqual(model.CornerKind.pausable, v3.corner);

    try std.testing.expect(tr.pause(.user, "Paused."));
    const s4 = tr.snapshot(true);
    const v4 = model.project(&s4, mic_on, true, s3.revision);
    try std.testing.expect(!v4.show_spinner);
    try std.testing.expect(v4.show_stop); // Stop stays available while paused!
    try std.testing.expectEqual(model.CornerKind.resumable, v4.corner);
    try std.testing.expectEqual(model.BarTint.paused, v4.bar_tint);

    _ = tr.finish(b_comp.task_id, .stopped, 250, "Stopped.");
    const s5 = tr.snapshot(true);
    const v5 = model.project(&s5, mic_on, true, s4.revision);
    try std.testing.expect(!v5.show_spinner);
    try std.testing.expect(!v5.show_stop);
    try std.testing.expectEqual(model.CornerKind.hidden, v5.corner);
    try std.testing.expectEqual(model.BarTint.none, v5.bar_tint);
    try std.testing.expectEqualStrings("Stopped.", v5.announcement);

    // Failed task, stale revision, and hidden corner control invariants.
    const b_fail = tr.beginTask(0, .model, 3, 300, "run task");
    const s_work = tr.snapshot(true);
    try std.testing.expectEqual(model.CornerKind.hidden, model.project(&s_work, mic_on, false, s5.revision).corner);
    _ = tr.finish(b_fail.task_id, .failed, 320, "Failed.");
    const s_fail = tr.snapshot(true);
    const v_fail = model.project(&s_fail, mic_off, true, s_work.revision);
    try std.testing.expectEqual(model.BarTint.failed, v_fail.bar_tint);
    try std.testing.expect(!v_fail.show_spinner and !v_fail.show_stop);
    try std.testing.expectEqualStrings("Failed.", v_fail.announcement);
    // Stale revision never re-announces or flashes.
    try std.testing.expectEqual(@as(usize, 0), model.project(&s_fail, mic_off, true, s_fail.revision + 1).announcement.len);
}

test "mac_hud: AppKit availability and hit-testing geometry on macOS" {
    if (builtin.os.tag != .macos) return;
    const glass = @import("mac_glass.zig");
    _ = glass.liquidAvailable();
    _ = glass.reduceMotion();

    // Verify control geometry never overlaps and transparent drop area never intercepts clicks.
    const idle = model.layoutControls(false);
    const busy = model.layoutControls(true);
    try std.testing.expect(idle.prompt.right() + model.control_gap <= idle.mic.x);
    try std.testing.expect(busy.prompt.right() + model.control_gap <= busy.mic.x);
    try std.testing.expect(busy.mic.right() + 4 <= busy.stop.x);
    try std.testing.expect(!model.pointInBar(120, 4, busy.bar_width));
    try std.testing.expect(model.pointInBar(120, model.drop_gap + 12, busy.bar_width));
}
