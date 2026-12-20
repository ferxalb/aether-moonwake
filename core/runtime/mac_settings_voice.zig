//! Settings > Voice: explicit dictation permission and the input device. Dictation never starts by itself: this
//! switch only allows it, and each dictation still needs a click on the microphone button or the menu item.
//! `MOONWAKE_INPUT=typed` is a strict prohibition that this pane shows and cannot override.
const std = @import("std");
const objc = @import("mac_objc.zig");
const kit = @import("mac_ui_kit.zig");
const app = @import("mac_app.zig");
const key = @import("mac_openai_key.zig");
const devices = @import("mac_audio_devices.zig");
const perm = @import("mac_permission_status.zig");
const perms_pane = @import("mac_settings_perms.zig");
const ctx = @import("mac_settings_ctx.zig");

const Id = ctx.Id;

pub const actions = [_]ctx.Action{
    .{ .name = "onDictation:", .func = onDictation },
    .{ .name = "onDevice:", .func = onDevice },
};

var listed: devices.List = .{};

pub fn typedOnly() bool {
    const m = std.c.getenv("MOONWAKE_INPUT") orelse return false;
    return std.mem.eql(u8, std.mem.span(m), "typed");
}

pub fn build(flow: *kit.Flow) void {
    const s = app.get();
    const forced = typedOnly();
    const usable = s.mode == .ai and key.present();
    var g = kit.Group.begin(ctx.inner_w, 2) orelse return;
    const sw = kit.switchControl(s.dictation and !forced, ctx.target, "onDictation:", ctx.tr(.dictation));
    objc.setBool(sw, "setEnabled:", !forced and usable);
    g.row(ctx.tr(.dictation), "", sw);

    listed = devices.inputs();
    var names: [devices.max_devices + 1][]const u8 = undefined;
    names[0] = ctx.tr(.mic_default);
    for (listed.items[0..listed.len], 0..) |*d, i| names[i + 1] = d.nameSlice();
    const chosen = if (listed.find(s.micUid())) |i| i + 1 else 0;
    const pop = kit.popup(names[0 .. listed.len + 1], chosen, 220, ctx.target, "onDevice:", 0, ctx.tr(.mic_device));
    objc.setBool(pop, "setEnabled:", !forced);
    g.row(ctx.tr(.mic_device), "", pop);
    flow.add(g.finish(), ctx.margin);

    flow.gap(10);
    var m = kit.Group.begin(ctx.inner_w, 1) orelse return;
    m.row(ctx.tr(.perm_mic), ctx.tr(.perm_mic_why), perms_pane.statusControl(.microphone, true, ctx.target));
    flow.add(m.finish(), ctx.margin);

    flow.gap(8);
    const note = if (forced) ctx.tr(.typed_forced) else if (!usable) ctx.tr(.dictation_local) else ctx.tr(.dictation_hint);
    flow.add(kit.footnote(note, ctx.inner_w), ctx.margin);
    ctx.addMessage(flow);
}

fn onDictation(_: Id, _: Id, sender: Id) callconv(.c) void {
    var s = app.get();
    s.dictation = objc.getInt(sender, "state") == 1 and !typedOnly();
    ctx.clearMessage();
    _ = app.commit(s);
    ctx.rebuild();
}

fn onDevice(_: Id, _: Id, sender: Id) callconv(.c) void {
    const idx = objc.getInt(sender, "indexOfSelectedItem");
    var s = app.get();
    if (idx <= 0 or idx > listed.len) {
        s.setMicUid("");
    } else {
        s.setMicUid(listed.items[@intCast(idx - 1)].uidSlice());
    }
    ctx.clearMessage();
    _ = app.commit(s);
    ctx.rebuild();
}
