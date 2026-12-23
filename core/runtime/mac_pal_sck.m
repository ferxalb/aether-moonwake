/* Thin ARC-enabled Objective-C adapter for ScreenCaptureKit (see mac_pal_sck.h).
 * Compiled against the real Apple SDK with `-fobjc-arc -Wall -Wextra -Werror`.
 * All policy, locking, frame buffering and wait timeouts stay in Zig (mac_sck.zig).
 */
#if !__has_feature(objc_arc)
#error "mac_pal_sck.m must be compiled with -fobjc-arc"
#endif

#include "mac_pal_sck.h"

#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <dispatch/dispatch.h>
#import <objc/runtime.h>

#include <stddef.h>
#include <unistd.h>

_Static_assert(sizeof(mw_sck_frame_t) == 48, "mw_sck_frame_t size mismatch");
_Static_assert(offsetof(mw_sck_frame_t, base) == 0, "mw_sck_frame_t.base offset mismatch");
_Static_assert(offsetof(mw_sck_frame_t, width) == 8, "mw_sck_frame_t.width offset mismatch");
_Static_assert(offsetof(mw_sck_frame_t, height) == 16, "mw_sck_frame_t.height offset mismatch");
_Static_assert(offsetof(mw_sck_frame_t, bytes_per_row) == 24, "mw_sck_frame_t.bytes_per_row offset mismatch");
_Static_assert(offsetof(mw_sck_frame_t, pixel_format) == 32, "mw_sck_frame_t.pixel_format offset mismatch");
_Static_assert(offsetof(mw_sck_frame_t, status) == 40, "mw_sck_frame_t.status offset mismatch");
_Static_assert(_Alignof(mw_sck_frame_t) == 8, "mw_sck_frame_t alignment mismatch");

static SCFrameStatus mw_frame_status(CMSampleBufferRef sbuf) {
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sbuf, false);
    if (attachments == NULL || CFArrayGetCount(attachments) < 1) {
        return SCFrameStatusComplete;
    }
    CFDictionaryRef dict = (CFDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
    if (dict == NULL || CFGetTypeID(dict) != CFDictionaryGetTypeID()) {
        return SCFrameStatusComplete;
    }
    CFTypeRef num = CFDictionaryGetValue(dict, (__bridge const void *)SCStreamFrameInfoStatus);
    if (num == NULL || CFGetTypeID(num) != CFNumberGetTypeID()) {
        return SCFrameStatusComplete;
    }
    int64_t raw = SCFrameStatusComplete;
    if (!CFNumberGetValue((CFNumberRef)num, kCFNumberSInt64Type, &raw)) {
        return SCFrameStatusComplete;
    }
    return (SCFrameStatus)raw;
}

@interface MoonwakeSCKOutput : NSObject <SCStreamOutput>
@property (nonatomic, assign) mw_sck_sample_cb cb;
@property (nonatomic, assign) void *ctx;
@end

@implementation MoonwakeSCKOutput

- (void)stream:(SCStream *)stream
    didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
                   ofType:(SCStreamOutputType)type {
    @autoreleasepool {
        if (type != SCStreamOutputTypeScreen || sampleBuffer == NULL || self.cb == NULL) {
            return;
        }
        const SCFrameStatus status = mw_frame_status(sampleBuffer);
        if (status != SCFrameStatusComplete) {
            mw_sck_frame_t frame = {0};
            frame.status = (int64_t)status;
            self.cb(self.ctx, (__bridge const void *)stream, &frame);
            return;
        }
        CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sampleBuffer);
        if (pb == NULL) {
            return;
        }
        const uint32_t fmt = CVPixelBufferGetPixelFormatType(pb);
        if (fmt != kCVPixelFormatType_32BGRA) {
            return;
        }
        if (CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) {
            return;
        }
        const uint8_t *base = (const uint8_t *)CVPixelBufferGetBaseAddress(pb);
        if (base != NULL) {
            mw_sck_frame_t frame = {
                .base = base,
                .width = CVPixelBufferGetWidth(pb),
                .height = CVPixelBufferGetHeight(pb),
                .bytes_per_row = CVPixelBufferGetBytesPerRow(pb),
                .pixel_format = fmt,
                .status = (int64_t)status,
            };
            self.cb(self.ctx, (__bridge const void *)stream, &frame);
        }
        (void)CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    }
}

@end

mw_sck_handle_t mw_sck_queue_create(const char *label) {
    @autoreleasepool {
        dispatch_queue_t q = dispatch_queue_create(label != NULL ? label : "moonwake.sck", DISPATCH_QUEUE_SERIAL);
        if (q == nil) {
            return NULL;
        }
        return (__bridge_retained void *)q;
    }
}

