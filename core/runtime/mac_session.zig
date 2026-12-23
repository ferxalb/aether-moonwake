//! Live macOS floating session controller: bridges Runtime, native Voice, HUD and Quick Settings.
//! Renders exclusively from the runtime's authoritative `Snapshot` + independent microphone state.
const std = @import("std");
const moonwake = @import("moonwake");
const rtm = @import("runtime.zig");
const mac = @import("platform.zig");
const mac_mic = @import("mac_mic.zig");
const sync = @import("sync.zig");
const objc = @import("mac_objc.zig");
const prefs = @import("model_preferences.zig");
const hud = @import("mac_float_hud.zig");
const cursor = @import("mac_cursor_overlay.zig");
const model = @import("mac_hud_model.zig");
const strings = @import("mac_hud_strings.zig");
const a11y = @import("mac_a11y.zig");
const events = @import("mac_session_events.zig");
const app = @import("mac_app.zig");
const key = @import("mac_openai_key.zig");
const settings_win = @import("mac_settings_window.zig");
const Voice = @import("voice.zig").Voice;

const Id = objc.Id;

pub const OnUiSync = *const fn () void;

const Session = struct {
    initialized: bool = false,
    rt: ?*rtm.Runtime = null,
    voice: ?*Voice = null,
    voice_on: bool = false,
    has_mic: bool = false,
    timer_target: Id = null,
    timer: Id = null,
    on_ui_sync: ?OnUiSync = null,
    /// Settings changed while a task or an accepted submission was running: recreate the runtime (with the saved
    /// model and reasoning options) as soon as it is idle, never by interrupting that work.
    settings_dirty: bool = false,
    last_rev: u64 = 0,
    /// A terminal result at or below this revision was dismissed and renders as idle.
    ack_rev: u64 = 0,
    /// The confirmation already brought on screen, so hiding the bar does not reopen it in a loop.
    revealed_confirm: u64 = 0,
    /// The confirmation being timed and when it first appeared: an unanswered prompt is denied, never left open.
    timed_confirm: u64 = 0,
    confirm_since_ns: u64 = 0,
    /// Last accepted submission: the ticker keeps running while it is still queued (not yet a task).
    pending_id: u64 = 0,
    /// Typed prompts only: the microphone is never opened, not at launch, by Option-Space or by the menu.
    typed_only: bool = false,
};

var sess: Session = .{};

/// Typed mode: the bar opens as a text prompt and the microphone stays closed (an explicit dictation request is refused).
pub fn setTypedOnly(on: bool) void {
    sess.typed_only = on;
}

pub fn init(on_ui_sync: ?OnUiSync) bool {
    sess.on_ui_sync = on_ui_sync;
    if (sess.initialized) return true;
    const ok = hud.init(.{
        .on_submit = onSubmit,
        .on_toggle_mic = onToggleMic,
        .on_open_settings = onOpenSettings,
        .on_stop = onStop,
        .on_hide = hideOnly,
        .on_pause_resume = onPauseResume,
        .on_confirm = onConfirm,
        .on_dismiss = onDismiss,
    });
    if (!ok) return false;

    const cls_id = objc.objc_allocateClassPair(objc.cls("NSObject"), "MoonwakeSessionTicker", 0) orelse return false;
    if (objc.class_addMethod(cls_id, objc.sel("onTick:"), onTick, "v@:@") == 0) {
        objc.objc_disposeClassPair(cls_id);
        return false;
    }
    objc.objc_registerClassPair(cls_id);
    sess.timer_target = objc.get(cls_id, "new") orelse return false;
    sess.initialized = true;
    return true;
}

pub fn toggleFloating() void {
    if (hud.isVisible()) {
        hideOnly();
    } else {
        startFloating(null);
    }
}

