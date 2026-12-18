//! Construction of the floating bar's window and views. Built once; `mac_float_hud.zig` owns the state and
//! behavior. Action selectors are sent to the caller's target object.
const cf = @import("cf.zig");
const objc = @import("mac_objc.zig");
const glass = @import("mac_glass.zig");

const Id = objc.Id;
const Z = objc.Z;

// Geometry in points (AppKit, bottom-left origin).
pub const bar_h: f64 = 44;
pub const bar_w: f64 = 300;
pub const bar_w_busy: f64 = 336; // room for the stop button
pub const drop_d: f64 = 30;
pub const drop_gap: f64 = 36; // window area below the bar that hosts the droplet
pub const win_h: f64 = bar_h + drop_gap;
pub const top_gap: f64 = 10;
pub const btn: f64 = 28;
const text_x: f64 = 20;

const mask_width: usize = 1 << 1; // NSViewWidthSizable
const mask_center_x: usize = (1 << 0) | (1 << 2); // NSViewMinXMargin | NSViewMaxXMargin

pub const Views = struct {
    win: Id,
    bar: glass.Surface,
    bar_tint: Id,
    drop: glass.Surface,
    drop_dot: Id,
    status_lbl: Id,
    prompt_field: Id,
    mic_btn: Id,
    stop_btn: Id,
    menu_badge: Id,
    menu_mode: Id,
};

pub fn dropY(out: bool) f64 {
    return if (out) 3 else drop_gap + (bar_h - drop_d) * 0.5;
}

fn canBecomeKey(_: Id, _: Id) callconv(.c) u8 {
    return 1;
}

/// The borderless panel class that may become key, so the prompt field accepts typing. Shared with the bubble.
pub fn registerPanelClass() bool {
    if (objc.cls("MoonwakeFloatPanel") != null) return true;
    const panel_cls = objc.objc_allocateClassPair(objc.cls("NSPanel"), "MoonwakeFloatPanel", 0) orelse return false;
    const add_bool: *const fn (Id, Id, *const fn (Id, Id) callconv(.c) u8, Z) callconv(.c) u8 = @ptrCast(&objc.class_addMethod);
    _ = add_bool(panel_cls, objc.sel("canBecomeKeyWindow"), canBecomeKey, "c@:");
    objc.objc_registerClassPair(panel_cls);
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
    objc.setUInt(win, "setCollectionBehavior:", objc.collection_join_all_spaces | objc.collection_full_screen_aux | objc.collection_ignores_cycle);
    objc.setBool(win, "setMovableByWindowBackground:", true);
    objc.setBool(win, "setHidesOnDeactivate:", false);
    objc.setBool(win, "setReleasedWhenClosed:", false);
    objc.setUInt(win, "setSharingType:", 0); // hidden from screen capture
    glass.useLightAppearance(win); // the tinted capsule reads as light glass in both system modes
    return win;
}

