//! Native macOS floating voice-first HUD, automatic no-mic floating prompt cursor, and narration overlay.
const std = @import("std");
const cf = @import("cf.zig");
const objc = @import("mac_objc.zig");
const prefs = @import("model_preferences.zig");
const bubble = @import("mac_float_bubble.zig");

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
    on_toggle_mode: *const fn () void,
    on_toggle_mic: *const fn () void,
    on_open_settings: *const fn () void,
    on_stop: *const fn () void,
};

const Hud = struct {
    ready: bool = false,
    visible: bool = false,
    mode: Mode = .voice,
    vstate: VisualState = .idle,
    has_mic: bool = true,
    cbs: ?Callbacks = null,

    target: Id = null,
    win: Id = null,
    orb_halo: Id = null,
    orb_core: Id = null,
    pill_bg: Id = null,
    pill_tint: Id = null,
    status_lbl: Id = null,
    prompt_field: Id = null,
    badge_btn: Id = null,
    mode_btn: Id = null,
    mic_btn: Id = null,
    stop_btn: Id = null,
    pulse_tick: u32 = 0,
};

var hud: Hud = .{};

pub fn init(cbs: Callbacks) bool {
    if (hud.ready) {
        hud.cbs = cbs;
        return true;
    }
    hud.cbs = cbs;
    if (!registerClasses()) return false;
    if (!buildHudWindow()) return false;
    if (!bubble.init("MoonwakeFloatPanel")) return false;
    hud.ready = true;
    refreshBadge();
    return true;
}

pub fn show(mode: Mode, has_mic: bool) void {
    if (!hud.ready) return;
    hud.has_mic = has_mic;
    hud.mode = if (has_mic) mode else .prompt;
    hud.visible = true;
    layoutForMode(true);
    updateMicIcon();
    const app = objc.get(objc.cls("NSApplication"), "sharedApplication");
    if (hud.mode == .prompt) {
        objc.setBool(app, "activateIgnoringOtherApps:", true);
        objc.set(hud.win, "makeKeyAndOrderFront:", null);
        objc.set(hud.win, "makeFirstResponder:", hud.prompt_field);
    } else {
        objc.set(hud.win, "orderFrontRegardless", null);
    }
}

pub fn hide() void {
    if (!hud.ready) return;
    hud.visible = false;
    objc.set(hud.win, "orderOut:", null);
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
    layoutForMode(false);
    updateMicIcon();
    if (hud.mode == .prompt) {
        const app = objc.get(objc.cls("NSApplication"), "sharedApplication");
        objc.setBool(app, "activateIgnoringOtherApps:", true);
        objc.set(hud.win, "makeKeyAndOrderFront:", null);
        objc.set(hud.win, "makeFirstResponder:", hud.prompt_field);
    }
}

pub fn setState(vstate: VisualState, text: []const u8) void {
    hud.vstate = vstate;
    if (!hud.ready) return;
    if (text.len > 0) {
        objc.set(hud.status_lbl, "setStringValue:", objc.strSlice(text));
    }
    applyOrbColors(0);
}

pub fn setAudioLevel(rms: u32) void {
    if (!hud.ready or !hud.visible) return;
    hud.pulse_tick +%= 1;
    applyOrbColors(rms);
}

pub fn refreshBadge() void {
    if (!hud.ready) return;
    var buf: [48]u8 = undefined;
    const badge = prefs.load().badge(&buf);
    objc.set(hud.badge_btn, "setTitle:", objc.str(badge));
}

pub fn showBubble(text: []const u8, screen_x: ?f64, screen_y: ?f64) void {
    if (!hud.ready or !hud.visible) return;
    bubble.show(text, screen_x, screen_y);
}

pub fn hideBubble() void {
    bubble.hide();
}

// ------------------------------------------------------------------------------------------------ construction

fn canBecomeKey(_: Id, _: Id) callconv(.c) u8 {
    return 1;
}

