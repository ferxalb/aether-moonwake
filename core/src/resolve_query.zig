//! Query language: parsing, relations and query execution.
const std = @import("std");
const abi = @import("abi.zig");
const desk_mod = @import("desk.zig");
const elements = @import("elements.zig");
const policy = @import("policy.zig");
const vision = @import("vision.zig");
const Desk = desk_mod.Desk;
const testing = std.testing;
const TestDesk = desk_mod.TestDesk;
const hub_resolve = @import("resolve.zig");

const Rect = hub_resolve.Rect;

pub const Rel = enum(u8) { none, left_of, right_of, above, below, near, inside };

pub const Query = struct {
    text: [64]u8 = undefined,
    text_len: u8 = 0,
    role: u32 = 0,
    in_win: [32]u8 = undefined,
    in_len: u8 = 0,
    app: [24]u8 = undefined,
    app_len: u8 = 0,
    rel: Rel = .none,
    ref_text: [64]u8 = undefined,
    ref_len: u8 = 0,
    nth: u16 = 0,
    enabled: bool = false,
    focused: bool = false,
    visible: bool = false,
    editable: bool = false,
    interactive: bool = false,
    bad: bool = false,
};

pub const role_words = [_]struct { w: []const u8, role: u32 }{
    .{ .w = "button", .role = 2 },    .{ .w = "textfield", .role = 3 }, .{ .w = "field", .role = 3 },
    .{ .w = "entry", .role = 3 },     .{ .w = "textarea", .role = 4 },  .{ .w = "text", .role = 5 },
    .{ .w = "label", .role = 5 },     .{ .w = "checkbox", .role = 6 },  .{ .w = "radio", .role = 7 },
    .{ .w = "combo", .role = 8 },     .{ .w = "menuitem", .role = 9 },  .{ .w = "link", .role = 10 },
    .{ .w = "tab", .role = 13 },      .{ .w = "listitem", .role = 15 }, .{ .w = "row", .role = 15 },
    .{ .w = "cell", .role = 16 },     .{ .w = "slider", .role = 17 },   .{ .w = "spinbutton", .role = 18 },
    .{ .w = "treeitem", .role = 22 }, .{ .w = "window", .role = 1 },
};

pub fn isSep(c: u8) bool {
    return c == ' ' or c == '\t';
}

pub const Tok = struct { s: []const u8, quoted: bool };

pub fn nextTok(src: []const u8, pos: *usize) ?Tok {
    while (pos.* < src.len and isSep(src[pos.*])) pos.* += 1;
    if (pos.* >= src.len) return null;
    if (src[pos.*] == '"' or src[pos.*] == '\'') {
        const q = src[pos.*];
        const start = pos.* + 1;
        var i = start;
        while (i < src.len and src[i] != q) i += 1;
        pos.* = @min(src.len, i + 1);
        return .{ .s = src[start..i], .quoted = true };
    }
    const start = pos.*;
    while (pos.* < src.len and !isSep(src[pos.*])) pos.* += 1;
    return .{ .s = src[start..pos.*], .quoted = false };
}

pub fn setText(dst: []u8, len: *u8, s: []const u8) void {
    const n = @min(s.len, dst.len);
    @memcpy(dst[0..n], s[0..n]);
    len.* = @intCast(n);
}

pub fn appendText(dst: []u8, len: *u8, s: []const u8) void {
    var l: usize = len.*;
    if (l > 0 and l < dst.len) {
        dst[l] = ' ';
        l += 1;
    }
    const n = @min(s.len, dst.len - l);
    @memcpy(dst[l .. l + n], s[0..n]);
    len.* = @intCast(l + n);
}

