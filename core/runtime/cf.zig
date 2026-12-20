//! Hand-written declarations for the Apple C APIs the runtime uses (no @cImport: removed in Zig 0.17, and the
//! surface is small). Only plain C functions are declared; no Objective-C. Types are opaque pointers or extern
//! structs with the documented layouts.
const std = @import("std");

pub const CFTypeRef = *const anyopaque;
pub const CFStringRef = *const anyopaque;
pub const CFArrayRef = *const anyopaque;
pub const CFDictionaryRef = *const anyopaque;
pub const CFMutableDataRef = *anyopaque;
pub const CFDataRef = *const anyopaque;
pub const CFAllocatorRef = ?*const anyopaque;
pub const CFIndex = isize;
pub const CFTypeID = usize;
pub const CFRunLoopRef = *anyopaque;
pub const CFRunLoopSourceRef = *anyopaque;
pub const CFMachPortRef = *anyopaque;
pub const CFOptionFlags = usize;
pub const CFTimeInterval = f64;
pub const Boolean = u8;

pub const kCFStringEncodingUTF8: u32 = 0x08000100;

pub const CFDictionaryKeyCallBacks = extern struct { v: CFIndex, r: ?*anyopaque, rl: ?*anyopaque, d: ?*anyopaque, e: ?*anyopaque, h: ?*anyopaque };
pub const CFDictionaryValueCallBacks = extern struct { v: CFIndex, r: ?*anyopaque, rl: ?*anyopaque, d: ?*anyopaque, e: ?*anyopaque };

pub extern "c" var kCFTypeDictionaryKeyCallBacks: CFDictionaryKeyCallBacks;
pub extern "c" var kCFTypeDictionaryValueCallBacks: CFDictionaryValueCallBacks;
pub extern "c" var kCFBooleanTrue: CFTypeRef;
pub extern "c" var kCFBooleanFalse: CFTypeRef;
pub extern "c" var kCFRunLoopCommonModes: CFStringRef;
pub extern "c" var kCFRunLoopDefaultMode: CFStringRef;
pub extern "c" var kCFUserNotificationAlertHeaderKey: CFStringRef;
pub extern "c" var kCFUserNotificationAlertMessageKey: CFStringRef;

