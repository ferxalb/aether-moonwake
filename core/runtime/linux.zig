//! Linux platform adapter in Zig over runtime/linux_pal.c (X11/XDamage/XComposite/XTest/XShape + AT-SPI 2 + Portals).
//! Provides the exact same runtime interface as mac.zig so the CLI, MCP, service and tests
//! share one production Zig runtime.
const std = @import("std");
const moonwake = @import("moonwake");
const sync = @import("sync.zig");
const overlay_x11 = @import("linux_overlay.zig");
const echo = @import("linux_echo.zig");

const OdlX11 = opaque {};
const OdlAx = opaque {};
const OdlX11Mon = opaque {};

pub const OdlRect = extern struct {
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,
};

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

const OdlAxNode = extern struct {
    id: u64,
    parent: u64,
    role: u32,
    flags: u32,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    label: [64]u8,
    label_len: u8,
    value: [96]u8,
    value_len: u8,
    actionable: u8,
    win_idx: u8,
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

pub const Capabilities = extern struct {
    /// 0=headless, 1=x11, 2=xwayland, 3=wayland
    session_type: u32 = 0,
    x11_available: u8 = 0,
    xdamage: u8 = 0,
    xcomposite: u8 = 0,
    xtest: u8 = 0,
    xshape: u8 = 0,
    atspi_bus: u8 = 0,
    atspi_events: u8 = 0,
    portal_desktop: u8 = 0,
    portal_screencast: u8 = 0,
    portal_remote_desktop: u8 = 0,
    portal_screenshot: u8 = 0,
    pipewire_runtime: u8 = 0,

    pub fn sessionName(c: Capabilities) []const u8 {
        return switch (c.session_type) {
            1 => "x11",
            2 => "xwayland",
            3 => "wayland",
            else => "headless",
        };
    }
};

extern fn odl_x11_open(enable_overlay: c_int) ?*OdlX11;
extern fn odl_x11_close(c: ?*OdlX11) void;
extern fn odl_x11_display_size(c: ?*const OdlX11, w: *u32, h: *u32) void;
extern fn odl_capture_bgra(c: ?*OdlX11, dst: [*]u8, model_w: u32, model_h: u32) c_int;
extern fn odl_capture_region_bgra(c: ?*OdlX11, rx: i32, ry: i32, rw: i32, rh: i32, dst: [*]u8, dst_w: u32, dst_h: u32) c_int;
extern fn odl_capture_window_bgra(c: ?*OdlX11, win_id: u64, dst: [*]u8, max_w: u32, max_h: u32, out_w: *u32, out_h: *u32) c_int;
extern fn odl_encode_png_bgra(bgra: [*]const u8, stride: u32, rw: u32, rh: u32, scratch: [*]u8, scratch_cap: usize, out: [*]u8, out_cap: usize) usize;
extern fn odl_active_window(c: ?*OdlX11, win_id: *u64, pid: *i32) c_int;
extern fn odl_list_windows(c: ?*OdlX11, out: [*]OdlWinInfo, cap: usize, out_active_id: *u64, out_complete: *c_int) usize;
extern fn odl_query_pointer(c: ?*OdlX11, rx: *i32, ry: *i32, mask: *u32, win_id: *u64, pid: *i32) c_int;
extern fn odl_query_keymap(c: ?*OdlX11, out_keys: *[32]u8) c_int;
extern fn odl_escape_pressed(c: ?*OdlX11, keys: *const [32]u8) c_int;
extern fn odl_window_bounds(c: ?*OdlX11, win_id: u64, x: *i32, y: *i32, w: *i32, h: *i32) c_int;
extern fn odl_bg_click(c: ?*OdlX11, win_id: u64, rx: i32, ry: i32, button: u32, count: u32) c_int;
extern fn odl_bg_scroll(c: ?*OdlX11, win_id: u64, rx: i32, ry: i32, dx: i32, dy: i32) c_int;
extern fn odl_bg_key(c: ?*OdlX11, win_id: u64, keysym: u32, mods: u32) c_int;
extern fn odl_fg_move(c: ?*OdlX11, x: i32, y: i32) void;
extern fn odl_fg_click(c: ?*OdlX11, x: i32, y: i32, button: u32, count: u32) void;
extern fn odl_fg_scroll(c: ?*OdlX11, x: i32, y: i32, dx: i32, dy: i32) void;
extern fn odl_fg_key(c: ?*OdlX11, keysym: u32, mods: u32) void;

extern fn odl_mon_open() ?*OdlX11Mon;
extern fn odl_mon_wake(m: ?*OdlX11Mon) void;
extern fn odl_mon_close(m: ?*OdlX11Mon) void;
extern fn odl_mon_poll(m: ?*OdlX11Mon, timeout_ms: c_int, out_rects: [*]OdlRect, max_rects: usize, out_n_rects: *usize, out_win_changed: *c_int) c_int;

extern fn odl_ax_create() ?*OdlAx;
extern fn odl_ax_destroy(a: ?*OdlAx) void;
extern fn odl_ax_pump_events(a: ?*OdlAx, out_flags: *u32, out_pid: *i32) u32;
extern fn odl_ax_snapshot_multi(
    a: ?*OdlAx,
    target_pid: i32,
    target_title: ?[*:0]const u8,
    out_nodes: [*]OdlAxNode,
    node_cap: usize,
    out_wins: [*]OdlAxWin,
    win_cap: usize,
    out_n_wins: *usize,
) usize;
extern fn odl_ax_press(a: ?*OdlAx, id: u64) c_int;
extern fn odl_ax_set_value(a: ?*OdlAx, id: u64, text: [*]const u8, len: usize) c_int;
extern fn odl_probe_capabilities(out: *Capabilities) void;

pub const moonwake_tag: i64 = 0x0D17E_0000_0000;

pub const Point = struct { x: f64, y: f64 };
pub const RectF = struct { origin: Point, size: struct { width: f64, height: f64 } };

pub const Display = struct {
    id: u32 = 0,
    bounds: RectF,
    px_w: u32,
    px_h: u32,
    model_w: u32,
    model_h: u32,

    pub fn main(max_w: u32) Display {
        var pw: u32 = 1280;
        var ph: u32 = 720;
        if (odl_x11_open(0)) |x11| {
            odl_x11_display_size(x11, &pw, &ph);
            odl_x11_close(x11);
        }
        const mw = @min(max_w, pw);
        const mh: u32 = @intFromFloat(@round(@as(f64, @floatFromInt(mw)) * @as(f64, @floatFromInt(ph)) / @as(f64, @floatFromInt(pw))));
        return .{
            .bounds = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = @floatFromInt(pw), .height = @floatFromInt(ph) } },
            .px_w = pw,
            .px_h = ph,
            .model_w = mw & ~@as(u32, 1),
            .model_h = mh & ~@as(u32, 1),
        };
    }

    pub fn toPoint(d: *const Display, x: i32, y: i32) Point {
        const sx = d.bounds.size.width / @as(f64, @floatFromInt(d.model_w));
        const sy = d.bounds.size.height / @as(f64, @floatFromInt(d.model_h));
        return .{ .x = (@as(f64, @floatFromInt(x)) + 0.5) * sx, .y = (@as(f64, @floatFromInt(y)) + 0.5) * sy };
    }

    pub fn toModel(d: *const Display, x: f64, y: f64) [2]i32 {
        const sx = @as(f64, @floatFromInt(d.model_w)) / d.bounds.size.width;
        const sy = @as(f64, @floatFromInt(d.model_h)) / d.bounds.size.height;
        return .{ @intFromFloat(@round(x * sx)), @intFromFloat(@round(y * sy)) };
    }

    pub fn toModelLen(d: *const Display, w: f64, h: f64) [2]i32 {
        const sx = @as(f64, @floatFromInt(d.model_w)) / d.bounds.size.width;
        const sy = @as(f64, @floatFromInt(d.model_h)) / d.bounds.size.height;
        return .{ @intFromFloat(@round(w * sx)), @intFromFloat(@round(h * sy)) };
    }
};