/// Parse the deterministic query language. Never fails: unparsable input yields `bad`.
///   [role] [text...] [relation "ref"] [in "window"] [app:name] [nth:N] [enabled] [focused] [visible] [editable]
/// Relations: left of, right of, above, below, near, inside.
pub fn parseQuery(src: []const u8) Query {
    var q: Query = .{};
    var pos: usize = 0;
    var in_ref = false;
    var first = true;
    while (nextTok(src, &pos)) |t| {
        const low_buf_len = @min(t.s.len, 32);
        var lb: [32]u8 = undefined;
        for (t.s[0..low_buf_len], 0..) |c, i| lb[i] = policy.toLowerAscii(c);
        const w = lb[0..low_buf_len];
        if (!t.quoted) {
            if (std.mem.startsWith(u8, w, "role:")) {
                for (role_words) |rw| if (std.mem.eql(u8, w[5..], rw.w)) {
                    q.role = rw.role;
                };
                if (q.role == 0) q.bad = true;
                continue;
            }
            if (std.mem.startsWith(u8, w, "nth:")) {
                q.nth = std.fmt.parseInt(u16, w[4..], 10) catch 0;
                continue;
            }
            if (std.mem.startsWith(u8, w, "app:")) {
                setText(&q.app, &q.app_len, t.s[4..]);
                continue;
            }
            if (std.mem.startsWith(u8, w, "in:")) {
                setText(&q.in_win, &q.in_len, t.s[3..]);
                continue;
            }
            if (std.mem.eql(u8, w, "in") or std.mem.eql(u8, w, "inside")) {
                if (std.mem.eql(u8, w, "inside") and q.text_len > 0) {
                    q.rel = .inside;
                    in_ref = true;
                    continue;
                }
                if (nextTok(src, &pos)) |nt| setText(&q.in_win, &q.in_len, nt.s) else q.bad = true;
                continue;
            }
            if (std.mem.eql(u8, w, "enabled")) {
                q.enabled = true;
                continue;
            }
            if (std.mem.eql(u8, w, "focused")) {
                q.focused = true;
                continue;
            }
            if (std.mem.eql(u8, w, "visible")) {
                q.visible = true;
                continue;
            }
            if (std.mem.eql(u8, w, "editable")) {
                q.editable = true;
                continue;
            }
            if (std.mem.eql(u8, w, "left") or std.mem.eql(u8, w, "right")) {
                // "left of" / "right of"
                var p2 = pos;
                if (nextTok(src, &p2)) |nt| {
                    if (std.ascii.eqlIgnoreCase(nt.s, "of")) {
                        pos = p2;
                        q.rel = if (w[0] == 'l') .left_of else .right_of;
                        in_ref = true;
                        continue;
                    }
                }
            }
            if (std.mem.eql(u8, w, "above") or std.mem.eql(u8, w, "over")) {
                q.rel = .above;
                in_ref = true;
                continue;
            }
            if (std.mem.eql(u8, w, "below") or std.mem.eql(u8, w, "under")) {
                q.rel = .below;
                in_ref = true;
                continue;
            }
            if (std.mem.eql(u8, w, "near") or std.mem.eql(u8, w, "beside")) {
                q.rel = .near;
                in_ref = true;
                continue;
            }
            if (first and !in_ref) {
                for (role_words) |rw| if (std.mem.eql(u8, w, rw.w)) {
                    q.role = rw.role;
                    first = false;
                    break;
                };
                if (!first) continue;
            }
        }
        first = false;
        if (in_ref) appendText(&q.ref_text, &q.ref_len, t.s) else appendText(&q.text, &q.text_len, t.s);
    }
    if (q.rel != .none and q.ref_len == 0) q.bad = true;
    if (q.text_len == 0 and q.role == 0 and q.rel == .none and q.focused == false and q.in_len == 0 and q.app_len == 0) q.bad = true;
    return q;
}

pub const Hit = struct {
    slot: u32 = 0,
    ref: u64 = 0,
    score: u32 = 0,
    rect: Rect = .{},
    role: u32 = 0,
    win: u16 = 0,
};

