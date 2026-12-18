//! Outcome of one `press_elements` call: several accessibility presses executed in order, reported to the model as
//! one function result. Presses run one at a time: the next is proposed only after the previous one has an outcome,
//! so each is planned against the screen the previous press produced. Bounded: at most `max_labels` presses,
//! fixed-size label copies, no allocation.
const std = @import("std");

pub const max_labels: u8 = 16;
pub const max_label_len: usize = 48;

pub const Seq = struct {
    total: u8 = 0,
    finished: u8 = 0,
    verified: u8 = 0,
    done_mask: u16 = 0,
    labels: [max_labels][max_label_len]u8 = undefined,
    label_lens: [max_labels]u8 = @splat(0),
    /// First press that was not executed: its position and the reason.
    fail_pos: ?u8 = null,
    fail_reason: [64]u8 = undefined,
    fail_len: u8 = 0,

    pub fn begin(s: *Seq, labels: []const []const u8) void {
        s.* = .{ .total = @intCast(@min(labels.len, max_labels)) };
        for (labels[0..s.total], 0..) |l, i| {
            const n = @min(l.len, max_label_len);
            @memcpy(s.labels[i][0..n], l[0..n]);
            s.label_lens[i] = @intCast(n);
        }
    }

    pub fn active(s: *const Seq) bool {
        return s.total > 0 and s.finished < s.total;
    }

    /// Record the outcome of the press at `pos`. `reject` is null when the press was dispatched. Returns true once
    /// every press has an outcome.
    pub fn record(s: *Seq, pos: u8, verified: bool, reject: ?[]const u8) bool {
        if (pos >= s.total or s.finished >= s.total) return false;
        const bit = @as(u16, 1) << @intCast(pos);
        if (s.done_mask & bit != 0) return false;
        s.done_mask |= bit;
        s.finished += 1;
        if (reject) |r| {
            if (s.fail_pos == null or pos < s.fail_pos.?) {
                s.fail_pos = pos;
                const n = @min(r.len, s.fail_reason.len);
                @memcpy(s.fail_reason[0..n], r[0..n]);
                s.fail_len = @intCast(n);
            }
        } else if (verified) s.verified += 1;
        return s.finished == s.total;
    }

    /// Stop after a rejection: the presses after it never run, so the sequence is complete. Returns true when this
    /// call ended it.
    pub fn abandon(s: *Seq) bool {
        if (s.finished >= s.total) return false;
        s.finished = s.total;
        return true;
    }

    /// True when every press ran and its effect was observed.
    pub fn ok(s: *const Seq) bool {
        return s.fail_pos == null and s.verified == s.total;
    }

    pub fn summary(s: *const Seq, buf: []u8) []const u8 {
        if (s.fail_pos) |p| {
            return std.fmt.bufPrint(buf, "stopped at \"{s}\" (press {d} of {d}): {s}; {d} verified before it", .{
                s.labels[p][0..s.label_lens[p]], p + 1, s.total, s.fail_reason[0..s.fail_len], s.verified,
            }) catch "stopped";
        }
        const head = if (s.verified == s.total)
            std.fmt.bufPrint(buf, "pressed {d} of {d} in order, each verified:", .{ s.total, s.total }) catch return "done"
        else
            std.fmt.bufPrint(buf, "pressed {d} of {d} in order; {d} without an observed effect:", .{ s.total, s.total, s.total - s.verified }) catch return "done";
        // Name what was pressed, so a model without the earlier conversation knows not to repeat it.
        var n = head.len;
        for (0..s.total) |i| {
            const l = s.labels[i][0..s.label_lens[i]];
            if (n + 1 + l.len > buf.len) break;
            buf[n] = ' ';
            @memcpy(buf[n + 1 ..][0..l.len], l);
            n += 1 + l.len;
        }
        return buf[0..n];
    }
};

const testing = std.testing;

test "all presses verified" {
    var s: Seq = .{};
    s.begin(&.{ "1", "+", "2", "=" });
    try testing.expect(s.active());
    for (0..3) |i| try testing.expect(!s.record(@intCast(i), true, null));
    try testing.expect(s.record(3, true, null));
    try testing.expect(s.ok() and !s.active());
    var b: [160]u8 = undefined;
    try testing.expectEqualStrings("pressed 4 of 4 in order, each verified: 1 + 2 =", s.summary(&b));
    var small: [44]u8 = undefined;
    try testing.expectEqualStrings("pressed 4 of 4 in order, each verified: 1 +", s.summary(&small));
}

test "first rejection is reported with its label; out-of-order outcomes are fine" {
    var s: Seq = .{};
    s.begin(&.{ "(", "1", "8" });
    _ = s.record(2, false, "stale");
    _ = s.record(0, true, null);
    try testing.expect(s.record(1, false, "ambiguous"));
    try testing.expect(!s.ok());
    var b: [160]u8 = undefined;
    try testing.expectEqualStrings("stopped at \"1\" (press 2 of 3): ambiguous; 1 verified before it", s.summary(&b));
    try testing.expect(!s.record(0, true, null)); // extra outcomes are ignored
}

test "bounded labels" {
    var s: Seq = .{};
    const long: [100]u8 = @splat('x');
    var many: [40][]const u8 = undefined;
    for (&many) |*l| l.* = &long;
    s.begin(&many);
    try testing.expectEqual(max_labels, s.total);
    try testing.expectEqual(@as(u8, max_label_len), s.label_lens[0]);
}

test "a rejection abandons the presses after it" {
    var s: Seq = .{};
    s.begin(&.{ "1", "+", "2" });
    try testing.expect(!s.record(0, true, null));
    try testing.expect(!s.record(1, false, "stale"));
    try testing.expect(s.abandon());
    try testing.expect(!s.active() and !s.ok() and !s.abandon());
    var b: [160]u8 = undefined;
    try testing.expectEqualStrings("stopped at \"+\" (press 2 of 3): stale; 1 verified before it", s.summary(&b));
}
