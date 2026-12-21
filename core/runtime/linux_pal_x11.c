/*
 * X11 connection lifecycle and window, pointer and keyboard state queries.
 * Compiled only into the Linux runtime (never part of sans-I/O libmoonwake_core.a).
 */
#include "linux_pal_internal.h"
#include <X11/Xutil.h>
#include <X11/Xatom.h>
#include <X11/keysym.h>
#include <X11/extensions/XTest.h>
#include <X11/extensions/Xdamage.h>
#include <X11/extensions/Xcomposite.h>
#include <X11/extensions/shape.h>
#include <stdlib.h>
#include <string.h>

int odl_x11_ignore_errors(Display *d, XErrorEvent *e) {
    (void)d;
    (void)e;
    return 0;
}

void odl_copy_trunc(char *dst, uint8_t *dst_len, size_t cap, const char *src) {
    if (!src) { *dst_len = 0; return; }
    size_t n = strlen(src);
    if (n > cap) n = cap;
    memcpy(dst, src, n);
    *dst_len = (uint8_t)n;
}

int odl_clip_rect(int32_t *x, int32_t *y, int32_t *w, int32_t *h, int32_t max_w, int32_t max_h) {
    if (*w <= 0 || *h <= 0 || max_w <= 0 || max_h <= 0) return 0;
    int64_t x0 = *x, y0 = *y;
    int64_t x1 = x0 + (int64_t)*w, y1 = y0 + (int64_t)*h;
    if (x0 < 0) x0 = 0;
    if (y0 < 0) y0 = 0;
    if (x1 > max_w) x1 = max_w;
    if (y1 > max_h) y1 = max_h;
    if (x1 <= x0 || y1 <= y0) return 0;
    *x = (int32_t)x0;
    *y = (int32_t)y0;
    *w = (int32_t)(x1 - x0);
    *h = (int32_t)(y1 - y0);
    return 1;
}

static pthread_once_t x11_init_once = PTHREAD_ONCE_INIT;

static void init_x11_threads_impl(void) {
    XInitThreads();
    XSetErrorHandler(odl_x11_ignore_errors);
}

void odl_x11_init_threads(void) {
    pthread_once(&x11_init_once, init_x11_threads_impl);
}

odl_x11 *odl_x11_open(int enable_overlay) {
    odl_x11_init_threads();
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
    if (pthread_mutex_init(&c->overlay_mu, NULL) != 0) {
        XCloseDisplay(dpy);
        free(c);
        return NULL;
    }
    return c;
}

void odl_x11_close(odl_x11 *c) {
    if (!c) return;
    if (c->dpy) {
        odl_overlay_destroy(c);
        XCloseDisplay(c->dpy);
    }
    pthread_mutex_destroy(&c->overlay_mu);
    free(c);
}

void odl_x11_display_size(const odl_x11 *c, uint32_t *w, uint32_t *h) {
    if (!c) { *w = 1280; *h = 720; return; }
    *w = (uint32_t)c->width;
    *h = (uint32_t)c->height;
}

int32_t odl_window_pid(Display *dpy, Atom atom_wm_pid, Window w) {
    if (!w || w == None || atom_wm_pid == None) return 0;
    Atom actual_type = None;
    int actual_format = 0;
    unsigned long nitems = 0, bytes_after = 0;
    unsigned char *prop = NULL;
    if (XGetWindowProperty(dpy, w, atom_wm_pid, 0, 1, False, XA_CARDINAL,
                           &actual_type, &actual_format, &nitems, &bytes_after, &prop) == Success && prop) {
        /* Xlib returns format-32 items as unsigned long. */
        int32_t pid = (nitems > 0 && actual_type == XA_CARDINAL && actual_format == 32) ? (int32_t)(*(unsigned long *)prop) : 0;
        XFree(prop);
        return pid;
    }
    return 0;
}

void odl_window_title(Display *dpy, Atom atom_wm_name, Atom atom_utf8, Window w, char *buf, uint8_t *len, size_t cap) {
    *len = 0;
    if (!w || w == None) return;
    if (atom_wm_name != None && atom_utf8 != None) {
        Atom tt = None; int tf = 0; unsigned long tn = 0, tl = 0; unsigned char *td = NULL;
        if (XGetWindowProperty(dpy, w, atom_wm_name, 0, 64, False, atom_utf8, &tt, &tf, &tn, &tl, &td) == Success && td) {
            if (tn > 0 && tt == atom_utf8 && tf == 8) {
                size_t n = tn < cap ? (size_t)tn : cap;
                const char *nul = (const char *)memchr(td, '\0', n);
                if (nul) n = (size_t)(nul - (const char *)td);
                memcpy(buf, td, n);
                *len = (uint8_t)n;
            }
            XFree(td);
            if (*len > 0) return;
        }
    }
    char *wm_name = NULL;
    if (XFetchName(dpy, w, &wm_name) && wm_name) {
        odl_copy_trunc(buf, len, cap, wm_name);
        XFree(wm_name);
    }
}

