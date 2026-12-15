/*
 * Linux X11 + XDamage + XTest + XShape + AT-SPI 2 platform interop layer for OpenDive runtime.
 * Compiled only into the Linux runtime (never part of sans-I/O libdive.a).
 */
#define _POSIX_C_SOURCE 200809L
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/Xatom.h>
#include <X11/keysym.h>
#include <X11/extensions/XTest.h>
#include <X11/extensions/Xdamage.h>
#include <X11/extensions/shape.h>
#include <atspi/atspi.h>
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
} odl_ax_node;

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
    ODL_AX_FOCUSABLE = 1u << 10,
    ODL_AX_MODAL = 1u << 11
};

static int x11_err_handler(Display *d, XErrorEvent *e) {
    (void)d;
    (void)e;
    return 0;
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
        /* Input passthrough: empty ShapeInput region so human clicks pass straight through. */
        XShapeCombineRectangles(dpy, c->overlay_win, ShapeInput, 0, 0, NULL, 0, ShapeSet, 0);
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
    /* Shape the overlay window to a crisp arrow polygon (plus ring on click_pulse). */
    XPoint arrow_outer[7] = {
        {0, 0}, {0, 19}, {5, 14}, {9, 22}, {12, 20}, {8, 12}, {15, 12}
    };
    XPoint arrow_inner[7] = {
        {2, 3}, {2, 15}, {5, 12}, {9, 19}, {10, 18}, {6, 10}, {12, 10}
    };
    /* White outline */
    XSetForeground(c->dpy, c->overlay_gc, WhitePixel(c->dpy, c->screen));
    XFillPolygon(c->dpy, c->overlay_win, c->overlay_gc, arrow_outer, 7, Nonconvex, CoordModeOrigin);
    /* Dark pointer fill */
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
    uint32_t sw = (uint32_t)img->width;
    uint32_t sh = (uint32_t)img->height;
    for (uint32_t y = 0; y < model_h; y++) {
        uint32_t sy = (uint32_t)(((uint64_t)y * sh) / model_h);
        uint8_t *row = dst + (size_t)y * model_w * 4;
        for (uint32_t x = 0; x < model_w; x++) {
            uint32_t sx = (uint32_t)(((uint64_t)x * sw) / model_w);
            unsigned long px = XGetPixel(img, (int)sx, (int)sy);
            row[x * 4 + 0] = (uint8_t)(px & 0xFF);
            row[x * 4 + 1] = (uint8_t)((px >> 8) & 0xFF);
            row[x * 4 + 2] = (uint8_t)((px >> 16) & 0xFF);
            row[x * 4 + 3] = 0xFF;
        }
    }
    XDestroyImage(img);
    return 1;
}

