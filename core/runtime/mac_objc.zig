//! Minimal Objective-C / AppKit / CoreAnimation runtime helpers for macOS UI modules.
const std = @import("std");
const cf = @import("cf.zig");

pub const Id = ?*anyopaque;
pub const Z = [*:0]const u8;
pub const Action = *const fn (Id, Id, Id) callconv(.c) void;

pub extern "c" fn dlopen(path: Z, flags: c_int) Id;
pub extern "c" fn objc_getClass(name: Z) Id;
pub extern "c" fn sel_registerName(name: Z) Id;
pub extern "c" fn objc_msgSend() void;
pub extern "c" fn objc_autoreleasePoolPush() Id;
pub extern "c" fn objc_autoreleasePoolPop(pool: Id) void;
pub extern "c" fn objc_allocateClassPair(base: Id, name: Z, extra: usize) Id;
pub extern "c" fn objc_registerClassPair(cls_id: Id) void;
pub extern "c" fn objc_disposeClassPair(cls_id: Id) void;
pub extern "c" fn class_addMethod(cls_id: Id, sel_id: Id, action: Action, types: Z) u8;

// Thin SDK-compiled Objective-C adapter (mac_pal_appkit.m / mac_pal_appkit.h).
pub extern "c" fn mw_window_order_front_regardless(win: Id) void;
pub extern "c" fn mw_window_frame(win: Id) cf.CGRect;
pub extern "c" fn mw_window_set_frame(win: Id, rect: cf.CGRect, display: bool) void;
pub extern "c" fn mw_view_frame(view: Id) cf.CGRect;
pub extern "c" fn mw_view_set_frame(view: Id, rect: cf.CGRect) void;
pub extern "c" fn mw_view_scroll_point(view: Id, point: cf.CGPoint) void;
pub extern "c" fn mw_screen_frame(screen: Id) cf.CGRect;
pub extern "c" fn mw_screen_visible_frame(screen: Id) cf.CGRect;
pub extern "c" fn mw_object_rect(obj: Id, sel_id: Id) cf.CGRect;
pub extern "c" fn mw_event_mouse_location() cf.CGPoint;
pub extern "c" fn mw_cell_size_for_bounds(cell: Id, bounds: cf.CGRect) cf.CGSize;
pub extern "c" fn mw_anim_begin_group(duration_s: f64) void;
pub extern "c" fn mw_anim_end_group() void;
pub extern "c" fn mw_object_perform_after_delay(target: Id, sel_id: Id, delay_s: f64) void;
pub extern "c" fn mw_object_cancel_perform(target: Id, sel_id: Id) void;
pub extern "c" fn mw_app_activate(app: Id) void;
pub extern "c" fn mw_glass_class_available() bool;
pub extern "c" fn mw_glass_make(x: f64, y: f64, w: f64, h: f64, radius: f64, out_root: *Id, out_content: *Id) bool;
pub extern "c" fn mw_glass_style_button(btn: Id, prominent: bool) void;
pub extern "c" fn mw_layer_add_fade(layer: Id, duration_s: f64, key: Z) void;
pub extern "c" fn mw_image_view_add_bounce(image_view: Id) void;
pub extern "c" fn mw_attributed_string_create(utf8: [*]const u8, len: usize, color: Id, font_obj: Id, paragraph_style: Id) Id;
pub extern "c" fn mw_register_float_panel_class() Id;
pub const DoCommandCb = *const fn (control: Id, text_view: Id, cmd_sel: Id) callconv(.c) u8;
pub extern "c" fn mw_class_add_do_command(cls_id: Id, cb: DoCommandCb) bool;

pub const style_borderless: usize = 0;
pub const style_titled: usize = 1 << 0;
pub const style_closable: usize = 1 << 1;
pub const style_nonactivating: usize = 1 << 7;
pub const style_hud: usize = 1 << 13;

pub const level_floating: isize = 3;
pub const level_status: isize = 25;

