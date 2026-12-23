//! Agent cursor sprite rasterizer (pure, no I/O, caller-owned buffers).
//!
//! Renders a small fixed set of anti-aliased frames once at overlay start-up: a rounded pointer arrow with a
//! gradient body, a light outline and a dark rim for contrast on any background, a soft drop shadow when the
//! display composites alpha, a click ripple, and a blocked tint. The overlay then only switches between
//! server-side frames and moves its window, so steady-state animation uploads no pixels.
const std = @import("std");
const abi = @import("moonwake").abi;

/// Logical sprite side and hotspot (the arrow tip) in unscaled pixels.
pub const base_side: u32 = 52;
pub const base_hot: u32 = 20;
pub const max_scale: u32 = 3;
pub const pulse_frames: u32 = 8;

pub const frame_normal: u32 = 0;
pub const frame_pulse_first: u32 = 1;
pub const frame_blocked: u32 = frame_pulse_first + pulse_frames;
pub const frame_count: u32 = frame_blocked + 1;

pub const Mode = enum { argb, opaque_shape };

pub const Geometry = struct {
    scale: u32,
    side: u32,
    hot: u32,

    pub fn init(scale: u32) Geometry {
        const s = std.math.clamp(scale, 1, max_scale);
        return .{ .scale = s, .side = base_side * s, .hot = base_hot * s };
    }
    pub fn pixelsPerFrame(g: Geometry) usize {
        return @as(usize, g.side) * g.side;
    }
    /// Bytes per frame of the X bitmap mask (LSB-first bits, rows padded to whole bytes).
    pub fn maskStride(g: Geometry) usize {
        return (@as(usize, g.side) + 7) / 8;
    }
    pub fn maskBytesPerFrame(g: Geometry) usize {
        return g.maskStride() * g.side;
    }
};

/// Integer UI scale from the display density: 1 up to 143 dpi, 2 up to 239 dpi, 3 above.
pub fn scaleForDpi(dpi: u32) u32 {
    if (dpi >= 240) return 3;
    if (dpi >= 144) return 2;
    return 1;
}

/// Frame to present for a cursor state; click pulse is quantized to `pulse_frames` steps.
pub fn frameFor(interaction: u32, click_pulse: u32) u32 {
    if (interaction == abi.CursorInteraction.blocked) return frame_blocked;
    if (click_pulse == 0) return frame_normal;
    const p = @min(click_pulse, 10000);
    const step: u32 = @min(((10000 - p) * pulse_frames) / 10000, pulse_frames - 1);
    return frame_pulse_first + step;
}

/// Whether an overlay should act on `cs`. Untargeted keys have no pointer position, so the cursor stays where
/// it was (on X11, moving it would also create damage that could verify the key itself). Hiding always applies.
pub fn drawable(cs: *const abi.CursorState) bool {
    return cs.visible == 0 or (cs.target_rect.w > 0 and cs.target_rect.h > 0);
}

test "untargeted keys leave the overlay still, cancellation still hides it" {
    var cs: abi.CursorState = .{ .visible = 1, .interaction = abi.CursorInteraction.typing };
    try testing.expect(!drawable(&cs));
    cs.interaction = abi.CursorInteraction.hovering;
    try testing.expect(!drawable(&cs));
    cs.visible = 0;
    try testing.expect(drawable(&cs));
    cs.visible = 1;
    cs.target_rect = .{ .x = 0, .y = 0, .w = 10, .h = 10 };
    try testing.expect(drawable(&cs));
}

const V2 = [2]f32;

/// Pointer outline relative to the tip, in logical pixels.
const arrow = [_]V2{
    .{ 0.0, 0.0 },  .{ 0.0, 17.0 }, .{ 4.2, 13.3 },  .{ 7.0, 19.6 },
    .{ 9.8, 18.4 }, .{ 7.0, 12.2 }, .{ 12.4, 12.2 },
};
const arrow_height: f32 = 19.6;
const corner_radius: f32 = 1.1;
const outline_px: f32 = 1.7;
const rim_px: f32 = 1.0;

const Rgb = [3]f32;
const Palette = struct { top: Rgb, bottom: Rgb, ripple: Rgb };
const agent_palette: Palette = .{ .top = rgb(0x9b6bff), .bottom = rgb(0x3d7bff), .ripple = rgb(0x6d74ff) };
const blocked_palette: Palette = .{ .top = rgb(0xff7a7a), .bottom = rgb(0xd92d3a), .ripple = rgb(0xe5484d) };
const outline_color = rgb(0xffffff);
const rim_color = rgb(0x1b1d2a);
const shadow_color = rgb(0x000000);

fn rgb(comptime hex: u24) Rgb {
    return .{
        @as(f32, @floatFromInt((hex >> 16) & 0xff)) / 255.0,
        @as(f32, @floatFromInt((hex >> 8) & 0xff)) / 255.0,
        @as(f32, @floatFromInt(hex & 0xff)) / 255.0,
    };
}

