//! Progressive observation selection and wait conditions (sans-I/O).
//!
//! The cheapest sufficient observation is chosen from what the desk already knows:
//!   0 local      the map answers it (existence, state, value, stability); optionally a local pixel check
//!   1 delta      a compact semantic delta: only elements that changed since a sequence number
//!   2 crops      targeted visual crops of damage that no accessibility change explains
//!   3 window     one window image
//!   4 full       a full screenshot, only when nothing smaller can describe the change
//! `plan` never touches pixels; it returns the level, the rectangles to capture, and the reason, so a host can
//! count what it avoided.
const std = @import("std");
const abi = @import("abi.zig");
const desk_mod = @import("desk.zig");
const resolve = @import("resolve.zig");
const policy = @import("policy.zig");
const unite = @import("framediff.zig").unite;
const Desk = desk_mod.Desk;
const Rect = abi.Rect;

pub const Level = enum(u8) { local = 0, delta = 1, crops = 2, window = 3, full = 4 };

pub const Goal = enum(u8) {
    /// "Is this target still what I think it is?"
    verify_target,
    /// "What changed since X?"
    changed,
    /// "What does the screen say / contain?" answerable from text.
    read_state,
    /// The caller needs to see pixels (unknown or graphical content).
    visual,
};

pub const Reason = enum(u8) {
    answered_by_map,
    semantic_delta_explains,
    no_change,
    unexplained_damage_small,
    unexplained_damage_window,
    unexplained_damage_screen,
    ax_stale,
    visual_requested,
    target_gone,
    several_windows,
};

pub const Request = struct {
    goal: Goal = .changed,
    /// Desk seq of the observation the caller already has (semantic delta base).
    since_seq: u64 = 0,
    /// Desk damage counter of that observation.
    since_dmg: u64 = 0,
    win: u16 = desk_mod.no_win,
    target_slot: ?u32 = null,
    max_crops: u8 = 4,
    now: u64 = 0,
    /// Pixels the caller is prepared to ask for as crops before a whole window is cheaper.
    crop_budget_px: u64 = 200_000,
};

pub const Plan = struct {
    level: Level = .local,
    reason: Reason = .no_change,
    n_rects: u8 = 0,
    rects: [abi.max_obs_rects]Rect = @splat(.{}),
    /// Elements changed since `since_seq` (what a delta would list).
    changed_elements: u32 = 0,
    /// Pixels the plan would capture (0 for levels 0 and 1).
    capture_px: u64 = 0,
    /// Level 0 only: a local pixel comparison of this rect confirms a target without any model.
    check_rect: ?Rect = null,
    /// Window the plan concerns (level 3).
    win: u16 = desk_mod.no_win,
};

fn rectArea(r: Rect) u64 {
    return @as(u64, @intCast(@max(r.w, 0))) * @as(u64, @intCast(@max(r.h, 0)));
}

/// The part of `r` on the display, or null when none of it is visible.
fn visiblePart(d: *const Desk, r: Rect) ?Rect {
    const x0 = std.math.clamp(@as(i64, r.x), 0, d.cfg.display_w);
    const y0 = std.math.clamp(@as(i64, r.y), 0, d.cfg.display_h);
    const x1 = std.math.clamp(@as(i64, r.x) + r.w, 0, d.cfg.display_w);
    const y1 = std.math.clamp(@as(i64, r.y) + r.h, 0, d.cfg.display_h);
    if (x1 <= x0 or y1 <= y0) return null;
    return .{ .x = @intCast(x0), .y = @intCast(y0), .w = @intCast(x1 - x0), .h = @intCast(y1 - y0) };
}

fn addRect(p: *Plan, r: Rect, cap: u8) void {
    if (cap == 0) return;
    var i: u8 = 0; // merge into an overlapping rect first
    while (i < p.n_rects) : (i += 1) {
        if (desk_mod.intersects(p.rects[i], r)) {
            p.rects[i] = unite(p.rects[i], r);
            return;
        }
    }
    if (p.n_rects < @min(cap, abi.max_obs_rects)) {
        p.rects[p.n_rects] = r;
        p.n_rects += 1;
        return;
    }
    // out of slots: fold into the last rect (bounded work, never drops damage)
    p.rects[p.n_rects - 1] = unite(p.rects[p.n_rects - 1], r);
}

