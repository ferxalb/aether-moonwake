//! Actions of the floating bar's controls and the field delegate. Each action forwards to the session callbacks or
//! changes only presentation state; none of them mutates the task lifecycle.
const std = @import("std");
const cf = @import("cf.zig");
const objc = @import("mac_objc.zig");
const glass = @import("mac_glass.zig");
const render = @import("mac_float_hud_render.zig");
const st = @import("mac_float_hud_state.zig");
const body = @import("mac_float_hud_body.zig");

const Id = objc.Id;
const Z = objc.Z;
const hud = &st.hud;

fn fieldText(buf: []u8) []const u8 {
    const val = objc.get(hud.v.field, "stringValue") orelse return "";
    return std.mem.trim(u8, cf.toUtf8(val, buf), " \t\r\n");
}

fn setField(text: []const u8) void {
    objc.set(hud.v.field, "setStringValue:", objc.strSlice(text));
    hud.send_ready = text.len > 0;
}

fn onSubmit(_: Id, _: Id, _: Id) callconv(.c) void {
    var buf: [1024]u8 = undefined;
    const text = fieldText(&buf);
    if (text.len == 0) return;
    setField("");
    st.history.push(text);
    const n = @import("mac_hud_model.zig").utf8Prefix(text, hud.last_prompt.len).len;
    @memcpy(hud.last_prompt[0..n], text[0..n]);
    hud.last_prompt_len = @intCast(n);
    hud.editing = false;
    if (hud.cbs) |cbs| cbs.on_submit(text);
    render.render();
}

fn onMicOrSend(_: Id, _: Id, _: Id) callconv(.c) void {
    if ((hud.vm.mode == .idle or hud.vm.mode == .listening) and hud.send_ready) return onSubmit(null, null, null);
    if (hud.cbs) |cbs| cbs.on_toggle_mic();
}

fn onToggleMic(_: Id, _: Id, _: Id) callconv(.c) void {
    if (hud.cbs) |cbs| cbs.on_toggle_mic();
}

fn onSettings(_: Id, _: Id, _: Id) callconv(.c) void {
    if (hud.cbs) |cbs| cbs.on_open_settings();
}

/// Stop, Esc and the menu item. Ignored while cancellation completes so it cannot be sent twice.
fn onStop(_: Id, _: Id, _: Id) callconv(.c) void {
    if (hud.vm.mode == .stopping) return;
    if (hud.cbs) |cbs| cbs.on_stop();
}

fn onHide(_: Id, _: Id, _: Id) callconv(.c) void {
    if (hud.cbs) |cbs| cbs.on_hide();
}

fn onPauseResume(_: Id, _: Id, _: Id) callconv(.c) void {
    if (!hud.vm.show_pause and !hud.vm.show_resume) return;
    if (hud.cbs) |cbs| cbs.on_pause_resume();
}

fn onDisclosure(_: Id, _: Id, _: Id) callconv(.c) void {
    hud.expanded = !hud.expanded;
    render.render();
}

fn onDismiss(_: Id, _: Id, _: Id) callconv(.c) void {
    if (hud.cbs) |cbs| cbs.on_dismiss(hud.shown_rev);
}

/// New or Edit after a result: open the field below the result; Edit restores the request that was sent.
fn onAction(_: Id, _: Id, _: Id) callconv(.c) void {
    hud.editing = true;
    hud.edit_rev = hud.shown_rev;
    setField(if (hud.vm.action == .edit) hud.last_prompt[0..hud.last_prompt_len] else "");
    render.render();
    focusField();
}

fn answer(approved: bool) void {
    // Only the prompt that is on screen, once. The runtime still checks task, confirmation and action ids.
    if (hud.vm.mode != .confirm or hud.confirm.confirm_id == 0 or hud.confirm.confirm_id == hud.answered_confirm) return;
    const ref = hud.confirm;
    hud.answered_confirm = ref.confirm_id;
    render.render();
    if (hud.cbs) |cbs| cbs.on_confirm(approved, ref);
}

