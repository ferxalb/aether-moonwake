//! Pure, platform-independent presentation and layout model for the native macOS floating HUD.
//! Projects authoritative `task_lifecycle.Snapshot` + independent microphone state + transient
//! notifications into deterministic view state, capabilities, accessibility announcements, and
//! non-overlapping control geometry. Tested identically on Linux and macOS.
const std = @import("std");
const moonwake = @import("moonwake");
const tl = moonwake.task_lifecycle;

pub const bar_h: f64 = 44;
pub const bar_w: f64 = 300;
pub const bar_w_busy: f64 = 336;
pub const drop_d: f64 = 30;
pub const drop_gap: f64 = 36;
pub const win_h: f64 = bar_h + drop_gap;
pub const top_gap: f64 = 10;
pub const btn_size: f64 = 28;
pub const text_x: f64 = 20;
pub const control_gap: f64 = 6;

pub const Rect = struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,

    pub fn right(r: Rect) f64 {
        return r.x + r.w;
    }
};

pub const ControlFrames = struct {
    bar_width: f64,
    prompt: Rect,
    mic: Rect,
    stop: Rect,
    stop_hidden: bool,
};

pub const MicState = struct {
    has_mic: bool = false,
    voice_on: bool = false,
    partial_text: []const u8 = "",
};

pub const MicVisual = enum(u8) {
    unavailable,
    off,
    listening,
};

pub const BarTint = enum(u8) {
    none,
    success,
    paused,
    unverified,
    failed,
    confirm,
};

pub const CornerKind = enum(u8) {
    hidden,
    pausable,
    resumable,
};

pub const ViewModel = struct {
    bar_tint: BarTint = .none,
    show_spinner: bool = false,
    show_stop: bool = false,
    corner: CornerKind = .hidden,
    mic_visual: MicVisual = .unavailable,
    esc_stops_task: bool = false,
    placeholder: []const u8 = "Control computer",
    a11y_status: []const u8 = "Ready",
    flash_success: bool = false,
    /// The snapshot carries a newer revision than the last rendered one (a new task, phase or summary).
    state_changed: bool = false,
    /// Non-empty when a transition should be announced to VoiceOver.
    announcement: []const u8 = "",
};

/// Whether the bar must be re-tinted to the base tint now. A running success flash survives re-renders of the same
/// snapshot (the session ticks far faster than the flash lasts); a new revision or a new base tint ends it.
pub fn retint(vm: ViewModel, cur_tint: BarTint, flashing: bool, applied_once: bool) bool {
    return vm.bar_tint != cur_tint or (flashing and vm.state_changed) or !applied_once;
}

/// Computes exact, non-overlapping control frames inside the bar for the given `show_stop` state.
pub fn layoutControls(show_stop: bool) ControlFrames {
    const w = if (show_stop) bar_w_busy else bar_w;
    const stop_x = w - btn_size - 8;
    const mic_x = if (show_stop) (stop_x - 4 - btn_size) else (w - btn_size - 10);
    const prompt_w = @max(60.0, mic_x - control_gap - text_x);
    return .{
        .bar_width = w,
        .prompt = .{ .x = text_x, .y = 11, .w = prompt_w, .h = 22 },
        .mic = .{ .x = mic_x, .y = 8, .w = btn_size, .h = btn_size },
        .stop = .{ .x = stop_x, .y = 8, .w = btn_size, .h = btn_size },
        .stop_hidden = !show_stop,
    };
}

/// Returns true only when `(px, py)` (window-local AppKit bottom-left coordinates) lies inside the
/// interactive bar capsule (`y >= drop_gap`). Transparent space below the bar is click-through.
pub fn pointInBar(px: f64, py: f64, cur_bar_w: f64) bool {
    return px >= 0 and px <= cur_bar_w and py >= drop_gap and py <= drop_gap + bar_h;
}

