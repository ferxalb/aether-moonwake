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
pub const text_cap = 256;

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

    fn find(j: *Journal, id: u64) ?*Record {
        var i: usize = 0;
        while (i < j.len) : (i += 1) {
            const r = &j.recs[(j.head + j.len - 1 - i) % cap]; // newest first
            if (r.id == id) return r;
        }
        return null;
    }

    /// Caller holds the event mutex. `id` 0 is never recorded (no request).
    pub fn put(j: *Journal, id: u64, kind: Kind, parent: u64, legacy: u64, outcome: u32, text: []const u8) void {
        if (id == 0) return;
        const r = j.find(id) orelse blk: {
            if (j.len == cap) {
                j.head = (j.head + 1) % cap;
                j.len -= 1;
                j.evicted += 1;
            }
            const slot = &j.recs[(j.head + j.len) % cap];
            j.len += 1;
            break :blk slot;
        };
        // A terminal record is final: a later local_result under the same id (never emitted today) cannot demote it.
        if (r.id == id and r.kind == .finished and kind != .finished) return;
        r.* = .{ .id = id, .parent = parent, .kind = kind, .legacy = legacy, .outcome = outcome };
        const n: u16 = @intCast(@min(text.len, text_cap));
        @memcpy(r.text[0..n], text[0..n]);
        r.len = n;
    }

    /// Caller holds the event mutex. Copies the record for `id`, if retained.
    pub fn get(j: *Journal, id: u64) ?Record {
        const r = j.find(id) orelse return null;
        return r.*;
    }
};

test "journal: updates in place, keeps terminal records final and evicts the oldest when full" {
    var j: Journal = .{};
    j.put(5, .local_result, 0, 0, 0, "Opened");
    j.put(5, .finished, 0, 0, 0, "Opened");
    j.put(5, .local_result, 0, 1, 0, "late");
    try std.testing.expectEqual(@as(usize, 1), j.len);
    try std.testing.expectEqual(Kind.finished, j.get(5).?.kind);
    try std.testing.expectEqualStrings("Opened", j.get(5).?.textSlice());
    j.put(0, .finished, 0, 0, 0, "ignored");
    try std.testing.expect(j.get(0) == null);
    var id: u64 = 100;
    while (id < 100 + cap) : (id += 1) j.put(id, .finished, 0, 0, 0, "x");
    try std.testing.expect(j.get(5) == null); // the oldest was overwritten
    try std.testing.expectEqual(@as(u64, 1), j.evicted);
    try std.testing.expect(j.get(100 + cap - 1) != null);
    try std.testing.expectEqual(@as(usize, cap), j.len);
}

test "journal: a correction maps its request to the parent task" {
    var j: Journal = .{};
    j.put(9, .admitted, 4, 0, 0, "correction");
    const r = j.get(9).?;
    try std.testing.expectEqual(Kind.admitted, r.kind);
    try std.testing.expectEqual(@as(u64, 4), r.parent);
}