pub extern "c" fn CFRelease(cf: CFTypeRef) void;
pub extern "c" fn CFRetain(cf: CFTypeRef) CFTypeRef;
pub extern "c" fn CFHash(cf: CFTypeRef) usize;
pub extern "c" fn CFEqual(a: CFTypeRef, b: CFTypeRef) Boolean;
pub extern "c" fn CFGetTypeID(cf: CFTypeRef) CFTypeID;
pub extern "c" fn CFStringGetTypeID() CFTypeID;
pub extern "c" fn CFArrayGetTypeID() CFTypeID;
pub extern "c" fn CFBooleanGetTypeID() CFTypeID;
pub extern "c" fn CFNumberGetTypeID() CFTypeID;
pub extern "c" fn CFStringCreateWithBytes(alloc: CFAllocatorRef, bytes: [*]const u8, n: CFIndex, enc: u32, external: Boolean) ?CFStringRef;
pub extern "c" fn CFStringGetLength(s: CFStringRef) CFIndex;
pub extern "c" fn CFStringGetBytes(s: CFStringRef, range: CFRange, enc: u32, loss: u8, external: Boolean, buf: ?[*]u8, max: CFIndex, used: ?*CFIndex) CFIndex;
pub extern "c" fn CFBooleanGetValue(b: CFTypeRef) Boolean;
pub extern "c" fn CFNumberGetValue(n: CFTypeRef, ty: CFIndex, out: *anyopaque) Boolean;
pub extern "c" fn CFNumberCreate(alloc: CFAllocatorRef, ty: CFIndex, value: *const anyopaque) ?CFTypeRef;
pub extern "c" fn CFArrayGetCount(a: CFArrayRef) CFIndex;
pub extern "c" fn CFArrayGetValueAtIndex(a: CFArrayRef, i: CFIndex) ?CFTypeRef;
pub extern "c" fn CFDictionaryCreate(alloc: CFAllocatorRef, keys: [*]const CFTypeRef, values: [*]const CFTypeRef, n: CFIndex, kcb: *const CFDictionaryKeyCallBacks, vcb: *const CFDictionaryValueCallBacks) ?CFDictionaryRef;
pub extern "c" fn CFDataCreateMutable(alloc: CFAllocatorRef, cap: CFIndex) ?CFMutableDataRef;
pub extern "c" fn CFDataCreate(alloc: CFAllocatorRef, bytes: [*]const u8, n: CFIndex) ?CFDataRef;
pub extern "c" fn CFDataGetBytePtr(d: CFDataRef) [*]const u8;
pub extern "c" fn CFDataGetLength(d: CFDataRef) CFIndex;
pub extern "c" fn CFRunLoopGetCurrent() CFRunLoopRef;
pub extern "c" fn CFRunLoopRun() void;
pub extern "c" fn CFRunLoopRunInMode(mode: CFStringRef, seconds: CFTimeInterval, return_after_source: Boolean) i32;
pub const kCFRunLoopRunFinished: i32 = 1;
pub extern "c" fn CFRunLoopStop(rl: CFRunLoopRef) void;
pub extern "c" fn CFRunLoopAddSource(rl: CFRunLoopRef, src: CFRunLoopSourceRef, mode: CFStringRef) void;
pub extern "c" fn CFRunLoopRemoveSource(rl: CFRunLoopRef, src: CFRunLoopSourceRef, mode: CFStringRef) void;
pub extern "c" fn CFMachPortCreateRunLoopSource(alloc: CFAllocatorRef, port: CFMachPortRef, order: CFIndex) ?CFRunLoopSourceRef;
pub extern "c" fn CFMachPortInvalidate(port: CFMachPortRef) void;
pub extern "c" fn CFUserNotificationDisplayAlert(timeout: CFTimeInterval, flags: CFOptionFlags, icon: ?*const anyopaque, sound: ?*const anyopaque, loc: ?*const anyopaque, header: CFStringRef, message: CFStringRef, default_btn: ?CFStringRef, alt_btn: ?CFStringRef, other_btn: ?CFStringRef, response: *CFOptionFlags) i32;
pub const kCFUserNotificationDefaultResponse: CFOptionFlags = 0;
pub const kCFUserNotificationAlternateResponse: CFOptionFlags = 1;
pub const kCFUserNotificationCautionAlertLevel: CFOptionFlags = 2;
pub const CFUserNotificationRef = *opaque {};
pub extern "c" var kCFUserNotificationDefaultButtonTitleKey: CFStringRef;
pub extern "c" var kCFUserNotificationAlternateButtonTitleKey: CFStringRef;
pub extern "c" fn CFUserNotificationCreate(alloc: CFAllocatorRef, timeout: CFTimeInterval, flags: CFOptionFlags, err: *i32, dictionary: CFDictionaryRef) ?CFUserNotificationRef;
pub extern "c" fn CFUserNotificationReceiveResponse(n: CFUserNotificationRef, timeout: CFTimeInterval, response: *CFOptionFlags) i32;
pub extern "c" fn CFUserNotificationCancel(n: CFUserNotificationRef) i32;

pub const CFRange = extern struct { location: CFIndex, length: CFIndex };

// ------------------------------------------------------------------------------------------------ CoreGraphics

pub const CGFloat = f64;
pub const CGPoint = extern struct { x: CGFloat, y: CGFloat };
pub const CGSize = extern struct { width: CGFloat, height: CGFloat };
pub const CGRect = extern struct { origin: CGPoint, size: CGSize };
pub const CGDirectDisplayID = u32;
pub const CGImageRef = *anyopaque;
pub const CGContextRef = *anyopaque;
pub const CGColorSpaceRef = *anyopaque;
pub const CGEventRef = *anyopaque;
pub const CGEventSourceRef = *anyopaque;
pub const CGEventTapProxy = ?*anyopaque;
pub const CGEventMask = u64;
pub const CGEventType = u32;
pub const CGEventFlags = u64;

pub const kCGImageAlphaPremultipliedFirst: u32 = 2;
pub const kCGImageAlphaNoneSkipFirst: u32 = 6;
pub const kCGBitmapByteOrder32Little: u32 = 2 << 12;
pub const kCGInterpolationMedium: i32 = 4;
pub const kCGInterpolationHigh: i32 = 3;

