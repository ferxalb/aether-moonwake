//! Attribution of verified self-induced visual changes under untrusted AX.
//!
//! Pressing a control through AX often redraws the control itself (a pressed-state highlight, a ripple) while its
//! AX state stays the same. Without attribution that damage reads as "AX did not explain this" and strikes the
//! element, and after `strike_limit` presses the engine refuses to press it again (`ax_contradiction`), although
//! nothing contradicted AX: the engine caused the change.
//!
//! Three outcomes are kept apart and never conflated:
//!  * host acceptance: the host reported the press executed (`action_result` ok). Only this creates a record;
//!  * observed change: damage wholly inside the pressed control's recorded frame was seen (the record advances
//!    to `observed`); this spares a strike and never covers the pixels, which still reach the model;
//!  * verified effect: whether the press achieved its purpose is decided elsewhere (the scheduler's verify
//!    step); nothing here ever claims it.
//!
//! A `Ticket` is taken when the press is dispatched: the target's identity (id, parent, frame), the generation and
//! the ring's invalidation epoch. At result time evidence is recorded only if the epoch is unchanged (no human
//! input, no mirror reset since dispatch), the generation is unchanged and the current mirror still holds the same
//! element identity, so a reused element id never inherits evidence. Damage is attributed only while:
//!  * the damage rect lies wholly inside the recorded frame, and the element's frame is still exactly that frame;
//!  * the engine generation is unchanged (no stop, takeover, correction or cancellation since);
//!  * no human input has arrived since (any user input clears every record and advances the epoch);
//!  * the record is younger than the effect timeout and has spare windows (`max_windows` observation windows).
//! Unverified, failed or still-pending presses record nothing; struck elements stay struck; secure elements never
//! reach this path. Bounded: `cap` records, O(cap) per strike decision, no allocation.
const std = @import("std");
const abi = @import("abi.zig");
const elements = @import("elements.zig");
const Rect = abi.Rect;

pub const cap = 8;
/// Observation windows one verified press may account for (press highlight, release, fade).
pub const max_windows = 3;

/// Identity of an `ax_press` target captured when the press is dispatched (id 0: nothing to attribute).
pub const Ticket = struct {
    id: u64 = 0,
    parent: u64 = 0,
    geom_ver: u64 = 0,
    frame: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    gen: u32 = 0,
    epoch: u64 = 0,
    dispatch_order: u64 = 0,
};

pub const Stage = enum(u8) { accepted, observed };

const Record = struct {
    id: u64 = 0,
    parent: u64 = 0,
    geom_ver: u64 = 0,
    frame: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    gen: u32 = 0,
    until_ns: u64 = 0,
    windows_left: u8 = 0,
    used: bool = false,
    stage: Stage = .accepted,
    /// Position in the order records were created (`Ring.seq`): a record can only explain damage evaluated after it.
    seq: u64 = 0,
    /// Causal arrival bound: damage that arrived before the press was dispatched cannot be explained by it.
    dispatch_order: u64 = 0,
};

