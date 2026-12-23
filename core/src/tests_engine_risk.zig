//! Engine confirmation for consequential keys, submitting text and multilingual labels (engine_risk.zig).
const std = @import("std");
const testing = std.testing;
const abi = @import("abi.zig");
const keys = @import("keys.zig");
const policy = @import("policy.zig");
const tests = @import("tests.zig");
const H = tests.H;
const cfgDefault = tests.cfgDefault;

const F = abi.AxFlag;
const role_button: u32 = 2;
const role_textfield: u32 = 3;
const role_dialog: u32 = 23;
const code_return: u32 = 0x24;
const code_space: u32 = 0x31;
const code_delete: u32 = 0x33;

fn el(h: *H, id: u64, role: u32, flags: u32, frame: abi.Rect, label: []const u8) void {
    _ = h.feed(.{ .kind = abi.Ev.ax_upsert, .u = .{ .ax = .{ .id = id, .role = role, .flags = flags, .frame = frame, .label = .{ .ptr = label.ptr, .len = @intCast(label.len) } } } });
}

fn key(h: *H, o: abi.Command, id: u64, mods: u32, code: u32) void {
    _ = h.feed(.{ .kind = abi.Ev.action_propose, .u = .{ .propose = .{ .action_id = id, .gen = o.gen, .planned_at = o.seq, .kind = abi.ActionKind.key, .arg = (mods << 16) | code } } });
}

fn typeText(h: *H, o: abi.Command, id: u64, text: []const u8) void {
    _ = h.feed(.{ .kind = abi.Ev.action_propose, .u = .{ .propose = .{ .action_id = id, .gen = o.gen, .planned_at = o.seq, .kind = abi.ActionKind.type_text, .text = .{ .ptr = text.ptr, .len = @intCast(text.len) } } } });
}

/// True when the next poll asks a person; false when it posts input directly.
fn asks(h: *H) !bool {
    const c = h.poll();
    if (H.find(c, abi.Cmd.confirm_request) != null) return true;
    if (H.find(c, abi.Cmd.post_input) != null) return false;
    return error.NeitherConfirmNorPost;
}

const btn: abi.Rect = .{ .x = 600, .y = 400, .w = 80, .h = 30 };
const field: abi.Rect = .{ .x = 100, .y = 400, .w = 400, .h = 30 };
const pressable_flags = F.showing | F.enabled | F.has_action;

test "primary+Return and Finder delete combinations ask, with or without a mirror" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    const o = try h.session();
    key(&h, o, 1, keys.mod_cmd, code_return);
    try testing.expect(try asks(&h));
    _ = h.feed(.{ .kind = abi.Ev.confirm, .u = .{ .confirm = .{ .action_id = 1, .approved = 0 } } });
    _ = h.poll();
    key(&h, o, 2, keys.mod_ctrl, code_return);
    try testing.expect(try asks(&h));
    _ = h.feed(.{ .kind = abi.Ev.confirm, .u = .{ .confirm = .{ .action_id = 2, .approved = 0 } } });
    _ = h.poll();
    key(&h, o, 3, keys.mod_cmd, code_delete);
    try testing.expect(try asks(&h));
}

test "primary+Delete in a focused text field edits text and does not ask" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    el(&h, 1, role_textfield, F.focused | F.editable | F.showing, field, "Asunto");
    const o = try h.session();
    key(&h, o, 1, keys.mod_cmd, code_delete);
    try testing.expect(!try asks(&h));
}

test "bare Return is routine without focus, and inherits a focused consequential button" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    el(&h, 1, role_button, pressable_flags, btn, "Enviar");
    const o = try h.session();
    key(&h, o, 1, 0, code_return); // nothing focused: the target is unknown, as before
    try testing.expect(!try asks(&h));
    _ = tests.result(&h, 1, true);
    _ = h.poll();
    el(&h, 1, role_button, pressable_flags | F.focused, btn, "Enviar"); // Tab moved focus to the button
    key(&h, o, 2, 0, code_return);
    try testing.expect(try asks(&h));
}

test "Space on a focused purchase button asks; on a routine button it does not" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    el(&h, 1, role_button, pressable_flags | F.focused, btn, "Comprar ahora");
    const o = try h.session();
    key(&h, o, 1, 0, code_space);
    try testing.expect(try asks(&h));
    _ = h.feed(.{ .kind = abi.Ev.confirm, .u = .{ .confirm = .{ .action_id = 1, .approved = 0 } } });
    _ = h.poll();
    el(&h, 1, role_button, pressable_flags | F.focused, btn, "Siguiente");
    key(&h, o, 2, 0, code_space);
    try testing.expect(!try asks(&h));
}

test "Return or a trailing line break in a composer with a send button asks" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    el(&h, 1, role_textfield, F.focused | F.editable | F.showing, field, "Mensaje");
    el(&h, 2, role_button, pressable_flags, btn, "Enviar");
    const o = try h.session();
    typeText(&h, o, 1, "hola"); // no line break: plain typing
    try testing.expect(!try asks(&h));
    _ = tests.result(&h, 1, true);
    _ = h.poll();
    typeText(&h, o, 2, "hola\n");
    try testing.expect(try asks(&h));
    _ = h.feed(.{ .kind = abi.Ev.confirm, .u = .{ .confirm = .{ .action_id = 2, .approved = 0 } } });
    _ = h.poll();
    key(&h, o, 3, 0, code_return);
    try testing.expect(try asks(&h));
}