/// Whether a warning or error event's text should be announced on its own. The only text left to `project` is the
/// announcement it will actually emit for this snapshot against `prev_rev` (a starting or working snapshot, or one
/// whose revision was already rendered, announces nothing, so a diagnostic matching its summary is still spoken).
pub fn announceDiagnostic(snap: *const tl.Snapshot, prev_rev: u64, text: []const u8) bool {
    if (text.len == 0) return false;
    const vm = project(snap, .{}, true, prev_rev);
    return !(vm.announcement.len > 0 and std.mem.eql(u8, text, vm.announcement));
}

/// Pure projection from authoritative task snapshot + independent mic state to HUD presentation.
/// `prev_rev` is the last revision rendered by the UI (used to emit VoiceOver announcements once).
pub fn project(snap: *const tl.Snapshot, mic: MicState, visible: bool, prev_rev: u64) ViewModel {
    const mic_vis: MicVisual = if (!mic.has_mic) .unavailable else if (mic.voice_on) .listening else .off;
    const caps = snap.caps;
    const corner: CornerKind = if (!visible)
        .hidden
    else if (caps.can_pause)
        .pausable
    else if (caps.can_resume)
        .resumable
    else
        .hidden;

    // Revisions are monotonic: an older snapshot (stale read) never re-announces or regresses the rendered state.
    const rev_changed = snap.revision > prev_rev;
    var vm: ViewModel = .{
        .show_spinner = caps.is_working,
        .show_stop = caps.can_stop,
        .corner = corner,
        .mic_visual = mic_vis,
        .esc_stops_task = caps.can_stop,
        .state_changed = rev_changed,
    };

    switch (snap.phase) {
        .idle => {
            vm.bar_tint = .none;
            vm.placeholder = idlePlaceholder(mic);
            vm.a11y_status = if (mic.voice_on) "Listening" else "Ready";
        },
        .starting, .working => {
            vm.bar_tint = .none;
            vm.placeholder = if (snap.summary_len > 0) snap.summarySlice() else "Working…";
            vm.a11y_status = "Working";
        },
        .stopping => {
            vm.bar_tint = .none;
            vm.placeholder = "Stopping…";
            vm.a11y_status = "Stopping";
        },
        .awaiting_confirm => {
            vm.bar_tint = .confirm;
            vm.placeholder = "Confirmation required";
            vm.a11y_status = "Confirmation required";
            if (rev_changed) {
                vm.announcement = if (snap.confirm_text_len > 0) snap.confirmTextSlice() else "Moonwake needs your confirmation.";
            }
        },
        .paused => {
            vm.bar_tint = .paused;
            vm.placeholder = switch (snap.pause_reason) {
                .user => "Paused",
                .conflict => "Paused — conflicting input",
                .takeover, .none => "Paused — you took over",
            };
            vm.a11y_status = vm.placeholder;
            if (rev_changed) {
                vm.announcement = if (snap.pause_reason == .user) "Paused." else if (snap.summary_len > 0) snap.summarySlice() else "Moonwake paused. You took over.";
            }
        },
        .completed => {
            vm.bar_tint = .none;
            vm.flash_success = rev_changed;
            vm.placeholder = idlePlaceholder(mic);
            vm.a11y_status = "Done";
            if (rev_changed) {
                vm.announcement = if (snap.summary_len > 0) snap.summarySlice() else "Done.";
            }
        },
        .unverified => {
            vm.bar_tint = .unverified;
            vm.placeholder = "Unverified — check result";
            vm.a11y_status = "Unverified";
            if (rev_changed) {
                vm.announcement = if (snap.summary_len > 0) snap.summarySlice() else "Unverified: action sent, no visible change confirmed.";
            }
        },
        .failed => {
            vm.bar_tint = .failed;
            vm.placeholder = "Could not finish";
            vm.a11y_status = "Failed";
            if (rev_changed) {
                vm.announcement = if (snap.summary_len > 0) snap.summarySlice() else "Moonwake could not finish the task.";
            }
        },
        .stopped => {
            vm.bar_tint = .none;
            vm.placeholder = if (mic.voice_on) "Listening…" else "Stopped";
            vm.a11y_status = "Stopped";
            if (rev_changed) {
                vm.announcement = "Stopped.";
            }
        },
    }
    return vm;
}

