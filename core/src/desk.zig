//! Bounded, incremental desktop representation ("the desk"): windows, accessibility elements, spatial relations,
//! visual fingerprints, damage and temporal stability in one structure, sans-I/O and allocation-free.
//!
//! Composition, not duplication:
//!   * elements are stored in an `elements.Store` (same versioning, removal log and deltas as the engine mirror);
//!   * damage lives in a `damage.TileMap`. Inside a runtime the desk is bound to the engine's own map; a standalone
//!     embedding gets one carved from its own memory. The desk only compares tile stamps it read itself, so it is
//!     independent of the sequence domain that stamped them.
//!   * `Node` is a sidecar indexed by store slot: window membership, hierarchy hashes, sibling ordinal among
//!     duplicates, window-relative geometry, fingerprint, stability clock, interaction history.
//!
//! One writer: every mutating call happens on the engine thread. Memory is caller-provided at `create`; steady state
//! allocates nothing. Pointers passed in (frames, labels) are borrowed for the call.
const std = @import("std");
const abi = @import("abi.zig");
const damage = @import("damage.zig");
const elements = @import("elements.zig");
const vision = @import("vision.zig");
const policy = @import("policy.zig");
const Rect = abi.Rect;

pub const no_win: u16 = 0xFFFF;
pub const no_slot: u32 = 0xFFFF_FFFF;
pub const spatial_bands: usize = 32;
pub const title_cap = 48;
pub const app_cap = 32;

pub const NodeFlag = struct {
    pub const interactive: u8 = 1 << 0;
    /// The fingerprint is stale: the node's pixels changed (or were never read).
    pub const fp_dirty: u8 = 1 << 1;
    pub const seen: u8 = 1 << 2; // scratch: present in the snapshot being applied
    pub const in_scroll: u8 = 1 << 3; // has a scroll-area ancestor: geometry is weak evidence
    pub const ambiguous_label: u8 = 1 << 4; // another sibling shares role and label
};

pub const Node = struct {
    win: u16 = no_win,
    gen: u16 = 0,
    depth: u8 = 0,
    nflags: u8 = 0,
    sib_ord: u16 = 0,
    dup_n: u16 = 1,
    /// Semantic hashes (role + label) of parent, grandparent, great-grandparent. 0 = none.
    anc: [3]u64 = @splat(0),
    /// Window-relative rectangle in 1/65535 of the window: x0, y0, x1, y1.
    rel: [4]u16 = @splat(0),
    /// ns of the last content, geometry or pixel change.
    changed_ns: u64 = 0,
    /// Tile stamp of the node's rect when its fingerprint was taken.
    px_stamp: u64 = 0,
    fp: vision.Fingerprint = .{},
    hits: u16 = 0,
    misses: u16 = 0,
    last_act_ns: u64 = 0,
};

pub const Win = struct {
    id: u64 = 0,
    pid: i32 = 0,
    flags: u32 = 0,
    bounds: Rect = .{},
    live: bool = false,
    /// Stacking position: larger is closer to the viewer.
    z: u16 = 0,
    app_hash: u64 = 0,
    title_hash: u64 = 0,
    /// Title with digits, '*' and surrounding whitespace removed: stable across counters and "modified" marks.
    title_class: u64 = 0,
    title_len: u8 = 0,
    app_len: u8 = 0,
    title: [title_cap]u8 = undefined,
    app: [app_cap]u8 = undefined,
    ver: u64 = 0,
    geom_ver: u64 = 0,
    /// seq of the last accessibility sync of this window (0 = never).
    ax_ver: u64 = 0,
    ax_ns: u64 = 0,
    last_damage_ns: u64 = 0,
    damage_count: u32 = 0,
    /// Value of `Desk.dmg_ctr` at this window's last damage.
    dmg_ctr: u64 = 0,
    n_nodes: u32 = 0,
    /// Visible fraction in 1/1000 (not covered by windows above it).
    vis_pm: u16 = 1000,
    ax_dirty: bool = true,
    /// Spatial band index heads (bands 0..31 + overflow band 32) for O(N/k) neighbor search.
    y_head: [spatial_bands + 1]u32 = @splat(no_slot),
    x_head: [spatial_bands + 1]u32 = @splat(no_slot),
    spatial_valid: bool = false,
};

pub const Config = struct {
    display_w: u32 = 1280,
    display_h: u32 = 720,
    tile_px: u32 = 32,
    max_windows: u32 = 48,
    max_nodes: u32 = 4096,
    max_removals: u32 = 512,
    /// Nodes fingerprinted per `pixels` call (bounds the per-frame cost).
    fp_budget: u32 = 48,
    /// Use the engine's damage map instead of carving one.
    external_tiles: bool = false,
};

