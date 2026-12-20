//! Small AppKit building blocks shared by the welcome and Settings windows: a standard titled window, wrapped labels
//! measured by the text system, grouped rows on the system's own fill colors, and the system switch, popup and
//! segmented controls. Everything adapts through system colors and materials, so appearance, Increase Contrast and
//! Reduce Transparency are the system's. Frames are computed here from top to bottom; nothing polls or animates.
const std = @import("std");
const cf = @import("cf.zig");
const objc = @import("mac_objc.zig");

const Id = objc.Id;
const Z = objc.Z;

pub const style_titled: usize = 1 << 0;
pub const style_closable: usize = 1 << 1;
pub const style_miniaturizable: usize = 1 << 2;
pub const style_full_size_content: usize = 1 << 15;

pub const row_h: f64 = 38;
pub const pad: f64 = 14;

pub fn setSize(obj: Id, selector: Z, w: f64, h: f64) void {
    const send: *const fn (Id, Id, cf.CGSize) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
    send(obj, objc.sel(selector), .{ .width = w, .height = h });
}

/// An ordinary titled `NSWindow` (never an `NSPanel`, and visible to screen capture so the user can share a window).
pub fn window(w: f64, h: f64, style: usize, title: []const u8) Id {
    const alloc = objc.get(objc.cls("NSWindow"), "alloc") orelse return null;
    const init: *const fn (Id, Id, cf.CGRect, usize, usize, u8) callconv(.c) Id = @ptrCast(&objc.objc_msgSend);
    const rect: cf.CGRect = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = w, .height = h } };
    const win = init(alloc, objc.sel("initWithContentRect:styleMask:backing:defer:"), rect, style, 2, 0) orelse return null;
    objc.setBool(win, "setReleasedWhenClosed:", false);
    objc.set(win, "setTitle:", objc.strSlice(title));
    return win;
}

pub fn color(name: Z) Id {
    return objc.get(objc.cls("NSColor"), name);
}

pub fn a11y(view: Id, label_text: []const u8) void {
    objc.set(view, "setAccessibilityLabel:", objc.strSlice(label_text));
}

/// A non-editable label that wraps at `width`; the returned frame height is what the text needs.
pub fn text(s: []const u8, width: f64, size: f64, weight: f64, col: Id) Id {
    const lbl = objc.label(0, 0, width, 20, "", size, weight, col) orelse return null;
    objc.set(lbl, "setStringValue:", objc.strSlice(s));
    objc.setInt(lbl, "setLineBreakMode:", 0); // NSLineBreakByWordWrapping
    objc.setBool(lbl, "setUsesSingleLineMode:", false);
    objc.setF64(lbl, "setPreferredMaxLayoutWidth:", width);
    const cell = objc.get(lbl, "cell");
    const fit: *const fn (Id, Id, cf.CGRect) callconv(.c) cf.CGSize = @ptrCast(&objc.objc_msgSend);
    const sz = fit(cell, objc.sel("cellSizeForBounds:"), .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = width, .height = 10000 } });
    objc.setFrame(lbl, .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = width, .height = @ceil(sz.height) } });
    return lbl;
}

pub fn height(v: Id) f64 {
    return objc.getRect(v, "frame").size.height;
}

pub fn place(v: Id, x: f64, y: f64) void {
    var f = objc.getRect(v, "frame");
    f.origin = .{ .x = x, .y = y };
    objc.setFrame(v, f);
}

/// A vertical flow in a parent of fixed size. `y` is the distance already used from the top edge.
pub const Flow = struct {
    parent: Id,
    w: f64,
    h: f64,
    y: f64 = 0,

    pub fn add(f: *Flow, v: Id, x: f64) void {
        const vh = height(v);
        place(v, x, f.h - f.y - vh);
        objc.set(f.parent, "addSubview:", v);
        f.y += vh;
    }

    pub fn gap(f: *Flow, n: f64) void {
        f.y += n;
    }
};

