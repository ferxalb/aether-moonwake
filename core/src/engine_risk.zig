//! Risk of a queued action, from everything the engine knows: the proposal's own risk, the target's label and
//! secure flag, the key combination, and, for keys that activate what they land on (Return, Enter, Space, or text
//! ending in a line break), the control they would activate in the accessibility mirror.
//!
//! Inheritance rules, all conservative (union of every rule that applies):
//!   1. a focused pressable control (not editable): Return or Space activates it, so the key takes its label risk;
//!   2. Return with a modal dialog in the mirror: the default button is unknown, so take the union of the
//!      consequential pressable controls inside the dialog;
//!   3. Return in a focused editable element while a visible send/pay control is in the target window: the form or
//!      composer submits.
//! Without a focused element or a modal dialog the key stays routine, as before.
//!
//! Bounds: one pass over the mirror (at most Config.max_elements) per key or submitting text proposal, at most two
//! when a modal dialog is present. Proposals arrive at human pace, so nothing is cached.
const abi = @import("abi.zig");
const elements = @import("elements.zig");
const policy = @import("policy.zig");
const policy_keys = @import("policy_keys.zig");
const hub_engine = @import("engine.zig");

const Engine = hub_engine.Engine;
const Action = hub_engine.Action;
const Element = elements.Element;
const Rect = abi.Rect;
const Cat = policy.Cat;

/// Risk level of `a`, at least its proposed risk.
pub fn actionRisk(e: *const Engine, a: *const Action) u32 {
    var risk = a.p.risk;
    var cats: u32 = 0;
    if (a.p.target != 0) {
        if (e.store.get(a.p.target)) |el| {
            const secure = el.flags & abi.AxFlag.secure != 0;
            if (secure and typesOrActivates(a.p.kind)) risk = @max(risk, e.cfg.confirm_risk);
            // Model output is untrusted: always classify the target element's label in Zig policy.
            cats |= policy.classify(labelOf(el), a.p.kind, secure).cats;
        }
    }
    cats |= keyCats(e, a);
    if (a.p.target == 0 and isClick(a.p.kind)) cats |= pointCats(e, a.p.x, a.p.y);
    return @max(risk, policy.levelFor(cats, e.intent_cats));
}

fn isClick(kind: u32) bool {
    return switch (kind) {
        abi.ActionKind.click, abi.ActionKind.double_click, abi.ActionKind.bg_click, abi.ActionKind.bg_double_click => true,
        else => false,
    };
}

/// A pixel click names no element: classify every visible pressable control under the point.
fn pointCats(e: *const Engine, x: i32, y: i32) u32 {
    var cats: u32 = 0;
    for (e.store.elems, e.store.live) |*el, live| {
        if (live and pressable(el) and visible(el) and inside(el.frame, .{ .x = x, .y = y, .w = 0, .h = 0 }))
            cats |= policy.textCats(labelOf(el));
    }
    return cats;
}

fn typesOrActivates(kind: u32) bool {
    return switch (kind) {
        abi.ActionKind.type_text, abi.ActionKind.click, abi.ActionKind.set_value, abi.ActionKind.ax_press, abi.ActionKind.bg_click, abi.ActionKind.bg_type => true,
        else => false,
    };
}

fn labelOf(el: *const Element) []const u8 {
    return el.label[0..el.label_len];
}

fn keyCats(e: *const Engine, a: *const Action) u32 {
    const k = a.p.kind;
    const inherit: policy_keys.Inherit = if (k == abi.ActionKind.key or k == abi.ActionKind.bg_key) blk: {
        const kr = policy_keys.classifyKey(a.p.arg);
        if (kr.cats != 0 and !(kr.text_edit and focusedEditable(e))) return kr.cats;
        break :blk kr.inherit;
    } else if ((k == abi.ActionKind.type_text or k == abi.ActionKind.bg_type) and
        policy_keys.textSubmits(a.text[0..a.text_len])) .enter else .none;
    if (inherit == .none) return 0;
    return inheritedCats(e, inherit == .enter, windowBounds(e, a.p.window_id));
}

