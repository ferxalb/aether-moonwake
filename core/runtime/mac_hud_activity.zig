//! Bounded log of the runtime events of the current task, shown in the bar's activity view. Only events the
//! runtime actually emitted are recorded: nothing is inferred, estimated or invented. Fixed memory, no allocation.
//! Overflow policy: the oldest entry is dropped; text is cut at a UTF-8 boundary; a repeat of the newest line
//! is ignored. A different task id starts a fresh log.
const std = @import("std");

pub const capacity = 16;
pub const text_cap = 160;

pub const Kind = enum(u8) { said, action, status, warning, failure, takeover, result };

/// The terminal outcome a runtime result event reported (`finished`). Never derived from anything else: a result
/// without one is shown neutrally, so a dispatched action is never presented as a success.
pub const Outcome = enum(u8) { none, done, failed, stopped, unverified };

pub const Entry = struct {
    kind: Kind = .status,
    outcome: Outcome = .none,
    len: u8 = 0,
    text: [text_cap]u8 = undefined,
};

pub const Activity = struct {
    entries: [capacity]Entry = @splat(.{}),
    count: usize = 0,
    head: usize = 0,
    task_id: u64 = 0,
    /// The instruction the task was admitted with, kept apart from the execution history.
    request: [text_cap]u8 = undefined,
    request_len: u8 = 0,

    pub fn clear(a: *Activity) void {
        a.count = 0;
        a.head = 0;
        a.task_id = 0;
        a.request_len = 0;
    }

    /// Records the original instruction of `task_id` once; later calls for the same task keep the first one.
    pub fn setRequest(a: *Activity, task_id: u64, text: []const u8) void {
        if (task_id == 0) return;
        if (task_id != a.task_id) {
            a.clear();
            a.task_id = task_id;
        }
        if (a.request_len != 0) return;
        const line = firstLine(utf8Prefix(text, text_cap));
        @memcpy(a.request[0..line.len], line);
        a.request_len = @intCast(line.len);
    }

    pub fn requestOf(a: *const Activity, task_id: u64) []const u8 {
        return if (task_id != 0 and a.task_id == task_id) a.request[0..a.request_len] else "";
    }

    /// Records `text` for `task_id`. Empty text is ignored.
    pub fn push(a: *Activity, task_id: u64, kind: Kind, text: []const u8) void {
        a.pushOutcome(task_id, kind, .none, text);
    }

    pub fn pushOutcome(a: *Activity, task_id: u64, kind: Kind, outcome: Outcome, text: []const u8) void {
        if (text.len == 0) return;
        if (task_id != a.task_id) {
            a.clear();
            a.task_id = task_id;
        }
        const line = firstLine(utf8Prefix(text, text_cap));
        if (line.len == 0) return;
        if (a.count > 0 and std.mem.eql(u8, a.at(0).text[0..a.at(0).len], line)) return;
        const e = &a.entries[a.head];
        e.kind = kind;
        e.outcome = outcome;
        e.len = @intCast(line.len);
        @memcpy(e.text[0..line.len], line);
        a.head = (a.head + 1) % capacity;
        a.count = @min(a.count + 1, capacity);
    }

    /// Entries of `task_id` only; a log that belongs to another task is invisible.
    pub fn countFor(a: *const Activity, task_id: u64) usize {
        return if (task_id != 0 and a.task_id == task_id) a.count else 0;
    }

    /// The entry `back` steps from the newest (0 is the newest).
    pub fn at(a: *const Activity, back: usize) *const Entry {
        return &a.entries[(a.head + capacity - 1 - back) % capacity];
    }

    pub fn textOf(e: *const Entry) []const u8 {
        return e.text[0..e.len];
    }

    /// The newest action or status line of `task_id`: what the agent is doing now.
    pub fn current(a: *const Activity, task_id: u64) []const u8 {
        if (a.countFor(task_id) == 0) return "";
        var i: usize = 0;
        while (i < a.count) : (i += 1) {
            const e = a.at(i);
            if (e.kind == .action or e.kind == .status) return textOf(e);
        }
        return "";
    }
};