fn registerClasses() bool {
    if (objc.cls("MoonwakeFloatPanel") == null) {
        const panel_cls = objc.objc_allocateClassPair(objc.cls("NSPanel"), "MoonwakeFloatPanel", 0) orelse return false;
        const add_bool: *const fn (Id, Id, *const fn (Id, Id) callconv(.c) u8, Z) callconv(.c) u8 = @ptrCast(&objc.class_addMethod);
        _ = add_bool(panel_cls, objc.sel("canBecomeKeyWindow"), canBecomeKey, "c@:");
        objc.objc_registerClassPair(panel_cls);
    }
    const act_cls = objc.objc_allocateClassPair(objc.cls("NSObject"), "MoonwakeHudActions", 0) orelse return false;
    const methods = [_]struct { name: Z, func: objc.Action }{
        .{ .name = "onSubmit:", .func = onSubmit },
        .{ .name = "onToggleMode:", .func = onToggleMode },
        .{ .name = "onToggleMic:", .func = onToggleMic },
        .{ .name = "onSettings:", .func = onSettings },
        .{ .name = "onStop:", .func = onStop },
    };
    for (methods) |m| {
        if (objc.class_addMethod(act_cls, objc.sel(m.name), m.func, "v@:@") == 0) return false;
    }
    objc.objc_registerClassPair(act_cls);
    hud.target = objc.get(act_cls, "new") orelse return false;
    return true;
}

fn createFloatingPanel(w: f64, h: f64) Id {
    const alloc = objc.get(objc.cls("MoonwakeFloatPanel"), "alloc") orelse return null;
    const init_fn: *const fn (Id, Id, cf.CGRect, usize, usize, u8) callconv(.c) Id = @ptrCast(&objc.objc_msgSend);
    const rect: cf.CGRect = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = w, .height = h } };
    const win = init_fn(alloc, objc.sel("initWithContentRect:styleMask:backing:defer:"), rect, objc.style_borderless | objc.style_nonactivating, 2, 0) orelse return null;
    objc.setBool(win, "setOpaque:", false);
    objc.set(win, "setBackgroundColor:", objc.get(objc.cls("NSColor"), "clearColor"));
    objc.setBool(win, "setHasShadow:", true);
    objc.setInt(win, "setLevel:", objc.level_floating);
    objc.setUInt(win, "setCollectionBehavior:", objc.collection_join_all_spaces | objc.collection_full_screen_aux);
    objc.setBool(win, "setMovableByWindowBackground:", true);
    objc.setBool(win, "setReleasedWhenClosed:", false);
    objc.setUInt(win, "setSharingType:", 0); // hidden from screen capture
    return win;
}