pub const EventType = struct {
    pub const left_down: CGEventType = 1;
    pub const left_up: CGEventType = 2;
    pub const right_down: CGEventType = 3;
    pub const right_up: CGEventType = 4;
    pub const mouse_moved: CGEventType = 5;
    pub const left_dragged: CGEventType = 6;
    pub const right_dragged: CGEventType = 7;
    pub const key_down: CGEventType = 10;
    pub const key_up: CGEventType = 11;
    pub const flags_changed: CGEventType = 12;
    pub const scroll_wheel: CGEventType = 22;
    pub const other_down: CGEventType = 25;
    pub const other_up: CGEventType = 26;
    pub const other_dragged: CGEventType = 27;
    pub const tap_disabled_by_timeout: CGEventType = 0xFFFFFFFE;
    pub const tap_disabled_by_user: CGEventType = 0xFFFFFFFF;
};

pub const Flag = struct {
    pub const shift: CGEventFlags = 0x20000;
    pub const control: CGEventFlags = 0x40000;
    pub const alternate: CGEventFlags = 0x80000;
    pub const command: CGEventFlags = 0x100000;
};

pub const kCGMouseEventClickState: u32 = 1;
pub const kCGKeyboardEventKeycode: u32 = 9;
pub const kCGEventSourceUnixProcessID: u32 = 41;
pub const kCGEventSourceUserData: u32 = 42;
pub const kCGScrollWheelEventPointDeltaAxis1: u32 = 96;
pub const kCGScrollWheelEventPointDeltaAxis2: u32 = 97;
pub const kCGScrollWheelEventMomentumPhase: u32 = 123;
pub const kCGScrollEventUnitPixel: u32 = 0;
pub const kCGHIDEventTap: u32 = 0;
pub const kCGSessionEventTap: u32 = 1;
pub const kCGHeadInsertEventTap: u32 = 0;
pub const kCGEventTapOptionListenOnly: u32 = 1;
pub const kCGEventSourceStateHIDSystemState: i32 = 1;
pub const kCGAnyInputEventType: CGEventType = 0xFFFFFFFF;

pub const CGEventTapCallBack = *const fn (CGEventTapProxy, CGEventType, CGEventRef, ?*anyopaque) callconv(.c) ?CGEventRef;

pub extern "c" fn CGMainDisplayID() CGDirectDisplayID;
pub extern "c" fn CGDisplayBounds(d: CGDirectDisplayID) CGRect;
pub extern "c" fn CGDisplayPixelsWide(d: CGDirectDisplayID) usize;
pub extern "c" fn CGDisplayPixelsHigh(d: CGDirectDisplayID) usize;
pub extern "c" fn CGDisplayCreateImage(d: CGDirectDisplayID) ?CGImageRef;
pub extern "c" fn CGImageGetWidth(i: CGImageRef) usize;
pub extern "c" fn CGImageGetHeight(i: CGImageRef) usize;
pub extern "c" fn CGImageRelease(i: CGImageRef) void;
pub extern "c" fn CGColorSpaceCreateDeviceRGB() ?CGColorSpaceRef;
pub extern "c" fn CGColorSpaceRelease(c: CGColorSpaceRef) void;
pub extern "c" fn CGBitmapContextCreate(data: ?*anyopaque, w: usize, h: usize, bpc: usize, bpr: usize, cs: CGColorSpaceRef, info: u32) ?CGContextRef;
pub extern "c" fn CGBitmapContextCreateImage(c: CGContextRef) ?CGImageRef;
pub extern "c" fn CGContextDrawImage(c: CGContextRef, r: CGRect, i: CGImageRef) void;
pub extern "c" fn CGContextSetInterpolationQuality(c: CGContextRef, q: i32) void;
pub extern "c" fn CGContextRelease(c: CGContextRef) void;
pub extern "c" fn CGEventCreate(src: ?CGEventSourceRef) ?CGEventRef;
pub extern "c" fn CGEventCreateMouseEvent(src: ?CGEventSourceRef, ty: CGEventType, p: CGPoint, button: u32) ?CGEventRef;
pub extern "c" fn CGEventCreateKeyboardEvent(src: ?CGEventSourceRef, key: u16, down: bool) ?CGEventRef;
pub extern "c" fn CGEventCreateScrollWheelEvent2(src: ?CGEventSourceRef, units: u32, count: u32, w1: i32, w2: i32, w3: i32) ?CGEventRef;
pub extern "c" fn CGEventKeyboardSetUnicodeString(e: CGEventRef, len: c_ulong, s: [*]const u16) void;
pub extern "c" fn CGEventSetFlags(e: CGEventRef, f: CGEventFlags) void;
pub extern "c" fn CGEventGetFlags(e: CGEventRef) CGEventFlags;
pub extern "c" fn CGEventSetIntegerValueField(e: CGEventRef, field: u32, v: i64) void;
pub extern "c" fn CGEventGetIntegerValueField(e: CGEventRef, field: u32) i64;
pub extern "c" fn CGEventSetLocation(e: CGEventRef, p: CGPoint) void;
pub extern "c" fn CGEventGetLocation(e: CGEventRef) CGPoint;
pub extern "c" fn CGEventPost(tap: u32, e: CGEventRef) void;
pub extern "c" fn CGEventSourceCreate(state: i32) ?CGEventSourceRef;
pub extern "c" fn CGEventSourceSecondsSinceLastEventType(state: i32, ty: CGEventType) CFTimeInterval;
pub extern "c" fn CGEventTapCreate(tap: u32, place: u32, options: u32, mask: CGEventMask, cb: CGEventTapCallBack, info: ?*anyopaque) ?CFMachPortRef;
pub extern "c" fn CGEventTapEnable(tap: CFMachPortRef, enable: bool) void;
pub extern "c" fn CGEventPostToPid(pid: i32, e: CGEventRef) void;
pub extern "c" fn CGPreflightScreenCaptureAccess() bool;

