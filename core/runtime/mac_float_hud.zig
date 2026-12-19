//! Native macOS floating bar: one adaptive capsule on Liquid Glass (macOS 26 and later) or a HUD blur (macOS 15).
//! It renders exclusively from the authoritative `mac_hud_model.ViewModel` and never keeps a second lifecycle.
//! Steady state makes no per-frame AppKit calls. This file is the public surface; construction, rendering, the
//! expandable body and the actions live in the `mac_float_hud_*` modules.
const std = @import("std");
const cf = @import("cf.zig");
const objc = @import("mac_objc.zig");
const glass = @import("mac_glass.zig");
const prefs = @import("model_preferences.zig");
const strings = @import("mac_hud_strings.zig");
const model = @import("mac_hud_model.zig");
const act = @import("mac_hud_activity.zig");
const place = @import("mac_float_place.zig");
const view = @import("mac_float_hud_view.zig");
const body = @import("mac_float_hud_body.zig");
const render = @import("mac_float_hud_render.zig");
const actions = @import("mac_float_hud_actions.zig");
const st = @import("mac_float_hud_state.zig");
const sync = @import("sync.zig");
const moon = @import("mac_hud_moon.zig");

extern "c" fn time(t: ?*i64) i64;

const Id = objc.Id;
const hud = &st.hud;

pub const Mode = st.Mode;
pub const Callbacks = st.Callbacks;

pub fn init(cbs: Callbacks) bool {
    hud.cbs = cbs;
    if (hud.ready) return true;
    if (!view.registerPanelClass() or !actions.register()) return false;
    hud.lang = detectLanguage();
    hud.img = loadImages();
    const v = view.build(hud.target, hud.img, 15.0) orelse return false;
    hud.v = v;
    objc.set(v.field, "setDelegate:", hud.target);
    localizeMenu();
    hud.ready = true;
    refreshBadge();
    render.apply(.{ .mode = .idle, .placeholder = st.t(.prompt), .a11y_status = st.t(.ready) });
    return true;
}

fn retained(obj: Id) Id {
    return if (obj != null) objc.get(obj, "retain") else null;
}

fn loadImages() view.Images {
    return .{
        .moon = retained(objc.sfSymbol("moon.stars", 20.0, 0.0)),
        .moon_phase = retained(objc.sfSymbol(moon.symbol(moon.phaseAt(time(null))), 20.0, 0.0)),
        .pause_c = retained(objc.sfSymbol("pause.circle.fill", 20.0, 0.0)),
        .shield = retained(objc.sfSymbol("exclamationmark.shield.fill", 20.0, 0.0)),
        .check = retained(objc.sfSymbol("checkmark.circle.fill", 20.0, 0.0)),
        .warn = retained(objc.sfSymbol("exclamationmark.triangle.fill", 20.0, 0.0)),
        .fail = retained(objc.sfSymbol("xmark.octagon.fill", 20.0, 0.0)),
        .stop_c = retained(objc.sfSymbol("stop.circle.fill", 20.0, 0.0)),
        .mic_on = retained(objc.sfSymbol("mic.fill", 15.0, 0.23)),
        .mic_off = retained(objc.sfSymbol("mic", 15.0, 0.23)),
        .mic_none = retained(objc.sfSymbol("mic.slash", 15.0, 0.23)),
        .send = retained(objc.sfSymbol("arrow.up.circle.fill", 20.0, 0.0)),
        .stop = retained(objc.sfSymbol("stop.fill", 13.0, 0.3)),
        .pause = retained(objc.sfSymbol("pause.fill", 13.0, 0.3)),
        .play = retained(objc.sfSymbol("play.fill", 13.0, 0.3)),
        .down = retained(objc.sfSymbol("chevron.down", 12.0, 0.3)),
        .up = retained(objc.sfSymbol("chevron.up", 12.0, 0.3)),
        .close = retained(objc.sfSymbol("xmark", 12.0, 0.3)),
    };
}

