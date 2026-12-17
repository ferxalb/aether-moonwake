//! Element store tests.
const std = @import("std");
const abi = @import("abi.zig");
const policy = @import("policy.zig");
const hub_elements = @import("elements.zig");

const Element = hub_elements.Element;
const Store = hub_elements.Store;
const testing = hub_elements.testing;

pub const TestStore = struct {
    elems: [64]Element = undefined,
    live: [64]bool = undefined,
    index: [128]u32 = undefined,
    free: [64]u32 = undefined,
    rem: [8]Store.Removal = undefined,
    s: Store = undefined,
    pub fn init(t: *TestStore) *Store {
        t.s.init(&t.elems, &t.live, &t.index, &t.free, &t.rem);
        return &t.s;
    }
};

pub fn up(id: u64, label: []const u8, value: []const u8, x: i32) abi.AxUpsert {
    return .{ .id = id, .role = 1, .frame = .{ .x = x, .y = 0, .w = 10, .h = 10 }, .label = .{ .ptr = label.ptr, .len = @intCast(label.len) }, .value = .{ .ptr = value.ptr, .len = @intCast(value.len) } };
}

test "upsert/remove/find with churn beyond capacity stays consistent" {
    var t: TestStore = .{};
    const s = t.init();
    var prng = std.Random.DefaultPrng.init(3);
    const rnd = prng.random();
    var shadow = std.AutoHashMap(u64, void).init(testing.allocator);
    defer shadow.deinit();
    var ver: u64 = 1;
    for (0..20000) |_| {
        ver += 1;
        const id = rnd.intRangeAtMost(u64, 1, 200);
        if (rnd.boolean()) {
            const ch = s.upsert(up(id, "a", "b", 0), ver);
            if (ch.full) {
                try testing.expect(!shadow.contains(id));
                try testing.expectEqual(@as(u32, 64), s.count);
            } else try shadow.put(id, {});
        } else {
            const removed = s.remove(id, ver);
            try testing.expectEqual(shadow.contains(id), removed);
            _ = shadow.remove(id);
        }
        try testing.expectEqual(@as(u32, @intCast(shadow.count())), s.count);
    }
    var it = shadow.keyIterator();
    while (it.next()) |k| try testing.expect(s.find(k.*) != null);
}

test "versions: geometry vs content, no-op upsert keeps version" {
    var t: TestStore = .{};
    const s = t.init();
    _ = s.upsert(up(1, "Send", "", 0), 5);
    try testing.expectEqual(@as(u64, 5), s.get(1).?.geom_ver);
    const ch = s.upsert(up(1, "Send", "", 0), 6);
    try testing.expect(!ch.geometry and !ch.content);
    try testing.expectEqual(@as(u64, 5), s.get(1).?.ver);
    _ = s.upsert(up(1, "Send", "x", 0), 7);
    try testing.expectEqual(@as(u64, 5), s.get(1).?.geom_ver);
    try testing.expectEqual(@as(u64, 7), s.get(1).?.ver);
    _ = s.upsert(up(1, "Send", "x", 3), 8);
    try testing.expectEqual(@as(u64, 8), s.get(1).?.geom_ver);
}

test "delta output: escaping, whole lines only, removals, resync after overflow" {
    var t: TestStore = .{};
    const s = t.init();
    _ = s.upsert(up(1, "Say \"hi\"\n", "a\\b", 0), 2);
    var buf: [256]u8 = undefined;
    const n = s.delta(0, &buf);
    try testing.expectEqualStrings("+1 1 0,0,10,10 \"Say \\\"hi\\\"\\n\" \"a\\\\b\"\n", buf[0..n]);
    // too-small buffer: required size returned, no partial line written
    var small: [10]u8 = @splat(0xAA);
    try testing.expectEqual(n, s.delta(0, &small));
    _ = s.remove(1, 3);
    const n2 = s.delta(2, &buf);
    try testing.expectEqualStrings("-1\n", buf[0..n2]);
    for (0..20) |i| {
        _ = s.upsert(up(100 + i, "x", "", 0), 10 + i);
        _ = s.remove(100 + i, 10 + i);
    }
    const n3 = s.delta(2, &buf);
    try testing.expect(std.mem.startsWith(u8, buf[0..n3], "!resync\n"));
}

test "secure values are never stored" {
    var t: TestStore = .{};
    const s = t.init();
    var u = up(9, "Password", "hunter2", 0);
    u.flags = abi.AxFlag.secure;
    _ = s.upsert(u, 1);
    const e = s.get(9).?;
    try testing.expectEqual(@as(u8, 0), e.value_len);
    try testing.expect(std.mem.indexOf(u8, std.mem.asBytes(e), "hunter2") == null);
    var up2 = up(9, "Password", "hunter22", 0);
    up2.flags = abi.AxFlag.secure;
    try testing.expect(s.upsert(up2, 2).content); // length change still noticed
}