// Window list (CGWindow.h). Ids, owners, layers and bounds need no permission; kCGWindowName needs Screen Recording.
pub const kCGWindowListOptionOnScreenOnly: u32 = 1 << 0;
pub const kCGWindowListExcludeDesktopElements: u32 = 1 << 4;
pub extern "c" var kCGWindowNumber: CFStringRef;
pub extern "c" var kCGWindowOwnerPID: CFStringRef;
pub extern "c" var kCGWindowOwnerName: CFStringRef;
pub extern "c" var kCGWindowName: CFStringRef;
pub extern "c" var kCGWindowLayer: CFStringRef;
pub extern "c" var kCGWindowBounds: CFStringRef;
pub extern "c" var kCGWindowAlpha: CFStringRef;
pub extern "c" fn CGWindowListCopyWindowInfo(option: u32, relative_to: u32) ?CFArrayRef;
pub extern "c" fn CGRectMakeWithDictionaryRepresentation(d: CFDictionaryRef, r: *CGRect) bool;
pub extern "c" fn CFDictionaryGetValue(d: CFDictionaryRef, key: ?*const anyopaque) ?CFTypeRef;
pub const kCFNumberSInt64Type: CFIndex = 4;
pub const kCFNumberDoubleType: CFIndex = 13;
pub extern "c" fn CGRequestScreenCaptureAccess() bool;

// ------------------------------------------------------------------------------------------------ ImageIO

pub const CGImageDestinationRef = *anyopaque;
pub extern "c" var kCGImageDestinationLossyCompressionQuality: CFStringRef;
pub extern "c" fn CGImageDestinationCreateWithData(data: CFMutableDataRef, ty: CFStringRef, count: usize, opts: ?CFDictionaryRef) ?CGImageDestinationRef;
pub extern "c" fn CGImageDestinationAddImage(d: CGImageDestinationRef, img: CGImageRef, props: ?CFDictionaryRef) void;
pub extern "c" fn CGImageDestinationFinalize(d: CGImageDestinationRef) bool;

// ------------------------------------------------------------------------------------------------ Accessibility

