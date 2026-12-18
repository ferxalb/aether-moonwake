//! Bounded result journal: terminal outcomes, command acknowledgements and correction-to-parent mappings, kept
//! apart from the lossy UI event ring and the latest-only snapshot so a delayed or overflowed consumer can still
//! learn how its request ended.
//!
//! Capacity and overflow policy: `cap` records in a ring, written inside `emitCorrelated` (in practice by the
//! decision thread) under the event mutex and read by any thread under the same mutex. A record for an id
//! already present is updated in place (a local result followed by its `finished` keeps one slot, ending as the
//! terminal record). When the ring is full the oldest record is overwritten and `evicted` is counted; writers
//! never wait (the decision thread must not block on consumers). A consumer that finds no record falls back to
//! the snapshot and then to its own deadline. At one record per request, `cap` requests must end between a
//! request's end and its waiter's next check (waiters poll every 250 ms) before its record can be lost.
const std = @import("std");

pub const cap = 64;
/// Same capacity as an event's text, so journal-first recovery never returns less than the event ring held.
pub const text_cap = @import("runtime_types.zig").text_cap;
/// Waiters that may pin a record at once (must stay well below `cap` so eviction always finds an unpinned victim).
pub const pin_cap = 16;
/// An unpinned record older than this is expired: a consumer must have asked within it.
pub const ttl_ns: u64 = 10 * 60 * std.time.ns_per_s;

/// Longest prefix of `s` that is at most `max` bytes and ends on a UTF-8 code point boundary.
pub fn utf8Prefix(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var n = max;
    while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1; // never cut inside a multi-byte sequence
    return s[0..n];
}

pub const Kind = enum(u8) {
    /// The task finished; `outcome` is the TerminalOutcome backing value, `legacy` the legacy outcome id.
    finished,
    /// A local result under the id (a control acknowledgement, or a local command's result before `finished`);
    /// `legacy` is 0 for success and nonzero for failure.
    local_result,
    /// The request joined `parent` as a correction; follow `parent` for its outcome.
    admitted,
};

pub const Record = struct {
    id: u64 = 0,
    parent: u64 = 0,
    kind: Kind = .finished,
    legacy: u64 = 0,
    outcome: u32 = 0,
    len: u16 = 0,
    t_ns: u64 = 0,
    text: [text_cap]u8 = undefined,

    pub fn textSlice(r: *const Record) []const u8 {
        return r.text[0..r.len];
    }
};

pub const Pin = struct { id: u64 = 0, count: u32 = 0 };

