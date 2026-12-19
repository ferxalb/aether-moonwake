//! Bounded log of the runtime events of the current task, shown in the bar's activity view. Only events the
//! runtime actually emitted are recorded: nothing is inferred, estimated or invented. Fixed memory, no allocation.
//! Overflow policy: the oldest entry is dropped; text is cut at a UTF-8 boundary; a repeat of the newest line
//! is ignored. A different task id starts a fresh log.
const std = @import("std");

pub const capacity = 16;
pub const text_cap = 160;
/// Lines the bar shows at once (the newest).
pub const visible_max = 6;

pub const Kind = enum(u8) { said, action, status, warning, failure, takeover, result };

const Entry = struct {
    kind: Kind = .status,
    len: u8 = 0,
    text: [text_cap]u8 = undefined,
};

pub const Activity = struct {
    entries: [capacity]Entry = @splat(.{}),
    count: usize = 0,
    head: usize = 0,
    task_id: u64 = 0,

    pub fn clear(a: *Activity) void {
        a.count = 0;
        a.head = 0;
        a.task_id = 0;
    }

    /// Records `text` for `task_id`. Empty text is ignored.
    pub fn push(a: *Activity, task_id: u64, kind: Kind, text: []const u8) void {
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

    /// Writes the newest `visible_max` lines, oldest first, one per line, into `out`; returns the used slice.
    /// Lines that do not fit are dropped whole, newest kept.
    pub fn render(a: *const Activity, task_id: u64, out: []u8) []const u8 {
        const n = @min(a.countFor(task_id), visible_max);
        var fit: usize = 0;
        var total: usize = 0;
        while (fit < n) : (fit += 1) {
            const need = textOf(a.at(fit)).len + @intFromBool(fit > 0);
            if (total + need > out.len) break;
            total += need;
        }
        var len: usize = 0;
        var i: usize = fit;
        while (i > 0) {
            i -= 1;
            const t = textOf(a.at(i));
            if (len > 0) {
                out[len] = 0x0A;
                len += 1;
            }
            @memcpy(out[len..][0..t.len], t);
            len += t.len;
        }
        return out[0..len];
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
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("open Notes\nPressed New Note\nslow response", a.render(7, &buf));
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

test "activity: render keeps the newest lines when the buffer is small and only the first line of multi-line text" {
    var a: Activity = .{};
    a.push(1, .action, "alpha\nignored");
    a.push(1, .action, "bravo");
    a.push(1, .action, "charlie");
    var small: [13]u8 = undefined;
    try std.testing.expectEqualStrings("bravo\ncharlie", a.render(1, &small));
    var many: [64]u8 = undefined;
    for (0..10) |i| {
        var n: [8]u8 = undefined;
        a.push(1, .action, std.fmt.bufPrint(&n, "e{d}", .{i}) catch unreachable);
    }
    const out = a.render(1, &many);
    try std.testing.expectEqual(@as(usize, visible_max - 1), std.mem.count(u8, out, "\n"));
    try std.testing.expect(std.mem.endsWith(u8, out, "e9"));
}