pub fn startFloating(forced_mode: ?hud.Mode) void {
    if (!sess.initialized) return;
    if (!ensureRuntime()) {
        hud.show(.prompt, false);
        hud.setNotice(strings.tr(hud.language(), .notice_runtime));
        return;
    }
    // Typed input is the default: the microphone opens only for an explicit request (the dictation button or menu
    // item) and only where dictation is allowed. Typed mode never even probes the device.
    const may_dictate = app.dictationAllowed(sess.typed_only);
    sess.has_mic = may_dictate and mac_mic.hasInputDevice();
    const want_voice = may_dictate and (if (forced_mode) |m| m == .voice else false);
    if (want_voice and sess.has_mic and startVoice()) {
        hud.show(.voice, true);
    } else {
        stopVoice();
        const mic_usable = sess.has_mic and !want_voice;
        hud.show(.prompt, mic_usable);
    }
    hud.refreshBadge();
    syncFromRuntime();
    startTimer();
    notifyUiSync();
}

pub fn openSettings() void {
    settings_win.show(null);
}

/// Hide is visibility-only: the running task keeps running (it is never cancelled here). The microphone stops so
/// nothing listens invisibly. Emergency Stop stays available while hidden: Escape (the takeover tap's emergency
/// kill-switch) and the hotkey, which reopens the bar with its Stop control. The ticker keeps the snapshot and the
/// Stop menu state current until the task ends.
pub fn hideOnly() void {
    // The result was seen: it reopens as idle. A pending confirmation is left to its own timeout, never answered by hiding.
    if (sess.rt) |rt| {
        const s = rt.snapshot();
        if (s.caps.is_terminal and s.revision > sess.ack_rev) sess.ack_rev = s.revision;
    }
    stopVoice();
    hud.hide();
    if (!tracking()) stopTimer();
    notifyUiSync();
}

/// Stops the task and the voice, then hides (quit and teardown paths).
pub fn stopAndHide() void {
    stopVoice();
    if (sess.rt) |rt| _ = rt.stopWithResult();
    stopTimer();
    hud.hide();
    notifyUiSync();
}

pub fn shutdown() void {
    stopAndHide();
    destroyRuntime();
}

pub fn isActive() bool {
    return hud.isVisible();
}

pub fn isVoiceActive() bool {
    return sess.voice_on;
}

/// The runtime, for read-only status in the menu.
pub fn runtime() ?*rtm.Runtime {
    return sess.rt;
}

/// Menu: pause or resume the running task.
pub fn pauseResume() void {
    onPauseResume();
}

/// Menu: stop the running task (never hides the bar).
pub fn stopTask() void {
    const rt = sess.rt orelse return;
    if (rt.snapshot().caps.can_stop) _ = rt.stopWithResult();
    syncFromRuntime();
}

/// Menu: start or stop dictation. Always an explicit user action; refused unless dictation is allowed.
pub fn toggleDictation() void {
    if (sess.voice_on) return onToggleMic();
    if (!app.dictationAllowed(sess.typed_only)) return events.notify(strings.tr(hud.language(), .notice_dictation_off), 4);
    startFloating(.voice);
}

/// Welcome window: run the read-only local `help` command in the bar.
pub fn runDemo() void {
    startFloating(.prompt);
    onSubmit("help");
}

// ------------------------------------------------------------------------------------------------ runtime & voice

fn ensureRuntime() bool {
    if (sess.rt != null) return true;
    const gpa = std.heap.c_allocator;
    const choice = prefs.load().normalized();
    var key_buf: [256]u8 = undefined;
    defer std.crypto.secureZero(u8, &key_buf);
    // Local mode never loads a key: nothing can leave the Mac, whatever the environment or Keychain holds.
    const local = app.localOnly();
    const api_key = if (local) null else key.load(&key_buf);
    const rt = rtm.Runtime.create(gpa, .{
        .model = prefs.models[choice.model],
        .reasoning_effort = choice.effortOption(),
        .api_key = api_key,
        .local_only = local,
        .transcribe_model = prefs.voice_model,
        .confirm = .ui, // confirmations are answered inside the bar
        .approval = if (app.get().approval == .ask) .ask else .auto,
        .takeover = true,
        .background_first = true,
    }) catch return false;
    sess.rt = rt;
    cursor.attach(&rt.cap.cursor);
    sess.last_rev = 0;
    return true;
}