pub fn textScore(e: *const elements.Element, text: []const u8) u32 {
    if (text.len == 0) return 10;
    const secure = e.flags & abi.AxFlag.secure != 0;
    const lbl = e.label[0..e.label_len];
    const val: []const u8 = if (secure) &.{} else e.value[0..e.value_len];
    if (lbl.len > 0 and policy.eqlIgnoreCase(lbl, text)) return 100;
    if (lbl.len > 0 and policy.startsWithIgnoreCase(lbl, text)) return 80;
    if (lbl.len > 0 and policy.containsIgnoreCase(lbl, text)) return 60;
    if (val.len > 0 and policy.eqlIgnoreCase(val, text)) return 50;
    if (val.len > 0 and policy.containsIgnoreCase(val, text)) return 35;
    return 0;
}

pub fn relHolds(rel: Rel, t: Rect, r: Rect) ?i64 {
    // Returns the gap (>= 0 is a clean relation) or null when the relation does not hold.
    const tx0: i64 = t.x;
    const ty0: i64 = t.y;
    const tx1: i64 = tx0 + t.w;
    const ty1: i64 = ty0 + t.h;
    const rx0: i64 = r.x;
    const ry0: i64 = r.y;
    const rx1: i64 = rx0 + r.w;
    const ry1: i64 = ry0 + r.h;
    switch (rel) {
        .left_of => {
            const ov = @min(ty1, ry1) - @max(ty0, ry0);
            if (ov * 2 < @min(@as(i64, t.h), r.h)) return null;
            const gap = rx0 - tx1;
            return if (gap >= -2) gap else null;
        },
        .right_of => {
            const ov = @min(ty1, ry1) - @max(ty0, ry0);
            if (ov * 2 < @min(@as(i64, t.h), r.h)) return null;
            const gap = tx0 - rx1;
            return if (gap >= -2) gap else null;
        },
        .above => {
            const ov = @min(tx1, rx1) - @max(tx0, rx0);
            if (ov * 2 < @min(@as(i64, t.w), r.w)) return null;
            const gap = ry0 - ty1;
            return if (gap >= -2) gap else null;
        },
        .below => {
            const ov = @min(tx1, rx1) - @max(tx0, rx0);
            if (ov * 2 < @min(@as(i64, t.w), r.w)) return null;
            const gap = ty0 - ry1;
            return if (gap >= -2) gap else null;
        },
        .near => {
            const cx = (tx0 + @divTrunc(t.w, 2)) - (rx0 + @divTrunc(r.w, 2));
            const cy = (ty0 + @divTrunc(t.h, 2)) - (ry0 + @divTrunc(r.h, 2));
            return @intCast(@min(std.math.maxInt(i32), @abs(cx) + @abs(cy)));
        },
        .inside => {
            if (tx0 >= rx0 and ty0 >= ry0 and tx1 <= rx1 and ty1 <= ry1) return 0;
            return null;
        },
        .none => return 0,
    }
}

pub fn winMatches(d: *const Desk, q: *const Query, wslot: u16) bool {
    const w = d.win(wslot) orelse return false;
    if (q.in_len > 0 and !policy.containsIgnoreCase(w.title[0..w.title_len], q.in_win[0..q.in_len])) return false;
    if (q.app_len > 0 and !policy.containsIgnoreCase(w.app[0..w.app_len], q.app[0..q.app_len])) return false;
    return true;
}

/// Run a parsed query. Hits are ordered best first (score, then smaller area); at most `out.len` are returned.
/// Relative queries pick, per target, the nearest satisfying reference, so "button right of 'Name'" ranks the
/// closest button to the right of any element labelled Name.
pub fn runQuery(d: *Desk, q: *const Query, out: []Hit) u32 {
    var overflow_tied = false;
    return runQueryTracked(d, q, out, &overflow_tied);
}

