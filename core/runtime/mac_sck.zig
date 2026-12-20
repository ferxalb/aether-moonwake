//! macOS display capture over ScreenCaptureKit (SCStream), scaled to model space by the system.
//!
//! All Objective-C messaging, `<SCStreamOutput>` protocol conformance, compiler-generated blocks and
//! CoreMedia/CoreVideo pixel-buffer locking live in the thin ARC adapter (`mac_pal_sck.m` / `mac_pal_sck.h`).
//! This module keeps all policy, locking, bounded wait-slot bookkeeping, frame buffering and tests in Zig.
//!
//! Contract (AGENTS.md): the sample callback returns fast and holds no surface after it returns: it copies the
//! frame's rows into one process-lifetime back buffer under a mutex. The output size is fixed when the stream
//! starts and never changes live. Every wait has a timeout.
const std = @import("std");
const sync = @import("sync.zig");
const wait_pool = @import("mac_sck_wait.zig");

const Handle = ?*anyopaque;

/// Mirrors `mw_sck_frame_t` in `mac_pal_sck.h` (verified by `_Static_assert` in C and unit test below).
pub const Frame = extern struct {
    base: ?[*]const u8,
    width: usize,
    height: usize,
    bytes_per_row: usize,
    pixel_format: u32,
    _pad0: i32 = 0,
    status: i64,
};

const SampleCb = *const fn (ctx: ?*anyopaque, stream_id: ?*const anyopaque, frame: *const Frame) callconv(.c) void;
const DisplayCb = *const fn (ctx: ?*anyopaque, display: Handle, failed: c_int) callconv(.c) void;
const ErrorCb = *const fn (ctx: ?*anyopaque, failed: c_int) callconv(.c) void;

extern "c" fn mw_sck_queue_create(label: [*:0]const u8) Handle;
extern "c" fn mw_sck_output_create(cb: SampleCb, ctx: ?*anyopaque) Handle;
extern "c" fn mw_sck_release(obj: Handle) void;
extern "c" fn mw_sck_find_display(display_id: u32, cb: DisplayCb, ctx: ?*anyopaque) void;
extern "c" fn mw_sck_stream_create(display: Handle, output: Handle, dispatch_queue: Handle, width: u32, height: u32, queue_depth: u32, min_fps: i32) Handle;
extern "c" fn mw_sck_stream_start(stream: Handle, cb: ErrorCb, ctx: ?*anyopaque) void;
extern "c" fn mw_sck_stream_stop_and_release(stream: Handle) void;
extern "c" fn mw_sck_stream_matches(a: Handle, b: ?*const anyopaque) c_int;

const kCVPixelFormatType_32BGRA: u32 = 0x42475241;

/// SCFrameStatus values (cross-checked against SDK headers in `tests/macos_abi_test.m`).
pub const Status = enum(i64) { complete = 0, idle = 1, blank = 2, suspended = 3, started = 4, stopped = 5, _ };

pub const Take = enum { new, unchanged, failed };

const WaitResult = wait_pool.Result;
const WaitSlot = wait_pool.Slot;
const WaitPool = wait_pool.Pool;

const State = struct {
    mu: sync.Mutex = .{},
    cond: sync.Cond = .{},
    wait_cond: sync.Cond = .{},
    waits: WaitPool = .{},
    back: []align(64) u8 = &.{},
    w: u32 = 0,
    h: u32 = 0,
    /// frames copied into `back` (callback) and frames handed to the capture worker
    seq: u64 = 0,
    taken: u64 = 0,
    idle_frames: u64 = 0,
    running: bool = false,
    /// sticky: ScreenCaptureKit is unusable in this process (no permission, no display, API failure)
    disabled: bool = false,
    stream: Handle = null,
    queue: Handle = null,
    handler: Handle = null,
};

var state: State = .{};

// ------------------------------------------------------------------------------------------------ pure helpers

/// Copies `rows` rows of `row_bytes` bytes between buffers with different strides.
pub fn copyRows(dst: []u8, dst_stride: usize, src: [*]const u8, src_stride: usize, row_bytes: usize, rows: usize) void {
    std.debug.assert(row_bytes <= dst_stride and row_bytes <= src_stride);
    std.debug.assert(dst.len >= dst_stride * rows);
    for (0..rows) |y| @memcpy(dst[y * dst_stride ..][0..row_bytes], src[y * src_stride ..][0..row_bytes]);
}

pub fn statusOf(raw: i64) Status {
    return @fromBackingInt(@intCast(raw));
}

// ------------------------------------------------------------------------------------------------ callbacks

