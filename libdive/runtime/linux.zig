//! Linux platform adapter in Zig over runtime/linux_pal.c (X11/XTest/XShape + AT-SPI 2).
//! Provides the exact same runtime interface as mac.zig so the CLI, MCP, service and tests
//! share one production Zig runtime.
const std = @import("std");
const dive = @import("dive");
const sync = @import("sync.zig");

const OdlX11 = opaque {};
const OdlAx = opaque {};

const OdlAxNode = extern struct {
    id: u64,
    parent: u64,
    role: u32,
    flags: u32,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    label: [64]u8,
    label_len: u8,
    value: [96]u8,
    value_len: u8,
    actionable: u8,
};

extern fn odl_x11_open(enable_overlay: c_int) ?*OdlX11;
extern fn odl_x11_close(c: ?*OdlX11) void;
extern fn odl_x11_display_size(c: ?*const OdlX11, w: *u32, h: *u32) void;
extern fn odl_overlay_update(c: ?*OdlX11, visible: c_int, x: c_int, y: c_int, click_pulse: c_int) void;
extern fn odl_capture_bgra(c: ?*OdlX11, dst: [*]u8, model_w: u32, model_h: u32) c_int;
extern fn odl_active_window(c: ?*OdlX11, win_id: *u64, pid: *i32) c_int;
extern fn odl_query_pointer(c: ?*OdlX11, rx: *i32, ry: *i32, mask: *u32, win_id: *u64, pid: *i32) c_int;
extern fn odl_query_keymap(c: ?*OdlX11, out_keys: *[32]u8) c_int;
extern fn odl_escape_pressed(c: ?*OdlX11, keys: *const [32]u8) c_int;
extern fn odl_window_bounds(c: ?*OdlX11, win_id: u64, x: *i32, y: *i32, w: *i32, h: *i32) c_int;
extern fn odl_bg_click(c: ?*OdlX11, win_id: u64, rx: i32, ry: i32, button: u32, count: u32) c_int;
extern fn odl_bg_scroll(c: ?*OdlX11, win_id: u64, rx: i32, ry: i32, dx: i32, dy: i32) c_int;
extern fn odl_bg_key(c: ?*OdlX11, win_id: u64, keysym: u32, mods: u32) c_int;
extern fn odl_fg_move(c: ?*OdlX11, x: i32, y: i32) void;
extern fn odl_fg_click(c: ?*OdlX11, x: i32, y: i32, button: u32, count: u32) void;
extern fn odl_fg_key(c: ?*OdlX11, keysym: u32, mods: u32) void;

extern fn odl_ax_create() ?*OdlAx;
extern fn odl_ax_destroy(a: ?*OdlAx) void;
extern fn odl_ax_snapshot(
    a: ?*OdlAx,
    target_pid: i32,
    target_title: ?[*:0]const u8,
    out: [*]OdlAxNode,
    cap: usize,
    out_pid: *i32,
    out_win_id: *u64,
    app_buf: [*]u8,
    app_len: *u8,
    title_buf: [*]u8,
    title_len: *u8,
) usize;
extern fn odl_ax_press(a: ?*OdlAx, id: u64) c_int;
extern fn odl_ax_set_value(a: ?*OdlAx, id: u64, text: [*]const u8, len: usize) c_int;

pub const opendive_tag: i64 = 0x0D17E_0000_0000;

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
        const mw = @min(max_w, pw);
        const mh: u32 = @intFromFloat(@round(@as(f64, @floatFromInt(mw)) * @as(f64, @floatFromInt(ph)) / @as(f64, @floatFromInt(pw))));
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

// ------------------------------------------------------------------------------------------------ capture + PNG

