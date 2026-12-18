//! Linux platform adapter in Zig over the runtime/linux_pal_*.c shims (X11/XDamage/XComposite/XTest/XShape + AT-SPI 2 + Portals).
//! Provides the exact same runtime interface as mac.zig so the CLI, MCP, service and tests
//! share one production Zig runtime.
const std = @import("std");
const moonwake = @import("moonwake");
const sync = @import("sync.zig");
const overlay_x11 = @import("linux_overlay.zig");
pub const echo = @import("linux_echo.zig");

pub const OdlX11 = opaque {};
pub const OdlAx = opaque {};
pub const OdlX11Mon = opaque {};

const pal_abi = @import("pal_abi.zig");
pub const OdlRect = pal_abi.OdlRect;
pub const OdlWinInfo = pal_abi.OdlWinInfo;
const OdlAxNode = pal_abi.OdlAxNode;
pub const OdlAxWin = pal_abi.OdlAxWin;
const linux_capture = @import("linux_capture.zig");
const linux_keys = @import("linux_keys.zig");
const linux_ax = @import("linux_ax.zig");
const linux_system = @import("linux_system.zig");
pub const Capturer = linux_capture.Capturer;
pub const Monitor = linux_capture.Monitor;
pub const Input = linux_capture.Input;
pub const noteEcho = linux_keys.noteEcho;
pub const noteClickEcho = linux_keys.noteClickEcho;
pub const safeCoord = linux_keys.safeCoord;
pub const textTypeable = linux_keys.textTypeable;
pub const asciiToKeysym = linux_keys.asciiToKeysym;
pub const macCodeToKeysym = linux_keys.macCodeToKeysym;
pub const Role = linux_ax.Role;
pub const AxFlag = linux_ax.AxFlag;
pub const Node = linux_ax.Node;
pub const max_ax_wins = linux_ax.max_ax_wins;
pub const Ax = linux_ax.Ax;
pub const TapEvent = linux_ax.TapEvent;
pub const Tap = linux_ax.Tap;
pub const probeCapabilities = linux_system.probeCapabilities;
pub const formatCapabilitiesJson = linux_system.formatCapabilitiesJson;
pub const confirmAlert = linux_system.confirmAlert;
pub const keychainLoad = linux_system.keychainLoad;
pub const keychainSave = linux_system.keychainSave;
pub const keychainDelete = linux_system.keychainDelete;
pub const screenRecordingGranted = linux_system.screenRecordingGranted;
pub const requestScreenRecording = linux_system.requestScreenRecording;
const posix_spawnp = linux_system.posix_spawnp;
const DesktopAppEntry = linux_system.DesktopAppEntry;
const allowed_desktop_apps = linux_system.allowed_desktop_apps;
pub const resolveAllowedDesktopApp = linux_system.resolveAllowedDesktopApp;
const max_launched = linux_system.max_launched;
const reapLaunchedLocked = linux_system.reapLaunchedLocked;
pub const reapLaunched = linux_system.reapLaunched;
pub const openApp = linux_system.openApp;
pub const listApps = linux_system.listApps;
pub const Mic = linux_system.Mic;
pub const Capabilities = pal_abi.Capabilities;

pub extern fn odl_x11_open(enable_overlay: c_int) ?*OdlX11;
pub extern fn odl_x11_close(c: ?*OdlX11) void;
extern fn odl_x11_display_size(c: ?*const OdlX11, w: *u32, h: *u32) void;
pub extern fn odl_capture_bgra(c: ?*OdlX11, dst: [*]u8, model_w: u32, model_h: u32) c_int;
pub extern fn odl_capture_region_bgra(c: ?*OdlX11, rx: i32, ry: i32, rw: i32, rh: i32, dst: [*]u8, dst_w: u32, dst_h: u32) c_int;
pub extern fn odl_capture_window_bgra(c: ?*OdlX11, win_id: u64, dst: [*]u8, max_w: u32, max_h: u32, out_w: *u32, out_h: *u32) c_int;
pub extern fn odl_encode_png_bgra(bgra: [*]const u8, stride: u32, rw: u32, rh: u32, scratch: [*]u8, scratch_cap: usize, out: [*]u8, out_cap: usize) usize;
pub extern fn odl_active_window(c: ?*OdlX11, win_id: *u64, pid: *i32) c_int;
pub extern fn odl_list_windows(c: ?*OdlX11, out: [*]OdlWinInfo, cap: usize, out_active_id: *u64, out_complete: *c_int) usize;
pub extern fn odl_query_pointer(c: ?*OdlX11, rx: *i32, ry: *i32, mask: *u32, win_id: ?*u64, pid: ?*i32) c_int;
pub extern fn odl_query_keymap(c: ?*OdlX11, out_keys: *[32]u8) c_int;
pub extern fn odl_escape_pressed(c: ?*OdlX11, keys: *const [32]u8) c_int;
extern fn odl_window_bounds(c: ?*OdlX11, win_id: u64, x: *i32, y: *i32, w: *i32, h: *i32) c_int;
pub extern fn odl_bg_click(c: ?*OdlX11, win_id: u64, rx: i32, ry: i32, button: u32, count: u32) c_int;
pub extern fn odl_bg_scroll(c: ?*OdlX11, win_id: u64, rx: i32, ry: i32, dx: i32, dy: i32) c_int;
pub extern fn odl_bg_key(c: ?*OdlX11, win_id: u64, keysym: u32, mods: u32) c_int;
pub extern fn odl_fg_move(c: ?*OdlX11, x: i32, y: i32) void;
pub extern fn odl_fg_click(c: ?*OdlX11, x: i32, y: i32, button: u32, count: u32) void;
pub extern fn odl_fg_button(c: ?*OdlX11, button: u32, down: c_int) void;
pub extern fn odl_fg_scroll(c: ?*OdlX11, x: i32, y: i32, dx: i32, dy: i32) void;
pub extern fn odl_fg_key(c: ?*OdlX11, keysym: u32, mods: u32) void;