pub const Ring = struct {
    recs: [cap]Record = @splat(.{}),
    next: usize = 0,
    /// Advanced by every `clear`: a ticket from an earlier epoch is stale.
    epoch: u64 = 0,
    /// Damage rects spared a strike (diagnostics; not part of the ABI stats).
    attributed: u64 = 0,
    /// Records created (host acceptance) and records that later saw damage (observed change); diagnostics.
    accepted: u64 = 0,
    observed: u64 = 0,
    /// Count of records created; stamps each record so later presses cannot explain earlier damage.
    seq: u64 = 0,

    /// Capture the identity of the press target at dispatch.
    pub fn ticket(r: *const Ring, el: ?*const elements.Element, gen: u32) Ticket {
        return r.ticketAt(el, gen, 0);
    }

    pub fn ticketAt(r: *const Ring, el: ?*const elements.Element, gen: u32, dispatch_order: u64) Ticket {
        const x = el orelse return .{};
        if (x.flags & abi.AxFlag.secure != 0) return .{};
        return .{ .id = x.id, .parent = x.parent, .geom_ver = x.geom_ver, .frame = x.frame, .gen = gen, .epoch = r.epoch, .dispatch_order = dispatch_order };
    }

    /// Host acceptance of a press dispatched under `t`; `el` is the mirror's element for the target now.
    /// Records evidence only if nothing invalidated the chain since dispatch and the identity still matches.
    pub fn accept(r: *Ring, t: Ticket, el: ?*const elements.Element, gen: u32, until_ns: u64) void {
        const x = el orelse return;
        if (t.id == 0 or t.epoch != r.epoch or t.gen != gen) return;
        if (x.flags & abi.AxFlag.secure != 0) return;
        if (x.id != t.id or x.parent != t.parent or x.geom_ver != t.geom_ver or !std.meta.eql(x.frame, t.frame)) return;
        r.recordBound(t.id, t.parent, t.geom_ver, t.frame, gen, until_ns, t.dispatch_order);
    }

    /// A verified press of element `id` whose frame was `frame` under generation `gen`.
    pub fn record(r: *Ring, id: u64, frame: Rect, gen: u32, until_ns: u64) void {
        r.recordBound(id, 0, 0, frame, gen, until_ns, 0);
    }

    pub fn recordBound(r: *Ring, id: u64, parent: u64, geom_ver: u64, frame: Rect, gen: u32, until_ns: u64, dispatch_order: u64) void {
        if (id == 0 or frame.w <= 0 or frame.h <= 0) return;
        r.accepted += 1;
        r.seq +%= 1;
        // Every accepted press keeps its own record (oldest evicted first): a later press of the same element must
        // not erase the evidence for damage an earlier press caused before the later one was dispatched.
        r.recs[r.next] = .{ .id = id, .parent = parent, .geom_ver = geom_ver, .frame = frame, .gen = gen, .until_ns = until_ns, .windows_left = max_windows, .seq = r.seq, .dispatch_order = dispatch_order };
        r.next = (r.next + 1) % cap;
    }

    /// Element removal breaks the causal chain for any reused id that appears later.
    pub fn remove(r: *Ring, id: u64) void {
        if (id == 0) return;
        for (&r.recs) |*x| if (x.id == id) {
            x.* = .{};
        };
    }

    /// Human input, a mirror reset or anything else that breaks the causal chain.
    pub fn clear(r: *Ring) void {
        r.recs = @splat(.{});
        r.next = 0;
        r.epoch +%= 1;
    }

    /// True when damage `d` inside `el` is the visible effect of a verified press of `el` (see the file comment).
    pub fn explains(r: *Ring, el: *const elements.Element, d: Rect, gen: u32, now: u64) bool {
        return r.explainsAsOf(el, d, gen, now, std.math.maxInt(u64), std.math.maxInt(u64));
    }

    /// As `explains`, but only a record created at or before `as_of` (a `Ring.seq` value read when the damage was
    /// evaluated) and dispatched at or before `damage_order` may explain.
    pub fn explainsAsOf(r: *Ring, el: *const elements.Element, d: Rect, gen: u32, now: u64, as_of: u64, damage_order: u64) bool {
        if (el.flags & abi.AxFlag.secure != 0) return false;
        for (&r.recs) |*x| {
            // Each record is judged on its own; damage is spared only if one record satisfies every condition.
            if (x.id == 0 or x.id != el.id) continue;
            if (x.seq > as_of or damage_order < x.dispatch_order) continue;
            if (x.geom_ver != 0 and (x.geom_ver != el.geom_ver or x.parent != el.parent)) continue;
            if (x.gen != gen or now > x.until_ns or x.windows_left == 0) continue;
            if (!std.meta.eql(x.frame, el.frame) or !inside(x.frame, d)) continue;
            if (x.stage == .accepted) {
                x.stage = .observed;
                r.observed += 1;
            }
            x.used = true;
            r.attributed += 1;
            return true;
        }
        return false;
    }

    /// End of one observation window: each record that explained damage in it spends one window.
    pub fn endWindow(r: *Ring) void {
        for (&r.recs) |*x| if (x.used) {
            x.used = false;
            x.windows_left -|= 1;
        };
    }
};

fn inside(o: Rect, d: Rect) bool {
    return d.w > 0 and d.h > 0 and d.x >= o.x and d.y >= o.y and
        @as(i64, d.x) + d.w <= @as(i64, o.x) + o.w and @as(i64, d.y) + d.h <= @as(i64, o.y) + o.h;
}

