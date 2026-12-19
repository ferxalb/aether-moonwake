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
const model = @import("mac_hud_model.zig");
const a11y = @import("mac_a11y.zig");
const settings = @import("mac_settings_panel.zig");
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
    bubble_hide_ns: u64 = 0,
    on_ui_sync: ?OnUiSync = null,
    pending_launch: bool = false,
    /// Settings changed while a task or an accepted submission was running: recreate the runtime (with the saved
    /// model and reasoning options) as soon as it is idle, never by interrupting that work.
    settings_dirty: bool = false,
    last_rev: u64 = 0,
    /// Last accepted submission: the ticker keeps running while it is still queued (not yet a task).
    pending_id: u64 = 0,
    partial_buf: [256]u8 = @splat(0),
    partial_len: u16 = 0,
};

var sess: Session = .{};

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
    });
    if (!ok) return false;

    const cls_id = objc.objc_allocateClassPair(objc.cls("NSObject"), "MoonwakeSessionTicker", 0) orelse return false;
    if (objc.class_addMethod(cls_id, objc.sel("onTick:"), onTick, "v@:@") == 0) return false;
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
    if (!settings.hasKeyConfigured()) {
        stopVoice();
        hud.hide();
        if (!tracking()) stopTimer();
        sess.pending_launch = true;
        settings.show(onSettingsChanged);
        return;
    }
    if (!ensureRuntime()) {
        hud.show(.prompt, false);
        hud.applyViewModel(.{ .bar_tint = .failed, .placeholder = "Cannot start runtime", .a11y_status = "Failed", .mic_visual = .unavailable });
        return;
    }
    sess.has_mic = mac_mic.hasInputDevice();
    const want_voice = if (forced_mode) |m| m == .voice else true;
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
    settings.show(onSettingsChanged);
}

pub fn applyChoice(choice: prefs.Choice) void {
    _ = prefs.save(choice.normalized());
    onSettingsChanged();
}

/// Hide is visibility-only: the running task keeps running (it is never cancelled here). The microphone stops so
/// nothing listens invisibly. Emergency Stop stays available while hidden: Escape (the takeover tap's emergency
/// kill-switch) and the hotkey, which reopens the bar with its Stop control. The ticker keeps the snapshot and the
/// Stop menu state current until the task ends.
pub fn hideOnly() void {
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

// ------------------------------------------------------------------------------------------------ runtime & voice

fn ensureRuntime() bool {
    if (sess.rt != null) return true;
    const gpa = std.heap.c_allocator;
    const choice = prefs.load().normalized();
    var key_buf: [256]u8 = undefined;
    defer std.crypto.secureZero(u8, &key_buf);
    const key = loadKey(&key_buf);
    const rt = rtm.Runtime.create(gpa, .{
        .model = prefs.models[choice.model],
        .reasoning_effort = choice.effortOption(),
        .api_key = key,
        .transcribe_model = prefs.voice_model,
        .confirm = .dialog,
        .takeover = true,
        .background_first = true,
    }) catch return false;
    sess.rt = rt;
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
    sess.partial_len = 0;
    if (sess.rt) |rt| {
        rt.destroy();
        sess.rt = null;
    }
    sess.last_rev = 0;
    sess.pending_id = 0; // the identity belonged to the destroyed runtime
}

fn loadKey(buf: *[256]u8) ?[]const u8 {
    if (std.c.getenv("OPENAI_API_KEY")) |p| {
        const s = std.mem.span(p);
        if (s.len > 0) return s;
    }
    return mac.keychainLoad("openai_api_key", buf);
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
    sess.partial_len = 0;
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
        .partial_text = sess.partial_buf[0..sess.partial_len],
    };
    const vm = model.project(&snap, mic, hud.isVisible(), sess.last_rev);
    if (snap.revision > sess.last_rev) sess.last_rev = snap.revision;
    hud.applyViewModel(vm);
    if (vm.announcement.len > 0) a11y.announce(vm.announcement);
}

// ------------------------------------------------------------------------------------------------ callbacks

/// Replaces the idle runtime so later submissions use the saved settings.
fn recreateRuntime() void {
    sess.settings_dirty = false;
    const was_visible = hud.isVisible();
    const prev_mode = hud.currentMode();
    destroyRuntime();
    if (was_visible and settings.hasKeyConfigured()) startFloating(prev_mode) else if (!was_visible) stopTimer();
}

