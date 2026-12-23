/* Native Apple SDK ABI conformance test for Moonwake's macOS platform layer and Objective-C adapters.
 *
 * Compiled strictly with `-fobjc-arc -Wall -Wextra -Werror -mmacosx-version-min=15.0` against the real
 * Apple SDK for both arm64 and x86_64 independently. Verifies:
 *   1. Struct sizes, alignments and field offsets matching Zig declarations (`cf.zig`, `mac_mic.zig`, `mac_sck.zig`).
 *   2. SDK constants matching Zig hand-written constants (`cf.zig`, `mac_objc.zig`, `mac_sck.zig`, `mac_a11y.zig`).
 *   3. Objective-C `BOOL` encoding (`"B"` on arm64, `"c"` on x86_64) and adapter helper encodings.
 *   4. Selector arity & signature checks (e.g. `-[NSWindow orderFrontRegardless]` takes 0 user args).
 *   5. Callback signature conformance (`SCStreamOutput`, `AXObserverCallback`, `CGEventTapCallBack`, `AudioQueueInputCallback`).
 *   6. Real compiler-generated Objective-C block copy/dispose lifecycle under ARC (`__weak` release proof).
 *   7. Adapter handle ownership smoke checks (`mw_sck_output_create`/`mw_sck_release`, `mw_sck_queue_create`,
 *      `mw_attributed_string_create`, `mw_register_float_panel_class`, `mw_class_add_do_command`).
 */
#if !__has_feature(objc_arc)
#error "macos_abi_test.m must be compiled with -fobjc-arc"
#endif

#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreFoundation/CoreFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <Security/Security.h>
#import <ServiceManagement/ServiceManagement.h>
#import <objc/runtime.h>

#include <Block.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../runtime/mac_pal_appkit.h"
#include "../runtime/mac_pal_sck.h"

/* ------------------------------------------------------------------------- 1. Struct layouts */

_Static_assert(sizeof(CFIndex) == sizeof(long), "CFIndex size");
_Static_assert(sizeof(CGFloat) == 8, "CGFloat must be f64 on 64-bit macOS");
_Static_assert(sizeof(CGPoint) == 16 && offsetof(CGPoint, x) == 0 && offsetof(CGPoint, y) == 8, "CGPoint");
_Static_assert(sizeof(CGSize) == 16 && offsetof(CGSize, width) == 0 && offsetof(CGSize, height) == 8, "CGSize");
_Static_assert(sizeof(CGRect) == 32 && offsetof(CGRect, origin) == 0 && offsetof(CGRect, size) == 16, "CGRect");
_Static_assert(sizeof(CFRange) == 16 && offsetof(CFRange, location) == 0 && offsetof(CFRange, length) == 8, "CFRange");
_Static_assert(sizeof(CFDictionaryKeyCallBacks) == 48, "CFDictionaryKeyCallBacks");
_Static_assert(sizeof(CFDictionaryValueCallBacks) == 40, "CFDictionaryValueCallBacks");
_Static_assert(sizeof(CMTime) == 24 && offsetof(CMTime, flags) == 12 && offsetof(CMTime, epoch) == 16, "CMTime");
_Static_assert(sizeof(AudioObjectPropertyAddress) == 12, "AudioObjectPropertyAddress");
_Static_assert(sizeof(AudioStreamBasicDescription) == 40, "ASBD");
_Static_assert(offsetof(AudioStreamBasicDescription, mFormatID) == 8, "ASBD.mFormatID");
_Static_assert(offsetof(AudioStreamBasicDescription, mBitsPerChannel) == 32, "ASBD.mBitsPerChannel");
_Static_assert(sizeof(AudioQueueBuffer) == 56, "AudioQueueBuffer");
_Static_assert(offsetof(AudioQueueBuffer, mAudioDataBytesCapacity) == 0, "AudioQueueBuffer.mAudioDataBytesCapacity");
_Static_assert(offsetof(AudioQueueBuffer, mAudioData) == 8, "AudioQueueBuffer.mAudioData");
_Static_assert(offsetof(AudioQueueBuffer, mAudioDataByteSize) == 16, "AudioQueueBuffer.mAudioDataByteSize");
_Static_assert(offsetof(AudioQueueBuffer, mUserData) == 24, "AudioQueueBuffer.mUserData");
_Static_assert(offsetof(AudioQueueBuffer, mPacketDescriptionCapacity) == 32, "AudioQueueBuffer.mPacketDescriptionCapacity");
_Static_assert(offsetof(AudioQueueBuffer, mPacketDescriptions) == 40, "AudioQueueBuffer.mPacketDescriptions");
_Static_assert(offsetof(AudioQueueBuffer, mPacketDescriptionCount) == 48, "AudioQueueBuffer.mPacketDescriptionCount");
_Static_assert(sizeof(mw_sck_frame_t) == 48 && _Alignof(mw_sck_frame_t) == 8, "mw_sck_frame_t");

