/* Thin C11 interface over the SDK-compiled ScreenCaptureKit Objective-C adapter (mac_pal_sck.m).
 *
 * Ownership contract:
 * - Every non-NULL `mw_sck_handle_t` returned from a `*_create` function or delivered to `mw_sck_display_cb`
 *   is retained by the Objective-C adapter (`__bridge_retained`) and owned by the caller, which MUST release it
 *   exactly once with `mw_sck_release` (or `mw_sck_stream_stop_and_release` for a stream).
 * - Borrowed pointers (`stream` and `frame->base` in `mw_sck_sample_cb`) are valid ONLY for the duration of the
 *   synchronous callback invocation. Callers must copy pixel bytes before returning and never retain them.
 * - No Objective-C types or exceptions cross this boundary.
 */
#ifndef MOONWAKE_MAC_PAL_SCK_H
#define MOONWAKE_MAC_PAL_SCK_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void *mw_sck_handle_t;

/* Flat snapshot of one locked ScreenCaptureKit video sample, valid only during `mw_sck_sample_cb`. */
typedef struct mw_sck_frame {
    const uint8_t *base;      /* NULL for non-complete frames (e.g. SCFrameStatusIdle) */
    size_t width;             /* pixel buffer width */
    size_t height;            /* pixel buffer height */
    size_t bytes_per_row;     /* row stride in bytes */
    uint32_t pixel_format;    /* FourCC, e.g. kCVPixelFormatType_32BGRA */
    int32_t _pad0;
    int64_t status;           /* SCFrameStatus raw value */
} mw_sck_frame_t;

/* Invoked on the adapter's serial dispatch queue while the underlying CVPixelBuffer is locked read-only. */
typedef void (*mw_sck_sample_cb)(void *ctx, const void *stream_id, const mw_sck_frame_t *frame);

/* Invoked asynchronously on completion of `mw_sck_find_filter`.
 * Ownership: if `failed == 0` and `filter != NULL`, the callback owns `filter` and must call `mw_sck_release`. */
typedef void (*mw_sck_filter_cb)(void *ctx, mw_sck_handle_t filter, int failed);

/* Invoked asynchronously on completion of `mw_sck_stream_start`. */
typedef void (*mw_sck_error_cb)(void *ctx, int failed);

/* Creates a serial dispatch queue owned by the caller (released with `mw_sck_release`). */
mw_sck_handle_t mw_sck_queue_create(const char *label);

/* Creates an SCStreamOutput delegate forwarding screen samples to `cb(ctx, ...)`. */
mw_sck_handle_t mw_sck_output_create(mw_sck_sample_cb cb, void *ctx);

/* Releases any retained handle returned by this adapter (no-op for NULL). */
void mw_sck_release(mw_sck_handle_t obj);

/* Fetches shareable content and invokes `cb` with a retained SCContentFilter for the display `display_id` that
 * leaves out this application's own windows, or `failed = 1`. NSWindowSharingNone alone does not exclude them. */
void mw_sck_find_filter(uint32_t display_id, mw_sck_filter_cb cb, void *ctx);

/* Creates and configures an SCStream and attaches `output` on `dispatch_queue`.
 * Returns a retained stream handle on success, or NULL on failure. Does not consume `content_filter`, `output` or `queue`. */
mw_sck_handle_t mw_sck_stream_create(
    mw_sck_handle_t content_filter,
    mw_sck_handle_t output,
    mw_sck_handle_t dispatch_queue,
    uint32_t width,
    uint32_t height,
    uint32_t queue_depth,
    int32_t min_fps);

/* Starts capture asynchronously and invokes `cb(ctx, failed)` upon completion. */
void mw_sck_stream_start(mw_sck_handle_t stream, mw_sck_error_cb cb, void *ctx);

/* Requests asynchronous stop (does not wait) and releases the caller's stream handle. Safe for NULL. */
void mw_sck_stream_stop_and_release(mw_sck_handle_t stream);

/* Compares a retained stream handle against a borrowed `stream_id` pointer without touching refcounts. */
int mw_sck_stream_matches(mw_sck_handle_t a, const void *b);

#ifdef __cplusplus
}
#endif

#endif
