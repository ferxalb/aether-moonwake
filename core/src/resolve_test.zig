//! Resolver tests.
const std = @import("std");
const abi = @import("abi.zig");
const desk_mod = @import("desk.zig");
const elements = @import("elements.zig");
const policy = @import("policy.zig");
const vision = @import("vision.zig");
const Desk = desk_mod.Desk;
const testing = std.testing;
const TestDesk = desk_mod.TestDesk;
const hub_resolve = @import("resolve.zig");

const Rect = hub_resolve.Rect;
const makeAnchor = hub_resolve.makeAnchor;
const Status = hub_resolve.Status;
const Evidence = hub_resolve.Evidence;
const likely_margin = hub_resolve.likely_margin;
const resolveAnchor = hub_resolve.resolveAnchor;
const parseQuery = hub_resolve.parseQuery;
const Hit = hub_resolve.Hit;
const runQuery = hub_resolve.runQuery;
const resolveQuery = hub_resolve.resolveQuery;
const ActionBit = hub_resolve.ActionBit;
const actionsFor = hub_resolve.actionsFor;
const BufWriter = hub_resolve.BufWriter;
const contextText = hub_resolve.contextText;

pub const testUp = desk_mod.testUp;

pub const Fixture = struct {
    t: TestDesk,
    w: u16,

    pub fn init() !Fixture {
        const t = try TestDesk.init(.{});
        const d = t.d;
        const w = d.updateWindow(0, .{ .window_id = 1, .pid = 9, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 100, .y = 50, .w = 600, .h = 400 } }, "Contacts", "contacts").?;
        return .{ .t = t, .w = w };
    }

    /// Rows "alice", "bob", "carol": a label and a Delete button each (repeated controls). `shift` moves the window,
    /// `order` permutes the rows.
    pub fn rows(f: *Fixture, ox: i32, oy: i32, order: [3]u8, now: u64) void {
        const d = f.t.d;
        const names = [_][]const u8{ "alice", "bob", "carol" };
        _ = d.updateWindow(now, .{ .window_id = 1, .pid = 9, .flags = abi.WindowFlag.visible, .bounds = .{ .x = ox, .y = oy, .w = 600, .h = 400 } }, "", "");
        d.beginSnapshot(f.w);
        _ = d.upsert(now, f.w, testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = ox, .y = oy, .w = 600, .h = 400 }, "Contacts", ""));
        _ = d.upsert(now, f.w, testUp(2, 1, 12, abi.AxFlag.enabled, .{ .x = ox + 10, .y = oy + 40, .w = 580, .h = 300 }, "", ""));
        for (order, 0..) |who, i| {
            const y = oy + 50 + @as(i32, @intCast(i)) * 40;
            const id: u64 = 100 + @as(u64, who);
            _ = d.upsert(now, f.w, testUp(id * 10, 2, 5, abi.AxFlag.enabled, .{ .x = ox + 20, .y = y, .w = 120, .h = 24 }, names[who], ""));
            _ = d.upsert(now, f.w, testUp(id * 10 + 1, 2, 2, abi.AxFlag.enabled, .{ .x = ox + 400, .y = y, .w = 80, .h = 24 }, "Delete", ""));
            _ = d.upsert(now, f.w, testUp(id * 10 + 2, 2, 2, abi.AxFlag.enabled, .{ .x = ox + 490, .y = y, .w = 80, .h = 24 }, "Edit", ""));
        }
        d.endSnapshot(now, f.w);
    }

    pub fn slotOf(f: *Fixture, id: u64) u32 {
        return f.t.d.store.find(id).?;
    }
};

