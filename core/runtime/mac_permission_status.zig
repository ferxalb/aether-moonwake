//! Live authorization status for the three permissions Moonwake can use, and the supported ways to ask for them.
//! Reading a status never prompts and never opens a device. Requests are explicit user actions from the Settings
//! or welcome window. The microphone has no request here: macOS asks when dictation first opens the microphone.
const std = @import("std");
const mac = @import("platform.zig");
const objc = @import("mac_objc.zig");

pub const Auth = enum { granted, denied, unknown };
pub const Kind = enum { accessibility, screen_recording, microphone };

pub fn status(k: Kind) Auth {
    return switch (k) {
        .accessibility => if (mac.Ax.trusted()) .granted else .denied,
        .screen_recording => if (mac.screenRecordingGranted()) .granted else .denied,
        .microphone => microphone(),
    };
}

/// AVAuthorizationStatus: 0 not determined, 1 restricted, 2 denied, 3 authorized.
pub fn fromAv(raw: isize) Auth {
    return switch (raw) {
        3 => .granted,
        0 => .unknown,
        else => .denied,
    };
}

fn microphone() Auth {
    const rtld_now = 2;
    _ = objc.dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation", rtld_now);
    const cls = objc.cls("AVCaptureDevice") orelse return .unknown;
    const call: *const fn (objc.Id, objc.Id, objc.Id) callconv(.c) isize = @ptrCast(&objc.objc_msgSend);
    return fromAv(call(cls, objc.sel("authorizationStatusForMediaType:"), objc.str("soun")));
}

/// Shows the system prompt where macOS offers one. Returns the status afterwards.
pub fn request(k: Kind) Auth {
    switch (k) {
        .accessibility => _ = mac.Ax.requestTrust(),
        .screen_recording => _ = mac.requestScreenRecording(),
        .microphone => {},
    }
    return status(k);
}

pub fn paneUrl(k: Kind) [:0]const u8 {
    return switch (k) {
        .accessibility => "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
        .screen_recording => "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
        .microphone => "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone",
    };
}

/// Opens the matching System Settings pane.
pub fn openPane(k: Kind) void {
    const url_of: *const fn (objc.Id, objc.Id, objc.Id) callconv(.c) objc.Id = @ptrCast(&objc.objc_msgSend);
    const url = url_of(objc.cls("NSURL"), objc.sel("URLWithString:"), objc.str(paneUrl(k))) orelse return;
    const ws = objc.get(objc.cls("NSWorkspace"), "sharedWorkspace") orelse return;
    const open: *const fn (objc.Id, objc.Id, objc.Id) callconv(.c) u8 = @ptrCast(&objc.objc_msgSend);
    _ = open(ws, objc.sel("openURL:"), url);
}

test "authorization codes map to states without treating restriction as consent" {
    try std.testing.expectEqual(Auth.granted, fromAv(3));
    try std.testing.expectEqual(Auth.unknown, fromAv(0));
    try std.testing.expectEqual(Auth.denied, fromAv(1));
    try std.testing.expectEqual(Auth.denied, fromAv(2));
}

test "every permission has a System Settings pane" {
    for (std.enums.values(Kind)) |k| try std.testing.expect(std.mem.startsWith(u8, paneUrl(k), "x-apple.systempreferences:"));
}
