//! Pure geometry of the floating bar in points. Coordinates have a top-left origin (y grows downward) so the
//! header row keeps its place when the body grows below it; `flip` converts to AppKit's bottom-left origin.
const std = @import("std");

pub const width: f64 = 428;
pub const row_h: f64 = 56;
pub const ctl: f64 = 32;
pub const inset: f64 = 12;
pub const gap: f64 = 4;
pub const glyph_w: f64 = 32;
pub const radius: f64 = 28;
pub const top_gap: f64 = 24;
pub const body_pad: f64 = 12;
pub const line_h: f64 = 16;
pub const section_gap: f64 = 8;
/// Narrowest text column the header may be squeezed to by its controls.
pub const content_min: f64 = 120;
/// Tallest the bar grows before the body scrolls its text instead (activity is already bounded to 6 lines).
pub const max_height: f64 = 420;

pub const Rect = struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,

    pub fn right(r: Rect) f64 {
        return r.x + r.w;
    }
    pub fn bottom(r: Rect) f64 {
        return r.y + r.h;
    }
    pub fn overlaps(a: Rect, b: Rect) bool {
        return a.x < b.right() and b.x < a.right() and a.y < b.bottom() and b.y < a.bottom();
    }
};

/// Which header controls exist. Slots fill from the right edge in the order: stop, dismiss, pause or resume,
/// action, microphone or send, activity disclosure, waveform. Stop is always the rightmost slot when present.
pub const Controls = struct {
    stop: bool = false,
    dismiss: bool = false,
    pause: bool = false,
    action: bool = false,
    mic: bool = false,
    disclosure: bool = false,
    wave: bool = false,
    /// Measured width of the text `action` button (New, Edit, and their translations).
    action_w: f64 = 56,
};

pub const Header = struct {
    glyph: Rect,
    content: Rect,
    stop: Rect,
    dismiss: Rect,
    pause: Rect,
    action: Rect,
    mic: Rect,
    disclosure: Rect,
    wave: Rect,
};

const wave_w: f64 = 44;
const wave_h: f64 = 20;
const none: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
const ctl_y: f64 = (row_h - ctl) * 0.5;

pub fn header(c: Controls) Header {
    var h: Header = .{ .glyph = .{ .x = inset, .y = ctl_y, .w = glyph_w, .h = ctl }, .content = none, .stop = none, .dismiss = none, .pause = none, .action = none, .mic = none, .disclosure = none, .wave = none };
    var x: f64 = width - inset;
    if (c.stop) h.stop = take(&x, ctl, ctl);
    if (c.dismiss) h.dismiss = take(&x, ctl, ctl);
    if (c.pause) h.pause = take(&x, ctl, ctl);
    if (c.action) h.action = take(&x, c.action_w, ctl);
    if (c.mic) h.mic = take(&x, ctl, ctl);
    if (c.disclosure) h.disclosure = take(&x, ctl, ctl);
    if (c.wave) {
        x -= wave_w;
        h.wave = .{ .x = x, .y = (row_h - wave_h) * 0.5, .w = wave_w, .h = wave_h };
        x -= gap;
    }
    const cx = inset + glyph_w + gap;
    h.content = .{ .x = cx, .y = 0, .w = @max(0, x - cx), .h = row_h };
    return h;
}

fn take(x: *f64, w: f64, h: f64) Rect {
    x.* -= w;
    const r: Rect = .{ .x = x.*, .y = (row_h - h) * 0.5, .w = w, .h = h };
    x.* -= gap;
    return r;
}

/// What the body below the header must hold. Heights of wrapped text are measured by the caller.
pub const BodyIn = struct {
    text_h: f64 = 0,
    /// The original instruction block (header plus text), kept apart from the execution history below it.
    request_h: f64 = 0,
    activity_h: f64 = 0,
    input: bool = false,
    buttons: bool = false,
    deny_w: f64 = 80,
    allow_w: f64 = 80,
};

pub const Body = struct {
    /// Total window height.
    height: f64,
    rule: Rect,
    text: Rect,
    request_head: Rect,
    request: Rect,
    activity_head: Rect,
    activity: Rect,
    input: Rect,
    deny: Rect,
    allow: Rect,
};

/// The body column aligns with the header's text column.
pub const body_x: f64 = inset + glyph_w + gap;
pub const body_w: f64 = width - body_x - inset;