/* Verify documented Objective-C Block ABI prefix matches this target. */
struct mw_block_descriptor {
    unsigned long reserved;
    unsigned long size;
};
struct mw_block_prefix {
    void *isa;
    int flags;
    int reserved;
    void *invoke;
    struct mw_block_descriptor *descriptor;
};
_Static_assert(offsetof(struct mw_block_prefix, isa) == 0, "block.isa");
_Static_assert(offsetof(struct mw_block_prefix, flags) == 8, "block.flags");
_Static_assert(offsetof(struct mw_block_prefix, reserved) == 12, "block.reserved");
_Static_assert(offsetof(struct mw_block_prefix, invoke) == 16, "block.invoke");
_Static_assert(offsetof(struct mw_block_prefix, descriptor) == 24, "block.descriptor");
_Static_assert(sizeof(struct mw_block_prefix) == 32, "block prefix size");

/* Verify BOOL matches the target architecture's Objective-C ABI. */
#if defined(__arm64__) || defined(__aarch64__)
_Static_assert(sizeof(BOOL) == 1, "arm64 BOOL size");
#define MW_EXPECTED_BOOL_ENC 'B'
#elif defined(__x86_64__)
_Static_assert(sizeof(BOOL) == 1, "x86_64 BOOL size");
#define MW_EXPECTED_BOOL_ENC 'c'
#else
#error "unsupported macOS architecture"
#endif

/* ------------------------------------------------------------------------- 2. SDK constants */

_Static_assert(kCFStringEncodingUTF8 == 0x08000100, "kCFStringEncodingUTF8");
_Static_assert(kCFNumberSInt64Type == 4, "kCFNumberSInt64Type");
_Static_assert(kCFNumberDoubleType == 13, "kCFNumberDoubleType");
_Static_assert(kCFRunLoopRunFinished == 1, "kCFRunLoopRunFinished");

_Static_assert(kCGImageAlphaPremultipliedFirst == 2, "kCGImageAlphaPremultipliedFirst");
_Static_assert(kCGImageAlphaNoneSkipFirst == 6, "kCGImageAlphaNoneSkipFirst");
_Static_assert(kCGBitmapByteOrder32Little == (2u << 12), "kCGBitmapByteOrder32Little");
_Static_assert(kCGInterpolationMedium == 4, "kCGInterpolationMedium");
_Static_assert(kCGInterpolationHigh == 3, "kCGInterpolationHigh");
_Static_assert(kCGEventSourceUserData == 42, "kCGEventSourceUserData");
_Static_assert(kCGEventSourceUnixProcessID == 41, "kCGEventSourceUnixProcessID");
_Static_assert(kCGMouseEventClickState == 1, "kCGMouseEventClickState");
_Static_assert(kCGKeyboardEventKeycode == 9, "kCGKeyboardEventKeycode");
_Static_assert(kCGScrollWheelEventPointDeltaAxis1 == 96, "kCGScrollWheelEventPointDeltaAxis1");
_Static_assert(kCGScrollWheelEventPointDeltaAxis2 == 97, "kCGScrollWheelEventPointDeltaAxis2");
_Static_assert(kCGScrollWheelEventMomentumPhase == 123, "kCGScrollWheelEventMomentumPhase");
_Static_assert(kCGScrollEventUnitPixel == 0, "kCGScrollEventUnitPixel");
_Static_assert(kCGHIDEventTap == 0, "kCGHIDEventTap");
_Static_assert(kCGSessionEventTap == 1, "kCGSessionEventTap");
_Static_assert(kCGHeadInsertEventTap == 0, "kCGHeadInsertEventTap");
_Static_assert(kCGEventTapOptionListenOnly == 1, "kCGEventTapOptionListenOnly");
_Static_assert(kCGEventSourceStateHIDSystemState == 1, "kCGEventSourceStateHIDSystemState");
_Static_assert(kCGWindowListOptionOnScreenOnly == (1u << 0), "kCGWindowListOptionOnScreenOnly");
_Static_assert(kCGWindowListExcludeDesktopElements == (1u << 4), "kCGWindowListExcludeDesktopElements");

