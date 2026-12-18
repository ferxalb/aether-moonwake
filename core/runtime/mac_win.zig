//! macOS window list over CGWindowListCopyWindowInfo (public CoreGraphics, no permission needed for ids, owner
//! pids, owner names, layers and bounds; window titles need Screen Recording and are empty without it).
//!
//! One enumeration serves the window monitor, the accessibility worker (to bind AX windows to CGWindowIDs, so the
//! map, the engine and the monitor agree on window identity), background input (target pid and front-window
//! guard) and takeover attribution (hit-testing the human's pointer). The helpers below the enumeration are pure
//! and unit-tested.
//!
//! Cost: one call copies the server's on-screen list, bounded by `max_wins` application windows kept. Callers
//! rate-limit it (monitor at most every `Monitor.min_interval_ms`, tap cache at most every 100 ms).
const std = @import("std");
const cf = @import("cf.zig");

/// Application windows kept per enumeration (front to back). More windows than this mark the list incomplete,
/// so a truncated list never closes windows in the map.
pub const max_wins = 32;

pub const Win = struct {
    id: u32 = 0,
    pid: i32 = 0,
    layer: i32 = 0,
    /// global top-left points
    x: f64 = 0,
    y: f64 = 0,
    w: f64 = 0,
    h: f64 = 0,
    alpha: f64 = 1,
    title: [128]u8 = undefined,
    title_len: u8 = 0,
    app: [64]u8 = undefined,
    app_len: u8 = 0,

    pub fn titleSlice(w: *const Win) []const u8 {
        return w.title[0..w.title_len];
    }
    pub fn appSlice(w: *const Win) []const u8 {
        return w.app[0..w.app_len];
    }
    pub fn contains(w: *const Win, px: f64, py: f64) bool {
        return px >= w.x and py >= w.y and px < w.x + w.w and py < w.y + w.h;
    }
};

pub const List = struct {
    wins: [max_wins]Win = undefined,
    n: usize = 0,
    /// false when enumeration failed or more than `max_wins` application windows were on screen
    complete: bool = false,

    pub fn slice(l: *const List) []const Win {
        return l.wins[0..l.n];
    }
};

// ------------------------------------------------------------------------------------------------ enumeration

/// Fills `out` with on-screen application windows (layer 0, visible, not tiny), front to back. Never blocks on
/// another application: the list comes from the window server.
pub fn enumerate(out: *List) void {
    out.n = 0;
    out.complete = false;
    const arr = cf.CGWindowListCopyWindowInfo(cf.kCGWindowListOptionOnScreenOnly | cf.kCGWindowListExcludeDesktopElements, 0) orelse return;
    defer cf.CFRelease(arr);
    const cnt = cf.CFArrayGetCount(arr);
    var truncated = false;
    var i: cf.CFIndex = 0;
    while (i < cnt) : (i += 1) {
        const d = cf.CFArrayGetValueAtIndex(arr, i) orelse continue;
        var w: Win = .{};
        if (!parse(d, &w)) continue;
        if (!isAppWindow(&w)) continue;
        if (out.n == max_wins) {
            truncated = true;
            break;
        }
        out.wins[out.n] = w;
        out.n += 1;
    }
    out.complete = !truncated;
}

fn parse(d: cf.CFTypeRef, w: *Win) bool {
    w.id = @intCast(std.math.clamp(num(d, cf.kCGWindowNumber) orelse return false, 0, std.math.maxInt(u32)));
    w.pid = @intCast(std.math.clamp(num(d, cf.kCGWindowOwnerPID) orelse return false, 0, std.math.maxInt(i32)));
    w.layer = @intCast(std.math.clamp(num(d, cf.kCGWindowLayer) orelse 0, std.math.minInt(i32), std.math.maxInt(i32)));
    if (cf.CFDictionaryGetValue(d, cf.kCGWindowAlpha)) |a| {
        var v: f64 = 1;
        if (cf.CFGetTypeID(a) == cf.CFNumberGetTypeID() and cf.CFNumberGetValue(a, cf.kCFNumberDoubleType, &v) != 0) w.alpha = v;
    }
    const b = cf.CFDictionaryGetValue(d, cf.kCGWindowBounds) orelse return false;
    var r: cf.CGRect = undefined;
    if (!cf.CGRectMakeWithDictionaryRepresentation(b, &r)) return false;
    w.x = r.origin.x;
    w.y = r.origin.y;
    w.w = r.size.width;
    w.h = r.size.height;
    w.title_len = @intCast(cf.toUtf8(cf.CFDictionaryGetValue(d, cf.kCGWindowName), &w.title).len);
    w.app_len = @intCast(cf.toUtf8(cf.CFDictionaryGetValue(d, cf.kCGWindowOwnerName), &w.app).len);
    return true;
}