/// Choose the cheapest sufficient observation.
pub fn plan(d: *const Desk, req: Request) Plan {
    var p: Plan = .{};

    // Target verification: purely local while the target exists and its window is not being repainted.
    if (req.goal == .verify_target) {
        const slot = req.target_slot orelse {
            p.reason = .target_gone;
            return p;
        };
        const e = d.elem(slot) orelse {
            p.reason = .target_gone;
            return p;
        };
        const n = d.nodeAt(slot).?;
        p.reason = .answered_by_map;
        // A pixel confirmation is cheap and local when the node has a print; the host compares and never sends it.
        if (n.fp.valid != 0) p.check_rect = e.frame;
        return p;
    }

    // Which windows changed since the caller's observation?
    var changed_wins: u32 = 0;
    var damaged_area: u64 = 0;
    var damaged_win: u16 = desk_mod.no_win;
    var ax_stale = false;
    for (d.wins, 0..) |*w, wi| {
        if (!w.live) continue;
        if (req.win != desk_mod.no_win and req.win != wi) continue;
        const dmg = w.dmg_ctr > req.since_dmg;
        const ax = w.ax_ver > req.since_seq;
        if (!dmg and !ax and w.geom_ver <= req.since_seq) continue;
        changed_wins += 1;
        damaged_win = @intCast(wi);
        if (dmg and w.ax_ns < w.last_damage_ns) ax_stale = true; // pixels changed after the last accessibility sync
        if (dmg) damaged_area += rectArea(w.bounds);
    }

    // Elements that changed (the delta payload).
    for (d.nodes, 0..) |*n, i| {
        if (!d.store.live[i] or n.win == desk_mod.no_win) continue;
        if (req.win != desk_mod.no_win and req.win != n.win) continue;
        if (d.store.elems[i].ver > req.since_seq) p.changed_elements += 1;
    }
    p.win = damaged_win;

    if (req.goal == .visual) {
        p.reason = .visual_requested;
        p.level = if (damaged_win != desk_mod.no_win and changed_wins == 1) .window else .full;
        p.capture_px = if (p.level == .window) rectArea(d.wins[damaged_win].bounds) else @as(u64, d.cfg.display_w) * d.cfg.display_h;
        return p;
    }

    if (changed_wins == 0 and p.changed_elements == 0) {
        p.reason = .no_change;
        p.level = .local;
        return p;
    }

    // Accessibility is current and explains the change: a semantic delta is enough.
    if (!ax_stale and p.changed_elements > 0) {
        p.level = .delta;
        p.reason = .semantic_delta_explains;
        return p;
    }

    // Pixels changed that no accessibility sync has seen. If the window has no useful elements (canvas, video,
    // custom-drawn UI) only pixels can describe it; otherwise refresh accessibility first (cheaper than pixels).
    if (ax_stale and req.goal == .read_state) {
        p.level = .delta;
        p.reason = .ax_stale;
        return p;
    }

    if (changed_wins > 1) {
        p.level = .full;
        p.reason = .several_windows;
        p.capture_px = @as(u64, d.cfg.display_w) * d.cfg.display_h;
        return p;
    }

    // One window with unexplained damage: collect its damaged elements' rects as crops, else the window.
    const w = &d.wins[damaged_win];
    var crop_px: u64 = 0;
    for (d.nodes, 0..) |*n, i| {
        if (!d.store.live[i] or n.win != damaged_win) continue;
        if (n.changed_ns < w.last_damage_ns -| 1_000_000 or n.nflags & desk_mod.NodeFlag.fp_dirty == 0) continue;
        const e = &d.store.elems[i];
        // Clipped before merging: a union within the display always fits in Rect, so no visible damage is cut off.
        if (e.role != 1) if (visiblePart(d, e.frame)) |r| addRect(&p, r, req.max_crops);
    }
    for (p.rects[0..p.n_rects]) |r| crop_px += rectArea(r);
    if (p.n_rects > 0 and crop_px <= req.crop_budget_px and crop_px * 2 < rectArea(w.bounds)) {
        p.level = .crops;
        p.reason = .unexplained_damage_small;
        p.capture_px = crop_px;
        return p;
    }
    p.n_rects = 0;
    if (rectArea(w.bounds) * 100 >= @as(u64, d.cfg.display_w) * d.cfg.display_h * 60) {
        p.level = .full;
        p.reason = .unexplained_damage_screen;
        p.capture_px = @as(u64, d.cfg.display_w) * d.cfg.display_h;
    } else {
        p.level = .window;
        p.reason = .unexplained_damage_window;
        p.win = damaged_win;
        p.capture_px = rectArea(w.bounds);
    }
    return p;
}

