//! Placement of the floating bar: pure geometry in AppKit screen points (bottom-left origin), no AppKit calls.
//! The bar opens top-center, or near the pointer when it was opened for typing without a microphone, or where
//! the user last dragged it during this session (respecting their choice keeps the layout predictable).
const std = @import("std");
const cf = @import("cf.zig");

/// A user-chosen position, kept as the bar's horizontal center and top edge so width changes stay centered.
pub const Pin = struct {
    center_x: f64,
    top: f64,
};

pub const Anchor = union(enum) {
    top_center,
    pointer: cf.CGPoint,
    pinned: Pin,
};

const margin: f64 = 16;
/// Movement below this many points is treated as our own placement, not a drag.
const drag_threshold: f64 = 2;

/// The frame of a `w`×`h` window inside the visible screen area `vis`, `gap` points below its top edge for
/// the default anchor. Every result lies fully inside `vis` when it fits.
pub fn frameFor(vis: cf.CGRect, w: f64, h: f64, gap: f64, anchor: Anchor) cf.CGRect {
    const min_x = vis.origin.x + margin;
    const max_x = @max(min_x, vis.origin.x + vis.size.width - w - margin);
    const min_y = vis.origin.y + margin;
    const max_y = @max(min_y, vis.origin.y + vis.size.height - h - gap);
    var x = vis.origin.x + (vis.size.width - w) * 0.5;
    var y = vis.origin.y + vis.size.height - h - gap;
    switch (anchor) {
        .top_center => {},
        .pointer => |p| {
            x = p.x - w * 0.5;
            y = p.y - h - 12;
        },
        .pinned => |pin| {
            x = pin.center_x - w * 0.5;
            y = pin.top - h;
        },
    }
    return .{
        .origin = .{ .x = std.math.clamp(x, min_x, max_x), .y = std.math.clamp(y, min_y, max_y) },
        .size = .{ .width = w, .height = h },
    };
}

pub fn pinOf(frame: cf.CGRect) Pin {
    return .{ .center_x = frame.origin.x + frame.size.width * 0.5, .top = frame.origin.y + frame.size.height };
}

/// True when the window was moved away from where it was last placed programmatically.
pub fn dragged(current: cf.CGPoint, placed: cf.CGPoint) bool {
    return @abs(current.x - placed.x) > drag_threshold or @abs(current.y - placed.y) > drag_threshold;
}

/// Which way the callout arrow points, from the bubble toward the target.
pub const Arrow = enum {
    down_left,
    down_right,
    up_left,
    up_right,

    pub fn symbol(a: Arrow) [*:0]const u8 {
        return switch (a) {
            .down_left => "arrow.down.left",
            .down_right => "arrow.down.right",
            .up_left => "arrow.up.left",
            .up_right => "arrow.up.right",
        };
    }
};

pub const Callout = struct {
    bubble: cf.CGRect,
    arrow_box: cf.CGRect,
    arrow: Arrow,
};

/// Side of the square that holds the arrow glyph.
pub const arrow_side: f64 = 28;

/// Places a `w`×`h` bubble beside `target` with an arrow box between them whose tip touches the target.
/// Prefers above and to the right, flips to the side with room, and keeps the bubble inside `vis`.
pub fn callout(vis: cf.CGRect, target: cf.CGPoint, w: f64, h: f64) Callout {
    const max_x = vis.origin.x + vis.size.width - margin;
    const max_y = vis.origin.y + vis.size.height - margin;
    const right = target.x + arrow_side + w <= max_x;
    const above = target.y + arrow_side + h <= max_y;
    const ax = if (right) target.x + 2 else target.x - 2 - arrow_side;
    const ay = if (above) target.y + 2 else target.y - 2 - arrow_side;
    const bx = if (right) target.x + arrow_side else target.x - arrow_side - w;
    const by = if (above) target.y + arrow_side - 6 else target.y - arrow_side - h + 6;
    const min_x = vis.origin.x + margin;
    const min_y = vis.origin.y + margin;
    return .{
        .bubble = .{
            .origin = .{ .x = std.math.clamp(bx, min_x, @max(min_x, max_x - w)), .y = std.math.clamp(by, min_y, @max(min_y, max_y - h)) },
            .size = .{ .width = w, .height = h },
        },
        .arrow_box = .{ .origin = .{ .x = ax, .y = ay }, .size = .{ .width = arrow_side, .height = arrow_side } },
        .arrow = if (above) (if (right) .down_left else .down_right) else (if (right) .up_left else .up_right),
    };
}

const screen: cf.CGRect = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 1440, .height = 875 } };

test "default placement is centered under the top edge" {
    const f = frameFor(screen, 300, 80, 10, .top_center);
    try std.testing.expectEqual(@as(f64, 570), f.origin.x);
    try std.testing.expectEqual(@as(f64, 785), f.origin.y);
}

test "pointer and pinned anchors are clamped inside the visible area" {
    const corner = frameFor(screen, 300, 80, 10, .{ .pointer = .{ .x = 5, .y = 5 } });
    try std.testing.expectEqual(@as(f64, 16), corner.origin.x);
    try std.testing.expectEqual(@as(f64, 16), corner.origin.y);
    const off = frameFor(screen, 300, 80, 10, .{ .pinned = .{ .center_x = 5000, .top = 5000 } });
    try std.testing.expectEqual(@as(f64, 1440 - 300 - 16), off.origin.x);
    try std.testing.expectEqual(@as(f64, 875 - 80 - 10), off.origin.y);
}

test "a pin keeps the center when the width changes" {
    const pin = pinOf(.{ .origin = .{ .x = 100, .y = 200 }, .size = .{ .width = 300, .height = 80 } });
    const wide = frameFor(screen, 336, 80, 10, .{ .pinned = pin });
    try std.testing.expectEqual(@as(f64, 82), wide.origin.x);
    try std.testing.expectEqual(@as(f64, 200), wide.origin.y);
}

test "a window that is too large for the screen stays at the near edges" {
    const tiny: cf.CGRect = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 100, .height = 50 } };
    const f = frameFor(tiny, 300, 80, 10, .top_center);
    try std.testing.expectEqual(@as(f64, 16), f.origin.x);
    try std.testing.expectEqual(@as(f64, 16), f.origin.y);
}

test "small offsets are not drags" {
    try std.testing.expect(!dragged(.{ .x = 10, .y = 10 }, .{ .x = 11.5, .y = 9 }));
    try std.testing.expect(dragged(.{ .x = 10, .y = 10 }, .{ .x = 10, .y = 40 }));
}

test "a callout prefers above-right and flips at the screen edges" {
    const mid = callout(screen, .{ .x = 300, .y = 300 }, 452, 64);
    try std.testing.expectEqual(Arrow.down_left, mid.arrow);
    try std.testing.expectEqual(@as(f64, 328), mid.bubble.origin.x);
    try std.testing.expectEqual(@as(f64, 302), mid.arrow_box.origin.y);
    const top_right = callout(screen, .{ .x = 1400, .y = 860 }, 452, 64);
    try std.testing.expectEqual(Arrow.up_right, top_right.arrow);
    try std.testing.expect(top_right.bubble.origin.x + 452 <= 1440 - 16);
    try std.testing.expect(top_right.bubble.origin.y + 64 < 860);
}

test "a callout bubble stays inside the visible area" {
    const c = callout(screen, .{ .x = 2, .y = 2 }, 452, 64);
    try std.testing.expect(c.bubble.origin.x >= 16 and c.bubble.origin.y >= 16);
}