pub const collection_join_all_spaces: usize = 1 << 0;
pub const collection_stationary: usize = 1 << 4;
pub const collection_ignores_cycle: usize = 1 << 6;
pub const collection_full_screen_aux: usize = 1 << 8;

pub const effect_material_hud: isize = 13;
pub const effect_material_popover: isize = 6;
pub const effect_blending_behind: isize = 0;
pub const effect_state_active: isize = 1;

pub fn loadAppKit() bool {
    const rtld_now = 2;
    return dlopen("/System/Library/Frameworks/AppKit.framework/AppKit", rtld_now) != null;
}

pub fn cls(name: Z) Id {
    return objc_getClass(name);
}

pub fn sel(name: Z) Id {
    return sel_registerName(name);
}

pub fn get(obj: Id, selector: Z) Id {
    const send: *const fn (Id, Id) callconv(.c) Id = @ptrCast(&objc_msgSend);
    return send(obj, sel(selector));
}

pub fn set(obj: Id, selector: Z, value: Id) void {
    const send: *const fn (Id, Id, Id) callconv(.c) void = @ptrCast(&objc_msgSend);
    send(obj, sel(selector), value);
}

pub fn invoke(obj: Id, selector: Z) void {
    const send: *const fn (Id, Id) callconv(.c) void = @ptrCast(&objc_msgSend);
    send(obj, sel(selector));
}

pub fn setBool(obj: Id, selector: Z, value: bool) void {
    const send: *const fn (Id, Id, u8) callconv(.c) void = @ptrCast(&objc_msgSend);
    send(obj, sel(selector), if (value) 1 else 0);
}

pub fn setInt(obj: Id, selector: Z, value: isize) void {
    const send: *const fn (Id, Id, isize) callconv(.c) void = @ptrCast(&objc_msgSend);
    send(obj, sel(selector), value);
}

pub fn setUInt(obj: Id, selector: Z, value: usize) void {
    const send: *const fn (Id, Id, usize) callconv(.c) void = @ptrCast(&objc_msgSend);
    send(obj, sel(selector), value);
}

pub fn setF64(obj: Id, selector: Z, value: f64) void {
    const send: *const fn (Id, Id, f64) callconv(.c) void = @ptrCast(&objc_msgSend);
    send(obj, sel(selector), value);
}

pub fn setF32(obj: Id, selector: Z, value: f32) void {
    const send: *const fn (Id, Id, f32) callconv(.c) void = @ptrCast(&objc_msgSend);
    send(obj, sel(selector), value);
}

pub fn getInt(obj: Id, selector: Z) isize {
    const send: *const fn (Id, Id) callconv(.c) isize = @ptrCast(&objc_msgSend);
    return send(obj, sel(selector));
}

pub fn getBool(obj: Id, selector: Z) bool {
    const send: *const fn (Id, Id) callconv(.c) u8 = @ptrCast(&objc_msgSend);
    return send(obj, sel(selector)) != 0;
}

pub fn setFrame(obj: Id, rect: cf.CGRect) void {
    mw_view_set_frame(obj, rect);
}

pub fn setWindowFrame(win: Id, rect: cf.CGRect, display: bool) void {
    mw_window_set_frame(win, rect, display);
}

pub fn getPoint(obj: Id, selector: Z) cf.CGPoint {
    if (obj == cls("NSEvent") and std.mem.eql(u8, std.mem.span(selector), "mouseLocation")) {
        return mw_event_mouse_location();
    }
    const send: *const fn (Id, Id) callconv(.c) cf.CGPoint = @ptrCast(&objc_msgSend);
    return send(obj, sel(selector));
}

pub fn getRect(obj: Id, selector: Z) cf.CGRect {
    return mw_object_rect(obj, sel(selector));
}

pub fn str(value: Z) Id {
    const send: *const fn (Id, Id, Z) callconv(.c) Id = @ptrCast(&objc_msgSend);
    return send(cls("NSString"), sel("stringWithUTF8String:"), value);
}

