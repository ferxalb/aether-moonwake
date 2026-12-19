/*
 * Shared X11 connection state for the Linux platform shims (internal; never part of the public ABI).
 */
#ifndef MOONWAKE_LINUX_PAL_X11_H
#define MOONWAKE_LINUX_PAL_X11_H

#include <X11/Xlib.h>
#include <pthread.h>
#include <stdint.h>

/* Upper bound on agent cursor overlay frames held as server-side pixmaps. */
#define ODL_OVERLAY_MAX_FRAMES 16u
/* Upper bound on one overlay frame side in pixels. */
#define ODL_OVERLAY_MAX_SIDE 256u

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
    /* Optional agent cursor overlay: shaped, input-transparent, excluded from capture. */
    pthread_mutex_t overlay_mu;
    int overlay_enabled;
    int overlay_mapped;
    Window overlay_win;
    Colormap overlay_cmap;
    Pixmap overlay_pix[ODL_OVERLAY_MAX_FRAMES];
    Pixmap overlay_mask[ODL_OVERLAY_MAX_FRAMES];
    uint32_t overlay_frames;
    uint32_t overlay_frame;
    int32_t overlay_hot;
    int32_t overlay_x;
    int32_t overlay_y;
} odl_x11;

/* Releases every overlay resource; safe to call when none were created. */
void odl_overlay_destroy(odl_x11 *c);

#endif
