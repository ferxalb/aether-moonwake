/*
 * AT-SPI 2 state shared by the accessibility shims (internal; never part of the public ABI).
 * All functions run on the AX worker thread only.
 */
#ifndef MOONWAKE_LINUX_PAL_AX_H
#define MOONWAKE_LINUX_PAL_AX_H

#include "linux_pal_internal.h"
#include <atspi/atspi.h>

/* Upper bound on element references kept for press/set_value after one snapshot. */
#define ODL_MAX_AX_REFS 2048
/* Upper bound on windows captured by one snapshot. */
#define ODL_MAX_TRACKED_WINS 8
/* Deepest element level visited below a window (root is depth 0). */
#define ODL_AX_MAX_DEPTH 16

typedef struct {
    uint64_t ids[ODL_MAX_AX_REFS];
    AtspiAccessible *refs[ODL_MAX_AX_REFS];
    size_t count;
    int initialized;
    Display *xd; /* private connection: canonical X11 window ID and origin lookup */
    int have_origin;
    int ox, oy;
    AtspiEventListener *listener;
    int events_registered;
    uint32_t events_registered_mask;
    uint32_t ev_count;
    uint32_t ev_flags; /* ODL_AX_EV_* */
    int32_t ev_last_pid;
} odl_ax;

/* Drops every element reference from the previous snapshot. */
void odl_ax_clear_refs(odl_ax *a);

/* SplitMix64 finalizer. */
uint64_t odl_mix64(uint64_t z);

/* Depth-first walk of node into out[*out_n..cap), recording references in a. */
void odl_ax_walk(odl_ax *a, AtspiAccessible *node, uint64_t parent_id, int32_t pid, uint8_t win_idx,
                 odl_ax_node *out, size_t cap, size_t *out_n, int depth);

#endif
