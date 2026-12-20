//! Main-thread AppKit entry point of Moonwake.app: the status item and its menu, the global shortcut, the first-run
//! welcome and the floating bar. The menu is deliberately short: status, Open Moonwake, dictation, the controls of a
//! running task, Settings, About and Quit. It is refreshed when it opens, never by a timer.
const std = @import("std");
const builtin = @import("builtin");
const objc = @import("mac_objc.zig");
const session = @import("mac_session.zig");
const prefs_domain = @import("prefs_domain.zig");
const hotkey = @import("mac_hotkey.zig");
const app = @import("mac_app.zig");
const kit = @import("mac_ui_kit.zig");
const welcome = @import("mac_welcome.zig");
const settings_win = @import("mac_settings_window.zig");
const voice_pane = @import("mac_settings_voice.zig");

const Id = objc.Id;
const Z = objc.Z;

const MenuState = struct {
    status: Id = null,
    open: Id = null,
    dictate: Id = null,
    pause: Id = null,
    stop: Id = null,
    task_sep: Id = null,
    settings: Id = null,
    about: Id = null,
    quit: Id = null,
};

var ui: MenuState = .{};

/// `moonwake app [--prefs-domain dev.moonwake.<name>]` inside the bundle: the only option selects a separate
/// preferences domain for a fixture run. Anything else is rejected rather than ignored.
pub fn runWithArgs(args: []const [:0]const u8) u8 {
    var i: usize = 0;
    while (i < args.len) : (i += 2) {
        if (!std.mem.eql(u8, args[i], "--prefs-domain") or i + 1 >= args.len or !prefs_domain.select(args[i + 1])) {
            std.debug.print("usage: moonwake app [--prefs-domain dev.moonwake.<name>]\n", .{});
            return 2;
        }
    }
    return run();
}

pub fn run() u8 {
    // Keep AppKit out of headless startup. The framework stays loaded until exit.
    if (!objc.loadAppKit()) return 3;
    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);

    const nsapp = objc.get(objc.cls("NSApplication"), "sharedApplication") orelse return 3;
    // A menu bar app without a Dock icon, as LSUIElement declares for the bundle. A bare binary has no Info.plist,
    // and without an explicit policy macOS never gives its windows keyboard focus.
    const accessory_policy: isize = 1; // NSApplicationActivationPolicyAccessory
    objc.setInt(nsapp, "setActivationPolicy:", accessory_policy);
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
    kit.a11y(btn, "Moonwake");

    if (comptime builtin.mode == .debug) {
        // Development-only preview of the floating bar with synthetic state; absent from release builds.
        if (@import("mac_hud_preview.zig").start()) {
            objc.invoke(nsapp, "run");
            return 0;
        }
    }
    app.init(session.settingsChanged);
    if (!session.init(syncMenuState)) return 3;
    app.applyLanguage();
    // MOONWAKE_INPUT=typed keeps the microphone closed for the whole run (launch, the shortcut and the menu).
    session.setTypedOnly(voice_pane.typedOnly());
    if (comptime builtin.mode == .debug) _ = @import("mac_hud_shot.zig").startLive();
    // The global shortcut summons the bar from any app; without it the menu bar item still works.
    const sc = app.get().sc();
    const has_hotkey = hotkey.register(session.toggleFloating, sc.key, sc.mods);

    const menu = objc.get(objc.cls("NSMenu"), "new") orelse return 3;
    if (!buildMenus(nsapp, menu, has_hotkey)) return 3;
    objc.set(item, "setMenu:", menu);
    syncMenuState();

    if (app.get().welcome_seen) {
        session.startFloating(null);
    } else {
        welcome.show(.{ .demo = session.runDemo });
    }

    objc.invoke(nsapp, "run");
    session.shutdown();
    return 0;
}

/// Carbon modifier mask to the `NSEventModifierFlags` the menu shows next to the item.
fn menuMask(carbon: u16) usize {
    var m: usize = 0;
    if (carbon & 0x0100 != 0) m |= 1 << 20; // command
    if (carbon & 0x0200 != 0) m |= 1 << 17; // shift
    if (carbon & 0x0800 != 0) m |= 1 << 19; // option
    if (carbon & 0x1000 != 0) m |= 1 << 18; // control
    return m;
}

