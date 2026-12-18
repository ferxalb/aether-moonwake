//! Native macOS floating bar built from system controls: a Liquid Glass capsule (macOS 26+, behind-window blur
//! before) that renders exclusively from authoritative `mac_hud_model.ViewModel` state and capabilities.
//! Steady state does no per-frame work.
const std = @import("std");
const cf = @import("cf.zig");
const objc = @import("mac_objc.zig");
const glass = @import("mac_glass.zig");
const prefs = @import("model_preferences.zig");
const bubble = @import("mac_float_bubble.zig");
const place = @import("mac_float_place.zig");
const view = @import("mac_float_hud_view.zig");
const corner = @import("mac_float_corner.zig");
const model = @import("mac_hud_model.zig");
const History = @import("mac_float_history.zig").History;

const Id = objc.Id;
const Z = objc.Z;

pub const Mode = enum { voice, prompt };

pub const Callbacks = struct {
    on_submit: *const fn ([]const u8) void,
    on_toggle_mic: *const fn () void,
    on_open_settings: *const fn () void,
    on_stop: *const fn () void,
    on_hide: *const fn () void,
    on_pause_resume: *const fn () void,
};

const win_h = view.win_h;
const rise: f64 = 8; // points the bar travels while appearing and disappearing
const success_s: f64 = 1.2; // how long the bar stays green after a task completes

/// Audio energy steps. A level change below one step causes no AppKit call.
const audio_steps: u32 = 10;

const Hud = struct {
    ready: bool = false,
    visible: bool = false,
    mode: Mode = .voice,
    has_mic: bool = true,
    show_stop: bool = false,
    /// Desired spinner state from the view model; `drop_out` is what is rendered. They are reconciled on every
    /// visibility transition and view-model update (rendered = desired and visible), so the spinner returns on
    /// reopen and never animates while hidden.
    show_spinner: bool = false,
    drop_out: bool = false,
    /// Desired corner control; shown only while visible.
    corner_kind: corner.Kind = .hidden,
    bar_tint_kind: model.BarTint = .none,
    mic_visual: model.MicVisual = .off,
    cbs: ?Callbacks = null,

    target: Id = null,
    win: Id = null,
    bar: glass.Surface = .{ .root = null, .content = null, .liquid = false },
    bar_tint: Id = null,
    drop: glass.Surface = .{ .root = null, .content = null, .liquid = false },
    drop_spinner: Id = null,
    prompt_field: Id = null,
    mic_btn: Id = null,
    stop_btn: Id = null,
    menu_badge: Id = null,
    menu_mode: Id = null,
    menu_stop: Id = null,
    mic_on: Id = null,
    mic_off: Id = null,
    mic_none: Id = null,

    audio_step: u32 = audio_steps + 1,
    applied_once: bool = false,
    flashing: bool = false,
    anim_until_ns: u64 = 0,
    placed: cf.CGPoint = .{ .x = 0, .y = 0 },
    pin: ?place.Pin = null,
};

var hud: Hud = .{};
var history: History = .{};

pub fn init(cbs: Callbacks) bool {
    hud.cbs = cbs;
    if (hud.ready) return true;
    if (!registerClasses()) return false;
    hud.mic_on = retained(objc.sfSymbol("mic.fill", 15.0, 0.23));
    hud.mic_off = retained(objc.sfSymbol("mic", 15.0, 0.23));
    hud.mic_none = retained(objc.sfSymbol("mic.slash", 15.0, 0.23));
    const v = view.build(hud.target, hud.mic_on) orelse return false;
    hud.win = v.win;
    hud.bar = v.bar;
    hud.bar_tint = v.bar_tint;
    hud.drop = v.drop;
    hud.drop_spinner = v.drop_spinner;
    hud.prompt_field = v.prompt_field;
    hud.mic_btn = v.mic_btn;
    hud.stop_btn = v.stop_btn;
    hud.menu_badge = v.menu_badge;
    hud.menu_mode = v.menu_mode;
    hud.menu_stop = v.menu_stop;
    if (!bubble.init("MoonwakeFloatPanel")) return false;
    if (!corner.init("MoonwakeFloatPanel", hud.target, "onPauseResume:")) return false;
    objc.set(hud.prompt_field, "setDelegate:", hud.target);
    hud.ready = true;
    refreshBadge();
    return true;
}

pub fn show(mode: Mode, has_mic: bool) void {
    if (!hud.ready) return;
    hud.has_mic = has_mic;
    hud.mode = if (has_mic) mode else .prompt;
    const was_visible = hud.visible;
    hud.visible = true;
    applyMicChrome();
    if (was_visible) {
        layout(true);
    } else {
        const frame = homeFrame();
        hud.placed = frame.origin;
        placeControls(false);
        if (!glass.reduceMotion()) hud.anim_until_ns = @import("sync.zig").now() + 300 * std.time.ns_per_ms;
        glass.present(hud.win, frame, rise);
        // Reopen with the current base tint, spinner and corner control (all may have changed while hidden).
        glass.applyTint(hud.bar, hud.bar_tint, tintFor(hud.bar_tint_kind));
        syncDroplet();
        corner.update(hud.corner_kind);
    }
    focusPrompt();
}

