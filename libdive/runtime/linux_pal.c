/*
 * Linux X11 + XDamage + XComposite + XTest + XShape + AT-SPI 2 + D-Bus Portal platform interop layer.
 * Compiled only into the Linux runtime (never part of sans-I/O libdive.a).
 */
#define _POSIX_C_SOURCE 200809L
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/Xatom.h>
#include <X11/keysym.h>
#include <X11/extensions/XTest.h>
#include <X11/extensions/Xdamage.h>
#include <X11/extensions/Xfixes.h>
#include <X11/extensions/Xcomposite.h>
#include <X11/extensions/shape.h>
#include <atspi/atspi.h>
#include <dbus/dbus.h>
#include <glib.h>
#include <zlib.h>
#include <poll.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <unistd.h>
#include <time.h>

typedef struct {
    Display *dpy;
    int screen;
    Window root;
    int width;
    int height;
    Atom atom_active_window;
    Atom atom_wm_pid;
    Atom atom_client_list;
    Atom atom_client_list_stacking;
    Atom atom_wm_name;
    Atom atom_utf8_string;
    int has_composite;
    int has_damage;
    int has_xtest;
    int has_shape;
    /* Optional visual cursor overlay window (excluded from capture, input passthrough). */
    Window overlay_win;
    GC overlay_gc;
    int overlay_mapped;
    int overlay_enabled;
    int overlay_x;
    int overlay_y;
    int overlay_w;
    int overlay_h;
} odl_x11;

typedef struct {
    int32_t x, y, w, h;
} odl_rect;

typedef struct {
    uint64_t window_id;
    int32_t pid;
    uint32_t flags; /* bit 0 visible, bit 3 closed */
    int32_t x, y, w, h;
    uint16_t z;
    uint8_t title_len;
    uint8_t app_len;
    char title[128];
    char app[64];
} odl_win_info;

typedef struct {
    uint64_t id;
    uint64_t parent;
    uint32_t role;
    uint32_t flags;
    int32_t x, y, w, h;
    char label[64];
    uint8_t label_len;
    char value[96];
    uint8_t value_len;
    uint8_t actionable;
    uint8_t win_idx;
} odl_ax_node;

typedef struct {
    uint64_t window_id;
    int32_t pid;
    int32_t x, y, w, h;
    uint32_t node_start;
    uint32_t node_count;
    uint8_t active;
    uint8_t app_len;
    uint8_t title_len;
    char app[64];
    char title[128];
} odl_ax_win;

typedef struct {
    uint32_t session_type; /* 0=headless, 1=x11, 2=xwayland, 3=wayland */
    uint8_t x11_available;
    uint8_t xdamage;
    uint8_t xcomposite;
    uint8_t xtest;
    uint8_t xshape;
    uint8_t atspi_bus;
    uint8_t atspi_events;
    uint8_t portal_desktop;
    uint8_t portal_screencast;
    uint8_t portal_remote_desktop;
    uint8_t portal_screenshot;
    uint8_t pipewire_runtime;
} odl_caps;

/* Matches mac.Role and elements.zig role codes */
enum {
    ODL_ROLE_OTHER = 0,
    ODL_ROLE_WINDOW = 1,
    ODL_ROLE_BUTTON = 2,
    ODL_ROLE_TEXT_FIELD = 3,
    ODL_ROLE_TEXT_AREA = 4,
    ODL_ROLE_STATIC_TEXT = 5,
    ODL_ROLE_CHECKBOX = 6,
    ODL_ROLE_RADIO = 7,
    ODL_ROLE_POPUP = 8,
    ODL_ROLE_MENU_ITEM = 9,
    ODL_ROLE_LINK = 10,
    ODL_ROLE_SCROLL_AREA = 11,
    ODL_ROLE_GROUP = 12,
    ODL_ROLE_TAB = 13,
    ODL_ROLE_SECURE_FIELD = 14,
    ODL_ROLE_LIST_ITEM = 15,
    ODL_ROLE_CELL = 16,
    ODL_ROLE_SLIDER = 17,
    ODL_ROLE_SPIN_BUTTON = 18,
    ODL_ROLE_MENU = 19,
    ODL_ROLE_TOOLBAR = 20,
    ODL_ROLE_IMAGE = 21,
    ODL_ROLE_TREE_ITEM = 22,
    ODL_ROLE_DIALOG = 23
};

enum {
    ODL_AX_AUTHORITATIVE = 1u << 0,
    ODL_AX_SECURE = 1u << 1,
    ODL_AX_FOCUSED = 1u << 2,
    ODL_AX_ENABLED = 1u << 3,
    ODL_AX_SHOWING = 1u << 4,
    ODL_AX_CHECKED = 1u << 5,
    ODL_AX_SELECTED = 1u << 6,
    ODL_AX_EXPANDED = 1u << 7,
    ODL_AX_EDITABLE = 1u << 8,
    ODL_AX_HAS_ACTION = 1u << 9,
    ODL_AX_FOCUSABLE = 1u << 10,
    ODL_AX_MODAL = 1u << 11
};

static int x11_err_handler(Display *d, XErrorEvent *e) {
    (void)d;
    (void)e;
    return 0;
}

static void copy_trunc(char *dst, uint8_t *dst_len, size_t cap, const char *src) {
    if (!src) { *dst_len = 0; return; }
    size_t n = strlen(src);
    if (n > cap) n = cap;
    memcpy(dst, src, n);
    *dst_len = (uint8_t)n;
}

odl_x11 *odl_x11_open(int enable_overlay) {
    XInitThreads();
    XSetErrorHandler(x11_err_handler);
    Display *dpy = XOpenDisplay(NULL);
    if (!dpy) return NULL;
    odl_x11 *c = (odl_x11 *)calloc(1, sizeof(odl_x11));
    if (!c) { XCloseDisplay(dpy); return NULL; }
    c->dpy = dpy;
    c->screen = DefaultScreen(dpy);
    c->root = RootWindow(dpy, c->screen);
    c->width = DisplayWidth(dpy, c->screen);
    c->height = DisplayHeight(dpy, c->screen);
    c->atom_active_window = XInternAtom(dpy, "_NET_ACTIVE_WINDOW", False);
    c->atom_wm_pid = XInternAtom(dpy, "_NET_WM_PID", False);
    c->atom_client_list = XInternAtom(dpy, "_NET_CLIENT_LIST", False);
    c->atom_client_list_stacking = XInternAtom(dpy, "_NET_CLIENT_LIST_STACKING", False);
    c->atom_wm_name = XInternAtom(dpy, "_NET_WM_NAME", False);
    c->atom_utf8_string = XInternAtom(dpy, "UTF8_STRING", False);

    int ev_base = 0, err_base = 0, maj = 0, min = 0;
    c->has_damage = XDamageQueryExtension(dpy, &ev_base, &err_base) ? 1 : 0;
    c->has_composite = XCompositeQueryExtension(dpy, &ev_base, &err_base) ? 1 : 0;
    c->has_xtest = XTestQueryExtension(dpy, &ev_base, &err_base, &maj, &min) ? 1 : 0;
    c->has_shape = XShapeQueryExtension(dpy, &ev_base, &err_base) ? 1 : 0;

    c->overlay_enabled = enable_overlay;
    if (enable_overlay) {
        XSetWindowAttributes swa;
        memset(&swa, 0, sizeof(swa));
        swa.override_redirect = True;
        swa.save_under = True;
        swa.background_pixel = BlackPixel(dpy, c->screen);
        swa.border_pixel = WhitePixel(dpy, c->screen);
        c->overlay_w = 24;
        c->overlay_h = 24;
        c->overlay_win = XCreateWindow(
            dpy, c->root, -100, -100, c->overlay_w, c->overlay_h, 0,
            CopyFromParent, InputOutput, CopyFromParent,
            CWOverrideRedirect | CWSaveUnder | CWBackPixel | CWBorderPixel, &swa
        );
        if (c->has_shape) {
            XShapeCombineRectangles(dpy, c->overlay_win, ShapeInput, 0, 0, NULL, 0, ShapeSet, 0);
        }
        c->overlay_gc = XCreateGC(dpy, c->overlay_win, 0, NULL);
        XFlush(dpy);
    }
    return c;
}

void odl_x11_close(odl_x11 *c) {
    if (!c) return;
    if (c->dpy) {
        if (c->overlay_win) XDestroyWindow(c->dpy, c->overlay_win);
        if (c->overlay_gc) XFreeGC(c->dpy, c->overlay_gc);
        XCloseDisplay(c->dpy);
    }
    free(c);
}

void odl_x11_display_size(const odl_x11 *c, uint32_t *w, uint32_t *h) {
    if (!c) { *w = 1280; *h = 720; return; }
    *w = (uint32_t)c->width;
    *h = (uint32_t)c->height;
}

