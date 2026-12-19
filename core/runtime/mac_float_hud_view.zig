//! Construction of the floating bar's window and views. Built once; `mac_float_hud_render.zig` places and shows
//! them and `mac_float_hud_actions.zig` handles their actions. Every view sits on a canvas of fixed size pinned
//! to the window's top edge, so growing the window only reveals more canvas and the header never moves.
const cf = @import("cf.zig");
const objc = @import("mac_objc.zig");
const glass = @import("mac_glass.zig");
const layout = @import("mac_hud_layout.zig");
const wave = @import("mac_hud_wave.zig");

const Id = objc.Id;
const Z = objc.Z;

const mask_top_pinned: usize = 1 << 3; // NSViewMinYMargin: the distance to the top edge never changes

pub const Images = struct {
    moon: Id = null,
    pause_c: Id = null,
    shield: Id = null,
    check: Id = null,
    warn: Id = null,
    fail: Id = null,
    stop_c: Id = null,
    mic_on: Id = null,
    mic_off: Id = null,
    mic_none: Id = null,
    send: Id = null,
    stop: Id = null,
    pause: Id = null,
    play: Id = null,
    down: Id = null,
    up: Id = null,
    close: Id = null,
};

pub const Views = struct {
    win: Id,
    surface: glass.Surface,
    canvas: Id,
    glyph: Id,
    spinner: Id,
    title: Id,
    detail: Id,
    field: Id,
    wave_view: Id,
    bars: [wave.bars]Id,
    mic: Id,
    stop: Id,
    pause: Id,
    disclosure: Id,
    dismiss: Id,
    action: Id,
    rule: Id,
    body: Id,
    act_head: Id,
    act_text: Id,
    deny: Id,
    allow: Id,
    ret: Id,
    menu_badge: Id,
    menu_settings: Id,
    menu_mode: Id,
    menu_stop: Id,
    menu_hide: Id,
};

fn canBecomeKey(_: Id, _: Id) callconv(.c) u8 {
    return 1;
}

/// The borderless panel class that may become key, so the field accepts typing without activating the app.
pub fn registerPanelClass() bool {
    if (objc.cls("MoonwakeFloatPanel") != null) return true;
    const panel_cls = objc.objc_allocateClassPair(objc.cls("NSPanel"), "MoonwakeFloatPanel", 0) orelse return false;
    const add_bool: *const fn (Id, Id, *const fn (Id, Id) callconv(.c) u8, Z) callconv(.c) u8 = @ptrCast(&objc.class_addMethod);
    _ = add_bool(panel_cls, objc.sel("canBecomeKeyWindow"), canBecomeKey, "c@:");
    objc.objc_registerClassPair(panel_cls);
    return true;
}

fn createPanel() Id {
    const alloc = objc.get(objc.cls("MoonwakeFloatPanel"), "alloc") orelse return null;
    const init_fn: *const fn (Id, Id, cf.CGRect, usize, usize, u8) callconv(.c) Id = @ptrCast(&objc.objc_msgSend);
    const rect: cf.CGRect = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = layout.width, .height = layout.row_h } };
    const win = init_fn(alloc, objc.sel("initWithContentRect:styleMask:backing:defer:"), rect, objc.style_borderless | objc.style_nonactivating, 2, 0) orelse return null;
    objc.setBool(win, "setOpaque:", false);
    objc.set(win, "setBackgroundColor:", objc.get(objc.cls("NSColor"), "clearColor"));
    objc.setBool(win, "setHasShadow:", false);
    objc.setInt(win, "setLevel:", objc.level_floating);
    objc.setUInt(win, "setCollectionBehavior:", objc.collection_join_all_spaces | objc.collection_full_screen_aux | objc.collection_ignores_cycle);
    objc.setBool(win, "setMovableByWindowBackground:", true);
    objc.setBool(win, "setHidesOnDeactivate:", false);
    objc.setBool(win, "setReleasedWhenClosed:", false);
    objc.setUInt(win, "setSharingType:", 0); // hidden from screen capture
    return win;
}

fn text(label: Id, color: Z, lines: isize) void {
    objc.set(label, "setTextColor:", glass.systemColor(color));
    objc.setInt(label, "setMaximumNumberOfLines:", lines);
    objc.setInt(label, "setLineBreakMode:", if (lines == 1) 4 else 0); // truncating tail, or word wrapping
    if (lines != 1) {
        if (objc.get(label, "cell")) |cell| objc.setBool(cell, "setWraps:", true);
    }
}

