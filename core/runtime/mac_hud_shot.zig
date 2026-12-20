//! Debug-only screenshot support for the floating bar. `capture` writes the bar over a stand-in backdrop (these two
//! windows only, never the desktop) to a PNG. The Debug preview uses it with synthetic state; a live application
//! started with `MOONWAKE_HUD_LIVE_SHOT=<dir>` uses it too: it takes a shot when `<dir>/request` appears (the file
//! holds the output path), so a real session can be photographed without exposing anything else on screen.
//! Compiled into Debug builds only (see `mac_menu.zig`).
const std = @import("std");
const objc = @import("mac_objc.zig");
const hud = @import("mac_float_hud.zig");
const cf = @import("cf.zig");

const Id = objc.Id;

extern "c" fn dlsym(handle: ?*anyopaque, name: [*:0]const u8) ?*anyopaque;
extern "c" fn CFArrayCreate(alloc: ?*anyopaque, values: [*]const ?*anyopaque, n: isize, callbacks: ?*anyopaque) Id;
pub extern "c" fn exit(code: c_int) noreturn;
extern "c" fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
extern "c" fn fread(buf: [*]u8, size: usize, n: usize, f: *anyopaque) usize;
extern "c" fn fclose(f: *anyopaque) c_int;
extern "c" fn unlink(path: [*:0]const u8) c_int;

const CaptureFn = *const fn (rect: cf.CGRect, array: Id, image_options: u32) callconv(.c) Id;
const backdrop_w: f64 = 548;
const backdrop_h: f64 = 380;

var backdrop: Id = null;

/// A stand-in desktop behind the bar: light, saturated and dark bands, so the glass shows over varied content.
fn makeBackdrop() void {
    const win = objc.createPanel(0, 0, backdrop_w, backdrop_h, objc.style_borderless) orelse return;
    objc.setUInt(win, "setSharingType:", 1);
    objc.setBool(win, "setHasShadow:", false);
    objc.setInt(win, "setLevel:", 0); // below the floating bar
    const root = objc.view("NSView", 0, 0, backdrop_w, backdrop_h) orelse return;
    objc.setBool(root, "setWantsLayer:", true);
    const layer = objc.get(root, "layer") orelse return;
    objc.setLayerColor(layer, "setBackgroundColor:", 0.86, 0.90, 0.96, 1.0);
    const bands = [_][4]f64{ .{ 190, 0.95, 0.62, 0.30 }, .{ 330, 0.10, 0.16, 0.30 } };
    for (bands) |b| {
        const l = objc.get(objc.cls("CALayer"), "layer") orelse return;
        objc.setFrame(l, .{ .origin = .{ .x = b[0], .y = 0 }, .size = .{ .width = backdrop_w - b[0], .height = backdrop_h } });
        objc.setLayerColor(l, "setBackgroundColor:", b[1], b[2], b[3], 1.0);
        objc.set(layer, "addSublayer:", l);
    }
    objc.set(win, "setContentView:", root);
    backdrop = win;
}

/// Places the stand-in desktop around the bar's current frame and puts it behind the bar.
pub fn placeBackdrop() void {
    if (backdrop == null) makeBackdrop();
    const f = hud.previewFrame();
    const top = f.origin.y + f.size.height + 40;
    objc.setWindowFrame(backdrop, .{ .origin = .{ .x = f.origin.x - 60, .y = top - backdrop_h }, .size = .{ .width = backdrop_w, .height = backdrop_h } }, false);
    objc.mw_window_order_front_regardless(backdrop);
}

