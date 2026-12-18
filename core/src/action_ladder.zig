//! Action ladder: the least intrusive way to carry out a model's proposal (sans-I/O, pure).
//!
//! A proposal climbs only as far as it must:
//!   rung `ax`         accessibility action on the element (AXPress / AT-SPI Action, AXValue / EditableText):
//!                     no pointer, no focus change, verified through accessibility state;
//!   rung `window`     input addressed to the target window only (process-targeted keys on macOS, window-targeted
//!                     X11 events on Linux): no pointer movement, no focus change;
//!   rung `foreground` shared pointer and keyboard: needs foreground authorization or a confirmation.
//!
//! Each step down is taken only when it is semantically identical to the proposal:
//!   * a plain left click on a pressable control is its press (press_policy.zig);
//!   * typing into the focused, empty, editable, non-secure element is setting its value, as long as the text
//!     does not submit (no line break) and fits the value channel;
//!   * keys, typing and scrolling go to the window only when the platform says that window can take them now.
//! The ladder never climbs on its own: a refused lower rung is reported, never retried in the foreground.
const std = @import("std");
const abi = @import("abi.zig");
const press_policy = @import("press_policy.zig");
const K = abi.ActionKind;

pub const Rung = enum(u8) { ax, window, foreground, none };

/// What the platform can deliver to the proposal's target window right now (computed by the host per proposal).
pub const Caps = packed struct(u8) {
    bg_click: bool = false,
    bg_scroll: bool = false,
    bg_key: bool = false,
    bg_type: bool = false,
    _pad: u4 = 0,
};

/// Accessibility facts about the bound target element (zeroed when there is none).
pub const Target = struct {
    present: bool = false,
    role: u32 = 0,
    flags: u32 = 0,
    value_len: u32 = 0,
};

/// Bytes the value channel carries (the host's set_value buffer).
pub const max_set_value = 256;

pub const Choice = struct { kind: u32, rung: Rung };

/// Chooses the lowest rung for `kind` with argument `arg` and text `text`. `window_known` is true when the
/// proposal names a real target window.
pub fn choose(kind: u32, arg: u32, text: []const u8, t: Target, window_known: bool, caps: Caps) Choice {
    switch (kind) {
        K.click => {
            if (t.present and press_policy.clickAsPress(t.role, t.flags, arg & 0xFFFF, arg >> 16)) return .{ .kind = K.ax_press, .rung = .ax };
            if (window_known and caps.bg_click) return .{ .kind = K.bg_click, .rung = .window };
        },
        K.double_click => if (window_known and caps.bg_click) return .{ .kind = K.bg_double_click, .rung = .window },
        K.type_text => {
            if (t.present and typingIsSetValue(t, text)) return .{ .kind = K.set_value, .rung = .ax };
            if (window_known and caps.bg_type) return .{ .kind = K.bg_type, .rung = .window };
        },
        K.key => if (window_known and caps.bg_key) return .{ .kind = K.bg_key, .rung = .window },
        K.scroll => if (window_known and caps.bg_scroll) return .{ .kind = K.bg_scroll, .rung = .window },
        K.ax_press, K.set_value => return .{ .kind = kind, .rung = .ax },
        K.bg_click, K.bg_double_click, K.bg_scroll, K.bg_key, K.bg_type => return .{ .kind = kind, .rung = .window },
        else => {},
    }
    return .{ .kind = kind, .rung = if (isInput(kind)) .foreground else .none };
}

fn isInput(kind: u32) bool {
    return switch (kind) {
        K.click, K.double_click, K.type_text, K.key, K.scroll, K.move, K.drag => true,
        else => false,
    };
}

/// Typing equals replacing the value only into an empty, focused, editable, enabled, non-secure element, with text
/// that does not submit or move focus and fits the value channel.
fn typingIsSetValue(t: Target, text: []const u8) bool {
    const need = abi.AxFlag.focused | abi.AxFlag.editable | abi.AxFlag.enabled;
    if (t.flags & need != need) return false;
    if (t.flags & (abi.AxFlag.secure | abi.AxFlag.offscreen) != 0) return false;
    if (t.value_len != 0 or text.len == 0 or text.len > max_set_value) return false;
    if (std.mem.indexOfAny(u8, text, "\r\n\t") != null) return false;
    return std.unicode.utf8ValidateSlice(text);
}

