//! Construction of the floating bar's window and views. Built once; `mac_float_hud.zig` owns the state and
//! behavior. Action selectors are sent to the caller's target object.
const cf = @import("cf.zig");
const objc = @import("mac_objc.zig");
const glass = @import("mac_glass.zig");
const model = @import("mac_hud_model.zig");

const Id = objc.Id;
const Z = objc.Z;

// Geometry in points (AppKit, bottom-left origin), shared with mac_hud_model.zig.
pub const bar_h: f64 = model.bar_h;
pub const bar_w: f64 = model.bar_w;
pub const bar_w_busy: f64 = model.bar_w_busy;
pub const drop_d: f64 = model.drop_d;
pub const drop_gap: f64 = model.drop_gap;
pub const win_h: f64 = model.win_h;
pub const top_gap: f64 = model.top_gap;
pub const btn: f64 = model.btn_size;

const mask_width: usize = 1 << 1; // NSViewWidthSizable
const mask_fill: usize = (1 << 1) | (1 << 4); // NSViewWidthSizable | NSViewHeightSizable
const mask_center_x: usize = (1 << 0) | (1 << 2); // NSViewMinXMargin | NSViewMaxXMargin

pub const Views = struct {
    win: Id,
    bar: glass.Surface,
    bar_tint: Id,
    drop: glass.Surface,
    drop_spinner: Id,
    prompt_field: Id,
    mic_btn: Id,
    stop_btn: Id,
    menu_badge: Id,
    menu_mode: Id,
    menu_stop: Id,
};

pub fn dropY(out: bool) f64 {
    return if (out) 3 else drop_gap + (bar_h - drop_d) * 0.5;
}

fn canBecomeKey(_: Id, _: Id) callconv(.c) u8 {
    return 1;
}

/// Custom root view hitTest: clicks in the transparent drop_gap below the bar pass through to underlying apps.
fn rootHitTest(self: Id, _: Id, pt: cf.CGPoint) callconv(.c) Id {
    const bounds = objc.getRect(self, "bounds");
    // hitTest: receives the point in the superview's coordinates; test the bar in this view's own coordinates.
    const convert: *const fn (Id, Id, cf.CGPoint, Id) callconv(.c) cf.CGPoint = @ptrCast(&objc.objc_msgSend);
    const local = convert(self, objc.sel("convertPoint:fromView:"), pt, objc.get(self, "superview"));
    if (!model.pointInBar(local.x, local.y, bounds.size.width)) return null;
    const Super = extern struct { receiver: Id, super_class: Id };
    var sup: Super = .{ .receiver = self, .super_class = objc.cls("NSView") };
    const send_super: *const fn (*Super, Id, cf.CGPoint) callconv(.c) Id = @ptrCast(&objc_msgSendSuper);
    return send_super(&sup, objc.sel("hitTest:"), pt);
}

extern "c" fn objc_msgSendSuper(super: *anyopaque, sel: Id, ...) Id;

/// The borderless panel class that may become key, so the prompt field accepts typing. Shared with the bubble.
pub fn registerPanelClass() bool {
    if (objc.cls("MoonwakeFloatPanel") == null) {
        const panel_cls = objc.objc_allocateClassPair(objc.cls("NSPanel"), "MoonwakeFloatPanel", 0) orelse return false;
        const add_bool: *const fn (Id, Id, *const fn (Id, Id) callconv(.c) u8, Z) callconv(.c) u8 = @ptrCast(&objc.class_addMethod);
        _ = add_bool(panel_cls, objc.sel("canBecomeKeyWindow"), canBecomeKey, "c@:");
        objc.objc_registerClassPair(panel_cls);
    }
    if (objc.cls("MoonwakeHudRootView") == null) {
        const root_cls = objc.objc_allocateClassPair(objc.cls("NSView"), "MoonwakeHudRootView", 0) orelse return false;
        const add_hit: *const fn (Id, Id, *const fn (Id, Id, cf.CGPoint) callconv(.c) Id, Z) callconv(.c) u8 = @ptrCast(&objc.class_addMethod);
        _ = add_hit(root_cls, objc.sel("hitTest:"), rootHitTest, "@@:{CGPoint=dd}");
        objc.objc_registerClassPair(root_cls);
    }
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
    return win;
}