test "Return in a text field without a send control stays routine" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    el(&h, 1, role_textfield, F.focused | F.editable | F.showing, field, "Notas");
    el(&h, 2, role_button, pressable_flags, btn, "Guardar borrador");
    const o = try h.session();
    key(&h, o, 1, 0, code_return);
    try testing.expect(!try asks(&h));
}

test "Return with a modal dialog that holds a consequential button asks" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    el(&h, 1, role_dialog, F.modal | F.showing, .{ .x = 400, .y = 300, .w = 400, .h = 200 }, "¿Eliminar 3 archivos?");
    el(&h, 2, role_button, pressable_flags, .{ .x = 650, .y = 440, .w = 100, .h = 30 }, "Eliminar");
    el(&h, 3, role_button, pressable_flags, .{ .x = 520, .y = 440, .w = 100, .h = 30 }, "Cancelar");
    const o = try h.session();
    key(&h, o, 1, 0, code_return);
    try testing.expect(try asks(&h));
}

test "many modal elements fall back to every visible control and stay bounded" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    var i: u64 = 0;
    while (i < 200) : (i += 1) {
        const x: i32 = @intCast(10 + (i % 20) * 40);
        const y: i32 = @intCast(10 + (i / 20) * 40);
        el(&h, 100 + i, role_button, pressable_flags | F.modal, .{ .x = x, .y = y, .w = 30, .h = 30 }, "OK");
    }
    el(&h, 1, role_button, pressable_flags, .{ .x = 900, .y = 700, .w = 80, .h = 30 }, "Löschen");
    const o = try h.session();
    key(&h, o, 1, 0, code_return);
    try testing.expect(try asks(&h));
}

test "clicking a Spanish consequential control asks" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    el(&h, 7, role_button, pressable_flags, btn, "Eliminar cuenta");
    const o = try h.session();
    _ = tests.propose(&h, 1, o.gen, o.seq, abi.ActionKind.click, 620, 410, 7, 0, "");
    try testing.expect(try asks(&h));
}

fn click(h: *H, o: abi.Command, id: u64, target: u64) void {
    _ = h.feed(.{ .kind = abi.Ev.action_propose, .u = .{ .propose = .{ .action_id = id, .gen = o.gen, .planned_at = o.seq, .kind = abi.ActionKind.click, .target = target, .x = 640, .y = 415 } } });
}

fn autoConfig(flags: u32) abi.Config {
    var cfg = cfgDefault();
    cfg.confirm_risk = 3;
    cfg.flags |= flags;
    return cfg;
}

test "automatic mode asks for an unrequested delete and runs a requested one" {
    var h = try H.init(autoConfig(0));
    defer h.deinit();
    el(&h, 1, role_button, pressable_flags, btn, "Delete");
    const o = try h.session();
    click(&h, o, 1, 1);
    try testing.expect(try asks(&h));
    _ = h.feed(.{ .kind = abi.Ev.confirm, .u = .{ .confirm = .{ .action_id = 1, .approved = 0 } } });
    _ = h.poll();
    h.e.intent_cats = policy.intentCats("delete the old note");
    click(&h, o, 2, 1);
    try testing.expect(!try asks(&h));
}

test "automatic mode always asks for a payment, also through a bare pixel click" {
    var h = try H.init(autoConfig(0));
    defer h.deinit();
    el(&h, 1, role_button, pressable_flags, btn, "Pay now");
    const o = try h.session();
    h.e.intent_cats = policy.intentCats("pay the invoice");
    click(&h, o, 1, 0);
    try testing.expect(try asks(&h));
}

test "automatic mode does not ask to take the foreground" {
    var h = try H.init(autoConfig(abi.ConfigFlag.background_first));
    defer h.deinit();
    el(&h, 1, role_button, pressable_flags, btn, "Next");
    const o = try h.session();
    click(&h, o, 1, 1);
    try testing.expect(!try asks(&h));
}

test "reaching for the answer is not a takeover, Escape still cancels" {
    var h = try H.init(cfgDefault());
    defer h.deinit();
    el(&h, 1, role_button, pressable_flags, btn, "Send");
    const o = try h.session();
    click(&h, o, 1, 1);
    try testing.expect(try asks(&h));
    _ = h.feed(.{ .kind = abi.Ev.user_input, .u = .{ .input = .{ .flags = abi.UserInputFlag.pointer | abi.UserInputFlag.click, .x = 10, .y = 10 } } });
    try testing.expect(!h.e.takeover);
    try testing.expectEqual(abi.Status.ok, h.feed(.{ .kind = abi.Ev.confirm, .u = .{ .confirm = .{ .action_id = 1, .approved = 1 } } }));
    try testing.expect(H.find(h.poll(), abi.Cmd.post_input) != null);
    _ = tests.result(&h, 1, true);
    _ = h.poll();
    click(&h, o, 2, 1);
    _ = h.poll();
    _ = h.feed(.{ .kind = abi.Ev.user_input, .u = .{ .input = .{ .flags = abi.UserInputFlag.keyboard | abi.UserInputFlag.emergency } } });
    try testing.expect(h.e.takeover);
}