pub const Desk = struct {
    cfg: Config,
    mem_size: usize,
    /// Own change counter. Never reused; refs and staleness checks compare against it.
    seq: u64 = 1,
    store: elements.Store,
    nodes: []Node,
    wins: []Win,
    tiles: *damage.TileMap,
    own_tiles: damage.TileMap,
    // Duplicate-key scratch for sibling ordinals: open addressing with generation stamps.
    dup_key: []u64,
    dup_cnt: []u16,
    dup_stamp: []u32,
    // Spatial band index next-pointers (carved from caller block; 0 heap allocs).
    y_next: []u32,
    x_next: []u32,
    dup_gen: u32 = 0,
    z_next: u16 = 1,
    /// Damage events applied so far (independent of whoever stamped the tile map).
    dmg_ctr: u64 = 0,
    focus_win: u16 = no_win,
    stats: Stats = .{},

    pub const Stats = struct {
        ax_upserts: u64 = 0,
        ax_unchanged: u64 = 0,
        ax_removed: u64 = 0,
        win_updates: u64 = 0,
        damage_events: u64 = 0,
        node_damage_hits: u64 = 0,
        fp_computed: u64 = 0,
        refs_issued: u64 = 0,
        refs_stale: u64 = 0,
    };

    pub const Layout = struct {
        total: usize,
        desk: usize,
        nodes: usize,
        wins: usize,
        dirty: usize,
        tseq: usize,
        elems: usize,
        live: usize,
        index: usize,
        free: usize,
        removals: usize,
        dup_key: usize,
        dup_cnt: usize,
        dup_stamp: usize,
        y_next: usize,
        x_next: usize,
    };

    fn dupLen(max_nodes: u32) u32 {
        return std.math.ceilPowerOfTwoAssert(u32, @max(max_nodes, 1) * 2);
    }

    pub fn layout(c: Config) ?Layout {
        if (c.display_w == 0 or c.display_h == 0 or c.display_w > 16384 or c.display_h > 16384) return null;
        if (c.tile_px < 8 or c.tile_px > 512 or !std.math.isPowerOfTwo(c.tile_px)) return null;
        if (c.max_windows == 0 or c.max_windows > 4096 or c.max_nodes == 0 or c.max_nodes > 65536) return null;
        const tx = (c.display_w + c.tile_px - 1) / c.tile_px;
        const ty = (c.display_h + c.tile_px - 1) / c.tile_px;
        const tiles_n: usize = if (c.external_tiles) 0 else 1;
        var off: usize = 0;
        var l: Layout = undefined;
        inline for (.{
            .{ "desk", Desk, 1 },
            .{ "nodes", Node, c.max_nodes },
            .{ "wins", Win, c.max_windows },
            .{ "dirty", u64, tiles_n * 2 * damage.TileMap.words(tx, ty) },
            .{ "tseq", u64, tiles_n * @as(usize, tx) * ty },
            .{ "elems", elements.Element, c.max_nodes },
            .{ "live", bool, c.max_nodes },
            .{ "index", u32, elements.Store.indexLen(c.max_nodes) },
            .{ "free", u32, c.max_nodes },
            .{ "removals", elements.Store.Removal, c.max_removals },
            .{ "dup_key", u64, dupLen(c.max_nodes) },
            .{ "dup_cnt", u16, dupLen(c.max_nodes) },
            .{ "dup_stamp", u32, dupLen(c.max_nodes) },
            .{ "y_next", u32, c.max_nodes },
            .{ "x_next", u32, c.max_nodes },
        }) |f| {
            off = std.mem.alignForward(usize, off, @alignOf(f[1]));
            @field(l, f[0]) = off;
            off += @sizeOf(f[1]) * @as(usize, f[2]);
        }
        l.total = off;
        return l;
    }

    fn slice(comptime T: type, p: [*]u8, n: usize) []T {
        const tp: [*]T = @ptrCast(@alignCast(p));
        return tp[0..n];
    }

    /// `ext_tiles` is required exactly when `c.external_tiles` is set (the engine's damage map).
    pub fn create(c: Config, mem: []u8, ext_tiles: ?*damage.TileMap) error{ Invalid, NoMem }!*Desk {
        const l = layout(c) orelse return error.Invalid;
        if (c.external_tiles != (ext_tiles != null)) return error.Invalid;
        if (mem.len < l.total or !std.mem.isAligned(@intFromPtr(mem.ptr), 64)) return error.NoMem;
        const base = mem.ptr;
        const tx = (c.display_w + c.tile_px - 1) / c.tile_px;
        const ty = (c.display_h + c.tile_px - 1) / c.tile_px;
        const d: *Desk = @ptrCast(@alignCast(base + l.desk));
        d.* = .{
            .cfg = c,
            .mem_size = l.total,
            .store = undefined,
            .nodes = slice(Node, base + l.nodes, c.max_nodes),
            .wins = slice(Win, base + l.wins, c.max_windows),
            .tiles = undefined,
            .own_tiles = undefined,
            .dup_key = slice(u64, base + l.dup_key, dupLen(c.max_nodes)),
            .dup_cnt = slice(u16, base + l.dup_cnt, dupLen(c.max_nodes)),
            .dup_stamp = slice(u32, base + l.dup_stamp, dupLen(c.max_nodes)),
            .y_next = slice(u32, base + l.y_next, c.max_nodes),
            .x_next = slice(u32, base + l.x_next, c.max_nodes),
        };
        @memset(d.nodes, .{});
        @memset(d.wins, .{});
        @memset(d.dup_stamp, 0);
        @memset(d.y_next, no_slot);
        @memset(d.x_next, no_slot);
        d.store.init(
            slice(elements.Element, base + l.elems, c.max_nodes),
            slice(bool, base + l.live, c.max_nodes),
            slice(u32, base + l.index, elements.Store.indexLen(c.max_nodes)),
            slice(u32, base + l.free, c.max_nodes),
            slice(elements.Store.Removal, base + l.removals, c.max_removals),
        );
        if (ext_tiles) |t| {
            d.tiles = t;
        } else {
            d.own_tiles = damage.TileMap.init(c.display_w, c.display_h, c.tile_px, slice(u64, base + l.dirty, 2 * damage.TileMap.words(tx, ty)), slice(u64, base + l.tseq, @as(usize, tx) * ty));
            d.tiles = &d.own_tiles;
        }
        return d;
    }

    // ------------------------------------------------------------------------------------------------ windows

    pub fn findWin(d: *const Desk, id: u64) ?u16 {
        if (id == 0) return null;
        for (d.wins, 0..) |*w, i| if (w.live and w.id == id) return @intCast(i);
        return null;
    }

    pub fn win(d: *const Desk, slot: u16) ?*const Win {
        if (slot >= d.wins.len or !d.wins[slot].live) return null;
        return &d.wins[slot];
    }

    fn stripTitle(buf: []const u8) u64 {
        var h: u64 = 0xcbf29ce484222325;
        for (buf) |ch| {
            if ((ch >= '0' and ch <= '9') or ch == '*' or ch == ' ') continue;
            h = (h ^ policy.toLowerAscii(ch)) *% 0x100000001b3;
        }
        return h | 1;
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
            const ah = std.hash.Wyhash.hash(7, app[0..n]);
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
        if (d.z_next == 0) d.renumberZ();
        d.wins[slot].z = d.z_next;
        d.recomputeVisibility();
    }

    /// Apply a bottom-to-top list of window ids (e.g. from the window manager's stacking list).
    pub fn setStacking(d: *Desk, ids_bottom_to_top: []const u64) void {
        var z: u16 = 1;
        for (ids_bottom_to_top) |id| {
            if (d.findWin(id)) |s| {
                d.wins[s].z = z;
                z += 1;
            }
        }
        d.z_next = z;
        d.recomputeVisibility();
    }

    fn renumberZ(d: *Desk) void {
        // Stable renumbering by current order.
        var z: u16 = 1;
        var prev: u16 = 0;
        while (true) {
            var best: ?u16 = null;
            for (d.wins, 0..) |*w, i| {
                if (!w.live or w.z <= prev) continue;
                if (best == null or w.z < d.wins[best.?].z) best = @intCast(i);
            }
            const b = best orelse break;
            prev = d.wins[b].z;
            d.wins[b].z = z;
            z += 1;
            prev = z - 1;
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

    fn dropWindow(d: *Desk, slot: u16) void {
        for (d.nodes, 0..) |*n, i| {
            if (n.win == slot and d.store.live[i]) d.removeSlot(@intCast(i));
        }
        d.wins[slot].live = false;
        if (d.focus_win == slot) d.focus_win = no_win;
        d.seq += 1;
        d.recomputeVisibility();
    }

    fn removeSlot(d: *Desk, slot: u32) void {
        const id = d.store.elems[slot].id;
        d.nodes[slot].gen +%= 1;
        d.nodes[slot].win = no_win;
        _ = d.store.remove(id, d.seq);
        d.stats.ax_removed += 1;
    }

    /// Visible fraction of each window: 12x8 sample grid tested against windows above it.
    pub fn recomputeVisibility(d: *Desk) void {
        for (d.wins) |*w| {
            if (!w.live) continue;
            if (w.bounds.w <= 0 or w.bounds.h <= 0) {
                w.vis_pm = 0;
                continue;
            }
            var vis: u32 = 0;
            const gx = 12;
            const gy = 8;
            var j: i32 = 0;
            while (j < gy) : (j += 1) {
                var i: i32 = 0;
                while (i < gx) : (i += 1) {
                    const px = w.bounds.x + @divTrunc(w.bounds.w * (2 * i + 1), 2 * gx);
                    const py = w.bounds.y + @divTrunc(w.bounds.h * (2 * j + 1), 2 * gy);
                    if (px < 0 or py < 0 or px >= @as(i32, @intCast(d.cfg.display_w)) or py >= @as(i32, @intCast(d.cfg.display_h))) continue; // off-screen
                    if (!d.coveredAbove(w, px, py)) vis += 1;
                }
            }
            w.vis_pm = @intCast(vis * 1000 / (gx * gy));
        }
    }

    fn coveredAbove(d: *const Desk, w: *const Win, px: i32, py: i32) bool {
        for (d.wins) |*o| {
            if (!o.live or o.z <= w.z or o.flags & (abi.WindowFlag.closed | abi.WindowFlag.off_workspace) != 0) continue;
            const b = o.bounds;
            if (px >= b.x and py >= b.y and px < b.x + b.w and py < b.y + b.h) return true;
        }
        return false;
    }

    /// Topmost live window containing the point.
    pub fn topWindowAt(d: *const Desk, x: i32, y: i32) ?u16 {
        var best: ?u16 = null;
        for (d.wins, 0..) |*w, i| {
            if (!w.live or w.flags & (abi.WindowFlag.closed | abi.WindowFlag.off_workspace) != 0) continue;
            const b = w.bounds;
            if (x < b.x or y < b.y or x >= b.x + b.w or y >= b.y + b.h) continue;
            if (best == null or w.z > d.wins[best.?].z) best = @intCast(i);
        }
        return best;
    }

    /// Recompute window-relative rectangles of the window's nodes (after a move or resize).
    fn reproject(d: *Desk, slot: u16) void {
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

    /// Start applying a full accessibility snapshot of window `slot`; elements not re-upserted before `endSnapshot`
    /// are removed.
    pub fn beginSnapshot(d: *Desk, slot: u16) void {
        for (d.nodes, 0..) |*n, i| {
            if (n.win == slot and d.store.live[i]) n.nflags &= ~NodeFlag.seen;
        }
    }

    /// Upsert one element (parents must be upserted before children). Returns false when the store is full.
    pub fn upsert(d: *Desk, now: u64, slot: u16, u: abi.AxUpsert) bool {
        if (slot >= d.wins.len or !d.wins[slot].live) return false;
        const ch = d.store.upsert(u, d.seq + 1);
        if (ch.full) return false;
        d.stats.ax_upserts += 1;
        const es = d.store.find(u.id).?;
        const n = &d.nodes[es];
        if (ch.created) {
            const gen = n.gen;
            n.* = .{};
            n.gen = gen +% 1;
            n.nflags |= NodeFlag.fp_dirty;
            d.wins[slot].n_nodes += 1;
        }
        const old_win = n.win;
        if (old_win != no_win and old_win != slot and old_win < d.wins.len) {
            d.wins[old_win].spatial_valid = false;
        }
        n.win = slot;
        n.nflags |= NodeFlag.seen;
        if (ch.created or ch.geometry or ch.content) {
            d.seq += 1;
            // The store stamped `before + 1`; keep desk seq in step so versions are comparable.
            d.store.elems[es].ver = d.seq;
            if (ch.created or ch.geometry) d.store.elems[es].geom_ver = d.seq;
            n.changed_ns = now;
            if (ch.geometry) n.nflags |= NodeFlag.fp_dirty;
            d.wins[slot].ax_dirty = true;
            d.wins[slot].spatial_valid = false;
        } else {
            d.stats.ax_unchanged += 1;
        }
        if (elements.Store.isInteractive(u.role)) n.nflags |= NodeFlag.interactive else n.nflags &= ~NodeFlag.interactive;
        return true;
    }

    /// Finish a snapshot: remove unseen elements and recompute derived data (hierarchy hashes, sibling ordinals,
    /// window-relative geometry). Linear in the window's element count.
    pub fn endSnapshot(d: *Desk, now: u64, slot: u16) void {
        const w = &d.wins[slot];
        // 1. removals
        for (d.nodes, 0..) |*n, i| {
            if (n.win != slot or !d.store.live[i]) continue;
            if (n.nflags & NodeFlag.seen == 0) {
                d.removeSlot(@intCast(i));
                d.seq += 1;
                w.n_nodes -|= 1;
            }
        }
        // 2. derived data in store order is not topological; resolve ancestors by walking parents (depth-bounded).
        d.dup_gen +%= 1;
        if (d.dup_gen == 0) {
            @memset(d.dup_stamp, 0);
            d.dup_gen = 1;
        }
        const wb = w.bounds;
        const root_frame: Rect = blk: {
            for (d.nodes, 0..) |*n, i| {
                if (n.win == slot and d.store.live[i] and d.store.elems[i].role == 1 and d.store.elems[i].parent == 0) break :blk d.store.elems[i].frame;
            }
            break :blk wb;
        };
        const bounds = if (wb.w > 0 and wb.h > 0) wb else root_frame;
        for (d.nodes, 0..) |*n, i| {
            if (n.win != slot or !d.store.live[i]) continue;
            const e = &d.store.elems[i];
            var depth: u8 = 0;
            var anc: [3]u64 = @splat(0);
            var pid_ = e.parent;
            var in_scroll = false;
            while (pid_ != 0 and depth < 32) : (depth += 1) {
                const ps = d.store.find(pid_) orelse break;
                const pe = &d.store.elems[ps];
                if (depth < 3) anc[depth] = semHash(pe.role, pe.label_hash);
                if (pe.role == 11) in_scroll = true;
                pid_ = pe.parent;
            }
            n.depth = depth;
            n.anc = anc;
            if (in_scroll) n.nflags |= NodeFlag.in_scroll else n.nflags &= ~NodeFlag.in_scroll;
            n.rel = relRect(bounds, e.frame);
            // ordinal among siblings with the same role+label
            const key = semHash(e.role, e.label_hash); // repeated across the window: rows in separate containers are still repeats
            const ds = d.dupSlot(key);
            n.sib_ord = d.dup_cnt[ds];
            d.dup_cnt[ds] += 1;
        }
        for (d.nodes, 0..) |*n, i| {
            if (n.win != slot or !d.store.live[i]) continue;
            const e = &d.store.elems[i];
            const key = semHash(e.role, e.label_hash); // repeated across the window: rows in separate containers are still repeats
            const ds = d.dupSlot(key);
            n.dup_n = d.dup_cnt[ds];
            if (n.dup_n > 1) n.nflags |= NodeFlag.ambiguous_label else n.nflags &= ~NodeFlag.ambiguous_label;
        }
        d.rebuildSpatial(slot);
        w.ax_ver = d.seq;
        w.ax_ns = now;
        w.ax_dirty = false;
    }

    /// Map coordinate `v` within `0..dim` to a spatial band index in `0..spatial_bands - 1`.
    pub fn bandOf(v: i32, dim: u32) usize {
        if (v <= 0) return 0;
        const d_i64: i64 = @max(@as(i64, dim), 1);
        const idx: i64 = @divTrunc(@as(i64, v) * @as(i64, spatial_bands), d_i64);
        if (idx >= @as(i64, spatial_bands)) return spatial_bands - 1;
        return @intCast(idx);
    }

    /// Rebuild the per-window Y-band and X-band linked lists of labelled non-window controls (O(window_nodes)).
    pub fn rebuildSpatial(d: *Desk, slot: u16) void {
        if (slot >= d.wins.len or !d.wins[slot].live) return;
        const w = &d.wins[slot];
        w.y_head = @splat(no_slot);
        w.x_head = @splat(no_slot);
        const band_h: i32 = @intCast(@max(1, (d.cfg.display_h + spatial_bands - 1) / spatial_bands));
        const band_w: i32 = @intCast(@max(1, (d.cfg.display_w + spatial_bands - 1) / spatial_bands));
        for (d.nodes, 0..) |*n, i| {
            if (n.win != slot or !d.store.live[i]) continue;
            const e = &d.store.elems[i];
            if (e.label_len == 0 or e.frame.w <= 0 or e.frame.h <= 0 or e.role == 1) continue;
            const s: u32 = @intCast(i);
            const yb: usize = if (e.frame.h > band_h * 2) spatial_bands else bandOf(e.frame.y + @divTrunc(e.frame.h, 2), d.cfg.display_h);
            d.y_next[s] = w.y_head[yb];
            w.y_head[yb] = s;
            const xb: usize = if (e.frame.w > band_w * 3) spatial_bands else bandOf(e.frame.x + @divTrunc(e.frame.w, 2), d.cfg.display_w);
            d.x_next[s] = w.x_head[xb];
            w.x_head[xb] = s;
        }
        w.spatial_valid = true;
    }

    /// Incremental single-element update (for live AT-SPI event updates without rebuilding the full window).
    pub fn upsertIncremental(d: *Desk, now: u64, slot: u16, u: abi.AxUpsert) bool {
        if (!d.upsert(now, slot, u)) return false;
        const es = d.store.find(u.id) orelse return true;
        const w = &d.wins[slot];
        const e = &d.store.elems[es];
        const n = &d.nodes[es];
        if (w.bounds.w > 0 and w.bounds.h > 0) n.rel = relRect(w.bounds, e.frame);
        w.ax_ver = d.seq;
        w.ax_ns = now;
        d.rebuildSpatial(slot);
        return true;
    }

    /// Incremental single-element removal (for live AT-SPI children-changed:remove events).
    pub fn removeIncremental(d: *Desk, now: u64, id: u64) bool {
        const es = d.store.find(id) orelse return false;
        const wslot = d.nodes[es].win;
        d.removeSlot(es);
        d.seq += 1;
        if (wslot != no_win and wslot < d.wins.len and d.wins[wslot].live) {
            d.wins[wslot].n_nodes -|= 1;
            d.wins[wslot].ax_ver = d.seq;
            d.wins[wslot].ax_ns = now;
            d.rebuildSpatial(wslot);
        }
        return true;
    }

    fn dupSlot(d: *Desk, key: u64) usize {
        const mask = d.dup_key.len - 1;
        var i: usize = @as(usize, @intCast((key *% 0x9E3779B97F4A7C15) >> 20)) & mask;
        while (true) : (i = (i + 1) & mask) {
            if (d.dup_stamp[i] != d.dup_gen) {
                d.dup_stamp[i] = d.dup_gen;
                d.dup_key[i] = key;
                d.dup_cnt[i] = 0;
                return i;
            }
            if (d.dup_key[i] == key) return i;
        }
    }

    pub fn semHash(role: u32, label_hash: u64) u64 {
        return (label_hash ^ (@as(u64, role) *% 0xff51afd7ed558ccd)) | 1;
    }

    pub fn nodeAt(d: *const Desk, slot: u32) ?*const Node {
        if (slot >= d.nodes.len or !d.store.live[slot]) return null;
        return &d.nodes[slot];
    }

    pub fn elem(d: *const Desk, slot: u32) ?*const elements.Element {
        if (slot >= d.nodes.len or !d.store.live[slot]) return null;
        return &d.store.elems[slot];
    }

    // ------------------------------------------------------------------------------------------------ damage and pixels

    /// A frame's damaged rects (model coordinates). Updates the stability clock of the windows and nodes the damage
    /// touches and marks their fingerprints stale. In a standalone desk this also marks the desk's own damage map.
    /// Work is proportional to (damaged windows x their nodes), never to the screen.
    pub fn damageRects(d: *Desk, now: u64, rects: []const Rect) void {
        if (rects.len == 0) return;
        d.seq += 1;
        d.dmg_ctr += 1;
        d.stats.damage_events += 1;
        for (rects) |r| {
            if (d.tiles == &d.own_tiles) d.tiles.mark(r, d.seq);
        }
        for (d.wins, 0..) |*w, wi| {
            if (!w.live) continue;
            var hit = false;
            for (rects) |r| {
                if (intersects(w.bounds, r)) {
                    hit = true;
                    break;
                }
            }
            if (!hit) continue;
            w.last_damage_ns = now;
            w.dmg_ctr = d.dmg_ctr;
            w.damage_count +%= 1;
            for (d.nodes, 0..) |*n, i| {
                if (n.win != @as(u16, @intCast(wi)) or !d.store.live[i]) continue;
                const f = d.store.elems[i].frame;
                for (rects) |r| {
                    if (intersects(f, r)) {
                        n.changed_ns = now;
                        n.nflags |= NodeFlag.fp_dirty;
                        d.stats.node_damage_hits += 1;
                        break;
                    }
                }
            }
        }
    }

    /// Refresh fingerprints of interactive, visible nodes whose pixels changed, at most `fp_budget` per call.
    /// Returns how many were computed. Secure fields and text-entry roles are never fingerprinted.
    pub fn pixels(d: *Desk, f: vision.Frame) u32 {
        var done: u32 = 0;
        for (d.nodes, 0..) |*n, i| {
            if (done >= d.cfg.fp_budget) break;
            if (!d.store.live[i] or n.nflags & NodeFlag.fp_dirty == 0 or n.nflags & NodeFlag.interactive == 0) continue;
            const e = &d.store.elems[i];
            if (!fingerprintable(e)) {
                n.nflags &= ~NodeFlag.fp_dirty;
                continue;
            }
            const w = d.win(n.win) orelse continue;
            if (w.vis_pm < 100) continue; // hidden: pixels would be another window's
            if (vision.fingerprint(f, e.frame)) |fp| {
                n.fp = fp;
                n.px_stamp = d.tiles.maxSeqIn(e.frame);
                n.nflags &= ~NodeFlag.fp_dirty;
                done += 1;
                d.stats.fp_computed += 1;
            } else n.nflags &= ~NodeFlag.fp_dirty;
        }
        return done;
    }

    pub fn fingerprintable(e: *const elements.Element) bool {
        if (e.flags & abi.AxFlag.secure != 0) return false;
        if (e.role == 3 or e.role == 4 or e.role == 14) return false; // text entry: pixels are user content
        return e.frame.w >= 6 and e.frame.h >= 6 and e.frame.w <= 600 and e.frame.h <= 400;
    }

    // ------------------------------------------------------------------------------------------------ stability

    /// Milliseconds since the node last changed (content, geometry or pixels).
    pub fn stableMs(d: *const Desk, slot: u32, now: u64) u64 {
        const n = d.nodeAt(slot) orelse return 0;
        return (now -| n.changed_ns) / std.time.ns_per_ms;
    }

    pub fn windowStableMs(d: *const Desk, wslot: u16, now: u64) u64 {
        const w = d.win(wslot) orelse return 0;
        return (now -| w.last_damage_ns) / std.time.ns_per_ms;
    }

    // ------------------------------------------------------------------------------------------------ refs

    pub const ref_seq_bits = 28;
    const ref_seq_mask: u64 = (1 << ref_seq_bits) - 1;

    /// Snapshot-bound element reference: seq(28) | slot generation(12) | slot(16) | label tag(8).
    pub fn makeRef(d: *Desk, slot: u32) u64 {
        const n = d.nodeAt(slot) orelse return 0;
        const e = d.elem(slot).?;
        d.stats.refs_issued += 1;
        return ((d.seq & ref_seq_mask) << 36) | (@as(u64, n.gen & 0xFFF) << 24) | (@as(u64, slot & 0xFFFF) << 8) | (e.label_hash & 0xFF);
    }

    pub const RefState = enum(u8) {
        ok,
        /// The element changed identity, was removed or was relabelled since the snapshot.
        gone,
        relabeled,
        /// Geometry changed since the snapshot: pixel actions are unsafe, semantic ones may still be valid.
        moved,
        window_moved,
        invalid,
    };

    pub const RefCheck = struct { state: RefState, slot: u32 = 0 };

    pub fn checkRef(d: *Desk, ref: u64) RefCheck {
        if (ref == 0) return .{ .state = .invalid };
        const ref_seq28 = ref >> 36;
        const gen: u16 = @intCast((ref >> 24) & 0xFFF);
        const slot: u32 = @intCast((ref >> 8) & 0xFFFF);
        const tag: u64 = ref & 0xFF;
        if (slot >= d.nodes.len) return .{ .state = .invalid };
        // Reconstruct the full sequence at issue; a ref from the future is invalid.
        const behind = (d.seq -% ref_seq28) & ref_seq_mask;
        if (behind > ref_seq_mask / 2) return .{ .state = .invalid };
        const issued = d.seq -| behind;
        if (!d.store.live[slot] or d.nodes[slot].gen & 0xFFF != gen) {
            d.stats.refs_stale += 1;
            return .{ .state = .gone };
        }
        const e = &d.store.elems[slot];
        if (e.label_hash & 0xFF != tag) {
            d.stats.refs_stale += 1;
            return .{ .state = .relabeled, .slot = slot };
        }
        if (e.geom_ver > issued) {
            d.stats.refs_stale += 1;
            return .{ .state = .moved, .slot = slot };
        }
        const wslot = d.nodes[slot].win;
        if (wslot != no_win and d.wins[wslot].geom_ver > issued) {
            d.stats.refs_stale += 1;
            return .{ .state = .window_moved, .slot = slot };
        }
        return .{ .state = .ok, .slot = slot };
    }

    pub fn memoryUsed(d: *const Desk) usize {
        return d.mem_size;
    }
};

pub fn intersects(a: Rect, b: Rect) bool {
    return a.w > 0 and a.h > 0 and b.w > 0 and b.h > 0 and
        @as(i64, a.x) < @as(i64, b.x) + b.w and @as(i64, b.x) < @as(i64, a.x) + a.w and
        @as(i64, a.y) < @as(i64, b.y) + b.h and @as(i64, b.y) < @as(i64, a.y) + a.h;
}

// ------------------------------------------------------------------------------------------------ tests

pub const TestDesk = struct {
    mem: []align(64) u8,
    d: *Desk,

    pub fn init(cfg: Config) !TestDesk {
        const l = Desk.layout(cfg).?;
        const mem = try std.testing.allocator.alignedAlloc(u8, .@"64", l.total);
        return .{ .mem = mem, .d = try Desk.create(cfg, mem, null) };
    }
    pub fn deinit(t: *TestDesk) void {
        std.testing.allocator.free(t.mem);
    }
};

pub fn testUp(id: u64, parent: u64, role: u32, flags: u32, frame: Rect, label: []const u8, value: []const u8) abi.AxUpsert {
    return .{ .id = id, .parent = parent, .role = role, .flags = flags, .frame = frame, .label = .{ .ptr = label.ptr, .len = @intCast(label.len) }, .value = .{ .ptr = value.ptr, .len = @intCast(value.len) } };
}

test "desk: layout bounds and zero allocation after create" {
    try std.testing.expect(Desk.layout(.{ .display_w = 0 }) == null);
    try std.testing.expect(Desk.layout(.{ .tile_px = 12 }) == null);
    try std.testing.expect(Desk.layout(.{ .max_nodes = 0 }) == null);
    var t = try TestDesk.init(.{});
    defer t.deinit();
    try std.testing.expect(t.d.mem_size < 4 * 1024 * 1024);
}

test "desk: snapshot ingestion derives hierarchy, ordinals and relative geometry" {
    var t = try TestDesk.init(.{});
    defer t.deinit();
    const d = t.d;
    const w = d.updateWindow(1000, .{ .window_id = 7, .pid = 11, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 100, .y = 100, .w = 400, .h = 300 } }, "Calc 1", "calc").?;
    d.beginSnapshot(w);
    try std.testing.expect(d.upsert(1000, w, testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = 100, .y = 100, .w = 400, .h = 300 }, "Calc 1", "")));
    try std.testing.expect(d.upsert(1000, w, testUp(2, 1, 12, abi.AxFlag.enabled, .{ .x = 100, .y = 150, .w = 400, .h = 250 }, "", "")));
    try std.testing.expect(d.upsert(1000, w, testUp(3, 2, 2, abi.AxFlag.enabled, .{ .x = 110, .y = 160, .w = 40, .h = 30 }, "OK", "")));
    try std.testing.expect(d.upsert(1000, w, testUp(4, 2, 2, abi.AxFlag.enabled, .{ .x = 160, .y = 160, .w = 40, .h = 30 }, "OK", "")));
    d.endSnapshot(1000, w);
    const s3 = d.store.find(3).?;
    const s4 = d.store.find(4).?;
    try std.testing.expectEqual(@as(u16, 2), d.nodes[s3].dup_n);
    try std.testing.expectEqual(@as(u16, 0), d.nodes[s3].sib_ord);
    try std.testing.expectEqual(@as(u16, 1), d.nodes[s4].sib_ord);
    try std.testing.expect(d.nodes[s3].depth == 2);
    try std.testing.expect(d.nodes[s3].anc[0] != 0 and d.nodes[s3].anc[1] != 0);
    // x = (110-100)/400 of the window
    try std.testing.expectEqual(@as(u16, 1638), d.nodes[s3].rel[0]);
    // moving the window keeps relative geometry after the AX positions follow
    _ = d.updateWindow(2000, .{ .window_id = 7, .pid = 11, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 300, .y = 200, .w = 400, .h = 300 } }, "", "");
    d.beginSnapshot(w);
    _ = d.upsert(2000, w, testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = 300, .y = 200, .w = 400, .h = 300 }, "Calc 1", ""));
    _ = d.upsert(2000, w, testUp(2, 1, 12, abi.AxFlag.enabled, .{ .x = 300, .y = 250, .w = 400, .h = 250 }, "", ""));
    _ = d.upsert(2000, w, testUp(3, 2, 2, abi.AxFlag.enabled, .{ .x = 310, .y = 260, .w = 40, .h = 30 }, "OK", ""));
    _ = d.upsert(2000, w, testUp(4, 2, 2, abi.AxFlag.enabled, .{ .x = 360, .y = 260, .w = 40, .h = 30 }, "OK", ""));
    d.endSnapshot(2000, w);
    try std.testing.expectEqual(@as(u16, 1638), d.nodes[d.store.find(3).?].rel[0]);
    try std.testing.expectEqual(@as(u32, 4), d.store.count);
    // removal of an element absent from the next snapshot
    d.beginSnapshot(w);
    _ = d.upsert(3000, w, testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = 300, .y = 200, .w = 400, .h = 300 }, "Calc 1", ""));
    d.endSnapshot(3000, w);
    try std.testing.expectEqual(@as(u32, 1), d.store.count);
}