fn slotIndex(slot: *WaitSlot) usize {
    const base = @intFromPtr(&state.waits.slots[0]);
    const ptr = @intFromPtr(slot);
    return (ptr - base) / @sizeOf(WaitSlot);
}

fn onDisplay(ctx: ?*anyopaque, display: Handle, failed: c_int) callconv(.c) void {
    const slot: *WaitSlot = @ptrCast(@alignCast(ctx orelse return));
    const s = &state;
    const is_failed = failed != 0 or display == null;
    s.mu.lock();
    const kept = s.waits.complete(slotIndex(slot), is_failed, if (is_failed) null else display);
    if (kept) s.wait_cond.broadcast();
    s.mu.unlock();
    if (!kept and display != null) mw_sck_release(display);
}

fn onStarted(ctx: ?*anyopaque, failed: c_int) callconv(.c) void {
    const slot: *WaitSlot = @ptrCast(@alignCast(ctx orelse return));
    const s = &state;
    s.mu.lock();
    if (s.waits.complete(slotIndex(slot), failed != 0, null)) s.wait_cond.broadcast();
    s.mu.unlock();
}

fn onSample(_: ?*anyopaque, stream_id: ?*const anyopaque, frame: *const Frame) callconv(.c) void {
    const s = &state;
    switch (statusOf(frame.status)) {
        .complete => {},
        .idle => {
            s.mu.lock();
            if (mw_sck_stream_matches(s.stream, stream_id) != 0 and s.running) s.idle_frames += 1;
            s.mu.unlock();
            return;
        },
        else => return,
    }
    if (frame.pixel_format != kCVPixelFormatType_32BGRA) return;
    const base = frame.base orelse return;
    s.mu.lock();
    defer s.mu.unlock();
    if (mw_sck_stream_matches(s.stream, stream_id) == 0 or !s.running) return;
    if (s.back.len == 0 or s.w == 0 or s.h == 0) return;
    const w = @min(frame.width, s.w);
    const h = @min(frame.height, s.h);
    if (w == 0 or h == 0 or frame.bytes_per_row < w * 4) return;
    copyRows(s.back, @as(usize, s.w) * 4, base, frame.bytes_per_row, w * 4, h);
    s.seq += 1;
    s.cond.broadcast();
}

// ------------------------------------------------------------------------------------------------ helpers

fn handlerObject() Handle {
    const s = &state;
    s.mu.lock();
    const existing = s.handler;
    s.mu.unlock();
    if (existing != null) return existing;
    const obj = mw_sck_output_create(&onSample, null) orelse return null;
    s.mu.lock();
    if (s.handler == null) {
        s.handler = obj;
        s.mu.unlock();
        return obj;
    }
    const kept = s.handler;
    s.mu.unlock();
    mw_sck_release(obj);
    return kept;
}

fn acquireWaitSlot() ?usize {
    const s = &state;
    s.mu.lock();
    defer s.mu.unlock();
    return s.waits.acquire();
}

fn waitForSlot(idx: usize, timeout_ns: u64) struct { status: WaitResult, content: Handle } {
    const s = &state;
    const deadline = sync.now() +| timeout_ns;
    s.mu.lock();
    defer s.mu.unlock();
    const slot = &s.waits.slots[idx];
    while (!slot.done) {
        if (sync.now() >= deadline) {
            _ = s.waits.finish(idx);
            return .{ .status = .timeout, .content = null };
        }
        s.wait_cond.waitUntil(&s.mu, deadline);
    }
    const res = s.waits.finish(idx);
    return .{ .status = if (res.failed) .failed else .ok, .content = res.content };
}

fn findDisplay(display_id: u32) struct { status: WaitResult, display: Handle } {
    const idx = acquireWaitSlot() orelse return .{ .status = .exhausted, .display = null };
    mw_sck_find_display(display_id, &onDisplay, &state.waits.slots[idx]);
    const waited = waitForSlot(idx, 2 * std.time.ns_per_s);
    if (waited.status != .ok) return .{ .status = waited.status, .display = null };
    if (waited.content == null) return .{ .status = .failed, .display = null };
    return .{ .status = .ok, .display = waited.content };
}

// ------------------------------------------------------------------------------------------------ lifecycle

