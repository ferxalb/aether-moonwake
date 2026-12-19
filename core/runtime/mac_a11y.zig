//! VoiceOver announcements for floating UI state that has no focusable element: task finished, paused or
//! needing attention. AppKit is loaded at runtime, so its exported function is resolved through dlsym.
const objc = @import("mac_objc.zig");

const Id = objc.Id;

const PostFn = *const fn (Id, Id, Id) callconv(.c) void;

extern "c" fn dlsym(handle: ?*anyopaque, name: [*:0]const u8) ?*anyopaque;

const rtld_default: ?*anyopaque = @ptrFromInt(@as(usize, @bitCast(@as(isize, -2))));
const priority_high: isize = 90; // NSAccessibilityPriorityHigh

/// Asks VoiceOver (when running) to speak `text` at high priority. Silent no-op without assistive technology.
pub fn announce(text: []const u8) void {
    if (text.len == 0) return;
    const post: PostFn = @ptrCast(@alignCast(dlsym(rtld_default, "NSAccessibilityPostNotificationWithUserInfo") orelse return));
    const app = objc.get(objc.cls("NSApplication"), "sharedApplication") orelse return;
    const num: *const fn (Id, Id, isize) callconv(.c) Id = @ptrCast(&objc.objc_msgSend);
    const msg = objc.strSlice(text) orelse return;
    const prio = num(objc.cls("NSNumber"), objc.sel("numberWithInteger:"), priority_high) orelse return;
    var values = [_]Id{ msg, prio };
    var keys = [_]Id{ objc.str("AXAnnouncementKey"), objc.str("AXPriorityKey") };
    const make: *const fn (Id, Id, [*]Id, [*]Id, usize) callconv(.c) Id = @ptrCast(&objc.objc_msgSend);
    const info = make(objc.cls("NSDictionary"), objc.sel("dictionaryWithObjects:forKeys:count:"), &values, &keys, values.len) orelse return;
    post(app, objc.str("AXAnnouncementRequested"), info);
}
