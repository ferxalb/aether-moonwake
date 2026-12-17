//! Click-through floating narration bubble and logical agent cursor indicator on macOS.
const std = @import("std");
const cf = @import("cf.zig");
const objc = @import("mac_objc.zig");

const Id = objc.Id;

const Bubble = struct {
    win: Id = null,
    bg: Id = null,
    lbl: Id = null,
    dot: Id = null,
    visible: bool = false,
};

var state: Bubble = .{};

pub fn init(panel_class: [*:0]const u8) bool {
    if (state.win != null) return true;
    const alloc = objc.get(objc.cls(panel_class), "alloc") orelse return false;
    const init_fn: *const fn (Id, Id, cf.CGRect, usize, usize, u8) callconv(.c) Id = @ptrCast(&objc.objc_msgSend);
    const rect: cf.CGRect = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 432, .height = 56 } };
    const win = init_fn(alloc, objc.sel("initWithContentRect:styleMask:backing:defer:"), rect, objc.style_borderless | objc.style_nonactivating, 2, 0) orelse return false;
    objc.setBool(win, "setOpaque:", false);
    objc.set(win, "setBackgroundColor:", objc.get(objc.cls("NSColor"), "clearColor"));
    objc.setBool(win, "setHasShadow:", true);
    objc.setInt(win, "setLevel:", objc.level_floating);
    objc.setUInt(win, "setCollectionBehavior:", objc.collection_join_all_spaces | objc.collection_full_screen_aux);
    objc.setBool(win, "setIgnoresMouseEvents:", true);
    objc.setBool(win, "setMovableByWindowBackground:", false);
    objc.setBool(win, "setReleasedWhenClosed:", false);
    objc.setUInt(win, "setSharingType:", 0); // hidden from screen capture

    const root = objc.view("NSView", 0, 0, 432, 56) orelse return false;
    objc.set(win, "setContentView:", root);

    const bg = objc.effectView(0, 4, 404, 48, objc.effect_material_popover, 20.0) orelse return false;
    if (objc.get(bg, "layer")) |l| {
        objc.setLayerColor(l, "setBackgroundColor:", 0.97, 0.98, 1.0, 0.92);
        objc.setF64(l, "setBorderWidth:", 0.8);
        objc.setLayerColor(l, "setBorderColor:", 1.0, 1.0, 1.0, 0.78);
    }
    objc.set(root, "addSubview:", bg);

    const ink = objc.colorRGBA(0.08, 0.10, 0.14, 0.96);
    const lbl = objc.label(16, 10, 372, 28, "", 13.0, 0.12, ink) orelse return false;
    objc.setInt(lbl, "setMaximumNumberOfLines:", 2);
    objc.setInt(lbl, "setLineBreakMode:", 4);
    objc.set(bg, "addSubview:", lbl);

    const dot = objc.view("NSView", 412, 20, 16, 16) orelse return false;
    objc.setBool(dot, "setWantsLayer:", true);
    if (objc.get(dot, "layer")) |l| {
        objc.setF64(l, "setCornerRadius:", 8.0);
        objc.setLayerColor(l, "setBackgroundColor:", 0.98, 0.99, 1.0, 0.95);
        objc.setF64(l, "setBorderWidth:", 2.0);
        objc.setLayerColor(l, "setBorderColor:", 0.25, 0.72, 0.98, 0.90);
    }
    objc.set(root, "addSubview:", dot);

    state.win = win;
    state.bg = bg;
    state.lbl = lbl;
    state.dot = dot;
    return true;
}

pub fn show(text: []const u8, screen_x: ?f64, screen_y: ?f64) void {
    if (state.win == null or text.len == 0) return;
    objc.set(state.lbl, "setStringValue:", objc.strSlice(text));
    const vis = objc.mainScreenVisibleFrame();
    const bw: f64 = 432;
    const bh: f64 = 56;
    var bx = vis.origin.x + (vis.size.width - bw) * 0.5;
    var by = vis.origin.y + vis.size.height - 172;
    if (screen_x != null and screen_y != null) {
        // CoreGraphics uses top-left origin; AppKit uses bottom-left origin.
        const full_h = vis.origin.y + vis.size.height + 24;
        const app_y = full_h - screen_y.?;
        bx = std.math.clamp(screen_x.? - bw * 0.5, vis.origin.x + 16, vis.origin.x + vis.size.width - bw - 16);
        by = std.math.clamp(app_y - bh - 18, vis.origin.y + 16, vis.origin.y + vis.size.height - bh - 110);
    }
    objc.setWindowFrame(state.win, .{ .origin = .{ .x = bx, .y = by }, .size = .{ .width = bw, .height = bh } }, true);
    objc.set(state.win, "orderFrontRegardless", null);
    state.visible = true;
}

pub fn hide() void {
    if (state.win == null or !state.visible) return;
    objc.set(state.win, "orderOut:", null);
    state.visible = false;
}
