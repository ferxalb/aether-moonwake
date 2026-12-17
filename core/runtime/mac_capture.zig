//! macOS display geometry and capture: CoreGraphics display capture scaled to model space, ImageIO encoding.
const std = @import("std");
const moonwake = @import("moonwake");
const cf = @import("cf.zig");
const sync = @import("sync.zig");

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

    pub fn updateOverlay(_: *Capturer, _: *const moonwake.abi.CursorState) void {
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

