//! macOS accessibility vocabulary and attribute helpers: role mapping, state flags, element records and typed
//! reads of AX attributes. Pure helpers are unit-tested; the AX snapshot itself lives in mac_ax.zig.
const std = @import("std");
const moonwake = @import("moonwake");
const cf = @import("cf.zig");

/// Role codes shared with the Linux adapter and the core (elements.roleName, resolve role words).
pub const Role = struct {
    pub const window: u32 = 1;
    pub const button: u32 = 2;
    pub const text_field: u32 = 3;
    pub const text_area: u32 = 4;
    pub const static_text: u32 = 5;
    pub const checkbox: u32 = 6;
    pub const radio: u32 = 7;
    pub const popup: u32 = 8;
    pub const menu_item: u32 = 9;
    pub const link: u32 = 10;
    pub const scroll_area: u32 = 11;
    pub const group: u32 = 12;
    pub const tab: u32 = 13;
    pub const secure_field: u32 = 14;
    pub const list_item: u32 = 15;
    pub const cell: u32 = 16;
    pub const slider: u32 = 17;
    pub const spin_button: u32 = 18;
    pub const menu: u32 = 19;
    pub const toolbar: u32 = 20;
    pub const image: u32 = 21;
    pub const tree_item: u32 = 22;
    pub const dialog: u32 = 23;
    pub const other: u32 = 0;
};

pub const Node = struct {
    id: u64,
    parent: u64,
    role: u32,
    flags: u32,
    /// points
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    label: [64]u8,
    label_len: u8,
    value: [96]u8,
    value_len: u8,
    ref: cf.AXUIElementRef,
    /// AXChildren fetched with the node's other attributes (one IPC round trip); released once expanded
    kids: ?cf.CFTypeRef = null,
    actionable: bool,
    win_idx: u8 = 0,
};

/// Element state bits; the same values as abi.AxFlag and the Linux adapter.
pub const AxFlag = struct {
    pub const authoritative: u32 = 1 << 0;
    pub const secure: u32 = 1 << 1;
    pub const focused: u32 = 1 << 2;
    pub const enabled: u32 = 1 << 3;
    pub const showing: u32 = 1 << 4;
    pub const checked: u32 = 1 << 5;
    pub const selected: u32 = 1 << 6;
    pub const expanded: u32 = 1 << 7;
    pub const editable: u32 = 1 << 8;
    pub const has_action: u32 = 1 << 9;
    pub const modal: u32 = 1 << 11;
    pub const value_truncated: u32 = 1 << 13;
};

pub const max_ax_wins = 8;

/// Attributes read in one AXUIElementCopyMultipleAttributeValues call per element, in this order. Values that a
/// secure field could carry (AXValue) are never part of this batch; they are read separately and only for roles
/// that are not secure.
pub const batch_attrs = [_][]const u8{ "AXRole", "AXSubrole", "AXTitle", "AXDescription", "AXEnabled", "AXFocused", "AXPosition", "AXSize", "AXChildren" };
pub const BatchIdx = enum(u8) { role, subrole, title, desc, enabled, focused, position, size, children };

pub fn copyAttr(e: cf.AXUIElementRef, comptime name: []const u8) ?cf.CFTypeRef {
    var v: ?cf.CFTypeRef = null;
    if (cf.AXUIElementCopyAttributeValue(e, cf.Const.get(name), &v) != cf.kAXErrorSuccess) return null;
    return v;
}

pub fn strAttr(e: cf.AXUIElementRef, comptime name: []const u8, out: []u8) []const u8 {
    const v = copyAttr(e, name) orelse return out[0..0];
    defer cf.CFRelease(v);
    return cf.toUtf8(v, out);
}

pub fn boolAttr(e: cf.AXUIElementRef, comptime name: []const u8) ?bool {
    const v = copyAttr(e, name) orelse return null;
    defer cf.CFRelease(v);
    return boolOf(v);
}