/// A rounded group of rows on the system's quaternary fill, like a grouped list in System Settings. Rows grow to fit
/// their text; views are positioned when the group is finished, once its total height is known.
pub const Group = struct {
    box: Id,
    inner: Id,
    w: f64,
    rows: usize = 0,
    cap: usize,
    used: f64 = 0,
    n: usize = 0,
    views: [max_views]Id = undefined,
    /// Distance from the group's top edge to the view's vertical center line of its row, and its own placement.
    tops: [max_views]f64 = undefined,
    x: [max_views]f64 = undefined,

    const max_views = 24;

    pub fn begin(w: f64, cap: usize) ?Group {
        const box = objc.view("NSBox", 0, 0, w, row_h * @as(f64, @floatFromInt(cap))) orelse return null;
        objc.setInt(box, "setBoxType:", 4); // NSBoxCustom
        objc.setInt(box, "setBorderType:", 0);
        objc.setF64(box, "setBorderWidth:", 0);
        objc.setF64(box, "setCornerRadius:", 10);
        objc.set(box, "setFillColor:", color("quaternarySystemFillColor"));
        setSize(box, "setContentViewMargins:", 0, 0);
        const inner = objc.get(box, "contentView") orelse return null;
        return .{ .box = box, .inner = inner, .w = w, .cap = cap };
    }

    fn put(g: *Group, v: Id, x: f64, top: f64) void {
        std.debug.assert(g.n < max_views);
        g.views[g.n] = v;
        g.x[g.n] = x;
        g.tops[g.n] = top;
        g.n += 1;
    }

    /// A row with a title on the left and `control` (sized by the caller) on the right. `detail` goes under the
    /// title in secondary text. The row is as tall as its text needs, never shorter than `row_h`.
    pub fn row(g: *Group, title: []const u8, detail: []const u8, control: Id) void {
        std.debug.assert(g.rows < g.cap);
        const cw: f64 = if (control != null) objc.getRect(control, "frame").size.width else 0;
        const tw = g.w - 2 * pad - cw - (if (cw > 0) pad else 0);
        const t = text(title, tw, 13, 0.0, color("labelColor"));
        const d: Id = if (detail.len == 0) null else text(detail, tw, 11, 0.0, color("secondaryLabelColor"));
        const text_h = height(t) + (if (d != null) height(d) else 0);
        const rh = @max(row_h, text_h + 14);
        const mid = g.used + rh / 2; // distance from the top to the row's center line
        g.put(t, pad, mid - text_h / 2);
        if (d != null) g.put(d, pad, mid - text_h / 2 + height(t));
        if (control != null) g.put(control, g.w - pad - cw, mid - height(control) / 2);
        g.used += rh;
        g.rows += 1;
    }

    pub fn finish(g: *Group) Id {
        const h = g.used;
        for (0..g.n) |i| {
            const v = g.views[i];
            place(v, g.x[i], h - g.tops[i] - height(v));
            objc.set(g.inner, "addSubview:", v);
        }
        objc.setFrame(g.box, .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = g.w, .height = h } });
        return g.box;
    }
};

pub fn sectionTitle(s: []const u8, width: f64) Id {
    return text(s, width, 13, 0.4, color("labelColor"));
}

pub fn footnote(s: []const u8, width: f64) Id {
    return text(s, width, 11, 0.0, color("secondaryLabelColor"));
}

fn bindAction(ctl: Id, target: Id, action: Z, tag: isize) void {
    objc.set(ctl, "setTarget:", target);
    const set_act: *const fn (Id, Id, Id) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
    set_act(ctl, objc.sel("setAction:"), objc.sel(action));
    objc.setInt(ctl, "setTag:", tag);
}

pub fn switchControl(on: bool, target: Id, action: Z, label: []const u8) Id {
    const sw = objc.view("NSSwitch", 0, 0, 38, 22) orelse return null;
    objc.setInt(sw, "setState:", if (on) 1 else 0);
    bindAction(sw, target, action, 0);
    a11y(sw, label);
    return sw;
}

pub fn pushButton(title: []const u8, w: f64, target: Id, action: Z, tag: isize) Id {
    const b = objc.view("NSButton", 0, 0, w, 24) orelse return null;
    objc.set(b, "setTitle:", objc.strSlice(title));
    objc.setInt(b, "setBezelStyle:", 1); // rounded
    bindAction(b, target, action, tag);
    return b;
}

