//! macOS platform adapter in Zig over plain C APIs: display capture, synthetic input, accessibility, takeover tap,
//! confirmation alert, Keychain, permissions and app launching. One implementation serves the CLI, the service,
//! MCP and the app (which links the same runtime), so there is no second PAL to keep in sync.
//!
//! Threading: every function here may block for at most the documented bound and is called only from the runtime's
//! worker threads, never from the decision loop.
const std = @import("std");
const dive = @import("dive");
const cf = @import("cf.zig");
const sync = @import("sync.zig");

/// Tag carried in eventSourceUserData by every synthetic event (XOR the generation), so the takeover tap can tell
/// our input from the human's.
pub const opendive_tag: i64 = 0x0D17E_0000_0000;

// ------------------------------------------------------------------------------------------------ display

pub const Display = struct {
    id: cf.CGDirectDisplayID,
    /// global top-left points
    bounds: cf.CGRect,
    px_w: u32,
    px_h: u32,
    /// screenshot / model coordinate space
    model_w: u32,
    model_h: u32,

    pub fn main(max_w: u32) Display {
        const id = cf.CGMainDisplayID();
        const b = cf.CGDisplayBounds(id);
        const pw: u32 = @intCast(cf.CGDisplayPixelsWide(id));
        const ph: u32 = @intCast(cf.CGDisplayPixelsHigh(id));
        // Model space: the display aspect at most max_w wide, never upscaled beyond points.
        const pts_w: u32 = @intFromFloat(b.size.width);
        const pts_h: u32 = @intFromFloat(b.size.height);
        const mw = @min(max_w, pts_w);
        const mh: u32 = @intFromFloat(@round(@as(f64, @floatFromInt(mw)) * @as(f64, @floatFromInt(pts_h)) / @as(f64, @floatFromInt(pts_w))));
        return .{ .id = id, .bounds = b, .px_w = pw, .px_h = ph, .model_w = mw & ~@as(u32, 1), .model_h = mh & ~@as(u32, 1) };
    }

    pub fn toPoint(d: *const Display, x: i32, y: i32) cf.CGPoint {
        const sx = d.bounds.size.width / @as(f64, @floatFromInt(d.model_w));
        const sy = d.bounds.size.height / @as(f64, @floatFromInt(d.model_h));
        return .{ .x = d.bounds.origin.x + (@as(f64, @floatFromInt(x)) + 0.5) * sx, .y = d.bounds.origin.y + (@as(f64, @floatFromInt(y)) + 0.5) * sy };
    }

    /// Points → model pixels (for AX frames).
    pub fn toModel(d: *const Display, x: f64, y: f64) [2]i32 {
        const sx = @as(f64, @floatFromInt(d.model_w)) / d.bounds.size.width;
        const sy = @as(f64, @floatFromInt(d.model_h)) / d.bounds.size.height;
        return .{ @intFromFloat(@round((x - d.bounds.origin.x) * sx)), @intFromFloat(@round((y - d.bounds.origin.y) * sy)) };
    }

    pub fn toModelLen(d: *const Display, w: f64, h: f64) [2]i32 {
        const sx = @as(f64, @floatFromInt(d.model_w)) / d.bounds.size.width;
        const sy = @as(f64, @floatFromInt(d.model_h)) / d.bounds.size.height;
        return .{ @intFromFloat(@round(w * sx)), @intFromFloat(@round(h * sy)) };
    }
};

// ------------------------------------------------------------------------------------------------ capture