// ------------------------------------------------------------------------------------------------ capture + compressed PNG

/// The agent cursor overlay is on unless MOONWAKE_CURSOR_OVERLAY=0: the person sees where the agent acts.
fn overlayEnabled(v: ?[*:0]const u8) bool {
    const s = std.mem.span(v orelse return true);
    return !std.mem.eql(u8, s, "0");
}

test overlayEnabled {
    try std.testing.expect(overlayEnabled(null));
    try std.testing.expect(overlayEnabled("1"));
    try std.testing.expect(!overlayEnabled("0"));
}

pub const Capturer = struct {
    display: Display,
    x11: ?*OdlX11 = null,
    overlay: overlay_x11.Overlay = .{},
    bufs: [2][]align(64) u8,
    png_scratch: []u8,
    cur: u1 = 0,
    have_prev: bool = false,
    stride: u32,
    frames: u64 = 0,
    last_capture_ns: u64 = 0,

    pub fn init(gpa: std.mem.Allocator, display: Display) !Capturer {
        const stride = display.model_w * 4;
        const enable_overlay: c_int = @intFromBool(overlayEnabled(std.c.getenv("MOONWAKE_CURSOR_OVERLAY")));
        const scratch_len = (1 + @as(usize, display.model_w) * 3) * @as(usize, display.model_h);
        // Allocate first, open the display last, so a failed allocation releases everything already acquired.
        const png_scratch = try gpa.alloc(u8, scratch_len);
        errdefer gpa.free(png_scratch);
        const frame_len = @as(usize, stride) * display.model_h;
        const b0 = try gpa.alignedAlloc(u8, .@"64", frame_len);
        errdefer gpa.free(b0);
        const b1 = try gpa.alignedAlloc(u8, .@"64", frame_len);
        @memset(b0, 0);
        @memset(b1, 0);
        const x11 = odl_x11_open(enable_overlay);
        return .{
            .display = display,
            .x11 = x11,
            .overlay = if (enable_overlay != 0 and x11 != null) overlay_x11.Overlay.init(gpa, x11.?) else .{},
            .bufs = .{ b0, b1 },
            .png_scratch = png_scratch,
            .stride = stride,
        };
    }

    pub fn current(c: *const Capturer) []const u8 {
        return c.bufs[c.cur];
    }
    pub fn previous(c: *const Capturer) []const u8 {
        return c.bufs[c.cur ^ 1];
    }

    pub fn capture(c: *Capturer) !void {
        const x11 = c.x11 orelse return error.CaptureFailed;
        const next = c.cur ^ 1;
        if (odl_capture_bgra(x11, c.bufs[next].ptr, c.display.model_w, c.display.model_h) == 0) return error.CaptureFailed;
        c.have_prev = c.frames > 0;
        c.cur = next;
        c.frames += 1;
        c.last_capture_ns = sync.now();
    }

    /// Targeted screen region capture into `dst` (model-space rect -> scaled BGRA). Avoids full-screen capture.
    pub fn captureRegion(c: *Capturer, r: moonwake.abi.Rect, dst: []u8) ?struct { w: u32, h: u32 } {
        const x11 = c.x11 orelse return null;
        if (r.w <= 0 or r.h <= 0) return null;
        const mw: i64 = @intCast(c.display.model_w);
        const mh: i64 = @intCast(c.display.model_h);
        const x0: i64 = std.math.clamp(@as(i64, r.x), 0, mw);
        const y0: i64 = std.math.clamp(@as(i64, r.y), 0, mh);
        const x1: i64 = std.math.clamp(@as(i64, r.x) + @as(i64, r.w), 0, mw);
        const y1: i64 = std.math.clamp(@as(i64, r.y) + @as(i64, r.h), 0, mh);
        if (x1 <= x0 or y1 <= y0) return null;
        const dw: u32 = @intCast(x1 - x0);
        const dh: u32 = @intCast(y1 - y0);
        if (@as(usize, dw) * dh * 4 > dst.len) return null;
        const p0 = c.display.toPoint(@intCast(x0), @intCast(y0));
        const p1 = c.display.toPoint(@intCast(x1), @intCast(y1));
        const rx: i32 = @intFromFloat(@floor(p0.x));
        const ry: i32 = @intFromFloat(@floor(p0.y));
        const rw: i32 = @max(1, @as(i32, @intFromFloat(@ceil(p1.x))) - rx);
        const rh: i32 = @max(1, @as(i32, @intFromFloat(@ceil(p1.y))) - ry);
        if (odl_capture_region_bgra(x11, rx, ry, rw, rh, dst.ptr, dw, dh) == 0) return null;
        return .{ .w = dw, .h = dh };
    }

    /// Window-specific capture via XComposite offscreen pixmap (with root-clip fallback).
    pub fn captureWindow(c: *Capturer, win_id: u64, dst: []u8, max_w: u32, max_h: u32) ?struct { w: u32, h: u32 } {
        const x11 = c.x11 orelse return null;
        if (@as(usize, max_w) * max_h * 4 > dst.len) return null;
        var ow: u32 = 0;
        var oh: u32 = 0;
        if (odl_capture_window_bgra(x11, win_id, dst.ptr, max_w, max_h, &ow, &oh) == 0) return null;
        return .{ .w = ow, .h = oh };
    }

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

    pub fn updateOverlay(c: *Capturer, cs: *const moonwake.abi.CursorState) void {
        const x11 = c.x11 orelse return;
        const pt = c.display.toPoint(cs.x, cs.y);
        c.overlay.show(x11, cs, pt.x, pt.y);
    }

    pub const Format = enum { jpeg, png };
    pub const default_mime = "image/png";

    /// Zlib-compressed PNG encoder with Sub filter (reuses pre-allocated scratch; 0 steady-state allocs).
    pub fn encode(c: *Capturer, _: Format, _: f32, out: []u8) ?[]u8 {
        const n = odl_encode_png_bgra(c.bufs[c.cur].ptr, c.stride, c.display.model_w, c.display.model_h, c.png_scratch.ptr, c.png_scratch.len, out.ptr, out.len);
        return if (n > 0) out[0..n] else null;
    }

    /// Encode a clipped sub-rectangle of the current frame as compressed PNG.
    pub fn encodeRegion(c: *Capturer, r: moonwake.abi.Rect, out: []u8) ?[]u8 {
        if (r.w <= 0 or r.h <= 0) return null;
        const mw: i64 = @intCast(c.display.model_w);
        const mh: i64 = @intCast(c.display.model_h);
        const x0: u32 = @intCast(std.math.clamp(@as(i64, r.x), 0, mw));
        const y0: u32 = @intCast(std.math.clamp(@as(i64, r.y), 0, mh));
        const x1: u32 = @intCast(std.math.clamp(@as(i64, r.x) + @as(i64, r.w), 0, mw));
        const y1: u32 = @intCast(std.math.clamp(@as(i64, r.y) + @as(i64, r.h), 0, mh));
        if (x1 <= x0 or y1 <= y0) return null;
        const base = c.bufs[c.cur][@as(usize, y0) * c.stride + @as(usize, x0) * 4 ..];
        const n = odl_encode_png_bgra(base.ptr, c.stride, x1 - x0, y1 - y0, c.png_scratch.ptr, c.png_scratch.len, out.ptr, out.len);
        return if (n > 0) out[0..n] else null;
    }
};

