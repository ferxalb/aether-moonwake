//! Pure, platform-independent presentation model of the floating bar. Projects the authoritative
//! `task_lifecycle.Snapshot` (phase, capabilities, task and confirmation identity, monotonic revision) plus the
//! independent microphone state into one deterministic `ViewModel`. No AppKit and no clock, so it is tested
//! identically on Linux and macOS. The bar never keeps a second lifecycle: everything shown derives from here.
const std = @import("std");
const moonwake = @import("moonwake");
const strings = @import("mac_hud_strings.zig");
const tl = moonwake.task_lifecycle;
const cm = moonwake.confirm_meta;

const Str = strings.Str;

pub const MicState = struct {
    has_mic: bool = false,
    voice_on: bool = false,
    partial_text: []const u8 = "",
};

pub const MicVisual = enum(u8) { unavailable, off, listening };

pub const Mode = enum(u8) { idle, listening, working, paused, confirm, stopping, completed, unverified, failed, stopped };

/// Semantic colour of the leading glyph. Never used to tint the whole surface.
pub const Tone = enum(u8) { neutral, accent, success, caution, danger, paused };

/// The text button shown after a terminal outcome.
pub const Action = enum(u8) { none, new, edit };

/// The exact prompt an approval answers. Copied from the snapshot that was rendered; the runtime re-validates it.
pub const ConfirmRef = struct {
    task_id: u64 = 0,
    confirm_id: u64 = 0,
    action_id: u64 = 0,
    kind: tl.ConfirmKind = .none,
};

/// Presentation inputs that are not part of the snapshot.
pub const Ctx = struct {
    lang: strings.Lang = .en,
    /// The newest real action line of the current task, or empty.
    action: []const u8 = "",
    /// A terminal result at or below this revision was already dismissed and renders as idle.
    ack_rev: u64 = 0,
};

pub const ViewModel = struct {
    mode: Mode = .idle,
    tone: Tone = .neutral,
    task_id: u64 = 0,
    revision: u64 = 0,
    title: []const u8 = "",
    detail: []const u8 = "",
    /// Explanatory text shown in the body: the confirmation request, failure or verification guidance.
    body: []const u8 = "",
    /// The instruction the active task was admitted with (the task summary while it runs; empty in a result).
    request: []const u8 = "",
    /// What the pending confirmation asks to do, as the engine described it; `.what == .none` keeps generic wording.
    meta: cm.Meta = .{},
    /// Placeholder of the editable field (idle and listening only).
    placeholder: []const u8 = "",
    a11y_status: []const u8 = "",
    announcement: []const u8 = "",
    show_spinner: bool = false,
    show_stop: bool = false,
    /// False while cancellation completes, so Stop cannot be sent twice.
    stop_enabled: bool = false,
    show_pause: bool = false,
    show_resume: bool = false,
    show_dismiss: bool = false,
    show_disclosure: bool = false,
    action: Action = .none,
    mic_visual: MicVisual = .unavailable,
    esc_stops_task: bool = false,
    /// A terminal success newer than the last rendered revision: play the one-time success transition.
    success_transition: bool = false,
    state_changed: bool = false,
    confirm: ConfirmRef = .{},
};

