//! Linux AT-SPI 2 accessibility records, snapshots and the takeover tap.
const std = @import("std");
const moonwake = @import("moonwake");
const sync = @import("sync.zig");
const overlay_x11 = @import("linux_overlay.zig");
const pal_abi = @import("pal_abi.zig");
const OdlRect = pal_abi.OdlRect;
const OdlWinInfo = pal_abi.OdlWinInfo;
const OdlAxNode = pal_abi.OdlAxNode;
const OdlAxWin = pal_abi.OdlAxWin;
const hub_linux = @import("linux.zig");

const echo = hub_linux.echo;
const OdlAx = hub_linux.OdlAx;
const odl_x11_open = hub_linux.odl_x11_open;
const odl_x11_close = hub_linux.odl_x11_close;
const odl_active_window = hub_linux.odl_active_window;
const odl_query_pointer = hub_linux.odl_query_pointer;
const odl_query_keymap = hub_linux.odl_query_keymap;
const odl_escape_pressed = hub_linux.odl_escape_pressed;
const odl_ax_create = hub_linux.odl_ax_create;
const odl_ax_destroy = hub_linux.odl_ax_destroy;
const odl_ax_pump_events = hub_linux.odl_ax_pump_events;
const odl_ax_snapshot_multi = hub_linux.odl_ax_snapshot_multi;
const odl_ax_press = hub_linux.odl_ax_press;
const odl_ax_set_value = hub_linux.odl_ax_set_value;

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

pub const AxFlag = struct {
    pub const authoritative: u32 = 1 << 0;
    pub const secure: u32 = 1 << 1;
    pub const focused: u32 = 1 << 2;
    pub const enabled: u32 = 1 << 3;
};

pub const Node = struct {
    id: u64,
    parent: u64,
    role: u32,
    flags: u32,
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    label: [64]u8,
    label_len: u8,
    value: [96]u8,
    value_len: u8,
    actionable: bool,
    win_idx: u8 = 0,
};

pub const max_ax_wins = 8;

pub const Ax = struct {
    raw: ?*OdlAx = null,
    tmp: []OdlAxNode,
    nodes: []Node,
    wins: [max_ax_wins]OdlAxWin = @splat(.{}),
    n_wins: usize = 0,
    n: usize = 0,
    pid: i32 = 0,
    window_id: u64 = 0,
    app_name: [64]u8 = undefined,
    app_name_len: u8 = 0,
    window_title: [128]u8 = undefined,
    window_title_len: u8 = 0,
    timed_out: bool = false,
    target_pid: i32 = 0,
    target_title: [128]u8 = @splat(0),

    pub fn init(gpa: std.mem.Allocator, cap: usize) !Ax {
        const raw = odl_ax_create();
        errdefer odl_ax_destroy(raw);
        const tmp = try gpa.alloc(OdlAxNode, cap);
        errdefer gpa.free(tmp);
        const nodes = try gpa.alloc(Node, cap);
        return .{ .raw = raw, .tmp = tmp, .nodes = nodes };
    }

    pub fn trusted() bool {
        return true;
    }
    pub fn requestTrust() bool {
        return true;
    }

    /// Release the AT-SPI 2 listener, display connection and cached references. Call after the AX worker stopped.
    pub fn deinit(a: *Ax) void {
        odl_ax_destroy(a.raw);
        a.raw = null;
    }

    pub fn setTarget(a: *Ax, pid: i32, title: []const u8) void {
        a.target_pid = pid;
        @memset(&a.target_title, 0);
        const n = @min(title.len, a.target_title.len - 1);
        @memcpy(a.target_title[0..n], title[0..n]);
    }

    /// Non-blocking drain of subscribed AT-SPI 2 events on the AX thread.
    pub fn pumpEvents(a: *Ax) struct { count: u32, flags: u32, pid: i32 } {
        var flags: u32 = 0;
        var pid: i32 = 0;
        const cnt = odl_ax_pump_events(a.raw, &flags, &pid);
        return .{ .count = cnt, .flags = flags, .pid = pid };
    }

    pub fn snapshot(a: *Ax, _: u64) !void {
        a.n = 0;
        a.n_wins = 0;
        a.timed_out = false;
        const tptr: ?[*:0]const u8 = if (a.target_title[0] != 0) @ptrCast(&a.target_title) else null;
        var nw: usize = 0;
        const cnt = odl_ax_snapshot_multi(
            a.raw,
            a.target_pid,
            tptr,
            a.tmp.ptr,
            a.tmp.len,
            &a.wins,
            max_ax_wins,
            &nw,
        );
        a.n_wins = nw;
        if (nw > 0) {
            a.pid = a.wins[0].pid;
            a.window_id = a.wins[0].window_id;
            a.app_name_len = a.wins[0].app_len;
            @memcpy(a.app_name[0..a.app_name_len], a.wins[0].app[0..a.app_name_len]);
            a.window_title_len = a.wins[0].title_len;
            @memcpy(a.window_title[0..a.window_title_len], a.wins[0].title[0..a.window_title_len]);
        } else {
            a.pid = 0;
            a.window_id = 0;
            a.app_name_len = 0;
            a.window_title_len = 0;
        }
        for (a.tmp[0..cnt], 0..) |nd, i| {
            a.nodes[i] = .{
                .id = nd.id,
                .parent = nd.parent,
                .role = nd.role,
                .flags = nd.flags,
                .x = @floatFromInt(nd.x),
                .y = @floatFromInt(nd.y),
                .w = @floatFromInt(nd.w),
                .h = @floatFromInt(nd.h),
                .label = nd.label,
                .label_len = nd.label_len,
                .value = nd.value,
                .value_len = nd.value_len,
                .actionable = nd.actionable != 0,
                .win_idx = nd.win_idx,
            };
        }
        a.n = cnt;
    }

    pub fn press(a: *const Ax, id: u64) bool {
        return odl_ax_press(a.raw, id) != 0;
    }

    pub fn setValue(a: *const Ax, id: u64, text: []const u8) bool {
        return odl_ax_set_value(a.raw, id, text.ptr, text.len) != 0;
    }

    pub fn appName(a: *const Ax) []const u8 {
        return a.app_name[0..a.app_name_len];
    }
    pub fn windowTitle(a: *const Ax) []const u8 {
        return a.window_title[0..a.window_title_len];
    }
};

