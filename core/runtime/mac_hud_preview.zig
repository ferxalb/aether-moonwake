//! Development-only preview of the floating bar. Compiled into Debug builds only (see `mac_menu.zig`); a release
//! binary contains none of this and never shows simulated data. `MOONWAKE_HUD_PREVIEW=<scene>` opens the bar in a
//! deterministic state built from synthetic snapshots, with working controls: Stop, Pause, Allow, Deny, Edit and
//! Dismiss walk the same lifecycle transitions a real task would, with no runtime, key, network or permissions.
//! `MOONWAKE_HUD_APPEARANCE=dark|light` forces the appearance, `MOONWAKE_HUD_LANG` a language, and
//! `MOONWAKE_HUD_SHARE=1` lets screen capture see the otherwise hidden window.
const std = @import("std");
const moonwake = @import("moonwake");
const tl = moonwake.task_lifecycle;
const objc = @import("mac_objc.zig");
const hud = @import("mac_float_hud.zig");
const model = @import("mac_hud_model.zig");
const strings = @import("mac_hud_strings.zig");
const act = @import("mac_hud_activity.zig");
const script = @import("mac_hud_preview_script.zig");
const shot = @import("mac_hud_shot.zig");

const Id = objc.Id;

const task_text = "Move Report.pdf from Downloads to Projects";
const long_text = "Collect every invoice from the last quarter, rename them with the vendor and date, sort them into one folder per month and send a summary to the finance team";

var snap: tl.Snapshot = .{};
var rev: u64 = 0;
var task: u64 = 0;
var mic_on = false;
var stopping_ticks: u32 = 0;
var last_rev: u64 = 0;
var lang: strings.Lang = .en;
var ack_rev: u64 = 0;
var ticker_target: Id = null;
var wave_phase: u32 = 0;

fn set(phase: tl.TaskPhase, summary: []const u8) void {
    rev += 1;
    const kind: tl.TaskKind = .model;
    var s: tl.Snapshot = .{ .task_id = task, .revision = rev, .gen = 1, .kind = kind, .phase = phase, .caps = tl.deriveCapabilities(phase, kind), .started_ns = 1, .finished_ns = 2 };
    const n = @min(summary.len, s.summary.len);
    @memcpy(s.summary[0..n], summary[0..n]);
    s.summary_len = @intCast(n);
    snap = s;
}

fn confirmText(text: []const u8) void {
    confirmWith(text, .{});
}

fn confirmWith(text: []const u8, meta: moonwake.confirm_meta.Meta) void {
    set(.awaiting_confirm, task_text);
    snap.confirm_meta = meta;
    snap.confirm_id = 1;
    snap.confirm_action_id = 1;
    snap.confirm_kind = .action;
    const n = @min(text.len, snap.confirm_text.len);
    @memcpy(snap.confirm_text[0..n], text[0..n]);
    snap.confirm_text_len = @intCast(n);
}

fn log(kind: act.Kind, text: []const u8) void {
    hud.recordEvent(task, kind, .none, text);
}

fn working(summary: []const u8) void {
    task += 1;
    set(.working, summary);
    log(.action, "Looked for Report.pdf in Downloads");
    log(.action, "Found Report.pdf");
    log(.action, "Dragged Report.pdf to Projects");
}

/// Builds the named scene. Returns false for an unknown name.
fn scene(name: []const u8) bool {
    const eq = std.mem.eql;
    if (eq(u8, name, "idle")) {
        mic_on = false;
    } else if (eq(u8, name, "listening")) {
        mic_on = true;
    } else if (eq(u8, name, "working")) {
        working(task_text);
    } else if (eq(u8, name, "working-open")) {
        working(task_text);
        want_expand = true;
    } else if (eq(u8, name, "paused")) {
        working(task_text);
        set(.paused, task_text);
        snap.pause_reason = .takeover;
    } else if (eq(u8, name, "confirm")) {
        working(task_text);
        confirmText("Move Report.pdf from Downloads to Projects?");
    } else if (eq(u8, name, "confirm-press")) {
        working("Save the document");
        confirmWith("AETHER Moonwake wants to press \"Save\".", moonwake.confirm_meta.Meta.of(.press, "Save", ""));
    } else if (eq(u8, name, "confirm-type")) {
        working("Reply to the thread");
        confirmWith("AETHER Moonwake wants to type.", moonwake.confirm_meta.Meta.of(.type_text, "Message body", "Thanks, see you at ten."));
    } else if (eq(u8, name, "confirm-long")) {
        working(long_text);
        confirmText("Send the summary of 42 invoices to finance@example.com and attach the folder Invoices Q3 with every renamed document?");
    } else if (eq(u8, name, "stopping")) {
        working(task_text);
        set(.stopping, task_text);
    } else if (eq(u8, name, "activity-full")) {
        working(task_text);
        log(.warning, "Projects was slow to respond");
        log(.action, "Retried the drop on Projects");
        want_expand = true;
    } else if (eq(u8, name, "completed")) {
        working(task_text);
        hud.recordEvent(task, .result, .done, "Moved Report.pdf to Projects");
        set(.completed, "Report.pdf moved to Projects");
    } else if (eq(u8, name, "unverified")) {
        working(task_text);
        set(.unverified, "Pressed Move to Projects");
    } else if (eq(u8, name, "failed")) {
        working(task_text);
        log(.failure, "Access to Projects was denied");
        hud.recordEvent(task, .result, .failed, "The task ended without finishing");
        set(.failed, "Access to Projects was denied");
    } else if (eq(u8, name, "stopped")) {
        working(task_text);
        set(.stopped, task_text);
    } else if (eq(u8, name, "long")) {
        working(long_text);
        want_expand = true;
    } else if (eq(u8, name, "notice")) {
        mic_on = false;
        hud.setNotice(strings.tr(lang, .notice_no_mic));
    } else return false;
    return true;
}

