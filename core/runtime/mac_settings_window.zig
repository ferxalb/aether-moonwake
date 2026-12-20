//! The Settings window: a standard titled `NSWindow` with a non-customizable `NSToolbar` of four selectable items
//! (General, Permissions, Intelligence, Voice), each showing one pane. The window is created on first use and kept;
//! it is rebuilt from the stored settings every time it is shown, when the language changes, and when the app becomes
//! active again (a permission or login-item change may have happened in System Settings). Main thread only.
const std = @import("std");
const cf = @import("cf.zig");
const objc = @import("mac_objc.zig");
const kit = @import("mac_ui_kit.zig");
const app = @import("mac_app.zig");
const ctx = @import("mac_settings_ctx.zig");
const general = @import("mac_settings_general.zig");
const perms = @import("mac_settings_perms.zig");
const ai = @import("mac_settings_ai.zig");
const voice = @import("mac_settings_voice.zig");
const S = @import("mac_app_strings.zig");

const Id = objc.Id;
pub const Pane = ctx.Pane;

const panes = [_]struct { pane: Pane, ident: [:0]const u8, title: S.Str, symbol: objc.Z }{
    .{ .pane = .general, .ident = "general", .title = .pane_general, .symbol = "gearshape" },
    .{ .pane = .permissions, .ident = "permissions", .title = .pane_permissions, .symbol = "hand.raised" },
    .{ .pane = .intelligence, .ident = "intelligence", .title = .pane_intelligence, .symbol = "point.3.connected.trianglepath.dotted" },
    .{ .pane = .voice, .ident = "voice", .title = .pane_voice, .symbol = "waveform" },
};

var win: Id = null;
var content: Id = null;
var delegate: Id = null;
var observer: Id = null;
var current: Pane = .general;

/// Shows the window on `pane` (the last pane when null) and brings the app forward.
pub fn show(pane: ?Pane) void {
    if (win == null and !create()) return;
    if (pane) |p| current = p;
    relocalize();
    const nsapp = objc.get(objc.cls("NSApplication"), "sharedApplication");
    objc.setBool(nsapp, "activateIgnoringOtherApps:", true);
    objc.set(win, "makeKeyAndOrderFront:", null);
}

pub fn isVisible() bool {
    return win != null and objc.getBool(win, "isVisible");
}

fn create() bool {
    const style = kit.style_titled | kit.style_closable | kit.style_miniaturizable;
    win = kit.window(ctx.content_w, ctx.content_h, style, "") orelse return false;
    content = objc.view("NSView", 0, 0, ctx.content_w, ctx.content_h) orelse return false;
    objc.set(win, "setContentView:", content);
    objc.invoke(win, "center");
    ctx.target = kit.makeTarget("MoonwakeSettingsTarget", &targetMethods()) orelse return false;
    delegate = makeDelegate() orelse return false;
    ctx.rebuild = rebuild;
    ctx.relocalize = relocalize;
    // A returning app is the moment a permission or login-item change may have happened elsewhere.
    const center = objc.get(objc.cls("NSNotificationCenter"), "defaultCenter");
    const add: *const fn (Id, Id, Id, Id, Id, Id) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
    add(center, objc.sel("addObserver:selector:name:object:"), ctx.target, objc.sel("onActive:"), objc.str("NSApplicationDidBecomeActiveNotification"), null);
    observer = center;
    return true;
}

fn targetMethods() [general.actions.len + perms.actions.len + ai.actions.len + voice.actions.len + 2]ctx.Action {
    return general.actions ++ perms.actions ++ ai.actions ++ voice.actions ++ [_]ctx.Action{
        .{ .name = "onPane:", .func = onPane },
        .{ .name = "onActive:", .func = onActive },
    };
}

fn relocalize() void {
    installToolbar();
    rebuild();
}

fn rebuild() void {
    if (win == null) return;
    var title: []const u8 = "";
    for (panes) |p| if (p.pane == current) {
        title = ctx.tr(p.title);
    };
    objc.set(win, "setTitle:", objc.strSlice(title));
    kit.clear(content);
    var flow: kit.Flow = .{ .parent = content, .w = ctx.content_w, .h = ctx.content_h, .y = 24 };
    switch (current) {
        .general => general.build(&flow),
        .permissions => perms.build(&flow),
        .intelligence => ai.build(&flow),
        .voice => voice.build(&flow),
    }
}

