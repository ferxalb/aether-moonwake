//! Objective-C blocks and libdispatch, declared by hand for the few asynchronous Apple APIs the PAL calls
//! (ScreenCaptureKit completion handlers and its sample-handler queue).
//!
//! A block is an `extern struct` with the documented ABI layout (isa, flags, reserved, invoke, descriptor) followed
//! by captured state. Blocks here capture one pointer and have no copy/dispose helpers (flags = 0), so a
//! `Block_copy` by the callee is a plain byte copy of `descriptor.size` bytes; the captured pointer must outlive
//! every possible invocation, which is why callers capture process-lifetime state only.
const std = @import("std");

pub const Id = ?*anyopaque;

pub const Descriptor = extern struct {
    reserved: c_ulong = 0,
    size: c_ulong,
};

pub extern "c" var _NSConcreteStackBlock: [32]?*anyopaque;

/// A block capturing one context pointer and invoking `Invoke`, whose first parameter is the block itself.
pub fn Block(comptime Ctx: type, comptime Invoke: type) type {
    return extern struct {
        isa: ?*anyopaque,
        flags: c_int = 0,
        reserved: c_int = 0,
        invoke: Invoke,
        descriptor: *const Descriptor,
        ctx: *Ctx,

        const Self = @This();
        pub const descriptor_value: Descriptor = .{ .size = @sizeOf(Self) };

        pub fn init(invoke: Invoke, ctx: *Ctx) Self {
            return .{ .isa = @ptrCast(&_NSConcreteStackBlock), .invoke = invoke, .descriptor = &descriptor_value, .ctx = ctx };
        }
    };
}

// ------------------------------------------------------------------------------------------------ libdispatch

pub const dispatch_queue_t = *anyopaque;
pub const dispatch_semaphore_t = *anyopaque;
pub const dispatch_time_t = u64;
pub const DISPATCH_TIME_NOW: dispatch_time_t = 0;

pub extern "c" fn dispatch_queue_create(label: [*:0]const u8, attr: ?*anyopaque) ?dispatch_queue_t;
pub extern "c" fn dispatch_semaphore_create(value: isize) ?dispatch_semaphore_t;
pub extern "c" fn dispatch_semaphore_signal(s: dispatch_semaphore_t) isize;
pub extern "c" fn dispatch_semaphore_wait(s: dispatch_semaphore_t, timeout: dispatch_time_t) isize;
pub extern "c" fn dispatch_time(when: dispatch_time_t, delta_ns: i64) dispatch_time_t;

/// Waits on `s` for at most `timeout_ns`. Returns false on timeout.
pub fn waitFor(s: dispatch_semaphore_t, timeout_ns: u64) bool {
    const d: i64 = @intCast(@min(timeout_ns, std.math.maxInt(i64)));
    return dispatch_semaphore_wait(s, dispatch_time(DISPATCH_TIME_NOW, d)) == 0;
}

// ------------------------------------------------------------------------------------------------ objc runtime

pub extern "c" fn objc_retain(obj: Id) Id;
pub extern "c" fn objc_release(obj: Id) void;
pub extern "c" fn objc_getProtocol(name: [*:0]const u8) ?*anyopaque;
pub extern "c" fn class_addProtocol(cls: Id, proto: ?*anyopaque) u8;
pub extern "c" fn class_addMethod(cls: Id, sel: Id, imp: *const anyopaque, types: [*:0]const u8) u8;

test "block layout matches the documented ABI" {
    const B = Block(u8, *const fn () callconv(.c) void);
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(B, "isa"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(B, "flags"));
    try std.testing.expectEqual(@as(usize, 12), @offsetOf(B, "reserved"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(B, "invoke"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(B, "descriptor"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(B, "ctx"));
    try std.testing.expectEqual(@as(c_ulong, 40), B.descriptor_value.size);
}
