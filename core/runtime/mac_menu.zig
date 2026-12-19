//! Main-thread AppKit entry point for the macOS menu bar & floating voice assistant.
const std = @import("std");
const objc = @import("mac_objc.zig");
const prefs = @import("model_preferences.zig");
const session = @import("mac_session.zig");
const hotkey = @import("mac_hotkey.zig");

const Id = objc.Id;
const Z = objc.Z;

const MenuState = struct {
    toggle_item: Id = null,
    model_items: [prefs.models.len]Id = @splat(null),
    effort_items: [prefs.efforts.len]Id = @splat(null),
};

var ui: MenuState = .{};

pub fn run() u8 {
    // Keep AppKit out of headless startup. The framework stays loaded until exit.
    if (!objc.loadAppKit()) return 3;
    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);

    const app = objc.get(objc.cls("NSApplication"), "sharedApplication") orelse return 3;
    // A menu bar app without a Dock icon, as LSUIElement declares for the bundle. A bare binary has no Info.plist,
    // and without an explicit policy macOS never gives its windows keyboard focus.
    const accessory_policy: isize = 1; // NSApplicationActivationPolicyAccessory
    objc.setInt(app, "setActivationPolicy:", accessory_policy);
    const bar = objc.get(objc.cls("NSStatusBar"), "systemStatusBar");
    const create: *const fn (Id, Id, f64) callconv(.c) Id = @ptrCast(&objc.objc_msgSend);
    const square_length: f64 = -2.0;
    const item = create(bar, objc.sel("statusItemWithLength:"), square_length) orelse return 3;
    const btn = objc.get(item, "button") orelse return 3;

    const named: *const fn (Id, Id, Id) callconv(.c) Id = @ptrCast(&objc.objc_msgSend);
    if (named(objc.cls("NSImage"), objc.sel("imageNamed:"), objc.str("MoonwakeTemplate"))) |img| {
        objc.set(btn, "setImage:", img);
    } else if (objc.sfSymbol("moon.stars.fill", 15.0, 0.1)) |sym| {
        objc.setBool(sym, "setTemplate:", true);
        objc.set(btn, "setImage:", sym);
    } else {
        objc.set(btn, "setTitle:", objc.str("☾"));
    }
    objc.set(btn, "setToolTip:", objc.str("AETHER Moonwake"));

    if (comptime @import("builtin").mode == .debug) {
        // Development-only preview of the floating bar with synthetic state; absent from release builds.
        if (@import("mac_hud_preview.zig").start()) {
            objc.invoke(app, "run");
            return 0;
        }
    }
    if (!session.init(syncMenuState)) return 3;
    // MOONWAKE_INPUT=typed keeps the microphone closed for the whole run (launch, Option-Space and the menu).
    if (std.c.getenv("MOONWAKE_INPUT")) |m| session.setTypedOnly(std.mem.eql(u8, std.mem.span(m), "typed"));
    if (comptime @import("builtin").mode == .debug) _ = @import("mac_hud_shot.zig").startLive();
    // Option-Space summons the bar from any app; without it the menu bar item still works.
    const has_hotkey = hotkey.register(session.toggleFloating);

    const menu = objc.get(objc.cls("NSMenu"), "new") orelse return 3;
    if (!buildMenus(app, menu, has_hotkey)) return 3;
    objc.set(item, "setMenu:", menu);
    syncMenuState();

    // Launch floating voice-first HUD (or auto-fallback to floating prompt cursor / key setup).
    session.startFloating(null);

    objc.invoke(app, "run");
    session.shutdown();
    return 0;
}