pub fn rungName(r: Rung) []const u8 {
    return switch (r) {
        .ax => "accessibility",
        .window => "window",
        .foreground => "foreground",
        .none => "none",
    };
}

// ------------------------------------------------------------------------------------------------ tests

const testing = std.testing;
const F = abi.AxFlag;

const field: Target = .{ .present = true, .role = 3, .flags = F.focused | F.editable | F.enabled | F.showing };
const all: Caps = .{ .bg_click = true, .bg_scroll = true, .bg_key = true, .bg_type = true };

test "clicks on pressable controls become presses, others go to the window when it can take them" {
    const button: Target = .{ .present = true, .role = 2, .flags = F.has_action | F.enabled | F.showing };
    try testing.expectEqual(Choice{ .kind = K.ax_press, .rung = .ax }, choose(K.click, 0, "", button, true, .{}));
    try testing.expectEqual(Choice{ .kind = K.bg_click, .rung = .window }, choose(K.click, 1, "", button, true, all));
    try testing.expectEqual(Choice{ .kind = K.click, .rung = .foreground }, choose(K.click, 1, "", button, true, .{}));
    try testing.expectEqual(Choice{ .kind = K.click, .rung = .foreground }, choose(K.click, 0, "", .{}, false, all));
}

test "typing into an empty focused field is setting its value" {
    try testing.expectEqual(Choice{ .kind = K.set_value, .rung = .ax }, choose(K.type_text, 0, "hola", field, true, .{}));
    var full = field;
    full.value_len = 3; // appending at the caret is not the same as replacing
    try testing.expectEqual(Choice{ .kind = K.bg_type, .rung = .window }, choose(K.type_text, 0, "x", full, true, all));
    try testing.expectEqual(Choice{ .kind = K.type_text, .rung = .foreground }, choose(K.type_text, 0, "x", full, true, .{}));
}

test "typing that submits, moves focus, is too long, invalid or secure keeps keyboard input" {
    try testing.expectEqual(K.type_text, choose(K.type_text, 0, "hi\n", field, false, .{}).kind);
    try testing.expectEqual(K.type_text, choose(K.type_text, 0, "a\tb", field, false, .{}).kind);
    try testing.expectEqual(K.type_text, choose(K.type_text, 0, "\xff", field, false, .{}).kind);
    try testing.expectEqual(K.type_text, choose(K.type_text, 0, "", field, false, .{}).kind);
    const long: [max_set_value + 1]u8 = @splat('a');
    try testing.expectEqual(K.type_text, choose(K.type_text, 0, &long, field, false, .{}).kind);
    var sec = field;
    sec.flags |= F.secure;
    try testing.expectEqual(K.type_text, choose(K.type_text, 0, "pw", sec, false, .{}).kind);
    var unfocused = field;
    unfocused.flags &= ~F.focused;
    try testing.expectEqual(K.type_text, choose(K.type_text, 0, "x", unfocused, false, .{}).kind);
}

test "keys and scrolls go to the window only with a known window and a capable platform" {
    try testing.expectEqual(Choice{ .kind = K.bg_key, .rung = .window }, choose(K.key, 36, "", .{}, true, all));
    try testing.expectEqual(Choice{ .kind = K.key, .rung = .foreground }, choose(K.key, 36, "", .{}, false, all));
    try testing.expectEqual(Choice{ .kind = K.bg_scroll, .rung = .window }, choose(K.scroll, 0, "", .{}, true, all));
    try testing.expectEqual(Choice{ .kind = K.scroll, .rung = .foreground }, choose(K.scroll, 0, "", .{}, true, .{ .bg_key = true }));
    try testing.expectEqual(Choice{ .kind = K.drag, .rung = .foreground }, choose(K.drag, 0, "", .{}, true, all));
}

test "already-background kinds keep their rung" {
    try testing.expectEqual(Rung.ax, choose(K.ax_press, 0, "", .{}, false, .{}).rung);
    try testing.expectEqual(Rung.window, choose(K.bg_type, 0, "x", .{}, true, .{}).rung);
    try testing.expectEqual(Rung.none, choose(0, 0, "", .{}, false, .{}).rung);
}
