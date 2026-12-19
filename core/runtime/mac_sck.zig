//! macOS display capture over ScreenCaptureKit (SCStream), scaled to model space by the system.
//!
//! Why: the stream delivers a new frame only when the screen changed (status Idle otherwise), at the output size we
//! ask for, so an unchanged screen costs no capture, no CPU scaling and no differencing, and the legacy
//! CGDisplayCreateImage path is left as a fallback only.
//!
//! Contract (AGENTS.md): the sample callback returns fast and holds no surface after it returns: it copies the
//! frame's rows into one process-lifetime back buffer under a mutex and releases nothing it did not retain. The
//! output size is fixed when the stream starts and never changes live. Every wait has a timeout.
//!
//! One stream per process (`state` is process-lifetime, so a completion handler that fires after a timeout never
//! touches freed memory). The stream starts on demand and stops when the capture worker goes idle, so the system's
//! recording indicator is shown only while Moonwake is actually looking.
const std = @import("std");
const cf = @import("cf.zig");
const sync = @import("sync.zig");
const blk = @import("mac_block.zig");
const objc = @import("mac_objc.zig");
const wait_pool = @import("mac_sck_wait.zig");

const Id = blk.Id;

// CoreMedia / CoreVideo / ScreenCaptureKit C symbols.
extern "c" fn CMSampleBufferGetImageBuffer(sbuf: *anyopaque) ?*anyopaque;
extern "c" fn CMSampleBufferGetSampleAttachmentsArray(sbuf: *anyopaque, create: u8) ?cf.CFArrayRef;
extern "c" fn CVPixelBufferLockBaseAddress(pb: *anyopaque, flags: u64) i32;
extern "c" fn CVPixelBufferUnlockBaseAddress(pb: *anyopaque, flags: u64) i32;
extern "c" fn CVPixelBufferGetBaseAddress(pb: *anyopaque) ?[*]const u8;
extern "c" fn CVPixelBufferGetBytesPerRow(pb: *anyopaque) usize;
extern "c" fn CVPixelBufferGetWidth(pb: *anyopaque) usize;
extern "c" fn CVPixelBufferGetHeight(pb: *anyopaque) usize;
extern "c" fn CVPixelBufferGetPixelFormatType(pb: *anyopaque) u32;
extern "c" var SCStreamFrameInfoStatus: ?*const anyopaque;

const kCVPixelBufferLock_ReadOnly: u64 = 1;
const kCVPixelFormatType_32BGRA: u32 = 0x42475241;
const kCFNumberSInt64Type: cf.CFIndex = 4;
const SCStreamOutputTypeScreen: isize = 0;

/// SCFrameStatus values.
pub const Status = enum(i64) { complete = 0, idle = 1, blank = 2, suspended = 3, started = 4, stopped = 5, _ };

const CMTime = extern struct { value: i64, timescale: i32, flags: u32, epoch: i64 };
const kCMTimeFlags_Valid: u32 = 1;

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
    stream: Id = null,
    queue: ?blk.dispatch_queue_t = null,
    handler: Id = null,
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

const ContentBlock = blk.Block(WaitSlot, *const fn (*anyopaque, Id, Id) callconv(.c) void);
const ErrorBlock = blk.Block(WaitSlot, *const fn (*anyopaque, Id) callconv(.c) void);

fn slotIndex(slot: *WaitSlot) usize {
    const base = @intFromPtr(&state.waits.slots[0]);
    const ptr = @intFromPtr(slot);
    return (ptr - base) / @sizeOf(WaitSlot);
}

fn onContent(b: *anyopaque, content: Id, err: Id) callconv(.c) void {
    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);
    const slot: *WaitSlot = @as(*ContentBlock, @ptrCast(@alignCast(b))).ctx;
    const s = &state;
    const retained: Id = if (err == null and content != null) blk.objc_retain(content) else null;
    s.mu.lock();
    const kept = s.waits.complete(slotIndex(slot), err != null or content == null, retained);
    if (kept) s.wait_cond.broadcast();
    s.mu.unlock();
    if (!kept and retained != null) blk.objc_release(retained);
}

fn onStarted(b: *anyopaque, err: Id) callconv(.c) void {
    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);
    const slot: *WaitSlot = @as(*ErrorBlock, @ptrCast(@alignCast(b))).ctx;
    const s = &state;
    s.mu.lock();
    if (s.waits.complete(slotIndex(slot), err != null, null)) s.wait_cond.broadcast();
    s.mu.unlock();
}

