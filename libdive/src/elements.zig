//! Bounded accessibility mirror: element id -> semantic state, with per-element versions so the engine can emit
//! deltas ("what changed since version V") and invalidate actions planned against older geometry.
//! Storage is carved from caller memory; capacity is fixed at create. Overflow is reported, never allocated.
const std = @import("std");
const abi = @import("abi.zig");
const policy = @import("policy.zig");
const Rect = abi.Rect;

pub const label_cap = 64;
pub const value_cap = 96;

pub const Element = struct {
    id: u64,
    parent: u64,
    role: u32,
    flags: u32,
    frame: Rect,
    /// World seq of the last geometry/existence change (invalidates spatial actions).
    geom_ver: u64,
    /// World seq of the last change of any kind (drives AX deltas).
    ver: u64,
    label_hash: u64,
    value_hash: u64,
    label_len: u8,
    value_len: u8,
    truncated: bool,
    /// Untrusted AX: times damage inside this element was not explained by its AX state. Any strike
    /// removes the element from AX cover until it is removed or the mirror is reset.
    strikes: u8,
    /// Untrusted AX: covered content changes since the last pixel spot check.
    audit_ctr: u8,
    label: [label_cap]u8,
    value: [value_cap]u8,
};

pub const Change = struct {
    geometry: bool = false,
    content: bool = false,
    created: bool = false,
    /// Store is full; the element was not recorded.
    full: bool = false,
};

const empty: u32 = 0;
const tomb: u32 = std.math.maxInt(u32);