pub fn runQueryTracked(d: *Desk, q: *const Query, out: []Hit, overflow_tied: *bool) u32 {
    overflow_tied.* = false;
    if (q.bad or out.len == 0) return 0;
    const text = q.text[0..q.text_len];
    // reference candidates for relative queries
    var refs: [8]Rect = undefined;
    var n_refs: usize = 0;
    if (q.rel != .none) {
        const rt = q.ref_text[0..q.ref_len];
        for (d.nodes, 0..) |*n, i| {
            if (!d.store.live[i] or n.win == desk_mod.no_win or !winMatches(d, q, n.win)) continue;
            const e = &d.store.elems[i];
            if (e.frame.w <= 0 or e.frame.h <= 0) continue;
            if (textScore(e, rt) >= 60 and n_refs < refs.len) {
                refs[n_refs] = e.frame;
                n_refs += 1;
            }
        }
        if (n_refs == 0) return 0;
    }
    var count: u32 = 0;
    var skipped_nth: u32 = 0;
    for (d.nodes, 0..) |*n, i| {
        if (!d.store.live[i] or n.win == desk_mod.no_win or !winMatches(d, q, n.win)) continue;
        const e = &d.store.elems[i];
        if (e.frame.w < 2 or e.frame.h < 2) continue;
        if (q.role != 0 and e.role != q.role) continue;
        if (q.enabled and e.flags & abi.AxFlag.enabled == 0) continue;
        if (q.focused and e.flags & abi.AxFlag.focused == 0) continue;
        if (q.visible and (e.flags & abi.AxFlag.offscreen != 0 or d.wins[n.win].vis_pm < 100)) continue;
        if (q.editable and e.flags & abi.AxFlag.editable == 0 and e.role != 3 and e.role != 4) continue;
        var score = textScore(e, text);
        if (score == 0) continue;
        if (q.role == 0 and text.len == 0 and q.focused == false) continue;
        if (elements.Store.isInteractive(e.role)) score += 15;
        if (e.flags & abi.AxFlag.enabled != 0) score += 5;
        if (q.rel != .none) {
            var best_gap: i64 = std.math.maxInt(i64);
            for (refs[0..n_refs]) |r| {
                if (r.x == e.frame.x and r.y == e.frame.y and r.w == e.frame.w and r.h == e.frame.h) continue;
                if (relHolds(q.rel, e.frame, r)) |g| best_gap = @min(best_gap, g);
            }
            if (best_gap == std.math.maxInt(i64)) continue;
            // nearer is better: up to +40
            score += @intCast(@max(0, 40 - @min(40, @divTrunc(best_gap, 8))));
        }
        const h: Hit = .{ .slot = @intCast(i), .score = score, .rect = e.frame, .role = e.role, .win = n.win };
        // insertion into the bounded, sorted result
        const area = @as(i64, e.frame.w) * e.frame.h;
        var at: u32 = count;
        var j: u32 = 0;
        while (j < count) : (j += 1) {
            const o = out[j];
            const oa = @as(i64, o.rect.w) * o.rect.h;
            if (h.score > o.score or (h.score == o.score and area < oa)) {
                at = j;
                break;
            }
        }
        if (at < out.len) {
            if (count == out.len and out[out.len - 1].score == out[0].score and h.score == out[0].score) {
                overflow_tied.* = true;
            } else if (count > 0 and h.score > out[0].score) {
                overflow_tied.* = false;
            }
            const limit: u32 = if (count < out.len) count else @intCast(out.len - 1);
            var k = limit;
            while (k > at) : (k -= 1) out[k] = out[k - 1];
            out[at] = h;
            if (count < out.len) count += 1;
        } else if (count > 0 and h.score == out[0].score) {
            overflow_tied.* = true;
        }
    }
    _ = &skipped_nth;
    // nth: pick the Nth hit (1-based)
    if (q.nth > 0) {
        if (q.nth > count) return 0;
        out[0] = out[q.nth - 1];
        count = 1;
    }
    var k: u32 = 0;
    while (k < count) : (k += 1) out[k].ref = d.makeRef(out[k].slot);
    return count;
}