_Static_assert(kAXErrorSuccess == 0, "kAXErrorSuccess");
_Static_assert(kAXErrorAPIDisabled == -25211, "kAXErrorAPIDisabled");
_Static_assert(kAXErrorCannotComplete == -25204, "kAXErrorCannotComplete");
_Static_assert(kAXValueCGPointType == 1, "kAXValueCGPointType");
_Static_assert(kAXValueCGSizeType == 2, "kAXValueCGSizeType");
_Static_assert(kAXValueAXErrorType == 5, "kAXValueAXErrorType");

_Static_assert(errSecSuccess == 0, "errSecSuccess");
_Static_assert(errSecItemNotFound == -25300, "errSecItemNotFound");

_Static_assert(kAudioFormatLinearPCM == 0x6C70636D, "kAudioFormatLinearPCM");
_Static_assert(kAudioFormatFlagIsSignedInteger == (1u << 2), "kAudioFormatFlagIsSignedInteger");
_Static_assert(kAudioFormatFlagIsPacked == (1u << 3), "kAudioFormatFlagIsPacked");
_Static_assert(kAudioObjectSystemObject == 1, "kAudioObjectSystemObject");
_Static_assert(kAudioObjectUnknown == 0, "kAudioObjectUnknown");
_Static_assert(kAudioHardwarePropertyDefaultInputDevice == 0x64496E20, "kAudioHardwarePropertyDefaultInputDevice");
_Static_assert(kAudioObjectPropertyScopeGlobal == 0x676C6F62, "kAudioObjectPropertyScopeGlobal");
_Static_assert(kAudioObjectPropertyElementMain == 0, "kAudioObjectPropertyElementMain");

_Static_assert(kCVPixelFormatType_32BGRA == 0x42475241, "kCVPixelFormatType_32BGRA");
_Static_assert(kCVPixelBufferLock_ReadOnly == 1, "kCVPixelBufferLock_ReadOnly");
_Static_assert(kCMTimeFlags_Valid == 1, "kCMTimeFlags_Valid");

_Static_assert(SCStreamOutputTypeScreen == 0, "SCStreamOutputTypeScreen");
_Static_assert(SCFrameStatusComplete == 0, "SCFrameStatusComplete");
_Static_assert(SCFrameStatusIdle == 1, "SCFrameStatusIdle");
_Static_assert(SCFrameStatusStopped == 5, "SCFrameStatusStopped");

_Static_assert(NSWindowStyleMaskBorderless == 0, "NSWindowStyleMaskBorderless");
_Static_assert(NSWindowStyleMaskTitled == (1u << 0), "NSWindowStyleMaskTitled");
_Static_assert(NSWindowStyleMaskClosable == (1u << 1), "NSWindowStyleMaskClosable");
_Static_assert(NSWindowStyleMaskNonactivatingPanel == (1u << 7), "NSWindowStyleMaskNonactivatingPanel");
_Static_assert(NSWindowStyleMaskHUDWindow == (1u << 13), "NSWindowStyleMaskHUDWindow");
_Static_assert(NSWindowCollectionBehaviorCanJoinAllSpaces == (1u << 0), "join_all_spaces");
_Static_assert(NSWindowCollectionBehaviorStationary == (1u << 4), "stationary");
_Static_assert(NSWindowCollectionBehaviorIgnoresCycle == (1u << 6), "ignores_cycle");
_Static_assert(NSWindowCollectionBehaviorFullScreenAuxiliary == (1u << 8), "full_screen_aux");
_Static_assert(NSVisualEffectMaterialHUDWindow == 13, "NSVisualEffectMaterialHUDWindow");
_Static_assert(NSVisualEffectMaterialPopover == 6, "NSVisualEffectMaterialPopover");
_Static_assert(NSVisualEffectBlendingModeBehindWindow == 0, "NSVisualEffectBlendingModeBehindWindow");
_Static_assert(NSVisualEffectStateActive == 1, "NSVisualEffectStateActive");
_Static_assert(NSUTF8StringEncoding == 4, "NSUTF8StringEncoding");
_Static_assert(NSWindowSharingNone == 0, "NSWindowSharingNone");
_Static_assert(NSApplicationActivationPolicyAccessory == 1, "NSApplicationActivationPolicyAccessory");
_Static_assert(NSAccessibilityPriorityHigh == 90, "NSAccessibilityPriorityHigh");

_Static_assert(SMAppServiceStatusNotRegistered == 0, "SMAppServiceStatusNotRegistered");
_Static_assert(SMAppServiceStatusEnabled == 1, "SMAppServiceStatusEnabled");
_Static_assert(SMAppServiceStatusRequiresApproval == 2, "SMAppServiceStatusRequiresApproval");
_Static_assert(SMAppServiceStatusNotFound == 3, "SMAppServiceStatusNotFound");