pub fn hide() void {
    if (!hud.ready or !hud.visible) return;
    hud.visible = false;
    hud.flashing = false;
    glass.cancelPerform(hud.target, "onRestoreTint:");
    // The cancelled timer would have ended a success flash: restore the base tint now so the bar never reopens green.
    glass.applyTint(hud.bar, hud.bar_tint, tintFor(hud.bar_tint_kind));
    if (@import("sync.zig").now() >= hud.anim_until_ns) {
        const cur = objc.getRect(hud.win, "frame");
        if (place.dragged(cur.origin, hud.placed)) hud.pin = place.pinOf(cur);
    }
    glass.dismiss(hud.win, rise);
    syncDroplet(); // the desired state is kept for reopen; nothing animates while hidden
    corner.update(.hidden);
    hideBubble();
}

pub fn isVisible() bool {
    return hud.visible;
}

pub fn currentMode() Mode {
    return hud.mode;
}

pub fn setMode(mode: Mode, has_mic: bool) void {
    hud.has_mic = has_mic;
    hud.mode = if (has_mic) mode else .prompt;
    if (!hud.ready or !hud.visible) return;
    applyMicChrome();
    focusPrompt();
}

/// Renders exclusively from an authoritative `mac_hud_model.ViewModel`.
pub fn applyViewModel(vm: model.ViewModel) void {
    if (!hud.ready) return;

    if (vm.placeholder.len > 0) {
        objc.set(hud.prompt_field, "setPlaceholderString:", objc.strSlice(vm.placeholder));
    }
    if (vm.a11y_status.len > 0) {
        objc.set(hud.bar.root, "setAccessibilityValue:", objc.strSlice(vm.a11y_status));
    }

    if (vm.mic_visual != hud.mic_visual or !hud.applied_once) {
        hud.mic_visual = vm.mic_visual;
        applyMicChrome();
    }

    if (vm.flash_success) {
        hud.bar_tint_kind = vm.bar_tint;
        flashSuccess();
    } else if (vm.bar_tint != hud.bar_tint_kind or hud.flashing or !hud.applied_once) {
        hud.flashing = false;
        glass.cancelPerform(hud.target, "onRestoreTint:");
        hud.bar_tint_kind = vm.bar_tint;
        glass.applyTint(hud.bar, hud.bar_tint, tintFor(vm.bar_tint));
    }

    if (vm.show_stop != hud.show_stop or !hud.applied_once) {
        hud.show_stop = vm.show_stop;
        objc.setBool(hud.menu_stop, "setEnabled:", vm.show_stop);
        if (hud.visible) layout(false) else placeControls(false);
    }

    hud.show_spinner = vm.show_spinner;
    if (!hud.applied_once) setDroplet(hud.drop_out); // establish the initial rendered state
    syncDroplet();

    const ck: corner.Kind = switch (vm.corner) {
        .hidden => .hidden,
        .pausable => .pausable,
        .resumable => .resumable,
    };
    hud.corner_kind = ck;
    corner.update(if (hud.visible) ck else .hidden);
    hud.applied_once = true;
}

/// Drives the microphone glyph from RMS independently of task state while voice is active.
pub fn setAudioLevel(rms: u32) void {
    if (!hud.ready or !hud.visible or hud.mic_visual != .listening) return;
    const full_scale: u32 = 4500;
    const step = @min(rms, full_scale) * audio_steps / full_scale;
    if (step == hud.audio_step) return;
    hud.audio_step = step;
    const energy = @as(f64, @floatFromInt(step)) / @as(f64, @floatFromInt(audio_steps));
    objc.set(hud.mic_btn, "setContentTintColor:", glass.withAlpha(glass.systemColor("controlAccentColor"), 0.55 + 0.45 * energy));
}

pub fn refreshBadge() void {
    if (!hud.ready) return;
    var buf: [48]u8 = undefined;
    const badge = prefs.load().badge(&buf);
    objc.set(hud.menu_badge, "setTitle:", objc.str(badge));
}

pub fn showBubble(text: []const u8, screen_x: ?f64, screen_y: ?f64) void {
    if (!hud.ready or !hud.visible) return;
    bubble.show(text, screen_x, screen_y, objc.getRect(hud.win, "frame"));
}

pub fn hideBubble() void {
    bubble.hide();
}

