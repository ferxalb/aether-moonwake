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
const desk_windows = @import("desk_windows.zig");
const desk_snapshot = @import("desk_snapshot.zig");
const desk_pixels = @import("desk_pixels.zig");
const desk_test = @import("desk_test.zig");
pub const TestDesk = desk_test.TestDesk;
pub const appHash = desk_windows.appHash;
pub const testUp = desk_test.testUp;
pub const Rect = abi.Rect;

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


    // Members implemented in part files; call sites are unchanged.
    pub const findWin = desk_windows.findWin;
    pub const win = desk_windows.win;
    pub const stripTitle = desk_windows.stripTitle;
    pub const updateWindow = desk_windows.updateWindow;
    pub const raise = desk_windows.raise;
    pub const setStacking = desk_windows.setStacking;
    pub const renumberZ = desk_windows.renumberZ;
    pub const setFocus = desk_windows.setFocus;
    pub const closeWindow = desk_windows.closeWindow;
    pub const dropAll = desk_windows.dropAll;
    pub const expire = desk_windows.expire;
    pub const dropWindow = desk_windows.dropWindow;
    pub const removeSlot = desk_windows.removeSlot;
    pub const recomputeVisibility = desk_windows.recomputeVisibility;
    pub const coveredAbove = desk_windows.coveredAbove;
    pub const topWindowAt = desk_windows.topWindowAt;
    pub const reproject = desk_windows.reproject;
    pub const relRect = desk_windows.relRect;
    pub const beginSnapshot = desk_snapshot.beginSnapshot;
    pub const upsert = desk_snapshot.upsert;
    pub const endSnapshot = desk_snapshot.endSnapshot;
    pub const bandOf = desk_snapshot.bandOf;
    pub const rebuildSpatial = desk_snapshot.rebuildSpatial;
    pub const upsertIncremental = desk_snapshot.upsertIncremental;
    pub const removeIncremental = desk_snapshot.removeIncremental;
    pub const dupSlot = desk_snapshot.dupSlot;
    pub const semHash = desk_snapshot.semHash;
    pub const nodeAt = desk_snapshot.nodeAt;
    pub const elem = desk_snapshot.elem;
    pub const damageRects = desk_pixels.damageRects;
    pub const pixels = desk_pixels.pixels;
    pub const fingerprintable = desk_pixels.fingerprintable;
    pub const stableMs = desk_pixels.stableMs;
    pub const windowStableMs = desk_pixels.windowStableMs;
    pub const ref_seq_bits = desk_pixels.ref_seq_bits;
    pub const ref_seq_mask = desk_pixels.ref_seq_mask;
    pub const makeRef = desk_pixels.makeRef;
    pub const RefState = desk_pixels.RefState;
    pub const RefCheck = desk_pixels.RefCheck;
    pub const checkRef = desk_pixels.checkRef;
    pub const memoryUsed = desk_pixels.memoryUsed;
};

pub fn intersects(a: Rect, b: Rect) bool {
    return a.w > 0 and a.h > 0 and b.w > 0 and b.h > 0 and
        @as(i64, a.x) < @as(i64, b.x) + b.w and @as(i64, b.x) < @as(i64, a.x) + a.w and
        @as(i64, a.y) < @as(i64, b.y) + b.h and @as(i64, b.y) < @as(i64, a.y) + a.h;
}

// ------------------------------------------------------------------------------------------------ tests


test {
    _ = desk_windows;
    _ = desk_snapshot;
    _ = desk_pixels;
    _ = desk_test;
}