fn buildHudWindow() bool {
    const win = createFloatingPanel(480, 90) orelse return false;
    const root = objc.view("NSView", 0, 0, 480, 90) orelse return false;
    objc.setBool(root, "setWantsLayer:", true);
    objc.set(win, "setContentView:", root);

    // Luminous floating orb (top-center in voice mode, compact left dot in prompt mode)
    const halo = objc.view("NSView", 180, 48, 38, 38) orelse return false;
    objc.setBool(halo, "setWantsLayer:", true);
    if (objc.get(halo, "layer")) |l| objc.setF64(l, "setCornerRadius:", 19.0);
    objc.set(root, "addSubview:", halo);

    const core = objc.view("NSView", 187, 55, 24, 24) orelse return false;
    objc.setBool(core, "setWantsLayer:", true);
    if (objc.get(core, "layer")) |l| {
        objc.setF64(l, "setCornerRadius:", 12.0);
        objc.setF64(l, "setBorderWidth:", 1.2);
        objc.setLayerColor(l, "setBorderColor:", 0.85, 0.96, 1.0, 0.78);
    }
    objc.set(root, "addSubview:", core);

    // Frosted glass capsule
    const pill = objc.effectView(0, 0, 400, 44, objc.effect_material_hud, 22.0) orelse return false;
    if (objc.get(pill, "layer")) |l| {
        objc.setF64(l, "setBorderWidth:", 1.0);
        objc.setLayerColor(l, "setBorderColor:", 0.50, 0.84, 1.0, 0.55);
    }
    objc.set(root, "addSubview:", pill);

    const tint = objc.view("NSView", 0, 0, 400, 44) orelse return false;
    objc.setBool(tint, "setWantsLayer:", true);
    if (objc.get(tint, "layer")) |l| {
        objc.setLayerColor(l, "setBackgroundColor:", 0.24, 0.72, 0.96, 0.16);
        objc.setF64(l, "setCornerRadius:", 22.0);
    }
    objc.set(pill, "addSubview:", tint);

    const white = objc.colorRGBA(0.96, 0.98, 1.0, 0.96);
    const status = objc.label(18, 11, 198, 22, "Listening…", 13.5, 0.15, white) orelse return false;
    objc.setInt(status, "setLineBreakMode:", 4); // truncate tail
    objc.set(pill, "addSubview:", status);

    const field = objc.view("NSTextField", 44, 11, 232, 24) orelse return false;
    objc.setBool(field, "setBordered:", false);
    objc.setBool(field, "setDrawsBackground:", false);
    objc.setInt(field, "setFocusRingType:", 1); // NSFocusRingTypeNone
    objc.set(field, "setFont:", objc.font(13.5, 0.0));
    objc.set(field, "setTextColor:", white);
    objc.set(field, "setPlaceholderString:", objc.str("Ask Moonwake to control your Mac…"));
    objc.set(field, "setTarget:", hud.target);
    const set_act: *const fn (Id, Id, Id) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
    set_act(field, objc.sel("setAction:"), objc.sel("onSubmit:"));
    objc.set(pill, "addSubview:", field);

    // Model·Effort clickable pill badge
    const badge = objc.button(220, 10, 74, 24, "Sol · low", hud.target, "onSettings:") orelse return false;
    objc.setBool(badge, "setBordered:", false);
    objc.setBool(badge, "setWantsLayer:", true);
    objc.set(badge, "setFont:", objc.font(10.5, 0.2));
    if (objc.get(badge, "layer")) |l| {
        objc.setF64(l, "setCornerRadius:", 11.0);
        objc.setLayerColor(l, "setBackgroundColor:", 1.0, 1.0, 1.0, 0.14);
    }
    objc.set(pill, "addSubview:", badge);

    // Mode toggle button (keyboard / voice)
    const mode_btn = makeIconBtn(298, 8, 28, 28, "keyboard", "Switch between Voice and Floating Prompt", "onToggleMode:") orelse return false;
    objc.set(pill, "addSubview:", mode_btn);

    // Mic button
    const mic_btn = makeIconBtn(328, 8, 28, 28, "mic.fill", "Toggle microphone", "onToggleMic:") orelse return false;
    objc.set(pill, "addSubview:", mic_btn);

    // Stop button (black circle + crisp white square)
    const stop_btn = makeIconBtn(360, 7, 30, 30, "stop.fill", "Stop / Hide Moonwake", "onStop:") orelse return false;
    objc.setBool(stop_btn, "setWantsLayer:", true);
    objc.set(stop_btn, "setContentTintColor:", objc.colorRGBA(1.0, 1.0, 1.0, 0.98));
    if (objc.get(stop_btn, "layer")) |l| {
        objc.setF64(l, "setCornerRadius:", 15.0);
        objc.setLayerColor(l, "setBackgroundColor:", 0.06, 0.08, 0.12, 0.92);
    }
    objc.set(pill, "addSubview:", stop_btn);

    hud.win = win;
    hud.orb_halo = halo;
    hud.orb_core = core;
    hud.pill_bg = pill;
    hud.pill_tint = tint;
    hud.status_lbl = status;
    hud.prompt_field = field;
    hud.badge_btn = badge;
    hud.mode_btn = mode_btn;
    hud.mic_btn = mic_btn;
    hud.stop_btn = stop_btn;
    return true;
}

fn makeIconBtn(x: f64, y: f64, w: f64, h: f64, symbol: Z, tooltip: Z, action: Z) Id {
    const btn = objc.button(x, y, w, h, "", hud.target, action) orelse return null;
    objc.setBool(btn, "setBordered:", false);
    if (objc.sfSymbol(symbol, 13.0, 0.15)) |img| objc.set(btn, "setImage:", img);
    objc.set(btn, "setToolTip:", objc.str(tooltip));
    objc.set(btn, "setContentTintColor:", objc.colorRGBA(0.92, 0.97, 1.0, 0.92));
    return btn;
}