test "desk: refs go stale on move, relabel and removal; stay valid when nothing changed" {
    var t = try TestDesk.init(.{});
    defer t.deinit();
    const d = t.d;
    const w = d.updateWindow(1, .{ .window_id = 1, .pid = 1, .bounds = .{ .x = 0, .y = 0, .w = 500, .h = 400 } }, "T", "a").?;
    d.beginSnapshot(w);
    _ = d.upsert(1, w, testUp(10, 0, 2, abi.AxFlag.enabled, .{ .x = 10, .y = 10, .w = 50, .h = 20 }, "Go", ""));
    d.endSnapshot(1, w);
    const ref = d.makeRef(d.store.find(10).?);
    try std.testing.expectEqual(Desk.RefState.ok, d.checkRef(ref).state);
    // identical re-snapshot: ref stays valid
    d.beginSnapshot(w);
    _ = d.upsert(2, w, testUp(10, 0, 2, abi.AxFlag.enabled, .{ .x = 10, .y = 10, .w = 50, .h = 20 }, "Go", ""));
    d.endSnapshot(2, w);
    try std.testing.expectEqual(Desk.RefState.ok, d.checkRef(ref).state);
    // geometry change
    d.beginSnapshot(w);
    _ = d.upsert(3, w, testUp(10, 0, 2, abi.AxFlag.enabled, .{ .x = 30, .y = 10, .w = 50, .h = 20 }, "Go", ""));
    d.endSnapshot(3, w);
    try std.testing.expectEqual(Desk.RefState.moved, d.checkRef(ref).state);
    // fresh ref, then the window moves
    const ref2 = d.makeRef(d.store.find(10).?);
    try std.testing.expectEqual(Desk.RefState.ok, d.checkRef(ref2).state);
    _ = d.updateWindow(4, .{ .window_id = 1, .pid = 1, .bounds = .{ .x = 50, .y = 0, .w = 500, .h = 400 } }, "", "");
    try std.testing.expectEqual(Desk.RefState.window_moved, d.checkRef(ref2).state);
    // relabel: tag mismatch (use a different label so the 8-bit tag differs)
    const ref3 = d.makeRef(d.store.find(10).?);
    var tries: u32 = 0;
    var relabeled = false;
    while (tries < 8 and !relabeled) : (tries += 1) {
        var lb: [8]u8 = undefined;
        const lab = std.fmt.bufPrint(&lb, "Stop{d}", .{tries}) catch unreachable;
        d.beginSnapshot(w);
        _ = d.upsert(5, w, testUp(10, 0, 2, abi.AxFlag.enabled, .{ .x = 30, .y = 10, .w = 50, .h = 20 }, lab, ""));
        d.endSnapshot(5, w);
        relabeled = d.checkRef(ref3).state != .ok;
    }
    try std.testing.expect(relabeled);
    // removal
    d.beginSnapshot(w);
    d.endSnapshot(6, w);
    try std.testing.expectEqual(Desk.RefState.gone, d.checkRef(ref3).state);
    try std.testing.expectEqual(Desk.RefState.invalid, d.checkRef(0).state);
    try std.testing.expect(d.checkRef(@as(u64, 0xFFFFFFF) << 36 | 0x1234).state != .ok); // forged: no such element
    try std.testing.expect(d.checkRef(~@as(u64, 0)).state != .ok);
}