test "anchor survives window move, resize and row reordering by context, not by position" {
    var f = try Fixture.init();
    defer f.t.deinit();
    const d = f.t.d;
    f.rows(100, 50, .{ 0, 1, 2 }, 10);
    const bob_delete_id: u64 = 1010 + 1;
    const a = makeAnchor(d, f.slotOf(bob_delete_id), null).?;
    // identical state resolves exactly to the same control
    const r0 = resolveAnchor(d, &a, 20, null);
    try testing.expectEqual(Status.exact, r0.status);
    try testing.expectEqual(f.slotOf(bob_delete_id), r0.slot);
    // window moved: still exact
    f.rows(400, 200, .{ 0, 1, 2 }, 30);
    const r1 = resolveAnchor(d, &a, 40, null);
    try testing.expectEqual(Status.exact, r1.status);
    try testing.expectEqual(f.slotOf(bob_delete_id), r1.slot);
    // rows reordered: bob's Delete is now the first row. Position and ordinal both point at the wrong row; the
    // neighbouring label must win.
    f.rows(400, 200, .{ 1, 0, 2 }, 50);
    const r2 = resolveAnchor(d, &a, 60, null);
    try testing.expect(r2.status == .exact or r2.status == .likely);
    try testing.expectEqual(f.slotOf(bob_delete_id), r2.slot);
    // bob removed: must not fall back to another row's Delete button
    d.beginSnapshot(f.w);
    _ = d.upsert(70, f.w, testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = 400, .y = 200, .w = 600, .h = 400 }, "Contacts", ""));
    _ = d.upsert(70, f.w, testUp(2, 1, 12, abi.AxFlag.enabled, .{ .x = 410, .y = 240, .w = 580, .h = 300 }, "", ""));
    _ = d.upsert(70, f.w, testUp(1000, 2, 5, abi.AxFlag.enabled, .{ .x = 420, .y = 250, .w = 120, .h = 24 }, "alice", ""));
    _ = d.upsert(70, f.w, testUp(1001, 2, 2, abi.AxFlag.enabled, .{ .x = 800, .y = 250, .w = 80, .h = 24 }, "Delete", ""));
    _ = d.upsert(70, f.w, testUp(1020, 2, 5, abi.AxFlag.enabled, .{ .x = 420, .y = 290, .w = 120, .h = 24 }, "carol", ""));
    _ = d.upsert(70, f.w, testUp(1021, 2, 2, abi.AxFlag.enabled, .{ .x = 800, .y = 290, .w = 80, .h = 24 }, "Delete", ""));
    d.endSnapshot(70, f.w);
    const r3 = resolveAnchor(d, &a, 80, null);
    try testing.expect(r3.status != .exact);
}

test "ambiguity is reported, never guessed" {
    var f = try Fixture.init();
    defer f.t.deinit();
    const d = f.t.d;
    // two "Delete" buttons with no distinguishing context
    d.beginSnapshot(f.w);
    _ = d.upsert(1, f.w, testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = 100, .y = 50, .w = 600, .h = 400 }, "Contacts", ""));
    _ = d.upsert(1, f.w, testUp(2, 1, 2, abi.AxFlag.enabled, .{ .x = 120, .y = 100, .w = 80, .h = 24 }, "Delete", ""));
    _ = d.upsert(1, f.w, testUp(3, 1, 2, abi.AxFlag.enabled, .{ .x = 120, .y = 104, .w = 80, .h = 24 }, "Delete", ""));
    d.endSnapshot(1, f.w);
    var a = makeAnchor(d, d.store.find(2).?, null).?;
    a.dup_n = 1; // an anchor recorded before the duplicate appeared
    a.sib_ord = 0;
    const r = resolveAnchor(d, &a, 2, null);
    try testing.expect(r.status == .ambiguous or r.status == .likely);
    if (r.status == .likely) try testing.expect(r.score - r.second >= likely_margin);
    // query level: "Delete" without disambiguation is ambiguous
    const q = parseQuery("button Delete");
    const ans = resolveQuery(d, &q);
    try testing.expectEqual(Status.ambiguous, ans.status);
    // nth picks deterministically
    const q2 = parseQuery("button Delete nth:2");
    const a2 = resolveQuery(d, &q2);
    try testing.expect(a2.status != .ambiguous and a2.status != .missing);
}

