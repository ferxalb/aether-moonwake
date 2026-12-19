//! Native material for the floating bar: regular Liquid Glass (`NSGlassEffectView`, macOS 26 and later, including
//! releases after it) with a behind-window HUD `NSVisualEffectView` on macOS 15. Availability is detected at run
//! time by class lookup. Callers add subviews to `content` only, so one layout drives both backends. The system
//! applies Reduce Transparency, Increase Contrast, accent and appearance; nothing here simulates glass.
const std = @import("std");
const builtin = @import("builtin");
const cf = @import("cf.zig");
const objc = @import("mac_objc.zig");

const Id = objc.Id;
const Z = objc.Z;

pub const Surface = struct {
    /// The view to place in the window or parent.
    root: Id,
    /// The view that receives subviews. Equal to `root` for the blur fallback.
    content: Id,
    liquid: bool,
};

const autoresize_fill: usize = (1 << 1) | (1 << 4); // NSViewWidthSizable | NSViewHeightSizable

/// Motion durations in seconds: short, interruptible and tied to a real state change.
pub const move_s: f64 = 0.18;
pub const fade_s: f64 = 0.15;

/// True when the running AppKit provides Liquid Glass. Resolved once per process. Debug builds may set
/// `MOONWAKE_HUD_BLUR=1` to exercise the macOS 15 material on a newer system.
pub fn liquidAvailable() bool {
    const S = struct {
        var resolved: bool = false;
        var value: bool = false;
    };
    if (!S.resolved) {
        S.value = objc.cls("NSGlassEffectView") != null;
        if (builtin.mode == .debug and std.c.getenv("MOONWAKE_HUD_BLUR") != null) S.value = false;
        S.resolved = true;
    }
    return S.value;
}

/// A rounded glass surface of `w`×`h` points. `fallback_material` is the `NSVisualEffectMaterial` used when
/// Liquid Glass is unavailable.
pub fn make(x: f64, y: f64, w: f64, h: f64, radius: f64, fallback_material: isize) ?Surface {
    if (liquidAvailable()) {
        if (makeLiquid(x, y, w, h, radius)) |s| return s;
    }
    const ev = objc.effectView(x, y, w, h, fallback_material, radius) orelse return null;
    if (objc.get(ev, "layer")) |l| {
        continuousCorners(l);
        objc.setF64(l, "setBorderWidth:", 0.5);
        objc.setLayerColor(l, "setBorderColor:", 1.0, 1.0, 1.0, 0.22);
    }
    return .{ .root = ev, .content = ev, .liquid = false };
}

fn makeLiquid(x: f64, y: f64, w: f64, h: f64, radius: f64) ?Surface {
    const glass = objc.view("NSGlassEffectView", x, y, w, h) orelse return null;
    const content = objc.view("NSView", 0, 0, w, h) orelse return null;
    objc.setUInt(content, "setAutoresizingMask:", autoresize_fill);
    objc.set(glass, "setContentView:", content);
    objc.setF64(glass, "setCornerRadius:", radius);
    if (respondsTo(glass, "setStyle:")) objc.setInt(glass, "setStyle:", 0); // NSGlassEffectViewStyleRegular
    return .{ .root = glass, .content = content, .liquid = true };
}

/// Squircle ("continuous") corners, matching system controls. Available since macOS 10.15.
pub fn continuousCorners(layer: Id) void {
    if (!respondsTo(layer, "setCornerCurve:")) return;
    objc.set(layer, "setCornerCurve:", objc.str("continuous"));
}

pub fn respondsTo(obj: Id, selector: Z) bool {
    if (obj == null) return false;
    const send: *const fn (Id, Id, Id) callconv(.c) u8 = @ptrCast(&objc.objc_msgSend);
    return send(obj, objc.sel("respondsToSelector:"), objc.sel(selector)) != 0;
}

/// The user's "Reduce motion" accessibility setting. Read on demand; the query is a cached property read.
pub fn reduceMotion() bool {
    const ws = objc.get(objc.cls("NSWorkspace"), "sharedWorkspace") orelse return false;
    return objc.getBool(ws, "accessibilityDisplayShouldReduceMotion");
}

/// Opens an animation group of `duration_s` seconds (zero under Reduce Motion). Pair with `endGroup`. Changes made
/// through `animator` proxies in between animate together; a newer group retargets them, so they stay interruptible.
pub fn beginGroup(duration_s: f64) void {
    const ctx = objc.cls("NSAnimationContext");
    objc.invoke(ctx, "beginGrouping");
    const cur = objc.get(ctx, "currentContext");
    objc.setF64(cur, "setDuration:", if (reduceMotion()) 0 else duration_s);
}

