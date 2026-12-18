//! Element queries: matching, role names, hit testing and query scoring.
const std = @import("std");
const abi = @import("abi.zig");
const policy = @import("policy.zig");
const hub_elements = @import("elements.zig");

const Rect = hub_elements.Rect;
const Store = hub_elements.Store;

pub const Match = extern struct {
    id: u64 = 0,
    frame: Rect = .{},
    role: u32 = 0,
    flags: u32 = 0,
    score: u32 = 0,
    risk: u32 = 0,
    exact: u32 = 0,
    _pad: u32 = 0,
};

pub fn isInteractiveRole(role: u32) bool {
    // Matches AccessibilityPAL.roleCode: 2=Button, 3=TextField, 4=TextArea, 6=CheckBox,
    // 7=RadioButton, 8=PopUpButton, 9=MenuItem, 10=Link, 13=Tab, 14=SecureTextField
    return switch (role) {
        2, 3, 4, 6, 7, 8, 9, 10, 13, 14, 15, 17, 18, 22 => true,
        else => false,
    };
}

pub fn roleName(role: u32) []const u8 {
    return switch (role) {
        1 => "window",
        2 => "button",
        3 => "textfield",
        4 => "textarea",
        5 => "statictext",
        6 => "checkbox",
        7 => "radiobutton",
        8 => "popupbutton",
        9 => "menuitem",
        10 => "link",
        11 => "scrollarea",
        12 => "group",
        13 => "tab",
        14 => "securetextfield",
        15 => "listitem",
        16 => "cell",
        17 => "slider",
        18 => "spinbutton",
        19 => "menu",
        20 => "toolbar",
        21 => "image",
        22 => "treeitem",
        23 => "dialog",
        else => "",
    };
}

/// Smallest live element whose frame contains (x, y), preferring interactive roles: the target a pixel action
/// lands on, used to bind model clicks to an element (risk classification, geometry staleness, secure fields).
pub fn hitTest(s: *const Store, x: i32, y: i32) ?u64 {
    var best: ?u64 = null;
    var best_area: i64 = std.math.maxInt(i64);
    var best_interactive = false;
    for (s.elems, s.live) |*e, l| {
        if (!l) continue;
        const f = e.frame;
        if (f.w <= 0 or f.h <= 0 or x < f.x or y < f.y or @as(i64, x) >= @as(i64, f.x) + f.w or @as(i64, y) >= @as(i64, f.y) + f.h) continue;
        const area = @as(i64, f.w) * @as(i64, f.h);
        const inter = isInteractiveRole(e.role);
        if ((inter and !best_interactive) or (inter == best_interactive and area < best_area)) {
            best = e.id;
            best_area = area;
            best_interactive = inter;
        }
    }
    return best;
}

pub fn isInteractive(role: u32) bool {
    return isInteractiveRole(role);
}

/// Pure Zig semantic target matching over the bounded AX mirror.
/// Zero heap allocations: maintains a sorted top-K list directly in `out`.
pub fn matchQuery(s: *const Store, raw_query: []const u8, out: []Match) u32 {
    if (out.len == 0 or raw_query.len == 0) return 0;
    var q_start: usize = 0;
    var q_end: usize = raw_query.len;
    while (q_start < q_end and (raw_query[q_start] == ' ' or raw_query[q_start] == '\t')) q_start += 1;
    while (q_end > q_start and (raw_query[q_end - 1] == ' ' or raw_query[q_end - 1] == '\t')) q_end -= 1;
    if (q_end <= q_start) return 0;
    const q = raw_query[q_start..q_end];

    var count: u32 = 0;
    for (s.elems, s.live) |*e, l| {
        if (!l) continue;
        if (e.frame.w < 4 or e.frame.h < 4) continue;
        const secure = (e.flags & abi.AxFlag.secure) != 0;
        const lbl = e.label[0..e.label_len];
        const val = if (secure) &[_]u8{} else e.value[0..e.value_len];
        const rname = roleName(e.role);

        var score: u32 = 0;
        var exact: u32 = 0;
        if (lbl.len > 0 and policy.eqlIgnoreCase(lbl, q)) {
            score = 100;
            exact = 1;
        } else if (lbl.len > 0 and policy.startsWithIgnoreCase(lbl, q)) {
            score = 80;
        } else if (lbl.len > 0 and policy.containsIgnoreCase(lbl, q)) {
            score = 60;
        } else if (val.len > 0 and policy.eqlIgnoreCase(val, q)) {
            score = 50;
        } else if (val.len > 0 and policy.containsIgnoreCase(val, q)) {
            score = 35;
        } else if (rname.len > 0 and policy.eqlIgnoreCase(rname, q)) {
            score = 20;
        }
        if (score == 0) continue;

        if (isInteractiveRole(e.role)) score += 15;
        if ((e.flags & abi.AxFlag.enabled) != 0) score += 5;

        const cand: Match = .{
            .id = e.id,
            .frame = e.frame,
            .role = e.role,
            .flags = e.flags,
            .score = score,
            .risk = policy.classifyRisk(lbl, abi.ActionKind.click, secure),
            .exact = exact,
        };

        // Insertion sort into bounded `out` (highest score, then smallest area).
        const cand_area: i64 = @as(i64, e.frame.w) * @as(i64, e.frame.h);
        var insert_at: u32 = count;
        var j: u32 = 0;
        while (j < count) : (j += 1) {
            const cur = out[j];
            const cur_area: i64 = @as(i64, cur.frame.w) * @as(i64, cur.frame.h);
            if (cand.score > cur.score or (cand.score == cur.score and cand_area < cur_area)) {
                insert_at = j;
                break;
            }
        }
        if (insert_at < out.len) {
            const limit: u32 = if (count < out.len) count else @intCast(out.len - 1);
            var k: u32 = limit;
            while (k > insert_at) : (k -= 1) {
                out[k] = out[k - 1];
            }
            out[insert_at] = cand;
            if (count < out.len) count += 1;
        }
    }
    return count;
}
