/*
 * Bounded depth-first walk of one AT-SPI 2 window into flat odl_ax_node records with stable element IDs.
 * Runs on the AX worker thread. Compiled only into the Linux runtime.
 */
#include "linux_pal_ax.h"
#include <string.h>

/* Most text bytes read from an editable field per element (odl_ax_node.value capacity). */
#define ODL_AX_VALUE_CHARS 96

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

/* FNV-1a over s, seeded; the low bit is forced so a valid ID is never 0. */
static uint64_t hash_str64(const char *s, uint64_t seed) {
    uint64_t h = seed ^ 0xcbf29ce484222325ULL;
    if (!s) return h | 1ULL;
    while (*s) {
        h ^= (uint8_t)(*s++);
        h *= 0x100000001b3ULL;
    }
    return h | 1ULL;
}

static uint32_t state_flags(AtspiAccessible *node) {
    static const struct { AtspiStateType state; uint32_t flag; } map[] = {
        { ATSPI_STATE_SENSITIVE, ODL_AX_ENABLED },
        { ATSPI_STATE_SHOWING, ODL_AX_SHOWING },
        { ATSPI_STATE_CHECKED, ODL_AX_CHECKED },
        { ATSPI_STATE_SELECTED, ODL_AX_SELECTED },
        { ATSPI_STATE_EXPANDED, ODL_AX_EXPANDED },
        { ATSPI_STATE_EDITABLE, ODL_AX_EDITABLE },
        { ATSPI_STATE_FOCUSABLE, ODL_AX_FOCUSABLE },
        { ATSPI_STATE_MODAL, ODL_AX_MODAL },
        { ATSPI_STATE_FOCUSED, ODL_AX_FOCUSED },
    };
    uint32_t flags = 0;
    AtspiStateSet *ss = atspi_accessible_get_state_set(node);
    if (!ss) return 0;
    for (size_t i = 0; i < sizeof(map) / sizeof(map[0]); i++) {
        if (atspi_state_set_contains(ss, map[i].state)) flags |= map[i].flag;
    }
    /* GTK4 reports a toggle button's on/off state as PRESSED, not CHECKED. Without it the state change is invisible to
     * verification. Only toggle buttons are mapped: a plain button is PRESSED only while the pointer holds it down. */
    if (!(flags & ODL_AX_CHECKED) && atspi_state_set_contains(ss, ATSPI_STATE_PRESSED) &&
        atspi_accessible_get_role(node, NULL) == ATSPI_ROLE_TOGGLE_BUTTON)
        flags |= ODL_AX_CHECKED;
    g_object_unref(ss);
    return flags;
}

static void read_extents(odl_ax *a, AtspiAccessible *node, odl_ax_node *nd) {
    AtspiComponent *comp = atspi_accessible_get_component_iface(node);
    if (!comp) return;
    GError *err = NULL;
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

/* Reads the leading text of a non-secure text field into nd->value. */
static void read_value(AtspiAccessible *node, odl_ax_node *nd) {
    AtspiText *txt = atspi_accessible_get_text_iface(node);
    if (!txt) return;
    GError *err = NULL;
    gint cc = atspi_text_get_character_count(txt, &err);
    if (err) { g_error_free(err); err = NULL; cc = 0; }
    if (cc > 0) {
        gchar *val = atspi_text_get_text(txt, 0, cc > ODL_AX_VALUE_CHARS ? ODL_AX_VALUE_CHARS : cc, &err);
        if (err) { g_error_free(err); err = NULL; }
        if (val) {
            /* Only a prefix reaches the core when the text is longer than the field capacity: say so, so that a hash of
             * the prefix is never mistaken for proof of the whole value. */
            if (cc > ODL_AX_VALUE_CHARS || strlen(val) >= sizeof(nd->value) - 1) nd->flags |= ODL_AX_VALUE_TRUNC;
            odl_copy_trunc(nd->value, &nd->value_len, sizeof(nd->value), val);
            g_free(val);
        }
    }
    g_object_unref(txt);
}

static int is_actionable_role(uint32_t role) {
    return role == ODL_ROLE_BUTTON || role == ODL_ROLE_CHECKBOX || role == ODL_ROLE_RADIO ||
           role == ODL_ROLE_MENU_ITEM || role == ODL_ROLE_LINK || role == ODL_ROLE_TAB;
}

void odl_ax_walk(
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
    if (!node || *out_n >= cap || a->count >= ODL_MAX_AX_REFS || depth > ODL_AX_MAX_DEPTH) return;
    GError *err = NULL;
    AtspiRole role = atspi_accessible_get_role(node, &err);
    if (err) { g_error_free(err); err = NULL; }
    gchar *name = atspi_accessible_get_name(node, &err);
    if (err) { g_error_free(err); err = NULL; }

    gint idx_in_parent = atspi_accessible_get_index_in_parent(node, &err);
    if (err) { g_error_free(err); err = NULL; idx_in_parent = 0; }
    /* Stable across snapshots while (pid, parent, position, role, name) are unchanged. */
    uint64_t pos_key = ((uint64_t)(uint32_t)pid << 32) ^ (uint64_t)(uint32_t)idx_in_parent;
    uint64_t seed = odl_mix64(odl_mix64(pos_key) ^ odl_mix64(parent_id) ^ ((uint64_t)role << 40));
    uint64_t id = hash_str64(name ? name : "", seed);

    odl_ax_node *nd = &out[*out_n];
    memset(nd, 0, sizeof(*nd));
    nd->id = id;
    nd->parent = parent_id;
    nd->role = map_atspi_role(role);
    nd->win_idx = win_idx;
    odl_copy_trunc(nd->label, &nd->label_len, sizeof(nd->label), name);
    if (name) g_free(name);

    nd->flags = state_flags(node);
    if (nd->role == ODL_ROLE_SECURE_FIELD) nd->flags |= ODL_AX_SECURE;
    if (nd->role != ODL_ROLE_OTHER && nd->role != ODL_ROLE_GROUP) nd->flags |= ODL_AX_AUTHORITATIVE;

    read_extents(a, node, nd);

    /* Secure fields are never read. */
    if ((nd->flags & ODL_AX_SECURE) == 0 && (nd->role == ODL_ROLE_TEXT_FIELD || nd->role == ODL_ROLE_TEXT_AREA)) {
        read_value(node, nd);
    }

    nd->actionable = is_actionable_role(nd->role) ? 1 : 0;
    if (nd->actionable) nd->flags |= ODL_AX_HAS_ACTION;

    g_object_ref(node);
    a->ids[a->count] = id;
    a->refs[a->count] = node;
    a->count++;
    (*out_n)++;

    gint n_kids = atspi_accessible_get_child_count(node, &err);
    if (err) { g_error_free(err); err = NULL; return; }
    for (gint i = 0; i < n_kids && *out_n < cap && a->count < ODL_MAX_AX_REFS; i++) {
        AtspiAccessible *kid = atspi_accessible_get_child_at_index(node, i, &err);
        if (err) { g_error_free(err); err = NULL; continue; }
        if (kid) {
            odl_ax_walk(a, kid, id, pid, win_idx, out, cap, out_n, depth + 1);
            g_object_unref(kid);
        }
    }
}
