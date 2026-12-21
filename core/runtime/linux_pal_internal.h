/*
 * Helpers shared by the Linux X11 shims (internal; never part of the public ABI).
 */
#ifndef MOONWAKE_LINUX_PAL_INTERNAL_H
#define MOONWAKE_LINUX_PAL_INTERNAL_H

#define _POSIX_C_SOURCE 200809L
#include <X11/Xlib.h>
#include <stddef.h>
#include <stdint.h>

#include "linux_pal_types.h"
#include "linux_pal_x11.h"

/* Opens the shared X11 connection (NULL without a display); enable_overlay allows the agent cursor overlay. */
odl_x11 *odl_x11_open(int enable_overlay);

/* Destroys the overlay, closes the connection and frees c; NULL is ignored. */
void odl_x11_close(odl_x11 *c);

/* Initializes Xlib threading and the non-fatal error handler exactly once across worker threads. */
void odl_x11_init_threads(void);

/* X error handler that ignores errors: windows may vanish between any two requests. */
int odl_x11_ignore_errors(Display *d, XErrorEvent *e);

/* Copies at most cap bytes of a NUL-terminated src (NULL means empty); cap must be <= 255. */
void odl_copy_trunc(char *dst, uint8_t *dst_len, size_t cap, const char *src);

/* _NET_WM_PID of w, or 0 when absent. */
int32_t odl_window_pid(Display *dpy, Atom atom_wm_pid, Window w);

/* _NET_WM_NAME (UTF-8) of w, falling back to WM_NAME; *len is 0 when neither is set. */
void odl_window_title(Display *dpy, Atom atom_wm_name, Atom atom_utf8, Window w, char *buf, uint8_t *len, size_t cap);

/* WM_CLASS class (or instance) name of w; *len is 0 when absent. */
void odl_window_app(Display *dpy, Window w, char *buf, uint8_t *len, size_t cap);

/* Root-relative bounds of win_id; 0 when the window no longer exists. */
int odl_window_bounds(odl_x11 *c, uint64_t win_id, int32_t *x, int32_t *y, int32_t *w, int32_t *h);

/* Clips the rectangle (*x, *y, *w, *h) to [0, max_w) x [0, max_h) without signed overflow; 0 when empty. */
int odl_clip_rect(int32_t *x, int32_t *y, int32_t *w, int32_t *h, int32_t max_w, int32_t max_h);

#endif
