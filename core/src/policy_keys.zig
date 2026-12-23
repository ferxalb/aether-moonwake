//! Risk of key combinations (sans-I/O, pure). Key spec: (modifiers << 16) | macOS ANSI virtual key code, the
//! encoding of keys.zig (modifiers: 1 cmd, 2 shift, 4 option, 8 control).
//!
//! Command and Control are treated alike ("primary"), so one table covers macOS and Linux. A key that triggers
//! the control it lands on (Return, Enter, Space without modifiers) has no risk of its own: it inherits the risk
//! of that control, which needs the accessibility mirror and is resolved by engine_risk.zig.
const keys = @import("keys.zig");
const Cat = @import("policy_lexicon.zig").Cat;

pub const code_return: u16 = 0x24;
pub const code_keypad_enter: u16 = 0x4C;
pub const code_space: u16 = 0x31;
pub const code_delete: u16 = 0x33; // backspace
pub const code_forward_delete: u16 = 0x75;
pub const code_d: u16 = 0x02;
pub const code_q: u16 = 0x0C;

const primary = keys.mod_cmd | keys.mod_ctrl;

pub const KeyRisk = struct {
    /// Categories of the combination itself.
    cats: u32 = 0,
    /// The combination edits text when an editable element has focus (word or line deletion), so `cats` apply
    /// only when the focused element is not editable.
    text_edit: bool = false,
    /// The key activates what it lands on: Return/Enter (default button, form or composer submit) or Space
    /// (focused button). Inherit the risk of that control.
    inherit: Inherit = .none,
};

pub const Inherit = enum(u8) { none, enter, space };

pub fn classifyKey(spec: u32) KeyRisk {
    const mods = spec >> 16;
    const code: u16 = @truncate(spec);
    const is_enter = code == code_return or code == code_keypad_enter;
    const is_delete = code == code_delete or code == code_forward_delete;
    if (mods & primary != 0) {
        if (is_enter) return .{ .cats = Cat.send }; // Mail, Messages, chat composers
        if (code == code_d and mods & keys.mod_shift != 0) return .{ .cats = Cat.send }; // Mail: Send
        if (is_delete) {
            // With Shift or Option, Finder empties the Trash or deletes without it.
            const permanent: u32 = if (mods & (keys.mod_shift | keys.mod_opt) != 0) Cat.severe else 0;
            return .{ .cats = Cat.destroy | permanent, .text_edit = true };
        }
        if (code == code_q) return .{ .cats = Cat.system }; // quit, possibly discarding work
        return .{};
    }
    if (is_delete and mods & keys.mod_shift != 0) return .{ .cats = Cat.destroy | Cat.severe, .text_edit = true }; // permanent delete
    if (mods == 0 and is_enter) return .{ .inherit = .enter };
    if (mods == 0 and code == code_space) return .{ .inherit = .space };
    return .{};
}

/// Typed text that ends in a line break submits like Return (chat composers, single-line forms).
pub fn textSubmits(text: []const u8) bool {
    return text.len > 0 and (text[text.len - 1] == '\n' or text[text.len - 1] == '\r');
}

const testing = @import("std").testing;

fn combo(mods: u32, code: u16) u32 {
    return (mods << 16) | code;
}

test "primary combinations that send, delete or quit are consequential on macOS and Linux" {
    try testing.expectEqual(Cat.send, classifyKey(combo(keys.mod_cmd, code_return)).cats);
    try testing.expectEqual(Cat.send, classifyKey(combo(keys.mod_ctrl, code_return)).cats);
    try testing.expectEqual(Cat.send, classifyKey(combo(keys.mod_cmd, code_keypad_enter)).cats);
    try testing.expectEqual(Cat.send, classifyKey(combo(keys.mod_cmd | keys.mod_shift, code_d)).cats);
    try testing.expectEqual(Cat.destroy, classifyKey(combo(keys.mod_cmd, code_delete)).cats);
    try testing.expectEqual(Cat.destroy | Cat.severe, classifyKey(combo(keys.mod_cmd | keys.mod_shift, code_delete)).cats);
    try testing.expectEqual(Cat.destroy | Cat.severe, classifyKey(combo(keys.mod_cmd | keys.mod_opt, code_delete)).cats);
    try testing.expect(classifyKey(combo(keys.mod_cmd, code_delete)).text_edit);
    try testing.expectEqual(Cat.destroy | Cat.severe, classifyKey(combo(keys.mod_shift, code_forward_delete)).cats);
    try testing.expectEqual(Cat.system, classifyKey(combo(keys.mod_cmd, code_q)).cats);
}

test "ordinary keys are routine; bare Return and Space inherit" {
    try testing.expectEqual(KeyRisk{}, classifyKey(combo(keys.mod_cmd, 0x01))); // cmd+S
    try testing.expectEqual(KeyRisk{}, classifyKey(combo(keys.mod_cmd, code_d))); // cmd+D without shift
    try testing.expectEqual(KeyRisk{}, classifyKey(combo(0, code_delete))); // backspace
    try testing.expectEqual(KeyRisk{}, classifyKey(combo(keys.mod_shift, code_return))); // newline in chats
    try testing.expectEqual(KeyRisk{}, classifyKey(combo(0, 0x30))); // tab
    try testing.expectEqual(Inherit.enter, classifyKey(combo(0, code_return)).inherit);
    try testing.expectEqual(Inherit.enter, classifyKey(combo(0, code_keypad_enter)).inherit);
    try testing.expectEqual(Inherit.space, classifyKey(combo(0, code_space)).inherit);
}

test "text submits only when it ends in a line break" {
    try testing.expect(textSubmits("hola\n"));
    try testing.expect(textSubmits("ok\r"));
    try testing.expect(!textSubmits("línea 1\nlínea 2"));
    try testing.expect(!textSubmits(""));
}