/// Pure projection from the authoritative snapshot and independent microphone state. `prev_rev` is the last
/// revision rendered, so announcements and transitions fire once; an older snapshot never regresses them.
pub fn project(snap: *const tl.Snapshot, mic: MicState, visible: bool, prev_rev: u64, ctx: Ctx) ViewModel {
    _ = visible;
    const l = ctx.lang;
    const caps = snap.caps;
    const rev_changed = snap.revision > prev_rev;
    var vm: ViewModel = .{
        .task_id = snap.task_id,
        .revision = snap.revision,
        .mic_visual = if (!mic.has_mic) .unavailable else if (mic.voice_on) .listening else .off,
        .show_stop = caps.can_stop,
        .stop_enabled = caps.can_stop and snap.phase != .stopping,
        .esc_stops_task = caps.can_stop,
        .state_changed = rev_changed,
    };
    const dismissed = caps.is_terminal and snap.revision <= ctx.ack_rev;
    switch (if (dismissed) tl.TaskPhase.idle else snap.phase) {
        .idle => {
            vm.mode = if (mic.voice_on) .listening else .idle;
            vm.tone = if (mic.voice_on) .accent else .neutral;
            vm.placeholder = if (mic.voice_on) (if (mic.partial_text.len > 0) mic.partial_text else strings.tr(l, .listening)) else strings.tr(l, .prompt);
            vm.title = vm.placeholder;
            vm.a11y_status = if (mic.voice_on) strings.tr(l, .listening) else strings.tr(l, .ready);
        },
        .starting, .working => {
            vm.mode = .working;
            vm.tone = .accent;
            vm.show_spinner = true;
            vm.show_pause = caps.can_pause;
            vm.request = snap.summarySlice();
            vm.show_disclosure = true;
            vm.title = if (ctx.action.len > 0) ctx.action else strings.tr(l, if (snap.phase == .starting) .starting else .working);
            const req = snap.summarySlice();
            vm.detail = if (std.mem.eql(u8, req, vm.title)) "" else req;
            vm.a11y_status = strings.tr(l, .working);
        },
        .stopping => {
            vm.mode = .stopping;
            vm.request = snap.summarySlice();
            vm.title = strings.tr(l, .stopping);
            vm.detail = strings.tr(l, .stopping_sub);
            vm.show_disclosure = true;
            vm.a11y_status = vm.title;
        },
        .awaiting_confirm => {
            vm.mode = .confirm;
            vm.tone = .caution;
            vm.show_pause = false;
            vm.show_disclosure = true;
            vm.title = strings.tr(l, if (snap.confirm_kind == .safety) .safety_title else .confirm_title);
            vm.detail = strings.tr(l, .confirm_sub);
            vm.body = if (snap.confirm_text_len > 0) snap.confirmTextSlice() else strings.tr(l, .confirm_fallback);
            vm.request = snap.summarySlice();
            if (snap.confirm_kind == .action) vm.meta = snap.confirm_meta;
            vm.confirm = .{ .task_id = snap.task_id, .confirm_id = snap.confirm_id, .action_id = snap.confirm_action_id, .kind = snap.confirm_kind };
            vm.a11y_status = vm.title;
            if (rev_changed) vm.announcement = vm.body;
        },
        .paused => {
            vm.mode = .paused;
            vm.request = snap.summarySlice();
            vm.tone = .paused;
            vm.show_resume = caps.can_resume;
            vm.show_disclosure = true;
            vm.title = strings.tr(l, .paused);
            vm.detail = strings.tr(l, switch (snap.pause_reason) {
                .user => .paused_user,
                .conflict => .paused_conflict,
                .takeover, .none => .paused_takeover,
            });
            vm.a11y_status = vm.title;
            if (rev_changed) vm.announcement = if (snap.pause_reason == .user) strings.tr(l, .ann_paused) else vm.detail;
        },
        .completed => {
            vm.mode = .completed;
            vm.tone = .success;
            vm.title = if (snap.summary_len > 0) snap.summarySlice() else strings.tr(l, .done);
            vm.detail = strings.tr(l, .done_sub);
            vm.success_transition = rev_changed;
            terminal(&vm, .new, strings.tr(l, .done));
            if (rev_changed) vm.announcement = if (snap.summary_len > 0) snap.summarySlice() else strings.tr(l, .ann_done);
        },
        .unverified => {
            vm.mode = .unverified;
            vm.tone = .caution;
            vm.title = strings.tr(l, .unverified);
            vm.detail = snap.summarySlice();
            vm.body = strings.tr(l, .unverified_body);
            terminal(&vm, .edit, vm.title);
            if (rev_changed) vm.announcement = if (snap.summary_len > 0) snap.summarySlice() else strings.tr(l, .ann_unverified);
        },
        .failed => {
            vm.mode = .failed;
            vm.tone = .danger;
            vm.title = strings.tr(l, .failed);
            vm.detail = snap.summarySlice();
            vm.body = strings.tr(l, .failed_body);
            terminal(&vm, .edit, vm.title);
            if (rev_changed) vm.announcement = if (snap.summary_len > 0) snap.summarySlice() else strings.tr(l, .ann_failed);
        },
        .stopped => {
            vm.mode = .stopped;
            vm.title = strings.tr(l, .stopped);
            vm.detail = strings.tr(l, .stopped_sub);
            terminal(&vm, .new, vm.title);
            if (rev_changed) vm.announcement = strings.tr(l, .ann_stopped);
        },
    }
    return vm;
}