pub fn boolOf(v: cf.CFTypeRef) ?bool {
    const t = cf.CFGetTypeID(v);
    if (t == cf.CFBooleanGetTypeID()) return cf.CFBooleanGetValue(v) != 0;
    if (t == cf.CFNumberGetTypeID()) {
        var x: i64 = 0;
        if (cf.CFNumberGetValue(v, cf.kCFNumberSInt64Type, &x) != 0) return x != 0;
    }
    return null;
}

pub fn pointOf(v: ?cf.CFTypeRef) ?cf.CGPoint {
    const x = v orelse return null;
    if (cf.CFGetTypeID(x) != cf.AXValueGetTypeID()) return null;
    var p: cf.CGPoint = undefined;
    return if (cf.AXValueGetValue(x, cf.kAXValueCGPointType, &p) != 0) p else null;
}

pub fn sizeOf(v: ?cf.CFTypeRef) ?cf.CGSize {
    const x = v orelse return null;
    if (cf.CFGetTypeID(x) != cf.AXValueGetTypeID()) return null;
    var s: cf.CGSize = undefined;
    return if (cf.AXValueGetValue(x, cf.kAXValueCGSizeType, &s) != 0) s else null;
}

/// AXValue as text, reporting whether conversion dropped part of the source value.
pub fn valueTextChecked(v: cf.CFTypeRef, out: []u8) cf.Utf8Result {
    const t = cf.CFGetTypeID(v);
    if (t == cf.CFStringGetTypeID()) return cf.toUtf8Checked(v, out);
    if (t == cf.CFBooleanGetTypeID()) {
        const s = std.fmt.bufPrint(out, "{d}", .{@intFromBool(cf.CFBooleanGetValue(v) != 0)}) catch return .{ .bytes = out[0..0], .truncated = true };
        return .{ .bytes = s, .truncated = false };
    }
    if (t == cf.CFNumberGetTypeID()) {
        var d: f64 = 0;
        if (cf.CFNumberGetValue(v, cf.kCFNumberDoubleType, &d) == 0 or !std.math.isFinite(d)) return .{ .bytes = out[0..0], .truncated = false };
        if (@abs(d) < 1e15 and d == @trunc(d)) {
            const s = std.fmt.bufPrint(out, "{d}", .{@as(i64, @intFromFloat(d))}) catch return .{ .bytes = out[0..0], .truncated = true };
            return .{ .bytes = s, .truncated = false };
        }
        const s = std.fmt.bufPrint(out, "{d:.3}", .{d}) catch return .{ .bytes = out[0..0], .truncated = true };
        return .{ .bytes = s, .truncated = false };
    }
    return .{ .bytes = out[0..0], .truncated = false };
}

/// AXValue as text: strings verbatim, numbers as integers or with three decimals, booleans as 1/0.
pub fn valueText(v: cf.CFTypeRef, out: []u8) []const u8 {
    return valueTextChecked(v, out).bytes;
}

/// The attribute-name array for the batch read, created once for the process.
pub fn batchArray() ?cf.CFArrayRef {
    const S = struct {
        var arr: ?cf.CFArrayRef = null;
        var once: std.atomic.Mutex = .unlocked;
    };
    if (@atomicLoad(?cf.CFArrayRef, &S.arr, .acquire)) |x| return x;
    while (!S.once.tryLock()) std.atomic.spinLoopHint();
    defer S.once.unlock();
    if (S.arr) |x| return x;
    var names: [batch_attrs.len]cf.CFTypeRef = undefined;
    inline for (batch_attrs, 0..) |nm, i| names[i] = cf.Const.get(nm);
    const arr = cf.CFArrayCreate(null, &names, names.len, @ptrCast(&cf.kCFTypeArrayCallBacks)) orelse return null;
    @atomicStore(?cf.CFArrayRef, &S.arr, arr, .release);
    return arr;
}