pub fn endGroup() void {
    objc.invoke(objc.cls("NSAnimationContext"), "endGrouping");
}

pub fn animator(obj: Id) Id {
    return objc.get(obj, "animator") orelse obj;
}

/// Brings a window in: it settles into `frame` from `rise` points above while fading in, along the path `dismiss`
/// takes it out. Under Reduce Motion it only appears. Cancels a pending dismissal.
pub fn present(win: Id, frame: cf.CGRect, rise: f64) void {
    cancelPerform(win, "orderOut:");
    const motion = !reduceMotion();
    var start = frame;
    if (motion) start.origin.y += rise;
    objc.setWindowFrame(win, start, false);
    objc.setF64(win, "setAlphaValue:", 0.0);
    objc.set(win, "orderFrontRegardless", null);
    beginGroup(move_s);
    const a = animator(win);
    if (motion) objc.setWindowFrame(a, frame, true);
    objc.setF64(a, "setAlphaValue:", 1.0);
    endGroup();
}

/// Takes a window out along its entry path, then orders it out once the animation has run. The window stays
/// interruptible: `present` before the delay elapses cancels the order-out and animates from where it is.
pub fn dismiss(win: Id, rise: f64) void {
    const motion = !reduceMotion();
    beginGroup(move_s);
    const a = animator(win);
    if (motion) {
        var frame = objc.getRect(win, "frame");
        frame.origin.y += rise;
        objc.setWindowFrame(a, frame, true);
    }
    objc.setF64(a, "setAlphaValue:", 0.0);
    endGroup();
    const send: *const fn (Id, Id, Id, Id, f64) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
    send(win, objc.sel("performSelector:withObject:afterDelay:"), objc.sel("orderOut:"), null, if (motion) move_s + 0.05 else 0.0);
}

/// Runs `selector` on `target` after `delay_s` on the main run loop, replacing an earlier pending request.
pub fn performLater(target: Id, selector: Z, delay_s: f64) void {
    cancelPerform(target, selector);
    const send: *const fn (Id, Id, Id, Id, f64) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
    send(target, objc.sel("performSelector:withObject:afterDelay:"), objc.sel(selector), null, delay_s);
}

/// Cancels a `performSelector:withObject:afterDelay:` request with a nil argument.
pub fn cancelPerform(target: Id, selector: Z) void {
    const send: *const fn (Id, Id, Id, Id, Id) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
    send(objc.cls("NSObject"), objc.sel("cancelPreviousPerformRequestsWithTarget:selector:object:"), target, objc.sel(selector), null);
}

/// A dynamic system color such as `labelColor` or `controlAccentColor`.
pub fn systemColor(name: Z) Id {
    return objc.get(objc.cls("NSColor"), name);
}

/// A borderless symbol button for use inside a glass surface, tinted secondary like system field accessories.
/// AppKit dims it while pressed and draws the focus ring for keyboard navigation.
pub fn symbolButton(x: f64, y: f64, side: f64, img: Id, target: Id, action: Z) Id {
    const b = objc.button(x, y, side, side, "", target, action) orelse return null;
    objc.setBool(b, "setBordered:", false);
    if (img != null) objc.set(b, "setImage:", img);
    objc.setUInt(b, "setImagePosition:", 1); // NSImageOnly
    objc.set(b, "setContentTintColor:", systemColor("secondaryLabelColor"));
    return b;
}

/// A text push button of system style: the glass bezel on macOS 26 and later, the rounded bezel before.
/// `prominent` tints it with the accent color.
pub fn textButton(x: f64, y: f64, h: f64, title: []const u8, target: Id, action: Z, prominent: bool) Id {
    const b = objc.button(x, y, 80, h, "", target, action) orelse return null;
    objc.set(b, "setTitle:", objc.strSlice(title));
    if (liquidAvailable() and respondsTo(b, "setBorderShape:")) {
        objc.setUInt(b, "setBezelStyle:", 16); // NSBezelStyleGlass
        objc.setInt(b, "setBorderShape:", 1); // NSControlBorderShapeCapsule
    } else {
        objc.setUInt(b, "setBezelStyle:", 1); // NSBezelStyleRounded
    }
    if (prominent) objc.set(b, "setBezelColor:", systemColor("controlAccentColor"));
    return b;
}