pub const Capturer = struct {
    display: Display,
    x11: ?*OdlX11 = null,
    bufs: [2][]align(64) u8,
    cur: u1 = 0,
    have_prev: bool = false,
    stride: u32,
    frames: u64 = 0,
    last_capture_ns: u64 = 0,

    pub fn init(gpa: std.mem.Allocator, display: Display) !Capturer {
        const stride = display.model_w * 4;
        const enable_overlay: c_int = if (std.c.getenv("OPENDIVE_CURSOR_OVERLAY") != null) 1 else 0;
        var c: Capturer = .{
            .display = display,
            .x11 = odl_x11_open(enable_overlay),
            .bufs = undefined,
            .stride = stride,
        };
        for (0..2) |i| {
            c.bufs[i] = try gpa.alignedAlloc(u8, .@"64", @as(usize, stride) * display.model_h);
            @memset(c.bufs[i], 0);
        }
        return c;
    }

    pub fn current(c: *const Capturer) []const u8 {
        return c.bufs[c.cur];
    }
    pub fn previous(c: *const Capturer) []const u8 {
        return c.bufs[c.cur ^ 1];
    }

    pub fn capture(c: *Capturer) !void {
        const x11 = c.x11 orelse return error.CaptureFailed;
        const next = c.cur ^ 1;
        if (odl_capture_bgra(x11, c.bufs[next].ptr, c.display.model_w, c.display.model_h) == 0) return error.CaptureFailed;
        c.have_prev = c.frames > 0;
        c.cur = next;
        c.frames += 1;
        c.last_capture_ns = sync.now();
    }

    pub fn synthetic(c: *Capturer, version: u32) void {
        const next = c.cur ^ 1;
        const buf = c.bufs[next];
        const w = c.display.model_w;
        const h = c.display.model_h;
        @memset(buf, 0xE0);
        const bx = (version * 97) % (w - 120);
        const by = (version * 53) % (h - 60);
        var y: u32 = by;
        while (y < by + 60) : (y += 1) {
            const row = buf[y * c.stride ..][0..c.stride];
            @memset(row[bx * 4 .. (bx + 120) * 4], 0x30);
        }
        c.have_prev = c.frames > 0;
        c.cur = next;
        c.frames += 1;
        c.last_capture_ns = sync.now();
    }

    pub fn updateOverlay(c: *Capturer, cs: *const dive.abi.CursorState) void {
        const x11 = c.x11 orelse return;
        const pt = c.display.toPoint(cs.x, cs.y);
        odl_overlay_update(x11, @intCast(cs.visible), @intFromFloat(pt.x), @intFromFloat(pt.y), @intCast(cs.click_pulse));
    }

    pub const Format = enum { jpeg, png };
    pub const default_mime = "image/png";

    /// Pure-Zig uncompressed-zlib PNG encoder (zero external codec dependencies; valid image/png).
    pub fn encode(c: *Capturer, _: Format, _: f32, out: []u8) ?[]u8 {
        return encodePngBgra(c.bufs[c.cur], c.display.model_w, c.display.model_h, out);
    }
};