/// The first preferred language of the user, when Moonwake has its text; English otherwise.
fn detectLanguage() strings.Lang {
    const langs = objc.get(objc.cls("NSLocale"), "preferredLanguages") orelse return .en;
    const first = objc.get(langs, "firstObject") orelse return .en;
    var buf: [32]u8 = undefined;
    return strings.langFromTag(cf.toUtf8(first, &buf));
}

fn localizeMenu() void {
    const v = &hud.v;
    objc.set(v.menu_settings, "setTitle:", objc.strSlice(st.t(.menu_settings)));
    objc.set(v.menu_stop, "setTitle:", objc.strSlice(st.t(.menu_stop)));
    objc.set(v.menu_hide, "setTitle:", objc.strSlice(st.t(.menu_hide)));
}

pub fn language() strings.Lang {
    return hud.lang;
}

pub fn show(mode: Mode, has_mic: bool) void {
    if (!hud.ready) return;
    hud.has_mic = has_mic;
    hud.mode = if (has_mic) mode else .prompt;
    if (!hud.visible) present();
    focusPrompt();
}

/// Shows the bar without taking focus, for a prompt that needs attention while the user works elsewhere.
pub fn reveal() void {
    if (!hud.ready or hud.visible) return;
    present();
}

/// Replaces the idle glyph with the Moon's phase of this moment (a symbol that is missing leaves the old one).
fn refreshMoon() void {
    const fresh = retained(objc.sfSymbol(moon.symbol(moon.phaseAt(time(null))), 20.0, 0.0)) orelse return;
    if (hud.img.moon_phase) |old| _ = objc.get(old, "release");
    hud.img.moon_phase = fresh;
}

fn present() void {
    refreshMoon();
    render.render(); // places the window silently for the current state while it is still hidden
    hud.visible = true;
    const frame = body.homeFrame(hud.window_h);
    hud.placed = frame.origin;
    if (!glass.reduceMotion()) hud.anim_until_ns = sync.now() + 300 * std.time.ns_per_ms;
    glass.present(hud.v.win, frame, body.rise);
    glass.performLater(hud.target, "onShadow:", glass.move_s + 0.05); // the shadow follows the shape the bar settles into
    render.syncSpinner();
}

pub fn hide() void {
    if (!hud.ready or !hud.visible) return;
    hud.visible = false;
    if (sync.now() >= hud.anim_until_ns) {
        const cur = objc.getRect(hud.v.win, "frame");
        if (place.dragged(cur.origin, hud.placed)) hud.pin = place.pinOf(cur);
    }
    render.syncSpinner(); // nothing animates while hidden
    glass.dismiss(hud.v.win, body.rise);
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
    focusPrompt();
}

/// Renders exclusively from an authoritative `mac_hud_model.ViewModel`.
pub fn applyViewModel(vm: model.ViewModel) void {
    if (!hud.ready) return;
    render.apply(vm);
}

/// Drives the listening waveform from the microphone's real RMS level while voice is active.
pub fn setAudioLevel(rms: u32) void {
    if (!hud.ready or !hud.visible or hud.mic_visual != .listening) return;
    if (hud.wave.push(rms)) render.drawWave();
}

pub fn refreshBadge() void {
    if (!hud.ready) return;
    var buf: [48]u8 = undefined;
    objc.set(hud.v.menu_badge, "setTitle:", objc.str(prefs.load().badge(&buf)));
}

/// Records a real runtime event of `task_id` for the activity view.
pub fn recordEvent(task_id: u64, kind: act.Kind, outcome: act.Outcome, text: []const u8) void {
    if (task_id == 0) return;
    hud.activity.pushOutcome(task_id, kind, outcome, text);
    if (hud.visible and hud.expanded and task_id == hud.shown_task) render.render();
}

/// The newest action line of `task_id`: what the agent is doing now, or empty.
pub fn currentAction(task_id: u64) []const u8 {
    return hud.activity.current(task_id);
}

/// A short transient message with no lifecycle meaning, shown under the idle field.
pub fn setNotice(text: []const u8) void {
    if (!hud.ready) return;
    const cut = model.utf8Prefix(text, hud.notice.len);
    @memcpy(hud.notice[0..cut.len], cut);
    hud.notice_len = @intCast(cut.len);
    render.render();
}

