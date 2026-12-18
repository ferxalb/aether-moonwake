/*
 * AT-SPI 2 lifecycle, live event subscription and background semantic actions (press, set text).
 * Every function runs on the AX worker thread. Compiled only into the Linux runtime.
 */
#include "linux_pal_ax.h"
#include <stdlib.h>
#include <string.h>

/* Most GLib main-context iterations drained per odl_ax_pump_events call. */
#define ODL_AX_MAX_PUMP_ITERS 64
/* Largest text accepted by odl_ax_set_value, excluding the terminating NUL. */
#define ODL_AX_MAX_SET_TEXT 511

uint64_t odl_mix64(uint64_t z) {
    z += 0x9E3779B97F4A7C15ULL;
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ULL;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBULL;
    return z ^ (z >> 31);
}

static int has_prefix(const char *s, const char *prefix) {
    return strncmp(s, prefix, strlen(prefix)) == 0;
}

static void on_atspi_event(AtspiEvent *event, void *user_data) {
    odl_ax *a = (odl_ax *)user_data;
    if (!a || !event) return;
    a->ev_count++;
    if (event->type) {
        if (has_prefix(event->type, "window:")) a->ev_flags |= ODL_AX_EV_WINDOW;
        else if (has_prefix(event->type, "object:state-changed")) a->ev_flags |= ODL_AX_EV_STATE;
        else if (has_prefix(event->type, "object:text-changed") ||
                 has_prefix(event->type, "object:property-change")) a->ev_flags |= ODL_AX_EV_TEXT;
        else if (has_prefix(event->type, "object:children-changed")) a->ev_flags |= ODL_AX_EV_TREE;
        else if (has_prefix(event->type, "object:bounds-changed")) a->ev_flags |= ODL_AX_EV_BOUNDS;
    }
    if (event->source) {
        GError *err = NULL;
        gint pid = (gint)atspi_accessible_get_process_id(event->source, &err);
        if (err) { g_error_free(err); }
        else if (pid > 0) a->ev_last_pid = pid;
    }
    g_boxed_free(ATSPI_TYPE_EVENT, event);
}

static const char *const k_ev_types[] = {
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

static void odl_ax_register_events(odl_ax *a) {
    if (!a || !a->initialized || a->events_registered) return;
    a->listener = atspi_event_listener_new(on_atspi_event, a, NULL);
    if (!a->listener) return;
    uint32_t mask = 0;
    for (size_t i = 0; i < sizeof(k_ev_types) / sizeof(k_ev_types[0]); i++) {
        GError *err = NULL;
        if (atspi_event_listener_register(a->listener, k_ev_types[i], &err)) {
            mask |= (1u << i);
        }
        if (err) g_error_free(err);
    }
    a->events_registered_mask = mask;
    a->events_registered = (mask != 0);
}

odl_ax *odl_ax_create(void) {
    odl_ax *a = (odl_ax *)calloc(1, sizeof(odl_ax));
    if (!a) return NULL;
    int rc = atspi_init();
    if (rc == 0 || rc == 1) {
        atspi_set_timeout(250, 250);
        a->initialized = 1;
        odl_ax_register_events(a);
    }
    return a;
}

void odl_ax_clear_refs(odl_ax *a) {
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
        for (size_t i = 0; i < sizeof(k_ev_types) / sizeof(k_ev_types[0]); i++) {
            if ((a->events_registered_mask & (1u << i)) == 0) continue;
            GError *err = NULL;
            (void)atspi_event_listener_deregister(a->listener, k_ev_types[i], &err);
            if (err) g_error_free(err);
        }
        a->events_registered_mask = 0;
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
    while (iters < ODL_AX_MAX_PUMP_ITERS && g_main_context_iteration(NULL, FALSE)) iters++;
    uint32_t cnt = a->ev_count;
    *out_flags = a->ev_flags;
    *out_pid = a->ev_last_pid;
    a->ev_count = 0;
    a->ev_flags = 0;
    return cnt;
}

/* Reference recorded by the last snapshot for id, or NULL. */
static AtspiAccessible *find_ref(odl_ax *a, uint64_t id) {
    for (size_t i = 0; i < a->count; i++) {
        if (a->ids[i] == id && a->refs[i]) return a->refs[i];
    }
    return NULL;
}

static int is_primary_action(const char *name) {
    return strcmp(name, "click") == 0 || strcmp(name, "press") == 0 ||
           strcmp(name, "activate") == 0 || strcmp(name, "jump") == 0;
}

/* Execute semantic background press via AT-SPI2 AtspiAction (no physical pointer move, no focus steal).
 * Prefers named primary actions ("click", "press", "activate", "jump") for Chromium/GTK compatibility. */
int odl_ax_press(odl_ax *a, uint64_t id) {
    if (!a || !a->initialized) return 0;
    AtspiAccessible *node = find_ref(a, id);
    if (!node) return 0;
    AtspiAction *act = atspi_accessible_get_action_iface(node);
    if (!act) return 0;
    GError *err = NULL;
    gint n_act = atspi_action_get_n_actions(act, &err);
    if (err) { g_error_free(err); err = NULL; n_act = 1; }
    if (n_act <= 0) { g_object_unref(act); return 0; }
    gint chosen = 0;
    for (gint k = 0; k < n_act; k++) {
        gchar *aname = atspi_action_get_action_name(act, k, &err);
        if (err) { g_error_free(err); err = NULL; continue; }
        if (aname) {
            int match = is_primary_action(aname);
            g_free(aname);
            if (match) { chosen = k; break; }
        }
    }
    gboolean ok = atspi_action_do_action(act, chosen, &err);
    if (err) { g_error_free(err); ok = FALSE; }
    g_object_unref(act);
    return ok ? 1 : 0;
}

/* Execute semantic background text set via AT-SPI2 AtspiEditableText (no focus steal, no clipboard).
 * Text that does not fit or contains NUL is refused rather than truncated, so success always means
 * the full requested text was written and read back. */
int odl_ax_set_value(odl_ax *a, uint64_t id, const char *text, size_t len) {
    if (!a || !a->initialized || (!text && len > 0)) return 0;
    if (len > ODL_AX_MAX_SET_TEXT || (len > 0 && memchr(text, '\0', len) != NULL)) return 0;
    AtspiAccessible *node = find_ref(a, id);
    if (!node) return 0;
    AtspiEditableText *ed = atspi_accessible_get_editable_text_iface(node);
    if (!ed) return 0;
    char buf[ODL_AX_MAX_SET_TEXT + 1];
    if (len > 0) memcpy(buf, text, len);
    buf[len] = '\0';
    GError *err = NULL;
    gboolean ok = atspi_editable_text_set_text_contents(ed, buf, &err);
    if (err) { g_error_free(err); err = NULL; ok = FALSE; }
    g_object_unref(ed);
    if (!ok) return 0;
    AtspiText *txt = atspi_accessible_get_text_iface(node);
    if (!txt) return 0;
    /* Offsets are in characters; len bytes is an upper bound on the character count. */
    gchar *got = atspi_text_get_text(txt, 0, (gint)len + 16, &err);
    if (err) { g_error_free(err); err = NULL; }
    int verified = (got != NULL && strcmp(got, buf) == 0);
    if (got) g_free(got);
    g_object_unref(txt);
    return verified;
}
