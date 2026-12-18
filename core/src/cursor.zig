//! Independent logical agent cursor and bounded window geometry table (sans-I/O, zero allocation).
//!
//! Separates cursor state, smooth trajectory calculation, window-relative transforms and target
//! identity from both action execution and optional graphical overlay rendering.
const std = @import("std");
const abi = @import("abi.zig");
const Rect = abi.Rect;

pub const max_windows = 32;
pub const default_move_ns: u64 = 90 * abi.ns_per_ms;
pub const click_pulse_ns: u64 = 220 * abi.ns_per_ms;
pub const conflict_margin_px: i32 = 16;

pub const WindowEntry = struct {
    window_id: u64 = 0,
    pid: i32 = 0,
    flags: u32 = 0,
    bounds: Rect = .{},
    geom_ver: u64 = 0,
    ver: u64 = 0,
    live: bool = false,
};

pub const WindowTable = struct {
    entries: [max_windows]WindowEntry = @splat(.{}),
    count: u32 = 0,

    pub fn get(t: *const WindowTable, window_id: u64) ?*const WindowEntry {
        if (window_id == 0) return null;
        for (&t.entries) |*e| {
            if (e.live and e.window_id == window_id) return e;
        }
        return null;
    }

    /// Upsert window geometry/state. Returns true if geometry or visibility changed.
    pub fn upsert(t: *WindowTable, ws: abi.WindowState, seq: u64) struct { changed: bool, geom_changed: bool } {
        if (ws.window_id == 0) return .{ .changed = false, .geom_changed = false };
        if (ws.flags & abi.WindowFlag.closed != 0) {
            for (&t.entries) |*e| {
                if (e.live and e.window_id == ws.window_id) {
                    e.live = false;
                    t.count -= 1;
                    return .{ .changed = true, .geom_changed = true };
                }
            }
            return .{ .changed = false, .geom_changed = false };
        }
        var free_slot: ?usize = null;
        var oldest_slot: usize = 0;
        var oldest_ver: u64 = std.math.maxInt(u64);
        for (&t.entries, 0..) |*e, i| {
            if (e.live and e.window_id == ws.window_id) {
                const geom = e.bounds.x != ws.bounds.x or e.bounds.y != ws.bounds.y or
                    e.bounds.w != ws.bounds.w or e.bounds.h != ws.bounds.h;
                const changed = geom or e.pid != ws.pid or e.flags != ws.flags;
                if (!changed) return .{ .changed = false, .geom_changed = false };
                e.pid = ws.pid;
                e.flags = ws.flags;
                e.bounds = ws.bounds;
                e.ver = seq;
                if (geom) e.geom_ver = seq;
                return .{ .changed = true, .geom_changed = geom };
            }
            if (!e.live and free_slot == null) free_slot = i;
            if (e.live and e.ver < oldest_ver) {
                oldest_ver = e.ver;
                oldest_slot = i;
            }
        }
        const slot = free_slot orelse oldest_slot;
        const was_live = t.entries[slot].live;
        t.entries[slot] = .{
            .window_id = ws.window_id,
            .pid = ws.pid,
            .flags = ws.flags,
            .bounds = ws.bounds,
            .geom_ver = seq,
            .ver = seq,
            .live = true,
        };
        if (!was_live) t.count += 1;
        return .{ .changed = true, .geom_changed = true };
    }

    pub fn clear(t: *WindowTable) void {
        t.entries = @splat(.{});
        t.count = 0;
    }
};