pub fn focusedApp() ?cf.AXUIElementRef {
    const sys = cf.AXUIElementCreateSystemWide();
    defer cf.CFRelease(sys);
    _ = cf.AXUIElementSetMessagingTimeout(sys, 0.25);
    const v = copyAttr(sys, "AXFocusedApplication") orelse return null;
    return v;
}

pub fn roleCode(role: []const u8, subrole: []const u8) u32 {
    const eq = std.mem.eql;
    if (eq(u8, subrole, "AXSecureTextField")) return Role.secure_field;
    if (eq(u8, subrole, "AXTabButton")) return Role.tab;
    if (eq(u8, role, "AXWindow")) return if (eq(u8, subrole, "AXDialog") or eq(u8, subrole, "AXSystemDialog")) Role.dialog else Role.window;
    if (eq(u8, role, "AXSheet")) return Role.dialog;
    if (eq(u8, role, "AXButton") or eq(u8, role, "AXMenuButton") or eq(u8, role, "AXDisclosureTriangle")) return Role.button;
    if (eq(u8, role, "AXTextField") or eq(u8, role, "AXComboBox") or eq(u8, role, "AXSearchField")) return Role.text_field;
    if (eq(u8, role, "AXTextArea")) return Role.text_area;
    if (eq(u8, role, "AXStaticText")) return Role.static_text;
    if (eq(u8, role, "AXCheckBox")) return Role.checkbox;
    if (eq(u8, role, "AXRadioButton")) return Role.radio;
    if (eq(u8, role, "AXPopUpButton")) return Role.popup;
    if (eq(u8, role, "AXMenuItem") or eq(u8, role, "AXMenuBarItem")) return Role.menu_item;
    if (eq(u8, role, "AXMenu") or eq(u8, role, "AXMenuBar")) return Role.menu;
    if (eq(u8, role, "AXLink")) return Role.link;
    if (eq(u8, role, "AXScrollArea")) return Role.scroll_area;
    if (eq(u8, role, "AXToolbar")) return Role.toolbar;
    if (eq(u8, role, "AXGroup") or eq(u8, role, "AXSplitGroup") or eq(u8, role, "AXTabGroup") or eq(u8, role, "AXRadioGroup")) return Role.group;
    if (eq(u8, role, "AXRow")) return if (eq(u8, subrole, "AXOutlineRow")) Role.tree_item else Role.list_item;
    if (eq(u8, role, "AXCell")) return Role.cell;
    if (eq(u8, role, "AXSlider")) return Role.slider;
    if (eq(u8, role, "AXIncrementor") or eq(u8, role, "AXStepper")) return Role.spin_button;
    if (eq(u8, role, "AXImage")) return Role.image;
    if (eq(u8, role, "AXTab")) return Role.tab;
    return Role.other;
}

pub fn frameOf(e: cf.AXUIElementRef) struct { p: cf.CGPoint, s: cf.CGSize } {
    var p: cf.CGPoint = .{ .x = 0, .y = 0 };
    var s: cf.CGSize = .{ .width = 0, .height = 0 };
    if (copyAttr(e, "AXPosition")) |v| {
        defer cf.CFRelease(v);
        p = pointOf(v) orelse p;
    }
    if (copyAttr(e, "AXSize")) |v| {
        defer cf.CFRelease(v);
        s = sizeOf(v) orelse s;
    }
    return .{ .p = p, .s = s };
}

/// Showing: a non-empty frame that intersects its window (elements scrolled out of view are not showing).
pub fn visible(x: f64, y: f64, w: f64, h: f64, wp: cf.CGPoint, ws: cf.CGSize) bool {
    if (w <= 0 or h <= 0) return false;
    if (ws.width <= 0 or ws.height <= 0) return true; // window frame unknown: do not hide everything
    return x < wp.x + ws.width and x + w > wp.x and y < wp.y + ws.height and y + h > wp.y;
}

pub fn clampI32(v: f64) i32 {
    if (!std.math.isFinite(v)) return 0;
    return @intFromFloat(std.math.clamp(@round(v), -1e9, 1e9));
}