/// Starts the stream for `display_id` at `w` x `h` output pixels. Returns false (and disables ScreenCaptureKit for
/// the process when the failure is permanent) if it cannot.
pub fn start(display_id: u32, w: u32, h: u32) bool {
    const s = &state;
    if (w == 0 or h == 0) return false;
    s.mu.lock();
    if (s.disabled) {
        s.mu.unlock();
        return false;
    }
    if (s.running) {
        const same = s.w == w and s.h == h;
        s.mu.unlock();
        return same;
    }
    if (s.back.len == 0) {
        const bytes = std.math.mul(usize, std.math.mul(usize, w, h) catch {
            s.mu.unlock();
            return disable();
        }, 4) catch {
            s.mu.unlock();
            return disable();
        };
        s.back = std.heap.page_allocator.alignedAlloc(u8, .@"64", bytes) catch {
            s.mu.unlock();
            return disable();
        };
        s.w = w;
        s.h = h;
    } else if (s.w != w or s.h != h) {
        s.mu.unlock();
        return false; // never change the output size live
    }
    if (s.queue == null) s.queue = mw_sck_queue_create("moonwake.sck") orelse {
        s.mu.unlock();
        return disable();
    };
    const queue = s.queue;
    s.mu.unlock();

    const handler = handlerObject() orelse return disable();
    const disp_res = findDisplay(display_id);
    if (disp_res.status == .timeout or disp_res.status == .exhausted) return false;
    const display = disp_res.display orelse return disable();
    defer mw_sck_release(display);

    const stream = mw_sck_stream_create(display, handler, queue, w, h, 3, 30) orelse return disable();
    const idx = acquireWaitSlot() orelse {
        mw_sck_release(stream);
        return false;
    };
    mw_sck_stream_start(stream, &onStarted, &s.waits.slots[idx]);
    const started = waitForSlot(idx, 2 * std.time.ns_per_s);
    if (started.status != .ok) {
        mw_sck_stream_stop_and_release(stream);
        if (started.status == .timeout or started.status == .exhausted) return false;
        return disable();
    }
    s.mu.lock();
    s.stream = stream;
    s.running = true;
    s.taken = s.seq; // frames from an earlier session are stale
    s.mu.unlock();
    return true;
}

fn disable() bool {
    state.mu.lock();
    state.disabled = true;
    state.mu.unlock();
    return false;
}

/// Stops the stream (no completion wait: the next start re-creates it). Safe to call when not running.
pub fn stop() void {
    const s = &state;
    s.mu.lock();
    const stream = s.stream;
    s.stream = null;
    s.running = false;
    s.cond.broadcast();
    s.mu.unlock();
    if (stream == null) return;
    mw_sck_stream_stop_and_release(stream);
}

pub fn usable() bool {
    state.mu.lock();
    defer state.mu.unlock();
    return !state.disabled;
}

pub fn running() bool {
    state.mu.lock();
    defer state.mu.unlock();
    return state.running;
}

/// Copies the newest frame into `dst` (`w`*4 bytes per row) if one arrived since the last take. Waits at most
/// `wait_ns` for a first frame after a start.
pub fn take(dst: []u8, wait_ns: u64) Take {
    const s = &state;
    const deadline = sync.now() +| wait_ns;
    s.mu.lock();
    defer s.mu.unlock();
    if (!s.running) return .failed;
    while (s.running and s.seq == s.taken and wait_ns > 0) {
        if (sync.now() >= deadline) break;
        s.cond.waitUntil(&s.mu, deadline);
    }
    if (!s.running) return .failed;
    if (s.seq == s.taken) return .unchanged;
    if (dst.len < s.back.len) return .failed;
    @memcpy(dst[0..s.back.len], s.back);
    s.taken = s.seq;
    return .new;
}

pub fn idleFrames() u64 {
    state.mu.lock();
    defer state.mu.unlock();
    return state.idle_frames;
}

// ------------------------------------------------------------------------------------------------ tests

test "Frame matches mw_sck_frame_t ABI layout" {
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(Frame));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(Frame));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(Frame, "base"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(Frame, "width"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(Frame, "height"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(Frame, "bytes_per_row"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(Frame, "pixel_format"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(Frame, "status"));
}

test "copyRows packs a padded source stride into a tight destination" {
    var src: [3 * 12]u8 = undefined;
    for (&src, 0..) |*b, i| b.* = @intCast(i);
    var dst: [3 * 8]u8 = @splat(0xEE);
    copyRows(&dst, 8, &src, 12, 8, 3);
    try std.testing.expectEqualSlices(u8, src[0..8], dst[0..8]);
    try std.testing.expectEqualSlices(u8, src[12..20], dst[8..16]);
    try std.testing.expectEqualSlices(u8, src[24..32], dst[16..24]);
}

test "frame status values map to SCFrameStatus and unknown values stay representable" {
    try std.testing.expectEqual(Status.complete, statusOf(0));
    try std.testing.expectEqual(Status.idle, statusOf(1));
    try std.testing.expectEqual(Status.stopped, statusOf(5));
    try std.testing.expectEqual(@as(i64, 42), @backingInt(statusOf(42)));
}

test {
    _ = wait_pool;
}