fn encodePngBgra(bgra: []const u8, w: u32, h: u32, out: []u8) ?[]u8 {
    var pos: usize = 0;
    const sig = "\x89PNG\r\n\x1a\n";
    if (out.len < 128) return null;
    @memcpy(out[0..8], sig);
    pos = 8;

    // IHDR: width, height, bit_depth=8, color_type=2 (RGB), compression=0, filter=0, interlace=0
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], w, .big);
    std.mem.writeInt(u32, ihdr[4..8], h, .big);
    ihdr[8] = 8;
    ihdr[9] = 2;
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    pos = writeChunk(out, pos, "IHDR", &ihdr) orelse return null;

    // IDAT: zlib header (0x78 0x01) + stored deflate blocks + adler32
    const row_bytes: usize = 1 + @as(usize, w) * 3;
    const raw_total: usize = row_bytes * @as(usize, h);
    const max_block: usize = 65535;
    const n_blocks: usize = (raw_total + max_block - 1) / max_block;
    const idat_len: usize = 2 + raw_total + n_blocks * 5 + 4;
    if (pos + 12 + idat_len + 12 > out.len) return null;

    const len_pos = pos;
    std.mem.writeInt(u32, out[pos..][0..4], @intCast(idat_len), .big);
    pos += 4;
    const crc_start = pos;
    @memcpy(out[pos..][0..4], "IDAT");
    pos += 4;
    out[pos] = 0x78;
    out[pos + 1] = 0x01;
    pos += 2;

    var adler_a: u32 = 1;
    var adler_b: u32 = 0;
    var raw_idx: usize = 0;
    var block_rem: usize = 0;

    for (0..h) |y| {
        const src_row = bgra[y * @as(usize, w) * 4 ..];
        var col: usize = 0;
        while (col < row_bytes) {
            if (block_rem == 0) {
                const left = raw_total - raw_idx;
                const bsz: u16 = @intCast(@min(left, max_block));
                const bfinal: u8 = if (left <= max_block) 1 else 0;
                out[pos] = bfinal;
                std.mem.writeInt(u16, out[pos + 1 ..][0..2], bsz, .little);
                std.mem.writeInt(u16, out[pos + 3 ..][0..2], ~bsz, .little);
                pos += 5;
                block_rem = bsz;
            }
            const byte: u8 = if (col == 0) 0 else blk: {
                const px = (col - 1) / 3;
                const ch = (col - 1) % 3;
                // BGRA -> RGB
                break :blk src_row[px * 4 + (2 - ch)];
            };
            out[pos] = byte;
            pos += 1;
            adler_a = (adler_a + byte) % 65521;
            adler_b = (adler_b + adler_a) % 65521;
            col += 1;
            raw_idx += 1;
            block_rem -= 1;
        }
    }
    const adler: u32 = (adler_b << 16) | adler_a;
    std.mem.writeInt(u32, out[pos..][0..4], adler, .big);
    pos += 4;
    _ = len_pos;
    const crc = std.hash.Crc32.hash(out[crc_start..pos]);
    std.mem.writeInt(u32, out[pos..][0..4], crc, .big);
    pos += 4;

    pos = writeChunk(out, pos, "IEND", &.{}) orelse return null;
    return out[0..pos];
}

fn writeChunk(out: []u8, pos_in: usize, tag: *const [4]u8, data: []const u8) ?usize {
    if (pos_in + 12 + data.len > out.len) return null;
    var pos = pos_in;
    std.mem.writeInt(u32, out[pos..][0..4], @intCast(data.len), .big);
    pos += 4;
    const crc_start = pos;
    @memcpy(out[pos..][0..4], tag);
    pos += 4;
    if (data.len > 0) {
        @memcpy(out[pos..][0..data.len], data);
        pos += data.len;
    }
    const crc = std.hash.Crc32.hash(out[crc_start..pos]);
    std.mem.writeInt(u32, out[pos..][0..4], crc, .big);
    pos += 4;
    return pos;
}

// ------------------------------------------------------------------------------------------------ input