/* Draw distinctive dark pointer with white outline and click feedback into overlay window. */
void odl_overlay_update(odl_x11 *c, int visible, int x, int y, int click_pulse) {
    if (!c || !c->dpy || !c->overlay_enabled || !c->overlay_win) return;
    if (!visible) {
        if (c->overlay_mapped) {
            XUnmapWindow(c->dpy, c->overlay_win);
            c->overlay_mapped = 0;
            XFlush(c->dpy);
        }
        return;
    }
    XMoveWindow(c->dpy, c->overlay_win, x, y);
    if (!c->overlay_mapped) {
        XMapRaised(c->dpy, c->overlay_win);
        c->overlay_mapped = 1;
    } else {
        XRaiseWindow(c->dpy, c->overlay_win);
    }
    XPoint arrow_outer[7] = {
        {0, 0}, {0, 19}, {5, 14}, {9, 22}, {12, 20}, {8, 12}, {15, 12}
    };
    XPoint arrow_inner[7] = {
        {2, 3}, {2, 15}, {5, 12}, {9, 19}, {10, 18}, {6, 10}, {12, 10}
    };
    XSetForeground(c->dpy, c->overlay_gc, WhitePixel(c->dpy, c->screen));
    XFillPolygon(c->dpy, c->overlay_win, c->overlay_gc, arrow_outer, 7, Nonconvex, CoordModeOrigin);
    XSetForeground(c->dpy, c->overlay_gc, BlackPixel(c->dpy, c->screen));
    XFillPolygon(c->dpy, c->overlay_win, c->overlay_gc, arrow_inner, 7, Nonconvex, CoordModeOrigin);
    if (click_pulse > 0) {
        int r = 4 + (int)((10000 - click_pulse) / 1400);
        XSetForeground(c->dpy, c->overlay_gc, WhitePixel(c->dpy, c->screen));
        XDrawArc(c->dpy, c->overlay_win, c->overlay_gc, 0, 0, (unsigned int)(r * 2), (unsigned int)(r * 2), 0, 360 * 64);
    }
    c->overlay_x = x;
    c->overlay_y = y;
    XFlush(c->dpy);
}

/* Fast BGRA extraction helper for standard 24/32-bit TrueColor XImages, with XGetPixel fallback. */
static void blit_ximage_scaled_bgra(XImage *img, uint8_t *dst, uint32_t dst_w, uint32_t dst_h) {
    uint32_t sw = (uint32_t)img->width;
    uint32_t sh = (uint32_t)img->height;
    int fast32 = (img->bits_per_pixel == 32 && img->byte_order == LSBFirst &&
                  img->blue_mask == 0xFF && img->green_mask == 0xFF00 && img->red_mask == 0xFF0000);
    if (fast32 && sw == dst_w && sh == dst_h) {
        for (uint32_t y = 0; y < dst_h; y++) {
            const uint8_t *src = (const uint8_t *)img->data + (size_t)y * (size_t)img->bytes_per_line;
            uint8_t *row = dst + (size_t)y * dst_w * 4;
            memcpy(row, src, (size_t)dst_w * 4);
            for (uint32_t x = 0; x < dst_w; x++) row[x * 4 + 3] = 0xFF;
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
                const uint8_t *sp = srow + sx * 4;
                row[x * 4 + 0] = sp[0];
                row[x * 4 + 1] = sp[1];
                row[x * 4 + 2] = sp[2];
                row[x * 4 + 3] = 0xFF;
            }
        } else {
            for (uint32_t x = 0; x < dst_w; x++) {
                uint32_t sx = (uint32_t)(((uint64_t)x * sw) / dst_w);
                unsigned long px = XGetPixel(img, (int)sx, (int)sy);
                row[x * 4 + 0] = (uint8_t)(px & 0xFF);
                row[x * 4 + 1] = (uint8_t)((px >> 8) & 0xFF);
                row[x * 4 + 2] = (uint8_t)((px >> 16) & 0xFF);
                row[x * 4 + 3] = 0xFF;
            }
        }
    }
}

/* Capture display (scaled nearest-neighbor to model_w x model_h BGRA).
 * Excludes agent overlay window from perception by temporarily unmapping during root grab. */
int odl_capture_bgra(odl_x11 *c, uint8_t *dst, uint32_t model_w, uint32_t model_h) {
    if (!c || !c->dpy || !dst || model_w == 0 || model_h == 0) return 0;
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
    if (!img) return 0;
    blit_ximage_scaled_bgra(img, dst, model_w, model_h);
    XDestroyImage(img);
    return 1;
}

/* Targeted screen region capture into a caller-owned BGRA buffer (no full-screen grab). */
int odl_capture_region_bgra(odl_x11 *c, int32_t rx, int32_t ry, int32_t rw, int32_t rh, uint8_t *dst, uint32_t dst_w, uint32_t dst_h) {
    if (!c || !c->dpy || !dst || rw <= 0 || rh <= 0 || dst_w == 0 || dst_h == 0) return 0;
    if (rx < 0) { rw += rx; rx = 0; }
    if (ry < 0) { rh += ry; ry = 0; }
    if (rx + rw > c->width) rw = c->width - rx;
    if (ry + rh > c->height) rh = c->height - ry;
    if (rw <= 0 || rh <= 0) return 0;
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
        int rw = attr.width, rh = attr.height;
        if (rx < 0) { rw += rx; rx = 0; }
        if (ry < 0) { rh += ry; ry = 0; }
        if (rx + rw > c->width) rw = c->width - rx;
        if (ry + rh > c->height) rh = c->height - ry;
        if (rw <= 0 || rh <= 0) return 0;
        img = XGetImage(c->dpy, c->root, rx, ry, (unsigned int)rw, (unsigned int)rh, AllPlanes, ZPixmap);
    }
    if (!img) return 0;
    blit_ximage_scaled_bgra(img, dst, tw, th);
    XDestroyImage(img);
    *out_w = tw;
    *out_h = th;
    return 1;
}

/* ---- Real zlib-compressed PNG encoder with Sub filter (caller-provided reusable buffers) ---- */

static void put_be32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v >> 24);
    p[1] = (uint8_t)(v >> 16);
    p[2] = (uint8_t)(v >> 8);
    p[3] = (uint8_t)(v & 0xFF);
}

static size_t png_write_chunk(uint8_t *out, size_t cap, size_t pos, const char tag[4], const uint8_t *data, size_t len) {
    if (pos + 12 + len > cap) return 0;
    put_be32(out + pos, (uint32_t)len);
    pos += 4;
    size_t crc_start = pos;
    memcpy(out + pos, tag, 4);
    pos += 4;
    if (len > 0) {
        memcpy(out + pos, data, len);
        pos += len;
    }
    uLong c = crc32(0L, Z_NULL, 0);
    c = crc32(c, out + crc_start, (uInt)(4 + len));
    put_be32(out + pos, (uint32_t)c);
    pos += 4;
    return pos;
}

/* Encodes BGRA region (rw x rh at stride) as zlib-compressed RGB PNG with Sub filter.
 * Uses `scratch` (needs at least (1 + rw * 3) * rh bytes) for filtered scanlines. Returns PNG length or 0. */
