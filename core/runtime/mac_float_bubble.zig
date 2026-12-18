//! Click-through floating narration bubble, its callout arrow and the logical agent cursor marker on macOS.
const std = @import("std");
const cf = @import("cf.zig");
const objc = @import("mac_objc.zig");
const glass = @import("mac_glass.zig");
const place = @import("mac_float_place.zig");

const Id = objc.Id;

const Bubble = struct {
    win: Id = null,
    bg: Id = null,
    lbl: Id = null,
    dot: Id = null,
    x: f64 = 0,
    y: f64 = 0,
    visible: bool = false,
    arrow_win: Id = null,
    arrow_view: Id = null,
    /// The arrow view holds an image for `arrow_dir`.
    arrow_ready: bool = false,
    arrow_dir: place.Arrow = .down_left,
    arrow_shown: bool = false,
};

var state: Bubble = .{};

const bw: f64 = 452; // window width: bubble plus the cursor marker
const bh: f64 = 64;
const rise: f64 = 4; // points the bubble travels while appearing and disappearing

pub fn init(panel_class: [*:0]const u8) bool {
    if (state.win != null) return true;
    const win = floatingWindow(panel_class, bw, bh) orelse return false;
    if (!buildArrow(panel_class)) return false;

    const root = objc.view("NSView", 0, 0, bw, bh) orelse return false;
    objc.set(win, "setContentView:", root);

    const surface = glass.make(0, 4, bw - 32, bh - 8, 22.0, objc.effect_material_popover) orelse return false;
    objc.set(root, "addSubview:", surface.root);
    glass.applyTint(surface, null, objc.colorRGBA(1.0, 1.0, 1.0, 0.72)); // near-opaque white on Liquid Glass

    const lbl = objc.label(18, 8, bw - 32 - 36, bh - 24, "", 15.0, 0.0, glass.systemColor("labelColor")) orelse return false;
    objc.setInt(lbl, "setMaximumNumberOfLines:", 2);
    objc.setInt(lbl, "setLineBreakMode:", 4);
    objc.set(surface.content, "addSubview:", lbl);

    // Agent cursor marker: a white disc with a soft edge, legible on any wallpaper.
    const dot = objc.view("NSView", bw - 22, (bh - 18) * 0.5, 18, 18) orelse return false;
    objc.setBool(dot, "setWantsLayer:", true);
    if (objc.get(dot, "layer")) |l| {
        objc.setF64(l, "setCornerRadius:", 9.0);
        objc.setLayerColor(l, "setBackgroundColor:", 1.0, 1.0, 1.0, 1.0);
        objc.setF64(l, "setBorderWidth:", 1.0);
        objc.setLayerColor(l, "setBorderColor:", 0.0, 0.0, 0.0, 0.18);
        objc.setLayerColor(l, "setShadowColor:", 0.0, 0.0, 0.0, 1.0);
        objc.setF32(l, "setShadowOpacity:", 0.25);
        objc.setF64(l, "setShadowRadius:", 3.0);
    }
    objc.set(root, "addSubview:", dot);

    state.win = win;
    state.bg = surface.root;
    state.lbl = lbl;
    state.dot = dot;
    return true;
}

/// Shows `text` beside the agent cursor with an arrow pointing at it, or just under `bar` (the floating bar's
/// window frame) when there is no cursor. `screen_x`/`screen_y` are CoreGraphics coordinates (top-left origin).
/// Streaming updates only replace the text: windows move when the position changes, and they enter and leave
/// along the same short vertical path.
pub fn show(text: []const u8, screen_x: ?f64, screen_y: ?f64, bar: cf.CGRect) void {
    if (state.win == null or text.len == 0) return;
    objc.set(state.lbl, "setStringValue:", objc.strSlice(text));
    const vis = objc.mainScreenVisibleFrame();
    var frame: cf.CGRect = undefined;
    var arrow: ?place.Callout = null;
    if (screen_x != null and screen_y != null) {
        const target: cf.CGPoint = .{ .x = screen_x.?, .y = primaryScreenHeight() - screen_y.? };
        const c = place.callout(vis, target, bw, bh);
        frame = c.bubble;
        arrow = c;
    } else {
        frame = place.frameFor(vis, bw, bh, 0, .{ .pinned = .{ .center_x = bar.origin.x + bar.size.width * 0.5, .top = bar.origin.y } });
    }
    if (!state.visible) {
        glass.present(state.win, frame, rise);
        state.visible = true;
    } else if (frame.origin.x != state.x or frame.origin.y != state.y) {
        objc.setWindowFrame(state.win, frame, true);
    }
    state.x = frame.origin.x;
    state.y = frame.origin.y;
    showArrow(arrow);
}