fn layoutForMode(reposition: bool) void {
    const vis = objc.mainScreenVisibleFrame();
    const is_prompt = hud.mode == .prompt;
    const w: f64 = if (is_prompt) 480 else 400;
    const h: f64 = if (is_prompt) 48 else 90;

    if (reposition) {
        var x = vis.origin.x + (vis.size.width - w) * 0.5;
        var y = vis.origin.y + vis.size.height - h - 18;
        if (is_prompt and !hud.has_mic) {
            // Auto-opened floating cursor prompt: anchor near the current pointer, clamped to screen.
            const mouse = objc.getPoint(objc.cls("NSEvent"), "mouseLocation");
            x = std.math.clamp(mouse.x - w * 0.5, vis.origin.x + 16, vis.origin.x + vis.size.width - w - 16);
            y = std.math.clamp(mouse.y - h - 18, vis.origin.y + 40, vis.origin.y + vis.size.height - h - 16);
        }
        objc.setWindowFrame(hud.win, .{ .origin = .{ .x = x, .y = y }, .size = .{ .width = w, .height = h } }, true);
    } else {
        const cur = objc.getRect(hud.win, "frame");
        const nx = cur.origin.x + (cur.size.width - w) * 0.5;
        const ny = cur.origin.y + (cur.size.height - h);
        objc.setWindowFrame(hud.win, .{ .origin = .{ .x = nx, .y = ny }, .size = .{ .width = w, .height = h } }, true);
    }

    if (is_prompt) {
        objc.setFrame(hud.pill_bg, .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = w, .height = 48 } });
        objc.setFrame(hud.pill_tint, .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = w, .height = 48 } });
        objc.setFrame(hud.orb_halo, .{ .origin = .{ .x = 10, .y = 10 }, .size = .{ .width = 28, .height = 28 } });
        objc.setFrame(hud.orb_core, .{ .origin = .{ .x = 15, .y = 15 }, .size = .{ .width = 18, .height = 18 } });
        if (objc.get(hud.orb_halo, "layer")) |l| objc.setF64(l, "setCornerRadius:", 14.0);
        if (objc.get(hud.orb_core, "layer")) |l| objc.setF64(l, "setCornerRadius:", 9.0);
        objc.setBool(hud.status_lbl, "setHidden:", true);
        objc.setBool(hud.prompt_field, "setHidden:", false);
        objc.setFrame(hud.prompt_field, .{ .origin = .{ .x = 46, .y = 12 }, .size = .{ .width = 250, .height = 24 } });
        objc.set(hud.prompt_field, "setPlaceholderString:", objc.str(if (hud.has_mic)
            "Ask Moonwake to control your Mac…"
        else
            "No mic — type a command & press Return"));
        objc.setFrame(hud.badge_btn, .{ .origin = .{ .x = 302, .y = 12 }, .size = .{ .width = 72, .height = 24 } });
        objc.setFrame(hud.mode_btn, .{ .origin = .{ .x = 378, .y = 10 }, .size = .{ .width = 28, .height = 28 } });
        objc.setFrame(hud.mic_btn, .{ .origin = .{ .x = 408, .y = 10 }, .size = .{ .width = 28, .height = 28 } });
        objc.setFrame(hud.stop_btn, .{ .origin = .{ .x = 440, .y = 9 }, .size = .{ .width = 30, .height = 30 } });
        if (objc.sfSymbol("waveform", 13.0, 0.15)) |img| objc.set(hud.mode_btn, "setImage:", img);
    } else {
        objc.setFrame(hud.pill_bg, .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = w, .height = 44 } });
        objc.setFrame(hud.pill_tint, .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = w, .height = 44 } });
        objc.setFrame(hud.orb_halo, .{ .origin = .{ .x = (w - 38) * 0.5, .y = 50 }, .size = .{ .width = 38, .height = 38 } });
        objc.setFrame(hud.orb_core, .{ .origin = .{ .x = (w - 24) * 0.5, .y = 57 }, .size = .{ .width = 24, .height = 24 } });
        if (objc.get(hud.orb_halo, "layer")) |l| objc.setF64(l, "setCornerRadius:", 19.0);
        if (objc.get(hud.orb_core, "layer")) |l| objc.setF64(l, "setCornerRadius:", 12.0);
        objc.setBool(hud.status_lbl, "setHidden:", false);
        objc.setBool(hud.prompt_field, "setHidden:", true);
        objc.setFrame(hud.status_lbl, .{ .origin = .{ .x = 18, .y = 11 }, .size = .{ .width = 198, .height = 22 } });
        objc.setFrame(hud.badge_btn, .{ .origin = .{ .x = 220, .y = 10 }, .size = .{ .width = 74, .height = 24 } });
        objc.setFrame(hud.mode_btn, .{ .origin = .{ .x = 298, .y = 8 }, .size = .{ .width = 28, .height = 28 } });
        objc.setFrame(hud.mic_btn, .{ .origin = .{ .x = 328, .y = 8 }, .size = .{ .width = 28, .height = 28 } });
        objc.setFrame(hud.stop_btn, .{ .origin = .{ .x = 360, .y = 7 }, .size = .{ .width = 30, .height = 30 } });
        if (objc.sfSymbol("keyboard", 13.0, 0.15)) |img| objc.set(hud.mode_btn, "setImage:", img);
    }
    applyOrbColors(0);
}