pub fn strSlice(slice: []const u8) Id {
    const alloc = get(cls("NSString"), "alloc");
    const init: *const fn (Id, Id, [*]const u8, usize, usize) callconv(.c) Id = @ptrCast(&objc_msgSend);
    const ns_utf8: usize = 4;
    const obj = init(alloc, sel("initWithBytes:length:encoding:"), slice.ptr, slice.len, ns_utf8);
    return get(obj, "autorelease");
}

pub fn colorRGBA(r: f64, g: f64, b: f64, a: f64) Id {
    const send: *const fn (Id, Id, f64, f64, f64, f64) callconv(.c) Id = @ptrCast(&objc_msgSend);
    return send(cls("NSColor"), sel("colorWithSRGBRed:green:blue:alpha:"), r, g, b, a);
}

pub fn setLayerColor(layer: Id, selector: Z, r: f64, g: f64, b: f64, a: f64) void {
    const c = colorRGBA(r, g, b, a) orelse return;
    const cg = get(c, "CGColor") orelse return;
    set(layer, selector, cg);
}

pub fn font(size: f64, weight: f64) Id {
    const send: *const fn (Id, Id, f64, f64) callconv(.c) Id = @ptrCast(&objc_msgSend);
    return send(cls("NSFont"), sel("systemFontOfSize:weight:"), size, weight);
}

pub fn monoFont(size: f64, weight: f64) Id {
    const send: *const fn (Id, Id, f64, f64) callconv(.c) Id = @ptrCast(&objc_msgSend);
    return send(cls("NSFont"), sel("monospacedSystemFontOfSize:weight:"), size, weight);
}

pub fn view(class_name: Z, x: f64, y: f64, w: f64, h: f64) Id {
    const init: *const fn (Id, Id, cf.CGRect) callconv(.c) Id = @ptrCast(&objc_msgSend);
    const obj = init(get(cls(class_name), "alloc"), sel("initWithFrame:"), .{
        .origin = .{ .x = x, .y = y },
        .size = .{ .width = w, .height = h },
    });
    return get(obj, "autorelease");
}

pub fn label(x: f64, y: f64, w: f64, h: f64, text: Z, size: f64, weight: f64, color: Id) Id {
    const lbl = view("NSTextField", x, y, w, h) orelse return null;
    setBool(lbl, "setEditable:", false);
    setBool(lbl, "setSelectable:", false);
    setBool(lbl, "setBordered:", false);
    setBool(lbl, "setDrawsBackground:", false);
    set(lbl, "setFont:", font(size, weight));
    if (color != null) set(lbl, "setTextColor:", color);
    set(lbl, "setStringValue:", str(text));
    return lbl;
}

pub fn effectView(x: f64, y: f64, w: f64, h: f64, material: isize, radius: f64) Id {
    const ev = view("NSVisualEffectView", x, y, w, h) orelse return null;
    setInt(ev, "setMaterial:", material);
    setInt(ev, "setBlendingMode:", effect_blending_behind);
    setInt(ev, "setState:", effect_state_active);
    setBool(ev, "setWantsLayer:", true);
    if (get(ev, "layer")) |layer| {
        setF64(layer, "setCornerRadius:", radius);
        setBool(layer, "setMasksToBounds:", true);
    }
    return ev;
}

pub fn createPanel(x: f64, y: f64, w: f64, h: f64, style: usize) Id {
    const alloc = get(cls("NSPanel"), "alloc") orelse return null;
    const init: *const fn (Id, Id, cf.CGRect, usize, usize, u8) callconv(.c) Id = @ptrCast(&objc_msgSend);
    const rect: cf.CGRect = .{ .origin = .{ .x = x, .y = y }, .size = .{ .width = w, .height = h } };
    const win = init(alloc, sel("initWithContentRect:styleMask:backing:defer:"), rect, style, 2, 0) orelse return null;
    setBool(win, "setReleasedWhenClosed:", false);
    setUInt(win, "setSharingType:", 0); // NSWindowSharingNone: hidden from screen capture
    return win;
}