/// Builds the bar. `mic_img` is the initial microphone glyph.
pub fn build(target: Id, mic_img: Id) ?Views {
    const win = createFloatingPanel(bar_w, win_h) orelse return null;
    const merge = glass.mergeContainer(bar_w, win_h, 14) orelse return null;
    objc.set(win, "setContentView:", merge.root);

    // The droplet goes first so the bar draws over it while it is tucked inside.
    const drop = glass.make((bar_w - drop_d) * 0.5, dropY(false), drop_d, drop_d, drop_d * 0.5, objc.effect_material_hud) orelse return null;
    objc.setUInt(drop.root, "setAutoresizingMask:", mask_center_x);
    objc.setF64(drop.root, "setAlphaValue:", 0.0);
    objc.set(merge.content, "addSubview:", drop.root);
    const dot_host = objc.view("NSView", 0, 0, drop_d, drop_d) orelse return null;
    const host_layer = objc.get(objc.cls("CALayer"), "layer") orelse return null;
    objc.set(dot_host, "setLayer:", host_layer);
    objc.setBool(dot_host, "setWantsLayer:", true);
    const dot = glass.shapeLayer(drop_d * 0.5, drop_d * 0.5, 10) orelse return null;
    if (objc.get(glass.systemColor("controlAccentColor"), "CGColor")) |cg| objc.set(dot, "setBackgroundColor:", cg);
    objc.set(host_layer, "addSublayer:", dot);
    objc.set(drop.content, "addSubview:", dot_host);

    const bar = glass.make(0, drop_gap, bar_w, bar_h, bar_h * 0.5, objc.effect_material_hud) orelse return null;
    objc.setUInt(bar.root, "setAutoresizingMask:", mask_width);
    objc.set(merge.content, "addSubview:", bar.root);
    const tint = glass.tintFallback(bar, bar_h * 0.5);
    const content = bar.content;

    const ink = glass.systemColor("labelColor");
    const text_w = bar_w - text_x - btn - 16;
    const status = objc.label(text_x, 12, text_w, 20, "Listening…", 15.0, 0.0, ink) orelse return null;
    objc.setInt(status, "setLineBreakMode:", 4); // truncate tail
    objc.setUInt(status, "setAutoresizingMask:", mask_width);
    objc.set(content, "addSubview:", status);

    const field = objc.view("NSTextField", text_x, 11, text_w, 22) orelse return null;
    objc.setBool(field, "setBordered:", false);
    objc.setBool(field, "setDrawsBackground:", false);
    objc.setInt(field, "setFocusRingType:", 1); // NSFocusRingTypeNone
    objc.set(field, "setFont:", objc.font(15.0, 0.0));
    objc.set(field, "setTextColor:", ink);
    objc.set(field, "setPlaceholderString:", objc.str("Control computer"));
    objc.set(field, "setTarget:", target);
    objc.setUInt(field, "setAutoresizingMask:", mask_width);
    if (objc.get(field, "cell")) |cell| objc.setBool(cell, "setUsesSingleLineMode:", true);
    const set_act: *const fn (Id, Id, Id) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
    set_act(field, objc.sel("setAction:"), objc.sel("onSubmit:"));
    objc.set(content, "addSubview:", field);

    const mic = objc.button(bar_w - btn - 10, 8, btn, btn, "", target, "onToggleMic:") orelse return null;
    objc.setBool(mic, "setBordered:", false);
    if (mic_img != null) objc.set(mic, "setImage:", mic_img);
    objc.set(mic, "setContentTintColor:", ink);
    objc.set(mic, "setAccessibilityLabel:", objc.str("Microphone"));
    objc.set(content, "addSubview:", mic);

    // Stop: a solid dark disc with a white square, shown only while a task runs.
    const stop = objc.button(bar_w_busy - btn - 8, 8, btn, btn, "", target, "onStop:") orelse return null;
    objc.setBool(stop, "setBordered:", false);
    objc.setBool(stop, "setWantsLayer:", true);
    if (objc.sfSymbol("stop.fill", 11.0, 0.3)) |img| objc.set(stop, "setImage:", img);
    objc.set(stop, "setContentTintColor:", objc.colorRGBA(1, 1, 1, 1));
    if (objc.get(stop, "layer")) |l| {
        objc.setF64(l, "setCornerRadius:", btn * 0.5);
        objc.setLayerColor(l, "setBackgroundColor:", 0.0, 0.0, 0.0, 0.92);
    }
    objc.set(stop, "setToolTip:", objc.str("Stop (Esc)"));
    objc.set(stop, "setAccessibilityLabel:", objc.str("Stop task"));
    objc.setBool(stop, "setHidden:", true);
    objc.set(content, "addSubview:", stop);

    // Esc always answers: it stops a running task, otherwise it hides the bar. A zero-size button keeps the key
    // equivalent alive while the visible stop button is hidden.
    const esc = objc.button(0, 0, 0, 0, "", target, "onStop:") orelse return null;
    objc.setBool(esc, "setBordered:", false);
    objc.set(esc, "setKeyEquivalent:", objc.str("\x1b"));
    objc.set(content, "addSubview:", esc);

    const menu = buildMenu(content, target) orelse return null;
    return .{
        .win = win,
        .bar = bar,
        .bar_tint = tint,
        .drop = drop,
        .drop_dot = dot,
        .status_lbl = status,
        .prompt_field = field,
        .mic_btn = mic,
        .stop_btn = stop,
        .menu_badge = menu.badge,
        .menu_mode = menu.mode,
    };
}

/// Secondary actions live in the capsule's context menu, keeping the bar itself to text and microphone.
fn buildMenu(content: Id, target: Id) ?struct { badge: Id, mode: Id } {
    const menu = objc.get(objc.cls("NSMenu"), "new") orelse return null;
    objc.setBool(menu, "setAutoenablesItems:", false);
    const badge = objc.menuItem(menu, "Model", "onSettings:", "") orelse return null;
    objc.set(badge, "setTarget:", target);
    const settings = objc.menuItem(menu, "Settings…", "onSettings:", ",") orelse return null;
    objc.set(settings, "setTarget:", target);
    const mode = objc.menuItem(menu, "Type Instead", "onToggleMic:", "") orelse return null;
    objc.set(mode, "setTarget:", target);
    objc.set(menu, "addItem:", objc.get(objc.cls("NSMenuItem"), "separatorItem"));
    const hide_item = objc.menuItem(menu, "Hide Moonwake", "onStop:", "") orelse return null;
    objc.set(hide_item, "setTarget:", target);
    objc.set(content, "setMenu:", menu);
    return .{ .badge = badge, .mode = mode };
}