test "desk: damage updates stability only for touched windows and nodes" {
    var t = try TestDesk.init(.{});
    defer t.deinit();
    const d = t.d;
    const wa = d.updateWindow(0, .{ .window_id = 1, .pid = 1, .bounds = .{ .x = 0, .y = 0, .w = 400, .h = 300 } }, "A", "a").?;
    const wb = d.updateWindow(0, .{ .window_id = 2, .pid = 2, .bounds = .{ .x = 500, .y = 0, .w = 400, .h = 300 } }, "B", "b").?;
    d.beginSnapshot(wa);
    _ = d.upsert(0, wa, testUp(1, 0, 2, abi.AxFlag.enabled, .{ .x = 10, .y = 10, .w = 50, .h = 20 }, "Go", ""));
    d.endSnapshot(0, wa);
    d.beginSnapshot(wb);
    _ = d.upsert(0, wb, testUp(2, 0, 2, abi.AxFlag.enabled, .{ .x = 510, .y = 10, .w = 50, .h = 20 }, "Go", ""));
    d.endSnapshot(0, wb);
    d.damageRects(5 * std.time.ns_per_ms * 100, &.{.{ .x = 12, .y = 12, .w = 8, .h = 8 }});
    try std.testing.expectEqual(@as(u64, 0), d.stableMs(d.store.find(1).?, 500 * std.time.ns_per_ms));
    try std.testing.expectEqual(@as(u64, 500), d.stableMs(d.store.find(2).?, 500 * std.time.ns_per_ms));
    try std.testing.expectEqual(@as(u64, 0), d.windowStableMs(wa, 500 * std.time.ns_per_ms));
    try std.testing.expect(d.windowStableMs(wb, 500 * std.time.ns_per_ms) >= 500);
}