fn updateMicIcon() void {
    const sym: Z = if (hud.has_mic and hud.mode == .voice) "mic.fill" else "mic.slash.fill";
    if (objc.sfSymbol(sym, 13.0, 0.15)) |img| objc.set(hud.mic_btn, "setImage:", img);
    const tip: Z = if (!hud.has_mic)
        "No microphone detected — using floating prompt"
    else if (hud.mode == .voice)
        "Mute voice & switch to floating prompt"
    else
        "Enable native voice (gpt-live-transcribe)";
    objc.set(hud.mic_btn, "setToolTip:", objc.str(tip));
}

fn applyOrbColors(rms: u32) void {
    const energy = @min(@as(f64, @floatFromInt(rms)) / 4500.0, 1.0);
    const wave = 0.5 + 0.5 * @sin(@as(f64, @floatFromInt(hud.pulse_tick)) * 0.25);
    const halo_a = switch (hud.vstate) {
        .listening => 0.28 + 0.42 * energy + 0.08 * wave,
        .working => 0.30 + 0.25 * wave,
        .paused => 0.32,
        .err => 0.36,
        .idle => 0.20 + 0.08 * wave,
    };
    const rgb: [3]f64 = switch (hud.vstate) {
        .listening => .{ 0.24, 0.78, 1.0 },
        .working => .{ 0.38, 0.56, 1.0 },
        .paused => .{ 0.96, 0.70, 0.22 },
        .err => .{ 0.96, 0.34, 0.34 },
        .idle => .{ 0.34, 0.72, 0.96 },
    };
    if (objc.get(hud.orb_halo, "layer")) |l| {
        objc.setLayerColor(l, "setBackgroundColor:", rgb[0], rgb[1], rgb[2], halo_a);
    }
    if (objc.get(hud.orb_core, "layer")) |l| {
        objc.setLayerColor(l, "setBackgroundColor:", rgb[0], rgb[1], rgb[2], 0.92);
    }
}

// ------------------------------------------------------------------------------------------------ actions

fn onSubmit(_: Id, _: Id, _: Id) callconv(.c) void {
    const val = objc.get(hud.prompt_field, "stringValue") orelse return;
    var buf: [1024]u8 = undefined;
    const raw = cf.toUtf8(val, &buf);
    const text = std.mem.trim(u8, raw, " \t\r\n");
    if (text.len == 0) return;
    objc.set(hud.prompt_field, "setStringValue:", objc.str(""));
    if (hud.cbs) |cbs| cbs.on_submit(text);
}

fn onToggleMode(_: Id, _: Id, _: Id) callconv(.c) void {
    if (hud.cbs) |cbs| cbs.on_toggle_mode();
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