pub const AXUIElementRef = *const anyopaque;
pub const AXValueRef = *const anyopaque;
pub const AXError = i32;
pub const kAXErrorSuccess: AXError = 0;
pub const kAXErrorAPIDisabled: AXError = -25211;
pub const kAXErrorCannotComplete: AXError = -25204;
pub const kAXValueCGPointType: u32 = 1;
pub const kAXValueCGSizeType: u32 = 2;
/// Entry type in AXUIElementCopyMultipleAttributeValues results for an attribute the element does not have.
pub const kAXValueAXErrorType: u32 = 5;
pub extern "c" var kAXTrustedCheckOptionPrompt: CFStringRef;
pub extern "c" fn AXIsProcessTrusted() Boolean;
pub extern "c" fn AXIsProcessTrustedWithOptions(opts: ?CFDictionaryRef) Boolean;
pub extern "c" fn AXUIElementCreateSystemWide() AXUIElementRef;
pub extern "c" fn AXUIElementCreateApplication(pid: i32) AXUIElementRef;
pub extern "c" fn AXUIElementCopyAttributeValue(e: AXUIElementRef, attr: CFStringRef, out: *?CFTypeRef) AXError;
pub extern "c" fn AXUIElementCopyMultipleAttributeValues(e: AXUIElementRef, attrs: CFArrayRef, opts: u32, out: *?CFArrayRef) AXError;
pub extern "c" fn AXUIElementSetAttributeValue(e: AXUIElementRef, attr: CFStringRef, v: CFTypeRef) AXError;
pub extern "c" fn AXUIElementPerformAction(e: AXUIElementRef, action: CFStringRef) AXError;
pub extern "c" fn AXUIElementCopyElementAtPosition(app: AXUIElementRef, x: f32, y: f32, out: *?AXUIElementRef) AXError;
pub extern "c" fn AXUIElementGetPid(e: AXUIElementRef, pid: *i32) AXError;
pub extern "c" fn AXUIElementSetMessagingTimeout(e: AXUIElementRef, seconds: f32) AXError;
pub extern "c" fn AXValueGetType(v: AXValueRef) u32;
pub extern "c" fn AXValueGetTypeID() CFTypeID;
pub extern "c" fn AXValueGetValue(v: AXValueRef, ty: u32, out: *anyopaque) Boolean;
pub extern "c" fn CFArrayCreate(alloc: CFAllocatorRef, values: [*]const CFTypeRef, n: CFIndex, cb: ?*const anyopaque) ?CFArrayRef;
pub extern "c" var kCFTypeArrayCallBacks: [5]?*anyopaque;

// ------------------------------------------------------------------------------------------------ Security (Keychain)

pub extern "c" var kSecClass: CFStringRef;
pub extern "c" var kSecClassGenericPassword: CFStringRef;
pub extern "c" var kSecAttrService: CFStringRef;
pub extern "c" var kSecAttrAccount: CFStringRef;
pub extern "c" var kSecValueData: CFStringRef;
pub extern "c" var kSecReturnData: CFStringRef;
pub extern "c" var kSecMatchLimit: CFStringRef;
pub extern "c" var kSecMatchLimitOne: CFStringRef;
pub extern "c" var kSecAttrAccessible: CFStringRef;
pub extern "c" var kSecAttrAccessibleWhenUnlocked: CFStringRef;
pub extern "c" fn SecItemCopyMatching(q: CFDictionaryRef, out: ?*?CFTypeRef) i32;
pub extern "c" fn SecItemAdd(attrs: CFDictionaryRef, out: ?*?CFTypeRef) i32;
pub extern "c" fn SecItemUpdate(q: CFDictionaryRef, attrs: CFDictionaryRef) i32;
pub extern "c" fn SecItemDelete(q: CFDictionaryRef) i32;
pub const errSecSuccess: i32 = 0;
pub const errSecItemNotFound: i32 = -25300;

// ------------------------------------------------------------------------------------------------ AudioToolbox

