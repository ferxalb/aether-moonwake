//! macOS window monitor and capability report, over the window-server list (mac_win.zig).
const std = @import("std");
const sync = @import("sync.zig");
const mac_win = @import("mac_win.zig");
const types = @import("mac_types.zig");
const Ax = @import("mac_ax.zig").Ax;
const screenRecordingGranted = @import("mac_system.zig").screenRecordingGranted;

const OdlRect = types.OdlRect;
const OdlWinInfo = types.OdlWinInfo;

/// Window monitor over the window-server list (no permission needed; titles need Screen Recording). macOS has no
/// public window lifecycle event stream without an accessibility observer per application, so this polls at most
/// every `min_interval_ms`, and wakes the decision thread only when the list's signature changes (identity,
/// owner, whole-point geometry, order or title). No damage rectangles: pixel change detection stays in capture.
///
/// Focus is not taken from the window list: z-order cannot tell which application owns the keyboard (an active
/// application may have no windows), and a wrong guess could authorize input into the wrong application. Focus
/// comes from accessibility instead (`ownsFocus` is false; `listWindows` reports no active window).
pub const Monitor = struct {
    pub const min_interval_ms: u32 = 250;
    on: bool = false,
    woken: std.atomic.Value(bool) = .init(false),
    list: mac_win.List = .{},
    sig: u64 = 0,
    listed_ns: u64 = 0,

    pub fn open() Monitor {
        return .{ .on = true };
    }
    pub fn active(m: *const Monitor) bool {
        return m.on;
    }
    pub fn ownsFocus(_: *const Monitor) bool {
        return false;
    }
    pub fn wake(m: *Monitor) void {
        m.woken.store(true, .release);
    }
    pub fn close(m: *Monitor) void {
        m.on = false;
    }

    fn refresh(m: *Monitor) bool {
        mac_win.enumerate(&m.list);
        m.listed_ns = sync.now();
        const s = mac_win.signature(&m.list);
        defer m.sig = s;
        return s != m.sig;
    }

    /// Sleeps until the next listing is due (in 10 ms slices, so `wake` ends it promptly), then lists windows.
    pub fn poll(m: *Monitor, timeout_ms: i32, _: []OdlRect) struct { n_rects: usize, win_changed: bool } {
        const interval: u64 = @as(u64, @max(min_interval_ms, @as(u32, @intCast(@max(timeout_ms, 0))))) * std.time.ns_per_ms;
        const due = m.listed_ns + interval;
        while (!m.woken.load(.acquire)) {
            const now = sync.now();
            if (now >= due) break;
            sync.sleepNs(@min(due - now, 10 * std.time.ns_per_ms));
        }
        if (m.woken.swap(false, .acq_rel)) return .{ .n_rects = 0, .win_changed = false };
        return .{ .n_rects = 0, .win_changed = m.refresh() };
    }

    /// Application windows, bottom to top. Reuses the list from a poll in the last 50 ms.
    pub fn listWindows(m: *Monitor, out: []OdlWinInfo, active_id: *u64, complete: *bool) usize {
        if (m.listed_ns == 0 or sync.now() -% m.listed_ns > 50 * std.time.ns_per_ms) _ = m.refresh();
        const n = toWinInfo(m.list.slice(), out);
        active_id.* = 0;
        complete.* = m.list.complete and n == m.list.n;
        return n;
    }
};

/// Converts window-server windows (points, front to back) to the runtime's window records, which are bottom to
/// top like X11 stacking lists (`z` 1 is the bottom). With more windows than `out` holds, the frontmost are kept.
pub fn toWinInfo(wins: []const mac_win.Win, out: []OdlWinInfo) usize {
    const n = @min(wins.len, out.len);
    for (0..n) |i| {
        const w = &wins[n - 1 - i];
        var o: OdlWinInfo = .{ .window_id = w.id, .pid = w.pid, .z = @intCast(i + 1) };
        o.x = clampPt(w.x);
        o.y = clampPt(w.y);
        o.w = clampPt(w.w);
        o.h = clampPt(w.h);
        o.title_len = w.title_len;
        @memcpy(o.title[0..w.title_len], w.title[0..w.title_len]);
        o.app_len = w.app_len;
        @memcpy(o.app[0..w.app_len], w.app[0..w.app_len]);
        out[i] = o;
    }
    return n;
}

fn clampPt(v: f64) i32 {
    if (!std.math.isFinite(v)) return 0;
    return @intFromFloat(std.math.clamp(@round(v), -1e9, 1e9));
}

test "window records are bottom to top, keep geometry and text, and keep the frontmost when truncated" {
    var wins: [3]mac_win.Win = .{ .{ .id = 1, .pid = 10, .x = 0.4, .y = 25, .w = 800, .h = 600 }, .{ .id = 2, .pid = 20, .x = -1440, .y = 0, .w = 300, .h = 200 }, .{ .id = 3, .pid = 30, .w = 10, .h = 10 } };
    @memcpy(wins[0].app[0..5], "Notes");
    wins[0].app_len = 5;
    var out: [2]OdlWinInfo = undefined;
    try std.testing.expectEqual(@as(usize, 2), toWinInfo(&wins, &out));
    try std.testing.expectEqual(@as(u64, 2), out[0].window_id); // bottom of the two frontmost
    try std.testing.expectEqual(@as(i32, -1440), out[0].x); // display left of the main one
    try std.testing.expectEqual(@as(u16, 1), out[0].z);
    try std.testing.expectEqual(@as(u64, 1), out[1].window_id); // frontmost on top
    try std.testing.expectEqual(@as(i32, 0), out[1].x);
    try std.testing.expectEqual(@as(u16, 2), out[1].z);
    try std.testing.expectEqualStrings("Notes", out[1].app[0..out[1].app_len]);
}

pub fn formatCapabilitiesJson(buf: []u8) []const u8 {
    var l: mac_win.List = .{};
    mac_win.enumerate(&l);
    const sr = screenRecordingGranted();
    return std.fmt.bufPrint(buf,
        \\{{"os":"macos","session":"quartz","accessibility":{},"screen_recording":{},"window_list":{},"windows":{d},"window_titles":{},"background_input":"keys","window_capture":"coregraphics","compression":"jpeg"}}
    , .{ Ax.trusted(), sr, l.complete or l.n > 0, l.n, sr }) catch "{}";
}

/// One window-server listing (benchmarks and diagnostics): the number of application windows on screen.
pub fn windowCount() usize {
    var l: mac_win.List = .{};
    mac_win.enumerate(&l);
    return l.n;
}