fn num(d: cf.CFTypeRef, key: cf.CFStringRef) ?i64 {
    const v = cf.CFDictionaryGetValue(d, key) orelse return null;
    if (cf.CFGetTypeID(v) != cf.CFNumberGetTypeID()) return null;
    var out: i64 = 0;
    if (cf.CFNumberGetValue(v, cf.kCFNumberSInt64Type, &out) == 0) return null;
    return out;
}

// ------------------------------------------------------------------------------------------------ pure helpers

/// Normal application windows: layer 0, not transparent, and at least 8x8 points (status items and invisible
/// helper windows are excluded).
pub fn isAppWindow(w: *const Win) bool {
    return w.layer == 0 and w.alpha > 0.01 and w.w >= 8 and w.h >= 8 and w.id != 0;
}

/// CGWindowID of the window owned by `pid` whose bounds match an accessibility frame (within `tol` points on
/// every edge). Several windows can share a frame (tabs, stacked documents): a title match breaks the tie, then
/// z-order (the frontmost wins). Null when nothing matches, so the caller keeps a fallback identity.
pub fn matchFrame(wins: []const Win, pid: i32, x: f64, y: f64, w: f64, h: f64, title: []const u8) ?u32 {
    const tol = 2.0;
    var best: ?u32 = null;
    var best_title = false;
    for (wins) |*c| {
        if (c.pid != pid) continue;
        if (@abs(c.x - x) > tol or @abs(c.y - y) > tol or @abs(c.w - w) > tol or @abs(c.h - h) > tol) continue;
        const t = title.len > 0 and std.mem.eql(u8, c.titleSlice(), title);
        if (best == null or (t and !best_title)) {
            best = c.id;
            best_title = t;
        }
    }
    return best;
}

/// The frontmost window containing the point (the window the human's pointer is over).
pub fn hitTest(wins: []const Win, px: f64, py: f64) ?*const Win {
    for (wins) |*c| if (c.contains(px, py)) return c;
    return null;
}

/// The frontmost window of `pid` (its key window in practice: the one keyboard input posted to the process reaches).
pub fn frontmostOf(wins: []const Win, pid: i32) ?*const Win {
    for (wins) |*c| if (c.pid == pid) return c;
    return null;
}

pub fn byId(wins: []const Win, id: u32) ?*const Win {
    for (wins) |*c| if (c.id == id) return c;
    return null;
}

/// First window whose title, else whose application name, contains `needle` (ASCII case-insensitive).
/// A title match anywhere beats an application-name match, so `target Notes` picks a window titled Notes over
/// any window of an application named Notes only if one exists.
pub fn findByText(wins: []const Win, needle: []const u8) ?*const Win {
    if (needle.len == 0) return null;
    for (wins) |*c| if (containsCI(c.titleSlice(), needle)) return c;
    for (wins) |*c| if (containsCI(c.appSlice(), needle)) return c;
    return null;
}