/// Signed distance to the arrow polygon (negative inside).
fn arrowSdf(p: V2) f32 {
    var d: f32 = dot(sub(p, arrow[0]), sub(p, arrow[0]));
    var s: f32 = 1.0;
    var j: usize = arrow.len - 1;
    for (arrow, 0..) |vi, i| {
        const vj = arrow[j];
        const e = sub(vj, vi);
        const w = sub(p, vi);
        const t = std.math.clamp(dot(w, e) / dot(e, e), 0.0, 1.0);
        const b = sub(w, .{ e[0] * t, e[1] * t });
        d = @min(d, dot(b, b));
        const c0 = p[1] >= vi[1];
        const c1 = p[1] < vj[1];
        const c2 = e[0] * w[1] > e[1] * w[0];
        if ((c0 and c1 and c2) or (!c0 and !c1 and !c2)) s = -s;
        j = i;
    }
    return s * @sqrt(d);
}

fn sub(a: V2, b: V2) V2 {
    return .{ a[0] - b[0], a[1] - b[1] };
}
fn dot(a: V2, b: V2) f32 {
    return a[0] * b[0] + a[1] * b[1];
}
/// Pixel coverage of an edge at signed distance `d` (one-pixel analytic anti-aliasing).
fn cover(d: f32, px: f32) f32 {
    return std.math.clamp(0.5 - d / px, 0.0, 1.0);
}
fn smooth(e0: f32, e1: f32, x: f32) f32 {
    const t = std.math.clamp((x - e0) / (e1 - e0), 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}

const Acc = struct {
    c: [3]f32 = .{ 0, 0, 0 },
    a: f32 = 0,
    /// Premultiplied source-over.
    fn over(acc: *Acc, color: Rgb, alpha: f32) void {
        if (alpha <= 0) return;
        const k = 1.0 - alpha;
        for (0..3) |i| acc.c[i] = color[i] * alpha + acc.c[i] * k;
        acc.a = alpha + acc.a * k;
    }
};

const FrameSpec = struct { palette: Palette, press: f32, ripple: ?f32 };

fn specFor(frame: u32) FrameSpec {
    if (frame == frame_blocked) return .{ .palette = blocked_palette, .press = 1.0, .ripple = null };
    if (frame >= frame_pulse_first and frame < frame_blocked) {
        const t = @as(f32, @floatFromInt(frame - frame_pulse_first + 1)) / @as(f32, @floatFromInt(pulse_frames));
        const inv = 1.0 - t;
        return .{ .palette = agent_palette, .press = 1.0 - 0.14 * inv * inv, .ripple = t };
    }
    return .{ .palette = agent_palette, .press = 1.0, .ripple = null };
}

/// Shade one logical point (relative to the tip). `px` is the size of one device pixel in logical units.
fn shade(p: V2, spec: FrameSpec, mode: Mode, px: f32) Acc {
    var acc: Acc = .{};
    const argb = mode == .argb;
    if (spec.ripple) |t| {
        const inv = 1.0 - t;
        const ease = 1.0 - inv * inv * inv;
        const radius = 5.0 + 12.5 * ease;
        const r = @sqrt(dot(p, p));
        const width = 0.9 + 2.1 * inv;
        const ring = cover(@abs(r - radius) - width * 0.5, px);
        if (argb) {
            acc.over(spec.palette.ripple, 0.20 * inv * cover(r - radius, px));
            acc.over(spec.palette.ripple, 0.95 * std.math.pow(f32, inv, 1.3) * ring);
        } else if (t < 1.0) {
            acc.over(spec.palette.ripple, ring);
        }
    }
    // Press feedback scales the arrow about its tip.
    const q: V2 = .{ p[0] / spec.press, p[1] / spec.press };
    const body = arrowSdf(q) * spec.press - corner_radius;
    if (argb) {
        const sp: V2 = .{ (p[0] - 1.1) / spec.press, (p[1] - 2.0) / spec.press };
        const sd = arrowSdf(sp) * spec.press - corner_radius - outline_px;
        acc.over(shadow_color, 0.34 * (1.0 - smooth(-1.5, 3.2, sd)));
    }
    acc.over(rim_color, (if (argb) @as(f32, 0.55) else 1.0) * cover(body - outline_px - rim_px, px));
    acc.over(outline_color, cover(body - outline_px, px));
    const g = std.math.clamp(q[1] / arrow_height, 0.0, 1.0);
    var fill: Rgb = undefined;
    for (0..3) |i| fill[i] = spec.palette.top[i] + (spec.palette.bottom[i] - spec.palette.top[i]) * g;
    acc.over(fill, cover(body, px));
    // Thin inner sheen along the upper-left edges gives the body depth without blur.
    const sheen = cover(@abs(body + 1.0) - 0.45, px) * (1.0 - g) * 0.28;
    acc.over(outline_color, sheen * cover(body, px));
    return acc;
}

pub const RenderError = error{BufferTooSmall};

/// Render all frames. `pixels` receives premultiplied 0xAARRGGBB (argb) or 0xFFRRGGBB/0 (opaque_shape);
/// `masks` receives one LSB-first bitmap per frame marking pixels that belong to the window shape.
pub fn renderAll(g: Geometry, mode: Mode, pixels: []u32, masks: []u8) RenderError!void {
    const ppf = g.pixelsPerFrame();
    const mpf = g.maskBytesPerFrame();
    if (pixels.len < ppf * frame_count or masks.len < mpf * frame_count) return error.BufferTooSmall;
    @memset(masks[0 .. mpf * frame_count], 0);
    const scale: f32 = @floatFromInt(g.scale);
    const px = 1.0 / scale;
    const hot: f32 = @floatFromInt(base_hot);
    for (0..frame_count) |fi| {
        const spec = specFor(@intCast(fi));
        const out = pixels[fi * ppf ..][0..ppf];
        const mask = masks[fi * mpf ..][0..mpf];
        for (0..g.side) |y| {
            for (0..g.side) |x| {
                const p: V2 = .{
                    (@as(f32, @floatFromInt(x)) + 0.5) * px - hot,
                    (@as(f32, @floatFromInt(y)) + 0.5) * px - hot,
                };
                const acc = shade(p, spec, mode, px);
                const keep = switch (mode) {
                    .argb => acc.a >= 1.0 / 255.0,
                    .opaque_shape => acc.a >= 0.5,
                };
                out[y * g.side + x] = if (!keep) 0 else switch (mode) {
                    .argb => pack(acc.a, acc.c),
                    .opaque_shape => pack(1.0, .{ acc.c[0] / acc.a, acc.c[1] / acc.a, acc.c[2] / acc.a }),
                };
                if (keep) mask[y * g.maskStride() + x / 8] |= @as(u8, 1) << @intCast(x % 8);
            }
        }
    }
}

fn pack(a: f32, c: [3]f32) u32 {
    const A: u32 = channel(a);
    return (A << 24) | (@as(u32, channel(c[0])) << 16) | (@as(u32, channel(c[1])) << 8) | channel(c[2]);
}
fn channel(v: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(v, 0.0, 1.0) * 255.0));
}