// ------------------------------------------------------------------------------------------------ X11 event monitor (XDamage + windows)

pub const Monitor = struct {
    raw: ?*OdlX11Mon = null,
    x11: ?*OdlX11 = null,

    pub fn open() Monitor {
        return .{ .raw = odl_mon_open(), .x11 = odl_x11_open(0) };
    }

    pub fn active(m: *const Monitor) bool {
        return m.raw != null;
    }

    /// X11 knows the active window (_NET_ACTIVE_WINDOW): the monitor is the authoritative focus source.
    pub fn ownsFocus(m: *const Monitor) bool {
        return m.active();
    }

    pub fn wake(m: *Monitor) void {
        odl_mon_wake(m.raw);
    }

    pub fn close(m: *Monitor) void {
        odl_mon_close(m.raw);
        odl_x11_close(m.x11);
        m.raw = null;
        m.x11 = null;
    }

    pub fn poll(m: *Monitor, timeout_ms: i32, out_rects: []OdlRect) struct { n_rects: usize, win_changed: bool } {
        var nr: usize = 0;
        var wc: c_int = 0;
        _ = odl_mon_poll(m.raw, timeout_ms, out_rects.ptr, out_rects.len, &nr, &wc);
        return .{ .n_rects = nr, .win_changed = wc != 0 };
    }

    pub fn listWindows(m: *Monitor, out: []OdlWinInfo, active_id: *u64, complete: *bool) usize {
        var comp: c_int = 0;
        const n = odl_list_windows(m.x11, out.ptr, out.len, active_id, &comp);
        complete.* = comp != 0;
        return n;
    }
};

