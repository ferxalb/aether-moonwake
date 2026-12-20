//! Bounded accessibility mirror: element id -> semantic state, with per-element versions so the engine can emit
//! deltas ("what changed since version V") and invalidate actions planned against older geometry.
//! Storage is carved from caller memory; capacity is fixed at create. Overflow is reported, never allocated.
const std = @import("std");
const abi = @import("abi.zig");
const policy = @import("policy.zig");
const elements_query = @import("elements_query.zig");
const elements_test = @import("elements_test.zig");
const TestStore = elements_test.TestStore;
const up = elements_test.up;
pub const Rect = abi.Rect;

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
    /// Untrusted AX: covered content changes since the last pixel spot check.
    audit_ctr: u32,
    label_len: u8,
    value_len: u8,
    truncated: bool,
    /// Untrusted AX: times damage inside this element was not explained by its AX state. Any strike
    /// removes the element from AX cover until it is removed or the mirror is reset.
    strikes: u8,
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

    pub fn insertIndex(s: *Store, id: u64, slot: u32) void {
        const mask = s.index.len - 1;
        var i = hashId(id) & mask;
        while (s.index[i] != empty and s.index[i] != tomb) i = (i + 1) & mask;
        if (s.index[i] == tomb) s.tombs -= 1;
        s.index[i] = slot + 1;
    }

    /// Rebuild the probe index from live slots (bounded O(capacity)); clears tombstones.
    pub fn rebuildIndex(s: *Store) void {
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
        e.truncated = label.len < u.label.len or (!secure and (value.len < raw_value.len or u.flags & abi.AxFlag.value_truncated != 0));
        @memcpy(e.label[0..label.len], label);
        if (secure) @memset(&e.value, 0) else @memcpy(e.value[0..value.len], value);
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

    pub fn logRemoval(s: *Store, id: u64, ver: u64) void {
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

    // Members implemented in part files; call sites are unchanged.
    pub const Match = elements_query.Match;
    pub const isInteractiveRole = elements_query.isInteractiveRole;
    pub const roleName = elements_query.roleName;
    pub const hitTest = elements_query.hitTest;
    pub const isInteractive = elements_query.isInteractive;
    pub const matchQuery = elements_query.matchQuery;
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
    pub fn lineStart(w: *Writer) void {
        w.cur = w.pos;
    }
    pub fn lineEnd(w: *Writer) void {
        if (!w.overflow and w.cur <= w.buf.len) w.pos = w.cur else w.overflow = true;
    }
    pub fn put(w: *Writer, c: u8) void {
        w.need += 1;
        if (w.overflow) return;
        if (w.cur < w.buf.len) w.buf[w.cur] = c;
        w.cur += 1;
    }
    pub fn str(w: *Writer, s: []const u8) void {
        for (s) |c| w.put(c);
    }
    pub fn int(w: *Writer, v: u64) void {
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
    pub fn sint(w: *Writer, v: i32) void {
        if (v < 0) {
            w.put('-');
            w.int(@intCast(-@as(i64, v)));
        } else w.int(@intCast(v));
    }
    pub fn esc(w: *Writer, s: []const u8) void {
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
pub const testing = std.testing;

test {
    _ = elements_query;
    _ = elements_test;
}