void odl_window_app(Display *dpy, Window w, char *buf, uint8_t *len, size_t cap) {
    *len = 0;
    XClassHint ch;
    memset(&ch, 0, sizeof(ch));
    if (XGetClassHint(dpy, w, &ch)) {
        if (ch.res_class && ch.res_class[0]) odl_copy_trunc(buf, len, cap, ch.res_class);
        else if (ch.res_name && ch.res_name[0]) odl_copy_trunc(buf, len, cap, ch.res_name);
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
        if (nitems > 0 && actual_type == XA_WINDOW && actual_format == 32) {
            Window w = *(Window *)prop;
            *win_id = (uint64_t)w;
            *pid = odl_window_pid(c->dpy, c->atom_wm_pid, w);
        }
        XFree(prop);
        return *win_id != 0;
    }
    Window focus_w = None;
    int revert = 0;
    XGetInputFocus(c->dpy, &focus_w, &revert);
    if (focus_w != None && focus_w != PointerRoot) {
        *win_id = (uint64_t)focus_w;
        *pid = odl_window_pid(c->dpy, c->atom_wm_pid, focus_w);
        return 1;
    }
    return 0;
}

/* Reads a window list property from the root window; 1 with *data owned by the caller on success. */
static int read_client_list(odl_x11 *c, Atom prop, unsigned char **data, unsigned long *n, unsigned long *left) {
    *data = NULL;
    *n = 0;
    *left = 0;
    if (prop == None) return 0;
    Atom type = None;
    int fmt = 0;
    if (XGetWindowProperty(c->dpy, c->root, prop, 0, 256, False, XA_WINDOW, &type, &fmt, n, left, data) == Success &&
        type == XA_WINDOW && fmt == 32) {
        return 1;
    }
    if (*data) { XFree(*data); *data = NULL; }
    *n = 0;
    *left = 0;
    return 0;
}

/* List live top-level X11 windows in bottom-to-top stacking order via _NET_CLIENT_LIST_STACKING. */
size_t odl_list_windows(odl_x11 *c, odl_win_info *out, size_t cap, uint64_t *out_active_id, int *out_complete) {
    *out_active_id = 0;
    if (out_complete) *out_complete = 0;
    if (!c || !c->dpy || !out || cap == 0) return 0;
    int32_t apid = 0;
    odl_active_window(c, out_active_id, &apid);

    unsigned char *data = NULL;
    unsigned long n = 0, left = 0;
    if (!read_client_list(c, c->atom_client_list_stacking, &data, &n, &left) &&
        !read_client_list(c, c->atom_client_list, &data, &n, &left)) {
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
    pthread_mutex_lock(&c->overlay_mu);
    Window overlay_win = c->overlay_win;
    pthread_mutex_unlock(&c->overlay_mu);
    for (unsigned long i = 0; i < n; i++) {
        Window w = ws[i];
        if (w == None || w == overlay_win) continue;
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
        wi->pid = odl_window_pid(c->dpy, c->atom_wm_pid, w);
        wi->flags = ODL_WIN_VISIBLE;
        wi->x = rx;
        wi->y = ry;
        wi->w = attr.width;
        wi->h = attr.height;
        wi->z = (uint16_t)(count + 1);
        odl_window_title(c->dpy, c->atom_wm_name, c->atom_utf8_string, w, wi->title, &wi->title_len, sizeof(wi->title));
        odl_window_app(c->dpy, w, wi->app, &wi->app_len, sizeof(wi->app));
        count++;
    }
    XFree(data);
    if (out_complete && !truncated) *out_complete = 1;
    return count;
}

/* Walk up from child window to find the top-level window with _NET_WM_PID. */
static Window find_client_window(odl_x11 *c, Window w, int32_t *out_pid) {
    Window cur = w;
    for (int depth = 0; depth < 32 && cur != None && cur != c->root; depth++) {
        int32_t wp = odl_window_pid(c->dpy, c->atom_wm_pid, cur);
        if (wp != 0) {
            if (out_pid) *out_pid = wp;
            return cur;
        }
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
    if (win_id || pid) {
        int32_t cpid = 0;
        Window client = (child_ret != None) ? find_client_window(c, child_ret, &cpid) : None;
        if (win_id) *win_id = (uint64_t)client;
        if (pid) *pid = cpid;
    }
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
    if (!XTranslateCoordinates(c->dpy, (Window)win_id, c->root, 0, 0, &rx, &ry, &child)) return 0;
    *x = rx;
    *y = ry;
    *w = attr.width;
    *h = attr.height;
    return 1;
}