// ------------------------------------------------------------------------------------------------ input

pub const Input = struct {
    x11: ?*OdlX11 = null,

    pub fn init() Input {
        return .{ .x11 = odl_x11_open(0) };
    }

    pub fn move(in: *const Input, p: Point, _: i64) void {
        noteEcho(p);
        odl_fg_move(in.x11, @intFromFloat(p.x), @intFromFloat(p.y));
    }

    pub fn click(in: *const Input, p: Point, button: u32, count: u32, _: u32, _: i64) void {
        noteEcho(p);
        odl_fg_click(in.x11, @intFromFloat(p.x), @intFromFloat(p.y), button, count);
    }

    pub fn bgClick(in: *const Input, window_id: u64, p: Point, button: u32, count: u32) bool {
        return odl_bg_click(in.x11, window_id, @intFromFloat(p.x), @intFromFloat(p.y), button, count) != 0;
    }

    pub fn bgScroll(in: *const Input, window_id: u64, p: Point, dx: i32, dy: i32) bool {
        return odl_bg_scroll(in.x11, window_id, @intFromFloat(p.x), @intFromFloat(p.y), dx, dy) != 0;
    }

    pub fn bgKey(in: *const Input, window_id: u64, code: u16, mods: u32) bool {
        const ks = macCodeToKeysym(code);
        if (ks == 0) return false;
        return odl_bg_key(in.x11, window_id, ks, mods) != 0;
    }

    pub fn bgTypeText(in: *const Input, window_id: u64, text: []const u8) bool {
        // Refuse the whole text before posting anything: a partially typed string is worse than none.
        if (!textTypeable(text)) return false;
        var ok = true;
        for (text) |ch| {
            if (odl_bg_key(in.x11, window_id, asciiToKeysym(ch), 0) == 0) ok = false;
        }
        return ok;
    }

    pub fn drag(in: *const Input, from: Point, to: Point, _: i64, alive: anytype) bool {
        noteEcho(from);
        odl_fg_move(in.x11, @intFromFloat(from.x), @intFromFloat(from.y));
        if (!alive.ok()) return false;
        noteEcho(to);
        odl_fg_move(in.x11, @intFromFloat(to.x), @intFromFloat(to.y));
        return true;
    }

    pub fn scroll(in: *const Input, p: Point, dx: i32, dy: i32, _: i64) void {
        noteEcho(p);
        odl_fg_scroll(in.x11, @intFromFloat(p.x), @intFromFloat(p.y), dx, dy);
    }

    pub fn key(in: *const Input, code: u16, mods: u32, _: i64) void {
        const ks = macCodeToKeysym(code);
        if (ks == 0) return;
        echo.global.noteKey(sync.now());
        odl_fg_key(in.x11, ks, mods);
    }

    pub fn typeText(in: *const Input, text: []const u8, _: i64) void {
        // Nothing is typed when any character has no keysym; verification then reports the step as unverified.
        if (!textTypeable(text)) return;
        for (text) |ch| {
            echo.global.noteKey(sync.now());
            odl_fg_key(in.x11, asciiToKeysym(ch), 0);
        }
    }
};

/// Record a synthetic pointer post so the takeover monitor does not mistake it for the user.
fn noteEcho(p: Point) void {
    echo.global.notePointer(@intFromFloat(p.x), @intFromFloat(p.y), sync.now());
}

/// True when every byte of `text` maps to an X11 keysym (printable ASCII, Return, Tab, BackSpace, Escape).
pub fn textTypeable(text: []const u8) bool {
    for (text) |ch| if (asciiToKeysym(ch) == 0) return false;
    return true;
}

test "text with unmappable bytes is refused as a whole" {
    try std.testing.expect(textTypeable("Hello, world!\n"));
    try std.testing.expect(!textTypeable("caf\xc3\xa9"));
    try std.testing.expect(!textTypeable("a\x00b"));
}

pub fn asciiToKeysym(ch: u8) u32 {
    return switch (ch) {
        '\n', '\r' => 0xFF0D, // XK_Return
        '\t' => 0xFF09, // XK_Tab
        0x08 => 0xFF08, // XK_BackSpace
        0x1B => 0xFF1B, // XK_Escape
        0x20...0x7E => ch, // X11 Latin-1 KeySyms match ASCII 0x20..0x7E directly; Shift handled by keysym_needs_shift
        else => 0,
    };
}

