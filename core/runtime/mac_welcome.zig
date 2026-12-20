//! The optional first-run window. Step one offers the two choices (Try locally, Configure AI); "Try locally" moves to
//! step two, where permissions are requested one at a time with live status and a read-only first task runs the
//! local `help` command. Local mode needs no key, no network and no microphone. The window is shown once
//! automatically; the user can close it at any time. Main thread only.
const std = @import("std");
const objc = @import("mac_objc.zig");
const kit = @import("mac_ui_kit.zig");
const glass = @import("mac_glass.zig");
const app = @import("mac_app.zig");
const perm = @import("mac_permission_status.zig");
const perms_pane = @import("mac_settings_perms.zig");
const settings_win = @import("mac_settings_window.zig");
const cfg = @import("app_settings.zig");
const S = @import("mac_app_strings.zig");

const Id = objc.Id;

const w: f64 = 600;
const h: f64 = 480;
const margin: f64 = 56;
const inner_w: f64 = w - 2 * margin;

pub const Hooks = struct {
    /// Runs the read-only first task in the floating bar.
    demo: *const fn () void,
};

var hooks: ?Hooks = null;
var win: Id = null;
var root: Id = null;
var target: Id = null;
var step: enum { choose, setup } = .choose;

/// Shows the window from the start. The caller decides whether it is due (first run) or requested.
pub fn show(h_: Hooks) void {
    hooks = h_;
    if (win == null and !create()) return;
    step = .choose;
    build();
    _ = app.commit(blk: {
        var s = app.get();
        s.welcome_seen = true;
        break :blk s;
    });
    const nsapp = objc.get(objc.cls("NSApplication"), "sharedApplication");
    objc.setBool(nsapp, "activateIgnoringOtherApps:", true);
    objc.set(win, "makeKeyAndOrderFront:", null);
}

/// Shows the second step directly (Debug screenshots).
pub fn showSetup(h_: Hooks) void {
    show(h_);
    step = .setup;
    build();
}

pub fn close() void {
    if (win != null) objc.set(win, "orderOut:", null);
}

fn create() bool {
    const style = kit.style_titled | kit.style_closable | kit.style_full_size_content;
    win = kit.window(w, h, style, "") orelse return false;
    objc.setBool(win, "setTitlebarAppearsTransparent:", true);
    objc.setInt(win, "setTitleVisibility:", 1); // hidden
    objc.setBool(win, "setMovableByWindowBackground:", true);
    objc.invoke(win, "center");
    if (kit.wantsOpaque()) {
        root = objc.view("NSView", 0, 0, w, h);
    } else {
        const surface = glass.make(0, 0, w, h, 0, 12) orelse return false; // behind-window material, glass on macOS 26+
        root = surface.content;
        objc.set(win, "setContentView:", surface.root);
    }
    if (root == null) return false;
    if (objc.get(win, "contentView") != root and kit.wantsOpaque()) objc.set(win, "setContentView:", root);
    target = kit.makeTarget("MoonwakeWelcomeTarget", &.{
        .{ .name = "onTry:", .func = onTry },
        .{ .name = "onAI:", .func = onAI },
        .{ .name = "onDemo:", .func = onDemo },
        .{ .name = "onGrant:", .func = onGrant },
        .{ .name = "onDone:", .func = onDone },
        .{ .name = "onActive:", .func = onActive },
    }) orelse return false;
    const center = objc.get(objc.cls("NSNotificationCenter"), "defaultCenter");
    const add: *const fn (Id, Id, Id, Id, Id, Id) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
    add(center, objc.sel("addObserver:selector:name:object:"), target, objc.sel("onActive:"), objc.str("NSApplicationDidBecomeActiveNotification"), null);
    return true;
}

fn build() void {
    kit.clear(root);
    var flow: kit.Flow = .{ .parent = root, .w = w, .h = h, .y = 44 };
    if (step == .choose) buildChoose(&flow) else buildSetup(&flow);
}

fn appIcon(size: f64) Id {
    const nsapp = objc.get(objc.cls("NSApplication"), "sharedApplication");
    const img = objc.get(nsapp, "applicationIconImage") orelse return null;
    const iv = objc.view("NSImageView", 0, 0, size, size) orelse return null;
    objc.set(iv, "setImage:", img);
    kit.a11y(iv, "Moonwake");
    return iv;
}

fn centered(flow: *kit.Flow, v: Id) void {
    flow.add(v, (w - objc.getRect(v, "frame").size.width) / 2);
}

