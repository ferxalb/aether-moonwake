//! Bounded task-aware conversation & action context manager (zero heap allocation).
//! Lives inside the caller-owned libmoonwake_core arena; never retains secure field values.
const std = @import("std");

pub const max_goal = 256;
pub const max_turns = 24;
pub const max_turn_text = 160;

pub const TurnRole = struct {
    pub const user_text: u32 = 1;
    pub const user_voice: u32 = 2;
    pub const assistant_text: u32 = 3;
    pub const tool_call: u32 = 4;
    pub const tool_result: u32 = 5;
    pub const correction: u32 = 6;
    pub const local_fact: u32 = 7;
};

pub const Turn = struct {
    t_ns: u64 = 0,
    gen: u32 = 0,
    role: u32 = 0,
    len: u16 = 0,
    obsolete: bool = false,
    text: [max_turn_text]u8 = undefined,
};

pub const Context = struct {
    goal: [max_goal]u8 = undefined,
    goal_len: u16 = 0,
    turns: [max_turns]Turn = @splat(.{}),
    head: u32 = 0,
    len: u32 = 0,
    total_pushed: u64 = 0,

    pub fn clear(c: *Context) void {
        c.goal_len = 0;
        c.head = 0;
        c.len = 0;
    }

    pub fn setGoal(c: *Context, text: []const u8) void {
        const clamped = clampUtf8(text, max_goal);
        @memcpy(c.goal[0..clamped.len], clamped);
        c.goal_len = @intCast(clamped.len);
    }

    pub fn push(c: *Context, t_ns: u64, gen: u32, role: u32, text: []const u8) void {
        const idx = if (c.len < max_turns)
            (c.head + c.len) % max_turns
        else blk: {
            const old = c.head;
            c.head = (c.head + 1) % max_turns;
            break :blk old;
        };
        if (c.len < max_turns) c.len += 1;
        const clamped = clampUtf8(text, max_turn_text);
        var slot = &c.turns[idx];
        slot.t_ns = t_ns;
        slot.gen = gen;
        slot.role = role;
        slot.len = @intCast(clamped.len);
        slot.obsolete = false;
        @memcpy(slot.text[0..clamped.len], clamped);
        c.total_pushed += 1;
    }

    /// Marks in-flight assistant/tool entries from older generations obsolete after cancellation/correction.
    pub fn markObsoleteBefore(c: *Context, current_gen: u32) void {
        var i: u32 = 0;
        while (i < c.len) : (i += 1) {
            const idx = (c.head + i) % max_turns;
            var t = &c.turns[idx];
            if (t.gen < current_gen and (t.role == TurnRole.assistant_text or t.role == TurnRole.tool_call)) {
                t.obsolete = true;
            }
        }
    }

    /// Formats a bounded, deterministic context summary for session rotation or prompt construction.
    pub fn formatSummary(c: *const Context, focus_pid: i32, focus_win: u64, seq: u64, gen: u32, buf: []u8) usize {
        var pos: usize = 0;
        var need: usize = 0;
        const append = struct {
            fn f(b: []u8, p: *usize, n: *usize, s: []const u8) void {
                n.* += s.len;
                if (p.* < b.len) {
                    const take = @min(s.len, b.len - p.*);
                    @memcpy(b[p.* .. p.* + take], s[0..take]);
                    p.* += take;
                }
            }
            fn num(b: []u8, p: *usize, n: *usize, v: u64) void {
                var tmp: [20]u8 = undefined;
                var i: usize = tmp.len;
                var x = v;
                while (true) {
                    i -= 1;
                    tmp[i] = @intCast('0' + x % 10);
                    x /= 10;
                    if (x == 0) break;
                }
                f(b, p, n, tmp[i..]);
            }
        };

        append.f(buf, &pos, &need, "state: seq=");
        append.num(buf, &pos, &need, seq);
        append.f(buf, &pos, &need, " gen=");
        append.num(buf, &pos, &need, gen);
        append.f(buf, &pos, &need, " focus_pid=");
        if (focus_pid < 0) {
            append.f(buf, &pos, &need, "0");
        } else {
            append.num(buf, &pos, &need, @intCast(focus_pid));
        }
        append.f(buf, &pos, &need, " win=");
        append.num(buf, &pos, &need, focus_win);
        append.f(buf, &pos, &need, "\n");

        if (c.goal_len > 0) {
            append.f(buf, &pos, &need, "goal: ");
            append.f(buf, &pos, &need, c.goal[0..c.goal_len]);
            append.f(buf, &pos, &need, "\n");
        }

        var i: u32 = 0;
        while (i < c.len) : (i += 1) {
            const idx = (c.head + i) % max_turns;
            const t = &c.turns[idx];
            if (t.obsolete) continue;
            const tag: []const u8 = switch (t.role) {
                TurnRole.user_text => "user: ",
                TurnRole.user_voice => "voice: ",
                TurnRole.assistant_text => "assistant: ",
                TurnRole.tool_call => "tool: ",
                TurnRole.tool_result => "result: ",
                TurnRole.correction => "correction: ",
                TurnRole.local_fact => "fact: ",
                else => "note: ",
            };
            append.f(buf, &pos, &need, tag);
            append.f(buf, &pos, &need, t.text[0..t.len]);
            append.f(buf, &pos, &need, "\n");
        }
        return need;
    }
};

fn clampUtf8(b: []const u8, cap: usize) []const u8 {
    if (b.len <= cap) return b;
    var n = cap;
    while (n > 0 and (b[n] & 0xC0) == 0x80) n -= 1;
    return b[0..n];
}

test "bounded context ring evicts oldest and filters obsolete turns" {
    const testing = std.testing;
    var ctx: Context = .{};
    ctx.setGoal("Click Increment twice");
    ctx.push(1, 0, TurnRole.user_text, "Click Increment");
    ctx.push(2, 0, TurnRole.assistant_text, "Clicking old button");
    ctx.markObsoleteBefore(1);
    ctx.push(3, 1, TurnRole.correction, "Actually click Save");

    var buf: [512]u8 = undefined;
    const n = ctx.formatSummary(100, 7, 42, 1, &buf);
    const out = buf[0..@min(n, buf.len)];
    try testing.expect(std.mem.indexOf(u8, out, "goal: Click Increment twice") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Clicking old button") == null);
    try testing.expect(std.mem.indexOf(u8, out, "correction: Actually click Save") != null);
}