test "query language: roles, relations, windows, text search" {
    var f = try Fixture.init();
    defer f.t.deinit();
    const d = f.t.d;
    f.rows(100, 50, .{ 0, 1, 2 }, 10);
    var hits: [8]Hit = undefined;
    // button right of bob
    const q1 = parseQuery("button right of \"bob\"");
    try testing.expect(!q1.bad);
    const n1 = runQuery(d, &q1, &hits);
    try testing.expect(n1 >= 1);
    // the nearest button to the right of bob's label is bob's Delete (1011) in a clean row
    try testing.expectEqual(f.slotOf(1011), hits[0].slot);
    // role + window filter
    const q2 = parseQuery("link Edit in Contacts");
    try testing.expectEqual(@as(u32, 0), runQuery(d, &q2, &hits));
    const q3 = parseQuery("role:button Edit in \"Contacts\"");
    try testing.expectEqual(@as(u32, 3), runQuery(d, &q3, &hits));
    const q4 = parseQuery("Edit below \"alice\"");
    // buttons below alice's label in the same column: none (label column), relation requires horizontal overlap
    _ = runQuery(d, &q4, &hits);
    // text search finds labels case-insensitively
    const q5 = parseQuery("CAROL");
    const n5 = runQuery(d, &q5, &hits);
    try testing.expect(n5 >= 1);
    try testing.expectEqual(f.slotOf(1020), hits[0].slot);
    // garbage and empty input are rejected, not guessed
    try testing.expect(parseQuery("").bad);
    try testing.expect(parseQuery("right of").bad);
    try testing.expectEqual(@as(u32, 0), runQuery(d, &parseQuery("   "), &hits));
    // bounded output
    var small: [2]Hit = undefined;
    try testing.expectEqual(@as(u32, 2), runQuery(d, &parseQuery("button"), &small));
}

test "occluded windows are flagged and pixel actions are not offered" {
    var f = try Fixture.init();
    defer f.t.deinit();
    const d = f.t.d;
    f.rows(100, 50, .{ 0, 1, 2 }, 10);
    const a = makeAnchor(d, f.slotOf(1011), null).?;
    try testing.expectEqual(@as(u16, 0), resolveAnchor(d, &a, 11, null).evidence & Evidence.occluded);
    const slot_before = actionsFor(d, f.slotOf(1011));
    try testing.expect(slot_before & ActionBit.click_at != 0 and slot_before & ActionBit.press != 0);
    // a second window raised over the first
    _ = d.updateWindow(12, .{ .window_id = 2, .pid = 3, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 0, .y = 0, .w = 1280, .h = 720 } }, "Cover", "cover");
    const r = resolveAnchor(d, &a, 13, null);
    try testing.expect(r.evidence & Evidence.occluded != 0);
    const act = actionsFor(d, f.slotOf(1011));
    try testing.expect(act & ActionBit.click_at == 0);
    try testing.expect(act & ActionBit.press != 0); // semantic action does not need pixels
}

test "visual conflict flags misleading accessibility data" {
    var f = try Fixture.init();
    defer f.t.deinit();
    const d = f.t.d;
    f.rows(100, 50, .{ 0, 1, 2 }, 10);
    // frame with a distinctive control at bob's Delete rect
    var buf: [1280 * 720 * 4]u8 = undefined;
    @memset(&buf, 230);
    const fr: vision.Frame = .{ .px = &buf, .w = 1280, .h = 720, .stride = 1280 * 4 };
    const e = d.elem(f.slotOf(1011)).?;
    drawGlyphs(&buf, e.frame, 3);
    _ = d.pixels(fr);
    const a = makeAnchor(d, f.slotOf(1011), fr).?;
    try testing.expect(a.fp.valid != 0);
    // pixels at that rect change completely (the control is not what the label claims)
    @memset(&buf, 230);
    drawGlyphs(&buf, e.frame, 11);
    d.nodes[f.slotOf(1011)].nflags |= desk_mod.NodeFlag.fp_dirty;
    _ = d.pixels(fr);
    const r = resolveAnchor(d, &a, 20, fr);
    try testing.expectEqual(Status.suspect, r.status);
    try testing.expect(r.evidence & Evidence.visual_conflict != 0);
}

