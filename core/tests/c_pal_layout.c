/*
 * Reports the C layout of the Linux PAL records so tests/pal_test.zig can compare it with pal_abi.zig.
 * Compiled with -std=c11 -Wall -Wextra -Werror on every host; the _Static_asserts in the header run here too.
 */
#include "../runtime/linux_pal_types.h"

size_t odl_test_pal_layout(size_t *out, size_t cap);

#define PUT(v) do { if (n < cap) out[n] = (v); n++; } while (0)

/* Writes sizes and offsets in the order tests/pal_test.zig expects; returns how many it has. */
size_t odl_test_pal_layout(size_t *out, size_t cap) {
    size_t n = 0;
    PUT(sizeof(odl_rect));
    PUT(sizeof(odl_win_info));
    PUT(offsetof(odl_win_info, z));
    PUT(offsetof(odl_win_info, title));
    PUT(offsetof(odl_win_info, app));
    PUT(sizeof(odl_ax_node));
    PUT(offsetof(odl_ax_node, label));
    PUT(offsetof(odl_ax_node, value));
    PUT(offsetof(odl_ax_node, win_idx));
    PUT(sizeof(odl_ax_win));
    PUT(offsetof(odl_ax_win, node_start));
    PUT(offsetof(odl_ax_win, app));
    PUT(offsetof(odl_ax_win, title));
    PUT(sizeof(odl_caps));
    PUT(offsetof(odl_caps, pipewire_runtime));
    return n;
}