/// Builds the bar. `mic_img` is the initial microphone glyph.
pub fn build(target: Id, mic_img: Id) ?Views {
    const win = createFloatingPanel(bar_w, win_h) orelse return null;
    const root_view = objc.view("MoonwakeHudRootView", 0, 0, bar_w, win_h) orelse return null;
    objc.set(root_view, "setAccessibilityLabel:", objc.str("AETHER Moonwake"));
    objc.set(win, "setContentView:", root_view);

    const merge = glass.mergeContainer(bar_w, win_h, 14) orelse return null;
    objc.setUInt(merge.root, "setAutoresizingMask:", mask_fill);
    objc.set(root_view, "addSubview:", merge.root);

    // The droplet goes first so the bar draws over it while it is tucked inside.
    const drop = glass.make((bar_w - drop_d) * 0.5, dropY(false), drop_d, drop_d, drop_d * 0.5, objc.effect_material_hud) orelse return null;
    objc.setUInt(drop.root, "setAutoresizingMask:", mask_center_x);
    objc.setF64(drop.root, "setAlphaValue:", 0.0);
    objc.set(merge.content, "addSubview:", drop.root);
    const spin_d: f64 = 16;
    const spinner = objc.view("NSProgressIndicator", (drop_d - spin_d) * 0.5, (drop_d - spin_d) * 0.5, spin_d, spin_d) orelse return null;
    objc.setUInt(spinner, "setStyle:", 1); // NSProgressIndicatorStyleSpinning
    objc.setUInt(spinner, "setControlSize:", 1); // small
    objc.setBool(spinner, "setDisplayedWhenStopped:", false);
    objc.set(drop.content, "addSubview:", spinner);

    const bar = glass.make(0, drop_gap, bar_w, bar_h, bar_h * 0.5, objc.effect_material_hud) orelse return null;
    objc.setUInt(bar.root, "setAutoresizingMask:", mask_width);
    objc.set(merge.content, "addSubview:", bar.root);
    const tint = glass.tintFallback(bar, bar_h * 0.5);
    const content = bar.content;

    const frames = model.layoutControls(false);
    const ink = glass.systemColor("labelColor");
    // Exact frame is managed by placeControls (no NSViewWidthSizable overlap with mic_btn).
    const field = objc.view("NSTextField", frames.prompt.x, frames.prompt.y, frames.prompt.w, frames.prompt.h) orelse return null;
    objc.setBool(field, "setBordered:", false);
    objc.setBool(field, "setDrawsBackground:", false);
    objc.setInt(field, "setFocusRingType:", 1); // NSFocusRingTypeNone
    objc.set(field, "setFont:", objc.font(15.0, 0.0));
    objc.set(field, "setTextColor:", ink);
    objc.set(field, "setPlaceholderString:", objc.str("Control computer"));
    objc.set(field, "setAccessibilityLabel:", objc.str("Moonwake command"));
    objc.set(field, "setTarget:", target);
    if (objc.get(field, "cell")) |cell| objc.setBool(cell, "setUsesSingleLineMode:", true);
    const set_act: *const fn (Id, Id, Id) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
    set_act(field, objc.sel("setAction:"), objc.sel("onSubmit:"));
    objc.set(content, "addSubview:", field);

    // Accessory buttons inside the field are plain symbols, as in system search fields.
    const mic = glass.symbolButton(frames.mic.x, frames.mic.y, frames.mic.w, mic_img, target, "onToggleMic:") orelse return null;
    objc.set(mic, "setAccessibilityLabel:", objc.str("Microphone"));
    objc.set(content, "addSubview:", mic);

    // Stop: shown whenever cancellation is possible (working, paused, awaiting confirmation).
    const stop = glass.symbolButton(frames.stop.x, frames.stop.y, frames.stop.w, objc.sfSymbol("stop.circle.fill", 22.0, 0.23), target, "onStop:") orelse return null;
    objc.set(stop, "setContentTintColor:", glass.systemColor("labelColor"));
    objc.set(stop, "setToolTip:", objc.str("Stop (Esc)"));
    objc.set(stop, "setAccessibilityLabel:", objc.str("Stop task"));
    objc.setBool(stop, "setHidden:", true);
    objc.set(content, "addSubview:", stop);

    // Esc always answers: stops a cancellable task, otherwise hides the bar.
    const esc = objc.button(0, 0, 0, 0, "", target, "onStop:") orelse return null;
    objc.setBool(esc, "setBordered:", false);
    objc.set(esc, "setKeyEquivalent:", objc.str("\x1b"));
    objc.setBool(esc, "setAccessibilityElement:", false);
    objc.set(content, "addSubview:", esc);

    const menu = buildMenu(content, target) orelse return null;
    return .{
        .win = win,
        .bar = bar,
        .bar_tint = tint,
        .drop = drop,
        .drop_spinner = spinner,
        .prompt_field = field,
        .mic_btn = mic,
        .stop_btn = stop,
        .menu_badge = menu.badge,
        .menu_mode = menu.mode,
        .menu_stop = menu.stop,
    };
}

/// Secondary actions live in the capsule's context menu. Stop and Hide are separate actions.
fn buildMenu(content: Id, target: Id) ?struct { badge: Id, mode: Id, stop: Id } {
    const menu = objc.get(objc.cls("NSMenu"), "new") orelse return null;
    objc.setBool(menu, "setAutoenablesItems:", false);
    const badge = objc.menuItem(menu, "Model", "onSettings:", "") orelse return null;
    objc.set(badge, "setTarget:", target);
    const settings = objc.menuItem(menu, "Settings…", "onSettings:", ",") orelse return null;
    objc.set(settings, "setTarget:", target);
    const mode = objc.menuItem(menu, "Type Instead", "onToggleMic:", "") orelse return null;
    objc.set(mode, "setTarget:", target);
    objc.set(menu, "addItem:", objc.get(objc.cls("NSMenuItem"), "separatorItem"));
    const stop_item = objc.menuItem(menu, "Stop Task", "onStop:", "") orelse return null;
    objc.set(stop_item, "setTarget:", target);
    objc.setBool(stop_item, "setEnabled:", false);
    const hide_item = objc.menuItem(menu, "Hide Moonwake", "onHide:", "") orelse return null;
    objc.set(hide_item, "setTarget:", target);
    objc.set(content, "setMenu:", menu);
    return .{ .badge = badge, .mode = mode, .stop = stop_item };
}