pub fn drawGlyphs(buf: []u8, r: Rect, seed: u32) void {
    var s = seed *% 2654435761 +% 99;
    var k: u32 = 0;
    while (k < 7) : (k += 1) {
        s = s *% 1103515245 +% 12345;
        const bx: i32 = r.x + 3 + @as(i32, @intCast((s >> 16) % @as(u32, @intCast(@max(1, r.w - 12)))));
        const by: i32 = r.y + 2 + @as(i32, @intCast((s >> 8) % @as(u32, @intCast(@max(1, r.h - 8)))));
        var y: i32 = by;
        while (y < by + 3) : (y += 1) {
            var x: i32 = bx;
            while (x < bx + 8) : (x += 1) {
                const i = (@as(usize, @intCast(y)) * 1280 + @as(usize, @intCast(x))) * 4;
                buf[i] = 20;
                buf[i + 1] = 20;
                buf[i + 2] = 20;
            }
        }
    }
}

test "context text is compact, bounded, snapshot-bound and hides secure values" {
    var f = try Fixture.init();
    defer f.t.deinit();
    const d = f.t.d;
    f.rows(100, 50, .{ 0, 1, 2 }, 10);
    d.beginSnapshot(f.w);
    _ = d.upsert(11, f.w, testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = 100, .y = 50, .w = 600, .h = 400 }, "Contacts", ""));
    _ = d.upsert(11, f.w, testUp(9000, 1, 14, abi.AxFlag.enabled | abi.AxFlag.secure, .{ .x = 120, .y = 300, .w = 200, .h = 24 }, "Password", "hunter2"));
    // Closed-menu items: AT-SPI reports a sentinel position far off screen, or the offscreen state.
    _ = d.upsert(11, f.w, testUp(9001, 1, 9, abi.AxFlag.enabled | abi.AxFlag.has_action, .{ .x = -2147483171, .y = -2147483453, .w = 1, .h = 1 }, "Quit", ""));
    _ = d.upsert(11, f.w, testUp(9002, 1, 9, abi.AxFlag.enabled | abi.AxFlag.offscreen, .{ .x = 120, .y = 340, .w = 80, .h = 20 }, "Preferences", ""));
    d.endSnapshot(11, f.w);
    var buf: [4096]u8 = undefined;
    var w: BufWriter = .{ .buf = &buf };
    contextText(d, .{ .now = 1000 }, &w);
    try testing.expect(!w.overflow);
    try testing.expect(std.mem.indexOf(u8, w.slice(), "hunter2") == null);
    try testing.expect(std.mem.indexOf(u8, w.slice(), "\"Password\"") != null);
    try testing.expect(std.mem.indexOf(u8, w.slice(), " secure") != null);
    try testing.expect(std.mem.indexOf(u8, w.slice(), "Quit") == null);
    try testing.expect(std.mem.indexOf(u8, w.slice(), "Preferences") == null);
    // a tiny buffer overflows safely
    var tiny: [64]u8 = undefined;
    var tw: BufWriter = .{ .buf = &tiny };
    contextText(d, .{}, &tw);
    try testing.expect(tw.overflow);
    // delta since the last change lists only what changed
    var dbuf: [2048]u8 = undefined;
    var dw: BufWriter = .{ .buf = &dbuf };
    contextText(d, .{ .since = d.seq - 1 }, &dw);
    try testing.expect(std.mem.indexOf(u8, dw.slice(), "Delete") == null);
}