fn idlePlaceholder(mic: MicState) []const u8 {
    if (mic.voice_on and mic.partial_text.len > 0) return mic.partial_text;
    if (!mic.has_mic) return "No microphone — type a command";
    if (mic.voice_on) return "Speak or type to control your Mac";
    return "Control computer";
}

test "mac_hud_model: zero control overlap in idle and busy layouts and click-through drop gap" {
    for ([_]bool{ false, true }) |show_stop| {
        const f = layoutControls(show_stop);
        try std.testing.expect(f.prompt.right() + control_gap <= f.mic.x);
        try std.testing.expect(f.mic.right() <= f.bar_width);
        if (show_stop) {
            try std.testing.expect(!f.stop_hidden);
            try std.testing.expect(f.mic.right() + 4 <= f.stop.x);
            try std.testing.expect(f.stop.right() <= f.bar_width);
        } else {
            try std.testing.expect(f.stop_hidden);
        }
    }
    // Transparent drop gap below the bar never captures clicks; bar capsule does.
    try std.testing.expect(!pointInBar(150, 10, bar_w));
    try std.testing.expect(!pointInBar(150, drop_gap - 0.5, bar_w));
    try std.testing.expect(pointInBar(150, drop_gap + 10, bar_w));
}

test "mac_hud_model: spinner never runs in terminal, paused or confirm states; stop stays available whenever cancellable" {
    var tr: tl.Tracker = .{};
    const mic: MicState = .{ .has_mic = true, .voice_on = true };

    // Working model task: spinner on, stop on, pausable.
    const b = tr.beginTask(0, .model, 1, 10, "Open Notes");
    const s1 = tr.snapshot(true);
    const v1 = project(&s1, mic, true, 0);
    try std.testing.expect(v1.show_spinner);
    try std.testing.expect(v1.show_stop);
    try std.testing.expectEqual(CornerKind.pausable, v1.corner);
    try std.testing.expectEqual(MicVisual.listening, v1.mic_visual);

    // Awaiting confirmation: spinner OFF, stop STILL ON.
    _ = tr.beginConfirm(.action, 7, 1, "Send email?");
    const s2 = tr.snapshot(true);
    const v2 = project(&s2, mic, true, s1.revision);
    try std.testing.expect(!v2.show_spinner);
    try std.testing.expect(v2.show_stop);
    try std.testing.expectEqual(BarTint.confirm, v2.bar_tint);
    try std.testing.expect(v2.announcement.len > 0);

    // Paused: spinner OFF, stop STILL ON, resumable.
    try std.testing.expect(tr.pause(.takeover, "Paused: you took over."));
    const s3 = tr.snapshot(true);
    const v3 = project(&s3, mic, true, s2.revision);
    try std.testing.expect(!v3.show_spinner);
    try std.testing.expect(v3.show_stop);
    try std.testing.expectEqual(CornerKind.resumable, v3.corner);
    try std.testing.expectEqual(BarTint.paused, v3.bar_tint);

    // Terminal unverified: spinner OFF, stop OFF, distinct caution tint & announcement.
    _ = tr.finish(b.task_id, .unverified, 20, "Unverified");
    const s4 = tr.snapshot(true);
    const v4 = project(&s4, mic, true, s3.revision);
    try std.testing.expect(!v4.show_spinner);
    try std.testing.expect(!v4.show_stop);
    try std.testing.expectEqual(CornerKind.hidden, v4.corner);
    try std.testing.expectEqual(BarTint.unverified, v4.bar_tint);
    try std.testing.expect(v4.announcement.len > 0);
    // Re-rendering same revision does not repeat announcement.
    const v4_dup = project(&s4, mic, true, s4.revision);
    try std.testing.expectEqual(@as(usize, 0), v4_dup.announcement.len);
}