fn buildWave(parent: Id, bars: *[wave.bars]Id) ?Id {
    const w = objc.view("NSView", 0, 0, 44, 20) orelse return null;
    objc.setBool(w, "setWantsLayer:", true);
    objc.setBool(w, "setAccessibilityElement:", false);
    const root = objc.get(w, "layer") orelse return null;
    for (bars) |*b| {
        const l = objc.get(objc.cls("CALayer"), "layer") orelse return null;
        objc.setF64(l, "setCornerRadius:", 1.5);
        objc.set(root, "addSublayer:", l);
        b.* = l;
    }
    objc.set(parent, "addSubview:", w);
    return w;
}

fn button(parent: Id, img: Id, target: Id, action: Z, label: Z) ?Id {
    const b = glass.symbolButton(0, 0, layout.ctl, img, target, action) orelse return null;
    objc.set(b, "setAccessibilityLabel:", objc.str(label));
    objc.set(parent, "addSubview:", b);
    return b;
}

/// Builds the bar. `target` receives every action; `images` are the retained SF Symbols.
pub fn build(target: Id, img: Images, font_prompt: f64) ?Views {
    const win = createPanel() orelse return null;
    const surface = glass.make(0, 0, layout.width, layout.row_h, layout.radius, objc.effect_material_hud) orelse return null;
    objc.set(win, "setContentView:", surface.root);
    // Liquid Glass draws its own depth; the blur fallback needs the window shadow to lift off the desktop.
    objc.setBool(win, "setHasShadow:", !surface.liquid);
    objc.set(surface.root, "setAccessibilityLabel:", objc.str("AETHER Moonwake"));

    const canvas = objc.view("NSView", 0, layout.row_h - layout.max_height, layout.width, layout.max_height) orelse return null;
    objc.setUInt(canvas, "setAutoresizingMask:", mask_top_pinned);
    objc.setBool(canvas, "setWantsLayer:", true);
    objc.set(surface.content, "addSubview:", canvas);

    const glyph = objc.view("NSImageView", 0, 0, layout.glyph_w, layout.ctl) orelse return null;
    objc.setBool(glyph, "setAccessibilityElement:", false);
    objc.set(canvas, "addSubview:", glyph);
    const spinner = objc.view("NSProgressIndicator", 0, 0, 16, 16) orelse return null;
    objc.setUInt(spinner, "setStyle:", 1); // NSProgressIndicatorStyleSpinning
    objc.setUInt(spinner, "setControlSize:", 1); // small
    objc.setBool(spinner, "setDisplayedWhenStopped:", false);
    objc.set(canvas, "addSubview:", spinner);

    const title = objc.label(0, 0, 100, 18, "", 13.0, 0.3, null) orelse return null;
    text(title, "labelColor", 1);
    objc.set(canvas, "addSubview:", title);
    const detail = objc.label(0, 0, 100, 16, "", 12.0, 0.0, null) orelse return null;
    text(detail, "secondaryLabelColor", 1);
    objc.set(canvas, "addSubview:", detail);

    const field = objc.view("NSTextField", 0, 0, 100, 22) orelse return null;
    objc.setBool(field, "setBordered:", false);
    objc.setBool(field, "setDrawsBackground:", false);
    objc.setInt(field, "setFocusRingType:", 1); // none: the bar itself is the focus surface
    objc.set(field, "setFont:", objc.font(font_prompt, 0.0));
    objc.set(field, "setTextColor:", glass.systemColor("labelColor"));
    objc.set(field, "setTarget:", target);
    if (objc.get(field, "cell")) |cell| objc.setBool(cell, "setUsesSingleLineMode:", true);
    const set_act: *const fn (Id, Id, Id) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
    set_act(field, objc.sel("setAction:"), objc.sel("onSubmit:"));
    objc.set(canvas, "addSubview:", field);

    var bars: [wave.bars]Id = undefined;
    const wave_view = buildWave(canvas, &bars) orelse return null;
    const mic = button(canvas, img.mic_on, target, "onMicOrSend:", "Microphone") orelse return null;
    const stop = button(canvas, img.stop, target, "onStop:", "Stop") orelse return null;
    objc.set(stop, "setContentTintColor:", glass.systemColor("systemRedColor"));
    const pause = button(canvas, img.pause, target, "onPauseResume:", "Pause") orelse return null;
    const disclosure = button(canvas, img.down, target, "onDisclosure:", "Activity") orelse return null;
    const dismiss = button(canvas, img.close, target, "onDismiss:", "Dismiss") orelse return null;
    const action = glass.textButton(0, 0, layout.ctl, "", target, "onAction:", false) orelse return null;
    objc.set(canvas, "addSubview:", action);

    const rule = objc.view("NSBox", 0, 0, layout.width, 1) orelse return null;
    objc.setUInt(rule, "setBoxType:", 2); // NSBoxSeparator
    objc.setBool(rule, "setAccessibilityElement:", false);
    objc.set(canvas, "addSubview:", rule);
    const body = objc.label(0, 0, layout.body_w, 40, "", 13.0, 0.0, null) orelse return null;
    text(body, "labelColor", 0);
    objc.setBool(body, "setSelectable:", true);
    objc.set(canvas, "addSubview:", body);
    const act_head = objc.label(0, 0, layout.body_w, layout.line_h, "", 11.0, 0.3, null) orelse return null;
    text(act_head, "tertiaryLabelColor", 1);
    objc.set(canvas, "addSubview:", act_head);
    const act_text = objc.label(0, 0, layout.body_w, 60, "", 12.0, 0.0, null) orelse return null;
    text(act_text, "secondaryLabelColor", 0);
    objc.setBool(act_text, "setSelectable:", true);
    objc.set(canvas, "addSubview:", act_text);

    const deny = glass.textButton(0, 0, layout.ctl, "", target, "onDeny:", false) orelse return null;
    const allow = glass.textButton(0, 0, layout.ctl, "", target, "onAllow:", true) orelse return null;
    objc.set(canvas, "addSubview:", deny);
    objc.set(canvas, "addSubview:", allow);

    // Zero-size key-equivalent buttons: Esc stops or hides; Return answers a confirmation with Deny only.
    const esc = objc.button(0, 0, 0, 0, "", target, "onStop:") orelse return null;
    objc.setBool(esc, "setBordered:", false);
    objc.set(esc, "setKeyEquivalent:", objc.str("\x1b"));
    objc.setBool(esc, "setAccessibilityElement:", false);
    objc.set(canvas, "addSubview:", esc);
    const ret = objc.button(0, 0, 0, 0, "", target, "onDeny:") orelse return null;
    objc.setBool(ret, "setBordered:", false);
    objc.setBool(ret, "setEnabled:", false);
    objc.set(ret, "setKeyEquivalent:", objc.str("\r"));
    objc.setBool(ret, "setAccessibilityElement:", false);
    objc.set(canvas, "addSubview:", ret);

    const menu = buildMenu(surface.content, target) orelse return null;
    return .{
        .win = win,
        .surface = surface,
        .canvas = canvas,
        .glyph = glyph,
        .spinner = spinner,
        .title = title,
        .detail = detail,
        .field = field,
        .wave_view = wave_view,
        .bars = bars,
        .mic = mic,
        .stop = stop,
        .pause = pause,
        .disclosure = disclosure,
        .dismiss = dismiss,
        .action = action,
        .rule = rule,
        .body = body,
        .act_head = act_head,
        .act_text = act_text,
        .deny = deny,
        .allow = allow,
        .ret = ret,
        .menu_badge = menu.badge,
        .menu_settings = menu.settings,
        .menu_mode = menu.mode,
        .menu_stop = menu.stop,
        .menu_hide = menu.hide,
    };
}

