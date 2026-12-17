//! When a model's pixel click may run as a background accessibility press instead (sans-I/O, pure).
//!
//! A plain left click on a control that exposes a press action does the same thing as that action, but the
//! press needs no pointer movement, no focus change and no foreground authorization, and it is verified through
//! accessibility state. Text inputs, sliders and other controls whose click position matters keep pixel input.
const abi = @import("abi.zig");

/// Roles (elements.Store.roleName codes) whose activation is position independent.
fn pressableRole(role: u32) bool {
    return switch (role) {
        2, // button
        6, // checkbox
        7, // radiobutton
        9, // menuitem
        10, // link
        13, // tab
        => true,
        else => false,
    };
}

/// True when a click with `button` (0 = left) and modifier bits `mods` on an element with `role` and `flags` can
/// be executed as `ActionKind.ax_press` on that element.
pub fn clickAsPress(role: u32, flags: u32, button: u32, mods: u32) bool {
    if (button != 0 or mods != 0) return false;
    if (!pressableRole(role)) return false;
    if (flags & abi.AxFlag.has_action == 0) return false;
    if (flags & (abi.AxFlag.secure | abi.AxFlag.editable | abi.AxFlag.offscreen) != 0) return false;
    return true;
}

const testing = @import("std").testing;

test "plain left clicks on pressable controls become accessibility presses" {
    const act = abi.AxFlag.has_action | abi.AxFlag.enabled | abi.AxFlag.showing;
    try testing.expect(clickAsPress(2, act, 0, 0)); // button
    try testing.expect(clickAsPress(6, act, 0, 0)); // checkbox
    try testing.expect(!clickAsPress(2, act, 1, 0)); // right click keeps its context menu
    try testing.expect(!clickAsPress(2, act, 0, 1)); // modified click
    try testing.expect(!clickAsPress(2, abi.AxFlag.enabled, 0, 0)); // no press action exposed
    try testing.expect(!clickAsPress(3, act | abi.AxFlag.editable, 0, 0)); // text field: caret position matters
    try testing.expect(!clickAsPress(17, act, 0, 0)); // slider: position matters
    try testing.expect(!clickAsPress(2, act | abi.AxFlag.offscreen, 0, 0));
}
