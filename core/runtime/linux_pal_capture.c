/*
 * X11 screen, region and window capture into caller-owned BGRA buffers.
 * Compiled only into the Linux runtime (never part of sans-I/O libmoonwake_core.a).
 */
#include "linux_pal_internal.h"
#include <X11/Xutil.h>
#include <X11/extensions/Xcomposite.h>
#include <string.h>

/* Nearest-neighbor BGRA extraction: memcpy fast path for 32-bit LSB TrueColor images, XGetPixel otherwise. */
static void blit_ximage_scaled_bgra(XImage *img, uint8_t *dst, uint32_t dst_w, uint32_t dst_h) {
    if (!img || !img->data || img->width <= 0 || img->height <= 0 || img->bytes_per_line <= 0) return;
    uint32_t sw = (uint32_t)img->width;
    uint32_t sh = (uint32_t)img->height;
    int fast32 = (img->bits_per_pixel == 32 && img->byte_order == LSBFirst &&
                  img->blue_mask == 0xFF && img->green_mask == 0xFF00 && img->red_mask == 0xFF0000);
    if (fast32 && sw == dst_w && sh == dst_h) {
        for (uint32_t y = 0; y < dst_h; y++) {
            const uint8_t *src = (const uint8_t *)img->data + (size_t)y * (size_t)img->bytes_per_line;
            uint8_t *row = dst + (size_t)y * dst_w * 4;
            memcpy(row, src, (size_t)dst_w * 4);
            for (uint32_t x = 0; x < dst_w; x++) row[(size_t)x * 4 + 3] = 0xFF;
        }
        return;
    }
    for (uint32_t y = 0; y < dst_h; y++) {
        uint32_t sy = (uint32_t)(((uint64_t)y * sh) / dst_h);
        uint8_t *row = dst + (size_t)y * dst_w * 4;
        if (fast32) {
            const uint8_t *srow = (const uint8_t *)img->data + (size_t)sy * (size_t)img->bytes_per_line;
            for (uint32_t x = 0; x < dst_w; x++) {
                uint32_t sx = (uint32_t)(((uint64_t)x * sw) / dst_w);
                const uint8_t *sp = srow + (size_t)sx * 4;
                row[(size_t)x * 4 + 0] = sp[0];
                row[(size_t)x * 4 + 1] = sp[1];
                row[(size_t)x * 4 + 2] = sp[2];
                row[(size_t)x * 4 + 3] = 0xFF;
            }
        } else {
            for (uint32_t x = 0; x < dst_w; x++) {
                uint32_t sx = (uint32_t)(((uint64_t)x * sw) / dst_w);
                unsigned long px = XGetPixel(img, (int)sx, (int)sy);
                row[(size_t)x * 4 + 0] = (uint8_t)(px & 0xFF);
                row[(size_t)x * 4 + 1] = (uint8_t)((px >> 8) & 0xFF);
                row[(size_t)x * 4 + 2] = (uint8_t)((px >> 16) & 0xFF);
                row[(size_t)x * 4 + 3] = 0xFF;
            }
        }
    }
}

/* Capture display (scaled nearest-neighbor to model_w x model_h BGRA).
 * Excludes agent overlay window from perception by temporarily unmapping during root grab. */
int odl_capture_bgra(odl_x11 *c, uint8_t *dst, uint32_t model_w, uint32_t model_h) {
    if (!c || !c->dpy || !dst || model_w == 0 || model_h == 0) return 0;
    pthread_mutex_lock(&c->overlay_mu);
    int was_mapped = c->overlay_mapped;
    if (was_mapped && c->overlay_win) {
        XUnmapWindow(c->dpy, c->overlay_win);
        XSync(c->dpy, False);
    }
    XImage *img = XGetImage(c->dpy, c->root, 0, 0, (unsigned int)c->width, (unsigned int)c->height, AllPlanes, ZPixmap);
    if (was_mapped && c->overlay_win) {
        XMapRaised(c->dpy, c->overlay_win);
        XFlush(c->dpy);
    }
    pthread_mutex_unlock(&c->overlay_mu);
    if (!img) return 0;
    blit_ximage_scaled_bgra(img, dst, model_w, model_h);
    XDestroyImage(img);
    return 1;
}

/* Targeted screen region capture into a caller-owned BGRA buffer (no full-screen grab). */
int odl_capture_region_bgra(odl_x11 *c, int32_t rx, int32_t ry, int32_t rw, int32_t rh, uint8_t *dst, uint32_t dst_w, uint32_t dst_h) {
    if (!c || !c->dpy || !dst || dst_w == 0 || dst_h == 0) return 0;
    if (!odl_clip_rect(&rx, &ry, &rw, &rh, c->width, c->height)) return 0;
    XImage *img = XGetImage(c->dpy, c->root, rx, ry, (unsigned int)rw, (unsigned int)rh, AllPlanes, ZPixmap);
    if (!img) return 0;
    blit_ximage_scaled_bgra(img, dst, dst_w, dst_h);
    XDestroyImage(img);
    return 1;
}

/* Window-specific capture via XComposite (offscreen pixmap when supported) with root-clip fallback. */
int odl_capture_window_bgra(odl_x11 *c, uint64_t win_id, uint8_t *dst, uint32_t max_w, uint32_t max_h, uint32_t *out_w, uint32_t *out_h) {
    if (!c || !c->dpy || !win_id || !dst || max_w == 0 || max_h == 0) return 0;
    Window w = (Window)win_id;
    XWindowAttributes attr;
    if (!XGetWindowAttributes(c->dpy, w, &attr) || attr.map_state != IsViewable || attr.width <= 0 || attr.height <= 0) {
        return 0;
    }
    uint32_t tw = (uint32_t)attr.width;
    uint32_t th = (uint32_t)attr.height;
    if (tw > max_w) {
        th = (uint32_t)((uint64_t)th * max_w / tw);
        tw = max_w;
    }
    if (th > max_h) {
        tw = (uint32_t)((uint64_t)tw * max_h / th);
        th = max_h;
    }
    if (tw == 0) tw = 1;
    if (th == 0) th = 1;

    XImage *img = NULL;
    if (c->has_composite) {
        XCompositeRedirectWindow(c->dpy, w, CompositeRedirectAutomatic);
        XSync(c->dpy, False);
        Pixmap pm = XCompositeNameWindowPixmap(c->dpy, w);
        if (pm != None) {
            img = XGetImage(c->dpy, pm, 0, 0, (unsigned int)attr.width, (unsigned int)attr.height, AllPlanes, ZPixmap);
            XFreePixmap(c->dpy, pm);
        }
    }
    if (!img) {
        Window child = None;
        int rx = 0, ry = 0;
        if (!XTranslateCoordinates(c->dpy, w, c->root, 0, 0, &rx, &ry, &child)) return 0;
        int32_t cx = rx, cy = ry, cw = attr.width, ch = attr.height;
        if (!odl_clip_rect(&cx, &cy, &cw, &ch, c->width, c->height)) return 0;
        img = XGetImage(c->dpy, c->root, cx, cy, (unsigned int)cw, (unsigned int)ch, AllPlanes, ZPixmap);
    }
    if (!img) return 0;
    blit_ximage_scaled_bgra(img, dst, tw, th);
    XDestroyImage(img);
    *out_w = tw;
    *out_h = th;
    return 1;
}