pub const Cursor = struct {
    state: abi.CursorState = .{},
    click_start_ns: u64 = 0,
    dirty: bool = false,

    pub fn reset(c: *Cursor, gen: u32) void {
        c.state = .{ .gen = gen };
        c.click_start_ns = 0;
        c.dirty = true;
    }

    pub fn cancel(c: *Cursor, new_gen: u32) void {
        const was_visible = c.state.visible != 0 or c.state.interaction != abi.CursorInteraction.idle;
        c.state.gen = new_gen;
        c.state.visible = 0;
        c.state.interaction = abi.CursorInteraction.idle;
        c.state.lane = abi.ExecLane.none;
        c.state.target_id = 0;
        c.state.window_id = 0;
        c.state.target_rect = .{};
        c.state.click_pulse = 0;
        c.state.progress_bps = 10000;
        c.click_start_ns = 0;
        if (was_visible) c.dirty = true;
    }

    /// Move the logical agent cursor to (to_x, to_y) with optional target & window transform.
    pub fn moveTo(
        c: *Cursor,
        now_ns: u64,
        gen: u32,
        to_x: i32,
        to_y: i32,
        target_id: u64,
        window_id: u64,
        pid: i32,
        target_rect: Rect,
        interaction: u32,
        lane: u32,
        win_bounds: ?Rect,
        hidden_workspace: bool,
    ) void {
        const had_pos = c.state.visible != 0;
        const from_x = if (had_pos) c.state.x else to_x;
        const from_y = if (had_pos) c.state.y else to_y;
        const dx: i64 = @as(i64, to_x) - @as(i64, from_x);
        const dy: i64 = @as(i64, to_y) - @as(i64, from_y);
        const ax: u64 = @intCast(@abs(dx));
        const ay: u64 = @intCast(@abs(dy));
        const dist2: u64 = (ax *| ax) +| (ay *| ay);
        // Short hops snap quickly; longer hops animate smoothly up to default_move_ns.
        const dur: u64 = if (!had_pos or dist2 <= 16) 0 else @min(default_move_ns, 25 * abi.ns_per_ms + (std.math.sqrt(dist2) * abi.ns_per_ms) / 12);

        c.state.from_x = from_x;
        c.state.from_y = from_y;
        c.state.to_x = to_x;
        c.state.to_y = to_y;
        c.state.x = if (dur == 0) to_x else from_x;
        c.state.y = if (dur == 0) to_y else from_y;
        c.state.target_id = target_id;
        c.state.window_id = window_id;
        c.state.pid = pid;
        c.state.target_rect = target_rect;
        c.state.gen = gen;
        c.state.interaction = interaction;
        c.state.lane = lane;
        c.state.visible = if (hidden_workspace) 0 else 1;
        c.state.move_start_ns = now_ns;
        c.state.move_duration_ns = dur;
        c.state.progress_bps = if (dur == 0) 10000 else 0;

        if (interaction == abi.CursorInteraction.clicking) {
            c.click_start_ns = now_ns;
            c.state.click_pulse = 10000;
        }
        c.updateWindowCoords(win_bounds);
        c.dirty = true;
    }

    pub fn setBlocked(c: *Cursor, gen: u32) void {
        c.state.gen = gen;
        c.state.interaction = abi.CursorInteraction.blocked;
        c.dirty = true;
    }

    pub fn setIdle(c: *Cursor, gen: u32) void {
        if (c.state.interaction == abi.CursorInteraction.idle and c.state.click_pulse == 0) return;
        c.state.gen = gen;
        c.state.interaction = abi.CursorInteraction.hovering;
        c.dirty = true;
    }

    pub fn updateWindowCoords(c: *Cursor, win_bounds: ?Rect) void {
        if (win_bounds) |wb| {
            c.state.win_x = c.state.x -| wb.x;
            c.state.win_y = c.state.y -| wb.y;
        } else {
            c.state.win_x = c.state.x;
            c.state.win_y = c.state.y;
        }
    }

    /// Deterministically advance trajectory interpolation and click pulse decay.
    /// Returns next animation deadline (or maxInt if settled).
    pub fn step(c: *Cursor, now_ns: u64, win_bounds: ?Rect) u64 {
        var next_dl: u64 = std.math.maxInt(u64);
        if (c.state.visible == 0) return next_dl;

        if (c.state.move_duration_ns > 0 and c.state.progress_bps < 10000) {
            const elapsed = now_ns -| c.state.move_start_ns;
            if (elapsed >= c.state.move_duration_ns) {
                c.state.x = c.state.to_x;
                c.state.y = c.state.to_y;
                c.state.progress_bps = 10000;
                c.dirty = true;
            } else {
                // Smooth ease-out cubic: 1 - (1 - t)^3 in fixed-point basis points (0..10000).
                const t_bps: u64 = (elapsed * 10000) / c.state.move_duration_ns;
                const inv: u64 = 10000 - t_bps;
                const inv3: u64 = (inv * inv / 10000) * inv / 10000;
                const eased: u64 = 10000 - inv3;
                const nx: i32 = c.state.from_x + @as(i32, @intCast(@divTrunc((@as(i64, c.state.to_x) - @as(i64, c.state.from_x)) * @as(i64, @intCast(eased)), 10000)));
                const ny: i32 = c.state.from_y + @as(i32, @intCast(@divTrunc((@as(i64, c.state.to_y) - @as(i64, c.state.from_y)) * @as(i64, @intCast(eased)), 10000)));
                if (nx != c.state.x or ny != c.state.y or eased != c.state.progress_bps) {
                    c.state.x = nx;
                    c.state.y = ny;
                    c.state.progress_bps = @intCast(eased);
                    c.dirty = true;
                }
                next_dl = @min(next_dl, now_ns +| (16 * abi.ns_per_ms));
            }
            c.updateWindowCoords(win_bounds);
        }

        if (c.state.click_pulse > 0 and c.click_start_ns > 0) {
            const elapsed = now_ns -| c.click_start_ns;
            if (elapsed >= click_pulse_ns) {
                c.state.click_pulse = 0;
                c.click_start_ns = 0;
                c.dirty = true;
            } else {
                const rem: u32 = @intCast(((click_pulse_ns - elapsed) * 10000) / click_pulse_ns);
                if (rem != c.state.click_pulse) {
                    c.state.click_pulse = rem;
                    c.dirty = true;
                }
                next_dl = @min(next_dl, now_ns +| (16 * abi.ns_per_ms));
            }
        }
        return next_dl;
    }

    pub fn takeDirty(c: *Cursor) bool {
        if (!c.dirty) return false;
        c.dirty = false;
        return true;
    }
};