fn buildChoose(flow: *kit.Flow) void {
    centered(flow, appIcon(88));
    flow.gap(18);
    const title = kit.text(app.tr(.welcome_title), inner_w, 26, 0.56, kit.color("labelColor"));
    objc.setInt(title, "setAlignment:", 2); // NSTextAlignmentCenter
    flow.add(title, margin);
    flow.gap(6);
    const sub = kit.text(app.tr(.welcome_sub), inner_w, 14, 0.0, kit.color("secondaryLabelColor"));
    objc.setInt(sub, "setAlignment:", 2);
    flow.add(sub, margin);
    flow.gap(30);
    var shortcut: [64]u8 = undefined;
    const sc = S.fmt(app.lang(), .w_bar_d, app.get().sc().label, &shortcut);
    const rows = [_]struct { symbol: objc.Z, title: []const u8, body: []const u8 }{
        .{ .symbol = "keyboard", .title = app.tr(.w_bar_t), .body = sc },
        .{ .symbol = "desktopcomputer", .title = app.tr(.w_local_t), .body = app.tr(.w_local_d) },
        .{ .symbol = "checkmark.shield", .title = app.tr(.w_decide_t), .body = app.tr(.w_decide_d) },
    };
    for (rows) |r| {
        const icon = objc.view("NSImageView", 0, 0, 28, 28) orelse continue;
        if (objc.sfSymbol(r.symbol, 22, 0.0)) |img| objc.set(icon, "setImage:", img);
        objc.set(icon, "setContentTintColor:", kit.color("secondaryLabelColor"));
        const t = kit.text(r.title, inner_w - 56, 14, 0.4, kit.color("labelColor"));
        const d = kit.text(r.body, inner_w - 56, 13, 0.0, kit.color("secondaryLabelColor"));
        const top = flow.y;
        flow.add(t, margin + 56);
        flow.add(d, margin + 56);
        kit.place(icon, margin + 8, h - top - 26);
        objc.set(root, "addSubview:", icon);
        flow.gap(16);
    }
    buttons(&.{
        .{ .title = app.tr(.try_local), .action = "onTry:", .primary = true },
        .{ .title = app.tr(.configure_ai), .action = "onAI:", .primary = false },
    });
}

fn buildSetup(flow: *kit.Flow) void {
    flow.add(kit.text(app.tr(.setup_title), inner_w, 22, 0.56, kit.color("labelColor")), margin);
    flow.gap(6);
    flow.add(kit.text(app.tr(.setup_sub), inner_w, 13, 0.0, kit.color("secondaryLabelColor")), margin);
    flow.gap(20);
    for ([_]struct { k: perm.Kind, name: S.Str, why: S.Str }{
        .{ .k = .accessibility, .name = .perm_ax, .why = .perm_ax_why },
        .{ .k = .screen_recording, .name = .perm_sc, .why = .perm_sc_why },
    }) |p| {
        var g = kit.Group.begin(inner_w, 1) orelse return;
        g.row(app.tr(p.name), app.tr(p.why), perms_pane.statusControl(p.k, true, target));
        flow.add(g.finish(), margin);
        flow.gap(10);
    }
    flow.gap(10);
    var d = kit.Group.begin(inner_w, 1) orelse return;
    d.row(app.tr(.demo_title), app.tr(.demo_body), kit.pushButton(app.tr(.demo_run), 150, target, "onDemo:", 0));
    flow.add(d.finish(), margin);
    if (perm.status(.accessibility) != .granted) {
        flow.gap(8);
        flow.add(kit.footnote(app.tr(.demo_need), inner_w), margin);
    }
    buttons(&.{.{ .title = app.tr(.done_btn), .action = "onDone:", .primary = true }});
}

const Btn = struct { title: []const u8, action: objc.Z, primary: bool };

/// Right-aligned buttons along the bottom edge; the first is the default (blue, Return).
fn buttons(list: []const Btn) void {
    var x = w - margin;
    for (list) |b| {
        const bw: f64 = 150;
        x -= bw;
        const btn = kit.pushButton(b.title, bw, target, b.action, 0) orelse continue;
        objc.setInt(btn, "setBezelStyle:", 1);
        if (b.primary) objc.set(btn, "setKeyEquivalent:", objc.str("\r"));
        kit.place(btn, x, 28);
        objc.set(root, "addSubview:", btn);
        x -= 12;
    }
}

fn onTry(_: Id, _: Id, _: Id) callconv(.c) void {
    var s = app.get();
    s.mode = .local;
    _ = app.commit(s);
    step = .setup;
    build();
}

fn onAI(_: Id, _: Id, _: Id) callconv(.c) void {
    var s = app.get();
    s.mode = .ai;
    _ = app.commit(s);
    close();
    settings_win.show(.intelligence);
}

fn onDemo(_: Id, _: Id, _: Id) callconv(.c) void {
    if (hooks) |hk| hk.demo();
}

fn onGrant(_: Id, _: Id, sender: Id) callconv(.c) void {
    const raw = objc.getInt(sender, "tag");
    if (raw < 0 or raw > 2) return;
    const kind: perm.Kind = @fromBackingInt(@intCast(@as(u2, @intCast(raw))));
    if (perm.status(kind) == .denied) {
        if (perm.request(kind) != .granted) perm.openPane(kind);
    } else {
        perm.openPane(kind);
    }
    build();
}

fn onDone(_: Id, _: Id, _: Id) callconv(.c) void {
    close();
}

fn onActive(_: Id, _: Id, _: Id) callconv(.c) void {
    if (win != null and objc.getBool(win, "isVisible") and step == .setup) build();
}

/// The window, for Debug screenshots.
pub fn window() Id {
    return win;
}