// ------------------------------------------------------------------------------------------------ conflict-aware X11 input monitor

pub const TapEvent = struct {
    x: i32 = 0,
    y: i32 = 0,
    pid: i32 = 0,
    window_id: u64 = 0,
    flags: u32 = 0,
};

/// Pointer takeover flags for one sample against the previous one.
/// `pos_init == false` skips movement comparison (first sample after arming or Escape-only pause).
/// `mask_init == true` enables click edge detection even when `pos_init == false` (first armed sample after Pause).
pub fn pointerFlags(pos_init: bool, mask_init: bool, prev_x: i32, prev_y: i32, prev_mask: u32, rx: i32, ry: i32, mask: u32) u32 {
    var flags: u32 = 0;
    const moved = pos_init and (@abs(@as(i64, rx) - prev_x) + @abs(@as(i64, ry) - prev_y) >= 6);
    const clicked = mask_init and ((mask & ~prev_mask & 0x700) != 0);
    if (moved) flags |= moonwake.abi.UserInputFlag.pointer;
    if (clicked) flags |= moonwake.abi.UserInputFlag.click | moonwake.abi.UserInputFlag.pointer;
    return flags;
}

pub const Mode = enum(u8) { off, running, escape_only };

pub const Tap = struct {
    on_input: *const fn (ctx: ?*anyopaque, ev: TapEvent) void,
    ctx: ?*anyopaque,
    /// Single atomic mode word so delayed callbacks never race across split armed/escape_only flags.
    mode: std.atomic.Value(u8) = .init(@backingInt(Mode.off)),
    running: std.atomic.Value(bool) = .init(true),
    thread: ?std.Thread = null,
    ok: std.atomic.Value(u8) = .init(0),
    last_type: std.atomic.Value(u32) = .init(0),
    last_pid: std.atomic.Value(i64) = .init(0),
    last_keycode: std.atomic.Value(i64) = .init(0),
    last_dist: std.atomic.Value(u32) = .init(0),

    pub fn start(t: *Tap) void {
        t.running.store(true, .release);
        t.thread = sync.spawn(run, .{t}) catch {
            t.ok.store(2, .release);
            return;
        };
        var waited: u32 = 0;
        while (t.ok.load(.acquire) == 0 and waited < 200) : (waited += 1) sync.sleepNs(std.time.ns_per_ms);
    }

    pub fn usingTap(t: *const Tap) bool {
        return t.ok.load(.acquire) == 1;
    }

    pub fn arm(t: *Tap, on: bool) void {
        t.mode.store(@backingInt(if (on) Mode.running else Mode.off), .release);
    }

    /// Disarms only the running mode a delayed input callback observed; an Escape-only mode set by a Pause that
    /// already happened is left intact. Stop uses `arm(false)`, which clears every mode.
    pub fn disarmRunning(t: *Tap) void {
        _ = t.mode.cmpxchgStrong(@backingInt(Mode.running), @backingInt(Mode.off), .acq_rel, .acquire);
    }

    pub fn isRunning(t: *const Tap) bool {
        return t.mode.load(.acquire) == @backingInt(Mode.running);
    }

    pub fn isEscapeOnly(t: *const Tap) bool {
        return t.mode.load(.acquire) == @backingInt(Mode.escape_only);
    }

    /// Disarmed except for Escape (a paused task stays stoppable while the bar is hidden).
    pub fn armEscapeOnly(t: *Tap) void {
        t.mode.store(@backingInt(Mode.escape_only), .release);
    }

    pub fn stop(t: *Tap) void {
        t.mode.store(@backingInt(Mode.off), .release);
        t.running.store(false, .release);
        if (t.thread) |th| {
            th.join();
            t.thread = null;
        }
    }

    fn run(t: *Tap) void {
        const x11 = odl_x11_open(0) orelse {
            t.ok.store(2, .release);
            return;
        };
        defer odl_x11_close(x11);
        t.ok.store(1, .release);

        var prev_x: i32 = 0;
        var prev_y: i32 = 0;
        var prev_mask: u32 = 0;
        var pos_init = false;
        var mask_init = false;
        var prev_keys: [32]u8 = @splat(0);
        var keys_init = false;

        while (t.running.load(.acquire)) {
            sync.sleepNs(15 * std.time.ns_per_ms);
            const mode: Mode = @fromBackingInt(@intCast(t.mode.load(.acquire)));
            if (mode == .off) {
                pos_init = false;
                mask_init = false;
                keys_init = false;
                continue;
            }
            const escape_only = mode == .escape_only;
            var rx: i32 = 0;
            var ry: i32 = 0;
            var mask: u32 = 0;
            if (escape_only) {
                // Keep button mask fresh without window-tree walks, and drop position baseline so travel during Pause never fires on Resume.
                pos_init = false;
                if (odl_query_pointer(x11, &rx, &ry, &mask, null, null) != 0) {
                    prev_mask = mask;
                    mask_init = true;
                } else {
                    mask_init = false;
                }
            } else {
                var win_id: u64 = 0;
                var pid: i32 = 0;
                if (odl_query_pointer(x11, &rx, &ry, &mask, &win_id, &pid) != 0) {
                    var flags = pointerFlags(pos_init, mask_init, prev_x, prev_y, prev_mask, rx, ry, mask);
                    const clicked = (flags & moonwake.abi.UserInputFlag.click) != 0;
                    prev_x = rx;
                    prev_y = ry;
                    prev_mask = mask;
                    pos_init = true;
                    mask_init = true;
                    // The agent's own XTest post landing where it put the pointer is not the user.
                    if (flags != 0 and echo.global.isPointerEcho(rx, ry, clicked, sync.now())) flags = 0;
                    if (flags != 0) {
                        t.last_pid.store(pid, .release);
                        t.last_type.store(if (clicked) 1 else 5, .release);
                        t.on_input(t.ctx, .{ .x = rx, .y = ry, .pid = pid, .window_id = win_id, .flags = flags });
                    }
                } else {
                    pos_init = false;
                    mask_init = false;
                }
            }
            var keys: [32]u8 = @splat(0);
            if (odl_query_keymap(x11, &keys) != 0) {
                if (keys_init) {
                    var new_press = false;
                    for (0..32) |i| {
                        if ((keys[i] & ~prev_keys[i]) != 0) new_press = true;
                    }
                    // Escape always reaches the engine; other keys inside the agent's own typing window are its echo.
                    const escape = new_press and odl_escape_pressed(x11, &keys) != 0;
                    if (new_press and (escape or (!escape_only and !echo.global.isKeyEcho(sync.now())))) {
                        var awin: u64 = 0;
                        var apid: i32 = 0;
                        _ = odl_active_window(x11, &awin, &apid);
                        var kflags: u32 = moonwake.abi.UserInputFlag.keyboard;
                        if (escape) kflags |= moonwake.abi.UserInputFlag.emergency;
                        t.last_pid.store(apid, .release);
                        t.last_type.store(10, .release);
                        t.on_input(t.ctx, .{ .x = rx, .y = ry, .pid = apid, .window_id = awin, .flags = kflags });
                    }
                }
                prev_keys = keys;
                keys_init = true;
            }
        }
    }
};

