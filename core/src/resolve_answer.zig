//! Query answers: wrappers, actions, context text and window counts.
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
const Status = hub_resolve.Status;
const Query = hub_resolve.Query;
const Hit = hub_resolve.Hit;
const runQueryTracked = hub_resolve.runQueryTracked;

pub const Answer = struct {
    status: Status,
    hit: Hit = .{},
    alt: Hit = .{},
    n: u32 = 0,
};

pub fn isDescendantOf(d: *const Desk, child_slot: u32, anc_slot: u32) bool {
    const anc = d.elem(anc_slot) orelse return false;
    var cur = (d.elem(child_slot) orelse return false).parent;
    var depth: u8 = 0;
    while (cur != 0 and depth < 8) : (depth += 1) {
        if (cur == anc.id) return true;
        const ps = d.store.find(cur) orelse return false;
        cur = d.store.elems[ps].parent;
    }
    return false;
}

pub fn isWrapperRole(role: u32) bool {
    return role == 0 or role == 5 or role == 12 or role == 21; // unknown, statictext, group, image
}

pub fn nearSameRect(a: Rect, b: Rect) bool {
    return @abs(@as(i64, a.x) - b.x) <= 8 and @abs(@as(i64, a.y) - b.y) <= 8 and @abs(@as(i64, a.w) - b.w) <= 16 and @abs(@as(i64, a.h) - b.h) <= 16;
}

/// True when two hits are a Chromium-style wrapper pair (parent interactive control + child label/wrapper node
/// with the same label inside the same visual frame), rather than two independently selectable nested controls
/// (e.g. nested treeitems or listitems).
pub fn isSameControlWrapper(d: *const Desk, a: Hit, b: Hit) bool {
    if (a.win != b.win) return false;
    const ea = d.elem(a.slot) orelse return false;
    const eb = d.elem(b.slot) orelse return false;
    if (ea.label_hash != eb.label_hash) return false;
    if (!desk_mod.intersects(ea.frame, eb.frame)) return false;
    const a_in_b = isDescendantOf(d, a.slot, b.slot);
    const b_in_a = !a_in_b and isDescendantOf(d, b.slot, a.slot);
    if (!a_in_b and !b_in_a) return false;
    const child = if (a_in_b) ea else eb;
    const parent = if (a_in_b) eb else ea;
    // Non-interactive child (static_text/group/image) inside an interactive control with the same label.
    if (isWrapperRole(child.role) and elements.Store.isInteractive(parent.role)) return true;
    // Direct Chromium button/link wrapper pair (same button/link role and closely matching bounding box).
    if ((parent.role == 2 or parent.role == 10) and child.role == parent.role and nearSameRect(parent.frame, child.frame)) return true;
    return false;
}

/// Resolve a text query to ONE element or refuse: exact when the best hit is clearly better than the runner-up,
/// ambiguous when two distinct hits tie, missing when there is none. Never selects between distinct equals.
pub fn resolveQuery(d: *Desk, q: *const Query) Answer {
    var hits: [8]Hit = undefined;
    var overflow_tied = false;
    const n = runQueryTracked(d, q, &hits, &overflow_tied);
    if (n == 0) return .{ .status = .missing };
    if (n > 1 and hits[0].score == hits[1].score and q.nth == 0) {
        if (overflow_tied) {
            return .{ .status = .ambiguous, .hit = hits[0], .alt = hits[1], .n = n };
        }
        // Deduplicate parent-child wrappers of the same visual control (e.g. Chromium link/button + inner text).
        var best = hits[0];
        var distinct_tie: ?Hit = null;
        var k: u32 = 1;
        while (k < n and hits[k].score == best.score) : (k += 1) {
            if (isSameControlWrapper(d, best, hits[k])) {
                // Prefer the outer interactive ancestor over its inner wrapper child.
                if (isDescendantOf(d, best.slot, hits[k].slot)) best = hits[k];
            } else {
                distinct_tie = hits[k];
                break;
            }
        }
        if (distinct_tie) |alt| {
            return .{ .status = .ambiguous, .hit = best, .alt = alt, .n = n };
        }
        return .{ .status = if (best.score >= 100) .exact else .likely, .hit = best, .n = 1 };
    }
    return .{ .status = if (hits[0].score >= 100) .exact else .likely, .hit = hits[0], .n = n };
}

// ------------------------------------------------------------------------------------------------ actions