test "macOS role mapping covers the shared role vocabulary" {
    const r = roleCode;
    try std.testing.expectEqual(Role.secure_field, r("AXTextField", "AXSecureTextField"));
    try std.testing.expectEqual(Role.tab, r("AXRadioButton", "AXTabButton"));
    try std.testing.expectEqual(Role.radio, r("AXRadioButton", ""));
    try std.testing.expectEqual(Role.dialog, r("AXWindow", "AXDialog"));
    try std.testing.expectEqual(Role.window, r("AXWindow", "AXStandardWindow"));
    try std.testing.expectEqual(Role.dialog, r("AXSheet", ""));
    try std.testing.expectEqual(Role.tree_item, r("AXRow", "AXOutlineRow"));
    try std.testing.expectEqual(Role.list_item, r("AXRow", "AXTableRow"));
    try std.testing.expectEqual(Role.cell, r("AXCell", ""));
    try std.testing.expectEqual(Role.slider, r("AXSlider", ""));
    try std.testing.expectEqual(Role.spin_button, r("AXIncrementor", ""));
    try std.testing.expectEqual(Role.menu, r("AXMenu", ""));
    try std.testing.expectEqual(Role.toolbar, r("AXToolbar", ""));
    try std.testing.expectEqual(Role.image, r("AXImage", ""));
    try std.testing.expectEqual(Role.other, r("AXUnknown", ""));
    // Every role code the adapter emits has a name in the core's vocabulary.
    var code: u32 = 1;
    while (code <= Role.dialog) : (code += 1) try std.testing.expect(moonwake.elements.Store.roleName(code).len > 0);
}

test "showing requires a non-empty frame inside the window" {
    const wp: cf.CGPoint = .{ .x = 100, .y = 100 };
    const ws: cf.CGSize = .{ .width = 400, .height = 300 };
    try std.testing.expect(visible(150, 150, 20, 20, wp, ws));
    try std.testing.expect(visible(90, 90, 20, 20, wp, ws)); // partly inside
    try std.testing.expect(!visible(150, 450, 20, 20, wp, ws)); // scrolled below the window
    try std.testing.expect(!visible(150, 150, 0, 20, wp, ws));
    try std.testing.expect(visible(150, 150, 20, 20, wp, .{ .width = 0, .height = 0 }));
}

test "toUtf8Checked and valueTextChecked track CFString conversion completeness" {
    if (@import("builtin").os.tag != .macos) return;
    var buf: [96]u8 = undefined;
    const a94: [94]u8 = @splat('a');
    const a95: [95]u8 = @splat('a');
    const a96: [96]u8 = @splat('a');
    const a97: [97]u8 = @splat('a');
    const a94_emoji = a94 ++ "\u{1f600}".*;
    const a94_e_acute = a94 ++ "\u{00e9}".*;
    const cases = [_]struct { text: []const u8, truncated: bool, out_len: usize }{
        .{ .text = &a95, .truncated = false, .out_len = 95 },
        .{ .text = &a96, .truncated = false, .out_len = 96 },
        .{ .text = &a97, .truncated = true, .out_len = 96 },
        .{ .text = &a94_emoji, .truncated = true, .out_len = 94 },
        .{ .text = &a94_e_acute, .truncated = false, .out_len = 96 },
    };
    for (cases) |c| {
        const s = cf.str(c.text) orelse return error.OutOfMemory;
        defer cf.CFRelease(s);
        const r1 = cf.toUtf8Checked(s, &buf);
        try std.testing.expectEqual(c.truncated, r1.truncated);
        try std.testing.expectEqual(c.out_len, r1.bytes.len);
        const r2 = valueTextChecked(s, &buf);
        try std.testing.expectEqual(c.truncated, r2.truncated);
        try std.testing.expectEqual(c.out_len, r2.bytes.len);
    }
}