/// Complete mapping from portable virtual key codes (src/keys.zig & src/intent.zig) to X11 KeySyms.
pub fn macCodeToKeysym(code: u16) u32 {
    return switch (code) {
        // Control & navigation
        0x24 => 0xFF0D, // Return
        0x30 => 0xFF09, // Tab
        0x31 => 0x0020, // Space
        0x33 => 0xFF08, // BackSpace
        0x75 => 0xFFFF, // Delete (ForwardDelete)
        0x35 => 0xFF1B, // Escape
        0x7B => 0xFF51, // Left
        0x7C => 0xFF53, // Right
        0x7D => 0xFF54, // Down
        0x7E => 0xFF52, // Up
        0x73 => 0xFF50, // Home
        0x77 => 0xFF57, // End
        0x74 => 0xFF55, // Page_Up
        0x79 => 0xFF56, // Page_Down
        // Function keys
        0x7A => 0xFFBE, // F1
        0x78 => 0xFFBF, // F2
        0x63 => 0xFFC0, // F3
        0x76 => 0xFFC1, // F4
        0x60 => 0xFFC2, // F5
        0x61 => 0xFFC3, // F6
        0x62 => 0xFFC4, // F7
        0x64 => 0xFFC5, // F8
        0x65 => 0xFFC6, // F9
        0x6D => 0xFFC7, // F10
        0x67 => 0xFFC8, // F11
        0x6F => 0xFFC9, // F12
        // Letters a..z
        0x00 => 'a',
        0x0B => 'b',
        0x08 => 'c',
        0x02 => 'd',
        0x0E => 'e',
        0x03 => 'f',
        0x05 => 'g',
        0x04 => 'h',
        0x22 => 'i',
        0x26 => 'j',
        0x28 => 'k',
        0x25 => 'l',
        0x2E => 'm',
        0x2D => 'n',
        0x1F => 'o',
        0x23 => 'p',
        0x0C => 'q',
        0x0F => 'r',
        0x01 => 's',
        0x11 => 't',
        0x20 => 'u',
        0x09 => 'v',
        0x0D => 'w',
        0x07 => 'x',
        0x10 => 'y',
        0x06 => 'z',
        // Digits 0..9
        0x1D => '0',
        0x12 => '1',
        0x13 => '2',
        0x14 => '3',
        0x15 => '4',
        0x17 => '5',
        0x16 => '6',
        0x1A => '7',
        0x1C => '8',
        0x19 => '9',
        // Punctuation
        0x1B => '-',
        0x18 => '=',
        0x21 => '[',
        0x1E => ']',
        0x29 => ';',
        0x27 => '\'',
        0x2B => ',',
        0x2F => '.',
        0x2C => '/',
        0x2A => '\\',
        0x32 => '`',
        else => 0,
    };
}

// ------------------------------------------------------------------------------------------------ accessibility (AT-SPI 2)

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
    pub const list_item: u32 = 15;
    pub const cell: u32 = 16;
    pub const slider: u32 = 17;
    pub const spin_button: u32 = 18;
    pub const menu: u32 = 19;
    pub const toolbar: u32 = 20;
    pub const image: u32 = 21;
    pub const tree_item: u32 = 22;
    pub const dialog: u32 = 23;
    pub const other: u32 = 0;
};

pub const AxFlag = struct {
    pub const authoritative: u32 = 1 << 0;
    pub const secure: u32 = 1 << 1;
    pub const focused: u32 = 1 << 2;
    pub const enabled: u32 = 1 << 3;
};

pub const Node = struct {
    id: u64,
    parent: u64,
    role: u32,
    flags: u32,
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    label: [64]u8,
    label_len: u8,
    value: [96]u8,
    value_len: u8,
    actionable: bool,
    win_idx: u8 = 0,
};

pub const max_ax_wins = 8;