pub const Input = struct {
    x11: ?*OdlX11 = null,

    pub fn init() Input {
        return .{ .x11 = odl_x11_open(0) };
    }

    pub fn move(in: *const Input, p: Point, _: i64) void {
        odl_fg_move(in.x11, @intFromFloat(p.x), @intFromFloat(p.y));
    }

    pub fn click(in: *const Input, p: Point, button: u32, count: u32, _: u32, _: i64) void {
        odl_fg_click(in.x11, @intFromFloat(p.x), @intFromFloat(p.y), button, count);
    }

    pub fn bgClick(in: *const Input, window_id: u64, p: Point, button: u32, count: u32) bool {
        return odl_bg_click(in.x11, window_id, @intFromFloat(p.x), @intFromFloat(p.y), button, count) != 0;
    }

    pub fn bgScroll(in: *const Input, window_id: u64, p: Point, dx: i32, dy: i32) bool {
        return odl_bg_scroll(in.x11, window_id, @intFromFloat(p.x), @intFromFloat(p.y), dx, dy) != 0;
    }

    pub fn bgKey(in: *const Input, window_id: u64, code: u16, mods: u32) bool {
        return odl_bg_key(in.x11, window_id, macCodeToKeysym(code), mods) != 0;
    }

    pub fn bgTypeText(in: *const Input, window_id: u64, text: []const u8) bool {
        var ok = true;
        for (text) |ch| {
            const ks: u32 = switch (ch) {
                '\n', '\r' => 0xFF0D,
                '\t' => 0xFF09,
                else => ch,
            };
            const mods: u32 = if (ch >= 'A' and ch <= 'Z') 2 else 0;
            if (odl_bg_key(in.x11, window_id, ks, mods) == 0) ok = false;
        }
        return ok;
    }

    pub fn drag(in: *const Input, from: Point, to: Point, _: i64, alive: anytype) bool {
        odl_fg_move(in.x11, @intFromFloat(from.x), @intFromFloat(from.y));
        if (!alive.ok()) return false;
        odl_fg_move(in.x11, @intFromFloat(to.x), @intFromFloat(to.y));
        return true;
    }

    pub fn scroll(in: *const Input, p: Point, dx: i32, dy: i32, _: i64) void {
        var win_id: u64 = 0;
        var pid: i32 = 0;
        _ = odl_active_window(in.x11, &win_id, &pid);
        _ = odl_bg_scroll(in.x11, win_id, @intFromFloat(p.x), @intFromFloat(p.y), dx, dy);
    }

    pub fn key(in: *const Input, code: u16, mods: u32, _: i64) void {
        odl_fg_key(in.x11, macCodeToKeysym(code), mods);
    }

    pub fn typeText(in: *const Input, text: []const u8, _: i64) void {
        for (text) |ch| {
            const ks: u32 = switch (ch) {
                '\n', '\r' => 0xFF0D,
                '\t' => 0xFF09,
                else => ch,
            };
            const mods: u32 = if (ch >= 'A' and ch <= 'Z') 2 else 0;
            odl_fg_key(in.x11, ks, mods);
        }
    }
};

fn macCodeToKeysym(code: u16) u32 {
    return switch (code) {
        0x24 => 0xFF0D, // Return
        0x30 => 0xFF09, // Tab
        0x31 => 0x0020, // Space
        0x33 => 0xFF08, // BackSpace
        0x35 => 0xFF1B, // Escape
        0x7B => 0xFF51, // Left
        0x7C => 0xFF53, // Right
        0x7D => 0xFF54, // Down
        0x7E => 0xFF52, // Up
        else => code,
    };
}

// ------------------------------------------------------------------------------------------------ accessibility (AT-SPI 2)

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
};