_Static_assert(AVAuthorizationStatusNotDetermined == 0, "AVAuthorizationStatusNotDetermined");
_Static_assert(AVAuthorizationStatusRestricted == 1, "AVAuthorizationStatusRestricted");
_Static_assert(AVAuthorizationStatusDenied == 2, "AVAuthorizationStatusDenied");
_Static_assert(AVAuthorizationStatusAuthorized == 3, "AVAuthorizationStatusAuthorized");

/* ------------------------------------------------------------------------- 3. Callback signatures */

static void test_ax_cb(AXObserverRef obs, AXUIElementRef el, CFStringRef name, void *refcon) {
    (void)obs; (void)el; (void)name; (void)refcon;
}
static CGEventRef test_tap_cb(CGEventTapProxy proxy, CGEventType ty, CGEventRef ev, void *info) {
    (void)proxy; (void)ty; (void)info; return ev;
}
static void test_aq_cb(void *u, AudioQueueRef q, AudioQueueBufferRef b, const AudioTimeStamp *ts, UInt32 n, const AudioStreamPacketDescription *d) {
    (void)u; (void)q; (void)b; (void)ts; (void)n; (void)d;
}
static void test_sck_sample(void *ctx, const void *stream_id, const mw_sck_frame_t *frame) {
    (void)ctx; (void)stream_id; (void)frame;
}
static uint8_t test_do_cmd(void *control, void *text_view, void *cmd_sel) {
    (void)control; (void)text_view; (void)cmd_sel; return 1;
}

static void check_callback_types(void) {
    AXObserverCallback ax = test_ax_cb;
    CGEventTapCallBack tap = test_tap_cb;
    AudioQueueInputCallback aq = test_aq_cb;
    (void)ax; (void)tap; (void)aq;
}

/* ------------------------------------------------------------------------- 4. Block copy/dispose under ARC */

static int check_block_copy_dispose(void) {
    __weak NSObject *weak_captured = nil;
    int (^copied)(void) = nil;
    @autoreleasepool {
        NSObject *captured = [[NSObject alloc] init];
        weak_captured = captured;
        int (^stack_block)(void) = ^int {
            return captured != nil ? 42 : 0;
        };
        copied = [stack_block copy];
        if (weak_captured == nil) {
            fprintf(stderr, "FAIL: captured object released before block release\n");
            return 1;
        }
    }
    if (copied == nil || copied() != 42) {
        fprintf(stderr, "FAIL: copied block returned wrong value\n");
        return 1;
    }
    copied = nil;
    if (weak_captured != nil) {
        fprintf(stderr, "FAIL: captured object not disposed after block release\n");
        return 1;
    }
    return 0;
}

/* ------------------------------------------------------------------------- 5. Runtime selector & adapter checks */

static int check_selectors_and_encodings(void) {
    if (mw_encode_objc_bool()[0] != MW_EXPECTED_BOOL_ENC) {
        fprintf(stderr, "FAIL: @encode(BOOL) got '%s', expected '%c'\n", mw_encode_objc_bool(), MW_EXPECTED_BOOL_ENC);
        return 1;
    }
    if (strcmp(mw_encode_bool_noarg(), MW_EXPECTED_BOOL_ENC == 'B' ? "B@:" : "c@:") != 0) {
        fprintf(stderr, "FAIL: mw_encode_bool_noarg got '%s'\n", mw_encode_bool_noarg());
        return 1;
    }
    if (strcmp(mw_encode_do_command(), MW_EXPECTED_BOOL_ENC == 'B' ? "B@:@@:" : "c@:@@:") != 0) {
        fprintf(stderr, "FAIL: mw_encode_do_command got '%s'\n", mw_encode_do_command());
        return 1;
    }

    Method order_front = class_getInstanceMethod([NSWindow class], @selector(orderFrontRegardless));
    if (order_front == NULL || method_getNumberOfArguments(order_front) != 2) {
        fprintf(stderr, "FAIL: -[NSWindow orderFrontRegardless] expected 2 ABI args (self,_cmd)\n");
        return 1;
    }
    Method can_key = class_getInstanceMethod([NSPanel class], @selector(canBecomeKeyWindow));
    if (can_key == NULL || method_getNumberOfArguments(can_key) != 2) {
        fprintf(stderr, "FAIL: -[NSPanel canBecomeKeyWindow] expected 2 ABI args\n");
        return 1;
    }
    if (method_getTypeEncoding(can_key)[0] != MW_EXPECTED_BOOL_ENC) {
        fprintf(stderr, "FAIL: -[NSPanel canBecomeKeyWindow] return encoding '%s'\n", method_getTypeEncoding(can_key));
        return 1;
    }
    if (mw_const_ns_bezel_glass() != 16 || mw_const_ns_border_capsule() != 1 || mw_const_ns_glass_style_regular() != 0) {
        fprintf(stderr, "FAIL: macOS 26 glass constant mismatch\n");
        return 1;
    }
    return 0;
}

