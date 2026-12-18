//! Native macOS frosted-glass Quick API Key & OpenAI Model Settings panel.
const std = @import("std");
const cf = @import("cf.zig");
const objc = @import("mac_objc.zig");
const prefs = @import("model_preferences.zig");
const mac_sys = @import("mac_system.zig");

const Id = objc.Id;
const Z = objc.Z;

pub const OnChanged = *const fn () void;

const State = struct {
    panel: Id = null,
    target: Id = null,
    key_field: Id = null,
    key_badge: Id = null,
    model_popup: Id = null,
    effort_seg: Id = null,
    status_label: Id = null,
    on_changed: ?OnChanged = null,
};

var state: State = .{};

pub fn show(on_changed: ?OnChanged) void {
    state.on_changed = on_changed;
    if (state.panel == null) {
        if (!buildPanel()) return;
    }
    syncFromDisk();
    const app = objc.get(objc.cls("NSApplication"), "sharedApplication");
    objc.setBool(app, "activateIgnoringOtherApps:", true);
    objc.invoke(state.panel, "center");
    objc.set(state.panel, "makeKeyAndOrderFront:", null);
    if (state.key_field != null) objc.set(state.panel, "makeFirstResponder:", state.key_field);
}

pub fn hide() void {
    if (state.panel != null) objc.set(state.panel, "orderOut:", null);
}

pub fn hasKeyConfigured() bool {
    if (std.c.getenv("OPENAI_API_KEY")) |p| {
        if (std.mem.span(p).len > 0) return true;
    }
    var buf: [256]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf);
    return mac_sys.keychainLoad("openai_api_key", &buf) != null;
}

