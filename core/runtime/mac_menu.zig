//! Main-thread AppKit entry point for the Finder-launched bundle.
const Id = ?*anyopaque;
const Z = [*:0]const u8;
extern "c" fn dlopen(path: Z, flags: c_int) Id;
extern "c" fn objc_getClass(name: Z) Id;
extern "c" fn sel_registerName(name: Z) Id;
extern "c" fn objc_msgSend() void;
extern "c" fn objc_autoreleasePoolPush() Id;
extern "c" fn objc_autoreleasePoolPop(pool: Id) void;

fn get(obj: Id, selector: Z) Id {
    const send: *const fn (Id, Id) callconv(.c) Id = @ptrCast(&objc_msgSend);
    return send(obj, sel_registerName(selector));
}

fn set(obj: Id, selector: Z, value: Id) void {
    const send: *const fn (Id, Id, Id) callconv(.c) void = @ptrCast(&objc_msgSend);
    send(obj, sel_registerName(selector), value);
}

fn string(value: Z) Id {
    const send: *const fn (Id, Id, Z) callconv(.c) Id = @ptrCast(&objc_msgSend);
    return send(objc_getClass("NSString"), sel_registerName("stringWithUTF8String:"), value);
}

pub fn run() u8 {
    // Keep AppKit out of headless startup. The framework stays loaded until exit.
    const rtld_now = 2;
    _ = dlopen("/System/Library/Frameworks/AppKit.framework/AppKit", rtld_now) orelse return 3;
    const pool = objc_autoreleasePoolPush();
    defer objc_autoreleasePoolPop(pool);
    const app = get(objc_getClass("NSApplication"), "sharedApplication") orelse return 3;
    const named: *const fn (Id, Id, Id) callconv(.c) Id = @ptrCast(&objc_msgSend);
    const image = named(objc_getClass("NSImage"), sel_registerName("imageNamed:"), string("MoonwakeTemplate")) orelse return 3;
    const bar = get(objc_getClass("NSStatusBar"), "systemStatusBar");
    const create: *const fn (Id, Id, f64) callconv(.c) Id = @ptrCast(&objc_msgSend);
    const square_length = -2.0;
    const item = create(bar, sel_registerName("statusItemWithLength:"), square_length) orelse return 3;
    const button = get(item, "button") orelse return 3;
    set(button, "setImage:", image);
    set(button, "setToolTip:", string("AETHER Moonwake"));
    const menu = get(objc_getClass("NSMenu"), "new") orelse return 3;
    if (!setupSettings(app, menu)) return 3;
    const quit = menuItem(menu, "Quit Moonwake", "terminate:", "q") orelse return 3;
    set(quit, "setTarget:", app);
    set(item, "setMenu:", menu);
    invoke(app, "run");
    return 0;
}

const std = @import("std");
const cf = @import("cf.zig");
const prefs = @import("model_preferences.zig");
const Action = *const fn (Id, Id, Id) callconv(.c) void;
extern "c" fn objc_allocateClassPair(base: Id, name: Z, extra: usize) Id;
extern "c" fn objc_registerClassPair(cls: Id) void;
extern "c" fn class_addMethod(cls: Id, sel: Id, action: Action, types: Z) u8;

fn invoke(obj: Id, selector: Z) void {
    const send: *const fn (Id, Id) callconv(.c) void = @ptrCast(&objc_msgSend);
    send(obj, sel_registerName(selector));
}

fn number(obj: Id, selector: Z) isize {
    const send: *const fn (Id, Id) callconv(.c) isize = @ptrCast(&objc_msgSend);
    return send(obj, sel_registerName(selector));
}

fn addButton(alert: Id, title: Z) void {
    const send: *const fn (Id, Id, Id) callconv(.c) Id = @ptrCast(&objc_msgSend);
    _ = send(alert, sel_registerName("addButtonWithTitle:"), string(title));
}

fn menuItem(menu: Id, title: Z, action: Z, shortcut: Z) Id {
    const add: *const fn (Id, Id, Id, Id, Id) callconv(.c) Id = @ptrCast(&objc_msgSend);
    return add(menu, sel_registerName("addItemWithTitle:action:keyEquivalent:"), string(title), sel_registerName(action), string(shortcut));
}

fn setupSettings(app: Id, menu: Id) bool {
    const cls = objc_allocateClassPair(objc_getClass("NSObject"), "MoonwakeSettings", 0) orelse return false;
    if (class_addMethod(cls, sel_registerName("showSettings:"), showSettings, "v@:@") == 0) return false;
    objc_registerClassPair(cls);
    const target = get(cls, "new") orelse return false;
    const item = menuItem(menu, "OpenAI Settings…", "showSettings:", ",") orelse return false;
    set(item, "setTarget:", target);
    set(menu, "addItem:", get(objc_getClass("NSMenuItem"), "separatorItem"));

    // A menu-only app has no default Edit menu to route keyboard shortcuts.
    const main = get(objc_getClass("NSMenu"), "new");
    const edit = get(objc_getClass("NSMenu"), "new");
    const root = get(objc_getClass("NSMenuItem"), "new");
    set(main, "addItem:", root);
    set(edit, "setTitle:", string("Edit"));
    set(root, "setSubmenu:", edit);
    _ = menuItem(edit, "Paste", "paste:", "v");
    _ = menuItem(edit, "Select All", "selectAll:", "a");
    set(app, "setMainMenu:", main);
    return true;
}