pub const Journal = struct {
    recs: [cap]Record = @splat(.{}),
    head: usize = 0,
    len: usize = 0,
    evicted: u64 = 0,
    pins: [pin_cap]Pin = @splat(.{}),

    comptime {
        // Each directly pinned request can also protect one correction parent; keep slots left for unpinned records.
        if (pin_cap * 2 >= cap) @compileError("pin_cap * 2 must be strictly less than cap");
    }

    /// Protects the records for `id` (and, if `id` is an admitted correction, its parent) from eviction and expiry.
    /// Reference-counted so overlapping waiters never release each other's pin. False when all pin slots are taken.
    /// Caller holds the event mutex.
    pub fn pin(j: *Journal, id: u64) bool {
        if (id == 0) return true;
        for (&j.pins) |*p| if (p.id == id) {
            if (p.count == std.math.maxInt(u32)) return false;
            p.count += 1;
            return true;
        };
        for (&j.pins) |*p| if (p.id == 0) {
            p.* = .{ .id = id, .count = 1 };
            return true;
        };
        return false;
    }

    pub fn unpin(j: *Journal, id: u64) void {
        if (id == 0) return;
        for (&j.pins) |*p| if (p.id == id) {
            if (p.count > 1) {
                p.count -= 1;
            } else {
                p.* = .{};
            }
            return;
        };
    }

    pub fn directlyPinned(j: *const Journal, id: u64) bool {
        if (id == 0) return false;
        for (j.pins) |p| if (p.id == id and p.count > 0) return true;
        return false;
    }

    /// True when `id` is directly pinned or is the parent task of a directly pinned correction record.
    /// Transitive pinning makes correction-parent handoff atomic inside `put(.admitted, ...)` without extra slots.
    pub fn pinned(j: *const Journal, id: u64) bool {
        if (id == 0) return false;
        if (j.directlyPinned(id)) return true;
        var i: usize = 0;
        while (i < j.len) : (i += 1) {
            const r = &j.recs[(j.head + i) % cap];
            if (r.kind == .admitted and r.parent == id and j.directlyPinned(r.id)) return true;
        }
        return false;
    }

    /// Drops an expired unpinned record if any exists, otherwise the oldest unpinned record (the oldest overall
    /// only if every slot were protected, which `pin_cap * 2 < cap` rules out for depth-1 corrections).
    fn evictOne(j: *Journal, now: u64) void {
        var victim: ?usize = null;
        var i: usize = 0;
        while (i < j.len) : (i += 1) {
            const r = &j.recs[(j.head + i) % cap];
            if (j.pinned(r.id)) continue;
            if (now > r.t_ns and now - r.t_ns > ttl_ns) {
                victim = i;
                break;
            }
            if (victim == null) victim = i;
        }
        const idx = victim orelse 0;
        var k = idx;
        while (k > 0) : (k -= 1) j.recs[(j.head + k) % cap] = j.recs[(j.head + k - 1) % cap];
        j.head = (j.head + 1) % cap;
        j.len -= 1;
        j.evicted += 1;
    }

    fn findIndex(j: *const Journal, id: u64) ?usize {
        var i: usize = 0;
        while (i < j.len) : (i += 1) {
            const off = j.len - 1 - i; // newest first
            if (j.recs[(j.head + off) % cap].id == id) return off;
        }
        return null;
    }

    fn find(j: *Journal, id: u64) ?*Record {
        const off = j.findIndex(id) orelse return null;
        return &j.recs[(j.head + off) % cap];
    }

    /// Caller holds the event mutex. `id` 0 is never recorded (no request).
    pub fn put(j: *Journal, now: u64, id: u64, kind: Kind, parent: u64, legacy: u64, outcome: u32, text: []const u8) void {
        if (id == 0) return;
        const r: *Record = if (j.findIndex(id)) |off| blk: {
            const cur = &j.recs[(j.head + off) % cap];
            // A terminal record is final: a later local_result under the same id cannot demote it.
            if (cur.kind == .finished and kind != .finished) return;
            // Move updated slot to the logical tail so eviction stays ordered by last update.
            if (off + 1 < j.len) {
                var k = off;
                while (k + 1 < j.len) : (k += 1) j.recs[(j.head + k) % cap] = j.recs[(j.head + k + 1) % cap];
            }
            break :blk &j.recs[(j.head + j.len - 1) % cap];
        } else blk: {
            if (j.len == cap) j.evictOne(now);
            const slot = &j.recs[(j.head + j.len) % cap];
            j.len += 1;
            break :blk slot;
        };
        r.* = .{ .id = id, .parent = parent, .kind = kind, .legacy = legacy, .outcome = outcome, .t_ns = now };
        const t = utf8Prefix(text, text_cap);
        @memcpy(r.text[0..t.len], t);
        r.len = @intCast(t.len);
    }

    /// Caller holds the event mutex. Copies the record for `id`, if retained.
    pub fn get(j: *Journal, now: u64, id: u64) ?Record {
        const r = j.find(id) orelse return null;
        if (!j.pinned(id) and now > r.t_ns and now - r.t_ns > ttl_ns) return null; // expired
        return r.*;
    }
};

test "journal: updates in place, keeps terminal records final and evicts the oldest when full" {
    var j: Journal = .{};
    j.put(0, 5, .local_result, 0, 0, 0, "Opened");
    j.put(0, 5, .finished, 0, 0, 0, "Opened");
    j.put(0, 5, .local_result, 0, 1, 0, "late");
    try std.testing.expectEqual(@as(usize, 1), j.len);
    try std.testing.expectEqual(Kind.finished, j.get(0, 5).?.kind);
    try std.testing.expectEqualStrings("Opened", j.get(0, 5).?.textSlice());
    j.put(0, 0, .finished, 0, 0, 0, "ignored");
    try std.testing.expect(j.get(0, 0) == null);
    var id: u64 = 100;
    while (id < 100 + cap) : (id += 1) j.put(0, id, .finished, 0, 0, 0, "x");
    try std.testing.expect(j.get(0, 5) == null); // the oldest was overwritten
    try std.testing.expectEqual(@as(u64, 1), j.evicted);
    try std.testing.expect(j.get(0, 100 + cap - 1) != null);
    try std.testing.expectEqual(@as(usize, cap), j.len);
}