fn flashSuccess() void {
    if (!hud.ready) return;
    if (!hud.visible) {
        // No flash while hidden, but the base tint still changes, so the bar does not reopen with a stale tint.
        hud.flashing = false;
        glass.cancelPerform(hud.target, "onRestoreTint:");
        glass.applyTint(hud.bar, hud.bar_tint, tintFor(hud.bar_tint_kind));
        return;
    }
    hud.flashing = true;
    glass.applyTint(hud.bar, hud.bar_tint, glass.withAlpha(glass.systemColor("systemGreenColor"), 0.30));
    glass.performLater(hud.target, "onRestoreTint:", success_s);
}

// ------------------------------------------------------------------------------------------------ construction

fn registerClasses() bool {
    if (!view.registerPanelClass()) return false;
    const act_cls = objc.objc_allocateClassPair(objc.cls("NSObject"), "MoonwakeHudActions", 0) orelse return false;
    const methods = [_]struct { name: Z, func: objc.Action }{
        .{ .name = "onSubmit:", .func = onSubmit },
        .{ .name = "onToggleMic:", .func = onToggleMic },
        .{ .name = "onSettings:", .func = onSettings },
        .{ .name = "onStop:", .func = onStop },
        .{ .name = "onHide:", .func = onHide },
        .{ .name = "onRestoreTint:", .func = onRestoreTint },
        .{ .name = "onPauseResume:", .func = onPauseResume },
    };
    for (methods) |m| {
        if (objc.class_addMethod(act_cls, objc.sel(m.name), m.func, "v@:@") == 0) return false;
    }
    const add_cmd: *const fn (Id, Id, CommandFn, Z) callconv(.c) u8 = @ptrCast(&objc.class_addMethod);
    if (add_cmd(act_cls, objc.sel("control:textView:doCommandBySelector:"), doCommand, "c@:@@:") == 0) return false;
    objc.objc_registerClassPair(act_cls);
    hud.target = objc.get(act_cls, "new") orelse return false;
    return true;
}

fn retained(obj: Id) Id {
    return if (obj != null) objc.get(obj, "retain") else null;
}

fn focusPrompt() void {
    const app = objc.get(objc.cls("NSApplication"), "sharedApplication");
    if (glass.respondsTo(app, "activate")) {
        objc.invoke(app, "activate"); // macOS 14 and later
    } else {
        objc.setBool(app, "activateIgnoringOtherApps:", true);
    }
    objc.set(hud.win, "makeKeyAndOrderFront:", null);
    objc.set(hud.win, "makeFirstResponder:", hud.prompt_field);
}

fn homeFrame() cf.CGRect {
    const f = model.layoutControls(hud.show_stop);
    const anchor: place.Anchor = if (hud.pin) |p|
        .{ .pinned = p }
    else if (hud.mode == .prompt and !hud.has_mic)
        .{ .pointer = objc.getPoint(objc.cls("NSEvent"), "mouseLocation") }
    else
        .top_center;
    return place.frameFor(objc.mainScreenVisibleFrame(), f.bar_width, win_h, view.top_gap, anchor);
}

fn layout(reposition: bool) void {
    const f = model.layoutControls(hud.show_stop);
    var frame: cf.CGRect = undefined;
    if (reposition) {
        frame = homeFrame();
    } else {
        const cur = objc.getRect(hud.win, "frame");
        frame = .{ .origin = .{ .x = cur.origin.x + (cur.size.width - f.bar_width) * 0.5, .y = cur.origin.y }, .size = .{ .width = f.bar_width, .height = win_h } };
    }
    const animate = !reposition and !glass.reduceMotion();
    if (animate) hud.anim_until_ns = @import("sync.zig").now() + 300 * std.time.ns_per_ms;
    objc.setWindowFrame(animated(hud.win, animate), frame, true);
    hud.placed = frame.origin;
    placeControls(animate);
}

/// Non-overlapping frames for prompt field, microphone button and stop button.
fn placeControls(animate: bool) void {
    const f = model.layoutControls(hud.show_stop);
    objc.setFrame(animated(hud.prompt_field, animate), .{ .origin = .{ .x = f.prompt.x, .y = f.prompt.y }, .size = .{ .width = f.prompt.w, .height = f.prompt.h } });
    objc.setFrame(animated(hud.mic_btn, animate), .{ .origin = .{ .x = f.mic.x, .y = f.mic.y }, .size = .{ .width = f.mic.w, .height = f.mic.h } });
    objc.setFrame(hud.stop_btn, .{ .origin = .{ .x = f.stop.x, .y = f.stop.y }, .size = .{ .width = f.stop.w, .height = f.stop.h } });
    objc.setBool(hud.stop_btn, "setHidden:", f.stop_hidden);
}

fn animated(obj: Id, animate: bool) Id {
    if (!animate) return obj;
    return objc.get(obj, "animator") orelse obj;
}

