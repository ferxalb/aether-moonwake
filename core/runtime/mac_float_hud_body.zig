//! The expandable body of the floating bar (confirmation request, guidance, activity, the field when it moves
//! below the header, Allow and Deny) and the window that grows with it. The window's top edge and the header never
//! move: the bar only extends downward, clamped to the display it is on.
const std = @import("std");
const cf = @import("cf.zig");
const objc = @import("mac_objc.zig");
const glass = @import("mac_glass.zig");
const layout = @import("mac_hud_layout.zig");
const model = @import("mac_hud_model.zig");
const place = @import("mac_float_place.zig");
const timeline = @import("mac_float_hud_timeline.zig");
const rich = @import("mac_float_hud_confirm.zig");
const st = @import("mac_float_hud_state.zig");
const sync = @import("sync.zig");

const Id = objc.Id;
const hud = &st.hud;

/// Points the bar travels while appearing and disappearing.
pub const rise: f64 = 6;

pub fn put(v: Id, r: layout.Rect) void {
    const f = layout.flip(layout.max_height, r);
    objc.setFrame(v, .{ .origin = .{ .x = f.x, .y = f.y }, .size = .{ .width = f.w, .height = f.h } });
}

/// Shows or hides a view. A view that appears fades in with the surrounding animation group.
pub fn show(v: Id, on: bool) void {
    const hidden = objc.getBool(v, "isHidden");
    if (on == !hidden) return;
    objc.setBool(v, "setHidden:", !on);
    if (on and hud.visible and !glass.reduceMotion()) {
        objc.setF64(v, "setAlphaValue:", 0.0);
        objc.setF64(glass.animator(v), "setAlphaValue:", 1.0);
    } else {
        objc.setF64(v, "setAlphaValue:", 1.0);
    }
}

/// Sets a label's text when it differs from what `slot` last applied, so a steady state makes no AppKit call.
pub fn setText(label: Id, slot: *Cache, text: []const u8) void {
    setVia(label, "setStringValue:", slot, text);
}

/// Same as `setText` for a button title.
pub fn setTitle(button: Id, slot: *Cache, text: []const u8) void {
    setVia(button, "setTitle:", slot, text);
}

fn setVia(obj: Id, selector: objc.Z, slot: *Cache, text: []const u8) void {
    const cut = model.utf8Prefix(text, slot.buf.len);
    if (slot.valid and std.mem.eql(u8, slot.buf[0..slot.len], cut)) return;
    @memcpy(slot.buf[0..cut.len], cut);
    slot.len = cut.len;
    slot.valid = true;
    objc.set(obj, selector, objc.strSlice(cut));
}

pub const Cache = struct {
    buf: [1024]u8 = undefined,
    len: usize = 0,
    valid: bool = false,

    pub fn reset(c: *Cache) void {
        c.valid = false;
    }
};

/// Height of a wrapping label laid out `w` points wide, at most `cap`.
pub fn textHeight(label: Id, w: f64, cap: f64) f64 {
    const cell = objc.get(label, "cell");
    const send: *const fn (Id, Id, cf.CGRect) callconv(.c) cf.CGSize = @ptrCast(&objc.objc_msgSend);
    const sz = send(cell, objc.sel("cellSizeForBounds:"), .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = w, .height = 10000 } });
    return @min(cap, @ceil(sz.height));
}

/// The width a text button needs for its title, at least `min`.
pub fn buttonWidth(b: Id, min: f64) f64 {
    objc.invoke(b, "sizeToFit");
    return @max(min, @ceil(objc.getRect(b, "frame").size.width) + 8);
}

pub const Plan = struct {
    body: layout.Body,
    show_text: bool,
    show_request: bool,
    show_activity: bool,
    show_input: bool,
    show_buttons: bool,
};

var body_cache: Cache = .{};
var deny_cache: Cache = .{};
var allow_cache: Cache = .{};
var field_bezel_body: bool = false;

/// Fills the body views from the stored view model and returns the plan; the caller places the header and window.
pub fn plan(field_in_body: bool) Plan {
    const vm = &hud.vm;
    const v = &hud.v;
    const notice = hud.notice[0..hud.notice_len];
    const text = if (vm.body.len > 0) vm.body else if ((vm.mode == .idle or vm.mode == .listening) and notice.len > 0) notice else "";
    const show_activity = hud.expanded and vm.show_disclosure;
    const buttons = vm.mode == .confirm;

    var text_h: f64 = 0;
    if (text.len > 0) {
        const styled = if (vm.mode == .confirm) rich.build(hud.lang, &vm.meta) else null;
        if (styled != null) {
            objc.set(v.body, "setAttributedStringValue:", styled);
            body_cache.reset(); // the next plain text must be written again
        } else {
            setText(v.body, &body_cache, text);
        }
        objc.set(v.body, "setTextColor:", glass.systemColor(if (vm.mode == .confirm) "labelColor" else "secondaryLabelColor"));
        text_h = textHeight(v.body, layout.body_w, 150);
    }
    var act_h: f64 = 0;
    var req_h: f64 = 0;
    if (show_activity) {
        const m = timeline.fill(&v.tl, &hud.activity, vm.task_id, hud.lang);
        req_h = m.request_h;
        act_h = m.visible_h;
    }
    var deny_w: f64 = 80;
    var allow_w: f64 = 80;
    if (buttons) {
        setTitle(v.deny, &deny_cache, st.t(.deny));
        const verb = model.actionName(vm.meta.what);
        setTitle(v.allow, &allow_cache, st.t(verb orelse .allow));
        deny_w = buttonWidth(v.deny, 80);
        allow_w = buttonWidth(v.allow, 80);
    }
    const b = layout.body(.{ .text_h = text_h, .request_h = req_h, .activity_h = act_h, .input = field_in_body, .buttons = buttons, .deny_w = deny_w, .allow_w = allow_w });
    return .{ .body = b, .show_text = text_h > 0, .show_request = show_activity and req_h > 0, .show_activity = show_activity, .show_input = field_in_body, .show_buttons = buttons };
}

