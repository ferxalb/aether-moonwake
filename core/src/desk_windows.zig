//! Desk window model: lookup, update, stacking, focus, expiry, visibility and projection.
const std = @import("std");
const abi = @import("abi.zig");
const damage = @import("damage.zig");
const elements = @import("elements.zig");
const vision = @import("vision.zig");
const policy = @import("policy.zig");
const hub_desk = @import("desk.zig");

const Rect = hub_desk.Rect;
const no_win = hub_desk.no_win;
const title_cap = hub_desk.title_cap;
const app_cap = hub_desk.app_cap;
const Win = hub_desk.Win;
const Desk = hub_desk.Desk;

pub fn findWin(d: *const Desk, id: u64) ?u16 {
    if (id == 0) return null;
    for (d.wins, 0..) |*w, i| if (w.live and w.id == id) return @intCast(i);
    return null;
}

pub fn win(d: *const Desk, slot: u16) ?*const Win {
    if (slot >= d.wins.len or !d.wins[slot].live) return null;
    return &d.wins[slot];
}

pub fn stripTitle(buf: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (buf) |ch| {
        if ((ch >= '0' and ch <= '9') or ch == '*' or ch == ' ') continue;
        h = (h ^ policy.toLowerAscii(ch)) *% 0x100000001b3;
    }
    return h | 1;
}

/// Application identity hash. ASCII case is folded: X11 reports WM_CLASS ("Gtk_app") and AT-SPI the program
/// name ("gtk_app") for the same window, and both feeds update it, so a case-sensitive hash would flip between
/// them and make procedures and anchors bound to one spelling miss the other. All-lowercase names hash as before.
pub fn appHash(app: []const u8) u64 {
    var buf: [app_cap]u8 = undefined;
    const n = @min(app.len, app_cap);
    return std.hash.Wyhash.hash(7, std.ascii.lowerString(buf[0..n], app[0..n]));
}

/// Insert or update a window. `title`/`app` may be empty (kept as before). Returns the window slot, or null when
/// the table is full of live windows (nothing is evicted silently).
pub fn updateWindow(d: *Desk, _: u64, ws: abi.WindowState, title: []const u8, app: []const u8) ?u16 {
    if (ws.window_id == 0) return null;
    const closed = ws.flags & abi.WindowFlag.closed != 0;
    const existing = d.findWin(ws.window_id);
    if (closed) {
        if (existing) |s| d.dropWindow(s);
        return null;
    }
    const slot: u16 = existing orelse blk: {
        for (d.wins, 0..) |*w, i| if (!w.live) break :blk @as(u16, @intCast(i));
        return null;
    };
    const w = &d.wins[slot];
    var changed = false;
    var geom = false;
    if (existing == null) {
        w.* = .{};
        w.live = true;
        w.id = ws.window_id;
        changed = true;
        geom = true;
        d.z_next +%= 1;
        if (d.z_next == 0) {
            d.renumberZ();
            d.z_next += 1;
        }
        w.z = d.z_next;
    }
    if (w.pid != ws.pid) {
        w.pid = ws.pid;
        changed = true;
    }
    if (w.flags != ws.flags) {
        w.flags = ws.flags;
        changed = true;
    }
    const b = ws.bounds;
    if (b.x != w.bounds.x or b.y != w.bounds.y or b.w != w.bounds.w or b.h != w.bounds.h) {
        w.bounds = b;
        geom = true;
        changed = true;
    }
    if (title.len > 0) {
        const n = @min(title.len, title_cap);
        const th = std.hash.Wyhash.hash(0, title[0..n]);
        if (th != w.title_hash or w.title_len != n) {
            @memcpy(w.title[0..n], title[0..n]);
            w.title_len = @intCast(n);
            w.title_hash = th;
            w.title_class = stripTitle(title[0..n]);
            changed = true;
        }
    }
    if (app.len > 0) {
        const n = @min(app.len, app_cap);
        const ah = appHash(app[0..n]);
        if (ah != w.app_hash) {
            @memcpy(w.app[0..n], app[0..n]);
            w.app_len = @intCast(n);
            w.app_hash = ah;
            changed = true;
        }
    }
    if (changed) {
        d.seq += 1;
        d.stats.win_updates += 1;
        w.ver = d.seq;
        if (geom) {
            w.geom_ver = d.seq;
            w.ax_dirty = true;
            d.reproject(slot);
            d.recomputeVisibility();
        }
    }
    return slot;
}