fn onSettingsChanged() void {
    hud.refreshBadge();
    if (sess.rt != null) {
        if (!tracking()) recreateRuntime() else sess.settings_dirty = true; // applied by the ticker once idle
    } else if (sess.pending_launch and settings.hasKeyConfigured()) {
        sess.pending_launch = false;
        startFloating(null);
    }
    notifyUiSync();
}

fn onSubmit(text: []const u8) void {
    if (!ensureRuntime()) return;
    const rt = sess.rt orelse return;
    sess.partial_len = 0;
    const r = rt.submitWithResult(text, .auto);
    if (r.status == .accepted) {
        sess.pending_id = r.task_id;
        startTimer(); // observe the admission even if the bar is hidden before it is handled
        hud.showBubble(text, null, null);
        sess.bubble_hide_ns = 0;
    } else {
        hud.showBubble("Unable to submit command right now.", null, null);
        sess.bubble_hide_ns = sync.now() + 3 * std.time.ns_per_s;
    }
    syncFromRuntime();
}

fn onToggleMic() void {
    if (sess.voice_on) {
        stopVoice();
        hud.setMode(.prompt, sess.has_mic);
    } else {
        sess.has_mic = mac_mic.hasInputDevice();
        if (sess.has_mic and startVoice()) {
            hud.setMode(.voice, true);
        } else {
            hud.setMode(.prompt, false);
            hud.showBubble("No microphone detected — type your request in the floating bar.", null, null);
            sess.bubble_hide_ns = sync.now() + 3 * std.time.ns_per_s;
        }
    }
    syncFromRuntime();
    notifyUiSync();
}

fn onOpenSettings() void {
    settings.show(onSettingsChanged);
}

fn onStop() void {
    if (sess.rt) |rt| {
        if (rt.snapshot().caps.can_stop) {
            _ = rt.stopWithResult();
            hud.showBubble("Stopping…", null, null);
            sess.bubble_hide_ns = sync.now() + 2 * std.time.ns_per_s;
            syncFromRuntime();
            return;
        }
    }
    hideOnly();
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
        handleEvent(rt, &ev);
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

    if (sess.bubble_hide_ns != 0 and sync.now() >= sess.bubble_hide_ns) {
        sess.bubble_hide_ns = 0;
        hud.hideBubble();
    }
}

/// Handles transient narration bubbles and partial transcripts only; never mutates task visual state directly.
fn handleEvent(rt: *rtm.Runtime, ev: *const rtm.Event) void {
    const text = ev.textSlice();
    // Transient diagnostics with no lifecycle transition (e.g. "voice: transcription failed" while idle) are
    // announced here; transitions are announced by syncFromRuntime from the snapshot, never twice.
    if ((ev.kind == .warning or ev.kind == .error_) and model.announceDiagnostic(&rt.snapshot(), sess.last_rev, text)) {
        a11y.announce(text);
    }
    if (!hud.isVisible()) return; // no bubbles while hidden
    const cs = rt.cursorState();
    const pt: ?struct { x: f64, y: f64 } = if (cs.visible != 0) blk: {
        const p = rt.display.toPoint(cs.x, cs.y);
        break :blk .{ .x = p.x, .y = p.y };
    } else null;

    switch (ev.kind) {
        .transcript_partial => {
            const n = model.utf8Prefix(text, sess.partial_buf.len).len;
            if (n > 0) @memcpy(sess.partial_buf[0..n], text[0..n]);
            sess.partial_len = @intCast(n);
        },
        .transcript => {
            sess.partial_len = 0;
            if (text.len > 0) {
                hud.showBubble(text, null, null);
                sess.bubble_hide_ns = 0;
            }
        },
        .action, .status, .assistant, .assistant_delta => {
            if (text.len > 0) {
                hud.showBubble(text, if (pt) |p| p.x else null, if (pt) |p| p.y else null);
                sess.bubble_hide_ns = 0;
            }
        },
        .local_result, .takeover, .warning, .error_, .confirm_request => {
            if (text.len > 0) {
                hud.showBubble(text, null, null);
                sess.bubble_hide_ns = sync.now() + 4 * std.time.ns_per_s;
            }
        },
        .finished => {
            if (text.len > 0) {
                hud.showBubble(text, null, null);
                sess.bubble_hide_ns = sync.now() + 4 * std.time.ns_per_s;
            } else {
                hud.hideBubble();
            }
        },
        else => {},
    }
}