test "journal: a correction maps its request to the parent task" {
    var j: Journal = .{};
    j.put(0, 9, .admitted, 4, 0, 0, "correction");
    const r = j.get(0, 9).?;
    try std.testing.expectEqual(Kind.admitted, r.kind);
    try std.testing.expectEqual(@as(u64, 4), r.parent);
}

test "journal: a pinned record survives overflow and expiry; unpinned ones expire" {
    var j: Journal = .{};
    j.put(1, 7, .finished, 0, 0, 0, "waiter outcome");
    try std.testing.expect(j.pin(7));
    var id: u64 = 100;
    while (id < 100 + 3 * cap) : (id += 1) j.put(1, id, .finished, 0, 0, 0, "x");
    try std.testing.expect(j.get(1, 7) != null); // pinned: not evicted by 3x capacity of later records
    try std.testing.expect(j.get(1 + ttl_ns + 1, 7) != null); // pinned: not expired either
    j.unpin(7);
    try std.testing.expect(j.get(1 + ttl_ns + 1, 7) == null); // unpinned: expired (or already evicted)
    try std.testing.expect(j.get(1 + ttl_ns + 1, 100 + 3 * cap - 1) == null);
}

test "journal: pin table is bounded and full text capacity and UTF-8 boundaries are preserved" {
    var j: Journal = .{};
    var i: u64 = 1;
    while (i <= pin_cap) : (i += 1) try std.testing.expect(j.pin(i));
    try std.testing.expect(!j.pin(pin_cap + 1)); // explicit: the extra waiter relies on its deadline
    var big: [text_cap + 8]u8 = @splat('a');
    j.put(0, 1, .finished, 0, 0, 0, &big);
    try std.testing.expectEqual(@as(usize, text_cap), j.get(0, 1).?.textSlice().len);
    var mb: [text_cap + 2]u8 = @splat('a');
    mb[text_cap - 1] = 0xC3; // a two-byte sequence straddling the cap
    mb[text_cap] = 0xA9;
    try std.testing.expectEqual(@as(usize, text_cap - 1), utf8Prefix(&mb, text_cap).len);
}

test "journal: refcounted shared pins survive one waiter unpinning" {
    var j: Journal = .{};
    j.put(1, 42, .finished, 0, 0, 0, "shared");
    try std.testing.expect(j.pin(42));
    try std.testing.expect(j.pin(42));
    j.unpin(42);
    var id: u64 = 100;
    while (id < 100 + 2 * cap) : (id += 1) j.put(1, id, .finished, 0, 0, 0, "x");
    try std.testing.expect(j.get(1 + ttl_ns + 1, 42) != null);
    j.unpin(42);
    try std.testing.expect(j.get(1 + ttl_ns + 1, 42) == null);
    j.put(2, 42, .finished, 0, 0, 0, "fresh");
    id = 500;
    while (id < 500 + cap) : (id += 1) j.put(2, id, .finished, 0, 0, 0, "y");
    try std.testing.expect(j.get(2, 42) == null);
}

test "journal: pinning a correction request transitively protects its parent atomically" {
    var j: Journal = .{};
    try std.testing.expect(j.pin(99)); // waiter pins before correction is even emitted
    j.put(1, 50, .finished, 0, 1, 1, "parent done");
    j.put(1, 99, .admitted, 50, 0, 0, "correction");
    var id: u64 = 200;
    while (id < 200 + 3 * cap) : (id += 1) j.put(1, id, .finished, 0, 0, 0, "noise");
    try std.testing.expect(j.get(1 + ttl_ns + 1, 99) != null);
    try std.testing.expect(j.get(1 + ttl_ns + 1, 50) != null);
    j.unpin(99);
    try std.testing.expect(j.get(1 + ttl_ns + 1, 99) == null);
    try std.testing.expect(j.get(1 + ttl_ns + 1, 50) == null);
}

test "journal: updating in place moves to tail and eviction drops expired records first" {
    var j: Journal = .{};
    j.put(100, 1, .local_result, 0, 0, 0, "first");
    j.put(100, 2, .finished, 0, 0, 0, "expired");
    j.put(100 + ttl_ns + 10, 1, .finished, 0, 0, 0, "updated");
    var id: u64 = 10;
    while (id < 10 + cap - 1) : (id += 1) j.put(100 + ttl_ns + 10, id, .finished, 0, 0, 0, "z");
    try std.testing.expect(j.get(100 + ttl_ns + 10, 2) == null); // expired record evicted before updated id 1
    try std.testing.expect(j.get(100 + ttl_ns + 10, 1) != null);
}