fn focusedEditable(e: *const Engine) bool {
    for (e.store.elems, e.store.live) |*el, live| {
        if (live and el.flags & abi.AxFlag.focused != 0 and el.flags & abi.AxFlag.editable != 0) return true;
    }
    return false;
}

fn windowBounds(e: *const Engine, window_id: u64) ?Rect {
    const w = e.windows.get(window_id) orelse return null;
    return w.bounds;
}

/// Controls a Return or Space press acts on. Roles are elements_query.roleName codes; elements that expose a
/// press action count too, unless they are editable.
fn pressable(el: *const Element) bool {
    if (el.flags & abi.AxFlag.editable != 0) return false;
    return switch (el.role) {
        2, 6, 7, 8, 9, 10, 13 => true, // button, checkbox, radio, popup, menu item, link, tab
        else => el.flags & abi.AxFlag.has_action != 0,
    };
}

fn visible(el: *const Element) bool {
    return el.flags & abi.AxFlag.offscreen == 0 and el.frame.w > 0 and el.frame.h > 0;
}

fn inside(outer: Rect, r: Rect) bool {
    return r.x >= outer.x and r.y >= outer.y and
        @as(i64, r.x) + r.w <= @as(i64, outer.x) + outer.w and
        @as(i64, r.y) + r.h <= @as(i64, outer.y) + outer.h;
}

fn inheritedCats(e: *const Engine, enter: bool, window: ?Rect) u32 {
    var cats: u32 = 0;
    var editable_focus = false;
    var submit_cats: u32 = 0; // send/pay controls visible in the target window (rule 3)
    var modal = false;
    for (e.store.elems, e.store.live) |*el, live| {
        if (!live) continue;
        if (el.flags & abi.AxFlag.modal != 0 and visible(el)) modal = true;
        if (el.flags & abi.AxFlag.focused != 0) {
            if (pressable(el)) cats |= policy.classify(labelOf(el), abi.ActionKind.ax_press, false).cats; // rule 1
            if (el.flags & abi.AxFlag.editable != 0) editable_focus = true;
        }
        if (enter and pressable(el) and visible(el) and (window == null or inside(window.?, el.frame))) {
            submit_cats |= policy.textCats(labelOf(el)) & (Cat.send | Cat.pay);
        }
    }
    if (!enter) return cats;
    if (editable_focus) cats |= submit_cats; // rule 3
    if (modal) cats |= modalCats(e); // rule 2
    return cats;
}

/// Most modal elements whose contents are scanned per proposal. If a toolkit marks more elements modal (for
/// example every descendant of a dialog), the scan falls back to one pass over every visible pressable control,
/// so the cost stays at most `max_modal_scans + 2` passes over the mirror.
const max_modal_scans = 2;

/// Union of the consequential pressable controls inside visible modal dialogs.
fn modalCats(e: *const Engine) u32 {
    var cats: u32 = 0;
    var scans: u32 = 0;
    for (e.store.elems, e.store.live) |*dlg, dlive| {
        if (!dlive or dlg.flags & abi.AxFlag.modal == 0 or !visible(dlg)) continue;
        if (scans == max_modal_scans) {
            // More modal containers than scanned: fall back to every visible pressable control (conservative).
            for (e.store.elems, e.store.live) |*el, live| {
                if (live and pressable(el) and visible(el)) cats |= policy.textCats(labelOf(el));
            }
            return cats;
        }
        scans += 1;
        for (e.store.elems, e.store.live) |*el, live| {
            if (live and el != dlg and pressable(el) and visible(el) and inside(dlg.frame, el.frame)) {
                cats |= policy.textCats(labelOf(el));
            }
        }
    }
    return cats;
}