pub fn toWindowRelative(display_x: i32, display_y: i32, win: Rect) [2]i32 {
    return .{ display_x -| win.x, display_y -| win.y };
}

pub fn toDisplay(win_x: i32, win_y: i32, win: Rect) [2]i32 {
    return .{ win.x +| win_x, win.y +| win_y };
}

const testing = std.testing;

test "cursor trajectory ease-out, window-relative transform, and immediate cancel" {
    var c: Cursor = .{};
    const win: Rect = .{ .x = 100, .y = 50, .w = 800, .h = 600 };
    c.moveTo(1000 * abi.ns_per_ms, 1, 120, 80, 10, 99, 42, .{ .x = 110, .y = 70, .w = 40, .h = 20 }, abi.CursorInteraction.hovering, abi.ExecLane.background_semantic, win, false);
    try testing.expectEqual(@as(i32, 120), c.state.x);
    try testing.expectEqual(@as(i32, 20), c.state.win_x);
    try testing.expectEqual(@as(i32, 30), c.state.win_y);
    try testing.expect(c.takeDirty());

    // Move to a distant point -> animates smoothly
    c.moveTo(1010 * abi.ns_per_ms, 1, 520, 480, 11, 99, 42, .{ .x = 500, .y = 460, .w = 40, .h = 40 }, abi.CursorInteraction.clicking, abi.ExecLane.background_window, win, false);
    try testing.expect(c.state.move_duration_ns > 0);
    try testing.expectEqual(@as(u32, 10000), c.state.click_pulse);
    const dl = c.step(1030 * abi.ns_per_ms, win);
    try testing.expect(dl < std.math.maxInt(u64));
    try testing.expect(c.state.x > 120 and c.state.x < 520);
    try testing.expect(c.state.y > 80 and c.state.y < 480);

    // After duration completes, arrives at destination and click pulse finishes
    _ = c.step(1300 * abi.ns_per_ms, win);
    try testing.expectEqual(@as(i32, 520), c.state.x);
    try testing.expectEqual(@as(i32, 480), c.state.y);
    try testing.expectEqual(@as(i32, 420), c.state.win_x);
    try testing.expectEqual(@as(i32, 430), c.state.win_y);
    try testing.expectEqual(@as(u32, 0), c.state.click_pulse);

    // Cancel clears cursor immediately and bumps gen
    c.cancel(2);
    try testing.expectEqual(@as(u32, 0), c.state.visible);
    try testing.expectEqual(@as(u32, 2), c.state.gen);
    try testing.expectEqual(abi.CursorInteraction.idle, c.state.interaction);
}