/// A popup of `items`, with `selected` chosen. The tag carries what the action needs to tell popups apart.
pub fn popup(items: []const []const u8, selected: usize, w: f64, target: Id, action: Z, tag: isize, label: []const u8) Id {
    const p = objc.view("NSPopUpButton", 0, 0, w, 24) orelse return null;
    for (items) |it| objc.set(p, "addItemWithTitle:", objc.strSlice(it));
    objc.setInt(p, "selectItemAtIndex:", @intCast(selected));
    bindAction(p, target, action, tag);
    a11y(p, label);
    return p;
}

pub fn segmented(items: []const []const u8, selected: usize, w: f64, target: Id, action: Z, label: []const u8) Id {
    const s = objc.view("NSSegmentedControl", 0, 0, w, 24) orelse return null;
    objc.setInt(s, "setSegmentCount:", @intCast(items.len));
    const set_lbl: *const fn (Id, Id, Id, isize) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
    for (items, 0..) |it, i| set_lbl(s, objc.sel("setLabel:forSegment:"), objc.strSlice(it), @intCast(i));
    objc.setInt(s, "setSelectedSegment:", @intCast(selected));
    objc.setInt(s, "setTrackingMode:", 0); // select one
    bindAction(s, target, action, 0);
    a11y(s, label);
    return s;
}

/// A small colored dot, used for live permission status (the state is also written in text, never color alone).
pub fn dot(granted: ?bool) Id {
    const d = objc.view("NSView", 0, 0, 10, 10) orelse return null;
    objc.setBool(d, "setWantsLayer:", true);
    if (objc.get(d, "layer")) |l| {
        objc.setF64(l, "setCornerRadius:", 5);
        const name: Z = if (granted) |g| (if (g) "systemGreenColor" else "systemOrangeColor") else "tertiaryLabelColor";
        if (objc.get(color(name), "CGColor")) |cg| objc.set(l, "setBackgroundColor:", cg);
    }
    return d;
}

/// Replaces every subview of `v` (used to rebuild a pane after a language or state change).
pub fn clear(v: Id) void {
    const subs = objc.get(v, "subviews") orelse return;
    const copy = objc.get(subs, "copy") orelse return;
    const count: *const fn (Id, Id) callconv(.c) usize = @ptrCast(&objc.objc_msgSend);
    const at: *const fn (Id, Id, usize) callconv(.c) Id = @ptrCast(&objc.objc_msgSend);
    const n = count(copy, objc.sel("count"));
    for (0..n) |i| objc.invoke(at(copy, objc.sel("objectAtIndex:"), i), "removeFromSuperview");
    _ = objc.get(copy, "release");
}

/// Registers a class with `methods` (all `v@:@`-style actions) and returns a new instance, or null.
pub const Action = struct { name: Z, func: objc.Action };

pub fn makeTarget(class_name: Z, methods: []const Action) Id {
    if (objc.cls(class_name)) |existing| return objc.get(existing, "new");
    const cls_id = objc.objc_allocateClassPair(objc.cls("NSObject"), class_name, 0) orelse return null;
    for (methods) |m| {
        if (objc.class_addMethod(cls_id, objc.sel(m.name), m.func, "v@:@") == 0) return null;
    }
    objc.objc_registerClassPair(cls_id);
    return objc.get(cls_id, "new");
}

/// The language the system asks for, as a supported language (English when unsupported).
pub fn systemLanguage() @import("mac_hud_strings.zig").Lang {
    const strings = @import("mac_hud_strings.zig");
    const langs = objc.get(objc.cls("NSLocale"), "preferredLanguages") orelse return .en;
    const first = objc.get(langs, "firstObject") orelse return .en;
    var buf: [32]u8 = undefined;
    return strings.langFromTag(cf.toUtf8(first, &buf));
}

/// "Reduce Transparency" or "Increase Contrast" asks for opaque, high-contrast surfaces.
pub fn wantsOpaque() bool {
    const ws = objc.get(objc.cls("NSWorkspace"), "sharedWorkspace") orelse return false;
    return objc.getBool(ws, "accessibilityDisplayShouldReduceTransparency") or objc.getBool(ws, "accessibilityDisplayShouldIncreaseContrast");
}