/// The longest prefix of `s` that fits `cap` bytes and ends on a UTF-8 character boundary, so a truncated live
/// transcript is always valid UTF-8 for Foundation (an invalid string would clear the placeholder).
pub fn utf8Prefix(s: []const u8, cap: usize) []const u8 {
    if (s.len <= cap) return s;
    var n = cap;
    // Step back over continuation bytes (10xxxxxx) to the lead byte of the cut character, then drop it.
    while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1;
    return s[0..n];
}

test "utf8Prefix never splits a multibyte character" {
    try std.testing.expectEqualStrings("abc", utf8Prefix("abc", 8));
    try std.testing.expectEqualStrings("ab", utf8Prefix("abcd", 2));
    // "é" is 2 bytes, "€" 3 bytes, "😀" 4 bytes.
    try std.testing.expectEqualStrings("a", utf8Prefix("aé", 2));
    try std.testing.expectEqualStrings("aé", utf8Prefix("aé", 3));
    try std.testing.expectEqualStrings("x", utf8Prefix("x€", 3));
    try std.testing.expectEqualStrings("", utf8Prefix("😀", 3));
    var buf: [300]u8 = undefined;
    @memset(buf[0..255], 'a');
    @memcpy(buf[255..259], "😀");
    const p = utf8Prefix(buf[0..259], 256);
    try std.testing.expectEqual(@as(usize, 255), p.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(p));
}

test "hud model: diagnostics are announced regardless of unrelated revisions, transitions only once" {
    var tr: tl.Tracker = .{};
    _ = tr.beginTask(0, .model, 1, 10, "Open Notes");
    const s1 = tr.snapshot(true);
    try std.testing.expect(announceDiagnostic(&s1, 0, "voice: transcription failed"));
    try std.testing.expect(tr.pause(.takeover, "Paused: you took over."));
    const s2 = tr.snapshot(true); // a later revision
    try std.testing.expect(announceDiagnostic(&s2, 0, "voice: transcription failed"));
    try std.testing.expect(!announceDiagnostic(&s2, 0, "Paused: you took over.")); // announced by `project`
    try std.testing.expect(!announceDiagnostic(&s2, 0, ""));
    // Already-rendered revision or working phase: the snapshot announces nothing, so the diagnostic is spoken.
    try std.testing.expect(announceDiagnostic(&s2, s2.revision, "Paused: you took over."));
    try std.testing.expect(announceDiagnostic(&s1, 0, s1.summarySlice()));
}

test "hud model: an older revision never re-announces a transition" {
    var tr: tl.Tracker = .{};
    _ = tr.beginTask(0, .model, 1, 10, "Open Notes");
    try std.testing.expect(tr.pause(.user, "Paused."));
    const s = tr.snapshot(true);
    try std.testing.expect(project(&s, .{}, true, 0).announcement.len > 0);
    try std.testing.expectEqual(@as(usize, 0), project(&s, .{}, true, s.revision).announcement.len);
    try std.testing.expectEqual(@as(usize, 0), project(&s, .{}, true, s.revision + 5).announcement.len);
}

test "hud model: a success flash survives re-renders of the same completed snapshot" {
    var tr: tl.Tracker = .{};
    const b = tr.beginTask(0, .model, 1, 10, "Open Notes");
    const working = tr.snapshot(true);
    _ = tr.finish(b.task_id, .done, 20, "Done");
    const done = tr.snapshot(true);
    const first = project(&done, .{}, true, working.revision);
    try std.testing.expect(first.flash_success);
    // The next 50 ms tick projects the same revision: no flash request, same base tint, flash keeps running.
    const again = project(&done, .{}, true, done.revision);
    try std.testing.expect(!again.flash_success);
    try std.testing.expect(!retint(again, first.bar_tint, true, true));
    // A new task (newer revision) ends the flash, as does a new base tint or the first render.
    _ = tr.beginTask(0, .model, 2, 30, "Next");
    const next = tr.snapshot(true);
    try std.testing.expect(retint(project(&next, .{}, true, done.revision), first.bar_tint, true, true));
    try std.testing.expect(retint(again, .paused, false, true));
    try std.testing.expect(retint(again, again.bar_tint, false, false));
}