// ------------------------------------------------------------------------------------------------ wait conditions

pub const CondKind = enum(u8) { exists, gone, value_contains, enabled, disabled, stable, window_exists, title_contains };

pub const Cond = struct {
    kind: CondKind = .exists,
    query: resolve.Query = .{},
    text: [48]u8 = undefined,
    text_len: u8 = 0,
    ms: u32 = 300,
};

/// Parse "<kind> <query...>" for the kinds: exists, gone, enabled, disabled, value "<text>" of <query>, stable <ms>,
/// window <title>.  Examples: `exists button Save`, `gone "Loading"`, `value "42" of "Display"`, `stable 300`,
/// `window Calculator`.
pub fn parseCond(src: []const u8) ?Cond {
    var c: Cond = .{};
    const s = std.mem.trim(u8, src, " \t");
    const sp = std.mem.indexOfAny(u8, s, " \t") orelse s.len;
    const head = s[0..sp];
    const rest = std.mem.trim(u8, s[sp..], " \t");
    if (policy.eqlIgnoreCase(head, "exists")) {
        c.kind = .exists;
    } else if (policy.eqlIgnoreCase(head, "gone")) {
        c.kind = .gone;
    } else if (policy.eqlIgnoreCase(head, "enabled")) {
        c.kind = .enabled;
    } else if (policy.eqlIgnoreCase(head, "disabled")) {
        c.kind = .disabled;
    } else if (policy.eqlIgnoreCase(head, "stable")) {
        c.kind = .stable;
        c.ms = std.fmt.parseInt(u32, rest, 10) catch 300;
        return c;
    } else if (policy.eqlIgnoreCase(head, "window")) {
        c.kind = .window_exists;
        c.text_len = @intCast(@min(rest.len, c.text.len));
        @memcpy(c.text[0..c.text_len], rest[0..c.text_len]);
        return if (c.text_len > 0) c else null;
    } else if (policy.eqlIgnoreCase(head, "title")) {
        c.kind = .title_contains;
        c.text_len = @intCast(@min(rest.len, c.text.len));
        @memcpy(c.text[0..c.text_len], rest[0..c.text_len]);
        return if (c.text_len > 0) c else null;
    } else if (policy.eqlIgnoreCase(head, "value")) {
        c.kind = .value_contains;
        // value "<text>" of <query>
        var i: usize = 0;
        const t = rest;
        if (t.len == 0) return null;
        var txt: []const u8 = undefined;
        if (t[0] == '"' or t[0] == '\'') {
            const q = t[0];
            const end = std.mem.indexOfScalarPos(u8, t, 1, q) orelse return null;
            txt = t[1..end];
            i = end + 1;
        } else {
            const e = std.mem.indexOfAny(u8, t, " \t") orelse t.len;
            txt = t[0..e];
            i = e;
        }
        c.text_len = @intCast(@min(txt.len, c.text.len));
        @memcpy(c.text[0..c.text_len], txt[0..c.text_len]);
        var tail = std.mem.trim(u8, t[i..], " \t");
        if (std.ascii.startsWithIgnoreCase(tail, "of ")) tail = std.mem.trim(u8, tail[3..], " \t");
        c.query = resolve.parseQuery(tail);
        return if (c.query.bad) null else c;
    } else return null;
    c.query = resolve.parseQuery(rest);
    return if (c.query.bad) null else c;
}

pub const Eval = struct { met: bool, slot: u32 = 0, ref: u64 = 0 };