const MenuItems = struct { badge: Id, settings: Id, mode: Id, stop: Id, hide: Id };

/// Secondary actions live in the surface's context menu (titles are localized by the caller after build).
fn buildMenu(content: Id, target: Id) ?MenuItems {
    const menu = objc.get(objc.cls("NSMenu"), "new") orelse return null;
    objc.setBool(menu, "setAutoenablesItems:", false);
    const badge = objc.menuItem(menu, "Model", "onSettings:", "") orelse return null;
    const settings = objc.menuItem(menu, "Settings", "onSettings:", ",") orelse return null;
    const mode = objc.menuItem(menu, "Type Instead", "onToggleMic:", "") orelse return null;
    objc.set(menu, "addItem:", objc.get(objc.cls("NSMenuItem"), "separatorItem"));
    const stop_item = objc.menuItem(menu, "Stop Task", "onStop:", "") orelse return null;
    const hide_item = objc.menuItem(menu, "Hide Moonwake", "onHide:", "") orelse return null;
    for ([_]Id{ badge, settings, mode, stop_item, hide_item }) |item| objc.set(item, "setTarget:", target);
    objc.setBool(stop_item, "setEnabled:", false);
    objc.set(content, "setMenu:", menu);
    return .{ .badge = badge, .settings = settings, .mode = mode, .stop = stop_item, .hide = hide_item };
}
