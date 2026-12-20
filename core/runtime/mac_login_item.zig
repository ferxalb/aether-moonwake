//! "Open at login" through the supported `SMAppService` API (macOS 13 and later). The system owns the state: it is
//! read from the service every time, never cached, so a change made in System Settings shows up when the window is
//! shown again. Registration works only for an installed, signed app bundle; anything else reports `unavailable`.
const objc = @import("mac_objc.zig");

const Id = objc.Id;

pub const State = enum { off, on, needs_approval, unavailable };

fn mainService() Id {
    const rtld_now = 2;
    _ = objc.dlopen("/System/Library/Frameworks/ServiceManagement.framework/ServiceManagement", rtld_now);
    const cls = objc.cls("SMAppService") orelse return null;
    return objc.get(cls, "mainAppService");
}

/// Maps `SMAppServiceStatus` (0 not registered, 1 enabled, 2 requires approval, 3 not found).
pub fn fromStatus(raw: isize) State {
    return switch (raw) {
        0 => .off,
        1 => .on,
        2 => .needs_approval,
        else => .unavailable,
    };
}

pub fn state() State {
    const svc = mainService() orelse return .unavailable;
    return fromStatus(objc.getInt(svc, "status"));
}

/// Registers or unregisters the app. Returns false when the system refused (for example an app outside /Applications
/// that is not signed); the caller shows the state it reads back, not what it asked for.
pub fn set(on: bool) bool {
    const svc = mainService() orelse return false;
    var err: Id = null;
    const call: *const fn (Id, Id, *Id) callconv(.c) u8 = @ptrCast(&objc.objc_msgSend);
    return call(svc, objc.sel(if (on) "registerAndReturnError:" else "unregisterAndReturnError:"), &err) != 0;
}

test "status values map to states" {
    const t = @import("std").testing;
    try t.expectEqual(State.off, fromStatus(0));
    try t.expectEqual(State.on, fromStatus(1));
    try t.expectEqual(State.needs_approval, fromStatus(2));
    try t.expectEqual(State.unavailable, fromStatus(3));
    try t.expectEqual(State.unavailable, fromStatus(-1));
}
