//! macOS accessibility notifications: one AXObserver for the tracked application, serviced on the AX worker's run
//! loop. It replaces polling as the trigger for accessibility snapshots and window listings: a window that opens,
//! moves or changes title, a value that changes after an action, or a focus change reaches the engine within one
//! pump (the AX worker pumps every 25 ms and snapshots at most every 30 ms), and is independent evidence for
//! verification, as AT-SPI events are on Linux.
//!
//! Threading: created, pumped and destroyed on the AX worker only (callbacks run inside `pump`). AX IPC blocks on
//! the target application, so the application element gets the default 250 ms messaging timeout before any call.
//! A pid whose observer cannot be created (no Accessibility permission, process gone) is retried after
//! `retry_ns`, never on every pump.
const std = @import("std");
const cf = @import("cf.zig");
const sync = @import("sync.zig");

const AXObserverRef = *anyopaque;
const Callback = *const fn (AXObserverRef, cf.AXUIElementRef, cf.CFStringRef, ?*anyopaque) callconv(.c) void;
extern "c" fn AXObserverCreate(pid: i32, cb: Callback, out: *?AXObserverRef) cf.AXError;
extern "c" fn AXObserverAddNotification(obs: AXObserverRef, e: cf.AXUIElementRef, n: cf.CFStringRef, refcon: ?*anyopaque) cf.AXError;
extern "c" fn AXObserverGetRunLoopSource(obs: AXObserverRef) cf.CFRunLoopSourceRef;
extern "c" fn CFRunLoopRemoveSource(rl: cf.CFRunLoopRef, src: cf.CFRunLoopSourceRef, mode: cf.CFStringRef) void;

/// Event classes, bit-compatible with the Linux PAL's ODL_AX_EV_* (linux_pal_types.h).
pub const Ev = struct {
    pub const state: u32 = 1 << 0;
    pub const text: u32 = 1 << 1;
    pub const tree: u32 = 1 << 2;
    pub const window: u32 = 1 << 3;
    pub const bounds: u32 = 1 << 4;
};

const Notif = struct { name: []const u8, flags: u32 };

/// Notifications registered on the application element (delivered for its descendants too).
pub const notifications = [_]Notif{
    .{ .name = "AXWindowCreated", .flags = Ev.window | Ev.tree },
    .{ .name = "AXUIElementDestroyed", .flags = Ev.tree },
    .{ .name = "AXFocusedWindowChanged", .flags = Ev.window },
    .{ .name = "AXMainWindowChanged", .flags = Ev.window },
    .{ .name = "AXFocusedUIElementChanged", .flags = Ev.state },
    .{ .name = "AXValueChanged", .flags = Ev.text },
    .{ .name = "AXTitleChanged", .flags = Ev.text | Ev.window },
    .{ .name = "AXWindowMoved", .flags = Ev.window | Ev.bounds },
    .{ .name = "AXWindowResized", .flags = Ev.window | Ev.bounds },
    .{ .name = "AXWindowMiniaturized", .flags = Ev.window },
    .{ .name = "AXWindowDeminiaturized", .flags = Ev.window },
    .{ .name = "AXSheetCreated", .flags = Ev.window | Ev.tree },
    .{ .name = "AXDrawerCreated", .flags = Ev.window | Ev.tree },
    .{ .name = "AXMenuOpened", .flags = Ev.tree },
    .{ .name = "AXMenuClosed", .flags = Ev.tree },
    .{ .name = "AXSelectedChildrenChanged", .flags = Ev.state },
    .{ .name = "AXSelectedTextChanged", .flags = Ev.text },
    .{ .name = "AXRowCountChanged", .flags = Ev.tree },
    .{ .name = "AXLayoutChanged", .flags = Ev.tree },
    .{ .name = "AXApplicationActivated", .flags = Ev.window },
    .{ .name = "AXApplicationDeactivated", .flags = Ev.window },
};

pub const retry_ns: u64 = 2 * std.time.ns_per_s;
/// Run-loop passes per pump: a burst of notifications is drained in bounded work.
pub const max_pump_passes = 64;