pub extern fn odl_mon_open() ?*OdlX11Mon;
pub extern fn odl_mon_wake(m: ?*OdlX11Mon) void;
pub extern fn odl_mon_close(m: ?*OdlX11Mon) void;
pub extern fn odl_mon_poll(m: ?*OdlX11Mon, timeout_ms: c_int, out_rects: [*]OdlRect, max_rects: usize, out_n_rects: *usize, out_win_changed: *c_int) c_int;

pub extern fn odl_ax_create() ?*OdlAx;
pub extern fn odl_ax_destroy(a: ?*OdlAx) void;
pub extern fn odl_ax_pump_events(a: ?*OdlAx, out_flags: *u32, out_pid: *i32) u32;
pub extern fn odl_ax_snapshot_multi(
    a: ?*OdlAx,
    target_pid: i32,
    target_title: ?[*:0]const u8,
    out_nodes: [*]OdlAxNode,
    node_cap: usize,
    out_wins: [*]OdlAxWin,
    win_cap: usize,
    out_n_wins: *usize,
) usize;
pub extern fn odl_ax_press(a: ?*OdlAx, id: u64) c_int;
pub extern fn odl_ax_set_value(a: ?*OdlAx, id: u64, text: [*]const u8, len: usize) c_int;
pub extern fn odl_probe_capabilities(out: *Capabilities) void;

pub const moonwake_tag: i64 = 0x0D17E_0000_0000;

pub const Point = struct { x: f64, y: f64 };
pub const RectF = struct { origin: Point, size: struct { width: f64, height: f64 } };

pub const Display = struct {
    id: u32 = 0,
    bounds: RectF,
    px_w: u32,
    px_h: u32,
    model_w: u32,
    model_h: u32,

    pub fn main(max_w: u32) Display {
        var pw: u32 = 1280;
        var ph: u32 = 720;
        if (odl_x11_open(0)) |x11| {
            odl_x11_display_size(x11, &pw, &ph);
            odl_x11_close(x11);
        }
        if (pw == 0) pw = 1280;
        if (ph == 0) ph = 720;
        const mw = @max(@as(u32, 2), @min(max_w, pw));
        const mh: u32 = @max(@as(u32, 2), @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(mw)) * @as(f64, @floatFromInt(ph)) / @as(f64, @floatFromInt(pw))))));
        return .{
            .bounds = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = @floatFromInt(pw), .height = @floatFromInt(ph) } },
            .px_w = pw,
            .px_h = ph,
            .model_w = mw & ~@as(u32, 1),
            .model_h = mh & ~@as(u32, 1),
        };
    }

    pub fn toPoint(d: *const Display, x: i32, y: i32) Point {
        const sx = d.bounds.size.width / @as(f64, @floatFromInt(d.model_w));
        const sy = d.bounds.size.height / @as(f64, @floatFromInt(d.model_h));
        return .{ .x = (@as(f64, @floatFromInt(x)) + 0.5) * sx, .y = (@as(f64, @floatFromInt(y)) + 0.5) * sy };
    }

    pub fn toModel(d: *const Display, x: f64, y: f64) [2]i32 {
        const sx = @as(f64, @floatFromInt(d.model_w)) / d.bounds.size.width;
        const sy = @as(f64, @floatFromInt(d.model_h)) / d.bounds.size.height;
        return .{ @intFromFloat(@round(x * sx)), @intFromFloat(@round(y * sy)) };
    }

    pub fn toModelLen(d: *const Display, w: f64, h: f64) [2]i32 {
        const sx = @as(f64, @floatFromInt(d.model_w)) / d.bounds.size.width;
        const sy = @as(f64, @floatFromInt(d.model_h)) / d.bounds.size.height;
        return .{ @intFromFloat(@round(w * sx)), @intFromFloat(@round(h * sy)) };
    }
};

// ------------------------------------------------------------------------------------------------ capture + compressed PNG

/// The agent cursor overlay is on unless MOONWAKE_CURSOR_OVERLAY=0: the person sees where the agent acts.
pub fn overlayEnabled(v: ?[*:0]const u8) bool {
    const s = std.mem.span(v orelse return true);
    return !std.mem.eql(u8, s, "0");
}

test overlayEnabled {
    try std.testing.expect(overlayEnabled(null));
    try std.testing.expect(overlayEnabled("1"));
    try std.testing.expect(!overlayEnabled("0"));
}

test {
    _ = linux_capture;
    _ = linux_keys;
    _ = linux_ax;
    _ = linux_system;
}