static int32_t get_window_pid(odl_x11 *c, Window w) {
    if (!w || w == None) return 0;
    Atom actual_type = None;
    int actual_format = 0;
    unsigned long nitems = 0, bytes_after = 0;
    unsigned char *prop = NULL;
    if (XGetWindowProperty(c->dpy, w, c->atom_wm_pid, 0, 1, False, XA_CARDINAL,
                           &actual_type, &actual_format, &nitems, &bytes_after, &prop) == Success && prop) {
        int32_t pid = (nitems > 0) ? (int32_t)(*(unsigned long *)prop) : 0;
        XFree(prop);
        return pid;
    }
    return 0;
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

int odl_bg_scroll(odl_x11 *c, uint64_t win_id, int32_t rx, int32_t ry, int32_t dx, int32_t dy) {
    if (!c || !c->dpy || !win_id) return 0;
    Window w = (Window)win_id;
    int32_t wx = 0, wy = 0, ww = 0, wh = 0;
    if (!odl_window_bounds(c, win_id, &wx, &wy, &ww, &wh)) return 0;
    unsigned int xbtn = (dy >= 0) ? 5 : 4;
    if (dx != 0 && dy == 0) xbtn = (dx >= 0) ? 7 : 6;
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
    XFlush(c->dpy);
    return 1;
}

int odl_bg_key(odl_x11 *c, uint64_t win_id, uint32_t keysym, uint32_t mods) {
    if (!c || !c->dpy || !win_id) return 0;
    Window w = (Window)win_id;
    KeyCode kc = XKeysymToKeycode(c->dpy, (KeySym)keysym);
    if (kc == 0) return 0;
    unsigned int state = 0;
    if (mods & 2) state |= ShiftMask;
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

void odl_fg_key(odl_x11 *c, uint32_t keysym, uint32_t mods) {
    if (!c || !c->dpy) return;
    KeyCode kc = XKeysymToKeycode(c->dpy, (KeySym)keysym);
    if (kc == 0) return;
    KeyCode shift = XKeysymToKeycode(c->dpy, XK_Shift_L);
    KeyCode ctrl = XKeysymToKeycode(c->dpy, XK_Control_L);
    if ((mods & 2) && shift) XTestFakeKeyEvent(c->dpy, shift, True, CurrentTime);
    if ((mods & 8) && ctrl) XTestFakeKeyEvent(c->dpy, ctrl, True, CurrentTime);
    XTestFakeKeyEvent(c->dpy, kc, True, CurrentTime);
    XTestFakeKeyEvent(c->dpy, kc, False, CurrentTime);
    if ((mods & 8) && ctrl) XTestFakeKeyEvent(c->dpy, ctrl, False, CurrentTime);
    if ((mods & 2) && shift) XTestFakeKeyEvent(c->dpy, shift, False, CurrentTime);
    XFlush(c->dpy);
}

/* ---- AT-SPI 2 background semantic accessibility (works on unfocused background windows!) ---- */

#define ODL_MAX_AX_REFS 2048

typedef struct {
    uint64_t ids[ODL_MAX_AX_REFS];
    AtspiAccessible *refs[ODL_MAX_AX_REFS];
    size_t count;
    int initialized;
    Display *xd;       /* private connection: window origin lookup only */
    int have_origin;   /* 1 when the toplevel's screen origin is known */
    int ox, oy;        /* toplevel client origin in screen pixels */
} odl_ax;

static uint32_t map_atspi_role(AtspiRole r) {
    switch (r) {
        case ATSPI_ROLE_FRAME:
        case ATSPI_ROLE_DIALOG:
        case ATSPI_ROLE_WINDOW: return ODL_ROLE_WINDOW;
        case ATSPI_ROLE_PUSH_BUTTON:
        case ATSPI_ROLE_TOGGLE_BUTTON: return ODL_ROLE_BUTTON;
        case ATSPI_ROLE_TEXT:
        case ATSPI_ROLE_ENTRY: return ODL_ROLE_TEXT_FIELD;
        case ATSPI_ROLE_PASSWORD_TEXT: return ODL_ROLE_SECURE_FIELD;
        case ATSPI_ROLE_LABEL: return ODL_ROLE_STATIC_TEXT;
        case ATSPI_ROLE_CHECK_BOX: return ODL_ROLE_CHECKBOX;
        case ATSPI_ROLE_RADIO_BUTTON: return ODL_ROLE_RADIO;
        case ATSPI_ROLE_COMBO_BOX: return ODL_ROLE_POPUP;
        case ATSPI_ROLE_MENU_ITEM: return ODL_ROLE_MENU_ITEM;
        case ATSPI_ROLE_LINK: return ODL_ROLE_LINK;
        case ATSPI_ROLE_SCROLL_PANE: return ODL_ROLE_SCROLL_AREA;
        case ATSPI_ROLE_PANEL:
        case ATSPI_ROLE_FILLER:
        case ATSPI_ROLE_TOOL_BAR: return ODL_ROLE_GROUP;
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

/* splitmix64 finalizer: ids built by XOR-ing small integers into the seed collide for sibling controls
 * (index 3 + "7" == index 12 + "8"), so every component is mixed before the name is hashed. */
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

odl_ax *odl_ax_create(void) {
    odl_ax *a = (odl_ax *)calloc(1, sizeof(odl_ax));
    if (!a) return NULL;
    if (atspi_init() == 0 || atspi_init() == 1) {
        a->initialized = 1;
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
    odl_ax_clear_refs(a);
    free(a);
}

static void copy_trunc(char *dst, uint8_t *dst_len, size_t cap, const char *src) {
    if (!src) { *dst_len = 0; return; }
    size_t n = strlen(src);
    if (n > cap) n = cap;
    memcpy(dst, src, n);
    *dst_len = (uint8_t)n;
}

static void walk_atspi(
    odl_ax *a,
    AtspiAccessible *node,
    uint64_t parent_id,
    int32_t pid,
    odl_ax_node *out,
    size_t cap,
    size_t *out_n,
    int depth
) {
    if (!node || *out_n >= cap || a->count >= ODL_MAX_AX_REFS || depth > 14) return;
    GError *err = NULL;
    AtspiRole role = atspi_accessible_get_role(node, &err);
    if (err) { g_error_free(err); err = NULL; }
    gchar *name = atspi_accessible_get_name(node, &err);
    if (err) { g_error_free(err); err = NULL; }

    /* Stable element id from (pid, parent_id, role, name, index-in-parent) */
    gint idx_in_parent = atspi_accessible_get_index_in_parent(node, &err);
    if (err) { g_error_free(err); err = NULL; idx_in_parent = 0; }
    uint64_t id = hash_str64(name ? name : "", mix64(mix64(((uint64_t)(uint32_t)pid << 32) ^ (uint64_t)(uint32_t)idx_in_parent) ^ mix64(parent_id) ^ ((uint64_t)role << 40)));

    odl_ax_node *nd = &out[*out_n];
    memset(nd, 0, sizeof(*nd));
    nd->id = id;
    nd->parent = parent_id;
    nd->role = map_atspi_role(role);
    copy_trunc(nd->label, &nd->label_len, sizeof(nd->label), name);
    if (name) g_free(name);

    /* States: enabled, focused, password/secure */
    AtspiStateSet *ss = atspi_accessible_get_state_set(node);
    if (ss) {
        /* SENSITIVE is the discriminator: some toolkits never set ENABLED, and a widget lacking SENSITIVE does not
         * accept input whatever ENABLED says. */
        if (atspi_state_set_contains(ss, ATSPI_STATE_SENSITIVE)) nd->flags |= ODL_AX_ENABLED;
        if (atspi_state_set_contains(ss, ATSPI_STATE_SHOWING)) nd->flags |= ODL_AX_SHOWING;
        if (atspi_state_set_contains(ss, ATSPI_STATE_CHECKED)) nd->flags |= ODL_AX_CHECKED;
        if (atspi_state_set_contains(ss, ATSPI_STATE_SELECTED)) nd->flags |= ODL_AX_SELECTED;
        if (atspi_state_set_contains(ss, ATSPI_STATE_EXPANDED)) nd->flags |= ODL_AX_EXPANDED;
        if (atspi_state_set_contains(ss, ATSPI_STATE_EDITABLE)) nd->flags |= ODL_AX_EDITABLE;
        if (atspi_state_set_contains(ss, ATSPI_STATE_FOCUSABLE)) nd->flags |= ODL_AX_FOCUSABLE;
        if (atspi_state_set_contains(ss, ATSPI_STATE_MODAL)) nd->flags |= ODL_AX_MODAL;
        if (atspi_state_set_contains(ss, ATSPI_STATE_FOCUSED)) {
            nd->flags |= ODL_AX_FOCUSED;
        }
        g_object_unref(ss);
    }
    if (nd->role == ODL_ROLE_SECURE_FIELD) nd->flags |= ODL_AX_SECURE;
    if (nd->role != ODL_ROLE_OTHER && nd->role != ODL_ROLE_GROUP) nd->flags |= ODL_AX_AUTHORITATIVE;

    /* Screen geometry via AtspiComponent */
    AtspiComponent *comp = atspi_accessible_get_component_iface(node);
    if (comp) {
        /* Window-relative extents plus the toplevel's X11 origin: toolkits that cannot know their screen position
         * (GTK 4 on X11 reports 0,0) still describe positions inside their own window correctly. */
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

    /* Value for non-secure text fields */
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
            walk_atspi(a, kid, id, pid, out, cap, out_n, depth + 1);
            g_object_unref(kid);
        }
    }
}

/* Screen origin of the client window owned by `pid` (preferring a matching title) via EWMH _NET_CLIENT_LIST. */
static int odl_find_origin(odl_ax *a, int32_t pid, const char *title, int *ox, int *oy) {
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
    Atom type; int fmt; unsigned long n = 0, left = 0; unsigned char *data = NULL;
    if (XGetWindowProperty(d, root, list, 0, 1024, False, XA_WINDOW, &type, &fmt, &n, &left, &data) != Success || !data) return 0;
    Window *ws = (Window *)data;
    int found = 0, best = -1;
    for (unsigned long i = 0; i < n; i++) {
        unsigned char *pd = NULL; unsigned long pn = 0, pl = 0; Atom pt; int pf;
        int wpid = 0;
        if (apid != None && XGetWindowProperty(d, ws[i], apid, 0, 1, False, XA_CARDINAL, &pt, &pf, &pn, &pl, &pd) == Success && pd) {
            if (pn == 1) wpid = (int)*(unsigned long *)pd;
            XFree(pd);
        }
        if (wpid != pid) continue;
        int score = 1;
        if (title && title[0] && aname != None && utf8 != None) {
            unsigned char *td = NULL; unsigned long tn = 0, tl = 0; Atom tt; int tf;
            if (XGetWindowProperty(d, ws[i], aname, 0, 64, False, utf8, &tt, &tf, &tn, &tl, &td) == Success && td) {
                if (strstr((const char *)td, title) != NULL) score = 2;
                XFree(td);
            }
        }
        if (score > best) {
            Window child; int x = 0, y = 0;
            if (XTranslateCoordinates(d, ws[i], root, 0, 0, &x, &y, &child)) {
                *ox = x; *oy = y; best = score; found = 1;
            }
        }
    }
    XFree(data);
    return found;
}

/* Snapshot a specific target app/window (by target_pid if > 0, or target_title substring, or active window).
 * Works on unfocused background windows! */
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
    if (!a || !a->initialized) return 0;
    odl_ax_clear_refs(a);
    AtspiAccessible *desktop = atspi_get_desktop(0);
    if (!desktop) return 0;
    GError *err = NULL;
    gint n_apps = atspi_accessible_get_child_count(desktop, &err);
    if (err) { g_error_free(err); err = NULL; g_object_unref(desktop); return 0; }

    AtspiAccessible *chosen_win = NULL;
    int32_t chosen_pid = 0;
    char chosen_app[64] = {0};
    char chosen_title[128] = {0};

    for (gint i = 0; i < n_apps && !chosen_win; i++) {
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
            int match = 0;
            if (target_pid > 0 && app_pid == target_pid) {
                match = 1;
            } else if (target_title && target_title[0] != '\0' && wtitle && strstr(wtitle, target_title) != NULL) {
                match = 1;
            } else if (target_pid <= 0 && (!target_title || target_title[0] == '\0')) {
                AtspiStateSet *ss = atspi_accessible_get_state_set(win);
                if (ss) {
                    if (atspi_state_set_contains(ss, ATSPI_STATE_ACTIVE)) match = 1;
                    g_object_unref(ss);
                }
            }
            if (match) {
                chosen_win = win;
                g_object_ref(chosen_win);
                chosen_pid = app_pid;
                if (aname) strncpy(chosen_app, aname, sizeof(chosen_app) - 1);
                if (wtitle) strncpy(chosen_title, wtitle, sizeof(chosen_title) - 1);
                if (wtitle) g_free(wtitle);
                g_object_unref(win);
                break;
            }
            if (wtitle) g_free(wtitle);
            g_object_unref(win);
        }
        if (aname) g_free(aname);
        g_object_unref(app);
    }
    g_object_unref(desktop);

    if (!chosen_win) return 0;
    *out_pid = chosen_pid;
    *out_win_id = hash_str64(chosen_title, ((uint64_t)(uint32_t)chosen_pid << 32) ^ 0xA75B1ULL);
    copy_trunc(app_buf, app_len, 64, chosen_app);
    copy_trunc(title_buf, title_len, 128, chosen_title);
    a->have_origin = odl_find_origin(a, chosen_pid, chosen_title, &a->ox, &a->oy);
    size_t n_nodes = 0;
    walk_atspi(a, chosen_win, 0, chosen_pid, out, cap, &n_nodes, 0);
    g_object_unref(chosen_win);
    return n_nodes;
}

/* Execute semantic background press via AT-SPI2 AtspiAction (no physical pointer move, no focus steal). */
int odl_ax_press(odl_ax *a, uint64_t id) {
    if (!a || !a->initialized) return 0;
    for (size_t i = 0; i < a->count; i++) {
        if (a->ids[i] != id || !a->refs[i]) continue;
        AtspiAction *act = atspi_accessible_get_action_iface(a->refs[i]);
        if (!act) return 0;
        GError *err = NULL;
        gboolean ok = atspi_action_do_action(act, 0, &err);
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
        /* Read-back verification */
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