/// Writes the bar over the stand-in desktop (these two windows only, never the real desktop) as a PNG to `path`.
pub fn capture(path: [*:0]const u8) bool {
    const rtld_default: ?*anyopaque = @ptrFromInt(@as(usize, @bitCast(@as(isize, -2))));
    const sym = dlsym(rtld_default, "CGWindowListCreateImageFromArray") orelse return false;
    const create: CaptureFn = @ptrCast(@alignCast(sym));
    const inf = std.math.inf(f64);
    const null_rect: cf.CGRect = .{ .origin = .{ .x = inf, .y = inf }, .size = .{ .width = 0, .height = 0 } };
    // The array holds raw window numbers (no retain callbacks), not objects.
    var ids = [_]?*anyopaque{
        @ptrFromInt(@as(usize, @intCast(hud.previewWindowNumber()))),
        @ptrFromInt(@as(usize, @intCast(objc.getInt(backdrop, "windowNumber")))),
    };
    const arr = CFArrayCreate(null, &ids, ids.len, null) orelse return false;
    defer cf.CFRelease(arr);
    const img = create(null_rect, arr, 8) orelse return false; // best resolution, only the listed windows
    defer cf.CGImageRelease(img);
    const init_img: *const fn (Id, Id, Id) callconv(.c) Id = @ptrCast(&objc.objc_msgSend);
    const rep = init_img(objc.get(objc.cls("NSBitmapImageRep"), "alloc"), objc.sel("initWithCGImage:"), img) orelse return false;
    defer _ = objc.get(rep, "release");
    const to_data: *const fn (Id, Id, usize, Id) callconv(.c) Id = @ptrCast(&objc.objc_msgSend);
    const data = to_data(rep, objc.sel("representationUsingType:properties:"), 4, null) orelse return false; // PNG
    const write: *const fn (Id, Id, Id, u8) callconv(.c) u8 = @ptrCast(&objc.objc_msgSend);
    return write(data, objc.sel("writeToFile:atomically:"), objc.str(path), 1) != 0;
}

pub fn hideBackdrop() void {
    if (backdrop != null) objc.set(backdrop, "orderOut:", null);
}

// ------------------------------------------------------------------------------------------------ live sessions

var live_dir: [*:0]const u8 = "";
var live_state: u8 = 0;
var live_wait: u8 = 0;
var live_out: [512:0]u8 = @splat(0);
var live_target: Id = null;

fn requestPath(buf: *[600]u8) ?[*:0]const u8 {
    const s = std.fmt.bufPrint(buf, "{s}/request\x00", .{std.mem.span(live_dir)}) catch return null;
    return @ptrCast(s.ptr); // the format ends in an explicit NUL
}

fn onLiveTick(_: Id, _: Id, _: Id) callconv(.c) void {
    var pb: [600]u8 = undefined;
    const rp = requestPath(&pb) orelse return;
    switch (live_state) {
        0 => { // idle: look for a request
            const f = fopen(rp, "r") orelse return;
            const n = fread(&live_out, 1, live_out.len - 1, f);
            _ = fclose(f);
            _ = unlink(rp);
            var len = n;
            while (len > 0 and (live_out[len - 1] == '\n' or live_out[len - 1] == ' ')) len -= 1;
            live_out[len] = 0;
            if (len == 0) return;
            const fr = hud.previewFrame();
            std.debug.print("LIVE_FRAME visible={} x={d:.0} y={d:.0} w={d:.0} h={d:.0}\n", .{ hud.isVisible(), fr.origin.x, fr.origin.y, fr.size.width, fr.size.height });
            placeBackdrop();
            live_wait = 0;
            live_state = 1;
        },
        else => { // let the backdrop settle behind the bar, then capture and remove it
            live_wait += 1;
            if (live_wait < 10) return;
            const ok = capture(&live_out);
            hideBackdrop();
            std.debug.print("LIVE_SHOT {s} {s}\n", .{ if (ok) "ok" else "failed", std.mem.sliceTo(&live_out, 0) });
            live_state = 0;
        },
    }
}

/// Starts watching for shot requests when `MOONWAKE_HUD_LIVE_SHOT` names a directory. Returns whether it did.
pub fn startLive() bool {
    const dir = std.c.getenv("MOONWAKE_HUD_LIVE_SHOT") orelse return false;
    live_dir = dir;
    hud.previewWindow(null, true); // visible to this capture only; the request file decides when
    const cls_id = objc.objc_allocateClassPair(objc.cls("NSObject"), "MoonwakeLiveShot", 0) orelse return false;
    if (objc.class_addMethod(cls_id, objc.sel("onTick:"), onLiveTick, "v@:@") == 0) return false;
    objc.objc_registerClassPair(cls_id);
    live_target = objc.get(cls_id, "new");
    _ = objc.scheduleTimer(0.1, live_target, "onTick:");
    return true;
}
