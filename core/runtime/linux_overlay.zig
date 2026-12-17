//! Agent cursor overlay for X11: renders the sprite frames once, hands them to the C shim, then maps cursor
//! state to a frame and a position. Steady-state updates move a window and never upload pixels.
const std = @import("std");
const moonwake = @import("moonwake");
const sprite = @import("cursor_sprite.zig");

extern fn odl_overlay_probe(c: *anyopaque, dpi_out: *c_int) c_int;
extern fn odl_overlay_load(c: *anyopaque, pixels: [*]const u32, masks: [*]const u8, side: u32, frames: u32, hot: i32, alpha: c_int) c_int;
extern fn odl_overlay_show(c: *anyopaque, visible: c_int, x: i32, y: i32, frame: u32) void;

pub const Overlay = struct {
    ready: bool = false,

    /// Render and upload the frames. Temporary pixel buffers are released before returning; on any failure the
    /// overlay stays off rather than showing an unshaped window.
    pub fn init(gpa: std.mem.Allocator, x11: *anyopaque) Overlay {
        var dpi: c_int = 96;
        const caps = odl_overlay_probe(x11, &dpi);
        if (caps < 0) return .{};
        const mode: sprite.Mode = if (caps & 1 != 0) .argb else .opaque_shape;
        const g = sprite.Geometry.init(sprite.scaleForDpi(@intCast(@max(dpi, 0))));
        const pixels = gpa.alloc(u32, g.pixelsPerFrame() * sprite.frame_count) catch return .{};
        defer gpa.free(pixels);
        const masks = gpa.alloc(u8, g.maskBytesPerFrame() * sprite.frame_count) catch return .{};
        defer gpa.free(masks);
        sprite.renderAll(g, mode, pixels, masks) catch return .{};
        const ok = odl_overlay_load(x11, pixels.ptr, masks.ptr, g.side, sprite.frame_count, @intCast(g.hot), @intFromBool(mode == .argb));
        return .{ .ready = ok == 1 };
    }

    pub fn show(o: *const Overlay, x11: *anyopaque, cs: *const moonwake.abi.CursorState, x: f64, y: f64) void {
        if (!o.ready or !shouldUpdate(cs)) return;
        const px: i32 = @intFromFloat(std.math.clamp(@floor(x), -1e6, 1e6));
        const py: i32 = @intFromFloat(std.math.clamp(@floor(y), -1e6, 1e6));
        odl_overlay_show(x11, @intFromBool(cs.visible != 0), px, py, sprite.frameFor(cs.interaction, cs.click_pulse));
    }
};

test {
    _ = sprite;
}

// Untargeted keys have no pointer position. Mapping or moving the overlay to
// the origin creates root XDamage that can verify the key itself. Keep the
// previous pointer in place through the following hover, but always hide on cancel.
fn shouldUpdate(cs: *const moonwake.abi.CursorState) bool {
    return cs.visible == 0 or (cs.target_rect.w > 0 and cs.target_rect.h > 0);
}

test "untargeted keys leave the X11 overlay still, cancellation still hides it" {
    var cs: moonwake.abi.CursorState = .{ .visible = 1, .interaction = moonwake.abi.CursorInteraction.typing };
    try std.testing.expect(!shouldUpdate(&cs));
    cs.interaction = moonwake.abi.CursorInteraction.hovering;
    try std.testing.expect(!shouldUpdate(&cs));
    cs.visible = 0;
    try std.testing.expect(shouldUpdate(&cs));
    cs.visible = 1;
    cs.target_rect = .{ .x = 0, .y = 0, .w = 10, .h = 10 };
    try std.testing.expect(shouldUpdate(&cs));
}
