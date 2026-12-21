//! Linux capture, damage monitor and synthetic input over the X11 shims.
const std = @import("std");
const moonwake = @import("moonwake");
const sync = @import("sync.zig");
const overlay_x11 = @import("linux_overlay.zig");
const pal_abi = @import("pal_abi.zig");
const OdlRect = pal_abi.OdlRect;
const OdlWinInfo = pal_abi.OdlWinInfo;
const OdlAxNode = pal_abi.OdlAxNode;
const OdlAxWin = pal_abi.OdlAxWin;
const hub_linux = @import("linux.zig");

const echo = hub_linux.echo;
const OdlX11 = hub_linux.OdlX11;
const OdlX11Mon = hub_linux.OdlX11Mon;
const odl_x11_open = hub_linux.odl_x11_open;
const odl_x11_close = hub_linux.odl_x11_close;
const odl_capture_bgra = hub_linux.odl_capture_bgra;
const odl_capture_region_bgra = hub_linux.odl_capture_region_bgra;
const odl_capture_window_bgra = hub_linux.odl_capture_window_bgra;
const odl_encode_png_bgra = hub_linux.odl_encode_png_bgra;
const odl_list_windows = hub_linux.odl_list_windows;
const odl_bg_click = hub_linux.odl_bg_click;
const odl_bg_scroll = hub_linux.odl_bg_scroll;
const odl_bg_key = hub_linux.odl_bg_key;
const odl_fg_move = hub_linux.odl_fg_move;
const odl_fg_click = hub_linux.odl_fg_click;
const odl_fg_scroll = hub_linux.odl_fg_scroll;
const odl_fg_key = hub_linux.odl_fg_key;
const odl_mon_open = hub_linux.odl_mon_open;
const odl_mon_wake = hub_linux.odl_mon_wake;
const odl_mon_close = hub_linux.odl_mon_close;
const odl_mon_poll = hub_linux.odl_mon_poll;
const Point = hub_linux.Point;
const Display = hub_linux.Display;
const overlayEnabled = hub_linux.overlayEnabled;
const noteEcho = hub_linux.noteEcho;
const textTypeable = hub_linux.textTypeable;
const asciiToKeysym = hub_linux.asciiToKeysym;
const macCodeToKeysym = hub_linux.macCodeToKeysym;

