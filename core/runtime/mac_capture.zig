//! macOS display geometry and capture: a ScreenCaptureKit stream scaled to model space by the system
//! (mac_sck.zig), CoreGraphics display capture as the fallback, ImageIO encoding with egress redaction.
const std = @import("std");
const moonwake = @import("moonwake");
const cf = @import("cf.zig");
const sync = @import("sync.zig");
const sck = @import("mac_sck.zig");
const cursor_feed = @import("mac_cursor_feed.zig");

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
        const pw_raw = cf.CGDisplayPixelsWide(id);
        const ph_raw = cf.CGDisplayPixelsHigh(id);
        const pw: u32 = if (pw_raw > std.math.maxInt(u32)) std.math.maxInt(u32) else @intCast(pw_raw);
        const ph: u32 = if (ph_raw > std.math.maxInt(u32)) std.math.maxInt(u32) else @intCast(ph_raw);
        // Model space: the display aspect at most max_w wide, never upscaled beyond points.
        const max_u32_f: f64 = @floatFromInt(std.math.maxInt(u32));
        const pts_w: u32 = if (std.math.isFinite(b.size.width) and b.size.width >= 2)
            @intFromFloat(@min(b.size.width, max_u32_f))
        else
            2;
        const pts_h: u32 = if (std.math.isFinite(b.size.height) and b.size.height >= 2)
            @intFromFloat(@min(b.size.height, max_u32_f))
        else
            2;
        const mw: u32 = @max(@as(u32, 2), @min(max_w, pts_w) & ~@as(u32, 1));
        const mh_f = @round(@as(f64, @floatFromInt(mw)) * @as(f64, @floatFromInt(pts_h)) / @as(f64, @floatFromInt(pts_w)));
        const mh_raw: u32 = if (std.math.isFinite(mh_f) and mh_f >= 2) @intFromFloat(@min(mh_f, max_u32_f)) else 2;
        const mh: u32 = @max(@as(u32, 2), mh_raw & ~@as(u32, 1));
        return .{ .id = id, .bounds = b, .px_w = pw, .px_h = ph, .model_w = mw, .model_h = mh };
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
    /// scratch copy for redacted encoding (the frames used for local pixel checks stay intact)
    scratch: []align(64) u8,
    scratch_ctx: cf.CGContextRef,
    /// the last `capture` found the screen unchanged (ScreenCaptureKit delivered no new frame): nothing swapped
    unchanged: bool = false,
    /// ScreenCaptureKit enabled for this capturer (MOONWAKE_CAPTURE=cg forces the CoreGraphics path)
    use_sck: bool = true,
    /// Agent cursor for the app's overlay; headless runtimes have no listener.
    cursor: cursor_feed.Feed = .{},

    pub fn init(gpa: std.mem.Allocator, display: Display) !Capturer {
        if (display.model_w == 0 or display.model_h == 0) return error.InvalidDisplay;
        const stride = try std.math.mul(u32, display.model_w, 4);
        const frame_bytes = try std.math.mul(usize, stride, display.model_h);
        const cs = cf.CGColorSpaceCreateDeviceRGB() orelse return error.ColorSpace;
        errdefer cf.CGColorSpaceRelease(cs);
        var c: Capturer = .{ .display = display, .cs = cs, .bufs = undefined, .ctxs = undefined, .stride = stride, .scratch = undefined, .scratch_ctx = undefined };
        if (std.c.getenv("MOONWAKE_CAPTURE")) |v| c.use_sck = !std.mem.eql(u8, std.mem.span(v), "cg");
        var bufs_inited: usize = 0;
        var ctxs_inited: usize = 0;
        errdefer {
            for (0..ctxs_inited) |i| cf.CGContextRelease(c.ctxs[i]);
            for (0..bufs_inited) |i| gpa.free(c.bufs[i]);
        }
        for (0..2) |i| {
            c.bufs[i] = try gpa.alignedAlloc(u8, .@"64", frame_bytes);
            bufs_inited = i + 1;
            @memset(c.bufs[i], 0);
            c.ctxs[i] = try bitmap(c.bufs[i], display, cs);
            ctxs_inited = i + 1;
            cf.CGContextSetInterpolationQuality(c.ctxs[i], cf.kCGInterpolationMedium);
        }
        c.scratch = try gpa.alignedAlloc(u8, .@"64", frame_bytes);
        errdefer gpa.free(c.scratch);
        c.scratch_ctx = try bitmap(c.scratch, display, cs);
        return c;
    }

    /// Releases the bitmap contexts, colour space and frame buffers. Call only after the capture worker has been
    /// joined. The process-wide ScreenCaptureKit stream is left to the PAL; it holds no reference to these buffers.
    pub fn deinit(c: *Capturer, gpa: std.mem.Allocator) void {
        for (0..2) |i| {
            cf.CGContextRelease(c.ctxs[i]);
            gpa.free(c.bufs[i]);
        }
        cf.CGContextRelease(c.scratch_ctx);
        gpa.free(c.scratch);
        cf.CGColorSpaceRelease(c.cs);
    }

    fn bitmap(buf: []u8, display: Display, cs: cf.CGColorSpaceRef) !cf.CGContextRef {
        return cf.CGBitmapContextCreate(buf.ptr, display.model_w, display.model_h, 8, display.model_w * 4, cs, cf.kCGImageAlphaNoneSkipFirst | cf.kCGBitmapByteOrder32Little) orelse error.BitmapContext;
    }

    pub fn current(c: *const Capturer) []const u8 {
        return c.bufs[c.cur];
    }
    pub fn previous(c: *const Capturer) []const u8 {
        return c.bufs[c.cur ^ 1];
    }

    /// Captures a new frame into the next buffer: from the ScreenCaptureKit stream when it is usable (an unchanged
    /// screen costs nothing: `unchanged` is set and no buffer is swapped), else from CoreGraphics. Without Screen
    /// Recording permission macOS returns only the desktop and menu bar; callers check `screenRecordingGranted`.
    pub fn capture(c: *Capturer) !void {
        c.unchanged = false;
        if (c.use_sck and sck.usable()) {
            const was_running = sck.running();
            if (sck.start(c.display.id, c.display.model_w, c.display.model_h)) {
                const next = c.cur ^ 1;
                // A fresh stream delivers its first frame shortly after it starts: wait for it, do not fall back.
                const wait: u64 = if (!was_running or c.frames == 0) 500 * std.time.ns_per_ms else 0;
                switch (sck.take(c.bufs[next], wait)) {
                    .new => {
                        c.have_prev = c.frames > 0;
                        c.cur = next;
                        c.frames += 1;
                        c.last_capture_ns = sync.now();
                        return;
                    },
                    .unchanged => if (c.frames > 0) {
                        c.unchanged = true;
                        c.last_capture_ns = sync.now();
                        return;
                    },
                    .failed => {},
                }
            }
        }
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
        c.unchanged = false;
        const next = c.cur ^ 1;
        const buf = c.bufs[next];
        const w = c.display.model_w;
        const h = c.display.model_h;
        @memset(buf, 0xE0);
        const box_w = @min(w, 120);
        const box_h = @min(h, 60);
        const bx = if (w > box_w) (version * 97) % (w - box_w) else 0;
        const by = if (h > box_h) (version * 53) % (h - box_h) else 0;
        var y: u32 = by;
        while (y < by + box_h) : (y += 1) {
            const row = buf[y * c.stride ..][0..c.stride];
            @memset(row[bx * 4 .. (bx + box_w) * 4], 0x30);
        }
        c.have_prev = c.frames > 0;
        c.cur = next;
        c.frames += 1;
        c.last_capture_ns = sync.now();
    }

    pub fn updateOverlay(c: *Capturer, cs: *const moonwake.abi.CursorState) void {
        c.cursor.publish(.{
            .state = cs.*,
            .at = c.display.toPoint(cs.x, cs.y),
            .to = c.display.toPoint(cs.to_x, cs.to_y),
            .primary_h = c.display.bounds.size.height,
        });
    }

    pub const Format = enum { jpeg, png };
    pub const default_mime = "image/jpeg";

    /// The capture worker has no consumer: stop the stream, so nothing is captured (and the system recording
    /// indicator goes away) until the next request.
    pub fn idle(_: *Capturer) void {
        sck.stop();
    }

    pub fn backendName(c: *const Capturer) []const u8 {
        return if (c.use_sck and sck.usable()) "screencapturekit" else "coregraphics";
    }

    /// Encodes the current frame; returns the bytes copied into `out` (null if `out` is too small). Local use
    /// only: frames that leave the process go through `encodeRedacted`.
    pub fn encode(c: *Capturer, fmt: Format, quality: f32, out: []u8) ?[]u8 {
        return encodeCtx(c.ctxs[c.cur], fmt, quality, out);
    }

    /// Encodes the current frame with `rects` painted opaque (core redact.zig) on a scratch copy. Without rects
    /// the frame is encoded directly, without a copy.
    pub fn encodeRedacted(c: *Capturer, fmt: Format, quality: f32, rects: []const moonwake.abi.Rect, out: []u8) ?[]u8 {
        if (rects.len == 0) return c.encode(fmt, quality, out);
        @memcpy(c.scratch, c.bufs[c.cur]);
        _ = moonwake.redact.apply(c.scratch, c.display.model_w, c.display.model_h, c.stride, rects);
        return encodeCtx(c.scratch_ctx, fmt, quality, out);
    }

    fn encodeCtx(ctx: cf.CGContextRef, fmt: Format, quality: f32, out: []u8) ?[]u8 {
        const img = cf.CGBitmapContextCreateImage(ctx) orelse return null;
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