fn applyMicChrome() void {
    const on = hud.mic_visual == .listening;
    const avail = hud.mic_visual != .unavailable;
    const img = if (on) hud.mic_on else if (avail) hud.mic_off else hud.mic_none;
    if (img != null) objc.set(hud.mic_btn, "setImage:", img);
    const ink = glass.systemColor(if (!avail) "tertiaryLabelColor" else if (on) "controlAccentColor" else "secondaryLabelColor");
    objc.set(hud.mic_btn, "setContentTintColor:", ink);
    objc.set(hud.mic_btn, "setToolTip:", objc.str(if (!avail) "No microphone detected" else if (on) "Listening — click to stop the microphone" else "Click to speak"));
    objc.set(hud.mic_btn, "setAccessibilityValue:", objc.str(if (!avail) "Unavailable" else if (on) "Listening" else "Off"));
    objc.set(hud.menu_mode, "setTitle:", objc.str(if (on) "Type Instead" else "Speak Instead"));
    objc.setBool(hud.menu_mode, "setEnabled:", avail);
    hud.audio_step = audio_steps + 1;
}

fn tintFor(kind: model.BarTint) Id {
    return switch (kind) {
        .success => glass.withAlpha(glass.systemColor("systemGreenColor"), 0.30),
        .paused => glass.withAlpha(glass.systemColor("systemOrangeColor"), 0.30),
        .unverified, .confirm => glass.withAlpha(glass.systemColor("systemYellowColor"), 0.28),
        .failed => glass.withAlpha(glass.systemColor("systemRedColor"), 0.30),
        .none => null,
    };
}

/// Renders the spinner droplet as desired-and-visible when that differs from what is on screen.
fn syncDroplet() void {
    const want = hud.show_spinner and hud.visible;
    if (want == hud.drop_out) return;
    setDroplet(want);
}

fn setDroplet(out: bool) void {
    hud.drop_out = out;
    const motion = !glass.reduceMotion();
    const cur = objc.getRect(hud.drop.root, "frame");
    const frame: cf.CGRect = .{ .origin = .{ .x = cur.origin.x, .y = view.dropY(out) }, .size = cur.size };
    const drop_view = animated(hud.drop.root, motion);
    objc.setFrame(drop_view, frame);
    objc.setF64(drop_view, "setAlphaValue:", if (out) 1.0 else 0.0);
    objc.set(hud.drop_spinner, if (out) "startAnimation:" else "stopAnimation:", null);
}

// ------------------------------------------------------------------------------------------------ actions

fn onSubmit(_: Id, _: Id, _: Id) callconv(.c) void {
    const val = objc.get(hud.prompt_field, "stringValue") orelse return;
    var buf: [1024]u8 = undefined;
    const raw = cf.toUtf8(val, &buf);
    const text = std.mem.trim(u8, raw, " \t\r\n");
    if (text.len == 0) return;
    objc.set(hud.prompt_field, "setStringValue:", objc.str(""));
    history.push(text);
    if (hud.cbs) |cbs| cbs.on_submit(text);
}

fn onToggleMic(_: Id, _: Id, _: Id) callconv(.c) void {
    if (hud.cbs) |cbs| cbs.on_toggle_mic();
}

fn onSettings(_: Id, _: Id, _: Id) callconv(.c) void {
    if (hud.cbs) |cbs| cbs.on_open_settings();
}

fn onStop(_: Id, _: Id, _: Id) callconv(.c) void {
    if (hud.cbs) |cbs| cbs.on_stop();
}

fn onHide(_: Id, _: Id, _: Id) callconv(.c) void {
    if (hud.cbs) |cbs| cbs.on_hide();
}

fn onRestoreTint(_: Id, _: Id, _: Id) callconv(.c) void {
    hud.flashing = false;
    glass.applyTint(hud.bar, hud.bar_tint, tintFor(hud.bar_tint_kind));
}

fn onPauseResume(_: Id, _: Id, _: Id) callconv(.c) void {
    if (hud.cbs) |cbs| cbs.on_pause_resume();
}

const CommandFn = *const fn (Id, Id, Id, Id, Id) callconv(.c) u8;

/// Up/Down recall earlier prompts; Esc (`cancelOperation:`) stops a running task or hides the bar.
fn doCommand(_: Id, _: Id, _: Id, text_view: Id, cmd: Id) callconv(.c) u8 {
    if (cmd == objc.sel("cancelOperation:")) {
        if (hud.cbs) |cbs| cbs.on_stop();
        return 1;
    }
    const recalled = if (cmd == objc.sel("moveUp:"))
        history.older()
    else if (cmd == objc.sel("moveDown:"))
        history.newer()
    else
        return 0;
    const text = recalled orelse return @intFromBool(cmd == objc.sel("moveUp:"));
    objc.set(hud.prompt_field, "setStringValue:", objc.strSlice(text));
    objc.set(text_view, "moveToEndOfDocument:", null);
    return 1;
}
