//! Native macOS floating bar built from system controls: a Liquid Glass capsule (macOS 26+, behind-window blur
//! before) that follows the light or dark appearance, holding an always-editable prompt field and a
//! microphone accessory button. While a task runs, the capsule widens to reveal a stop button, and a glass
//! droplet with the system spinner slides out beneath it; on Liquid Glass the two surfaces share a merge
//! container, so the droplet visibly separates from the bar. Steady state does no per-frame work.
const std = @import("std");
const cf = @import("cf.zig");
const objc = @import("mac_objc.zig");
const glass = @import("mac_glass.zig");
const prefs = @import("model_preferences.zig");
const bubble = @import("mac_float_bubble.zig");
const place = @import("mac_float_place.zig");
const view = @import("mac_float_hud_view.zig");
const corner = @import("mac_float_corner.zig");
const History = @import("mac_float_history.zig").History;

const Id = objc.Id;
const Z = objc.Z;

pub const Mode = enum { voice, prompt };

pub const VisualState = enum {
    idle,
    listening,
    working,
    paused,
    err,
};

pub const Callbacks = struct {
    on_submit: *const fn ([]const u8) void,
    on_toggle_mic: *const fn () void,
    on_open_settings: *const fn () void,
    on_stop: *const fn () void,
    /// The corner control was clicked; `cornerKind` says whether it offered pause or resume.
    on_pause_resume: *const fn () void,
};

const bar_w = view.bar_w;
const bar_w_busy = view.bar_w_busy;
const win_h = view.win_h;
const btn = view.btn;
const rise: f64 = 8; // points the bar travels while appearing and disappearing
const success_s: f64 = 1.2; // how long the bar stays green after a task completes

/// Audio energy steps. A level change below one step causes no AppKit call.
const audio_steps: u32 = 10;

const Hud = struct {
    ready: bool = false,
    visible: bool = false,
    mode: Mode = .voice,
    vstate: VisualState = .idle,
    has_mic: bool = true,
    busy: bool = false,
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
    mic_on: Id = null,
    mic_off: Id = null,
    mic_none: Id = null,

    /// Last applied audio step; `audio_steps + 1` forces the next update.
    audio_step: u32 = audio_steps + 1,
    state_applied: bool = false,
    /// Origin of the last programmatic placement, to tell a user drag apart from our own moves.
    placed: cf.CGPoint = .{ .x = 0, .y = 0 },
    /// Where the user dragged the bar this session; reused the next time it opens.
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
    applyMode();
    if (was_visible) {
        layout(true);
    } else {
        const frame = homeFrame();
        hud.placed = frame.origin;
        placeControls(false);
        glass.present(hud.win, frame, rise);
    }
    focusPrompt();
    applyState();
}

pub fn hide() void {
    if (!hud.ready) return;
    if (!hud.visible) return;
    hud.visible = false;
    const cur = objc.getRect(hud.win, "frame");
    if (place.dragged(cur.origin, hud.placed)) hud.pin = place.pinOf(cur);
    glass.dismiss(hud.win, rise);
    objc.set(hud.drop_spinner, "stopAnimation:", null);
    corner.update(.hidden);
    hideBubble();
}

pub fn isVisible() bool {
    return hud.visible;
}

pub fn currentMode() Mode {
    return hud.mode;
}

pub fn currentState() VisualState {
    return hud.vstate;
}

pub fn cornerKind() corner.Kind {
    return corner.current();
}

pub fn setMode(mode: Mode, has_mic: bool) void {
    hud.has_mic = has_mic;
    hud.mode = if (has_mic) mode else .prompt;
    if (!hud.ready or !hud.visible) return;
    applyMode();
    focusPrompt();
}

pub fn setState(vstate: VisualState, text: []const u8) void {
    const changed = vstate != hud.vstate;
    hud.vstate = vstate;
    if (!hud.ready) return;
    if (vstate == .idle) {
        setPlaceholder(defaultPlaceholder());
    } else if (text.len > 0) {
        setPlaceholder(objc.strSlice(text));
    }
    if (changed or !hud.state_applied) applyState();
}

/// Drives the microphone glyph from RMS while listening. Called at the session tick rate; does nothing
/// unless the quantized level changes.
pub fn setAudioLevel(rms: u32) void {
    if (!hud.ready or !hud.visible or hud.vstate != .listening) return;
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

/// Completion feedback: the bar turns green briefly, then returns to the tint of the current state.
pub fn flashSuccess() void {
    if (!hud.ready or !hud.visible) return;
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
        .{ .name = "onRestoreTint:", .func = onRestoreTint },
        .{ .name = "onPauseResume:", .func = onPauseResume },
    };
    for (methods) |m| {
        if (objc.class_addMethod(act_cls, objc.sel(m.name), m.func, "v@:@") == 0) return false;
    }
    // NSTextFieldDelegate: Up and Down recall earlier prompts.
    const add_cmd: *const fn (Id, Id, CommandFn, Z) callconv(.c) u8 = @ptrCast(&objc.class_addMethod);
    if (add_cmd(act_cls, objc.sel("control:textView:doCommandBySelector:"), doCommand, "c@:@@:") == 0) return false;
    objc.objc_registerClassPair(act_cls);
    hud.target = objc.get(act_cls, "new") orelse return false;
    return true;
}

fn retained(obj: Id) Id {
    return if (obj != null) objc.get(obj, "retain") else null;
}

/// Activates Moonwake and makes the bar the key window with the caret in the field, so typing goes here at once.
/// The bar is opened on purpose (shortcut, menu or launch), so taking focus is expected.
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