pub const Observer = struct {
    obs: ?AXObserverRef = null,
    app: ?cf.AXUIElementRef = null,
    pid: i32 = 0,
    names: [notifications.len]?cf.CFStringRef = @splat(null),
    failed_pid: i32 = 0,
    failed_at: u64 = 0,
    /// written by the callback during `pump`
    count: u32 = 0,
    flags: u32 = 0,
    /// notifications registered for the current pid (some applications reject some names)
    registered: u32 = 0,

    /// Observes `pid` (0 stops observing). Cheap when already observing it.
    pub fn watch(o: *Observer, pid: i32) void {
        if (pid == o.pid and o.obs != null) return;
        if (pid > 0 and pid == o.failed_pid and sync.now() -% o.failed_at < retry_ns) return;
        o.stop();
        if (pid <= 0) return;
        var obs: ?AXObserverRef = null;
        if (AXObserverCreate(pid, &onNotification, &obs) != cf.kAXErrorSuccess or obs == null) return o.fail(pid);
        const app = cf.AXUIElementCreateApplication(pid);
        _ = cf.AXUIElementSetMessagingTimeout(app, 0.25);
        var n: u32 = 0;
        for (notifications, 0..) |nt, i| {
            if (o.names[i] == null) o.names[i] = cf.str(nt.name);
            const name = o.names[i] orelse continue;
            if (AXObserverAddNotification(obs.?, app, name, o) == cf.kAXErrorSuccess) n += 1;
        }
        if (n == 0) {
            cf.CFRelease(app);
            cf.CFRelease(obs.?);
            return o.fail(pid);
        }
        cf.CFRunLoopAddSource(cf.CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(obs.?), cf.kCFRunLoopDefaultMode);
        o.* = .{ .obs = obs, .app = app, .pid = pid, .names = o.names, .registered = n };
    }

    fn fail(o: *Observer, pid: i32) void {
        o.failed_pid = pid;
        o.failed_at = sync.now();
    }

    pub fn stop(o: *Observer) void {
        if (o.obs) |obs| {
            CFRunLoopRemoveSource(cf.CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(obs), cf.kCFRunLoopDefaultMode);
            cf.CFRelease(obs);
        }
        if (o.app) |a| cf.CFRelease(a);
        o.obs = null;
        o.app = null;
        o.pid = 0;
        o.registered = 0;
    }

    /// Services pending notifications without blocking; returns what arrived since the last pump.
    pub fn pump(o: *Observer) struct { count: u32, flags: u32, pid: i32 } {
        o.count = 0;
        o.flags = 0;
        if (o.obs != null) {
            var i: u32 = 0;
            const handled_source: i32 = 4; // kCFRunLoopRunHandledSource
            while (i < max_pump_passes) : (i += 1) {
                if (cf.CFRunLoopRunInMode(cf.kCFRunLoopDefaultMode, 0, 1) != handled_source) break;
            }
        }
        return .{ .count = o.count, .flags = o.flags, .pid = o.pid };
    }
};

fn onNotification(_: AXObserverRef, _: cf.AXUIElementRef, name: cf.CFStringRef, refcon: ?*anyopaque) callconv(.c) void {
    const o: *Observer = @ptrCast(@alignCast(refcon orelse return));
    o.count +|= 1;
    o.flags |= flagsFor(o, name);
}

fn flagsFor(o: *const Observer, name: cf.CFStringRef) u32 {
    for (o.names, notifications) |n, nt| {
        if (n) |s| if (cf.CFEqual(s, name) != 0) return nt.flags;
    }
    return Ev.tree; // unknown: conservatively re-snapshot
}

test "event classes match the Linux PAL bits and every notification maps to at least one class" {
    try std.testing.expectEqual(@as(u32, 1 << 3), Ev.window);
    try std.testing.expectEqual(@as(u32, 1 << 4), Ev.bounds);
    for (notifications) |n| try std.testing.expect(n.flags != 0 and n.flags < (1 << 5));
    for (notifications, 0..) |a, i| for (notifications[i + 1 ..]) |b| try std.testing.expect(!std.mem.eql(u8, a.name, b.name));
}