fn destroyRuntime() void {
    // Destroy Voice BEFORE Runtime so Voice never retains a dangling Runtime pointer across recreations.
    if (sess.voice) |v| {
        v.destroy();
        sess.voice = null;
    }
    sess.voice_on = false;
    events.clearPartial();
    if (sess.rt) |rt| {
        cursor.detach();
        rt.destroy();
        sess.rt = null;
    }
    sess.last_rev = 0;
    sess.pending_id = 0; // the identity belonged to the destroyed runtime
}

fn startVoice() bool {
    const rt = sess.rt orelse return false;
    if (sess.voice_on) return true;
    const v = sess.voice orelse blk: {
        const created = Voice.create(rt, .{}) catch return false;
        sess.voice = created;
        break :blk created;
    };
    v.start() catch {
        v.destroy();
        sess.voice = null;
        sess.has_mic = false;
        return false;
    };
    sess.voice_on = true;
    return true;
}

fn stopVoice() void {
    if (sess.voice) |v| {
        if (sess.voice_on) v.stop();
        sess.voice_on = false;
    }
    events.clearPartial();
}

fn startTimer() void {
    if (sess.timer != null) return;
    sess.timer = objc.scheduleTimer(0.05, sess.timer_target, "onTick:");
}

fn stopTimer() void {
    if (sess.timer) |t| {
        objc.invoke(t, "invalidate");
        sess.timer = null;
    }
}

/// A task is active or any accepted submission (including voice transcripts) is still queued for the decision thread.
fn tracking() bool {
    const rt = sess.rt orelse return false;
    return rt.busy() or rt.admissionPending(sess.pending_id) or rt.anyAdmissionPending();
}

fn notifyUiSync() void {
    if (sess.on_ui_sync) |cb| cb();
}

fn syncFromRuntime() void {
    const rt = sess.rt orelse return;
    const snap = rt.snapshot();
    const mic: model.MicState = .{
        .has_mic = sess.has_mic,
        .voice_on = sess.voice_on,
        .partial_text = events.partial(),
    };
    const ctx: model.Ctx = .{ .lang = hud.language(), .action = hud.currentAction(snap.task_id), .ack_rev = sess.ack_rev };
    const vm = model.project(&snap, mic, hud.isVisible(), sess.last_rev, ctx);
    if (snap.revision > sess.last_rev) sess.last_rev = snap.revision;
    hud.applyViewModel(vm);
    if (vm.announcement.len > 0) a11y.announce(vm.announcement);
    denyStaleConfirm(rt, &vm);
    // A confirmation is needed whether or not the bar is open: show it without taking focus.
    if (vm.mode == .confirm and !hud.isVisible() and vm.confirm.confirm_id != sess.revealed_confirm) {
        sess.revealed_confirm = vm.confirm.confirm_id;
        hud.reveal();
    }
}

// ------------------------------------------------------------------------------------------------ callbacks

/// Replaces the idle runtime so later submissions use the saved settings.
fn recreateRuntime() void {
    sess.settings_dirty = false;
    const was_visible = hud.isVisible();
    const prev_mode = hud.currentMode();
    destroyRuntime();
    if (was_visible) startFloating(prev_mode) else stopTimer();
}

/// A setting that a new runtime reads changed (mode, key, model, effort). A running task is never interrupted: the
/// idle runtime is replaced now, a busy one as soon as the ticker sees it idle.
pub fn settingsChanged() void {
    hud.refreshBadge();
    if (sess.rt != null) {
        if (!tracking()) recreateRuntime() else sess.settings_dirty = true;
    }
    notifyUiSync();
}

fn onSubmit(text: []const u8) void {
    if (!ensureRuntime()) return;
    const rt = sess.rt orelse return;
    events.clearPartial();
    const r = rt.submitWithResult(text, .auto);
    if (r.status == .accepted) {
        sess.pending_id = r.task_id;
        startTimer(); // observe the admission even if the bar is hidden before it is handled
    } else {
        events.notify(strings.tr(hud.language(), .notice_submit), 3);
    }
    syncFromRuntime();
}