pub const ActionBit = struct {
    pub const press: u16 = 1 << 0;
    pub const toggle: u16 = 1 << 1;
    pub const set_value: u16 = 1 << 2;
    pub const focus: u16 = 1 << 3;
    pub const select: u16 = 1 << 4;
    pub const scroll_into_view: u16 = 1 << 5;
    pub const click_at: u16 = 1 << 6;
    pub const type_text: u16 = 1 << 7;
    pub const expand: u16 = 1 << 8;
};

/// Which operations are meaningful for an element, from role, state flags and window visibility. Discovery only: the
/// engine still validates and confirms every action.
pub fn actionsFor(d: *const Desk, slot: u32) u16 {
    const e = d.elem(slot) orelse return 0;
    const n = d.nodeAt(slot).?;
    var m: u16 = 0;
    const enabled = e.flags & abi.AxFlag.enabled != 0;
    const secure = e.flags & abi.AxFlag.secure != 0;
    switch (e.role) {
        2, 9, 10, 13 => if (enabled) {
            m |= ActionBit.press;
        },
        6, 7 => if (enabled) {
            m |= ActionBit.press | ActionBit.toggle;
        },
        8 => if (enabled) {
            m |= ActionBit.press | ActionBit.expand;
        },
        3, 4, 14 => if (enabled) {
            m |= ActionBit.set_value | ActionBit.focus | ActionBit.type_text;
        },
        15, 16, 22 => {
            m |= ActionBit.select;
            if (e.flags & abi.AxFlag.has_action != 0) m |= ActionBit.press;
        },
        17, 18 => if (enabled) {
            m |= ActionBit.set_value | ActionBit.focus;
        },
        else => {},
    }
    if (e.flags & abi.AxFlag.focusable != 0 and enabled) m |= ActionBit.focus;
    if (e.flags & abi.AxFlag.editable != 0 and enabled) m |= ActionBit.set_value | ActionBit.type_text;
    if (e.flags & abi.AxFlag.has_action != 0 and enabled and e.role != 1) m |= ActionBit.press;
    if (e.flags & abi.AxFlag.expanded != 0 or e.role == 22) m |= ActionBit.expand;
    if (n.nflags & desk_mod.NodeFlag.in_scroll != 0 and (e.flags & abi.AxFlag.offscreen != 0 or e.flags & abi.AxFlag.showing == 0)) m |= ActionBit.scroll_into_view;
    if (!secure and d.win(n.win) != null and e.frame.w > 0 and e.frame.h > 0) {
        const cx = e.frame.x + @divTrunc(e.frame.w, 2);
        const cy = e.frame.y + @divTrunc(e.frame.h, 2);
        if (d.topWindowAt(cx, cy) == n.win and enabled) m |= ActionBit.click_at;
    }
    return m;
}

pub fn actionNames(m: u16, buf: []u8) []const u8 {
    const names = [_]struct { b: u16, n: []const u8 }{
        .{ .b = ActionBit.press, .n = "press" },
        .{ .b = ActionBit.toggle, .n = "toggle" },
        .{ .b = ActionBit.set_value, .n = "set_value" },
        .{ .b = ActionBit.type_text, .n = "type" },
        .{ .b = ActionBit.focus, .n = "focus" },
        .{ .b = ActionBit.select, .n = "select" },
        .{ .b = ActionBit.expand, .n = "expand" },
        .{ .b = ActionBit.scroll_into_view, .n = "scroll_into_view" },
        .{ .b = ActionBit.click_at, .n = "click_at" },
    };
    var n: usize = 0;
    for (names) |x| {
        if (m & x.b == 0) continue;
        if (n > 0 and n < buf.len) {
            buf[n] = ',';
            n += 1;
        }
        const c = @min(x.n.len, buf.len - n);
        @memcpy(buf[n .. n + c], x.n[0..c]);
        n += c;
    }
    return buf[0..n];
}

// ------------------------------------------------------------------------------------------------ text rendering

pub const BufWriter = struct {
    buf: []u8,
    len: usize = 0,
    overflow: bool = false,

    pub fn raw(w: *BufWriter, s: []const u8) void {
        if (w.len + s.len > w.buf.len) {
            w.overflow = true;
            return;
        }
        @memcpy(w.buf[w.len..][0..s.len], s);
        w.len += s.len;
    }

    pub fn print(w: *BufWriter, comptime fmt: []const u8, args: anytype) void {
        const r = std.fmt.bufPrint(w.buf[w.len..], fmt, args) catch {
            w.overflow = true;
            return;
        };
        w.len += r.len;
    }

    /// Text with quotes and control bytes made safe for a single line.
    pub fn quoted(w: *BufWriter, s: []const u8) void {
        w.raw("\"");
        for (s) |c| {
            if (c == '"' or c == '\\') {
                w.raw("\\");
                w.raw(&[_]u8{c});
            } else if (c < 0x20) w.raw(" ") else w.raw(&[_]u8{c});
        }
        w.raw("\"");
    }

    pub fn slice(w: *const BufWriter) []const u8 {
        return w.buf[0..w.len];
    }
};