fn buildPanel() bool {
    const cls_id = objc.objc_allocateClassPair(objc.cls("NSObject"), "MoonwakeQuickSettings", 0) orelse return false;
    const methods = [_]struct { name: Z, func: objc.Action }{
        .{ .name = "onSave:", .func = onSave },
        .{ .name = "onPasteSave:", .func = onPasteSave },
        .{ .name = "onRemoveKey:", .func = onRemoveKey },
        .{ .name = "onModelChanged:", .func = onModelChanged },
        .{ .name = "onClose:", .func = onClose },
    };
    for (methods) |m| {
        if (objc.class_addMethod(cls_id, objc.sel(m.name), m.func, "v@:@") == 0) return false;
    }
    objc.objc_registerClassPair(cls_id);
    const target = objc.get(cls_id, "new") orelse return false;

    const w: f64 = 472;
    const h: f64 = 342;
    const win = objc.createPanel(0, 0, w, h, objc.style_titled | objc.style_closable) orelse return false;
    objc.set(win, "setTitle:", objc.str("OpenAI Quick Setup"));
    objc.setInt(win, "setLevel:", objc.level_floating);
    objc.setBool(win, "setTitlebarAppearsTransparent:", true);
    objc.setBool(win, "setMovableByWindowBackground:", true);

    const root = objc.effectView(0, 0, w, h, objc.effect_material_popover, 12) orelse return false;
    objc.set(win, "setContentView:", root);

    const primary = objc.get(objc.cls("NSColor"), "labelColor");
    const secondary = objc.get(objc.cls("NSColor"), "secondaryLabelColor");

    // Header
    const title = objc.label(22, 298, 260, 24, "OpenAI & Reasoning", 16, 0.23, primary);
    const sub = objc.label(22, 278, 340, 18, "Latest OpenAI models + native gpt-live-transcribe voice", 11.5, 0.0, secondary);
    const badge = objc.label(294, 300, 156, 20, "", 11.5, 0.2, secondary);
    objc.setInt(badge, "setAlignment:", 2); // NSTextAlignmentRight
    objc.set(root, "addSubview:", title);
    objc.set(root, "addSubview:", sub);
    objc.set(root, "addSubview:", badge);

    // API Key row
    const key_lbl = objc.label(22, 242, 120, 18, "API Key (Keychain)", 12, 0.2, primary);
    objc.set(root, "addSubview:", key_lbl);

    const field = objc.view("NSSecureTextField", 22, 210, 286, 26) orelse return false;
    objc.set(field, "setPlaceholderString:", objc.str("Paste sk-... or press Paste & Save"));
    objc.set(field, "setFont:", objc.monoFont(12, 0.0));
    objc.set(field, "setTarget:", target);
    const set_act: *const fn (Id, Id, Id) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
    set_act(field, objc.sel("setAction:"), objc.sel("onSave:"));
    objc.set(root, "addSubview:", field);

    const paste_btn = objc.button(316, 208, 134, 30, "Paste & Save", target, "onPasteSave:") orelse return false;
    objc.setInt(paste_btn, "setBezelStyle:", 1);
    if (objc.sfSymbol("doc.on.clipboard", 12, 0.1)) |img| {
        objc.set(paste_btn, "setImage:", img);
        objc.setInt(paste_btn, "setImagePosition:", 2);
    }
    objc.set(root, "addSubview:", paste_btn);

    const remove_btn = objc.button(356, 240, 94, 22, "Remove Key", target, "onRemoveKey:") orelse return false;
    objc.setInt(remove_btn, "setBezelStyle:", 1);
    objc.setInt(remove_btn, "setControlSize:", 1);
    objc.set(root, "addSubview:", remove_btn);

    // Model selector (latest OpenAI models only)
    const model_lbl = objc.label(22, 168, 160, 18, "Model (Latest OpenAI)", 12, 0.2, primary);
    objc.set(root, "addSubview:", model_lbl);

    const popup = objc.view("NSPopUpButton", 20, 136, 432, 28) orelse return false;
    for (prefs.model_labels) |lbl| objc.set(popup, "addItemWithTitle:", objc.str(lbl));
    objc.set(popup, "setTarget:", target);
    set_act(popup, objc.sel("setAction:"), objc.sel("onModelChanged:"));
    objc.set(root, "addSubview:", popup);

    // Reasoning effort segmented control
    const effort_lbl = objc.label(22, 102, 220, 18, "Reasoning Effort", 12, 0.2, primary);
    objc.set(root, "addSubview:", effort_lbl);

    const seg = objc.view("NSSegmentedControl", 22, 68, 428, 28) orelse return false;
    objc.setInt(seg, "setSegmentCount:", prefs.effort_labels.len);
    objc.setInt(seg, "setSegmentStyle:", 1);
    const set_seg_lbl: *const fn (Id, Id, Id, isize) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
    const set_seg_w: *const fn (Id, Id, f64, isize) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
    for (prefs.effort_labels, 0..) |lbl, idx| {
        set_seg_lbl(seg, objc.sel("setLabel:forSegment:"), objc.str(lbl), @intCast(idx));
        set_seg_w(seg, objc.sel("setWidth:forSegment:"), 69.0, @intCast(idx));
    }
    objc.set(root, "addSubview:", seg);

    // Status message
    const status = objc.label(22, 42, 428, 18, "", 11.5, 0.0, secondary);
    objc.set(root, "addSubview:", status);

    // Action row
    const close_btn = objc.button(262, 12, 84, 28, "Close", target, "onClose:") orelse return false;
    objc.setInt(close_btn, "setBezelStyle:", 1);
    objc.set(close_btn, "setKeyEquivalent:", objc.str("\x1b"));
    objc.set(root, "addSubview:", close_btn);

    const save_btn = objc.button(354, 12, 96, 28, "Save", target, "onSave:") orelse return false;
    objc.setInt(save_btn, "setBezelStyle:", 1);
    objc.set(save_btn, "setKeyEquivalent:", objc.str("\r"));
    objc.set(root, "addSubview:", save_btn);

    state.panel = win;
    state.target = target;
    state.key_field = field;
    state.key_badge = badge;
    state.model_popup = popup;
    state.effort_seg = seg;
    state.status_label = status;
    return true;
}

fn syncFromDisk() void {
    const choice = prefs.load().normalized();
    objc.setInt(state.model_popup, "selectItemAtIndex:", @intCast(choice.model));
    objc.setInt(state.effort_seg, "setSelectedSegment:", @intCast(choice.effort));
    updateNoneAvailability(choice.model);
    refreshKeyBadge();
    setStatus("Changes apply immediately to active and future sessions.", false);
}

fn refreshKeyBadge() void {
    if (std.c.getenv("OPENAI_API_KEY")) |p| {
        if (std.mem.span(p).len > 0) {
            objc.set(state.key_badge, "setStringValue:", objc.str("● Env key active"));
            objc.set(state.key_badge, "setTextColor:", objc.get(objc.cls("NSColor"), "systemGreenColor"));
            return;
        }
    }
    var buf: [256]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf);
    if (mac_sys.keychainLoad("openai_api_key", &buf) != null) {
        objc.set(state.key_badge, "setStringValue:", objc.str("● Keychain ready"));
        objc.set(state.key_badge, "setTextColor:", objc.get(objc.cls("NSColor"), "systemGreenColor"));
    } else {
        objc.set(state.key_badge, "setStringValue:", objc.str("● No API key"));
        objc.set(state.key_badge, "setTextColor:", objc.get(objc.cls("NSColor"), "systemOrangeColor"));
    }
}