/// Place window `slot` at the top of the stacking order.
pub fn raise(d: *Desk, slot: u16) void {
    if (slot >= d.wins.len or !d.wins[slot].live) return;
    d.z_next +%= 1;
    if (d.z_next == 0) {
        d.renumberZ();
        d.z_next += 1;
    }
    d.wins[slot].z = d.z_next;
    d.recomputeVisibility();
}

/// Apply a bottom-to-top list of window ids (e.g. from the window manager's stacking list).
pub fn setStacking(d: *Desk, ids_bottom_to_top: []const u64) void {
    for (d.wins) |*w| {
        if (w.live) w.z = 0; // unlisted windows fall below the reported stack
    }
    var z: u16 = 0;
    for (ids_bottom_to_top) |id| {
        if (d.findWin(id)) |s| {
            if (d.wins[s].z != 0) continue; // ignore duplicate ids
            if (z == std.math.maxInt(u16)) break;
            z += 1;
            d.wins[s].z = z;
        }
    }
    d.z_next = z;
    d.recomputeVisibility();
}

pub fn renumberZ(d: *Desk) void {
    // 512-byte bitset avoids large stack probes (_zig_probe_stack) in freestanding libmoonwake_core.a.
    var done: [512]u8 = @splat(0);
    var z: u16 = 0;
    while (true) {
        var best: ?u16 = null;
        for (d.wins, 0..) |*w, i| {
            if (!w.live or i >= 4096) continue;
            if ((done[i >> 3] & (@as(u8, 1) << @intCast(i & 7))) != 0) continue;
            if (best == null or w.z < d.wins[best.?].z) best = @intCast(i);
        }
        const b = best orelse break;
        done[b >> 3] |= @as(u8, 1) << @intCast(b & 7);
        z += 1;
        d.wins[b].z = z;
    }
    d.z_next = z;
}

pub fn setFocus(d: *Desk, id: u64) void {
    d.focus_win = d.findWin(id) orelse no_win;
}

/// Drop one window and its elements (the host learned the window is gone).
pub fn closeWindow(d: *Desk, slot: u16) void {
    if (slot < d.wins.len and d.wins[slot].live) d.dropWindow(slot);
}

/// Forget every window and element (an explicit retarget: nothing from the previous target may be resolved).
pub fn dropAll(d: *Desk) void {
    for (d.wins, 0..) |*w, i| if (w.live) d.dropWindow(@intCast(i));
}

/// Drop windows whose accessibility snapshot is older than `max_age_ns` (closed or abandoned windows are never
/// reported by a single-window snapshot, so age is the only evidence). Returns how many were dropped.
pub fn expire(d: *Desk, now: u64, max_age_ns: u64) u32 {
    var n: u32 = 0;
    for (d.wins, 0..) |*w, i| {
        if (!w.live or w.ax_ns == 0 or now -| w.ax_ns <= max_age_ns) continue;
        d.dropWindow(@intCast(i));
        n += 1;
    }
    return n;
}

pub fn dropWindow(d: *Desk, slot: u16) void {
    for (d.nodes, 0..) |*n, i| {
        if (n.win == slot and d.store.live[i]) d.removeSlot(@intCast(i));
    }
    d.wins[slot].live = false;
    if (d.focus_win == slot) d.focus_win = no_win;
    d.seq += 1;
    d.recomputeVisibility();
}

pub fn removeSlot(d: *Desk, slot: u32) void {
    const id = d.store.elems[slot].id;
    d.nodes[slot].gen +%= 1;
    d.nodes[slot].win = no_win;
    _ = d.store.remove(id, d.seq);
    d.stats.ax_removed += 1;
}

