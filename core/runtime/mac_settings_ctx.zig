//! State shared by the Settings panes: the action target, the pane geometry, and a one-line feedback message that the
//! window shows under the current pane. Main thread only.
const std = @import("std");
const objc = @import("mac_objc.zig");
const kit = @import("mac_ui_kit.zig");
const app = @import("mac_app.zig");
const S = @import("mac_app_strings.zig");

pub const Id = objc.Id;
pub const Pane = enum(u8) { general, permissions, intelligence, voice };

pub const content_w: f64 = 560;
pub const content_h: f64 = 450;
pub const margin: f64 = 28;
pub const inner_w: f64 = content_w - 2 * margin;

pub var target: Id = null;
/// Rebuilds the visible pane after a state change.
pub var rebuild: *const fn () void = noop;
/// Rebuilds the toolbar and pane after a language change.
pub var relocalize: *const fn () void = noop;
pub var details_open: bool = false;

var msg_buf: [200]u8 = undefined;
var msg_len: usize = 0;

fn noop() void {}

pub fn tr(s: S.Str) []const u8 {
    return app.tr(s);
}

/// Shows `text` as feedback under the next rebuilt pane.
pub fn say(text: []const u8) void {
    msg_len = @min(text.len, msg_buf.len);
    @memcpy(msg_buf[0..msg_len], text[0..msg_len]);
}

pub fn clearMessage() void {
    msg_len = 0;
}

pub fn message() []const u8 {
    return msg_buf[0..msg_len];
}

pub const Action = kit.Action;

/// Adds the pending feedback message, when there is one, as the last line of a pane.
pub fn addMessage(flow: *kit.Flow) void {
    if (msg_len == 0) return;
    flow.gap(8);
    flow.add(kit.text(message(), inner_w, 12, 0.0, kit.color("secondaryLabelColor")), margin);
}