test "desk: occlusion and top-window hit testing follow stacking" {
    var t = try TestDesk.init(.{});
    defer t.deinit();
    const d = t.d;
    const a = d.updateWindow(0, .{ .window_id = 1, .pid = 1, .bounds = .{ .x = 0, .y = 0, .w = 400, .h = 300 } }, "A", "a").?;
    const b = d.updateWindow(0, .{ .window_id = 2, .pid = 2, .bounds = .{ .x = 0, .y = 0, .w = 400, .h = 300 } }, "B", "b").?;
    try std.testing.expectEqual(b, d.topWindowAt(100, 100).?);
    try std.testing.expectEqual(@as(u16, 0), d.wins[a].vis_pm);
    d.raise(a);
    try std.testing.expectEqual(a, d.topWindowAt(100, 100).?);
    try std.testing.expectEqual(@as(u16, 1000), d.wins[a].vis_pm);
    d.setStacking(&.{ 1, 2 });
    try std.testing.expectEqual(b, d.topWindowAt(100, 100).?);
    // partial overlap
    _ = d.updateWindow(0, .{ .window_id = 2, .pid = 2, .bounds = .{ .x = 200, .y = 0, .w = 400, .h = 300 } }, "", "");
    try std.testing.expect(d.wins[a].vis_pm > 400 and d.wins[a].vis_pm < 600);
}

