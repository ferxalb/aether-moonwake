//! Desk damage, pixel fingerprints, stability and snapshot-bound references.
const std = @import("std");
const abi = @import("abi.zig");
const damage = @import("damage.zig");
const elements = @import("elements.zig");
const vision = @import("vision.zig");
const policy = @import("policy.zig");
const hub_desk = @import("desk.zig");

const Rect = hub_desk.Rect;
const no_win = hub_desk.no_win;
const NodeFlag = hub_desk.NodeFlag;
const Desk = hub_desk.Desk;
const intersects = hub_desk.intersects;
const win = hub_desk.Desk.win;
const nodeAt = hub_desk.Desk.nodeAt;
const elem = hub_desk.Desk.elem;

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
pub const ref_seq_mask: u64 = (1 << ref_seq_bits) - 1;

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