size_t odl_encode_png_bgra(
    const uint8_t *bgra,
    uint32_t stride,
    uint32_t rw,
    uint32_t rh,
    uint8_t *scratch,
    size_t scratch_cap,
    uint8_t *out,
    size_t out_cap
) {
    if (!bgra || !scratch || !out || rw == 0 || rh == 0 || out_cap < 128) return 0;
    size_t row_bytes = 1 + (size_t)rw * 3;
    size_t raw_len = row_bytes * (size_t)rh;
    if (raw_len > scratch_cap) return 0;

    /* Apply PNG Sub filter (type 1): UI screenshots compress 10x-40x smaller with zlib level 3. */
    for (uint32_t y = 0; y < rh; y++) {
        const uint8_t *src = bgra + (size_t)y * stride;
        uint8_t *dst = scratch + (size_t)y * row_bytes;
        dst[0] = 1; /* Sub filter */
        uint8_t pr = 0, pg = 0, pb = 0;
        for (uint32_t x = 0; x < rw; x++) {
            uint8_t b = src[x * 4 + 0];
            uint8_t g = src[x * 4 + 1];
            uint8_t r = src[x * 4 + 2];
            dst[1 + x * 3 + 0] = (uint8_t)(r - pr);
            dst[1 + x * 3 + 1] = (uint8_t)(g - pg);
            dst[1 + x * 3 + 2] = (uint8_t)(b - pb);
            pr = r; pg = g; pb = b;
        }
    }

    static const uint8_t sig[8] = {0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n'};
    memcpy(out, sig, 8);
    size_t pos = 8;

    uint8_t ihdr[13];
    put_be32(ihdr + 0, rw);
    put_be32(ihdr + 4, rh);
    ihdr[8] = 8;  /* bit depth */
    ihdr[9] = 2;  /* RGB */
    ihdr[10] = 0; /* deflate */
    ihdr[11] = 0; /* adaptive filter */
    ihdr[12] = 0; /* non-interlaced */
    pos = png_write_chunk(out, out_cap, pos, "IHDR", ihdr, 13);
    if (pos == 0) return 0;

    /* Compress directly into IDAT payload space inside `out` (zero extra allocation). */
    if (pos + 24 >= out_cap) return 0;
    uLongf zlen = (uLongf)(out_cap - pos - 24);
    int zrc = compress2(out + pos + 8, &zlen, scratch, (uLong)raw_len, 3);
    if (zrc != Z_OK) return 0;

    put_be32(out + pos, (uint32_t)zlen);
    memcpy(out + pos + 4, "IDAT", 4);
    uLong c = crc32(0L, Z_NULL, 0);
    c = crc32(c, out + pos + 4, (uInt)(4 + zlen));
    put_be32(out + pos + 8 + zlen, (uint32_t)c);
    pos += 12 + (size_t)zlen;

    pos = png_write_chunk(out, out_cap, pos, "IEND", NULL, 0);
    return pos;
}

/* ---- X11 Window metadata & lifecycle queries ---- */

static int32_t get_window_pid_raw(Display *dpy, Atom atom_wm_pid, Window w) {
    if (!w || w == None || atom_wm_pid == None) return 0;
    Atom actual_type = None;
    int actual_format = 0;
    unsigned long nitems = 0, bytes_after = 0;
    unsigned char *prop = NULL;
    if (XGetWindowProperty(dpy, w, atom_wm_pid, 0, 1, False, XA_CARDINAL,
                           &actual_type, &actual_format, &nitems, &bytes_after, &prop) == Success && prop) {
        int32_t pid = (nitems > 0) ? (int32_t)(*(unsigned long *)prop) : 0;
        XFree(prop);
        return pid;
    }
    return 0;
}

static int32_t get_window_pid(odl_x11 *c, Window w) {
    return get_window_pid_raw(c->dpy, c->atom_wm_pid, w);
}

static void get_window_title_raw(Display *dpy, Atom atom_wm_name, Atom atom_utf8, Window w, char *buf, uint8_t *len, size_t cap) {
    *len = 0;
    if (!w || w == None) return;
    if (atom_wm_name != None && atom_utf8 != None) {
        Atom tt = None; int tf = 0; unsigned long tn = 0, tl = 0; unsigned char *td = NULL;
        if (XGetWindowProperty(dpy, w, atom_wm_name, 0, 64, False, atom_utf8, &tt, &tf, &tn, &tl, &td) == Success && td) {
            if (tn > 0) copy_trunc(buf, len, cap, (const char *)td);
            XFree(td);
            if (*len > 0) return;
        }
    }
    char *wm_name = NULL;
    if (XFetchName(dpy, w, &wm_name) && wm_name) {
        copy_trunc(buf, len, cap, wm_name);
        XFree(wm_name);
    }
}

static void get_window_app_raw(Display *dpy, Window w, char *buf, uint8_t *len, size_t cap) {
    *len = 0;
    XClassHint ch;
    memset(&ch, 0, sizeof(ch));
    if (XGetClassHint(dpy, w, &ch)) {
        if (ch.res_class && ch.res_class[0]) copy_trunc(buf, len, cap, ch.res_class);
        else if (ch.res_name && ch.res_name[0]) copy_trunc(buf, len, cap, ch.res_name);
        if (ch.res_name) XFree(ch.res_name);
        if (ch.res_class) XFree(ch.res_class);
    }
}

int odl_active_window(odl_x11 *c, uint64_t *win_id, int32_t *pid) {
    *win_id = 0;
    *pid = 0;
    if (!c || !c->dpy) return 0;
    Atom actual_type = None;
    int actual_format = 0;
    unsigned long nitems = 0, bytes_after = 0;
    unsigned char *prop = NULL;
    if (XGetWindowProperty(c->dpy, c->root, c->atom_active_window, 0, 1, False, XA_WINDOW,
                           &actual_type, &actual_format, &nitems, &bytes_after, &prop) == Success && prop) {
        if (nitems > 0) {
            Window w = *(Window *)prop;
            *win_id = (uint64_t)w;
            *pid = get_window_pid(c, w);
        }
        XFree(prop);
        return *win_id != 0;
    }
    Window focus_w = None;
    int revert = 0;
    XGetInputFocus(c->dpy, &focus_w, &revert);
    if (focus_w != None && focus_w != PointerRoot) {
        *win_id = (uint64_t)focus_w;
        *pid = get_window_pid(c, focus_w);
        return 1;
    }
    return 0;
}

/* List live top-level X11 windows in bottom-to-top stacking order via _NET_CLIENT_LIST_STACKING. */
size_t odl_list_windows(odl_x11 *c, odl_win_info *out, size_t cap, uint64_t *out_active_id, int *out_complete) {
    *out_active_id = 0;
    if (out_complete) *out_complete = 0;
    if (!c || !c->dpy || !out || cap == 0) return 0;
    int32_t apid = 0;
    odl_active_window(c, out_active_id, &apid);

    Atom prop_atom = c->atom_client_list_stacking;
    Atom type = None; int fmt = 0; unsigned long n = 0, left = 0; unsigned char *data = NULL;
    int got_prop = 0;
    if (prop_atom != None &&
        XGetWindowProperty(c->dpy, c->root, prop_atom, 0, 256, False, XA_WINDOW, &type, &fmt, &n, &left, &data) == Success &&
        type == XA_WINDOW) {
        got_prop = 1;
    } else {
        if (data) { XFree(data); data = NULL; }
        n = 0; left = 0;
        if (c->atom_client_list != None &&
            XGetWindowProperty(c->dpy, c->root, c->atom_client_list, 0, 256, False, XA_WINDOW, &type, &fmt, &n, &left, &data) == Success &&
            type == XA_WINDOW) {
            got_prop = 1;
        }
    }
    if (!got_prop) {
        if (data) XFree(data);
        return 0;
    }
    if (!data || n == 0) {
        if (data) XFree(data);
        if (out_complete && left == 0) *out_complete = 1;
        return 0;
    }
    Window *ws = (Window *)data;
    size_t count = 0;
    int truncated = (left > 0) ? 1 : 0;
    for (unsigned long i = 0; i < n; i++) {
        Window w = ws[i];
        if (w == None || w == c->overlay_win) continue;
        XWindowAttributes attr;
        if (!XGetWindowAttributes(c->dpy, w, &attr)) continue;
        if (attr.map_state != IsViewable || attr.width <= 0 || attr.height <= 0) continue;
        Window child = None;
        int rx = 0, ry = 0;
        if (!XTranslateCoordinates(c->dpy, w, c->root, 0, 0, &rx, &ry, &child)) continue;
        if (count >= cap) {
            truncated = 1;
            break;
        }

        odl_win_info *wi = &out[count];
        memset(wi, 0, sizeof(*wi));
        wi->window_id = (uint64_t)w;
        wi->pid = get_window_pid(c, w);
        wi->flags = 1u; /* visible */
        wi->x = rx;
        wi->y = ry;
        wi->w = attr.width;
        wi->h = attr.height;
        wi->z = (uint16_t)(count + 1);
        get_window_title_raw(c->dpy, c->atom_wm_name, c->atom_utf8_string, w, wi->title, &wi->title_len, sizeof(wi->title));
        get_window_app_raw(c->dpy, w, wi->app, &wi->app_len, sizeof(wi->app));
        count++;
    }
    XFree(data);
    if (out_complete && !truncated) *out_complete = 1;
    return count;
}

/* ---- X11 Event-Driven Monitor (XDamage + SubstructureNotify + PropertyChange) ---- */

typedef struct {
    Display *dpy;
    Window root;
    int has_damage;
    int dmg_event_base;
    Damage root_dmg;
    XserverRegion dmg_region;
    Atom atom_client_list;
    Atom atom_client_list_stacking;
    Atom atom_active_window;
    int wake_pipe[2];
} odl_x11_mon;

odl_x11_mon *odl_mon_open(void) {
    XInitThreads();
    XSetErrorHandler(x11_err_handler);
    Display *dpy = XOpenDisplay(NULL);
    if (!dpy) return NULL;
    odl_x11_mon *m = (odl_x11_mon *)calloc(1, sizeof(odl_x11_mon));
    if (!m) { XCloseDisplay(dpy); return NULL; }
    m->dpy = dpy;
    m->root = DefaultRootWindow(dpy);
    m->wake_pipe[0] = -1;
    m->wake_pipe[1] = -1;
    if (pipe(m->wake_pipe) != 0) {
        m->wake_pipe[0] = -1;
        m->wake_pipe[1] = -1;
    }
    m->atom_client_list = XInternAtom(dpy, "_NET_CLIENT_LIST", False);
    m->atom_client_list_stacking = XInternAtom(dpy, "_NET_CLIENT_LIST_STACKING", False);
    m->atom_active_window = XInternAtom(dpy, "_NET_ACTIVE_WINDOW", False);

    XSelectInput(dpy, m->root, SubstructureNotifyMask | PropertyChangeMask);
    int err_base = 0;
    if (XDamageQueryExtension(dpy, &m->dmg_event_base, &err_base)) {
        m->root_dmg = XDamageCreate(dpy, m->root, XDamageReportDeltaRectangles);
        m->dmg_region = XFixesCreateRegion(dpy, NULL, 0);
        m->has_damage = (m->root_dmg != None) ? 1 : 0;
    }
    XFlush(dpy);
    return m;
}

void odl_mon_wake(odl_x11_mon *m) {
    if (!m || m->wake_pipe[1] < 0) return;
    uint8_t b = 1;
    ssize_t r = write(m->wake_pipe[1], &b, 1);
    (void)r;
}

void odl_mon_close(odl_x11_mon *m) {
    if (!m) return;
    if (m->dpy) {
        if (m->root_dmg != None) XDamageDestroy(m->dpy, m->root_dmg);
        if (m->dmg_region != None) XFixesDestroyRegion(m->dpy, m->dmg_region);
        XCloseDisplay(m->dpy);
    }
    if (m->wake_pipe[0] >= 0) close(m->wake_pipe[0]);
    if (m->wake_pipe[1] >= 0) close(m->wake_pipe[1]);
    free(m);
}

/* Blocks on X11 socket via poll() up to timeout_ms (0 = non-blocking).
 * Drains XDamage rects into out_rects and sets *out_win_changed when window lifecycle/focus changes. */
int odl_mon_poll(
    odl_x11_mon *m,
    int timeout_ms,
    odl_rect *out_rects,
    size_t max_rects,
    size_t *out_n_rects,
    int *out_win_changed
) {
    *out_n_rects = 0;
    *out_win_changed = 0;
    if (!m || !m->dpy) return 0;

    if (XPending(m->dpy) == 0 && timeout_ms != 0) {
        struct pollfd fds[2];
        int nfds = 1;
        fds[0].fd = ConnectionNumber(m->dpy);
        fds[0].events = POLLIN;
        fds[0].revents = 0;
        if (m->wake_pipe[0] >= 0) {
            fds[1].fd = m->wake_pipe[0];
            fds[1].events = POLLIN;
            fds[1].revents = 0;
            nfds = 2;
        }
        int rc = poll(fds, (nfds_t)nfds, timeout_ms);
        if (rc <= 0) return 0;
        if (nfds == 2 && (fds[1].revents & POLLIN)) {
            uint8_t tmp[64];
            ssize_t r = read(m->wake_pipe[0], tmp, sizeof(tmp));
            (void)r;
        }
    }

    int got_damage = 0;
    while (XPending(m->dpy) > 0) {
        XEvent ev;
        XNextEvent(m->dpy, &ev);
        if (m->has_damage && ev.type == m->dmg_event_base + XDamageNotify) {
            XDamageNotifyEvent *de = (XDamageNotifyEvent *)&ev;
            got_damage = 1;
            if (max_rects > 0 && de->area.width > 0 && de->area.height > 0) {
                /* Merge into an overlapping rect if possible, else append, else expand last rect conservatively. */
                odl_rect nr = { de->area.x, de->area.y, de->area.width, de->area.height };
                int merged = 0;
                for (size_t i = 0; i < *out_n_rects; i++) {
                    odl_rect *r = &out_rects[i];
                    if (nr.x <= r->x + r->w && r->x <= nr.x + nr.w &&
                        nr.y <= r->y + r->h && r->y <= nr.y + nr.h) {
                        int32_t x0 = nr.x < r->x ? nr.x : r->x;
                        int32_t y0 = nr.y < r->y ? nr.y : r->y;
                        int32_t x1 = (nr.x + nr.w) > (r->x + r->w) ? (nr.x + nr.w) : (r->x + r->w);
                        int32_t y1 = (nr.y + nr.h) > (r->y + r->h) ? (nr.y + nr.h) : (r->y + r->h);
                        r->x = x0; r->y = y0; r->w = x1 - x0; r->h = y1 - y0;
                        merged = 1;
                        break;
                    }
                }
                if (!merged) {
                    if (*out_n_rects < max_rects) {
                        out_rects[*out_n_rects] = nr;
                        (*out_n_rects)++;
                    } else {
                        odl_rect *r = &out_rects[max_rects - 1];
                        int32_t x0 = nr.x < r->x ? nr.x : r->x;
                        int32_t y0 = nr.y < r->y ? nr.y : r->y;
                        int32_t x1 = (nr.x + nr.w) > (r->x + r->w) ? (nr.x + nr.w) : (r->x + r->w);
                        int32_t y1 = (nr.y + nr.h) > (r->y + r->h) ? (nr.y + nr.h) : (r->y + r->h);
                        r->x = x0; r->y = y0; r->w = x1 - x0; r->h = y1 - y0;
                    }
                }
            }
        } else if (ev.type == PropertyNotify) {
            Atom a = ev.xproperty.atom;
            if (a == m->atom_client_list || a == m->atom_client_list_stacking || a == m->atom_active_window) {
                *out_win_changed = 1;
            }
        } else if (ev.type == CreateNotify || ev.type == DestroyNotify ||
                   ev.type == MapNotify || ev.type == UnmapNotify || ev.type == ConfigureNotify) {
            *out_win_changed = 1;
        }
    }
    if (got_damage && m->root_dmg != None) {
        XDamageSubtract(m->dpy, m->root_dmg, None, None);
        XFlush(m->dpy);
    }
    return (*out_n_rects > 0 || *out_win_changed) ? 1 : 0;
}

/* Walk up from child window to find the top-level window with _NET_WM_PID. */
static Window find_client_window(odl_x11 *c, Window w) {
    Window cur = w;
    while (cur != None && cur != c->root) {
        if (get_window_pid(c, cur) != 0) return cur;
        Window root_ret = None, parent_ret = None;
        Window *children = NULL;
        unsigned int nchildren = 0;
        if (!XQueryTree(c->dpy, cur, &root_ret, &parent_ret, &children, &nchildren)) break;
        if (children) XFree(children);
        if (parent_ret == None || parent_ret == c->root) return cur;
        cur = parent_ret;
    }
    return w;
}

int odl_query_pointer(odl_x11 *c, int32_t *rx, int32_t *ry, uint32_t *mask, uint64_t *win_id, int32_t *pid) {
    if (!c || !c->dpy) return 0;
    Window root_ret = None, child_ret = None;
    int root_x = 0, root_y = 0, win_x = 0, win_y = 0;
    unsigned int m = 0;
    if (!XQueryPointer(c->dpy, c->root, &root_ret, &child_ret, &root_x, &root_y, &win_x, &win_y, &m)) return 0;
    *rx = root_x;
    *ry = root_y;
    *mask = m;
    Window client = (child_ret != None) ? find_client_window(c, child_ret) : None;
    *win_id = (uint64_t)client;
    *pid = (client != None) ? get_window_pid(c, client) : 0;
    return 1;
}

int odl_query_keymap(odl_x11 *c, uint8_t out_keys[32]) {
    if (!c || !c->dpy) return 0;
    XQueryKeymap(c->dpy, (char *)out_keys);
    return 1;
}

int odl_escape_pressed(odl_x11 *c, const uint8_t keys[32]) {
    if (!c || !c->dpy) return 0;
    KeyCode kc = XKeysymToKeycode(c->dpy, XK_Escape);
    if (kc == 0) return 0;
    return (keys[kc / 8] & (1u << (kc % 8))) != 0;
}

int odl_window_bounds(odl_x11 *c, uint64_t win_id, int32_t *x, int32_t *y, int32_t *w, int32_t *h) {
    if (!c || !c->dpy || !win_id) return 0;
    XWindowAttributes attr;
    if (!XGetWindowAttributes(c->dpy, (Window)win_id, &attr)) return 0;
    Window child = None;
    int rx = 0, ry = 0;
    XTranslateCoordinates(c->dpy, (Window)win_id, c->root, 0, 0, &rx, &ry, &child);
    *x = rx;
    *y = ry;
    *w = attr.width;
    *h = attr.height;
    return 1;
}

/* Resolve whether a KeySym requires Shift on the active X11 keymap. */
static int keysym_needs_shift(Display *dpy, KeySym ks, KeyCode *out_kc) {
    KeyCode kc = XKeysymToKeycode(dpy, ks);
    *out_kc = kc;
    if (kc == 0) return 0;
    int syms_per_kc = 0;
    KeySym *syms = XGetKeyboardMapping(dpy, kc, 1, &syms_per_kc);
    int need_shift = 0;
    if (syms) {
        if (syms_per_kc >= 2 && syms[0] != ks && syms[1] == ks) need_shift = 1;
        XFree(syms);
    }
    return need_shift;
}

/* ---- Background window-targeted X11 input (XSendEvent: does NOT move physical pointer or steal focus) ---- */

int odl_bg_click(odl_x11 *c, uint64_t win_id, int32_t rx, int32_t ry, uint32_t button, uint32_t count) {
    if (!c || !c->dpy || !win_id) return 0;
    Window w = (Window)win_id;
    int32_t wx = 0, wy = 0, ww = 0, wh = 0;
    if (!odl_window_bounds(c, win_id, &wx, &wy, &ww, &wh)) return 0;
    int rel_x = rx - wx;
    int rel_y = ry - wy;
    unsigned int xbtn = (button == 1) ? Button3 : (button == 2 ? Button2 : Button1);
    for (uint32_t i = 0; i < count; i++) {
        XEvent ev;
        memset(&ev, 0, sizeof(ev));
        ev.xbutton.type = ButtonPress;
        ev.xbutton.display = c->dpy;
        ev.xbutton.window = w;
        ev.xbutton.root = c->root;
        ev.xbutton.subwindow = None;
        ev.xbutton.time = CurrentTime;
        ev.xbutton.x = rel_x;
        ev.xbutton.y = rel_y;
        ev.xbutton.x_root = rx;
        ev.xbutton.y_root = ry;
        ev.xbutton.button = xbtn;
        ev.xbutton.same_screen = True;
        XSendEvent(c->dpy, w, True, ButtonPressMask, &ev);
        ev.xbutton.type = ButtonRelease;
        ev.xbutton.state = Button1Mask;
        XSendEvent(c->dpy, w, True, ButtonReleaseMask, &ev);
    }
    XFlush(c->dpy);
    return 1;
}

static int scroll_ticks(int32_t delta) {
    int32_t mag = delta < 0 ? -delta : delta;
    if (mag == 0) return 0;
    int ticks = (mag + 39) / 40;
    if (ticks < 1) ticks = 1;
    if (ticks > 10) ticks = 10;
    return ticks;
}

int odl_bg_scroll(odl_x11 *c, uint64_t win_id, int32_t rx, int32_t ry, int32_t dx, int32_t dy) {
    if (!c || !c->dpy || !win_id) return 0;
    Window w = (Window)win_id;
    int32_t wx = 0, wy = 0, ww = 0, wh = 0;
    if (!odl_window_bounds(c, win_id, &wx, &wy, &ww, &wh)) return 0;
    int ticks = (dy != 0) ? scroll_ticks(dy) : scroll_ticks(dx);
    if (ticks == 0) return 1;
    unsigned int xbtn = (dy != 0) ? ((dy > 0) ? 5u : 4u) : ((dx > 0) ? 7u : 6u);
    for (int i = 0; i < ticks; i++) {
        XEvent ev;
        memset(&ev, 0, sizeof(ev));
        ev.xbutton.type = ButtonPress;
        ev.xbutton.display = c->dpy;
        ev.xbutton.window = w;
        ev.xbutton.root = c->root;
        ev.xbutton.time = CurrentTime;
        ev.xbutton.x = rx - wx;
        ev.xbutton.y = ry - wy;
        ev.xbutton.x_root = rx;
        ev.xbutton.y_root = ry;
        ev.xbutton.button = xbtn;
        ev.xbutton.same_screen = True;
        XSendEvent(c->dpy, w, True, ButtonPressMask, &ev);
        ev.xbutton.type = ButtonRelease;
        XSendEvent(c->dpy, w, True, ButtonReleaseMask, &ev);
    }
    XFlush(c->dpy);
    return 1;
}

int odl_bg_key(odl_x11 *c, uint64_t win_id, uint32_t keysym, uint32_t mods) {
    if (!c || !c->dpy || !win_id) return 0;
    Window w = (Window)win_id;
    KeyCode kc = 0;
    int auto_shift = keysym_needs_shift(c->dpy, (KeySym)keysym, &kc);
    if (kc == 0) return 0;
    unsigned int state = 0;
    if ((mods & 2) || auto_shift) state |= ShiftMask;
    if (mods & 8) state |= ControlMask;
    if (mods & 4) state |= Mod1Mask;
    if (mods & 1) state |= Mod4Mask;
    XEvent ev;
    memset(&ev, 0, sizeof(ev));
    ev.xkey.type = KeyPress;
    ev.xkey.display = c->dpy;
    ev.xkey.window = w;
    ev.xkey.root = c->root;
    ev.xkey.time = CurrentTime;
    ev.xkey.keycode = kc;
    ev.xkey.state = state;
    ev.xkey.same_screen = True;
    XSendEvent(c->dpy, w, True, KeyPressMask, &ev);
    ev.xkey.type = KeyRelease;
    XSendEvent(c->dpy, w, True, KeyReleaseMask, &ev);
    XFlush(c->dpy);
    return 1;
}

/* ---- Foreground XTest input (only used when explicitly authorized) ---- */

void odl_fg_move(odl_x11 *c, int32_t x, int32_t y) {
    if (!c || !c->dpy) return;
    XTestFakeMotionEvent(c->dpy, c->screen, x, y, CurrentTime);
    XFlush(c->dpy);
}

void odl_fg_click(odl_x11 *c, int32_t x, int32_t y, uint32_t button, uint32_t count) {
    if (!c || !c->dpy) return;
    unsigned int xbtn = (button == 1) ? 3 : (button == 2 ? 2 : 1);
    XTestFakeMotionEvent(c->dpy, c->screen, x, y, CurrentTime);
    for (uint32_t i = 0; i < count; i++) {
        XTestFakeButtonEvent(c->dpy, xbtn, True, CurrentTime);
        XTestFakeButtonEvent(c->dpy, xbtn, False, CurrentTime);
    }
    XFlush(c->dpy);
}

void odl_fg_scroll(odl_x11 *c, int32_t x, int32_t y, int32_t dx, int32_t dy) {
    if (!c || !c->dpy) return;
    int ticks = (dy != 0) ? scroll_ticks(dy) : scroll_ticks(dx);
    if (ticks == 0) return;
    unsigned int xbtn = (dy != 0) ? ((dy > 0) ? 5u : 4u) : ((dx > 0) ? 7u : 6u);
    XTestFakeMotionEvent(c->dpy, c->screen, x, y, CurrentTime);
    for (int i = 0; i < ticks; i++) {
        XTestFakeButtonEvent(c->dpy, xbtn, True, CurrentTime);
        XTestFakeButtonEvent(c->dpy, xbtn, False, CurrentTime);
    }
    XFlush(c->dpy);
}

void odl_fg_key(odl_x11 *c, uint32_t keysym, uint32_t mods) {
    if (!c || !c->dpy) return;
    KeyCode kc = 0;
    int auto_shift = keysym_needs_shift(c->dpy, (KeySym)keysym, &kc);
    if (kc == 0) return;
    KeyCode shift = XKeysymToKeycode(c->dpy, XK_Shift_L);
    KeyCode ctrl = XKeysymToKeycode(c->dpy, XK_Control_L);
    KeyCode alt = XKeysymToKeycode(c->dpy, XK_Alt_L);
    KeyCode super = XKeysymToKeycode(c->dpy, XK_Super_L);
    int use_shift = ((mods & 2) != 0 || auto_shift) && shift != 0;
    int use_ctrl = (mods & 8) != 0 && ctrl != 0;
    int use_alt = (mods & 4) != 0 && alt != 0;
    int use_super = (mods & 1) != 0 && super != 0;
    if (use_shift) XTestFakeKeyEvent(c->dpy, shift, True, CurrentTime);
    if (use_ctrl) XTestFakeKeyEvent(c->dpy, ctrl, True, CurrentTime);
    if (use_alt) XTestFakeKeyEvent(c->dpy, alt, True, CurrentTime);
    if (use_super) XTestFakeKeyEvent(c->dpy, super, True, CurrentTime);
    XTestFakeKeyEvent(c->dpy, kc, True, CurrentTime);
    XTestFakeKeyEvent(c->dpy, kc, False, CurrentTime);
    if (use_super) XTestFakeKeyEvent(c->dpy, super, False, CurrentTime);
    if (use_alt) XTestFakeKeyEvent(c->dpy, alt, False, CurrentTime);
    if (use_ctrl) XTestFakeKeyEvent(c->dpy, ctrl, False, CurrentTime);
    if (use_shift) XTestFakeKeyEvent(c->dpy, shift, False, CurrentTime);
    XFlush(c->dpy);
}

/* ---- AT-SPI 2 background semantic accessibility + live event subscriptions ---- */

#define ODL_MAX_AX_REFS 2048
#define ODL_MAX_TRACKED_WINS 8

typedef struct {
    uint64_t ids[ODL_MAX_AX_REFS];
    AtspiAccessible *refs[ODL_MAX_AX_REFS];
    size_t count;
    int initialized;
    Display *xd;       /* private connection: canonical X11 window ID & origin lookup */
    int have_origin;
    int ox, oy;
    /* Live AT-SPI 2 event listener state (all called on AX worker thread) */
    AtspiEventListener *listener;
    int events_registered;
    uint32_t ev_count;
    uint32_t ev_flags; /* bit 0=state, bit 1=text/value, bit 2=tree, bit 3=window, bit 4=bounds */
    int32_t ev_last_pid;
} odl_ax;

static uint32_t map_atspi_role(AtspiRole r) {
    switch (r) {
        case ATSPI_ROLE_FRAME:
        case ATSPI_ROLE_WINDOW: return ODL_ROLE_WINDOW;
        case ATSPI_ROLE_DIALOG:
        case ATSPI_ROLE_FILE_CHOOSER:
        case ATSPI_ROLE_ALERT: return ODL_ROLE_DIALOG;
        case ATSPI_ROLE_PUSH_BUTTON:
        case ATSPI_ROLE_TOGGLE_BUTTON: return ODL_ROLE_BUTTON;
        case ATSPI_ROLE_TEXT:
        case ATSPI_ROLE_ENTRY: return ODL_ROLE_TEXT_FIELD;
        case ATSPI_ROLE_PASSWORD_TEXT: return ODL_ROLE_SECURE_FIELD;
        case ATSPI_ROLE_LABEL:
        case ATSPI_ROLE_HEADING:
        case ATSPI_ROLE_STATIC: return ODL_ROLE_STATIC_TEXT;
        case ATSPI_ROLE_CHECK_BOX:
        case ATSPI_ROLE_CHECK_MENU_ITEM: return ODL_ROLE_CHECKBOX;
        case ATSPI_ROLE_RADIO_BUTTON:
        case ATSPI_ROLE_RADIO_MENU_ITEM: return ODL_ROLE_RADIO;
        case ATSPI_ROLE_COMBO_BOX: return ODL_ROLE_POPUP;
        case ATSPI_ROLE_MENU_ITEM: return ODL_ROLE_MENU_ITEM;
        case ATSPI_ROLE_LINK: return ODL_ROLE_LINK;
        case ATSPI_ROLE_SCROLL_PANE: return ODL_ROLE_SCROLL_AREA;
        case ATSPI_ROLE_PANEL:
        case ATSPI_ROLE_FILLER:
        case ATSPI_ROLE_LIST_BOX:
        case ATSPI_ROLE_DOCUMENT_WEB:
        case ATSPI_ROLE_DOCUMENT_FRAME: return ODL_ROLE_GROUP;
        case ATSPI_ROLE_TOOL_BAR:
        case ATSPI_ROLE_MENU_BAR: return ODL_ROLE_TOOLBAR;
        case ATSPI_ROLE_PAGE_TAB: return ODL_ROLE_TAB;
        case ATSPI_ROLE_LIST_ITEM: return ODL_ROLE_LIST_ITEM;
        case ATSPI_ROLE_TABLE_CELL: return ODL_ROLE_CELL;
        case ATSPI_ROLE_SLIDER: return ODL_ROLE_SLIDER;
        case ATSPI_ROLE_SPIN_BUTTON: return ODL_ROLE_SPIN_BUTTON;
        case ATSPI_ROLE_MENU: return ODL_ROLE_MENU;
        case ATSPI_ROLE_IMAGE:
        case ATSPI_ROLE_ICON: return ODL_ROLE_IMAGE;
        case ATSPI_ROLE_TREE_ITEM: return ODL_ROLE_TREE_ITEM;
        default: return ODL_ROLE_OTHER;
    }
}

static uint64_t mix64(uint64_t z) {
    z += 0x9E3779B97F4A7C15ULL;
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ULL;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBULL;
    return z ^ (z >> 31);
}

static uint64_t hash_str64(const char *s, uint64_t seed) {
    uint64_t h = seed ^ 0xcbf29ce484222325ULL;
    if (!s) return h | 1ULL;
    while (*s) {
        h ^= (uint8_t)(*s++);
        h *= 0x100000001b3ULL;
    }
    return h | 1ULL;
}

static void on_atspi_event(AtspiEvent *event, void *user_data) {
    odl_ax *a = (odl_ax *)user_data;
    if (!a || !event) return;
    a->ev_count++;
    if (event->type) {
        if (strncmp(event->type, "window:", 7) == 0) a->ev_flags |= (1u << 3);
        else if (strncmp(event->type, "object:state-changed", 20) == 0) a->ev_flags |= (1u << 0);
        else if (strncmp(event->type, "object:text-changed", 19) == 0 ||
                 strncmp(event->type, "object:property-change", 22) == 0) a->ev_flags |= (1u << 1);
        else if (strncmp(event->type, "object:children-changed", 23) == 0) a->ev_flags |= (1u << 2);
        else if (strncmp(event->type, "object:bounds-changed", 21) == 0) a->ev_flags |= (1u << 4);
    }
    if (event->source) {
        GError *err = NULL;
        gint pid = (gint)atspi_accessible_get_process_id(event->source, &err);
        if (err) { g_error_free(err); }
        else if (pid > 0) a->ev_last_pid = pid;
    }
    g_boxed_free(ATSPI_TYPE_EVENT, event);
}

static void odl_ax_register_events(odl_ax *a) {
    if (!a || !a->initialized || a->events_registered) return;
    a->listener = atspi_event_listener_new(on_atspi_event, a, NULL);
    if (!a->listener) return;
    static const char *const ev_types[] = {
        "window:activate",
        "window:create",
        "window:destroy",
        "object:children-changed",
        "object:state-changed:checked",
        "object:state-changed:selected",
        "object:state-changed:focused",
        "object:state-changed:expanded",
        "object:state-changed:showing",
        "object:state-changed:sensitive",
        "object:state-changed:armed",
        "object:text-changed",
        "object:property-change:accessible-name",
        "object:property-change:accessible-value",
        "object:bounds-changed",
    };
    int ok_any = 0;
    for (size_t i = 0; i < sizeof(ev_types) / sizeof(ev_types[0]); i++) {
        GError *err = NULL;
        if (atspi_event_listener_register(a->listener, ev_types[i], &err)) {
            ok_any = 1;
        }
        if (err) g_error_free(err);
    }
    a->events_registered = ok_any;
}

odl_ax *odl_ax_create(void) {
    odl_ax *a = (odl_ax *)calloc(1, sizeof(odl_ax));
    if (!a) return NULL;
    int rc = atspi_init();
    if (rc == 0 || rc == 1) {
        a->initialized = 1;
        odl_ax_register_events(a);
    }
    return a;
}

static void odl_ax_clear_refs(odl_ax *a) {
    for (size_t i = 0; i < a->count; i++) {
        if (a->refs[i]) g_object_unref(a->refs[i]);
        a->refs[i] = NULL;
        a->ids[i] = 0;
    }
    a->count = 0;
}

void odl_ax_destroy(odl_ax *a) {
    if (!a) return;
    if (a->listener) {
        g_object_unref(a->listener);
        a->listener = NULL;
    }
    if (a->xd) {
        XCloseDisplay(a->xd);
        a->xd = NULL;
    }
    odl_ax_clear_refs(a);
    free(a);
}

/* Non-blocking drain of GLib/AT-SPI2 event loop on the AX thread. Returns event count since last call. */
uint32_t odl_ax_pump_events(odl_ax *a, uint32_t *out_flags, int32_t *out_pid) {
    *out_flags = 0;
    *out_pid = 0;
    if (!a || !a->initialized) return 0;
    int iters = 0;
    while (g_main_context_iteration(NULL, FALSE) && iters < 64) iters++;
    uint32_t cnt = a->ev_count;
    *out_flags = a->ev_flags;
    *out_pid = a->ev_last_pid;
    a->ev_count = 0;
    a->ev_flags = 0;
    return cnt;
}

/* Look up canonical X11 Window XID and screen origin for (pid, title) via _NET_CLIENT_LIST, enforcing 1-to-1 XIDs. */
static int odl_find_x11_window(
    odl_ax *a, int32_t pid, const char *title,
    const uint64_t *used_xids, size_t n_used,
    int *ox, int *oy, uint64_t *out_xwin
) {
    *out_xwin = 0;
    if (!a->xd) {
        a->xd = XOpenDisplay(NULL);
        if (!a->xd) return 0;
    }
    Display *d = a->xd;
    Window root = DefaultRootWindow(d);
    Atom list = XInternAtom(d, "_NET_CLIENT_LIST", True);
    Atom apid = XInternAtom(d, "_NET_WM_PID", True);
    Atom aname = XInternAtom(d, "_NET_WM_NAME", True);
    Atom utf8 = XInternAtom(d, "UTF8_STRING", True);
    if (list == None) return 0;
    Atom type = None; int fmt = 0; unsigned long n = 0, left = 0; unsigned char *data = NULL;
    if (XGetWindowProperty(d, root, list, 0, 1024, False, XA_WINDOW, &type, &fmt, &n, &left, &data) != Success || !data) return 0;
    Window *ws = (Window *)data;
    int found = 0, best = -1;
    for (unsigned long i = 0; i < n; i++) {
        int already = 0;
        for (size_t u = 0; u < n_used; u++) {
            if (used_xids[u] == (uint64_t)ws[i]) { already = 1; break; }
        }
        if (already) continue;
        int32_t wpid = get_window_pid_raw(d, apid, ws[i]);
        if (wpid != pid) continue;
        int score = 1;
        if (title && title[0]) {
            char tbuf[128];
            uint8_t tlen = 0;
            get_window_title_raw(d, aname, utf8, ws[i], tbuf, &tlen, sizeof(tbuf) - 1);
            tbuf[tlen] = '\0';
            if (tlen > 0) {
                if (strcmp(tbuf, title) == 0) score = 3;
                else if (strstr(tbuf, title) != NULL || strstr(title, tbuf) != NULL) score = 2;
            }
        }
        if (score > best) {
            Window child = None; int x = 0, y = 0;
            if (XTranslateCoordinates(d, ws[i], root, 0, 0, &x, &y, &child)) {
                *ox = x; *oy = y; *out_xwin = (uint64_t)ws[i]; best = score; found = 1;
            }
        }
    }
    XFree(data);
    return found;
}

static void walk_atspi(
    odl_ax *a,
    AtspiAccessible *node,
    uint64_t parent_id,
    int32_t pid,
    uint8_t win_idx,
    odl_ax_node *out,
    size_t cap,
    size_t *out_n,
    int depth
) {
    if (!node || *out_n >= cap || a->count >= ODL_MAX_AX_REFS || depth > 16) return;
    GError *err = NULL;
    AtspiRole role = atspi_accessible_get_role(node, &err);
    if (err) { g_error_free(err); err = NULL; }
    gchar *name = atspi_accessible_get_name(node, &err);
    if (err) { g_error_free(err); err = NULL; }

    gint idx_in_parent = atspi_accessible_get_index_in_parent(node, &err);
    if (err) { g_error_free(err); err = NULL; idx_in_parent = 0; }
    uint64_t id = hash_str64(name ? name : "", mix64(mix64(((uint64_t)(uint32_t)pid << 32) ^ (uint64_t)(uint32_t)idx_in_parent) ^ mix64(parent_id) ^ ((uint64_t)role << 40)));

    odl_ax_node *nd = &out[*out_n];
    memset(nd, 0, sizeof(*nd));
    nd->id = id;
    nd->parent = parent_id;
    nd->role = map_atspi_role(role);
    nd->win_idx = win_idx;
    copy_trunc(nd->label, &nd->label_len, sizeof(nd->label), name);
    if (name) g_free(name);

    AtspiStateSet *ss = atspi_accessible_get_state_set(node);
    if (ss) {
        if (atspi_state_set_contains(ss, ATSPI_STATE_SENSITIVE)) nd->flags |= ODL_AX_ENABLED;
        if (atspi_state_set_contains(ss, ATSPI_STATE_SHOWING)) nd->flags |= ODL_AX_SHOWING;
        if (atspi_state_set_contains(ss, ATSPI_STATE_CHECKED)) nd->flags |= ODL_AX_CHECKED;
        if (atspi_state_set_contains(ss, ATSPI_STATE_SELECTED)) nd->flags |= ODL_AX_SELECTED;
        if (atspi_state_set_contains(ss, ATSPI_STATE_EXPANDED)) nd->flags |= ODL_AX_EXPANDED;
        if (atspi_state_set_contains(ss, ATSPI_STATE_EDITABLE)) nd->flags |= ODL_AX_EDITABLE;
        if (atspi_state_set_contains(ss, ATSPI_STATE_FOCUSABLE)) nd->flags |= ODL_AX_FOCUSABLE;
        if (atspi_state_set_contains(ss, ATSPI_STATE_MODAL)) nd->flags |= ODL_AX_MODAL;
        if (atspi_state_set_contains(ss, ATSPI_STATE_FOCUSED)) nd->flags |= ODL_AX_FOCUSED;
        g_object_unref(ss);
    }
    if (nd->role == ODL_ROLE_SECURE_FIELD) nd->flags |= ODL_AX_SECURE;
    if (nd->role != ODL_ROLE_OTHER && nd->role != ODL_ROLE_GROUP) nd->flags |= ODL_AX_AUTHORITATIVE;

    AtspiComponent *comp = atspi_accessible_get_component_iface(node);
    if (comp) {
        AtspiRect *r = atspi_component_get_extents(comp, a->have_origin ? ATSPI_COORD_TYPE_WINDOW : ATSPI_COORD_TYPE_SCREEN, &err);
        if (err) { g_error_free(err); err = NULL; }
        if (r) {
            nd->x = r->x + (a->have_origin ? a->ox : 0);
            nd->y = r->y + (a->have_origin ? a->oy : 0);
            nd->w = r->width;
            nd->h = r->height;
            g_free(r);
        }
        g_object_unref(comp);
    }

    if ((nd->flags & ODL_AX_SECURE) == 0 && (nd->role == ODL_ROLE_TEXT_FIELD || nd->role == ODL_ROLE_TEXT_AREA)) {
        AtspiText *txt = atspi_accessible_get_text_iface(node);
        if (txt) {
            gint cc = atspi_text_get_character_count(txt, &err);
            if (err) { g_error_free(err); err = NULL; cc = 0; }
            if (cc > 0) {
                gchar *val = atspi_text_get_text(txt, 0, cc > 96 ? 96 : cc, &err);
                if (err) { g_error_free(err); err = NULL; }
                if (val) {
                    copy_trunc(nd->value, &nd->value_len, sizeof(nd->value), val);
                    g_free(val);
                }
            }
            g_object_unref(txt);
        }
    }

    nd->actionable = (nd->role == ODL_ROLE_BUTTON || nd->role == ODL_ROLE_CHECKBOX ||
                      nd->role == ODL_ROLE_RADIO || nd->role == ODL_ROLE_MENU_ITEM ||
                      nd->role == ODL_ROLE_LINK || nd->role == ODL_ROLE_TAB) ? 1 : 0;
    if (nd->actionable) nd->flags |= ODL_AX_HAS_ACTION;

    g_object_ref(node);
    a->ids[a->count] = id;
    a->refs[a->count] = node;
    a->count++;
    (*out_n)++;

    gint n_kids = atspi_accessible_get_child_count(node, &err);
    if (err) { g_error_free(err); err = NULL; return; }
    for (gint i = 0; i < n_kids && *out_n < cap; i++) {
        AtspiAccessible *kid = atspi_accessible_get_child_at_index(node, i, &err);
        if (err) { g_error_free(err); err = NULL; continue; }
        if (kid) {
            walk_atspi(a, kid, id, pid, win_idx, out, cap, out_n, depth + 1);
            g_object_unref(kid);
        }
    }
}

/* Bounded multi-window AT-SPI 2 snapshot:
 * - If target_pid > 0 or target_title is non-empty: captures matching windows + any sibling modal dialogs/file choosers
 *   belonging to the same application PID (so file choosers and dialogs are always tracked!).
 * - Otherwise: captures up to max_wins visible top-level windows (active window first). */
size_t odl_ax_snapshot_multi(
    odl_ax *a,
    int32_t target_pid,
    const char *target_title,
    odl_ax_node *out_nodes,
    size_t node_cap,
    odl_ax_win *out_wins,
    size_t win_cap,
    size_t *out_n_wins
) {
    *out_n_wins = 0;
    if (!a || !a->initialized || !out_nodes || !out_wins || node_cap == 0 || win_cap == 0) return 0;
    if (win_cap > ODL_MAX_TRACKED_WINS) win_cap = ODL_MAX_TRACKED_WINS;
    odl_ax_clear_refs(a);
    AtspiAccessible *desktop = atspi_get_desktop(0);
    if (!desktop) return 0;

    GError *err = NULL;
    gint n_apps = atspi_accessible_get_child_count(desktop, &err);
    if (err) { g_error_free(err); g_object_unref(desktop); return 0; }

    typedef struct {
        AtspiAccessible *win;
        int32_t pid;
        int active;
        int priority;
        char app[64];
        char title[128];
        int win_index;
    } cand_win;

    cand_win cands[ODL_MAX_TRACKED_WINS * 2];
    size_t n_cands = 0;
    int32_t matched_title_pid = 0;
    int has_filter = (target_pid > 0) || (target_title && target_title[0] != '\0');

    /* Pass 1: find target PID if filtering by title so sibling dialogs/file-choosers of that app are included. */
    if (target_title && target_title[0] != '\0' && target_pid <= 0) {
        for (gint i = 0; i < n_apps && matched_title_pid == 0; i++) {
            AtspiAccessible *app = atspi_accessible_get_child_at_index(desktop, i, &err);
            if (err) { g_error_free(err); err = NULL; continue; }
            if (!app) continue;
            gint app_pid = (gint)atspi_accessible_get_process_id(app, &err);
            if (err) { g_error_free(err); err = NULL; app_pid = 0; }
            gint n_wins = atspi_accessible_get_child_count(app, &err);
            if (err) { g_error_free(err); err = NULL; n_wins = 0; }
            for (gint j = 0; j < n_wins; j++) {
                AtspiAccessible *win = atspi_accessible_get_child_at_index(app, j, &err);
                if (err) { g_error_free(err); err = NULL; continue; }
                if (!win) continue;
                gchar *wtitle = atspi_accessible_get_name(win, &err);
                if (err) { g_error_free(err); err = NULL; }
                if (wtitle && strstr(wtitle, target_title) != NULL) {
                    matched_title_pid = app_pid;
                }
                if (wtitle) g_free(wtitle);
                g_object_unref(win);
                if (matched_title_pid != 0) break;
            }
            g_object_unref(app);
        }
    }

    const size_t max_cands = sizeof(cands) / sizeof(cands[0]);
    for (gint i = 0; i < n_apps; i++) {
        AtspiAccessible *app = atspi_accessible_get_child_at_index(desktop, i, &err);
        if (err) { g_error_free(err); err = NULL; continue; }
        if (!app) continue;
        gint app_pid = (gint)atspi_accessible_get_process_id(app, &err);
        if (err) { g_error_free(err); err = NULL; app_pid = 0; }
        gchar *aname = atspi_accessible_get_name(app, &err);
        if (err) { g_error_free(err); err = NULL; }
        gint n_wins = atspi_accessible_get_child_count(app, &err);
        if (err) { g_error_free(err); err = NULL; n_wins = 0; }
        for (gint j = 0; j < n_wins; j++) {
            AtspiAccessible *win = atspi_accessible_get_child_at_index(app, j, &err);
            if (err) { g_error_free(err); err = NULL; continue; }
            if (!win) continue;
            gchar *wtitle = atspi_accessible_get_name(win, &err);
            if (err) { g_error_free(err); err = NULL; }
            int is_active = 0;
            int is_showing = 1;
            AtspiStateSet *ss = atspi_accessible_get_state_set(win);
            if (ss) {
                if (atspi_state_set_contains(ss, ATSPI_STATE_ACTIVE)) is_active = 1;
                if (!atspi_state_set_contains(ss, ATSPI_STATE_SHOWING) &&
                    !atspi_state_set_contains(ss, ATSPI_STATE_VISIBLE)) is_showing = 0;
                g_object_unref(ss);
            }
            int keep = 0;
            int prio = is_active ? 2 : 1;
            int has_title = (target_title && target_title[0]);
            int title_match = (has_title && wtitle && strstr(wtitle, target_title) != NULL) ? 1 : 0;
            if (has_filter) {
                if (target_pid > 0) {
                    if (app_pid == target_pid) {
                        if (has_title) {
                            if (title_match) { keep = 1; prio = 5; }
                            else if (is_showing || is_active) { keep = 1; prio = 3; }
                        } else {
                            keep = 1;
                            prio = is_active ? 4 : 3;
                        }
                    }
                } else if (title_match) {
                    keep = 1;
                    prio = 5;
                } else if (matched_title_pid > 0 && app_pid == matched_title_pid && is_showing) {
                    keep = 1;
                    prio = 3;
                }
            } else {
                if (is_active || is_showing) keep = 1;
            }
            if (keep) {
                size_t dst_idx = n_cands;
                if (n_cands < max_cands) {
                    n_cands++;
                } else {
                    size_t worst = 0;
                    for (size_t k = 1; k < max_cands; k++) {
                        if (cands[k].priority < cands[worst].priority) worst = k;
                    }
                    if (prio > cands[worst].priority) {
                        if (cands[worst].win) g_object_unref(cands[worst].win);
                        dst_idx = worst;
                    } else {
                        dst_idx = max_cands;
                    }
                }
                if (dst_idx < max_cands) {
                    cand_win *cw = &cands[dst_idx];
                    memset(cw, 0, sizeof(*cw));
                    cw->win = win;
                    g_object_ref(cw->win);
                    cw->pid = app_pid;
                    cw->active = is_active;
                    cw->priority = prio;
                    cw->win_index = (int)j;
                    if (aname) strncpy(cw->app, aname, sizeof(cw->app) - 1);
                    if (wtitle) strncpy(cw->title, wtitle, sizeof(cw->title) - 1);
                }
            }
            if (wtitle) g_free(wtitle);
            g_object_unref(win);
        }
        if (aname) g_free(aname);
        g_object_unref(app);
    }
    g_object_unref(desktop);

    /* Sort candidates by priority descending (active/target windows first). */
    for (size_t i = 0; i < n_cands; i++) {
        for (size_t j = i + 1; j < n_cands; j++) {
            if (cands[j].priority > cands[i].priority) {
                cand_win tmp = cands[i];
                cands[i] = cands[j];
                cands[j] = tmp;
            }
        }
    }

    size_t n_nodes = 0;
    size_t w_count = 0;
    uint64_t used_xids[16];
    size_t n_used_xids = 0;
    for (size_t i = 0; i < n_cands && w_count < win_cap && n_nodes < node_cap; i++) {
        cand_win *cw = &cands[i];
        uint64_t xwin = 0;
        a->have_origin = odl_find_x11_window(a, cw->pid, cw->title, used_xids, n_used_xids, &a->ox, &a->oy, &xwin);
        if (xwin != 0 && n_used_xids < (sizeof(used_xids) / sizeof(used_xids[0]))) {
            used_xids[n_used_xids++] = xwin;
        }
        /* Canonical X11 Window ID stays stable across title changes; fallback is stable per (pid, win_index). */
        uint64_t wid = (xwin != 0) ? xwin : mix64(((uint64_t)(uint32_t)cw->pid << 32) ^ (uint64_t)(uint32_t)cw->win_index ^ 0xA75B1ULL);

        uint32_t start = (uint32_t)n_nodes;
        walk_atspi(a, cw->win, 0, cw->pid, (uint8_t)w_count, out_nodes, node_cap, &n_nodes, 0);
        uint32_t added = (uint32_t)n_nodes - start;
        if (added > 0) {
            odl_ax_win *ow = &out_wins[w_count++];
            memset(ow, 0, sizeof(*ow));
            ow->window_id = wid;
            ow->pid = cw->pid;
            ow->x = out_nodes[start].x;
            ow->y = out_nodes[start].y;
            ow->w = out_nodes[start].w;
            ow->h = out_nodes[start].h;
            ow->node_start = start;
            ow->node_count = added;
            ow->active = (uint8_t)cw->active;
            copy_trunc(ow->app, &ow->app_len, sizeof(ow->app), cw->app);
            copy_trunc(ow->title, &ow->title_len, sizeof(ow->title), cw->title);
        }
    }
    for (size_t i = 0; i < n_cands; i++) {
        if (cands[i].win) g_object_unref(cands[i].win);
    }
    *out_n_wins = w_count;
    return n_nodes;
}

/* Single-window compatibility wrapper (calls multi-window and returns primary window metadata). */
size_t odl_ax_snapshot(
    odl_ax *a,
    int32_t target_pid,
    const char *target_title,
    odl_ax_node *out,
    size_t cap,
    int32_t *out_pid,
    uint64_t *out_win_id,
    char *app_buf,
    uint8_t *app_len,
    char *title_buf,
    uint8_t *title_len
) {
    *out_pid = 0;
    *out_win_id = 0;
    *app_len = 0;
    *title_len = 0;
    odl_ax_win wins[1];
    size_t nw = 0;
    size_t n = odl_ax_snapshot_multi(a, target_pid, target_title, out, cap, wins, 1, &nw);
    if (nw == 0) return 0;
    *out_pid = wins[0].pid;
    *out_win_id = wins[0].window_id;
    *app_len = wins[0].app_len;
    memcpy(app_buf, wins[0].app, wins[0].app_len);
    *title_len = wins[0].title_len;
    memcpy(title_buf, wins[0].title, wins[0].title_len);
    return n;
}

/* Execute semantic background press via AT-SPI2 AtspiAction (no physical pointer move, no focus steal).
 * Prefers named primary actions ("click", "press", "activate", "jump") for Chromium/GTK compatibility. */
int odl_ax_press(odl_ax *a, uint64_t id) {
    if (!a || !a->initialized) return 0;
    for (size_t i = 0; i < a->count; i++) {
        if (a->ids[i] != id || !a->refs[i]) continue;
        AtspiAction *act = atspi_accessible_get_action_iface(a->refs[i]);
        if (!act) return 0;
        GError *err = NULL;
        gint n_act = atspi_action_get_n_actions(act, &err);
        if (err) { g_error_free(err); err = NULL; n_act = 1; }
        gint chosen = 0;
        for (gint k = 0; k < n_act; k++) {
            gchar *aname = atspi_action_get_action_name(act, k, &err);
            if (err) { g_error_free(err); err = NULL; continue; }
            if (aname) {
                int match = (strcmp(aname, "click") == 0 || strcmp(aname, "press") == 0 ||
                             strcmp(aname, "activate") == 0 || strcmp(aname, "jump") == 0);
                g_free(aname);
                if (match) { chosen = k; break; }
            }
        }
        gboolean ok = atspi_action_do_action(act, chosen, &err);
        if (err) { g_error_free(err); ok = FALSE; }
        g_object_unref(act);
        return ok ? 1 : 0;
    }
    return 0;
}

/* Execute semantic background text set via AT-SPI2 AtspiEditableText (no focus steal, no clipboard). */
int odl_ax_set_value(odl_ax *a, uint64_t id, const char *text, size_t len) {
    if (!a || !a->initialized) return 0;
    for (size_t i = 0; i < a->count; i++) {
        if (a->ids[i] != id || !a->refs[i]) continue;
        AtspiEditableText *ed = atspi_accessible_get_editable_text_iface(a->refs[i]);
        if (!ed) return 0;
        char buf[512];
        size_t n = len < sizeof(buf) - 1 ? len : sizeof(buf) - 1;
        memcpy(buf, text, n);
        buf[n] = '\0';
        GError *err = NULL;
        gboolean ok = atspi_editable_text_set_text_contents(ed, buf, &err);
        if (err) { g_error_free(err); ok = FALSE; }
        g_object_unref(ed);
        if (!ok) return 0;
        AtspiText *txt = atspi_accessible_get_text_iface(a->refs[i]);
        if (txt) {
            gchar *got = atspi_text_get_text(txt, 0, (gint)n + 16, &err);
            if (err) { g_error_free(err); err = NULL; }
            int verified = (got != NULL && strcmp(got, buf) == 0);
            if (got) g_free(got);
            g_object_unref(txt);
            return verified;
        }
        return 1;
    }
    return 0;
}

/* ---- Wayland / XWayland / X11 + XDG Desktop Portal + AT-SPI 2 capability probe ---- */

static int dbus_has_name(DBusConnection *conn, const char *name) {
    if (!conn || !name) return 0;
    DBusError err;
    dbus_error_init(&err);
    dbus_bool_t has = dbus_bus_name_has_owner(conn, name, &err);
    if (dbus_error_is_set(&err)) {
        dbus_error_free(&err);
        return 0;
    }
    return has ? 1 : 0;
}

static int dbus_portal_has_iface(DBusConnection *conn, const char *iface) {
    if (!conn || !iface) return 0;
    DBusMessage *msg = dbus_message_new_method_call(
        "org.freedesktop.portal.Desktop",
        "/org/freedesktop/portal/desktop",
        "org.freedesktop.DBus.Properties",
        "Get"
    );
    if (!msg) return 0;
    const char *prop = "version";
    dbus_message_append_args(msg, DBUS_TYPE_STRING, &iface, DBUS_TYPE_STRING, &prop, DBUS_TYPE_INVALID);
    DBusError err;
    dbus_error_init(&err);
    DBusMessage *reply = dbus_connection_send_with_reply_and_block(conn, msg, 300, &err);
    dbus_message_unref(msg);
    if (dbus_error_is_set(&err)) {
        dbus_error_free(&err);
        if (reply) dbus_message_unref(reply);
        return 0;
    }
    int ok = (reply != NULL && dbus_message_get_type(reply) == DBUS_MESSAGE_TYPE_METHOD_RETURN);
    if (reply) dbus_message_unref(reply);
    return ok;
}

void odl_probe_capabilities(odl_caps *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    const char *wl = getenv("WAYLAND_DISPLAY");
    const char *disp = getenv("DISPLAY");
    const char *stype = getenv("XDG_SESSION_TYPE");
    int has_wl = (wl && wl[0] != '\0');
    int has_x = (disp && disp[0] != '\0');
    if (has_wl && has_x) out->session_type = 2; /* XWayland */
    else if (has_wl || (stype && strcmp(stype, "wayland") == 0)) out->session_type = 3; /* native Wayland */
    else if (has_x || (stype && strcmp(stype, "x11") == 0)) out->session_type = 1; /* X11 */
    else out->session_type = 0; /* headless */

    odl_x11 *x11 = odl_x11_open(0);
    if (x11) {
        out->x11_available = 1;
        out->xdamage = (uint8_t)x11->has_damage;
        out->xcomposite = (uint8_t)x11->has_composite;
        out->xtest = (uint8_t)x11->has_xtest;
        out->xshape = (uint8_t)x11->has_shape;
        odl_x11_close(x11);
    }

    DBusError err;
    dbus_error_init(&err);
    DBusConnection *bus = dbus_bus_get(DBUS_BUS_SESSION, &err);
    if (dbus_error_is_set(&err)) {
        dbus_error_free(&err);
        bus = NULL;
    }
    if (bus) {
        out->atspi_bus = (uint8_t)dbus_has_name(bus, "org.a11y.Bus");
        out->atspi_events = out->atspi_bus;
        out->portal_desktop = (uint8_t)dbus_has_name(bus, "org.freedesktop.portal.Desktop");
        if (out->portal_desktop) {
            out->portal_screencast = (uint8_t)dbus_portal_has_iface(bus, "org.freedesktop.portal.ScreenCast");
            out->portal_remote_desktop = (uint8_t)dbus_portal_has_iface(bus, "org.freedesktop.portal.RemoteDesktop");
            out->portal_screenshot = (uint8_t)dbus_portal_has_iface(bus, "org.freedesktop.portal.Screenshot");
        }
        dbus_connection_unref(bus);
    }

    const char *xdg_rt = getenv("XDG_RUNTIME_DIR");
    if (xdg_rt && xdg_rt[0]) {
        char pw_path[256];
        snprintf(pw_path, sizeof(pw_path), "%s/pipewire-0", xdg_rt);
        if (access(pw_path, F_OK) == 0) out->pipewire_runtime = 1;
    }
}