/// Captures the display scaled to model space into reusable BGRA buffers (double-buffered for differencing), and
/// encodes JPEG/PNG with ImageIO. Allocation happens once at init.
pub const Capturer = struct {
    display: Display,
    cs: cf.CGColorSpaceRef,
    bufs: [2][]align(64) u8,
    ctxs: [2]cf.CGContextRef,
    cur: u1 = 0,
    have_prev: bool = false,
    stride: u32,
    frames: u64 = 0,
    last_capture_ns: u64 = 0,

    pub fn init(gpa: std.mem.Allocator, display: Display) !Capturer {
        const cs = cf.CGColorSpaceCreateDeviceRGB() orelse return error.ColorSpace;
        const stride = display.model_w * 4;
        var c: Capturer = .{ .display = display, .cs = cs, .bufs = undefined, .ctxs = undefined, .stride = stride };
        for (0..2) |i| {
            c.bufs[i] = try gpa.alignedAlloc(u8, .@"64", @as(usize, stride) * display.model_h);
            @memset(c.bufs[i], 0);
            c.ctxs[i] = cf.CGBitmapContextCreate(c.bufs[i].ptr, display.model_w, display.model_h, 8, stride, cs, cf.kCGImageAlphaNoneSkipFirst | cf.kCGBitmapByteOrder32Little) orelse return error.BitmapContext;
            cf.CGContextSetInterpolationQuality(c.ctxs[i], cf.kCGInterpolationMedium);
        }
        return c;
    }

    pub fn current(c: *const Capturer) []const u8 {
        return c.bufs[c.cur];
    }
    pub fn previous(c: *const Capturer) []const u8 {
        return c.bufs[c.cur ^ 1];
    }

    /// Captures a new frame into the next buffer. Without Screen Recording permission macOS returns only the
    /// desktop and menu bar (no other windows); callers check `screenRecordingGranted` first.
    pub fn capture(c: *Capturer) !void {
        const img = cf.CGDisplayCreateImage(c.display.id) orelse return error.CaptureFailed;
        defer cf.CGImageRelease(img);
        const next = c.cur ^ 1;
        const r: cf.CGRect = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = @floatFromInt(c.display.model_w), .height = @floatFromInt(c.display.model_h) } };
        cf.CGContextDrawImage(c.ctxs[next], r, img);
        c.have_prev = c.frames > 0;
        c.cur = next;
        c.frames += 1;
        c.last_capture_ns = sync.now();
    }

    /// Test mode: draws a synthetic frame instead of capturing (a marker whose position encodes `version`), so the
    /// full loop, differencing and settle detection run without Screen Recording permission or a real desktop.
    pub fn synthetic(c: *Capturer, version: u32) void {
        const next = c.cur ^ 1;
        const buf = c.bufs[next];
        const w = c.display.model_w;
        const h = c.display.model_h;
        @memset(buf, 0xE0);
        const bx = (version * 97) % (w - 120);
        const by = (version * 53) % (h - 60);
        var y: u32 = by;
        while (y < by + 60) : (y += 1) {
            const row = buf[y * c.stride ..][0..c.stride];
            @memset(row[bx * 4 .. (bx + 120) * 4], 0x30);
        }
        c.have_prev = c.frames > 0;
        c.cur = next;
        c.frames += 1;
        c.last_capture_ns = sync.now();
    }

    pub fn updateOverlay(_: *Capturer, _: *const dive.abi.CursorState) void {
        // Headless macOS runtime exposes logical cursor state through odr_cursor_state;
        // graphical frontends render the overlay window and exclude it via ScreenCaptureKit.
    }

    pub const Format = enum { jpeg, png };
    pub const default_mime = "image/jpeg";

    /// Encodes the current frame; returns the bytes copied into `out` (null if `out` is too small).
    pub fn encode(c: *Capturer, fmt: Format, quality: f32, out: []u8) ?[]u8 {
        const img = cf.CGBitmapContextCreateImage(c.ctxs[c.cur]) orelse return null;
        defer cf.CGImageRelease(img);
        const data = cf.CFDataCreateMutable(null, 0) orelse return null;
        defer cf.CFRelease(data);
        const uti = cf.str(if (fmt == .jpeg) "public.jpeg" else "public.png") orelse return null;
        defer cf.CFRelease(uti);
        const dest = cf.CGImageDestinationCreateWithData(data, uti, 1, null) orelse return null;
        defer cf.CFRelease(dest);
        var props: ?cf.CFDictionaryRef = null;
        if (fmt == .jpeg) {
            var q: f64 = quality;
            const num = cf.CFNumberCreate(null, 13, &q) orelse return null; // kCFNumberDoubleType
            defer cf.CFRelease(num);
            props = cf.dict(&.{cf.kCGImageDestinationLossyCompressionQuality}, &.{num});
        }
        defer if (props) |p| cf.CFRelease(p);
        cf.CGImageDestinationAddImage(dest, img, props);
        if (!cf.CGImageDestinationFinalize(dest)) return null;
        const n: usize = @intCast(cf.CFDataGetLength(data));
        if (n > out.len) return null;
        @memcpy(out[0..n], cf.CFDataGetBytePtr(data)[0..n]);
        return out[0..n];
    }
};

// ------------------------------------------------------------------------------------------------ input