const testing = std.testing;

fn elAt(id: u64, frame: Rect) elements.Element {
    var el: elements.Element = std.mem.zeroes(elements.Element);
    el.id = id;
    el.frame = frame;
    return el;
}

test "self press: only the pressed element, its exact frame, same generation, within time and windows" {
    var r: Ring = .{};
    const f: Rect = .{ .x = 10, .y = 10, .w = 40, .h = 30 };
    r.record(7, f, 3, 1000);
    const el = elAt(7, f);
    const other = elAt(8, f);
    const d: Rect = .{ .x = 12, .y = 12, .w = 30, .h = 20 };
    try testing.expect(!r.explains(&other, d, 3, 10)); // a different element
    try testing.expect(!r.explains(&el, .{ .x = 5, .y = 12, .w = 30, .h = 20 }, 3, 10)); // partly outside
    try testing.expect(!r.explains(&el, d, 4, 10)); // the generation moved on
    try testing.expect(!r.explains(&el, d, 3, 1001)); // expired
    const moved = elAt(7, .{ .x = 11, .y = 10, .w = 40, .h = 30 });
    try testing.expect(!r.explains(&moved, d, 3, 10)); // the element moved since the press
    var w: usize = 0;
    while (w < max_windows) : (w += 1) {
        try testing.expect(r.explains(&el, d, 3, 10));
        r.endWindow();
    }
    try testing.expect(!r.explains(&el, d, 3, 10)); // windows spent
    try testing.expectEqual(@as(u64, max_windows), r.attributed);
}

test "self press: human input clears every record; the ring is bounded" {
    var r: Ring = .{};
    const f: Rect = .{ .x = 0, .y = 0, .w = 20, .h = 20 };
    var id: u64 = 1;
    while (id <= cap + 2) : (id += 1) r.record(id, f, 1, 100);
    const oldest = elAt(1, f);
    try testing.expect(!r.explains(&oldest, f, 1, 0)); // overwritten
    const newest = elAt(cap + 2, f);
    try testing.expect(r.explains(&newest, f, 1, 0));
    r.clear();
    try testing.expect(!r.explains(&newest, f, 1, 0));
    r.record(0, f, 1, 100); // no element: nothing recorded
    try testing.expect(!r.explains(&elAt(0, f), f, 1, 0));
}

test "self press: a press recorded after the damage was evaluated cannot explain it" {
    var r: Ring = .{};
    const frame: Rect = .{ .x = 10, .y = 10, .w = 50, .h = 20 };
    const el = elAt(7, frame);
    const evaluated_at = r.seq; // damage evaluated before any press existed
    r.record(7, frame, 1, 1000);
    try testing.expect(!r.explainsAsOf(&el, .{ .x = 12, .y = 12, .w = 5, .h = 5 }, 1, 10, evaluated_at, 1));
    try testing.expect(r.explainsAsOf(&el, .{ .x = 12, .y = 12, .w = 5, .h = 5 }, 1, 10, r.seq, 1));
}

test "self press: a second press of the same element keeps the first press's evidence" {
    var r: Ring = .{};
    const frame: Rect = .{ .x = 10, .y = 10, .w = 50, .h = 20 };
    const el = elAt(7, frame);
    const d: Rect = .{ .x = 12, .y = 12, .w = 5, .h = 5 };
    r.recordBound(7, 0, 0, frame, 1, 1000, 10); // press 1 dispatched at order 10
    const evaluated_at = r.seq; // damage from press 1 arrived (order 15) and was evaluated here
    r.recordBound(7, 0, 0, frame, 1, 1000, 20); // press 2 accepted before the observation window completed
    try testing.expect(r.explainsAsOf(&el, d, 1, 10, evaluated_at, 15));
    // Damage that predates every retained press is still never explained.
    try testing.expect(!r.explainsAsOf(&el, d, 1, 10, r.seq, 5));
    // Three such windows (press 1, press 2, a later window) never strike the element.
    r.endWindow();
    try testing.expect(r.explainsAsOf(&el, d, 1, 10, r.seq, 25));
}
