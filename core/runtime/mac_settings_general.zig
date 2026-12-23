//! Settings > General: open at login, the global shortcut, and the language. Each control applies at once and shows
//! what the system reports afterwards, not what was asked for.
const std = @import("std");
const objc = @import("mac_objc.zig");
const kit = @import("mac_ui_kit.zig");
const app = @import("mac_app.zig");
const cfg = @import("app_settings.zig");
const login = @import("mac_login_item.zig");
const hotkey = @import("mac_hotkey.zig");
const ctx = @import("mac_settings_ctx.zig");

const Id = ctx.Id;

pub const actions = [_]ctx.Action{
    .{ .name = "onLogin:", .func = onLogin },
    .{ .name = "onShortcut:", .func = onShortcut },
    .{ .name = "onLanguage:", .func = onLanguage },
    .{ .name = "onApprovals:", .func = onApprovals },
};

pub fn build(flow: *kit.Flow) void {
    const s = app.get();
    const st = login.state();
    var g = kit.Group.begin(ctx.inner_w, 4) orelse return;
    const sw = kit.switchControl(st == .on or st == .needs_approval, ctx.target, "onLogin:", ctx.tr(.launch_login));
    if (st == .unavailable) objc.setBool(sw, "setEnabled:", false);
    g.row(ctx.tr(.launch_login), "", sw);

    var labels: [cfg.shortcuts.len][]const u8 = undefined;
    for (cfg.shortcuts, 0..) |sc, i| labels[i] = sc.label;
    g.row(ctx.tr(.shortcut), "", kit.popup(&labels, s.shortcut, 150, ctx.target, "onShortcut:", 0, ctx.tr(.shortcut)));

    const names = [_][]const u8{ ctx.tr(.lang_system), "English", "Español", "Português", "Français", "Deutsch", "Italiano" };
    g.row(ctx.tr(.language), "", kit.popup(&names, @backingInt(s.language), 150, ctx.target, "onLanguage:", 0, ctx.tr(.language)));
    const approvals = [_][]const u8{ ctx.tr(.approvals_auto), ctx.tr(.approvals_ask) };
    g.row(ctx.tr(.approvals), "", kit.segmented(&approvals, @backingInt(s.approval), 190, ctx.target, "onApprovals:", ctx.tr(.approvals)));
    flow.add(g.finish(), ctx.margin);

    flow.gap(6);
    const login_note = switch (st) {
        .needs_approval => ctx.tr(.login_approval),
        .unavailable => ctx.tr(.login_unavailable),
        else => ctx.tr(.login_hint),
    };
    flow.add(kit.footnote(login_note, ctx.inner_w), ctx.margin);
    flow.gap(4);
    flow.add(kit.footnote(ctx.tr(.shortcut_hint), ctx.inner_w), ctx.margin);
    flow.gap(4);
    flow.add(kit.footnote(ctx.tr(.input_hint), ctx.inner_w), ctx.margin);
    flow.gap(4);
    flow.add(kit.footnote(ctx.tr(if (s.approval == .auto) .approvals_auto_hint else .approvals_ask_hint), ctx.inner_w), ctx.margin);
    ctx.addMessage(flow);
}

fn onLogin(_: Id, _: Id, sender: Id) callconv(.c) void {
    const want = objc.getInt(sender, "state") == 1;
    ctx.clearMessage();
    if (!login.set(want)) ctx.say(ctx.tr(.login_failed));
    ctx.rebuild(); // shows the state macOS reports
}

fn onShortcut(_: Id, _: Id, sender: Id) callconv(.c) void {
    const idx = objc.getInt(sender, "indexOfSelectedItem");
    ctx.clearMessage();
    defer ctx.rebuild();
    if (idx < 0 or idx >= cfg.shortcuts.len) return;
    var s = app.get();
    if (s.shortcut == idx) return;
    const sc = cfg.shortcuts[@intCast(idx)];
    if (!hotkey.rebind(sc.key, sc.mods)) {
        var buf: [160]u8 = undefined;
        ctx.say(@import("mac_app_strings.zig").fmt(app.lang(), .shortcut_busy, sc.label, &buf));
        return; // the previous shortcut stays registered and selected
    }
    s.shortcut = @intCast(idx);
    if (!app.commit(s)) {
        const old = app.get().sc();
        _ = hotkey.rebind(old.key, old.mods); // not stored: keep the registration equal to the stored setting
    }
}

fn onLanguage(_: Id, _: Id, sender: Id) callconv(.c) void {
    const idx = objc.getInt(sender, "indexOfSelectedItem");
    if (idx < 0 or idx > 6) return;
    var s = app.get();
    s.language = @fromBackingInt(@intCast(@as(u8, @intCast(idx))));
    ctx.clearMessage();
    _ = app.commit(s);
    ctx.relocalize();
}

fn onApprovals(_: Id, _: Id, sender: Id) callconv(.c) void {
    var s = app.get();
    s.approval = if (objc.getInt(sender, "selectedSegment") == 1) .ask else .auto;
    ctx.clearMessage();
    _ = app.commit(s);
    ctx.rebuild();
}
