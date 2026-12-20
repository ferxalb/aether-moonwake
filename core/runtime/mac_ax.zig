//! macOS accessibility snapshot: up to `max_ax_wins` windows of one application, bounded in elements and time,
//! with window identities bound to CGWindowIDs; plus the background AX actions (AXPress, AXValue).
const std = @import("std");
const cf = @import("cf.zig");
const sync = @import("sync.zig");
const mac_win = @import("mac_win.zig");
const attr = @import("mac_ax_attr.zig");
const OdlAxWin = @import("mac_types.zig").OdlAxWin;
const Observer = @import("mac_observer.zig").Observer;

const Role = attr.Role;
const Node = attr.Node;
const AxFlag = attr.AxFlag;
const BatchIdx = attr.BatchIdx;
const max_ax_wins = attr.max_ax_wins;
const copyAttr = attr.copyAttr;
const strAttr = attr.strAttr;
const boolAttr = attr.boolAttr;
const boolOf = attr.boolOf;
const pointOf = attr.pointOf;
const sizeOf = attr.sizeOf;
const valueText = attr.valueText;
const batchArray = attr.batchArray;
const roleCode = attr.roleCode;
const frameOf = attr.frameOf;
const visible = attr.visible;
const clampI32 = attr.clampI32;
const focusedApp = attr.focusedApp;