fn frameStatus(sbuf: *anyopaque) Status {
    const atts = CMSampleBufferGetSampleAttachmentsArray(sbuf, 0) orelse return .complete;
    if (cf.CFArrayGetCount(atts) < 1) return .complete;
    const d = cf.CFArrayGetValueAtIndex(atts, 0) orelse return .complete;
    const key = SCStreamFrameInfoStatus orelse return .complete;
    const num = cf.CFDictionaryGetValue(d, key) orelse return .complete;
    var v: i64 = 0;
    if (cf.CFNumberGetValue(num, kCFNumberSInt64Type, &v) == 0) return .complete;
    return statusOf(v);
}

/// SCStreamOutput `stream:didOutputSampleBuffer:ofType:` on our serial queue. Copies and returns; retains nothing.
fn onSample(_: Id, _: Id, stream: Id, sbuf: ?*anyopaque, typ: isize) callconv(.c) void {
    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);
    if (typ != SCStreamOutputTypeScreen) return;
    const sb = sbuf orelse return;
    const s = &state;
    switch (frameStatus(sb)) {
        .complete => {},
        .idle => {
            s.mu.lock();
            if (wait_pool.liveSample(s.running, s.stream, stream)) s.idle_frames += 1;
            s.mu.unlock();
            return;
        },
        else => return,
    }
    const pb = CMSampleBufferGetImageBuffer(sb) orelse return;
    if (CVPixelBufferGetPixelFormatType(pb) != kCVPixelFormatType_32BGRA) return;
    if (CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly) != 0) return;
    defer _ = CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    const base = CVPixelBufferGetBaseAddress(pb) orelse return;
    const pb_w = CVPixelBufferGetWidth(pb);
    const pb_h = CVPixelBufferGetHeight(pb);
    const src_stride = CVPixelBufferGetBytesPerRow(pb);
    s.mu.lock();
    defer s.mu.unlock();
    if (!wait_pool.liveSample(s.running, s.stream, stream)) return; // a stopped stream's late frame is stale
    if (s.back.len == 0 or s.w == 0 or s.h == 0) return;
    const w = @min(pb_w, s.w);
    const h = @min(pb_h, s.h);
    if (w == 0 or h == 0 or src_stride < w * 4) return;
    copyRows(s.back, @as(usize, s.w) * 4, base, src_stride, w * 4, h);
    s.seq += 1;
    s.cond.broadcast();
}

// ------------------------------------------------------------------------------------------------ objc helpers

fn send0(obj: Id, selector: [*:0]const u8) Id {
    return objc.get(obj, selector);
}

fn sendU32(obj: Id, selector: [*:0]const u8) u32 {
    const f: *const fn (Id, Id) callconv(.c) u32 = @ptrCast(&objc.objc_msgSend);
    return f(obj, objc.sel(selector));
}

fn arrayCount(a: Id) usize {
    const f: *const fn (Id, Id) callconv(.c) usize = @ptrCast(&objc.objc_msgSend);
    return f(a, objc.sel("count"));
}

fn arrayAt(a: Id, i: usize) Id {
    const f: *const fn (Id, Id, usize) callconv(.c) Id = @ptrCast(&objc.objc_msgSend);
    return f(a, objc.sel("objectAtIndex:"), i);
}

fn handlerObject() Id {
    const s = &state;
    s.mu.lock();
    const existing = s.handler;
    s.mu.unlock();
    if (existing != null) return existing;
    var cls = objc.cls("MoonwakeSCKOutput");
    if (cls == null) {
        cls = objc.objc_allocateClassPair(objc.cls("NSObject"), "MoonwakeSCKOutput", 0);
        if (cls == null) return null;
        _ = blk.class_addProtocol(cls, blk.objc_getProtocol("SCStreamOutput"));
        if (blk.class_addMethod(cls, objc.sel("stream:didOutputSampleBuffer:ofType:"), @ptrCast(&onSample), "v@:@^{opaqueCMSampleBuffer=}q") == 0) return null;
        objc.objc_registerClassPair(cls);
    }
    const obj = send0(send0(cls, "alloc"), "init");
    if (obj == null) return null;
    s.mu.lock();
    if (s.handler == null) {
        s.handler = obj;
        s.mu.unlock();
        return obj;
    }
    const kept = s.handler;
    s.mu.unlock();
    blk.objc_release(obj);
    return kept;
}

fn acquireWaitSlot() ?usize {
    const s = &state;
    s.mu.lock();
    defer s.mu.unlock();
    return s.waits.acquire();
}

