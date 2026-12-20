/*
 * Flat structs and codes exchanged between the Linux C shims and runtime/linux_abi.zig (internal; not public ABI).
 * Depends only on <stdint.h>/<stddef.h> so layout checks compile on every host. Every size and offset asserted
 * here is asserted identically in runtime/linux_abi.zig.
 */
#ifndef MOONWAKE_LINUX_PAL_TYPES_H
#define MOONWAKE_LINUX_PAL_TYPES_H

#include <stddef.h>
#include <stdint.h>

/* Screen rectangle in root-window pixels. */
typedef struct {
    int32_t x, y, w, h;
} odl_rect;

/* Window flag bits in odl_win_info.flags. */
enum {
    ODL_WIN_VISIBLE = 1u << 0,
    ODL_WIN_CLOSED = 1u << 3
};

/* One top-level X11 window; strings are byte-counted, not NUL-terminated. */
typedef struct {
    uint64_t window_id;
    int32_t pid;
    uint32_t flags;
    int32_t x, y, w, h;
    uint16_t z;
    uint8_t title_len;
    uint8_t app_len;
    char title[128];
    char app[64];
} odl_win_info;

/* One AT-SPI 2 element; strings are byte-counted, not NUL-terminated. */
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

/* One AT-SPI 2 window and its node range [node_start, node_start + node_count). */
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

/* Session kinds in odl_caps.session_type. */
enum {
    ODL_SESSION_HEADLESS = 0,
    ODL_SESSION_X11 = 1,
    ODL_SESSION_XWAYLAND = 2,
    ODL_SESSION_WAYLAND = 3
};

typedef struct {
    uint32_t session_type;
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

/* Role codes; match elements.zig and mac.Role. */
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

/* Element flag bits in odl_ax_node.flags. */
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
    ODL_AX_MODAL = 1u << 11,
    ODL_AX_VALUE_TRUNC = 1u << 13
};

/* Event class bits reported by odl_ax_pump_events. */
enum {
    ODL_AX_EV_STATE = 1u << 0,
    ODL_AX_EV_TEXT = 1u << 1,
    ODL_AX_EV_TREE = 1u << 2,
    ODL_AX_EV_WINDOW = 1u << 3,
    ODL_AX_EV_BOUNDS = 1u << 4
};

_Static_assert(sizeof(odl_rect) == 16, "odl_rect size");

_Static_assert(sizeof(odl_win_info) == 232, "odl_win_info size");
_Static_assert(_Alignof(odl_win_info) == 8, "odl_win_info align");
_Static_assert(offsetof(odl_win_info, pid) == 8, "odl_win_info.pid");
_Static_assert(offsetof(odl_win_info, flags) == 12, "odl_win_info.flags");
_Static_assert(offsetof(odl_win_info, x) == 16, "odl_win_info.x");
_Static_assert(offsetof(odl_win_info, h) == 28, "odl_win_info.h");
_Static_assert(offsetof(odl_win_info, z) == 32, "odl_win_info.z");
_Static_assert(offsetof(odl_win_info, title_len) == 34, "odl_win_info.title_len");
_Static_assert(offsetof(odl_win_info, app_len) == 35, "odl_win_info.app_len");
_Static_assert(offsetof(odl_win_info, title) == 36, "odl_win_info.title");
_Static_assert(offsetof(odl_win_info, app) == 164, "odl_win_info.app");

_Static_assert(sizeof(odl_ax_node) == 208, "odl_ax_node size");
_Static_assert(_Alignof(odl_ax_node) == 8, "odl_ax_node align");
_Static_assert(offsetof(odl_ax_node, parent) == 8, "odl_ax_node.parent");
_Static_assert(offsetof(odl_ax_node, role) == 16, "odl_ax_node.role");
_Static_assert(offsetof(odl_ax_node, flags) == 20, "odl_ax_node.flags");
_Static_assert(offsetof(odl_ax_node, x) == 24, "odl_ax_node.x");
_Static_assert(offsetof(odl_ax_node, h) == 36, "odl_ax_node.h");
_Static_assert(offsetof(odl_ax_node, label) == 40, "odl_ax_node.label");
_Static_assert(offsetof(odl_ax_node, label_len) == 104, "odl_ax_node.label_len");
_Static_assert(offsetof(odl_ax_node, value) == 105, "odl_ax_node.value");
_Static_assert(offsetof(odl_ax_node, value_len) == 201, "odl_ax_node.value_len");
_Static_assert(offsetof(odl_ax_node, actionable) == 202, "odl_ax_node.actionable");
_Static_assert(offsetof(odl_ax_node, win_idx) == 203, "odl_ax_node.win_idx");

_Static_assert(sizeof(odl_ax_win) == 232, "odl_ax_win size");
_Static_assert(_Alignof(odl_ax_win) == 8, "odl_ax_win align");
_Static_assert(offsetof(odl_ax_win, pid) == 8, "odl_ax_win.pid");
_Static_assert(offsetof(odl_ax_win, x) == 12, "odl_ax_win.x");
_Static_assert(offsetof(odl_ax_win, h) == 24, "odl_ax_win.h");
_Static_assert(offsetof(odl_ax_win, node_start) == 28, "odl_ax_win.node_start");
_Static_assert(offsetof(odl_ax_win, node_count) == 32, "odl_ax_win.node_count");
_Static_assert(offsetof(odl_ax_win, active) == 36, "odl_ax_win.active");
_Static_assert(offsetof(odl_ax_win, app_len) == 37, "odl_ax_win.app_len");
_Static_assert(offsetof(odl_ax_win, title_len) == 38, "odl_ax_win.title_len");
_Static_assert(offsetof(odl_ax_win, app) == 39, "odl_ax_win.app");
_Static_assert(offsetof(odl_ax_win, title) == 103, "odl_ax_win.title");

_Static_assert(sizeof(odl_caps) == 16, "odl_caps size");
_Static_assert(offsetof(odl_caps, x11_available) == 4, "odl_caps.x11_available");
_Static_assert(offsetof(odl_caps, pipewire_runtime) == 15, "odl_caps.pipewire_runtime");

#endif
