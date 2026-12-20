//! Settings > Intelligence: local-only or AI-assisted execution, and the OpenAI provider (key in the Keychain, model,
//! reasoning effort). The provider is one row of a list so another can be added later without redesigning the pane.
//! Changes reach a running session only when it is idle (see `mac_session.zig`); they never interrupt a task.
const std = @import("std");
const objc = @import("mac_objc.zig");
const kit = @import("mac_ui_kit.zig");
const app = @import("mac_app.zig");
const prefs = @import("model_preferences.zig");
const key = @import("mac_openai_key.zig");
const ctx = @import("mac_settings_ctx.zig");

const Id = ctx.Id;

pub const actions = [_]ctx.Action{
    .{ .name = "onMode:", .func = onMode },
    .{ .name = "onConfigure:", .func = onConfigure },
    .{ .name = "onModel:", .func = onModel },
    .{ .name = "onEffort:", .func = onEffort },
    .{ .name = "onPasteKey:", .func = onPasteKey },
    .{ .name = "onRemoveKey:", .func = onRemoveKey },
};

pub fn build(flow: *kit.Flow) void {
    const s = app.get();
    flow.add(kit.sectionTitle(ctx.tr(.execution), ctx.inner_w), ctx.margin);
    flow.gap(6);
    var g = kit.Group.begin(ctx.inner_w, 1) orelse return;
    const modes = [_][]const u8{ ctx.tr(.mode_local), ctx.tr(.mode_ai) };
    g.row(ctx.tr(.mode), "", kit.segmented(&modes, @backingInt(s.mode), 190, ctx.target, "onMode:", ctx.tr(.mode)));
    flow.add(g.finish(), ctx.margin);
    flow.gap(6);
    flow.add(kit.footnote(ctx.tr(if (s.mode == .local) .mode_local_hint else .mode_ai_hint), ctx.inner_w), ctx.margin);

    flow.gap(16);
    flow.add(kit.sectionTitle(ctx.tr(.provider), ctx.inner_w), ctx.margin);
    flow.gap(6);
    const has_key = key.present();
    const show = ctx.details_open or (s.mode == .ai and !has_key);
    var p = kit.Group.begin(ctx.inner_w, 1) orelse return;
    const status = if (!has_key) ctx.tr(.not_configured) else if (key.fromEnvironment()) "OPENAI_API_KEY" else ctx.tr(.configured);
    p.row(ctx.tr(.openai), status, kit.pushButton(ctx.tr(.configure), 110, ctx.target, "onConfigure:", 0));
    flow.add(p.finish(), ctx.margin);
    if (show) {
        flow.gap(8);
        buildDetails(flow, has_key);
    }
    flow.gap(6);
    flow.add(kit.footnote(ctx.tr(.keychain_hint), ctx.inner_w), ctx.margin);
    ctx.addMessage(flow);
}

fn buildDetails(flow: *kit.Flow, has_key: bool) void {
    const choice = prefs.load().normalized();
    var g = kit.Group.begin(ctx.inner_w, 3) orelse return;
    g.row(ctx.tr(.model), "", kit.popup(&modelItems(), choice.model, 200, ctx.target, "onModel:", 0, ctx.tr(.model)));
    var efforts: [prefs.effort_labels.len][]const u8 = undefined;
    var n: usize = 0;
    for (prefs.effort_labels, 0..) |l, i| {
        if (i == prefs.efforts.len - 1 and !prefs.Choice.supportsNone(choice.model)) continue; // "none" needs a model that supports it
        efforts[n] = l;
        n += 1;
    }
    g.row(ctx.tr(.effort), "", kit.popup(efforts[0..n], choice.effort, 200, ctx.target, "onEffort:", 0, ctx.tr(.effort)));
    const box = objc.view("NSView", 0, 0, 230, 24) orelse return;
    const paste = kit.pushButton(ctx.tr(.paste_save), 120, ctx.target, "onPasteKey:", 0);
    kit.place(paste, 0, 0);
    objc.set(box, "addSubview:", paste);
    if (has_key and !key.fromEnvironment()) {
        const rm = kit.pushButton(ctx.tr(.remove_key), 104, ctx.target, "onRemoveKey:", 0);
        kit.place(rm, 126, 0);
        objc.set(box, "addSubview:", rm);
    }
    g.row(ctx.tr(.api_key), "", box);
    flow.add(g.finish(), ctx.margin);
}

fn modelItems() [prefs.model_labels.len][]const u8 {
    var out: [prefs.model_labels.len][]const u8 = undefined;
    for (prefs.model_labels, 0..) |l, i| out[i] = l;
    return out;
}

fn onMode(_: Id, _: Id, sender: Id) callconv(.c) void {
    const idx = objc.getInt(sender, "selectedSegment");
    var s = app.get();
    s.mode = if (idx == 1) .ai else .local;
    ctx.clearMessage();
    _ = app.commit(s);
    ctx.rebuild();
}

fn onConfigure(_: Id, _: Id, _: Id) callconv(.c) void {
    ctx.details_open = !ctx.details_open;
    ctx.clearMessage();
    ctx.rebuild();
}

fn onModel(_: Id, _: Id, sender: Id) callconv(.c) void {
    const idx = objc.getInt(sender, "indexOfSelectedItem");
    if (idx < 0 or idx >= prefs.models.len) return;
    var c = prefs.load().normalized();
    c.model = @intCast(idx);
    _ = prefs.save(c.normalized());
    app.notifyChanged();
    ctx.rebuild();
}

fn onEffort(_: Id, _: Id, sender: Id) callconv(.c) void {
    const idx = objc.getInt(sender, "indexOfSelectedItem");
    if (idx < 0 or idx >= prefs.efforts.len) return;
    var c = prefs.load().normalized();
    c.effort = @intCast(idx);
    _ = prefs.save(c.normalized());
    app.notifyChanged();
    ctx.rebuild();
}

fn onPasteKey(_: Id, _: Id, _: Id) callconv(.c) void {
    ctx.say(ctx.tr(switch (key.saveFromClipboard()) {
        .saved => .key_saved,
        .empty_clipboard, .invalid => .key_invalid,
        .keychain_failed => .key_failed,
    }));
    app.notifyChanged();
    ctx.rebuild();
}

fn onRemoveKey(_: Id, _: Id, _: Id) callconv(.c) void {
    ctx.say(ctx.tr(if (key.remove()) .key_removed else .key_failed));
    app.notifyChanged();
    ctx.rebuild();
}