pub fn evalCond(d: *Desk, c: *const Cond, now: u64) Eval {
    switch (c.kind) {
        .stable => {
            // every live window quiet for ms
            for (d.wins, 0..) |*w, wi| {
                if (!w.live or w.vis_pm == 0) continue;
                if (d.windowStableMs(@intCast(wi), now) < c.ms) return .{ .met = false };
            }
            return .{ .met = true };
        },
        .window_exists => {
            for (d.wins) |*w| if (w.live and policy.containsIgnoreCase(w.title[0..w.title_len], c.text[0..c.text_len])) return .{ .met = true };
            return .{ .met = false };
        },
        .title_contains => {
            if (d.focus_win != desk_mod.no_win) {
                const w = &d.wins[d.focus_win];
                return .{ .met = policy.containsIgnoreCase(w.title[0..w.title_len], c.text[0..c.text_len]) };
            }
            return .{ .met = false };
        },
        else => {},
    }
    var hits: [4]resolve.Hit = undefined;
    const n = resolve.runQuery(d, &c.query, &hits);
    switch (c.kind) {
        .exists => return if (n > 0) .{ .met = true, .slot = hits[0].slot, .ref = hits[0].ref } else .{ .met = false },
        .gone => return .{ .met = n == 0 },
        .enabled, .disabled => {
            if (n == 0) return .{ .met = false };
            const e = d.elem(hits[0].slot).?;
            const en = e.flags & abi.AxFlag.enabled != 0;
            return .{ .met = (c.kind == .enabled) == en, .slot = hits[0].slot, .ref = hits[0].ref };
        },
        .value_contains => {
            var i: u32 = 0;
            while (i < n) : (i += 1) {
                const e = d.elem(hits[i].slot).?;
                if (e.flags & abi.AxFlag.secure != 0) continue;
                if (policy.containsIgnoreCase(e.value[0..e.value_len], c.text[0..c.text_len]) or
                    policy.containsIgnoreCase(e.label[0..e.label_len], c.text[0..c.text_len])) return .{ .met = true, .slot = hits[i].slot, .ref = hits[i].ref };
            }
            return .{ .met = false };
        },
        else => return .{ .met = false },
    }
}

// ------------------------------------------------------------------------------------------------ tests

const testing = std.testing;
const TestDesk = desk_mod.TestDesk;
const testUp = desk_mod.testUp;

fn mk() !struct { t: TestDesk, w: u16 } {
    const t = try TestDesk.init(.{});
    const d = t.d;
    const w = d.updateWindow(0, .{ .window_id = 1, .pid = 1, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 0, .y = 0, .w = 640, .h = 480 } }, "App", "app").?;
    d.beginSnapshot(w);
    _ = d.upsert(0, w, testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = 0, .y = 0, .w = 640, .h = 480 }, "App", ""));
    _ = d.upsert(0, w, testUp(2, 1, 2, abi.AxFlag.enabled, .{ .x = 10, .y = 10, .w = 80, .h = 30 }, "Go", ""));
    _ = d.upsert(0, w, testUp(3, 1, 5, abi.AxFlag.enabled, .{ .x = 10, .y = 60, .w = 300, .h = 30 }, "Status", "ready"));
    d.endSnapshot(0, w);
    return .{ .t = t, .w = w };
}

test "plan: nothing changed is answered locally" {
    var f = try mk();
    defer f.t.deinit();
    const d = f.t.d;
    const p = plan(d, .{ .goal = .changed, .since_seq = d.seq, .since_dmg = d.dmg_ctr });
    try testing.expectEqual(Level.local, p.level);
    try testing.expectEqual(Reason.no_change, p.reason);
}

test "plan: an explained change costs a semantic delta, not pixels" {
    var f = try mk();
    defer f.t.deinit();
    const d = f.t.d;
    const base = d.seq;
    const base_dmg = d.dmg_ctr;
    d.damageRects(1000, &.{.{ .x = 10, .y = 60, .w = 300, .h = 30 }});
    d.beginSnapshot(f.w);
    _ = d.upsert(2000, f.w, testUp(1, 0, 1, abi.AxFlag.enabled, .{ .x = 0, .y = 0, .w = 640, .h = 480 }, "App", ""));
    _ = d.upsert(2000, f.w, testUp(2, 1, 2, abi.AxFlag.enabled, .{ .x = 10, .y = 10, .w = 80, .h = 30 }, "Go", ""));
    _ = d.upsert(2000, f.w, testUp(3, 1, 5, abi.AxFlag.enabled, .{ .x = 10, .y = 60, .w = 300, .h = 30 }, "Status", "done"));
    d.endSnapshot(2000, f.w);
    const p = plan(d, .{ .goal = .changed, .since_seq = base, .since_dmg = base_dmg });
    try testing.expectEqual(Level.delta, p.level);
    try testing.expectEqual(@as(u32, 1), p.changed_elements);
    try testing.expectEqual(@as(u64, 0), p.capture_px);
}

