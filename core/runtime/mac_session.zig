//! Live macOS floating session controller: bridges Runtime, native Voice, HUD and Quick Settings.
const std = @import("std");
const moonwake = @import("moonwake");
const rtm = @import("runtime.zig");
const mac = @import("platform.zig");
const mac_mic = @import("mac_mic.zig");
const sync = @import("sync.zig");
const objc = @import("mac_objc.zig");
const prefs = @import("model_preferences.zig");
const hud = @import("mac_float_hud.zig");
const a11y = @import("mac_a11y.zig");
const settings = @import("mac_settings_panel.zig");
const Voice = @import("voice.zig").Voice;

/// `finished` event outcomes (`Event.id`).
const outcome_done: u64 = @backingInt(moonwake.agent.Outcome.done);
const outcome_failed: u64 = @backingInt(moonwake.agent.Outcome.failed);

const Id = objc.Id;
const Z = objc.Z;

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
        stopAndHide();
    } else {
        startFloating(null);
    }
}

pub fn startFloating(forced_mode: ?hud.Mode) void {
    if (!sess.initialized) return;
    if (!settings.hasKeyConfigured()) {
        sess.pending_launch = true;
        settings.show(onSettingsChanged);
        return;
    }
    if (!ensureRuntime()) {
        hud.show(.prompt, false);
        hud.setState(.err, "Cannot start runtime");
        return;
    }
    sess.has_mic = mac_mic.hasInputDevice();
    const want_voice = if (forced_mode) |m| m == .voice else true;
    if (want_voice and sess.has_mic and startVoice()) {
        hud.show(.voice, true);
        hud.setState(.listening, "Listening…");
    } else {
        stopVoice();
        const mic_usable = sess.has_mic and !want_voice;
        hud.show(.prompt, mic_usable);
        hud.setState(.idle, if (sess.has_mic) "Ready" else "No mic — type here");
    }
    hud.refreshBadge();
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

pub fn stopAndHide() void {
    stopVoice();
    if (sess.rt) |rt| rt.stop();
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
    return true;
}

fn destroyRuntime() void {
    stopVoice();
    if (sess.rt) |rt| {
        rt.destroy();
        sess.rt = null;
    }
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

fn notifyUiSync() void {
    if (sess.on_ui_sync) |cb| cb();
}

// ------------------------------------------------------------------------------------------------ callbacks

fn onSettingsChanged() void {
    hud.refreshBadge();
    if (sess.rt) |rt| {
        if (!rt.busy()) {
            const was_visible = hud.isVisible();
            const prev_mode = hud.currentMode();
            destroyRuntime();
            if (was_visible and settings.hasKeyConfigured()) {
                startFloating(prev_mode);
            }
        }
    } else if (sess.pending_launch and settings.hasKeyConfigured()) {
        sess.pending_launch = false;
        startFloating(null);
    }
    notifyUiSync();
}

fn onSubmit(text: []const u8) void {
    if (!ensureRuntime()) return;
    const rt = sess.rt orelse return;
    rt.submit(text, .auto);
    hud.setState(.working, "Working…");
    hud.showBubble(text, null, null);
    sess.bubble_hide_ns = 0;
}

fn onToggleMode() void {
    if (hud.currentMode() == .voice) {
        stopVoice();
        hud.setMode(.prompt, sess.has_mic);
        hud.setState(.idle, "Ready");
    } else {
        sess.has_mic = mac_mic.hasInputDevice();
        if (sess.has_mic and startVoice()) {
            hud.setMode(.voice, true);
            hud.setState(.listening, "Listening…");
        } else {
            hud.setMode(.prompt, false);
            hud.showBubble("No microphone detected — type your request in the floating bar.", null, null);
            sess.bubble_hide_ns = sync.now() + 3 * std.time.ns_per_s;
        }
    }
    notifyUiSync();
}

fn onToggleMic() void {
    onToggleMode();
}

fn onOpenSettings() void {
    settings.show(onSettingsChanged);
}

fn onStop() void {
    if (sess.rt) |rt| {
        if (rt.busy()) {
            rt.stop();
            hud.setState(if (sess.voice_on) .listening else .idle, if (sess.voice_on) "Listening…" else "Stopped");
            hud.showBubble("Stopped.", null, null);
            sess.bubble_hide_ns = sync.now() + 2 * std.time.ns_per_s;
            return;
        }
    }
    stopAndHide();
}

fn onPauseResume() void {
    const rt = sess.rt orelse return;
    switch (hud.cornerKind()) {
        .pausable => rt.pause(),
        .resumable => {
            rt.resumeTask();
            hud.setState(.working, "Resuming…");
        },
        .hidden => {},
    }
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

    if (sess.bubble_hide_ns != 0 and sync.now() >= sess.bubble_hide_ns) {
        sess.bubble_hide_ns = 0;
        hud.hideBubble();
    }
}

fn handleEvent(rt: *rtm.Runtime, ev: *const rtm.Event) void {
    const text = ev.textSlice();
    const cs = rt.cursorState();
    const pt: ?struct { x: f64, y: f64 } = if (cs.visible != 0) blk: {
        const p = rt.display.toPoint(cs.x, cs.y);
        break :blk .{ .x = p.x, .y = p.y };
    } else null;

    switch (ev.kind) {
        .transcript_partial => {
            if (text.len > 0) hud.setState(.listening, text);
        },
        .transcript => {
            if (text.len > 0) {
                hud.setState(.working, text);
                hud.showBubble(text, null, null);
                sess.bubble_hide_ns = 0;
            }
        },
        .action, .status, .assistant, .assistant_delta, .local_result => {
            if (text.len > 0) {
                hud.setState(.working, "Control computer");
                hud.showBubble(text, if (pt) |p| p.x else null, if (pt) |p| p.y else null);
                sess.bubble_hide_ns = 0;
            }
        },
        .takeover => {
            const by_user = ev.id == 1; // paused from the corner control, not by your input
            hud.setState(.paused, if (by_user) "Paused" else "Paused — you took over");
            a11y.announce(if (by_user) "Paused." else if (text.len > 0) text else "Moonwake paused. You took over.");
            if (text.len > 0) hud.showBubble(text, null, null);
            sess.bubble_hide_ns = sync.now() + 4 * std.time.ns_per_s;
        },
        .warning, .error_ => {
            // A paused task reports why it paused as a warning; keep the paused state so it can be resumed.
            if (ev.kind == .error_ or hud.currentState() != .paused) {
                hud.setState(.err, "Attention needed");
                a11y.announce(if (text.len > 0) text else "Moonwake needs your attention.");
            }
            if (text.len > 0) hud.showBubble(text, null, null);
            sess.bubble_hide_ns = sync.now() + 4 * std.time.ns_per_s;
        },
        .finished => {
            hud.setState(if (sess.voice_on) .listening else .idle, if (sess.voice_on) "Listening…" else "Ready");
            switch (ev.id) {
                outcome_done => {
                    hud.flashSuccess();
                    a11y.announce(if (text.len > 0) text else "Done.");
                },
                outcome_failed => {
                    hud.setState(.err, "Could not finish");
                    a11y.announce(if (text.len > 0) text else "Moonwake could not finish the task.");
                },
                else => {},
            }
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