fn view(class: Z, x: f64, y: f64, width: f64, height: f64) Id {
    const init: *const fn (Id, Id, cf.CGRect) callconv(.c) Id = @ptrCast(&objc_msgSend);
    const obj = init(get(objc_getClass(class), "alloc"), sel_registerName("initWithFrame:"), .{
        .origin = .{ .x = x, .y = y },
        .size = .{ .width = width, .height = height },
    });
    return get(obj, "autorelease");
}

fn row(panel: Id, title: Z, y: f64, control: Id) void {
    const label = view("NSTextField", 0, y + 2, 100, 22);
    const flag: *const fn (Id, Id, u8) callconv(.c) void = @ptrCast(&objc_msgSend);
    for ([_]Z{ "setEditable:", "setBordered:", "setDrawsBackground:" }) |sel| flag(label, sel_registerName(sel), 0);
    set(label, "setStringValue:", string(title));
    set(control, "setAccessibilityLabel:", string(title));
    set(panel, "addSubview:", label);
    set(panel, "addSubview:", control);
}

fn popup(y: f64, names: []const [:0]const u8, index: usize) Id {
    const control = view("NSPopUpButton", 102, y, 228, 28) orelse return null;
    for (names) |name| set(control, "addItemWithTitle:", string(name));
    const select: *const fn (Id, Id, isize) callconv(.c) void = @ptrCast(&objc_msgSend);
    select(control, sel_registerName("selectItemAtIndex:"), @intCast(index));
    return control;
}

fn showSettings(_: Id, _: Id, _: Id) callconv(.c) void {
    const pool = objc_autoreleasePoolPush();
    defer objc_autoreleasePoolPop(pool);
    invoke(get(objc_getClass("NSApplication"), "sharedApplication"), "activate");
    const alert = get(objc_getClass("NSAlert"), "new") orelse return;
    defer invoke(alert, "release");
    set(alert, "setMessageText:", string("OpenAI Settings"));
    set(alert, "setInformativeText:", string("Save a new API key in macOS Keychain or leave it blank to keep the current key. Changes apply to new sessions."));
    const panel = view("NSView", 0, 0, 332, 110) orelse return;
    const field = view("NSSecureTextField", 104, 80, 224, 24) orelse return;
    defer set(field, "setStringValue:", string(""));
    set(field, "setPlaceholderString:", string("sk-…"));
    row(panel, "API key", 78, field);
    const choice = prefs.load();
    const model = popup(40, &prefs.models, choice.model) orelse return;
    const effort = popup(2, &prefs.efforts, choice.effort) orelse return;
    row(panel, "Model", 40, model);
    row(panel, "Reasoning", 2, effort);
    set(alert, "setAccessoryView:", panel);
    set(get(alert, "window"), "setInitialFirstResponder:", field);
    addButton(alert, "Save");
    addButton(alert, "Cancel");
    while (number(alert, "runModal") == 1000) {
        if (saveSettings(field, model, effort)) |message| {
            set(alert, "setInformativeText:", string(message));
        } else return;
    }
}

fn saveSettings(field: Id, model: Id, effort: Id) ?Z {
    const m = number(model, "indexOfSelectedItem");
    const e = number(effort, "indexOfSelectedItem");
    if (m < 0 or e < 0) return "Select a model and reasoning level.";
    const choice: prefs.Choice = .{ .model = @intCast(m), .effort = @intCast(e) };
    if (!choice.valid()) return "Astra and Sol require at least low reasoning. Only Terra and Luna support none.";
    const value = get(field, "stringValue") orelse return "Cannot read the API key.";
    const invalid = "Enter a valid OpenAI key starting with sk- or leave the field empty.";
    const length = cf.CFStringGetLength(value);
    if (length > 256) return invalid;
    if (length > 0) {
        var buf: [256]u8 = undefined;
        defer std.crypto.secureZero(u8, &buf);
        const key = cf.toUtf8(value, &buf);
        if (key.len != length or !prefs.validKey(key)) return invalid;
        if (!@import("mac_system.zig").keychainSave("openai_api_key", key)) return "Keychain could not save the key. Check access and try again.";
        set(field, "setStringValue:", string(""));
    }
    if (!prefs.save(choice)) return "Could not save model preferences. Any new key has already been saved.";
    return null;
}
