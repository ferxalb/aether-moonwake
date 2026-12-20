//! System-wide shortcut that summons or dismisses the floating bar from any app (Option-Space by default, configurable
//! in Settings). Uses the Carbon hot-key service, which needs no Accessibility permission and never sees other
//! keystrokes. Carbon is loaded at runtime, like AppKit, so headless commands never map it.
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
const UnregisterFn = *const fn (?*anyopaque) callconv(.c) i32;

extern "c" fn dlopen(path: [*:0]const u8, flags: c_int) ?*anyopaque;
extern "c" fn dlsym(handle: ?*anyopaque, name: [*:0]const u8) ?*anyopaque;

const k_event_class_keyboard: u32 = fourCC("keyb");
const k_event_hot_key_pressed: u32 = 5;

var on_press: ?*const fn () void = null;
var api: ?struct { target: ?*anyopaque, reg: RegisterFn, unreg: UnregisterFn } = null;
var current: ?*anyopaque = null;

fn fourCC(comptime s: *const [4]u8) u32 {
    return (@as(u32, s[0]) << 24) | (@as(u32, s[1]) << 16) | (@as(u32, s[2]) << 8) | s[3];
}

fn onHotKey(_: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) i32 {
    if (on_press) |cb| cb();
    return 0; // noErr
}

/// Installs the handler once and registers (`key`, `mods`). Returns false when Carbon is unavailable or another app
/// already owns the combination; the menu bar item keeps working either way. Main thread only.
pub fn register(callback: *const fn () void, key: u16, mods: u16) bool {
    if (api == null) {
        const rtld_now = 2;
        const lib = dlopen("/System/Library/Frameworks/Carbon.framework/Carbon", rtld_now) orelse return false;
        const get_target: GetTargetFn = @ptrCast(@alignCast(dlsym(lib, "GetApplicationEventTarget") orelse return false));
        const install: InstallFn = @ptrCast(@alignCast(dlsym(lib, "InstallEventHandler") orelse return false));
        const reg: RegisterFn = @ptrCast(@alignCast(dlsym(lib, "RegisterEventHotKey") orelse return false));
        const unreg: UnregisterFn = @ptrCast(@alignCast(dlsym(lib, "UnregisterEventHotKey") orelse return false));
        const target = get_target() orelse return false;
        const spec = [_]EventTypeSpec{.{ .event_class = k_event_class_keyboard, .event_kind = k_event_hot_key_pressed }};
        if (install(target, onHotKey, spec.len, &spec, null, null) != 0) return false;
        api = .{ .target = target, .reg = reg, .unreg = unreg };
    }
    on_press = callback;
    return rebind(key, mods);
}

/// Moves the shortcut to (`key`, `mods`). The previous registration is replaced only when the new one succeeds, so a
/// combination another app owns leaves the working shortcut in place and reports false.
pub fn rebind(key: u16, mods: u16) bool {
    const a = api orelse return false;
    var ref: ?*anyopaque = null;
    const id: HotKeyId = .{ .signature = fourCC("MnWk"), .id = 1 };
    // Register the new one first: the same combination twice from this process is answered as already taken, so the
    // old registration is released only after the new one is accepted.
    if (a.reg(key, mods, id, a.target, 0, &ref) != 0) return false;
    if (current) |old| _ = a.unreg(old);
    current = ref;
    return true;
}

test "four-character codes match the Carbon constants" {
    try std.testing.expectEqual(@as(u32, 0x6b657962), fourCC("keyb"));
}