pub const Capturer = struct {
    display: Display,
    x11: ?*OdlX11 = null,
    overlay: overlay_x11.Overlay = .{},
    bufs: [2][]align(64) u8,
    /// scratch copy for redacted encoding (the frames used for local pixel checks stay intact)
    redact_buf: []align(64) u8,
    png_scratch: []u8,
    /// always false: X11 capture has no "no new frame" signal (XDamage drives change detection instead)
    unchanged: bool = false,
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
        errdefer gpa.free(b1);
        const red = try gpa.alignedAlloc(u8, .@"64", frame_len);
        @memset(b0, 0);
        @memset(b1, 0);
        const x11 = odl_x11_open(enable_overlay);
        return .{
            .display = display,
            .x11 = x11,
            .overlay = if (enable_overlay != 0 and x11 != null) overlay_x11.Overlay.init(gpa, x11.?) else .{},
            .bufs = .{ b0, b1 },
            .redact_buf = red,
            .png_scratch = png_scratch,
            .stride = stride,
        };
    }

    /// Releases the frame buffers and the X11 connection. Call only after the capture worker has been joined.
    pub fn deinit(c: *Capturer, gpa: std.mem.Allocator) void {
        if (c.x11) |x| odl_x11_close(x);
        c.x11 = null;
        gpa.free(c.bufs[0]);
        gpa.free(c.bufs[1]);
        gpa.free(c.redact_buf);
        gpa.free(c.png_scratch);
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
        const px = std.math.mul(usize, dw, dh) catch return null;
        const bytes = std.math.mul(usize, px, 4) catch return null;
        if (bytes > dst.len) return null;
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
        const px = std.math.mul(usize, max_w, max_h) catch return null;
        const bytes = std.math.mul(usize, px, 4) catch return null;
        if (bytes > dst.len) return null;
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
        if (w > 120 and h > 60) {
            const bx = (version * 97) % (w - 120);
            const by = (version * 53) % (h - 60);
            var y: u32 = by;
            while (y < by + 60) : (y += 1) {
                const row = buf[y * c.stride ..][0..c.stride];
                @memset(row[bx * 4 .. (bx + 120) * 4], 0x30);
            }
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

    /// Encodes the current frame with `rects` painted opaque (core redact.zig) on a scratch copy. Without rects
    /// the frame is encoded directly, without a copy.
    pub fn encodeRedacted(c: *Capturer, fmt: Format, quality: f32, rects: []const moonwake.abi.Rect, out: []u8) ?[]u8 {
        if (rects.len == 0) return c.encode(fmt, quality, out);
        @memcpy(c.redact_buf, c.bufs[c.cur]);
        _ = moonwake.redact.apply(c.redact_buf, c.display.model_w, c.display.model_h, c.stride, rects);
        const n = odl_encode_png_bgra(c.redact_buf.ptr, c.stride, c.display.model_w, c.display.model_h, c.png_scratch.ptr, c.png_scratch.len, out.ptr, out.len);
        return if (n > 0) out[0..n] else null;
    }

    pub fn backendName(_: *const Capturer) []const u8 {
        return "x11";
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

    pub fn deinit(in: *Input) void {
        odl_x11_close(in.x11);
        in.x11 = null;
    }

    pub fn move(in: *const Input, p: Point, _: i64) void {
        noteEcho(p);
        odl_fg_move(in.x11, hub_linux.safeCoord(p.x), hub_linux.safeCoord(p.y));
    }

    pub fn click(in: *const Input, p: Point, button: u32, count: u32, _: u32, _: i64) void {
        hub_linux.noteClickEcho(p);
        odl_fg_click(in.x11, hub_linux.safeCoord(p.x), hub_linux.safeCoord(p.y), button, count);
    }

    /// What background input `window_id` can take (core action_ladder.Caps): X11 window-targeted events for every
    /// kind. Toolkits that ignore synthetic events end as unverified, and the guard then stops using the window rung.
    pub fn backgroundCaps(in: *const Input, window_id: u64) moonwake.action_ladder.Caps {
        const ok = in.x11 != null and window_id != 0;
        return .{ .bg_click = ok, .bg_scroll = ok, .bg_key = ok, .bg_type = ok };
    }

    pub fn bgClick(in: *const Input, window_id: u64, p: Point, button: u32, count: u32) bool {
        return odl_bg_click(in.x11, window_id, hub_linux.safeCoord(p.x), hub_linux.safeCoord(p.y), button, count) != 0;
    }

    pub fn bgScroll(in: *const Input, window_id: u64, p: Point, dx: i32, dy: i32) bool {
        return odl_bg_scroll(in.x11, window_id, hub_linux.safeCoord(p.x), hub_linux.safeCoord(p.y), dx, dy) != 0;
    }

    pub fn bgKey(in: *const Input, window_id: u64, code: u16, mods: u32) bool {
        const ks = macCodeToKeysym(code);
        if (ks == 0) return false;
        return odl_bg_key(in.x11, window_id, ks, mods) != 0;
    }

    pub fn bgTypeText(in: *const Input, window_id: u64, text: []const u8, alive: anytype) bool {
        // Refuse the whole text before posting anything: a partially typed string is worse than none.
        if (!textTypeable(text)) return false;
        var ok = true;
        var prev_cr = false;
        for (text) |ch| {
            if (!alive.ok()) return false;
            if (prev_cr and ch == '\n') {
                prev_cr = false;
                continue;
            }
            prev_cr = (ch == '\r');
            if (odl_bg_key(in.x11, window_id, asciiToKeysym(ch), 0) == 0) ok = false;
        }
        return ok;
    }

    pub fn drag(in: *const Input, from: Point, to: Point, _: i64, alive: anytype) bool {
        // Button1 is held for the whole drag: every point is recorded as a click echo, so the takeover monitor
        // attributes the held button to the agent. A plain pointer echo would read the press as human input.
        hub_linux.noteClickEcho(from);
        odl_fg_move(in.x11, hub_linux.safeCoord(from.x), hub_linux.safeCoord(from.y));
        if (!alive.ok()) return false; // Stop or takeover during the move: post no button input at all
        hub_linux.noteClickEcho(from);
        hub_linux.odl_fg_button(in.x11, 0, 1);
        defer hub_linux.odl_fg_button(in.x11, 0, 0);
        const steps: u32 = 8;
        var i: u32 = 1;
        while (i <= steps) : (i += 1) {
            if (!alive.ok()) return false;
            const t = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(steps));
            const p: Point = .{ .x = from.x + (to.x - from.x) * t, .y = from.y + (to.y - from.y) * t };
            hub_linux.noteClickEcho(p);
            odl_fg_move(in.x11, hub_linux.safeCoord(p.x), hub_linux.safeCoord(p.y));
            sync.sleepNs(4 * std.time.ns_per_ms);
        }
        return true;
    }

    pub fn scroll(in: *const Input, p: Point, dx: i32, dy: i32, _: i64) void {
        noteEcho(p);
        odl_fg_scroll(in.x11, hub_linux.safeCoord(p.x), hub_linux.safeCoord(p.y), dx, dy);
    }

    pub fn key(in: *const Input, code: u16, mods: u32, _: i64) void {
        const ks = macCodeToKeysym(code);
        if (ks == 0) return;
        echo.global.noteKey(sync.now());
        odl_fg_key(in.x11, ks, mods);
    }

    pub fn typeText(in: *const Input, text: []const u8, _: i64, alive: anytype) bool {
        // Nothing is typed when any character has no keysym; verification then reports the step as unverified.
        if (!textTypeable(text)) return false;
        var prev_cr = false;
        for (text) |ch| {
            if (!alive.ok()) return false;
            if (prev_cr and ch == '\n') {
                prev_cr = false;
                continue;
            }
            prev_cr = (ch == '\r');
            echo.global.noteKey(sync.now());
            odl_fg_key(in.x11, asciiToKeysym(ch), 0);
        }
        return true;
    }
};