pub fn hide() void {
    if (state.win == null or !state.visible) return;
    glass.dismiss(state.win, rise);
    showArrow(null);
    state.visible = false;
}

fn showArrow(c: ?place.Callout) void {
    const callout = c orelse {
        if (state.arrow_shown) glass.dismiss(state.arrow_win, rise);
        state.arrow_shown = false;
        return;
    };
    if (callout.arrow != state.arrow_dir or !state.arrow_ready) {
        state.arrow_dir = callout.arrow;
        const img = objc.sfSymbol(callout.arrow.symbol(), 20.0, 0.4);
        objc.set(state.arrow_view, "setImage:", img); // the view retains it
        state.arrow_ready = img != null;
    }
    if (!state.arrow_shown) {
        glass.present(state.arrow_win, callout.arrow_box, rise);
        state.arrow_shown = true;
    } else {
        objc.setWindowFrame(state.arrow_win, callout.arrow_box, true);
    }
}

/// Height of the primary display, which anchors both CoreGraphics (top-left) and AppKit (bottom-left) space.
fn primaryScreenHeight() f64 {
    const screens = objc.get(objc.cls("NSScreen"), "screens") orelse return 0;
    const first = objc.get(screens, "firstObject") orelse return 0;
    return objc.getRect(first, "frame").size.height;
}

/// A click-through window holding the callout arrow: a white glyph with a dark halo, legible on any content.
fn buildArrow(panel_class: [*:0]const u8) bool {
    const side = place.arrow_side;
    const win = floatingWindow(panel_class, side, side) orelse return false;
    const img = objc.view("NSImageView", 0, 0, side, side) orelse return false;
    objc.set(img, "setContentTintColor:", objc.colorRGBA(1, 1, 1, 1));
    objc.setBool(img, "setWantsLayer:", true);
    if (objc.get(img, "layer")) |l| {
        objc.setLayerColor(l, "setShadowColor:", 0, 0, 0, 1);
        objc.setF32(l, "setShadowOpacity:", 0.55);
        objc.setF64(l, "setShadowRadius:", 1.5);
        const set_size: *const fn (Id, Id, cf.CGSize) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
        set_size(l, objc.sel("setShadowOffset:"), .{ .width = 0, .height = 0 });
    }
    objc.set(win, "setContentView:", img);
    state.arrow_win = win;
    state.arrow_view = img;
    return true;
}

fn floatingWindow(panel_class: [*:0]const u8, w: f64, h: f64) Id {
    const alloc = objc.get(objc.cls(panel_class), "alloc") orelse return null;
    const init_fn: *const fn (Id, Id, cf.CGRect, usize, usize, u8) callconv(.c) Id = @ptrCast(&objc.objc_msgSend);
    const rect: cf.CGRect = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = w, .height = h } };
    const win = init_fn(alloc, objc.sel("initWithContentRect:styleMask:backing:defer:"), rect, objc.style_borderless | objc.style_nonactivating, 2, 0) orelse return null;
    objc.setBool(win, "setOpaque:", false);
    objc.set(win, "setBackgroundColor:", objc.get(objc.cls("NSColor"), "clearColor"));
    objc.setBool(win, "setHasShadow:", true);
    objc.setInt(win, "setLevel:", objc.level_floating);
    objc.setUInt(win, "setCollectionBehavior:", objc.collection_join_all_spaces | objc.collection_full_screen_aux | objc.collection_ignores_cycle);
    objc.setBool(win, "setHidesOnDeactivate:", false);
    objc.setBool(win, "setIgnoresMouseEvents:", true);
    objc.setBool(win, "setMovableByWindowBackground:", false);
    objc.setBool(win, "setReleasedWhenClosed:", false);
    objc.setUInt(win, "setSharingType:", 0); // hidden from screen capture
    glass.useLightAppearance(win); // light in both system modes, like the bubble design
    return win;
}
