//! Recall of earlier prompts in the floating bar with Up and Down, like a shell. Fixed memory: the newest
//! `capacity` prompts of at most `entry_cap` bytes each, kept only in process memory and never written out.
//! Overflow policy: the oldest prompt is dropped; a longer prompt is cut at a UTF-8 boundary.
const std = @import("std");

pub const capacity = 16;
pub const entry_cap = 256;

pub const History = struct {
    buf: [capacity][entry_cap]u8 = undefined,
    lens: [capacity]u16 = @splat(0),
    /// Number of stored prompts, at most `capacity`.
    count: usize = 0,
    /// Slot the next prompt is written to.
    head: usize = 0,
    /// Steps back from the newest prompt while browsing; 0 means not browsing (the field shows the draft).
    cursor: usize = 0,

    /// Stores a submitted prompt unless it repeats the newest one, and ends browsing.
    pub fn push(h: *History, text: []const u8) void {
        h.cursor = 0;
        if (text.len == 0) return;
        const cut = utf8Prefix(text, entry_cap);
        if (h.count > 0 and std.mem.eql(u8, h.at(1), cut)) return;
        @memcpy(h.buf[h.head][0..cut.len], cut);
        h.lens[h.head] = @intCast(cut.len);
        h.head = (h.head + 1) % capacity;
        h.count = @min(h.count + 1, capacity);
    }

    /// The prompt one step older than the current one, or null at the oldest.
    pub fn older(h: *History) ?[]const u8 {
        if (h.cursor >= h.count) return null;
        h.cursor += 1;
        return h.at(h.cursor);
    }

    /// The prompt one step newer, an empty string when stepping past the newest, or null when not browsing.
    pub fn newer(h: *History) ?[]const u8 {
        if (h.cursor == 0) return null;
        h.cursor -= 1;
        return if (h.cursor == 0) "" else h.at(h.cursor);
    }

    /// The prompt `back` steps from the newest (1 = newest). `back` must be in 1...count.
    fn at(h: *const History, back: usize) []const u8 {
        const slot = (h.head + capacity - back) % capacity;
        return h.buf[slot][0..h.lens[slot]];
    }
};

/// The longest prefix of `s` of at most `max` bytes that does not split a UTF-8 sequence.
fn utf8Prefix(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
    return s[0..end];
}

test "browsing walks back to the oldest prompt and forward to an empty draft" {
    var h: History = .{};
    h.push("open Notes");
    h.push("press 7");
    try std.testing.expectEqualStrings("press 7", h.older().?);
    try std.testing.expectEqualStrings("open Notes", h.older().?);
    try std.testing.expect(h.older() == null);
    try std.testing.expectEqualStrings("press 7", h.newer().?);
    try std.testing.expectEqualStrings("", h.newer().?);
    try std.testing.expect(h.newer() == null);
}

test "the oldest prompt is dropped at capacity and repeats are stored once" {
    var h: History = .{};
    var tmp: [8]u8 = undefined;
    for (0..capacity + 3) |i| h.push(std.fmt.bufPrint(&tmp, "p{d}", .{i}) catch unreachable);
    h.push("p18");
    try std.testing.expectEqual(@as(usize, capacity), h.count);
    try std.testing.expectEqualStrings("p18", h.older().?);
    var oldest: []const u8 = "";
    while (h.older()) |p| oldest = p;
    try std.testing.expectEqualStrings("p3", oldest);
}

test "long prompts are cut at a UTF-8 boundary" {
    var h: History = .{};
    var long: [entry_cap + 8]u8 = @splat('a');
    long[entry_cap - 1] = 0xC3; // "é" straddles the limit
    long[entry_cap] = 0xA9;
    h.push(&long);
    try std.testing.expectEqual(@as(usize, entry_cap - 1), h.older().?.len);
}

test "an empty submission is ignored and ends browsing" {
    var h: History = .{};
    h.push("a");
    _ = h.older();
    h.push("");
    try std.testing.expectEqual(@as(usize, 1), h.count);
    try std.testing.expect(h.newer() == null);
}