fn terminal(vm: *ViewModel, action: Action, status: []const u8) void {
    vm.action = action;
    vm.show_dismiss = true;
    vm.show_disclosure = true;
    vm.a11y_status = status;
}

/// Whether a warning or error event's text should be announced on its own. The only text left to `project` is the
/// announcement it will actually emit for this snapshot against `prev_rev`.
pub fn announceDiagnostic(snap: *const tl.Snapshot, prev_rev: u64, text: []const u8) bool {
    if (text.len == 0) return false;
    const vm = project(snap, .{}, true, prev_rev, .{});
    return !(vm.announcement.len > 0 and std.mem.eql(u8, text, vm.announcement));
}

/// The longest prefix of `s` that fits `cap` bytes and ends on a UTF-8 character boundary, so a truncated live
/// transcript is always valid UTF-8 for Foundation (an invalid string would clear the field).
pub fn utf8Prefix(s: []const u8, cap: usize) []const u8 {
    if (s.len <= cap) return s;
    var n = cap;
    while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1;
    return s[0..n];
}

test "model: idle and listening follow the microphone, never the lifecycle" {
    var tr: tl.Tracker = .{};
    const s = tr.snapshot(true);
    const idle = project(&s, .{ .has_mic = true }, true, 0, .{});
    try std.testing.expectEqual(Mode.idle, idle.mode);
    try std.testing.expectEqualStrings("What should Moonwake do?", idle.placeholder);
    const heard = project(&s, .{ .has_mic = true, .voice_on = true, .partial_text = "open Notes" }, true, 0, .{});
    try std.testing.expectEqual(Mode.listening, heard.mode);
    try std.testing.expectEqualStrings("open Notes", heard.placeholder);
    try std.testing.expectEqual(MicVisual.listening, heard.mic_visual);
    const quiet = project(&s, .{ .has_mic = true, .voice_on = true }, true, 0, .{ .lang = .es });
    try std.testing.expectEqualStrings("Escuchando…", quiet.placeholder);
    try std.testing.expectEqual(MicVisual.unavailable, project(&s, .{}, true, 0, .{}).mic_visual);
}

test "model: working shows the real action, the request and pause plus stop" {
    var tr: tl.Tracker = .{};
    _ = tr.beginTask(0, .model, 1, 10, "Open Notes");
    const s = tr.snapshot(true);
    const vm = project(&s, .{}, true, 0, .{ .action = "Pressed New Note" });
    try std.testing.expectEqual(Mode.working, vm.mode);
    try std.testing.expectEqualStrings("Pressed New Note", vm.title);
    try std.testing.expectEqualStrings("Open Notes", vm.detail);
    try std.testing.expect(vm.show_spinner and vm.show_stop and vm.stop_enabled and vm.show_pause and !vm.show_resume);
    const plain = project(&s, .{}, true, 0, .{});
    try std.testing.expectEqualStrings("Working…", plain.title);
    try std.testing.expectEqualStrings("Open Notes", plain.detail);
}

test "model: confirmation carries exact identity, no spinner, stop stays, announced once" {
    var tr: tl.Tracker = .{};
    _ = tr.beginTask(0, .model, 1, 10, "Send the report");
    const s1 = tr.snapshot(true);
    _ = tr.beginConfirm(.action, 7, 1, "Send email to the team?");
    const s2 = tr.snapshot(true);
    const vm = project(&s2, .{}, true, s1.revision, .{});
    try std.testing.expectEqual(Mode.confirm, vm.mode);
    try std.testing.expectEqualStrings("Send email to the team?", vm.body);
    try std.testing.expectEqual(@as(u64, 7), vm.confirm.action_id);
    try std.testing.expectEqual(s2.confirm_id, vm.confirm.confirm_id);
    try std.testing.expectEqual(s2.task_id, vm.confirm.task_id);
    try std.testing.expectEqual(tl.ConfirmKind.action, vm.confirm.kind);
    try std.testing.expect(!vm.show_spinner and vm.show_stop and !vm.show_pause);
    try std.testing.expectEqualStrings("Send email to the team?", vm.announcement);
    try std.testing.expectEqual(@as(usize, 0), project(&s2, .{}, true, s2.revision, .{}).announcement.len);
    // A safety check is labelled as one.
    var tr2: tl.Tracker = .{};
    _ = tr2.beginTask(0, .model, 1, 10, "x");
    _ = tr2.beginConfirm(.safety, 0, 1, "");
    const s3 = tr2.snapshot(true);
    const safety = project(&s3, .{}, true, 0, .{});
    try std.testing.expectEqualStrings("Safety check", safety.title);
    try std.testing.expectEqualStrings("Moonwake needs your confirmation.", safety.body);
}

