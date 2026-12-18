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

pub const Journal = struct {
    recs: [cap]Record = @splat(.{}),
    head: usize = 0,
    len: usize = 0,
    evicted: u64 = 0,
    pins: [pin_cap]u64 = @splat(0),

    /// Protects the records for `id` from eviction while a waiter depends on them. False when all pins are taken
    /// (the waiter then relies on its own deadline, as before). Caller holds the event mutex.
    pub fn pin(j: *Journal, id: u64) bool {
        if (id == 0) return true;
        for (&j.pins) |*p| if (p.* == id) return true;
        for (&j.pins) |*p| if (p.* == 0) {
            p.* = id;
            return true;
        };
        return false;
    }

    pub fn unpin(j: *Journal, id: u64) void {
        for (&j.pins) |*p| if (p.* == id) {
            p.* = 0;
        };
    }

    fn pinned(j: *const Journal, id: u64) bool {
        for (j.pins) |p| if (p == id) return true;
        return false;
    }

    /// Drops the oldest record that no waiter pinned; the oldest of all only if every record is pinned.
    fn evictOne(j: *Journal) void {
        var i: usize = 0;
        while (i < j.len) : (i += 1) {
            if (j.pinned(j.recs[(j.head + i) % cap].id)) continue;
            // Close the gap: shift older records forward by one.
            var k = i;
            while (k > 0) : (k -= 1) j.recs[(j.head + k) % cap] = j.recs[(j.head + k - 1) % cap];
            j.head = (j.head + 1) % cap;
            j.len -= 1;
            j.evicted += 1;
            return;
        }
        j.head = (j.head + 1) % cap;
        j.len -= 1;
        j.evicted += 1;
    }

    fn find(j: *Journal, id: u64) ?*Record {
        var i: usize = 0;
        while (i < j.len) : (i += 1) {
            const r = &j.recs[(j.head + j.len - 1 - i) % cap]; // newest first
            if (r.id == id) return r;
        }
        return null;
    }

    /// Caller holds the event mutex. `id` 0 is never recorded (no request).
    pub fn put(j: *Journal, now: u64, id: u64, kind: Kind, parent: u64, legacy: u64, outcome: u32, text: []const u8) void {
        if (id == 0) return;
        const r = j.find(id) orelse blk: {
            if (j.len == cap) j.evictOne();
            const slot = &j.recs[(j.head + j.len) % cap];
            j.len += 1;
            break :blk slot;
        };
        // A terminal record is final: a later local_result under the same id (never emitted today) cannot demote it.
        if (r.id == id and r.kind == .finished and kind != .finished) return;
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