// ------------------------------------------------------------------------------------------------ capabilities & helpers

test "pointer sample baselines handle first-sample clicks, negative coords, and multi-button presses" {
    const ui = moonwake.abi.UserInputFlag;
    // Cold start (no position or mask baseline): establish both without reporting.
    try std.testing.expectEqual(@as(u32, 0), pointerFlags(false, false, 0, 0, 0, 900, 700, 0));
    try std.testing.expectEqual(@as(u32, 0), pointerFlags(false, false, 0, 0, 0, 900, 700, 0x100));
    // First armed sample after Escape-only pause (mask fresh, position dropped): click fires, travel does not.
    try std.testing.expectEqual(@as(u32, 0), pointerFlags(false, true, 0, 0, 0, 900, 700, 0));
    const click_only = pointerFlags(false, true, 0, 0, 0, 900, 700, 0x100);
    try std.testing.expect(click_only & ui.click != 0);
    try std.testing.expectEqual(@as(u32, 0), pointerFlags(false, true, 0, 0, 0x100, 900, 700, 0x100)); // already held
    // Multi-button press (Button2 while Button1 held) is detected.
    try std.testing.expect(pointerFlags(true, true, 10, 10, 0x100, 10, 10, 0x300) & ui.click != 0);
    // Negative multi-monitor coordinates and extreme delta do not suppress or overflow.
    try std.testing.expect(pointerFlags(true, true, -200, -100, 0, -190, -100, 0) & ui.pointer != 0);
    try std.testing.expect(pointerFlags(true, true, std.math.minInt(i32), 0, 0, std.math.maxInt(i32), 0, 0) & ui.pointer != 0);
    try std.testing.expectEqual(@as(u32, 0), pointerFlags(true, true, 10, 10, 0, 12, 11, 0));
}