fn onAllow(_: Id, _: Id, _: Id) callconv(.c) void {
    answer(true);
}

/// Deny, and the Return key while a confirmation is open: Return never approves.
fn onDeny(_: Id, _: Id, _: Id) callconv(.c) void {
    answer(false);
}

fn onShadow(_: Id, _: Id, _: Id) callconv(.c) void {
    objc.invoke(hud.v.win, "invalidateShadow");
}

pub fn focusField() void {
    objc.set(hud.v.win, "makeFirstResponder:", hud.v.field);
}

const CommandFn = *const fn (Id, Id, Id, Id, Id) callconv(.c) u8;
const ChangeFn = *const fn (Id, Id, Id) callconv(.c) void;

/// Esc clears typed text first, then stops a cancellable task, or hides the bar. Up and Down recall prompts.
fn doCommand(_: Id, _: Id, _: Id, text_view: Id, cmd: Id) callconv(.c) u8 {
    if (cmd == objc.sel("cancelOperation:")) {
        var buf: [1024]u8 = undefined;
        if (fieldText(&buf).len > 0) {
            setField("");
            render.applyMic();
            return 1;
        }
        onStop(null, null, null);
        return 1;
    }
    const recalled = if (cmd == objc.sel("moveUp:"))
        st.history.older()
    else if (cmd == objc.sel("moveDown:"))
        st.history.newer()
    else
        return 0;
    const text = recalled orelse return @intFromBool(cmd == objc.sel("moveUp:"));
    setField(text);
    objc.set(text_view, "moveToEndOfDocument:", null);
    render.applyMic();
    return 1;
}

fn textChanged(_: Id, _: Id, _: Id) callconv(.c) void {
    var buf: [1024]u8 = undefined;
    const ready = fieldText(&buf).len > 0;
    if (ready == hud.send_ready) return;
    hud.send_ready = ready;
    render.applyMic();
}

pub fn register() bool {
    const act_cls = objc.objc_allocateClassPair(objc.cls("NSObject"), "MoonwakeHudActions", 0) orelse return false;
    const methods = [_]struct { name: Z, func: objc.Action }{
        .{ .name = "onSubmit:", .func = onSubmit },
        .{ .name = "onMicOrSend:", .func = onMicOrSend },
        .{ .name = "onToggleMic:", .func = onToggleMic },
        .{ .name = "onSettings:", .func = onSettings },
        .{ .name = "onStop:", .func = onStop },
        .{ .name = "onHide:", .func = onHide },
        .{ .name = "onPauseResume:", .func = onPauseResume },
        .{ .name = "onDisclosure:", .func = onDisclosure },
        .{ .name = "onDismiss:", .func = onDismiss },
        .{ .name = "onAction:", .func = onAction },
        .{ .name = "onAllow:", .func = onAllow },
        .{ .name = "onDeny:", .func = onDeny },
        .{ .name = "onShadow:", .func = onShadow },
    };
    for (methods) |m| {
        if (objc.class_addMethod(act_cls, objc.sel(m.name), m.func, "v@:@") == 0) return false;
    }
    const add_cmd: *const fn (Id, Id, CommandFn, Z) callconv(.c) u8 = @ptrCast(&objc.class_addMethod);
    if (add_cmd(act_cls, objc.sel("control:textView:doCommandBySelector:"), doCommand, "c@:@@:") == 0) return false;
    const add_change: *const fn (Id, Id, ChangeFn, Z) callconv(.c) u8 = @ptrCast(&objc.class_addMethod);
    if (add_change(act_cls, objc.sel("controlTextDidChange:"), textChanged, "v@:@") == 0) return false;
    objc.objc_registerClassPair(act_cls);
    hud.target = objc.get(act_cls, "new") orelse return false;
    return true;
}