fn project() model.ViewModel {
    const mic: model.MicState = .{ .has_mic = scene_has_mic, .voice_on = mic_on, .partial_text = if (mic_on) "Move Report.pdf to Projects" else "" };
    const vm = model.project(&snap, mic, true, last_rev, .{ .lang = lang, .action = hud.currentAction(snap.task_id), .ack_rev = ack_rev });
    if (snap.revision > last_rev) last_rev = snap.revision;
    return vm;
}

var scene_has_mic = true;
var want_expand = false;

fn onTick(_: Id, _: Id, _: Id) callconv(.c) void {
    if (snap.phase == .stopping) {
        stopping_ticks += 1;
        if (stopping_ticks > 14) set(.stopped, task_text);
    }
    if (mic_on) {
        wave_phase +%= 1;
        const levels = [_]u32{ 300, 1800, 3600, 900, 4200, 2400, 600, 3000 };
        hud.setAudioLevel(levels[wave_phase % levels.len]);
    }
    hud.applyViewModel(project());
    maybeCapture();
    script.tick();
}

fn onSubmit(text: []const u8) void {
    working(text);
}

fn onToggleMic() void {
    mic_on = !mic_on;
}

fn onStop() void {
    switch (snap.phase) {
        .working, .starting, .paused, .awaiting_confirm => {
            stopping_ticks = 0;
            set(.stopping, snap.summarySlice());
        },
        .stopping => {},
        else => hud.hide(),
    }
}

fn onPauseResume() void {
    if (snap.caps.can_pause) {
        set(.paused, snap.summarySlice());
        snap.pause_reason = .user;
    } else if (snap.caps.can_resume) {
        set(.working, snap.summarySlice());
    }
}

fn onConfirm(approved: bool, ref: model.ConfirmRef) void {
    // The preview answers only the prompt it is showing, exactly as the runtime does.
    if (ref.confirm_id != snap.confirm_id or snap.phase != .awaiting_confirm) return;
    if (approved) {
        set(.completed, "Report.pdf moved to Projects");
    } else {
        set(.stopped, snap.summarySlice());
    }
}

fn onDismiss(r: u64) void {
    ack_rev = @max(ack_rev, r);
}

fn noop() void {}

/// Opens the preview when `MOONWAKE_HUD_PREVIEW` is set. Returns false when it is not, so the app starts normally.
pub fn start() bool {
    const name_c = std.c.getenv("MOONWAKE_HUD_PREVIEW") orelse return false;
    const name = std.mem.span(name_c);
    if (!hud.init(.{
        .on_submit = onSubmit,
        .on_toggle_mic = onToggleMic,
        .on_open_settings = noop,
        .on_stop = onStop,
        .on_hide = hud.hide,
        .on_pause_resume = onPauseResume,
        .on_confirm = onConfirm,
        .on_dismiss = onDismiss,
    })) return false;
    lang = hud.language();
    if (std.c.getenv("MOONWAKE_HUD_LANG")) |l| {
        lang = strings.langFromTag(std.mem.span(l));
        hud.setLanguage(lang);
    }
    hud.previewWindow(std.c.getenv("MOONWAKE_HUD_APPEARANCE"), std.c.getenv("MOONWAKE_HUD_SHARE") != null);
    if (std.mem.eql(u8, name, "nomic")) {
        scene_has_mic = false;
    } else if (!scene(name)) {
        scene_has_mic = true;
        _ = scene("idle");
    }
    const cls_id = objc.objc_allocateClassPair(objc.cls("NSObject"), "MoonwakePreviewTicker", 0) orelse return false;
    if (objc.class_addMethod(cls_id, objc.sel("onTick:"), onTick, "v@:@") == 0) return false;
    objc.objc_registerClassPair(cls_id);
    ticker_target = objc.get(cls_id, "new");
    hud.applyViewModel(project());
    if (want_expand) hud.expandActivity(true); // after the first render: a new task starts collapsed
    // A capture run must not take focus from whatever the person is typing in.
    if (std.c.getenv("MOONWAKE_HUD_SHOT") != null or std.c.getenv("MOONWAKE_HUD_SCRIPT") != null) hud.reveal() else hud.show(if (mic_on) .voice else .prompt, scene_has_mic);
    _ = script.load();
    _ = objc.scheduleTimer(0.05, ticker_target, "onTick:");
    return true;
}

// ------------------------------------------------------------------------------------------------ capture

var ticks: u32 = 0;

/// With `MOONWAKE_HUD_SHOT=<file>` set, captures once the layout has settled and exits.
pub fn maybeCapture() void {
    const path = std.c.getenv("MOONWAKE_HUD_SHOT") orelse return;
    ticks += 1;
    if (ticks == 12) shot.placeBackdrop();
    if (ticks == 22) shot.exit(if (shot.capture(path)) 0 else 3);
}