/// Visible fraction of each window: 12x8 sample grid tested against windows above it.
pub fn recomputeVisibility(d: *Desk) void {
    const dw: i64 = @intCast(d.cfg.display_w);
    const dh: i64 = @intCast(d.cfg.display_h);
    for (d.wins) |*w| {
        if (!w.live) continue;
        if (w.bounds.w <= 0 or w.bounds.h <= 0) {
            w.vis_pm = 0;
            continue;
        }
        var vis: u32 = 0;
        const gx: i64 = 12;
        const gy: i64 = 8;
        const bx: i64 = w.bounds.x;
        const by: i64 = w.bounds.y;
        const bw: i64 = w.bounds.w;
        const bh: i64 = w.bounds.h;
        var j: i64 = 0;
        while (j < gy) : (j += 1) {
            var i: i64 = 0;
            while (i < gx) : (i += 1) {
                const px = bx + @divTrunc(bw * (2 * i + 1), 2 * gx);
                const py = by + @divTrunc(bh * (2 * j + 1), 2 * gy);
                if (px < 0 or py < 0 or px >= dw or py >= dh) continue; // off-screen
                if (!d.coveredAbove(w, @intCast(px), @intCast(py))) vis += 1;
            }
        }
        w.vis_pm = @intCast(vis * 1000 / @as(u32, @intCast(gx * gy)));
    }
}

pub fn coveredAbove(d: *const Desk, w: *const Win, px: i32, py: i32) bool {
    const px64: i64 = px;
    const py64: i64 = py;
    for (d.wins) |*o| {
        if (!o.live or o.z <= w.z or o.flags & (abi.WindowFlag.closed | abi.WindowFlag.off_workspace) != 0) continue;
        const b = o.bounds;
        if (px64 >= b.x and py64 >= b.y and px64 < @as(i64, b.x) + b.w and py64 < @as(i64, b.y) + b.h) return true;
    }
    return false;
}

/// Topmost live window containing the point.
pub fn topWindowAt(d: *const Desk, x: i32, y: i32) ?u16 {
    const x64: i64 = x;
    const y64: i64 = y;
    var best: ?u16 = null;
    for (d.wins, 0..) |*w, i| {
        if (!w.live or w.flags & (abi.WindowFlag.closed | abi.WindowFlag.off_workspace) != 0) continue;
        const b = w.bounds;
        if (x64 < b.x or y64 < b.y or x64 >= @as(i64, b.x) + b.w or y64 >= @as(i64, b.y) + b.h) continue;
        if (best == null or w.z > d.wins[best.?].z) best = @intCast(i);
    }
    return best;
}

/// Recompute window-relative rectangles of the window's nodes (after a move or resize).
pub fn reproject(d: *Desk, slot: u16) void {
    const w = &d.wins[slot];
    for (d.nodes, 0..) |*n, i| {
        if (n.win != slot or !d.store.live[i]) continue;
        n.rel = relRect(w.bounds, d.store.elems[i].frame);
    }
}

pub fn relRect(b: Rect, f: Rect) [4]u16 {
    if (b.w <= 0 or b.h <= 0) return @splat(0);
    const bw: i64 = b.w;
    const bh: i64 = b.h;
    const x0 = std.math.clamp(@divTrunc((@as(i64, f.x) - b.x) * 65535, bw), 0, 65535);
    const y0 = std.math.clamp(@divTrunc((@as(i64, f.y) - b.y) * 65535, bh), 0, 65535);
    const x1 = std.math.clamp(@divTrunc((@as(i64, f.x) + f.w - b.x) * 65535, bw), 0, 65535);
    const y1 = std.math.clamp(@divTrunc((@as(i64, f.y) + f.h - b.y) * 65535, bh), 0, 65535);
    return .{ @intCast(x0), @intCast(y0), @intCast(x1), @intCast(y1) };
}

// ------------------------------------------------------------------------------------------------ accessibility