fn waitForSlot(idx: usize, timeout_ns: u64) struct { status: WaitResult, content: Id } {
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

/// The SCDisplay for `display_id` from freshly fetched shareable content (retained), or a typed failure.
fn findDisplay(display_id: u32) struct { status: WaitResult, display: Id } {
    const cls = objc.cls("SCShareableContent") orelse return .{ .status = .failed, .display = null };
    const idx = acquireWaitSlot() orelse return .{ .status = .exhausted, .display = null };
    var b = ContentBlock.init(&onContent, &state.waits.slots[idx]);
    const f: *const fn (Id, Id, *ContentBlock) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
    f(cls, objc.sel("getShareableContentWithCompletionHandler:"), &b);
    const waited = waitForSlot(idx, 2 * std.time.ns_per_s);
    if (waited.status != .ok) return .{ .status = waited.status, .display = null };
    const content = waited.content orelse return .{ .status = .failed, .display = null };
    defer blk.objc_release(content);
    const displays = send0(content, "displays") orelse return .{ .status = .failed, .display = null };
    for (0..arrayCount(displays)) |i| {
        const d = arrayAt(displays, i);
        if (d != null and sendU32(d, "displayID") == display_id) return .{ .status = .ok, .display = blk.objc_retain(d) };
    }
    return .{ .status = .failed, .display = null };
}

// ------------------------------------------------------------------------------------------------ lifecycle

/// Starts the stream for `display_id` at `w` x `h` output pixels. Returns false (and disables ScreenCaptureKit for
/// the process when the failure is permanent) if it cannot.
pub fn start(display_id: u32, w: u32, h: u32) bool {
    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);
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
    if (s.queue == null) s.queue = blk.dispatch_queue_create("moonwake.sck", null) orelse {
        s.mu.unlock();
        return disable();
    };
    const queue = s.queue;
    s.mu.unlock();

    const handler = handlerObject() orelse return disable();
    const disp_res = findDisplay(display_id);
    if (disp_res.status == .timeout or disp_res.status == .exhausted) return false;
    const display = disp_res.display orelse return disable();
    defer blk.objc_release(display);

    const empty = send0(objc.cls("NSArray"), "array");
    const init_filter: *const fn (Id, Id, Id, Id) callconv(.c) Id = @ptrCast(&objc.objc_msgSend);
    const filter = init_filter(send0(objc.cls("SCContentFilter"), "alloc"), objc.sel("initWithDisplay:excludingWindows:"), display, empty) orelse return disable();
    defer blk.objc_release(filter);
    const cfg = send0(send0(objc.cls("SCStreamConfiguration"), "alloc"), "init") orelse return disable();
    defer blk.objc_release(cfg);
    objc.setUInt(cfg, "setWidth:", w);
    objc.setUInt(cfg, "setHeight:", h);
    const set_fmt: *const fn (Id, Id, u32) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
    set_fmt(cfg, objc.sel("setPixelFormat:"), kCVPixelFormatType_32BGRA);
    objc.setBool(cfg, "setShowsCursor:", false);
    objc.setInt(cfg, "setQueueDepth:", 3);
    const set_interval: *const fn (Id, Id, CMTime) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
    set_interval(cfg, objc.sel("setMinimumFrameInterval:"), .{ .value = 1, .timescale = 30, .flags = kCMTimeFlags_Valid, .epoch = 0 });

    const init_stream: *const fn (Id, Id, Id, Id, Id) callconv(.c) Id = @ptrCast(&objc.objc_msgSend);
    const stream = init_stream(send0(objc.cls("SCStream"), "alloc"), objc.sel("initWithFilter:configuration:delegate:"), filter, cfg, null) orelse return disable();
    var err: Id = null;
    const add: *const fn (Id, Id, Id, isize, ?blk.dispatch_queue_t, *Id) callconv(.c) u8 = @ptrCast(&objc.objc_msgSend);
    if (add(stream, objc.sel("addStreamOutput:type:sampleHandlerQueue:error:"), handler, SCStreamOutputTypeScreen, queue, &err) == 0) {
        blk.objc_release(stream);
        return disable();
    }
    const idx = acquireWaitSlot() orelse {
        blk.objc_release(stream);
        return false;
    };
    var b = ErrorBlock.init(&onStarted, &s.waits.slots[idx]);
    const start_fn: *const fn (Id, Id, *ErrorBlock) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
    start_fn(stream, objc.sel("startCaptureWithCompletionHandler:"), &b);
    const started = waitForSlot(idx, 2 * std.time.ns_per_s);
    if (started.status != .ok) {
        const stop_fn: *const fn (Id, Id, ?*anyopaque) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
        stop_fn(stream, objc.sel("stopCaptureWithCompletionHandler:"), null);
        blk.objc_release(stream);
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
    const f: *const fn (Id, Id, ?*anyopaque) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
    f(stream, objc.sel("stopCaptureWithCompletionHandler:"), null);
    blk.objc_release(stream);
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

test "CMTime has the documented 24-byte layout" {
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(CMTime));
    try std.testing.expectEqual(@as(usize, 12), @offsetOf(CMTime, "flags"));
}

test {
    _ = wait_pool;
}
