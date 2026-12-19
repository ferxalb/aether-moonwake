/*
 * Agent cursor overlay window for X11: a thin shim that uploads pre-rendered frames once and then only
 * switches frames and moves the window. Rendering and frame policy live in Zig (cursor_sprite.zig).
 */
#define _POSIX_C_SOURCE 200809L
#include "linux_pal_x11.h"
#include <X11/Xutil.h>
#include <X11/Xatom.h>
#include <X11/extensions/shape.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Bit 0: a compositing manager and a 32-bit TrueColor visual are present (alpha blending works).
 * *dpi_out: horizontal display density, or 96 when the server reports no physical size. */
int odl_overlay_probe(odl_x11 *c, int *dpi_out) {
    if (dpi_out) *dpi_out = 96;
    if (!c || !c->dpy || !c->overlay_enabled || !c->has_shape) return -1;
    int mm = DisplayWidthMM(c->dpy, c->screen);
    if (dpi_out && mm > 0) *dpi_out = (int)(((long)c->width * 254L) / ((long)mm * 10L));
    char sel[32];
    snprintf(sel, sizeof(sel), "_NET_WM_CM_S%d", c->screen);
    Atom cm = XInternAtom(c->dpy, sel, False);
    XVisualInfo vi;
    int argb = XGetSelectionOwner(c->dpy, cm) != None &&
               XMatchVisualInfo(c->dpy, c->screen, 32, TrueColor, &vi);
    return argb ? 1 : 0;
}

static int mask_shift(unsigned long m) {
    int s = 0;
    if (!m) return 0;
    while (!(m & 1ul)) { m >>= 1; s++; }
    return s;
}

static unsigned long pack_pixel(const Visual *v, uint32_t argb, int alpha) {
    if (alpha) return (unsigned long)argb; /* 32-bit ARGB visuals use the 0xAARRGGBB layout. */
    unsigned long r = (argb >> 16) & 0xffu, g = (argb >> 8) & 0xffu, b = argb & 0xffu;
    unsigned long rm = v->red_mask, gm = v->green_mask, bm = v->blue_mask;
    return (((r * (rm >> mask_shift(rm))) / 255u) << mask_shift(rm)) |
           (((g * (gm >> mask_shift(gm))) / 255u) << mask_shift(gm)) |
           (((b * (bm >> mask_shift(bm))) / 255u) << mask_shift(bm));
}

static int upload_frame(odl_x11 *c, Visual *vis, int depth, int alpha, const uint32_t *px, uint32_t side, Pixmap *out) {
    Pixmap pm = XCreatePixmap(c->dpy, c->overlay_win, side, side, (unsigned int)depth);
    if (!pm) return 0;
    XImage *img = XCreateImage(c->dpy, vis, (unsigned int)depth, ZPixmap, 0, NULL, side, side, 32, 0);
    if (!img) { XFreePixmap(c->dpy, pm); return 0; }
    img->data = (char *)calloc((size_t)img->bytes_per_line, side);
    if (!img->data) { XDestroyImage(img); XFreePixmap(c->dpy, pm); return 0; }
    for (uint32_t y = 0; y < side; y++)
        for (uint32_t x = 0; x < side; x++)
            XPutPixel(img, (int)x, (int)y, pack_pixel(vis, px[(size_t)y * side + x], alpha));
    GC gc = XCreateGC(c->dpy, pm, 0, NULL);
    XPutImage(c->dpy, pm, gc, img, 0, 0, 0, 0, side, side);
    XFreeGC(c->dpy, gc);
    XDestroyImage(img); /* frees img->data */
    *out = pm;
    return 1;
}

static void overlay_destroy_locked(odl_x11 *c) {
    for (uint32_t f = 0; f < ODL_OVERLAY_MAX_FRAMES; f++) {
        if (c->overlay_pix[f]) XFreePixmap(c->dpy, c->overlay_pix[f]);
        if (c->overlay_mask[f]) XFreePixmap(c->dpy, c->overlay_mask[f]);
        c->overlay_pix[f] = 0;
        c->overlay_mask[f] = 0;
    }
    if (c->overlay_win) XDestroyWindow(c->dpy, c->overlay_win);
    if (c->overlay_cmap) XFreeColormap(c->dpy, c->overlay_cmap);
    c->overlay_win = 0;
    c->overlay_cmap = 0;
    c->overlay_frames = 0;
    c->overlay_mapped = 0;
}

/* Create the overlay window and upload `frames` frames of side x side pixels (premultiplied 0xAARRGGBB when
 * `alpha`, else 0xFFRRGGBB) plus one LSB-first bitmap per frame for the window shape. Returns 1 on success;
 * on failure everything is released and no overlay is shown. */
