//! Native glass surfaces for floating macOS UI: Liquid Glass (`NSGlassEffectView`, macOS 26+) with a
//! behind-window `NSVisualEffectView` blur on earlier releases. Callers add subviews to `content` only, so the
//! same layout code drives both backends. Also exposes the accessibility settings that gate motion.
const std = @import("std");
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

/// True when the running AppKit provides Liquid Glass. Resolved once per process.
pub fn liquidAvailable() bool {
    const S = struct {
        var resolved: bool = false;
        var value: bool = false;
    };
    if (!S.resolved) {
        S.value = objc.cls("NSGlassEffectView") != null;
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
        // A hairline edge that reads on light and dark wallpapers alike.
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

/// A standalone Core Animation layer with a centered anchor, for shapes the caller animates directly.
pub fn shapeLayer(cx: f64, cy: f64, diameter: f64) Id {
    const layer = objc.get(objc.cls("CALayer"), "layer") orelse return null;
    const set_rect: *const fn (Id, Id, cf.CGRect) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
    set_rect(layer, objc.sel("setBounds:"), .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = diameter, .height = diameter } });
    const set_pt: *const fn (Id, Id, cf.CGPoint) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
    set_pt(layer, objc.sel("setPosition:"), .{ .x = cx, .y = cy });
    objc.setF64(layer, "setCornerRadius:", diameter * 0.5);
    return layer;
}

/// Starts a GPU-driven breathing animation (`transform.scale` between 1 and `peak`) that costs no CPU per
/// frame. Replaces any previous pulse on the layer.
pub fn startPulse(layer: Id, peak: f64, period_s: f64) void {
    if (layer == null) return;
    const make_anim: *const fn (Id, Id, Id) callconv(.c) Id = @ptrCast(&objc.objc_msgSend);
    const anim = make_anim(objc.cls("CABasicAnimation"), objc.sel("animationWithKeyPath:"), objc.str("transform.scale")) orelse return;
    objc.set(anim, "setFromValue:", number(1.0));
    objc.set(anim, "setToValue:", number(peak));
    objc.setF64(anim, "setDuration:", period_s * 0.5);
    objc.setBool(anim, "setAutoreverses:", true);
    objc.setF32(anim, "setRepeatCount:", std.math.floatMax(f32));
    const timing = make_anim(objc.cls("CAMediaTimingFunction"), objc.sel("functionWithName:"), objc.str("easeInEaseOut"));
    if (timing != null) objc.set(anim, "setTimingFunction:", timing);
    const add: *const fn (Id, Id, Id, Id) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
    add(layer, objc.sel("addAnimation:forKey:"), anim, objc.str("moonwake.pulse"));
}

pub fn stopPulse(layer: Id) void {
    if (layer == null) return;
    objc.set(layer, "removeAnimationForKey:", objc.str("moonwake.pulse"));
}

fn number(v: f64) Id {
    const send: *const fn (Id, Id, f64) callconv(.c) Id = @ptrCast(&objc.objc_msgSend);
    return send(objc.cls("NSNumber"), objc.sel("numberWithDouble:"), v);
}

/// Brings a window in: it settles into `frame` from `rise` points above while fading in, so it enters along
/// the same path `dismiss` takes it out. Under Reduce Motion it only cross-fades. Cancels a pending dismissal.
pub fn present(win: Id, frame: cf.CGRect, rise: f64) void {
    cancelPerform(win, "orderOut:");
    const motion = !reduceMotion();
    var start = frame;
    if (motion) start.origin.y += rise;
    objc.setWindowFrame(win, start, false);
    objc.setF64(win, "setAlphaValue:", 0.0);
    objc.set(win, "orderFrontRegardless", null);
    const animator = objc.get(win, "animator") orelse win;
    if (motion) objc.setWindowFrame(animator, frame, true);
    objc.setF64(animator, "setAlphaValue:", 1.0);
}

/// Takes a window out along its entry path, then orders it out once the animation has run. The window stays
/// interruptible: `present` before the delay elapses cancels the order-out and animates from where it is.
pub fn dismiss(win: Id, rise: f64) void {
    const motion = !reduceMotion();
    const animator = objc.get(win, "animator") orelse win;
    if (motion) {
        var frame = objc.getRect(win, "frame");
        frame.origin.y += rise;
        objc.setWindowFrame(animator, frame, true);
    }
    objc.setF64(animator, "setAlphaValue:", 0.0);
    const send: *const fn (Id, Id, Id, Id, f64) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
    send(win, objc.sel("performSelector:withObject:afterDelay:"), objc.sel("orderOut:"), null, dismiss_s);
}