mw_sck_handle_t mw_sck_output_create(mw_sck_sample_cb cb, void *ctx) {
    @autoreleasepool {
        MoonwakeSCKOutput *out = [[MoonwakeSCKOutput alloc] init];
        out.cb = cb;
        out.ctx = ctx;
        return (__bridge_retained void *)out;
    }
}

void mw_sck_release(mw_sck_handle_t obj) {
    if (obj == NULL) {
        return;
    }
    @autoreleasepool {
        id owned = (__bridge_transfer id)obj;
        (void)owned;
    }
}

/* A filter for `display` without the windows of this process or of another instance of the same bundle. */
static SCContentFilter *mw_filter_excluding_self(SCDisplay *display, SCShareableContent *content) {
    /* Looked up at run time: the headless CLI does not link Foundation directly. */
    Class bundle_cls = objc_getClass("NSBundle");
    NSString *bundle = [[bundle_cls mainBundle] bundleIdentifier];
    const pid_t pid = getpid();
    NSMutableArray<SCRunningApplication *> *own = [NSMutableArray array];
    for (SCRunningApplication *app in content.applications) {
        if (app.processID == pid || (bundle != nil && [app.bundleIdentifier isEqualToString:bundle])) {
            [own addObject:app];
        }
    }
    if (own.count == 0) {
        return [[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]];
    }
    return [[SCContentFilter alloc] initWithDisplay:display excludingApplications:own exceptingWindows:@[]];
}

void mw_sck_find_filter(uint32_t display_id, mw_sck_filter_cb cb, void *ctx) {
    if (cb == NULL) {
        return;
    }
    @autoreleasepool {
        [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *content, NSError *error) {
            @autoreleasepool {
                if (error != nil || content == nil) {
                    cb(ctx, NULL, 1);
                    return;
                }
                for (SCDisplay *d in content.displays) {
                    if (d.displayID == display_id) {
                        SCContentFilter *filter = mw_filter_excluding_self(d, content);
                        if (filter == nil) {
                            break;
                        }
                        cb(ctx, (__bridge_retained void *)filter, 0);
                        return;
                    }
                }
                cb(ctx, NULL, 1);
            }
        }];
    }
}

mw_sck_handle_t mw_sck_stream_create(
    mw_sck_handle_t content_filter,
    mw_sck_handle_t output,
    mw_sck_handle_t dispatch_queue,
    uint32_t width,
    uint32_t height,
    uint32_t queue_depth,
    int32_t min_fps) {
    if (content_filter == NULL || output == NULL || dispatch_queue == NULL || width == 0 || height == 0 || min_fps <= 0) {
        return NULL;
    }
    @autoreleasepool {
        id<SCStreamOutput> sc_output = (__bridge id<SCStreamOutput>)output;
        dispatch_queue_t q = (__bridge dispatch_queue_t)dispatch_queue;

        SCContentFilter *filter = (__bridge SCContentFilter *)content_filter;
        SCStreamConfiguration *cfg = [[SCStreamConfiguration alloc] init];
        if (cfg == nil) {
            return NULL;
        }
        cfg.width = width;
        cfg.height = height;
        cfg.pixelFormat = kCVPixelFormatType_32BGRA;
        cfg.showsCursor = NO;
        cfg.queueDepth = (NSInteger)queue_depth;
        cfg.minimumFrameInterval = CMTimeMake(1, min_fps);

        SCStream *stream = [[SCStream alloc] initWithFilter:filter configuration:cfg delegate:nil];
        if (stream == nil) {
            return NULL;
        }
        NSError *error = nil;
        if (![stream addStreamOutput:sc_output type:SCStreamOutputTypeScreen sampleHandlerQueue:q error:&error]) {
            return NULL;
        }
        return (__bridge_retained void *)stream;
    }
}

void mw_sck_stream_start(mw_sck_handle_t stream, mw_sck_error_cb cb, void *ctx) {
    if (stream == NULL) {
        if (cb != NULL) {
            cb(ctx, 1);
        }
        return;
    }
    @autoreleasepool {
        SCStream *sc_stream = (__bridge SCStream *)stream;
        [sc_stream startCaptureWithCompletionHandler:^(NSError *error) {
            @autoreleasepool {
                if (cb != NULL) {
                    cb(ctx, error != nil ? 1 : 0);
                }
            }
        }];
    }
}

void mw_sck_stream_stop_and_release(mw_sck_handle_t stream) {
    if (stream == NULL) {
        return;
    }
    @autoreleasepool {
        SCStream *sc_stream = (__bridge_transfer SCStream *)stream;
        [sc_stream stopCaptureWithCompletionHandler:nil];
    }
}

int mw_sck_stream_matches(mw_sck_handle_t a, const void *b) {
    return (a != NULL && b != NULL && a == b) ? 1 : 0;
}