test "repeated rows in separate row containers resolve by their row label" {
    var f = try Fixture.init();
    defer f.t.deinit();
    const d = f.t.d;
    const names = [_][]const u8{ "Alpha", "Bravo", "Charlie", "Delta", "Echo", "Foxtrot", "Golf", "Hotel" };
    d.beginSnapshot(f.w);
    _ = d.upsert(1, f.w, testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = 100, .y = 50, .w = 600, .h = 500 }, "Rows", ""));
    _ = d.upsert(1, f.w, testUp(2, 1, 12, abi.AxFlag.enabled, .{ .x = 110, .y = 90, .w = 400, .h = 400 }, "", ""));
    for (names, 0..) |n, i| {
        const y: i32 = 100 + @as(i32, @intCast(i)) * 36;
        const base: u64 = 100 + i * 10;
        _ = d.upsert(1, f.w, testUp(base, 2, 12, abi.AxFlag.enabled, .{ .x = 110, .y = y, .w = 400, .h = 34 }, "", ""));
        _ = d.upsert(1, f.w, testUp(base + 1, base, 5, abi.AxFlag.enabled, .{ .x = 120, .y = y, .w = 120, .h = 34 }, n, ""));
        _ = d.upsert(1, f.w, testUp(base + 2, base, 2, abi.AxFlag.enabled, .{ .x = 246, .y = y, .w = 68, .h = 34 }, "Open", ""));
        _ = d.upsert(1, f.w, testUp(base + 3, base, 2, abi.AxFlag.enabled, .{ .x = 320, .y = y, .w = 75, .h = 34 }, "Delete", ""));
    }
    d.endSnapshot(1, f.w);
    const golf_open: u64 = 100 + 6 * 10 + 2;
    const a = makeAnchor(d, d.store.find(golf_open).?, null).?;
    const r = resolveAnchor(d, &a, 5, null);
    try testing.expectEqual(Status.exact, r.status);
    try testing.expectEqual(d.store.find(golf_open).?, r.slot);
}

test "wrapper deduplication uses correct role codes for interactive controls vs static text" {
    const isWrapperRole = @import("resolve_answer.zig").isWrapperRole;
    try testing.expect(isWrapperRole(5)); // statictext
    try testing.expect(isWrapperRole(12)); // group
    try testing.expect(isWrapperRole(21)); // image
    try testing.expect(!isWrapperRole(6)); // checkbox
    try testing.expect(!isWrapperRole(10)); // link
    try testing.expect(!isWrapperRole(13)); // tab
    var f = try Fixture.init();
    defer f.t.deinit();
    const d = f.t.d;
    d.beginSnapshot(f.w);
    _ = d.upsert(1, f.w, testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = 0, .y = 0, .w = 400, .h = 200 }, "Win", ""));
    // Button containing a checkbox with the same label: must stay ambiguous, not deduplicated.
    _ = d.upsert(1, f.w, testUp(2, 1, 2, abi.AxFlag.enabled, .{ .x = 10, .y = 10, .w = 100, .h = 40 }, "Accept", ""));
    _ = d.upsert(1, f.w, testUp(3, 2, 6, abi.AxFlag.enabled, .{ .x = 12, .y = 12, .w = 90, .h = 36 }, "Accept", ""));
    // Link wrapping an identical link: must deduplicate to one hit.
    _ = d.upsert(1, f.w, testUp(4, 1, 10, abi.AxFlag.enabled, .{ .x = 10, .y = 80, .w = 100, .h = 30 }, "Docs", ""));
    _ = d.upsert(1, f.w, testUp(5, 4, 10, abi.AxFlag.enabled, .{ .x = 10, .y = 80, .w = 100, .h = 30 }, "Docs", ""));
    d.endSnapshot(1, f.w);
    const q1 = parseQuery("Accept");
    try testing.expectEqual(Status.ambiguous, resolveQuery(d, &q1).status);
    const q2 = parseQuery("Docs");
    try testing.expectEqual(Status.exact, resolveQuery(d, &q2).status);
}