pub const Ax = struct {
    raw: ?*OdlAx = null,
    tmp: []OdlAxNode,
    nodes: []Node,
    wins: [max_ax_wins]OdlAxWin = @splat(.{}),
    n_wins: usize = 0,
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
        return .{
            .raw = odl_ax_create(),
            .tmp = try gpa.alloc(OdlAxNode, cap),
            .nodes = try gpa.alloc(Node, cap),
        };
    }

    pub fn trusted() bool {
        return true;
    }
    pub fn requestTrust() bool {
        return true;
    }

    /// Release the AT-SPI 2 listener, display connection and cached references. Call after the AX worker stopped.
    pub fn deinit(a: *Ax) void {
        odl_ax_destroy(a.raw);
        a.raw = null;
    }

    pub fn setTarget(a: *Ax, pid: i32, title: []const u8) void {
        a.target_pid = pid;
        @memset(&a.target_title, 0);
        const n = @min(title.len, a.target_title.len - 1);
        @memcpy(a.target_title[0..n], title[0..n]);
    }

    /// Non-blocking drain of subscribed AT-SPI 2 events on the AX thread.
    pub fn pumpEvents(a: *Ax) struct { count: u32, flags: u32, pid: i32 } {
        var flags: u32 = 0;
        var pid: i32 = 0;
        const cnt = odl_ax_pump_events(a.raw, &flags, &pid);
        return .{ .count = cnt, .flags = flags, .pid = pid };
    }

    pub fn snapshot(a: *Ax, _: u64) !void {
        a.n = 0;
        a.n_wins = 0;
        a.timed_out = false;
        const tptr: ?[*:0]const u8 = if (a.target_title[0] != 0) @ptrCast(&a.target_title) else null;
        var nw: usize = 0;
        const cnt = odl_ax_snapshot_multi(
            a.raw,
            a.target_pid,
            tptr,
            a.tmp.ptr,
            a.tmp.len,
            &a.wins,
            max_ax_wins,
            &nw,
        );
        a.n_wins = nw;
        if (nw > 0) {
            a.pid = a.wins[0].pid;
            a.window_id = a.wins[0].window_id;
            a.app_name_len = a.wins[0].app_len;
            @memcpy(a.app_name[0..a.app_name_len], a.wins[0].app[0..a.app_name_len]);
            a.window_title_len = a.wins[0].title_len;
            @memcpy(a.window_title[0..a.window_title_len], a.wins[0].title[0..a.window_title_len]);
        } else {
            a.pid = 0;
            a.window_id = 0;
            a.app_name_len = 0;
            a.window_title_len = 0;
        }
        for (a.tmp[0..cnt], 0..) |nd, i| {
            a.nodes[i] = .{
                .id = nd.id,
                .parent = nd.parent,
                .role = nd.role,
                .flags = nd.flags,
                .x = @floatFromInt(nd.x),
                .y = @floatFromInt(nd.y),
                .w = @floatFromInt(nd.w),
                .h = @floatFromInt(nd.h),
                .label = nd.label,
                .label_len = nd.label_len,
                .value = nd.value,
                .value_len = nd.value_len,
                .actionable = nd.actionable != 0,
                .win_idx = nd.win_idx,
            };
        }
        a.n = cnt;
    }

    pub fn press(a: *const Ax, id: u64) bool {
        return odl_ax_press(a.raw, id) != 0;
    }

    pub fn setValue(a: *const Ax, id: u64, text: []const u8) bool {
        return odl_ax_set_value(a.raw, id, text.ptr, text.len) != 0;
    }

    pub fn appName(a: *const Ax) []const u8 {
        return a.app_name[0..a.app_name_len];
    }
    pub fn windowTitle(a: *const Ax) []const u8 {
        return a.window_title[0..a.window_title_len];
    }
};

// ------------------------------------------------------------------------------------------------ conflict-aware X11 input monitor

pub const TapEvent = struct {
    x: i32 = 0,
    y: i32 = 0,
    pid: i32 = 0,
    window_id: u64 = 0,
    flags: u32 = 0,
};