/// Long enough for the default 0.25 s AppKit animation to finish before the window is ordered out.
const dismiss_s: f64 = 0.3;

/// Cancels a `performSelector:withObject:afterDelay:` request with a nil argument.
pub fn cancelPerform(target: Id, selector: Z) void {
    const send: *const fn (Id, Id, Id, Id, Id) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
    send(objc.cls("NSObject"), objc.sel("cancelPreviousPerformRequestsWithTarget:selector:object:"), target, objc.sel(selector), null);
}

/// Runs `selector` on `target` after `delay_s` on the main run loop, replacing an earlier pending request.
pub fn performLater(target: Id, selector: Z, delay_s: f64) void {
    cancelPerform(target, selector);
    const send: *const fn (Id, Id, Id, Id, f64) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
    send(target, objc.sel("performSelector:withObject:afterDelay:"), objc.sel(selector), null, delay_s);
}

/// A dynamic system color such as `labelColor` or `controlAccentColor`.
pub fn systemColor(name: Z) Id {
    return objc.get(objc.cls("NSColor"), name);
}

/// Pins a window to the light (Aqua) appearance, for surfaces whose design is light in both system modes.
pub fn useLightAppearance(win: Id) void {
    const named: *const fn (Id, Id, Id) callconv(.c) Id = @ptrCast(&objc.objc_msgSend);
    const aqua = named(objc.cls("NSAppearance"), objc.sel("appearanceNamed:"), objc.str("NSAppearanceNameAqua")) orelse return;
    objc.set(win, "setAppearance:", aqua);
}

/// A view in which sibling Liquid Glass surfaces closer than `spacing` points merge and morph into each other.
/// Returns a plain view on releases without Liquid Glass. Add surfaces to the returned `content`.
pub fn mergeContainer(w: f64, h: f64, spacing: f64) ?Surface {
    const content = objc.view("NSView", 0, 0, w, h) orelse return null;
    objc.setUInt(content, "setAutoresizingMask:", autoresize_fill);
    if (!liquidAvailable() or objc.cls("NSGlassEffectContainerView") == null) {
        return .{ .root = content, .content = content, .liquid = false };
    }
    const box = objc.view("NSGlassEffectContainerView", 0, 0, w, h) orelse return null;
    objc.set(box, "setContentView:", content);
    if (respondsTo(box, "setSpacing:")) objc.setF64(box, "setSpacing:", spacing);
    return .{ .root = box, .content = content, .liquid = true };
}

/// Adds the layer that carries the tint above the fallback blur. Returns null for Liquid Glass, which tints natively.
pub fn tintFallback(s: Surface, radius: f64) Id {
    if (s.liquid) return null;
    const frame = objc.getRect(s.root, "frame");
    const tint = objc.view("NSView", 0, 0, frame.size.width, frame.size.height) orelse return null;
    objc.setBool(tint, "setWantsLayer:", true);
    objc.setUInt(tint, "setAutoresizingMask:", autoresize_fill);
    if (objc.get(tint, "layer")) |l| {
        objc.setF64(l, "setCornerRadius:", radius);
        continuousCorners(l);
    }
    objc.set(s.content, "addSubview:", tint);
    return tint;
}

/// Applies `color` (already carrying its alpha) as the surface tint on either backend.
pub fn applyTint(s: Surface, fallback_tint: Id, color: Id) void {
    if (s.liquid) {
        objc.set(s.root, "setTintColor:", color);
        return;
    }
    const layer = objc.get(fallback_tint, "layer") orelse return;
    const cg = if (color != null) objc.get(color, "CGColor") else null;
    objc.set(layer, "setBackgroundColor:", cg);
}

/// `color` with `alpha`, or null when `color` is null.
pub fn withAlpha(color: Id, alpha: f64) Id {
    if (color == null) return null;
    const send: *const fn (Id, Id, f64) callconv(.c) Id = @ptrCast(&objc.objc_msgSend);
    return send(color, objc.sel("colorWithAlphaComponent:"), alpha);
}