pub const Input = struct {
    src: ?cf.CGEventSourceRef,

    pub fn init() Input {
        return .{ .src = cf.CGEventSourceCreate(cf.kCGEventSourceStateHIDSystemState) };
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
    pub fn typeText(in: *const Input, text: []const u8, tag: i64) void {
        var utf16: [16]u16 = undefined;
        var n: usize = 0;
        var it = (std.unicode.Utf8View.init(text) catch return).iterator();
        while (it.nextCodepoint()) |cp| {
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
        if (n > 0) in.flushUnicode(utf16[0..n], tag);
    }

    fn flushUnicode(in: *const Input, s: []const u16, tag: i64) void {
        inline for (.{ true, false }) |down| {
            const e = cf.CGEventCreateKeyboardEvent(in.src, 0, down) orelse return;
            cf.CGEventKeyboardSetUnicodeString(e, s.len, s.ptr);
            post(e, tag);
        }
    }

    /// Raw background pointer/key injection without moving the physical cursor is not supported via HID tap
    /// on macOS; refuse cleanly rather than silently escalating to foreground global input.
    pub fn bgClick(_: *const Input, _: u64, _: cf.CGPoint, _: u32, _: u32) bool {
        return false;
    }
    pub fn bgScroll(_: *const Input, _: u64, _: cf.CGPoint, _: i32, _: i32) bool {
        return false;
    }
    pub fn bgKey(_: *const Input, _: u64, _: u16, _: u32) bool {
        return false;
    }
    pub fn bgTypeText(_: *const Input, _: u64, _: []const u8) bool {
        return false;
    }
};

// ------------------------------------------------------------------------------------------------ accessibility

pub const Role = struct {
    pub const window: u32 = 1;
    pub const button: u32 = 2;
    pub const text_field: u32 = 3;
    pub const text_area: u32 = 4;
    pub const static_text: u32 = 5;
    pub const checkbox: u32 = 6;
    pub const radio: u32 = 7;
    pub const popup: u32 = 8;
    pub const menu_item: u32 = 9;
    pub const link: u32 = 10;
    pub const scroll_area: u32 = 11;
    pub const group: u32 = 12;
    pub const tab: u32 = 13;
    pub const secure_field: u32 = 14;
    pub const other: u32 = 0;
};

pub const Node = struct {
    id: u64,
    parent: u64,
    role: u32,
    flags: u32,
    /// points
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    label: [64]u8,
    label_len: u8,
    value: [96]u8,
    value_len: u8,
    ref: cf.AXUIElementRef,
    actionable: bool,
};


pub const AxFlag = struct {
    pub const authoritative: u32 = 1 << 0;
    pub const secure: u32 = 1 << 1;
    pub const focused: u32 = 1 << 2;
    pub const enabled: u32 = 1 << 3;
};

/// Bounded snapshot of the focused window's accessibility tree. AX IPC blocks on the target app, so every element
/// gets a messaging timeout; a hung app costs at most `timeout` per call and the snapshot is cut at `deadline`.
pub const Ax = struct {
    nodes: []Node,
    n: usize = 0,
    pid: i32 = 0,
    window_id: u64 = 0,
    app_name: [64]u8 = undefined,
    app_name_len: u8 = 0,
    window_title: [128]u8 = undefined,
    window_title_len: u8 = 0,
    timed_out: bool = false,
    target_pid: i32 = 0,
    target_title: [128]u8 = @splat(0),

    pub fn init(gpa: std.mem.Allocator, cap: usize) !Ax {
        return .{ .nodes = try gpa.alloc(Node, cap) };
    }

    pub fn setTarget(a: *Ax, pid: i32, title: []const u8) void {
        a.target_pid = pid;
        @memset(&a.target_title, 0);
        const n = @min(title.len, a.target_title.len - 1);
        @memcpy(a.target_title[0..n], title[0..n]);
    }

    pub fn trusted() bool {
        return cf.AXIsProcessTrusted() != 0;
    }

    /// Shows the system Accessibility prompt once (no effect if already granted).
    pub fn requestTrust() bool {
        const opts = cf.dict(&.{cf.kAXTrustedCheckOptionPrompt}, &.{cf.kCFBooleanTrue}) orelse return false;
        defer cf.CFRelease(opts);
        return cf.AXIsProcessTrustedWithOptions(opts) != 0;
    }

    fn release(a: *Ax) void {
        for (a.nodes[0..a.n]) |*nd| cf.CFRelease(nd.ref);
        a.n = 0;
    }

    fn copyAttr(e: cf.AXUIElementRef, comptime name: []const u8) ?cf.CFTypeRef {
        var v: ?cf.CFTypeRef = null;
        if (cf.AXUIElementCopyAttributeValue(e, cf.Const.get(name), &v) != cf.kAXErrorSuccess) return null;
        return v;
    }

    fn strAttr(e: cf.AXUIElementRef, comptime name: []const u8, out: []u8) []const u8 {
        const v = copyAttr(e, name) orelse return out[0..0];
        defer cf.CFRelease(v);
        return cf.toUtf8(v, out);
    }

    fn boolAttr(e: cf.AXUIElementRef, comptime name: []const u8) ?bool {
        const v = copyAttr(e, name) orelse return null;
        defer cf.CFRelease(v);
        if (cf.CFGetTypeID(v) != cf.CFBooleanGetTypeID()) return null;
        return cf.CFBooleanGetValue(v) != 0;
    }

    pub fn focusedApp() ?cf.AXUIElementRef {
        const sys = cf.AXUIElementCreateSystemWide();
        defer cf.CFRelease(sys);
        _ = cf.AXUIElementSetMessagingTimeout(sys, 0.25);
        const v = copyAttr(sys, "AXFocusedApplication") orelse return null;
        return v;
    }

    fn roleCode(role: []const u8, subrole: []const u8) u32 {
        const eq = std.mem.eql;
        if (eq(u8, subrole, "AXSecureTextField")) return Role.secure_field;
        if (eq(u8, role, "AXWindow")) return Role.window;
        if (eq(u8, role, "AXButton") or eq(u8, role, "AXMenuButton") or eq(u8, role, "AXDisclosureTriangle")) return Role.button;
        if (eq(u8, role, "AXTextField") or eq(u8, role, "AXComboBox") or eq(u8, role, "AXSearchField")) return Role.text_field;
        if (eq(u8, role, "AXTextArea")) return Role.text_area;
        if (eq(u8, role, "AXStaticText")) return Role.static_text;
        if (eq(u8, role, "AXCheckBox")) return Role.checkbox;
        if (eq(u8, role, "AXRadioButton")) return Role.radio;
        if (eq(u8, role, "AXPopUpButton")) return Role.popup;
        if (eq(u8, role, "AXMenuItem") or eq(u8, role, "AXMenuBarItem")) return Role.menu_item;
        if (eq(u8, role, "AXLink")) return Role.link;
        if (eq(u8, role, "AXScrollArea")) return Role.scroll_area;
        if (eq(u8, role, "AXGroup") or eq(u8, role, "AXSplitGroup") or eq(u8, role, "AXToolbar")) return Role.group;
        if (eq(u8, role, "AXTab")) return Role.tab;
        return Role.other;
    }

    /// Snapshots the focused window (breadth first, at most nodes.len elements, bounded by `budget_ns`).
    pub fn snapshot(a: *Ax, budget_ns: u64) !void {
        a.release();
        a.timed_out = false;
        a.window_id = 0;
        a.window_title_len = 0;
        a.app_name_len = 0;
        const app = if (a.target_pid > 0) cf.AXUIElementCreateApplication(a.target_pid) else (focusedApp() orelse return error.NoFocusedApp);
        defer cf.CFRelease(app);
        _ = cf.AXUIElementSetMessagingTimeout(app, 0.25);
        var pid: i32 = a.target_pid;
        if (pid <= 0) _ = cf.AXUIElementGetPid(app, &pid);
        a.pid = pid;
        a.app_name_len = @intCast(strAttr(app, "AXTitle", &a.app_name).len);
        const win = copyAttr(app, "AXFocusedWindow") orelse copyAttr(app, "AXMainWindow") orelse return; // menu-bar apps
        a.window_id = @as(u64, cf.CFHash(win)) ^ (@as(u64, @intCast(@as(u32, @bitCast(pid)))) << 32);
        a.window_title_len = @intCast(strAttr(win, "AXTitle", &a.window_title).len);
        const deadline = sync.now() + budget_ns;
        // BFS using the node array itself as the queue.
        a.addNode(win, 0);
        var head: usize = 0;
        while (head < a.n) : (head += 1) {
            if (sync.now() > deadline) {
                a.timed_out = true;
                break;
            }
            const parent = &a.nodes[head];
            const kids = copyAttr(parent.ref, "AXChildren") orelse continue;
            defer cf.CFRelease(kids);
            if (cf.CFGetTypeID(kids) != cf.CFArrayGetTypeID()) continue;
            const cnt = cf.CFArrayGetCount(kids);
            var i: cf.CFIndex = 0;
            while (i < cnt and a.n < a.nodes.len) : (i += 1) {
                const kid = cf.CFArrayGetValueAtIndex(kids, i) orelse continue;
                _ = cf.CFRetain(kid);
                a.addNode(kid, parent.id);
            }
        }
        cf.CFRelease(win); // retained again by addNode
    }

    fn addNode(a: *Ax, e: cf.AXUIElementRef, parent: u64) void {
        if (a.n == a.nodes.len) {
            cf.CFRelease(e);
            return;
        }
        _ = cf.AXUIElementSetMessagingTimeout(e, 0.25);
        var nd: Node = undefined;
        nd.ref = e;
        if (parent == 0) _ = cf.CFRetain(e); // the window is released by the caller too
        nd.parent = parent;
        nd.id = @as(u64, cf.CFHash(e)) ^ (@as(u64, @intCast(@as(u32, @bitCast(a.pid)))) << 32) | 1;
        var rb: [48]u8 = undefined;
        var sb: [48]u8 = undefined;
        const role = strAttr(e, "AXRole", &rb);
        const sub = strAttr(e, "AXSubrole", &sb);
        nd.role = roleCode(role, sub);
        nd.flags = 0;
        const secure = nd.role == Role.secure_field;
        if (secure) nd.flags |= AxFlag.secure;
        if (boolAttr(e, "AXEnabled") orelse true) nd.flags |= AxFlag.enabled;
        if (boolAttr(e, "AXFocused") orelse false) nd.flags |= AxFlag.focused;
        nd.x = 0;
        nd.y = 0;
        nd.w = 0;
        nd.h = 0;
        if (copyAttr(e, "AXPosition")) |pv| {
            var p: cf.CGPoint = undefined;
            if (cf.AXValueGetValue(pv, cf.kAXValueCGPointType, &p) != 0) {
                nd.x = p.x;
                nd.y = p.y;
            }
            cf.CFRelease(pv);
        }
        if (copyAttr(e, "AXSize")) |sv| {
            var s: cf.CGSize = undefined;
            if (cf.AXValueGetValue(sv, cf.kAXValueCGSizeType, &s) != 0) {
                nd.w = s.width;
                nd.h = s.height;
            }
            cf.CFRelease(sv);
        }
        // Label: title, else description, else the label of a titled child is not fetched (bounded cost).
        var lab = strAttr(e, "AXTitle", &nd.label);
        if (lab.len == 0) lab = strAttr(e, "AXDescription", &nd.label);
        if (lab.len == 0 and (nd.role == Role.text_field or nd.role == Role.text_area)) lab = strAttr(e, "AXPlaceholderValue", &nd.label);
        if (lab.len == 0 and nd.role == Role.static_text) lab = strAttr(e, "AXValue", &nd.label);
        nd.label_len = @intCast(lab.len);
        nd.value_len = 0;
        // Secure fields: the value is never read.
        if (!secure and (nd.role == Role.text_field or nd.role == Role.text_area or nd.role == Role.checkbox or nd.role == Role.radio)) {
            nd.value_len = @intCast(strAttr(e, "AXValue", &nd.value).len);
        }
        nd.actionable = nd.role == Role.button or nd.role == Role.checkbox or nd.role == Role.radio or nd.role == Role.popup or
            nd.role == Role.menu_item or nd.role == Role.link or nd.role == Role.tab;
        if (nd.role != Role.other and nd.role != Role.group) nd.flags |= AxFlag.authoritative;
        a.nodes[a.n] = nd;
        a.n += 1;
    }

    pub fn find(a: *const Ax, id: u64) ?*const Node {
        for (a.nodes[0..a.n]) |*nd| if (nd.id == id) return nd;
        return null;
    }

    /// AXPress; verified by the call's status (the engine verifies the visible effect separately).
    pub fn press(a: *const Ax, id: u64) bool {
        const nd = a.find(id) orelse return false;
        return cf.AXUIElementPerformAction(nd.ref, cf.Const.get("AXPress")) == cf.kAXErrorSuccess;
    }

    /// Sets AXValue directly without stealing keyboard focus and reads it back for verification.
    pub fn setValue(a: *const Ax, id: u64, text: []const u8) bool {
        const nd = a.find(id) orelse return false;
        if (nd.role == Role.secure_field) return false;
        const s = cf.str(text) orelse return false;
        defer cf.CFRelease(s);
        if (cf.AXUIElementSetAttributeValue(nd.ref, cf.Const.get("AXValue"), s) != cf.kAXErrorSuccess) return false;
        var back: [512]u8 = undefined;
        const got = strAttr(nd.ref, "AXValue", &back);
        return std.mem.eql(u8, got, text[0..@min(text.len, back.len)]);
    }

    pub fn appName(a: *const Ax) []const u8 {
        return a.app_name[0..a.app_name_len];
    }
    pub fn windowTitle(a: *const Ax) []const u8 {
        return a.window_title[0..a.window_title_len];
    }
};

// ------------------------------------------------------------------------------------------------ takeover tap

pub const TapEvent = struct {
    x: i32 = 0,
    y: i32 = 0,
    pid: i32 = 0,
    window_id: u64 = 0,
    flags: u32 = 0,
};

/// Listen-only event tap on its own thread. Untagged mouse/keyboard input from the human calls `on_input`
/// with attribution metadata so the core can apply conflict-aware interruption rather than blindly pausing.
pub const Tap = struct {
    on_input: *const fn (ctx: ?*anyopaque, ev: TapEvent) void,
    ctx: ?*anyopaque,
    /// only report while armed (a task is running); disarmed costs one branch per event
    armed: std.atomic.Value(bool) = .init(false),
    run_loop: ?cf.CFRunLoopRef = null,
    port: ?cf.CFMachPortRef = null,
    thread: ?std.Thread = null,
    ok: std.atomic.Value(u8) = .init(0), // 0 starting, 1 tap, 2 failed
    last_x: f64 = -1,
    last_y: f64 = -1,
    /// Diagnostics of the event that last fired `on_input` (which input counted as a takeover): CGEventType,
    /// posting process id (0 = hardware), key code, and the mouse distance from the reference point in points.
    last_type: std.atomic.Value(u32) = .init(0),
    last_pid: std.atomic.Value(i64) = .init(0),
    last_keycode: std.atomic.Value(i64) = .init(0),
    last_dist: std.atomic.Value(u32) = .init(0),
    own_pid: i64 = 0,

    pub fn start(t: *Tap) void {
        t.own_pid = std.c.getpid();
        t.thread = sync.spawn(run, .{t}) catch {
            t.ok.store(2, .release);
            return;
        };
        var waited: u32 = 0;
        while (t.ok.load(.acquire) == 0 and waited < 200) : (waited += 1) sync.sleepNs(std.time.ns_per_ms);
    }

    pub fn usingTap(t: *const Tap) bool {
        return t.ok.load(.acquire) == 1;
    }

    fn run(t: *Tap) void {
        const mask: cf.CGEventMask = (1 << cf.EventType.left_down) | (1 << cf.EventType.right_down) | (1 << cf.EventType.other_down) |
            (1 << cf.EventType.key_down) | (1 << cf.EventType.mouse_moved) | (1 << cf.EventType.left_dragged) |
            (1 << cf.EventType.scroll_wheel) | (1 << cf.EventType.flags_changed);
        const port = cf.CGEventTapCreate(cf.kCGSessionEventTap, cf.kCGHeadInsertEventTap, cf.kCGEventTapOptionListenOnly, mask, callback, t) orelse {
            t.ok.store(2, .release);
            return;
        };
        t.port = port;
        const src = cf.CFMachPortCreateRunLoopSource(null, port, 0) orelse {
            t.ok.store(2, .release);
            return;
        };
        t.run_loop = cf.CFRunLoopGetCurrent();
        cf.CFRunLoopAddSource(t.run_loop.?, src, cf.kCFRunLoopCommonModes);
        cf.CGEventTapEnable(port, true);
        t.ok.store(1, .release);
        cf.CFRunLoopRun();
    }

    fn callback(_: cf.CGEventTapProxy, ty: cf.CGEventType, e: cf.CGEventRef, info: ?*anyopaque) callconv(.c) ?cf.CGEventRef {
        const t: *Tap = @ptrCast(@alignCast(info.?));
        if (ty == cf.EventType.tap_disabled_by_timeout or ty == cf.EventType.tap_disabled_by_user) {
            if (t.port) |p| cf.CGEventTapEnable(p, true);
            return e;
        }
        if (!t.armed.load(.acquire)) return e;
        const p = cf.CGEventGetLocation(e);
        const tag = cf.CGEventGetIntegerValueField(e, cf.kCGEventSourceUserData);
        const pid = cf.CGEventGetIntegerValueField(e, cf.kCGEventSourceUnixProcessID);
        if (tag & ~@as(i64, 0xFFFF_FFFF) == opendive_tag or (t.own_pid != 0 and pid == t.own_pid)) {
            if (ty != cf.EventType.key_down and ty != cf.EventType.flags_changed) {
                t.last_x = p.x;
                t.last_y = p.y;
            }
            return e;
        }
        if (ty == cf.EventType.scroll_wheel) {
            if (cf.CGEventGetIntegerValueField(e, cf.kCGScrollWheelEventMomentumPhase) != 0) return e;
            if (cf.CGEventGetIntegerValueField(e, cf.kCGScrollWheelEventPointDeltaAxis1) == 0 and
                cf.CGEventGetIntegerValueField(e, cf.kCGScrollWheelEventPointDeltaAxis2) == 0) return e;
        }
        var dist: f64 = 0;
        if (ty == cf.EventType.mouse_moved) {
            dist = @abs(p.x - t.last_x) + @abs(p.y - t.last_y);
            if (t.last_x >= 0 and dist < 6) return e;
            if (t.last_x < 0) {
                t.last_x = p.x;
                t.last_y = p.y;
                return e;
            }
        }
        const keycode = cf.CGEventGetIntegerValueField(e, cf.kCGKeyboardEventKeycode);
        var flags: u32 = 0;
        switch (ty) {
            cf.EventType.left_down, cf.EventType.right_down, cf.EventType.other_down => flags |= dive.abi.UserInputFlag.pointer | dive.abi.UserInputFlag.click,
            cf.EventType.mouse_moved, cf.EventType.left_dragged, cf.EventType.scroll_wheel => flags |= dive.abi.UserInputFlag.pointer,
            cf.EventType.key_down => {
                flags |= dive.abi.UserInputFlag.keyboard;
                if (keycode == 0x35) flags |= dive.abi.UserInputFlag.emergency; // Escape = immediate emergency cancel
            },
            cf.EventType.flags_changed => flags |= dive.abi.UserInputFlag.keyboard,
            else => {},
        }
        t.last_x = p.x;
        t.last_y = p.y;
        t.last_pid.store(pid, .release);
        t.last_keycode.store(keycode, .release);
        t.last_dist.store(@intFromFloat(@min(dist, 100000)), .release);
        t.last_type.store(ty, .release);
        t.on_input(t.ctx, .{
            .x = @intFromFloat(@round(p.x)),
            .y = @intFromFloat(@round(p.y)),
            .pid = @intCast(@min(@max(pid, 0), std.math.maxInt(i32))),
            .window_id = 0,
            .flags = flags,
        });
        return e;
    }

    pub fn arm(t: *Tap, on: bool) void {
        t.last_x = -1;
        t.armed.store(on, .release);
    }
};

// ------------------------------------------------------------------------------------------------ confirmation

/// System alert with Allow/Deny, blocking the calling (worker) thread up to `timeout_s`. Works without a window
/// server connection of our own, so headless runs keep human authorization. Timeout or error = deny.
pub fn confirmAlert(title: []const u8, message: []const u8, timeout_s: f64) bool {
    const h = cf.str(title) orelse return false;
    defer cf.CFRelease(h);
    const m = cf.str(message) orelse return false;
    defer cf.CFRelease(m);
    const allow = cf.str("Allow") orelse return false;
    defer cf.CFRelease(allow);
    const deny = cf.str("Deny") orelse return false;
    defer cf.CFRelease(deny);
    var resp: cf.CFOptionFlags = 0;
    const rc = cf.CFUserNotificationDisplayAlert(timeout_s, cf.kCFUserNotificationCautionAlertLevel, null, null, null, h, m, deny, allow, null, &resp);
    // Default (safe) button is Deny; Allow is the alternate button.
    return rc == 0 and (resp & 3) == cf.kCFUserNotificationAlternateResponse;
}

// ------------------------------------------------------------------------------------------------ keychain

pub const keychain_service = "dev.opendive.credentials";

pub fn keychainLoad(account: []const u8, out: []u8) ?[]const u8 {
    const svc = cf.str(keychain_service) orelse return null;
    defer cf.CFRelease(svc);
    const acc = cf.str(account) orelse return null;
    defer cf.CFRelease(acc);
    const q = cf.dict(
        &.{ cf.kSecClass, cf.kSecAttrService, cf.kSecAttrAccount, cf.kSecReturnData, cf.kSecMatchLimit },
        &.{ cf.kSecClassGenericPassword, svc, acc, cf.kCFBooleanTrue, cf.kSecMatchLimitOne },
    ) orelse return null;
    defer cf.CFRelease(q);
    var res: ?cf.CFTypeRef = null;
    if (cf.SecItemCopyMatching(q, &res) != cf.errSecSuccess) return null;
    const data = res orelse return null;
    defer cf.CFRelease(data);
    const n: usize = @intCast(cf.CFDataGetLength(data));
    if (n > out.len) return null;
    @memcpy(out[0..n], cf.CFDataGetBytePtr(data)[0..n]);
    return out[0..n];
}

pub fn keychainSave(account: []const u8, secret: []const u8) bool {
    const svc = cf.str(keychain_service) orelse return false;
    defer cf.CFRelease(svc);
    const acc = cf.str(account) orelse return false;
    defer cf.CFRelease(acc);
    const data = cf.CFDataCreate(null, secret.ptr, @intCast(secret.len)) orelse return false;
    defer cf.CFRelease(data);
    const q = cf.dict(&.{ cf.kSecClass, cf.kSecAttrService, cf.kSecAttrAccount }, &.{ cf.kSecClassGenericPassword, svc, acc }) orelse return false;
    defer cf.CFRelease(q);
    const upd = cf.dict(&.{ cf.kSecValueData, cf.kSecAttrAccessible }, &.{ data, cf.kSecAttrAccessibleWhenUnlocked }) orelse return false;
    defer cf.CFRelease(upd);
    const st = cf.SecItemUpdate(q, upd);
    if (st == cf.errSecSuccess) return true;
    if (st != cf.errSecItemNotFound) return false;
    const add = cf.dict(
        &.{ cf.kSecClass, cf.kSecAttrService, cf.kSecAttrAccount, cf.kSecValueData, cf.kSecAttrAccessible },
        &.{ cf.kSecClassGenericPassword, svc, acc, data, cf.kSecAttrAccessibleWhenUnlocked },
    ) orelse return false;
    defer cf.CFRelease(add);
    return cf.SecItemAdd(add, null) == cf.errSecSuccess;
}

pub fn keychainDelete(account: []const u8) bool {
    const svc = cf.str(keychain_service) orelse return false;
    defer cf.CFRelease(svc);
    const acc = cf.str(account) orelse return false;
    defer cf.CFRelease(acc);
    const q = cf.dict(&.{ cf.kSecClass, cf.kSecAttrService, cf.kSecAttrAccount }, &.{ cf.kSecClassGenericPassword, svc, acc }) orelse return false;
    defer cf.CFRelease(q);
    const st = cf.SecItemDelete(q);
    return st == cf.errSecSuccess or st == cf.errSecItemNotFound;
}

// ------------------------------------------------------------------------------------------------ permissions, apps

pub fn screenRecordingGranted() bool {
    return cf.CGPreflightScreenCaptureAccess();
}

pub fn requestScreenRecording() bool {
    return cf.CGRequestScreenCaptureAccess();
}

extern "c" var environ: [*:null]?[*:0]u8;

/// Launches or activates an application by name with /usr/bin/open (LaunchServices resolves the name). Waits up
/// to `timeout_ns` for open(1) to exit. Returns false if the app does not exist.
pub fn openApp(name: []const u8, timeout_ns: u64) bool {
    if (name.len == 0 or name.len > 200) return false;
    for (name) |ch| if (ch == 0) return false;
    var nbuf: [256]u8 = undefined;
    @memcpy(nbuf[0..name.len], name);
    nbuf[name.len] = 0;
    const argv = [_:null]?[*:0]const u8{ "/usr/bin/open", "-a", @ptrCast(&nbuf), null };
    var pid: std.c.pid_t = 0;
    if (std.c.posix_spawn(&pid, "/usr/bin/open", null, null, @ptrCast(&argv), @ptrCast(environ)) != 0) return false;
    const deadline = sync.now() + timeout_ns;
    while (true) {
        var status: c_int = 0;
        const r = std.c.waitpid(pid, &status, 1); // WNOHANG
        if (r == pid) return (status & 0x7f) == 0 and ((status >> 8) & 0xff) == 0;
        if (sync.now() > deadline) return true; // still running: LaunchServices is slow, the launch is under way
        sync.sleepNs(5 * std.time.ns_per_ms);
    }
}

// ------------------------------------------------------------------------------------------------ microphone

/// AudioQueue capture at 24 kHz mono PCM16 into an SPSC byte ring (the AudioQueue thread only copies bytes).
pub const Mic = struct {
    queue: ?cf.AudioQueueRef = null,
    ring: []u8,
    head: std.atomic.Value(usize) = .init(0), // write index (producer)
    tail: std.atomic.Value(usize) = .init(0), // read index (consumer)
    overruns: std.atomic.Value(u64) = .init(0),
    level: std.atomic.Value(u32) = .init(0), // last buffer RMS (0..32767)

    pub fn init(gpa: std.mem.Allocator, seconds: u32) !Mic {
        return .{ .ring = try gpa.alloc(u8, 24000 * 2 * seconds) };
    }

    pub fn start(m: *Mic) !void {
        const fmt: cf.AudioStreamBasicDescription = .{
            .sample_rate = 24000,
            .format_id = cf.kAudioFormatLinearPCM,
            .format_flags = cf.kAudioFormatFlagIsSignedInteger | cf.kAudioFormatFlagIsPacked,
            .bytes_per_packet = 2,
            .frames_per_packet = 1,
            .bytes_per_frame = 2,
            .channels_per_frame = 1,
            .bits_per_channel = 16,
        };
        var q: ?cf.AudioQueueRef = null;
        if (cf.AudioQueueNewInput(&fmt, callback, m, null, null, 0, &q) != 0) return error.AudioQueue;
        m.queue = q;
        for (0..4) |_| {
            var b: ?cf.AudioQueueBufferRef = null;
            if (cf.AudioQueueAllocateBuffer(q.?, 2400, &b) != 0) return error.AudioQueue; // 50 ms
            _ = cf.AudioQueueEnqueueBuffer(q.?, b.?, 0, null);
        }
        if (cf.AudioQueueStart(q.?, null) != 0) return error.AudioQueue;
    }

    pub fn stop(m: *Mic) void {
        if (m.queue) |q| {
            _ = cf.AudioQueueStop(q, true);
            _ = cf.AudioQueueDispose(q, true);
        }
        m.queue = null;
    }

    fn callback(user: ?*anyopaque, q: cf.AudioQueueRef, b: cf.AudioQueueBufferRef, _: ?*const anyopaque, _: u32, _: ?*const anyopaque) callconv(.c) void {
        const m: *Mic = @ptrCast(@alignCast(user.?));
        const data = b.data[0..b.size];
        m.write(data);
        // RMS for local VAD
        var sum: u64 = 0;
        const samples = std.mem.bytesAsSlice(i16, data[0 .. data.len & ~@as(usize, 1)]);
        for (samples) |s| sum += @as(u64, @intCast(@as(i32, s) * @as(i32, s)));
        if (samples.len > 0) m.level.store(@intFromFloat(@sqrt(@as(f64, @floatFromInt(sum / samples.len)))), .release);
        _ = cf.AudioQueueEnqueueBuffer(q, b, 0, null);
    }

    pub fn write(m: *Mic, data: []const u8) void {
        const cap = m.ring.len;
        const h = m.head.load(.monotonic);
        const t = m.tail.load(.acquire);
        if (cap - (h - t) < data.len) {
            _ = m.overruns.fetchAdd(1, .monotonic); // realtime thread never blocks: drop this buffer
            return;
        }
        for (data, 0..) |byte, i| m.ring[(h + i) % cap] = byte;
        m.head.store(h + data.len, .release);
    }

    /// Consumer: copies up to out.len available bytes.
    pub fn read(m: *Mic, out: []u8) usize {
        const cap = m.ring.len;
        const t = m.tail.load(.monotonic);
        const h = m.head.load(.acquire);
        const n = @min(h - t, out.len) & ~@as(usize, 1);
        for (0..n) |i| out[i] = m.ring[(t + i) % cap];
        m.tail.store(t + n, .release);
        return n;
    }

    /// Discard everything buffered (O(1)).
    pub fn clear(m: *Mic) void {
        m.tail.store(m.head.load(.acquire), .release);
    }
};

pub const OdlRect = extern struct { x: i32 = 0, y: i32 = 0, w: i32 = 0, h: i32 = 0 };
pub const OdlWinInfo = extern struct {
    window_id: u64 = 0,
    pid: i32 = 0,
    flags: u32 = 0,
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,
    z: u16 = 0,
    title_len: u8 = 0,
    app_len: u8 = 0,
    title: [128]u8 = undefined,
    app: [64]u8 = undefined,
};
pub const OdlAxWin = extern struct {
    window_id: u64 = 0,
    pid: i32 = 0,
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,
    node_start: u32 = 0,
    node_count: u32 = 0,
    active: u8 = 0,
    app_len: u8 = 0,
    title_len: u8 = 0,
    app: [64]u8 = undefined,
    title: [128]u8 = undefined,
};

pub const Monitor = struct {
    pub fn open() Monitor {
        return .{};
    }
    pub fn active(_: *const Monitor) bool {
        return false;
    }
    pub fn wake(_: *Monitor) void {}
    pub fn close(_: *Monitor) void {}
    pub fn poll(_: *Monitor, _: i32, _: []OdlRect) struct { n_rects: usize, win_changed: bool } {
        return .{ .n_rects = 0, .win_changed = false };
    }
    pub fn listWindows(_: *Monitor, _: []OdlWinInfo, active_id: *u64, complete: *bool) usize {
        active_id.* = 0;
        complete.* = false;
        return 0;
    }
};

pub fn formatCapabilitiesJson(buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf,
        \\{{"os":"macos","session":"quartz","accessibility":{},"screen_recording":{},"window_capture":"coregraphics","compression":"jpeg"}}
    , .{ Ax.trusted(), screenRecordingGranted() }) catch "{}";
}