pub fn roleShort(role: u32) []const u8 {
    const n = elements.Store.roleName(role);
    return if (n.len == 0) "other" else n;
}

pub const CtxOpts = struct {
    /// Only elements changed after this desk seq (0 = all).
    since: u64 = 0,
    /// Cap per window.
    per_window: u32 = 80,
    /// Include non-interactive labelled text.
    text: bool = true,
    /// Only this window slot (0xFFFF = all).
    only_win: u16 = desk_mod.no_win,
    now: u64 = 0,
};

/// Compact model-facing description of the desk: one line per window, one per element, snapshot-bound refs.
/// Roughly 12 tokens per element; fully-occluded windows are summarised in one line.
pub fn contextText(d: *Desk, o: CtxOpts, w: *BufWriter) void {
    w.print("@{d} screen {d}x{d} windows {d}\n", .{ d.seq, d.cfg.display_w, d.cfg.display_h, countWins(d) });
    for (d.wins, 0..) |*wn, wi| {
        if (!wn.live) continue;
        if (o.only_win != desk_mod.no_win and o.only_win != wi) continue;
        w.print("w{d} ", .{wi});
        w.quoted(wn.title[0..wn.title_len]);
        w.print(" app={s} {d},{d},{d},{d} z{d} vis{d}%{s} stable{d}ms\n", .{
            wn.app[0..wn.app_len], wn.bounds.x,                             wn.bounds.y,                                                              wn.bounds.w, wn.bounds.h, wn.z,
            wn.vis_pm / 10,        if (d.focus_win == wi) " focus" else "", if (o.now > 0) @min(99999, d.windowStableMs(@intCast(wi), o.now)) else 0,
        });
        if (wn.vis_pm == 0 and o.only_win == desk_mod.no_win) {
            w.raw("  (fully covered; ask for it explicitly)\n");
            continue;
        }
        var shown: u32 = 0;
        for (d.nodes, 0..) |*n, i| {
            if (n.win != wi or !d.store.live[i]) continue;
            const e = &d.store.elems[i];
            if (o.since != 0 and e.ver <= o.since) continue;
            const inter = n.nflags & desk_mod.NodeFlag.interactive != 0;
            if (!inter and !(o.text and e.role == 5 and e.label_len > 0)) continue;
            if (e.frame.w <= 0 or e.frame.h <= 0) continue;
            // Hidden controls (closed menus report a sentinel position far off screen) cannot be acted on by
            // position and would crowd the bounded map out of the visible ones.
            if (e.flags & abi.AxFlag.offscreen != 0) continue;
            if (wn.bounds.w > 0 and wn.bounds.h > 0 and !desk_mod.intersects(e.frame, wn.bounds)) continue;
            if (shown >= o.per_window) {
                w.raw("  ...\n");
                break;
            }
            shown += 1;
            w.print("  e{x} {s} ", .{ d.makeRef(@intCast(i)), roleShort(e.role) });
            w.quoted(e.label[0..e.label_len]);
            if (e.value_len > 0 and e.flags & abi.AxFlag.secure == 0) {
                w.raw(" =");
                w.quoted(e.value[0..e.value_len]);
            }
            w.print(" {d},{d},{d},{d}", .{ e.frame.x, e.frame.y, e.frame.w, e.frame.h });
            if (e.flags & abi.AxFlag.enabled == 0) w.raw(" disabled");
            if (e.flags & abi.AxFlag.focused != 0) w.raw(" focused");
            if (e.flags & abi.AxFlag.checked != 0) w.raw(" checked");
            if (e.flags & abi.AxFlag.secure != 0) w.raw(" secure");
            if (n.dup_n > 1) w.print(" #{d}/{d}", .{ n.sib_ord + 1, n.dup_n });
            w.raw("\n");
        }
    }
}

pub fn countWins(d: *const Desk) u32 {
    var n: u32 = 0;
    for (d.wins) |*w| n += @intFromBool(w.live);
    return n;
}

// ------------------------------------------------------------------------------------------------ tests