fn onToggleMic() void {
    // Stopping dictation is always allowed; starting it needs the setting and an explicit click.
    if (!sess.voice_on and !app.dictationAllowed(sess.typed_only)) {
        events.notify(strings.tr(hud.language(), .notice_dictation_off), 4);
        return;
    }
    if (sess.voice_on) {
        stopVoice();
        hud.setMode(.prompt, sess.has_mic);
    } else {
        sess.has_mic = mac_mic.hasInputDevice();
        if (sess.has_mic and startVoice()) {
            hud.setMode(.voice, true);
        } else {
            hud.setMode(.prompt, false);
            events.notify(strings.tr(hud.language(), .notice_no_mic), 4);
        }
    }
    syncFromRuntime();
    notifyUiSync();
}

fn onOpenSettings() void {
    settings_win.show(null);
}

fn onStop() void {
    if (sess.rt) |rt| {
        if (rt.snapshot().caps.can_stop) {
            _ = rt.stopWithResult();
            syncFromRuntime();
            return;
        }
    }
    hideOnly();
}

/// Denies a confirmation nobody answered within the runtime's confirmation timeout (every prompt has a bound).
fn denyStaleConfirm(rt: *rtm.Runtime, vm: *const model.ViewModel) void {
    if (vm.mode != .confirm) {
        sess.timed_confirm = 0;
        return;
    }
    if (vm.confirm.confirm_id != sess.timed_confirm) {
        sess.timed_confirm = vm.confirm.confirm_id;
        sess.confirm_since_ns = sync.now();
        return;
    }
    const limit: u64 = @intFromFloat(std.math.clamp(rt.opts.confirm_timeout_s, 1.0, 3600.0) * @as(f64, std.time.ns_per_s));
    if (sync.now() -| sess.confirm_since_ns < limit) return;
    sess.confirm_since_ns = sync.now(); // retry after another interval if the answer was not accepted
    onConfirm(false, vm.confirm);
}

/// The user answered the confirmation the bar showed. The runtime validates task, confirmation and action ids and
/// drops a stale or duplicate answer without effect.
fn onConfirm(approved: bool, ref: model.ConfirmRef) void {
    const rt = sess.rt orelse return;
    const r = switch (ref.kind) {
        .action => rt.confirmWithResult(ref.task_id, ref.confirm_id, ref.action_id, approved),
        .safety => rt.safetyAnswerWithResult(ref.task_id, ref.confirm_id, approved),
        .none => return,
    };
    if (r.status == .rejected_queue_full) hud.allowAnswerAgain();
    syncFromRuntime();
}

fn onDismiss(rev: u64) void {
    sess.ack_rev = @max(sess.ack_rev, rev);
    syncFromRuntime();
}

fn onPauseResume() void {
    const rt = sess.rt orelse return;
    const caps = rt.snapshot().caps;
    if (caps.can_pause) {
        _ = rt.pauseWithResult();
    } else if (caps.can_resume) {
        _ = rt.resumeWithResult();
    }
    syncFromRuntime();
}

fn onTick(_: Id, _: Id, _: Id) callconv(.c) void {
    const rt = sess.rt orelse return;
    if (sess.voice) |v| {
        if (sess.voice_on) hud.setAudioLevel(v.mic.level.load(.acquire));
    } else {
        hud.setAudioLevel(0);
    }

    var ev: rtm.Event = undefined;
    var drained: usize = 0;
    while (drained < 16 and rt.nextEvent(0, &ev)) : (drained += 1) {
        events.handle(rt, &ev, sess.last_rev);
    }
    // Always sync controls, spinner, tint and capabilities from the authoritative runtime snapshot.
    syncFromRuntime();
    if (sess.settings_dirty and !tracking()) {
        recreateRuntime();
        notifyUiSync();
        return; // the runtime this tick started with is gone
    }
    // Hidden and idle (no task and no queued admission): nothing left to track.
    if (!hud.isVisible() and !tracking()) {
        stopTimer();
        return;
    }

    events.expire();
}