test "model: paused, stopping and terminal outcomes have distinct meaning and actions" {
    var tr: tl.Tracker = .{};
    const b = tr.beginTask(0, .model, 1, 10, "Open Notes");
    try std.testing.expect(tr.pause(.takeover, "Paused: you took over."));
    const sp = tr.snapshot(true);
    const paused = project(&sp, .{}, true, 0, .{});
    try std.testing.expectEqual(Mode.paused, paused.mode);
    try std.testing.expect(paused.show_resume and paused.show_stop and !paused.show_spinner and !paused.show_pause);
    try std.testing.expectEqual(Tone.paused, paused.tone);

    _ = tr.finish(b.task_id, .unverified, 20, "Pressed Save");
    const su = tr.snapshot(true);
    const unv = project(&su, .{}, true, sp.revision, .{});
    try std.testing.expectEqual(Mode.unverified, unv.mode);
    try std.testing.expectEqual(Tone.caution, unv.tone);
    try std.testing.expectEqual(Action.edit, unv.action);
    try std.testing.expect(unv.body.len > 0 and !unv.success_transition and !unv.show_stop and unv.show_dismiss);

    const b2 = tr.beginTask(0, .model, 2, 30, "Next");
    _ = tr.finish(b2.task_id, .done, 40, "Created the note");
    const sd = tr.snapshot(true);
    const done = project(&sd, .{}, true, su.revision, .{});
    try std.testing.expectEqual(Mode.completed, done.mode);
    try std.testing.expectEqualStrings("Created the note", done.title);
    try std.testing.expect(done.success_transition and done.tone == .success and done.action == .new);
    // The same revision rendered again does not replay the transition.
    try std.testing.expect(!project(&sd, .{}, true, sd.revision, .{}).success_transition);

    const b3 = tr.beginTask(0, .model, 3, 50, "Third");
    _ = tr.finish(b3.task_id, .failed, 60, "Access denied");
    const sf = tr.snapshot(true);
    const failed = project(&sf, .{}, true, sd.revision, .{});
    try std.testing.expectEqual(Mode.failed, failed.mode);
    try std.testing.expectEqualStrings("Access denied", failed.detail);
    try std.testing.expectEqual(Action.edit, failed.action);

    const b4 = tr.beginTask(0, .model, 4, 70, "Fourth");
    _ = tr.finish(b4.task_id, .stopped, 80, "Stopped.");
    const ss = tr.snapshot(true);
    const stopped = project(&ss, .{}, true, sf.revision, .{});
    try std.testing.expectEqual(Mode.stopped, stopped.mode);
    try std.testing.expectEqualStrings("Stopped.", stopped.announcement);
}

test "model: a dismissed result renders as idle and a newer one does not" {
    var tr: tl.Tracker = .{};
    const b = tr.beginTask(0, .model, 1, 10, "Open Notes");
    _ = tr.finish(b.task_id, .done, 20, "Done.");
    const s = tr.snapshot(true);
    try std.testing.expectEqual(Mode.completed, project(&s, .{ .has_mic = true }, true, 0, .{}).mode);
    try std.testing.expectEqual(Mode.idle, project(&s, .{ .has_mic = true }, true, 0, .{ .ack_rev = s.revision }).mode);
    try std.testing.expectEqual(Mode.completed, project(&s, .{ .has_mic = true }, true, 0, .{ .ack_rev = s.revision - 1 }).mode);
}