/// Where the bar opens: the user's pinned spot, near the pointer for a typed prompt without a microphone,
/// or top-center.
fn homeFrame() cf.CGRect {
    const w: f64 = if (hud.busy) bar_w_busy else bar_w;
    const anchor: place.Anchor = if (hud.pin) |p|
        .{ .pinned = p }
    else if (hud.mode == .prompt and !hud.has_mic)
        .{ .pointer = objc.getPoint(objc.cls("NSEvent"), "mouseLocation") }
    else
        .top_center;
    return place.frameFor(objc.mainScreenVisibleFrame(), w, win_h, view.top_gap, anchor);
}

/// Places and sizes the window. Width changes keep the bar's center and animate through the window animator
/// (asynchronous, never the blocking `setFrame:display:animate:`); text views follow autoresizing masks.
fn layout(reposition: bool) void {
    var frame: cf.CGRect = undefined;
    if (reposition) {
        frame = homeFrame();
    } else {
        const w: f64 = if (hud.busy) bar_w_busy else bar_w;
        const cur = objc.getRect(hud.win, "frame");
        frame = .{ .origin = .{ .x = cur.origin.x + (cur.size.width - w) * 0.5, .y = cur.origin.y }, .size = .{ .width = w, .height = win_h } };
    }
    const animate = !reposition and !glass.reduceMotion();
    objc.setWindowFrame(animated(hud.win, animate), frame, true);
    hud.placed = frame.origin;
    placeControls(animate);
}

/// Microphone and stop button for the current width: the microphone slides left to make room for stop.
fn placeControls(animate: bool) void {
    const w: f64 = if (hud.busy) bar_w_busy else bar_w;
    const mic_x = w - btn - 10 - (if (hud.busy) btn + 4 else 0);
    objc.setFrame(animated(hud.mic_btn, animate), .{ .origin = .{ .x = mic_x, .y = 8 }, .size = .{ .width = btn, .height = btn } });
    objc.setFrame(hud.stop_btn, .{ .origin = .{ .x = w - btn - 8, .y = 8 }, .size = .{ .width = btn, .height = btn } });
    objc.setBool(hud.stop_btn, "setHidden:", !hud.busy);
}

fn animated(obj: Id, animate: bool) Id {
    if (!animate) return obj;
    return objc.get(obj, "animator") orelse obj;
}

fn applyMode() void {
    const is_prompt = hud.mode == .prompt;
    if (is_prompt or hud.vstate == .idle) setPlaceholder(defaultPlaceholder());
    const on = hud.has_mic and !is_prompt;
    const img = if (on) hud.mic_on else if (hud.has_mic) hud.mic_off else hud.mic_none;
    if (img != null) objc.set(hud.mic_btn, "setImage:", img);
    objc.set(hud.mic_btn, "setContentTintColor:", micInk());
    objc.set(hud.mic_btn, "setToolTip:", objc.str(if (!hud.has_mic) "No microphone detected" else if (on) "Listening — click to stop the microphone" else "Click to speak"));
    objc.set(hud.menu_mode, "setTitle:", objc.str(if (on) "Type Instead" else "Speak Instead"));
    objc.setBool(hud.menu_mode, "setEnabled:", hud.has_mic);
    hud.audio_step = audio_steps + 1;
}

/// Listening is the accent color, available is secondary, no microphone is tertiary: the same hierarchy as
/// accessory buttons in system search fields.
fn micInk() Id {
    return glass.systemColor(if (!hud.has_mic) "tertiaryLabelColor" else if (hud.mode == .voice) "controlAccentColor" else "secondaryLabelColor");
}

fn tintFor(vstate: VisualState) Id {
    return switch (vstate) {
        .paused => glass.withAlpha(glass.systemColor("systemOrangeColor"), 0.30),
        .err => glass.withAlpha(glass.systemColor("systemRedColor"), 0.30),
        else => null, // plain system glass, following the light or dark appearance
    };
}

/// Applies tint, width, droplet and motion for the current state. Runs on state changes only.
fn applyState() void {
    glass.applyTint(hud.bar, hud.bar_tint, tintFor(hud.vstate));
    hud.audio_step = audio_steps + 1;
    if (hud.vstate != .listening) objc.set(hud.mic_btn, "setContentTintColor:", micInk());

    const busy = hud.vstate == .working;
    if (busy != hud.busy) {
        hud.busy = busy;
        layout(false);
        setDroplet(busy);
    }
    corner.update(if (!hud.visible) .hidden else switch (hud.vstate) {
        .working => .pausable,
        .paused => .resumable,
        else => .hidden,
    });
    hud.state_applied = true;
}

/// Slides the droplet out of (or back into) the bar. On Liquid Glass the merge container renders the
/// separation; the system spinner runs while a task runs.
fn setDroplet(out: bool) void {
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

fn onRestoreTint(_: Id, _: Id, _: Id) callconv(.c) void {
    glass.applyTint(hud.bar, hud.bar_tint, tintFor(hud.vstate));
}

fn onPauseResume(_: Id, _: Id, _: Id) callconv(.c) void {
    if (hud.cbs) |cbs| cbs.on_pause_resume();
}

const CommandFn = *const fn (Id, Id, Id, Id, Id) callconv(.c) u8;

/// Up shows the previous prompt, Down the next one (then an empty field). Returns 1 when handled.
fn doCommand(_: Id, _: Id, _: Id, text_view: Id, cmd: Id) callconv(.c) u8 {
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

fn defaultPlaceholder() Id {
    return objc.str(if (!hud.has_mic) "No microphone — type a command" else if (hud.mode == .voice) "Speak or type to control your Mac" else "Control computer");
}

fn setPlaceholder(text: Id) void {
    objc.set(hud.prompt_field, "setPlaceholderString:", text);
}