pub fn containsCI(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (hay.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// Order-sensitive digest of identity, owner, geometry (whole points) and title: equal digests mean nothing the
/// map tracks has changed, so the monitor does not wake the decision thread.
pub fn signature(l: *const List) u64 {
    var h = std.hash.Fnv1a_64.init();
    h.update(std.mem.asBytes(&l.n));
    h.update(std.mem.asBytes(&l.complete));
    for (l.slice()) |*c| {
        const g = [_]i64{ c.id, c.pid, roundCoord(c.x), roundCoord(c.y), roundCoord(c.w), roundCoord(c.h) };
        h.update(std.mem.sliceAsBytes(&g));
        h.update(c.titleSlice());
        h.update(&.{0});
    }
    return h.final();
}

fn roundCoord(v: f64) i64 {
    if (!std.math.isFinite(v)) return 0;
    return @intFromFloat(@round(std.math.clamp(v, -1e9, 1e9)));
}

// ------------------------------------------------------------------------------------------------ tests

fn testWin(id: u32, pid: i32, x: f64, y: f64, w: f64, h: f64, title: []const u8, app: []const u8) Win {
    var r: Win = .{ .id = id, .pid = pid, .x = x, .y = y, .w = w, .h = h };
    @memcpy(r.title[0..title.len], title);
    r.title_len = @intCast(title.len);
    @memcpy(r.app[0..app.len], app);
    r.app_len = @intCast(app.len);
    return r;
}

test "app window filter excludes overlays, helpers and transparent windows" {
    var w = testWin(7, 1, 0, 0, 400, 300, "", "Notes");
    try std.testing.expect(isAppWindow(&w));
    w.layer = 25; // status item / menu bar extra
    try std.testing.expect(!isAppWindow(&w));
    w.layer = 0;
    w.alpha = 0;
    try std.testing.expect(!isAppWindow(&w));
    w.alpha = 1;
    w.w = 4;
    try std.testing.expect(!isAppWindow(&w));
}

test "frame matching binds an AX window to its CGWindowID, tolerating rounding and breaking ties by title" {
    const wins = [_]Win{
        testWin(10, 100, 0, 25, 800, 600, "Doc A", "TextEdit"),
        testWin(11, 100, 0, 25, 800, 600, "Doc B", "TextEdit"),
        testWin(12, 200, 0, 25, 800, 600, "Doc B", "Other"),
    };
    try std.testing.expectEqual(@as(?u32, 11), matchFrame(&wins, 100, 0.5, 24.5, 800, 601, "Doc B"));
    try std.testing.expectEqual(@as(?u32, 10), matchFrame(&wins, 100, 0, 25, 800, 600, "")); // frontmost
    try std.testing.expectEqual(@as(?u32, 12), matchFrame(&wins, 200, 0, 25, 800, 600, "Doc B"));
    try std.testing.expectEqual(@as(?u32, null), matchFrame(&wins, 100, 0, 25, 810, 600, "Doc A")); // size differs
    try std.testing.expectEqual(@as(?u32, null), matchFrame(&wins, 300, 0, 25, 800, 600, "Doc A")); // other pid
}

test "hit testing returns the frontmost window under the pointer" {
    const wins = [_]Win{
        testWin(1, 10, 100, 100, 200, 200, "front", "A"),
        testWin(2, 20, 0, 0, 1000, 800, "back", "B"),
    };
    try std.testing.expectEqual(@as(u32, 1), hitTest(&wins, 150, 150).?.id);
    try std.testing.expectEqual(@as(u32, 2), hitTest(&wins, 50, 50).?.id);
    try std.testing.expectEqual(@as(u32, 2), hitTest(&wins, 300, 100).?.id); // right edge is exclusive
    try std.testing.expect(hitTest(&wins, 2000, 2000) == null);
    try std.testing.expectEqual(@as(u32, 2), frontmostOf(&wins, 20).?.id);
    try std.testing.expect(frontmostOf(&wins, 30) == null);
}

test "text targeting prefers titles over application names and ignores case" {
    const wins = [_]Win{
        testWin(1, 10, 0, 0, 100, 100, "Untitled", "Calculator"),
        testWin(2, 20, 0, 0, 100, 100, "calculator notes", "Notes"),
    };
    try std.testing.expectEqual(@as(u32, 2), findByText(&wins, "CALCULATOR").?.id);
    try std.testing.expectEqual(@as(u32, 2), findByText(&wins, "notes").?.id);
    try std.testing.expectEqual(@as(u32, 1), findByText(&wins, "untitled").?.id);
    try std.testing.expect(findByText(&wins, "") == null);
    try std.testing.expect(findByText(&wins, "Safari") == null);
}

test "signature changes with geometry, order and title, not with sub-point jitter" {
    var l: List = .{ .complete = true };
    l.wins[0] = testWin(1, 10, 0, 0, 100, 100, "a", "A");
    l.wins[1] = testWin(2, 20, 50, 50, 100, 100, "b", "B");
    l.n = 2;
    const s0 = signature(&l);
    l.wins[0].x = 0.2;
    try std.testing.expectEqual(s0, signature(&l));
    l.wins[0].x = 5;
    try std.testing.expect(signature(&l) != s0);
    l.wins[0].x = 0;
    std.mem.swap(Win, &l.wins[0], &l.wins[1]);
    try std.testing.expect(signature(&l) != s0);
    std.mem.swap(Win, &l.wins[0], &l.wins[1]);
    l.wins[1].title[0] = 'c';
    try std.testing.expect(signature(&l) != s0);
    l.wins[1].title[0] = 'b';
    l.complete = false;
    try std.testing.expect(signature(&l) != s0);
}