pub fn clearNotice() void {
    if (!hud.ready or hud.notice_len == 0) return;
    hud.notice_len = 0;
    render.render();
}

fn focusPrompt() void {
    const app = objc.get(objc.cls("NSApplication"), "sharedApplication");
    if (glass.respondsTo(app, "activate")) {
        objc.invoke(app, "activate"); // macOS 14 and later
    } else {
        objc.setBool(app, "activateIgnoringOtherApps:", true);
    }
    objc.set(hud.v.win, "makeKeyAndOrderFront:", null);
    if (hud.vm.mode == .confirm) {
        objc.set(hud.v.win, "makeFirstResponder:", hud.v.deny);
    } else if (hud.vm.mode == .idle or hud.vm.mode == .listening or hud.editing) {
        actions.focusField();
    }
}

/// Lets the user answer again after the runtime could not take the answer (its control queue was full).
pub fn allowAnswerAgain() void {
    hud.answered_confirm = 0;
    if (hud.ready) render.render();
}

/// Opens or closes the activity view (used by the Debug preview and by tests of the layout).
pub fn expandActivity(open: bool) void {
    hud.expanded = open;
    if (hud.ready) render.render();
}

/// Debug preview support: replaces the detected language and re-renders.
pub fn setLanguage(lang: strings.Lang) void {
    hud.lang = lang;
    body.resetCaches();
    if (!hud.ready) return;
    localizeMenu();
    render.render();
}

/// Debug preview support: forces an appearance ("dark" or "light") and lets screen capture see the window.
pub fn previewWindow(appearance: ?[*:0]const u8, capturable: bool) void {
    if (!hud.ready) return;
    if (appearance) |a| {
        const name = if (std.mem.eql(u8, std.mem.span(a), "dark")) "NSAppearanceNameDarkAqua" else "NSAppearanceNameAqua";
        const named: *const fn (Id, Id, Id) callconv(.c) Id = @ptrCast(&objc.objc_msgSend);
        const ap = named(objc.cls("NSAppearance"), objc.sel("appearanceNamed:"), objc.str(name));
        objc.set(hud.v.win, "setAppearance:", ap);
        objc.set(hud.v.surface.root, "setAppearance:", ap);
        objc.set(hud.v.canvas, "setAppearance:", ap);
        objc.set(objc.get(objc.cls("NSApplication"), "sharedApplication"), "setAppearance:", ap);
    }
    if (capturable) objc.setUInt(hud.v.win, "setSharingType:", 1);
}

/// Debug preview support: the window number, for capturing this window only.
pub fn previewWindowNumber() isize {
    return if (hud.ready) objc.getInt(hud.v.win, "windowNumber") else 0;
}

/// Debug preview support: the window's current frame.
pub fn previewFrame() cf.CGRect {
    return objc.getRect(hud.v.win, "frame");
}

/// Debug preview support: the name of the control's view, for scripted interaction (`performClick:`).
pub fn previewControl(name: []const u8) Id {
    const v = &hud.v;
    const eq = std.mem.eql;
    if (eq(u8, name, "stop")) return v.stop;
    if (eq(u8, name, "pause")) return v.pause;
    if (eq(u8, name, "allow")) return v.allow;
    if (eq(u8, name, "deny")) return v.deny;
    if (eq(u8, name, "disclosure")) return v.disclosure;
    if (eq(u8, name, "dismiss")) return v.dismiss;
    if (eq(u8, name, "action")) return v.action;
    if (eq(u8, name, "mic")) return v.mic;
    if (eq(u8, name, "field")) return v.field;
    return null;
}

pub fn previewWindow_() Id {
    return hud.v.win;
}

/// Debug preview support: the shown mode and whether a control is currently shown and enabled.
pub fn previewMode() []const u8 {
    return @tagName(hud.vm.mode);
}

pub fn previewFieldText(out: []u8) []const u8 {
    const val = objc.get(hud.v.field, "stringValue") orelse return "";
    return cf.toUtf8(val, out);
}