fn buildMenus(nsapp: Id, menu: Id, has_hotkey: bool) bool {
    const target = kit.makeTarget("MoonwakeMenuTarget", &.{
        .{ .name = "openBar:", .func = onOpen },
        .{ .name = "toggleDictation:", .func = onDictate },
        .{ .name = "pauseResume:", .func = onPauseResume },
        .{ .name = "stopTask:", .func = onStopTask },
        .{ .name = "showSettings:", .func = onSettings },
        .{ .name = "showAbout:", .func = onAbout },
        .{ .name = "quitApp:", .func = onQuit },
        .{ .name = "menuNeedsUpdate:", .func = onMenuOpen },
    }) orelse return false;
    objc.set(menu, "setDelegate:", target);
    objc.setBool(menu, "setAutoenablesItems:", false);

    ui.status = objc.menuItem(menu, "", "", "") orelse return false;
    objc.setBool(ui.status, "setEnabled:", false);
    ui.open = objc.menuItem(menu, "", "openBar:", if (has_hotkey) " " else "") orelse return false;
    if (has_hotkey) objc.setUInt(ui.open, "setKeyEquivalentModifierMask:", menuMask(app.get().sc().mods));
    ui.dictate = objc.menuItem(menu, "", "toggleDictation:", "") orelse return false;
    objc.set(menu, "addItem:", objc.get(objc.cls("NSMenuItem"), "separatorItem"));
    ui.task_sep = objc.get(objc.cls("NSMenuItem"), "separatorItem");
    ui.pause = objc.menuItem(menu, "", "pauseResume:", "") orelse return false;
    ui.stop = objc.menuItem(menu, "", "stopTask:", "") orelse return false;
    objc.set(menu, "addItem:", ui.task_sep);
    ui.settings = objc.menuItem(menu, "", "showSettings:", ",") orelse return false;
    ui.about = objc.menuItem(menu, "", "showAbout:", "") orelse return false;
    objc.set(menu, "addItem:", objc.get(objc.cls("NSMenuItem"), "separatorItem"));
    ui.quit = objc.menuItem(menu, "", "quitApp:", "q") orelse return false;
    for ([_]Id{ ui.open, ui.dictate, ui.pause, ui.stop, ui.settings, ui.about, ui.quit }) |it| objc.set(it, "setTarget:", target);

    // Standard Edit menu so Cmd+V / Cmd+C / Cmd+A work in the key and prompt fields.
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
    objc.set(nsapp, "setMainMenu:", main);
    return true;
}

fn title(item: Id, s: []const u8) void {
    objc.set(item, "setTitle:", objc.strSlice(s));
}

/// Titles, visibility and enabled state from the current settings and task state.
fn syncMenuState() void {
    if (ui.status == null) return;
    const snap = if (session.runtime()) |rt| rt.snapshot() else null;
    const caps = if (snap) |s| s.caps else null;
    const busy = if (caps) |c| c.can_stop or c.can_pause or c.can_resume else false;
    title(ui.status, if (busy) app.tr(.menu_status_busy) else app.tr(if (app.localOnly()) .menu_status_local else .menu_status_ai));
    title(ui.open, app.tr(.menu_open));
    title(ui.dictate, app.tr(if (session.isVoiceActive()) .menu_stop_dictate else .menu_dictate));
    objc.setBool(ui.dictate, "setEnabled:", session.isVoiceActive() or app.dictationAllowed(voice_pane.typedOnly()));
    const can_pause = if (caps) |c| c.can_pause else false;
    const can_resume = if (caps) |c| c.can_resume else false;
    objc.setBool(ui.pause, "setHidden:", !(can_pause or can_resume));
    title(ui.pause, app.tr(if (can_resume) .menu_resume else .menu_pause));
    objc.setBool(ui.stop, "setHidden:", !(if (caps) |c| c.can_stop else false));
    title(ui.stop, app.tr(.menu_stop));
    objc.setBool(ui.task_sep, "setHidden:", !busy);
    title(ui.settings, app.tr(.menu_settings));
    title(ui.about, app.tr(.menu_about));
    title(ui.quit, app.tr(.menu_quit));
}

fn onMenuOpen(_: Id, _: Id, _: Id) callconv(.c) void {
    syncMenuState();
}

fn onOpen(_: Id, _: Id, _: Id) callconv(.c) void {
    session.startFloating(null);
}

fn onDictate(_: Id, _: Id, _: Id) callconv(.c) void {
    session.toggleDictation();
}

fn onPauseResume(_: Id, _: Id, _: Id) callconv(.c) void {
    session.pauseResume();
}

fn onStopTask(_: Id, _: Id, _: Id) callconv(.c) void {
    session.stopTask();
}

fn onSettings(_: Id, _: Id, _: Id) callconv(.c) void {
    settings_win.show(null);
}

fn onAbout(_: Id, _: Id, _: Id) callconv(.c) void {
    const nsapp = objc.get(objc.cls("NSApplication"), "sharedApplication");
    objc.setBool(nsapp, "activateIgnoringOtherApps:", true);
    objc.set(nsapp, "orderFrontStandardAboutPanel:", null);
}

fn onQuit(_: Id, _: Id, _: Id) callconv(.c) void {
    session.shutdown();
    const nsapp = objc.get(objc.cls("NSApplication"), "sharedApplication");
    objc.set(nsapp, "terminate:", null);
}