fn firstLine(s: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, s, '\n') orelse s.len;
    return std.mem.trim(u8, s[0..end], " \t\r");
}

fn utf8Prefix(s: []const u8, cap: usize) []const u8 {
    if (s.len <= cap) return s;
    var n = cap;
    while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1;
    return s[0..n];
}

test "activity: records real lines newest-last and reports the current action" {
    var a: Activity = .{};
    a.push(7, .said, "open Notes");
    a.push(7, .action, "Pressed New Note");
    a.push(7, .warning, "slow response");
    try std.testing.expectEqual(@as(usize, 3), a.countFor(7));
    try std.testing.expectEqualStrings("Pressed New Note", a.current(7));
    try std.testing.expectEqualStrings("slow response", Activity.textOf(a.at(0)));
}

test "activity: another task never sees this log, and a new task starts clean" {
    var a: Activity = .{};
    a.push(1, .action, "one");
    try std.testing.expectEqual(@as(usize, 0), a.countFor(2));
    try std.testing.expectEqualStrings("", a.current(2));
    a.push(2, .action, "two");
    try std.testing.expectEqual(@as(usize, 0), a.countFor(1));
    try std.testing.expectEqual(@as(usize, 1), a.countFor(2));
    try std.testing.expectEqual(@as(usize, 0), a.countFor(0));
}

test "activity: overflow drops the oldest, repeats collapse, text stays valid UTF-8" {
    var a: Activity = .{};
    var name: [16]u8 = undefined;
    for (0..capacity + 5) |i| a.push(1, .action, std.fmt.bufPrint(&name, "step {d}", .{i}) catch unreachable);
    try std.testing.expectEqual(@as(usize, capacity), a.countFor(1));
    try std.testing.expectEqualStrings("step 20", a.current(1));
    a.push(1, .action, "step 20");
    try std.testing.expectEqual(@as(usize, capacity), a.countFor(1));
    var long: [300]u8 = undefined;
    @memset(&long, 'a');
    @memcpy(long[158..162], "😀");
    a.push(1, .status, &long);
    try std.testing.expect(std.unicode.utf8ValidateSlice(Activity.textOf(a.at(0))));
    try std.testing.expect(Activity.textOf(a.at(0)).len <= text_cap);
}

test "activity: only the first line is kept and the newest entry is at(0)" {
    var a: Activity = .{};
    a.push(1, .action, "alpha\nignored");
    a.push(1, .action, "bravo");
    try std.testing.expectEqualStrings("bravo", Activity.textOf(a.at(0)));
    try std.testing.expectEqualStrings("alpha", Activity.textOf(a.at(1)));
}

test "activity: the original request is kept once, per task, apart from the history" {
    var a: Activity = .{};
    a.setRequest(4, "Open Notes\nand type hello");
    a.setRequest(4, "a later status");
    a.push(4, .action, "Pressed New Note");
    try std.testing.expectEqualStrings("Open Notes", a.requestOf(4));
    try std.testing.expectEqual(@as(usize, 1), a.countFor(4));
    try std.testing.expectEqualStrings("", a.requestOf(5));
    a.setRequest(5, "Next");
    try std.testing.expectEqualStrings("", a.requestOf(4));
    try std.testing.expectEqualStrings("Next", a.requestOf(5));
    try std.testing.expectEqual(@as(usize, 0), a.countFor(5));
}

test "activity: a result keeps exactly the outcome the runtime reported" {
    var a: Activity = .{};
    a.push(2, .result, "Opened");
    try std.testing.expectEqual(Outcome.none, a.at(0).outcome);
    a.pushOutcome(2, .result, .unverified, "Unverified");
    try std.testing.expectEqual(Outcome.unverified, a.at(0).outcome);
}