static int check_adapters(void) {
    mw_sck_handle_t q = mw_sck_queue_create("moonwake.abi.test");
    if (q == NULL) {
        fprintf(stderr, "FAIL: mw_sck_queue_create returned NULL\n");
        return 1;
    }
    mw_sck_release(q);

    mw_sck_handle_t out = mw_sck_output_create(test_sck_sample, NULL);
    if (out == NULL) {
        fprintf(stderr, "FAIL: mw_sck_output_create returned NULL\n");
        return 1;
    }
    if (![(__bridge id)out conformsToProtocol:@protocol(SCStreamOutput)]) {
        fprintf(stderr, "FAIL: MoonwakeSCKOutput does not conform to SCStreamOutput\n");
        mw_sck_release(out);
        return 1;
    }
    mw_sck_release(out);

    void *panel_cls = mw_register_float_panel_class();
    if (panel_cls == NULL) {
        fprintf(stderr, "FAIL: mw_register_float_panel_class returned NULL\n");
        return 1;
    }
    Method m = class_getInstanceMethod((__bridge Class)panel_cls, @selector(canBecomeKeyWindow));
    if (m == NULL || method_getTypeEncoding(m)[0] != MW_EXPECTED_BOOL_ENC) {
        fprintf(stderr, "FAIL: MoonwakeFloatPanel.canBecomeKeyWindow encoding mismatch\n");
        return 1;
    }
    BOOL (*fn)(id, SEL) = (BOOL (*)(id, SEL))method_getImplementation(m);
    if (fn(nil, @selector(canBecomeKeyWindow)) != YES) {
        fprintf(stderr, "FAIL: MoonwakeFloatPanel.canBecomeKeyWindow returned NO\n");
        return 1;
    }

    Class act_cls = objc_allocateClassPair([NSObject class], "MoonwakeAbiActionTest", 0);
    if (act_cls == Nil || !mw_class_add_do_command((__bridge void *)act_cls, test_do_cmd)) {
        fprintf(stderr, "FAIL: mw_class_add_do_command failed\n");
        return 1;
    }
    objc_registerClassPair(act_cls);
    Method dm = class_getInstanceMethod(act_cls, @selector(control:textView:doCommandBySelector:));
    if (dm == NULL || method_getTypeEncoding(dm)[0] != MW_EXPECTED_BOOL_ENC || method_getNumberOfArguments(dm) != 5) {
        fprintf(stderr, "FAIL: control:textView:doCommandBySelector: encoding mismatch\n");
        return 1;
    }

    __weak NSAttributedString *weak_attr = nil;
    @autoreleasepool {
        void *attr_ptr = mw_attributed_string_create("Moonwake ABI", 12, NULL, NULL, NULL);
        if (attr_ptr == NULL) {
            fprintf(stderr, "FAIL: mw_attributed_string_create returned NULL\n");
            return 1;
        }
        NSAttributedString *attr = (__bridge NSAttributedString *)attr_ptr;
        weak_attr = attr;
        if (![[attr string] isEqualToString:@"Moonwake ABI"]) {
            fprintf(stderr, "FAIL: mw_attributed_string_create text mismatch\n");
            return 1;
        }
    }
    if (weak_attr != nil) {
        fprintf(stderr, "FAIL: autoreleased NSAttributedString leaked after pool drain\n");
        return 1;
    }
    return 0;
}

int main(void) {
    // mac_cursor_overlay.zig: level_popup_menu.
    if (NSPopUpMenuWindowLevel != 101) {
        fprintf(stderr, "FAIL: NSPopUpMenuWindowLevel is %ld\n", (long)NSPopUpMenuWindowLevel);
        return 1;
    }
    check_callback_types();
    @autoreleasepool {
        if (check_block_copy_dispose() != 0) return 1;
        if (check_selectors_and_encodings() != 0) return 1;
        if (check_adapters() != 0) return 1;
    }
    printf("macos_abi_test (%s): OK\n",
#if defined(__arm64__) || defined(__aarch64__)
        "arm64"
#else
        "x86_64"
#endif
    );
    return 0;
}
