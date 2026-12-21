//! Desk tests.
const std = @import("std");
const abi = @import("abi.zig");
const damage = @import("damage.zig");
const elements = @import("elements.zig");
const vision = @import("vision.zig");
const policy = @import("policy.zig");
const hub_desk = @import("desk.zig");

const Rect = hub_desk.Rect;
const Config = hub_desk.Config;
const Desk = hub_desk.Desk;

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

test "z-order wrap renumbers, setStacking resets unlisted, and window transfer updates counts and gen" {
    var td = try TestDesk.init(.{ .display_w = 800, .display_h = 600, .tile_px = 32, .max_windows = 8, .max_nodes = 32 });
    defer td.deinit();
    const d = td.d;
    const w1 = d.updateWindow(0, .{ .window_id = 1, .pid = 1, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 0, .y = 0, .w = 100, .h = 100 } }, "W1", "app").?;
    d.z_next = std.math.maxInt(u16);
    const w2 = d.updateWindow(0, .{ .window_id = 2, .pid = 1, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 0, .y = 0, .w = 100, .h = 100 } }, "W2", "app").?;
    try std.testing.expect(d.wins[w2].z > d.wins[w1].z and d.wins[w1].z > 0);

    // setStacking lowers unlisted windows and ignores duplicate IDs.
    const w3 = d.updateWindow(0, .{ .window_id = 3, .pid = 1, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 0, .y = 0, .w = 100, .h = 100 } }, "W3", "app").?;
    d.setStacking(&.{ 1, 1, 3 });
    try std.testing.expect(d.wins[w3].z > d.wins[w1].z and d.wins[w1].z > d.wins[w2].z);

    // Element transfer between windows updates n_nodes on both windows and bumps generation.
    d.beginSnapshot(w1);
    _ = d.upsert(1, w1, testUp(99, 0, 2, abi.AxFlag.enabled, .{ .x = 5, .y = 5, .w = 20, .h = 20 }, "Move", ""));
    d.endSnapshot(1, w1);
    const slot = d.store.find(99).?;
    const old_gen = d.nodes[slot].gen;
    try std.testing.expectEqual(@as(u32, 1), d.wins[w1].n_nodes);
    d.beginSnapshot(w2);
    _ = d.upsert(2, w2, testUp(99, 0, 2, abi.AxFlag.enabled, .{ .x = 5, .y = 5, .w = 20, .h = 20 }, "Move", ""));
    d.endSnapshot(2, w2);
    try std.testing.expectEqual(@as(u32, 0), d.wins[w1].n_nodes);
    try std.testing.expectEqual(@as(u32, 1), d.wins[w2].n_nodes);
    try std.testing.expect(d.nodes[slot].gen != old_gen);
}

test "observe.plan handles max_crops == 0 without underflow" {
    const observe = @import("observe.zig");
    var td = try TestDesk.init(.{ .display_w = 800, .display_h = 600, .tile_px = 32, .max_windows = 8, .max_nodes = 32 });
    defer td.deinit();
    const d = td.d;
    const w = d.updateWindow(0, .{ .window_id = 1, .pid = 1, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 0, .y = 0, .w = 400, .h = 300 } }, "W", "app").?;
    d.beginSnapshot(w);
    _ = d.upsert(1, w, testUp(1, 0, 2, abi.AxFlag.enabled, .{ .x = 10, .y = 10, .w = 40, .h = 30 }, "Ok", ""));
    d.endSnapshot(1, w);
    d.wins[w].dmg_ctr = 5;
    d.wins[w].last_damage_ns = 10;
    const p = observe.plan(d, .{ .goal = .changed, .since_seq = 0, .since_dmg = 0, .max_crops = 0 });
    try std.testing.expectEqual(@as(u8, 0), p.n_rects);
}

test "incremental updates invalidate the spatial index and resolveAnchor rebuilds it once" {
    const resolve = @import("resolve.zig");
    var td = try TestDesk.init(.{ .display_w = 800, .display_h = 600, .tile_px = 32, .max_windows = 8, .max_nodes = 32 });
    defer td.deinit();
    const d = td.d;
    const w = d.updateWindow(0, .{ .window_id = 1, .pid = 1, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 0, .y = 0, .w = 400, .h = 300 } }, "W", "app").?;
    d.beginSnapshot(w);
    _ = d.upsert(1, w, testUp(1, 0, 5, abi.AxFlag.enabled, .{ .x = 10, .y = 10, .w = 60, .h = 30 }, "Name", ""));
    _ = d.upsert(1, w, testUp(2, 0, 2, abi.AxFlag.enabled, .{ .x = 100, .y = 10, .w = 60, .h = 30 }, "Ok", ""));
    d.endSnapshot(1, w);
    const anchor = resolve.makeAnchor(d, d.store.find(2).?, null).?;

    try std.testing.expect(d.upsertIncremental(2, w, testUp(3, 0, 2, abi.AxFlag.enabled, .{ .x = 200, .y = 10, .w = 60, .h = 30 }, "Cancel", "")));
    try std.testing.expect(!d.wins[w].spatial_valid);
    var r = resolve.resolveAnchor(d, &anchor, 3, null);
    try std.testing.expect(d.wins[w].spatial_valid);
    try std.testing.expectEqual(d.store.find(2).?, r.slot);

    try std.testing.expect(d.removeIncremental(4, 3));
    try std.testing.expect(!d.wins[w].spatial_valid);
    r = resolve.resolveAnchor(d, &anchor, 5, null);
    try std.testing.expect(d.wins[w].spatial_valid);
    try std.testing.expectEqual(d.store.find(2).?, r.slot);
}

test "observe.plan clips crops to the display so far-apart frames keep all visible damage" {
    const observe = @import("observe.zig");
    var td = try TestDesk.init(.{ .display_w = 800, .display_h = 600, .tile_px = 32, .max_windows = 8, .max_nodes = 32 });
    defer td.deinit();
    const d = td.d;
    const w = d.updateWindow(0, .{ .window_id = 1, .pid = 1, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 0, .y = 0, .w = 800, .h = 600 } }, "W", "app").?;
    d.beginSnapshot(w);
    // Their unclipped union is wider than an i32 can hold and used to end left of the display's right edge.
    const far = 2_000_000_000;
    _ = d.upsert(1, w, testUp(1, 0, 2, abi.AxFlag.enabled, .{ .x = -far, .y = 10, .w = far + 40, .h = 30 }, "Left", ""));
    _ = d.upsert(1, w, testUp(2, 0, 2, abi.AxFlag.enabled, .{ .x = 30, .y = 10, .w = far, .h = 30 }, "Right", ""));
    _ = d.upsert(1, w, testUp(3, 0, 2, abi.AxFlag.enabled, .{ .x = 900, .y = 10, .w = 40, .h = 30 }, "Hidden", ""));
    d.endSnapshot(1, w);
    const base = d.seq;
    const base_dmg = d.dmg_ctr;
    d.damageRects(5_000_000, &.{.{ .x = 0, .y = 10, .w = 800, .h = 30 }});
    const p = observe.plan(d, .{ .goal = .changed, .since_seq = base, .since_dmg = base_dmg });
    try std.testing.expectEqual(observe.Level.crops, p.level);
    try std.testing.expectEqual(@as(u8, 1), p.n_rects);
    try std.testing.expectEqual(abi.Rect{ .x = 0, .y = 10, .w = 800, .h = 30 }, p.rects[0]);
}