pub fn body(b: BodyIn) Body {
    var out: Body = .{ .height = row_h, .rule = none, .text = none, .request_head = none, .request = none, .activity_head = none, .activity = none, .input = none, .deny = none, .allow = none };
    const any = b.text_h > 0 or b.request_h > 0 or b.activity_h > 0 or b.input or b.buttons;
    if (!any) return out;
    out.rule = .{ .x = inset, .y = row_h, .w = width - 2 * inset, .h = 1 };
    var y: f64 = row_h + body_pad;
    if (b.text_h > 0) {
        out.text = .{ .x = body_x, .y = y, .w = body_w, .h = b.text_h };
        y += b.text_h + section_gap;
    }
    if (b.request_h > 0) {
        out.request_head = .{ .x = body_x, .y = y, .w = body_w, .h = line_h };
        y += line_h + 2;
        out.request = .{ .x = body_x, .y = y, .w = body_w, .h = b.request_h };
        y += b.request_h + section_gap + 2;
    }
    if (b.activity_h > 0) {
        out.activity_head = .{ .x = body_x, .y = y, .w = body_w, .h = line_h };
        y += line_h + 2;
        // The timeline spans the glyph column too: its symbols sit under the header glyph, its text under the header text.
        out.activity = .{ .x = inset, .y = y, .w = width - 2 * inset, .h = b.activity_h };
        y += b.activity_h + section_gap;
    }
    if (b.input) {
        out.input = .{ .x = body_x, .y = y, .w = body_w, .h = ctl };
        y += ctl + section_gap;
    }
    if (b.buttons) {
        const bw = width - inset;
        out.allow = .{ .x = bw - b.allow_w, .y = y, .w = b.allow_w, .h = ctl };
        out.deny = .{ .x = out.allow.x - gap * 2 - b.deny_w, .y = y, .w = b.deny_w, .h = ctl };
        y += ctl + section_gap;
    }
    out.height = @min(max_height, y - section_gap + body_pad);
    return out;
}

/// `r` in AppKit coordinates inside a window `total_h` tall.
pub fn flip(total_h: f64, r: Rect) Rect {
    return .{ .x = r.x, .y = total_h - r.y - r.h, .w = r.w, .h = r.h };
}

const all: Controls = .{ .stop = true, .dismiss = true, .pause = true, .action = true, .mic = true, .disclosure = true, .wave = true, .action_w = 88 };

test "layout: header slots never overlap and the text column stays usable for the combinations shown" {
    var mask: u8 = 0;
    while (mask < 128) : (mask += 1) {
        const c: Controls = .{
            .stop = mask & 1 != 0,
            .dismiss = mask & 2 != 0,
            .pause = mask & 4 != 0,
            .action = mask & 8 != 0,
            .mic = mask & 16 != 0,
            .disclosure = mask & 32 != 0,
            .wave = mask & 64 != 0,
            .action_w = 88,
        };
        const h = header(c);
        const rects = [_]Rect{ h.glyph, h.stop, h.dismiss, h.pause, h.action, h.mic, h.disclosure, h.wave };
        for (rects, 0..) |a, i| {
            if (a.w == 0) continue;
            try std.testing.expect(a.x >= 0 and a.right() <= width);
            try std.testing.expect(a.y >= 0 and a.bottom() <= row_h);
            for (rects[i + 1 ..]) |b| {
                if (b.w == 0) continue;
                try std.testing.expect(!a.overlaps(b));
            }
        }
        if (c.stop) try std.testing.expectEqual(width - inset, h.stop.right());
    }
    // Combinations the bar really shows keep a readable text column.
    const real = [_]Controls{
        .{ .stop = true, .pause = true, .mic = true, .disclosure = true, .wave = true },
        .{ .dismiss = true, .action = true, .mic = true, .disclosure = true, .action_w = 120 },
        .{ .mic = true, .wave = true },
    };
    for (real) |c| try std.testing.expect(header(c).content.w >= content_min);
}

test "layout: controls are at least 32 pt and stop never moves when others come and go" {
    const h = header(all);
    for ([_]Rect{ h.stop, h.dismiss, h.pause, h.mic, h.disclosure }) |r| {
        try std.testing.expect(r.w >= 32 and r.h >= 32);
    }
    const stop_only = header(.{ .stop = true });
    try std.testing.expectEqual(stop_only.stop.x, h.stop.x);
    try std.testing.expectEqual(stop_only.stop.y, h.stop.y);
}

test "layout: the body grows downward and leaves the header row untouched" {
    const compact = body(.{});
    try std.testing.expectEqual(row_h, compact.height);
    const open = body(.{ .text_h = 48, .request_h = 32, .activity_h = 80, .input = true, .buttons = true });
    try std.testing.expect(open.height > compact.height);
    try std.testing.expect(open.rule.y == row_h);
    // Sections are stacked top to bottom without overlap and stay inside the window.
    const parts = [_]Rect{ open.text, open.request_head, open.request, open.activity_head, open.activity, open.input, open.allow };
    for (parts, 0..) |a, i| {
        try std.testing.expect(a.bottom() <= open.height);
        for (parts[i + 1 ..]) |b| try std.testing.expect(!a.overlaps(b));
    }
    try std.testing.expect(!open.deny.overlaps(open.allow));
    try std.testing.expect(open.allow.right() <= width - inset + 1e-9);
}

test "layout: height is bounded and flipping preserves the top edge" {
    try std.testing.expectEqual(max_height, body(.{ .text_h = 2000, .buttons = true }).height);
    const r: Rect = .{ .x = 5, .y = 10, .w = 20, .h = 32 };
    const f = flip(100, r);
    try std.testing.expectEqual(@as(f64, 58), f.y);
    // The same top-left rect keeps its distance from the top for any window height.
    try std.testing.expectEqual(@as(f64, 10), 100 - flip(100, r).y - r.h);
    try std.testing.expectEqual(@as(f64, 10), 250 - flip(250, r).y - r.h);
}