pub const Ax = struct {
    raw: ?*OdlAx = null,
    tmp: []OdlAxNode,
    nodes: []Node,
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
        return .{
            .raw = odl_ax_create(),
            .tmp = try gpa.alloc(OdlAxNode, cap),
            .nodes = try gpa.alloc(Node, cap),
        };
    }

    pub fn trusted() bool {
        return true;
    }
    pub fn requestTrust() bool {
        return true;
    }

    pub fn setTarget(a: *Ax, pid: i32, title: []const u8) void {
        a.target_pid = pid;
        @memset(&a.target_title, 0);
        const n = @min(title.len, a.target_title.len - 1);
        @memcpy(a.target_title[0..n], title[0..n]);
    }

    pub fn snapshot(a: *Ax, _: u64) !void {
        a.n = 0;
        a.timed_out = false;
        const tptr: ?[*:0]const u8 = if (a.target_title[0] != 0) @ptrCast(&a.target_title) else null;
        const cnt = odl_ax_snapshot(
            a.raw,
            a.target_pid,
            tptr,
            a.tmp.ptr,
            a.tmp.len,
            &a.pid,
            &a.window_id,
            &a.app_name,
            &a.app_name_len,
            &a.window_title,
            &a.window_title_len,
        );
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

pub const Tap = struct {
    on_input: *const fn (ctx: ?*anyopaque, ev: TapEvent) void,
    ctx: ?*anyopaque,
    armed: std.atomic.Value(bool) = .init(false),
    running: std.atomic.Value(bool) = .init(true),
    thread: ?std.Thread = null,
    ok: std.atomic.Value(u8) = .init(0),
    last_type: std.atomic.Value(u32) = .init(0),
    last_pid: std.atomic.Value(i64) = .init(0),
    last_keycode: std.atomic.Value(i64) = .init(0),
    last_dist: std.atomic.Value(u32) = .init(0),

    pub fn start(t: *Tap) void {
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
        t.armed.store(on, .release);
    }

    fn run(t: *Tap) void {
        const x11 = odl_x11_open(0) orelse {
            t.ok.store(2, .release);
            return;
        };
        defer odl_x11_close(x11);
        t.ok.store(1, .release);

        var prev_x: i32 = -1;
        var prev_y: i32 = -1;
        var prev_mask: u32 = 0;
        var prev_keys: [32]u8 = @splat(0);
        var keys_init = false;

        while (t.running.load(.acquire)) {
            sync.sleepNs(15 * std.time.ns_per_ms);
            if (!t.armed.load(.acquire)) {
                prev_x = -1;
                keys_init = false;
                continue;
            }
            var rx: i32 = 0;
            var ry: i32 = 0;
            var mask: u32 = 0;
            var win_id: u64 = 0;
            var pid: i32 = 0;
            if (odl_query_pointer(x11, &rx, &ry, &mask, &win_id, &pid) != 0) {
                var flags: u32 = 0;
                const moved = prev_x >= 0 and (@abs(rx - prev_x) + @abs(ry - prev_y) >= 6);
                const clicked = (mask & 0x700) != 0 and (prev_mask & 0x700) == 0;
                if (moved) flags |= dive.abi.UserInputFlag.pointer;
                if (clicked) flags |= dive.abi.UserInputFlag.click | dive.abi.UserInputFlag.pointer;
                prev_x = rx;
                prev_y = ry;
                prev_mask = mask;
                if (flags != 0) {
                    t.last_pid.store(pid, .release);
                    t.last_type.store(if (clicked) 1 else 5, .release);
                    t.on_input(t.ctx, .{ .x = rx, .y = ry, .pid = pid, .window_id = win_id, .flags = flags });
                }
            }
            var keys: [32]u8 = @splat(0);
            if (odl_query_keymap(x11, &keys) != 0) {
                if (keys_init) {
                    var new_press = false;
                    for (0..32) |i| {
                        if ((keys[i] & ~prev_keys[i]) != 0) new_press = true;
                    }
                    if (new_press) {
                        var awin: u64 = 0;
                        var apid: i32 = 0;
                        _ = odl_active_window(x11, &awin, &apid);
                        var kflags: u32 = dive.abi.UserInputFlag.keyboard;
                        if (odl_escape_pressed(x11, &keys) != 0) kflags |= dive.abi.UserInputFlag.emergency;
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

// ------------------------------------------------------------------------------------------------ helpers

pub fn confirmAlert(_: []const u8, _: []const u8, _: f64) bool {
    return false; // headless Linux defaults to deny unless UI/explicit confirmation approves
}

pub fn keychainLoad(_: []const u8, _: []u8) ?[]const u8 {
    return null;
}
pub fn keychainSave(_: []const u8, _: []const u8) bool {
    return false;
}
pub fn keychainDelete(_: []const u8) bool {
    return false;
}
pub fn screenRecordingGranted() bool {
    return true;
}
pub fn requestScreenRecording() bool {
    return true;
}
pub fn openApp(_: []const u8, _: u64) bool {
    return false;
}

pub const Mic = struct {
    level: std.atomic.Value(u32) = .init(0),
    pub fn init(_: std.mem.Allocator, _: u32) !Mic {
        return .{};
    }
    pub fn start(_: *Mic) !void {
        return error.Unsupported;
    }
    pub fn stop(_: *Mic) void {}
    pub fn write(_: *Mic, _: []const u8) void {}
    pub fn read(_: *Mic, _: []u8) usize {
        return 0;
    }
};