pub fn sfSymbol(name: Z, point_size: f64, weight: f64) Id {
    const make: *const fn (Id, Id, Id, Id) callconv(.c) Id = @ptrCast(&objc_msgSend);
    const img = make(cls("NSImage"), sel("imageWithSystemSymbolName:accessibilityDescription:"), str(name), null) orelse return null;
    const cfg_fn: *const fn (Id, Id, f64, f64) callconv(.c) Id = @ptrCast(&objc_msgSend);
    const cfg = cfg_fn(cls("NSImageSymbolConfiguration"), sel("configurationWithPointSize:weight:"), point_size, weight) orelse return img;
    const apply: *const fn (Id, Id, Id) callconv(.c) Id = @ptrCast(&objc_msgSend);
    return apply(img, sel("imageWithSymbolConfiguration:"), cfg) orelse img;
}

pub fn button(x: f64, y: f64, w: f64, h: f64, title: Z, target: Id, action: Z) Id {
    const btn = view("NSButton", x, y, w, h) orelse return null;
    set(btn, "setTitle:", str(title));
    set(btn, "setTarget:", target);
    const set_act: *const fn (Id, Id, Id) callconv(.c) void = @ptrCast(&objc_msgSend);
    set_act(btn, sel("setAction:"), sel(action));
    return btn;
}

pub fn menuItem(menu: Id, title: Z, action: Z, shortcut: Z) Id {
    const add: *const fn (Id, Id, Id, Id, Id) callconv(.c) Id = @ptrCast(&objc_msgSend);
    return add(menu, sel("addItemWithTitle:action:keyEquivalent:"), str(title), sel(action), str(shortcut));
}

pub fn mainScreenVisibleFrame() cf.CGRect {
    const screen = get(cls("NSScreen"), "mainScreen") orelse return .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 1440, .height = 900 } };
    return getRect(screen, "visibleFrame");
}

/// The visible frame (below the menu bar and notch, above the Dock) of the display that holds the pointer: the display
/// the user is invoking Moonwake on. Falls back to the main display.
pub fn pointerScreenVisibleFrame() cf.CGRect {
    const pt = getPoint(cls("NSEvent"), "mouseLocation");
    const screens = get(cls("NSScreen"), "screens") orelse return mainScreenVisibleFrame();
    const count: *const fn (Id, Id) callconv(.c) usize = @ptrCast(&objc_msgSend);
    const at: *const fn (Id, Id, usize) callconv(.c) Id = @ptrCast(&objc_msgSend);
    const n = count(screens, sel("count"));
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const s = at(screens, sel("objectAtIndex:"), i) orelse continue;
        const f = getRect(s, "frame");
        if (pt.x >= f.origin.x and pt.x < f.origin.x + f.size.width and pt.y >= f.origin.y and pt.y < f.origin.y + f.size.height) {
            return getRect(s, "visibleFrame");
        }
    }
    return mainScreenVisibleFrame();
}

pub fn clipboardText(out: []u8) ?[]const u8 {
    const pb = get(cls("NSPasteboard"), "generalPasteboard") orelse return null;
    const read: *const fn (Id, Id, Id) callconv(.c) Id = @ptrCast(&objc_msgSend);
    const val = read(pb, sel("stringForType:"), str("public.utf8-plain-text")) orelse return null;
    const len = cf.CFStringGetLength(val);
    if (len <= 0 or len > @as(cf.CFIndex, @intCast(out.len))) return null;
    const s = cf.toUtf8(val, out);
    return std.mem.trim(u8, s, " \t\r\n");
}

/// A repeating main-run-loop timer with 20% tolerance, so the system can coalesce its wakeups with others.
pub fn scheduleTimer(interval_s: f64, target: Id, action: Z) Id {
    const make: *const fn (Id, Id, f64, Id, Id, Id, u8) callconv(.c) Id = @ptrCast(&objc_msgSend);
    const timer = make(cls("NSTimer"), sel("scheduledTimerWithTimeInterval:target:selector:userInfo:repeats:"), interval_s, target, sel(action), null, 1) orelse return null;
    setF64(timer, "setTolerance:", interval_s * 0.2);
    return timer;
}