test "desk: pixels fingerprints interactive nodes within budget and never secure or text entry" {
    var t = try TestDesk.init(.{ .fp_budget = 2 });
    defer t.deinit();
    const d = t.d;
    const w = d.updateWindow(0, .{ .window_id = 1, .pid = 1, .bounds = .{ .x = 0, .y = 0, .w = 400, .h = 300 } }, "A", "a").?;
    d.beginSnapshot(w);
    _ = d.upsert(0, w, testUp(1, 0, 2, abi.AxFlag.enabled, .{ .x = 10, .y = 10, .w = 40, .h = 24 }, "A", ""));
    _ = d.upsert(0, w, testUp(2, 0, 2, abi.AxFlag.enabled, .{ .x = 60, .y = 10, .w = 40, .h = 24 }, "B", ""));
    _ = d.upsert(0, w, testUp(3, 0, 2, abi.AxFlag.enabled, .{ .x = 110, .y = 10, .w = 40, .h = 24 }, "C", ""));
    _ = d.upsert(0, w, testUp(4, 0, 14, abi.AxFlag.enabled | abi.AxFlag.secure, .{ .x = 10, .y = 50, .w = 100, .h = 24 }, "Password", ""));
    d.endSnapshot(0, w);
    var buf: [400 * 300 * 4]u8 = @splat(200);
    const f: vision.Frame = .{ .px = &buf, .w = 400, .h = 300, .stride = 1600 };
    try std.testing.expectEqual(@as(u32, 2), d.pixels(f));
    try std.testing.expectEqual(@as(u32, 1), d.pixels(f)); // the third; secure is skipped without cost
    try std.testing.expectEqual(@as(u32, 0), d.pixels(f));
    try std.testing.expect(d.nodes[d.store.find(4).?].fp.valid == 0);
}

