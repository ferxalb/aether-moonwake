/*
 * Synthetic X11 input. Background input uses XSendEvent to one window and never moves the pointer or focus;
 * foreground input uses XTest and is only called when explicitly authorized.
 * Compiled only into the Linux runtime (never part of sans-I/O libmoonwake_core.a).
 */
#include "linux_pal_internal.h"
#include <X11/keysym.h>
#include <X11/extensions/XTest.h>
#include <string.h>

/* Modifier bits in the `mods` argument; match the runtime's key encoding. */
enum { ODL_MOD_SUPER = 1u, ODL_MOD_SHIFT = 2u, ODL_MOD_ALT = 4u, ODL_MOD_CTRL = 8u };

/* Most wheel ticks sent for one scroll request. */
#define ODL_MAX_SCROLL_TICKS 10
/* Scroll delta units per wheel tick. */
#define ODL_SCROLL_UNITS_PER_TICK 40

/* Maps the runtime button code (0 left, 1 right, 2 middle) to an X11 button number. */
static unsigned int x11_button(uint32_t button) {
    return (button == 1) ? Button3 : (button == 2 ? Button2 : Button1);
}

static unsigned int x11_button_mask(unsigned int xbtn) {
    switch (xbtn) {
        case Button2: return Button2Mask;
        case Button3: return Button3Mask;
        default: return Button1Mask;
    }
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

static int scroll_ticks(int32_t delta) {
    int64_t mag = delta < 0 ? -(int64_t)delta : (int64_t)delta;
    if (mag == 0) return 0;
    int64_t ticks = (mag + ODL_SCROLL_UNITS_PER_TICK - 1) / ODL_SCROLL_UNITS_PER_TICK;
    if (ticks > ODL_MAX_SCROLL_TICKS) ticks = ODL_MAX_SCROLL_TICKS;
    return (int)ticks;
}

/* Wheel button for a scroll: vertical wins over horizontal. */
static unsigned int scroll_button(int32_t dx, int32_t dy) {
    return (dy != 0) ? ((dy > 0) ? 5u : 4u) : ((dx > 0) ? 7u : 6u);
}

/* Sends press then release of xbtn at root point (rx, ry) to window w whose origin is (wx, wy). */
static void send_button(odl_x11 *c, Window w, int32_t wx, int32_t wy, int32_t rx, int32_t ry,
                        unsigned int xbtn, unsigned int release_state) {
    XEvent ev;
    memset(&ev, 0, sizeof(ev));
    ev.xbutton.type = ButtonPress;
    ev.xbutton.display = c->dpy;
    ev.xbutton.window = w;
    ev.xbutton.root = c->root;
    ev.xbutton.subwindow = None;
    ev.xbutton.time = CurrentTime;
    ev.xbutton.x = rx - wx;
    ev.xbutton.y = ry - wy;
    ev.xbutton.x_root = rx;
    ev.xbutton.y_root = ry;
    ev.xbutton.button = xbtn;
    ev.xbutton.same_screen = True;
    XSendEvent(c->dpy, w, True, ButtonPressMask, &ev);
    ev.xbutton.type = ButtonRelease;
    ev.xbutton.state = release_state;
    XSendEvent(c->dpy, w, True, ButtonReleaseMask, &ev);
}

int odl_bg_click(odl_x11 *c, uint64_t win_id, int32_t rx, int32_t ry, uint32_t button, uint32_t count) {
    if (!c || !c->dpy || !win_id) return 0;
    if (count > 4) count = 4;
    int32_t wx = 0, wy = 0, ww = 0, wh = 0;
    if (!odl_window_bounds(c, win_id, &wx, &wy, &ww, &wh)) return 0;
    unsigned int xbtn = x11_button(button);
    /* A release event carries the state before release: the released button is still down. */
    unsigned int state = x11_button_mask(xbtn);
    for (uint32_t i = 0; i < count; i++) send_button(c, (Window)win_id, wx, wy, rx, ry, xbtn, state);
    XFlush(c->dpy);
    return 1;
}

int odl_bg_scroll(odl_x11 *c, uint64_t win_id, int32_t rx, int32_t ry, int32_t dx, int32_t dy) {
    if (!c || !c->dpy || !win_id) return 0;
    int32_t wx = 0, wy = 0, ww = 0, wh = 0;
    if (!odl_window_bounds(c, win_id, &wx, &wy, &ww, &wh)) return 0;
    int ticks = (dy != 0) ? scroll_ticks(dy) : scroll_ticks(dx);
    if (ticks == 0) return 1;
    unsigned int xbtn = scroll_button(dx, dy);
    for (int i = 0; i < ticks; i++) send_button(c, (Window)win_id, wx, wy, rx, ry, xbtn, 0);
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
    if ((mods & ODL_MOD_SHIFT) || auto_shift) state |= ShiftMask;
    if (mods & ODL_MOD_CTRL) state |= ControlMask;
    if (mods & ODL_MOD_ALT) state |= Mod1Mask;
    if (mods & ODL_MOD_SUPER) state |= Mod4Mask;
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

void odl_fg_move(odl_x11 *c, int32_t x, int32_t y) {
    if (!c || !c->dpy || !c->has_xtest) return;
    XTestFakeMotionEvent(c->dpy, c->screen, x, y, CurrentTime);
    XFlush(c->dpy);
}

void odl_fg_click(odl_x11 *c, int32_t x, int32_t y, uint32_t button, uint32_t count) {
    if (!c || !c->dpy || !c->has_xtest) return;
    if (count > 4) count = 4;
    unsigned int xbtn = x11_button(button);
    XTestFakeMotionEvent(c->dpy, c->screen, x, y, CurrentTime);
    for (uint32_t i = 0; i < count; i++) {
        XTestFakeButtonEvent(c->dpy, xbtn, True, CurrentTime);
        XTestFakeButtonEvent(c->dpy, xbtn, False, CurrentTime);
    }
    XFlush(c->dpy);
}

void odl_fg_scroll(odl_x11 *c, int32_t x, int32_t y, int32_t dx, int32_t dy) {
    if (!c || !c->dpy || !c->has_xtest) return;
    int ticks = (dy != 0) ? scroll_ticks(dy) : scroll_ticks(dx);
    if (ticks == 0) return;
    unsigned int xbtn = scroll_button(dx, dy);
    XTestFakeMotionEvent(c->dpy, c->screen, x, y, CurrentTime);
    for (int i = 0; i < ticks; i++) {
        XTestFakeButtonEvent(c->dpy, xbtn, True, CurrentTime);
        XTestFakeButtonEvent(c->dpy, xbtn, False, CurrentTime);
    }
    XFlush(c->dpy);
}

void odl_fg_key(odl_x11 *c, uint32_t keysym, uint32_t mods) {
    if (!c || !c->dpy || !c->has_xtest) return;
    KeyCode kc = 0;
    int auto_shift = keysym_needs_shift(c->dpy, (KeySym)keysym, &kc);
    if (kc == 0) return;
    KeyCode shift = XKeysymToKeycode(c->dpy, XK_Shift_L);
    KeyCode ctrl = XKeysymToKeycode(c->dpy, XK_Control_L);
    KeyCode alt = XKeysymToKeycode(c->dpy, XK_Alt_L);
    KeyCode super = XKeysymToKeycode(c->dpy, XK_Super_L);
    int use_shift = ((mods & ODL_MOD_SHIFT) != 0 || auto_shift) && shift != 0;
    int use_ctrl = (mods & ODL_MOD_CTRL) != 0 && ctrl != 0;
    int use_alt = (mods & ODL_MOD_ALT) != 0 && alt != 0;
    int use_super = (mods & ODL_MOD_SUPER) != 0 && super != 0;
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

void odl_fg_button(odl_x11 *c, uint32_t button, int down) {
    if (!c || !c->dpy || !c->has_xtest) return;
    XTestFakeButtonEvent(c->dpy, x11_button(button), down ? True : False, CurrentTime);
    XFlush(c->dpy);
}
