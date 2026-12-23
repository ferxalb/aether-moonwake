//! On-screen agent cursor for the macOS app: a click-through panel above application windows that shows where the
//! agent acts, without moving the user's pointer. Main thread only, except `wake`. Event driven: it draws when the
//! engine publishes a change and hides itself after a quiet period, so an idle agent costs nothing.
const std = @import("std");
const cf = @import("cf.zig");
const objc = @import("mac_objc.zig");
const glass = @import("mac_glass.zig");
const sprite = @import("cursor_sprite.zig");
const feed_mod = @import("mac_cursor_feed.zig");

const Id = objc.Id;

/// NSPopUpMenuWindowLevel: the cursor stays above menus it is pressing (checked in tests/macos_abi_test.m).
const level_popup_menu: isize = 101;
/// Sprite pixels per point. Rendered for Retina; a 1x display scales it down.
const render_scale: u32 = 2;
const linger_s: f64 = 2.5;
/// kCGImageAlphaPremultipliedFirst (checked in tests/macos_abi_test.m).
const alpha_premultiplied_first: u32 = 2;

var feed: ?*feed_mod.Feed = null;
var target: Id = null;
var panel: Id = null;
var layer: Id = null;
var images: [sprite.frame_count]cf.CGImageRef = undefined;
var shown_frame: ?u32 = null;
var visible = false;

/// Starts showing the cursor published in `f`, which must outlive the matching `detach`.
pub fn attach(f: *feed_mod.Feed) void {
    if (!register()) return;
    feed = f;
    f.listen(wake);
}

pub fn detach() void {
    if (feed) |f| f.listen(null);
    feed = null;
    hide();
}

fn register() bool {
    if (target != null) return true;
    const cls_id = objc.objc_allocateClassPair(objc.cls("NSObject"), "MoonwakeCursorOverlay", 0) orelse return false;
    if (objc.class_addMethod(cls_id, objc.sel("onCursor:"), onCursor, "v@:@") == 0 or
        objc.class_addMethod(cls_id, objc.sel("onHide:"), onHide, "v@:@") == 0)
    {
        objc.objc_disposeClassPair(cls_id);
        return false;
    }
    objc.objc_registerClassPair(cls_id);
    target = objc.get(cls_id, "new");
    return target != null;
}

/// Any thread: schedules `onCursor:` on the main run loop without waiting for it.
fn wake() void {
    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);
    const send: *const fn (Id, Id, Id, Id, u8) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
    send(target, objc.sel("performSelectorOnMainThread:withObject:waitUntilDone:"), objc.sel("onCursor:"), null, 0);
}

/// Bottom-left frame of the sprite window whose hotspot sits on the global top-left point `p`.
pub fn frameAt(p: cf.CGPoint, primary_h: f64) cf.CGRect {
    const side: f64 = @floatFromInt(sprite.base_side);
    const hot: f64 = @floatFromInt(sprite.base_hot);
    return .{
        .origin = .{ .x = @round(p.x - hot), .y = @round(primary_h - p.y - (side - hot)) },
        .size = .{ .width = side, .height = side },
    };
}

fn onCursor(_: Id, _: Id, _: Id) callconv(.c) void {
    const f = feed orelse return;
    const s = f.take();
    if (!sprite.drawable(&s.state)) return;
    if (s.state.visible == 0) return hide();
    if (panel == null and !build()) return;
    const still = glass.reduceMotion();
    const pulse = if (still) 0 else s.state.click_pulse;
    const frame = sprite.frameFor(s.state.interaction, pulse);
    if (shown_frame != frame) {
        objc.set(layer, "setContents:", images[frame]);
        shown_frame = frame;
    }
    objc.setWindowFrame(panel, frameAt(if (still) s.to else s.at, s.primary_h), true);
    if (!visible) {
        objc.mw_window_order_front_regardless(panel);
        visible = true;
    }
    objc.mw_object_cancel_perform(target, objc.sel("onHide:"));
    // A blocked cursor marks a pending confirmation: it stays until the engine changes it.
    if (s.state.interaction != @import("moonwake").abi.CursorInteraction.blocked)
        objc.mw_object_perform_after_delay(target, objc.sel("onHide:"), linger_s);
}

fn onHide(_: Id, _: Id, _: Id) callconv(.c) void {
    hide();
}

fn hide() void {
    if (!visible) return;
    objc.set(panel, "orderOut:", null);
    visible = false;
}

fn build() bool {
    if (!renderImages()) return false;
    const win = objc.createPanel(0, 0, sprite.base_side, sprite.base_side, objc.style_borderless | objc.style_nonactivating) orelse return false;
    objc.setBool(win, "setOpaque:", false);
    objc.set(win, "setBackgroundColor:", objc.get(objc.cls("NSColor"), "clearColor"));
    objc.setBool(win, "setHasShadow:", false);
    objc.setBool(win, "setIgnoresMouseEvents:", true);
    objc.setBool(win, "setHidesOnDeactivate:", false);
    objc.setInt(win, "setLevel:", level_popup_menu);
    objc.setUInt(win, "setCollectionBehavior:", objc.collection_join_all_spaces | objc.collection_stationary |
        objc.collection_full_screen_aux | objc.collection_ignores_cycle);
    const content = objc.get(win, "contentView") orelse return false;
    objc.setBool(content, "setWantsLayer:", true);
    layer = objc.get(content, "layer") orelse return false;
    panel = win;
    return true;
}

/// Renders every sprite frame once into CGImages kept for the life of the process.
fn renderImages() bool {
    const gpa = std.heap.c_allocator;
    const g = sprite.Geometry.init(render_scale);
    const pixels = gpa.alloc(u32, g.pixelsPerFrame() * sprite.frame_count) catch return false;
    defer gpa.free(pixels);
    const masks = gpa.alloc(u8, g.maskBytesPerFrame() * sprite.frame_count) catch return false;
    defer gpa.free(masks);
    sprite.renderAll(g, .argb, pixels, masks) catch return false;
    const space = cf.CGColorSpaceCreateDeviceRGB() orelse return false;
    defer cf.CGColorSpaceRelease(space);
    var made: usize = 0;
    while (made < sprite.frame_count) : (made += 1) {
        const px = pixels[made * g.pixelsPerFrame() ..].ptr;
        const ctx = cf.CGBitmapContextCreate(@ptrCast(px), g.side, g.side, 8, g.side * 4, space, alpha_premultiplied_first | cf.kCGBitmapByteOrder32Little) orelse break;
        defer cf.CGContextRelease(ctx);
        images[made] = cf.CGBitmapContextCreateImage(ctx) orelse break;
    }
    if (made == sprite.frame_count) return true;
    for (images[0..made]) |img| cf.CGImageRelease(img);
    return false;
}

test "the sprite hotspot lands on the target point in AppKit coordinates" {
    const f = frameAt(.{ .x = 100, .y = 200 }, 900);
    const hot: f64 = @floatFromInt(sprite.base_hot);
    try std.testing.expectEqual(@as(f64, 100), f.origin.x + hot);
    // The hotspot is `hot` points below the window's top edge; top-left y 200 is bottom-left y 700.
    try std.testing.expectEqual(@as(f64, 700), f.origin.y + f.size.height - hot);
}