pub const Tap = struct {
    on_input: *const fn (ctx: ?*anyopaque, ev: TapEvent) void,
    ctx: ?*anyopaque,
    armed: std.atomic.Value(bool) = .init(false),
    running: std.atomic.Value(bool) = .init(true),
    thread: ?std.Thread = null,
    ok: std.atomic.Value(u8) = .init(0),
    last_type: std.atomic.Value(u32) = .init(0),
    last_pid: std.atomic.Value(i64) = .init(0),
    last_keycode: std.atomic.Value(i64) = .init(0),
    last_dist: std.atomic.Value(u32) = .init(0),

    pub fn start(t: *Tap) void {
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

    pub fn arm(t: *Tap, on: bool) void {
        t.armed.store(on, .release);
    }

    fn run(t: *Tap) void {
        const x11 = odl_x11_open(0) orelse {
            t.ok.store(2, .release);
            return;
        };
        defer odl_x11_close(x11);
        t.ok.store(1, .release);

        var prev_x: i32 = -1;
        var prev_y: i32 = -1;
        var prev_mask: u32 = 0;
        var prev_keys: [32]u8 = @splat(0);
        var keys_init = false;

        while (t.running.load(.acquire)) {
            sync.sleepNs(15 * std.time.ns_per_ms);
            if (!t.armed.load(.acquire)) {
                prev_x = -1;
                keys_init = false;
                continue;
            }
            var rx: i32 = 0;
            var ry: i32 = 0;
            var mask: u32 = 0;
            var win_id: u64 = 0;
            var pid: i32 = 0;
            if (odl_query_pointer(x11, &rx, &ry, &mask, &win_id, &pid) != 0) {
                var flags: u32 = 0;
                const moved = prev_x >= 0 and (@abs(rx - prev_x) + @abs(ry - prev_y) >= 6);
                const clicked = (mask & 0x700) != 0 and (prev_mask & 0x700) == 0;
                if (moved) flags |= moonwake.abi.UserInputFlag.pointer;
                if (clicked) flags |= moonwake.abi.UserInputFlag.click | moonwake.abi.UserInputFlag.pointer;
                prev_x = rx;
                prev_y = ry;
                prev_mask = mask;
                // The agent's own XTest post landing where it put the pointer is not the user.
                if (flags != 0 and echo.global.isPointerEcho(rx, ry, sync.now())) flags = 0;
                if (flags != 0) {
                    t.last_pid.store(pid, .release);
                    t.last_type.store(if (clicked) 1 else 5, .release);
                    t.on_input(t.ctx, .{ .x = rx, .y = ry, .pid = pid, .window_id = win_id, .flags = flags });
                }
            }
            var keys: [32]u8 = @splat(0);
            if (odl_query_keymap(x11, &keys) != 0) {
                if (keys_init) {
                    var new_press = false;
                    for (0..32) |i| {
                        if ((keys[i] & ~prev_keys[i]) != 0) new_press = true;
                    }
                    // Escape always reaches the engine; other keys inside the agent's own typing window are its echo.
                    const escape = new_press and odl_escape_pressed(x11, &keys) != 0;
                    if (new_press and (escape or !echo.global.isKeyEcho(sync.now()))) {
                        var awin: u64 = 0;
                        var apid: i32 = 0;
                        _ = odl_active_window(x11, &awin, &apid);
                        var kflags: u32 = moonwake.abi.UserInputFlag.keyboard;
                        if (escape) kflags |= moonwake.abi.UserInputFlag.emergency;
                        t.last_pid.store(apid, .release);
                        t.last_type.store(10, .release);
                        t.on_input(t.ctx, .{ .x = rx, .y = ry, .pid = apid, .window_id = awin, .flags = kflags });
                    }
                }
                prev_keys = keys;
                keys_init = true;
            }
        }
    }
};

// ------------------------------------------------------------------------------------------------ capabilities & helpers

pub fn probeCapabilities() Capabilities {
    var caps: Capabilities = .{};
    odl_probe_capabilities(&caps);
    return caps;
}

pub fn formatCapabilitiesJson(buf: []u8) []const u8 {
    const c = probeCapabilities();
    return std.fmt.bufPrint(buf,
        \\{{"os":"linux","session":"{s}","x11":{},"xdamage":{},"xcomposite":{},"xtest":{},"xshape":{},"atspi_bus":{},"atspi_events":{},"portal_desktop":{},"portal_screencast":{},"portal_remote_desktop":{},"portal_screenshot":{},"pipewire_runtime":{},"window_capture":"{s}","compression":"zlib-png"}}
    , .{
        c.sessionName(),
        c.x11_available != 0,
        c.xdamage != 0,
        c.xcomposite != 0,
        c.xtest != 0,
        c.xshape != 0,
        c.atspi_bus != 0,
        c.atspi_events != 0,
        c.portal_desktop != 0,
        c.portal_screencast != 0,
        c.portal_remote_desktop != 0,
        c.portal_screenshot != 0,
        c.pipewire_runtime != 0,
        if (c.xcomposite != 0) "xcomposite" else if (c.x11_available != 0) "x11-clip" else "none",
    }) catch "{}";
}

pub fn confirmAlert(_: []const u8, _: []const u8, _: f64) bool {
    return false; // headless Linux defaults to deny unless UI/explicit confirmation approves
}

pub fn keychainLoad(_: []const u8, _: []u8) ?[]const u8 {
    return null;
}
pub fn keychainSave(_: []const u8, _: []const u8) bool {
    return false;
}
pub fn keychainDelete(_: []const u8) bool {
    return false;
}
pub fn screenRecordingGranted() bool {
    return true;
}
pub fn requestScreenRecording() bool {
    return true;
}

extern "c" var environ: [*:null]?[*:0]u8;
extern "c" fn posix_spawnp(
    pid: *std.c.pid_t,
    file: [*:0]const u8,
    file_actions: ?*const anyopaque,
    attrp: ?*const anyopaque,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]u8,
) c_int;

const DesktopAppEntry = struct { alias: []const u8, prog: [*:0]const u8 };
const allowed_desktop_apps = [_]DesktopAppEntry{
    .{ .alias = "calculator", .prog = "galculator" },
    .{ .alias = "galculator", .prog = "galculator" },
    .{ .alias = "gnome-calculator", .prog = "gnome-calculator" },
    .{ .alias = "kcalc", .prog = "kcalc" },
    .{ .alias = "textedit", .prog = "mousepad" },
    .{ .alias = "editor", .prog = "mousepad" },
    .{ .alias = "notepad", .prog = "mousepad" },
    .{ .alias = "mousepad", .prog = "mousepad" },
    .{ .alias = "gedit", .prog = "gedit" },
    .{ .alias = "kate", .prog = "kate" },
    .{ .alias = "chrome", .prog = "google-chrome" },
    .{ .alias = "chromium", .prog = "google-chrome" },
    .{ .alias = "google-chrome", .prog = "google-chrome" },
    .{ .alias = "chromium-browser", .prog = "chromium-browser" },
    .{ .alias = "firefox", .prog = "firefox" },
    .{ .alias = "libreoffice", .prog = "libreoffice" },
    .{ .alias = "nautilus", .prog = "nautilus" },
    .{ .alias = "thunar", .prog = "thunar" },
    .{ .alias = "evince", .prog = "evince" },
    .{ .alias = "eog", .prog = "eog" },
    .{ .alias = "gimp", .prog = "gimp" },
    .{ .alias = "vlc", .prog = "vlc" },
};

pub fn resolveAllowedDesktopApp(name: []const u8) ?[*:0]const u8 {
    const trimmed = std.mem.trim(u8, name, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > 64) return null;
    for (allowed_desktop_apps) |entry| {
        if (std.ascii.eqlIgnoreCase(trimmed, entry.alias)) return entry.prog;
    }
    return null;
}

/// Applications launched by openApp, reaped with WNOHANG so exited ones never linger as zombies in a long-lived
/// service. Only these PIDs are waited on (an embedder's own children are never touched). Bounded: when every slot
/// holds a live application, further launches are refused rather than leaking untracked children.
const max_launched = 64;
var launched: [max_launched]std.c.pid_t = @splat(0);
var launched_mu: sync.Mutex = .{};

