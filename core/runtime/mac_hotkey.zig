//! System-wide shortcut (Option-Space) that summons or dismisses the floating bar from any app.
//! Uses the Carbon hot-key service, which needs no Accessibility permission and never sees other keystrokes.
//! Carbon is loaded at runtime, like AppKit, so headless commands never map it.
const std = @import("std");

const Handler = *const fn (?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.c) i32;

const EventTypeSpec = extern struct {
    event_class: u32,
    event_kind: u32,
};

const HotKeyId = extern struct {
    signature: u32,
    id: u32,
};

const GetTargetFn = *const fn () callconv(.c) ?*anyopaque;
const InstallFn = *const fn (?*anyopaque, Handler, usize, [*]const EventTypeSpec, ?*anyopaque, ?*?*anyopaque) callconv(.c) i32;
const RegisterFn = *const fn (u32, u32, HotKeyId, ?*anyopaque, u32, *?*anyopaque) callconv(.c) i32;

extern "c" fn dlopen(path: [*:0]const u8, flags: c_int) ?*anyopaque;
extern "c" fn dlsym(handle: ?*anyopaque, name: [*:0]const u8) ?*anyopaque;

const k_event_class_keyboard: u32 = fourCC("keyb");
const k_event_hot_key_pressed: u32 = 5;
const k_vk_space: u32 = 49;
const option_key: u32 = 0x0800;

/// The shortcut as shown in menus and tooltips.
pub const label = "⌥Space";

var on_press: ?*const fn () void = null;
var registered: bool = false;

fn fourCC(comptime s: *const [4]u8) u32 {
    return (@as(u32, s[0]) << 24) | (@as(u32, s[1]) << 16) | (@as(u32, s[2]) << 8) | s[3];
}

fn onHotKey(_: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) i32 {
    if (on_press) |cb| cb();
    return 0; // noErr
}

/// Registers Option-Space. Returns false when Carbon is unavailable or another app already owns the shortcut;
/// the menu bar item keeps working either way. Main thread only; call once.
pub fn register(callback: *const fn () void) bool {
    if (registered) return true;
    const rtld_now = 2;
    const lib = dlopen("/System/Library/Frameworks/Carbon.framework/Carbon", rtld_now) orelse return false;
    const get_target: GetTargetFn = @ptrCast(@alignCast(dlsym(lib, "GetApplicationEventTarget") orelse return false));
    const install: InstallFn = @ptrCast(@alignCast(dlsym(lib, "InstallEventHandler") orelse return false));
    const reg: RegisterFn = @ptrCast(@alignCast(dlsym(lib, "RegisterEventHotKey") orelse return false));

    const target = get_target() orelse return false;
    on_press = callback;
    const spec = [_]EventTypeSpec{.{ .event_class = k_event_class_keyboard, .event_kind = k_event_hot_key_pressed }};
    if (install(target, onHotKey, spec.len, &spec, null, null) != 0) return false;
    var ref: ?*anyopaque = null;
    const id: HotKeyId = .{ .signature = fourCC("MnWk"), .id = 1 };
    if (reg(k_vk_space, option_key, id, target, 0, &ref) != 0) return false;
    registered = true;
    return true;
}

test "four-character codes match the Carbon constants" {
    try std.testing.expectEqual(@as(u32, 0x6b657962), fourCC("keyb"));
}