pub const Store = struct {
    elems: []Element,
    live: []bool,
    index: []u32, // slot+1, 0 empty, maxInt tombstone; len is a power of two >= 2*elems.len
    free: []u32,
    free_len: u32,
    count: u32 = 0,
    tombs: u32 = 0,
    removals: []Removal,
    rem_head: u32 = 0, // ring write position
    rem_len: u32 = 0,
    /// Removal log overflowed since `rem_overflow_ver`; deltas from before that version must be full resyncs.
    rem_overflow_ver: u64 = 0,

    pub const Removal = struct { id: u64, ver: u64 };

    pub fn indexLen(max: u32) u32 {
        return std.math.ceilPowerOfTwoAssert(u32, @max(max, 1) * 2);
    }

    pub fn init(s: *Store, elems: []Element, live: []bool, index: []u32, free: []u32, removals: []Removal) void {
        std.debug.assert(std.math.isPowerOfTwo(index.len) and index.len >= 2 * elems.len);
        s.* = .{ .elems = elems, .live = live, .index = index, .free = free, .free_len = @intCast(free.len), .removals = removals };
        @memset(live, false);
        @memset(index, empty);
        // free stack pops lowest slot first -> deterministic slot assignment
        for (free, 0..) |*f, i| f.* = @intCast(free.len - 1 - i);
    }

    pub fn hashIdPub(id: u64) u64 {
        return hashId(id);
    }

    fn hashId(id: u64) u64 {
        // splitmix64 finalizer: cheap, good avalanche for sequential ids
        var z = id +% 0x9E3779B97F4A7C15;
        z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
        z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
        return z ^ (z >> 31);
    }

    pub fn find(s: *const Store, id: u64) ?u32 {
        const mask = s.index.len - 1;
        var i = hashId(id) & mask;
        var probes: usize = 0;
        while (probes < s.index.len) : (probes += 1) {
            const v = s.index[i];
            if (v == empty) return null;
            if (v != tomb and s.elems[v - 1].id == id) return v - 1;
            i = (i + 1) & mask;
        }
        return null;
    }

    fn insertIndex(s: *Store, id: u64, slot: u32) void {
        const mask = s.index.len - 1;
        var i = hashId(id) & mask;
        while (s.index[i] != empty and s.index[i] != tomb) i = (i + 1) & mask;
        if (s.index[i] == tomb) s.tombs -= 1;
        s.index[i] = slot + 1;
    }

    /// Rebuild the probe index from live slots (bounded O(capacity)); clears tombstones.
    fn rebuildIndex(s: *Store) void {
        @memset(s.index, empty);
        s.tombs = 0;
        for (s.live, 0..) |l, slot| if (l) s.insertIndex(s.elems[slot].id, @intCast(slot));
    }

    pub fn get(s: *const Store, id: u64) ?*const Element {
        const slot = s.find(id) orelse return null;
        return &s.elems[slot];
    }

    pub fn upsert(s: *Store, u: abi.AxUpsert, ver: u64) Change {
        const label = clampBytes(u.label.slice(), label_cap);
        const secure = u.flags & abi.AxFlag.secure != 0;
        // Never retain secure values, not even their hash: only their length (to notice edits).
        const raw_value = u.value.slice();
        const value = if (secure) &[_]u8{} else clampBytes(raw_value, value_cap);
        const lh = std.hash.Wyhash.hash(0, u.label.slice());
        const vh = if (secure) raw_value.len else std.hash.Wyhash.hash(1, raw_value);

        var ch: Change = .{};
        const slot: u32 = if (s.find(u.id)) |existing| existing else blk: {
            if (s.free_len == 0) return .{ .full = true };
            s.free_len -= 1;
            const slot = s.free[s.free_len];
            if ((s.count + s.tombs + 1) * 4 > s.index.len * 3) s.rebuildIndex();
            s.insertIndex(u.id, slot);
            s.live[slot] = true;
            s.count += 1;
            s.elems[slot] = std.mem.zeroes(Element);
            s.elems[slot].id = u.id;
            ch.created = true;
            break :blk slot;
        };
        const e = &s.elems[slot];
        if (ch.created or !rectEq(e.frame, u.frame) or e.parent != u.parent) ch.geometry = true;
        if (ch.created or e.label_hash != lh or e.value_hash != vh or e.role != u.role or e.flags != u.flags) ch.content = true;
        if (!ch.geometry and !ch.content) return ch;
        e.parent = u.parent;
        e.role = u.role;
        e.flags = u.flags;
        e.frame = u.frame;
        e.label_hash = lh;
        e.value_hash = vh;
        e.label_len = @intCast(label.len);
        e.value_len = @intCast(value.len);
        e.truncated = label.len < u.label.len or (!secure and value.len < raw_value.len);
        @memcpy(e.label[0..label.len], label);
        @memcpy(e.value[0..value.len], value);
        e.ver = ver;
        if (ch.geometry) e.geom_ver = ver;
        return ch;
    }

    pub fn remove(s: *Store, id: u64, ver: u64) bool {
        const slot = s.find(id) orelse return false;
        const mask = s.index.len - 1;
        var i = hashId(id) & mask;
        while (s.index[i] != slot + 1) i = (i + 1) & mask;
        s.index[i] = tomb;
        s.tombs += 1;
        s.live[slot] = false;
        s.free[s.free_len] = slot;
        s.free_len += 1;
        s.count -= 1;
        s.logRemoval(id, ver);
        return true;
    }

    fn logRemoval(s: *Store, id: u64, ver: u64) void {
        if (s.removals.len == 0) {
            s.rem_overflow_ver = ver;
            return;
        }
        if (s.rem_len == s.removals.len) s.rem_overflow_ver = s.removals[s.rem_head].ver; // evict oldest
        s.removals[s.rem_head] = .{ .id = id, .ver = ver };
        s.rem_head = @intCast((s.rem_head + 1) % s.removals.len);
        s.rem_len = @min(s.rem_len + 1, @as(u32, @intCast(s.removals.len)));
    }

    pub fn clear(s: *Store, ver: u64) void {
        @memset(s.live, false);
        @memset(s.index, empty);
        for (s.free, 0..) |*f, i| f.* = @intCast(s.free.len - 1 - i);
        s.free_len = @intCast(s.free.len);
        s.count = 0;
        s.tombs = 0;
        s.rem_len = 0;
        s.rem_overflow_ver = ver; // anything older needs a full resync
    }

    /// Serialize elements changed after `from` (and removals) as text lines into `buf`.
    ///   +<id> <role> <x>,<y>,<w>,<h> "<label>" "<value>"[ secure][ trunc]\n
    ///   -<id>\n
    /// Writes only whole lines. Returns the total size required; if > buf.len, the output is incomplete.
    /// If the removal log cannot answer `from`, the output starts with "!resync\n" and lists all live elements.
    pub fn delta(s: *const Store, from: u64, buf: []u8) usize {
        var w = Writer{ .buf = buf };
        const resync = from < s.rem_overflow_ver;
        if (resync) {
            w.lineStart();
            w.str("!resync\n");
            w.lineEnd();
        }
        for (s.elems, s.live) |*e, l| {
            if (!l or (!resync and e.ver <= from)) continue;
            w.lineStart();
            w.str("+");
            w.int(e.id);
            w.str(" ");
            w.int(e.role);
            w.str(" ");
            w.sint(e.frame.x);
            w.str(",");
            w.sint(e.frame.y);
            w.str(",");
            w.sint(e.frame.w);
            w.str(",");
            w.sint(e.frame.h);
            w.str(" \"");
            w.esc(e.label[0..e.label_len]);
            w.str("\" \"");
            w.esc(e.value[0..e.value_len]);
            w.str("\"");
            if (e.flags & abi.AxFlag.secure != 0) w.str(" secure");
            if (e.truncated) w.str(" trunc");
            w.str("\n");
            w.lineEnd();
        }
        if (!resync) {
            var k: u32 = 0;
            while (k < s.rem_len) : (k += 1) {
                const idx = (s.rem_head + @as(u32, @intCast(s.removals.len)) - s.rem_len + k) % @as(u32, @intCast(s.removals.len));
                const r = s.removals[idx];
                if (r.ver <= from) continue;
                w.lineStart();
                w.str("-");
                w.int(r.id);
                w.str("\n");
                w.lineEnd();
            }
        }
        return w.need;
    }

    /// Approximate size of the delta in bytes without writing it.
    pub fn deltaSize(s: *const Store, from: u64) usize {
        return s.delta(from, &.{});
    }

    pub const Match = extern struct {
        id: u64 = 0,
        frame: Rect = .{},
        role: u32 = 0,
        flags: u32 = 0,
        score: u32 = 0,
        risk: u32 = 0,
        exact: u32 = 0,
        _pad: u32 = 0,
    };

    fn isInteractiveRole(role: u32) bool {
        // Matches AccessibilityPAL.roleCode: 2=Button, 3=TextField, 4=TextArea, 6=CheckBox,
        // 7=RadioButton, 8=PopUpButton, 9=MenuItem, 10=Link, 13=Tab, 14=SecureTextField
        return switch (role) {
            2, 3, 4, 6, 7, 8, 9, 10, 13, 14, 15, 17, 18, 22 => true,
            else => false,
        };
    }

    pub fn roleName(role: u32) []const u8 {
        return switch (role) {
            1 => "window",
            2 => "button",
            3 => "textfield",
            4 => "textarea",
            5 => "statictext",
            6 => "checkbox",
            7 => "radiobutton",
            8 => "popupbutton",
            9 => "menuitem",
            10 => "link",
            11 => "scrollarea",
            12 => "group",
            13 => "tab",
            14 => "securetextfield",
            15 => "listitem",
            16 => "cell",
            17 => "slider",
            18 => "spinbutton",
            19 => "menu",
            20 => "toolbar",
            21 => "image",
            22 => "treeitem",
            23 => "dialog",
            else => "",
        };
    }

    /// Smallest live element whose frame contains (x, y), preferring interactive roles: the target a pixel action
    /// lands on, used to bind model clicks to an element (risk classification, geometry staleness, secure fields).
    pub fn hitTest(s: *const Store, x: i32, y: i32) ?u64 {
        var best: ?u64 = null;
        var best_area: i64 = std.math.maxInt(i64);
        var best_interactive = false;
        for (s.elems, s.live) |*e, l| {
            if (!l) continue;
            const f = e.frame;
            if (f.w <= 0 or f.h <= 0 or x < f.x or y < f.y or x >= f.x + f.w or y >= f.y + f.h) continue;
            const area = @as(i64, f.w) * @as(i64, f.h);
            const inter = isInteractiveRole(e.role);
            if ((inter and !best_interactive) or (inter == best_interactive and area < best_area)) {
                best = e.id;
                best_area = area;
                best_interactive = inter;
            }
        }
        return best;
    }

    pub fn isInteractive(role: u32) bool {
        return isInteractiveRole(role);
    }

    /// Pure Zig semantic target matching over the bounded AX mirror.
    /// Zero heap allocations: maintains a sorted top-K list directly in `out`.
    pub fn matchQuery(s: *const Store, raw_query: []const u8, out: []Match) u32 {
        if (out.len == 0 or raw_query.len == 0) return 0;
        var q_start: usize = 0;
        var q_end: usize = raw_query.len;
        while (q_start < q_end and (raw_query[q_start] == ' ' or raw_query[q_start] == '\t')) q_start += 1;
        while (q_end > q_start and (raw_query[q_end - 1] == ' ' or raw_query[q_end - 1] == '\t')) q_end -= 1;
        if (q_end <= q_start) return 0;
        const q = raw_query[q_start..q_end];

        var count: u32 = 0;
        for (s.elems, s.live) |*e, l| {
            if (!l) continue;
            if (e.frame.w < 4 or e.frame.h < 4) continue;
            const secure = (e.flags & abi.AxFlag.secure) != 0;
            const lbl = e.label[0..e.label_len];
            const val = if (secure) &[_]u8{} else e.value[0..e.value_len];
            const rname = roleName(e.role);

            var score: u32 = 0;
            var exact: u32 = 0;
            if (lbl.len > 0 and policy.eqlIgnoreCase(lbl, q)) {
                score = 100;
                exact = 1;
            } else if (lbl.len > 0 and policy.startsWithIgnoreCase(lbl, q)) {
                score = 80;
            } else if (lbl.len > 0 and policy.containsIgnoreCase(lbl, q)) {
                score = 60;
            } else if (val.len > 0 and policy.eqlIgnoreCase(val, q)) {
                score = 50;
            } else if (val.len > 0 and policy.containsIgnoreCase(val, q)) {
                score = 35;
            } else if (rname.len > 0 and policy.eqlIgnoreCase(rname, q)) {
                score = 20;
            }
            if (score == 0) continue;

            if (isInteractiveRole(e.role)) score += 15;
            if ((e.flags & abi.AxFlag.enabled) != 0) score += 5;

            const cand: Match = .{
                .id = e.id,
                .frame = e.frame,
                .role = e.role,
                .flags = e.flags,
                .score = score,
                .risk = policy.classifyRisk(lbl, abi.ActionKind.click, secure),
                .exact = exact,
            };

            // Insertion sort into bounded `out` (highest score, then smallest area).
            const cand_area: i64 = @as(i64, e.frame.w) * @as(i64, e.frame.h);
            var insert_at: u32 = count;
            var j: u32 = 0;
            while (j < count) : (j += 1) {
                const cur = out[j];
                const cur_area: i64 = @as(i64, cur.frame.w) * @as(i64, cur.frame.h);
                if (cand.score > cur.score or (cand.score == cur.score and cand_area < cur_area)) {
                    insert_at = j;
                    break;
                }
            }
            if (insert_at < out.len) {
                const limit: u32 = if (count < out.len) count else @intCast(out.len - 1);
                var k: u32 = limit;
                while (k > insert_at) : (k -= 1) {
                    out[k] = out[k - 1];
                }
                out[insert_at] = cand;
                if (count < out.len) count += 1;
            }
        }
        return count;
    }
};