fn reapLaunchedLocked() ?usize {
    var free: ?usize = null;
    for (&launched, 0..) |*p, i| {
        if (p.* > 0) {
            var status: c_int = 0;
            const r = std.c.waitpid(p.*, &status, 1); // WNOHANG
            if (r == p.* or r < 0) p.* = 0;
        }
        if (p.* == 0 and free == null) free = i;
    }
    return free;
}

/// Reap exited applications started by openApp (called on every launch; cheap and non-blocking).
pub fn reapLaunched() void {
    launched_mu.lock();
    defer launched_mu.unlock();
    _ = reapLaunchedLocked();
}

/// Launch a registered Linux desktop GUI application from the explicit allowlist (never arbitrary PATH commands).
pub fn openApp(name: []const u8, _: u64) bool {
    const prog = resolveAllowedDesktopApp(name) orelse return false;
    launched_mu.lock();
    defer launched_mu.unlock();
    const slot = reapLaunchedLocked() orelse return false;
    const argv = [_:null]?[*:0]const u8{ prog, null };
    var pid: std.c.pid_t = 0;
    if (posix_spawnp(&pid, prog, null, null, &argv, environ) != 0) return false;
    launched[slot] = pid;
    return true;
}

test "launch allowlist resolves aliases and refuses arbitrary commands" {
    try std.testing.expectEqualStrings("galculator", std.mem.span(resolveAllowedDesktopApp(" Calculator ").?));
    try std.testing.expectEqualStrings("mousepad", std.mem.span(resolveAllowedDesktopApp("editor").?));
    try std.testing.expect(resolveAllowedDesktopApp("sh") == null);
    try std.testing.expect(resolveAllowedDesktopApp("/usr/bin/galculator") == null);
    try std.testing.expect(resolveAllowedDesktopApp("galculator --help") == null);
    try std.testing.expect(resolveAllowedDesktopApp("") == null);
}

pub const Mic = struct {
    level: std.atomic.Value(u32) = .init(0),
    pub fn init(_: std.mem.Allocator, _: u32) !Mic {
        return .{};
    }
    pub fn start(_: *Mic) !void {
        return error.Unsupported;
    }
    pub fn stop(_: *Mic) void {}
    pub fn write(_: *Mic, _: []const u8) void {}
    pub fn read(_: *Mic, _: []u8) usize {
        return 0;
    }
};

// ------------------------------------------------------------------------------------------------ unit tests

test "linux keymap covers all portable key codes" {
    const testing = std.testing;
    try testing.expectEqual(@as(u32, 'a'), macCodeToKeysym(0x00));
    try testing.expectEqual(@as(u32, 's'), macCodeToKeysym(0x01));
    try testing.expectEqual(@as(u32, 'c'), macCodeToKeysym(0x08));
    try testing.expectEqual(@as(u32, 'v'), macCodeToKeysym(0x09));
    try testing.expectEqual(@as(u32, 'z'), macCodeToKeysym(0x06));
    try testing.expectEqual(@as(u32, '0'), macCodeToKeysym(0x1D));
    try testing.expectEqual(@as(u32, '9'), macCodeToKeysym(0x19));
    try testing.expectEqual(@as(u32, 0xFF0D), macCodeToKeysym(0x24)); // Return
    try testing.expectEqual(@as(u32, 0xFF50), macCodeToKeysym(0x73)); // Home
    try testing.expectEqual(@as(u32, 0xFF57), macCodeToKeysym(0x77)); // End
    try testing.expectEqual(@as(u32, 0xFF55), macCodeToKeysym(0x74)); // PageUp
    try testing.expectEqual(@as(u32, 0xFF56), macCodeToKeysym(0x79)); // PageDown
    try testing.expectEqual(@as(u32, 0xFFFF), macCodeToKeysym(0x75)); // ForwardDelete
    try testing.expectEqual(@as(u32, 0xFFBE), macCodeToKeysym(0x7A)); // F1
    try testing.expectEqual(@as(u32, 0xFFC9), macCodeToKeysym(0x6F)); // F12
    try testing.expectEqual(@as(u32, '!'), asciiToKeysym('!'));
    try testing.expectEqual(@as(u32, '@'), asciiToKeysym('@'));
}

test "zlib PNG encoder compresses UI frame far smaller than raw pixels" {
    const testing = std.testing;
    const w: u32 = 320;
    const h: u32 = 240;
    const bgra = try testing.allocator.alloc(u8, w * h * 4);
    defer testing.allocator.free(bgra);
    @memset(bgra, 0xE8);
    // Draw a dark button box in the center
    var y: u32 = 80;
    while (y < 140) : (y += 1) {
        @memset(bgra[(y * w + 100) * 4 .. (y * w + 220) * 4], 0x30);
    }
    const scratch = try testing.allocator.alloc(u8, (1 + w * 3) * h);
    defer testing.allocator.free(scratch);
    const out = try testing.allocator.alloc(u8, 256 * 1024);
    defer testing.allocator.free(out);
    const n = odl_encode_png_bgra(bgra.ptr, w * 4, w, h, scratch.ptr, scratch.len, out.ptr, out.len);
    try testing.expect(n > 64);
    try testing.expect(n < 4096); // >50x compression vs 230 KB uncompressed RGB!
    try testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", out[0..8]);
}

test {
    _ = overlay_x11;
    _ = echo;
}