pub const AudioQueueRef = *anyopaque;
pub const AudioQueueBufferRef = *AudioQueueBuffer;
pub const AudioQueueBuffer = extern struct {
    capacity: u32,
    data: [*]u8,
    size: u32,
    user: ?*anyopaque,
    packet_desc_capacity: u32,
    packet_descs: ?*anyopaque,
    packet_desc_count: u32,
};
pub const AudioStreamBasicDescription = extern struct {
    sample_rate: f64,
    format_id: u32,
    format_flags: u32,
    bytes_per_packet: u32,
    frames_per_packet: u32,
    bytes_per_frame: u32,
    channels_per_frame: u32,
    bits_per_channel: u32,
    reserved: u32 = 0,
};
pub const kAudioFormatLinearPCM: u32 = 0x6C70636D; // 'lpcm'
pub const kAudioFormatFlagIsSignedInteger: u32 = 1 << 2;
pub const kAudioFormatFlagIsPacked: u32 = 1 << 3;
pub const AudioQueueInputCallback = *const fn (?*anyopaque, AudioQueueRef, AudioQueueBufferRef, ?*const anyopaque, u32, ?*const anyopaque) callconv(.c) void;
pub extern "c" fn AudioQueueNewInput(fmt: *const AudioStreamBasicDescription, cb: AudioQueueInputCallback, user: ?*anyopaque, rl: ?CFRunLoopRef, mode: ?CFStringRef, flags: u32, out: *?AudioQueueRef) i32;
pub extern "c" fn AudioQueueAllocateBuffer(q: AudioQueueRef, size: u32, out: *?AudioQueueBufferRef) i32;
pub extern "c" fn AudioQueueEnqueueBuffer(q: AudioQueueRef, b: AudioQueueBufferRef, n: u32, descs: ?*const anyopaque) i32;
pub extern "c" fn AudioQueueStart(q: AudioQueueRef, t: ?*const anyopaque) i32;
pub extern "c" fn AudioQueueStop(q: AudioQueueRef, immediate: bool) i32;
pub extern "c" fn AudioQueueDispose(q: AudioQueueRef, immediate: bool) i32;

// ------------------------------------------------------------------------------------------------ helpers

/// Creates a CFString (caller releases).
pub fn str(s: []const u8) ?CFStringRef {
    return CFStringCreateWithBytes(null, s.ptr, @intCast(s.len), kCFStringEncodingUTF8, 0);
}

pub const Utf8Result = struct { bytes: []const u8, truncated: bool };

/// Copies a CFString (or nothing if `v` is not a string) into `out` as UTF-8, reporting whether all source characters fit.
pub fn toUtf8Checked(v: ?CFTypeRef, out: []u8) Utf8Result {
    const s = v orelse return .{ .bytes = out[0..0], .truncated = false };
    if (CFGetTypeID(s) != CFStringGetTypeID()) return .{ .bytes = out[0..0], .truncated = false };
    const len = CFStringGetLength(s);
    if (len <= 0) return .{ .bytes = out[0..0], .truncated = false };
    var used: CFIndex = 0;
    const conv = CFStringGetBytes(s, .{ .location = 0, .length = len }, kCFStringEncodingUTF8, '?', 0, out.ptr, @intCast(out.len), &used);
    return .{ .bytes = out[0..@intCast(used)], .truncated = conv < len };
}

/// Copies a CFString (or nothing if `v` is not a string) into `out` as UTF-8; returns the written slice.
pub fn toUtf8(v: ?CFTypeRef, out: []u8) []const u8 {
    return toUtf8Checked(v, out).bytes;
}

pub fn dict(keys: []const CFTypeRef, values: []const CFTypeRef) ?CFDictionaryRef {
    return CFDictionaryCreate(null, keys.ptr, values.ptr, @intCast(keys.len), &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
}

/// Process-lifetime CFString constants created once (AX attribute names have no exported symbols).
pub const Const = struct {
    var lock: std.atomic.Mutex = .unlocked;

    pub fn get(comptime name: []const u8) CFStringRef {
        const S = struct {
            var cached: ?CFStringRef = null;
        };
        if (@atomicLoad(?CFStringRef, &S.cached, .acquire)) |c| return c;
        while (!lock.tryLock()) std.atomic.spinLoopHint();
        defer lock.unlock();
        if (S.cached) |c| return c;
        const c = str(name) orelse unreachable;
        @atomicStore(?CFStringRef, &S.cached, c, .release);
        return c;
    }
};

test "macOS C struct layouts match Apple SDK declarations" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(CGPoint));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(CGPoint, "x"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(CGPoint, "y"));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(CGSize));
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(CGRect));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(CGRect, "size"));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(CFRange));
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(CFDictionaryKeyCallBacks));
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(CFDictionaryValueCallBacks));
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(AudioStreamBasicDescription));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(AudioStreamBasicDescription, "format_id"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(AudioStreamBasicDescription, "bits_per_channel"));
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(AudioQueueBuffer));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(AudioQueueBuffer, "data"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(AudioQueueBuffer, "size"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(AudioQueueBuffer, "user"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(AudioQueueBuffer, "packet_desc_capacity"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(AudioQueueBuffer, "packet_descs"));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(AudioQueueBuffer, "packet_desc_count"));
}