/// Bounded snapshot of up to `max_ax_wins` windows of one application (the focused one, or the target set with
/// `setTarget`). AX IPC blocks on the target app, so every element gets a messaging timeout; a hung app costs at
/// most that timeout per call and the snapshot is cut at the deadline.
///
/// Window ids are CGWindowIDs whenever the AX frame matches a window-server window, so the map, the engine and the
/// window monitor agree on identity. Unmatched windows (off-screen, mid-animation) get an id with bit 63 set,
/// which background input refuses.
pub const Ax = struct {
    nodes: []Node,
    n: usize = 0,
    wins: [max_ax_wins]OdlAxWin = @splat(.{}),
    n_wins: usize = 0,
    /// first snapshotted window (wins[0])
    pid: i32 = 0,
    window_id: u64 = 0,
    app_name: [64]u8 = undefined,
    app_name_len: u8 = 0,
    window_title: [128]u8 = undefined,
    window_title_len: u8 = 0,
    /// where keyboard focus really is, independent of the target (0 when unknown)
    focus_pid: i32 = 0,
    focus_window_id: u64 = 0,
    timed_out: bool = false,
    target_pid: i32 = 0,
    target_title: [128]u8 = @splat(0),
    cg: mac_win.List = .{},
    /// accessibility notifications of the snapshotted application (mac_observer.zig), pumped by the AX worker
    observer: Observer = .{},

    pub fn init(gpa: std.mem.Allocator, cap: usize) !Ax {
        return .{ .nodes = try gpa.alloc(Node, cap) };
    }

    pub fn setTarget(a: *Ax, pid: i32, title: []const u8) void {
        a.target_pid = pid;
        @memset(&a.target_title, 0);
        const n = @min(title.len, a.target_title.len - 1);
        @memcpy(a.target_title[0..n], title[0..n]);
    }

    /// Services accessibility notifications of the snapshotted application (the explicit target before the first
    /// snapshot). Non-blocking; the AX worker snapshots when `count` > 0. Same shape as the Linux PAL's pump.
    pub fn pumpEvents(a: *Ax) struct { count: u32, flags: u32, pid: i32 } {
        a.observer.watch(if (a.pid > 0) a.pid else a.target_pid);
        const r = a.observer.pump();
        return .{ .count = r.count, .flags = r.flags, .pid = r.pid };
    }

    fn targetTitle(a: *const Ax) []const u8 {
        return std.mem.sliceTo(&a.target_title, 0);
    }

    pub fn trusted() bool {
        return cf.AXIsProcessTrusted() != 0;
    }

    /// Shows the system Accessibility prompt once (no effect if already granted).
    pub fn requestTrust() bool {
        const opts = cf.dict(&.{cf.kAXTrustedCheckOptionPrompt}, &.{cf.kCFBooleanTrue}) orelse return false;
        defer cf.CFRelease(opts);
        return cf.AXIsProcessTrustedWithOptions(opts) != 0;
    }

    pub fn deinit(a: *Ax) void {
        a.observer.stop();
        a.release();
    }

    fn release(a: *Ax) void {
        for (a.nodes[0..a.n]) |*nd| {
            if (nd.kids) |k| cf.CFRelease(k);
            cf.CFRelease(nd.ref);
        }
        a.n = 0;
    }

    /// Identity of an AX window: its CGWindowID when the frame matches a window-server window of the same process,
    /// else a hash-derived id with bit 63 set (never a valid CGWindowID).
    fn windowId(a: *const Ax, e: cf.AXUIElementRef, pid: i32, p: cf.CGPoint, s: cf.CGSize, title: []const u8) u64 {
        if (mac_win.matchFrame(a.cg.slice(), pid, p.x, p.y, s.width, s.height, title)) |id| return id;
        return (@as(u64, cf.CFHash(e)) ^ (@as(u64, @intCast(@as(u32, @bitCast(pid)))) << 32)) | (1 << 63);
    }

    /// Snapshots the target application's windows: the focused window first, then the others (sheets and dialogs
    /// included, minimized ones skipped), breadth first, at most nodes.len elements in total, bounded by `budget_ns`.
    /// The first window may use up to three quarters of the element budget; the others share what remains.
    pub fn snapshot(a: *Ax, budget_ns: u64) !void {
        a.release();
        a.timed_out = false;
        a.n_wins = 0;
        a.pid = 0;
        a.window_id = 0;
        a.window_title_len = 0;
        a.app_name_len = 0;
        a.focus_pid = 0;
        a.focus_window_id = 0;
        const deadline = sync.now() + budget_ns;
        mac_win.enumerate(&a.cg);

        // Real keyboard focus, independent of the target, so a background target never claims focus.
        var focus_win: ?cf.AXUIElementRef = null;
        defer if (focus_win) |fw| cf.CFRelease(fw);
        if (focusedApp()) |fa| {
            defer cf.CFRelease(fa);
            _ = cf.AXUIElementSetMessagingTimeout(fa, 0.25);
            _ = cf.AXUIElementGetPid(fa, &a.focus_pid);
            if (copyAttr(fa, "AXFocusedWindow")) |fw| {
                focus_win = fw;
                _ = cf.AXUIElementSetMessagingTimeout(fw, 0.25);
                const fr = frameOf(fw);
                var tb: [128]u8 = undefined;
                a.focus_window_id = a.windowId(fw, a.focus_pid, fr.p, fr.s, strAttr(fw, "AXTitle", &tb));
            }
        }

        // Target application: explicit pid, else the window whose title (or application name) contains the target
        // text, else the focused application.
        var pid = a.target_pid;
        var title_filter: []const u8 = "";
        const want = a.targetTitle();
        if (pid <= 0 and want.len > 0) {
            const w = mac_win.findByText(a.cg.slice(), want) orelse return error.TargetNotFound;
            pid = w.pid;
            if (mac_win.containsCI(w.titleSlice(), want)) title_filter = want;
        }
        if (pid <= 0) pid = a.focus_pid;
        if (pid <= 0) return error.NoFocusedApp;
        a.pid = pid;
        const app = cf.AXUIElementCreateApplication(pid);
        defer cf.CFRelease(app);
        _ = cf.AXUIElementSetMessagingTimeout(app, 0.25);
        a.app_name_len = @intCast(strAttr(app, "AXTitle", &a.app_name).len);

        // Candidate windows: focused (or main) window first, then AXWindows in order, de-duplicated.
        var cand: [max_ax_wins]cf.AXUIElementRef = undefined;
        var nc: usize = 0;
        defer for (cand[0..nc]) |w| cf.CFRelease(w);
        if (copyAttr(app, "AXFocusedWindow") orelse copyAttr(app, "AXMainWindow")) |w| {
            cand[0] = w;
            nc = 1;
        }
        if (copyAttr(app, "AXWindows")) |ws| {
            defer cf.CFRelease(ws);
            if (cf.CFGetTypeID(ws) == cf.CFArrayGetTypeID()) {
                const cnt = cf.CFArrayGetCount(ws);
                var i: cf.CFIndex = 0;
                while (i < cnt and nc < cand.len) : (i += 1) {
                    const w = cf.CFArrayGetValueAtIndex(ws, i) orelse continue;
                    var dup = false;
                    for (cand[0..nc]) |c| {
                        if (cf.CFEqual(c, w) != 0) dup = true;
                    }
                    if (dup) continue;
                    cand[nc] = cf.CFRetain(w);
                    nc += 1;
                }
            }
        }

        for (cand[0..nc]) |w| {
            if (a.n_wins == max_ax_wins or a.n >= a.nodes.len) break;
            if (sync.now() > deadline) {
                a.timed_out = true;
                break;
            }
            _ = cf.AXUIElementSetMessagingTimeout(w, 0.25);
            if (boolAttr(w, "AXMinimized") orelse false) continue;
            var aw: OdlAxWin = .{};
            aw.title_len = @intCast(strAttr(w, "AXTitle", &aw.title).len);
            if (title_filter.len > 0 and !mac_win.containsCI(aw.title[0..aw.title_len], title_filter)) continue;
            const fr = frameOf(w);
            aw.pid = pid;
            aw.window_id = a.windowId(w, pid, fr.p, fr.s, aw.title[0..aw.title_len]);
            aw.x = clampI32(fr.p.x);
            aw.y = clampI32(fr.p.y);
            aw.w = clampI32(fr.s.width);
            aw.h = clampI32(fr.s.height);
            aw.active = @intFromBool(a.focus_window_id != 0 and aw.window_id == a.focus_window_id);
            aw.app_len = a.app_name_len;
            @memcpy(aw.app[0..aw.app_len], a.app_name[0..a.app_name_len]);
            aw.node_start = @intCast(a.n);
            const left = a.nodes.len - a.n;
            const rest = nc - a.n_wins; // candidates not yet walked, this one included
            const share = if (rest <= 1) left else if (a.n_wins == 0) left - left / 4 else left / rest;
            const limit = a.n + @max(share, 1);
            const wi: u8 = @intCast(a.n_wins);
            a.walk(w, wi, fr.p, fr.s, limit, deadline);
            aw.node_count = @intCast(a.n - aw.node_start);
            a.wins[a.n_wins] = aw;
            a.n_wins += 1;
        }
        if (a.n_wins > 0) {
            a.window_id = a.wins[0].window_id;
            a.window_title_len = a.wins[0].title_len;
            @memcpy(a.window_title[0..a.window_title_len], a.wins[0].title[0..a.window_title_len]);
        }
    }

    /// Breadth-first walk of one window, using the node array itself as the queue, up to node index `limit`.
    fn walk(a: *Ax, win: cf.AXUIElementRef, wi: u8, wp: cf.CGPoint, ws: cf.CGSize, limit: usize, deadline: u64) void {
        const cap = @min(limit, a.nodes.len);
        const start = a.n;
        a.addNode(cf.CFRetain(win), 0, wi, wp, ws);
        var head = start;
        while (head < a.n) : (head += 1) {
            const kids = a.nodes[head].kids orelse continue;
            a.nodes[head].kids = null;
            defer cf.CFRelease(kids);
            if (a.n >= cap) continue; // keep draining so every fetched child array is released
            if (sync.now() > deadline) {
                a.timed_out = true;
                continue;
            }
            if (cf.CFGetTypeID(kids) != cf.CFArrayGetTypeID()) continue;
            const parent_id = a.nodes[head].id;
            const cnt = cf.CFArrayGetCount(kids);
            var i: cf.CFIndex = 0;
            while (i < cnt and a.n < cap) : (i += 1) {
                const kid = cf.CFArrayGetValueAtIndex(kids, i) orelse continue;
                a.addNode(cf.CFRetain(kid), parent_id, wi, wp, ws);
            }
        }
    }

    /// Adds one element (taking ownership of `e`). One batched IPC for role, labels, state, frame and children;
    /// value-like attributes only for the roles that use them, and never for secure fields.
    fn addNode(a: *Ax, e: cf.AXUIElementRef, parent: u64, wi: u8, wp: cf.CGPoint, ws: cf.CGSize) void {
        if (a.n == a.nodes.len) {
            cf.CFRelease(e);
            return;
        }
        _ = cf.AXUIElementSetMessagingTimeout(e, 0.25);
        var nd: Node = .{
            .id = (@as(u64, cf.CFHash(e)) ^ (@as(u64, @intCast(@as(u32, @bitCast(a.pid)))) << 32)) | 1,
            .parent = parent,
            .role = Role.other,
            .flags = 0,
            .x = 0,
            .y = 0,
            .w = 0,
            .h = 0,
            .label = undefined,
            .label_len = 0,
            .value = undefined,
            .value_len = 0,
            .ref = e,
            .actionable = false,
            .win_idx = wi,
        };
        var rb: [48]u8 = undefined;
        var sb: [48]u8 = undefined;
        var role: []const u8 = "";
        var sub: []const u8 = "";
        var enabled = true;
        var focused = false;
        var lab: []const u8 = nd.label[0..0];
        var vals: ?cf.CFArrayRef = null;
        if (batchArray()) |names| _ = cf.AXUIElementCopyMultipleAttributeValues(e, names, 0, &vals);
        if (vals) |arr| {
            defer cf.CFRelease(arr);
            const get = struct {
                fn at(x: cf.CFArrayRef, i: BatchIdx) ?cf.CFTypeRef {
                    if (cf.CFArrayGetCount(x) <= @backingInt(i)) return null;
                    const v = cf.CFArrayGetValueAtIndex(x, @backingInt(i)) orelse return null;
                    // Missing attributes come back as AXValue-wrapped errors.
                    if (cf.CFGetTypeID(v) == cf.AXValueGetTypeID() and cf.AXValueGetType(v) == cf.kAXValueAXErrorType) return null;
                    return v;
                }
            }.at;
            role = cf.toUtf8(get(arr, .role), &rb);
            sub = cf.toUtf8(get(arr, .subrole), &sb);
            lab = cf.toUtf8(get(arr, .title), &nd.label);
            if (lab.len == 0) lab = cf.toUtf8(get(arr, .desc), &nd.label);
            if (get(arr, .enabled)) |v| enabled = boolOf(v) orelse true;
            if (get(arr, .focused)) |v| focused = boolOf(v) orelse false;
            if (pointOf(get(arr, .position))) |p| {
                nd.x = p.x;
                nd.y = p.y;
            }
            if (sizeOf(get(arr, .size))) |s| {
                nd.w = s.width;
                nd.h = s.height;
            }
            if (get(arr, .children)) |k| nd.kids = cf.CFRetain(k);
        } else {
            // Batch unsupported by this element: fall back to individual reads (same fields, no children).
            role = strAttr(e, "AXRole", &rb);
            sub = strAttr(e, "AXSubrole", &sb);
            lab = strAttr(e, "AXTitle", &nd.label);
            if (lab.len == 0) lab = strAttr(e, "AXDescription", &nd.label);
            enabled = boolAttr(e, "AXEnabled") orelse true;
            focused = boolAttr(e, "AXFocused") orelse false;
            const fr = frameOf(e);
            nd.x = fr.p.x;
            nd.y = fr.p.y;
            nd.w = fr.s.width;
            nd.h = fr.s.height;
            nd.kids = copyAttr(e, "AXChildren");
        }
        nd.role = roleCode(role, sub);
        const secure = nd.role == Role.secure_field;
        if (secure) nd.flags |= AxFlag.secure;
        if (enabled) nd.flags |= AxFlag.enabled;
        if (focused) nd.flags |= AxFlag.focused;
        if (visible(nd.x, nd.y, nd.w, nd.h, wp, ws)) nd.flags |= AxFlag.showing;
        if (lab.len == 0 and (nd.role == Role.text_field or nd.role == Role.text_area)) lab = strAttr(e, "AXPlaceholderValue", &nd.label);
        if (lab.len == 0 and nd.role == Role.static_text) lab = strAttr(e, "AXValue", &nd.label);
        nd.label_len = @intCast(lab.len);
        // Secure fields: the value is never read.
        if (!secure) switch (nd.role) {
            Role.text_field, Role.text_area, Role.slider, Role.spin_button => if (copyAttr(e, "AXValue")) |v| {
                defer cf.CFRelease(v);
                nd.value_len = @intCast(valueText(v, &nd.value).len);
                if (nd.value_len + 1 >= nd.value.len) nd.flags |= AxFlag.value_truncated; // a prefix at most: never proof of the whole value
            },
            Role.checkbox, Role.radio => if (copyAttr(e, "AXValue")) |v| {
                defer cf.CFRelease(v);
                if (boolOf(v) orelse false) nd.flags |= AxFlag.checked;
            },
            else => {},
        };
        switch (nd.role) {
            Role.list_item, Role.cell, Role.tree_item, Role.tab => if (boolAttr(e, "AXSelected") orelse false) {
                nd.flags |= AxFlag.selected;
            },
            else => {},
        }
        if (nd.role == Role.tree_item or nd.role == Role.popup) {
            if (boolAttr(e, "AXExpanded") orelse false) nd.flags |= AxFlag.expanded;
        }
        if ((nd.role == Role.text_field or nd.role == Role.text_area or secure) and enabled) nd.flags |= AxFlag.editable;
        if (nd.role == Role.dialog) nd.flags |= AxFlag.modal;
        nd.actionable = switch (nd.role) {
            Role.button, Role.checkbox, Role.radio, Role.popup, Role.menu_item, Role.link, Role.tab => true,
            else => false,
        };
        if (nd.actionable) nd.flags |= AxFlag.has_action;
        if (nd.role != Role.other and nd.role != Role.group) nd.flags |= AxFlag.authoritative;
        a.nodes[a.n] = nd;
        a.n += 1;
    }

    pub fn find(a: *const Ax, id: u64) ?*const Node {
        for (a.nodes[0..a.n]) |*nd| if (nd.id == id) return nd;
        return null;
    }

    /// AXPress; verified by the call's status (the engine verifies the visible effect separately).
    pub fn press(a: *const Ax, id: u64) bool {
        const nd = a.find(id) orelse return false;
        return cf.AXUIElementPerformAction(nd.ref, cf.Const.get("AXPress")) == cf.kAXErrorSuccess;
    }

    /// Sets AXValue directly without stealing keyboard focus and reads it back for verification.
    pub fn setValue(a: *const Ax, id: u64, text: []const u8) bool {
        const nd = a.find(id) orelse return false;
        if (nd.role == Role.secure_field) return false;
        const s = cf.str(text) orelse return false;
        defer cf.CFRelease(s);
        if (cf.AXUIElementSetAttributeValue(nd.ref, cf.Const.get("AXValue"), s) != cf.kAXErrorSuccess) return false;
        var back: [512]u8 = undefined;
        const got = strAttr(nd.ref, "AXValue", &back);
        return std.mem.eql(u8, got, text[0..@min(text.len, back.len)]);
    }

    pub fn appName(a: *const Ax) []const u8 {
        return a.app_name[0..a.app_name_len];
    }
    pub fn windowTitle(a: *const Ax) []const u8 {
        return a.window_title[0..a.window_title_len];
    }
};