fn updateNoneAvailability(model_idx: usize) void {
    const allow_none = prefs.Choice.supportsNone(model_idx);
    const none_idx: isize = @intCast(prefs.efforts.len - 1);
    const set_en: *const fn (Id, Id, u8, isize) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
    set_en(state.effort_seg, objc.sel("setEnabled:forSegment:"), if (allow_none) 1 else 0, none_idx);
    if (!allow_none and objc.getInt(state.effort_seg, "selectedSegment") == none_idx) {
        objc.setInt(state.effort_seg, "setSelectedSegment:", 0);
    }
}

fn setStatus(msg: Z, is_err: bool) void {
    objc.set(state.status_label, "setStringValue:", objc.str(msg));
    const col = if (is_err) objc.get(objc.cls("NSColor"), "systemRedColor") else objc.get(objc.cls("NSColor"), "secondaryLabelColor");
    objc.set(state.status_label, "setTextColor:", col);
}

fn readChoice() prefs.Choice {
    const m = objc.getInt(state.model_popup, "indexOfSelectedItem");
    const e = objc.getInt(state.effort_seg, "selectedSegment");
    return (prefs.Choice{
        .model = if (m >= 0) @intCast(m) else 0,
        .effort = if (e >= 0) @intCast(e) else 0,
    }).normalized();
}

fn onModelChanged(_: Id, _: Id, _: Id) callconv(.c) void {
    const m = objc.getInt(state.model_popup, "indexOfSelectedItem");
    if (m >= 0) updateNoneAvailability(@intCast(m));
}

fn onPasteSave(_: Id, _: Id, _: Id) callconv(.c) void {
    var buf: [256]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf);
    const key = objc.clipboardText(&buf) orelse {
        setStatus("Clipboard is empty or too long.", true);
        return;
    };
    if (!prefs.validKey(key)) {
        setStatus("Clipboard does not contain a valid sk-... OpenAI key.", true);
        return;
    }
    if (!mac_sys.keychainSave("openai_api_key", key)) {
        setStatus("macOS Keychain rejected saving the key.", true);
        return;
    }
    objc.set(state.key_field, "setStringValue:", objc.str(""));
    _ = prefs.save(readChoice());
    refreshKeyBadge();
    setStatus("API key pasted & saved to Keychain.", false);
    if (state.on_changed) |cb| cb();
}

fn onRemoveKey(_: Id, _: Id, _: Id) callconv(.c) void {
    _ = mac_sys.keychainDelete("openai_api_key");
    refreshKeyBadge();
    setStatus("Stored Keychain API key removed.", false);
    if (state.on_changed) |cb| cb();
}

fn onSave(_: Id, _: Id, _: Id) callconv(.c) void {
    const choice = readChoice();
    const value = objc.get(state.key_field, "stringValue");
    if (value != null) {
        const length = cf.CFStringGetLength(value.?);
        if (length > 0) {
            var buf: [257]u8 = undefined;
            defer std.crypto.secureZero(u8, &buf);
            var used: cf.CFIndex = 0;
            const converted = cf.CFStringGetBytes(value.?, .{ .location = 0, .length = length }, cf.kCFStringEncodingUTF8, 0, 0, &buf, @intCast(buf.len), &used);
            if (converted != length or used > 256) {
                setStatus("API key is too long or invalid (max 256 bytes).", true);
                return;
            }
            const raw = buf[0..@intCast(used)];
            const key = std.mem.trim(u8, raw, " \t\r\n");
            if (key.len > 0) {
                if (!prefs.validKey(key)) {
                    setStatus("Enter a valid OpenAI key starting with sk- or leave blank.", true);
                    return;
                }
                if (!mac_sys.keychainSave("openai_api_key", key)) {
                    setStatus("Keychain could not save the key. Check permissions.", true);
                    return;
                }
                objc.set(state.key_field, "setStringValue:", objc.str(""));
            }
        }
    }
    if (!prefs.save(choice)) {
        setStatus("Could not save model preferences.", true);
        return;
    }
    refreshKeyBadge();
    setStatus("Saved and applied.", false);
    if (state.on_changed) |cb| cb();
    hide();
}

fn onClose(_: Id, _: Id, _: Id) callconv(.c) void {
    hide();
}