fn buildMenus(app: Id, menu: Id, has_hotkey: bool) bool {
    const cls_id = objc.objc_allocateClassPair(objc.cls("NSObject"), "MoonwakeMenuTarget", 0) orelse return false;
    const methods = [_]struct { name: Z, func: objc.Action }{
        .{ .name = "toggleFloating:", .func = onToggleFloating },
        .{ .name = "openPrompt:", .func = onOpenPrompt },
        .{ .name = "showSettings:", .func = onShowSettings },
        .{ .name = "pickModel:", .func = onPickModel },
        .{ .name = "pickEffort:", .func = onPickEffort },
        .{ .name = "quitApp:", .func = onQuit },
    };
    for (methods) |m| {
        if (objc.class_addMethod(cls_id, objc.sel(m.name), m.func, "v@:@") == 0) return false;
    }
    objc.objc_registerClassPair(cls_id);
    const target = objc.get(cls_id, "new") orelse return false;

    ui.toggle_item = objc.menuItem(menu, "Start Floating Voice", "toggleFloating:", if (has_hotkey) " " else "") orelse return false;
    const option_mask: usize = 1 << 19; // NSEventModifierFlagOption: the menu shows the global shortcut
    if (has_hotkey) objc.setUInt(ui.toggle_item, "setKeyEquivalentModifierMask:", option_mask);
    objc.set(ui.toggle_item, "setTarget:", target);

    const prompt_item = objc.menuItem(menu, "Open Floating Prompt…", "openPrompt:", "k") orelse return false;
    objc.set(prompt_item, "setTarget:", target);

    objc.set(menu, "addItem:", objc.get(objc.cls("NSMenuItem"), "separatorItem"));

    // Latest OpenAI Models submenu
    const model_root = objc.menuItem(menu, "Model (OpenAI)", "", "") orelse return false;
    const model_sub = objc.get(objc.cls("NSMenu"), "new") orelse return false;
    for (prefs.model_labels, 0..) |lbl, idx| {
        const mi = objc.menuItem(model_sub, lbl, "pickModel:", "") orelse return false;
        objc.set(mi, "setTarget:", target);
        objc.setInt(mi, "setTag:", @intCast(idx));
        ui.model_items[idx] = mi;
    }
    objc.set(model_root, "setSubmenu:", model_sub);

    // Variable Reasoning Effort submenu
    const effort_root = objc.menuItem(menu, "Reasoning Effort", "", "") orelse return false;
    const effort_sub = objc.get(objc.cls("NSMenu"), "new") orelse return false;
    objc.setBool(effort_sub, "setAutoenablesItems:", false);
    for (prefs.effort_labels, 0..) |lbl, idx| {
        const ei = objc.menuItem(effort_sub, lbl, "pickEffort:", "") orelse return false;
        objc.set(ei, "setTarget:", target);
        objc.setInt(ei, "setTag:", @intCast(idx));
        ui.effort_items[idx] = ei;
    }
    objc.set(effort_root, "setSubmenu:", effort_sub);

    objc.set(menu, "addItem:", objc.get(objc.cls("NSMenuItem"), "separatorItem"));

    const settings_item = objc.menuItem(menu, "OpenAI API Key & Settings…", "showSettings:", ",") orelse return false;
    objc.set(settings_item, "setTarget:", target);

    objc.set(menu, "addItem:", objc.get(objc.cls("NSMenuItem"), "separatorItem"));

    const quit = objc.menuItem(menu, "Quit Moonwake", "quitApp:", "q") orelse return false;
    objc.set(quit, "setTarget:", target);

    // Standard Edit menu so Cmd+V / Cmd+C / Cmd+A work in API key and floating prompt fields.
    const main = objc.get(objc.cls("NSMenu"), "new");
    const edit = objc.get(objc.cls("NSMenu"), "new");
    const root = objc.get(objc.cls("NSMenuItem"), "new");
    objc.set(main, "addItem:", root);
    objc.set(edit, "setTitle:", objc.str("Edit"));
    objc.set(root, "setSubmenu:", edit);
    _ = objc.menuItem(edit, "Cut", "cut:", "x");
    _ = objc.menuItem(edit, "Copy", "copy:", "c");
    _ = objc.menuItem(edit, "Paste", "paste:", "v");
    _ = objc.menuItem(edit, "Select All", "selectAll:", "a");
    objc.set(app, "setMainMenu:", main);
    return true;
}

fn syncMenuState() void {
    const choice = prefs.load().normalized();
    if (ui.toggle_item != null) {
        const title: Z = if (session.isActive()) "Hide Floating Assistant" else "Start Floating Voice";
        objc.set(ui.toggle_item, "setTitle:", objc.str(title));
    }
    for (ui.model_items, 0..) |mi, idx| {
        if (mi != null) objc.setInt(mi, "setState:", if (idx == choice.model) 1 else 0);
    }
    const allow_none = prefs.Choice.supportsNone(choice.model);
    for (ui.effort_items, 0..) |ei, idx| {
        if (ei == null) continue;
        objc.setInt(ei, "setState:", if (idx == choice.effort) 1 else 0);
        const is_none = idx == prefs.efforts.len - 1;
        objc.setBool(ei, "setEnabled:", !is_none or allow_none);
    }
}

fn onToggleFloating(_: Id, _: Id, _: Id) callconv(.c) void {
    session.toggleFloating();
}

fn onOpenPrompt(_: Id, _: Id, _: Id) callconv(.c) void {
    session.startFloating(.prompt);
}

fn onShowSettings(_: Id, _: Id, _: Id) callconv(.c) void {
    session.openSettings();
}

fn onPickModel(_: Id, _: Id, sender: Id) callconv(.c) void {
    const idx = objc.getInt(sender, "tag");
    if (idx < 0 or idx >= prefs.models.len) return;
    var choice = prefs.load().normalized();
    choice.model = @intCast(idx);
    session.applyChoice(choice);
}

fn onPickEffort(_: Id, _: Id, sender: Id) callconv(.c) void {
    const idx = objc.getInt(sender, "tag");
    if (idx < 0 or idx >= prefs.efforts.len) return;
    var choice = prefs.load().normalized();
    choice.effort = @intCast(idx);
    session.applyChoice(choice);
}

fn onQuit(_: Id, _: Id, _: Id) callconv(.c) void {
    session.shutdown();
    const app = objc.get(objc.cls("NSApplication"), "sharedApplication");
    objc.set(app, "terminate:", null);
}