// ------------------------------------------------------------------------------------------------ toolbar

fn installToolbar() void {
    const alloc = objc.get(objc.cls("NSToolbar"), "alloc");
    const init: *const fn (Id, Id, Id) callconv(.c) Id = @ptrCast(&objc.objc_msgSend);
    const tb = init(alloc, objc.sel("initWithIdentifier:"), objc.str("MoonwakeSettings")) orelse return;
    objc.set(tb, "setDelegate:", delegate);
    objc.setBool(tb, "setAllowsUserCustomization:", false);
    objc.setBool(tb, "setAutosavesConfiguration:", false);
    objc.setInt(tb, "setDisplayMode:", 1); // icon and label
    objc.set(tb, "setSelectedItemIdentifier:", objc.str(panes[@backingInt(current)].ident));
    objc.set(win, "setToolbar:", tb);
    objc.setInt(win, "setToolbarStyle:", 2); // NSWindowToolbarStylePreference: centered, icons above labels
    _ = objc.get(tb, "release");
}

fn makeDelegate() Id {
    const cls_id = objc.objc_allocateClassPair(objc.cls("NSObject"), "MoonwakeSettingsToolbar", 0) orelse return objc.get(objc.cls("MoonwakeSettingsToolbar"), "new");
    const ids: objc.Action = @ptrCast(&identifiers);
    const item: objc.Action = @ptrCast(&itemFor);
    for ([_][:0]const u8{ "toolbarDefaultItemIdentifiers:", "toolbarAllowedItemIdentifiers:", "toolbarSelectableItemIdentifiers:" }) |name| {
        if (objc.class_addMethod(cls_id, objc.sel(name), ids, "@@:@") == 0) return null;
    }
    if (objc.class_addMethod(cls_id, objc.sel("toolbar:itemForItemIdentifier:willBeInsertedIntoToolbar:"), item, "@@:@@c") == 0) return null;
    objc.objc_registerClassPair(cls_id);
    return objc.get(cls_id, "new");
}

fn identifiers(_: Id, _: Id, _: Id) callconv(.c) Id {
    const arr = objc.get(objc.cls("NSMutableArray"), "array") orelse return null;
    for (panes) |p| objc.set(arr, "addObject:", objc.str(p.ident));
    return arr;
}

fn itemFor(_: Id, _: Id, _: Id, ident: Id, _: u8) callconv(.c) Id {
    var buf: [32]u8 = undefined;
    const name = cf.toUtf8(ident, &buf);
    for (panes) |p| {
        if (!std.mem.eql(u8, name, p.ident)) continue;
        const alloc = objc.get(objc.cls("NSToolbarItem"), "alloc");
        const init: *const fn (Id, Id, Id) callconv(.c) Id = @ptrCast(&objc.objc_msgSend);
        const it = init(alloc, objc.sel("initWithItemIdentifier:"), ident) orelse return null;
        const label = ctx.tr(p.title);
        objc.set(it, "setLabel:", objc.strSlice(label));
        objc.set(it, "setPaletteLabel:", objc.strSlice(label));
        if (objc.sfSymbol(p.symbol, 18, 0.0)) |img| objc.set(it, "setImage:", img);
        objc.set(it, "setTarget:", ctx.target);
        const set_act: *const fn (Id, Id, Id) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
        set_act(it, objc.sel("setAction:"), objc.sel("onPane:"));
        objc.setInt(it, "setTag:", @backingInt(p.pane));
        return objc.get(it, "autorelease");
    }
    return null;
}

fn onPane(_: Id, _: Id, sender: Id) callconv(.c) void {
    const raw = objc.getInt(sender, "tag");
    if (raw < 0 or raw >= panes.len) return;
    current = @fromBackingInt(@intCast(@as(u8, @intCast(raw))));
    ctx.clearMessage();
    rebuild();
}

fn onActive(_: Id, _: Id, _: Id) callconv(.c) void {
    if (isVisible()) rebuild();
}

/// The window, for Debug screenshots.
pub fn window() Id {
    return win;
}