fn rectEq(a: Rect, b: Rect) bool {
    return a.x == b.x and a.y == b.y and a.w == b.w and a.h == b.h;
}

/// Truncate to `cap` bytes without splitting a UTF-8 sequence.
fn clampBytes(b: []const u8, cap: usize) []const u8 {
    if (b.len <= cap) return b;
    var n = cap;
    while (n > 0 and (b[n] & 0xC0) == 0x80) n -= 1;
    return b[0..n];
}

/// Bounded writer: counts the required size, writes only whole lines that fit.
const Writer = struct {
    buf: []u8,
    pos: usize = 0, // committed bytes
    need: usize = 0,
    cur: usize = 0, // write cursor within the current line (absolute in buf)
    overflow: bool = false,
    fn lineStart(w: *Writer) void {
        w.cur = w.pos;
    }
    fn lineEnd(w: *Writer) void {
        if (!w.overflow and w.cur <= w.buf.len) w.pos = w.cur else w.overflow = true;
    }
    fn put(w: *Writer, c: u8) void {
        w.need += 1;
        if (w.overflow) return;
        if (w.cur < w.buf.len) w.buf[w.cur] = c;
        w.cur += 1;
    }
    fn str(w: *Writer, s: []const u8) void {
        for (s) |c| w.put(c);
    }
    fn int(w: *Writer, v: u64) void {
        var tmp: [20]u8 = undefined;
        var i: usize = tmp.len;
        var x = v;
        while (true) {
            i -= 1;
            tmp[i] = @intCast('0' + x % 10);
            x /= 10;
            if (x == 0) break;
        }
        w.str(tmp[i..]);
    }
    fn sint(w: *Writer, v: i32) void {
        if (v < 0) {
            w.put('-');
            w.int(@intCast(-@as(i64, v)));
        } else w.int(@intCast(v));
    }
    fn esc(w: *Writer, s: []const u8) void {
        for (s) |c| switch (c) {
            '"' => w.str("\\\""),
            '\\' => w.str("\\\\"),
            '\n' => w.str("\\n"),
            0...9, 11...31, 127 => w.put(' '),
            else => w.put(c),
        };
    }
};

// ------------------------------------------------------------------ tests
const testing = std.testing;

const TestStore = struct {
    elems: [64]Element = undefined,
    live: [64]bool = undefined,
    index: [128]u32 = undefined,
    free: [64]u32 = undefined,
    rem: [8]Store.Removal = undefined,
    s: Store = undefined,
    fn init(t: *TestStore) *Store {
        t.s.init(&t.elems, &t.live, &t.index, &t.free, &t.rem);
        return &t.s;
    }
};

fn up(id: u64, label: []const u8, value: []const u8, x: i32) abi.AxUpsert {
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
