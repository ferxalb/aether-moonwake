//! Desk element snapshots: upserts, spatial index, incremental updates and lookups.
const std = @import("std");
const abi = @import("abi.zig");
const damage = @import("damage.zig");
const elements = @import("elements.zig");
const vision = @import("vision.zig");
const policy = @import("policy.zig");
const hub_desk = @import("desk.zig");

const Rect = hub_desk.Rect;
const no_win = hub_desk.no_win;
const no_slot = hub_desk.no_slot;
const spatial_bands = hub_desk.spatial_bands;
const NodeFlag = hub_desk.NodeFlag;
const Node = hub_desk.Node;
const Desk = hub_desk.Desk;
const win = hub_desk.Desk.win;
const removeSlot = hub_desk.Desk.removeSlot;
const relRect = hub_desk.Desk.relRect;
const pixels = hub_desk.Desk.pixels;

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
    const old_win = n.win;
    const transferred = !ch.created and old_win != no_win and old_win != slot;
    if (ch.created or transferred) {
        if (transferred and old_win < d.wins.len) {
            d.wins[old_win].n_nodes -|= 1;
            d.wins[old_win].spatial_valid = false;
        }
        const gen = n.gen;
        n.* = .{};
        n.gen = gen +% 1;
        n.nflags |= NodeFlag.fp_dirty;
        d.wins[slot].n_nodes += 1;
    }
    n.win = slot;
    n.nflags |= NodeFlag.seen;
    if (ch.created or transferred or ch.geometry or ch.content) {
        d.seq += 1;
        // The store stamped `before + 1`; keep desk seq in step so versions are comparable.
        d.store.elems[es].ver = d.seq;
        if (ch.created or transferred or ch.geometry) d.store.elems[es].geom_ver = d.seq;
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
        d.dup_cnt[ds] +|= 1;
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
    w.ax_ver = d.seq;
    w.ax_ns = now;
    w.spatial_valid = false; // rebuilt once by the next resolveAnchor instead of O(M*N) on event bursts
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
        d.wins[wslot].spatial_valid = false;
    }
    return true;
}

pub fn dupSlot(d: *Desk, key: u64) usize {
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