test "plan: unexplained damage escalates crops, window, full as it grows" {
    var f = try mk();
    defer f.t.deinit();
    const d = f.t.d;
    const base = d.seq;
    const base_dmg = d.dmg_ctr;
    // pixels change at a control but accessibility has not been refreshed
    d.damageRects(5_000_000, &.{.{ .x = 12, .y = 12, .w = 20, .h = 10 }});
    const p = plan(d, .{ .goal = .changed, .since_seq = base, .since_dmg = base_dmg });
    try testing.expectEqual(Level.crops, p.level);
    try testing.expect(p.n_rects == 1 and p.capture_px < 5000);
    // pixel change inside a window with no elements around: a whole window image
    d.damageRects(6_000_000, &.{.{ .x = 400, .y = 300, .w = 100, .h = 100 }});
    var d2 = plan(d, .{ .goal = .changed, .since_seq = base, .since_dmg = base_dmg });
    try testing.expect(d2.level == .crops or d2.level == .window);
    // goal visual always asks for pixels, the narrowest that covers the change
    d2 = plan(d, .{ .goal = .visual, .since_seq = base, .since_dmg = base_dmg });
    try testing.expectEqual(Level.window, d2.level);
    // a second window changing too forces a full screenshot
    const w2 = d.updateWindow(7_000_000, .{ .window_id = 2, .pid = 2, .flags = abi.WindowFlag.visible, .bounds = .{ .x = 700, .y = 0, .w = 300, .h = 300 } }, "B", "b").?;
    _ = w2;
    d.damageRects(7_000_000, &.{ .{ .x = 12, .y = 12, .w = 20, .h = 10 }, .{ .x = 710, .y = 10, .w = 20, .h = 10 } });
    d2 = plan(d, .{ .goal = .changed, .since_seq = base, .since_dmg = base_dmg });
    try testing.expectEqual(Level.full, d2.level);
}

test "plan: target verification is local and offers a pixel check when a print exists" {
    var f = try mk();
    defer f.t.deinit();
    const d = f.t.d;
    const slot = d.store.find(2).?;
    var p = plan(d, .{ .goal = .verify_target, .target_slot = slot });
    try testing.expectEqual(Level.local, p.level);
    try testing.expect(p.check_rect == null);
    var buf: [640 * 480 * 4]u8 = @splat(200);
    _ = d.pixels(.{ .px = &buf, .w = 640, .h = 480, .stride = 2560 });
    p = plan(d, .{ .goal = .verify_target, .target_slot = slot });
    try testing.expect(p.check_rect != null);
    p = plan(d, .{ .goal = .verify_target, .target_slot = 99 });
    try testing.expectEqual(Reason.target_gone, p.reason);
}

test "conditions: parse and evaluate" {
    var f = try mk();
    defer f.t.deinit();
    const d = f.t.d;
    const c1 = parseCond("exists button Go").?;
    try testing.expect(evalCond(d, &c1, 0).met);
    const c2 = parseCond("gone button Stop").?;
    try testing.expect(evalCond(d, &c2, 0).met);
    const c3 = parseCond("value \"ready\" of Status").?;
    try testing.expect(evalCond(d, &c3, 0).met);
    const c4 = parseCond("value done of Status").?;
    try testing.expect(!evalCond(d, &c4, 0).met);
    const c5 = parseCond("enabled button Go").?;
    try testing.expect(evalCond(d, &c5, 0).met);
    const c6 = parseCond("window app").?;
    try testing.expect(evalCond(d, &c6, 0).met);
    d.damageRects(1_000_000_000, &.{.{ .x = 5, .y = 5, .w = 5, .h = 5 }});
    const c7 = parseCond("stable 300").?;
    try testing.expect(!evalCond(d, &c7, 1_100_000_000).met);
    try testing.expect(evalCond(d, &c7, 1_400_000_000).met);
    try testing.expect(parseCond("") == null);
    try testing.expect(parseCond("explode now") == null);
    try testing.expect(parseCond("value") == null);
}