int odl_overlay_load(odl_x11 *c, const uint32_t *pixels, const uint8_t *masks, uint32_t side, uint32_t frames,
                     int32_t hot, int alpha) {
    if (!c || !c->dpy || !c->overlay_enabled || !c->has_shape || !pixels || !masks) return 0;
    if (side == 0 || side > ODL_OVERLAY_MAX_SIDE || frames == 0 || frames > ODL_OVERLAY_MAX_FRAMES) return 0;
    if (hot < 0 || (uint32_t)hot >= side) return 0;
    pthread_mutex_lock(&c->overlay_mu);
    overlay_destroy_locked(c);
    Visual *vis = DefaultVisual(c->dpy, c->screen);
    int depth = DefaultDepth(c->dpy, c->screen);
    XSetWindowAttributes swa;
    memset(&swa, 0, sizeof(swa));
    swa.override_redirect = True;
    unsigned long mask = CWOverrideRedirect | CWBackPixel | CWBorderPixel;
    if (alpha) {
        XVisualInfo vi;
        if (!XMatchVisualInfo(c->dpy, c->screen, 32, TrueColor, &vi)) { pthread_mutex_unlock(&c->overlay_mu); return 0; }
        vis = vi.visual;
        depth = 32;
        c->overlay_cmap = XCreateColormap(c->dpy, c->root, vis, AllocNone);
        swa.colormap = c->overlay_cmap;
        mask |= CWColormap;
    }
    if (depth < 15) { pthread_mutex_unlock(&c->overlay_mu); return 0; } /* palette displays cannot show the sprite faithfully */
    c->overlay_win = XCreateWindow(c->dpy, c->root, -(int)side, -(int)side, side, side, 0, depth, InputOutput,
                                   vis, mask, &swa);
    if (!c->overlay_win) { overlay_destroy_locked(c); pthread_mutex_unlock(&c->overlay_mu); return 0; }
    XStoreName(c->dpy, c->overlay_win, "moonwake-cursor");
    XShapeCombineRectangles(c->dpy, c->overlay_win, ShapeInput, 0, 0, NULL, 0, ShapeSet, 0);
    size_t mstride = ((size_t)side + 7u) / 8u;
    for (uint32_t f = 0; f < frames; f++) {
        if (!upload_frame(c, vis, depth, alpha, pixels + (size_t)f * side * side, side, &c->overlay_pix[f])) {
            overlay_destroy_locked(c);
            pthread_mutex_unlock(&c->overlay_mu);
            return 0;
        }
        c->overlay_mask[f] = XCreateBitmapFromData(c->dpy, c->overlay_win,
                                                   (const char *)(masks + (size_t)f * mstride * side), side, side);
        if (!c->overlay_mask[f]) { overlay_destroy_locked(c); pthread_mutex_unlock(&c->overlay_mu); return 0; }
        c->overlay_frames = f + 1;
    }
    c->overlay_frame = UINT32_MAX;
    c->overlay_hot = hot;
    XFlush(c->dpy);
    pthread_mutex_unlock(&c->overlay_mu);
    return 1;
}

/* Show frame `frame` with its hotspot at display point (x, y), or hide the overlay. Moves and restacks in one
 * request, and re-uploads nothing: the server repaints from the frame pixmap on every expose. */
void odl_overlay_show(odl_x11 *c, int visible, int32_t x, int32_t y, uint32_t frame) {
    if (!c || !c->dpy) return;
    pthread_mutex_lock(&c->overlay_mu);
    if (!c->overlay_win || c->overlay_frames == 0) { pthread_mutex_unlock(&c->overlay_mu); return; }
    if (!visible) {
        if (c->overlay_mapped) {
            XUnmapWindow(c->dpy, c->overlay_win);
            c->overlay_mapped = 0;
            XFlush(c->dpy);
        }
        pthread_mutex_unlock(&c->overlay_mu);
        return;
    }
    if (frame >= c->overlay_frames) frame = 0;
    int dirty = 0;
    if (frame != c->overlay_frame) {
        XSetWindowBackgroundPixmap(c->dpy, c->overlay_win, c->overlay_pix[frame]);
        XShapeCombineMask(c->dpy, c->overlay_win, ShapeBounding, 0, 0, c->overlay_mask[frame], ShapeSet);
        if (c->overlay_mapped) XClearWindow(c->dpy, c->overlay_win);
        c->overlay_frame = frame;
        dirty = 1;
    }
    int32_t wx = x - c->overlay_hot, wy = y - c->overlay_hot;
    if (!c->overlay_mapped || wx != c->overlay_x || wy != c->overlay_y || dirty) {
        XWindowChanges wc;
        memset(&wc, 0, sizeof(wc));
        wc.x = wx;
        wc.y = wy;
        wc.stack_mode = Above;
        XConfigureWindow(c->dpy, c->overlay_win, CWX | CWY | CWStackMode, &wc);
        c->overlay_x = wx;
        c->overlay_y = wy;
        dirty = 1;
    }
    if (!c->overlay_mapped) {
        XMapWindow(c->dpy, c->overlay_win);
        c->overlay_mapped = 1;
    }
    if (dirty) XFlush(c->dpy);
    pthread_mutex_unlock(&c->overlay_mu);
}

void odl_overlay_destroy(odl_x11 *c) {
    if (!c || !c->dpy) return;
    pthread_mutex_lock(&c->overlay_mu);
    overlay_destroy_locked(c);
    pthread_mutex_unlock(&c->overlay_mu);
}
