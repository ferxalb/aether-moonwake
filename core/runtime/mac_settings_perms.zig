//! Settings > Permissions: live Accessibility, Screen Recording and microphone status with the reason for each and a
//! link to the matching System Settings pane. Status is read when the pane is built and again whenever the app
//! becomes active, which is when a grant made in System Settings can have happened. Nothing polls.
const std = @import("std");
const objc = @import("mac_objc.zig");
const kit = @import("mac_ui_kit.zig");
const perm = @import("mac_permission_status.zig");
const ctx = @import("mac_settings_ctx.zig");
const S = @import("mac_app_strings.zig");

const Id = ctx.Id;

pub const actions = [_]ctx.Action{.{ .name = "onGrant:", .func = onGrant }};

const kinds = [_]struct { kind: perm.Kind, name: S.Str, why: S.Str }{
    .{ .kind = .accessibility, .name = .perm_ax, .why = .perm_ax_why },
    .{ .kind = .screen_recording, .name = .perm_sc, .why = .perm_sc_why },
    .{ .kind = .microphone, .name = .perm_mic, .why = .perm_mic_why },
};

fn word(a: perm.Auth) S.Str {
    return switch (a) {
        .granted => .perm_granted,
        .denied => .perm_denied,
        .unknown => .perm_unknown,
    };
}

/// One permission as a composite control: dot, status word and (when something can be done) a button.
pub fn statusControl(kind: perm.Kind, buttons: bool, target: Id) Id {
    const a = perm.status(kind);
    const has_button = buttons and a != .granted and !(kind == .microphone and a == .unknown);
    const w: f64 = if (has_button) 232 else 120;
    const box = objc.view("NSView", 0, 0, w, 24) orelse return null;
    const d = kit.dot(switch (a) {
        .granted => true,
        .denied => false,
        .unknown => null,
    });
    kit.place(d, 0, 7);
    objc.set(box, "addSubview:", d);
    const t = kit.text(ctx.tr(word(a)), 96, 12, 0.0, kit.color("labelColor"));
    kit.place(t, 16, (24 - kit.height(t)) / 2);
    objc.set(box, "addSubview:", t);
    if (has_button) {
        const title = if (a == .denied and kind != .microphone) ctx.tr(.perm_grant) else ctx.tr(.perm_open);
        const b = kit.pushButton(title, 120, target, "onGrant:", @backingInt(kind));
        kit.a11y(b, title);
        kit.place(b, w - 120, 0);
        objc.set(box, "addSubview:", b);
    }
    return box;
}

pub fn build(flow: *kit.Flow) void {
    for (kinds) |k| {
        var g = kit.Group.begin(ctx.inner_w, 1) orelse return;
        g.row(ctx.tr(k.name), ctx.tr(k.why), statusControl(k.kind, true, ctx.target));
        flow.add(g.finish(), ctx.margin);
        flow.gap(10);
    }
    if (perm.status(.screen_recording) != .granted) flow.add(kit.footnote(ctx.tr(.perm_restart), ctx.inner_w), ctx.margin);
    ctx.addMessage(flow);
}

fn onGrant(_: Id, _: Id, sender: Id) callconv(.c) void {
    const raw = objc.getInt(sender, "tag");
    if (raw < 0 or raw >= kinds.len) return;
    const kind: perm.Kind = @fromBackingInt(@intCast(@as(u2, @intCast(raw))));
    ctx.clearMessage();
    if (perm.status(kind) == .denied and kind != .microphone) {
        if (perm.request(kind) != .granted) perm.openPane(kind); // the prompt may not show again: go to the switch
    } else {
        perm.openPane(kind);
    }
    ctx.rebuild();
}
