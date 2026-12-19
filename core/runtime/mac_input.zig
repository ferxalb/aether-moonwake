//! macOS synthetic input: tagged HID-level events for foreground input, and process-targeted key events for
//! background input. Every event carries `moonwake_tag` so the takeover tap can tell it from the human's.
const std = @import("std");
const cf = @import("cf.zig");
const sync = @import("sync.zig");
const mac_win = @import("mac_win.zig");
const moonwake_tag = @import("mac_types.zig").moonwake_tag;

pub const Input = struct {
    src: ?cf.CGEventSourceRef,

    pub fn init() Input {
        return .{ .src = cf.CGEventSourceCreate(cf.kCGEventSourceStateHIDSystemState) };
    }

    pub fn deinit(in: *Input) void {
        if (in.src) |s| cf.CFRelease(s);
        in.src = null;
    }

    fn post(e: cf.CGEventRef, tag: i64) void {
        cf.CGEventSetIntegerValueField(e, cf.kCGEventSourceUserData, tag);
        cf.CGEventPost(cf.kCGHIDEventTap, e);
        cf.CFRelease(e);
    }

    fn modsToFlags(mods: u32) cf.CGEventFlags {
        var f: cf.CGEventFlags = 0;
        if (mods & 1 != 0) f |= cf.Flag.command;
        if (mods & 2 != 0) f |= cf.Flag.shift;
        if (mods & 4 != 0) f |= cf.Flag.alternate;
        if (mods & 8 != 0) f |= cf.Flag.control;
        return f;
    }

    pub fn move(in: *const Input, p: cf.CGPoint, tag: i64) void {
        const e = cf.CGEventCreateMouseEvent(in.src, cf.EventType.mouse_moved, p, 0) orelse return;
        post(e, tag);
    }

    /// button: 0 left, 1 right, 2 middle. count: 1 or 2.
    pub fn click(in: *const Input, p: cf.CGPoint, button: u32, count: u32, mods: u32, tag: i64) void {
        const down: cf.CGEventType = switch (button) {
            1 => cf.EventType.right_down,
            0 => cf.EventType.left_down,
            else => cf.EventType.other_down,
        };
        const up: cf.CGEventType = switch (button) {
            1 => cf.EventType.right_up,
            0 => cf.EventType.left_up,
            else => cf.EventType.other_up,
        };
        const btn: u32 = if (button > 2) 2 else button;
        in.move(p, tag);
        var i: u32 = 1;
        while (i <= count) : (i += 1) {
            inline for (.{ down, up }) |ty| {
                const e = cf.CGEventCreateMouseEvent(in.src, ty, p, btn) orelse return;
                cf.CGEventSetIntegerValueField(e, cf.kCGMouseEventClickState, i);
                if (mods != 0) cf.CGEventSetFlags(e, modsToFlags(mods));
                post(e, tag);
            }
        }
    }

    /// Drag in `steps` slices; `alive` is checked between slices (generation check), returns false if aborted.
    pub fn drag(in: *const Input, from: cf.CGPoint, to: cf.CGPoint, tag: i64, alive: anytype) bool {
        in.move(from, tag);
        const d = cf.CGEventCreateMouseEvent(in.src, cf.EventType.left_down, from, 0) orelse return false;
        post(d, tag);
        const steps: u32 = 12;
        var aborted = false;
        var i: u32 = 1;
        while (i <= steps) : (i += 1) {
            if (!alive.ok()) {
                aborted = true;
                break;
            }
            const t = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(steps));
            const p: cf.CGPoint = .{ .x = from.x + (to.x - from.x) * t, .y = from.y + (to.y - from.y) * t };
            const e = cf.CGEventCreateMouseEvent(in.src, cf.EventType.left_dragged, p, 0) orelse break;
            post(e, tag);
            sync.sleepNs(4 * std.time.ns_per_ms);
        }
        // Always release the button, even when aborted (a held button would be worse than a partial drag).
        const u = cf.CGEventCreateMouseEvent(in.src, cf.EventType.left_up, if (aborted) from else to, 0) orelse return false;
        post(u, tag);
        return !aborted;
    }

    /// Pixel scroll at `p` (dx, dy in points; positive dy scrolls content down, as the OpenAI tool reports).
    pub fn scroll(in: *const Input, p: cf.CGPoint, dx: i32, dy: i32, tag: i64) void {
        in.move(p, tag);
        // CG wheel: positive = up/left; the model's scroll_y > 0 means scroll down.
        const e = cf.CGEventCreateScrollWheelEvent2(in.src, cf.kCGScrollEventUnitPixel, 2, -dy, -dx, 0) orelse return;
        cf.CGEventSetLocation(e, p);
        post(e, tag);
    }

    pub fn key(in: *const Input, code: u16, mods: u32, tag: i64) void {
        const flags = modsToFlags(mods);
        inline for (.{ true, false }) |down| {
            const e = cf.CGEventCreateKeyboardEvent(in.src, code, down) orelse return;
            if (flags != 0) cf.CGEventSetFlags(e, flags);
            post(e, tag);
        }
    }

    /// Types UTF-8 text as unicode keyboard events (layout independent). Newline and tab become Return and Tab.
    pub fn typeText(in: *const Input, text: []const u8, tag: i64, alive: anytype) bool {
        var utf16: [16]u16 = undefined;
        var n: usize = 0;
        var it = (std.unicode.Utf8View.init(text) catch return false).iterator();
        while (it.nextCodepoint()) |cp| {
            if (!alive.ok()) return false;
            if (cp == '\n' or cp == '\r' or cp == '\t') {
                if (n > 0) in.flushUnicode(utf16[0..n], tag);
                n = 0;
                in.key(if (cp == '\t') 0x30 else 0x24, 0, tag);
                continue;
            }
            if (n + 2 > utf16.len) {
                in.flushUnicode(utf16[0..n], tag);
                n = 0;
            }
            if (cp >= 0x10000) {
                const v = cp - 0x10000;
                utf16[n] = @intCast(0xD800 + (v >> 10));
                utf16[n + 1] = @intCast(0xDC00 + (v & 0x3FF));
                n += 2;
            } else {
                utf16[n] = @intCast(cp);
                n += 1;
            }
            // One character per event pair keeps apps that ignore multi-character events correct.
            in.flushUnicode(utf16[0..n], tag);
            n = 0;
        }
        if (n > 0) {
            if (!alive.ok()) return false;
            in.flushUnicode(utf16[0..n], tag);
        }
        return true;
    }

    fn flushUnicode(in: *const Input, s: []const u16, tag: i64) void {
        inline for (.{ true, false }) |down| {
            const e = cf.CGEventCreateKeyboardEvent(in.src, 0, down) orelse return;
            cf.CGEventKeyboardSetUnicodeString(e, s.len, s.ptr);
            post(e, tag);
        }
    }

    /// Background pointer input: macOS has no public way to click a background window without moving the pointer
    /// or activating the application. Refuse instead of silently escalating to foreground global input; the
    /// accessibility lane (AXPress, AXValue) covers background clicks on labelled controls.
    pub fn bgClick(_: *const Input, _: u64, _: cf.CGPoint, _: u32, _: u32) bool {
        return false;
    }
    pub fn bgScroll(_: *const Input, _: u64, _: cf.CGPoint, _: i32, _: i32) bool {
        return false;
    }

    /// Background key: posted to the owning process (CGEventPostToPid), so the pointer, the frontmost application
    /// and the clipboard stay untouched. The process routes it to its key window, so it is refused unless the
    /// target is that process's frontmost window. Whether the application accepts input while inactive varies;
    /// the engine reports the step as unverified when no effect is observed.
    pub fn bgKey(in: *const Input, window_id: u64, code: u16, mods: u32) bool {
        const pid = backgroundPid(window_id) orelse return false;
        const flags = modsToFlags(mods);
        inline for (.{ true, false }) |down| {
            const e = cf.CGEventCreateKeyboardEvent(in.src, code, down) orelse return false;
            if (flags != 0) cf.CGEventSetFlags(e, flags);
            postTo(pid, e);
        }
        return true;
    }

    /// Background typing of UTF-8 text (unicode keyboard events, layout independent) to the target's process.
    /// Invalid UTF-8 is refused before anything is posted.
    pub fn bgTypeText(in: *const Input, window_id: u64, text: []const u8, alive: anytype) bool {
        if (!std.unicode.utf8ValidateSlice(text)) return false;
        const pid = backgroundPid(window_id) orelse return false;
        var utf16: [16]u16 = undefined;
        var n: usize = 0;
        var it = (std.unicode.Utf8View.init(text) catch return false).iterator();
        while (it.nextCodepoint()) |cp| {
            if (!alive.ok()) return false;
            if (cp == '\n' or cp == '\r' or cp == '\t') {
                if (n > 0) in.unicodeTo(pid, utf16[0..n]);
                n = 0;
                inline for (.{ true, false }) |down| {
                    const e = cf.CGEventCreateKeyboardEvent(in.src, if (cp == '\t') 0x30 else 0x24, down) orelse return false;
                    postTo(pid, e);
                }
                continue;
            }
            if (n + 2 > utf16.len) {
                in.unicodeTo(pid, utf16[0..n]);
                n = 0;
            }
            if (cp >= 0x10000) {
                const v = cp - 0x10000;
                utf16[n] = @intCast(0xD800 + (v >> 10));
                utf16[n + 1] = @intCast(0xDC00 + (v & 0x3FF));
                n += 2;
            } else {
                utf16[n] = @intCast(cp);
                n += 1;
            }
        }
        if (n > 0) {
            if (!alive.ok()) return false; // cancelled: the buffered tail is discarded, so the text was not typed
            in.unicodeTo(pid, utf16[0..n]);
        }
        return true;
    }

    fn unicodeTo(in: *const Input, pid: i32, s: []const u16) void {
        inline for (.{ true, false }) |down| {
            const e = cf.CGEventCreateKeyboardEvent(in.src, 0, down) orelse return;
            cf.CGEventKeyboardSetUnicodeString(e, s.len, s.ptr);
            postTo(pid, e);
        }
    }

    fn postTo(pid: i32, e: cf.CGEventRef) void {
        cf.CGEventSetIntegerValueField(e, cf.kCGEventSourceUserData, moonwake_tag);
        cf.CGEventPostToPid(pid, e);
        cf.CFRelease(e);
    }

    /// Owner pid of a window that may receive background keyboard input: a real CGWindowID (not a fallback id)
    /// that is currently the frontmost window of its process.
    /// What background input `window_id` can take now (core action_ladder.Caps): keys and text only, and only while
    /// the window is its process's frontmost window. No background pointer input on macOS.
    pub fn backgroundCaps(_: *const Input, window_id: u64) @import("moonwake").action_ladder.Caps {
        const ok = backgroundPid(window_id) != null;
        return .{ .bg_key = ok, .bg_type = ok };
    }

    fn backgroundPid(window_id: u64) ?i32 {
        if (window_id == 0 or window_id > std.math.maxInt(u32)) return null;
        var l: mac_win.List = .{};
        mac_win.enumerate(&l);
        return backgroundTarget(l.slice(), @intCast(window_id));
    }
};

/// Pure part of the background-input guard (see Input.backgroundPid).
pub fn backgroundTarget(wins: []const mac_win.Win, id: u32) ?i32 {
    const w = mac_win.byId(wins, id) orelse return null;
    const front = mac_win.frontmostOf(wins, w.pid) orelse return null;
    if (front.id != w.id) return null;
    return w.pid;
}

test "background keyboard input only targets a process's frontmost window" {
    var l: mac_win.List = .{ .complete = true };
    l.wins[0] = .{ .id = 5, .pid = 50, .w = 100, .h = 100 };
    l.wins[1] = .{ .id = 6, .pid = 60, .w = 100, .h = 100 };
    l.wins[2] = .{ .id = 7, .pid = 50, .w = 100, .h = 100 };
    l.n = 3;
    try std.testing.expectEqual(@as(?i32, 50), backgroundTarget(l.slice(), 5));
    try std.testing.expectEqual(@as(?i32, 60), backgroundTarget(l.slice(), 6)); // behind another app: still its key window
    try std.testing.expectEqual(@as(?i32, null), backgroundTarget(l.slice(), 7)); // not the front window of pid 50
    try std.testing.expectEqual(@as(?i32, null), backgroundTarget(l.slice(), 8));
}