const testing = std.testing;

test "frame selection covers states and quantizes the click pulse" {
    try testing.expectEqual(frame_normal, frameFor(abi.CursorInteraction.hovering, 0));
    try testing.expectEqual(frame_blocked, frameFor(abi.CursorInteraction.blocked, 5000));
    try testing.expectEqual(frame_pulse_first, frameFor(abi.CursorInteraction.clicking, 10000));
    try testing.expectEqual(frame_pulse_first + pulse_frames - 1, frameFor(abi.CursorInteraction.clicking, 1));
    try testing.expectEqual(frame_pulse_first, frameFor(abi.CursorInteraction.clicking, 0xffff_ffff));
    try testing.expectEqual(@as(u32, 1), scaleForDpi(96));
    try testing.expectEqual(@as(u32, 2), scaleForDpi(192));
    try testing.expectEqual(max_scale, Geometry.init(99).scale);
}

test "sprite is shaped, not square: tip opaque, corners empty, mask matches pixels" {
    const g = Geometry.init(1);
    var pixels: [base_side * base_side * frame_count]u32 = undefined;
    var masks: [((base_side + 7) / 8) * base_side * frame_count]u8 = undefined;
    for ([_]Mode{ .argb, .opaque_shape }) |mode| {
        try renderAll(g, mode, &pixels, &masks);
        const f0 = pixels[0..g.pixelsPerFrame()];
        // Inside the body just below the tip: opaque gradient colour (blue channel dominant).
        const body = f0[(base_hot + 8) * base_side + base_hot + 2];
        try testing.expectEqual(@as(u32, 0xff), body >> 24);
        try testing.expect((body & 0xff) > ((body >> 8) & 0xff));
        // Far corners stay transparent and out of the window shape.
        for ([_]usize{ 0, base_side - 1, (base_side - 1) * base_side }) |i| {
            try testing.expectEqual(@as(u32, 0), f0[i]);
            try testing.expectEqual(@as(u8, 0), masks[(i / base_side) * g.maskStride() + (i % base_side) / 8] & (@as(u8, 1) << @intCast(i % 8)));
        }
        var shaped: usize = 0;
        for (f0) |v| shaped += @intFromBool(v != 0);
        try testing.expect(shaped > 150 and shaped < f0.len / 2);
    }
    // Click frames draw a ripple left of the tip where the idle frame is empty.
    try renderAll(g, .argb, &pixels, &masks);
    const ring_px = base_hot * base_side + base_hot - 8;
    try testing.expectEqual(@as(u32, 0), pixels[ring_px]);
    try testing.expect(pixels[g.pixelsPerFrame() * frame_pulse_first + ring_px] != 0);
}

test "render rejects undersized buffers" {
    var small: [4]u32 = undefined;
    var m: [4]u8 = undefined;
    try testing.expectError(error.BufferTooSmall, renderAll(Geometry.init(1), .argb, &small, &m));
}