test "desk: explicit retarget and age expiry drop stale windows" {
    var t = try TestDesk.init(.{});
    defer t.deinit();
    const d = t.d;
    const w = d.updateWindow(0, .{ .window_id = 1, .pid = 1, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 0, .y = 0, .w = 100, .h = 100 } }, "A", "app").?;
    d.beginSnapshot(w);
    _ = d.upsert(1000, w, testUp(1, 0, 2, abi.AxFlag.enabled, .{ .x = 5, .y = 5, .w = 20, .h = 20 }, "Go", ""));
    d.endSnapshot(1000, w);
    try std.testing.expectEqual(@as(u32, 0), d.expire(1500, 1000));
    try std.testing.expect(d.wins[w].live);
    try std.testing.expectEqual(@as(u32, 1), d.expire(5000, 1000));
    try std.testing.expect(!d.wins[w].live and d.store.count == 0);
    const w2 = d.updateWindow(0, .{ .window_id = 2, .pid = 1, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 0, .y = 0, .w = 100, .h = 100 } }, "B", "app").?;
    d.beginSnapshot(w2);
    _ = d.upsert(1, w2, testUp(7, 0, 2, abi.AxFlag.enabled, .{ .x = 5, .y = 5, .w = 20, .h = 20 }, "Go", ""));
    d.endSnapshot(1, w2);
    d.dropAll();
    try std.testing.expect(d.store.count == 0 and !d.wins[w2].live);
}