/// Places and shows the body views of `p`.
pub fn place_views(p: Plan) void {
    const v = &hud.v;
    const b = p.body;
    show(v.rule, b.height > layout.row_h);
    if (b.height > layout.row_h) put(v.rule, b.rule);
    show(v.body, p.show_text);
    if (p.show_text) put(v.body, b.text);
    show(v.tl.req_head, p.show_request);
    show(v.tl.req_text, p.show_request);
    if (p.show_request) {
        put(v.tl.req_head, b.request_head);
        put(v.tl.req_text, b.request);
    }
    show(v.tl.act_head, p.show_activity);
    show(v.tl.scroll, p.show_activity);
    if (p.show_activity) {
        put(v.tl.act_head, b.activity_head);
        put(v.tl.scroll, b.activity);
    }
    show(v.deny, p.show_buttons);
    show(v.allow, p.show_buttons);
    if (p.show_buttons) {
        put(v.deny, b.deny);
        put(v.allow, b.allow);
    }
    if (p.show_input) {
        if (!field_bezel_body) {
            objc.setBool(v.field, "setBezeled:", true);
            objc.setUInt(v.field, "setBezelStyle:", 1); // NSTextFieldRoundedBezel
            objc.setBool(v.field, "setDrawsBackground:", true);
            objc.set(v.field, "setFont:", objc.font(13.0, 0.0));
            field_bezel_body = true;
        }
        put(v.field, b.input);
    } else if (field_bezel_body) {
        objc.setBool(v.field, "setBezeled:", false);
        objc.setBool(v.field, "setDrawsBackground:", false);
        objc.set(v.field, "setFont:", objc.font(15.0, 0.0));
        field_bezel_body = false;
    }
}

/// Forgets cached label text, so the next render writes every label (after a language change or a rebuild).
pub fn resetCaches() void {
    for ([_]*Cache{ &body_cache, &deny_cache, &allow_cache }) |c| c.reset();
}

// ------------------------------------------------------------------------------------------------ window

fn width() f64 {
    return layout.width;
}

fn visibleFrameOfWindow() cf.CGRect {
    if (objc.get(hud.v.win, "screen")) |s| return objc.getRect(s, "visibleFrame");
    return objc.pointerScreenVisibleFrame();
}

fn settled() bool {
    return sync.now() >= hud.anim_until_ns;
}

/// Where the top edge and center are now: the stored target, or the live frame when the user dragged the bar.
fn basePin() place.Pin {
    const cur = objc.getRect(hud.v.win, "frame");
    if (settled() and place.dragged(cur.origin, hud.placed)) return place.pinOf(cur);
    return .{ .center_x = hud.placed.x + layout.width * 0.5, .top = hud.placed.y + hud.window_h };
}

/// Frame for a bar `h` tall: on the invoking display, or where the user left it while that is still on screen.
pub fn homeFrame(h: f64) cf.CGRect {
    const vis = objc.pointerScreenVisibleFrame();
    const anchor: place.Anchor = if (hud.pin) |p| (if (p.center_x >= vis.origin.x and p.center_x <= vis.origin.x + vis.size.width) .{ .pinned = p } else .top_center) else .top_center;
    return place.frameFor(vis, @min(width(), vis.size.width - 32), h, layout.top_gap, anchor);
}

/// Resizes the window to `h` keeping its top edge, animated unless Reduce Motion is on.
pub fn resize(h: f64) void {
    if (h == hud.window_h) return;
    const frame = place.frameFor(visibleFrameOfWindow(), layout.width, h, layout.top_gap, .{ .pinned = basePin() });
    hud.window_h = h;
    hud.placed = frame.origin;
    if (!hud.visible) {
        objc.setWindowFrame(hud.v.win, frame, false);
        return;
    }
    const motion = !glass.reduceMotion();
    if (motion) hud.anim_until_ns = sync.now() + 250 * std.time.ns_per_ms;
    glass.beginGroup(glass.move_s);
    objc.setWindowFrame(glass.animator(hud.v.win), frame, true);
    glass.endGroup();
    glass.cancelPerform(hud.target, "onShadow:");
    glass.performLater(hud.target, "onShadow:", if (motion) glass.move_s + 0.05 else 0.0);
}