test "model: an older revision never re-announces a transition" {
    var tr: tl.Tracker = .{};
    _ = tr.beginTask(0, .model, 1, 10, "Open Notes");
    try std.testing.expect(tr.pause(.user, "Paused."));
    const s = tr.snapshot(true);
    try std.testing.expect(project(&s, .{}, true, 0, .{}).announcement.len > 0);
    try std.testing.expectEqual(@as(usize, 0), project(&s, .{}, true, s.revision, .{}).announcement.len);
    try std.testing.expectEqual(@as(usize, 0), project(&s, .{}, true, s.revision + 5, .{}).announcement.len);
}

test "model: diagnostics are announced unless the snapshot already speaks them" {
    var tr: tl.Tracker = .{};
    _ = tr.beginTask(0, .model, 1, 10, "Open Notes");
    const s1 = tr.snapshot(true);
    try std.testing.expect(announceDiagnostic(&s1, 0, "voice: transcription failed"));
    try std.testing.expect(tr.pause(.takeover, "Paused: you took over."));
    const s2 = tr.snapshot(true);
    try std.testing.expect(!announceDiagnostic(&s2, 0, "You took over"));
    try std.testing.expect(!announceDiagnostic(&s2, 0, ""));
    try std.testing.expect(announceDiagnostic(&s2, s2.revision, "Paused: you took over."));
}

test "model: utf8Prefix never splits a multibyte character" {
    try std.testing.expectEqualStrings("abc", utf8Prefix("abc", 8));
    try std.testing.expectEqualStrings("a", utf8Prefix("aé", 2));
    try std.testing.expectEqualStrings("aé", utf8Prefix("aé", 3));
    try std.testing.expectEqualStrings("", utf8Prefix("😀", 3));
    var buf: [300]u8 = undefined;
    @memset(buf[0..255], 'a');
    @memcpy(buf[255..259], "😀");
    try std.testing.expect(std.unicode.utf8ValidateSlice(utf8Prefix(buf[0..259], 256)));
}

test "model: every mode has text in all six languages" {
    var tr: tl.Tracker = .{};
    const b = tr.beginTask(0, .model, 1, 10, "x");
    _ = tr.beginConfirm(.action, 3, 1, "");
    const sc = tr.snapshot(true);
    _ = tr.finish(b.task_id, .failed, 20, "");
    const sf = tr.snapshot(true);
    for (std.enums.values(strings.Lang)) |lang| {
        for ([_]*const tl.Snapshot{ &sc, &sf }) |s| {
            const vm = project(s, .{}, true, 0, .{ .lang = lang });
            try std.testing.expect(vm.title.len > 0 and vm.a11y_status.len > 0);
        }
    }
}

/// The localized name of what a confirmed action does, or null when the engine did not describe it.
pub fn actionName(what: cm.What) ?Str {
    return switch (what) {
        .none => null,
        .click => .act_click,
        .double_click => .act_double_click,
        .type_text => .act_type,
        .key => .act_key,
        .scroll => .act_scroll,
        .drag => .act_drag,
        .press => .act_press,
        .set_text => .act_set_text,
    };
}

test "model: a confirmation names its action only from the engine's description" {
    var tr: tl.Tracker = .{};
    _ = tr.beginTask(0, .model, 1, 10, "Press Save");
    _ = tr.beginConfirm(.action, 5, 1, "AETHER Moonwake wants to press \"Save\".");
    const plain = tr.snapshot(true);
    try std.testing.expectEqual(cm.What.none, project(&plain, .{}, true, 0, .{}).meta.what);
    tr.confirm_meta = cm.Meta.of(.press, "Save", "");
    const s = tr.snapshot(true);
    const vm = project(&s, .{}, true, 0, .{});
    try std.testing.expectEqual(cm.What.press, vm.meta.what);
    try std.testing.expectEqualStrings("Save", vm.meta.labelSlice());
    try std.testing.expectEqualStrings("Press Save", vm.request);
    try std.testing.expect(actionName(vm.meta.what) != null and actionName(.none) == null);
}

test "model: a safety check never carries an action description" {
    var tr: tl.Tracker = .{};
    _ = tr.beginTask(0, .model, 1, 10, "x");
    _ = tr.beginConfirm(.safety, 0, 1, "");
    tr.confirm_meta = cm.Meta.of(.press, "Save", "");
    const s = tr.snapshot(true);
    try std.testing.expectEqual(cm.What.none, project(&s, .{}, true, 0, .{}).meta.what);
}
